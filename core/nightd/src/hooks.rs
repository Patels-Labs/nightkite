// SPDX-License-Identifier: Apache-2.0
//! Claude Code tells Nightkite what it's doing through hooks. Each Claude session gets its own settings (passed with
//! `--settings`, never written to the user's settings files) that run `nightd hook` on every event. That command
//! forwards the event to the daemon, which turns it into the session's state.

use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::ExitCode;
use std::time::Duration;

use night_proto::{ClientMsg, Request, SessionState, PROTOCOL_VERSION};
use serde_json::{json, Value};

/// The events Nightkite listens to.
const EVENTS: [&str; 9] = [
    "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionDenied", "Notification", "PermissionRequest", "Stop",
];

/// Settings JSON for one Claude session: every event runs `<nightd> hook`, and `<nightd> statusline` is the statusline,
/// keeping your statusline's other settings (its padding).
pub fn settings(nightd: &Path, yours: Option<&Value>) -> String {
    let command = format!("'{}' hook", nightd.to_string_lossy().replace('\'', "'\\''"));
    let hook = json!([{ "matcher": "*", "hooks": [{ "type": "command", "command": command, "timeout": 5 }] }]);
    let hooks: serde_json::Map<String, Value> = EVENTS.iter().map(|e| (e.to_string(), hook.clone())).collect();
    let statusline = format!("'{}' statusline", nightd.to_string_lossy().replace('\'', "'\\''"));
    let mut line = yours.filter(|v| v.is_object()).cloned().unwrap_or_else(|| json!({}));
    line["type"] = json!("command");
    line["command"] = json!(statusline);
    json!({ "hooks": hooks, "statusLine": line }).to_string()
}

/// `nightd hook`: reads the event Claude Code writes on stdin and sends it to the daemon named by `$NIGHTKITE_SOCKET`,
/// for the session `$NIGHTKITE_SESSION`. Always exits 0 and prints nothing, so it never gets in Claude's way.
pub fn run() -> ExitCode {
    let _ = forward();
    ExitCode::SUCCESS
}

fn forward() -> Option<()> {
    let socket = std::env::var("NIGHTKITE_SOCKET").ok()?;
    let session = std::env::var("NIGHTKITE_SESSION").ok()?;
    let mut input = String::new();
    std::io::stdin().take(64 << 20).read_to_string(&mut input).ok()?;
    let full: Value = serde_json::from_str(&input).ok()?;
    // Only what `state` reads, so a big tool input or output (a whole file) can't outgrow a frame.
    let event = trim(&full);
    tell(&socket, ClientMsg::Hook { session, event }, Duration::from_secs(2))
}

/// Sends one message to the daemon at `socket` and waits for it to be taken (its reply), at most `wait` per step.
pub fn tell(socket: &str, msg: ClientMsg, wait: Duration) -> Option<()> {
    let mut s = UnixStream::connect(socket).ok()?;
    s.set_write_timeout(Some(wait)).ok()?;
    s.set_read_timeout(Some(wait)).ok()?;
    s.write_all(&night_proto::control(&Request { req: Some(1), msg: ClientMsg::Hello { version: PROTOCOL_VERSION } })).ok()?;
    s.write_all(&night_proto::control(&Request { req: Some(2), msg })).ok()?;
    // Wait for the daemon to take it (it replies to the hook), so the state is in before Claude moves on.
    let (mut buf, mut got, mut replies) = ([0u8; 4096], Vec::new(), 0);
    while replies < 2 {
        let n = s.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        got.extend_from_slice(&buf[..n]);
        while let Ok(Some((_, used))) = night_proto::decode_frame(&got) {
            got.drain(..used);
            replies += 1;
        }
    }
    Some(())
}

/// The parts of an event the daemon uses, with long strings cut.
pub fn trim(event: &Value) -> Value {
    let short = |v: &Value| match v.as_str() {
        Some(s) => Value::String(s.chars().take(500).collect()),
        None => Value::Null,
    };
    let mut out = serde_json::Map::new();
    for k in ["hook_event_name", "tool_name", "notification_type", "message"] {
        out.insert(k.into(), short(&event[k]));
    }
    let input: serde_json::Map<String, Value> =
        ["command", "file_path", "notebook_path", "pattern", "description"].iter().map(|k| (k.to_string(), short(&event["tool_input"][*k]))).collect();
    out.insert("tool_input".into(), Value::Object(input));
    Value::Object(out)
}

/// The file a tool call writes, if it's one of the agent's editing tools.
pub fn edited(tool: &str, input: &Value) -> Option<String> {
    let key = match tool {
        "Edit" | "MultiEdit" | "Write" => "file_path",
        "NotebookEdit" => "notebook_path",
        _ => return None,
    };
    input[key].as_str().filter(|p| !p.is_empty()).map(str::to_string)
}

/// What a hook event says about the session: its new state and what it's doing. None: no change.
pub fn state(event: &Value) -> Option<(SessionState, String)> {
    let s = |k: &str| event.get(k).and_then(Value::as_str).unwrap_or("");
    match s("hook_event_name") {
        "SessionStart" | "Stop" => Some((SessionState::Idle, String::new())),
        "UserPromptSubmit" | "PostToolUse" | "PostToolUseFailure" | "PermissionDenied" => Some((SessionState::Working, "Thinking".into())),
        "PreToolUse" => Some((SessionState::Working, doing(s("tool_name"), event.get("tool_input")))),
        "PermissionRequest" => Some((SessionState::NeedsYou, asks(s("tool_name"), event.get("tool_input")))),
        // Only questions need you; idle reminders, sign-in notices and the like don't.
        "Notification" if matches!(s("notification_type"), "permission_prompt" | "elicitation_dialog") => Some((SessionState::NeedsYou, s("message").to_string())),
        _ => None,
    }
}

