// SPDX-License-Identifier: Apache-2.0
//! End-to-end: a real nightd on a temp socket, driven like the app will drive it. Every wait has a deadline.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::{Duration, Instant};

use night_proto::*;

static N: AtomicU32 = AtomicU32::new(0);

struct Daemon {
    child: Child,
    socket: PathBuf,
}

impl Daemon {
    fn start() -> Daemon {
        Daemon::start_with(&[])
    }
    fn start_with(env: &[(&str, &std::path::Path)]) -> Daemon {
        let dir = std::env::temp_dir().join(format!("nightd-test-{}-{}", std::process::id(), N.fetch_add(1, Ordering::SeqCst)));
        let socket = dir.join("nightd.sock");
        let child = Command::new(env!("CARGO_BIN_EXE_nightd")).arg("--socket").arg(&socket).envs(env.iter().copied()).stderr(Stdio::null()).spawn().unwrap();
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
    /// Stops the daemon and starts a new one on the same socket (and state file).
    fn restart(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        self.child = Command::new(env!("CARGO_BIN_EXE_nightd")).arg("--socket").arg(&self.socket).stderr(Stdio::null()).spawn().unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while UnixStream::connect(&self.socket).is_err() {
            assert!(Instant::now() < deadline, "daemon never listened");
            std::thread::sleep(Duration::from_millis(20));
        }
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
    modes: HashMap<u32, u8>,
    /// Control messages seen while waiting for a particular reply.
    events: Vec<DaemonMsg>,
    /// The daemon closed this connection.
    eof: bool,
}

/// A stand-in for an ACP agent (agentclientprotocol.com): until `$FAKE_OK` exists it needs signing in; then a prompt
/// streams a reply, runs a command it asks permission for, keeps a plan, and ends the turn. It asks Nightkite for a file
/// once (Nightkite said it has none: it must refuse). It logs what it's sent.
const FAKE_ACP: &str = r#"#!/usr/bin/env python3
import json, os, sys
log = open(os.environ["FAKE_LOG"], "a")
def out(o): print(json.dumps(o), flush=True)
def update(sid, u): out({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": u}})
pending = {}
for line in sys.stdin:
    m = json.loads(line)
    log.write(line); log.flush()
    meth, mid, p = m.get("method"), m.get("id"), m.get("params", {})
    if meth == "initialize":
        out({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True, "sessionCapabilities": {"resume": {}}},
             "authMethods": [{"id": "login", "name": "Log in", "type": "terminal", "args": ["--login"]}]}})
    elif meth in ("session/new", "session/resume", "session/load"):
        if not os.path.exists(os.environ["FAKE_OK"]):
            out({"jsonrpc": "2.0", "id": mid, "error": {"code": -32000, "message": "Authentication required"}})
        else:
            out({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "agent-sess-1"} if meth == "session/new" else {}})
    elif meth == "session/prompt":
        sid = p["sessionId"]
        pending["prompt"] = mid
        out({"jsonrpc": "2.0", "id": 900, "method": "fs/read_text_file", "params": {"sessionId": sid, "path": "/etc/hosts"}})
        for d in ["On ", "it."]:
            update(sid, {"sessionUpdate": "agent_message_chunk", "messageId": "m1", "content": {"type": "text", "text": d}})
        update(sid, {"sessionUpdate": "plan", "entries": [{"content": "Run the tests", "priority": "high", "status": "in_progress"}]})
        update(sid, {"sessionUpdate": "tool_call", "toolCallId": "c1", "title": "Run the tests", "kind": "execute", "status": "pending", "rawInput": {"command": "make test"}})
        out({"jsonrpc": "2.0", "id": 901, "method": "session/request_permission", "params": {"sessionId": sid, "toolCall": {"toolCallId": "c1"},
             "options": [{"optionId": "yes-once", "name": "Allow", "kind": "allow_once"}, {"optionId": "no-once", "name": "Reject", "kind": "reject_once"}]}})
    elif mid == 901:
        ok = m["result"]["outcome"].get("optionId") == "yes-once"
        update("agent-sess-1", {"sessionUpdate": "tool_call_update", "toolCallId": "c1", "status": "completed" if ok else "failed",
               "content": [{"type": "content", "content": {"type": "text", "text": "ok\n3 passed" if ok else "denied"}}]})
        update("agent-sess-1", {"sessionUpdate": "plan", "entries": [{"content": "Run the tests", "priority": "high", "status": "completed"}]})
        out({"jsonrpc": "2.0", "id": pending.pop("prompt"), "result": {"stopReason": "end_turn"}})
"#;

impl Client {
    fn connect(path: &PathBuf) -> Client {
        Client::over(UnixStream::connect(path).unwrap())
    }
    /// A client on any stream that speaks the frame protocol: the app's socket, or a device's link.
    fn over(s: UnixStream) -> Client {
        s.set_read_timeout(Some(Duration::from_millis(100))).unwrap();
        let mut c = Client { s, buf: Vec::new(), grids: HashMap::new(), modes: HashMap::new(), events: Vec::new(), eof: false };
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
                    self.modes.insert(frame.channel, screen.modes);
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
                Ok(0) => {
                    self.eof = true;
                    return None;
                }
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
const MARK: &str = "printf 'nightkite-%s\\n' ok\n";

#[test]
fn shell_output_reaches_the_client() {
    let d = Daemon::start();
    let mut c = d.client();
    let id = c.open_sh();
    c.type_text(id, MARK);
    c.wait_text(id, "nightkite-ok", 10);
}

#[test]
fn terminal_survives_the_client_and_reattach_gets_a_snapshot() {
    let d = Daemon::start();
    let id = {
        let mut c = d.client();
        let id = c.open_sh();
        c.type_text(id, MARK);
        c.wait_text(id, "nightkite-ok", 10);
        id
    }; // client gone
    let mut c = d.client();
    c.send(&ClientMsg::Attach { id });
    assert_eq!(c.wait_msg(|m| matches!(m, DaemonMsg::Attached { .. } | DaemonMsg::Error { .. })), DaemonMsg::Attached { id });
    c.wait_text(id, "nightkite-ok", 10);
    c.type_text(id, "printf 'nightkite-%s\\n' again\n");
    c.wait_text(id, "nightkite-again", 10);
}

#[test]
fn peek_gives_the_screen_as_text() {
    let d = Daemon::start();
    let mut c = d.client();
    let id = c.open_sh();
    c.type_text(id, "echo peek-$((6*7))\n");
    c.wait_text(id, "peek-42", 5);
    c.send(&ClientMsg::Peek { id });
    let DaemonMsg::Peek { lines, .. } = c.wait_msg(|m| matches!(m, DaemonMsg::Peek { .. })) else { unreachable!() };
    assert!(lines.iter().any(|l| l == "peek-42"), "{lines:?}");
    assert!(lines.last().is_some_and(|l| !l.is_empty()));
}

#[test]
fn the_view_scrolls_back_through_history_and_typing_returns_it() {
    let d = Daemon::start();
    let mut c = d.client();
    let id = c.open_sh();
    c.type_text(id, "i=1; while [ $i -le 60 ]; do printf 'row-%02d\\n' $i; i=$((i+1)); done\n");
    c.wait_text(id, "row-60", 10);
    assert!(!c.grids[&id].2.iter().any(|l| l.contains("row-10")), "row 10 has scrolled off a 24-row screen");
    c.send(&ClientMsg::Scroll { id, lines: 40 });
    c.wait_text(id, "row-10", 5);
    assert_ne!(c.modes[&id] & night_proto::modes::SCROLLED, 0, "the screen says it's scrolled back");
    c.type_text(id, "printf 'back-%s\\n' home\n");
    c.wait_text(id, "back-home", 5);
    assert_eq!(c.modes[&id] & night_proto::modes::SCROLLED, 0, "typing returned it to the bottom");
}

#[test]
fn the_screen_carries_the_programs_modes() {
    let d = Daemon::start();
    let mut c = d.client();
    let id = c.open_sh();
    // Application cursor keys and bracketed paste, as vim and zsh turn them on.
    c.type_text(id, "printf '\\033[?1h\\033[?2004h'; printf 'modes-%s\\n' on\n");
    c.wait_text(id, "modes-on", 5);
    let until = Instant::now() + Duration::from_secs(5);
    while c.modes.get(&id).copied().unwrap_or(0) & night_proto::modes::APP_CURSOR == 0 && c.next(until).is_some() {}
    let m = c.modes[&id];
    assert_ne!(m & night_proto::modes::APP_CURSOR, 0, "DECCKM reaches the client");
    assert_ne!(m & night_proto::modes::BRACKETED_PASTE, 0, "bracketed paste reaches the client");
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
    c.type_text(id, "yes | head -c 20000000; printf 'nightkite-%s\\n' done\n");
    std::thread::sleep(Duration::from_millis(300));
    let started = Instant::now();
    let mut other = d.client(); // handshake while the flood runs
    let other_id = other.open_sh();
    other.type_text(other_id, MARK);
    other.wait_text(other_id, "nightkite-ok", 10);
    assert!(started.elapsed() < Duration::from_secs(5), "second client took {:?}", started.elapsed());
    c.wait_text(id, "nightkite-done", 60);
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
    c.wait_text(id, "nightkite-ok", 10);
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
    let out = Command::new(env!("CARGO_BIN_EXE_nightd")).arg("--socket").arg(&d.socket).output().unwrap();
    assert!(out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("already running"));
    let mut c = d.client(); // the first one still owns the socket
    c.open_sh();
}

impl Client {
    /// Sends with a request id and waits for the reply that carries it (other messages are skipped).
    fn request(&mut self, req: u32, msg: ClientMsg) -> DaemonMsg {
        self.s.write_all(&control(&Request { req: Some(req), msg })).unwrap();
        let until = Instant::now() + Duration::from_secs(10);
        while let Some(f) = self.next(until) {
            if f.kind == KIND_CONTROL {
                let r: Reply = serde_json::from_slice(&f.payload).unwrap();
                if r.req == Some(req) {
                    return r.msg;
                }
                self.events.push(r.msg);
            }
        }
        panic!("no reply to request {req}");
    }
    /// Whether the daemon closes this connection within a few seconds.
    fn cut_off(&mut self) -> bool {
        let until = Instant::now() + Duration::from_secs(5);
        while !self.eof && Instant::now() < until {
            self.next(until);
        }
        self.eof
    }
    /// Waits for an event (no req) matching `want`, including ones already seen.
    fn wait_event(&mut self, want: impl Fn(&DaemonMsg) -> bool) -> DaemonMsg {
        if let Some(i) = self.events.iter().position(&want) {
            return self.events.remove(i);
        }
        self.wait_msg(want)
    }
}

fn folder_and_shell(c: &mut Client, dir: &std::path::Path) -> (u32, Session) {
    let DaemonMsg::FolderChanged { folder } = c.request(1, ClientMsg::AddFolder { path: dir.to_string_lossy().into() }) else { panic!("no folder") };
    let DaemonMsg::SessionChanged { session } = c.request(2, ClientMsg::NewSession { folder: folder.id, agent: Agent::Shell, title: None, prompt: None, chat: false, acp: None, model: None, cols: 80, rows: 24 }) else { panic!("no session") };
    (folder.id, session)
}

#[test]
fn a_session_runs_in_its_folder_and_subscribers_see_it() {
    let d = Daemon::start();
    let dir = d.socket.parent().unwrap().to_path_buf();
    let mut watcher = d.client();
    assert!(matches!(watcher.request(9, ClientMsg::Subscribe), DaemonMsg::State { .. }));

    let mut c = d.client();
    let (_, s) = folder_and_shell(&mut c, &dir);
    let t = s.terminal.expect("running");
    assert_eq!((s.agent, s.state), (Agent::Shell, SessionState::Idle));
    c.type_text(t, "pwd; printf 'nightkite-%s\\n' $NIGHTKITE_SESSION\n");
    c.wait_text(t, &format!("nightkite-{}", s.id), 10);
    let real = std::fs::canonicalize(&dir).unwrap();
    c.wait_text(t, real.to_str().unwrap(), 10);

    let seen = watcher.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.id == s.id));
    assert!(matches!(seen, DaemonMsg::SessionChanged { .. }));

