//! loomd: Loom's daemon. Owns terminals (and later agents) so they outlive any window.
//! Usage: loomd [--socket PATH] | loomd --self-test

mod files;
mod hooks;
mod selftest;
mod store;
mod terminal;

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::os::fd::AsRawFd;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::rc::Rc;

use loom_proto::{Agent, ClientMsg, DaemonMsg, Reply, Request, Session, SessionState, KIND_CONTROL, KIND_INPUT, PROTOCOL_VERSION};
use store::Store;
use terminal::{Cmd, Out, Terminal};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::mpsc;

struct Daemon {
    socket: PathBuf,
    terms: HashMap<u32, mpsc::UnboundedSender<Cmd>>,
    next_term: u32,
    next_conn: u64,
    store: Store,
    /// Connections that asked for folder and session changes.
    subscribers: HashMap<u64, Out>,
    /// Folders whose files someone is watching.
    watches: HashMap<u32, Watch>,
    /// FSEvents (on notify's thread) name the folder that changed here.
    changed: mpsc::UnboundedSender<u32>,
}

struct Watch {
    _watcher: notify::RecommendedWatcher,
    conns: HashMap<u64, Out>,
}
type Shared = Rc<RefCell<Daemon>>;

impl Daemon {
    fn new(socket: &Path, changed: mpsc::UnboundedSender<u32>) -> Daemon {
        Daemon {
            watches: HashMap::new(),
            changed,
            socket: socket.to_path_buf(),
            terms: HashMap::new(),
            next_term: 0,
            next_conn: 0,
            store: Store::load(socket.with_extension("json")),
            subscribers: HashMap::new(),
        }
    }
}

