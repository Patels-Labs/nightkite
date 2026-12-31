// SPDX-License-Identifier: Apache-2.0
//! Pull requests, read from GitHub through its own command line tool, `gh`, and the sign-in it already has: Nightkite never
//! sees a token. It only reads, and only when a client asks.

use std::process::Stdio;
use std::time::Duration;

use night_proto::{ChangedFile, CheckState, Checks, GhNeed, Pull, PullCheck, PullComment, PullCommit, PullDetail, PullReply, PullState, Verdict};
use serde_json::Value;

use crate::files;

/// In bytes as JSON spells them, so a `PullRead` fits its frame (1 MiB) whatever it holds.
const MAX_BODY: usize = 200_000;
const MAX_COMMENT: usize = 50_000;
const MAX_COMMENTS: usize = 350_000;
const MAX_THREAD: usize = 150_000;
const MAX_FILE_BYTES: usize = 250_000;
/// GitHub gives a pull request's files by the hundred.
const MAX_FILE_PAGES: usize = 10;
const TIMEOUT: Duration = Duration::from_secs(30);
/// How long a merged one stays in the list.
const RECENT: u64 = 7 * 86400;

/// Why GitHub couldn't be read, to show as it is; with `need`, what would fix it.
#[derive(Debug, Clone, PartialEq)]
pub struct Problem {
    pub need: Option<GhNeed>,
    pub text: String,
}

fn problem(text: &str) -> Problem {
    Problem { need: None, text: text.into() }
}

pub fn missing() -> Problem {
    Problem { need: Some(GhNeed::Install), text: "GitHub’s command line tool, gh, isn’t installed.".into() }
}

/// A repository on github.com, from its page there (as `history::github` makes it).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Repo {
    owner: String,
    name: String,
}

impl Repo {
    pub fn at(page: &str) -> Option<Repo> {
        let (owner, name) = page.strip_prefix("https://github.com/")?.split_once('/')?;
        // Only what GitHub allows in a name: they come from the folder's own settings, and go on a command line.
        if [owner, name].iter().any(|n| n.trim_matches('.').is_empty() || !n.chars().all(|c| c.is_ascii_alphanumeric() || "._-".contains(c))) {
            return None;
        }
        Some(Repo { owner: owner.into(), name: name.into() })
    }

    pub fn page(&self) -> String {
        format!("https://github.com/{}/{}", self.owner, self.name)
    }
}

/// A pull request's files, and the diff of each that GitHub gives one for.
pub struct Files {
    pub list: Vec<ChangedFile>,
    pub truncated: bool,
    patches: Vec<Option<String>>,
}

impl Files {
    pub fn diff(&self, path: &str) -> (Vec<String>, bool) {
        let Some(i) = self.list.iter().position(|f| f.path == path) else { return (vec!["The pull request doesn’t change this file any more.".into()], false) };
        match &self.patches[i] {
            Some(p) => files::hunks(p.as_bytes()),
            None if self.list[i].added.is_none() => (vec!["No text to show: it’s a binary file, or only its permissions changed.".into()], false),
            None => (vec![], self.list[i].added != Some(0) || self.list[i].removed != Some(0)),  // GitHub leaves out one it finds too long
        }
    }
}

/// GitHub's tool. Run by itself; or, when it isn't signed in that way, in the shell agents start in, whose settings may
/// be what signs it in. That one stays between them: what the shell sets isn't read.
#[derive(Debug, Clone)]
pub struct Gh {
    pub path: String,
    pub shell: String,
}

async fn api(gh: &Gh, args: &[&str]) -> Result<Value, Problem> {
    match run(tokio::process::Command::new(&gh.path), args).await {
        Err(p) if p.need == Some(GhNeed::SignIn) => {}
        r => return r,
    }
    let mut shell = tokio::process::Command::new(&gh.shell);
    let words: Vec<String> = [gh.path.as_str(), "api", "--hostname", "github.com"].iter().chain(args).map(|a| crate::chat::acp::shell_quote(a)).collect();
    shell.args(["-l", "-i", "-c", &format!("exec {}", words.join(" "))]);
    run(shell, &[]).await
}

