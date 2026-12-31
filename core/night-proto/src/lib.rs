// SPDX-License-Identifier: Apache-2.0
//! Nightkite's wire protocol between `nightd` and its clients (the app, the `nightkite` CLI, later Relay devices).
//!
//! Frame: `u32 len | u8 kind | u32 channel | payload`, little-endian, `len` = payload bytes, at most 1 MiB.
//! Control frames carry JSON ([`ClientMsg`], [`DaemonMsg`]). Input frames carry raw bytes for a terminal.
//! Screen frames carry packed cells ([`Screen`]). The Swift side mirrors this file by hand for now.

use serde::{Deserialize, Serialize};

pub const PROTOCOL_VERSION: u32 = 26; // bump on every wire change: the app replaces a daemon that speaks another version
pub const MAX_FRAME: usize = 1 << 20;
pub const HEADER: usize = 9;

pub const KIND_CONTROL: u8 = 0;
pub const KIND_INPUT: u8 = 1;
pub const KIND_SCREEN: u8 = 2;

/// Largest terminal we accept, so a full screen always fits in one frame.
pub const MAX_COLS: u16 = 1000;
pub const MAX_ROWS: u16 = 1000;
pub const MAX_CELLS: usize = 80_000;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    pub kind: u8,
    pub channel: u32,
    pub payload: Vec<u8>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum FrameError {
    TooLarge(usize),
}

pub fn encode_frame(kind: u8, channel: u32, payload: &[u8]) -> Vec<u8> {
    debug_assert!(payload.len() <= MAX_FRAME);
    let mut out = Vec::with_capacity(HEADER + payload.len());
    out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    out.push(kind);
    out.extend_from_slice(&channel.to_le_bytes());
    out.extend_from_slice(payload);
    out
}

/// Takes one frame off the front of `buf` if it is complete. Rejects an oversized length before allocating.
pub fn decode_frame(buf: &[u8]) -> Result<Option<(Frame, usize)>, FrameError> {
    if buf.len() < HEADER {
        return Ok(None);
    }
    let len = u32::from_le_bytes(buf[0..4].try_into().unwrap()) as usize;
    if len > MAX_FRAME {
        return Err(FrameError::TooLarge(len));
    }
    if buf.len() < HEADER + len {
        return Ok(None);
    }
    let channel = u32::from_le_bytes(buf[5..9].try_into().unwrap());
    let frame = Frame { kind: buf[4], channel, payload: buf[HEADER..HEADER + len].to_vec() };
    Ok(Some((frame, HEADER + len)))
}

pub fn control<T: Serialize>(msg: &T) -> Vec<u8> {
    encode_frame(KIND_CONTROL, 0, &serde_json::to_vec(msg).expect("control messages always serialize"))
}

// ---- control messages ---------------------------------------------------------------------------

/// A request. `req` is echoed in its reply so replies pair with requests even when other messages interleave.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Request {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub req: Option<u32>,
    #[serde(flatten)]
    pub msg: ClientMsg,
}

