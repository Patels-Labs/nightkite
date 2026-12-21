#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Writes a release's notes from the PRs merged since the previous release, so nobody has to.

    release-notes/write.py 0.6.0            prints the notes (Markdown) for v0.6.0
    release-notes/write.py --release-pr     on release-please's release PR branch: writes release-notes/<version>.md and
                                            commits it, unless notes for that version are already on main
    release-notes/write.py --self-test      checks the rules below

The rules: every commit since the last v* tag is one line, sorted by its Conventional Commit type: feat → New,
perf → Improved, fix → Fixed. Chores, CI, docs, refactors, builds and tests are left out. A line is the commit's
subject, cleaned into a sentence. A PR can write one line for all its commits instead, with `Release note: <text>`
in its description (Markdown, e.g. `**A cleaner toast.** It springs in.`), or leave them out with
`Release note: none`. Each line links the PR it came from.

Under them: everyone who committed to the release, linked to their GitHub, with first-time contributors (no
commits before the previous release) given a section of their own. Bots are left out.

Needs git history with tags, and `gh` (logged in, or GH_TOKEN set). Python standard library only.
"""
import json, re, subprocess, sys

APP, REPO = "Nightkite", "Patels-Labs/nightkite"
SECTIONS = [("feat", "New"), ("perf", "Improved"), ("fix", "Fixed")]
TYPE = re.compile(r"^(\w+)(\([^)]*\))?!?:\s*(.+)$")
NOTE = re.compile(r"^\s*release note:\s*(.+?)\s*$", re.I | re.M)


def run(*cmd):
    return subprocess.run(cmd, check=True, capture_output=True, text=True).stdout.strip()


def kind(subject):
    """The release section a commit belongs in (feat → New…), or None for one that isn't user-facing."""
    m = TYPE.match(subject)
    return m.group(1) if m and m.group(1) in dict(SECTIONS) else None


def sentence(subject):
    """'feat(settings): settings on NightKit, and more' → 'Settings on NightKit, and more.'"""
    m = TYPE.match(subject)
    text = re.sub(r"\s*\(#\d+\)$", "", (m.group(3) if m else subject).strip()).rstrip(".")   # squash merges end in (#N)
    return text[:1].upper() + text[1:] + "."


def pr_link(n):
    return f" ([#{n}](https://github.com/{REPO}/pull/{n}))" if n else ""


def person(login):
    return f"[@{login}](https://github.com/{login})"


def compose(version, commits, prs=(), contributors=(), first=()):
    """`commits`: (sha, subject, PR number or None) for every non-merge commit in the release, oldest first.
    `prs`: merged PRs with a `Release note:` line (number, title, body): that line replaces the lines of the commits it merged'
    lines, and `Release note: none` drops them. `contributors`: GitHub logins; `first`: those contributing for the first time."""
    groups = {t: [] for t, _ in SECTIONS}
    seen = set()

    def add(t, text, n):
        if t and text and text not in seen:
            seen.add(text)
            groups[t].append(text + pr_link(n))

    covered = set()
    for pr in prs:
        m = NOTE.search(pr.get("body") or "")
        if not m:
            continue
        shas = {c[0] for c in commits if c[2] == pr.get("number")}   # by PR number: a squash merge's sha isn't the PR's
        covered |= shas
        if m.group(1).lower().rstrip(".") != "none":
            types = {kind(c[1]) for c in commits if c[0] in shas} | {kind(pr.get("title", ""))}
            add(next((t for t, _ in SECTIONS if t in types), "feat"), m.group(1), pr.get("number"))
    for sha, subject, n in commits:
        if sha not in covered and not subject.startswith("chore(main): release"):
            add(kind(subject), sentence(subject), n)
    out = [f"# {APP} {version}", ""]
    for t, heading in SECTIONS:
        if groups[t]:
            out += [f"## {heading}", "", *[f"- {s}" for s in groups[t]], ""]
    if len(out) == 2:
        out += ["Small improvements behind the scenes.", ""]
    first = [c for c in contributors if c in set(first)]
    if first:
        out += ["## First-time contributors", "", "Welcome, and thank you!", "", *[f"- {person(c)}" for c in first], ""]
    if contributors:
        out += ["## Contributors", "", ", ".join(person(c) for c in contributors), ""]
    return "\n".join(out)


def api(path):
    return json.loads(run("gh", "api", path))


