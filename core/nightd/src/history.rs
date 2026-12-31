// SPDX-License-Identifier: Apache-2.0
//! A repository's past, for History: its commits on every branch, and what each one changed. Read only, through `git`.

use std::hash::{Hash, Hasher};
use std::io::Read;
use std::path::Path;
use std::process::{Command, Stdio};

use night_proto::{ChangedFile, Commit, GitRef, RefKind};

use crate::files;

/// Commits a `Logged` holds, and its bytes: it travels in one frame (1 MiB).
/// ponytail: the latest 2,000 in one go; ask for older ones by page if people scroll to the end. `--date-order` reads every
/// commit first when the repository has no commit-graph: 0.4 s for 55,000 of them.
const MAX_COMMITS: usize = 2000;
const MAX_BYTES: usize = 700_000;
const MAX_FILES: usize = 1000;
const MAX_BODY: usize = 20_000;
/// What's read of one file's diff: more than is ever shown, less than a huge file would take.
const MAX_DIFF: u64 = 4 << 20;

pub struct Log {
    pub tips: String,
    /// None: nothing moved since the tips asked with.
    pub commits: Option<Vec<Commit>>,
    pub more: bool,
    /// The repository's page on GitHub.
    pub github: Option<String>,
}

pub struct Detail {
    pub body: String,
    pub files: Vec<ChangedFile>,
    pub truncated: bool,
}

/// Runs git, with what a person's settings could add to its output off. It never goes to the network, which a partial
/// clone's git otherwise does for a file it doesn't have.
fn command(root: &Path, args: &[&str]) -> Command {
    let mut c = Command::new("git");
    c.args(["-c", "log.showSignature=false", "-c", "log.showRoot=true", "-c", "core.quotepath=off", "-C"]).arg(root).args(args)
        .env("GIT_OPTIONAL_LOCKS", "0").env("GIT_NO_LAZY_FETCH", "1");
    c
}

fn git(root: &Path, args: &[&str]) -> Result<Vec<u8>, String> {
    let out = command(root, args).output().map_err(|e| e.to_string())?;
    if out.status.success() { Ok(out.stdout) } else { Err(String::from_utf8_lossy(&out.stderr).lines().next().unwrap_or("git failed").to_string()) }
}

/// A full hash and nothing else, so it can't be an option or another way to name a commit.
fn is_hash(s: &str) -> bool {
    matches!(s.len(), 40 | 64) && s.bytes().all(|b| b.is_ascii_hexdigit())
}

fn cut(s: &str, max: usize) -> String {
    s.chars().take(max).collect()
}

/// The GitHub page a repository's remotes point at: the one a fork came from first, as that's where its pull requests are.
/// Made from the owner and name alone, as a remote's address can hold a password.
fn github(remotes: &str) -> Option<String> {
    let found: Vec<_> = remotes.lines().filter_map(|l| {
        let mut words = l.split_whitespace();
        let (name, url) = (words.next()?, words.next()?);
        // `https://…`, `ssh://…`, or ssh's short `git@github.com:owner/name`.
        let (host, path) = match url.split_once("://") {
            Some((_, rest)) => rest.split_once('/')?,
            None => url.split_once(':')?,
        };
        let host = host.rsplit('@').next()?.split(':').next()?.to_ascii_lowercase();
        // `github.com-work`: how people name a second account in their ssh settings.
        if !matches!(host.as_str(), "github.com" | "www.github.com" | "ssh.github.com") && !host.strip_prefix("github.com-").is_some_and(|account| !account.contains('.')) {
            return None;
        }
        let path = path.trim_matches('/');
        let (owner, repo) = path.strip_suffix(".git").unwrap_or(path).split_once('/')?;
        let plain = |s: &str| !s.is_empty() && !s.starts_with("..") && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b));
        (plain(owner) && plain(repo)).then(|| (name, format!("https://github.com/{owner}/{repo}")))
    }).collect();
    ["upstream", "origin"].iter().find_map(|n| found.iter().find(|f| f.0 == *n)).or(found.first()).map(|f| f.1.clone())
}

/// Blocking: the repository's page on GitHub, if a remote points there.
pub fn page(root: &Path) -> Option<String> {
    git(root, &["remote", "-v"]).ok().and_then(|r| github(&String::from_utf8_lossy(&r)))
}