/// Runs `gh api` with its own extras (telemetry, looking for updates, asking questions) off. Without `args`, `gh` has them already.
async fn run(mut gh: tokio::process::Command, args: &[&str]) -> Result<Value, Problem> {
    if !args.is_empty() {
        gh.args(["api", "--hostname", "github.com"]);
    }
    let out = gh
        .args(args)
        .envs([("GH_TELEMETRY", "0"), ("GH_NO_UPDATE_NOTIFIER", "1"), ("GH_NO_EXTENSION_UPDATE_NOTIFIER", "1"), ("GH_PROMPT_DISABLED", "1"), ("GH_PAGER", "cat"), ("NO_COLOR", "1")])
        .env_remove("GH_DEBUG")
        .current_dir("/")
        .stdin(Stdio::null())
        .kill_on_drop(true)
        .output();
    let out = match tokio::time::timeout(TIMEOUT, out).await {
        Err(_) => return Err(problem("GitHub took too long to answer.")),
        Ok(Err(e)) if e.kind() == std::io::ErrorKind::NotFound => return Err(missing()),
        Ok(Err(e)) => return Err(problem(&e.to_string())),
        Ok(Ok(o)) => o,
    };
    // On the last line: a shell can have printed something of its own first.
    let answer = out.stdout.trim_ascii().rsplit(|b| *b == b'\n').next().and_then(|l| serde_json::from_slice::<Value>(l).ok());
    // GraphQL can answer and complain at once, about a part you may not see. Whoever asked looks for what they need.
    if let Some(a) = answer && (out.status.success() || a["data"]["repository"].is_object()) {
        return Ok(a);
    }
    Err(explain(out.status.code(), &String::from_utf8_lossy(&out.stderr)))
}

fn partial() -> Problem {
    problem("GitHub didn’t answer in full. Try again in a moment.")
}

fn explain(code: Option<i32>, stderr: &str) -> Problem {
    if code == Some(4) || stderr.contains("HTTP 401") {
        return Problem { need: Some(GhNeed::SignIn), text: "gh isn’t signed in to GitHub.".into() };
    }
    let line = stderr.lines().find(|l| !l.trim().is_empty()).unwrap_or("").trim().trim_start_matches("gh: ");
    if line.starts_with("error connecting to") || ["dial tcp", "net/http", "i/o timeout", "connection reset"].iter().any(|e| line.contains(e)) {
        return problem("Couldn’t reach GitHub. Check your internet connection.");
    }
    if line.contains("rate limit") {
        return problem("You’ve asked GitHub as much as it allows for now. It starts over within the hour.");
    }
    if line.starts_with("Could not resolve to a Repository") {
        return problem("GitHub doesn’t show you this repository. It may be private to another account, or gone.");
    }
    if line.starts_with("Could not resolve to a PullRequest") {
        return problem("There’s no pull request with this number.");
    }
    problem(if line.is_empty() { "gh couldn’t read it, and didn’t say why." } else { line })
}

const ROW: &str = "fragment P on PullRequest{number title state isDraft isCrossRepository updatedAt mergedAt additions deletions headRefName baseRefName mergeable reviewDecision \
author{login} mergedBy{login} headRepositoryOwner{login} \
latest:commits(last:1){nodes{commit{statusCheckRollup{contexts(first:1){checkRunCountsByState{state count} statusContextCountsByState{state count}}}}}}}";

/// The searches find yours, and those that ask for you or a team of yours, however long ago they last changed. Only so many
/// of the rest: GitHub takes some 60 ms over each.
const LIST: &str = "query($owner:String!,$name:String!,$mine:String!,$asked:String!){viewer{login} repository(owner:$owner,name:$name){\
open:pullRequests(states:OPEN,first:30,orderBy:{field:UPDATED_AT,direction:DESC}){totalCount nodes{...P}} \
merged:pullRequests(states:MERGED,first:10,orderBy:{field:UPDATED_AT,direction:DESC}){nodes{...P}}} \
mine:search(type:ISSUE,first:50,query:$mine){nodes{...P}} asked:search(type:ISSUE,first:50,query:$asked){nodes{...P}}}";