/// A daemon message: a reply (with the request's `req`) or an event (no `req`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Reply {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub req: Option<u32>,
    #[serde(flatten)]
    pub msg: DaemonMsg,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum ClientMsg {
    Hello { version: u32 },
    /// Start a bare terminal. `program` None = the user's login shell. The opener is attached to it.
    Open {
        program: Option<String>,
        #[serde(default)]
        args: Vec<String>,
        cwd: Option<String>,
        cols: u16,
        rows: u16,
    },
    /// Subscribe to a running terminal; the first screen is a full snapshot.
    Attach { id: u32 },
    Detach { id: u32 },
    Resize { id: u32, cols: u16, rows: u16 },
    /// Move the view through the terminal's history: `lines` up (positive) or down. Typing returns it to the bottom.
    Scroll { id: u32, lines: i32 },
    /// End the terminal's process.
    Close { id: u32 },
    /// A glance at a terminal: replies `Done`, then sends `Peek` with its last lines as text.
    Peek { id: u32 },

    /// Search every session, archived too: replies `Done`, then sends `Found` for this query.
    /// `archived`: only archived sessions (true), only the rest (false), or all (None).
    Search {
        query: String,
        #[serde(default)]
        archived: Option<bool>,
    },

    /// Run this agent from `path` instead of finding it on the PATH; None: the PATH again. Sends `Prefs` to all.
    SetAgentPath { agent: Agent, path: Option<String> },
    /// Looks for the ACP agents again (one may have been installed). Replies, and sends to all, `Agents`.
    FindAgents,
    /// Asks the installed Claude which models it offers. Replies `Models` as last known (empty: never asked), then sends
    /// it to all if its answer differs. From the Mac only.
    FindModels,
    /// Adds an ACP agent by name and the command line that starts it in ACP mode. From the Mac only.
    AddAgent { name: String, command: String },
    /// Removes an ACP agent you added. From the Mac only.
    RemoveAgent { id: String },
    /// The folder moved: open it at `path`, keeping its id and sessions. Sends `FolderChanged` to all.
    MoveFolder { id: u32, path: String },
    /// Archive sessions that aren't running after this many days without activity; 0: never. Sends `Prefs` to all.
    SetArchiveAfter { days: u32 },
    /// The permission mode new Claude sessions start in (`default`, `acceptEdits`, `plan`, `auto`); empty: Claude's own
    /// default. Sends `Prefs` to all.
    SetNewMode { mode: String },

    /// Get every folder and session now (`State`), then a message whenever one changes.
    Subscribe,
    /// Replies `FolderChanged`.
    AddFolder { path: String },
    /// Ends the folder's sessions and forgets them.
    RemoveFolder { id: u32 },
    /// Starts an agent in a folder; replies `SessionChanged` with its terminal, which the requester is attached to.
    NewSession {
        folder: u32,
        agent: Agent,
        #[serde(default)]
        title: Option<String>,
        /// The first thing to tell the agent. Also names the session when there's no title.
        #[serde(default)]
        prompt: Option<String>,
        /// Talk to it in chat rather than its terminal (Claude in a folder Claude already trusts; ACP agents always).
        #[serde(default)]
        chat: bool,
        /// For `Agent::Acp`: which one (an `AcpAgent` id).
        #[serde(default)]
        acp: Option<String>,
        /// For `Agent::Claude`: the model it starts with, one from `Models` (None: Claude's own default).
        #[serde(default)]
        model: Option<String>,
        cols: u16,
        rows: u16,
    },
    /// Starts an ended session again (an agent resumes its conversation). Replies `SessionChanged`.
    ResumeSession { id: String, cols: u16, rows: u16 },
    UpdateSession {
        id: String,
        #[serde(default)]
        title: Option<String>,
        #[serde(default)]
        archived: Option<bool>,
    },
    /// Stops the session's process; the session stays, ended.
    EndSession { id: String },
    DeleteSession { id: String },
    /// Replies `Files` now, then sends `Files` again whenever the folder changes on disk, until `UnwatchFiles`.
    WatchFiles { folder: u32 },
    UnwatchFiles { folder: u32 },
    /// What changed in a file since the last commit, as `git diff` shows it. Replies `Diffed`.
    Diff { folder: u32, path: String },
    /// The repository's commits on every branch and tag, newest first. Replies `Done`, then sends `Logged`. `tips`: the
    /// ones you have, as `Logged` named them; if nothing moved since, it comes back without the commits.
    /// This and the next two are refused from devices.
    Log {
        folder: u32,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tips: Option<String>,
    },
    /// One commit's message and files. Replies `Done`, then sends `Committed`.
    Commit { folder: u32, hash: String },
    /// What a commit changed in a file (`old`: its path before, if renamed). Replies `Done`, then sends `Diffed`.
    CommitDiff {
        folder: u32,
        hash: String,
        path: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        old: Option<String>,
    },
    /// The folder's repository's pull requests on GitHub, through the `gh` you're signed in to. Replies `Done`, then sends
    /// `PullList`. This and the next two go to the network, and are refused from devices.
    Pulls { folder: u32 },
    /// One pull request. Replies `Done`, then sends `PullRead`, and `PullFiles` once those are read too.
    Pull { folder: u32, number: u32 },
    /// What a pull request, at commit `hash`, changes in a file. Replies `Done`, then sends `Diffed` with that `commit`.
    PullDiff { folder: u32, number: u32, hash: String, path: String },
    /// An agent's hook event (Claude Code's JSON, as its hook received it), from `nightd hook`. Replies `Done`.
    Hook { session: String, event: serde_json::Value },
    /// Follow a chat session's conversation: `Chat` with every item now (`reset`), then as items change.
    ChatAttach { session: String },
    ChatDetach { session: String },
    /// Tell the agent something. It must be idle (between turns). `images` go with it, for agents that take them.
    ChatSend {
        session: String,
        text: String,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        images: Vec<ChatImage>,
    },
    /// Change how the agent works from its next message: a model, effort or permission mode it offered in
    /// `ChatInfo` (None: unchanged). Works on an ended session too: it applies when the session starts again.
    ChatSet {
        session: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        model: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effort: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        mode: Option<String>,
    },
    /// Answer a permission it asked for (`ChatKind::Ask`).
    ChatAnswer { session: String, request: String, allow: bool },
    /// Stop its turn.
    ChatInterrupt { session: String },
    /// How much of its rate limits an agent has used, as it reported them (from `nightd statusline`). Replies `Done`.
    Limits { limits: Vec<Limit> },
    /// Switch the session between chat and terminal. A running session restarts in the other, picking up its
    /// conversation; it must be idle. Replies `SessionChanged`.
    SetView { session: String, chat: bool },

    /// Relay's two switches (`answer`: "Let devices control agents") and its relay server (None: unchanged). Turning `connect` off closes the listener and
    /// every device. `server`: `token@host:port` of a nightkite-relay to wait on, or "" for none. Sends `Relay` to the
    /// app's subscribers. This and the other `Relay…` messages are refused from devices.
    RelaySet {
        #[serde(default)]
        connect: Option<bool>,
        #[serde(default)]
        answer: Option<bool>,
        #[serde(default)]
        server: Option<String>,
    },
    /// A one-time pairing code for a new device: replies `RelayOffer`. A newer code replaces an unused one.
    /// `name`: this Mac's name as people know it ("MacBook Pro"), put in the code so the device can show it.
    RelayPair {
        #[serde(default)]
        name: Option<String>,
    },
    /// Accept or refuse the device that's pairing (`RelayPairing`), named by the digits you compared.
    RelayConfirm { digits: String, accept: bool },
    /// Forget a paired device: it's disconnected and can't connect again. `key` as in `RelayDevice`.
    RelayForget { key: String },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum DaemonMsg {
    Hello { version: u32, pid: u32 },
    Opened { id: u32 },
    Attached { id: u32 },
    Exited { id: u32 },
    Error { message: String },
    State { folders: Vec<Folder>, sessions: Vec<Session> },
    FolderChanged { folder: Folder },
    FolderRemoved { id: u32 },
    SessionChanged { session: Session },
    SessionRemoved { id: String },
    /// A folder's files (what `.gitignore` doesn't hide) and its git branch, when it's a repository.
    Files {
        folder: u32,
        branch: Option<String>,
        files: Vec<FileEntry>,
        /// The folder has more than the list holds.
        truncated: bool,
    },
    /// A file's changes: unified-diff lines from the first hunk header on (`@@ …`, then ` `, `+`, `-` lines), or
    /// one line saying why there's nothing to show (binary). `truncated`: there was more.
    /// `commit`: the commit that made them (`CommitDiff`); None: they're not committed yet (`Diff`).
    Diffed {
        folder: u32,
        path: String,
        lines: Vec<String>,
        truncated: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        commit: Option<String>,
    },
    /// A repository's commits, children before their parents. `tips`: names where every branch and tag is, for the next
    /// `Log`. `commits` None: as you have them. `more`: there are older ones the list doesn't hold.
    /// `github`: the repository's page there, if it has one. `problem`: why there's nothing to show.
    Logged {
        folder: u32,
        tips: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        commits: Option<Vec<Commit>>,
        more: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        github: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        problem: Option<String>,
    },
    /// A commit's message after its first line, and the files it changed (a merge's: what it brought in).
    /// `truncated`: it changed more. `problem`: why it can't be read.
    Committed {
        folder: u32,
        hash: String,
        body: String,
        files: Vec<ChangedFile>,
        truncated: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        problem: Option<String>,
    },
    /// A repository's pull requests: those open (the latest, yours, and those waiting on your review) and those merged in
    /// the last week, latest first. `me`: who you are there. `open`: how many are open in all.
    /// `github`: the repository's page there. `need`: what's missing to ask GitHub; `problem`: why there's nothing to show, in words.
    PullList {
        folder: u32,
        me: String,
        github: String,
        open: u32,
        pulls: Vec<Pull>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        need: Option<GhNeed>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        problem: Option<String>,
    },
    /// A pull request, or as in `PullList` why it can't be read.
    PullRead {
        folder: u32,
        number: u32,
        me: String,
        github: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        pull: Option<Box<PullDetail>>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        need: Option<GhNeed>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        problem: Option<String>,
    },
    /// What a pull request changes, at the commit `hash` of the `PullRead` before it; or why that can't be read.
    PullFiles {
        folder: u32,
        number: u32,
        hash: String,
        files: Vec<ChangedFile>,
        /// It changes more files than `files`.
        truncated: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        problem: Option<String>,
    },
    /// A chat's items: all of them when `reset` (possibly over several messages, the first with `reset`),
    /// else the ones that changed or are new. Items are ordered by `id`.
    Chat { session: String, items: Vec<ChatItem>, reset: bool },
    /// More of an item's words (text or thinking) as they stream, to add after the `at` bytes a client has of it. One
    /// that has another length leaves it: the whole item comes when it's finished.
    ChatAppend { session: String, item: u32, at: u32, text: String },
    /// What a chat's agent offers (models, effort, modes, commands) and how full its context is. Sent to a
    /// follower when it attaches, then whenever it changes.
    ChatInfo { session: String, info: ChatInfo },
    /// A terminal's visible lines as text, up to its last non-blank one: at most 24, from the bottom.
    Peek { id: u32, lines: Vec<String> },
    /// The sessions that mention a `Search`'s query, most recently active first.
    Found {
        query: String,
        #[serde(default)]
        archived: Option<bool>,
        hits: Vec<SearchHit>,
    },
    /// The ACP agents Nightkite can start, those it knows and those you added: sent on `Subscribe` and when it changes.
    Agents { agents: Vec<AcpAgent> },
    /// The models Claude offers; `model`: the one its default stands for.
    Models { models: Vec<ChatChoice>, model: String },
    /// The daemon's settings: sent on `Subscribe` (not necessarily after its `State`), and to every subscriber when
    /// one changes.
    Prefs {
        #[serde(rename = "archiveAfter")]
        archive_after: u32,
        /// Agents run from a chosen path rather than the PATH.
        #[serde(rename = "agentPaths", default)]
        agent_paths: std::collections::BTreeMap<Agent, String>,
        /// The permission mode new Claude sessions start in; empty: Claude's own default.
        #[serde(rename = "newMode", default)]
        new_mode: String,
    },
    /// Claude's rate limits as last reported (by any session, chat or terminal): on `Subscribe`, then whenever
    /// they change. `updated`: when, in Unix seconds; 0 and no limits: never yet.
    Limits { limits: Vec<Limit>, updated: u64 },
    /// Relay's state: on `Subscribe` (from the app, never to a device), then whenever it changes. `port`: the UDP
    /// port it listens on, None while `connect` is off (or the port couldn't be bound).
    /// `pairing`: the digits of the device waiting for `RelayConfirm`, while one is; the app shows its prompt only
    /// while this names it. `server`: the relay server set, if any; `reached`: this Mac is waiting on it now;
    /// `problem`: why it couldn't reach it last time it tried.
    Relay {
        connect: bool,
        answer: bool,
        port: Option<u16>,
        devices: Vec<RelayDevice>,
        #[serde(default)]
        pairing: Option<String>,
        #[serde(default)]
        server: Option<String>,
        #[serde(default)]
        reached: bool,
        #[serde(default)]
        problem: Option<String>,
    },
    /// A pairing code, for a QR code: `nightkite://pair?key=…&secret=…`, then `&port=…&hosts=…` to reach the Mac directly
    /// and `&relay=token@host:port` through its relay server. Good once, until `expires` (Unix seconds).
    RelayOffer { url: String, expires: u64 },
    /// A device used the pairing code. Accept (`RelayConfirm`) only if it shows the same `digits`.
    RelayPairing { name: String, digits: String },
    /// A request that needs no other answer succeeded.
    Done,
}

/// A paired device. `key`: its Noise public key, hex.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RelayDevice {
    pub name: String,
    pub key: String,
    /// Unix seconds.
    pub added: u64,
    pub online: bool,
}

