// SPDX-License-Identifier: Apache-2.0
//! Handover on update: a new nightd (`--takeover`) takes the running terminals from the old one, so updating Nightkite
//! doesn't end anyone's agents. The old daemon parks its terminals and passes the new one, over its own socket,
//! the socket's lock, the listening socket and each terminal's PTY master (`SCM_RIGHTS`), then exits without
//! hanging up. Programs keep running with the same pid; the new daemon puts each screen back and nudges the program
//! to redraw. Nothing ever unbinds the socket or drops the lock, so clients just reconnect.
//!
//! Stable across versions, unlike the protocol: the request is a control frame whose payload is exactly [`MAGIC`]
//! (checked before hello), the reply a control frame of JSON [`Manifest`], then one message per fd (one byte each),
//! then the new daemon's ack, `k`. A daemon that doesn't know it answers with an error; the new one stops it the
//! old way (chats and terminals end).
//! ponytail: chat sessions don't move (their pipes close with the old daemon); they end as "Nightkite's core restarted"
//! and start again with their conversation on the next message. A chat mid-turn loses that turn.

use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::Duration;

use night_proto::{encode_frame, HEADER, KIND_CONTROL, MAX_FRAME};
use serde::{Deserialize, Serialize};
use tokio::io::AsyncReadExt;
use tokio::net::unix::OwnedReadHalf;
use tokio::sync::oneshot;

use crate::terminal::Cmd;
use crate::Shared;

pub const MAGIC: &[u8] = b"nightd-handover-1";

#[derive(Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Manifest {
    pub terminals: Vec<Handed>,
}

/// One terminal, in the order its fd follows the lock's and the listener's.
#[derive(Debug, PartialEq, Serialize, Deserialize)]
pub struct Handed {
    pub id: u32,
    pub pid: i32,
    #[serde(default)]
    pub restore: String,
}

/// What a new daemon received; it acks with [`Taken::ack`] once the terminals are its own.
pub struct Taken {
    pub lock: OwnedFd,
    pub listener: OwnedFd,
    pub terminals: Vec<(Handed, OwnedFd)>,
    stream: UnixStream,
}