/// Blocking: every branch's and tag's commits, latest first, children before their parents.
pub fn log(root: &Path, known: Option<&str>) -> Result<Log, String> {
    if git(root, &["rev-parse", "--git-dir"]).is_err() {
        return Err("This folder isn’t a git repository.".into());
    }
    // None on a branch without a commit yet; the others can still have theirs.
    let head = git(root, &["rev-parse", "--verify", "-q", "HEAD"]).ok();
    let mut h = std::hash::DefaultHasher::new();
    let github = page(root);
    (&head, &github, git(root, &["for-each-ref", "--format=%(HEAD)%(objectname) %(refname)"])?).hash(&mut h);
    let tips = format!("{:016x}", h.finish());
    if known == Some(&tips) {
        return Ok(Log { tips, commits: None, more: false, github });
    }
    let count = format!("--max-count={}", MAX_COMMITS + 1);
    // Not --all: that has the stash too, which looks like merges nobody made.
    let mut args = vec!["log", "-z", "--date-order", "--no-color", "--decorate=full", &count, "--format=%H%x1f%P%x1f%an%x1f%ct%x1f%D%x1f%s", "--branches", "--tags", "--remotes"];
    args.extend(head.is_some().then_some("HEAD"));
    args.push("--");
    // With nothing to start from at all, git takes HEAD, and fails.
    let out = git(root, &args).or_else(|e| if head.is_none() { Ok(vec![]) } else { Err(e) })?;
    let mut commits = Vec::new();
    let (mut bytes, mut more) = (0, false);
    for record in String::from_utf8_lossy(&out).split('\0').filter(|r| !r.is_empty()) {
        let f: Vec<&str> = record.splitn(6, '\x1f').collect();
        let [hash, parents, author, at, refs, subject] = f[..] else { continue };
        let c = Commit {
            hash: hash.into(),
            parents: parents.split_whitespace().map(String::from).collect(),
            subject: cut(subject, 200),
            author: cut(author, 60),
            at: at.parse().unwrap_or(0),
            refs: refs.split(", ").filter_map(parse_ref).take(20).collect(),
        };
        bytes += serde_json::to_string(&c).map_or(0, |j| j.len()) + 1;
        if commits.len() == MAX_COMMITS || bytes > MAX_BYTES {
            more = true;
            break;
        }
        commits.push(c);
    }
    if commits.is_empty() {
        return Err("No commits yet.".into());
    }
    Ok(Log { tips, commits: Some(commits), more, github })
}

/// One of `%D`'s names: `HEAD -> refs/heads/main`, `tag: refs/tags/v1`, `refs/remotes/origin/main`, or a lone `HEAD`.
fn parse_ref(s: &str) -> Option<GitRef> {
    let (s, head) = s.strip_prefix("HEAD -> ").map_or((s, s == "HEAD"), |s| (s, true));
    let s = s.strip_prefix("tag: ").unwrap_or(s);
    let (name, kind) = if let Some(n) = s.strip_prefix("refs/heads/") {
        (n, RefKind::Branch)
    } else if let Some(n) = s.strip_prefix("refs/remotes/") {
        (n, RefKind::Remote)
    } else if let Some(n) = s.strip_prefix("refs/tags/") {
        (n, RefKind::Tag)
    } else if head {
        (s, RefKind::Branch)
    } else {
        return None;
    };
    // `origin/HEAD` only says which branch is the default.
    (!(kind == RefKind::Remote && name.ends_with("/HEAD"))).then(|| GitRef { name: cut(name, 100), kind, head })
}

/// As `git show` compares a commit: a merge with its first parent, so it shows what the merge brought in.
const SHOW: [&str; 8] = ["show", "--no-relative", "--diff-merges=first-parent", "--no-color", "--no-ext-diff", "--no-textconv", "--submodule=short", "-M"];

/// Blocking: a commit's message and files.
pub fn commit(root: &Path, hash: &str) -> Result<Detail, String> {
    if !is_hash(hash) {
        return Err(format!("not a commit: {hash}"));
    }
    let body = String::from_utf8_lossy(&git(root, &["show", "-s", "--no-color", "--format=%b", hash, "--"])?).trim().to_string();
    let (files, truncated) = parse_numstat(&git(root, &[&SHOW[..], &["--format=", "--numstat", "-z", hash, "--"]].concat())?);
    Ok(Detail { body: cut(&body, MAX_BODY), files, truncated })
}