const ONE: &str = "query($owner:String!,$name:String!,$number:Int!){viewer{login} repository(owner:$owner,name:$name){pullRequest(number:$number){...P \
headRefOid createdAt body \
commits(last:100){totalCount nodes{commit{oid messageHeadline committedDate author{name user{login}}}}} \
comments(last:50){totalCount nodes{author{login} createdAt body isMinimized}} \
reviews(last:50){totalCount nodes{author{login} submittedAt state body isMinimized}} \
reviewThreads(last:50){totalCount nodes{isResolved isOutdated path line originalLine diffSide comments(first:30){totalCount nodes{author{login} createdAt body isMinimized}}}} \
head:commits(last:1){nodes{commit{statusCheckRollup{contexts(first:100){nodes{__typename \
... on CheckRun{name status conclusion startedAt completedAt detailsUrl title checkSuite{workflowRun{workflow{name}}}} \
... on StatusContext{context state description targetUrl}}}}}}}}}}";

pub struct List {
    pub me: String,
    pub open: u32,
    pub pulls: Vec<Pull>,
}

pub async fn list(gh: &Gh, repo: &Repo, now: u64) -> Result<List, Problem> {
    let Repo { owner, name } = repo;
    let find = |who: &str| format!("repo:{owner}/{name} is:pr is:open {who}:@me");
    // -f, not -F: that one turns `true` or `12` into something other than a name, and `@x` into a file's contents.
    let a = api(gh, &["graphql", "-f", &format!("owner={owner}"), "-f", &format!("name={name}"), "-f", &format!("mine={}", find("author")), "-f", &format!("asked={}", find("review-requested")),
                      "-f", &format!("query={LIST} {ROW}")]).await?;
    read_list(&a, now).ok_or_else(partial)
}

/// None if a part is missing, which would read as there being none.
fn read_list(a: &Value, now: u64) -> Option<List> {
    let d = &a["data"];
    if [&d["asked"], &d["mine"], &d["repository"]["open"], &d["repository"]["merged"]].iter().any(|n| !n["nodes"].is_array()) {
        return None;
    }
    let mut pulls: Vec<Pull> = Vec::new();
    for (nodes, asked) in [(&d["asked"], true), (&d["mine"], false), (&d["repository"]["open"], false), (&d["repository"]["merged"], false)] {
        for p in each(&nodes["nodes"]).filter_map(|p| row(p, asked)) {
            if !pulls.iter().any(|q| q.number == p.number) && (p.state != PullState::Merged || p.at + RECENT > now) {
                pulls.push(p);
            }
        }
    }
    pulls.sort_by_key(|p| std::cmp::Reverse((p.at, p.number)));
    Some(List { me: text(&d["viewer"]["login"]), open: num(&d["repository"]["open"]["totalCount"]), pulls })
}

/// A pull request without its files, which `files` reads: `number` can't be one of an issue's.
pub async fn read(gh: &Gh, repo: &Repo, number: u32) -> Result<(String, PullDetail), Problem> {
    let Repo { owner, name } = repo;
    let a = api(gh, &["graphql", "-f", &format!("owner={owner}"), "-f", &format!("name={name}"), "-F", &format!("number={number}"), "-f", &format!("query={ONE} {ROW}")]).await?;
    let d = detail(&a["data"]["repository"]["pullRequest"]).ok_or_else(|| match each(&a["errors"]).any(|e| e["type"] == "NOT_FOUND") {
        true => explain(None, "Could not resolve to a PullRequest"),
        false => partial(),
    })?;
    Ok((text(&a["data"]["viewer"]["login"]), d))
}

/// Its latest commit.
pub async fn head(gh: &Gh, repo: &Repo, number: u32) -> Result<String, Problem> {
    Ok(text(&api(gh, &[&format!("repos/{}/{}/pulls/{number}", repo.owner, repo.name)]).await?["head"]["sha"]))
}

