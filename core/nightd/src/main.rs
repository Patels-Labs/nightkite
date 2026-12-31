// SPDX-License-Identifier: Apache-2.0
//! nightd: Nightkite's daemon. Owns terminals (and later agents) so they outlive any window.
//! Usage: nightd [--socket PATH] | nightd --self-test

mod agents;
mod chat;
mod files;
mod github;
mod handover;
mod highlight;
mod history;
mod hooks;
mod limits;
mod relay;
mod search;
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

use chat::Chat;
use night_proto::{Agent, ClientMsg, DaemonMsg, Reply, Request, Session, SessionState, KIND_CONTROL, KIND_INPUT, PROTOCOL_VERSION};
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
    /// Chat sessions' conversations, by session id.
    chats: HashMap<String, Chat>,
    /// Running chat processes, numbered with the terminals (a session's `terminal` names either).
    procs: HashMap<u32, Proc>,
    /// Sessions to start again, in their other view, once their process has ended.
    relaunch: HashSet<String>,
    /// Sessions switched to their terminal to sign in: Claude's /login is typed there once it's up.
    login: HashSet<String>,
    /// Files agents edited (absolute path) → the sessions that did, first to last. Dropped once git no longer shows
    /// the file changed (committed or reverted).
    /// ponytail: in memory, so a daemon restart forgets who changed what; save it with the store if that bites.
    edits: HashMap<PathBuf, Edit>,
    /// Prompts each terminal session's agent has taken (its UserPromptSubmit hooks), so a check that outlives a
    /// turn can tell.
    turns: HashMap<String, u64>,
    /// When a key went to a terminal session that was waiting on you: its answer. A permission Notification that
    /// arrives just after is late (the question is already answered), so it doesn't put the session back to waiting.
    answered: HashMap<String, std::time::Instant>,
    /// The socket's lock and listener, for a handover.
    lock_fd: i32,
    /// Handing over to a new daemon: new clients are turned away (they retry and reach the new one).
    handing_over: bool,
    listener_fd: i32,
    relay: relay::Relay,
    /// Where each ACP agent's program was found on the PATH (None: not there), once looked for.
    agents_found: HashMap<String, Option<String>>,
    /// Looking for them now (one login shell at a time), and whether to look again after (the list changed).
    finding_agents: bool,
    /// Where GitHub's `gh` is, once found.
    gh: Option<github::Gh>,
    /// The files of pull requests someone has open, by the commit and base they were read at: their diffs come with them.
    pulls: HashMap<(github::Repo, u32), (String, Rc<github::Files>)>,
    /// What each kind of chat agent offers ("claude", or an ACP agent's id), from its last chat or a quick look.
    offers: HashMap<String, night_proto::ChatInfo>,
    /// A quick look at what Claude offers was made (once per daemon: a failed one isn't tried again). Its answer is
    /// saved (`offers_file`), so the next daemon's chats have their controls at once, and checked again each time.
    probing: bool,
    /// The model picked for a session, for each start until Claude has saved its conversation (then Claude knows it).
    picks: HashMap<String, String>,
    /// Claude has said what it offers since this daemon started.
    probed: bool,
    find_again: bool,
}

struct Proc {
    /// Lines for its stdin.
    input: mpsc::UnboundedSender<String>,
    kill: Rc<tokio::sync::Notify>,
}

struct Watch {
    /// Set once it's watching: starting one can block (macOS may be asking whether nightd may read the folder).
    _watcher: Option<notify::RecommendedWatcher>,
    /// Which start this entry belongs to, so a slow start that outlived an unwatch can't land in a newer entry.
    generation: u64,
    conns: HashMap<u64, Out>,
}
type Shared = Rc<RefCell<Daemon>>;

/// Claude's last answer to what it offers, beside the socket. Only a cache: unreadable is the same as missing.
fn offers_file(socket: &Path) -> PathBuf {
    socket.with_extension("offers.json")
}