    c.type_text(t, "exit\n");
    let ended = watcher.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.id == s.id && session.state == SessionState::Ended));
    let DaemonMsg::SessionChanged { session } = ended else { unreachable!() };
    assert_eq!(session.terminal, None);
}

#[test]
fn sessions_survive_a_daemon_restart_ended_and_resume() {
    let mut d = Daemon::start();
    let dir = d.socket.parent().unwrap().to_path_buf();
    let id = {
        let mut c = d.client();
        folder_and_shell(&mut c, &dir).1.id
    };
    d.restart();
    let mut c = d.client();
    let DaemonMsg::State { folders, sessions } = c.request(1, ClientMsg::Subscribe) else { panic!("no state") };
    assert_eq!(folders.len(), 1);
    let s = sessions.iter().find(|s| s.id == id).expect("kept");
    assert_eq!((s.state, s.terminal), (SessionState::Ended, None));

    let DaemonMsg::SessionChanged { session } = c.request(2, ClientMsg::ResumeSession { id: id.clone(), cols: 80, rows: 24 }) else { panic!("no resume") };
    let t = session.terminal.expect("running again");
    c.type_text(t, MARK);
    c.wait_text(t, "nightkite-ok", 10);
}

#[test]
fn errors_answer_the_request_that_caused_them() {
    let d = Daemon::start();
    let mut c = d.client();
    assert!(matches!(c.request(7, ClientMsg::NewSession { folder: 99, agent: Agent::Shell, title: None, prompt: None, chat: false, acp: None, model: None, cols: 80, rows: 24 }), DaemonMsg::Error { .. }));
    assert!(matches!(c.request(8, ClientMsg::AddFolder { path: "/definitely/not/here".into() }), DaemonMsg::Error { .. }));
    assert!(matches!(c.request(9, ClientMsg::Attach { id: 1234 }), DaemonMsg::Error { .. }));
}

#[test]
fn watched_folders_send_their_files_and_changes() {
    let d = Daemon::start();
    let dir = d.socket.parent().unwrap().join("tree");
    std::fs::create_dir_all(dir.join("src")).unwrap();
    std::fs::write(dir.join("src/a.rs"), "").unwrap();
    let mut c = d.client();
    let DaemonMsg::FolderChanged { folder } = c.request(1, ClientMsg::AddFolder { path: dir.to_string_lossy().into() }) else { panic!("no folder") };
    assert_eq!(c.request(2, ClientMsg::WatchFiles { folder: folder.id }), DaemonMsg::Done);
    let paths = |m: &DaemonMsg| match m {
        DaemonMsg::Files { files, .. } => files.iter().map(|f| f.path.clone()).collect::<Vec<_>>(),
        _ => vec![],
    };
    let first = c.wait_event(|m| matches!(m, DaemonMsg::Files { .. }));
    assert_eq!(paths(&first), vec!["src", "src/a.rs"]);
    assert!(matches!(first, DaemonMsg::Files { branch: None, truncated: false, .. }), "not a repository");

    std::fs::write(dir.join("src/b.rs"), "").unwrap();
    c.wait_event(|m| paths(m).contains(&"src/b.rs".to_string()));

    assert_eq!(c.request(3, ClientMsg::UnwatchFiles { folder: folder.id }), DaemonMsg::Done);
    assert!(matches!(c.request(4, ClientMsg::WatchFiles { folder: 99 }), DaemonMsg::Error { .. }));
}