/// `added\tremoved\tpath\0`, or for a file it moved `added\tremoved\t\0old\0new\0`; a binary file's counts are `-`.
fn parse_numstat(out: &[u8]) -> (Vec<ChangedFile>, bool) {
    let text = String::from_utf8_lossy(out);
    let mut parts = text.split('\0');
    let mut files = Vec::new();
    let mut bytes = 0;
    while let Some(p) = parts.next() {
        let f: Vec<&str> = p.trim_start_matches('\n').splitn(3, '\t').collect();
        let [added, removed, path] = f[..] else { continue };
        let (old, path) = if path.is_empty() { (parts.next().map(String::from), parts.next().unwrap_or("")) } else { (None, path) };
        let file = ChangedFile { path: path.into(), old, added: added.parse().ok(), removed: removed.parse().ok() };
        bytes += serde_json::to_string(&file).map_or(0, |j| j.len()) + 1;
        if files.len() == MAX_FILES || bytes > MAX_BYTES {
            return (files, true);
        }
        files.push(file);
    }
    (files, false)
}

/// Blocking: what a commit changed in `path` (`old`: where it was before), both from the repository's top.
pub fn diff(root: &Path, hash: &str, path: &str, old: Option<&str>) -> Result<(Vec<String>, bool), String> {
    if !is_hash(hash) {
        return Err(format!("not a commit: {hash}"));
    }
    // From the top, as the folder may be inside the repository; literal, as a name can look like a pattern.
    let spec = |p: &str| format!(":(top,literal){p}");
    let (path, old) = (spec(path), old.map(spec));
    let mut args = [&SHOW[..], &["--format=", hash, "--", &path]].concat();
    args.extend(old.as_deref());
    let mut child = command(root, &args).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().map_err(|e| e.to_string())?;
    let mut out = Vec::new();
    let read = child.stdout.take().unwrap().take(MAX_DIFF).read_to_end(&mut out);
    let cut = out.len() as u64 == MAX_DIFF;
    if cut {
        let _ = child.kill();
    }
    let status = child.wait().map_err(|e| e.to_string())?;
    read.map_err(|e| e.to_string())?;
    if !cut && !status.success() {
        return Err("git couldn’t show it".into());
    }
    let (lines, truncated) = files::hunks(&out);
    Ok((lines, truncated || cut))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_names_and_counts_as_git_writes_them() {
        let refs: Vec<_> = "HEAD -> refs/heads/main, tag: refs/tags/v1, refs/remotes/origin/main, refs/remotes/origin/HEAD".split(", ").filter_map(parse_ref).collect();
        let names: Vec<_> = refs.iter().map(|r| (r.name.as_str(), r.kind, r.head)).collect();
        assert_eq!(names, vec![("main", RefKind::Branch, true), ("v1", RefKind::Tag, false), ("origin/main", RefKind::Remote, false)]);
        assert!(parse_ref("HEAD").unwrap().head && parse_ref("").is_none());

        let (files, _) = parse_numstat(b"3\t1\ta b.rs\0-\t-\tlogo.png\x000\t0\t\0old.rs\0new.rs\0");
        assert_eq!(files[0], ChangedFile { path: "a b.rs".into(), old: None, added: Some(3), removed: Some(1) });
        assert_eq!((files[1].added, files[2].old.as_deref(), files[2].path.as_str()), (None, Some("old.rs"), "new.rs"));
        assert!(!is_hash("--output=/tmp/x") && !is_hash("HEAD") && is_hash(&"a".repeat(40)));
    }

    #[test]
    fn finds_the_github_page_and_never_a_password() {
        let page = |url: &str| github(&format!("origin\t{url} (fetch)\norigin\t{url} (push)"));
        for url in ["git@github.com:o/r.git", "https://github.com/o/r", "https://me:secret@github.com/o/r.git/", "ssh://git@ssh.github.com:443/o/r.git", "git@github.com-work:o/r.git", "https://GitHub.com/o/r.git"] {
            assert_eq!(page(url).as_deref(), Some("https://github.com/o/r"), "{url}");
        }
        for url in ["git@gitlab.com:o/r.git", "https://github.com.evil.com/o/r", "https://github.com-mirror.corp.com/o/r", "https://evil.com/github.com/o/r", "/Users/me/github.com/o/r", "https://github.com/o", "https://github.com/o/r/x", "https://github.com/../r"] {
            assert_eq!(page(url), None, "{url}");
        }
        let fork = "mine\tgit@github.com:me/r (fetch)\norigin\tgit@github.com:me/r (fetch)\nupstream\tgit@github.com:them/r (fetch) [blob:none]";
        assert_eq!(github(fork).as_deref(), Some("https://github.com/them/r"));
    }

    #[test]
    fn reads_a_repository_with_a_merge_from_a_folder_inside_it() {
        let dir = std::env::temp_dir().join(format!("nightd-history-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let sub = dir.join("sub");
        std::fs::create_dir_all(&sub).unwrap();
        let run = |args: &[&str]| {
            let o = Command::new("git").arg("-C").arg(&dir).args(["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]).args(args).output().unwrap();
            assert!(o.status.success(), "{args:?}: {}", String::from_utf8_lossy(&o.stderr));
        };
        assert!(log(&dir, None).is_err_and(|e| e.contains("isn’t a git repository")));
        run(&["init", "-q", "-b", "main"]);
        assert!(log(&dir, None).is_err_and(|e| e == "No commits yet."));
        std::fs::write(dir.join("a.txt"), "one\ntwo\nthree\nfour\n").unwrap();
        run(&["add", "."]);
        run(&["commit", "-qm", "Start"]);
        run(&["switch", "-qc", "side"]);
        run(&["mv", "a.txt", "sub/b [x].txt"]);
        std::fs::write(sub.join("b [x].txt"), "one\ntwo\nthree\n4\n").unwrap();
        run(&["commit", "-qam", "Move it\n\nBecause."]);
        run(&["switch", "-q", "main"]);
        run(&["commit", "-q", "--allow-empty", "-m", "Meanwhile"]);
        run(&["merge", "-q", "--no-ff", "side", "-m", "Merge side"]);
        run(&["tag", "v1"]);
        std::fs::write(dir.join("later.txt"), "x").unwrap();
        run(&["stash", "-qu"]);

        let l = log(&sub, None).unwrap();
        let commits = l.commits.unwrap();
        assert_eq!(commits.len(), 4, "no stash");
        assert_eq!((commits[0].subject.as_str(), commits[0].parents.len(), commits[0].refs.len()), ("Merge side", 2, 2));
        assert!(commits[3].parents.is_empty() && !l.more);
        assert!(log(&sub, Some(&l.tips)).unwrap().commits.is_none(), "nothing moved");
        run(&["branch", "another"]);
        let l = log(&sub, Some(&l.tips)).unwrap();
        assert!(l.commits.is_some() && l.github.is_none(), "a new branch");
        run(&["remote", "add", "origin", "git@github.com:o/r.git"]);
        let l = log(&sub, Some(&l.tips)).unwrap();
        assert!(l.commits.is_some() && l.github.as_deref() == Some("https://github.com/o/r"), "a new remote");

        // The merge shows what it brought in: the move, with one line changed.
        let merge = commit(&sub, &commits[0].hash).unwrap();
        assert_eq!(merge.files, vec![ChangedFile { path: "sub/b [x].txt".into(), old: Some("a.txt".into()), added: Some(1), removed: Some(1) }]);
        let (lines, _) = diff(&sub, &commits[0].hash, "sub/b [x].txt", Some("a.txt")).unwrap();
        assert!(lines.contains(&"-four".into()) && lines.contains(&"+4".into()) && !lines.contains(&"+one".into()), "{lines:?}");
        let side = commits.iter().find(|c| c.subject == "Move it").unwrap();
        assert_eq!(commit(&sub, &side.hash).unwrap().body, "Because.");
        // Settings that would change what git says don't: paths from the top, and the first commit against nothing.
        run(&["config", "diff.relative", "true"]);
        run(&["config", "log.showRoot", "false"]);
        assert_eq!(commit(&sub, &commits[0].hash).unwrap().files, merge.files);
        assert_eq!(commit(&sub, &commits[3].hash).unwrap().files[0].added, Some(4));
        assert!(commit(&sub, "HEAD").is_err() && diff(&sub, "--output=x", "a.txt", None).is_err());
        // A new branch with nothing on it yet hides none of the others.
        run(&["switch", "-q", "--orphan", "blank"]);
        assert_eq!(log(&dir, None).unwrap().commits.unwrap().len(), 4);
        // A file turned into a link: git shows two diffs, and only their lines are lines.
        std::fs::write(dir.join("f"), "text\n").unwrap();
        run(&["add", "f"]);
        run(&["commit", "-qm", "File"]);
        std::fs::remove_file(dir.join("f")).unwrap();
        std::os::unix::fs::symlink("elsewhere", dir.join("f")).unwrap();
        run(&["commit", "-qam", "Link"]);
        let link = log(&dir, None).unwrap().commits.unwrap().into_iter().find(|c| c.subject == "Link").unwrap();
        let (lines, _) = diff(&dir, &link.hash, "f", None).unwrap();
        assert!(lines.contains(&"-text".into()) && lines.contains(&"+elsewhere".into()) && !lines.iter().any(|l| l.starts_with("---") || l.starts_with("+++")), "{lines:?}");
        std::fs::remove_dir_all(dir).unwrap();
    }
}
