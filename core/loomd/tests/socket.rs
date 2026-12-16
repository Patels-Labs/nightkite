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
        Daemon::start_with(&[])
    }
    fn start_with(env: &[(&str, &std::path::Path)]) -> Daemon {
        let dir = std::env::temp_dir().join(format!("loomd-test-{}-{}", std::process::id(), N.fetch_add(1, Ordering::SeqCst)));
        let socket = dir.join("loomd.sock");
        let child = Command::new(env!("CARGO_BIN_EXE_loomd")).arg("--socket").arg(&socket).envs(env.iter().copied()).stderr(Stdio::null()).spawn().unwrap();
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
        self.child = Command::new(env!("CARGO_BIN_EXE_loomd")).arg("--socket").arg(&self.socket).stderr(Stdio::null()).spawn().unwrap();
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
    /// Control messages seen while waiting for a particular reply.
    events: Vec<DaemonMsg>,
}

impl Client {
    fn connect(path: &PathBuf) -> Client {
        let s = UnixStream::connect(path).unwrap();
        s.set_read_timeout(Some(Duration::from_millis(100))).unwrap();
        let mut c = Client { s, buf: Vec::new(), grids: HashMap::new(), events: Vec::new() };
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
    let DaemonMsg::SessionChanged { session } = c.request(2, ClientMsg::NewSession { folder: folder.id, agent: Agent::Shell, title: None, prompt: None, chat: false, cols: 80, rows: 24 }) else { panic!("no session") };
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
    c.type_text(t, "pwd; printf 'loom-%s\\n' $LOOM_SESSION\n");
    c.wait_text(t, &format!("loom-{}", s.id), 10);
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
    c.wait_text(t, "loom-ok", 10);
}

#[test]
fn errors_answer_the_request_that_caused_them() {
    let d = Daemon::start();
    let mut c = d.client();
    assert!(matches!(c.request(7, ClientMsg::NewSession { folder: 99, agent: Agent::Shell, title: None, prompt: None, chat: false, cols: 80, rows: 24 }), DaemonMsg::Error { .. }));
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
fn hooks_move_a_running_session_through_its_states() {
    let d = Daemon::start();
    let dir = d.socket.parent().unwrap().to_path_buf();
    let mut watcher = d.client();
    assert!(matches!(watcher.request(9, ClientMsg::Subscribe), DaemonMsg::State { .. }));
    let mut c = d.client();
    let (_, s) = folder_and_shell(&mut c, &dir);
    let hook = |event: &str| {
        let mut child = Command::new(env!("CARGO_BIN_EXE_loomd"))
            .arg("hook")
            .env("LOOM_SOCKET", &d.socket)
            .env("LOOM_SESSION", &s.id)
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
    let base = std::env::temp_dir().join(format!("loom-chat-{}", std::process::id()));
    let (home, folder) = (base.join("home"), base.join("proj"));
    std::fs::create_dir_all(&home).unwrap();
    std::fs::create_dir_all(&folder).unwrap();
    let folder = std::fs::canonicalize(&folder).unwrap();
    let fake = base.join("claude");
    std::fs::write(&fake, FAKE_CLAUDE).unwrap();
    std::fs::set_permissions(&fake, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    let log = base.join("argv.log");
    std::fs::write(home.join(".claude.json"), serde_json::json!({"projects": {folder.to_string_lossy(): {"hasTrustDialogAccepted": true}}}).to_string()).unwrap();
    let d = Daemon::start_with(&[("HOME", &home), ("SHELL", std::path::Path::new("/bin/sh")), ("LOOM_CLAUDE", &fake), ("FAKE_LOG", &log)]);

    let mut w = d.client();
    assert!(matches!(w.request(1, ClientMsg::Subscribe), DaemonMsg::State { .. }));
    let mut c = d.client();
    let DaemonMsg::FolderChanged { folder: f } = c.request(1, ClientMsg::AddFolder { path: folder.to_string_lossy().into() }) else { panic!() };
    let new = ClientMsg::NewSession { folder: f.id, agent: Agent::Claude, title: None, prompt: Some("run the tests".into()), chat: true, cols: 80, rows: 24 };
    let DaemonMsg::SessionChanged { session: s } = c.request(2, new) else { panic!("no session") };
    assert!(s.chat && s.state == SessionState::Working, "{s:?}");

    assert_eq!(c.request(3, ClientMsg::ChatAttach { session: s.id.clone() }), DaemonMsg::Done);
    let mut items = Default::default();
    c.chat_until(&s.id, &mut items, |i| i.values().any(|k| matches!(k, ChatKind::Ask { .. })));
    w.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.state == SessionState::NeedsYou && session.detail == "Wants to run make test"));
    assert!(matches!(c.request(40, ClientMsg::ChatSend { session: s.id.clone(), text: "and also".into() }), DaemonMsg::Error { .. }), "a question waits first");
    assert_eq!(c.request(4, ClientMsg::ChatAnswer { session: s.id.clone(), request: "r1".into(), allow: true }), DaemonMsg::Done);
    c.chat_until(&s.id, &mut items, |i| i.values().any(|k| matches!(k, ChatKind::Meta { .. })));
    w.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.state == SessionState::Idle));
    let want = vec![
        ChatKind::User { text: "run the tests".into() },
        ChatKind::Text { text: "On it.".into() },
        ChatKind::Tool { tool: "Bash".into(), arg: "make test".into(), result: Some("2 lines".into()), failed: false, diff: vec![], added: 0, removed: 0 },
        ChatKind::Ask { request: "r1".into(), tool: "Bash".into(), title: "Allow Claude to run this command?".into(), arg: "make test".into(), allowed: Some(true) },
        ChatKind::Meta { text: "Worked for 2s".into() },
    ];
    assert_eq!(items.values().cloned().collect::<Vec<_>>(), want);
    assert!(matches!(c.request(5, ClientMsg::ChatAnswer { session: s.id.clone(), request: "r1".into(), allow: true }), DaemonMsg::Error { .. }), "answered once");

