// SPDX-License-Identifier: Apache-2.0
//! Chat sessions: Claude Code in print mode, speaking JSON lines on its stdin and stdout
//! (`--input-format stream-json --output-format stream-json`). Its events become a short list of items the daemon
//! keeps, so a client that attaches mid-turn sees the turn so far and any question still waiting.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::sync::atomic::Ordering::Relaxed;
use std::path::Path;

use night_proto::{ChatChoice, ChatCommand, ChatContext, ChatImage, ChatInfo, ChatItem, ChatKind, ChatPart, DaemonMsg, Reply, SessionState, Todo, TodoState};
use serde_json::{json, Value};
use tokio::sync::mpsc;

use crate::hooks;
use crate::terminal::Out;

#[path = "acp.rs"]
pub mod acp;

/// Caps that keep any one item well inside a frame.
const MAX_TEXT: usize = 200_000;
const MAX_LINE: usize = 300;
const MAX_DIFF_LINES: usize = 40;
/// The end of a command's output that's kept.
const MAX_OUTPUT_LINES: usize = 12;
const MAX_TODOS: usize = 50;
/// Unchanged lines shown either side of a change.
const CONTEXT: usize = 3;

/// A chat's conversation and who's following it. Outlives its process (not the daemon), so switching views or
/// resuming keeps what was said.
#[derive(Default)]
pub struct Chat {
    pub items: Vec<ChatItem>,
    next: u32,
    /// Each follower's frames go through its own queue, so they arrive in order and none is dropped.
    conns: HashMap<u64, Follower>,
    /// Items changed since the last flush.
    changed: BTreeSet<u32>,
    /// Items whose words only grew since the last flush: how much of each was sent.
    grown: BTreeMap<u32, usize>,
    pub flush_pending: bool,
    /// The text block streaming in now.
    streaming: Option<u32>,
    /// Claude's tool_use id → the item showing it.
    tools: HashMap<String, u32>,
    /// The item showing the agent's plan, once it has one.
    plan: Option<u32>,
    /// Open permission requests: request id → (item, the tool's input, which an allow hands back).
    asks: HashMap<String, (u32, Value)>,
    /// The user asked to stop this turn, so its end reads as theirs, not an error.
    pub stopping: bool,
    /// Reading back a saved conversation: times come from its lines, not the clock.
    replaying: bool,
    /// An ACP agent's chat (None: Claude's).
    pub acp: Option<acp::Acp>,
    /// Lines to send the agent, made while reading its output (an ACP agent's requests get replies).
    pub outbox: Vec<String>,
    /// What the agent offers and what's chosen, for the app's controls.
    pub info: ChatInfo,
    info_changed: bool,
    /// Choices made while the agent couldn't take them (ended, or mid-turn): applied when it can.
    wanted: Wanted,
    /// Its own Claude has been started, so what it offers (and what you chose) comes from that one.
    started: bool,
    /// The thinking block streaming in now, and when it started.
    thinking: Option<(u32, u64)>,
    /// The model's name as people know it ("Opus 5.5"), for the end of a turn.
    model_name: String,
    /// The model Claude's default stands for, whatever this chat uses.
    default_model: String,
    /// Claude's models: its id for a model (`claude-opus-5-5`) → (Nightkite's choice id, name, effort levels).
    resolved: Vec<(String, String, String, Vec<String>)>,
    /// Slash commands Nightkite sent itself (`/effort`): their reply and end are kept out of the conversation.
    quiet: u32,
    /// Images for the message an ended session starts again with.
    pub next_images: Vec<ChatImage>,
    /// What it offers changed since the daemon last remembered it.
    offers_changed: bool,
}

#[derive(Default, Clone)]
struct Wanted {
    model: Option<String>,
    effort: Option<String>,
    mode: Option<String>,
}

/// Claude Code's permission modes Nightkite offers, in its words.
const CLAUDE_MODES: [(&str, &str, &str); 4] = [
    ("default", "Ask before edits", "Asks before each edit and command"),
    ("acceptEdits", "Accept edits", "Edits files without asking; asks before commands"),
    ("plan", "Plan first", "Reads and plans; changes nothing until you approve"),
    ("auto", "Auto", "Asks only before risky or irreversible actions"),
];

/// Claude's effort levels, after Auto (its own default, chosen with `/effort auto`; Nightkite's empty choice).
fn auto_first(levels: &[String]) -> Vec<ChatChoice> {
    if levels.is_empty() {
        return vec![];
    }
    std::iter::once(ChatChoice { id: String::new(), name: "Auto".into(), detail: String::new() })
        .chain(levels.iter().map(|e| ChatChoice { id: e.clone(), name: effort_name(e), detail: String::new() }))
        .collect()
}

/// Whether a turn's error is Claude Code being signed out (an expired or missing login, a bad key).
fn signed_out(why: &str) -> bool {
    let w = why.to_lowercase();
    ["failed to authenticate", "not logged in", "run /login", "invalid api key", "oauth token has expired", "oauth session expired"].iter().any(|p| w.contains(p))
}

/// An effort level's name: Claude's ids are short.
fn effort_name(id: &str) -> String {
    match id {
        "xhigh" => "Extra".into(),
        _ => id.chars().take(1).flat_map(char::to_uppercase).chain(id.chars().skip(1)).collect(),
    }
}

impl Chat {
    fn push(&mut self, kind: ChatKind) -> u32 {
        self.next += 1;
        self.items.push(ChatItem { id: self.next, sent: 0, kind });
        self.changed.insert(self.next);
        self.next
    }

    fn item(&mut self, id: u32) -> Option<&mut ChatKind> {
        self.changed.insert(id);
        // Ids are increasing, so the item is found by binary search.
        let i = self.items.binary_search_by_key(&id, |it| it.id).ok()?;
        Some(&mut self.items[i].kind)
    }

    /// Adds streamed words to an item, up to the most it holds.
    pub(crate) fn grow(&mut self, id: u32, more: &str) {
        let Ok(i) = self.items.binary_search_by_key(&id, |it| it.id) else { return };
        if let ChatKind::Text { text } | ChatKind::Thinking { text, .. } = &mut self.items[i].kind
            && text.len() < MAX_TEXT
        {
            self.grown.entry(id).or_insert(text.len());
            text.push_str(&cap(more, MAX_TEXT));
        }
    }

    #[cfg(test)]
    pub fn user(&mut self, text: &str) {
        self.user_at(text, now_ms(), vec![]);
    }

    /// Your message, sent at `at` (Unix ms; 0 when not known), with previews of its images.
    fn user_at(&mut self, text: &str, at: u64, images: Vec<String>) {
        self.trim();
        self.streaming = None;
        self.end_thinking(at);
        self.stopping = false; // a stop that never landed (the turn had already ended) isn't this turn's
        let id = self.push(ChatKind::User { text: cap(text, MAX_TEXT), images });
        if let Some(last) = self.items.last_mut().filter(|i| i.id == id) {
            last.sent = at;
        }
    }

    pub fn note(&mut self, text: String) {
        self.streaming = None;
        self.push(ChatKind::Meta { text });
    }

    /// Takes one line of Claude's output. Returns the session's new state, when it has one.
    pub fn apply(&mut self, v: &Value) -> Option<(SessionState, String)> {
        let state = if self.acp.is_some() { self.apply_acp(v) } else { self.apply_line(v) };
        // While a question is still open (parallel tool calls: one answered, another waiting), it still needs you.
        if self.asking() && state.as_ref().is_some_and(|(s, _)| *s == SessionState::Working) {
            return None;
        }
        state
    }

