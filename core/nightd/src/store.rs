// SPDX-License-Identifier: Apache-2.0
//! Folders and sessions: what the user opened and what runs in it. Saved beside the socket so they survive the
//! daemon; terminals don't (until per-agent holders land), so a reloaded session comes back ended and resumable.

use std::collections::BTreeMap;
use std::fs;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use night_proto::{AcpAgent, Agent, Folder, Limit, Session, SessionState};
use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize)]
struct Saved {
    folders: Vec<Folder>,
    sessions: Vec<Session>,
    #[serde(default = "week")]
    archive_after: u32,
    /// By agent name, so a store from a build that knows other agents still loads.
    #[serde(default)]
    agent_paths: BTreeMap<String, String>,
    #[serde(default)]
    new_mode: String,
    /// The next folder's id: never reused, so a client's tab naming a removed folder can't land in a new one.
    #[serde(default)]
    next_folder: u32,
    #[serde(default)]
    limits: Vec<Limit>,
    #[serde(default)]
    limits_updated: u64,
    /// ACP agents you added.
    #[serde(default)]
    acp_agents: Vec<AcpAgent>,
}

fn week() -> u32 {
    7
}

impl Default for Saved {
    fn default() -> Saved {
        Saved { folders: vec![], sessions: vec![], archive_after: week(), agent_paths: BTreeMap::new(), new_mode: String::new(), next_folder: 0, limits: vec![], limits_updated: 0, acp_agents: vec![] }
    }
}

pub struct Store {
    path: PathBuf,
    pub folders: Vec<Folder>,
    pub sessions: Vec<Session>,
    /// Days without activity before a session that isn't running is archived; 0: never.
    pub archive_after: u32,
    /// Agents run from a path you chose, not the PATH.
    pub agent_paths: BTreeMap<Agent, String>,
    /// The permission mode new Claude sessions start in; empty: Claude's own default.
    pub new_mode: String,
    next_folder: u32,
    /// Claude's rate limits as last reported, and when.
    pub limits: Vec<Limit>,
    pub limits_updated: u64,
    /// ACP agents you added.
    pub acp_agents: Vec<AcpAgent>,
    /// When a running session's progress was last written (`update`).
    progress: Instant,
}

impl Store {
    /// Loads `path` if it exists. Sessions that were running when the last daemon stopped are now ended.
    #[cfg(test)]
    pub fn load(path: PathBuf) -> Store {
        Self::load_keeping(path, &Default::default())
    }

    /// As `load`, but sessions in terminals of `adopted` (handed over by the last daemon) carry on.
    pub fn load_keeping(path: PathBuf, adopted: &std::collections::HashSet<u32>) -> Store {
        let saved: Saved = match fs::read(&path) {
            Err(_) => Saved::default(),
            Ok(b) => serde_json::from_slice(&b).unwrap_or_else(|e| {
                // Never overwrite what we can't read (a newer build's file, a torn write): set it aside.
                let bad = path.with_extension("json.bad");
                eprintln!("nightd: can't read {} ({e}); moved to {}", path.display(), bad.display());
                let _ = fs::rename(&path, &bad);
                Saved::default()
            }),
        };
        // A store from before `next_folder`: start past every id it has.
        let next_folder = saved.next_folder.max(saved.folders.iter().map(|f| f.id).max().unwrap_or(0) + 1);
        let mut store = Store { path, folders: saved.folders, sessions: saved.sessions, archive_after: saved.archive_after, new_mode: saved.new_mode, agent_paths: saved.agent_paths.into_iter().filter_map(|(a, p)| Some((serde_json::from_value(serde_json::Value::String(a)).ok()?, p))).collect(), next_folder, limits: saved.limits, limits_updated: saved.limits_updated, acp_agents: saved.acp_agents, progress: Instant::now() };
        for s in &mut store.sessions {
            if s.terminal.is_some_and(|t| adopted.contains(&t)) {
                continue;
            }
            if s.terminal.take().is_some() || s.state != SessionState::Ended {
                s.state = SessionState::Ended;
                s.detail = "Nightkite’s core restarted".into();
            }
        }
        store
    }

