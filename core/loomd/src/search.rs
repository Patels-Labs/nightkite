//! Search across sessions: their titles, and what was said in Claude's saved conversations.

use std::io::{BufRead, BufReader};
use std::path::PathBuf;

use loom_proto::SearchHit;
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

/// The sessions that mention `query` (case-insensitive), in the order given. A transcript match carries the words
/// around it, the most recent one; a title-only match carries none.
// ponytail: ASCII case folding and a full read of each transcript; an index if search gets slow on big histories.
pub fn run(query: &str, docs: Vec<Doc>) -> Vec<SearchHit> {
    let q = query.trim().to_ascii_lowercase();
    if q.is_empty() {
        return vec![];
    }
    let mut hits = Vec::new();
    for d in docs {
        let said = d.transcript.and_then(|p| last_mention(&p, &q));
        let hit = match said {
            Some(h) => SearchHit { session: d.session, ..h },
            None if d.title.to_ascii_lowercase().contains(&q) => SearchHit { session: d.session, before: String::new(), hit: String::new(), after: String::new() },
            None => continue,
        };
        hits.push(hit);
        if hits.len() == MAX_HITS {
            break;
        }
    }
    hits
}

/// The last thing said in a transcript that contains `q` (already lowercase), with some words either side.
fn last_mention(path: &PathBuf, q: &str) -> Option<SearchHit> {
    let file = std::fs::File::open(path).ok()?;
    let mut found = None;
    for line in BufReader::new(file).lines() {
        let Ok(line) = line else { break };
        if !line.to_ascii_lowercase().contains(q) {
            continue;  // most lines: no need to parse
        }
        let Ok(v) = serde_json::from_str::<Value>(&line) else { continue };
        if v["isSidechain"] == true || v["isMeta"] == true || !matches!(v["type"].as_str(), Some("user" | "assistant")) {
            continue;
        }
        for text in texts(&v["message"]["content"]) {
            if text.starts_with('<') {
                continue;  // command output and reminders Claude Code adds, not what anyone said
            }
            if let Some(at) = text.to_ascii_lowercase().rfind(q) {
                found = Some(snippet(text, at, q.len()));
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
        let path = std::env::temp_dir().join(format!("loom-search-{}.jsonl", std::process::id()));
        let lines = [
            r#"{"type":"user","message":{"content":"Fix the token cache please"}}"#,
            r#"{"type":"assistant","message":{"content":[{"type":"text","text":"The race is in refresh(): two tasks share one Token Cache, and the test asserts order."}]}}"#,
            r#"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"token cache in a subagent"}]}}"#,
            r#"{"type":"user","message":{"content":"<command-output>token cache</command-output>"}}"#,
        ];
        std::fs::write(&path, lines.join("\n")).unwrap();
        let docs = || {
            vec![
                Doc { session: "a".into(), title: "Fix flaky auth".into(), transcript: Some(path.clone()) },
                Doc { session: "b".into(), title: "Token cache docs".into(), transcript: None },
                Doc { session: "c".into(), title: "Other".into(), transcript: Some("/nonexistent".into()) },
            ]
        };
        let hits = run("token CACHE", docs());
        assert_eq!(hits.len(), 2);
        assert_eq!((hits[0].session.as_str(), hits[0].hit.as_str()), ("a", "Token Cache"));
        assert_eq!(hits[0].before, "The race is in refresh(): two tasks share one ");
        assert_eq!(hits[0].after, ", and the test asserts order.");
        assert_eq!((hits[1].session.as_str(), hits[1].hit.as_str()), ("b", ""));
        assert!(run("  ", docs()).is_empty());
        let long = snippet(&format!("{} needle {}", "x ".repeat(100), "y ".repeat(100)), 201, 6);
        assert!(long.before.starts_with('…') && long.after.ends_with('…') && long.hit == "needle");
        let _ = std::fs::remove_file(path);
    }
}