    fn apply_line(&mut self, v: &Value) -> Option<(SessionState, String)> {
        let s = |v: &Value, k: &str| v.get(k).and_then(Value::as_str).unwrap_or("").to_string();
        // ponytail: a sub-agent's own messages are skipped; its Task call shows as one tool.
        // (Never a permission request: a sub-agent's must still be answered.)
        if v["type"] != "control_request" && v.get("parent_tool_use_id").is_some_and(|p| !p.is_null()) {
            return None;
        }
        match v.get("type").and_then(Value::as_str)? {
            "stream_event" => {
                let e = &v["event"];
                match e.get("type").and_then(Value::as_str)? {
                    "content_block_start" if e["content_block"]["type"] == "text" => {
                        self.end_thinking(self.when(v));
                        self.streaming = Some(self.push(ChatKind::Text { text: String::new() }));
                    }
                    "content_block_start" if e["content_block"]["type"] == "thinking" => {
                        self.streaming = None;
                        self.end_thinking(self.when(v));
                        let id = self.push(ChatKind::Thinking { text: String::new(), took: 0 });
                        self.thinking = Some((id, self.when(v)));
                    }
                    "content_block_delta" if e["delta"]["type"] == "thinking_delta" => {
                        let (id, _) = self.thinking?;
                        self.grow(id, e["delta"]["thinking"].as_str().unwrap_or(""));
                    }
                    "content_block_delta" if e["delta"]["type"] == "text_delta" => {
                        let id = self.streaming?;
                        self.grow(id, e["delta"]["text"].as_str().unwrap_or(""));
                    }
                    _ => {}
                }
                None
            }
            // One block per message: the whole of what just streamed, or a tool call.
            "assistant" => {
                // The reply to a command Nightkite sent itself (`/effort`) isn't part of the conversation.
                if self.quiet > 0 && v["message"]["model"] == "<synthetic>" {
                    return None;
                }
                if let Some(m) = v["message"]["model"].as_str() {
                    self.saw_model(m);
                }
                let mut state = None;
                for block in v["message"]["content"].as_array()? {
                    match block.get("type").and_then(Value::as_str) {
                        Some("thinking") => {
                            let full = cap(block["thinking"].as_str().unwrap_or(""), MAX_TEXT);
                            match self.thinking.take() {
                                Some((id, at)) => {
                                    let end = self.when(v);
                                    if let Some(ChatKind::Thinking { text, took }) = self.item(id) {
                                        if !full.is_empty() {
                                            *text = full;
                                        }
                                        if at > 0 && end > at {
                                            *took = (end - at).min(u32::MAX as u64) as u32;
                                        }
                                    }
                                }
                                None => {
                                    self.push(ChatKind::Thinking { text: full, took: 0 });
                                }
                            }
                        }
                        Some("text") => {
                            self.end_thinking(self.when(v));
                            let full = cap(block["text"].as_str().unwrap_or(""), MAX_TEXT);
                            match self.streaming.take() {
                                Some(id) => {
                                    if let Some(ChatKind::Text { text }) = self.item(id) {
                                        *text = full;
                                    }
                                }
                                None => {
                                    self.push(ChatKind::Text { text: full });
                                }
                            }
                        }
                        Some("tool_use") => {
                            self.streaming = None;
                            self.end_thinking(self.when(v));
                            let (tool, input) = (s(block, "name"), &block["input"]);
                            if tool == "TodoWrite" {
                                self.set_plan(input);
                                state = Some((SessionState::Working, hooks::doing(&tool, Some(input))));
                                continue;
                            }
                            let (diff, added, removed) = diff(&tool, input);
                            let note = if tool == "Bash" { cap(input["description"].as_str().unwrap_or("").lines().next().unwrap_or(""), MAX_LINE) } else { String::new() };
                            let id = self.push(ChatKind::Tool { tool: tool.clone(), arg: arg(&tool, input), result: None, failed: false, diff, added, removed, note, output: vec![], at: self.when(v), took: 0 });
                            self.tools.insert(s(block, "id"), id);
                            state = Some((SessionState::Working, hooks::doing(&tool, Some(input))));
                        }
                        _ => {}
                    }
                }
                state
            }
            "user" => {
                for block in v["message"]["content"].as_array()? {
                    if block["type"] != "tool_result" {
                        continue;
                    }
                    let Some(&id) = self.tools.get(block["tool_use_id"].as_str().unwrap_or("")) else { continue };
                    let failed = block["is_error"].as_bool().unwrap_or(false);
                    let end = self.when(v);
                    if let Some(ChatKind::Tool { tool, result, failed: f, output, at, took, .. }) = self.item(id) {
                        *result = Some(outcome(&block["content"]));
                        *f = failed;
                        if tool == "Bash" {
                            *output = tail(&block["content"]);
                            // A command's last line is usually its verdict ("3 passed"): it says more than a count.
                            if let Some(last) = output.last() {
                                *result = Some(cap(last.trim(), 120));
                            }
                        }
                        if *at > 0 && end > 0 {
                            *took = end.saturating_sub(*at).min(u32::MAX as u64) as u32;
                        }
                    }
                }
                Some((SessionState::Working, "Thinking".into()))
            }
            "control_request" if v["request"]["subtype"] == "can_use_tool" => {
                self.streaming = None;
                let r = &v["request"];
                let (tool, input) = (s(r, "tool_name"), r["input"].clone());
                let title = match tool.as_str() {
                    "Bash" => "Allow Claude to run this command?".to_string(),
                    "Edit" | "MultiEdit" | "Write" | "NotebookEdit" => "Allow Claude to edit this file?".to_string(),
                    t => format!("Allow Claude to use {t}?"),
                };
                let item = self.push(ChatKind::Ask { request: s(v, "request_id"), tool: tool.clone(), title, arg: arg(&tool, &input), allowed: None });
                self.asks.insert(s(v, "request_id"), (item, input.clone()));
                Some((SessionState::NeedsYou, hooks::asks(&tool, Some(&input))))
            }
            "result" => {
                // The end of a command Nightkite sent itself: not a turn.
                if self.quiet > 0 && v["num_turns"].as_u64() == Some(0) {
                    self.quiet -= 1;
                    return None;
                }
                self.drop_asks(); // the turn is over (or was stopped): nothing left can be answered
                self.end_thinking(self.when(v));
                let took = took_words(v["duration_ms"].as_u64().unwrap_or(0) / 1000);
                let on = if self.model_name.is_empty() { String::new() } else { format!(" · {}", self.model_name) };
                if std::mem::take(&mut self.stopping) {
                    self.push(ChatKind::Meta { text: format!("Stopped by you after {took}") });
                } else if v["is_error"].as_bool().unwrap_or(false) || v["subtype"] != "success" {
                    let why = v["result"].as_str().filter(|r| !r.is_empty()).map(|r| cap(r, MAX_LINE)).unwrap_or_else(|| s(v, "subtype").replace('_', " "));
                    if signed_out(&why) {
                        // Claude Code isn't signed in: its own /login, in its terminal, then send again.
                        self.push(ChatKind::SignIn { agent: "Claude".into(), command: "/login".into() });
                        self.outbox.push(context_line());
                        return Some((SessionState::NeedsYou, "Sign in to Claude".into()));
                    }
                    self.push(ChatKind::Error { text: format!("Stopped after {took}: {why}") });
                } else {
                    self.push(ChatKind::Meta { text: format!("Worked for {took}{on}") });
                }
                // Between turns: how full the context is now, and any choice that waited for the turn to end.
                self.outbox.push(context_line());
                let wanted = std::mem::take(&mut self.wanted);
                let lines = self.claude_set(wanted);
                self.outbox.extend(lines);
                Some((SessionState::Idle, String::new()))
            }
            "system" if v["subtype"] == "init" => {
                if let Some(m) = v["model"].as_str() {
                    self.saw_model(m);
                }
                if let Some(m) = v["permissionMode"].as_str() {
                    self.set_info(|i| i.mode = m.to_string());
                }
                None
            }
            "system" if v["subtype"] == "status" => {
                if let Some(m) = v["permissionMode"].as_str() {
                    self.set_info(|i| i.mode = m.to_string());
                }
                None
            }
            "system" if v["subtype"] == "commands_changed" => {
                let commands = commands(&v["commands"]);
                self.set_info(|i| i.commands = commands);
                None
            }
            "control_response" => {
                let r = &v["response"];
                match r["request_id"].as_str() {
                    Some("nightkite-init") => self.claude_ready(&r["response"]),
                    Some("nightkite-ctx") => {
                        let c = &r["response"];
                        let mut parts: Vec<ChatPart> = c["categories"].as_array().map(Vec::as_slice).unwrap_or_default().iter()
                            .filter(|p| p["kind"] == "used")
                            .map(|p| ChatPart { name: cap(p["name"].as_str().unwrap_or(""), 60), tokens: p["tokens"].as_u64().unwrap_or(0) })
                            .filter(|p| p.tokens > 0)
                            .collect();
                        parts.sort_by(|a, b| b.tokens.cmp(&a.tokens));
                        let context = ChatContext { used: c["totalTokens"].as_u64().unwrap_or(0), max: c["maxTokens"].as_u64().unwrap_or(0), parts };
                        if context.max > 0 {
                            self.set_info(|i| i.context = Some(context));
                        }
                    }
                    _ => {}
                }
                None
            }
            _ => None,
        }
    }