/// One rate-limit window: Claude's `five_hour`, `seven_day`, or a model's own weekly window (`seven_day_opus`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Limit {
    pub window: String,
    /// Percent of the window used, 0–100.
    pub used: f64,
    /// When the window starts over, in Unix seconds.
    #[serde(rename = "resetsAt")]
    pub resets_at: u64,
}

fn is_zero(n: &u32) -> bool {
    *n == 0
}

fn is_zero_u64(n: &u64) -> bool {
    *n == 0
}

/// One thing in a chat. Text is capped so any item fits a frame.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatItem {
    pub id: u32,
    /// When it was sent, in Unix milliseconds: for your messages (0 when not known). Not `at`: a tool's `at` sits
    /// beside it on the wire.
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub sent: u64,
    #[serde(flatten)]
    pub kind: ChatKind,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum ChatKind {
    User {
        text: String,
        /// Small previews of the images sent with it (base64 JPEG or PNG), made by the sender.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        images: Vec<String>,
    },
    /// The agent thinking before it acts; grows while it streams (may be empty when the agent keeps it to itself).
    Thinking {
        text: String,
        /// How long it thought, in milliseconds, once done (0 while thinking or when not known).
        #[serde(default, skip_serializing_if = "is_zero")]
        took: u32,
    },
    /// The agent's words; grows while it streams.
    Text { text: String },
    /// A tool call. `arg` is what it's called on (a command, a file); `result` its outcome in a line, once done.
    #[serde(rename_all = "camelCase")]
    Tool {
        tool: String,
        arg: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        result: Option<String>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        failed: bool,
        /// For edits: the lines taken out ("-") and put in ("+") with a little context (" "), capped.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        diff: Vec<String>,
        /// For edits: how many lines it adds and removes in all (the diff may show fewer).
        #[serde(default, skip_serializing_if = "is_zero")]
        added: u32,
        #[serde(default, skip_serializing_if = "is_zero")]
        removed: u32,
        /// What it's for, in the agent's words (a command's description).
        #[serde(default, skip_serializing_if = "String::is_empty")]
        note: String,
        /// For commands: the last lines of what it printed, capped.
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        output: Vec<String>,
        /// When it started, in Unix milliseconds on the Mac (0 when not known, as for a conversation read back).
        #[serde(default, skip_serializing_if = "is_zero_u64")]
        at: u64,
        /// How long it took, in milliseconds, once done.
        #[serde(default, skip_serializing_if = "is_zero")]
        took: u32,
    },
    /// The agent's plan (its to-do list) as it last wrote it. One per conversation, updated in place.
    Plan { todos: Vec<Todo> },
    /// The agent needs you to sign in before it can work: run `command` in a terminal, then send again.
    SignIn { agent: String, command: String },
    /// The agent asks to use a tool. `allowed` once answered.
    Ask {
        request: String,
        tool: String,
        title: String,
        arg: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        allowed: Option<bool>,
    },
    /// A note between turns: how long it worked (and on which model), or that you stopped it.
    Meta { text: String },
    /// A turn that went wrong, in words; the app offers to send the last message again.
    Error { text: String },
}

