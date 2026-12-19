// SPDX-License-Identifier: Apache-2.0
//! Chat with an agent that speaks the Agent Client Protocol (agentclientprotocol.com): JSON-RPC 2.0 as lines on its
//! stdin and stdout. Nightkite is the client. It declares no file system or terminal of its own, so the agent reads,
//! writes and runs commands itself, under its own sandbox and rules; Nightkite shows what it does and answers its
//! permission requests.
//!
//! A conversation: `initialize`, then `session/new` (or `session/load` / `session/resume` for one it has run
//! before), then a `session/prompt` per message, whose reply ends the turn. Meanwhile the agent streams
//! `session/update` notifications (its words, tool calls, its plan) and may ask `session/request_permission`.

use std::collections::HashMap;

use loom_proto::{ChatChoice, ChatCommand, ChatContext, ChatImage, ChatKind, SessionState, Todo, TodoState};
use serde_json::{json, Value};

use super::{cap, diff, now_ms, tail, Chat, Wanted, MAX_LINE, MAX_TEXT};

/// JSON-RPC's "method not found", for requests Nightkite doesn't serve (it said it has no file system or terminal).
const NOT_FOUND: i64 = -32601;
/// ACP's "authentication required".
const AUTH_REQUIRED: i64 = -32000;

/// The ACP side of a chat.
#[derive(Default)]
pub struct Acp {
    /// The agent's name, for what Nightkite says ("Allow Antigravity to run this command?").
    pub name: String,
    /// The line that starts it, for signing in from a terminal (its terminal sign-in method appends to it).
    pub command: String,
    cwd: String,
    /// The agent's id for a conversation to pick up again; the one in use once ready.
    resume: Option<String>,
    session: Option<String>,
    next: u64,
    /// Requests Nightkite sent and is waiting on, by id.
    pending: HashMap<u64, Pending>,
    /// Messages sent before the conversation was ready, with their images.
    queued: Vec<(String, Vec<ChatImage>)>,
    can_load: bool,
    can_resume: bool,
    /// The terminal sign-in method's arguments, when it offers one.
    login: Option<Vec<String>>,
    /// A loaded conversation's replay is being skipped: Nightkite already shows it.
    skip_replay: bool,
    /// `initialize` was answered.
    initialized: bool,
    /// Nightkite showed this conversation before this start (so a load needn't replay it).
    had_items: bool,
    /// Tool call id → the item showing it.
    tools: HashMap<String, u32>,
    /// The message streaming in now, by its id (chunks without one belong to the same message).
    message: Option<Option<String>>,
    /// The config option that sets how hard it thinks (Antigravity's `thought_level`), when it has one.
    effort_option: Option<String>,
    /// It takes images in a prompt.
    images: bool,
}

#[derive(Clone)]
enum Pending {
    Initialize,
    Session { load: bool },
    Prompt { started: u64 },
    /// A model, mode or effort change.
    Set,
}

impl Acp {
    pub fn new(name: &str, command: &str, cwd: &str, resume: Option<String>) -> Acp {
        Acp { name: name.into(), command: command.into(), cwd: cwd.into(), resume, ..Default::default() }
    }

    fn request(&mut self, method: &str, params: Value, what: Pending) -> String {
        self.next += 1;
        self.pending.insert(self.next, what);
        json!({ "jsonrpc": "2.0", "id": self.next, "method": method, "params": params }).to_string()
    }

    /// The conversation's id, once the agent has given one (to keep, and load again later).
    pub fn session_id(&self) -> Option<&str> {
        self.session.as_deref()
    }
}

impl Chat {
    pub fn acp_opening(&mut self) -> Vec<String> {
        let had_items = !self.items.is_empty();
        let Some(a) = self.acp.as_mut() else { return vec![] };
        a.had_items = had_items;
        let line = a.request(
            "initialize",
            json!({
                "protocolVersion": 1,
                "clientCapabilities": { "fs": { "readTextFile": false, "writeTextFile": false }, "terminal": false },
                "clientInfo": { "name": "loom", "title": "Nightkite", "version": env!("CARGO_PKG_VERSION") },
            }),
            Pending::Initialize,
        );
        vec![line]
    }