    /// The agent rewrote its plan: show the new one where the old one was.
    fn set_plan(&mut self, input: &Value) {
        let todos = input["todos"].as_array().map(Vec::as_slice).unwrap_or_default().iter().take(MAX_TODOS).map(|t| Todo {
            text: cap(t["content"].as_str().unwrap_or(""), MAX_LINE),
            state: match t["status"].as_str() {
                Some("completed") => TodoState::Completed,
                Some("in_progress") => TodoState::InProgress,
                _ => TodoState::Pending,
            },
        });
        self.show_plan(todos.collect());
    }

    /// The plan as it is now, where the last one was.
    fn show_plan(&mut self, todos: Vec<Todo>) {
        match self.plan.and_then(|id| self.item(id)) {
            Some(ChatKind::Plan { todos: old }) => *old = todos,
            _ => self.plan = Some(self.push(ChatKind::Plan { todos })),
        }
    }

    /// The first lines the agent gets.
    pub fn opening(&mut self) -> Vec<String> {
        if self.acp.is_some() {
            return self.acp_opening();
        }
        // A new process: nothing of the last one's is still to come, and it starts at its default effort.
        self.quiet = 0;
        self.started = true;
        if self.wanted.effort.is_none() && !self.info.effort.is_empty() {
            self.wanted.effort = Some(self.info.effort.clone());
        }
        let mut lines = vec![initialize(), context_line()];
        let wanted = std::mem::take(&mut self.wanted);
        lines.extend(self.claude_set(wanted));
        lines
    }

    /// A message from you: shown, and the lines that send it.
    #[cfg(test)]
    pub fn send(&mut self, text: &str) -> Vec<String> {
        self.send_with(text, &[])
    }

    /// A message with images: shown (with their previews), and the lines that send it.
    pub fn send_with(&mut self, text: &str, images: &[ChatImage]) -> Vec<String> {
        self.user_at(text, now_ms(), images.iter().map(|i| i.preview.clone()).filter(|p| !p.is_empty()).collect());
        if self.acp.is_some() { self.acp_prompt(text, images) } else { vec![user_line(text, images)] }
    }

    /// A model, effort or mode chosen in the app. `idle`: the agent is between turns (Claude takes `/effort` only
    /// then, so a change mid-turn waits for its end). Returns the lines to send now.
    pub fn choose(&mut self, model: Option<String>, effort: Option<String>, mode: Option<String>, running: bool, idle: bool) -> Vec<String> {
        self.set_info(|i| {
            if let Some(m) = &model { i.model = m.clone() }
            if let Some(e) = &effort { i.effort = e.clone() }
            if let Some(m) = &mode { i.mode = m.clone() }
        });
        let mut effort = effort;
        if let Some(m) = &model {
            self.model_name = self.info.models.iter().find(|c| &c.id == m).map(|c| c.name.clone()).unwrap_or_default();
            let before = self.info.effort.clone();
            self.efforts_for(m);
            // The new model doesn't have the level it ran at: it goes back to Auto, in the agent too.
            if effort.is_none() && !before.is_empty() && self.info.effort.is_empty() {
                effort = Some(String::new());
            }
        }
        let w = Wanted { model, effort, mode };
        if !running {
            self.want(w);
            return vec![];
        }
        if self.acp.is_some() {
            return self.acp_set(w);
        }
        // The mode and model switch at once; effort is a command, which waits for the turn to end.
        let (now, later) = if idle { (w, Wanted::default()) } else { (Wanted { effort: None, ..w.clone() }, Wanted { effort: w.effort, ..Wanted::default() }) };
        self.want(later);
        self.claude_set(now)
    }

    fn want(&mut self, w: Wanted) {
        self.wanted.model = w.model.or(self.wanted.model.take());
        self.wanted.effort = w.effort.or(self.wanted.effort.take());
        self.wanted.mode = w.mode.or(self.wanted.mode.take());
    }

    /// The lines that make Claude use these choices.
    fn claude_set(&mut self, w: Wanted) -> Vec<String> {
        let mut out = vec![];
        if let Some(m) = w.model {
            out.push(json!({ "type": "control_request", "request_id": "nightkite-model", "request": { "subtype": "set_model", "model": m } }).to_string());
        }
        if let Some(m) = w.mode {
            out.push(json!({ "type": "control_request", "request_id": "nightkite-mode", "request": { "subtype": "set_permission_mode", "mode": m } }).to_string());
        }
        if let Some(e) = w.effort.filter(|e| e.chars().all(|c| c.is_ascii_alphanumeric())) {
            self.quiet += 1;
            out.push(user_line(&format!("/effort {}", if e.is_empty() { "auto" } else { &e }), &[]));
        }
        out
    }

    /// Claude answered `initialize`: its models (with their effort levels), commands and permission mode.
    fn claude_ready(&mut self, r: &Value) {
        let list = r["models"].as_array().map(Vec::as_slice).unwrap_or_default();
        self.resolved = list.iter().filter(|m| m["value"] != "default").map(|m| (
            m["resolvedModel"].as_str().unwrap_or("").to_string(),
            m["value"].as_str().unwrap_or("").to_string(),
            m["displayName"].as_str().unwrap_or("").to_string(),
            m["supportedEffortLevels"].as_array().map(|e| e.iter().filter_map(|x| x.as_str().map(str::to_string)).collect()).unwrap_or_default(),
        )).collect();
        // Older models ("overflow") stay out of the menu, as in Claude Code's own picker; still known by name above.
        let models: Vec<ChatChoice> = list.iter().filter(|m| m["value"] != "default" && m["overflow"] != true).map(|m| ChatChoice {
            id: m["value"].as_str().unwrap_or("").into(),
            name: cap(m["displayName"].as_str().unwrap_or(""), 60),
            detail: cap(m["description"].as_str().unwrap_or(""), 120),
        }).collect();
        let efforts = self.resolved.first().map(|r| auto_first(&r.3)).unwrap_or_default();
        let auto = list.iter().any(|m| m["supportsAutoMode"] == true);
        let modes = CLAUDE_MODES.iter().filter(|m| m.0 != "auto" || auto).map(|(id, name, detail)| ChatChoice { id: (*id).into(), name: (*name).into(), detail: (*detail).into() }).collect();
        let commands = commands(&r["commands"]);
        let mode = r["current_permission_mode"].as_str().map(str::to_string);
        // Until Claude says which model answers, the one its default stands for (so the app shows "Opus 5.5", not "Default").
        let default_model = list.iter().find(|m| m["value"] == "default").and_then(|d| d["resolvedModel"].as_str())
            .and_then(|r| self.resolved.iter().find(|x| x.0 == r)).map(|x| x.1.clone());
        self.set_info(|i| {
            i.models = models;
            i.efforts = efforts;
            i.modes = modes;
            i.commands = commands;
            i.images = true;
            if let Some(m) = mode.filter(|_| i.mode.is_empty()) { i.mode = m }
            if let Some(id) = default_model.clone().filter(|_| i.model.is_empty()) { i.model = id }
        });
        self.default_model = default_model.unwrap_or_default();
        // The model it runs: the default, or the one chosen before it started.
        let m = self.info.model.clone();
        self.efforts_for(&m);
        if self.model_name.is_empty() {
            self.model_name = self.resolved.iter().find(|r| r.1 == m).map(|r| r.2.clone()).unwrap_or_default();
        }
    }

    /// Claude says which model answers (`claude-opus-5-5`): the choice it is, and its name.
    fn saw_model(&mut self, resolved: &str) {
        if let Some((_, id, name, _)) = self.resolved.iter().find(|r| r.0 == resolved).cloned() {
            self.model_name = name;
            if self.info.model != id {
                self.set_info(|i| i.model = id.clone());
                self.efforts_for(&id);
            }
        }
    }

    /// What this agent offered in another chat (or a quick look at it), while this one hasn't started: so the
    /// app's controls and `/` list work before the first message.
    pub fn adopt(&mut self, o: &ChatInfo) {
        if !self.info.models.is_empty() || !self.info.commands.is_empty() {
            return;
        }
        self.set_info(|i| {
            i.models = o.models.clone();
            i.efforts = o.efforts.clone();
            i.modes = o.modes.clone();
            i.commands = o.commands.clone();
            i.images = o.images;
            if i.mode.is_empty() { i.mode = o.mode.clone() }
            if i.model.is_empty() { i.model = o.model.clone() }
        });
    }