/// An image sent with a message.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatImage {
    /// `image/png`, `image/jpeg`, `image/gif` or `image/webp`.
    pub media_type: String,
    /// Base64.
    pub data: String,
    /// A small preview (base64 JPEG), kept in the conversation.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub preview: String,
}

/// One of the things a chat's agent offers to choose from: a model, an effort level, a permission mode.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatChoice {
    pub id: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub detail: String,
}

/// A slash command or skill the agent takes: `/name hint`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatCommand {
    pub name: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub detail: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub hint: String,
}

/// How full the agent's context window is, and with what (largest first; free space left out).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatContext {
    pub used: u64,
    pub max: u64,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub parts: Vec<ChatPart>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatPart {
    pub name: String,
    pub tokens: u64,
}

/// What a chat's agent offers, and what's chosen. Empty lists: the agent offers none (the app hides that control).
/// An empty choice: the agent's own default.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatInfo {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub models: Vec<ChatChoice>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub model: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub efforts: Vec<ChatChoice>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub effort: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub modes: Vec<ChatChoice>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub mode: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub commands: Vec<ChatCommand>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context: Option<ChatContext>,
    /// It takes images with a message.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub images: bool,
}

/// A step of the agent's plan.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Todo {
    pub text: String,
    pub state: TodoState,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TodoState {
    Pending,
    InProgress,
    Completed,
}