/// Every file it changes, with their diffs.
pub async fn files(gh: &Gh, repo: &Repo, number: u32) -> Result<Files, Problem> {
    let mut f = Files { list: vec![], truncated: false, patches: vec![] };
    let mut bytes = 0;
    for page in 1..=MAX_FILE_PAGES {
        let a = api(gh, &[&format!("repos/{}/{}/pulls/{number}/files?per_page=100&page={page}", repo.owner, repo.name)]).await?;
        let n = a.as_array().map_or(0, Vec::len);
        for (file, patch) in each(&a).map(file) {
            bytes += serde_json::to_string(&file).map_or(0, |j| j.len()) + 1;
            if bytes > MAX_FILE_BYTES {
                f.truncated = true;
                return Ok(f);
            }
            f.list.push(file);
            f.patches.push(patch);
        }
        if n < 100 {
            return Ok(f);
        }
    }
    f.truncated = true;
    Ok(f)
}

fn file(v: &Value) -> (ChangedFile, Option<String>) {
    let patch = v["patch"].as_str().map(String::from);
    let (added, removed) = (num(&v["additions"]), num(&v["deletions"]));
    let old = v["previous_filename"].as_str().map(String::from);
    // It doesn't say what's binary: that's a file with no diff and no lines, which wasn't only moved and isn't empty.
    let empty = v["sha"] == "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391";
    let binary = patch.is_none() && added + removed == 0 && old.is_none() && !empty;
    (ChangedFile { path: text(&v["filename"]), old, added: (!binary).then_some(added), removed: (!binary).then_some(removed) }, patch)
}

fn row(p: &Value, asked: bool) -> Option<Pull> {
    let number = p["number"].as_u64()? as u32;
    let state = match p["state"].as_str()? {
        "MERGED" => PullState::Merged,
        "CLOSED" => PullState::Closed,
        _ if p["isDraft"] == true => PullState::Draft,
        _ => PullState::Open,
    };
    let fork = p["isCrossRepository"] == true;
    let head = cut(&text(&p["headRefName"]), 300);
    let at = if state == PullState::Merged { &p["mergedAt"] } else { &p["updatedAt"] };
    Some(Pull {
        number,
        title: cut(&text(&p["title"]), 1000),
        author: login(&p["author"]),
        head: if fork { format!("{}:{head}", login(&p["headRepositoryOwner"])) } else { head },
        base: cut(&text(&p["baseRefName"]), 300),
        state,
        fork,
        at: unix(at).unwrap_or(0),
        added: num(&p["additions"]),
        removed: num(&p["deletions"]),
        checks: counts(&p["latest"]["nodes"][0]["commit"]["statusCheckRollup"]["contexts"]),
        verdict: match p["reviewDecision"].as_str() {
            Some("APPROVED") => Some(Verdict::Approved),
            Some("CHANGES_REQUESTED") => Some(Verdict::Changes),
            _ => None,
        },
        conflicts: p["mergeable"] == "CONFLICTING",
        merger: p["mergedBy"]["login"].as_str().map(String::from),
        asked,
    })
}

fn check_state(s: &str) -> CheckState {
    match s {
        "SUCCESS" => CheckState::Passed,
        "NEUTRAL" | "SKIPPED" | "STALE" => CheckState::Skipped,
        "FAILURE" | "ERROR" | "TIMED_OUT" | "CANCELLED" | "ACTION_REQUIRED" | "STARTUP_FAILURE" => CheckState::Failed,
        _ => CheckState::Running,
    }
}

/// How many checks passed, failed and run. `COMPLETED` is counted under how it ended.
fn counts(contexts: &Value) -> Option<Checks> {
    let mut c = Checks { passed: 0, failed: 0, running: 0 };
    for s in each(&contexts["checkRunCountsByState"]).chain(each(&contexts["statusContextCountsByState"])).filter(|s| s["state"] != "COMPLETED") {
        match check_state(s["state"].as_str().unwrap_or("")) {
            CheckState::Passed => c.passed += num(&s["count"]),
            CheckState::Failed => c.failed += num(&s["count"]),
            CheckState::Running => c.running += num(&s["count"]),
            CheckState::Skipped => {}
        }
    }
    (c.passed + c.failed + c.running > 0).then_some(c)
}