    /// Claude's fresh answer, over what this chat adopted from the last run's. Not once its own Claude has started.
    /// What you chose meanwhile stays, if it's still offered.
    pub fn refresh(&mut self, o: &ChatInfo) {
        if self.acp.is_some() || self.started {
            return;
        }
        let has = |list: &[ChatChoice], id: &Option<String>| id.as_ref().is_some_and(|id| list.iter().any(|c| &c.id == id));
        self.wanted.model.take_if(|m| !has(&o.models, &Some(m.clone())));
        self.wanted.mode.take_if(|m| !has(&o.modes, &Some(m.clone())));
        let (model, mode) = (self.wanted.model.clone(), self.wanted.mode.clone());
        self.set_info(|i| {
            i.models = o.models.clone();
            i.efforts = o.efforts.clone();
            i.modes = o.modes.clone();
            i.commands = o.commands.clone();
            i.images = o.images;
            i.model = model.unwrap_or_else(|| o.model.clone());
            if mode.is_none() && !has(&o.modes, &Some(i.mode.clone())) { i.mode = o.mode.clone() }
            if !has(&o.efforts, &Some(i.effort.clone())) { i.effort.clear() }
        });
    }

    /// What it offers, once it changed, to remember for its other chats (not what's chosen here, nor this context).
    pub fn take_offers(&mut self) -> Option<ChatInfo> {
        std::mem::take(&mut self.offers_changed).then(|| self.offers()).flatten()
    }

    /// What it offers (not what's chosen here, nor this context).
    pub fn offers(&self) -> Option<ChatInfo> {
        (!self.info.models.is_empty() || !self.info.commands.is_empty()).then(|| ChatInfo {
            model: if self.default_model.is_empty() { self.info.model.clone() } else { self.default_model.clone() },
            models: self.info.models.clone(),
            efforts: self.info.efforts.clone(),
            modes: self.info.modes.clone(),
            commands: self.info.commands.clone(),
            images: self.info.images,
            mode: "default".into(),
            ..ChatInfo::default()
        })
    }

    fn set_info(&mut self, f: impl FnOnce(&mut ChatInfo)) {
        let before = self.info.clone();
        f(&mut self.info);
        if self.info != before {
            self.info_changed = true;
            if self.info.models != before.models || self.info.commands != before.commands || self.info.modes != before.modes || self.info.efforts != before.efforts {
                self.offers_changed = true;
            }
        }
    }

    /// Effort levels follow the model (Claude's differ by model).
    fn efforts_for(&mut self, model: &str) {
        let Some(levels) = self.resolved.iter().find(|r| r.1 == model).map(|r| r.3.clone()) else { return };
        if levels.is_empty() {
            return;
        }
        self.set_info(|i| {
            i.efforts = auto_first(&levels);
            if !i.effort.is_empty() && !levels.contains(&i.effort) { i.effort.clear() }
        });
    }

    /// The thinking that was streaming is over (at `end`, Unix ms): how long it took.
    fn end_thinking(&mut self, end: u64) {
        let Some((id, at)) = self.thinking.take() else { return };
        if let Some(ChatKind::Thinking { took, .. }) = self.item(id)
            && at > 0
            && end > at
        {
            *took = (end - at).min(u32::MAX as u64) as u32;
        }
    }

    /// Stops the turn.
    pub fn interrupt(&mut self) -> Vec<String> {
        if self.acp.is_some() { self.acp_interrupt() } else { vec![interrupt_line(&crate::store::uuid())] }
    }

    /// Who's talking, for what Nightkite says about it.
    pub fn agent_name(&self) -> String {
        self.acp.as_ref().map_or("Claude".into(), |a| a.name.clone())
    }

    /// Answers a permission request: the line to send Claude, or None if there's no such request (any more).
    pub fn answer(&mut self, request: &str, allow: bool) -> Option<String> {
        if self.acp.is_some() {
            return self.acp_answer(request, allow);
        }
        let (item, input) = self.asks.remove(request)?;
        if let Some(ChatKind::Ask { allowed, .. }) = self.item(item) {
            *allowed = Some(allow);
        }
        let response = if allow { json!({ "behavior": "allow", "updatedInput": input }) } else { json!({ "behavior": "deny", "message": "The user denied this." }) };
        Some(json!({ "type": "control_response", "response": { "subtype": "success", "request_id": request, "response": response } }).to_string())
    }

    /// Whether a question is still waiting for an answer.
    pub fn asking(&self) -> bool {
        !self.asks.is_empty()
    }

    /// It asked to be signed in since your last message (later notes don't change that; sending again does).
    pub fn signing_in(&self) -> bool {
        self.items.iter().rev().take_while(|it| !matches!(it.kind, ChatKind::User { .. })).any(|it| matches!(it.kind, ChatKind::SignIn { .. }))
    }

    /// Questions that can no longer be answered (the turn or the process ended): mark them so.
    pub fn drop_asks(&mut self) {
        for (_, (item, _)) in std::mem::take(&mut self.asks) {
            if let Some(ChatKind::Ask { allowed, .. }) = self.item(item) {
                *allowed = Some(false);
            }
        }
        self.streaming = None;
    }

    /// Keeps the last `HISTORY_ITEMS`, as a chat read back from disk has: every client lays out, and a phone downloads,
    /// all there are. Not while it waits for an answer. Whoever is already reading keeps what they have.
    fn trim(&mut self) {
        if !self.asking() {
            self.items.drain(..self.items.len().saturating_sub(HISTORY_ITEMS));
        }
    }

    pub fn follow(&mut self, session: &str, conn: u64, out: Out) {
        self.trim();
        self.flush(session);  // what's streaming so far is in the snapshot: the next words follow it
        let (tx, mut rx) = mpsc::unbounded_channel::<Vec<u8>>();
        let pending = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let drained = pending.clone();
        tokio::task::spawn_local(async move {
            while let Some(f) = rx.recv().await {
                drained.fetch_sub(f.len().min(drained.load(Relaxed)), Relaxed);
                if out.send(f).await.is_err() {
                    break;
                }
            }
        });
        let follower = Follower { tx, pending };
        // Only a follower that got the whole snapshot is kept, never one with half a chat.
        let whole = frames(session, &self.items, true).into_iter().all(|f| follower.send(f)) && follower.send(info_frame(session, &self.info));
        if whole {
            self.conns.insert(conn, follower);
        }
    }

    pub fn unfollow(&mut self, conn: u64) {
        self.conns.remove(&conn);
    }

    /// Sends what changed since the last flush to every follower.
    pub fn flush(&mut self, session: &str) {
        self.flush_pending = false;
        if std::mem::take(&mut self.info_changed) {
            let f = info_frame(session, &self.info);
            self.conns.retain(|_, c| c.send(f.clone()));
        }
        let changed: Vec<ChatItem> = std::mem::take(&mut self.changed).into_iter().filter_map(|id| self.items.iter().rev().find(|it| it.id == id).cloned()).collect();
        let mut fs = if changed.is_empty() { vec![] } else { frames(session, &changed, false) };
        // Only the new words: sending the whole reply each time cost a phone megabytes for a long one.
        for (item, at) in std::mem::take(&mut self.grown) {
            let Ok(i) = self.items.binary_search_by_key(&item, |it| it.id) else { continue };
            if let ChatKind::Text { text } | ChatKind::Thinking { text, .. } = &self.items[i].kind
                && !changed.iter().any(|c| c.id == item)
                && text.len() > at
            {
                fs.push(night_proto::control(&Reply { req: None, msg: DaemonMsg::ChatAppend { session: session.into(), item, at: at as u32, text: text[at..].into() } }));
            }
        }
        self.conns.retain(|_, c| fs.iter().all(|f| c.send(f.clone())));
    }

    pub fn dirty(&self) -> bool {
        !self.changed.is_empty() || !self.grown.is_empty() || self.info_changed
    }
}

fn info_frame(session: &str, info: &ChatInfo) -> Vec<u8> {
    night_proto::control(&Reply { req: None, msg: DaemonMsg::ChatInfo { session: session.into(), info: info.clone() } })
}

/// An agent's slash commands, as Claude Code lists them (its skills among them).
fn commands(list: &Value) -> Vec<ChatCommand> {
    list.as_array().map(Vec::as_slice).unwrap_or_default().iter().take(500).map(|c| {
        let mut detail = c["description"].as_str().unwrap_or("").to_string();
        if let Some(end) = c["descriptionEnding"].as_str().filter(|e| !e.is_empty()) {
            detail = detail.strip_suffix(end).unwrap_or(&detail).to_string();
        }
        let first = detail.split(". ").next().unwrap_or("").trim_end_matches('.').to_string();
        ChatCommand { name: cap(c["name"].as_str().unwrap_or(""), 60), detail: cap(&first, 140), hint: cap(c["argumentHint"].as_str().unwrap_or(""), 60) }
    }).filter(|c| !c.name.is_empty()).collect()
}