    /// A message from you: sent now if the conversation is ready, else once it is.
    pub fn acp_prompt(&mut self, text: &str, images: &[ChatImage]) -> Vec<String> {
        let Some(a) = self.acp.as_mut() else { return vec![] };
        let Some(session) = a.session.clone() else {
            a.queued.push((text.to_string(), images.to_vec()));
            // Not starting one (signing in, or a failed start, stopped it): start again; the message goes after.
            let starting = a.pending.values().any(|p| matches!(p, Pending::Initialize | Pending::Session { .. }));
            let initialized = a.initialized;
            return match (starting, initialized) {
                (true, _) => vec![],
                (false, true) => vec![self.acp_open_session()],
                (false, false) => self.acp_opening(),
            };
        };
        let started = now_ms();
        let mut prompt: Vec<Value> = if a.images { images.iter().map(|i| json!({ "type": "image", "mimeType": i.media_type, "data": i.data })).collect() } else { vec![] };
        prompt.push(json!({ "type": "text", "text": text }));
        vec![a.request("session/prompt", json!({ "sessionId": session, "prompt": prompt }), Pending::Prompt { started })]
    }

    /// The lines that make the agent use these choices (none before it has a conversation: they wait for it).
    pub(super) fn acp_set(&mut self, w: Wanted) -> Vec<String> {
        let Some(a) = self.acp.as_mut() else { return vec![] };
        let Some(session) = a.session.clone() else {
            self.want(w);
            return vec![];
        };
        let mut out = vec![];
        if let Some(m) = w.model {
            out.push(a.request("session/set_model", json!({ "sessionId": session, "modelId": m }), Pending::Set));
        }
        if let Some(m) = w.mode {
            out.push(a.request("session/set_mode", json!({ "sessionId": session, "modeId": m }), Pending::Set));
        }
        if let (Some(e), Some(opt)) = (w.effort, a.effort_option.clone()) {
            out.push(a.request("session/set_config_option", json!({ "sessionId": session, "configId": opt, "value": e }), Pending::Set));
        }
        out
    }

    /// Stops the turn: `session/cancel`, and every open permission request answered "cancelled". Before there's
    /// a conversation, what's waiting to be sent is dropped instead (`acp_ready` then says there's no turn).
    pub fn acp_interrupt(&mut self) -> Vec<String> {
        let Some(session) = self.acp.as_ref().and_then(|a| a.session.clone()) else {
            if let Some(a) = self.acp.as_mut() {
                a.queued.clear();
            }
            self.stopping = false;
            self.note("Stopped by you before it began".into());
            return vec![];
        };
        let mut out = vec![json!({ "jsonrpc": "2.0", "method": "session/cancel", "params": { "sessionId": session } }).to_string()];
        for (_, (item, ask)) in std::mem::take(&mut self.asks) {
            if let Some(ChatKind::Ask { allowed, .. }) = self.item(item) {
                *allowed = Some(false);
            }
            out.push(json!({ "jsonrpc": "2.0", "id": ask["id"], "result": { "outcome": { "outcome": "cancelled" } } }).to_string());
        }
        out
    }

    /// Answers a permission request: the option of the kind asked for (allow or reject, once rather than always).
    pub fn acp_answer(&mut self, request: &str, allow: bool) -> Option<String> {
        let (item, ask) = self.asks.remove(request)?;
        if let Some(ChatKind::Ask { allowed, .. }) = self.item(item) {
            *allowed = Some(allow);
        }
        let options = ask["options"].as_array().cloned().unwrap_or_default();
        let kinds: &[&str] = if allow { &["allow_once", "allow_always"] } else { &["reject_once", "reject_always"] };
        let chosen = kinds.iter().find_map(|k| options.iter().find(|o| o["kind"] == *k)).and_then(|o| o["optionId"].as_str());
        let outcome = match chosen {
            Some(id) => json!({ "outcome": "selected", "optionId": id }),
            None => json!({ "outcome": "cancelled" }),
        };
        Some(json!({ "jsonrpc": "2.0", "id": ask["id"], "result": { "outcome": outcome } }).to_string())
    }

    /// Whether it has a conversation to take messages (before that, nothing is running).
    pub fn acp_ready(&self) -> bool {
        self.acp.as_ref().is_some_and(|a| a.session.is_some())
    }