fn detail(p: &Value) -> Option<PullDetail> {
    let pull = row(p, false)?;
    let log = each(&p["commits"]["nodes"]).map(|n| &n["commit"]).map(|c| PullCommit {
        hash: text(&c["oid"]),
        subject: cut(&text(&c["messageHeadline"]), 300),
        author: c["author"]["user"]["login"].as_str().or(c["author"]["name"].as_str()).map_or_else(String::new, |a| cut(a, 60)),
        at: unix(&c["committedDate"]).unwrap_or(0),
    }).collect();
    let mut checks: Vec<PullCheck> = each(&p["head"]["nodes"][0]["commit"]["statusCheckRollup"]["contexts"]["nodes"]).map(check).collect();
    checks.sort_by_key(|c| c.state);

    let mut comments: Vec<PullComment> = Vec::new();
    // One hidden as spam or off topic stays hidden.
    comments.extend(each(&p["comments"]["nodes"]).filter(|c| c["isMinimized"] != true).map(|c| comment(c, &c["createdAt"])));
    // A review with neither words nor a verdict only holds the threads, which come next; a pending one isn't posted.
    comments.extend(each(&p["reviews"]["nodes"]).filter(|r| r["state"] != "PENDING" && r["isMinimized"] != true).filter_map(|r| {
        let verdict = match r["state"].as_str() {
            Some("APPROVED") => Some(Verdict::Approved),
            Some("CHANGES_REQUESTED") => Some(Verdict::Changes),
            _ => None,
        };
        let c = PullComment { verdict, ..comment(r, &r["submittedAt"]) };
        (verdict.is_some() || !c.body.trim().is_empty()).then_some(c)
    }));
    comments.extend(each(&p["reviewThreads"]["nodes"]).filter_map(|t| {
        let mut said = each(&t["comments"]["nodes"]).filter(|c| c["isMinimized"] != true);
        let first = said.next()?;
        let mut replies: Vec<PullReply> = said.map(|c| PullReply { author: login(&c["author"]), at: unix(&c["createdAt"]).unwrap_or(0), body: cut(&text(&c["body"]), MAX_COMMENT) }).collect();
        let mut bytes = 0;
        let fit = replies.iter().take_while(|r| {
            bytes += serde_json::to_string(r).map_or(0, |j| j.len()) + 1;
            bytes <= MAX_THREAD
        }).count();
        let more = num(&t["comments"]["totalCount"]).saturating_sub(each(&t["comments"]["nodes"]).count() as u32) + (replies.len() - fit) as u32;
        replies.truncate(fit);
        Some(PullComment {
            path: t["path"].as_str().map(String::from),
            line: t["line"].as_u64().or(t["originalLine"].as_u64()).map(|n| n as u32),
            old: t["diffSide"] == "LEFT",
            outdated: t["isOutdated"] == true,
            resolved: t["isResolved"] == true,
            replies,
            more,
            ..comment(first, &first["createdAt"])
        })
    }));
    comments.sort_by_key(|c| c.at);
    let older = |k: &str| num(&p[k]["totalCount"]).saturating_sub(each(&p[k]["nodes"]).count() as u32);
    let mut earlier = older("comments") + older("reviews") + older("reviewThreads");
    // The latest ones that fit.
    let mut bytes = 0;
    let fit = comments.iter().rev().take_while(|c| {
        bytes += serde_json::to_string(c).map_or(0, |j| j.len()) + 1;
        bytes <= MAX_COMMENTS
    }).count();
    earlier += (comments.len() - fit) as u32;
    comments.drain(..comments.len() - fit);

    Some(PullDetail {
        pull,
        hash: text(&p["headRefOid"]),
        opened: unix(&p["createdAt"]).unwrap_or(0),
        body: cut(&text(&p["body"]), MAX_BODY),
        commits: num(&p["commits"]["totalCount"]),
        log,
        checks,
        comments,
        earlier,
        files: vec![],
        truncated: false,
    })
}

fn comment(c: &Value, at: &Value) -> PullComment {
    PullComment { author: login(&c["author"]), at: unix(at).unwrap_or(0), body: cut(&text(&c["body"]), MAX_COMMENT), verdict: None, path: None, line: None, old: false, outdated: false, resolved: false, replies: vec![], more: 0 }
}