/// Asks Claude how full its context window is (answered as `nightkite-ctx`).
fn context_line() -> String {
    json!({ "type": "control_request", "request_id": "nightkite-ctx", "request": { "subtype": "get_context_usage" } }).to_string()
}

/// Items as `Chat` messages of at most ~512 KB each. A reset with no items is still one message.
fn frames(session: &str, items: &[ChatItem], reset: bool) -> Vec<Vec<u8>> {
    let mut out = Vec::new();
    let mut batch: Vec<ChatItem> = Vec::new();
    let mut size = 0;
    let send = |batch: Vec<ChatItem>, first: bool| night_proto::control(&Reply { req: None, msg: DaemonMsg::Chat { session: session.into(), items: batch, reset: reset && first } });
    for it in items {
        let n = serde_json::to_vec(it).map(|v| v.len()).unwrap_or(0);
        if size + n > 512 * 1024 && !batch.is_empty() {
            out.push(send(std::mem::take(&mut batch), out.is_empty()));
            size = 0;
        }
        size += n;
        batch.push(it.clone());
    }
    if !batch.is_empty() || out.is_empty() {
        out.push(send(batch, out.is_empty()));
    }
    out
}

/// What a tool call is about: its command, file or pattern.
fn arg(tool: &str, input: &Value) -> String {
    let get = |k: &str| input.get(k).and_then(Value::as_str).unwrap_or("");
    let a = match tool {
        "Bash" => get("command"),
        "Read" | "Edit" | "MultiEdit" | "Write" => get("file_path"),
        "NotebookEdit" => get("notebook_path"),
        "Grep" | "Glob" => get("pattern"),
        "WebFetch" => get("url"),
        "WebSearch" => get("query"),
        "Task" | "Agent" => get("description"),
        _ => "",
    };
    cap(a.lines().next().unwrap_or(""), MAX_LINE)
}

/// An edit's lines out and in, each prefixed "-" or "+", with up to three unchanged lines (" ") either side; and how
/// many lines it adds and removes in all.
fn diff(tool: &str, input: &Value) -> (Vec<String>, u32, u32) {
    let get = |k: &str| input.get(k).and_then(Value::as_str).unwrap_or("");
    let (old, new) = match tool {
        "Edit" => (get("old_string"), get("new_string")),
        "Write" => ("", get("content")),
        _ => return (vec![], 0, 0),
    };
    let (old, new): (Vec<&str>, Vec<&str>) = (old.lines().collect(), new.lines().collect());
    let head = old.iter().zip(&new).take_while(|(a, b)| a == b).count();
    let tail = old[head..].iter().rev().zip(new[head..].iter().rev()).take_while(|(a, b)| a == b).count();
    let ctx = |l: &&str| format!(" {l}");
    let (out, inn) = (&old[head..old.len() - tail], &new[head..new.len() - tail]);
    let lines = old[head.saturating_sub(CONTEXT)..head]
        .iter()
        .map(ctx)
        .chain(out.iter().map(|l| format!("-{l}")))
        .chain(inn.iter().map(|l| format!("+{l}")))
        .chain(new[new.len() - tail..][..tail.min(CONTEXT)].iter().map(ctx))
        .take(MAX_DIFF_LINES)
        .map(|l| cap(&l, MAX_LINE))
        .collect();
    (lines, inn.len() as u32, out.len() as u32)
}

/// A tool's result in a line: its first line, or how many lines it has.
fn outcome(content: &Value) -> String {
    let text = match content {
        Value::String(s) => s.clone(),
        Value::Array(parts) => parts.iter().filter_map(|p| p["text"].as_str()).collect::<Vec<_>>().join("\n"),
        _ => String::new(),
    };
    let lines: Vec<&str> = text.lines().filter(|l| !l.trim().is_empty()).collect();
    match lines.len() {
        0 => String::new(),
        1 => cap(lines[0].trim(), 120),
        n => format!("{n} lines"),
    }
}

/// The last lines of a tool's output that say something, each capped.
fn tail(content: &Value) -> Vec<String> {
    let text = match content {
        Value::String(s) => s.clone(),
        Value::Array(parts) => parts.iter().filter_map(|p| p["text"].as_str()).collect::<Vec<_>>().join("\n"),
        _ => String::new(),
    };
    let lines: Vec<&str> = text.lines().filter(|l| !l.trim().is_empty()).collect();
    lines[lines.len().saturating_sub(MAX_OUTPUT_LINES)..].iter().map(|l| cap(l.trim_end(), MAX_LINE)).collect()
}

impl Chat {
    /// When a line happened. Live, now. Read back from a saved conversation, the line's own timestamp, or 0 (not
    /// known) when it has none that reads: never the clock, which would mix the file's times with today's.
    fn when(&self, v: &Value) -> u64 {
        if self.replaying { v["timestamp"].as_str().and_then(iso_ms).unwrap_or(0) } else { now_ms() }
    }
}

/// `2026-12-17T08:47:47.123Z` (or `+00:00`) as Unix milliseconds. UTC only, as Claude writes it.
fn iso_ms(t: &str) -> Option<u64> {
    let t = t.strip_suffix('Z').or_else(|| t.strip_suffix("+00:00"))?;
    let (date, time) = t.split_once('T')?;
    let mut d = date.splitn(3, '-').map(|x| x.parse::<i64>().ok());
    let (y, m, day) = (d.next()??, d.next()??, d.next()??);
    let (hms, frac) = time.split_once('.').unwrap_or((time, "0"));
    let mut h = hms.splitn(3, ':').map(|x| x.parse::<i64>().ok());
    let (hh, mm, ss) = (h.next()??, h.next()??, h.next()??);
    if !(1970..=9999).contains(&y) || !(1..=12).contains(&m) || !(1..=31).contains(&day) || !(0..24).contains(&hh) || !(0..60).contains(&mm) || !(0..61).contains(&ss) {
        return None;
    }
    let digits: String = frac.chars().take(3).collect();
    if !digits.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let ms: i64 = format!("{digits:0<3}").parse().ok()?;
    // Days from the civil date (Howard Hinnant's algorithm).
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * ((m + 9) % 12) + 2) / 5 + day - 1;
    let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468;
    u64::try_from(((days * 24 + hh) * 60 + mm) * 60_000 + ss * 1000 + ms).ok()
}

/// Seconds as "8s" or "1m 12s".
fn took_words(secs: u64) -> String {
    if secs >= 60 { format!("{}m {:02}s", secs / 60, secs % 60) } else { format!("{secs}s") }
}

fn now_ms() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

/// At most `max` bytes, without control characters (other than newline and tab), which JSON would escape to six
/// bytes each: so a capped string stays small on the wire too.
fn cap(s: &str, max: usize) -> String {
    let s: String = s.chars().filter(|c| !c.is_control() || *c == '\n' || *c == '\t').collect();
    if s.len() <= max {
        return s;
    }
    let mut end = max;
    while !s.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}…", &s[..end])
}

/// Where Claude saves a conversation: `<config>/projects/<cwd, non-alphanumerics as '-'>/<session>.jsonl`.
pub fn transcript(cwd: &str, session: &str) -> std::path::PathBuf {
    let config = std::env::var_os("CLAUDE_CONFIG_DIR").map(std::path::PathBuf::from).unwrap_or_else(|| Path::new(&std::env::var_os("HOME").unwrap_or_default()).join(".claude"));
    let dir: String = cwd.chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
    config.join("projects").join(dir).join(format!("{session}.jsonl"))
}

/// Whether Claude has saved this conversation (so `--resume` can find it): a never-used session has none.
pub fn has_transcript(cwd: &str, session: &str) -> bool {
    transcript(cwd, session).exists()
}

/// How much of a long conversation comes back from its transcript.
const HISTORY_BYTES: u64 = 16 << 20;
const HISTORY_ITEMS: usize = 400;

/// The files a line of Claude's output has it edit (its tool calls).
pub fn edits(v: &Value) -> Vec<String> {
    if v.get("type").and_then(Value::as_str) != Some("assistant") {
        return vec![];
    }
    let blocks = v["message"]["content"].as_array().map(Vec::as_slice).unwrap_or_default();
    blocks.iter().filter(|b| b.get("type").and_then(Value::as_str) == Some("tool_use")).filter_map(|b| hooks::edited(b["name"].as_str().unwrap_or(""), &b["input"])).collect()
}