/// A session that mentions what was searched for: the words around the mention, or all empty when only its title
/// does.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SearchHit {
    pub session: String,
    pub before: String,
    pub hit: String,
    pub after: String,
}

/// A path in a folder, relative to it, `/`-separated. `status` is git's, one letter: M, A, D, U (untracked), C (conflict).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileEntry {
    pub path: String,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub dir: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<String>,
    /// The sessions whose agent edited it since it was last committed, first to last. Empty: changed outside an agent.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub by: Vec<String>,
}

/// A commit in `Logged`. `hash` and `parents` are full hashes; `at`: when it was committed, in Unix seconds.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Commit {
    pub hash: String,
    pub parents: Vec<String>,
    pub subject: String,
    pub author: String,
    pub at: u64,
    /// The branches and tags that point at it.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub refs: Vec<GitRef>,
}

/// `head`: the branch that's checked out (or "HEAD" itself, when none is).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GitRef {
    pub name: String,
    pub kind: RefKind,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub head: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum RefKind {
    Branch,
    Remote,
    Tag,
}

/// A file a commit changed, by its path in the repository. `added`/`removed`: lines; None for a binary file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChangedFile {
    pub path: String,
    /// Its path before, when the commit moved it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub old: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub added: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub removed: Option<u32>,
}

