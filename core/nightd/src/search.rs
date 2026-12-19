// SPDX-License-Identifier: Apache-2.0
//! Search across sessions: their titles, and what was said in Claude's saved conversations.

use std::io::{BufRead, BufReader};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};

use night_proto::SearchHit;
use serde_json::Value;

/// One session to look through.
pub struct Doc {
    pub session: String,
    pub title: String,
    /// Claude's transcript, when the session has one.
    pub transcript: Option<PathBuf>,
}

/// At most this many sessions come back.
const MAX_HITS: usize = 100;
/// A query longer than this is cut: every hit echoes it.
pub const MAX_QUERY: usize = 200;

/// The newest search. An older one still running stops at its next file: its answer would be dropped anyway.
static LATEST: AtomicU64 = AtomicU64::new(0);

/// Starts a search, superseding any still running; pass the result to `run`.
pub fn begin() -> u64 {
    LATEST.fetch_add(1, Ordering::SeqCst) + 1
}

/// The sessions that mention `query` (case-insensitive), in the order given; None if a newer search began. A
/// transcript match carries the words around it, the most recent one; a title-only match carries none.
// ponytail: a full read of each transcript; an index if search gets slow on big histories.
pub fn run(query: &str, docs: Vec<Doc>, generation: u64) -> Option<Vec<SearchHit>> {
    let q = fold(query.trim());
    if q.is_empty() {
        return Some(vec![]);
    }
    // In the file, `"`, `\` and control characters are escaped: look for the query as the JSON spells it.
    let raw = serde_json::to_string(&q).unwrap_or_default();
    let raw = raw[1..raw.len() - 1].to_ascii_lowercase();
    let mut hits = Vec::new();
    for d in docs {
        if LATEST.load(Ordering::SeqCst) != generation {
            return None;
        }
        let said = d.transcript.and_then(|p| last_mention(&p, &q, raw.as_bytes()));
        let hit = match said {
            Some(h) => SearchHit { session: d.session, ..h },
            None if fold(&d.title).contains(&q) => SearchHit { session: d.session, before: String::new(), hit: String::new(), after: String::new() },
            None => continue,
        };
        hits.push(hit);
        if hits.len() == MAX_HITS {
            break;
        }
    }
    Some(hits)
}

/// Lowercase, with a word-final sigma as any other (ς as σ), the same way `rfind_folded` folds letter by letter.
fn fold(s: &str) -> String {
    s.to_lowercase().replace('ς', "σ")
}

/// The last place `q` (folded) occurs in `text`, ignoring case, as a byte range of `text` itself: folding can
/// change a letter's length (İ, ß), so positions in a lowercased copy wouldn't line up with the original.
fn rfind_folded(text: &str, q: &str) -> Option<(usize, usize)> {
    if q.is_ascii() {
        return text.to_ascii_lowercase().rfind(q).map(|at| (at, q.len()));
    }
    let want: Vec<char> = q.chars().collect();
    text.char_indices().rev().find_map(|(at, _)| {
        let mut got = Vec::with_capacity(want.len());
        for (i, c) in text[at..].char_indices() {
            got.extend(c.to_lowercase().map(|c| if c == 'ς' { 'σ' } else { c }));
            if got.len() >= want.len() {
                return (got[..want.len()] == want[..] && got.len() == want.len()).then_some((at, i + c.len_utf8()));
            }
        }
        None
    })
}

fn contains(hay: &[u8], needle: &[u8]) -> bool {
    needle.is_empty() || hay.windows(needle.len()).any(|w| w.eq_ignore_ascii_case(needle))
}

/// What Claude Code wraps around its own additions (command output, reminders), not what anyone said.
const WRAPPERS: [&str; 8] =
    ["<command-", "<local-command", "<system-reminder", "<user-prompt-submit-hook", "<bash-", "<task-notification", "<ide_opened_file", "<ide_selection"];