    fn acp_open_session(&mut self) -> String {
        let a = self.acp.as_mut().expect("an ACP chat");
        let has_items = a.had_items;
        let cwd = a.cwd.clone();
        match a.resume.clone() {
            // Nightkite still shows it: pick it up without a replay where the agent can.
            Some(id) if has_items && a.can_resume => a.request("session/resume", json!({ "sessionId": id, "cwd": cwd, "mcpServers": [] }), Pending::Session { load: false }),
            Some(id) if a.can_load => {
                a.skip_replay = has_items;
                a.request("session/load", json!({ "sessionId": id, "cwd": cwd, "mcpServers": [] }), Pending::Session { load: true })
            }
            _ => a.request("session/new", json!({ "cwd": cwd, "mcpServers": [] }), Pending::Session { load: false }),
        }
    }

    /// One line of the agent's output. Lines to send back go to `outbox`.
    pub(super) fn apply_acp(&mut self, v: &Value) -> Option<(SessionState, String)> {
        let method = v["method"].as_str();
        match (method, v.get("id")) {
            (Some(m), Some(id)) => self.acp_request(m, id.clone(), &v["params"]),
            (Some("session/update"), None) => {
                self.acp_update(&v["params"]["update"]);
                None
            }
            (Some(_), None) => None,
            (None, Some(id)) => self.acp_reply(id.as_u64()?, v),
            (None, None) => None,
        }
    }

    fn acp_reply(&mut self, id: u64, v: &Value) -> Option<(SessionState, String)> {
        let what = self.acp.as_mut()?.pending.remove(&id)?;
        let error = v.get("error").filter(|e| !e.is_null());
        let name = self.acp.as_ref()?.name.clone();
        match (what, error) {
            (Pending::Initialize, Some(e)) => {
                self.acp.as_mut()?.queued.clear();
                self.note(format!("{name} couldn’t start: {}", message(e)));
                Some((SessionState::Idle, String::new()))
            }
            (Pending::Initialize, None) => {
                let r = &v["result"];
                let a = self.acp.as_mut()?;
                a.initialized = true;
                a.can_load = r["agentCapabilities"]["loadSession"] == true;
                a.can_resume = r["agentCapabilities"]["sessionCapabilities"]["resume"].is_object();
                a.images = r["agentCapabilities"]["promptCapabilities"]["image"] == true;
                let images = a.images;
                self.set_info(|i| i.images = images);
                let a = self.acp.as_mut()?;
                a.login = r["authMethods"].as_array().and_then(|ms| {
                    let m = ms.iter().find(|m| m["type"] == "terminal")?;
                    Some(m["args"].as_array().map(|xs| xs.iter().filter_map(|x| x.as_str().map(str::to_string)).collect()).unwrap_or_default())
                });
                let line = self.acp_open_session();
                self.outbox.push(line);
                None
            }
            (Pending::Session { .. } | Pending::Prompt { .. }, Some(e)) if e["code"].as_i64() == Some(AUTH_REQUIRED) => {
                let a = self.acp.as_mut()?;
                // Not sent: the sign-in card says to send it again once you have.
                a.queued.clear();
                a.session = None;
                self.streaming = None;
                // Typed into a shell for you: each argument quoted, and none at all if one has a control character.
                let command = match &a.login {
                    Some(args) if !args.iter().any(|x| x.chars().any(char::is_control)) => {
                        [a.command.clone()].into_iter().chain(args.iter().map(|x| shell_quote(x))).collect::<Vec<_>>().join(" ")
                    }
                    _ => String::new(),
                };
                self.push(ChatKind::SignIn { agent: name.clone(), command });
                Some((SessionState::NeedsYou, format!("Sign in to {name}")))
            }
            (Pending::Session { load }, Some(e)) => {
                // A conversation it can't load any more: start a new one rather than leave you stuck.
                if load || self.acp.as_ref()?.resume.is_some() {
                    let a = self.acp.as_mut()?;
                    a.resume = None;
                    a.skip_replay = false;
                    let line = self.acp_open_session();
                    self.outbox.push(line);
                    self.note(format!("{name} couldn’t pick up the last conversation ({}), so this is a new one.", message(e)));
                    return None;
                }
                self.acp.as_mut()?.queued.clear();
                self.note(format!("{name} couldn’t start a conversation: {}", message(e)));
                Some((SessionState::Idle, String::new()))
            }
            (Pending::Session { load }, None) => {
                let a = self.acp.as_mut()?;
                a.session = v["result"]["sessionId"].as_str().map(str::to_string).or_else(|| a.resume.clone().filter(|_| load || a.can_resume));
                if a.session.is_none() {
                    a.queued.clear();
                    self.note(format!("{name} started a conversation without naming it, so Nightkite can’t talk to it."));
                    return Some((SessionState::Idle, String::new()));
                }
                a.skip_replay = false;
                self.replaying = false;
                self.acp_offers(&v["result"]);
                // What you chose before it started wins over its defaults, here as in the agent.
                let wanted = std::mem::take(&mut self.wanted);
                self.set_info(|i| {
                    if let Some(m) = &wanted.model { i.model = m.clone() }
                    if let Some(m) = &wanted.mode { i.mode = m.clone() }
                    if let Some(e) = &wanted.effort { i.effort = e.clone() }
                });
                let lines = self.acp_set(wanted);
                self.outbox.extend(lines);
                let queued = std::mem::take(&mut self.acp.as_mut()?.queued);
                let working = !queued.is_empty();
                for (text, images) in queued {
                    let lines = self.acp_prompt(&text, &images);
                    self.outbox.extend(lines);
                }
                working.then(|| (SessionState::Working, "Thinking".into()))
            }
            (Pending::Set, Some(e)) => {
                self.note(format!("{name} didn’t take that change: {}", message(e)));
                None
            }
            (Pending::Set, None) => None,
            (Pending::Prompt { started }, result) => {
                self.streaming = None;
                self.end_thinking(now_ms());
                if let Some(a) = self.acp.as_mut() {
                    a.message = None;
                }
                self.drop_asks();
                let took = super::took_words(now_ms().saturating_sub(started) / 1000);
                let stopped = std::mem::take(&mut self.stopping);
                let text = match (result, v["result"]["stopReason"].as_str()) {
                    (Some(e), _) => {
                        self.push(ChatKind::Error { text: format!("Stopped after {took}: {}", message(e)) });
                        return Some((SessionState::Idle, String::new()));
                    }
                    (None, Some("cancelled")) => format!("Stopped by you after {took}"),
                    _ if stopped => format!("Stopped by you after {took}"),
                    (None, Some("refusal")) => format!("{name} declined, after {took}"),
                    (None, Some("max_tokens")) => format!("Stopped after {took}: it ran out of room to answer"),
                    (None, Some("max_turn_requests")) => format!("Stopped after {took}: it reached its limit of steps"),
                    _ => format!("Worked for {took}"),
                };
                self.push(ChatKind::Meta { text });
                Some((SessionState::Idle, String::new()))
            }
        }
    }

