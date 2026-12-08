//! Claude Code tells Loom what it's doing through hooks. Each Claude session gets its own settings (passed with
//! `--settings`, never written to the user's settings files) that run `loomd hook` on every event. That command
//! forwards the event to the daemon, which turns it into the session's state.

use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::ExitCode;
use std::time::Duration;

use loom_proto::{ClientMsg, Request, SessionState, PROTOCOL_VERSION};
use serde_json::{json, Value};

/// The events Loom listens to.
const EVENTS: [&str; 7] = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "PermissionRequest", "Stop"];

/// Settings JSON for one Claude session: every event runs `<loomd> hook`.
pub fn settings(loomd: &Path) -> String {
    let command = format!("'{}' hook", loomd.to_string_lossy().replace('\'', "'\\''"));
    let hook = json!([{ "matcher": "*", "hooks": [{ "type": "command", "command": command, "timeout": 5 }] }]);
    let hooks: serde_json::Map<String, Value> = EVENTS.iter().map(|e| (e.to_string(), hook.clone())).collect();
    json!({ "hooks": hooks }).to_string()
}

/// `loomd hook`: reads the event Claude Code writes on stdin and sends it to the daemon named by `$LOOM_SOCKET`,
/// for the session `$LOOM_SESSION`. Always exits 0 and prints nothing, so it never gets in Claude's way.
pub fn run() -> ExitCode {
    let _ = forward();
    ExitCode::SUCCESS
}

fn forward() -> Option<()> {
    let socket = std::env::var("LOOM_SOCKET").ok()?;
    let session = std::env::var("LOOM_SESSION").ok()?;
    let mut input = String::new();
    std::io::stdin().take(1 << 20).read_to_string(&mut input).ok()?;
    let event: Value = serde_json::from_str(&input).ok()?;
    let mut s = UnixStream::connect(socket).ok()?;
    s.set_write_timeout(Some(Duration::from_secs(2))).ok()?;
    s.set_read_timeout(Some(Duration::from_secs(2))).ok()?;
    s.write_all(&loom_proto::control(&Request { req: Some(1), msg: ClientMsg::Hello { version: PROTOCOL_VERSION } })).ok()?;
    s.write_all(&loom_proto::control(&Request { req: Some(2), msg: ClientMsg::Hook { session, event } })).ok()?;
    // Wait for the daemon to take it (it replies to the hook), so the state is in before Claude moves on.
    let (mut buf, mut got, mut replies) = ([0u8; 4096], Vec::new(), 0);
    while replies < 2 {
        let n = s.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        got.extend_from_slice(&buf[..n]);
        while let Ok(Some((_, used))) = loom_proto::decode_frame(&got) {
            got.drain(..used);
            replies += 1;
        }
    }
    Some(())
}

/// What a hook event says about the session: its new state and what it's doing. None: no change.
pub fn state(event: &Value) -> Option<(SessionState, String)> {
    let s = |k: &str| event.get(k).and_then(Value::as_str).unwrap_or("");
    match s("hook_event_name") {
        "SessionStart" | "Stop" => Some((SessionState::Idle, String::new())),
        "UserPromptSubmit" | "PostToolUse" => Some((SessionState::Working, "Thinking".into())),
        "PreToolUse" => Some((SessionState::Working, doing(s("tool_name"), event.get("tool_input")))),
        "PermissionRequest" => Some((SessionState::NeedsYou, format!("Wants to {}", doing(s("tool_name"), event.get("tool_input")).to_lowercase()))),
        // Claude also notifies when it has been idle a while; that's not a question.
        "Notification" if s("notification_type") == "idle_prompt" => None,
        "Notification" => Some((SessionState::NeedsYou, s("message").to_string())),
        _ => None,
    }
}

/// "Running cargo test", "Editing main.rs": a tool call in a few words.
fn doing(tool: &str, input: Option<&Value>) -> String {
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
        assert_eq!(st(json!({"hook_event_name": "Stop"})), Some((SessionState::Idle, String::new())));
        assert_eq!(st(json!({"hook_event_name": "SubagentStop"})), None);
    }

    #[test]
    fn settings_run_this_binary_for_every_event() {
        let v: Value = serde_json::from_str(&settings(Path::new("/Apps/Lo'om.app/loomd"))).unwrap();
        for e in EVENTS {
            assert_eq!(v["hooks"][e][0]["hooks"][0]["command"], "'/Apps/Lo'\\''om.app/loomd' hook");
        }
    }
}