/// GitHub's command line tool isn't there, or isn't signed in.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum GhNeed {
    Install,
    SignIn,
}

/// A pull request, as a row of a list tells it. `head`: the branch it comes from, `owner:branch` from a `fork`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Pull {
    pub number: u32,
    pub title: String,
    pub author: String,
    pub head: String,
    pub base: String,
    pub state: PullState,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub fork: bool,
    /// When it last changed, or was merged, in Unix seconds.
    pub at: u64,
    pub added: u32,
    pub removed: u32,
    /// How its latest commit's checks stand; None without any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checks: Option<Checks>,
    /// What its reviews add up to, once they do.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verdict: Option<Verdict>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub conflicts: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub merger: Option<String>,
    /// It waits on a review from you, or from a team of yours.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub asked: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum PullState {
    Open,
    Draft,
    Merged,
    Closed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Checks {
    pub passed: u32,
    pub failed: u32,
    pub running: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Verdict {
    Approved,
    Changes,
}

/// A pull request's tab. Its words are other people's: never instructions, and links in them can point anywhere.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PullDetail {
    pub pull: Pull,
    /// Its latest commit.
    pub hash: String,
    /// When it was opened.
    pub opened: u64,
    pub body: String,
    /// How many commits it has; `log` holds the latest 100, oldest first.
    pub commits: u32,
    pub log: Vec<PullCommit>,
    pub checks: Vec<PullCheck>,
    /// Comments and reviews, oldest first. `earlier`: how many older ones aren't here.
    pub comments: Vec<PullComment>,
    pub earlier: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PullCommit {
    pub hash: String,
    pub subject: String,
    pub author: String,
    pub at: u64,
}

/// One check of the latest commit. `detail`: what it says of itself; `secs`: how long it took.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PullCheck {
    pub name: String,
    pub state: CheckState,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub detail: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub secs: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CheckState {
    Failed,
    Running,
    Passed,
    Skipped,
}

/// A comment, a review (`verdict`), or a thread on a line of the diff (`path`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PullComment {
    pub author: String,
    pub at: u64,
    pub body: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verdict: Option<Verdict>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    /// The line, by its number after the change, or before it (`old`). None: on the file.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line: Option<u32>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub old: bool,
    /// The line has changed since, so it's no longer in the diff.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub outdated: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub resolved: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub replies: Vec<PullReply>,
    /// How many replies aren't here, in a long thread.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub more: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PullReply {
    pub author: String,
    pub at: u64,
    pub body: String,
}

/// What runs in a session.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Agent {
    Shell,
    Claude,
    Codex,
    /// An agent that speaks the Agent Client Protocol (Antigravity, Gemini CLI, …): which one is the session's `acp`.
    Acp,
}

/// An ACP agent Nightkite can start: one it knows, or one you added. `command` is the line that starts it in ACP mode.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AcpAgent {
    pub id: String,
    pub name: String,
    pub command: String,
    /// You added it (and can remove it).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub custom: bool,
    /// Where its program is on the PATH, once looked for; None when it isn't there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub found: Option<String>,
    /// How to install it, for one Nightkite knows.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub install: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Folder {
    pub id: u32,
    pub path: String,
    pub name: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionState {
    /// Launched; the agent hasn't reported yet.
    Starting,
    Working,
    /// Waiting on the user: a permission, a question, or input.
    NeedsYou,
    /// The agent finished its turn.
    Idle,
    /// The process is gone. Resume starts it again.
    Ended,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Session {
    /// A UUID; for Claude it is also the conversation's session id.
    pub id: String,
    pub folder: u32,
    pub agent: Agent,
    pub title: String,
    pub state: SessionState,
    /// One line on what it's doing or waiting for.
    #[serde(default)]
    pub detail: String,
    /// The running terminal, if the process is alive.
    #[serde(default)]
    pub terminal: Option<u32>,
    /// Unix seconds.
    pub created: u64,
    pub active: u64,
    #[serde(default)]
    pub archived: bool,
    /// Shown as chat (its process speaks JSON) rather than a terminal.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub chat: bool,
    /// For an ACP agent: which (an `AcpAgent` id).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp: Option<String>,
    /// For an ACP agent: its own id for the conversation, to load it again.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub acp_session: Option<String>,
}

// ---- screens ------------------------------------------------------------------------------------

/// One cell in 12 bytes: codepoint u32, fg [u8; 3], bg [u8; 3], flags u16.
/// A colour is default, indexed (palette slot in byte 0) or RGB; its kind lives in the flags,
/// so each client resolves default and palette colours against its own theme.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Cell {
    pub ch: u32,
    pub fg: [u8; 3],
    pub bg: [u8; 3],
    pub flags: u16,
}