    /// What the agent offers, from a session's start (models, modes, config options) or a config update.
    fn acp_offers(&mut self, r: &Value) {
        let choice = |id: &Value, name: &Value, detail: &Value| ChatChoice { id: id.as_str().unwrap_or("").into(), name: cap(name.as_str().unwrap_or(""), 60), detail: cap(detail.as_str().unwrap_or(""), 120) };
        let models: Option<Vec<ChatChoice>> = r["models"]["availableModels"].as_array().map(|ms| ms.iter().map(|m| choice(&m["modelId"], &m["name"], &m["description"])).collect());
        let model = r["models"]["currentModelId"].as_str().map(str::to_string);
        let modes: Option<Vec<ChatChoice>> = r["modes"]["availableModes"].as_array().map(|ms| ms.iter().map(|m| choice(&m["id"], &m["name"], &m["description"])).collect());
        let mode = r["modes"]["currentModeId"].as_str().map(str::to_string);
        let effort = r["configOptions"].as_array().and_then(|os| os.iter().find(|o| o["category"] == "thought_level")).cloned();
        if let (Some(e), Some(a)) = (&effort, self.acp.as_mut()) {
            a.effort_option = e["id"].as_str().map(str::to_string);
        }
        self.set_info(|i| {
            if let Some(m) = models { i.models = m }
            if let Some(m) = model { i.model = m }
            if let Some(m) = modes { i.modes = m }
            if let Some(m) = mode { i.mode = m }
            if let Some(e) = effort {
                i.efforts = e["options"].as_array().map(Vec::as_slice).unwrap_or_default().iter().map(|o| choice(&o["value"], &o["name"], &o["description"])).collect();
                i.effort = e["currentValue"].as_str().unwrap_or("").into();
            }
        });
    }