/// What a permission prompt asks, with the command or file as written (never re-cased).
pub fn asks(tool: &str, input: Option<&Value>) -> String {
    let arg = |k: &str| input.and_then(|i| i.get(k)).and_then(Value::as_str).unwrap_or("");
    match tool {
        "Bash" => format!("Wants to run {}", arg("command").lines().next().unwrap_or("").trim()),
        "Edit" | "MultiEdit" => format!("Wants to edit {}", arg("file_path")),
        "Write" => format!("Wants to write {}", arg("file_path")),
        t => format!("Wants to use {t}"),
    }
}

/// "Running cargo test", "Editing main.rs": a tool call in a few words.
pub fn doing(tool: &str, input: Option<&Value>) -> String {
    let arg = |k: &str| input.and_then(|i| i.get(k)).and_then(Value::as_str).unwrap_or("");
    let file = |k: &str| Path::new(arg(k)).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let short = |t: &str| {
        let line = t.lines().next().unwrap_or("").trim();
        if line.chars().count() > 48 { format!("{}…", line.chars().take(47).collect::<String>()) } else { line.to_string() }
    };
    match tool {
        "Bash" => format!("Running {}", short(arg("command"))),
        "Edit" | "MultiEdit" | "Write" | "NotebookEdit" => format!("Editing {}", file(if tool == "NotebookEdit" { "notebook_path" } else { "file_path" })),
        "Read" => format!("Reading {}", file("file_path")),
        "Grep" | "Glob" => format!("Searching {}", short(arg("pattern"))),
        "WebFetch" | "WebSearch" => "Searching the web".into(),
        "Task" | "Agent" => format!("Delegating {}", short(arg("description"))),
        "" => "Working".into(),
        t => format!("Using {t}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn edits_name_their_file() {
        assert_eq!(edited("Write", &json!({"file_path": "/a/b.rs"})).as_deref(), Some("/a/b.rs"));
        assert_eq!(edited("NotebookEdit", &json!({"notebook_path": "/a/n.ipynb"})).as_deref(), Some("/a/n.ipynb"));
        assert_eq!(edited("Read", &json!({"file_path": "/a/b.rs"})), None);
        let line = json!({"type": "assistant", "message": {"content": [{"type": "tool_use", "name": "Edit", "input": {"file_path": "/x"}}]}});
        assert_eq!(crate::chat::edits(&line), ["/x"]);
    }

    #[test]
    fn events_become_states() {
        let st = |v: Value| state(&v);
        assert_eq!(st(json!({"hook_event_name": "UserPromptSubmit"})), Some((SessionState::Working, "Thinking".into())));
        assert_eq!(
            st(json!({"hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": {"command": "cargo test --workspace\nmore"}})),
            Some((SessionState::Working, "Running cargo test --workspace".into()))
        );
        assert_eq!(st(json!({"hook_event_name": "PreToolUse", "tool_name": "Edit", "tool_input": {"file_path": "/a/src/main.rs"}})).unwrap().1, "Editing main.rs");
        assert_eq!(
            st(json!({"hook_event_name": "Notification", "notification_type": "permission_prompt", "message": "Claude needs your permission to use Bash"})),
            Some((SessionState::NeedsYou, "Claude needs your permission to use Bash".into()))
        );
        assert_eq!(st(json!({"hook_event_name": "Notification", "notification_type": "idle_prompt", "message": "waiting"})), None);
        assert_eq!(st(json!({"hook_event_name": "Notification", "message": "untyped"})), None);
        assert_eq!(
            st(json!({"hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": {"command": "rm -rf ~/Docs"}})),
            Some((SessionState::NeedsYou, "Wants to run rm -rf ~/Docs".into()))
        );
        assert_eq!(st(json!({"hook_event_name": "PostToolUseFailure"})).unwrap().0, SessionState::Working);
        assert_eq!(st(json!({"hook_event_name": "Stop"})), Some((SessionState::Idle, String::new())));
        assert_eq!(st(json!({"hook_event_name": "SubagentStop"})), None);
        let big = json!({"hook_event_name": "PermissionRequest", "tool_name": "Write", "tool_input": {"file_path": "/a/b", "content": "x".repeat(2 << 20)}});
        assert!(trim(&big).to_string().len() < 2000);
        assert_eq!(st(trim(&big)), Some((SessionState::NeedsYou, "Wants to write /a/b".into())));
    }

    #[test]
    fn settings_run_this_binary_for_every_event() {
        let v: Value = serde_json::from_str(&settings(Path::new("/Apps/Night'kite.app/nightd"), Some(&json!({"type": "command", "command": "mine", "padding": 2})))).unwrap();
        for e in EVENTS {
            assert_eq!(v["hooks"][e][0]["hooks"][0]["command"], "'/Apps/Night'\\''kite.app/nightd' hook");
        }
        assert_eq!(v["statusLine"]["command"], "'/Apps/Night'\\''kite.app/nightd' statusline");
        assert_eq!(v["statusLine"]["padding"], 2);
    }
}