def history(version):
    """What compose() needs, from git and GitHub: the release's commits (each with the PR that brought it to main),
    the merged PRs that carry a `Release note:` line, the contributors, and which of them are new."""
    tags = run("git", "tag", "--merged", "HEAD", "--sort=-v:refname", "--list", "v*").split()
    prev = next((t for t in tags if t != f"v{version}"), None)
    span = f"{prev}..HEAD" if prev else "HEAD"
    commits = []
    for l in run("git", "log", "--no-merges", "--reverse", "--format=%H %s", span).splitlines():
        sha, subject = l.split(" ", 1)
        pulls = [p for p in api(f"repos/{REPO}/commits/{sha}/pulls") if p.get("merged_at")]
        main = [p for p in pulls if p["base"]["ref"] == "main"] or pulls
        commits.append((sha, subject, min(p["number"] for p in main) if main else None))
    prs = []
    for n in dict.fromkeys(c[2] for c in commits if c[2]):
        pr = json.loads(run("gh", "pr", "view", str(n), "--json", "number,title,body"))
        if NOTE.search(pr.get("body") or ""):
            prs.append({"number": n, "title": pr["title"], "body": pr["body"]})
    contributors, first = [], []
    if prev:  # every commit in the release, merges and chores included: everyone who worked on it
        head = run("git", "rev-parse", "HEAD")
        for c in api(f"repos/{REPO}/compare/{prev}...{head}?per_page=100")["commits"]:
            login = (c.get("author") or {}).get("login")
            if login and not login.endswith("[bot]") and login not in contributors:
                contributors.append(login)
        since = run("git", "log", "-1", "--format=%cI", prev)
        first = [c for c in contributors if not api(f"repos/{REPO}/commits?author={c}&until={since}&per_page=1")]
    return commits, prs, contributors, first


def version_on_branch():
    text = open("Resources/Version.xcconfig").read()
    return re.search(r"MARKETING_VERSION = ([0-9.]+)", text).group(1)


def release_pr():
    """On the release PR's branch: write and commit this version's notes, unless main already has some."""
    version = version_on_branch()
    path = f"release-notes/{version}.md"
    if subprocess.run(["git", "cat-file", "-e", f"origin/main:{path}"], capture_output=True).returncode == 0:
        print(f"{path} is on main already: leaving it")
        return
    with open(path, "w") as f:
        f.write(compose(version, *history(version)))
    run("git", "add", path)
    if run("git", "status", "--porcelain", path):
        run("git", "commit", "-m", f"chore: release notes for {version}")
        run("git", "push")
    print(open(path).read())


def self_test():
    commits = [
        ("a", "feat: Settings on NightKit", 17),
        ("b", "fix(toast): undo works from the toast (#18)", 18),
        ("c", "build: move to an Xcode project", 15),
        ("d", "feat: toast polish", 19), ("e", "fix: toast typo", 19),   # one PR, with its own line
        ("f", "feat: internal flag", 20),                               # a PR that opts out
        ("g", "perf: faster search.", None),                            # pushed straight to main: no PR
        ("h", "chore(main): release 0.6.0", 21),
        ("i", "feat: Settings on NightKit", 22),                        # duplicate subject
        ("j", "Fix a thing without a type", 23),
    ]
    prs = [{"number": 19, "title": "Toast polish", "body": "Release note: **A cleaner toast.** It springs in."},
           {"number": 20, "title": "feat: internal flag", "body": "Some text\nrelease note: None."}]
    got = compose("0.6.0", commits, prs, contributors=["heet", "newcomer"], first=["newcomer"])
    pr = lambda n: f" ([#{n}](https://github.com/Patels-Labs/nightkite/pull/{n}))"
    want = "\n".join([
        "# Nightkite 0.6.0", "",
        "## New", "", "- **A cleaner toast.** It springs in." + pr(19), "- Settings on NightKit." + pr(17), "",
        "## Improved", "", "- Faster search.", "",
        "## Fixed", "", "- Undo works from the toast." + pr(18), "",
        "## First-time contributors", "", "Welcome, and thank you!", "", "- [@newcomer](https://github.com/newcomer)", "",
        "## Contributors", "", "[@heet](https://github.com/heet), [@newcomer](https://github.com/newcomer)", "",
    ])
    assert got == want, f"got:\n{got}\nwant:\n{want}"
    assert compose("0.6.1", [("x", "chore: tidy", 1)]).endswith("Small improvements behind the scenes.\n")
    print("release notes self-test passed")


if __name__ == "__main__":
    arg = sys.argv[1] if len(sys.argv) > 1 else ""
    if arg == "--self-test":
        self_test()
    elif arg == "--release-pr":
        release_pr()
    elif re.fullmatch(r"[0-9.]+", arg):
        print(compose(arg, *history(arg)), end="")
    else:
        sys.exit(__doc__)
