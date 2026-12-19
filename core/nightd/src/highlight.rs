// SPDX-License-Identifier: Apache-2.0
//! `nightd highlight`: syntax highlighting for the editor, in a process of its own that the app keeps running (not the
//! daemon: the text can be far larger than a frame, a parse mustn't hold up terminals, and a grammar that crashes
//! takes nothing with it). Grammars compile once per process (Swift's query alone takes a quarter second).
//!
//! Requests on stdin: `u32 rev | u16 len | extension | u32 len | text`. Each reply on stdout: `u32 rev | u32 count`,
//! then per span `u32 start, u32 end` (UTF-16 offsets, as AppKit counts) and `u8 kind` ([`KINDS`]); count 0 for a
//! language Nightkite doesn't have. All little-endian. It exits when stdin closes.
//! ponytail: whole-file and not incremental; a reparse per edit is milliseconds for source-sized files.

use std::io::{Read, Write};
use std::collections::HashMap;
use std::process::ExitCode;

use tree_sitter_highlight::{HighlightConfiguration, HighlightEvent, Highlighter};

/// Capture names Nightkite colours, and the kind each becomes: 0 keyword, 1 type, 2 function, 3 string, 4 comment
/// (the design's `kw`, `ty`, `fn`, `st`, `cm`). Names match by prefix, so `function.method` is a function.
const KINDS: &[(&str, u8)] = &[
    ("keyword", 0),
    ("constant.builtin", 0),
    ("boolean", 0),
    ("tag", 0),
    ("type", 1),
    ("constructor", 1),
    ("attribute", 1),
    ("function", 2),
    ("string", 3),
    ("character", 3),
    ("comment", 4),
];

/// The grammar for a file extension (lowercased, without the dot).
fn config(ext: &str) -> Option<HighlightConfiguration> {
    use tree_sitter_highlight::HighlightConfiguration as C;
    let ts_js = || [tree_sitter_typescript::HIGHLIGHTS_QUERY, tree_sitter_javascript::HIGHLIGHT_QUERY].join("\n");
    let mut c = match ext {
        "rs" => C::new(tree_sitter_rust::LANGUAGE.into(), "rust", tree_sitter_rust::HIGHLIGHTS_QUERY, "", ""),
        "swift" => C::new(tree_sitter_swift::LANGUAGE.into(), "swift", tree_sitter_swift::HIGHLIGHTS_QUERY, "", ""),
        "js" | "mjs" | "cjs" | "jsx" | "javascript" => C::new(
            tree_sitter_javascript::LANGUAGE.into(),
            "javascript",
            &[tree_sitter_javascript::JSX_HIGHLIGHT_QUERY, tree_sitter_javascript::HIGHLIGHT_QUERY].join("\n"),
            "",
            "",
        ),
        // TypeScript's query only adds to JavaScript's.
        "ts" | "mts" | "cts" => C::new(tree_sitter_typescript::LANGUAGE_TYPESCRIPT.into(), "typescript", &ts_js(), "", ""),
        "tsx" => C::new(
            tree_sitter_typescript::LANGUAGE_TSX.into(),
            "tsx",
            &[tree_sitter_javascript::JSX_HIGHLIGHT_QUERY, &ts_js()].join("\n"),
            "",
            "",
        ),
        "py" | "pyi" => C::new(tree_sitter_python::LANGUAGE.into(), "python", tree_sitter_python::HIGHLIGHTS_QUERY, "", ""),
        "go" => C::new(tree_sitter_go::LANGUAGE.into(), "go", tree_sitter_go::HIGHLIGHTS_QUERY, "", ""),
        "rb" | "rake" | "gemspec" => C::new(tree_sitter_ruby::LANGUAGE.into(), "ruby", tree_sitter_ruby::HIGHLIGHTS_QUERY, "", ""),
        "json" | "jsonc" => C::new(tree_sitter_json::LANGUAGE.into(), "json", tree_sitter_json::HIGHLIGHTS_QUERY, "", ""),
        "toml" => C::new(tree_sitter_toml_ng::LANGUAGE.into(), "toml", tree_sitter_toml_ng::HIGHLIGHTS_QUERY, "", ""),
        "yaml" | "yml" => C::new(tree_sitter_yaml::LANGUAGE.into(), "yaml", tree_sitter_yaml::HIGHLIGHTS_QUERY, "", ""),
        "sh" | "bash" | "zsh" => C::new(tree_sitter_bash::LANGUAGE.into(), "bash", tree_sitter_bash::HIGHLIGHT_QUERY, "", ""),
        "html" | "htm" => C::new(tree_sitter_html::LANGUAGE.into(), "html", tree_sitter_html::HIGHLIGHTS_QUERY, tree_sitter_html::INJECTIONS_QUERY, ""),
        "css" => C::new(tree_sitter_css::LANGUAGE.into(), "css", tree_sitter_css::HIGHLIGHTS_QUERY, "", ""),
        _ => return None,
    }
    .ok()?;
    let names: Vec<&str> = KINDS.iter().map(|k| k.0).collect();
    c.configure(&names);
    Some(c)
}