    // A client that comes later gets the whole conversation.
    let mut late = d.client();
    late.request(1, ClientMsg::ChatAttach { session: s.id.clone() });
    let mut seen = Default::default();
    late.chat_until(&s.id, &mut seen, |i| i.len() == 5);
    assert_eq!(seen.values().cloned().collect::<Vec<_>>(), want);

    // Ended, a message starts it again on the same conversation (Claude saved it); a failure says why.
    let munged: String = folder.to_string_lossy().chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
    let transcripts = home.join(".claude/projects").join(munged);
    std::fs::create_dir_all(&transcripts).unwrap();
    std::fs::write(transcripts.join(format!("{}.jsonl", s.id)), "{}\n").unwrap();
    c.request(6, ClientMsg::EndSession { id: s.id.clone() });
    w.wait_event(|m| matches!(m, DaemonMsg::SessionChanged { session } if session.state == SessionState::Ended));
    assert!(matches!(c.request(7, ClientMsg::ChatSend { session: s.id.clone(), text: "fail".into() }), DaemonMsg::SessionChanged { .. }));
    c.chat_until(&s.id, &mut items, |i| i.values().any(|k| matches!(k, ChatKind::Meta { text } if text == "Claude stopped: boom: no credits")));
    let argv = std::fs::read_to_string(&log).unwrap();
    let runs: Vec<&str> = argv.lines().collect();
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
    let new = Command::new(env!("CARGO_BIN_EXE_loomd")).arg("--socket").arg(&d.socket).arg("--takeover").stderr(Stdio::null()).spawn().unwrap();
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
        s.write_all(&encode_frame(KIND_CONTROL, 0, b"loom-handover-1")).unwrap();
        let mut head = [0u8; 9];
        s.read_exact(&mut head).unwrap(); // the manifest is on its way
    } // and then the new daemon is gone
    std::thread::sleep(Duration::from_millis(300));
    c.type_text(t, MARK);
    c.wait_text(t, "loom-ok", 10);
    let mut again = d.client();
    again.open_sh();
}