fn main() -> ExitCode {
    // A spawner may have SIGTERM ignored, and exec keeps "ignored": the app could then never stop a stale daemon.
    for sig in [libc::SIGTERM, libc::SIGINT, libc::SIGHUP] {
        unsafe { libc::signal(sig, libc::SIG_DFL) };
    }
    let args: Vec<String> = std::env::args().collect();
    if args.get(1).is_some_and(|a| a == "hook") {
        return hooks::run();
    }
    // Started from inside a Claude Code session (a terminal in one, say), we'd hand its markers to every agent,
    // and Claude would think it's a child session: no transcript, so no resume.
    const KEEP: [&str; 9] = [
        "USE_BEDROCK", "USE_VERTEX", "USE_FOUNDRY", "SKIP_BEDROCK_AUTH", "SKIP_VERTEX_AUTH", "OAUTH_TOKEN", "MAX_OUTPUT_TOKENS",
        "DISABLE_NONESSENTIAL_TRAFFIC", "API_KEY_HELPER_TTL_MS",
    ]; // the user's own configuration
    for (k, _) in std::env::vars_os() {
        let k = k.to_string_lossy().into_owned();
        let host = k.strip_prefix("CLAUDE_CODE_").is_some_and(|rest| !KEEP.contains(&rest))
            || k.starts_with("CLAUDE_AGENT_SDK_")
            || matches!(k.as_str(), "CLAUDECODE" | "CLAUDE_PID" | "CLAUDE_EFFORT");
        if host {
            unsafe { std::env::remove_var(&k) }; // single-threaded here, before the runtime starts
        }
    }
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
        let (changed, changes) = mpsc::unbounded_channel();
        let daemon: Shared = Rc::new(RefCell::new(Daemon::new(socket, changed)));
        tokio::task::spawn_local(relist_changed(changes, daemon.clone()));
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
                    let Request { req, msg } = match serde_json::from_slice::<Request>(&frame.payload) {
                        Ok(m) => m,
                        Err(e) => {
                            // Echo its req if it has one, so the sender's request doesn't wait forever.
                            let req = serde_json::from_slice::<serde_json::Value>(&frame.payload).ok().and_then(|v| v.get("req")?.as_u64()).and_then(|r| u32::try_from(r).ok());
                            let _ = out.send(reply(req, DaemonMsg::Error { message: format!("bad message: {e}") })).await;
                            continue;
                        }
                    };
                    if !hello {
                        match msg {
                            ClientMsg::Hello { version } => {
                                // Always answer with our version and pid, so a newer app can replace an older daemon.
                                let pid = std::process::id();
                                let _ = out.send(reply(req, DaemonMsg::Hello { version: PROTOCOL_VERSION, pid })).await;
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
                    let answer = handle(msg, conn, &out, &daemon, &mut attached);
                    let _ = out.send(reply(req, answer.unwrap_or_else(|message| DaemonMsg::Error { message }))).await;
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
    let mut d = daemon.borrow_mut();
    d.subscribers.remove(&conn);
    d.watches.retain(|_, w| {
        w.conns.remove(&conn);
        !w.conns.is_empty()
    });
}

/// Handles one request. Ok is the reply; Err becomes an `error` reply. Both carry the request's `req`.
fn handle(msg: ClientMsg, conn: u64, out: &Out, daemon: &Shared, attached: &mut HashSet<u32>) -> Result<DaemonMsg, String> {
    match msg {
        ClientMsg::Hello { .. } => Ok(DaemonMsg::Done),
        ClientMsg::Open { program, args, cwd, cols, rows } => {
            let id = start_terminal(daemon, program, args, cwd, cols, rows, vec![], None).map_err(|e| format!("could not start terminal: {e}"))?;
            attach(daemon, id, conn, out, attached);
            Ok(DaemonMsg::Opened { id })
        }
        ClientMsg::Attach { id } => {
            if !attach(daemon, id, conn, out, attached) {
                return Err(format!("no terminal {id}"));
            }
            Ok(DaemonMsg::Attached { id })
        }
        ClientMsg::Detach { id } => {
            send(daemon, id, Cmd::Detach(conn));
            attached.remove(&id);
            Ok(DaemonMsg::Done)
        }
        ClientMsg::Resize { id, cols, rows } => {
            send(daemon, id, Cmd::Resize(cols, rows));
            Ok(DaemonMsg::Done)
        }
        ClientMsg::Close { id } => {
            send(daemon, id, Cmd::Close);
            Ok(DaemonMsg::Done)
        }
        ClientMsg::Hook { session, event } => {
            if let Some((state, detail)) = hooks::state(&event) {
                let changed = daemon.borrow_mut().store.update(&session, |s| {
                    // Only a running session moves; a late hook can't revive an ended one. While it waits on you, a
                    // parallel tool starting doesn't hide the question; finishing, stopping or a new prompt do.
                    // ponytail: a late permission Notification after the answer can leave it waiting until the next event.
                    let starts_tool = event.get("hook_event_name").and_then(|e| e.as_str()) == Some("PreToolUse");
                    if s.terminal.is_some() && !(s.state == SessionState::NeedsYou && starts_tool) {
                        s.state = state;
                        s.detail = detail;
                    }
                });
                if let Some(session) = changed {
                    broadcast(daemon, DaemonMsg::SessionChanged { session });
                }
            }
            Ok(DaemonMsg::Done)
        }
        ClientMsg::WatchFiles { folder } => {
            let path = daemon.borrow().store.folder(folder).map(|f| PathBuf::from(&f.path)).ok_or(format!("no folder {folder}"))?;
            let mut d = daemon.borrow_mut();
            if !d.watches.contains_key(&folder) {
                let tx = d.changed.clone();
                let (root, ignored) = (path.clone(), files::gitignore(&path));
                let mut watcher = notify::recommended_watcher(move |e: notify::Result<notify::Event>| {
                    if e.is_ok_and(|e| files::matters(&root, &ignored, &e.paths)) {
                        let _ = tx.send(folder);
                    }
                })
                .map_err(|e| format!("can't watch {}: {e}", path.display()))?;
                notify::Watcher::watch(&mut watcher, &path, notify::RecursiveMode::Recursive).map_err(|e| format!("can't watch {}: {e}", path.display()))?;
                d.watches.insert(folder, Watch { _watcher: watcher, conns: HashMap::new() });
            }
            d.watches.get_mut(&folder).unwrap().conns.insert(conn, out.clone());
            drop(d);
            // The first listing goes out as an event too, so the reply needn't wait for the walk.
            let _ = daemon.borrow().changed.send(folder);
            Ok(DaemonMsg::Done)
        }
        ClientMsg::UnwatchFiles { folder } => {
            let mut d = daemon.borrow_mut();
            if let Some(w) = d.watches.get_mut(&folder) {
                w.conns.remove(&conn);
                if w.conns.is_empty() {
                    d.watches.remove(&folder);
                }
            }
            Ok(DaemonMsg::Done)
        }
        ClientMsg::Subscribe => {
            let mut d = daemon.borrow_mut();
            d.subscribers.insert(conn, out.clone());
            Ok(DaemonMsg::State { folders: d.store.folders.clone(), sessions: d.store.sessions.clone() })
        }
        ClientMsg::AddFolder { path } => {
            let folder = daemon.borrow_mut().store.add_folder(&path).map_err(|e| format!("{path}: {e}"))?;
            broadcast(daemon, DaemonMsg::FolderChanged { folder: folder.clone() });
            Ok(DaemonMsg::FolderChanged { folder })
        }
        ClientMsg::RemoveFolder { id } => {
            let ids: Vec<String> = daemon.borrow().store.sessions.iter().filter(|s| s.folder == id).map(|s| s.id.clone()).collect();
            for s in ids {
                delete_session(daemon, &s);
            }
            let removed = {
                let mut d = daemon.borrow_mut();
                d.watches.remove(&id);
                let before = d.store.folders.len();
                d.store.folders.retain(|f| f.id != id);
                d.store.save();
                before != d.store.folders.len()
            };
            if removed {
                broadcast(daemon, DaemonMsg::FolderRemoved { id });
            }
            Ok(DaemonMsg::Done)
        }
        ClientMsg::NewSession { folder, agent, title, prompt, cols, rows } => {
            if daemon.borrow().store.folder(folder).is_none() {
                return Err(format!("no folder {folder}"));
            }
            let prompt = prompt.map(|p| p.replace('\0', "")).filter(|p| !p.trim().is_empty());
            let title = title.map(|t| t.replace('\0', "")).filter(|t| !t.trim().is_empty()).or_else(|| prompt.as_deref().map(title_from));
            let id = daemon.borrow_mut().store.new_session(folder, agent, title).id;
            launch(daemon, &id, false, prompt.as_deref(), cols, rows, conn, out, attached)
        }
        ClientMsg::ResumeSession { id, cols, rows } => {
            let session = daemon.borrow().store.session(&id).cloned().ok_or(format!("no session {id}"))?;
            // A terminal whose process just exited may not be removed yet; then launch afresh.
            if session.terminal.is_some_and(|t| attach(daemon, t, conn, out, attached)) {
                return Ok(DaemonMsg::SessionChanged { session });
            }
            launch(daemon, &id, true, None, cols, rows, conn, out, attached)
        }
        ClientMsg::UpdateSession { id, title, archived } => {
            let session = daemon
                .borrow_mut()
                .store
                .update(&id, |s| {
                    if let Some(t) = title.filter(|t| !t.trim().is_empty()) {
                        s.title = t;
                    }
                    if let Some(a) = archived {
                        s.archived = a;
                    }
                });
            let Some(session) = session else {
                // Nothing changed: answer with it as it is.
                let s = daemon.borrow().store.session(&id).cloned();
                return s.map(|session| DaemonMsg::SessionChanged { session }).ok_or(format!("no session {id}"));
            };
            broadcast(daemon, DaemonMsg::SessionChanged { session: session.clone() });
            Ok(DaemonMsg::SessionChanged { session })
        }
        ClientMsg::EndSession { id } => {
            let terminal = daemon.borrow().store.session(&id).ok_or(format!("no session {id}"))?.terminal;
            if let Some(t) = terminal {
                send(daemon, t, Cmd::Close); // its exit marks the session ended
            }
            Ok(DaemonMsg::Done)
        }
        ClientMsg::DeleteSession { id } => {
            delete_session(daemon, &id);
            Ok(DaemonMsg::Done)
        }
    }
}

fn attach(daemon: &Shared, id: u32, conn: u64, out: &Out, attached: &mut HashSet<u32>) -> bool {
    let ok = send(daemon, id, Cmd::Attach(conn, out.clone()));
    if ok {
        attached.insert(id);
    }
    ok
}

/// Starts a PTY and its task. `session`: whose process it is, so its exit ends that session.
#[allow(clippy::too_many_arguments)]
fn start_terminal(
    daemon: &Shared,
    program: Option<String>,
    args: Vec<String>,
    cwd: Option<String>,
    cols: u16,
    rows: u16,
    env: Vec<(String, String)>,
    session: Option<String>,
) -> std::io::Result<u32> {
    let id = {
        let mut d = daemon.borrow_mut();
        d.next_term += 1;
        d.next_term
    };
    let term = Terminal::start(id, program, args, cwd, cols, rows, env)?;
    let (tx, rx) = mpsc::unbounded_channel();
    daemon.borrow_mut().terms.insert(id, tx);
    let d = daemon.clone();
    tokio::task::spawn_local(async move {
        term.run(rx).await;
        d.borrow_mut().terms.remove(&id);
        if let Some(s) = session {
            let changed = d.borrow_mut().store.update(&s, |s| {
                if s.terminal == Some(id) {
                    s.terminal = None;
                    s.state = SessionState::Ended;
                    s.detail = "Ended".into();
                }
            });
            if let Some(session) = changed {
                broadcast(&d, DaemonMsg::SessionChanged { session });
            }
        }
    });
    Ok(id)
}

/// Runs a session's agent in its folder, through the user's interactive login shell so their PATH and setup
/// apply (zsh reads `.zshrc`, where most people put PATH, only when interactive).
#[allow(clippy::too_many_arguments)]
fn launch(daemon: &Shared, id: &str, resume: bool, prompt: Option<&str>, cols: u16, rows: u16, conn: u64, out: &Out, attached: &mut HashSet<u32>) -> Result<DaemonMsg, String> {
    let (session, cwd, socket) = {
        let d = daemon.borrow();
        let s = d.store.session(id).cloned().ok_or(format!("no session {id}"))?;
        let cwd = d.store.folder(s.folder).map(|f| f.path.clone()).ok_or("the session's folder is gone")?;
        (s, cwd, d.socket.to_string_lossy().into_owned())
    };
    let (program, args) = match agent_command(&session, resume, prompt) {
        None => (None, vec![]),
        Some(cmd) => (Some(login_shell()), vec!["-l".into(), "-i".into(), "-c".into(), cmd]),
    };
    let mut env = vec![("LOOM_SESSION".into(), session.id.clone()), ("LOOM_SOCKET".into(), socket)];
    if let Some(p) = prompt {
        env.push(("LOOM_PROMPT".into(), p.to_string()));
    }
    if session.agent == Agent::Claude {
        let loomd = std::env::current_exe().map_err(|e| format!("can't find loomd: {e}"))?;
        env.push(("LOOM_SETTINGS".into(), hooks::settings(&loomd)));
    }
    let started = start_terminal(daemon, program, args, Some(cwd), cols, rows, env, Some(session.id.clone()));
    let session = daemon
        .borrow_mut()
        .store
        .update(id, |s| match &started {
            Ok(t) => {
                s.terminal = Some(*t);
                // Claude reports through hooks; a shell and Codex (no hooks yet) are simply ready.
                s.state = if s.agent == Agent::Claude { SessionState::Starting } else { SessionState::Idle };
                s.detail.clear();
            }
            Err(e) => {
                s.state = SessionState::Ended;
                s.detail = format!("Couldn’t start: {e}");
            }
        })
        .ok_or("session vanished")?;
    broadcast(daemon, DaemonMsg::SessionChanged { session: session.clone() });
    if session.state == SessionState::Starting {
        // No hook yet after a while: Claude is asking something in the terminal (trusting the folder, signing in)
        // or hooks are off. Either way it's waiting on you.
        let (d, id, t) = (daemon.clone(), session.id.clone(), session.terminal);
        tokio::task::spawn_local(async move {
            tokio::time::sleep(std::time::Duration::from_secs(8)).await;
            let changed = d.borrow_mut().store.update(&id, |s| {
                if s.state == SessionState::Starting && s.terminal == t {
                    s.state = SessionState::NeedsYou;
                    s.detail = "Waiting in the terminal".into();
                }
            });
            if let Some(session) = changed {
                broadcast(&d, DaemonMsg::SessionChanged { session });
            }
        });
    }
    let t = started.map_err(|e| format!("could not start {}: {e}", session.title))?;
    attach(daemon, t, conn, out, attached);
    Ok(DaemonMsg::SessionChanged { session })
}

/// The command line for an agent session, or None for a plain login shell.
/// ponytail: Codex resume reopens the newest session; `codex resume <id>` once Loom records Codex's own id.
fn agent_command(s: &Session, resume: bool, prompt: Option<&str>) -> Option<String> {
    // The prompt rides in $LOOM_PROMPT, so no shell (sh, zsh, fish) parses its text.
    let prompt = if prompt.is_some() { " -- \"$LOOM_PROMPT\"" } else { "" };
    match (s.agent, resume) {
        (Agent::Shell, _) => None,
        (Agent::Claude, false) => Some(format!("exec claude --settings \"$LOOM_SETTINGS\" --session-id {}{prompt}", s.id)),
        (Agent::Claude, true) => Some(format!("exec claude --settings \"$LOOM_SETTINGS\" --resume {}", s.id)),
        (Agent::Codex, false) => Some(format!("exec codex{prompt}")),
        (Agent::Codex, true) => Some("exec codex resume --last".into()),
    }
}

/// A session title from a prompt: its first line, cut at a word near 60 characters.
fn title_from(prompt: &str) -> String {
    let line = prompt.trim().lines().next().unwrap_or("").trim();
    if line.chars().count() <= 60 {
        return line.to_string();
    }
    let cut: String = line.chars().take(60).collect();
    format!("{}…", cut.rsplit_once(' ').map_or(cut.as_str(), |(a, _)| a))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prompts_travel_in_the_environment_and_name_the_session() {
        let s = store::Store::load(std::env::temp_dir().join("never-saved.json")).new_session(1, Agent::Claude, None);
        assert_eq!(agent_command(&s, false, Some("it's $HOME")).unwrap(), format!("exec claude --settings \"$LOOM_SETTINGS\" --session-id {} -- \"$LOOM_PROMPT\"", s.id));
        assert_eq!(agent_command(&s, true, None).unwrap(), format!("exec claude --settings \"$LOOM_SETTINGS\" --resume {}", s.id));
        assert_eq!(title_from("  Fix the login bug\nmore detail"), "Fix the login bug");
        let long = "Add a dark mode toggle to the Settings page using the existing theme tokens please";
        assert_eq!(title_from(long), "Add a dark mode toggle to the Settings page using the…");
    }
}

fn login_shell() -> String {
    std::env::var("SHELL").ok().filter(|s| !s.is_empty()).unwrap_or_else(|| "/bin/zsh".into())
}

fn delete_session(daemon: &Shared, id: &str) {
    let terminal = {
        let mut d = daemon.borrow_mut();
        let Some(pos) = d.store.sessions.iter().position(|s| s.id == id) else { return };
        let s = d.store.sessions.remove(pos);
        d.store.save();
        s.terminal
    };
    if let Some(t) = terminal {
        send(daemon, t, Cmd::Close);
    }
    broadcast(daemon, DaemonMsg::SessionRemoved { id: id.to_string() });
}

/// Tells every subscriber. A subscriber whose queue is full gets a fresh full `State` as soon as it has room,
/// so it never misses a change (it replaces its whole picture).
fn broadcast(daemon: &Shared, msg: DaemonMsg) {
    let frame = reply(None, msg);
    let subs: Vec<(u64, Out)> = daemon.borrow().subscribers.iter().map(|(c, o)| (*c, o.clone())).collect();
    for (_, out) in subs {
        if out.try_send(frame.clone()).is_err() {
            let d = daemon.clone();
            tokio::task::spawn_local(async move {
                let state = {
                    let d = d.borrow();
                    DaemonMsg::State { folders: d.store.folders.clone(), sessions: d.store.sessions.clone() }
                };
                let _ = out.send(reply(None, state)).await;
            });
        }
    }
}

/// Relists folders that changed and sends the result to their watchers. Changes arriving within 150 ms of each
/// other become one listing (a build or a checkout touches thousands of files).
async fn relist_changed(mut changes: mpsc::UnboundedReceiver<u32>, daemon: Shared) {
    while let Some(first) = changes.recv().await {
        tokio::time::sleep(std::time::Duration::from_millis(150)).await;
        let mut folders = HashSet::from([first]);
        for _ in 0..10_000 {
            let Ok(f) = changes.try_recv() else { break };
            folders.insert(f);
        }
        for folder in folders {
            let Some(path) = daemon.borrow().watches.contains_key(&folder).then(|| daemon.borrow().store.folder(folder).map(|f| PathBuf::from(&f.path))).flatten() else { continue };
            let Ok(l) = tokio::task::spawn_blocking(move || files::list(&path)).await else { continue };
            let frame = reply(None, DaemonMsg::Files { folder, branch: l.branch, files: l.files, truncated: l.truncated });
            let outs: Vec<Out> = daemon.borrow().watches.get(&folder).map(|w| w.conns.values().cloned().collect()).unwrap_or_default();
            for out in outs {
                // Queued behind the connection's screens; never dropped, or the panel would stay stale.
                let frame = frame.clone();
                tokio::task::spawn_local(async move {
                    let _ = out.send(frame).await;
                });
            }
        }
    }
}

fn send(daemon: &Shared, id: u32, cmd: Cmd) -> bool {
    daemon.borrow().terms.get(&id).is_some_and(|t| t.send(cmd).is_ok())
}

fn reply(req: Option<u32>, msg: DaemonMsg) -> Vec<u8> {
    loom_proto::control(&Reply { req, msg })
}

fn error(message: &str) -> Vec<u8> {
    reply(None, DaemonMsg::Error { message: message.to_string() })
}