impl Chat {
    /// A conversation as Claude saved it, for a chat this daemon hasn't seen run (it restarted, or the session
    /// ran in the terminal). Only its last part, if it's long.
    pub fn from_transcript(path: &Path) -> Chat {
        use std::io::{BufRead, Seek, SeekFrom};
        let Ok(mut f) = std::fs::File::open(path) else { return Chat::default() };
        let mut c = Chat { replaying: true, ..Chat::default() };
        let len = f.metadata().map(|m| m.len()).unwrap_or(0);
        // Long: start 16 MB from the end, after the line that cuts through (unless it starts exactly there).
        let mut skip_first = false;
        if len > HISTORY_BYTES && f.seek(SeekFrom::Start(len - HISTORY_BYTES - 1)).is_ok() {
            let mut before = [0u8];
            skip_first = std::io::Read::read_exact(&mut f, &mut before).is_ok() && before[0] != b'\n';
        }
        let mut lines = std::io::BufReader::new(f).split(b'\n').skip(usize::from(skip_first));
        while let Some(Ok(line)) = lines.next() {
            let Ok(v) = serde_json::from_slice::<Value>(&line) else { continue };
            if v["isSidechain"] == true || v["isMeta"] == true {
                continue;
            }
            match v["type"].as_str() {
                Some("user") => {
                    // What you typed; not commands' output or the reminders Claude adds, which come tagged.
                    let typed: Vec<&str> = match &v["message"]["content"] {
                        Value::String(t) => vec![t.as_str()],
                        Value::Array(parts) => parts.iter().filter(|p| p["type"] == "text").filter_map(|p| p["text"].as_str()).collect(),
                        _ => vec![],
                    };
                    for t in typed.into_iter().filter(|t| !t.trim().is_empty() && !t.trim_start().starts_with('<')) {
                        c.user_at(t, v["timestamp"].as_str().and_then(iso_ms).unwrap_or(0), vec![]);
                    }
                    c.apply(&v);
                }
                Some("assistant") => {
                    c.apply(&v);
                }
                _ => {}
            }
        }
        c.drop_asks();
        c.replaying = false; // what comes next is live
        c.trim();
        c.items.shrink_to_fit();
        c.changed.clear();
        c.grown.clear();
        c
    }
}

/// The command line for a chat session, through `$NIGHTKITE_CLAUDE` when set (else `claude` on the user's PATH).
pub fn command(session: &str, resume: bool, mode: &str) -> String {
    let id = if resume { format!("--resume {session}") } else { format!("--session-id {session}{}", mode_flag(mode)) };
    format!(
        "exec \"${{NIGHTKITE_CLAUDE:-claude}}\" -p --input-format stream-json --output-format stream-json --verbose \
         --include-partial-messages --permission-prompts host --permission-prompt-tool stdio {id}"
    )
}

/// ` --permission-mode <mode>` for one of the modes Nightkite offers; nothing for Claude's own default (or anything else).
pub fn mode_flag(mode: &str) -> String {
    if CLAUDE_MODES.iter().any(|m| m.0 == mode) { format!(" --permission-mode {mode}") } else { String::new() }
}

/// Starts Claude just to ask what it offers (models, commands): no message is sent, so it saves no conversation. No
/// MCP servers either: they'd only slow the answer.
pub fn probe_command() -> String {
    "exec \"${NIGHTKITE_CLAUDE:-claude}\" -p --input-format stream-json --output-format stream-json --verbose --permission-prompt-tool stdio --strict-mcp-config".into()
}

/// The first line every chat process gets.
pub fn initialize() -> String {
    json!({ "type": "control_request", "request_id": "nightkite-init", "request": { "subtype": "initialize", "hooks": null } }).to_string()
}

pub fn user_line(text: &str, images: &[ChatImage]) -> String {
    let content = if images.is_empty() {
        json!(text)
    } else {
        let mut parts: Vec<Value> = images.iter().map(|i| json!({ "type": "image", "source": { "type": "base64", "media_type": i.media_type, "data": i.data } })).collect();
        parts.push(json!({ "type": "text", "text": text }));
        Value::Array(parts)
    };
    json!({ "type": "user", "message": { "role": "user", "content": content }, "parent_tool_use_id": null, "session_id": "" }).to_string()
}

/// The SDK's interrupt: tried against Claude Code 2.1, the turn ends at once with an `error_during_execution` result.
pub fn interrupt_line(id: &str) -> String {
    json!({ "type": "control_request", "request_id": id, "request": { "subtype": "interrupt" } }).to_string()
}