// ---- Relay: a fake device on this Mac, over QUIC on 127.0.0.1 ---------------------------------------------

#[allow(dead_code)]
#[path = "../src/relay_wire.rs"]
mod wire;

mod device {
    use std::sync::Arc;
    use std::time::Duration;

    use loom_proto::*;
    use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
    use rustls::pki_types::{CertificateDer, ServerName, UnixTime};

    use super::wire;

    /// QUIC's certificate is never checked: Noise authenticates the Mac (by the key in the pairing code).
    #[derive(Debug)]
    struct AnyCert;
    impl ServerCertVerifier for AnyCert {
        fn verify_server_cert(&self, _: &CertificateDer<'_>, _: &[CertificateDer<'_>], _: &ServerName<'_>, _: &[u8], _: UnixTime) -> Result<ServerCertVerified, rustls::Error> {
            Ok(ServerCertVerified::assertion())
        }
        fn verify_tls12_signature(&self, _: &[u8], _: &CertificateDer<'_>, _: &rustls::DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
            Ok(HandshakeSignatureValid::assertion())
        }
        fn verify_tls13_signature(&self, _: &[u8], _: &CertificateDer<'_>, _: &rustls::DigitallySignedStruct) -> Result<HandshakeSignatureValid, rustls::Error> {
            Ok(HandshakeSignatureValid::assertion())
        }
        fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
            #[allow(deprecated)]
            rustls::crypto::ring::default_provider().signature_verification_algorithms.supported_schemes()
        }
    }

    pub struct Link {
        quic: quinn::Connection,
        tx: quinn::SendStream,
        rx: quinn::RecvStream,
        t: snow::StatelessTransportState,
        sent: u64,
        got: u64,
        buf: Vec<u8>,
        pub screens: u32,
    }

    /// Dials the Mac and does the handshake: pairing with `secret`, else as a paired device. Gives the 4 digits.
    pub async fn dial(port: u16, mac: &[u8], me: &snow::Keypair, secret: Option<&[u8; 32]>, name: &str) -> std::io::Result<(Link, String)> {
        tokio::time::timeout(Duration::from_secs(5), dial_now(Via::Direct(port), mac, me, secret, name)).await.map_err(std::io::Error::other)?
    }

    /// The same, through the Mac's relay server.
    pub async fn dial_relay(server: &loom_relay::Server, mac: &[u8], me: &snow::Keypair, secret: Option<&[u8; 32]>, name: &str) -> std::io::Result<(Link, String)> {
        tokio::time::timeout(Duration::from_secs(5), dial_now(Via::Relay(server), mac, me, secret, name)).await.map_err(std::io::Error::other)?
    }

    enum Via<'a> {
        Direct(u16),
        Relay(&'a loom_relay::Server),
    }

    async fn dial_now(via: Via<'_>, mac: &[u8], me: &snow::Keypair, secret: Option<&[u8; 32]>, name: &str) -> std::io::Result<(Link, String)> {
        let (quic, mut tx, mut rx) = match via {
            Via::Direct(port) => direct(port).await?,
            Via::Relay(server) => {
                let pipe = loom_relay::join(server, mac.try_into().unwrap()).await?;
                (pipe.conn, pipe.tx, pipe.rx)
            }
        };
        let b = |p: &str| snow::Builder::new(p.parse().unwrap());
        let mut hs = match secret {
            Some(s) => b(wire::PAIR).local_private_key(&me.private).unwrap().remote_public_key(mac).unwrap().psk(1, s).unwrap().build_initiator(),
            None => b(wire::CONNECT).local_private_key(&me.private).unwrap().remote_public_key(mac).unwrap().build_initiator(),
        }
        .unwrap();
        tokio::io::AsyncWriteExt::write_all(&mut tx, if secret.is_some() { b"P" } else { b"C" }).await?;
        let mut m = [0u8; 256];
        let n = hs.write_message(name.as_bytes(), &mut m).unwrap();
        wire::send_msg(&mut tx, &m[..n]).await?;
        let msg2 = wire::recv_msg(&mut rx).await?;
        hs.read_message(&msg2, &mut m).map_err(std::io::Error::other)?;
        let digits = wire::digits(hs.get_handshake_hash());
        let t = hs.into_stateless_transport_mode().unwrap();
        Ok((Link { quic, tx, rx, t, sent: 0, got: 0, buf: vec![], screens: 0 }, digits))
    }

    async fn direct(port: u16) -> std::io::Result<(quinn::Connection, quinn::SendStream, quinn::RecvStream)> {
        #[allow(deprecated)]
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let mut tls = rustls::ClientConfig::builder_with_provider(provider)
            .with_protocol_versions(&[&rustls::version::TLS13])
            .unwrap()
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(AnyCert))
            .with_no_client_auth();
        tls.alpn_protocols = vec![wire::ALPN.to_vec()];
        let mut endpoint = quinn::Endpoint::client("127.0.0.1:0".parse().unwrap())?;
        endpoint.set_default_client_config(quinn::ClientConfig::new(Arc::new(quinn::crypto::rustls::QuicClientConfig::try_from(tls).unwrap())));
        let quic = endpoint.connect(([127, 0, 0, 1], port).into(), "loom").map_err(std::io::Error::other)?.await.map_err(std::io::Error::other)?;
        let (tx, rx) = quic.open_bi().await.map_err(std::io::Error::other)?;
        Ok((quic, tx, rx))
    }

    impl Link {
        /// The Mac's verdict: let in (true) or refused.
        pub async fn verdict(&mut self) -> std::io::Result<bool> {
            Ok(wire::read_sealed(&mut self.rx, &self.t, &mut self.got).await? == b"y")
        }
        pub async fn send(&mut self, frame: &[u8]) -> std::io::Result<()> {
            wire::write_sealed(&mut self.tx, &self.t, &mut self.sent, frame).await
        }
        pub async fn request(&mut self, req: u32, msg: ClientMsg) -> std::io::Result<DaemonMsg> {
            self.send(&control(&Request { req: Some(req), msg })).await?;
            self.until(|r| r.req == Some(req)).await
        }
        /// Reads until a control message matches, counting screens on the way.
        pub async fn until(&mut self, want: impl Fn(&Reply) -> bool) -> std::io::Result<DaemonMsg> {
            tokio::time::timeout(Duration::from_secs(10), async {
                loop {
                    while let Some((f, used)) = decode_frame(&self.buf).unwrap() {
                        self.buf.drain(..used);
                        if f.kind == KIND_SCREEN {
                            self.screens += 1;
                        } else if f.kind == KIND_CONTROL {
                            let r: Reply = serde_json::from_slice(&f.payload).unwrap();
                            if want(&r) {
                                return Ok(r.msg);
                            }
                        }
                    }
                    let more = wire::read_sealed(&mut self.rx, &self.t, &mut self.got).await?;
                    self.buf.extend(more);
                }
            })
            .await
            .map_err(std::io::Error::other)?
        }
        pub fn close(&self) {
            self.quic.close(0u32.into(), b"gone");
        }
        pub fn closed(&self) -> bool {
            self.quic.close_reason().is_some()
        }
    }
}