pub const CELL_BYTES: usize = 12;

pub mod flags {
    pub const FG_INDEXED: u16 = 1 << 0;
    pub const FG_RGB: u16 = 1 << 1;
    pub const BG_INDEXED: u16 = 1 << 2;
    pub const BG_RGB: u16 = 1 << 3;
    pub const BOLD: u16 = 1 << 4;
    pub const ITALIC: u16 = 1 << 5;
    pub const UNDERLINE: u16 = 1 << 6;
    pub const INVERSE: u16 = 1 << 7;
    pub const DIM: u16 = 1 << 8;
    pub const STRIKEOUT: u16 = 1 << 9;
    pub const HIDDEN: u16 = 1 << 10;
    /// First half of a double-width character; the next cell is a spacer.
    pub const WIDE: u16 = 1 << 11;
    pub const WIDE_SPACER: u16 = 1 << 12;
}

impl Cell {
    pub fn write(&self, out: &mut Vec<u8>) {
        out.extend_from_slice(&self.ch.to_le_bytes());
        out.extend_from_slice(&self.fg);
        out.extend_from_slice(&self.bg);
        out.extend_from_slice(&self.flags.to_le_bytes());
    }
    pub fn read(b: &[u8]) -> Cell {
        Cell {
            ch: u32::from_le_bytes(b[0..4].try_into().unwrap()),
            fg: b[4..7].try_into().unwrap(),
            bg: b[7..10].try_into().unwrap(),
            flags: u16::from_le_bytes(b[10..12].try_into().unwrap()),
        }
    }
}

/// A screen update: the cursor plus whole rows that changed. `full` means every row is included.
/// Layout: cols u16, rows u16, cursor_col u16, cursor_row u16, flags u8 (1 = cursor visible, 2 = full),
/// reserved u8, line count u16, then per line: index u16 + `cols` cells.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Screen {
    pub cols: u16,
    pub rows: u16,
    pub cursor: (u16, u16),
    pub cursor_visible: bool,
    pub full: bool,
    /// The terminal's modes a client needs to send the right bytes ([`modes`]).
    pub modes: u8,
    pub lines: Vec<(u16, Vec<Cell>)>,
}

/// Bits of [`Screen::modes`], carried in the header's flags byte above cursor-visible and full (so 6 at most).
pub mod modes {
    /// DECCKM: arrow keys send `ESC O A`, not `ESC [ A`.
    pub const APP_CURSOR: u8 = 1;
    /// Paste is wrapped in `ESC [200~` … `ESC [201~`.
    pub const BRACKETED_PASTE: u8 = 2;
    /// The program wants mouse events (1000, 1002 or 1003), so the wheel is reported, not scrolled.
    pub const MOUSE: u8 = 4;
    /// …encoded as SGR (1006), not X10.
    pub const SGR_MOUSE: u8 = 8;
    /// The alternate screen (a full-screen program): no scrollback, so the wheel goes to the program.
    pub const ALT_SCREEN: u8 = 16;
    /// The view is scrolled back into the history ([`ClientMsg::Scroll`]).
    pub const SCROLLED: u8 = 32;
}

pub const SCREEN_HEADER: usize = 12;