    /// A request from the agent: permission, which waits for you; anything else is refused (Nightkite said it has no
    /// file system or terminal, so a well-behaved agent asks for neither).
    fn acp_request(&mut self, method: &str, id: Value, params: &Value) -> Option<(SessionState, String)> {
        if method != "session/request_permission" {
            self.outbox.push(json!({ "jsonrpc": "2.0", "id": id, "error": { "code": NOT_FOUND, "message": format!("Nightkite doesn’t provide {method}") } }).to_string());
            return None;
        }
        self.streaming = None;
        let name = self.acp.as_ref()?.name.clone();
        let call = &params["toolCall"];
        // The call it's about, as Nightkite knows it, with whatever this request adds.
        let known = call["toolCallId"].as_str().and_then(|t| self.acp.as_ref()?.tools.get(t).copied());
        if let Some(item) = known {
            self.acp_tool_update(item, call);
        }
        let shown = known.and_then(|i| self.items.binary_search_by_key(&i, |it| it.id).ok()).map(|i| self.items[i].kind.clone());
        let (tool, arg) = match shown {
            Some(ChatKind::Tool { tool, arg, .. }) => (tool, arg),
            _ => (tool_name(call), tool_arg(call)),
        };
        let title = match tool.as_str() {
            "Bash" => format!("Allow {name} to run this command?"),
            "Edit" => format!("Allow {name} to edit this file?"),
            "Read" => format!("Allow {name} to read this file?"),
            "WebFetch" => format!("Allow {name} to fetch this page?"),
            _ => call["title"].as_str().map(|t| format!("Allow {name}: {}?", cap(t, 200))).unwrap_or_else(|| format!("Allow {name} to go on?")),
        };
        // Its id as given: a number, or (as Antigravity sends) a string.
        let key = format!("acp-{}", id.as_str().map_or_else(|| id.to_string(), str::to_string));
        let item = self.push(ChatKind::Ask { request: key.clone(), tool: tool.clone(), title, arg: arg.clone(), allowed: None });
        self.asks.insert(key, (item, json!({ "id": id, "options": params["options"] })));
        let what = match (tool.as_str(), arg.is_empty()) {
            (_, true) => format!("Wants to use {}", tool.to_lowercase()),
            ("Bash", false) => format!("Wants to run {}", cap(&arg, 120)),
            ("Edit", false) => format!("Wants to edit {}", cap(&arg, 120)),
            ("Read", false) => format!("Wants to read {}", cap(&arg, 120)),
            _ => format!("Wants to {}", cap(&arg, 120)),
        };
        Some((SessionState::NeedsYou, what))
    }

