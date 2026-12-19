// SPDX-License-Identifier: Apache-2.0
//! The ACP agents Nightkite can start: those it knows (Antigravity first) and those you added by their command line.
//! Each is looked for on the PATH as the login shell that starts it sees it.

use std::collections::HashMap;

use night_proto::AcpAgent;

/// The ACP agents Nightkite knows: (id, name, the line that starts it in ACP mode, how to install it).
const KNOWN: &[(&str, &str, &str, &str)] = &[
    ("antigravity", "Antigravity", "agy acp", "curl -fsSL https://antigravity.google/cli/install.sh | bash"),
    ("gemini", "Gemini CLI", "gemini --acp", "npm install -g @google/gemini-cli"),
    ("copilot", "GitHub Copilot", "copilot --acp --stdio", "npm install -g @github/copilot"),
    ("opencode", "OpenCode", "opencode acp", "npm install -g opencode-ai"),
];

/// Every agent: the known ones, then yours, each with where its program was found (if it was looked for).
pub fn all(custom: &[AcpAgent], found: &HashMap<String, Option<String>>) -> Vec<AcpAgent> {
    let known = KNOWN.iter().map(|(id, name, command, install)| AcpAgent {
        id: id.to_string(),
        name: name.to_string(),
        command: command.to_string(),
        custom: false,
        found: None,
        install: Some(install.to_string()),
    });
    known
        .chain(custom.iter().cloned())
        .map(|mut a| {
            a.found = found.get(program(&a.command)).cloned().flatten();
            a
        })
        .collect()
}

pub fn find(custom: &[AcpAgent], id: &str) -> Option<AcpAgent> {
    all(custom, &HashMap::new()).into_iter().find(|a| a.id == id)
}

/// The program a command line runs: its first word.
pub fn program(command: &str) -> &str {
    command.split_whitespace().next().unwrap_or("")
}

/// A new agent of yours, checked: a name, and a command whose program is a plain word or path.
pub fn custom(name: &str, command: &str, taken: &[AcpAgent], used: &[String]) -> Result<AcpAgent, String> {
    let (name, command) = (name.trim(), command.trim());
    if name.is_empty() || name.chars().count() > 40 {
        return Err("give it a name of up to 40 characters".into());
    }
    if command.is_empty() || command.len() > 300 || command.contains(['\n', '\0']) {
        return Err("give the one line that starts it, e.g. opencode acp".into());
    }
    let mut id: String = name.to_lowercase().chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '-' }).collect();
    id = id.trim_matches('-').to_string();
    if id.is_empty() {
        id = "agent".into();
    }
    let base = id.clone();
    let mut n = 1;
    while KNOWN.iter().any(|k| k.0 == id) || taken.iter().any(|a| a.id == id) || used.contains(&id) {
        n += 1;
        id = format!("{base}-{n}");
    }
    Ok(AcpAgent { id, name: name.into(), command: command.into(), custom: true, found: None, install: None })
}

/// Where each program is, in the shell agents start in (`$SHELL -l -i -c`): one shell for all of them.
pub async fn locate(shell: String, programs: Vec<String>) -> HashMap<String, Option<String>> {
    let script: String = programs
        .iter()
        .filter(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_alphanumeric() || "-_./~+".contains(c)))
        .map(|p| format!("printf '%s\\t' '{p}'; command -v '{p}' || echo\n"))
        .collect();
    let out = tokio::process::Command::new(shell).args(["-l", "-i", "-c", &script]).stdin(std::process::Stdio::null()).stderr(std::process::Stdio::null()).kill_on_drop(true).output();
    let out = tokio::time::timeout(std::time::Duration::from_secs(10), out).await.ok().and_then(Result::ok);
    let text = out.map(|o| String::from_utf8_lossy(&o.stdout).into_owned()).unwrap_or_default();
    let mut found: HashMap<String, Option<String>> = programs.into_iter().map(|p| (p, None)).collect();
    for line in text.lines() {
        // An alias or function prints its definition, not a path: count only a real file.
        if let Some((p, path)) = line.split_once('\t')
            && path.starts_with('/')
            && let Some(slot) = found.get_mut(p)
        {
            *slot = Some(path.trim().to_string());
        }
    }
    found
}

/// Each program to look for.
pub fn programs(custom: &[AcpAgent]) -> Vec<String> {
    let mut ps: Vec<String> = all(custom, &HashMap::new()).iter().map(|a| program(&a.command).to_string()).collect();
    ps.sort();
    ps.dedup();
    ps
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn yours_get_a_free_id_and_are_checked() {
        let a = custom(" Open Code ", "opencode acp", &[], &[]).unwrap();
        assert_eq!((a.id.as_str(), a.name.as_str(), a.custom), ("open-code", "Open Code", true));
        assert_eq!(custom("Antigravity", "x", &[], &[]).unwrap().id, "antigravity-2", "not a known one's id");
        assert_eq!(custom("Gone", "x", &[], &["gone".into()]).unwrap().id, "gone-2", "not one a session still names");
        assert_eq!(custom("Open Code", "y", &[a.clone()], &[]).unwrap().id, "open-code-2");
        assert!(custom("", "x", &[], &[]).is_err());
        assert!(custom("x", "a\nb", &[], &[]).is_err());
        let all = all(&[a], &HashMap::from([("agy".to_string(), Some("/u/agy".to_string()))]));
        assert_eq!(all[0].found.as_deref(), Some("/u/agy"));
        assert_eq!(all.last().unwrap().id, "open-code");
        assert_eq!(program("  agy acp"), "agy");
    }
}