impl Taken {
    /// Tells the old daemon to go, then waits (up to 2 s) until it has.
    pub fn ack(mut self) {
        let mut pid: libc::pid_t = 0;
        let mut len = std::mem::size_of::<libc::pid_t>() as libc::socklen_t;
        unsafe { libc::getsockopt(self.stream.as_raw_fd(), libc::SOL_LOCAL, libc::LOCAL_PEERPID, (&mut pid as *mut libc::pid_t).cast(), &mut len) };
        let _ = self.stream.write_all(b"k");
        for _ in 0..100 {
            if pid <= 0 || unsafe { libc::kill(pid, 0) } != 0 {
                return;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    }
}

/// The new daemon's side, before its runtime starts. `Ok(None)`: the daemon there doesn't do handovers.
pub fn take(socket: &Path) -> io::Result<Option<Taken>> {
    let mut stream = UnixStream::connect(socket)?;
    stream.set_read_timeout(Some(Duration::from_secs(15)))?;
    stream.write_all(&encode_frame(KIND_CONTROL, 0, MAGIC))?;
    let mut head = [0u8; HEADER];
    stream.read_exact(&mut head)?;
    let len = u32::from_le_bytes(head[0..4].try_into().unwrap()) as usize;
    if len > MAX_FRAME {
        return Ok(None);
    }
    let mut payload = vec![0; len];
    stream.read_exact(&mut payload)?;
    let Ok(manifest) = serde_json::from_slice::<Manifest>(&payload) else { return Ok(None) };
    let fd = stream.as_raw_fd();
    let lock = recv_fd(fd)?;
    let listener = recv_fd(fd)?;
    let mut terminals = Vec::new();
    for h in manifest.terminals {
        let f = recv_fd(fd)?;
        terminals.push((h, f));
    }
    Ok(Some(Taken { lock, listener, terminals, stream }))
}

/// The old daemon's side, on a connection whose first frame was [`MAGIC`]. Exits on the new daemon's ack;
/// otherwise every terminal carries on as if nothing happened.
pub async fn give(daemon: &Shared, sock: RawFd, rd: &mut OwnedReadHalf) {
    daemon.borrow_mut().handing_over = true;
    // Devices are told now (they reconnect to the new daemon), and Relay's port is free for it.
    crate::relay::stop(daemon);
    let result = give_terminals(daemon, sock, rd).await;
    eprintln!("nightd: handover failed ({result:?}); carrying on");
    daemon.borrow_mut().handing_over = false;
    crate::relay::start(daemon);
}

/// Returns only if the handover failed; every terminal then carries on (its resume sender drops).
async fn give_terminals(daemon: &Shared, sock: RawFd, rd: &mut OwnedReadHalf) -> io::Result<()> {
    let terms: Vec<(u32, tokio::sync::mpsc::UnboundedSender<Cmd>)> = daemon.borrow().terms.iter().map(|(id, tx)| (*id, tx.clone())).collect();
    let mut resumes = Vec::new();
    let mut waiting = Vec::new();
    for (id, tx) in terms {
        let (give, parked) = oneshot::channel();
        let (resume, wait) = oneshot::channel();
        if tx.send(Cmd::Park(give, wait)).is_ok() {
            resumes.push(resume);
            waiting.push((id, parked));
        }
    }
    let mut manifest = Manifest::default();
    let mut fds = Vec::new();
    for (id, parked) in waiting {
        match tokio::time::timeout(Duration::from_secs(2), parked).await {
            Ok(Ok(p)) => {
                manifest.terminals.push(Handed { id, pid: p.pid, restore: p.restore });
                fds.push(p.fd);
            }
            Ok(Err(_)) => {} // it ended just now: nothing to hand over
            // One that won't park would be hung up by this daemon's exit: keep them all here instead.
            Err(_) => return Err(io::Error::other(format!("terminal {id} didn't park"))),
        }
    }
    let (lock, listener) = {
        let d = daemon.borrow();
        d.store.save();
        (d.lock_fd, d.listener_fd)
    };
    let json = serde_json::to_vec(&manifest).expect("manifest serializes");
    if json.len() > MAX_FRAME {
        return Err(io::Error::other("too many terminals for one frame"));
    }
    write_all(sock, &encode_frame(KIND_CONTROL, 0, &json))?;
    send_fd(sock, lock)?;
    send_fd(sock, listener)?;
    fds.iter().try_for_each(|f| send_fd(sock, f.as_raw_fd()))?;
    let mut ack = [0u8; 1];
    match tokio::time::timeout(Duration::from_secs(10), rd.read(&mut ack)).await {
        Ok(Ok(1)) if ack[0] == b'k' => {
            // What changed while parked (a request on an open connection) goes to the new daemon too.
            daemon.borrow().store.save();
            eprintln!("nightd: handed over {} terminals; exiting", manifest.terminals.len());
            // No destructors: dropping a Pty would hang up the program it now belongs to the new daemon.
            unsafe { libc::_exit(0) };
        }
        _ => {
            drop(resumes);
            Err(io::Error::other("no ack"))
        }
    }
}

/// Blocking writes on the (non-blocking) socket: a handover is a few small messages.
fn write_all(fd: RawFd, mut bytes: &[u8]) -> io::Result<()> {
    while !bytes.is_empty() {
        let n = unsafe { libc::write(fd, bytes.as_ptr().cast(), bytes.len()) };
        if n < 0 {
            wait_writable(fd, io::Error::last_os_error())?;
            continue;
        }
        bytes = &bytes[n as usize..];
    }
    Ok(())
}

/// A peer that stops reading for 2 s fails the handover rather than freezing this daemon.
fn wait_writable(fd: RawFd, e: io::Error) -> io::Result<()> {
    match e.raw_os_error() {
        Some(libc::EINTR) => Ok(()),
        Some(libc::EAGAIN) => {
            let mut p = libc::pollfd { fd, events: libc::POLLOUT, revents: 0 };
            if unsafe { libc::poll(&mut p, 1, 2000) } > 0 { Ok(()) } else { Err(io::Error::from(io::ErrorKind::TimedOut)) }
        }
        _ => Err(e),
    }
}

/// Room for one fd's control message, aligned as a `cmsghdr`.
#[repr(C, align(8))]
struct Control([u8; 64]);

fn send_fd(sock: RawFd, fd: RawFd) -> io::Result<()> {
    let mut byte = [b'F'];
    let mut iov = libc::iovec { iov_base: byte.as_mut_ptr().cast(), iov_len: 1 };
    let mut control = Control([0; 64]);
    let mut msg: libc::msghdr = unsafe { std::mem::zeroed() };
    msg.msg_iov = &mut iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.0.as_mut_ptr().cast();
    msg.msg_controllen = unsafe { libc::CMSG_SPACE(std::mem::size_of::<RawFd>() as u32) } as _;
    unsafe {
        let c = libc::CMSG_FIRSTHDR(&msg);
        (*c).cmsg_level = libc::SOL_SOCKET;
        (*c).cmsg_type = libc::SCM_RIGHTS;
        (*c).cmsg_len = libc::CMSG_LEN(std::mem::size_of::<RawFd>() as u32) as _;
        std::ptr::write_unaligned(libc::CMSG_DATA(c).cast::<RawFd>(), fd);
    }
    loop {
        if unsafe { libc::sendmsg(sock, &msg, 0) } == 1 {
            return Ok(());
        }
        wait_writable(sock, io::Error::last_os_error())?;
    }
}

/// One fd, close-on-exec at once: a master leaking into a later child would keep its terminal from hanging up.
fn recv_fd(sock: RawFd) -> io::Result<OwnedFd> {
    let mut byte = [0u8];
    let mut iov = libc::iovec { iov_base: byte.as_mut_ptr().cast(), iov_len: 1 };
    let mut control = Control([0; 64]);
    let mut msg: libc::msghdr = unsafe { std::mem::zeroed() };
    msg.msg_iov = &mut iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.0.as_mut_ptr().cast();
    msg.msg_controllen = control.0.len() as _;
    let n = loop {
        let n = unsafe { libc::recvmsg(sock, &mut msg, 0) };
        if n >= 0 || io::Error::last_os_error().raw_os_error() != Some(libc::EINTR) {
            break n;
        }
    };
    if n != 1 {
        return Err(if n < 0 { io::Error::last_os_error() } else { io::Error::other("handover ended early") });
    }
    unsafe {
        let c = libc::CMSG_FIRSTHDR(&msg);
        if c.is_null() || (*c).cmsg_level != libc::SOL_SOCKET || (*c).cmsg_type != libc::SCM_RIGHTS {
            return Err(io::Error::other("handover message without an fd"));
        }
        let fd = std::ptr::read_unaligned(libc::CMSG_DATA(c).cast::<RawFd>());
        libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
        Ok(OwnedFd::from_raw_fd(fd))
    }
}

/// Stops a daemon that doesn't do handovers (the one listening on `socket`): SIGTERM, as the app used to.
pub fn stop(socket: &Path) {
    let Ok(stream) = UnixStream::connect(socket) else { return };
    let mut pid: libc::pid_t = 0;
    let mut len = std::mem::size_of::<libc::pid_t>() as libc::socklen_t;
    unsafe { libc::getsockopt(stream.as_raw_fd(), libc::SOL_LOCAL, libc::LOCAL_PEERPID, (&mut pid as *mut libc::pid_t).cast(), &mut len) };
    if pid > 0 && pid as u32 != std::process::id() {
        unsafe { libc::kill(pid, libc::SIGTERM) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The wire format later daemons must keep: pinned bytes, not just a round trip through this build.
    #[test]
    fn manifest_bytes_are_stable() {
        assert_eq!(MAGIC, b"nightd-handover-1");
        let m = Manifest { terminals: vec![Handed { id: 3, pid: 42, restore: "\u{1b}[H".into() }] };
        assert_eq!(serde_json::to_string(&m).unwrap(), r#"{"terminals":[{"id":3,"pid":42,"restore":"\u001b[H"}]}"#);
        let old: Manifest = serde_json::from_str(r#"{"terminals":[{"id":3,"pid":42}],"later":true}"#).unwrap();
        assert_eq!(old.terminals[0].restore, "");
    }

    #[test]
    fn fds_cross_a_socket() {
        let (a, b) = UnixStream::pair().unwrap();
        let (r, w) = std::os::unix::net::UnixStream::pair().unwrap();
        send_fd(a.as_raw_fd(), w.as_raw_fd()).unwrap();
        let got = recv_fd(b.as_raw_fd()).unwrap();
        assert!(unsafe { libc::fcntl(got.as_raw_fd(), libc::F_GETFD) } & libc::FD_CLOEXEC != 0);
        let mut got = std::fs::File::from(got);
        got.write_all(b"hi").unwrap();
        let mut buf = [0u8; 2];
        (&r).read_exact(&mut buf).unwrap();
        assert_eq!(&buf, b"hi");
    }
}