    fn acp_update(&mut self, u: &Value) {
        if self.acp.as_ref().is_some_and(|a| a.skip_replay) {
            return;
        }
        match u["sessionUpdate"].as_str() {
            Some("agent_message_chunk") => {
                let Some(text) = u["content"]["text"].as_str() else { return };
                self.end_thinking(if self.replaying { 0 } else { now_ms() });
                let msg = u["messageId"].as_str().map(str::to_string);
                let same = self.acp.as_ref().and_then(|a| a.message.clone()) == Some(msg.clone());
                match self.streaming.filter(|_| same) {
                    Some(id) => {
                        if let Some(ChatKind::Text { text: t }) = self.item(id)
                            && t.len() < MAX_TEXT
                        {
                            t.push_str(&cap(text, MAX_TEXT));
                        }
                    }
                    None => {
                        self.streaming = Some(self.push(ChatKind::Text { text: cap(text, MAX_TEXT) }));
                        if let Some(a) = self.acp.as_mut() {
                            a.message = Some(msg);
                        }
                    }
                }
            }
            // A replayed conversation's own messages (live, Nightkite already shows what you sent).
            Some("user_message_chunk") => {
                let loading = self.acp.as_ref().is_some_and(|a| a.pending.values().any(|p| matches!(p, Pending::Session { load: true })));
                if let Some(text) = u["content"]["text"].as_str().filter(|_| loading) {
                    self.streaming = None;
                    match self.items.last_mut() {
                        Some(last) if matches!(&last.kind, ChatKind::User { .. }) => {
                            if let ChatKind::User { text: t, .. } = &mut last.kind
                                && t.len() < MAX_TEXT
                            {
                                t.push_str(&cap(text, MAX_TEXT - t.len()));
                            }
                            self.changed.insert(last.id);
                        }
                        _ => {
                            self.push(ChatKind::User { text: cap(text, MAX_TEXT), images: vec![] });
                        }
                    }
                }
            }
            Some("tool_call") => {
                self.streaming = None;
                self.end_thinking(if self.replaying { 0 } else { now_ms() });
                let Some(call_id) = u["toolCallId"].as_str() else { return };
                if let Some(item) = self.acp.as_ref().and_then(|a| a.tools.get(call_id).copied()) {
                    self.acp_tool_update(item, u);
                    return;
                }
                let tool = tool_name(u);
                let note = if tool == "Bash" { u["title"].as_str().map(|t| cap(t, MAX_LINE)).unwrap_or_default() } else { String::new() };
                let at = if self.replaying { 0 } else { now_ms() };
                let item = self.push(ChatKind::Tool { tool, arg: tool_arg(u), result: None, failed: false, diff: vec![], added: 0, removed: 0, note, output: vec![], at, took: 0 });
                if let Some(a) = self.acp.as_mut() {
                    a.tools.insert(call_id.to_string(), item);
                }
                self.acp_tool_update(item, u);
            }
            Some("tool_call_update") => {
                let Some(item) = u["toolCallId"].as_str().and_then(|t| self.acp.as_ref()?.tools.get(t).copied()) else { return };
                self.acp_tool_update(item, u);
            }
            Some("agent_thought_chunk") => {
                let Some(text) = u["content"]["text"].as_str() else { return };
                self.streaming = None;
                match self.thinking {
                    Some((id, _)) => {
                        if let Some(ChatKind::Thinking { text: t, .. }) = self.item(id)
                            && t.len() < MAX_TEXT
                        {
                            t.push_str(&cap(text, MAX_TEXT));
                        }
                    }
                    None => {
                        let at = if self.replaying { 0 } else { now_ms() };
                        let id = self.push(ChatKind::Thinking { text: cap(text, MAX_TEXT), took: 0 });
                        self.thinking = Some((id, at));
                    }
                }
            }
            Some("available_commands_update") => {
                let commands = u["availableCommands"].as_array().map(Vec::as_slice).unwrap_or_default().iter().take(500).map(|c| ChatCommand {
                    name: cap(c["name"].as_str().unwrap_or(""), 60),
                    detail: cap(c["description"].as_str().unwrap_or(""), 140),
                    hint: cap(c["input"]["hint"].as_str().unwrap_or(""), 60),
                }).filter(|c| !c.name.is_empty()).collect();
                self.set_info(|i| i.commands = commands);
            }
            Some("usage_update") => {
                let (used, max) = (u["used"].as_u64().unwrap_or(0), u["size"].as_u64().unwrap_or(0));
                if max > 0 {
                    self.set_info(|i| i.context = Some(ChatContext { used, max, parts: vec![] }));
                }
            }
            Some("current_mode_update") => {
                if let Some(m) = u["currentModeId"].as_str().map(str::to_string) {
                    self.set_info(|i| i.mode = m);
                }
            }
            Some("config_option_update") => {
                let r = json!({ "configOptions": u["configOptions"] });
                self.acp_offers(&r);
            }
            Some("plan") => {
                let todos = u["entries"].as_array().map(Vec::as_slice).unwrap_or_default().iter().take(50).map(|e| Todo {
                    text: cap(e["content"].as_str().unwrap_or(""), MAX_LINE),
                    state: match e["status"].as_str() {
                        Some("completed") => TodoState::Completed,
                        Some("in_progress") => TodoState::InProgress,
                        _ => TodoState::Pending,
                    },
                });
                self.show_plan(todos.collect());
            }
            _ => {}
        }
    }