#[test]
fn a_repositorys_history_is_read_and_followed() {
    let d = Daemon::start();
    let dir = d.socket.parent().unwrap().join("repo");
    std::fs::create_dir_all(&dir).unwrap();
    let git = |args: &[&str]| assert!(Command::new("git").arg("-C").arg(&dir).args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]).args(args).output().unwrap().status.success(), "{args:?}");
    git(&["init", "-q", "-b", "main"]);
    std::fs::write(dir.join("a.txt"), "one\n").unwrap();
    git(&["add", "."]);
    git(&["commit", "-qm", "First"]);
    let mut c = d.client();
    let DaemonMsg::FolderChanged { folder } = c.request(1, ClientMsg::AddFolder { path: dir.to_string_lossy().into() }) else { panic!("no folder") };
    let logged = |c: &mut Client, req, tips| {
        assert_eq!(c.request(req, ClientMsg::Log { folder: folder.id, tips }), DaemonMsg::Done);
        let DaemonMsg::Logged { tips, commits, problem, .. } = c.wait_event(|m| matches!(m, DaemonMsg::Logged { .. })) else { unreachable!() };
        assert_eq!(problem, None);
        (tips, commits)
    };
    let (tips, commits) = logged(&mut c, 2, None);
    let first = commits.unwrap().remove(0);
    assert_eq!((first.subject.as_str(), first.refs[0].name.as_str()), ("First", "main"));
    assert_eq!(logged(&mut c, 3, Some(tips.clone())).1, None, "nothing moved");

    // A commit made elsewhere is heard of as the folder's files are.
    assert_eq!(c.request(4, ClientMsg::WatchFiles { folder: folder.id }), DaemonMsg::Done);
    c.wait_event(|m| matches!(m, DaemonMsg::Files { .. }));
    std::fs::write(dir.join("a.txt"), "two\n").unwrap();
    git(&["commit", "-qam", "Second"]);
    c.wait_event(|m| matches!(m, DaemonMsg::Files { files, .. } if files.iter().all(|f| f.status.is_none())));
    let second = logged(&mut c, 5, Some(tips)).1.unwrap().remove(0);
    assert_eq!((second.subject.as_str(), &second.parents), ("Second", &vec![first.hash]));

    assert_eq!(c.request(6, ClientMsg::Commit { folder: folder.id, hash: second.hash.clone() }), DaemonMsg::Done);
    let DaemonMsg::Committed { files, .. } = c.wait_event(|m| matches!(m, DaemonMsg::Committed { .. })) else { unreachable!() };
    assert_eq!((files[0].path.as_str(), files[0].added, files[0].removed), ("a.txt", Some(1), Some(1)));
    assert_eq!(c.request(7, ClientMsg::CommitDiff { folder: folder.id, hash: second.hash.clone(), path: "a.txt".into(), old: None }), DaemonMsg::Done);
    let DaemonMsg::Diffed { lines, commit, .. } = c.wait_event(|m| matches!(m, DaemonMsg::Diffed { .. })) else { unreachable!() };
    assert_eq!((lines[1..].to_vec(), commit), (vec!["-one".to_string(), "+two".into()], Some(second.hash)));

    // A linked worktree's commits land in the repository it came from, outside the folder.
    let tree = dir.parent().unwrap().join("tree");
    git(&["worktree", "add", "-q", "-b", "other", tree.to_str().unwrap()]);
    let DaemonMsg::FolderChanged { folder: linked } = c.request(10, ClientMsg::AddFolder { path: tree.to_string_lossy().into() }) else { panic!("no folder") };
    assert_eq!(c.request(11, ClientMsg::WatchFiles { folder: linked.id }), DaemonMsg::Done);
    c.wait_event(|m| matches!(m, DaemonMsg::Files { folder, .. } if *folder == linked.id));
    std::thread::sleep(Duration::from_millis(1500));  // past the listing that follows the watcher's start
    c.events.clear();
    assert!(Command::new("git").arg("-C").arg(&tree).args(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--no-gpg-sign", "--allow-empty", "-m", "Third"]).status().unwrap().success());
    c.wait_event(|m| matches!(m, DaemonMsg::Files { folder, .. } if *folder == linked.id));

    // Whatever goes wrong, there's an answer.
    assert_eq!(c.request(8, ClientMsg::Commit { folder: 99, hash: "x".into() }), DaemonMsg::Done);
    assert!(matches!(c.wait_event(|m| matches!(m, DaemonMsg::Committed { .. })), DaemonMsg::Committed { problem: Some(_), .. }));
}

#[test]
fn pull_requests_are_read_through_gh() {
    // A `gh` that answers from files beside it and writes down what it was asked.
    let home = std::env::temp_dir().join(format!("nightd-gh-{}", std::process::id()));
    std::fs::create_dir_all(home.join("repo")).unwrap();
    let gh = home.join("gh");
    std::fs::write(&gh, r#"#!/bin/sh
cd "$(dirname "$0")"
[ -f out ] && [ -z "$SIGNED" ] && { echo "To get started with GitHub CLI, please run:  gh auth login" >&2; exit 4; }
case "$*" in
  *pulls/7/files*) [ -f broken ] && { echo "gh: Server Error (HTTP 502)" >&2; exit 1; }; echo files >> asked; cat files.json;;
  *pulls/7) cat head.json;;
  *number=7*) cat one.json;;
  *number=*) cat none.json; echo "gh: Could not resolve to a PullRequest with the number of 8." >&2; exit 1;;
  *owner=o*name=r*) cat list.json;;
  *) exit 1;;
