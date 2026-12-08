//! A folder's files for the Files panel: every path `.gitignore` doesn't hide, each with its git status, plus
//! the branch. Git is read only, through the `git` CLI.
//! ponytail: shells out to git (two calls per listing); gix in-process once Review needs diffs and blobs.

use std::collections::HashMap;
use std::path::Path;
use std::process::Command;

use loom_proto::FileEntry;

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
pub fn matters(root: &Path, ignored: &ignore::gitignore::Gitignore, paths: &[std::path::PathBuf]) -> bool {
    paths.iter().any(|p| {
        let Ok(rel) = p.strip_prefix(root) else { return true };
        let mut parts = rel.components();
        if parts.next().is_some_and(|c| c.as_os_str() == ".git") {
            return matches!(parts.next().map(|c| c.as_os_str().to_string_lossy().into_owned()).as_deref(), Some("HEAD" | "index" | "refs"));
        }
        !ignored.matched_path_or_any_parents(rel, p.is_dir()).is_ignore()
    })
}

pub fn gitignore(root: &Path) -> ignore::gitignore::Gitignore {
    ignore::gitignore::Gitignore::new(root.join(".gitignore")).0
}

/// Blocking: walks the folder and asks git. Run it off the daemon's thread.
pub fn list(root: &Path) -> Listing {
    let (branch, mut status) = git_status(root);
    let mut files = Vec::new();
    let mut truncated = false;
    let mut bytes = 0;
    let walk = ignore::WalkBuilder::new(root)
        .hidden(false) // dotfiles show (.github, .env.example) …
        .filter_entry(|e| e.file_name() != ".git") // … but not the repository itself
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
        files.push(FileEntry { status: if dir { None } else { status.remove(&path) }, path, dir });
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
            files.extend(missing.into_iter().rev().map(|path| FileEntry { path, dir: true, status: None }));
            files.push(FileEntry { path, dir: false, status: Some(status) });
        }
    }
    Listing { branch, files, truncated }
}

/// The branch, and path (relative to `root`) → one-letter status: M, A, D, U (untracked), C (conflict).
fn git_status(root: &Path) -> (Option<String>, HashMap<String, String>) {
    let git = |args: &[&str]| {
        Command::new("git").arg("-C").arg(root).args(args).env("GIT_OPTIONAL_LOCKS", "0").output().ok().filter(|o| o.status.success()).map(|o| o.stdout)
    };
    let Some(out) = git(&["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all", "--no-renames", "--", "."]) else {
        return (None, HashMap::new());
    };
    // Status paths are relative to the repository; the folder may be inside it.
    let prefix = git(&["rev-parse", "--show-prefix"]).map(|p| String::from_utf8_lossy(&p).trim().to_string()).unwrap_or_default();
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
        let dir = std::env::temp_dir().join(format!("loomd-files-{}", std::process::id()));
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
        assert!(!matters(&dir, &gi, &[dir.join("target/junk"), dir.join(".git/objects/ab")]));
        assert!(matters(&dir, &gi, &[dir.join(".git/HEAD")]));
        assert!(matters(&dir, &gi, &[dir.join("src/new.rs")]));

        git(&["add", "-A"]);
        git(&["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "y"]);
        std::fs::remove_dir_all(dir.join("src")).unwrap();
        let l = list(&dir);
        let paths: Vec<_> = l.files.iter().map(|f| (f.path.as_str(), f.dir, f.status.as_deref())).collect();
        assert_eq!(paths, vec![(".gitignore", false, None), ("src", true, None), ("src/main.rs", false, Some("D"))]);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