    /// What a `tool_call` or `tool_call_update` says about a call: its content (an edit's diff, a command's output),
    /// and how it went once done. Fields it leaves out are kept.
    fn acp_tool_update(&mut self, item: u32, u: &Value) {
        let replaying = self.replaying;
        let Some(ChatKind::Tool { tool, arg, result, failed, diff: d, added, removed, note, output, at, took }) = self.item(item) else { return };
        if arg.is_empty() {
            *arg = tool_arg(u);
        }
        if tool == "Bash" && note.is_empty() && let Some(t) = u["title"].as_str() {
            *note = cap(t, MAX_LINE);
        }
        // A title that's only the command (as Antigravity gives) says nothing more than the command.
        if note.trim() == arg.trim() {
            note.clear();
        }
        if let Some(content) = u["content"].as_array() {
            let mut text = String::new();
            for c in content {
                match c["type"].as_str() {
                    Some("diff") => {
                        let input = json!({ "old_string": c["oldText"].as_str().unwrap_or(""), "new_string": c["newText"].as_str().unwrap_or("") });
                        (*d, *added, *removed) = diff("Edit", &input);
                        if arg.is_empty() || !arg.starts_with('/') {
                            *arg = c["path"].as_str().map(|p| cap(p, MAX_LINE)).unwrap_or_else(|| arg.clone());
                        }
                        *tool = "Edit".into();
                    }
                    Some("content") => {
                        if let Some(t) = c["content"]["text"].as_str() {
                            text.push_str(t);
                            text.push('\n');
                        }
                    }
                    _ => {}
                }
            }
            if !text.is_empty() {
                *output = tail(&Value::String(text));
            }
        }
        if let Some(out) = u["rawOutput"].as_str().or_else(|| u["rawOutput"]["output"].as_str()).filter(|_| output.is_empty()) {
            *output = tail(&Value::String(out.to_string()));
        }
        match u["status"].as_str() {
            Some(s @ ("completed" | "failed")) => {
                *failed = s == "failed";
                *result = Some(output.last().map(|l| cap(l.trim(), 120)).unwrap_or_else(|| if *failed { "failed".into() } else { "done".into() }));
                if *at > 0 && !replaying {
                    *took = now_ms().saturating_sub(*at).min(u32::MAX as u64) as u32;
                }
            }
            _ => {}
        }
    }
}

/// A tool call's kind as the names the apps already know (so "Ran 2 commands, read a file" reads the same).
fn tool_name(u: &Value) -> String {
    match u["kind"].as_str() {
        Some("execute") => "Bash",
        Some("read") => "Read",
        Some("edit" | "delete" | "move") => "Edit",
        Some("search") => "Grep",
        Some("fetch") => "WebFetch",
        Some("think") => "Think",
        _ => return u["name"].as_str().or_else(|| u["title"].as_str()).map(|t| cap(t, 40)).unwrap_or_else(|| "Tool".into()),
    }
    .into()
}

/// What it's called on: a command, a path, a pattern; else its title.
fn tool_arg(u: &Value) -> String {
    let raw = &u["rawInput"];
    let s = |k: &str| raw.get(k).and_then(|v| v.as_str().map(str::to_string).or_else(|| v.as_array().map(|a| a.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" "))));
    let found = match u["kind"].as_str() {
        Some("execute") => s("command").or_else(|| s("cmd")).or_else(|| s("CommandLine")),
        Some("read" | "edit" | "delete" | "move") => u["locations"][0]["path"].as_str().map(str::to_string).or_else(|| s("path")).or_else(|| s("file_path")).or_else(|| s("AbsolutePath")),
        Some("search") => s("pattern").or_else(|| s("query")),
        Some("fetch") => s("url").or_else(|| s("query")),
        _ => None,
    };
    cap(found.or_else(|| u["title"].as_str().map(str::to_string)).unwrap_or_default().lines().next().unwrap_or(""), MAX_LINE)
}

/// A word as the shell reads it back unchanged: bare when it's plain, else in single quotes.
fn shell_quote(s: &str) -> String {
    if !s.is_empty() && s.chars().all(|c| c.is_ascii_alphanumeric() || "-_./=:@%+,".contains(c)) {
        s.to_string()
    } else {
        format!("'{}'", s.replace('\'', r"'\''"))
    }
}