esac
"#).unwrap();
    std::fs::set_permissions(&gh, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    let row = r#""number":7,"title":"Faster","state":"OPEN","updatedAt":"2026-12-31T00:00:00Z","author":{"login":"a"},"headRefName":"fast","baseRefName":"main","additions":1,"deletions":1"#;
    std::fs::write(home.join("list.json"), format!(r#"{{"data":{{"viewer":{{"login":"me"}},"repository":{{"open":{{"totalCount":1,"nodes":[{{{row}}}]}},"merged":{{"nodes":[]}}}},"mine":{{"nodes":[]}},"asked":{{"nodes":[{{{row}}}]}}}}}}"#)).unwrap();
    std::fs::write(home.join("one.json"), format!(r#"{{"data":{{"viewer":{{"login":"me"}},"repository":{{"pullRequest":{{{row},"headRefOid":"abcd","body":"Why"}}}}}}}}"#)).unwrap();
    std::fs::write(home.join("none.json"), r#"{"data":{"viewer":{"login":"me"},"repository":{"pullRequest":null}},"errors":[{"type":"NOT_FOUND"}]}"#).unwrap();
    std::fs::write(home.join("files.json"), r#"[{"filename":"a.txt","additions":1,"deletions":1,"patch":"@@ -1 +1 @@\n-one\n+two"}]"#).unwrap();

    std::fs::write(home.join("head.json"), r#"{"head":{"sha":"abcd"}}"#).unwrap();
    // A login shell with something to say, whose settings are what signs `gh` in once `shell` exists.
    let shell = home.join("sh");
    std::fs::write(&shell, "#!/bin/sh\ncd \"$(dirname \"$0\")\"\necho Hello\n[ -f shell ] && export SIGNED=1\nexec /bin/sh -c \"$4\"\n").unwrap();
    std::fs::set_permissions(&shell, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();

    let d = Daemon::start_with(&[("NIGHTKITE_GH", &gh), ("SHELL", &shell)]);
    let git = |args: &[&str]| assert!(Command::new("git").arg("-C").arg(home.join("repo")).args(args).output().unwrap().status.success(), "{args:?}");
    git(&["init", "-q"]);
    let mut c = d.client();
    let DaemonMsg::FolderChanged { folder } = c.request(1, ClientMsg::AddFolder { path: home.join("repo").to_string_lossy().into() }) else { panic!("no folder") };
    let folder = folder.id;
    let list = |c: &mut Client, req| {
        assert_eq!(c.request(req, ClientMsg::Pulls { folder }), DaemonMsg::Done);
        c.wait_event(|m| matches!(m, DaemonMsg::PullList { .. }))
    };
    assert!(matches!(list(&mut c, 2), DaemonMsg::PullList { problem: Some(p), need: None, .. } if p.contains("isn’t on GitHub")));
    git(&["remote", "add", "origin", "git@github.com:o/r.git"]);
    let DaemonMsg::PullList { me, open, pulls, problem: None, .. } = list(&mut c, 3) else { panic!("no list") };
    assert_eq!((me.as_str(), open, pulls.len(), pulls[0].asked), ("me", 1, 1, true));

    let read = |c: &mut Client, req, number| {
        assert_eq!(c.request(req, ClientMsg::Pull { folder, number }), DaemonMsg::Done);
        c.wait_event(|m| matches!(m, DaemonMsg::PullRead { .. }))
    };
    for req in [4, 5] {
        let DaemonMsg::PullRead { pull: Some(p), .. } = read(&mut c, req, 7) else { panic!("no pull request") };
        assert_eq!(p.body, "Why");
        let DaemonMsg::PullFiles { number: 7, hash, files, problem: None, .. } = c.wait_event(|m| matches!(m, DaemonMsg::PullFiles { .. })) else { panic!("no files") };
        assert_eq!((hash.as_str(), files[0].path.as_str()), ("abcd", "a.txt"));
    }
    assert_eq!(c.request(6, ClientMsg::PullDiff { folder, number: 7, hash: "abcd".into(), path: "a.txt".into() }), DaemonMsg::Done);
    let DaemonMsg::Diffed { lines, commit, .. } = c.wait_event(|m| matches!(m, DaemonMsg::Diffed { .. })) else { unreachable!() };
    assert_eq!((lines[1..].to_vec(), commit.as_deref()), (vec!["-one".to_string(), "+two".into()], Some("abcd")));
    assert_eq!(std::fs::read_to_string(home.join("asked")).unwrap(), "files\n", "the files of a commit already read come from memory");
    assert_eq!(c.request(10, ClientMsg::PullDiff { folder, number: 7, hash: "old".into(), path: "a.txt".into() }), DaemonMsg::Done);
    let DaemonMsg::Diffed { lines, .. } = c.wait_event(|m| matches!(m, DaemonMsg::Diffed { .. })) else { unreachable!() };
    assert!(lines[0].contains("has just changed"), "a commit pushed over isn't shown with the new one's files: {lines:?}");

    // Its files can fail without what's said about it: a new commit's, since the last one's are remembered.
    let one = std::fs::read_to_string(home.join("one.json")).unwrap();
    std::fs::write(home.join("one.json"), one.replace("abcd", "ef01")).unwrap();
    std::fs::write(home.join("broken"), "").unwrap();
    assert!(matches!(read(&mut c, 12, 7), DaemonMsg::PullRead { pull: Some(p), problem: None, .. } if p.hash == "ef01"));
    assert!(matches!(c.wait_event(|m| matches!(m, DaemonMsg::PullFiles { .. })), DaemonMsg::PullFiles { hash, files, problem: Some(_), .. } if hash == "ef01" && files.is_empty()));

    assert!(matches!(read(&mut c, 7, 8), DaemonMsg::PullRead { number: 8, pull: None, problem: Some(p), .. } if p.contains("no pull request")));
    std::fs::write(home.join("out"), "").unwrap();
    assert!(matches!(list(&mut c, 8), DaemonMsg::PullList { need: Some(night_proto::GhNeed::SignIn), .. }));
    std::fs::write(home.join("shell"), "").unwrap();
    assert!(matches!(list(&mut c, 11), DaemonMsg::PullList { open: 1, need: None, problem: None, .. }), "signed in by what the shell sets");
    std::fs::remove_dir_all(&home).unwrap();
    assert!(matches!(read(&mut c, 9, 7), DaemonMsg::PullRead { pull: None, problem: Some(_), .. }));
}

#[test]
fn hooks_move_a_running_session_through_its_states() {
    let d = Daemon::start();
    let dir = d.socket.parent().unwrap().to_path_buf();
    let mut watcher = d.client();
    assert!(matches!(watcher.request(9, ClientMsg::Subscribe), DaemonMsg::State { .. }));
    let mut c = d.client();
    let (_, s) = folder_and_shell(&mut c, &dir);
    let hook = |event: &str| {
        let mut child = Command::new(env!("CARGO_BIN_EXE_nightd"))
            .arg("hook")
            .env("NIGHTKITE_SOCKET", &d.socket)
            .env("NIGHTKITE_SESSION", &s.id)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(event.as_bytes()).unwrap();
        let out = child.wait_with_output().unwrap();
        assert!(out.status.success() && out.stdout.is_empty(), "a hook never gets in Claude's way");
    };
    let state_is = |w: &mut Client, state: SessionState, detail: &str| {
        w.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.id == s.id && session.state == state && session.detail == detail));
    };
    hook(r#"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"cargo test"}}"#);
    state_is(&mut watcher, SessionState::Working, "Running cargo test");
    hook(r#"{"hook_event_name":"Notification","notification_type":"permission_prompt","message":"Claude needs your permission to use Bash"}"#);
    state_is(&mut watcher, SessionState::NeedsYou, "Claude needs your permission to use Bash");
    // A parallel tool starting doesn't hide the question, and a repeat changes nothing: the next change is Idle.
    hook(r#"{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/a/b"}}"#);
    hook(r#"{"hook_event_name":"Notification","notification_type":"permission_prompt","message":"Claude needs your permission to use Bash"}"#);
    hook(r#"{"hook_event_name":"Stop"}"#);
    let next = watcher.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.id == s.id));
    assert!(matches!(&next, DaemonMsg::SessionChanged { session } if session.state == SessionState::Idle), "{next:?}");
    hook("not json"); // ignored, still exits 0
}

/// A stand-in for `claude -p` speaking stream-json: on a message it streams a reply, calls Bash, asks to, and
/// finishes once answered. It logs its arguments, so a test can see how it was started.
const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, sys
open(os.environ["FAKE_LOG"], "a").write(" ".join(sys.argv[1:]) + "\n")
def out(o): print(json.dumps(o), flush=True)
print("a shell greeting that is not JSON", flush=True)
for line in sys.stdin:
    m = json.loads(line)
    t, r = m.get("type"), m.get("request", {})
    if t == "control_request" and r.get("subtype") == "initialize":
        out({"type": "control_response", "response": {"subtype": "success", "request_id": m["request_id"]}})
    elif t == "user":
        if m["message"]["content"] == "fail":
            print("boom: no credits", file=sys.stderr, flush=True); sys.exit(3)
        out({"type": "stream_event", "event": {"type": "content_block_start", "content_block": {"type": "text", "text": ""}}})
        for d in ["On ", "it."]:
            out({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": d}}})
        out({"type": "assistant", "message": {"content": [{"type": "text", "text": "On it."}]}})
        out({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "make test"}}]}})
        out({"type": "control_request", "request_id": "r1", "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "make test"}}})
    elif t == "control_response":
        allow = m["response"]["response"]["behavior"] == "allow"
        out({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t1", "content": "ok\n3 passed" if allow else "denied", "is_error": not allow}]}})
        out({"type": "result", "subtype": "success", "is_error": False, "duration_ms": 2000})
"#;

impl Client {
    /// Applies `Chat` messages for `session` to `items` until `done` holds.
    fn chat_until(&mut self, session: &str, items: &mut std::collections::BTreeMap<u32, ChatKind>, done: impl Fn(&std::collections::BTreeMap<u32, ChatKind>) -> bool) {
        let until = Instant::now() + Duration::from_secs(10);
        loop {
            let pending: Vec<DaemonMsg> = std::mem::take(&mut self.events);
            for m in pending {
                match m {
                    DaemonMsg::Chat { session: s, items: new, reset } if s == session => {
                        if reset {
                            items.clear();
                        }
                        items.extend(new.into_iter().map(|i| (i.id, i.kind)));
                    }
                    DaemonMsg::ChatAppend { session: s, item, at, text: more } if s == session => {
                        if let Some(ChatKind::Text { text } | ChatKind::Thinking { text, .. }) = items.get_mut(&item)
                            && text.len() == at as usize
                        {
                            text.push_str(&more);
                        }
                    }
                    other => self.events.push(other),
                }
            }
            if done(items) {
                return;
            }
            assert!(Instant::now() < until, "chat never got there: {items:?}");
            if let Some(f) = self.next(Instant::now() + Duration::from_millis(200)) {
                if f.kind == KIND_CONTROL {
                    self.events.push(serde_json::from_slice::<Reply>(&f.payload).unwrap().msg);
                }
            }
        }
    }
}

#[test]
fn a_chat_session_streams_asks_and_resumes() {
    let base = std::env::temp_dir().join(format!("nightkite-chat-{}", std::process::id()));
    let (home, folder) = (base.join("home"), base.join("proj"));
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir_all(&folder).unwrap();
    let folder = std::fs::canonicalize(&folder).unwrap();
    let fake = base.join("claude");
    std::fs::write(&fake, FAKE_CLAUDE).unwrap();
    std::fs::set_permissions(&fake, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    let log = base.join("argv.log");
    std::fs::write(home.join(".claude.json"), serde_json::json!({"projects": {folder.to_string_lossy(): {"hasTrustDialogAccepted": true}}}).to_string()).unwrap();
    let d = Daemon::start_with(&[("HOME", &home), ("SHELL", std::path::Path::new("/bin/sh")), ("NIGHTKITE_CLAUDE", &fake), ("FAKE_LOG", &log)]);

    let mut w = d.client();
    assert!(matches!(w.request(1, ClientMsg::Subscribe), DaemonMsg::State { .. }));
    let mut c = d.client();
    let DaemonMsg::FolderChanged { folder: f } = c.request(1, ClientMsg::AddFolder { path: folder.to_string_lossy().into() }) else { panic!() };
    let new = ClientMsg::NewSession { folder: f.id, agent: Agent::Claude, title: None, prompt: Some("run the tests".into()), chat: true, acp: None, model: None, cols: 80, rows: 24 };
    let DaemonMsg::SessionChanged { session: s } = c.request(2, new) else { panic!("no session") };
    assert!(s.chat && s.state == SessionState::Working, "{s:?}");

    assert_eq!(c.request(3, ClientMsg::ChatAttach { session: s.id.clone() }), DaemonMsg::Done);
    let mut items = Default::default();
    c.chat_until(&s.id, &mut items, |i| i.values().any(|k| matches!(k, ChatKind::Ask { .. })));
    w.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.state == SessionState::NeedsYou && session.detail == "Wants to run make test"));
    assert!(matches!(c.request(40, ClientMsg::ChatSend { session: s.id.clone(), text: "and also".into(), images: vec![] }), DaemonMsg::Error { .. }), "a question waits first");
    assert_eq!(c.request(4, ClientMsg::ChatAnswer { session: s.id.clone(), request: "r1".into(), allow: true }), DaemonMsg::Done);
    c.chat_until(&s.id, &mut items, |i| i.values().any(|k| matches!(k, ChatKind::Meta { .. })));
    w.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.state == SessionState::Idle));
    let want = vec![
        ChatKind::User { text: "run the tests".into(), images: vec![] },
        ChatKind::Text { text: "On it.".into() },
        ChatKind::Tool { tool: "Bash".into(), arg: "make test".into(), result: Some("3 passed".into()), failed: false, diff: vec![], added: 0, removed: 0, note: String::new(), output: vec!["ok".into(), "3 passed".into()], at: 0, took: 0 },
        ChatKind::Ask { request: "r1".into(), tool: "Bash".into(), title: "Allow Claude to run this command?".into(), arg: "make test".into(), allowed: Some(true) },
        ChatKind::Meta { text: "Worked for 2s".into() },
    ];
    // When the tool ran is the clock's; that it was stamped is enough.
    let unclocked = |items: &std::collections::BTreeMap<u32, ChatKind>| -> Vec<ChatKind> {
        items
            .values()
            .cloned()
            .map(|k| match k {
                ChatKind::Tool { tool, arg, result, failed, diff, added, removed, note, output, at, .. } => {
                    assert!(at > 0, "stamped with when it started");
                    ChatKind::Tool { tool, arg, result, failed, diff, added, removed, note, output, at: 0, took: 0 }
                }
                k => k,
            })
            .collect()
    };
    assert_eq!(unclocked(&items), want);
    assert!(matches!(c.request(5, ClientMsg::ChatAnswer { session: s.id.clone(), request: "r1".into(), allow: true }), DaemonMsg::Error { .. }), "answered once");

    // A client that comes later gets the whole conversation.
    let mut late = d.client();
    late.request(1, ClientMsg::ChatAttach { session: s.id.clone() });
    let mut seen = Default::default();
    late.chat_until(&s.id, &mut seen, |i| i.len() == 5);
    assert_eq!(unclocked(&seen), want);

    // Ended, a message starts it again on the same conversation (Claude saved it); a failure says why.
    let munged: String = folder.to_string_lossy().chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
    let transcripts = home.join(".claude/projects").join(munged);
    std::fs::create_dir_all(&transcripts).unwrap();
    std::fs::write(transcripts.join(format!("{}.jsonl", s.id)), "{}\n").unwrap();
    c.request(6, ClientMsg::EndSession { id: s.id.clone() });
    w.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.state == SessionState::Ended));
    assert!(matches!(c.request(7, ClientMsg::ChatSend { session: s.id.clone(), text: "fail".into(), images: vec![] }), DaemonMsg::SessionChanged { .. }));
    c.chat_until(&s.id, &mut items, |i| i.values().any(|k| matches!(k, ChatKind::Meta { text } if text == "Claude stopped: boom: no credits")));
    let argv = std::fs::read_to_string(&log).unwrap();
    // Chats only: a quick look at what Claude offers (no session) runs it too.
    let runs: Vec<&str> = argv.lines().filter(|l| l.contains("--session-id") || l.contains("--resume")).collect();
    assert!(runs.len() == 2 && runs[0].contains(&format!("--session-id {}", s.id)) && runs[1].contains(&format!("--resume {}", s.id)), "{argv}");

    // Switching to the terminal restarts it there, resuming.
    w.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.state == SessionState::Ended));
    let DaemonMsg::SessionChanged { session: t } = c.request(8, ClientMsg::SetView { session: s.id.clone(), chat: false }) else { panic!() };
    assert!(!t.chat);
    let _ = std::fs::remove_dir_all(&base);
}

/// The pid a shell prints after `pid-`, once it's on screen.
fn shell_pid(c: &mut Client, t: u32) -> String {
    c.type_text(t, "printf 'p%sd-%s-\\n' i $$\n"); // prints pid-…, which the typed line doesn't contain
    c.wait_text(t, "pid-", 10);
    let line = c.grids[&t].2.iter().find(|l| l.starts_with("pid-")).unwrap().clone();
    line.trim_start_matches("pid-").split('-').next().unwrap().to_string()
}

#[test]
fn a_takeover_keeps_terminals_running_with_the_same_program() {
    let mut d = Daemon::start();
    let dir = d.socket.parent().unwrap().to_path_buf();
    let (s, pid) = {
        let mut c = d.client();
        let (_, s) = folder_and_shell(&mut c, &dir);
        let pid = shell_pid(&mut c, s.terminal.unwrap());
        (s, pid)
    };
    let new = Command::new(env!("CARGO_BIN_EXE_nightd")).arg("--socket").arg(&d.socket).arg("--takeover").stderr(Stdio::null()).spawn().unwrap();
    // The old daemon goes once it has handed over.
    let deadline = Instant::now() + Duration::from_secs(10);
    while d.child.try_wait().unwrap().is_none() {
        assert!(Instant::now() < deadline, "the old daemon never left");
        std::thread::sleep(Duration::from_millis(20));
    }
    d.child = new;

    let mut c = d.client();
    let DaemonMsg::State { sessions, .. } = c.request(1, ClientMsg::Subscribe) else { panic!("no state") };
    let kept = sessions.iter().find(|x| x.id == s.id).unwrap();
    assert_eq!(kept.terminal, s.terminal, "still in its terminal");
    assert_ne!(kept.state, SessionState::Ended);
    let t = s.terminal.unwrap();
    assert_eq!(c.request(2, ClientMsg::Attach { id: t }), DaemonMsg::Attached { id: t });
    c.wait_text(t, &format!("pid-{pid}-"), 10); // the screen came across
    c.type_text(t, "printf 'again-%s-\\n' $$\n");
    c.wait_text(t, &format!("again-{pid}-"), 10); // the same shell, still taking input

    // New terminals don't reuse its id.
    let other = c.open_sh();
    assert!(other > t);
}

#[test]
fn a_handover_that_is_never_acked_changes_nothing() {
    let d = Daemon::start();
    let mut c = d.client();
    let t = c.open_sh();
    {
        let mut s = UnixStream::connect(&d.socket).unwrap();
        s.write_all(&encode_frame(KIND_CONTROL, 0, b"nightd-handover-1")).unwrap();
        let mut head = [0u8; 9];
        s.read_exact(&mut head).unwrap(); // the manifest is on its way
    } // and then the new daemon is gone
    std::thread::sleep(Duration::from_millis(300));
    c.type_text(t, MARK);
    c.wait_text(t, "nightkite-ok", 10);
    let mut again = d.client();
    again.open_sh();
}

// ---- Relay: a device on this Mac, over QUIC on 127.0.0.1, using the phone's own code (night-remote) ------

use night_remote::link::{self, Handshaken, Mac};
use night_remote::wire;

fn keys() -> snow::Keypair {
    snow::Builder::new(wire::CONNECT.parse().unwrap()).generate_keypair().unwrap()
}

/// Reaches the Mac and runs the handshake, as the phone does (direct, then through the relay).
fn dial(rt: &tokio::runtime::Runtime, mac: &Mac, me: &snow::Keypair, secret: Option<&[u8; 32]>, name: &str) -> std::io::Result<Handshaken> {
    rt.block_on(async { tokio::time::timeout(Duration::from_secs(8), link::dial(mac, &me.private, secret, name)).await.map_err(std::io::Error::other)? })
}

/// The Mac's verdict; let in, the device as a client speaking the frame protocol.
fn verdict(rt: &tokio::runtime::Runtime, h: Handshaken) -> Option<Client> {
    let link = rt.block_on(h.verdict()).unwrap()?;
    let socket = rt.block_on(async { link.pump() }).unwrap();
    Some(Client::over(socket))
}

/// Pairs through the C functions the iPhone app calls: the digits, then (after `confirm`) the device's socket.
fn pair_via_c(url: &str, me: &snow::Keypair, name: &str, confirm: impl FnOnce(&str)) -> Result<Client, String> {
    use night_remote::ffi::*;
    use std::ffi::{CStr, CString};
    use std::os::fd::FromRawFd;
    let text = |b: &[std::ffi::c_char]| unsafe { CStr::from_ptr(b.as_ptr()) }.to_string_lossy().into_owned();
    let mut out = NightResult { digits: [0; 8], via: [0; 64], error: [0; 256] };
    let (url, name) = (CString::new(url).unwrap(), CString::new(name).unwrap());
    let link = unsafe { night_dial(url.as_ptr(), me.private.as_ptr(), name.as_ptr(), true, &mut out) };
    if link.is_null() {
        return Err(text(&out.error));
    }
    assert_eq!(text(&out.via), "direct, on this Mac");
    confirm(&text(&out.digits));
    let fd = unsafe { night_verdict(link, &mut out) };
    if fd < 0 {
        return Err(text(&out.error));
    }
    Ok(Client::over(unsafe { UnixStream::from_raw_fd(fd) }))
}

fn offer(c: &mut Client, req: u32) -> (String, Mac, [u8; 32]) {
    let DaemonMsg::RelayOffer { url, .. } = c.request(req, ClientMsg::RelayPair { name: Some("Heet’s MacBook Pro".into()) }) else { panic!("no pairing code") };
    let (mac, secret) = link::parse(&url).unwrap();
    (url, mac, secret.unwrap())
}

#[test]
fn a_device_pairs_watches_and_acts_only_when_allowed() {
    // A stand-in Claude, for the agent the device starts.
    let fake = std::env::temp_dir().join(format!("nightkite-device-claude-{}", std::process::id()));
    std::fs::write(&fake, "#!/bin/sh\nsleep 30\n").unwrap();
    std::fs::set_permissions(&fake, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    let d = Daemon::start_with(&[("NIGHTKITE_DEVICE_ADDR", std::path::Path::new("127.0.0.1:0")), ("NIGHTKITE_CLAUDE", &fake)]);
    let mut c = d.client();
    c.request(1, ClientMsg::Subscribe);
    assert!(matches!(c.wait_event(|m| matches!(m, DaemonMsg::Relay { .. })), DaemonMsg::Relay { connect: false, port: None, .. }));
    assert!(matches!(c.request(2, ClientMsg::RelayPair { name: None }), DaemonMsg::Error { .. }), "no code while devices can't connect");

    c.request(3, ClientMsg::RelaySet { connect: Some(true), answer: None, server: None });
    let DaemonMsg::Relay { port: Some(port), .. } = c.wait_event(|m| matches!(m, DaemonMsg::Relay { port: Some(_), .. })) else { unreachable!() };
    let (url, mac, secret) = offer(&mut c, 4);
    assert!(url.contains("&name=Heet%E2%80%99s%20MacBook%20Pro"), "the Mac's name, escaped: {url}");
    assert_eq!((mac.port, mac.hosts.clone()), (Some(port), vec!["127.0.0.1".parse().unwrap()]));

    let rt = tokio::runtime::Runtime::new().unwrap();
    let me = keys();
    assert!(dial(&rt, &mac, &me, Some(&[7; 32]), "Wrong code").is_err(), "a wrong secret fails the handshake");
    assert!(dial(&rt, &mac, &me, None, "Stranger").is_err(), "an unpaired device is turned away");

    // Pairing through the C functions: both screens show the same digits, and the Mac's yes lets the device in.
    let mut seen = None;
    let mut device = pair_via_c(&url, &me, "Test phone", |digits| {
        // The status names the waiting device first; the app shows its prompt only while it does.
        c.wait_event(|m| matches!(m, DaemonMsg::Relay { pairing: Some(p), .. } if p == digits));
        let DaemonMsg::RelayPairing { name, digits: shown } = c.wait_event(|m| matches!(m, DaemonMsg::RelayPairing { .. })) else { unreachable!() };
        assert_eq!((name.as_str(), shown.as_str()), ("Test phone", digits), "both screens show the same digits");
        assert!(matches!(c.request(5, ClientMsg::RelayConfirm { digits: "no".into(), accept: true }), DaemonMsg::Error { .. }), "a confirm names the digits it answers");
        c.request(5, ClientMsg::RelayConfirm { digits: shown.clone(), accept: true });
        seen = Some(shown);
    })
    .unwrap();
    assert!(seen.is_some());
    assert!(dial(&rt, &mac, &me, Some(&secret), "Again").is_err(), "a pairing code works once");

    // A device that gives up while you look: Relay's status stops naming it, so the app drops its prompt.
    let (_, _, second) = offer(&mut c, 8);
    let quitter = dial(&rt, &mac, &keys(), Some(&second), "Quitter").unwrap();
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { pairing: Some(_), .. }));
    quitter.close();
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { pairing: None, .. }));

    // Watching: the ordinary frame protocol, through the sealed link. Online once it has sent something.
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { devices, .. } if devices.len() == 1 && devices[0].online));
    assert!(matches!(device.request(1, ClientMsg::Subscribe), DaemonMsg::State { .. }));
    let t = c.open_sh();
    assert!(matches!(device.request(2, ClientMsg::Attach { id: t }), DaemonMsg::Attached { .. } | DaemonMsg::Done));
    c.type_text(t, MARK);
    device.wait_text(t, "nightkite-ok", 10);

    // Acting needs the second switch.
    let typed = "printf 'dev-%s\\n' typed\n";
    device.type_text(t, typed);
    assert!(matches!(device.request(4, ClientMsg::Open { program: Some("/bin/sh".into()), args: vec![], cwd: None, cols: 80, rows: 24 }), DaemonMsg::Error { .. }));
    assert!(matches!(device.request(5, ClientMsg::RelayForget { key: wire::hex(&me.public) }), DaemonMsg::Error { .. }));
    let dir = d.socket.parent().unwrap().to_string_lossy().into_owned();
    let DaemonMsg::FolderChanged { folder } = c.request(9, ClientMsg::AddFolder { path: dir }) else { panic!("no folder") };
    let start = || ClientMsg::NewSession { folder: folder.id, agent: Agent::Claude, title: Some("From the phone".into()), prompt: None, chat: false, acp: None, model: None, cols: 80, rows: 24 };
    assert!(matches!(device.request(6, start()), DaemonMsg::Error { .. }), "starting agents is off too"); 
    std::thread::sleep(Duration::from_millis(300));
    device.send(&ClientMsg::Peek { id: t });
    let DaemonMsg::Peek { lines, .. } = device.wait_msg(|m| matches!(m, DaemonMsg::Peek { .. })) else { unreachable!() };
    assert!(!lines.iter().any(|l| l.contains("dev-typed")), "typing is ignored while answering is off");
    assert!(matches!(device.wait_event(|m| matches!(m, DaemonMsg::Error { .. })), DaemonMsg::Error { message } if message.contains("turned off")), "and the device is told why");
    c.request(6, ClientMsg::RelaySet { connect: None, answer: Some(true), server: None });
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { answer: true, .. }));
    device.type_text(t, typed);
    device.wait_text(t, "dev-typed", 10);
    assert!(matches!(device.request(7, start()), DaemonMsg::SessionChanged { session } if session.title == "From the phone"), "and now it may start one");
    let shell = ClientMsg::NewSession { folder: folder.id, agent: Agent::Shell, title: None, prompt: None, chat: false, acp: None, model: None, cols: 80, rows: 24 };
    assert!(matches!(device.request(8, shell), DaemonMsg::Error { .. }), "but never a bare shell");
    let (_, mac_shell) = folder_and_shell(&mut c, d.socket.parent().unwrap());
    c.request(10, ClientMsg::EndSession { id: mac_shell.id.clone() });
    assert!(matches!(device.request(9, ClientMsg::ResumeSession { id: mac_shell.id, cols: 80, rows: 24 }), DaemonMsg::Error { .. }), "nor bring one back");

    // Forgetting a device disconnects it at once, and it can't come back.
    c.request(7, ClientMsg::RelayForget { key: wire::hex(&me.public) });
    assert!(device.cut_off(), "a forgotten device is cut off");
    assert!(dial(&rt, &mac, &me, None, "Back").is_err());
}