#[test]
fn a_device_pairs_watches_and_acts_only_when_allowed() {
    let d = Daemon::start_with(&[("LOOM_RELAY_ADDR", std::path::Path::new("127.0.0.1:0"))]);
    let mut c = d.client();
    c.request(1, ClientMsg::Subscribe);
    assert!(matches!(c.wait_event(|m| matches!(m, DaemonMsg::Relay { .. })), DaemonMsg::Relay { connect: false, port: None, .. }));
    assert!(matches!(c.request(2, ClientMsg::RelayPair), DaemonMsg::Error { .. }), "no code while devices can't connect");

    c.request(3, ClientMsg::RelaySet { connect: Some(true), answer: None, server: None });
    let DaemonMsg::Relay { port: Some(port), .. } = c.wait_event(|m| matches!(m, DaemonMsg::Relay { port: Some(_), .. })) else { unreachable!() };
    let DaemonMsg::RelayOffer { url, .. } = c.request(4, ClientMsg::RelayPair) else { panic!("no pairing code") };
    let q: HashMap<&str, &str> = url.strip_prefix("loom://pair?").unwrap().split('&').filter_map(|kv| kv.split_once('=')).collect();
    assert_eq!((q["port"], q["hosts"]), (port.to_string().as_str(), "127.0.0.1"));
    let mac = wire::unhex(q["key"]).unwrap();
    let secret: [u8; 32] = wire::unhex(q["secret"]).unwrap().try_into().unwrap();

    let rt = tokio::runtime::Runtime::new().unwrap();
    let me = snow::Builder::new(wire::CONNECT.parse().unwrap()).generate_keypair().unwrap();
    assert!(rt.block_on(device::dial(port, &mac, &me, Some(&[7; 32]), "Wrong code")).is_err(), "a wrong secret fails the handshake");
    assert!(rt.block_on(device::dial(port, &mac, &me, None, "Stranger")).is_err(), "an unpaired device is turned away");

    let (mut link, digits) = rt.block_on(device::dial(port, &mac, &me, Some(&secret), "Test phone")).unwrap();
    // The status names the waiting device first; the app shows its prompt only while it does.
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { pairing: Some(p), .. } if *p == digits));
    let DaemonMsg::RelayPairing { name, digits: shown } = c.wait_event(|m| matches!(m, DaemonMsg::RelayPairing { .. })) else { unreachable!() };
    assert_eq!((name.as_str(), shown.as_str()), ("Test phone", digits.as_str()), "both screens show the same digits");
    assert!(matches!(c.request(5, ClientMsg::RelayConfirm { digits: "no".into(), accept: true }), DaemonMsg::Error { .. }), "a confirm names the digits it answers");
    c.request(5, ClientMsg::RelayConfirm { digits: shown.clone(), accept: true });
    assert!(rt.block_on(link.verdict()).unwrap());
    assert!(rt.block_on(device::dial(port, &mac, &me, Some(&secret), "Again")).is_err(), "a pairing code works once");
    // A device that gives up while you look: Relay's status stops naming it, so the app drops its prompt.
    let DaemonMsg::RelayOffer { url, .. } = c.request(8, ClientMsg::RelayPair) else { panic!("no second code") };
    let second: [u8; 32] = wire::unhex(url.split("secret=").nth(1).unwrap().split('&').next().unwrap()).unwrap().try_into().unwrap();
    let other = snow::Builder::new(wire::CONNECT.parse().unwrap()).generate_keypair().unwrap();
    let (quitter, _) = rt.block_on(device::dial(port, &mac, &other, Some(&second), "Quitter")).unwrap();
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { pairing: Some(_), .. }));
    rt.block_on(async { quitter.close() });
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { pairing: None, .. }));

    // Watching: the frame protocol, through the sealed pipe. The device counts as online once it has sent something.
    rt.block_on(link.send(&control(&ClientMsg::Hello { version: PROTOCOL_VERSION }))).unwrap();
    assert!(matches!(rt.block_on(link.until(|r| matches!(r.msg, DaemonMsg::Hello { .. }))).unwrap(), DaemonMsg::Hello { .. }));
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { devices, .. } if devices.len() == 1 && devices[0].online));
    assert!(matches!(rt.block_on(link.request(1, ClientMsg::Subscribe)).unwrap(), DaemonMsg::State { .. }));
    let t = c.open_sh();
    assert!(matches!(rt.block_on(link.request(2, ClientMsg::Attach { id: t })).unwrap(), DaemonMsg::Attached { .. } | DaemonMsg::Done));
    c.type_text(t, MARK);
    let peek = |link: &mut device::Link, req: u32| -> String {
        rt.block_on(link.request(req, ClientMsg::Peek { id: t })).unwrap();
        let DaemonMsg::Peek { lines, .. } = rt.block_on(link.until(|r| matches!(r.msg, DaemonMsg::Peek { .. }))).unwrap() else { unreachable!() };
        lines.join("\n")
    };
    let deadline = Instant::now() + Duration::from_secs(10);
    while !peek(&mut link, 3).contains("loom-ok") {
        assert!(Instant::now() < deadline, "the device never saw the terminal");
        std::thread::sleep(Duration::from_millis(100));
    }
    assert!(link.screens > 0, "screens reach the device");

    // Acting needs the second switch.
    let typed = "printf 'dev-%s\\n' typed\n";
    rt.block_on(link.send(&encode_frame(KIND_INPUT, t, typed.as_bytes()))).unwrap();
    assert!(matches!(rt.block_on(link.request(4, ClientMsg::Open { program: Some("/bin/sh".into()), args: vec![], cwd: None, cols: 80, rows: 24 })).unwrap(), DaemonMsg::Error { .. }));
    assert!(matches!(rt.block_on(link.request(5, ClientMsg::RelayForget { key: wire::hex(&me.public) })).unwrap(), DaemonMsg::Error { .. }));
    std::thread::sleep(Duration::from_millis(300));
    assert!(!peek(&mut link, 6).contains("dev-typed"), "typing is ignored while answering is off");
    c.request(6, ClientMsg::RelaySet { connect: None, answer: Some(true), server: None });
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { answer: true, .. }));
    rt.block_on(link.send(&encode_frame(KIND_INPUT, t, typed.as_bytes()))).unwrap();
    let deadline = Instant::now() + Duration::from_secs(10);
    while !peek(&mut link, 7).contains("dev-typed") {
        assert!(Instant::now() < deadline, "the device's typing never arrived");
        std::thread::sleep(Duration::from_millis(100));
    }

    // Forgetting a device disconnects it at once, and it can't come back.
    c.request(7, ClientMsg::RelayForget { key: wire::hex(&me.public) });
    assert!(rt.block_on(link.until(|_| false)).is_err(), "a forgotten device is cut off");
    assert!(link.closed());
    assert!(rt.block_on(device::dial(port, &mac, &me, None, "Back")).is_err());
}