fn message(e: &Value) -> String {
    cap(e["message"].as_str().unwrap_or("it gave no reason"), MAX_LINE)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ev(s: &str) -> Value {
        serde_json::from_str(s).unwrap()
    }

    /// Shapes as Antigravity 1.5.32 sent them in a real turn: string request ids, a command's title that's just the
    /// command, a read with its location, output with its own headings.
    #[test]
    fn antigravity_s_shapes() {
        let mut c = Chat { acp: Some(Acp::new("Antigravity", "agy acp", "/p", None)), ..Chat::default() };
        c.acp_opening();
        c.apply(&ev(r#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}"#));
        assert!(c.outbox.drain(..).any(|l| l.contains("session/new")));
        c.apply(&ev(r#"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1"}}"#));
        c.send("ls please");
        c.apply(&ev(r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"t1","title":"ls -la","kind":"execute","status":"pending","rawInput":{"CommandLine":"ls -la"}}}}"#));
        let st = c.apply(&ev(r#"{"jsonrpc":"2.0","id":"1","method":"session/request_permission","params":{"sessionId":"s1","toolCall":{"toolCallId":"t1"},"options":[{"optionId":"a","name":"Allow","kind":"allow_once"}]}}"#));
        assert_eq!(st, Some((SessionState::NeedsYou, "Wants to run ls -la".into())));
        let reply = c.answer("acp-1", true).expect("its string id, as a key");
        assert!(reply.contains(r#""id":"1""#), "its id goes back as it came: {reply}");
        c.apply(&ev(r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"tool_call_update","toolCallId":"t1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"Command exited with code 0.\nCommand output:\ntotal 8\nnotes.txt"}}]}}}"#));
        let tool = c.items.iter().find_map(|i| match &i.kind { ChatKind::Tool { tool, arg, note, result, .. } => Some((tool.clone(), arg.clone(), note.clone(), result.clone())), _ => None }).unwrap();
        assert_eq!(tool, ("Bash".into(), "ls -la".into(), String::new(), Some("notes.txt".into())), "a title that's the command isn't repeated");
    }

    #[test]
    fn a_sign_in_command_is_quoted_for_the_shell() {
        assert_eq!(shell_quote("--login"), "--login");
        assert_eq!(shell_quote("a b;rm -rf ~"), "'a b;rm -rf ~'");
        assert_eq!(shell_quote("it's"), r"'it'\''s'");
    }

    #[test]
    fn an_acp_agent_offers_models_modes_and_thinking_levels() {
        let mut c = Chat { acp: Some(Acp::new("Antigravity", "agy acp", "/p", None)), ..Chat::default() };
        c.opening();
        c.outbox.clear();
        c.apply(&ev(r#"{"jsonrpc":"2.0","id":1,"result":{"agentCapabilities":{"promptCapabilities":{"image":true}}}}"#));
        c.apply(&ev(r#"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s1","models":{"availableModels":[{"modelId":"g-high","name":"Gemini (High)"}],"currentModelId":"g-high"},"modes":{"currentModeId":"default","availableModes":[{"id":"default","name":"Default"},{"id":"plan","name":"Plan"}]},"configOptions":[{"id":"thought_level","category":"thought_level","currentValue":"high","options":[{"value":"low","name":"Low"},{"value":"high","name":"High"}]}]}}"#));
        assert_eq!((c.info.model.as_str(), c.info.modes.len(), c.info.effort.as_str(), c.info.efforts.len(), c.info.images), ("g-high", 2, "high", 2, true));
        let lines = c.choose(None, Some("low".into()), Some("plan".into()), true, true);
        assert!(lines.iter().any(|l| l.contains("session/set_mode")) && lines.iter().any(|l| l.contains("\"configId\":\"thought_level\"")));
        c.apply(&ev(r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"usage_update","used":2048,"size":1048576}}}"#));
        assert_eq!(c.info.context.as_ref().map(|x| x.used), Some(2048));
        c.apply(&ev(r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Let me look."}}}}"#));
        assert!(matches!(&c.items.last().unwrap().kind, ChatKind::Thinking { text, .. } if text == "Let me look."));
        c.apply(&ev(r#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done."}}}}"#));
        assert!(c.thinking.is_none(), "its words end the thinking");
        // A choice made before it started outlives its defaults.
        let mut d = Chat { acp: Some(Acp::new("A", "a", "/p", None)), ..Chat::default() };
        d.choose(None, None, Some("plan".into()), false, false);
        d.opening();
        d.apply(&ev(r#"{"jsonrpc":"2.0","id":1,"result":{}}"#));
        d.apply(&ev(r#"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"s","modes":{"currentModeId":"default","availableModes":[{"id":"default","name":"D"},{"id":"plan","name":"P"}]}}}"#));
        assert_eq!(d.info.mode, "plan");
        assert!(d.outbox.iter().any(|l| l.contains("session/set_mode")));
    }

}