    /// Writes atomically (temp file + rename), so a crash mid-write never loses the list.
    pub fn save(&self) {
        let saved = Saved { folders: self.folders.clone(), sessions: self.sessions.clone(), archive_after: self.archive_after, new_mode: self.new_mode.clone(), agent_paths: self.agent_paths.iter().map(|(a, p)| (serde_json::to_value(a).ok().and_then(|v| v.as_str().map(str::to_string)).unwrap_or_default(), p.clone())).collect(), next_folder: self.next_folder, limits: self.limits.clone(), limits_updated: self.limits_updated, acp_agents: self.acp_agents.clone() };
        let tmp = self.path.with_extension("json.tmp");
        let ok = serde_json::to_vec_pretty(&saved).map_err(io::Error::other).and_then(|b| {
            let mut f = fs::File::create(&tmp)?;
            f.write_all(&b)?;
            f.sync_all()
        }).and_then(|_| fs::rename(&tmp, &self.path));
        if let Err(e) = ok {
            eprintln!("nightd: saving {}: {e}", self.path.display());
        }
    }

    pub fn prefs(&self) -> night_proto::DaemonMsg {
        night_proto::DaemonMsg::Prefs { archive_after: self.archive_after, agent_paths: self.agent_paths.clone(), new_mode: self.new_mode.clone() }
    }

    pub fn limits(&self) -> night_proto::DaemonMsg {
        night_proto::DaemonMsg::Limits { limits: self.limits.clone(), updated: self.limits_updated }
    }

    /// Takes newly reported limits. Windows it didn't report this time are kept. Saves and returns true when what
    /// the meters show changed (a whole percent or a reset), so a statusline refreshing every few hundred ms costs
    /// nothing when nothing moved.
    pub fn set_limits(&mut self, new: Vec<Limit>) -> bool {
        let mut changed = false;
        for l in new {
            match self.limits.iter_mut().find(|o| o.window == l.window) {
                // Sessions report in any order: within one window use only grows, so an older report (a lower
                // percent for the same reset, or an earlier reset) is stale and dropped.
                Some(o) if l.resets_at < o.resets_at || (l.resets_at == o.resets_at && l.used.round() <= o.used.round()) => {}
                Some(o) => { *o = l; changed = true; }
                None => { self.limits.push(l); changed = true; }
            }
        }
        if changed {
            self.limits_updated = now();
            self.save();
        }
        changed
    }

    /// Points folder `id` at `path` (it moved), keeping its id and so its sessions.
    pub fn move_folder(&mut self, id: u32, path: &str) -> io::Result<Folder> {
        let path = fs::canonicalize(path)?;
        if !path.is_dir() {
            return Err(io::Error::new(io::ErrorKind::NotADirectory, "not a folder"));
        }
        let path = path.to_string_lossy().into_owned();
        if self.folders.iter().any(|f| f.path == path && f.id != id) {
            return Err(io::Error::new(io::ErrorKind::AlreadyExists, "that folder is already open"));
        }
        let f = self.folders.iter_mut().find(|f| f.id == id).ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no such folder"))?;
        f.name = Path::new(&path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| path.clone());
        f.path = path;
        let f = f.clone();
        self.save();
        Ok(f)
    }

    /// Adds a folder (or returns the one already open at that path).
    pub fn add_folder(&mut self, path: &str) -> io::Result<Folder> {
        let path = fs::canonicalize(path)?;
        if !path.is_dir() {
            return Err(io::Error::new(io::ErrorKind::NotADirectory, "not a folder"));
        }
        let path = path.to_string_lossy().into_owned();
        if let Some(f) = self.folders.iter().find(|f| f.path == path) {
            return Ok(f.clone());
        }
        let id = self.next_folder.max(1);
        self.next_folder = id + 1;
        let name = Path::new(&path).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| path.clone());
        let folder = Folder { id, path, name };
        self.folders.push(folder.clone());
        self.save();
        Ok(folder)
    }

    /// A new session. `acp`: for an ACP agent, which one (id and name).
    pub fn new_session(&mut self, folder: u32, agent: Agent, title: Option<String>, acp: Option<(String, String)>) -> Session {
        let title = title.filter(|t| !t.trim().is_empty()).unwrap_or_else(|| match (agent, &acp) {
            (Agent::Shell, _) => "Shell".into(),
            (Agent::Claude, _) => "Claude Code".into(),
            (Agent::Codex, _) => "Codex".into(),
            (Agent::Acp, Some((_, name))) => name.clone(),
            (Agent::Acp, None) => "Agent".into(),
        });
        let now = now();
        let s = Session { id: uuid(), folder, agent, title, state: SessionState::Starting, detail: String::new(), terminal: None, created: now, active: now, archived: false, chat: false, acp: acp.map(|a| a.0), acp_session: None };
        self.sessions.push(s.clone());
        s
    }

    pub fn folder(&self, id: u32) -> Option<&Folder> {
        self.folders.iter().find(|f| f.id == id)
    }

    pub fn session(&self, id: &str) -> Option<&Session> {
        self.sessions.iter().find(|s| s.id == id)
    }

    /// Changes a session and saves it, returning the new value; None if it's missing or nothing changed.
    /// A change of state stamps it active (what ⌘J and the sidebar order by).
    /// What a running session is doing changes twice a tool call, and the agent waits for it, so that alone is written
    /// once a minute: a restart ends every running session anyway, and a handover saves first.
    pub fn update(&mut self, id: &str, change: impl FnOnce(&mut Session)) -> Option<Session> {
        let s = self.sessions.iter_mut().find(|s| s.id == id)?;
        let before = s.clone();
        change(s);
        if *s == before {
            return None;
        }
        if s.state != before.state {
            s.active = now();
        }
        let progress = s.terminal.is_some() && *s == Session { state: s.state, detail: s.detail.clone(), active: s.active, ..before };
        let s = s.clone();
        if !progress || self.progress.elapsed() > Duration::from_secs(60) {
            self.progress = Instant::now();
            self.save();
        }
        Some(s)
    }
}