/// Whether the user has trusted this folder (or one above it) in Claude Code. Print mode skips Claude's trust
/// question, so chat runs only where it has been answered; elsewhere a session opens in the terminal, which asks.
pub fn trusted(folder: &Path) -> bool {
    let config = match std::env::var_os("CLAUDE_CONFIG_DIR") {
        Some(dir) => Path::new(&dir).join(".claude.json"),
        None => Path::new(&std::env::var_os("HOME").unwrap_or_default()).join(".claude.json"),
    };
    let Ok(v) = std::fs::read(&config).map_err(drop).and_then(|b| serde_json::from_slice::<Value>(&b).map_err(drop)) else { return false };
    folder.ancestors().any(|p| v["projects"][p.to_string_lossy().as_ref()]["hasTrustDialogAccepted"] == true)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The items, with when each tool ran left out (it's the clock's).
    fn kinds(c: &Chat) -> Vec<ChatKind> {
        c.items
            .iter()
            .map(|i| match i.kind.clone() {
                ChatKind::Tool { tool, arg, result, failed, diff, added, removed, note, output, .. } => ChatKind::Tool { tool, arg, result, failed, diff, added, removed, note, output, at: 0, took: 0 },
                k => k,
            })
            .collect()
    }

    #[tokio::test]
    async fn streamed_words_are_sent_once_and_a_late_reader_misses_none() {
        tokio::task::LocalSet::new().run_until(async {
            fn read(text: &mut String, rx: &mut mpsc::Receiver<Vec<u8>>) -> usize {
                let mut bytes = 0;
                while let Ok(f) = rx.try_recv() {
                    bytes += f.len();
                    let (frame, _) = night_proto::decode_frame(&f).unwrap().unwrap();
                    match serde_json::from_slice::<Reply>(&frame.payload).unwrap().msg {
                        DaemonMsg::Chat { items, .. } => {
                            for i in items {
                                if let ChatKind::Text { text: t } = i.kind { *text = t }
                            }
                        }
                        DaemonMsg::ChatAppend { at, text: more, .. } => {
                            assert_eq!(at as usize, text.len(), "it follows what this reader has");
                            text.push_str(&more);
                        }
                        _ => {}
                    }
                }
                bytes
            }
            let settle = || async { for _ in 0..20 { tokio::task::yield_now().await } };
            let mut c = Chat::default();
            let (tx, mut early) = mpsc::channel(999);
            c.follow("s", 1, tx);
            let id = c.push(ChatKind::Text { text: String::new() });
            let (mut first, mut second, mut whole, mut bytes) = (String::new(), String::new(), String::new(), 0);
            let (tx, mut late) = mpsc::channel(999);
            for i in 0..400 {
                let word = format!("wörd{i} ");
                c.grow(id, &word);
                whole.push_str(&word);
                if i % 3 == 0 { c.flush("s") }
                if i == 100 { c.follow("s", 2, tx.clone()) } // between two flushes
                settle().await;
                bytes += read(&mut first, &mut early);
                read(&mut second, &mut late);
            }
            c.flush("s");
            settle().await;
            bytes += read(&mut first, &mut early);
            read(&mut second, &mut late);
            assert_eq!(first, whole);
            assert_eq!(second, whole);
            assert!(bytes < whole.len() * 8, "{bytes} bytes sent for {} of words", whole.len());
        }).await;
    }

    #[test]
    fn a_live_chat_keeps_the_last_items() {
        let mut c = Chat::default();
        for i in 0..HISTORY_ITEMS + 100 {
            c.note(format!("{i}"));
        }
        c.user("next");
        assert_eq!(c.items.len(), HISTORY_ITEMS + 1);
        assert!(matches!(&c.items.last().unwrap().kind, ChatKind::User { text, .. } if text == "next"));
        assert_eq!(c.items[0].id, 101, "the oldest went");
    }

    #[test]
    fn a_command_keeps_what_it_was_for_its_output_and_how_long_it_took() {
        let mut c = Chat { replaying: true, ..Chat::default() };
        let ev = |s: &str| serde_json::from_str::<Value>(s).unwrap();
        c.apply(&ev(r#"{"type":"assistant","timestamp":"2026-12-17T08:00:00.000Z","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"cargo test","description":"Run the tests"}}]}}"#));
        let out: Vec<String> = (1..=20).map(|i| format!("line {i}")).collect();
        let line = json!({"type":"user","timestamp":"2026-12-17T08:01:12.500Z","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":out.join("\n\n")}]}});
        c.apply(&line);
        let ChatKind::Tool { note, output, at, took, result, .. } = &c.items[0].kind else { panic!() };
        assert_eq!(note, "Run the tests");
        assert_eq!(output.len(), MAX_OUTPUT_LINES);
        assert_eq!(output.last().map(String::as_str), Some("line 20"), "the end of it, blank lines left out");
        assert_eq!(*at, 1_797_494_400_000);
        assert_eq!(*took, 72_500);
        // Live, the clock: a line's timestamp isn't trusted over it.
        let mut live = Chat::default();
        live.apply(&ev(r#"{"type":"assistant","timestamp":"2001-01-01T00:00:00Z","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]}}"#));
        let ChatKind::Tool { at, .. } = &live.items[0].kind else { panic!() };
        assert!(*at > 1_797_000_000_000);
        assert_eq!(result.as_deref(), Some("line 20"), "a command's result is its last line");
    }

    #[test]
    fn the_plan_is_one_item_updated_in_place() {
        let mut c = Chat::default();
        let ev = |s: &str| serde_json::from_str::<Value>(s).unwrap();
        let todo = |a: &str, b: &str| format!(r#"{{"type":"assistant","message":{{"content":[{{"type":"tool_use","id":"x","name":"TodoWrite","input":{{"todos":[{{"content":"Find it","status":"{a}","activeForm":"Finding it"}},{{"content":"Fix it","status":"{b}","activeForm":"Fixing it"}}]}}}}]}}}}"#);
        c.apply(&ev(&todo("in_progress", "pending")));
        c.apply(&ev(r#"{"type":"assistant","message":{"content":[{"type":"text","text":"Found."}]}}"#));
        c.apply(&ev(&todo("completed", "in_progress")));
        assert_eq!(
            kinds(&c),
            vec![
                ChatKind::Plan { todos: vec![Todo { text: "Find it".into(), state: TodoState::Completed }, Todo { text: "Fix it".into(), state: TodoState::InProgress }] },
                ChatKind::Text { text: "Found.".into() },
            ]
        );
    }

    #[test]
    fn your_messages_say_when_they_were_sent() {
        let mut c = Chat::default();
        c.user("now");
        assert!(c.items[0].sent > 1_797_000_000_000, "live: the clock");
        let path = std::env::temp_dir().join(format!("nightkite-sent-{}.jsonl", std::process::id()));
        std::fs::write(&path, r#"{"type":"user","timestamp":"2026-12-17T08:00:00.000Z","message":{"content":"then"}}"#).unwrap();
        let c = Chat::from_transcript(&path);
        let _ = std::fs::remove_file(&path);
        assert_eq!(c.items[0].sent, 1_797_494_400_000, "read back: its line's time");
        let wire = serde_json::to_value(&c.items[0]).unwrap();
        assert_eq!(wire["sent"], 1_797_494_400_000u64, "beside its kind, not clashing with a tool's at");
    }

    #[test]
    fn iso_times() {
        assert_eq!(iso_ms("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(iso_ms("2000-03-01T00:00:00.5Z"), Some(951_868_800_500));
        assert_eq!(iso_ms("2026-12-17T08:00:00.000Z"), Some(1_797_494_400_000));
        assert_eq!(iso_ms("2026-12-17T08:00:00+00:00"), Some(1_797_494_400_000));
        assert_eq!(iso_ms("2026-12-17 08:00"), None);
        assert_eq!(iso_ms("2026-12-17T08:00:00.éZ"), None, "no panic on a strange fraction");
        assert_eq!(iso_ms("99999999999-01-01T00:00:00Z"), None, "nor on a huge year");
        assert_eq!(iso_ms("2026-13-01T00:00:00Z"), None);
    }

    #[test]
    fn a_turn_becomes_items() {
        let mut c = Chat::default();
        c.user("write a file");
        let ev = |s: &str| serde_json::from_str::<Value>(s).unwrap();
        c.apply(&ev(r#"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"text","text":""}}}"#));
        c.apply(&ev(r#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Wri"}}}"#));
        assert_eq!(kinds(&c)[1], ChatKind::Text { text: "Wri".into() });
        c.apply(&ev(r#"{"type":"assistant","message":{"content":[{"type":"text","text":"Writing it."}]}}"#));
        let st = c.apply(&ev(r#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Write","input":{"file_path":"/a/b.txt","content":"hi\nthere"}}]}}"#));
        assert_eq!(st, Some((SessionState::Working, "Editing b.txt".into())));
        let st = c.apply(&ev(r#"{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Write","input":{"file_path":"/a/b.txt","content":"hi\nthere"}}}"#));
        assert_eq!(st, Some((SessionState::NeedsYou, "Wants to write /a/b.txt".into())));
        let line: Value = serde_json::from_str(&c.answer("r1", true).unwrap()).unwrap();
        assert_eq!(line["response"]["response"]["updatedInput"]["content"], "hi\nthere");
        assert_eq!(c.answer("r1", true), None, "answered once");
        c.apply(&ev(r#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"File created","is_error":false}]}}"#));
        let st = c.apply(&ev(r#"{"type":"result","subtype":"success","is_error":false,"duration_ms":72500}"#));
        assert_eq!(st, Some((SessionState::Idle, String::new())));
        assert_eq!(
            kinds(&c),
            vec![
                ChatKind::User { text: "write a file".into(), images: vec![] },
                ChatKind::Text { text: "Writing it.".into() },
                ChatKind::Tool { tool: "Write".into(), arg: "/a/b.txt".into(), result: Some("File created".into()), failed: false, diff: vec!["+hi".into(), "+there".into()], added: 2, removed: 0, note: String::new(), output: vec![], at: 0, took: 0 },
                ChatKind::Ask { request: "r1".into(), tool: "Write".into(), title: "Allow Claude to edit this file?".into(), arg: "/a/b.txt".into(), allowed: Some(true) },
                ChatKind::Meta { text: "Worked for 1m 12s".into() },
            ]
        );
    }

    #[test]
    fn a_transcript_becomes_the_same_items() {
        let path = std::env::temp_dir().join(format!("nightkite-transcript-{}.jsonl", std::process::id()));
        let lines = [
            r#"{"type":"session-owner"}"#,
            r#"{"type":"user","message":{"role":"user","content":"Fix the bug"}}"#,
            r#"{"type":"user","isMeta":true,"message":{"content":"<system-reminder>x</system-reminder>"}}"#,
            r#"{"type":"user","message":{"content":"<command-name>/clear</command-name>"}}"#,
            r#"{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"hm"}]}}"#,
            r#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"make"}}]}}"#,
            r#"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"sub-agent"}]}}"#,
            r#"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"built"}]}}"#,
            r#"{"type":"assistant","message":{"content":[{"type":"text","text":"Done."}]}}"#,
            "not json",
        ];
        std::fs::write(&path, lines.join("\n")).unwrap();
        let c = Chat::from_transcript(&path);
        let _ = std::fs::remove_file(&path);
        assert_eq!(
            kinds(&c),
            vec![
                ChatKind::User { text: "Fix the bug".into(), images: vec![] },
                ChatKind::Thinking { text: "hm".into(), took: 0 },
                ChatKind::Tool { tool: "Bash".into(), arg: "make".into(), result: Some("built".into()), failed: false, diff: vec![], added: 0, removed: 0, note: String::new(), output: vec!["built".into()], at: 0, took: 0 },
                ChatKind::Text { text: "Done.".into() },
            ]
        );
        assert!(Chat::from_transcript(Path::new("/nonexistent")).items.is_empty());
    }

    #[test]
    fn big_snapshots_split_and_text_is_capped() {
        let mut c = Chat::default();
        for _ in 0..8 {
            c.user(&"x".repeat(300_000));
        }
        assert!(c.items.iter().all(|i| matches!(&i.kind, ChatKind::User { text, .. } if text.len() <= MAX_TEXT + 3)));
        let fs = frames("s", &c.items, true);
        assert!(fs.len() > 1 && fs.iter().all(|f| f.len() < night_proto::MAX_FRAME));
        assert_eq!(frames("s", &[], true).len(), 1, "an empty chat still resets");
        assert_eq!(cap("héllo", 2), "h…");
        assert_eq!(cap("a\u{0}b\nc", 10), "ab\nc");
        let edit = serde_json::json!({"old_string": "fn a() {\n    x\n}", "new_string": "fn a() {\n    y\n    z\n}"});
        assert_eq!(diff("Edit", &edit), (vec![" fn a() {".to_string(), "-    x".into(), "+    y".into(), "+    z".into(), " }".into()], 2, 1));
        let long = serde_json::json!({"old_string": "a\nb\nc\nd\ne\nx", "new_string": "a\nb\nc\nd\ne\ny"});
        assert_eq!(diff("Edit", &long).0, vec![" c", " d", " e", "-x", "+y"]);
        let write = serde_json::json!({"content": "l\n".repeat(200)});
        assert_eq!((diff("Write", &write).0.len(), diff("Write", &write).1), (MAX_DIFF_LINES, 200));
        let sub = serde_json::json!({"type":"assistant","parent_tool_use_id":"t9","message":{"content":[{"type":"text","text":"inner"}]}});
        assert_eq!(c.apply(&sub), None);
    }

    #[test]
    fn a_fresh_answer_replaces_the_last_runs_but_not_what_you_chose() {
        let one = |id: &str| ChatChoice { id: id.into(), name: id.into(), detail: String::new() };
        let offer = |models: &[&str]| ChatInfo { models: models.iter().map(|m| one(m)).collect(), model: models[0].into(), modes: vec![one("default"), one("plan")], mode: "default".into(), ..ChatInfo::default() };
        let mut c = Chat::default();
        c.adopt(&offer(&["opus", "old"]));
        c.refresh(&offer(&["sonnet", "opus"]));
        assert_eq!((c.info.models.len(), c.info.model.as_str()), (2, "sonnet"), "unchosen, it follows Claude's default");
        c.choose(Some("opus".into()), None, Some("plan".into()), false, false);
        c.refresh(&offer(&["sonnet", "opus"]));
        assert_eq!((c.info.model.as_str(), c.info.mode.as_str()), ("opus", "plan"), "what you chose stays");
        c.refresh(&offer(&["sonnet"]));
        assert_eq!((c.info.model.as_str(), c.wanted.model.as_deref()), ("sonnet", None), "unless it's gone");
        c.choose(Some("sonnet".into()), None, Some("plan".into()), false, false);
        c.opening(); // takes the choices with it, before Claude has said anything
        c.refresh(&offer(&["other"]));
        assert_eq!((c.info.model.as_str(), c.info.mode.as_str()), ("sonnet", "plan"), "started, its own Claude knows better");
    }

    #[test]
    fn claude_says_what_it_offers_thinks_out_loud_and_keeps_its_own_commands_quiet() {
        let ev = |s: &str| serde_json::from_str::<Value>(s).unwrap();
        let mut c = Chat::default();
        c.apply(&ev(r#"{"type":"control_response","response":{"subtype":"success","request_id":"nightkite-init","response":{"current_permission_mode":"default","models":[{"value":"default","resolvedModel":"claude-opus-5-5","displayName":"Default"},{"value":"opus","resolvedModel":"claude-opus-5-5","displayName":"Opus 5.5","description":"Best for everyday","supportedEffortLevels":["low","xhigh","max"],"supportsAutoMode":true},{"value":"haiku","resolvedModel":"claude-haiku-5-5","displayName":"Haiku 5.5","supportedEffortLevels":["low"]},{"value":"claude-opus-4-8","resolvedModel":"claude-opus-4-8","displayName":"Opus 4.8","overflow":true}],"commands":[{"name":"compact","description":"Free up context. Then more. (user)","descriptionEnding":" (user)","argumentHint":"[instructions]"}]}}}"#));
        assert_eq!(c.info.models.iter().map(|m| m.id.as_str()).collect::<Vec<_>>(), ["opus", "haiku"], "the default alias and older models are left out");
        assert_eq!(c.info.efforts.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(), ["Auto", "Low", "Extra", "Max"]);
        assert_eq!(c.info.modes.len(), 4, "auto is offered when a model supports it");
        assert_eq!(c.info.model, "opus", "before Claude says, the model its default stands for");
        assert_eq!((c.info.mode.as_str(), c.info.commands[0].detail.as_str(), c.info.commands[0].hint.as_str()), ("default", "Free up context", "[instructions]"));
        c.apply(&ev(r#"{"type":"system","subtype":"init","model":"claude-haiku-5-5","permissionMode":"plan"}"#));
        assert_eq!((c.info.model.as_str(), c.info.mode.as_str()), ("haiku", "plan"));
        // Thinking streams into its own item, which is done when the words begin.
        c.apply(&ev(r#"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"thinking"}}}"#));
        c.apply(&ev(r#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"Hmm, a race."}}}"#));
        c.apply(&ev(r#"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"text"}}}"#));
        assert!(matches!(&c.items[0].kind, ChatKind::Thinking { text, .. } if text == "Hmm, a race."));
        assert!(c.thinking.is_none());
        // Effort is a command: chosen mid-turn it waits; its reply and end stay out of the conversation.
        assert!(c.choose(None, Some("max".into()), Some("acceptEdits".into()), true, false).iter().all(|l| !l.contains("/effort")));
        let n = c.items.len();
        c.apply(&ev(r#"{"type":"result","subtype":"success","num_turns":1,"duration_ms":7000}"#));
        assert!(matches!(&c.items[n].kind, ChatKind::Meta { text } if text == "Worked for 7s · Haiku 5.5"));
        assert!(c.outbox.iter().any(|l| l.contains("/effort max")), "the waiting effort goes once the turn ends");
        c.apply(&ev(r#"{"type":"assistant","message":{"model":"<synthetic>","content":[{"type":"text","text":"Set effort level to max"}]}}"#));
        c.apply(&ev(r#"{"type":"result","subtype":"success","num_turns":0,"duration_ms":0}"#));
        assert_eq!(c.items.len(), n + 1, "nothing of the /effort exchange shows");
        c.apply(&ev(r#"{"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":1,"duration_ms":1000,"result":"Overloaded"}"#));
        assert!(matches!(&c.items.last().unwrap().kind, ChatKind::Error { text } if text.ends_with("Overloaded")));
        assert!(!c.signing_in());
        let st = c.apply(&ev(r#"{"type":"result","subtype":"success","is_error":true,"num_turns":0,"duration_ms":0,"result":"Failed to authenticate: OAuth session expired and could not be refreshed"}"#));
        assert!(matches!(&c.items.last().unwrap().kind, ChatKind::SignIn { command, .. } if command == "/login"), "signed out: the sign-in card");
        assert!(c.signing_in() && matches!(st, Some((SessionState::NeedsYou, _))));
        c.apply(&ev(r#"{"type":"control_response","response":{"request_id":"nightkite-ctx","response":{"totalTokens":53000,"maxTokens":1000000,"categories":[{"name":"Messages","tokens":9000,"kind":"used"},{"name":"Free space","tokens":900000,"kind":"free"},{"name":"System tools","tokens":24000,"kind":"used"}]}}}"#));
        let ctx = c.info.context.clone().unwrap();
        assert_eq!((ctx.used, ctx.max, ctx.parts[0].name.as_str(), ctx.parts.len()), (53000, 1000000, "System tools", 2));
    }

    #[test]
    fn images_go_before_the_words() {
        let l: Value = serde_json::from_str(&user_line("what's this?", &[ChatImage { media_type: "image/png".into(), data: "AAAA".into(), preview: String::new() }])).unwrap();
        assert_eq!(l["message"]["content"][0]["source"]["media_type"], "image/png");
        assert_eq!(l["message"]["content"][1]["text"], "what's this?");
    }

}

/// One connection following a chat: its frames, queued until the connection takes them.
struct Follower {
    tx: mpsc::UnboundedSender<Vec<u8>>,
    /// Bytes queued and not yet taken.
    pending: std::sync::Arc<std::sync::atomic::AtomicUsize>,
}

impl Follower {
    /// More than this waiting, and the follower has stopped reading (a phone on a dead link): it's dropped, and gets a
    /// fresh snapshot if it attaches again, rather than the daemon holding a queue that only grows.
    const MOST_PENDING: usize = 32 << 20;

    /// Queues a frame; false when the follower is gone or too far behind, so it's dropped.
    fn send(&self, f: Vec<u8>) -> bool {
        if self.pending.load(Relaxed) > Self::MOST_PENDING {
            return false;
        }
        self.pending.fetch_add(f.len(), Relaxed);
        self.tx.send(f).is_ok()
    }
}
