// SPDX-License-Identifier: Apache-2.0
//! A folder's files for the Files panel: every path `.gitignore` doesn't hide, each with its git status, plus
//! the branch. Git is read only, through the `git` CLI.
//! ponytail: shells out to git (two calls per listing); gix in-process once Review needs diffs and blobs.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Command;

use night_proto::FileEntry;

/// Listing stops here and says it was cut short: the list travels in one frame (1 MiB).
/// ponytail: one flat list per folder; per-directory listing on expand if real repos hit the cap.
pub const MAX_FILES: usize = 8000;
/// And at this many bytes of paths, so long paths can't push the list past a frame.
const MAX_PATH_BYTES: usize = 700_000;

pub struct Listing {
    pub branch: Option<String>,
    pub files: Vec<FileEntry>,
    pub truncated: bool,
}

/// Whether an FSEvents change under `root` can change the listing: not inside `.git` (apart from what moves the
/// branch or the index) and not in an ignored path (a build's output). Checked against the root `.gitignore`.
/// `git`: the repository's own folders, where they're outside `root` (`git_dirs`).
pub fn matters(root: &Path, git: &[PathBuf], ignored: &ignore::gitignore::Gitignore, paths: &[PathBuf]) -> bool {
    let moves = |rel: &Path| matches!(rel.iter().next().and_then(|c| c.to_str()), Some("HEAD" | "index" | "refs" | "packed-refs"));
    paths.iter().any(|p| {
        if git.iter().any(|g| p.starts_with(g)) {
            return git.iter().any(|g| p.strip_prefix(g).is_ok_and(moves));
        }
        let Ok(rel) = p.strip_prefix(root) else { return true };
        if let Ok(rel) = rel.strip_prefix(".git") {
            return moves(rel);
        }
        !ignored.matched_path_or_any_parents(rel, p.is_dir()).is_ignore()
    })
}

/// Where the repository keeps itself when that isn't in `root`, which is a linked worktree or a folder inside the
/// repository: commits land there, so it's watched too.
pub fn git_dirs(root: &Path) -> Vec<PathBuf> {
    let Ok(out) = Command::new("git").arg("-C").arg(root).args(["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"]).output() else { return vec![] };
    let mut dirs: Vec<PathBuf> = String::from_utf8_lossy(&out.stdout).lines().filter_map(|l| Path::new(l).canonicalize().ok()).filter(|d| !d.starts_with(root)).collect();
    dirs.sort();
    dirs.dedup();
    dirs
}

pub fn gitignore(root: &Path) -> ignore::gitignore::Gitignore {
    ignore::gitignore::Gitignore::new(root.join(".gitignore")).0
}

/// Blocking: walks the folder and asks git. Run it off the daemon's thread.
/// Folders macOS guards with a privacy prompt. Opening one of them (or a folder in one) is fine: that's asked for.
/// Walking into them from above (a home folder opened in Nightkite) isn't, and would ask on every build.
fn guarded(root: &Path) -> Vec<PathBuf> {
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else { return vec![] };
    ["Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public"]
        .iter()
        .map(|d| home.join(d))
        .filter(|d| !root.starts_with(d))
        .collect()
}

pub fn list(root: &Path) -> Listing {
    let (branch, mut status) = git_status(root);
    let guarded = guarded(root);
    let mut files = Vec::new();
    let mut truncated = false;
    let mut bytes = 0;
    let walk = ignore::WalkBuilder::new(root)
        .hidden(false) // dotfiles show (.github, .env.example) …
        .filter_entry(move |e| e.file_name() != ".git" && !guarded.iter().any(|g| e.path() == g)) // … but not the repository itself, nor guarded folders
        .require_git(false)
        .sort_by_file_name(|a, b| a.cmp(b))
        .build();
    for entry in walk.flatten() {
        let Ok(rel) = entry.path().strip_prefix(root) else { continue };
        if rel.as_os_str().is_empty() {
            continue;
        }
        let path = rel.to_string_lossy().into_owned();
        bytes += path.len();
        if files.len() == MAX_FILES || bytes > MAX_PATH_BYTES {
            truncated = true;
            break;
        }
        let dir = entry.file_type().is_some_and(|t| t.is_dir());
        files.push(FileEntry { status: if dir { None } else { status.remove(&path) }, path, dir, by: vec![] });
    }
    // Deleted files aren't on disk but belong in the tree, with their folders when those are gone too.
    if !truncated {
        let mut dirs: std::collections::HashSet<String> = files.iter().filter(|f| f.dir).map(|f| f.path.clone()).collect();
        let mut deleted: Vec<(String, String)> = status.into_iter().filter(|(_, s)| s == "D").collect();
        deleted.sort();
        for (path, status) in deleted {
            let mut parent = Path::new(&path).parent();
            let mut missing = vec![];
            while let Some(p) = parent.filter(|p| !p.as_os_str().is_empty()) {
                let p = p.to_string_lossy().into_owned();
                if !dirs.insert(p.clone()) {
                    break;
                }
                missing.push(p);
                parent = Path::new(missing.last().unwrap()).parent();
            }
            files.extend(missing.into_iter().rev().map(|path| FileEntry { path, dir: true, status: None, by: vec![] }));
            files.push(FileEntry { path, dir: false, status: Some(status), by: vec![] });
        }
    }
    Listing { branch, files, truncated }
}