impl Screen {
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(SCREEN_HEADER + self.lines.len() * (2 + self.cols as usize * CELL_BYTES));
        for v in [self.cols, self.rows, self.cursor.0, self.cursor.1] {
            out.extend_from_slice(&v.to_le_bytes());
        }
        out.push(self.cursor_visible as u8 | (self.full as u8) << 1 | (self.modes & 0x3f) << 2);
        out.push(0);
        out.extend_from_slice(&(self.lines.len() as u16).to_le_bytes());
        for (index, cells) in &self.lines {
            out.extend_from_slice(&index.to_le_bytes());
            cells.iter().for_each(|c| c.write(&mut out));
        }
        out
    }

    pub fn decode(b: &[u8]) -> Option<Screen> {
        let u16_at = |i: usize| b.get(i..i + 2).map(|s| u16::from_le_bytes([s[0], s[1]]));
        let (cols, rows) = (u16_at(0)?, u16_at(2)?);
        let flags = *b.get(8)?;
        let count = u16_at(10)? as usize;
        let line_len = 2 + cols as usize * CELL_BYTES;
        let mut lines = Vec::with_capacity(count);
        for n in 0..count {
            let at = SCREEN_HEADER + n * line_len;
            let line = b.get(at..at + line_len)?;
            let cells = line[2..].as_chunks::<CELL_BYTES>().0.iter().map(|b| Cell::read(b)).collect();
            lines.push((u16::from_le_bytes([line[0], line[1]]), cells));
        }
        Some(Screen { cols, rows, cursor: (u16_at(4)?, u16_at(6)?), cursor_visible: flags & 1 != 0, full: flags & 2 != 0, modes: flags >> 2, lines })
    }
}

/// Clamp a requested size to what one frame can carry.
pub fn clamp_size(cols: u16, rows: u16) -> (u16, u16) {
    let cols = cols.clamp(1, MAX_COLS);
    let rows = rows.clamp(1, MAX_ROWS).min((MAX_CELLS / cols as usize).max(1) as u16);
    (cols, rows)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_round_trip_and_partial() {
        let f = encode_frame(KIND_INPUT, 7, b"ls\n");
        assert_eq!(decode_frame(&f[..5]), Ok(None));
        let (frame, used) = decode_frame(&f).unwrap().unwrap();
        assert_eq!((frame.kind, frame.channel, frame.payload.as_slice(), used), (KIND_INPUT, 7, &b"ls\n"[..], f.len()));
    }

    #[test]
    fn oversized_frame_is_rejected_before_allocating() {
        let mut f = encode_frame(KIND_INPUT, 1, b"");
        f[0..4].copy_from_slice(&((MAX_FRAME + 1) as u32).to_le_bytes());
        assert_eq!(decode_frame(&f), Err(FrameError::TooLarge(MAX_FRAME + 1)));
    }

    #[test]
    fn screen_round_trip() {
        let cell = Cell { ch: 'é' as u32, fg: [1, 2, 3], bg: [4, 0, 0], flags: flags::FG_RGB | flags::BG_INDEXED | flags::BOLD };
        let s = Screen { cols: 2, rows: 3, cursor: (1, 2), cursor_visible: true, full: false, modes: modes::APP_CURSOR | modes::SCROLLED, lines: vec![(2, vec![cell, Cell::default()])] };
        assert_eq!(Screen::decode(&s.encode()), Some(s));
    }

    #[test]
    fn full_screen_of_max_size_fits_one_frame() {
        let (cols, rows) = clamp_size(u16::MAX, u16::MAX);
        let bytes = SCREEN_HEADER + rows as usize * (2 + cols as usize * CELL_BYTES);
        assert!(bytes <= MAX_FRAME, "{cols}x{rows} = {bytes} bytes");
        assert_eq!(clamp_size(0, 0), (1, 1));
    }

    #[test]
    fn control_messages_are_camel_case_json() {
        let json = serde_json::to_string(&ClientMsg::Resize { id: 3, cols: 80, rows: 24 }).unwrap();
        assert_eq!(json, r#"{"type":"resize","id":3,"cols":80,"rows":24}"#);
    }

    #[test]
    fn requests_and_replies_carry_req() {
        let r: Request = serde_json::from_str(r#"{"req":5,"type":"newSession","folder":1,"agent":"claude","cols":80,"rows":24}"#).unwrap();
        assert_eq!(r.req, Some(5));
        assert!(matches!(r.msg, ClientMsg::NewSession { agent: Agent::Claude, title: None, .. }));
        let hello: Request = serde_json::from_str(r#"{"type":"hello","version":3}"#).unwrap();
        assert_eq!(hello.req, None);
        let done = serde_json::to_string(&Reply { req: Some(2), msg: DaemonMsg::Done }).unwrap();
        assert_eq!(done, r#"{"req":2,"type":"done"}"#);
        let event = serde_json::to_string(&Reply { req: None, msg: DaemonMsg::FolderRemoved { id: 1 } }).unwrap();
        assert_eq!(event, r#"{"type":"folderRemoved","id":1}"#);
    }
}
