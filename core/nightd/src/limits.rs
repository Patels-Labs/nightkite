// SPDX-License-Identifier: Apache-2.0
//! Claude's rate limits (how much of the 5-hour and weekly windows is used, and when each starts over), as Claude
//! itself reports them: no token, no polling.
//! - Chat sessions: a `rate_limit_event` line on the stream after each request.
//! - Terminal sessions: the `rate_limits` Claude hands its statusline. Nightkite's session settings make
//!   `nightd statusline` the statusline; it passes the limits to the daemon, then runs your own statusline (from
//!   your Claude settings) on the same input, so what you see at the bottom of Claude doesn't change.

use std::io::{Read, Write};
use std::path::Path;
use std::process::{Command, ExitCode, Stdio};
use std::time::Duration;

use night_proto::{ClientMsg, Limit};
use serde_json::Value;

/// From a chat stream's `rate_limit_event`: `unifiedWindows`, each with `utilization` (0–1) and `resetsAt`.
pub fn from_stream(v: &Value) -> Option<Vec<Limit>> {
    if v["type"] != "rate_limit_event" {
        return None;
    }
    let windows = v["rate_limit_info"]["unifiedWindows"].as_object()?;
    let limits: Vec<Limit> = windows
        .iter()
        .filter_map(|(name, w)| Some(Limit { window: name.clone(), used: w["utilization"].as_f64()? * 100.0, resets_at: secs(&w["resetsAt"])? }))
        .collect();
    (!limits.is_empty()).then_some(limits)
}

/// From a statusline's input: `rate_limits`, each window with `used_percentage` and `resets_at`.
pub fn from_statusline(v: &Value) -> Option<Vec<Limit>> {
    let windows = v["rate_limits"].as_object()?;
    let limits: Vec<Limit> = windows
        .iter()
        .filter_map(|(name, w)| Some(Limit { window: name.clone(), used: w["used_percentage"].as_f64()?, resets_at: secs(&w["resets_at"])? }))
        .collect();
    (!limits.is_empty()).then_some(limits)
}

/// Your own statusline (its `statusLine` object, a command one) for a session in `cwd`, as Claude would pick it:
/// the folder's local settings, then its shared ones, then yours (in `$CLAUDE_CONFIG_DIR`, or `~/.claude`).
/// ponytail: managed (enterprise) settings aren't read; a statusline set only there shows blank in Nightkite.
pub fn user_statusline(cwd: &Path) -> Option<Value> {
    let config = std::env::var_os("CLAUDE_CONFIG_DIR")
        .map(std::path::PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| Path::new(&h).join(".claude")));
    let mut files = vec![cwd.join(".claude/settings.local.json"), cwd.join(".claude/settings.json")];
    files.extend(config.map(|c| c.join("settings.json")));
    files.iter().find_map(|f| {
        let v: Value = serde_json::from_slice(&std::fs::read(f).ok()?).ok()?;
        let line = v.get("statusLine")?;
        (line["type"] == "command" && line["command"].is_string()).then(|| line.clone())
    })
}

/// A Unix time Claude may write as an integer or a float.
fn secs(v: &Value) -> Option<u64> {
    v.as_u64().or_else(|| v.as_f64().filter(|f| *f >= 0.0).map(|f| f as u64))
}

/// `nightd statusline`: Claude's statusline. Tells the daemon at `$NIGHTKITE_SOCKET` the limits in Claude's input, then
/// runs `$NIGHTKITE_STATUSLINE` (yours) with the same input and prints what it prints.
pub fn statusline() -> ExitCode {
    let mut input = Vec::new();
    let _ = std::io::stdin().take(4 << 20).read_to_end(&mut input);
    // Yours first, so a slow daemon never holds up your statusline.
    let yours = std::env::var("NIGHTKITE_STATUSLINE").ok().filter(|c| !c.trim().is_empty()).and_then(|cmd| {
        let mut child = Command::new("/bin/sh").arg("-c").arg(cmd).stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().ok()?;
        let mut stdin = child.stdin.take()?;
        let _ = stdin.write_all(&input);
        drop(stdin);
        Some(child)
    });
    // Yours is printed and stdout closed before the daemon is told, so a slow daemon never holds up what you see.
    let code = match yours.map(|c| c.wait_with_output()) {
        None => ExitCode::SUCCESS,
        Some(Ok(out)) => {
            let mut stdout = std::io::stdout();
            let _ = stdout.write_all(&out.stdout).and_then(|_| stdout.flush());
            if out.status.success() { ExitCode::SUCCESS } else { ExitCode::FAILURE }
        }
        Some(Err(_)) => ExitCode::FAILURE,
    };
    unsafe { libc::close(1) };
    if let (Ok(socket), Some(limits)) = (std::env::var("NIGHTKITE_SOCKET"), serde_json::from_slice(&input).ok().as_ref().and_then(from_statusline)) {
        let _ = crate::hooks::tell(&socket, ClientMsg::Limits { limits }, Duration::from_millis(500));
    }
    code
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn reads_both_shapes() {
        // As Claude Code 2.1.322 sends them.
        let stream = json!({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed", "resetsAt": 1796762400,
            "unifiedWindows": {"five_hour": {"utilization": 0.2, "resetsAt": 1796762400, "status": "allowed"},
                               "seven_day": {"utilization": 0.06, "resetsAt": 1797314400, "status": "allowed"}}}});
        let mut l = from_stream(&stream).unwrap();
        l.sort_by(|a, b| a.window.cmp(&b.window));
        assert_eq!(l[0].window, "five_hour");
        assert!((l[0].used - 20.0).abs() < 1e-9 && l[0].resets_at == 1796762400);
        assert!((l[1].used - 6.0).abs() < 1e-9);
        assert_eq!(from_stream(&json!({"type": "assistant"})), None);

        let line = json!({"model": {}, "rate_limits": {"five_hour": {"used_percentage": 20, "resets_at": 1796762400},
                                                       "seven_day": {"used_percentage": 6, "resets_at": 1797314400}}});
        let l = from_statusline(&line).unwrap();
        assert_eq!(l.len(), 2);
        assert!(l.iter().any(|x| x.window == "seven_day" && x.used == 6.0 && x.resets_at == 1797314400));
        assert_eq!(from_statusline(&json!({"model": {}})), None);
        let float = json!({"rate_limits": {"five_hour": {"used_percentage": 5.5, "resets_at": 1796762400.0}}});
        assert_eq!(from_statusline(&float).unwrap()[0].resets_at, 1796762400);
    }

    #[test]
    fn your_statusline_is_found_like_claude_finds_it() {
        let dir = std::env::temp_dir().join(format!("nightkite-sl-{}", std::process::id()));
        std::fs::create_dir_all(dir.join(".claude")).unwrap();
        std::fs::write(dir.join(".claude/settings.json"), r#"{"statusLine":{"type":"command","command":"echo shared"}}"#).unwrap();
        assert_eq!(user_statusline(&dir).unwrap()["command"], "echo shared");
        std::fs::write(dir.join(".claude/settings.local.json"), r#"{"statusLine":{"type":"command","command":"echo mine"}}"#).unwrap();
        assert_eq!(user_statusline(&dir).unwrap()["command"], "echo mine");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