#[test]
fn a_device_reaches_the_mac_through_its_relay_server() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let token = "relay-test-token-0123";
    let relay_port = {
        let _in = rt.enter();
        let endpoint = quinn::Endpoint::server(nightkite_relay::server_config().unwrap(), "127.0.0.1:0".parse().unwrap()).unwrap();
        let port = endpoint.local_addr().unwrap().port();
        rt.spawn(nightkite_relay::serve(endpoint, token.into()));
        port
    };
    let d = Daemon::start_with(&[("NIGHTKITE_DEVICE_ADDR", std::path::Path::new("127.0.0.1:0"))]);
    let mut c = d.client();
    c.request(1, ClientMsg::Subscribe);
    assert!(matches!(c.request(2, ClientMsg::RelaySet { connect: Some(true), answer: None, server: Some("nowhere".into()) }), DaemonMsg::Error { .. }), "not token@host:port");

    // A wrong token: the relay says why, and the Mac shows it.
    c.request(3, ClientMsg::RelaySet { connect: Some(true), answer: None, server: Some(format!("wrong-token-0123456789@127.0.0.1:{relay_port}")) });
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { reached: false, problem: Some(p), .. } if p.contains("token")));
    let server = format!("{token}@127.0.0.1:{relay_port}");
    c.request(4, ClientMsg::RelaySet { connect: None, answer: None, server: Some(server.clone()) });
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { reached: true, server: Some(s), .. } if *s == server));

    // The pairing code says how to find the relay. Away from the Mac's network (no direct way), the device pairs
    // through it as it would directly.
    let (_, mac, secret) = offer(&mut c, 5);
    let far = Mac { port: None, hosts: vec![], ..mac };
    assert!(far.relay.is_some());
    let me = keys();
    let h = dial(&rt, &far, &me, Some(&secret), "Far phone").unwrap();
    assert_eq!(h.via, link::Via::Relay);
    let digits = h.digits.clone();
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { pairing: Some(p), .. } if *p == digits));
    c.request(6, ClientMsg::RelayConfirm { digits, accept: true });
    let mut device = verdict(&rt, h).expect("let in");
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { devices, .. } if devices.len() == 1 && devices[0].online));
    assert!(matches!(device.request(1, ClientMsg::Subscribe), DaemonMsg::State { .. }));

    // A device that hangs up mid-pairing, far away: the relay passes that on, so the prompt goes at once.
    let (_, _, second) = offer(&mut c, 7);
    let quitter = dial(&rt, &far, &keys(), Some(&second), "Quitter").unwrap();
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { pairing: Some(_), .. }));
    quitter.close();
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { pairing: None, .. }));

    // Turned off: the Mac leaves the relay, and devices there find it offline.
    c.request(8, ClientMsg::RelaySet { connect: Some(false), answer: None, server: None });
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { connect: false, reached: false, .. }));
    assert!(device.cut_off(), "its device is cut off with it");
    let refused = dial(&rt, &far, &me, None, "Back").err().unwrap();
    assert!(refused.to_string().contains("isn't connected to its relay"), "{refused}");
}