/// Most lines a diff sends; and bytes, so it fits a frame.
const MAX_DIFF_LINES: usize = 5000;
const MAX_DIFF_BYTES: usize = 700_000;

/// Blocking: what changed in `path` (relative to `root`) since the last commit; an untracked file is all added.
pub fn diff(root: &Path, path: &str) -> Result<(Vec<String>, bool), String> {
    if path.starts_with('/') || path.split('/').any(|c| c == "..") {
        return Err(format!("not in the folder: {path}"));
    }
    // Literal: a file named `:(top)x` or `*.rs` is that file, not a pattern.
    let git = |args: &[&str]| Command::new("git").arg("--literal-pathspecs").arg("-C").arg(root).args(args).env("GIT_OPTIONAL_LOCKS", "0").output();
    let base = ["-c", "core.quotepath=off", "diff", "--no-color", "--no-ext-diff", "--no-textconv"];
    let mut out = git(&[&base[..], &["HEAD", "--", path]].concat()).map_err(|e| e.to_string())?;
    // Untracked, or a repository without a commit yet: against nothing. (--no-index exits 1 when they differ.)
    let untracked = || git(&["ls-files", "--", path]).is_ok_and(|o| o.stdout.is_empty());
    if !out.status.success() || (out.stdout.is_empty() && untracked()) {
        // git reads the whole file into memory to diff it; and it wouldn't fit a frame anyway.
        if std::fs::metadata(root.join(path)).is_ok_and(|m| m.len() > 20 << 20) {
            return Ok((vec!["The file is too large to show.".into()], true));
        }
        out = git(&[&base[..], &["--no-index", "--", "/dev/null", path]].concat()).map_err(|e| e.to_string())?;
    }
    Ok(hunks(&out.stdout))
}

/// The diff from its first hunk on, capped; a binary file's one line.
pub fn hunks(out: &[u8]) -> (Vec<String>, bool) {
    let text = String::from_utf8_lossy(out);
    let mut lines = Vec::new();
    let (mut bytes, mut started) = (0, false);
    for line in text.lines() {
        // A file that became a link (or back) is two diffs: the second's header isn't lines.
        started &= !line.starts_with("diff --git");
        started |= line.starts_with("@@") || line.starts_with("Binary files");
        if !started {
            continue;
        }
        bytes += serde_json::to_string(line).map_or(line.len(), |j| j.len()) + 1;  // as the frame spells it
        if lines.len() == MAX_DIFF_LINES || bytes > MAX_DIFF_BYTES {
            return (lines, true);
        }
        lines.push(line.to_string());
    }
    (lines, false)
}

/// The branch, and path (relative to `root`) → one-letter status: M, A, D, U (untracked), C (conflict).
fn git_status(root: &Path) -> (Option<String>, HashMap<String, String>) {
    let git = |args: &[&str]| {
        Command::new("git").arg("-C").arg(root).args(args).env("GIT_OPTIONAL_LOCKS", "0").output().ok().filter(|o| o.status.success()).map(|o| o.stdout)
    };
    // Git would walk the guarded folders too (a home folder that's a repository): leave them out.
    let excluded: Vec<String> = guarded(root)
        .iter()
        .filter_map(|g| g.strip_prefix(root).ok())
        .map(|rel| format!(":(exclude,literal){}", rel.display()))
        .collect();
    let mut args = vec!["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all", "--no-renames", "--", "."];
    args.extend(excluded.iter().map(String::as_str));
    let Some(out) = git(&args) else {
        return (None, HashMap::new());
    };
    // Status paths are relative to the repository; the folder may be inside it.
    let prefix = if root.join(".git").exists() { String::new() } else { git(&["rev-parse", "--show-prefix"]).map(|p| String::from_utf8_lossy(&p).trim().to_string()).unwrap_or_default() };
    parse_status(&out, &prefix)
}

fn parse_status(out: &[u8], prefix: &str) -> (Option<String>, HashMap<String, String>) {
    let mut branch = None;
    let mut map = HashMap::new();
    for record in out.split(|&b| b == 0).filter(|r| !r.is_empty()) {
        let line = String::from_utf8_lossy(record);
        if let Some(head) = line.strip_prefix("# branch.head ") {
            branch = (head != "(detached)").then(|| head.to_string());
            continue;
        }
        let (code, path) = match line.as_bytes()[0] {
            // "1 XY sub mH mI mW hH hI path": 8 fields before the path
            b'1' => (xy(&line), line.splitn(9, ' ').nth(8)),
            // "u XY sub m1 m2 m3 mW h1 h2 h3 path": 10 fields before the path
            b'u' => (Some("C"), line.splitn(11, ' ').nth(10)),
            b'?' => (Some("U"), line.get(2..)),
            _ => (None, None),
        };
        if let (Some(code), Some(path)) = (code, path) {
            if let Some(rel) = path.strip_prefix(prefix) {
                map.insert(rel.to_string(), code.to_string());
            }
        }
    }
    (branch, map)
}

