//! End-to-end: a real loomd on a temp socket, driven like the app will drive it. Every wait has a deadline.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::{Duration, Instant};

use loom_proto::*;

static N: AtomicU32 = AtomicU32::new(0);

struct Daemon {
    child: Child,
    socket: PathBuf,
}

impl Daemon {
    fn start() -> Daemon {
        let dir = std::env::temp_dir().join(format!("loomd-test-{}-{}", std::process::id(), N.fetch_add(1, Ordering::SeqCst)));
        let socket = dir.join("loomd.sock");
        let child = Command::new(env!("CARGO_BIN_EXE_loomd")).arg("--socket").arg(&socket).stderr(Stdio::null()).spawn().unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while UnixStream::connect(&socket).is_err() {
            assert!(Instant::now() < deadline, "daemon never listened");
            std::thread::sleep(Duration::from_millis(20));
        }
        Daemon { child, socket }
    }
    fn client(&self) -> Client {
        Client::connect(&self.socket)
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = std::fs::remove_dir_all(self.socket.parent().unwrap());
    }
}

struct Client {
    s: UnixStream,
    buf: Vec<u8>,
    /// What each terminal looks like, rebuilt from screen frames.
    grids: HashMap<u32, (u16, u16, Vec<String>)>,
}

impl Client {
    fn connect(path: &PathBuf) -> Client {
        let s = UnixStream::connect(path).unwrap();
        s.set_read_timeout(Some(Duration::from_millis(100))).unwrap();
        let mut c = Client { s, buf: Vec::new(), grids: HashMap::new() };
        c.send(&ClientMsg::Hello { version: PROTOCOL_VERSION });
        assert!(matches!(c.wait_msg(|m| matches!(m, DaemonMsg::Hello { .. })), DaemonMsg::Hello { version: PROTOCOL_VERSION, .. }));
        c
    }
    fn send(&mut self, msg: &ClientMsg) {
        self.s.write_all(&control(msg)).unwrap();
    }
    fn type_text(&mut self, id: u32, text: &str) {
        self.s.write_all(&encode_frame(KIND_INPUT, id, text.as_bytes())).unwrap();
    }
    fn open_sh(&mut self) -> u32 {
        self.send(&ClientMsg::Open { program: Some("/bin/sh".into()), args: vec![], cwd: Some("/tmp".into()), cols: 80, rows: 24 });
        match self.wait_msg(|m| matches!(m, DaemonMsg::Opened { .. } | DaemonMsg::Error { .. })) {
            DaemonMsg::Opened { id } => id,
            other => panic!("open failed: {other:?}"),
        }
    }

    /// Next frame, applying screens to the grids. None on timeout.
    fn next(&mut self, until: Instant) -> Option<Frame> {
        loop {
            if let Some((frame, used)) = decode_frame(&self.buf).unwrap() {
                self.buf.drain(..used);
                if frame.kind == KIND_SCREEN {
                    let screen = Screen::decode(&frame.payload).expect("valid screen");
                    let g = self.grids.entry(frame.channel).or_insert((0, 0, vec![]));
                    if (g.0, g.1) != (screen.cols, screen.rows) {
                        *g = (screen.cols, screen.rows, vec![String::new(); screen.rows as usize]);
                    }
                    for (i, cells) in &screen.lines {
                        g.2[*i as usize] = cells.iter().filter_map(|c| char::from_u32(c.ch)).collect();
                    }
                }
                return Some(frame);
            }
            if Instant::now() > until {
                return None;
            }
            let mut chunk = [0u8; 65536];
            match self.s.read(&mut chunk) {
                Ok(0) => return None,
                Ok(n) => self.buf.extend_from_slice(&chunk[..n]),
                Err(_) => {}
            }
        }
    }
    fn wait_msg(&mut self, want: impl Fn(&DaemonMsg) -> bool) -> DaemonMsg {
        let until = Instant::now() + Duration::from_secs(10);
        while let Some(f) = self.next(until) {
            if f.kind == KIND_CONTROL {
                let m: DaemonMsg = serde_json::from_slice(&f.payload).unwrap();
                if want(&m) {
                    return m;
                }
            }
        }
        panic!("timed out waiting for a message");
    }
    fn wait_text(&mut self, id: u32, needle: &str, secs: u64) {
        let until = Instant::now() + Duration::from_secs(secs);
        loop {
            if self.grids.get(&id).is_some_and(|g| g.2.iter().any(|l| l.contains(needle))) {
                return;
            }
            if self.next(until).is_none() {
                let screen = self.grids.get(&id).map(|g| g.2.join("\n")).unwrap_or_default();
                panic!("timed out waiting for {needle:?}; screen:\n{screen}");
            }
        }
    }
}