/// The last thing said in a transcript that contains `q` (already lowercase), with some words either side.
fn last_mention(path: &PathBuf, q: &str, raw: &[u8]) -> Option<SearchHit> {
    let mut file = BufReader::new(std::fs::File::open(path).ok()?);
    let mut found = None;
    let mut line = Vec::new();
    loop {
        line.clear();
        match file.read_until(b'\n', &mut line) {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        // Most lines: no need to parse. (A query beyond ASCII is folded the slow way, letter by letter.)
        if if q.is_ascii() { !contains(&line, raw) } else { !fold(&String::from_utf8_lossy(&line)).contains(q) } {
            continue;
        }
        let Ok(v) = serde_json::from_slice::<Value>(&line) else { continue };
        if v["isSidechain"] == true || v["isMeta"] == true || !matches!(v["type"].as_str(), Some("user" | "assistant")) {
            continue;
        }
        for text in texts(&v["message"]["content"]) {
            if WRAPPERS.iter().any(|w| text.starts_with(w)) {
                continue;
            }
            if let Some((at, len)) = rfind_folded(text, q) {
                found = Some(snippet(text, at, len));
            }
        }
    }
    found
}

fn texts(content: &Value) -> Vec<&str> {
    match content {
        Value::String(s) => vec![s.as_str()],
        Value::Array(parts) => parts.iter().filter(|p| p["type"] == "text").filter_map(|p| p["text"].as_str()).collect(),
        _ => vec![],
    }
}

/// `text[at..at + len]` and up to 60 characters before it, 120 after, on one line.
fn snippet(text: &str, at: usize, len: usize) -> SearchHit {
    let flat = |s: &str| s.split_whitespace().collect::<Vec<_>>().join(" ");
    let (head, rest) = text.split_at(at);
    let (hit, tail) = rest.split_at(len);
    let b: Vec<char> = head.chars().collect();
    let mut before: String = b[b.len().saturating_sub(60)..].iter().collect();
    if b.len() > 60 {
        before = format!("…{}", before.trim_start());
    }
    let a: Vec<char> = tail.chars().collect();
    let mut after: String = a[..a.len().min(120)].iter().collect();
    if a.len() > 120 {
        after = format!("{}…", after.trim_end());
    }
    let keep_space = |s: String, lead: bool, trail: bool| {
        let f = flat(&s);
        format!("{}{}{}", if lead && s.starts_with(char::is_whitespace) { " " } else { "" }, f, if trail && s.ends_with(char::is_whitespace) { " " } else { "" })
    };
    SearchHit { session: String::new(), before: keep_space(before, false, true), hit: hit.to_string(), after: keep_space(after, true, false) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_the_last_mention_and_titles() {
        let path = std::env::temp_dir().join(format!("nightkite-search-{}.jsonl", std::process::id()));
        let lines = [
            r#"{"type":"user","message":{"content":"Fix the token cache please"}}"#,
            r#"{"type":"assistant","message":{"content":[{"type":"text","text":"The race is in refresh(): two tasks share one Token Cache, and the test asserts order."}]}}"#,
            r#"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"token cache in a subagent"}]}}"#,
            r#"{"type":"user","message":{"content":"<command-output>token cache</command-output>"}}"#,
            "not json",
        ];
        std::fs::write(&path, lines.join("\n")).unwrap();
        let docs = || {
            vec![
                Doc { session: "a".into(), title: "Fix flaky auth".into(), transcript: Some(path.clone()) },
                Doc { session: "b".into(), title: "Token cache docs".into(), transcript: None },
                Doc { session: "c".into(), title: "Other".into(), transcript: Some("/nonexistent".into()) },
            ]
        };
        let hits = run("token CACHE", docs(), begin()).unwrap();
        assert_eq!(hits.len(), 2);
        assert_eq!((hits[0].session.as_str(), hits[0].hit.as_str()), ("a", "Token Cache"));
        assert_eq!(hits[0].before, "The race is in refresh(): two tasks share one ");
        assert_eq!(hits[0].after, ", and the test asserts order.");
        assert_eq!((hits[1].session.as_str(), hits[1].hit.as_str()), ("b", ""));
        assert!(run("  ", docs(), begin()).unwrap().is_empty());
        let stale = begin();
        begin();
        assert!(run("token", docs(), stale).is_none());
        std::fs::write(&path, r#"{"type":"user","message":{"content":"say \"hi\" to <div> folks"}}"#).unwrap();
        assert_eq!(run("say \"HI\"", docs(), begin()).unwrap()[0].hit, "say \"hi\"");
        // Beyond ASCII: case folded, and the hit is the original's own letters.
        std::fs::write(&path, r#"{"type":"user","message":{"content":"Über die Straße, ÉCOLE"}}"#).unwrap();
        let hit = run("über", docs(), begin()).unwrap();
        assert_eq!(hit[0].hit, "Über");
        assert_eq!(run("école", docs(), begin()).unwrap()[0].hit, "ÉCOLE");
        std::fs::write(&path, r#"{"type":"user","message":{"content":"ο δρόμος ΟΔΟΣ"}}"#).unwrap();
        assert_eq!(run("οδοσ", docs(), begin()).unwrap()[0].hit, "ΟΔΟΣ");
        assert_eq!(run("ΟΔΟΣ", docs(), begin()).unwrap()[0].hit, "ΟΔΟΣ");
        let long = snippet(&format!("{} needle {}", "x ".repeat(100), "y ".repeat(100)), 201, 6);
        assert!(long.before.starts_with('…') && long.after.ends_with('…') && long.hit == "needle");
        let _ = std::fs::remove_file(path);
    }
}