/// Spans for `text` in the language of `ext`: `(start, end, kind)` in UTF-16 offsets, in order, not overlapping.
/// Compiled grammars by extension (`None`: not one Nightkite has), kept for the life of the process.
#[derive(Default)]
pub struct Grammars(HashMap<String, Option<HighlightConfiguration>>);

impl Grammars {
    fn get(&mut self, ext: &str) -> Option<&HighlightConfiguration> {
        self.0.entry(ext.to_string()).or_insert_with(|| config(ext)).as_ref()
    }

    /// Spans for `text` in the language of `ext`: `(start, end, kind)` in UTF-16 offsets, in order, not overlapping.
    pub fn spans(&mut self, ext: &str, text: &str) -> Option<Vec<(u32, u32, u8)>> {
        self.get(ext)?;
        // HTML's <script> and <style>.
        if ext == "html" || ext == "htm" {
            self.get("js");
            self.get("css");
        }
        spans(&self.0, ext, text)
    }
}

fn spans(grammars: &HashMap<String, Option<HighlightConfiguration>>, ext: &str, text: &str) -> Option<Vec<(u32, u32, u8)>> {
    let main = grammars.get(ext)?.as_ref()?;
    let injected = |name: &str| grammars.get(if name == "javascript" { "js" } else { name }).and_then(Option::as_ref);
    let mut hl = Highlighter::new();
    let events = hl.highlight(main, text.as_bytes(), None, None, injected).ok()?;
    let mut out: Vec<(u32, u32, u8)> = Vec::new();
    let mut stack: Vec<u8> = Vec::new();
    // Byte offsets to UTF-16 in one forward pass: events come in order.
    let (mut byte, mut unit) = (0usize, 0u32);
    let mut utf16 = |to: usize| {
        // An offset inside a character (a grammar recovering from an error) waits for the next one.
        if let Some(run) = text.get(byte..to).filter(|_| to > byte) {
            unit += run.chars().map(|c| c.len_utf16() as u32).sum::<u32>();
            byte = to;
        }
        unit
    };
    for e in events {
        match e.ok()? {
            HighlightEvent::HighlightStart(h) => stack.push(KINDS[h.0].1),
            HighlightEvent::HighlightEnd => {
                stack.pop();
            }
            HighlightEvent::Source { start, end } => {
                let Some(&kind) = stack.last() else { continue };
                let (s, e) = (utf16(start), utf16(end));
                match out.last_mut() {
                    Some(last) if last.1 == s && last.2 == kind => last.1 = e,
                    _ if s < e => out.push((s, e, kind)),
                    _ => {}
                }
            }
        }
    }
    Some(out)
}