pub fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// A random (version 4) UUID, lowercase. Claude Code takes it as `--session-id`.
pub fn uuid() -> String {
    let mut b = [0u8; 16];
    if fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut b)).is_err() {
        let t = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos().to_le_bytes();
        b.copy_from_slice(&t[..16]);
    }
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h: String = b.iter().map(|x| format!("{x:02x}")).collect();
    format!("{}-{}-{}-{}-{}", &h[0..8], &h[8..12], &h[12..16], &h[16..20], &h[20..32])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn uuid_is_v4_shaped() {
        let u = uuid();
        assert_eq!(u.len(), 36);
        assert_eq!(&u[14..15], "4");
        assert!(matches!(&u[19..20], "8" | "9" | "a" | "b"));
        assert_ne!(u, uuid());
    }

    #[test]
    fn reload_ends_running_sessions_and_keeps_folders() {
        let dir = std::env::temp_dir().join(format!("nightd-store-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("state.json");
        let mut s = Store::load(path.clone());
        let f = s.add_folder(dir.to_str().unwrap()).unwrap();
        assert_eq!(s.add_folder(dir.to_str().unwrap()).unwrap().id, f.id, "same path, same folder");
        let id = s.new_session(f.id, Agent::Claude, None, None).id;
        s.update(&id, |x| { x.terminal = Some(3); x.state = SessionState::Working });
        let on_disk = fs::read(&path).unwrap();
        assert!(s.update(&id, |x| x.detail = "Running ls".into()).is_some(), "clients are still told");
        assert_eq!(fs::read(&path).unwrap(), on_disk, "what it's doing isn't worth a write");
        s.update(&id, |x| x.title = "Claude Code 2".into());
        assert_ne!(fs::read(&path).unwrap(), on_disk, "its title is");
        s.update(&id, |x| x.title = "Claude Code".into());
        let again = Store::load(path);
        assert_eq!(again.folders, vec![f]);
        let x = again.session(&id).unwrap();
        assert_eq!((x.state, x.terminal, x.title.as_str()), (SessionState::Ended, None, "Claude Code"));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn unreadable_file_is_set_aside_not_overwritten() {
        let dir = std::env::temp_dir().join(format!("nightd-store-bad-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("state.json");
        fs::write(&path, b"{\"folders\": [{\"future\"").unwrap();
        let mut s = Store::load(path.clone());
        assert!(s.folders.is_empty());
        s.add_folder(dir.to_str().unwrap()).unwrap();
        assert_eq!(fs::read(dir.join("state.json.bad")).unwrap(), b"{\"folders\": [{\"future\"");
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn stale_limits_never_roll_the_meter_back() {
        let dir = std::env::temp_dir().join(format!("nightd-store-limits-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let mut s = Store::load(dir.join("state.json"));
        let l = |used, resets_at| vec![Limit { window: "five_hour".into(), used, resets_at }];
        assert!(s.set_limits(l(40.0, 100)));
        assert!(!s.set_limits(l(30.0, 100)), "an older report for the same window");
        assert!(!s.set_limits(l(40.2, 100)), "same percent");
        assert!(s.set_limits(l(45.0, 100)));
        assert!(s.set_limits(l(2.0, 200)), "a new window starts low");
        assert!(!s.set_limits(l(45.0, 100)), "the old window is gone");
        fs::remove_dir_all(dir).unwrap();
    }
}