#[test]
fn relay_comes_back_on_the_same_port_after_a_handover() {
    let port = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let addr = format!("127.0.0.1:{port}");
    let mut d = Daemon::start_with(&[("NIGHTKITE_DEVICE_ADDR", std::path::Path::new(&addr))]);
    let mut c = d.client();
    c.request(1, ClientMsg::Subscribe);
    c.request(2, ClientMsg::RelaySet { connect: Some(true), answer: None, server: None });
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { port: Some(p), .. } if *p == port));
    let new = Command::new(env!("CARGO_BIN_EXE_nightd")).arg("--socket").arg(&d.socket).arg("--takeover").env("NIGHTKITE_DEVICE_ADDR", &addr).stderr(Stdio::null()).spawn().unwrap();
    let deadline = Instant::now() + Duration::from_secs(10);
    while d.child.try_wait().unwrap().is_none() {
        assert!(Instant::now() < deadline, "the old daemon never left");
        std::thread::sleep(Duration::from_millis(20));
    }
    d.child = new;
    let mut c = d.client();
    c.request(1, ClientMsg::Subscribe);
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { port: Some(p), .. } if *p == port));
}

/// Claude's models reach New Agent, asked afresh each time, and the one picked starts the session: in chat, before the
/// prompt; in a terminal, on its command line.
#[test]
fn a_new_session_starts_with_the_model_you_picked() {
    const FAKE: &str = r#"#!/usr/bin/env python3
import json, os, sys
log = open(os.environ["FAKE_LOG"], "a", buffering=1)
log.write(" ".join(sys.argv[1:]) + "\n")
if "--input-format" not in sys.argv: sys.exit(0)
for line in sys.stdin:
    m = json.loads(line)
    r = m.get("request", {})
    if r.get("subtype") == "initialize":
        names = open(os.environ["FAKE_MODELS"]).read().split()
        ms = [{"value": "default", "resolvedModel": "full-" + names[0]}] + [{"value": n, "resolvedModel": "full-" + n, "displayName": n.title()} for n in names]
        print(json.dumps({"type": "control_response", "response": {"subtype": "success", "request_id": m["request_id"], "response": {"models": ms}}}), flush=True)
    elif r.get("subtype") == "set_model": log.write("set " + r["model"] + "\n")
    elif m.get("type") == "user": log.write("user\n")
"#;
    let base = std::env::temp_dir().join(format!("nightkite-model-{}", std::process::id()));
    let (home, folder) = (base.join("home"), base.join("proj"));
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir_all(&folder).unwrap();
    let folder = std::fs::canonicalize(&folder).unwrap();
    let (fake, log, names) = (base.join("claude"), base.join("log"), base.join("models"));
    std::fs::write(&fake, FAKE).unwrap();
    std::fs::set_permissions(&fake, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    std::fs::write(&names, "opus sonnet").unwrap();
    std::fs::write(home.join(".claude.json"), serde_json::json!({"projects": {folder.to_string_lossy(): {"hasTrustDialogAccepted": true}}}).to_string()).unwrap();
    let d = Daemon::start_with(&[("HOME", &home), ("SHELL", std::path::Path::new("/bin/sh")), ("NIGHTKITE_CLAUDE", &fake), ("FAKE_LOG", &log), ("FAKE_MODELS", &names)]);
    let mut c = d.client();
    assert!(matches!(c.request(1, ClientMsg::Subscribe), DaemonMsg::State { .. }));
    let DaemonMsg::FolderChanged { folder: f } = c.request(2, ClientMsg::AddFolder { path: folder.to_string_lossy().into() }) else { panic!() };

    let offers = |m: &DaemonMsg, want: &[&str]| matches!(m, DaemonMsg::Models { models, model } if model == want[0] && models.iter().map(|m| m.id.as_str()).eq(want.iter().copied()));
    assert!(matches!(c.request(3, ClientMsg::FindModels), DaemonMsg::Models { models, .. } if models.is_empty()), "never asked");
    c.wait_event(|m| offers(m, &["opus", "sonnet"]));
    std::fs::write(&names, "newer opus sonnet").unwrap(); // Claude was updated
    c.request(4, ClientMsg::FindModels);
    c.wait_event(|m| offers(m, &["newer", "opus", "sonnet"]));

    let new = |model: &str, chat| ClientMsg::NewSession { folder: f.id, agent: Agent::Claude, title: None, prompt: Some("hi".into()), chat, acp: None, model: Some(model.into()), cols: 80, rows: 24 };
    let logged = |want: &str| {
        let end = std::time::Instant::now() + Duration::from_secs(10);
        while !std::fs::read_to_string(&log).unwrap_or_default().contains(want) {
            assert!(std::time::Instant::now() < end, "no {want:?} in {:?}", std::fs::read_to_string(&log));
            std::thread::sleep(Duration::from_millis(50));
        }
    };
    assert!(matches!(c.request(5, new("gone", true)), DaemonMsg::Error { .. }), "only one it offers");
    // This chat's Claude is from before the update, but what New Agent offers stays the fresh answer.
    std::fs::write(&names, "opus sonnet").unwrap();
    let DaemonMsg::SessionChanged { session } = c.request(6, new("sonnet", true)) else { panic!("no chat") };
    logged("set sonnet\nuser\n");
    c.request(7, ClientMsg::ChatAttach { session: session.id.clone() });
    c.wait_event(|m| matches!(m, DaemonMsg::ChatInfo { info, .. } if info.model == "sonnet" && info.models.len() == 2));
    assert!(offers(&c.request(8, ClientMsg::FindModels), &["newer", "opus", "sonnet"]), "one chat's pick isn't Claude's default");
    assert!(matches!(c.request(9, new("sonnet", false)), DaemonMsg::SessionChanged { .. }));
    logged("--model=sonnet");
    // Started again before Claude saved a conversation, it's still the one picked.
    c.request(10, ClientMsg::EndSession { id: session.id.clone() });
    c.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session: s } if s.id == session.id && s.state == SessionState::Ended));
    c.request(11, ClientMsg::ResumeSession { id: session.id, cols: 80, rows: 24 });
    let end = std::time::Instant::now() + Duration::from_secs(10);
    while std::fs::read_to_string(&log).unwrap().matches("set sonnet").count() < 2 {
        assert!(std::time::Instant::now() < end, "the pick was lost: {:?}", std::fs::read_to_string(&log));
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[test]
fn an_acp_agent_signs_in_chats_asks_and_resumes() {
    let base = std::env::temp_dir().join(format!("nightkite-acp-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    let (home, folder) = (base.join("home"), base.join("proj"));
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir_all(&folder).unwrap();
    let folder = std::fs::canonicalize(&folder).unwrap();
    let fake = base.join("fake-agent");
    std::fs::write(&fake, FAKE_ACP).unwrap();
    std::fs::set_permissions(&fake, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    let (log, ok) = (base.join("acp.log"), base.join("signed-in"));
    let d = Daemon::start_with(&[("HOME", &home), ("SHELL", std::path::Path::new("/bin/sh")), ("FAKE_LOG", &log), ("FAKE_OK", &ok)]);

    let mut w = d.client();
    assert!(matches!(w.request(1, ClientMsg::Subscribe), DaemonMsg::State { .. }));
    let mut c = d.client();
    let DaemonMsg::FolderChanged { folder: f } = c.request(1, ClientMsg::AddFolder { path: folder.to_string_lossy().into() }) else { panic!() };
    // Yours, by its command; a name it can't take gets a free one.
    let DaemonMsg::Agents { agents } = c.request(2, ClientMsg::AddAgent { name: "Fake".into(), command: fake.to_string_lossy().into() }) else { panic!() };
    assert_eq!(agents.iter().map(|a| a.id.as_str()).collect::<Vec<_>>(), ["antigravity", "gemini", "copilot", "opencode", "fake"]);
    assert!(matches!(c.request(3, ClientMsg::NewSession { folder: f.id, agent: Agent::Acp, title: None, prompt: None, chat: false, acp: Some("nope".into()), model: None, cols: 80, rows: 24 }), DaemonMsg::Error { .. }), "only one that's set up");

    // Not signed in: it says so, and how.
    let new = ClientMsg::NewSession { folder: f.id, agent: Agent::Acp, title: None, prompt: Some("run the tests".into()), chat: false, acp: Some("fake".into()), model: None, cols: 80, rows: 24 };
    let DaemonMsg::SessionChanged { session: s } = c.request(4, new) else { panic!("no session") };
    assert!(s.chat && s.agent == Agent::Acp && s.acp.as_deref() == Some("fake"), "always a chat: {s:?}");
    assert_eq!(c.request(5, ClientMsg::ChatAttach { session: s.id.clone() }), DaemonMsg::Done);
    let mut items = Default::default();
    c.chat_until(&s.id, &mut items, |i| i.values().any(|k| matches!(k, ChatKind::SignIn { .. })));
    let login = format!("{} --login", fake.to_string_lossy());
    assert!(items.values().any(|k| *k == ChatKind::SignIn { agent: "Fake".into(), command: login.clone() }), "{items:?}");
    w.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.state == SessionState::NeedsYou && session.detail == "Sign in to Fake"));

    // Signed in, the next message goes through: words, a plan, a command it asks to run.
    std::fs::write(&ok, "").unwrap();
    assert_eq!(c.request(6, ClientMsg::ChatSend { session: s.id.clone(), text: "try again".into(), images: vec![] }), DaemonMsg::Done);
    c.chat_until(&s.id, &mut items, |i| i.values().any(|k| matches!(k, ChatKind::Ask { .. })));
    w.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.state == SessionState::NeedsYou && session.detail == "Wants to run make test"));
    let request = items.values().find_map(|k| if let ChatKind::Ask { request, .. } = k { Some(request.clone()) } else { None }).unwrap();
    assert_eq!(c.request(7, ClientMsg::ChatAnswer { session: s.id.clone(), request, allow: true }), DaemonMsg::Done);
    c.chat_until(&s.id, &mut items, |i| i.values().any(|k| matches!(k, ChatKind::Meta { text } if text.starts_with("Worked for"))));
    w.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.state == SessionState::Idle));
    let kinds: Vec<ChatKind> = items.values().cloned().map(|k| match k {
        ChatKind::Tool { tool, arg, result, failed, diff, added, removed, note, output, .. } => ChatKind::Tool { tool, arg, result, failed, diff, added, removed, note, output, at: 0, took: 0 },
        k => k,
    }).collect();
    assert_eq!(kinds[0], ChatKind::User { text: "run the tests".into(), images: vec![] });
    assert!(kinds.contains(&ChatKind::User { text: "try again".into(), images: vec![] }));
    assert!(kinds.contains(&ChatKind::Text { text: "On it.".into() }), "{kinds:?}");
    assert!(kinds.contains(&ChatKind::Plan { todos: vec![night_proto::Todo { text: "Run the tests".into(), state: night_proto::TodoState::Completed }] }));
    assert!(kinds.contains(&ChatKind::Tool { tool: "Bash".into(), arg: "make test".into(), result: Some("3 passed".into()), failed: false, diff: vec![], added: 0, removed: 0, note: "Run the tests".into(), output: vec!["ok".into(), "3 passed".into()], at: 0, took: 0 }), "{kinds:?}");
    assert!(kinds.contains(&ChatKind::Ask { request: "acp-901".into(), tool: "Bash".into(), title: "Allow Fake to run this command?".into(), arg: "make test".into(), allowed: Some(true) }));
    let sent = std::fs::read_to_string(&log).unwrap();
    assert!(sent.contains(r#""optionId":"yes-once""#), "allow picks the allow-once option: {sent}");
    assert!(sent.contains(r#""id":900"#) && sent.contains("-32601"), "a file read is refused: {sent}");
    assert!(sent.contains(r#""fs":{"readTextFile":false"#), "no file system offered");

    // Ended and picked up again: its own id, resumed without a replay (Nightkite still shows it).
    let DaemonMsg::State { sessions, .. } = c.request(80, ClientMsg::Subscribe) else { panic!() };
    assert_eq!(sessions.iter().find(|x| x.id == s.id).and_then(|x| x.acp_session.as_deref()), Some("agent-sess-1"), "its own id, kept");
    c.request(8, ClientMsg::EndSession { id: s.id.clone() });
    w.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.state == SessionState::Ended));
    c.request(9, ClientMsg::ResumeSession { id: s.id.clone(), cols: 80, rows: 24 });
    let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while !std::fs::read_to_string(&log).unwrap().contains(r#""method":"session/resume""#) {
        assert!(std::time::Instant::now() < until, "never resumed: {}", std::fs::read_to_string(&log).unwrap());
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    assert!(std::fs::read_to_string(&log).unwrap().contains(r#""sessionId":"agent-sess-1""#));
    assert!(matches!(c.request(10, ClientMsg::RemoveAgent { id: "gemini".into() }), DaemonMsg::Error { .. }), "a known one stays");
}