fn check(c: &Value) -> PullCheck {
    let url = |k: &str| c[k].as_str().filter(|u| u.len() < 500 && !u.contains(char::is_control)).map(String::from);
    if c["__typename"] == "StatusContext" {
        return PullCheck { name: cut(&text(&c["context"]), 200), state: check_state(c["state"].as_str().unwrap_or("")), detail: cut(&text(&c["description"]), 200), secs: None, url: url("targetUrl") };
    }
    let name = text(&c["name"]);
    let name = c["checkSuite"]["workflowRun"]["workflow"]["name"].as_str().map_or(name.clone(), |w| format!("{w} / {name}"));
    let state = if c["status"] == "COMPLETED" { check_state(c["conclusion"].as_str().unwrap_or("")) } else { CheckState::Running };
    // A skipped one can end before it starts.
    let secs = unix(&c["startedAt"]).zip(unix(&c["completedAt"])).and_then(|(a, b)| b.checked_sub(a)).filter(|_| state != CheckState::Skipped).map(|s| s as u32);
    PullCheck { name: cut(&name, 200), state, detail: cut(&text(&c["title"]), 200), secs, url: url("detailsUrl") }
}

fn each(v: &Value) -> impl Iterator<Item = &Value> {
    v.as_array().into_iter().flatten().filter(|v| !v.is_null())
}

fn text(v: &Value) -> String {
    v.as_str().unwrap_or("").into()
}

fn num(v: &Value) -> u32 {
    v.as_u64().unwrap_or(0) as u32
}

/// Whoever deleted their account is “ghost”, as GitHub has it.
fn login(v: &Value) -> String {
    v["login"].as_str().unwrap_or("ghost").into()
}

/// The start of `s` that takes at most `max` bytes as JSON spells it.
fn cut(s: &str, max: usize) -> String {
    let mut bytes = 0;
    s.chars().take_while(|c| {
        bytes += match c { '"' | '\\' | '\n' | '\r' | '\t' => 2, c if c.is_control() => 6, c => c.len_utf8() };
        bytes <= max
    }).collect()
}