#[test]
fn a_device_reaches_the_mac_through_its_relay_server() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    let token = "relay-test-token-0123";
    let relay_port = {
        let _in = rt.enter();
        let endpoint = quinn::Endpoint::server(loom_relay::server_config().unwrap(), "127.0.0.1:0".parse().unwrap()).unwrap();
        let port = endpoint.local_addr().unwrap().port();
        rt.spawn(loom_relay::serve(endpoint, token.into()));
        port
    };
    let d = Daemon::start_with(&[("LOOM_RELAY_ADDR", std::path::Path::new("127.0.0.1:0"))]);
    let mut c = d.client();
    c.request(1, ClientMsg::Subscribe);
    assert!(matches!(c.request(2, ClientMsg::RelaySet { connect: Some(true), answer: None, server: Some("nowhere".into()) }), DaemonMsg::Error { .. }), "not token@host:port");

    // A wrong token: the relay says why, and the Mac shows it.
    c.request(3, ClientMsg::RelaySet { connect: Some(true), answer: None, server: Some(format!("wrong-token-0123456789@127.0.0.1:{relay_port}")) });
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { reached: false, problem: Some(p), .. } if p.contains("token")));
    let server = format!("{token}@127.0.0.1:{relay_port}");
    c.request(4, ClientMsg::RelaySet { connect: None, answer: None, server: Some(server.clone()) });
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { reached: true, server: Some(s), .. } if *s == server));

    // The pairing code says how to find the relay; the device pairs through it as it would directly.
    let DaemonMsg::RelayOffer { url, .. } = c.request(5, ClientMsg::RelayPair) else { panic!("no pairing code") };
    let q: HashMap<&str, &str> = url.strip_prefix("loom://pair?").unwrap().split('&').filter_map(|kv| kv.split_once('=')).collect();
    let relay: loom_relay::Server = q["relay"].parse().unwrap();
    let mac = wire::unhex(q["key"]).unwrap();
    let secret: [u8; 32] = wire::unhex(q["secret"]).unwrap().try_into().unwrap();
    let me = snow::Builder::new(wire::CONNECT.parse().unwrap()).generate_keypair().unwrap();
    let (mut link, digits) = rt.block_on(device::dial_relay(&relay, &mac, &me, Some(&secret), "Far phone")).unwrap();
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { pairing: Some(p), .. } if *p == digits));
    c.request(6, ClientMsg::RelayConfirm { digits, accept: true });
    assert!(rt.block_on(link.verdict()).unwrap());
    rt.block_on(link.send(&control(&ClientMsg::Hello { version: PROTOCOL_VERSION }))).unwrap();
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { devices, .. } if devices.len() == 1 && devices[0].online));
    assert!(matches!(rt.block_on(link.request(1, ClientMsg::Subscribe)).unwrap(), DaemonMsg::State { .. }));

    // A device that hangs up mid-pairing, far away: the relay passes that on, so the prompt goes at once.
    let DaemonMsg::RelayOffer { url, .. } = c.request(7, ClientMsg::RelayPair) else { panic!("no second code") };
    let second: [u8; 32] = wire::unhex(url.split("secret=").nth(1).unwrap().split('&').next().unwrap()).unwrap().try_into().unwrap();
    let other = snow::Builder::new(wire::CONNECT.parse().unwrap()).generate_keypair().unwrap();
    let (quitter, _) = rt.block_on(device::dial_relay(&relay, &mac, &other, Some(&second), "Quitter")).unwrap();
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { pairing: Some(_), .. }));
    rt.block_on(async { quitter.close() });
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { pairing: None, .. }));

    // Turned off: the Mac leaves the relay, and devices there find it offline.
    c.request(8, ClientMsg::RelaySet { connect: Some(false), answer: None, server: None });
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { connect: false, reached: false, .. }));
    assert!(rt.block_on(link.until(|_| false)).is_err(), "its device is cut off with it");
    let refused = rt.block_on(device::dial_relay(&relay, &mac, &me, None, "Back")).err().unwrap();
    assert_eq!(refused.to_string(), "offline");
}

#[test]
fn relay_comes_back_on_the_same_port_after_a_handover() {
    let port = std::net::UdpSocket::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let addr = format!("127.0.0.1:{port}");
    let mut d = Daemon::start_with(&[("LOOM_RELAY_ADDR", std::path::Path::new(&addr))]);
    let mut c = d.client();
    c.request(1, ClientMsg::Subscribe);
    c.request(2, ClientMsg::RelaySet { connect: Some(true), answer: None, server: None });
    c.wait_event(|m| matches!(m, DaemonMsg::Relay { port: Some(p), .. } if *p == port));
    let new = Command::new(env!("CARGO_BIN_EXE_loomd")).arg("--socket").arg(&d.socket).arg("--takeover").env("LOOM_RELAY_ADDR", &addr).stderr(Stdio::null()).spawn().unwrap();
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
