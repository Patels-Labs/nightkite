//! loomd: Loom's daemon. Owns terminals (and later agents) so they outlive any window.
//! Usage: loomd [--socket PATH] | loomd --self-test

mod selftest;
mod terminal;

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::os::fd::AsRawFd;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::rc::Rc;

use loom_proto::{ClientMsg, DaemonMsg, KIND_CONTROL, KIND_INPUT, PROTOCOL_VERSION};
use terminal::{Cmd, Out, Terminal};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::mpsc;

#[derive(Default)]
struct Daemon {
    terms: HashMap<u32, mpsc::UnboundedSender<Cmd>>,
    next_term: u32,
    next_conn: u64,
}
type Shared = Rc<RefCell<Daemon>>;

fn main() -> ExitCode {
    // A spawner may have SIGTERM ignored, and exec keeps "ignored": the app could then never stop a stale daemon.
    for sig in [libc::SIGTERM, libc::SIGINT, libc::SIGHUP] {
        unsafe { libc::signal(sig, libc::SIG_DFL) };
    }
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|a| a == "--self-test") {
        return selftest::run();
    }
    let socket = match args.iter().position(|a| a == "--socket") {
        Some(i) => match args.get(i + 1) {
            Some(p) => PathBuf::from(p),
            None => return fail("--socket needs a path"),
        },
        None => default_socket(),
    };
    match serve(&socket) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => fail(&format!("{}: {e}", socket.display())),
    }
}

fn fail(msg: &str) -> ExitCode {
    eprintln!("loomd: {msg}");
    ExitCode::FAILURE
}

fn default_socket() -> PathBuf {
    let home = std::env::var_os("HOME").unwrap_or_default();
    Path::new(&home).join("Library/Application Support/Loom/loomd.sock")
}

fn serve(socket: &Path) -> std::io::Result<()> {
    let dir = socket.parent().unwrap_or(Path::new("."));
    fs::create_dir_all(dir)?;
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;

    // One daemon per socket. The lock, not a probe, decides: unlinking a live daemon's socket would orphan its agents.
    let lock = File::create(socket.with_extension("lock"))?;
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        eprintln!("loomd: already running on {}", socket.display());
        return Ok(());
    }
    let _ = fs::remove_file(socket);
    unsafe { libc::umask(0o077) };

    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
    let local = tokio::task::LocalSet::new();
    local.block_on(&rt, async {
        let listener = UnixListener::bind(socket)?;
        fs::set_permissions(socket, fs::Permissions::from_mode(0o600))?;
        eprintln!("loomd {} (protocol {PROTOCOL_VERSION}) listening on {}", env!("CARGO_PKG_VERSION"), socket.display());
        let daemon: Shared = Rc::default();
        let uid = unsafe { libc::getuid() };
        loop {
            let (stream, _) = listener.accept().await?;
            // Only this user may drive their agents.
            if stream.peer_cred().ok().map(|c| c.uid()) != Some(uid) {
                continue;
            }
            let conn = {
                let mut d = daemon.borrow_mut();
                d.next_conn += 1;
                d.next_conn
            };
            tokio::task::spawn_local(connection(stream, conn, daemon.clone()));
        }
    })
}

async fn connection(stream: UnixStream, conn: u64, daemon: Shared) {
    let (mut rd, mut wr) = stream.into_split();
    let (out, mut out_rx) = mpsc::channel::<Vec<u8>>(16);
    tokio::task::spawn_local(async move {
        while let Some(bytes) = out_rx.recv().await {
            if wr.write_all(&bytes).await.is_err() {
                break;
            }
        }
    });

    let mut buf = Vec::new();
    let mut chunk = vec![0u8; 64 * 1024];
    let mut attached: HashSet<u32> = HashSet::new();
    let mut hello = false;
    'conn: loop {
        let n = match rd.read(&mut chunk).await {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        buf.extend_from_slice(&chunk[..n]);
        loop {
            let (frame, used) = match loom_proto::decode_frame(&buf) {
                Ok(Some(f)) => f,
                Ok(None) => break,
                Err(e) => {
                    let _ = out.send(error(&format!("bad frame: {e:?}"))).await;
                    break 'conn;
                }
            };
            buf.drain(..used);
            match frame.kind {
                KIND_CONTROL => {
                    let msg = match serde_json::from_slice::<ClientMsg>(&frame.payload) {
                        Ok(m) => m,
                        Err(e) => {
                            let _ = out.send(error(&format!("bad message: {e}"))).await;
                            continue;
                        }
                    };
                    if !hello {
                        match msg {
                            ClientMsg::Hello { version } => {
                                // Always answer with our version and pid, so a newer app can replace an older daemon.
                                let pid = std::process::id();
                                let _ = out.send(loom_proto::control(&DaemonMsg::Hello { version: PROTOCOL_VERSION, pid })).await;
                                if version != PROTOCOL_VERSION {
                                    break 'conn;
                                }
                                hello = true;
                                continue;
                            }
                            _ => {
                                let _ = out.send(error(&format!("expected hello with protocol {PROTOCOL_VERSION}"))).await;
                                break 'conn;
                            }
                        }
                    }
                    handle(msg, conn, &out, &daemon, &mut attached).await;
                }
                KIND_INPUT if hello => {
                    send(&daemon, frame.channel, Cmd::Input(frame.payload));
                }
                _ => {}
            }
        }
    }
    for id in attached {
        send(&daemon, id, Cmd::Detach(conn));
    }
}

async fn handle(msg: ClientMsg, conn: u64, out: &Out, daemon: &Shared, attached: &mut HashSet<u32>) {
    match msg {
        ClientMsg::Hello { .. } => {}
        ClientMsg::Open { program, args, cwd, cols, rows } => {
            let id = {
                let mut d = daemon.borrow_mut();
                d.next_term += 1;
                d.next_term
            };
            match Terminal::start(id, program, args, cwd, cols, rows) {
                Ok(term) => {
                    let (tx, rx) = mpsc::unbounded_channel();
                    let _ = tx.send(Cmd::Attach(conn, out.clone()));
                    daemon.borrow_mut().terms.insert(id, tx);
                    attached.insert(id);
                    let d = daemon.clone();
                    tokio::task::spawn_local(async move {
                        term.run(rx).await;
                        d.borrow_mut().terms.remove(&id);
                    });
                    let _ = out.send(loom_proto::control(&DaemonMsg::Opened { id })).await;
                }
                Err(e) => {
                    let _ = out.send(error(&format!("could not start terminal: {e}"))).await;
                }
            }
        }
        ClientMsg::Attach { id } => {
            if send(daemon, id, Cmd::Attach(conn, out.clone())) {
                attached.insert(id);
                let _ = out.send(loom_proto::control(&DaemonMsg::Attached { id })).await;
            } else {
                let _ = out.send(error(&format!("no terminal {id}"))).await;
            }
        }
        ClientMsg::Detach { id } => {
            send(daemon, id, Cmd::Detach(conn));
            attached.remove(&id);
        }
        ClientMsg::Resize { id, cols, rows } => {
            send(daemon, id, Cmd::Resize(cols, rows));
        }
        ClientMsg::Close { id } => {
            send(daemon, id, Cmd::Close);
        }
    }
}

fn send(daemon: &Shared, id: u32, cmd: Cmd) -> bool {
    daemon.borrow().terms.get(&id).is_some_and(|t| t.send(cmd).is_ok())
}

fn error(message: &str) -> Vec<u8> {
    loom_proto::control(&DaemonMsg::Error { message: message.to_string() })
}