/// `2026-12-31T06:40:27Z`, as every time of GitHub's is written, in Unix seconds.
fn unix(v: &Value) -> Option<u64> {
    let n: Vec<i64> = v.as_str()?.strip_suffix('Z')?.split(['-', 'T', ':']).map(|n| n.split('.').next().unwrap_or("").parse().ok()).collect::<Option<_>>()?;
    let [y, m, d, h, min, s] = n[..] else { return None };
    // Days since 1970, with the year starting in March so that a leap day is its last.
    let y = if m <= 2 { y - 1 } else { y };
    let days = 365 * y + y / 4 - y / 100 + y / 400 + (153 * ((m + 9) % 12) + 2) / 5 + d - 1 - 719_468;
    u64::try_from(days * 86400 + h * 3600 + min * 60 + s).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn times_are_github_s() {
        for (s, n) in [("1970-01-01T00:00:00Z", 0), ("2000-02-29T12:00:00Z", 951_825_600), ("2024-03-01T00:00:00Z", 1_709_251_200), ("2026-12-31T06:40:27Z", 1_798_699_227)] {
            assert_eq!(unix(&json!(s)), Some(n), "{s}");
        }
        assert!(unix(&json!("soon")).is_none() && unix(&Value::Null).is_none());
    }

    #[test]
    fn a_list_has_each_once_with_who_it_waits_on() {
        let p = |n: u32, at: &str| json!({"number": n, "title": "T", "state": "OPEN", "updatedAt": at, "author": {"login": "a"}, "headRefName": "b", "baseRefName": "main"});
        let mut merged = p(4, "2026-12-30T00:00:00Z");
        merged["state"] = json!("MERGED");
        merged["mergedAt"] = json!("2026-12-29T00:00:00Z");
        let mut old = merged.clone();
        old["number"] = json!(3);
        old["mergedAt"] = json!("2026-11-01T00:00:00Z");
        let mut a = json!({"data": {"viewer": {"login": "me"}, "asked": {"nodes": [p(1, "2025-01-01T00:00:00Z"), {}]}, "mine": {"nodes": []},
                       "repository": {"open": {"totalCount": 70, "nodes": [p(2, "2026-12-31T00:00:00Z"), p(1, "2025-01-01T00:00:00Z")]}, "merged": {"nodes": [merged, old]}}}});
        let l = read_list(&a, 1_798_699_227).unwrap();
        assert_eq!((l.me.as_str(), l.open), ("me", 70));
        assert_eq!(l.pulls.iter().map(|p| (p.number, p.asked)).collect::<Vec<_>>(), vec![(2, false), (4, false), (1, true)]);
        a["data"]["mine"] = Value::Null;
        assert!(read_list(&a, 0).is_none(), "a part GitHub gave up on isn't an empty one");
    }

    #[test]
    fn a_pull_request_is_read_whole_and_fits_its_frame() {
        let said = |who: &str, at: &str, body: &str| json!({"author": {"login": who}, "createdAt": at, "submittedAt": at, "body": body});
        let mut approved = said("c", "2026-12-31T03:00:00Z", "");
        approved["state"] = json!("APPROVED");
        let mut empty = said("c", "2026-12-31T03:00:00Z", "");
        empty["state"] = json!("COMMENTED");
        let mut hidden = said("spam", "2026-12-31T01:00:00Z", "buy");
        hidden["isMinimized"] = json!(true);
        let mut p = json!({
            "number": 9, "title": "T", "state": "OPEN", "isDraft": true, "isCrossRepository": true, "headRefName": "b", "baseRefName": "main", "headRepositoryOwner": {"login": "them"}, "author": null,
            "mergeable": "CONFLICTING", "reviewDecision": "CHANGES_REQUESTED", "headRefOid": "abc", "body": "Why",
            "commits": {"totalCount": 1, "nodes": [{"commit": {"oid": "abc", "messageHeadline": "S", "committedDate": "2026-12-31T00:00:00Z", "author": {"name": "N", "user": null}}}]},
            "comments": {"totalCount": 5, "nodes": [said("a", "2026-12-31T04:00:00Z", "Last"), hidden]},
            "reviews": {"totalCount": 2, "nodes": [approved, empty]},
            "reviewThreads": {"totalCount": 1, "nodes": [{"isResolved": true, "path": "x.rs", "line": null, "originalLine": 7, "isOutdated": true, "diffSide": "LEFT", "comments": {"nodes": [said("b", "2026-12-31T02:00:00Z", "Why?"), said("a", "2026-12-31T05:00:00Z", "So")]}}]},
            "latest": {"nodes": [{"commit": {"statusCheckRollup": {"contexts": {"checkRunCountsByState": [{"state": "COMPLETED", "count": 3}, {"state": "SUCCESS", "count": 2}, {"state": "TIMED_OUT", "count": 1}, {"state": "SKIPPED", "count": 4}], "statusContextCountsByState": [{"state": "EXPECTED", "count": 1}]}}}}]},
            "head": {"nodes": [{"commit": {"statusCheckRollup": {"contexts": {"nodes": [
                {"__typename": "CheckRun", "name": "build", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-12-31T00:00:00Z", "completedAt": "2026-12-31T00:01:05Z", "checkSuite": {"workflowRun": {"workflow": {"name": "ci"}}}},
                {"__typename": "StatusContext", "context": "deploy", "state": "ERROR", "description": "Broke", "targetUrl": "https://x"}]}}}}]},
        });
        let d = detail(&p).unwrap();
        assert_eq!((d.pull.state, d.pull.head.as_str(), d.pull.author.as_str(), d.pull.conflicts, d.pull.verdict), (PullState::Draft, "them:b", "ghost", true, Some(Verdict::Changes)));
        assert_eq!(d.pull.checks, Some(Checks { passed: 2, failed: 1, running: 1 }));
        assert_eq!(d.checks.iter().map(|c| (c.name.as_str(), c.state, c.secs)).collect::<Vec<_>>(), vec![("deploy", CheckState::Failed, None), ("ci / build", CheckState::Passed, Some(65))]);
        assert_eq!(d.comments.iter().map(|c| (c.author.as_str(), c.verdict)).collect::<Vec<_>>(), vec![("b", None), ("c", Some(Verdict::Approved)), ("a", None)]);
        let t = &d.comments[0];
        assert_eq!((t.path.as_deref(), t.line, t.old, t.outdated, t.resolved, t.replies.len()), (Some("x.rs"), Some(7), true, true, true, 1));
        assert_eq!((d.earlier, d.log[0].author.as_str()), (3, "N"));

        // The worst it can be: every part as long as GitHub takes, in letters JSON has to spell out.
        let long = "\u{1}".repeat(65536);
        p["body"] = json!(long);
        p["comments"]["nodes"] = json!((0..50).map(|_| said("a", "2026-12-31T04:00:00Z", &long)).collect::<Vec<_>>());
        p["commits"]["nodes"] = json!((0..100).map(|_| json!({"commit": {"oid": "a".repeat(40), "messageHeadline": long, "author": {"name": long}}})).collect::<Vec<_>>());
        p["head"]["nodes"][0]["commit"]["statusCheckRollup"]["contexts"]["nodes"] = json!((0..100).map(|_| json!({"name": long, "title": long, "detailsUrl": "\"".repeat(499)})).collect::<Vec<_>>());
        let d = detail(&p).unwrap();
        assert!(d.comments.len() < 50 && d.earlier > 40 && !d.comments.is_empty());
        assert!(serde_json::to_string(&d).unwrap().len() + MAX_FILE_BYTES + 5000 < night_proto::MAX_FRAME);

        // One endless thread keeps its start and says what's missing.
        p["comments"] = Value::Null;
        p["reviewThreads"]["nodes"] = json!([{"path": "x", "comments": {"totalCount": 90, "nodes": (0..30).map(|_| said("a", "2026-12-31T04:00:00Z", &long)).collect::<Vec<_>>()}}]);
        let d = detail(&p).unwrap();
        let t = d.comments.iter().find(|c| c.path.is_some()).unwrap();
        assert!(!t.replies.is_empty() && t.replies.len() as u32 + t.more == 89);
    }

    #[test]
    fn a_file_without_a_diff_says_why() {
        let v = json!([
            {"filename": "a.rs", "status": "modified", "additions": 1, "deletions": 1, "patch": "@@ -1 +1 @@\n-a\n+b"},
            {"filename": "logo.png", "status": "added", "additions": 0, "deletions": 0, "sha": "1"},
            {"filename": "empty", "status": "added", "additions": 0, "deletions": 0, "sha": "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391"},
            {"filename": "new", "previous_filename": "old", "status": "renamed", "additions": 0, "deletions": 0, "sha": "2"},
            {"filename": "huge.json", "status": "modified", "additions": 90000, "deletions": 3},
        ]);
        let (list, patches) = each(&v).map(file).unzip();
        let f = Files { list, patches, truncated: false };
        assert_eq!(f.diff("a.rs"), (vec!["@@ -1 +1 @@".into(), "-a".into(), "+b".into()], false));
        assert_eq!((f.diff("logo.png").0[0].starts_with("No text"), f.list[1].added), (true, None));
        assert_eq!((f.diff("empty"), f.diff("new"), f.list[3].old.as_deref()), ((vec![], false), (vec![], false), Some("old")));
        assert_eq!(f.diff("huge.json"), (vec![], true));
    }

    #[test]
    fn says_what_to_do_about_a_failure() {
        assert_eq!(explain(Some(4), "To get started with GitHub CLI, please run:  gh auth login").need, Some(GhNeed::SignIn));
        assert_eq!(explain(Some(1), "gh: Bad credentials (HTTP 401)").need, Some(GhNeed::SignIn));
        assert!(explain(Some(1), "error connecting to api.github.com").text.starts_with("Couldn’t reach GitHub"));
        assert!(explain(Some(1), "Post \"https://api.github.com/graphql\": net/http: TLS handshake timeout").text.starts_with("Couldn’t reach GitHub"));
        assert_eq!(explain(Some(1), "gh: Something else").text, "Something else");
        assert_eq!(Repo::at("https://github.com/o/r"), Some(Repo { owner: "o".into(), name: "r".into() }));
        for bad in ["o/r'; id", "o/$(id)", "o/..", "o/a/b", "/r", "o/r\\'"] {
            assert_eq!(Repo::at(&format!("https://github.com/{bad}")), None, "{bad}");
        }
    }
}