// printf's output differs from what was typed, so echoed keystrokes can't satisfy the check.
const MARK: &str = "printf 'loom-%s\\n' ok\n";

#[test]
fn shell_output_reaches_the_client() {
    let d = Daemon::start();
    let mut c = d.client();
    let id = c.open_sh();
    c.type_text(id, MARK);
    c.wait_text(id, "loom-ok", 10);
}

#[test]
fn terminal_survives_the_client_and_reattach_gets_a_snapshot() {
    let d = Daemon::start();
    let id = {
        let mut c = d.client();
        let id = c.open_sh();
        c.type_text(id, MARK);
        c.wait_text(id, "loom-ok", 10);
        id
    }; // client gone
    let mut c = d.client();
    c.send(&ClientMsg::Attach { id });
    assert_eq!(c.wait_msg(|m| matches!(m, DaemonMsg::Attached { .. } | DaemonMsg::Error { .. })), DaemonMsg::Attached { id });
    c.wait_text(id, "loom-ok", 10);
    c.type_text(id, "printf 'loom-%s\\n' again\n");
    c.wait_text(id, "loom-again", 10);
}

#[test]
fn resize_reaches_the_program() {
    let d = Daemon::start();
    let mut c = d.client();
    let id = c.open_sh();
    c.send(&ClientMsg::Resize { id, cols: 100, rows: 30 });
    c.type_text(id, "stty size\n");
    c.wait_text(id, "30 100", 10);
    assert_eq!(c.grids[&id].0, 100);
}

#[test]
fn exit_is_reported() {
    let d = Daemon::start();
    let mut c = d.client();
    let id = c.open_sh();
    c.type_text(id, "exit\n");
    assert_eq!(c.wait_msg(|m| matches!(m, DaemonMsg::Exited { .. })), DaemonMsg::Exited { id });
}

#[test]
fn a_flood_does_not_block_other_clients() {
    let d = Daemon::start();
    let mut c = d.client();
    let id = c.open_sh();
    c.type_text(id, "yes | head -c 20000000; printf 'loom-%s\\n' done\n");
    std::thread::sleep(Duration::from_millis(300));
    let started = Instant::now();
    let mut other = d.client(); // handshake while the flood runs
    let other_id = other.open_sh();
    other.type_text(other_id, MARK);
    other.wait_text(other_id, "loom-ok", 10);
    assert!(started.elapsed() < Duration::from_secs(5), "second client took {:?}", started.elapsed());
    c.wait_text(id, "loom-done", 60);
}

#[test]
fn bad_frames_close_only_that_connection() {
    let d = Daemon::start();
    let mut bad = UnixStream::connect(&d.socket).unwrap();
    bad.write_all(&((MAX_FRAME as u32 + 1).to_le_bytes())).unwrap();
    bad.write_all(&[0u8; 5]).unwrap();
    let mut c = d.client(); // daemon still serves
    let id = c.open_sh();
    c.type_text(id, MARK);
    c.wait_text(id, "loom-ok", 10);
}

#[test]
fn hello_is_required_first() {
    let d = Daemon::start();
    let mut s = UnixStream::connect(&d.socket).unwrap();
    s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    s.write_all(&control(&ClientMsg::Attach { id: 1 })).unwrap();
    let mut buf = vec![0u8; 4096];
    let n = s.read(&mut buf).unwrap();
    let (frame, _) = decode_frame(&buf[..n]).unwrap().unwrap();
    assert!(matches!(serde_json::from_slice(&frame.payload).unwrap(), DaemonMsg::Error { .. }));
}

#[test]
fn a_second_daemon_on_the_same_socket_steps_aside() {
    let d = Daemon::start();
    let out = Command::new(env!("CARGO_BIN_EXE_loomd")).arg("--socket").arg(&d.socket).output().unwrap();
    assert!(out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("already running"));
    let mut c = d.client(); // the first one still owns the socket
    c.open_sh();
}