impl Daemon {
    /// `adopted`: terminals a daemon before this one handed over, whose sessions carry on.
    fn new(socket: &Path, changed: mpsc::UnboundedSender<u32>, adopted: &HashSet<u32>) -> Daemon {
        Daemon {
            agents_found: HashMap::new(),
            finding_agents: false,
            offers: std::fs::read(offers_file(socket)).ok().and_then(|b| serde_json::from_slice(&b).ok()).map(|o| ("claude".into(), o)).into_iter().collect(),
            probing: false,
            picks: HashMap::new(),
            probed: false,
            find_again: false,
            watches: HashMap::new(),
            changed,
            socket: socket.to_path_buf(),
            terms: HashMap::new(),
            next_term: adopted.iter().copied().max().unwrap_or(0),
            next_conn: 0,
            store: Store::load_keeping(socket.with_extension("json"), adopted),
            subscribers: HashMap::new(),
            chats: HashMap::new(),
            procs: HashMap::new(),
            relaunch: HashSet::new(),
            login: HashSet::new(),
            gh: std::env::var("NIGHTKITE_GH").ok().map(|path| github::Gh { path, shell: login_shell() }),
            pulls: HashMap::new(),
            edits: HashMap::new(),
            turns: HashMap::new(),
            answered: HashMap::new(),
            lock_fd: -1,
            handing_over: false,
            listener_fd: -1,
            relay: relay::Relay::load(socket.with_extension("relay.json")),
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
    if args.get(1).is_some_and(|a| a == "highlight") {
        return highlight::run();
    }
    if args.get(1).is_some_and(|a| a == "statusline") {
        return limits::statusline();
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
    match serve(&socket, args.iter().any(|a| a == "--takeover")) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => fail(&format!("{}: {e}", socket.display())),
    }
}

fn fail(msg: &str) -> ExitCode {
    eprintln!("nightd: {msg}");
    ExitCode::FAILURE
}

fn default_socket() -> PathBuf {
    let home = std::env::var_os("HOME").unwrap_or_default();
    Path::new(&home).join("Library/Application Support/Nightkite/nightd.sock")
}

/// `takeover`: a daemon already on `socket` hands over its terminals (or, one too old to, is stopped) and this one
/// carries on in its place. Without it, a running daemon wins and this one exits.
fn serve(socket: &Path, takeover: bool) -> std::io::Result<()> {
    let dir = socket.parent().unwrap_or(Path::new("."));
    fs::create_dir_all(dir)?;
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    let locked = |f: &File| unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0;

    // One daemon per socket. The lock, not a probe, decides: unlinking a live daemon's socket would orphan its agents.
    let mut lock = File::create(socket.with_extension("lock"))?;
    let mut taken = None;
    if !locked(&lock) {
        if !takeover {
            eprintln!("nightd: already running on {}", socket.display());
            return Ok(());
        }
        match handover::take(socket) {
            Ok(Some(t)) => taken = Some(t),
            // It knows handovers but this one failed: it carries on with its terminals, and this daemon goes.
            Err(e) => return Err(std::io::Error::other(format!("handover failed: {e}"))),
            Ok(None) => {
                eprintln!("nightd: the daemon there can't hand over; stopping it");
                handover::stop(socket);
                if !(0..150).any(|_| locked(&lock) || { std::thread::sleep(std::time::Duration::from_millis(20)); false }) {
                    return Err(std::io::Error::other("the daemon there didn't stop"));
                }
            }
        }
    }
    unsafe { libc::umask(0o077) };
    // The old daemon's listener, already bound (clients queue on it through the switch), and its lock, held.
    let listener = match &mut taken {
        Some(t) => {
            lock = File::from(t.lock.try_clone()?);
            std::os::unix::net::UnixListener::from(t.listener.try_clone()?)
        }
        None => {
            let _ = fs::remove_file(socket);
            let l = std::os::unix::net::UnixListener::bind(socket)?;
            fs::set_permissions(socket, fs::Permissions::from_mode(0o600))?;
            l
        }
    };
    listener.set_nonblocking(true)?;
    let adopted: HashSet<u32> = taken.iter().flat_map(|t| t.terminals.iter().map(|(h, _)| h.id)).collect();

    let rt = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
    let local = tokio::task::LocalSet::new();
    local.block_on(&rt, async {
        let (lock_fd, listener_fd) = (lock.as_raw_fd(), listener.as_raw_fd());
        let listener = UnixListener::from_std(listener)?;
        eprintln!("nightd {} (protocol {PROTOCOL_VERSION}) listening on {}", env!("CARGO_PKG_VERSION"), socket.display());
        let (changed, changes) = mpsc::unbounded_channel();
        let daemon: Shared = Rc::new(RefCell::new(Daemon::new(socket, changed, &adopted)));
        {
            let mut d = daemon.borrow_mut();
            (d.lock_fd, d.listener_fd) = (lock_fd, listener_fd);
        }
        if let Some(mut t) = taken {
            for (h, fd) in std::mem::take(&mut t.terminals) {
                let session = daemon.borrow().store.sessions.iter().find(|s| s.terminal == Some(h.id)).map(|s| s.id.clone());
                run_terminal(&daemon, h.id, Terminal::adopt(h.id, fd, h.pid, &h.restore), session);
            }
            eprintln!("nightd: took over {} terminals", adopted.len());
            t.ack();
        }
        // After a handover's ack: the old daemon frees Relay's port as it exits.
        relay::start(&daemon);
        tokio::task::spawn_local(relist_changed(changes, daemon.clone()));
        tokio::task::spawn_local(archive_quiet(daemon.clone()));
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
    // A Relay device rather than the app: it may ask only some things (relay::allowed).
    let device = daemon.borrow().relay.live.contains_key(&conn);
    // When a device's typing was last refused, so it's told why at most every few seconds.
    let mut refused_input: Option<std::time::Instant> = None;
    'conn: loop {
        let n = match rd.read(&mut chunk).await {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        buf.extend_from_slice(&chunk[..n]);
        loop {
            let (frame, used) = match night_proto::decode_frame(&buf) {
                Ok(Some(f)) => f,
                Ok(None) => break,
                Err(e) => {
                    let _ = out.send(error(&format!("bad frame: {e:?}"))).await;
                    break 'conn;
                }
            };
            buf.drain(..used);
            match frame.kind {
                KIND_CONTROL if !hello && !device && frame.payload == handover::MAGIC => {
                    let sock = rd.as_ref().as_raw_fd();
                    handover::give(&daemon, sock, &mut rd).await;
                    break 'conn;
                }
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
                            ClientMsg::Hello { .. } if daemon.borrow().handing_over => {
                                let _ = out.send(error("handing over to a new nightd; try again")).await;
                                break 'conn;
                            }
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
                    // Read first: a borrow in the condition would last through the send below, and a device that
                    // doesn't read its replies could hold it there while something else needs to change the state.
                    let answer = daemon.borrow().relay.answer;
                    if device && let Err(message) = relay::allowed(&msg, answer) {
                        let _ = out.send(reply(req, DaemonMsg::Error { message })).await;
                        continue;
                    }
                    // Nor bring a shell back, for the same reason as starting one (`allowed`).
                    let shell = matches!(&msg, ClientMsg::ResumeSession { id, .. } if daemon.borrow().store.session(id).is_some_and(|s| s.agent == Agent::Shell));
                    if device && shell {
                        let _ = out.send(reply(req, DaemonMsg::Error { message: "devices can start agents, not shells".into() })).await;
                        continue;
                    }
                    let answer = handle(msg, conn, &out, &daemon, &mut attached);
                    let _ = out.send(reply(req, answer.unwrap_or_else(|message| DaemonMsg::Error { message }))).await;
                }
                KIND_INPUT if hello && (!device || daemon.borrow().relay.answer) => {
                    interrupt_check(&daemon, frame.channel, &frame.payload);
                    note_answer(&daemon, frame.channel, &frame.payload);
                    send(&daemon, frame.channel, Cmd::Input(frame.payload));
                }
                // A device typing while control is off: say why, rather than dropping it silently (not for every key).
                KIND_INPUT if hello && refused_input.is_none_or(|t| t.elapsed() > std::time::Duration::from_secs(3)) => {
                    refused_input = Some(std::time::Instant::now());
                    let _ = out.try_send(reply(None, DaemonMsg::Error { message: "typing from devices is turned off on the Mac (Settings › Relay › Let devices control agents)".into() }));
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
    for c in d.chats.values_mut() {
        c.unfollow(conn);
    }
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
        ClientMsg::Scroll { id, lines } => {
            send(daemon, id, Cmd::Scroll(lines));
            Ok(DaemonMsg::Done)
        }
        ClientMsg::Close { id } => {
            send(daemon, id, Cmd::Close);
            Ok(DaemonMsg::Done)
        }
        ClientMsg::Peek { id } => {
            // A terminal that just ended has nothing to show: not an error, the tile is about to say it ended.
            send(daemon, id, Cmd::Peek(out.clone()));
            Ok(DaemonMsg::Done)
        }
        ClientMsg::Search { query, archived } => {
            let query: String = query.chars().take(search::MAX_QUERY).collect();  // the hits echo it: keep frames small
            let docs: Vec<search::Doc> = {
                let d = daemon.borrow();
                let mut sessions: Vec<&Session> = d.store.sessions.iter().filter(|s| archived.is_none_or(|a| s.archived == a)).collect();
                sessions.sort_by(|a, b| b.active.cmp(&a.active));
                sessions
                    .into_iter()
                    .map(|s| search::Doc {
                        session: s.id.clone(),
                        title: s.title.clone(),
                        transcript: (s.agent == Agent::Claude).then(|| d.store.folder(s.folder).map(|f| chat::transcript(&f.path, &s.id))).flatten(),
                    })
                    .collect()
            };
            let out = out.clone();
            let generation = search::begin();
            tokio::task::spawn_local(async move {
                let q = query.clone();
                let hits = tokio::task::spawn_blocking(move || search::run(&q, docs, generation)).await.unwrap_or_default();
                if let Some(hits) = hits {
                    let _ = out.send(reply(None, DaemonMsg::Found { query, archived, hits })).await;
                }
            });
            Ok(DaemonMsg::Done)
        }
        ClientMsg::Hook { session, event } => {
            if event.get("hook_event_name").and_then(|e| e.as_str()) == Some("PostToolUse") {
                if let Some(path) = hooks::edited(event["tool_name"].as_str().unwrap_or(""), &event["tool_input"]) {
                    edited(daemon, &session, &path);
                }
            }
            if event.get("hook_event_name").and_then(|e| e.as_str()) == Some("UserPromptSubmit") {
                *daemon.borrow_mut().turns.entry(session.clone()).or_default() += 1;
            }
            if let Some((state, detail)) = hooks::state(&event) {
                let detail = shown(daemon, &session, detail);
                let answered = daemon.borrow().answered.get(&session).copied();
                let changed = daemon.borrow_mut().store.update(&session, |s| {
                    // Only a running session moves; a late hook can't revive an ended one. While it waits on you, a
                    // parallel tool starting doesn't hide the question; finishing, stopping or a new prompt do.
                    let starts_tool = event.get("hook_event_name").and_then(|e| e.as_str()) == Some("PreToolUse");
                    let late = event.get("hook_event_name").and_then(|e| e.as_str()) == Some("Notification") && state == SessionState::NeedsYou
                        && answered.is_some_and(|t| t.elapsed() < std::time::Duration::from_secs(1));
                    // A chat reports through its own output; a hook would be from the terminal it replaced.
                    if s.terminal.is_some() && !s.chat && !(s.state == SessionState::NeedsYou && starts_tool) && !late {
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
                d.watches.insert(folder, Watch { _watcher: None, generation: 0, conns: HashMap::new() });
                drop(d);
                arm(daemon, folder, path);
                d = daemon.borrow_mut();
            }
            d.watches.get_mut(&folder).unwrap().conns.insert(conn, out.clone());
            drop(d);
            // The first listing goes out as an event too, so the reply needn't wait for the walk.
            let _ = daemon.borrow().changed.send(folder);
            Ok(DaemonMsg::Done)
        }
        ClientMsg::Diff { folder, path } => {
            let p = path.clone();
            read_git(daemon, folder, out, move |root| root.and_then(|r| files::diff(&r, &p)), move |r| diffed(folder, path, None, r));
            Ok(DaemonMsg::Done)
        }
        ClientMsg::CommitDiff { folder, hash, path, old } => {
            let (h, p) = (hash.clone(), path.clone());
            read_git(daemon, folder, out, move |root| root.and_then(|r| history::diff(&r, &h, &p, old.as_deref())), move |r| diffed(folder, path, Some(hash), r));
            Ok(DaemonMsg::Done)
        }
        ClientMsg::Log { folder, tips } => {
            read_git(daemon, folder, out, move |root| root.and_then(|r| history::log(&r, tips.as_deref())), move |r| match r {
                Ok(l) => DaemonMsg::Logged { folder, tips: l.tips, commits: l.commits, more: l.more, github: l.github, problem: None },
                Err(e) => DaemonMsg::Logged { folder, tips: String::new(), commits: Some(vec![]), more: false, github: None, problem: Some(e) },
            });
            Ok(DaemonMsg::Done)
        }
        ClientMsg::Commit { folder, hash } => {
            let h = hash.clone();
            read_git(daemon, folder, out, move |root| root.and_then(|r| history::commit(&r, &h)), move |r| match r {
                Ok(c) => DaemonMsg::Committed { folder, hash, body: c.body, files: c.files, truncated: c.truncated, problem: None },
                Err(e) => DaemonMsg::Committed { folder, hash, body: String::new(), files: vec![], truncated: false, problem: Some(e) },
            });
            Ok(DaemonMsg::Done)
        }
        ClientMsg::Pulls { folder } => {
            ask_github(daemon, folder, out, async move |gh, repo, _| Ok((repo.page(), github::list(&gh, &repo, store::now()).await?)), move |r| match r {
                Ok((github, l)) => DaemonMsg::PullList { folder, github, me: l.me, open: l.open, pulls: l.pulls, need: None, problem: None },
                Err(p) => DaemonMsg::PullList { folder, github: String::new(), me: String::new(), open: 0, pulls: vec![], need: p.need, problem: Some(p.text) },
            });
            Ok(DaemonMsg::Done)
        }
        ClientMsg::Pull { folder, number } => {
            let first = out.clone();
            ask_github(daemon, folder, out, async move |gh, repo, daemon| {
                let github = repo.page();
                let (me, d) = github::read(&gh, &repo, number).await?;
                let (hash, base) = (d.hash.clone(), d.pull.base.clone());
                // The files take as long again: what's said shows meanwhile, and still does if they can't be read.
                let _ = first.send(reply(None, DaemonMsg::PullRead { folder, number, me, github, pull: Some(Box::new(d)), need: None, problem: None })).await;
                let files = pull_files(&daemon, &gh, repo, number, &hash, Some(&base)).await;
                Ok((hash, files))
            }, move |r| match r {
                Ok((hash, Ok(f))) => DaemonMsg::PullFiles { folder, number, hash, files: f.list.clone(), truncated: f.truncated, problem: None },
                Ok((hash, Err(p))) => DaemonMsg::PullFiles { folder, number, hash, files: vec![], truncated: false, problem: Some(p.text) },
                Err(p) => DaemonMsg::PullRead { folder, number, me: String::new(), github: String::new(), pull: None, need: p.need, problem: Some(p.text) },
            });
            Ok(DaemonMsg::Done)
        }
        ClientMsg::PullDiff { folder, number, hash, path } => {
            let (h, p) = (hash.clone(), path.clone());
            ask_github(daemon, folder, out, async move |gh, repo, daemon| Ok(pull_files(&daemon, &gh, repo, number, &h, None).await?.diff(&p)),
                       move |r| diffed(folder, path, Some(hash), r.map_err(|p| p.text)));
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
            let (prefs, limits, out) = (reply(None, d.store.prefs()), reply(None, d.store.limits()), out.clone());
            let relay = (!d.relay.live.contains_key(&conn)).then(|| reply(None, d.relay.status()));
            let agents = reply(None, DaemonMsg::Agents { agents: agents::all(&d.store.acp_agents, &d.agents_found) });
            let look = d.agents_found.is_empty() && !d.finding_agents;
            tokio::task::spawn_local(async move {
                let _ = out.send(prefs).await;
                let _ = out.send(limits).await;
                let _ = out.send(agents).await;
                if let Some(relay) = relay {
                    let _ = out.send(relay).await;
                }
            });
            let state = DaemonMsg::State { folders: d.store.folders.clone(), sessions: d.store.sessions.clone() };
            drop(d);
            if look {
                find_agents(daemon);
            }
            Ok(state)
        }
        ClientMsg::SetNewMode { mode } => {
            if !mode.is_empty() && chat::mode_flag(&mode).is_empty() {
                return Err(format!("no such permission mode: {mode}"));
            }
            {
                let mut d = daemon.borrow_mut();
                d.store.new_mode = mode;
                d.store.save();
            }
            let prefs = daemon.borrow().store.prefs();
            broadcast(daemon, prefs);
            Ok(DaemonMsg::Done)
        }
        ClientMsg::SetArchiveAfter { days } => {
            {
                let mut d = daemon.borrow_mut();
                d.store.archive_after = days;
                d.store.save();
            }
            let prefs = daemon.borrow().store.prefs();
            broadcast(daemon, prefs);
            archive_now(daemon);
            Ok(DaemonMsg::Done)
        }
        ClientMsg::FindAgents => {
            find_agents(daemon);
            let d = daemon.borrow();
            Ok(DaemonMsg::Agents { agents: agents::all(&d.store.acp_agents, &d.agents_found) })
        }
        ClientMsg::FindModels => {
            probe_claude(daemon);
            Ok(models(&daemon.borrow()))
        }
        ClientMsg::AddAgent { name, command } => {
            {
                let mut d = daemon.borrow_mut();
                // An id a session still names isn't reused for a different agent.
                let used: Vec<String> = d.store.sessions.iter().filter_map(|s| s.acp.clone()).collect();
                let a = agents::custom(&name, &command, &d.store.acp_agents, &used)?;
                d.store.acp_agents.push(a);
                d.store.save();
            }
            find_agents(daemon);
            let d = daemon.borrow();
            Ok(DaemonMsg::Agents { agents: agents::all(&d.store.acp_agents, &d.agents_found) })
        }
        ClientMsg::RemoveAgent { id } => {
            let agents = {
                let mut d = daemon.borrow_mut();
                let before = d.store.acp_agents.len();
                d.store.acp_agents.retain(|a| a.id != id);
                if d.store.acp_agents.len() == before {
                    return Err("that agent isn’t one you added".into());
                }
                d.store.save();
                DaemonMsg::Agents { agents: agents::all(&d.store.acp_agents, &d.agents_found) }
            };
            broadcast(daemon, agents.clone());
            Ok(agents)
        }
        ClientMsg::SetAgentPath { agent, path } => {
            let prefs = {
                let mut d = daemon.borrow_mut();
                match path.filter(|p| !p.is_empty()) {
                    Some(p) => d.store.agent_paths.insert(agent, p),
                    None => d.store.agent_paths.remove(&agent),
                };
                d.store.save();
                d.store.prefs()
            };
            broadcast(daemon, prefs);
            Ok(DaemonMsg::Done)
        }
        ClientMsg::MoveFolder { id, path } => {
            let old = daemon.borrow().store.folder(id).map(|f| f.path.clone());
            let folder = daemon.borrow_mut().store.move_folder(id, &path).map_err(|e| format!("{path}: {e}"))?;
            // Claude keeps conversations by folder path: copy them over, so Resume picks them up at the new place.
            // ponytail: Codex's `resume --last` is per folder too; it starts fresh after a move.
            if let Some(old) = old {
                let ids: Vec<String> = daemon.borrow().store.sessions.iter().filter(|s| s.folder == id && s.agent == Agent::Claude).map(|s| s.id.clone()).collect();
                for s in ids {
                    let (from, to) = (chat::transcript(&old, &s), chat::transcript(&folder.path, &s));
                    if from.exists() && !to.exists() {
                        let _ = to.parent().map(std::fs::create_dir_all);
                        let _ = std::fs::copy(&from, &to);
                    }
                }
            }
            broadcast(daemon, DaemonMsg::FolderChanged { folder: folder.clone() });
            // Whoever watches it now follows the new place.
            if daemon.borrow().watches.contains_key(&id) {
                arm(daemon, id, PathBuf::from(&folder.path));
                let _ = daemon.borrow().changed.send(id);
            }
            Ok(DaemonMsg::FolderChanged { folder })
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
        ClientMsg::NewSession { folder, agent, title, prompt, chat, acp, model, cols, rows } => {
            let Some(path) = daemon.borrow().store.folder(folder).map(|f| PathBuf::from(&f.path)) else {
                return Err(format!("no folder {folder}"));
            };
            // An ACP agent is one already set up here (a device can't name a command of its own), and always a chat.
            let acp = match agent {
                Agent::Acp => {
                    let id = acp.ok_or("which agent?")?;
                    let a = agents::find(&daemon.borrow().store.acp_agents, &id).ok_or(format!("no agent “{id}”"))?;
                    Some((a.id, a.name))
                }
                _ => None,
            };
            // Where Claude hasn't been trusted yet, the terminal asks first (print mode wouldn't).
            let chat = agent == Agent::Acp || (chat && agent == Agent::Claude && chat::trusted(&path));
            let model = model.filter(|m| agent == Agent::Claude && !m.is_empty());
            let offers = daemon.borrow().offers.get("claude").cloned().unwrap_or_default();
            if model.as_ref().is_some_and(|m| m.contains('\0') || (!offers.models.is_empty() && !offers.models.iter().any(|c| &c.id == m))) {
                return Err("Claude doesn’t offer that model".into());
            }
            let prompt = prompt.map(|p| p.replace('\0', "")).filter(|p| !p.trim().is_empty());
            let title = title.map(|t| t.replace('\0', "")).filter(|t| !t.trim().is_empty()).or_else(|| prompt.as_deref().map(title_from));
            let id = daemon.borrow_mut().store.new_session(folder, agent, title, acp).id;
            daemon.borrow_mut().store.update(&id, |s| s.chat = chat);
            if let Some(m) = model {
                daemon.borrow_mut().picks.insert(id.clone(), m);
            }
            let started = launch(daemon, &id, false, prompt.as_deref(), cols, rows, Some((conn, out, attached)));
            // It never ran: New Agent shows why, and no dead session is left behind for each try.
            if started.is_err() {
                delete_session(daemon, &id);
            }
            started
        }
        ClientMsg::ResumeSession { id, cols, rows } => {
            let session = daemon.borrow().store.session(&id).cloned().ok_or(format!("no session {id}"))?;
            if let Some(t) = session.terminal {
                let is_chat = daemon.borrow().procs.contains_key(&t);
                if (is_chat && session.chat) || (!is_chat && attach(daemon, t, conn, out, attached)) {
                    return Ok(DaemonMsg::SessionChanged { session });
                }
                if is_chat || daemon.borrow().relaunch.contains(&id) {
                    return Err(format!("{} is switching views. Try again in a moment.", session.title));
                }
                // Otherwise its terminal has just exited and isn't removed yet: launch afresh.
            }
            launch(daemon, &id, true, None, cols, rows, Some((conn, out, attached)))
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
                        if s.archived && !a {
                            s.active = store::now();  // restored: not straight back into the archive
                        }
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
            daemon.borrow_mut().relaunch.remove(&id); // ended means ended, even mid-switch
            daemon.borrow_mut().login.remove(&id);
            if let Some(t) = terminal {
                close(daemon, t); // its exit marks the session ended
            }
            Ok(DaemonMsg::Done)
        }
        ClientMsg::ChatAttach { session } => {
            let s = daemon.borrow().store.session(&session).cloned().ok_or(format!("no session {session}"))?;
            // First look since this daemon started: what came before is in Claude's transcript.
            // ponytail: read on the event loop (capped at 16 MB). Moving it off needs every path that creates a chat
            // (a model picked, a message sent) to wait for the load, or the history is lost; only if it shows in latency.
            if s.agent == Agent::Claude && !daemon.borrow().chats.contains_key(&session) {
                let cwd = daemon.borrow().store.folder(s.folder).map(|f| f.path.clone()).unwrap_or_default();
                daemon.borrow_mut().chats.insert(session.clone(), Chat::from_transcript(&chat::transcript(&cwd, &session)));
            }
            attach_chat(daemon, &session, &s, conn, out);
            Ok(DaemonMsg::Done)
        }
        ClientMsg::ChatDetach { session } => {
            if let Some(c) = daemon.borrow_mut().chats.get_mut(&session) {
                c.unfollow(conn);
            }
            Ok(DaemonMsg::Done)
        }
        ClientMsg::ChatSend { session, text, images } => {
            let text = text.replace('\0', "");
            if text.trim().is_empty() {
                return Err("nothing to send".into());
            }
            // A message is one frame (1 MB), so its images share well under that; each must really be the image it says.
            if images.len() > 10 || images.iter().map(|i| i.data.len() + i.preview.len()).sum::<usize>() > 900_000 {
                return Err("Those images are too big to send together. Send fewer, or smaller ones.".into());
            }
            if images.iter().any(|i| !image_ok(&i.media_type, &i.data) || i.preview.len() > 40_000 || (!i.preview.is_empty() && !image_ok("image/jpeg", &i.preview) && !image_ok("image/png", &i.preview))) {
                return Err("Images go as PNG, JPEG, GIF or WebP.".into());
            }
            let s = daemon.borrow().store.session(&session).cloned().ok_or(format!("no session {session}"))?;
            if !s.chat {
                return Err(format!("{} isn’t a chat", s.title));
            }
            let Some(p) = running(daemon, &s) else {
                if s.terminal.is_some() || daemon.borrow().relaunch.contains(&session) {
                    return Err(format!("{} is switching views. Try again in a moment.", s.title));
                }
                // Ended: start it again with this as its next message.
                daemon.borrow_mut().chats.entry(session.clone()).or_default().next_images = images;
                let started = launch(daemon, &session, true, Some(&text), 100, 30, None);
                if started.is_err()
                    && let Some(c) = daemon.borrow_mut().chats.get_mut(&session)
                {
                    c.next_images.clear(); // not for a later, unrelated start
                }
                return started;
            };
            let name = daemon.borrow().chats.get(&session).map_or("Claude".into(), |c| c.agent_name());
            let signing_in = s.state == SessionState::NeedsYou && !daemon.borrow().chats.get(&session).is_some_and(|c| c.asking());
            match s.state {
                // Waiting for you to sign in, not on a question: this message is the try again.
                SessionState::NeedsYou if !signing_in => return Err(format!("Answer {name}’s question first.")),
                SessionState::Working | SessionState::Starting => return Err(format!("{name} is still working. Stop it, or wait until it’s done.")),
                _ => {}
            }
            let lines = daemon.borrow_mut().chats.entry(session.clone()).or_default().send_with(&text, &images);
            for l in lines {
                let _ = p.send(l);
            }
            flush_soon(daemon, &session);
            set_state(daemon, &session, s.terminal, SessionState::Working, "Thinking".into());
            Ok(DaemonMsg::Done)
        }
        ClientMsg::ChatSet { session, model, effort, mode } => {
            let s = daemon.borrow().store.session(&session).cloned().ok_or(format!("no session {session}"))?;
            if !s.chat {
                return Err(format!("{} isn’t a chat", s.title));
            }
            // Only what the agent offers (a device can't ask for a mode the app wouldn't show).
            if let Some(c) = daemon.borrow().chats.get(&session) {
                let offered = |list: &[night_proto::ChatChoice], id: &Option<String>| id.as_ref().is_none_or(|id| list.is_empty() || list.iter().any(|c| &c.id == id));
                if !offered(&c.info.models, &model) || !offered(&c.info.modes, &mode) || !offered(&c.info.efforts, &effort) {
                    return Err(format!("{} doesn’t offer that", c.agent_name()));
                }
            }
            if let Some(m) = model.clone().filter(|_| s.agent == Agent::Claude) {
                daemon.borrow_mut().picks.insert(session.clone(), m);
            }
            let p = running(daemon, &s);
            let idle = s.state == SessionState::Idle;
            let lines = daemon.borrow_mut().chats.entry(session.clone()).or_default().choose(model, effort, mode, p.is_some(), idle);
            if let Some(p) = p {
                for l in lines {
                    let _ = p.send(l);
                }
            }
            flush_soon(daemon, &session);
            Ok(DaemonMsg::Done)
        }
        ClientMsg::ChatAnswer { session, request, allow } => {
            let s = daemon.borrow().store.session(&session).cloned().ok_or(format!("no session {session}"))?;
            let p = running(daemon, &s).ok_or(format!("{} has ended", s.title))?;
            let (line, more) = {
                let mut d = daemon.borrow_mut();
                let c = d.chats.get_mut(&session).ok_or("that question was already answered")?;
                (c.answer(&request, allow).ok_or("that question was already answered")?, c.asking())
            };
            let _ = p.send(line);
            flush_soon(daemon, &session);
            if !more {
                set_state(daemon, &session, s.terminal, SessionState::Working, "Thinking".into());
            }
            Ok(DaemonMsg::Done)
        }
        ClientMsg::ChatInterrupt { session } => {
            let s = daemon.borrow().store.session(&session).cloned().ok_or(format!("no session {session}"))?;
            let p = running(daemon, &s).ok_or(format!("{} has ended", s.title))?;
            if matches!(s.state, SessionState::Working | SessionState::NeedsYou)
                && let Some(c) = daemon.borrow_mut().chats.get_mut(&session)
            {
                c.stopping = true;
            }
            let (lines, early) = daemon.borrow_mut().chats.get_mut(&session).map(|c| (c.interrupt(), c.acp.is_some() && !c.acp_ready())).unwrap_or_default();
            for l in lines {
                let _ = p.send(l);
            }
            flush_soon(daemon, &session);
            // An ACP agent stopped before its conversation began: there's no turn to end, so it's ready now.
            if early {
                set_state(daemon, &session, s.terminal, SessionState::Idle, String::new());
            }
            Ok(DaemonMsg::Done)
        }
        ClientMsg::Limits { limits } => {
            new_limits(daemon, limits);
            Ok(DaemonMsg::Done)
        }
        ClientMsg::SetView { session, chat } => {
            let s = daemon.borrow().store.session(&session).cloned().ok_or(format!("no session {session}"))?;
            if s.chat == chat {
                return Ok(DaemonMsg::SessionChanged { session: s });
            }
            if chat && s.agent != Agent::Claude {
                return Err("Only Claude Code has a chat view for now".into());
            }
            if !chat && s.agent == Agent::Acp {
                return Err(format!("{} runs as a chat only", s.title));
            }
            let path = daemon.borrow().store.folder(s.folder).map(|f| PathBuf::from(&f.path)).ok_or("the session's folder is gone")?;
            if chat && !chat::trusted(&path) {
                return Err("Claude hasn’t been trusted in this folder yet. Answer it in the terminal first.".into());
            }
            let live = s.terminal.filter(|_| s.state != SessionState::Ended);
            // Signed out, the switch is how you sign in (the sign-in card asks for it).
            let signing_in = !chat && daemon.borrow().chats.get(&session).is_some_and(|c| c.signing_in());
            if live.is_some() && s.state != SessionState::Idle && !signing_in {
                return Err(format!("{} is busy. Switch once it’s done.", s.title));
            }
            if signing_in {
                daemon.borrow_mut().login.insert(session.clone());
            } else {
                daemon.borrow_mut().login.remove(&session); // back to Chat before the terminal started
            }
            let changed = daemon.borrow_mut().store.update(&session, |s| s.chat = chat).ok_or(format!("no session {session}"))?;
            if chat {
                // Its terminal turns never passed through here: the chat reloads from Claude's transcript.
                daemon.borrow_mut().chats.remove(&session);
            }
            broadcast(daemon, DaemonMsg::SessionChanged { session: changed.clone() });
            if let Some(t) = live {
                daemon.borrow_mut().relaunch.insert(session.clone());
                close(daemon, t); // and when it has gone, it starts again in the other view
            }
            Ok(DaemonMsg::SessionChanged { session: changed })
        }
        ClientMsg::RelaySet { .. } | ClientMsg::RelayPair { .. } | ClientMsg::RelayConfirm { .. } | ClientMsg::RelayForget { .. } => relay::handle(msg, daemon),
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
    run_terminal(daemon, id, term, session);
    Ok(id)
}

/// Runs terminal `id` until it ends, then ends its session.
fn run_terminal(daemon: &Shared, id: u32, term: Terminal, session: Option<String>) {
    let (tx, rx) = mpsc::unbounded_channel();
    daemon.borrow_mut().terms.insert(id, tx);
    let d = daemon.clone();
    tokio::task::spawn_local(async move {
        let last = term.run(rx).await;
        d.borrow_mut().terms.remove(&id);
        if let Some(s) = session {
            ended(&d, &s, id, not_found(&last));
        }
    });
}

/// A session's process (`id`) has gone: the session has ended, unless it was switching views.
/// `missing`: the shell couldn't find the agent's program.
fn ended(daemon: &Shared, session: &str, id: u32, missing: bool) {
    let mut current = false;
    let changed = daemon.borrow_mut().store.update(session, |s| {
        if s.terminal == Some(id) {
            current = true;
            s.terminal = None;
            s.state = SessionState::Ended;
            s.detail = if missing && s.agent != Agent::Shell { NOT_FOUND.into() } else { "Ended".into() };
        }
    });
    if let Some(session) = changed {
        broadcast(daemon, DaemonMsg::SessionChanged { session });
    }
    // Only the process being switched away from starts the other view (a newer one may already run).
    if current && daemon.borrow_mut().relaunch.remove(session) {
        if let Err(e) = launch(daemon, session, true, None, 100, 30, None) {
            eprintln!("nightd: switching {session}: {e}");
        }
    }
}

/// A session's detail when its agent's program wasn't found; the app offers to choose it.
const NOT_FOUND: &str = "Couldn’t find it";

/// Whether a dead process's last words are its shell failing to find the program (zsh, bash, fish), or a chosen path
/// that isn't there any more. Only the shell's own lines count: an agent's screen can quote such errors.
fn not_found(last: &[String]) -> bool {
    last.iter().rev().filter(|l| !l.trim().is_empty()).take(2).any(|l| {
        let l = l.trim_start();
        ["zsh:", "bash:", "fish:", "sh:", "-zsh:", "-bash:"].iter().any(|p| l.starts_with(p))
            && (l.contains("command not found") || l.contains("Unknown command") || l.contains("no such file or directory"))
    })
}

/// Starts a chat session's agent with pipes, and the tasks that feed it and read it.
#[allow(clippy::too_many_arguments)]
fn start_chat(daemon: &Shared, session: &str, program: String, args: Vec<String>, cwd: String, env: Vec<(String, String)>, prompt: Option<&str>, acp: Option<chat::acp::Acp>) -> std::io::Result<u32> {
    use std::process::Stdio;
    use tokio::io::AsyncBufReadExt;
    let cwd_for_history = cwd.clone();
    let mut child = tokio::process::Command::new(program)
        .args(args)
        .current_dir(cwd)
        .envs(env)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()?;
    let (mut stdin, stdout, stderr) = (child.stdin.take().unwrap(), child.stdout.take().unwrap(), child.stderr.take().unwrap());
    let (input, mut lines) = mpsc::unbounded_channel::<String>();
    let kill = Rc::new(tokio::sync::Notify::new());
    let id = {
        let mut d = daemon.borrow_mut();
        d.next_term += 1;
        let id = d.next_term;
        d.procs.insert(id, Proc { input: input.clone(), kill: kill.clone() });
        id
    };
    // A Claude chat this daemon hasn't kept (it restarted, or the session was in the terminal) starts from the
    // transcript. An ACP agent replays its own when it loads the conversation.
    let opening = {
        let mut d = daemon.borrow_mut();
        let c = d.chats.entry(session.to_string()).or_insert_with(|| if acp.is_some() { Chat::default() } else { Chat::from_transcript(&chat::transcript(&cwd_for_history, session)) });
        c.acp = acp;
        let mut lines = c.opening();
        if let Some(p) = prompt {
            let images = std::mem::take(&mut c.next_images);
            lines.extend(c.send_with(p, &images));
        }
        lines
    };
    for l in opening {
        let _ = input.send(l);
    }
    if prompt.is_some() {
        flush_soon(daemon, session);
    }
    tokio::task::spawn_local(async move {
        while let Some(l) = lines.recv().await {
            if stdin.write_all(format!("{l}\n").as_bytes()).await.is_err() {
                break;
            }
        }
    });
    // The last thing it said on stderr, for when it fails (earlier lines are mostly the shell's).
    let tail = Rc::new(RefCell::new(String::new()));
    let t = tail.clone();
    let reading = tokio::task::spawn_local(async move {
        let mut r = tokio::io::BufReader::new(stderr).lines();
        while let Ok(Some(l)) = r.next_line().await {
            if !l.trim().is_empty() {
                *t.borrow_mut() = l.trim().chars().take(300).collect();
            }
        }
    });
    let (d, session) = (daemon.clone(), session.to_string());
    let replies = input.clone();
    tokio::task::spawn_local(async move {
        let mut r = tokio::io::BufReader::new(stdout);
        let mut line = Vec::new();
        let mut killed = false;
        loop {
            line.clear();
            tokio::select! {
                _ = kill.notified() => { killed = true; let _ = child.start_kill(); }
                n = r.read_until(b'\n', &mut line) => match n {
                    Ok(0) | Err(_) => break,
                    // Lines that aren't JSON (a shell's greeting) are skipped.
                    Ok(_) => if let Ok(v) = serde_json::from_slice::<serde_json::Value>(&line) {
                        if let Some(l) = limits::from_stream(&v) {
                            new_limits(&d, l);
                            continue;
                        }
                        for path in chat::edits(&v) {
                            edited(&d, &session, &path);
                        }
                        let Some((state, out, acp_session, offers)) = d.borrow_mut().chats.get_mut(&session).map(|c| {
                            let state = c.apply(&v);
                            (state, std::mem::take(&mut c.outbox), c.acp.as_ref().and_then(|a| a.session_id().map(str::to_string)), c.take_offers())
                        }) else { continue };
                        if let Some(mut o) = offers {
                            let key = d.borrow().store.session(&session).and_then(|s| s.acp.clone()).unwrap_or_else(|| "claude".into());
                            let mut d = d.borrow_mut();
                            // Claude's models come from asking it afresh: this chat may run a version from before an update.
                            if let Some(asked) = d.offers.get(&key).filter(|_| key == "claude" && d.probed) {
                                (o.models, o.model, o.efforts) = (asked.models.clone(), asked.model.clone(), asked.efforts.clone());
                            }
                            d.offers.insert(key, o);
                        }
                        for l in out {
                            let _ = replies.send(l);
                        }
                        // An ACP agent's id for the conversation, kept so it can be loaded again.
                        if let Some(id) = acp_session && d.borrow().store.session(&session).is_some_and(|s| s.acp_session.as_deref() != Some(&id)) {
                            let changed = d.borrow_mut().store.update(&session, |s| s.acp_session = Some(id));
                            if let Some(session) = changed {
                                broadcast(&d, DaemonMsg::SessionChanged { session });
                            }
                        }
                        flush_soon(&d, &session);
                        if let Some((state, detail)) = state {
                            set_state(&d, &session, Some(id), state, detail);
                        }
                    },
                },
            }
        }
        let _ = child.start_kill(); // closed its output but kept running: it's done either way
        let status = child.wait().await;
        // Its last words may still be in the pipe: read them before quoting them (a stray child holding stderr open
        // gets half a second).
        let _ = tokio::time::timeout(std::time::Duration::from_millis(500), reading).await;
        let failed = !killed && !status.is_ok_and(|s| s.success());
        d.borrow_mut().procs.remove(&id);
        if let Some(c) = d.borrow_mut().chats.get_mut(&session) {
            c.drop_asks();
            let tail = tail.borrow().clone();
            if failed && !tail.is_empty() {
                c.note(format!("{} stopped: {tail}", c.agent_name()));
            }
        }
        flush_soon(&d, &session);
        let missing = failed && not_found(&[tail.borrow().clone()]);
        ended(&d, &session, id, missing);
    });
    Ok(id)
}

/// Follows a session's chat on `conn`, with what its agent offers (from another chat of it) so the controls work
/// before it starts.
fn attach_chat(daemon: &Shared, session: &str, s: &Session, conn: u64, out: &Out) {
    let key = s.acp.clone().unwrap_or_else(|| "claude".into());
    let cached = daemon.borrow().offers.get(&key).cloned();
    if let Some(o) = &cached {
        daemon.borrow_mut().chats.entry(session.to_string()).or_default().adopt(o);
    }
    daemon.borrow_mut().chats.entry(session.to_string()).or_default().follow(session, conn, out.clone());
    if s.agent == Agent::Claude && !daemon.borrow().probed {
        probe_claude(daemon);
    }
}

/// The models Claude offers, as last known.
fn models(d: &Daemon) -> DaemonMsg {
    let o = d.offers.get("claude").cloned().unwrap_or_default();
    DaemonMsg::Models { models: o.models, model: o.model }
}

/// Asks Claude what it offers (one at a time; at the first chat, and whenever New Agent opens, since Claude may have been
/// updated): a short-lived process that gets only `initialize`. Its answer goes to
/// every Claude chat whose own Claude hasn't said, and is saved for the next daemon.
fn probe_claude(daemon: &Shared) {
    if std::mem::replace(&mut daemon.borrow_mut().probing, true) {
        return;
    }
    let mut env: Vec<(String, String)> = vec![];
    if let Some(p) = daemon.borrow().store.agent_paths.get(&Agent::Claude) {
        env.push(("NIGHTKITE_CLAUDE".into(), p.clone()));
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| "/".into());
    let child = tokio::process::Command::new(login_shell())
        .args(["-l", "-i", "-c", &chat::probe_command()])
        .current_dir(home)
        .envs(env)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true)
        .spawn();
    let Ok(mut child) = child else {
        daemon.borrow_mut().probing = false;
        return;
    };
    let d = daemon.clone();
    tokio::task::spawn_local(async move {
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
        let mut stdin = child.stdin.take();
        let stdout = child.stdout.take();
        if let Some(i) = stdin.as_mut() {
            let _ = i.write_all(format!("{}\n", chat::initialize()).as_bytes()).await;
        }
        let mut probe = Chat::default();
        if let Some(out) = stdout {
            let mut lines = tokio::io::BufReader::new(out).lines();
            let read = async {
                while let Ok(Some(l)) = lines.next_line().await {
                    if let Ok(v) = serde_json::from_str::<serde_json::Value>(&l) {
                        probe.apply(&v);
                        if probe.offers().is_some() {
                            break;
                        }
                    }
                }
            };
            let _ = tokio::time::timeout(std::time::Duration::from_secs(20), read).await;
        }
        let _ = child.start_kill();
        let mut dm = d.borrow_mut();
        dm.probing = false;
        let Some(o) = probe.offers() else { return };
        dm.probed = true;
        let before = models(&dm);
        if let Ok(b) = serde_json::to_vec(&o)
            && let Err(e) = std::fs::write(offers_file(&dm.socket), b)
        {
            eprintln!("nightd: saving what Claude offers: {e}");
        }
        dm.offers.insert("claude".into(), o.clone());
        let claude: Vec<String> = dm.store.sessions.iter().filter(|s| s.agent == Agent::Claude).map(|s| s.id.clone()).collect();
        let mut touched = vec![];
        for id in claude {
            if let Some(c) = dm.chats.get_mut(&id) {
                c.refresh(&o);
                if c.dirty() {
                    touched.push(id);
                }
            }
        }
        let now = models(&dm);
        drop(dm);
        if now != before {
            broadcast(&d, now);
        }
        for id in touched {
            flush_soon(&d, &id);
        }
    });
}

/// Whether base64 `data` decodes to an image of `media_type` (its first bytes say so).
fn image_ok(media_type: &str, data: &str) -> bool {
    use base64::Engine;
    let head: String = data.chars().take(24).collect();
    let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(&head[..head.len() / 4 * 4]) else { return false };
    if base64::engine::general_purpose::STANDARD.decode(data).is_err() {
        return false;
    }
    match media_type {
        "image/png" => bytes.starts_with(b"\x89PNG"),
        "image/jpeg" => bytes.starts_with(&[0xFF, 0xD8, 0xFF]),
        "image/gif" => bytes.starts_with(b"GIF8"),
        "image/webp" => bytes.len() >= 12 && &bytes[..4] == b"RIFF" && &bytes[8..12] == b"WEBP",
        _ => false,
    }
}

/// The input of a session's running chat process.
fn running(daemon: &Shared, s: &Session) -> Option<mpsc::UnboundedSender<String>> {
    daemon.borrow().procs.get(&s.terminal?).map(|p| p.input.clone())
}

/// Claude sends no hook when you stop it in its terminal (Esc, or ⌃C), so a busy session would stay busy. Called
/// just before such a key goes to the terminal: the screen is read now and again shortly, and a new "Interrupted"
/// line (Claude's, one more than before) in the same turn means the turn is over.
/// ponytail: reads Claude Code's wording; a change there leaves the state to the next hook, as before.
/// A key that answers a prompt (Return, y, n, a number, Esc), to a terminal session waiting on you (`Daemon::answered`).
/// Not arrows: moving through the choices isn't an answer yet.
fn note_answer(daemon: &Shared, terminal: u32, key: &[u8]) {
    if !matches!(key, b"\r" | b"\x1b" | b"y" | b"Y" | b"n" | b"N" | [b'1'..=b'9']) {
        return;
    }
    let mut d = daemon.borrow_mut();
    let waiting = d.store.sessions.iter().find(|s| s.terminal == Some(terminal) && s.state == SessionState::NeedsYou).map(|s| s.id.clone());
    if let Some(session) = waiting {
        d.answered.insert(session, std::time::Instant::now());
    }
}

fn interrupt_check(daemon: &Shared, terminal: u32, key: &[u8]) {
    if key != b"\x1b" && key != b"\x03" {
        return;
    }
    let busy = move |d: &Daemon| {
        d.store.sessions.iter().find(|s| s.terminal == Some(terminal) && !s.chat && s.agent == Agent::Claude
            && matches!(s.state, SessionState::Working | SessionState::NeedsYou)).map(|s| s.id.clone())
    };
    let Some(session) = busy(&daemon.borrow()) else { return };
    let turn = daemon.borrow().turns.get(&session).copied();
    // Commands reach the terminal in order: this look is from before the key.
    let (tx, mut before) = mpsc::channel(1);
    if !send(daemon, terminal, Cmd::Peek(tx)) {
        return;
    }
    let daemon = daemon.clone();
    tokio::task::spawn_local(async move {
        let count = |frame: Option<Vec<u8>>| frame.map(|f| String::from_utf8_lossy(&f).matches("Interrupted ·").count());
        let Some(was) = count(before.recv().await) else { return };
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
        let (tx, mut after) = mpsc::channel(1);
        if !send(&daemon, terminal, Cmd::Peek(tx)) {
            return;
        }
        let Some(now) = count(after.recv().await) else { return };
        let same = { let d = daemon.borrow(); busy(&d).as_ref() == Some(&session) && d.turns.get(&session).copied() == turn };
        if now > was && same {
            set_state(&daemon, &session, Some(terminal), SessionState::Idle, String::new());
        }
    });
}

/// Moves a session's state, if `process` is still the one running it. Paths in the detail are shown from the
/// session's folder ("Wants to write src/app.js"), so a notification stays short.
fn set_state(daemon: &Shared, session: &str, process: Option<u32>, state: SessionState, detail: String) {
    let detail = shown(daemon, session, detail);
    let changed = daemon.borrow_mut().store.update(session, |s| {
        if s.terminal.is_some() && s.terminal == process {
            s.state = state;
            s.detail = detail;
        }
    });
    if let Some(session) = changed {
        broadcast(daemon, DaemonMsg::SessionChanged { session });
    }
}

/// A session's state detail with its paths shown from the session's folder.
fn shown(daemon: &Shared, session: &str, detail: String) -> String {
    let d = daemon.borrow();
    match d.store.session(session).and_then(|s| d.store.folder(s.folder)) {
        Some(f) => relative(&detail, &f.path),
        None => detail,
    }
}

/// `detail` with the folder's own path (as given, or with symlinks resolved: /tmp is /private/tmp) cut from its
/// paths.
fn relative(detail: &str, folder: &str) -> String {
    let real = real(Path::new(folder)).to_string_lossy().into_owned();
    let mut out = detail.to_string();
    for f in [real.as_str(), folder] {
        let f = f.trim_end_matches('/');
        if f.is_empty() {
            continue; // the root: every path is in it
        }
        let prefix = format!("{f}/");
        let mut from = 0;
        // Only where a path starts (after a space or a quote), not inside another path that contains it.
        while let Some(i) = out[from..].find(&prefix).map(|i| i + from) {
            if i == 0 || out[..i].ends_with([' ', '"', '\'', '=', '(', ':']) {
                out.replace_range(i..i + prefix.len(), "");
                from = i;
            } else {
                from = i + prefix.len();
            }
        }
    }
    out
}

/// Rate limits an agent just reported: kept, and sent to every subscriber when what they show changed.
fn new_limits(daemon: &Shared, limits: Vec<night_proto::Limit>) {
    let msg = {
        let mut d = daemon.borrow_mut();
        if !d.store.set_limits(limits) {
            return;
        }
        d.store.limits()
    };
    broadcast(daemon, msg);
}

/// Sends a chat's changes to its followers shortly, so a burst of deltas goes out as one message.
fn flush_soon(daemon: &Shared, session: &str) {
    let mut d = daemon.borrow_mut();
    let Some(c) = d.chats.get_mut(session) else { return };
    if c.flush_pending || !c.dirty() {
        return;
    }
    c.flush_pending = true;
    let (d, session) = (daemon.clone(), session.to_string());
    tokio::task::spawn_local(async move {
        tokio::time::sleep(std::time::Duration::from_millis(30)).await;
        if let Some(c) = d.borrow_mut().chats.get_mut(&session) {
            c.flush(&session);
        }
    });
}

/// Ends a terminal or a chat process.
fn close(daemon: &Shared, id: u32) {
    if !send(daemon, id, Cmd::Close)
        && let Some(p) = daemon.borrow().procs.get(&id)
    {
        p.kill.notify_one();
    }
}

/// Runs a session's agent in its folder, through the user's interactive login shell so their PATH and setup
/// apply (zsh reads `.zshrc`, where most people put PATH, only when interactive).
#[allow(clippy::too_many_arguments)]
fn launch(daemon: &Shared, id: &str, resume: bool, prompt: Option<&str>, cols: u16, rows: u16, attach_to: Option<(u64, &Out, &mut HashSet<u32>)>) -> Result<DaemonMsg, String> {
    let (session, cwd, socket) = {
        let d = daemon.borrow();
        let s = d.store.session(id).cloned().ok_or(format!("no session {id}"))?;
        let cwd = d.store.folder(s.folder).map(|f| f.path.clone()).ok_or("the session's folder is gone")?;
        (s, cwd, d.socket.to_string_lossy().into_owned())
    };
    // Trust is checked at each start: it may have been withdrawn since. Untrusted, the terminal asks.
    let chat = session.chat && (session.agent == Agent::Acp || (session.agent == Agent::Claude && chat::trusted(Path::new(&cwd))));
    // An ACP agent: the one this session names, still set up here.
    let acp = match session.agent {
        Agent::Acp => {
            let id = session.acp.clone().unwrap_or_default();
            Some(agents::find(&daemon.borrow().store.acp_agents, &id).ok_or(format!("the agent “{id}” isn’t set up here any more"))?)
        }
        _ => None,
    };
    if session.chat && !chat {
        daemon.borrow_mut().store.update(id, |s| s.chat = false);
    }
    // Resuming a conversation Claude never saved fails; start it under its id instead.
    let resume = resume && (session.agent != Agent::Claude || chat::has_transcript(&cwd, &session.id));
    let model = daemon.borrow().picks.get(id).cloned().filter(|_| !resume && session.agent == Agent::Claude);
    if chat && model.is_some() {
        // Chosen before it starts, as from the chat's own menu.
        let mut d = daemon.borrow_mut();
        let offers = d.offers.get("claude").cloned().unwrap_or_default();
        let c = d.chats.entry(id.to_string()).or_default();
        c.adopt(&offers);
        c.choose(model.clone(), None, None, false, true);
    }
    let mut env = vec![("NIGHTKITE_SESSION".into(), session.id.clone()), ("NIGHTKITE_SOCKET".into(), socket)];
    for (agent, var) in [(Agent::Claude, "NIGHTKITE_CLAUDE"), (Agent::Codex, "NIGHTKITE_CODEX")] {
        if let Some(p) = daemon.borrow().store.agent_paths.get(&agent) {
            env.push((var.into(), p.clone()));
        }
    }
    let mode = daemon.borrow().store.new_mode.clone();  // new Claude sessions only; a resumed one keeps its own
    let started = if let Some(a) = &acp {
        // Its own id for the conversation, to load it again.
        let backend = chat::acp::Acp::new(&a.name, &a.command, &cwd, session.acp_session.clone().filter(|_| resume));
        let args = vec!["-l".into(), "-i".into(), "-c".into(), format!("exec {}", a.command)];
        start_chat(daemon, &session.id, login_shell(), args, cwd, env, prompt, Some(backend))
    } else if chat {
        // Chat reports through its own output, and takes the prompt as its first message.
        let args = vec!["-l".into(), "-i".into(), "-c".into(), chat::command(&session.id, resume, &mode)];
        start_chat(daemon, &session.id, login_shell(), args, cwd, env, prompt, None)
    } else {
        let (program, args) = match agent_command(&session, resume, prompt, model.is_some(), &mode) {
            None => (None, vec![]),
            Some(cmd) => (Some(login_shell()), vec!["-l".into(), "-i".into(), "-c".into(), cmd]),
        };
        if let Some(p) = prompt {
            env.push(("NIGHTKITE_PROMPT".into(), p.to_string()));
        }
        if let Some(m) = model {
            env.push(("NIGHTKITE_MODEL".into(), m));
        }
        if session.agent == Agent::Claude {
            let nightd = std::env::current_exe().map_err(|e| format!("can't find nightd: {e}"))?;
            // Nightkite's statusline reads the rate limits, then shows yours.
            let yours = limits::user_statusline(Path::new(&cwd));
            env.push(("NIGHTKITE_SETTINGS".into(), hooks::settings(&nightd, yours.as_ref())));
            if let Some(cmd) = yours.as_ref().and_then(|v| v["command"].as_str()) {
                env.push(("NIGHTKITE_STATUSLINE".into(), cmd.to_string()));
            }
        }
        start_terminal(daemon, program, args, Some(cwd), cols, rows, env, Some(session.id.clone()))
    };
    daemon.borrow_mut().store.update(id, |s| match &started {
        Ok(t) => {
            s.terminal = Some(*t);
            // Claude in a terminal reports through hooks; in chat it's ready, or working on its prompt.
            s.state = match (s.agent, chat, prompt.is_some()) {
                (Agent::Claude, false, _) => SessionState::Starting,
                (_, true, true) => SessionState::Working,
                _ => SessionState::Idle,
            };
            s.detail = if s.state == SessionState::Working { "Thinking".into() } else { String::new() };
        }
        Err(e) => {
            s.state = SessionState::Ended;
            s.detail = format!("Couldn’t start: {e}");
        }
    });
    // Unchanged (it failed the same way again) is still an answer.
    let session = daemon.borrow().store.session(id).cloned().ok_or("session vanished")?;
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
    // Taken whether or not it started, and by a chat start too: a sign-in waits for the next terminal only.
    let login = daemon.borrow_mut().login.remove(id) && !chat;
    let t = started.map_err(|e| format!("could not start {}: {e}", session.title))?;
    if login {
        // Switched to its terminal to sign in: once Claude is up, its /login.
        // ponytail: a fixed wait for Claude to start; watch its screen for the prompt if 3 s proves short.
        let d = daemon.clone();
        tokio::task::spawn_local(async move {
            tokio::time::sleep(std::time::Duration::from_secs(3)).await;
            send(&d, t, Cmd::Input(b"/login\r".to_vec()));
        });
    }
    if let (false, Some((conn, out, attached))) = (chat, attach_to) {
        attach(daemon, t, conn, out, attached);
    }
    Ok(DaemonMsg::SessionChanged { session })
}

/// The command line for an agent session, or None for a plain login shell.
/// ponytail: Codex resume reopens the newest session; `codex resume <id>` once Nightkite records Codex's own id.
fn agent_command(s: &Session, resume: bool, prompt: Option<&str>, model: bool, mode: &str) -> Option<String> {
    // The prompt rides in $NIGHTKITE_PROMPT, so no shell (sh, zsh, fish) parses its text.
    let prompt = if prompt.is_some() { " -- \"$NIGHTKITE_PROMPT\"" } else { "" };
    let model = if model { " --model=\"$NIGHTKITE_MODEL\"" } else { "" };
    match (s.agent, resume) {
        (Agent::Shell, _) => None,
        (Agent::Claude, false) => Some(format!("exec \"${{NIGHTKITE_CLAUDE:-claude}}\" --settings \"$NIGHTKITE_SETTINGS\" --session-id {}{}{model}{prompt}", s.id, chat::mode_flag(mode))),
        (Agent::Claude, true) => Some(format!("exec \"${{NIGHTKITE_CLAUDE:-claude}}\" --settings \"$NIGHTKITE_SETTINGS\" --resume {}", s.id)),
        (Agent::Codex, false) => Some(format!("exec \"${{NIGHTKITE_CODEX:-codex}}\"{prompt}")),
        (Agent::Codex, true) => Some("exec \"${NIGHTKITE_CODEX:-codex}\" resume --last".into()),
        // Always a chat (`launch` starts it there); never a terminal.
        (Agent::Acp, _) => None,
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
    use super::image_ok;

    #[test]
    fn an_image_must_be_what_it_says() {
        assert!(image_ok("image/png", "iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB"));
        assert!(!image_ok("image/jpeg", "iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB"), "a PNG called a JPEG");
        assert!(!image_ok("image/png", "not base64 at all!"));
    }

    use super::*;

    #[test]
    fn details_name_paths_from_the_folder() {
        assert_eq!(relative("Wants to write /p/site/css/a.css", "/p/site"), "Wants to write css/a.css");
        assert_eq!(relative("Wants to write /p/site/a", "/p/site/"), "Wants to write a");
        assert_eq!(relative("Wants to run ls /p/sitemap", "/p/site"), "Wants to run ls /p/sitemap");
        assert_eq!(relative("Wants to write /backup/p/site/a", "/p/site"), "Wants to write /backup/p/site/a");
        assert_eq!(relative("Wants to run cp /p/site/a /p/site/b", "/p/site"), "Wants to run cp a b");
        assert_eq!(relative("Wants to write /etc/hosts", "/"), "Wants to write /etc/hosts");
        let tmp = std::env::temp_dir(); // /var/folders/… is /private/var/folders/… once resolved
        let shown = format!("Wants to write {}/x.txt", real(&tmp).display());
        assert_eq!(relative(&shown, &tmp.to_string_lossy()), "Wants to write x.txt");
    }

    #[test]
    fn prompts_travel_in_the_environment_and_name_the_session() {
        let s = store::Store::load(std::env::temp_dir().join("never-saved.json")).new_session(1, Agent::Claude, None, None);
        assert_eq!(agent_command(&s, false, Some("it's $HOME"), false, "").unwrap(), format!("exec \"${{NIGHTKITE_CLAUDE:-claude}}\" --settings \"$NIGHTKITE_SETTINGS\" --session-id {} -- \"$NIGHTKITE_PROMPT\"", s.id));
        assert!(agent_command(&s, false, None, false, "plan").unwrap().contains(" --permission-mode plan"), "a new session starts in the chosen mode");
        assert!(!agent_command(&s, false, None, false, "anything; rm -rf ~").unwrap().contains("permission-mode"), "only known modes reach the shell");
        assert_eq!(agent_command(&s, true, None, false, "plan").unwrap(), format!("exec \"${{NIGHTKITE_CLAUDE:-claude}}\" --settings \"$NIGHTKITE_SETTINGS\" --resume {}", s.id));
        assert_eq!(title_from("  Fix the login bug\nmore detail"), "Fix the login bug");
        let long = "Add a dark mode toggle to the Settings page using the existing theme tokens please";
        assert_eq!(title_from(long), "Add a dark mode toggle to the Settings page using the…");
        assert!(not_found(&["zsh: command not found: codex".into()]));
        assert!(not_found(&["bash: codex: command not found".into(), "".into()]));
        assert!(!not_found(&["Bye".into()]));
        assert!(!not_found(&["  ⎿  zsh: command not found: foo".into(), "> ".into()]), "quoted by the agent");
    }
}

/// Looks for the ACP agents' programs, then tells everyone what was found.
fn find_agents(daemon: &Shared) {
    if std::mem::replace(&mut daemon.borrow_mut().finding_agents, true) {
        daemon.borrow_mut().find_again = true;
        return;
    }
    let programs = agents::programs(&daemon.borrow().store.acp_agents);
    let d = daemon.clone();
    tokio::task::spawn_local(async move {
        let found = agents::locate(login_shell(), programs).await;
        let (agents, again) = {
            let mut db = d.borrow_mut();
            db.finding_agents = false;
            let again = std::mem::take(&mut db.find_again);
            // Looked, even where nothing was found: an empty map would look again on every Subscribe.
            db.agents_found.extend(found);
            db.agents_found.entry(String::new()).or_insert(None);
            (DaemonMsg::Agents { agents: agents::all(&db.store.acp_agents, &db.agents_found) }, again)
        };
        broadcast(&d, agents);
        if again {
            find_agents(&d);
        }
    });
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
        d.chats.remove(id);
        d.picks.remove(id);
        d.relaunch.remove(id);
        s.terminal
    };
    if let Some(t) = terminal {
        close(daemon, t);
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
                let (state, prefs, limits) = {
                    let d = d.borrow();
                    (DaemonMsg::State { folders: d.store.folders.clone(), sessions: d.store.sessions.clone() }, d.store.prefs(), d.store.limits())
                };
                // The whole picture, in place of whatever was dropped (a Prefs among it).
                // ponytail: a broadcast that try_sends while this waits can arrive first and be rolled back by this
                // older snapshot; queue the snapshot in order (or drop and resubscribe) if that ever shows.
                let _ = out.send(reply(None, state)).await;
                let _ = out.send(reply(None, prefs)).await;
                let _ = out.send(reply(None, limits)).await;
            });
        }
    }
}

/// Archives sessions that aren't running and have been quiet for the set number of days. Never deletes one.
fn archive_now(daemon: &Shared) {
    let days = daemon.borrow().store.archive_after;
    if days == 0 {
        return;
    }
    let cutoff = store::now().saturating_sub(u64::from(days) * 24 * 3600);
    let quiet: Vec<String> =
        daemon.borrow().store.sessions.iter().filter(|s| !s.archived && s.terminal.is_none() && s.active < cutoff).map(|s| s.id.clone()).collect();
    for id in quiet {
        let changed = daemon.borrow_mut().store.update(&id, |s| s.archived = true);
        if let Some(session) = changed {
            broadcast(daemon, DaemonMsg::SessionChanged { session });
        }
    }
}

/// Archives quiet sessions now and every hour.
async fn archive_quiet(daemon: Shared) {
    loop {
        archive_now(&daemon);
        tokio::time::sleep(std::time::Duration::from_secs(3600)).await;
    }
}

/// Reads a folder's repository off the event loop and sends what it says. It always sends something, whatever goes
/// wrong: the app waits for an answer before asking again.
fn read_git<T: Send + 'static>(daemon: &Shared, folder: u32, out: &Out, read: impl FnOnce(Result<PathBuf, String>) -> Result<T, String> + Send + 'static,
                               say: impl FnOnce(Result<T, String>) -> DaemonMsg + 'static) {
    let root = daemon.borrow().store.folder(folder).map(|f| PathBuf::from(&f.path)).ok_or("The folder isn’t open any more.".to_string());
    let out = out.clone();
    tokio::task::spawn_local(async move {
        let r = tokio::task::spawn_blocking(move || read(root)).await.unwrap_or_else(|e| Err(e.to_string()));
        let _ = out.send(reply(None, say(r))).await;
    });
}

/// Asks GitHub about the folder's repository, off the event loop, and sends what `say` makes of the answer.
fn ask_github<T: 'static>(daemon: &Shared, folder: u32, out: &Out, ask: impl AsyncFnOnce(github::Gh, github::Repo, Shared) -> Result<T, github::Problem> + 'static,
                          say: impl FnOnce(Result<T, github::Problem>) -> DaemonMsg + 'static) {
    let root = daemon.borrow().store.folder(folder).map(|f| PathBuf::from(&f.path));
    let (daemon, out) = (daemon.clone(), out.clone());
    tokio::task::spawn_local(async move {
        let answer = async {
            let page = tokio::task::spawn_blocking(move || root.and_then(|r| history::page(&r))).await.ok().flatten();
            let repo = page.and_then(|p| github::Repo::at(&p)).ok_or(github::Problem { need: None, text: "This folder’s repository isn’t on GitHub.".into() })?;
            let known = daemon.borrow().gh.clone();
            let gh = match known {
                Some(gh) => gh,
                None => {
                    let path = agents::locate(login_shell(), vec!["gh".into()]).await.remove("gh").flatten().ok_or_else(github::missing)?;
                    let gh = github::Gh { path, shell: login_shell() };
                    daemon.borrow_mut().gh = Some(gh.clone());
                    gh
                }
            };
            let r = ask(gh, repo, daemon.clone()).await;
            // Moved or uninstalled since: look for it again next time.
            if r.as_ref().is_err_and(|p| p.need == Some(night_proto::GhNeed::Install)) {
                daemon.borrow_mut().gh = None;
            }
            r
        };
        let r = answer.await;
        let _ = out.send(reply(None, say(r))).await;
    });
}

/// A pull request's files at a commit, from memory when they were read already. `base`: the branch it's against, when known.
async fn pull_files(daemon: &Shared, gh: &github::Gh, repo: github::Repo, number: u32, hash: &str, base: Option<&str>) -> Result<Rc<github::Files>, github::Problem> {
    let key = (repo, number);
    if let Some((at, f)) = daemon.borrow().pulls.get(&key)
        && at.split_once(' ').is_some_and(|(h, b)| h == hash && base.is_none_or(|base| base == b))
    {
        return Ok(f.clone());
    }
    let f = Rc::new(github::files(gh, &key.0, number).await?);
    // GitHub gives the files as they are now, which after a push aren't this commit's.
    if github::head(gh, &key.0, number).await? != hash {
        return Err(github::Problem { need: None, text: "The pull request has just changed. Update it to see its files.".into() });
    }
    let mut d = daemon.borrow_mut();
    // A diff can be megabytes: only the few looked at last.
    if d.pulls.len() >= 4 && !d.pulls.contains_key(&key) {
        d.pulls.clear();
    }
    d.pulls.insert(key, (format!("{hash} {}", base.unwrap_or("")), f.clone()));
    Ok(f)
}

fn diffed(folder: u32, path: String, commit: Option<String>, r: Result<(Vec<String>, bool), String>) -> DaemonMsg {
    let (lines, truncated) = r.unwrap_or_else(|e| (vec![format!("Couldn’t read the changes: {e}")], false));
    DaemonMsg::Diffed { folder, path, lines, truncated, commit }
}

/// Starts (or restarts, after the folder moved) the watcher of a watched folder, off the event loop.
fn arm(daemon: &Shared, folder: u32, path: PathBuf) {
    static GENERATION: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let generation = GENERATION.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let mut d = daemon.borrow_mut();
    let Some(w) = d.watches.get_mut(&folder) else { return };
    w.generation = generation;
    w._watcher = None;
    let tx = d.changed.clone();
    let daemon = daemon.clone();
    // Off the event loop: opening the folder can wait on a macOS privacy prompt, and that must not stop
    // every other client.
    tokio::task::spawn_local(async move {
        let made = tokio::task::spawn_blocking(move || {
            let ignored = files::gitignore(&path);
            let (root, git) = (path.clone(), files::git_dirs(&path));
            let outside = git.clone();
            let mut w = notify::recommended_watcher(move |e: notify::Result<notify::Event>| {
                if e.is_ok_and(|e| files::matters(&root, &outside, &ignored, &e.paths)) {
                    let _ = tx.send(folder);
                }
            })?;
            for g in &git {
                let _ = notify::Watcher::watch(&mut w, g, notify::RecursiveMode::Recursive);  // without it, only commits made elsewhere are missed
            }
            notify::Watcher::watch(&mut w, &path, notify::RecursiveMode::Recursive).map(|_| w)
        })
        .await;
        let mut d = daemon.borrow_mut();
        // Still wanted (nobody unwatched, or rewatched, while it started)?
        if d.watches.get(&folder).is_none_or(|w| w.generation != generation) {
            return;
        }
        match made {
            Ok(Ok(w)) => {
                d.watches.get_mut(&folder).unwrap()._watcher = Some(w);
                // List again: what was there while it started (perhaps behind a privacy prompt) is stale.
                let _ = d.changed.send(folder);
            }
            failed => {
                // Drop the entry, so the next WatchFiles tries again, and tell whoever was waiting.
                let why = match failed {
                    Ok(Err(e)) => e.to_string(),
                    _ => "the watcher stopped".into(),
                };
                let msg = format!("Can’t follow changes in {}: {why}", d.store.folder(folder).map(|f| f.path.as_str()).unwrap_or("the folder"));
                let conns: Vec<Out> = d.watches.remove(&folder).map(|w| w.conns.into_values().collect()).unwrap_or_default();
                drop(d);
                for out in conns {
                    let frame = reply(None, DaemonMsg::Error { message: msg.clone() });
                    tokio::task::spawn_local(async move {
                        let _ = out.send(frame).await;
                    });
                }
            }
        }
    });
}

/// An agent in `session` edited `path` (absolute): remember it, and relist its folder so Review shows who.
fn edited(daemon: &Shared, session: &str, path: &str) {
    let mut d = daemon.borrow_mut();
    let Some(folder) = d.store.session(session).map(|s| s.folder) else { return };
    // ponytail: past this many, forget all but the last hour's (folders nobody watches are never pruned otherwise).
    if d.edits.len() > 10_000 {
        d.edits.retain(|_, e| e.at.elapsed() < std::time::Duration::from_secs(3600));
    }
    let e = d.edits.entry(real(Path::new(path))).or_insert_with(|| Edit { by: vec![], at: std::time::Instant::now() });
    if !e.by.iter().any(|s| s == session) {
        e.by.push(session.to_string());
    }
    e.at = std::time::Instant::now();
    let _ = d.changed.send(folder);
}

struct Edit {
    by: Vec<String>,
    at: std::time::Instant,
}

/// `path` with symlinks resolved (/tmp → /private/tmp), so an agent's path and a folder's agree. A file not there
/// yet (about to be written) or gone resolves through its directory.
fn real(path: &Path) -> PathBuf {
    path.canonicalize().ok()
        .or_else(|| Some(path.parent()?.canonicalize().ok()?.join(path.file_name()?)))
        .unwrap_or_else(|| path.to_path_buf())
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
            let root = real(&path);
            let Ok(mut l) = tokio::task::spawn_blocking(move || files::list(&path)).await else { continue };
            {
                // Who changed each changed file; forget files git no longer shows changed. Not the last few seconds'
                // edits: a chat reports an edit before it runs, and one may land while the listing ran.
                let mut d = daemon.borrow_mut();
                let mut changed = HashSet::new();
                let mut budget: i64 = 200_000;  // bytes of session ids, so the listing still fits a frame
                for f in l.files.iter_mut().filter(|f| f.status.is_some()) {
                    let abs = root.join(&f.path);
                    if let Some(e) = d.edits.get(&abs) {
                        if budget > 0 {
                            budget -= e.by.iter().map(|s| s.len() + 3).sum::<usize>() as i64;
                            f.by = e.by.clone();
                        }
                    }
                    changed.insert(abs);
                }
                if !l.truncated {
                    let recent = std::time::Duration::from_secs(5);
                    d.edits.retain(|p, e| !p.starts_with(&root) || changed.contains(p) || e.at.elapsed() < recent);
                }
            }
            // Phones show only what changed, so that's all they're sent.
            let (devices, macs): (Vec<_>, Vec<_>) = {
                let d = daemon.borrow();
                d.watches.get(&folder).into_iter().flat_map(|w| &w.conns).map(|(c, out)| (d.relay.live.contains_key(c), out.clone())).partition(|(device, _)| *device)
            };
            let frame = |files| reply(None, DaemonMsg::Files { folder, branch: l.branch.clone(), files, truncated: l.truncated });
            let changed = (!devices.is_empty()).then(|| frame(l.files.iter().filter(|f| f.status.is_some()).cloned().collect()));
            let all = (!macs.is_empty()).then(|| frame(l.files));
            for (device, out) in devices.into_iter().chain(macs) {
                // Queued behind the connection's screens; never dropped, or the panel would stay stale.
                let Some(frame) = (if device { &changed } else { &all }).clone() else { continue };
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
    night_proto::control(&Reply { req, msg })
}

fn error(message: &str) -> Vec<u8> {
    reply(None, DaemonMsg::Error { message: message.to_string() })
}