pub fn run() -> ExitCode {
    let mut grammars = Grammars::default();
    let (mut stdin, mut stdout) = (std::io::stdin().lock(), std::io::stdout().lock());
    let mut read = |n: usize| -> Option<Vec<u8>> {
        let mut b = vec![0; n];
        stdin.read_exact(&mut b).ok().map(|_| b)
    };
    let u32_at = |b: &[u8]| u32::from_le_bytes(b[..4].try_into().unwrap());
    loop {
        let Some(head) = read(6) else { return ExitCode::SUCCESS };  // the app closed stdin
        let rev = u32_at(&head);
        let Some(ext) = read(u16::from_le_bytes([head[4], head[5]]) as usize) else { return ExitCode::FAILURE };
        let Some(len) = read(4) else { return ExitCode::FAILURE };
        let Some(text) = read(u32_at(&len) as usize) else { return ExitCode::FAILURE };
        let ext = String::from_utf8_lossy(&ext).to_lowercase();
        let spans = std::str::from_utf8(&text).ok().and_then(|t| grammars.spans(&ext, t)).unwrap_or_default();
        let mut buf = Vec::with_capacity(8 + spans.len() * 9);
        buf.extend_from_slice(&rev.to_le_bytes());
        buf.extend_from_slice(&(spans.len() as u32).to_le_bytes());
        for (s, e, k) in spans {
            buf.extend_from_slice(&s.to_le_bytes());
            buf.extend_from_slice(&e.to_le_bytes());
            buf.push(k);
        }
        if stdout.write_all(&buf).and_then(|_| stdout.flush()).is_err() {
            return ExitCode::FAILURE;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn spans(ext: &str, text: &str) -> Option<Vec<(u32, u32, u8)>> {
        Grammars::default().spans(ext, text)
    }

    /// Every grammar loads with its queries (mismatches only show at run time) and colours a keyword.
    #[test]
    fn every_language_highlights() {
        let samples = [
            ("rs", "fn main() { let x = \"hi\"; }"),
            ("swift", "func f() { let x = \"hi\" }"),
            ("js", "function f() { return \"hi\"; }"),
            ("ts", "function f(): string { return \"hi\"; }"),
            ("tsx", "function F() { return <div>\"hi\"</div>; }"),
            ("py", "def f():\n    return \"hi\"\n"),
            ("go", "package main\nfunc f() string { return \"hi\" }"),
            ("rb", "def f\n  \"hi\"\nend\n"),
            ("json", "{\"a\": \"hi\"}"),
            ("toml", "a = \"hi\""),
            ("yaml", "a: \"hi\""),
            ("sh", "if true; then echo \"hi\"; fi"),
            ("html", "<p class=\"a\">hi</p>"),
            ("css", "a { color: red; } /* hi */"),
        ];
        for (ext, src) in samples {
            let s = spans(ext, src).unwrap_or_else(|| panic!("{ext} failed"));
            assert!(!s.is_empty(), "{ext}: nothing coloured");
            assert!(s.windows(2).all(|w| w[0].1 <= w[1].0), "{ext}: spans overlap");
        }
        assert!(spans("nope", "x").is_none());
    }

    #[test]
    fn offsets_count_utf16_and_html_injects_script() {
        // "é" is 2 bytes, 1 unit; "😀" is 4 bytes, 2 units.
        let src = "// é😀\nfn x() {}";
        let s = spans("rs", src).unwrap();
        assert_eq!(s[0], (0, 6, 4), "the comment, in UTF-16 units");
        let fn_at = src.encode_utf16().count() as u32 - "fn x() {}".len() as u32;
        assert!(s.iter().any(|&(a, _, k)| a == fn_at && k == 0), "fn is a keyword after the emoji: {s:?}");

        let html = "<script>const a = 1;</script><style>a { color: red; }</style>";
        let s = spans("html", html).unwrap();
        let at = |w: &str| html.find(w).unwrap() as u32;
        assert!(s.iter().any(|&(a, _, k)| a == at("const") && k == 0), "script is JavaScript: {s:?}");
    }
}