/// Worktree change wins over staged: it's what the file is now.
fn xy(line: &str) -> Option<&'static str> {
    let b = line.as_bytes();
    let pick = if b.get(3) != Some(&b'.') { b.get(3) } else { b.get(2) };
    match pick? {
        b'M' | b'T' => Some("M"),
        b'A' => Some("A"),
        b'D' => Some("D"),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn diffs_changed_untracked_and_clean_files() {
        let dir = std::env::temp_dir().join(format!("nightd-diff-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let git = |args: &[&str]| assert!(Command::new("git").arg("-C").arg(&dir).args(args).output().unwrap().status.success());
        std::fs::write(dir.join("a.txt"), "one\ntwo\n").unwrap();
        std::fs::write(dir.join("clean.txt"), "same\n").unwrap();
        git(&["init", "-q"]);
        git(&["add", "."]);
        git(&["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x"]);
        std::fs::write(dir.join("a.txt"), "one\n2\n").unwrap();
        std::fs::write(dir.join("new.txt"), "fresh\n").unwrap();
        let (a, _) = diff(&dir, "a.txt").unwrap();
        assert!(a[0].starts_with("@@") && a.contains(&"-two".into()) && a.contains(&"+2".into()), "{a:?}");
        assert_eq!(diff(&dir, "new.txt").unwrap().0[1..], ["+fresh".to_string()]);
        assert!(diff(&dir, "clean.txt").unwrap().0.is_empty());
        assert!(diff(&dir, "../etc/passwd").is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn parses_porcelain_v2() {
        let out = b"# branch.oid abc\0# branch.head main\0\
1 .M N... 100644 100644 100644 h h src/a.rs\0\
1 A. N... 000000 100644 100644 h h sub/new file.txt\0\
1 D. N... 100644 000000 000000 h h sub/gone.rs\0\
u UU N... 1 2 3 4 h1 h2 h3 sub/both.rs\0\
? sub/untracked.md\0";
        let (branch, map) = parse_status(out, "sub/");
        assert_eq!(branch.as_deref(), Some("main"));
        assert_eq!(map.get("new file.txt").map(String::as_str), Some("A"));
        assert_eq!(map.get("gone.rs").map(String::as_str), Some("D"));
        assert_eq!(map.get("both.rs").map(String::as_str), Some("C"));
        assert_eq!(map.get("untracked.md").map(String::as_str), Some("U"));
        assert!(!map.contains_key("src/a.rs"), "outside the folder");
    }

    #[test]
    fn lists_a_repo_with_ignores_and_status() {
        let dir = std::env::temp_dir().join(format!("nightd-files-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("src")).unwrap();
        std::fs::create_dir_all(dir.join("target")).unwrap();
        std::fs::write(dir.join(".gitignore"), "target/\n").unwrap();
        std::fs::write(dir.join("src/main.rs"), "fn main() {}\n").unwrap();
        std::fs::write(dir.join("target/junk"), "x").unwrap();
        let git = |args: &[&str]| assert!(Command::new("git").arg("-C").arg(&dir).args(args).output().unwrap().status.success());
        git(&["init", "-q", "-b", "trunk"]);
        git(&["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x"]);
        let l = list(&dir);
        assert_eq!(l.branch.as_deref(), Some("trunk"));
        let paths: Vec<_> = l.files.iter().map(|f| (f.path.as_str(), f.dir, f.status.as_deref())).collect();
        assert_eq!(paths, vec![(".gitignore", false, Some("U")), ("src", true, None), ("src/main.rs", false, Some("U"))]);
        let gi = gitignore(&dir);
        assert!(!matters(&dir, &[], &gi, &[dir.join("target/junk"), dir.join(".git/objects/ab")]));
        assert!(matters(&dir, &[], &gi, &[dir.join(".git/HEAD")]));
        let repo = [PathBuf::from("/r/.git"), PathBuf::from("/r/.git/worktrees/w")];  // a linked worktree's
        assert!(matters(&dir, &repo, &gi, &["/r/.git/worktrees/w/HEAD".into()]) && matters(&dir, &repo, &gi, &["/r/.git/refs/heads/x".into()]));
        assert!(!matters(&dir, &repo, &gi, &["/r/.git/objects/ab/cd".into()]));
        assert!(matters(&dir, &[], &gi, &[dir.join("src/new.rs")]));

        git(&["add", "-A"]);
        git(&["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "y"]);
        std::fs::remove_dir_all(dir.join("src")).unwrap();
        let l = list(&dir);
        let paths: Vec<_> = l.files.iter().map(|f| (f.path.as_str(), f.dir, f.status.as_deref())).collect();
        assert_eq!(paths, vec![(".gitignore", false, None), ("src", true, None), ("src/main.rs", false, Some("D"))]);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
