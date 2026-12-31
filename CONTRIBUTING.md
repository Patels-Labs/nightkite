# Contributing to Nightkite

Thanks for helping. This is what we expect of a pull request, whether you wrote the code or an agent did. [AGENTS.md](AGENTS.md) has the technical side: setting up, building, testing and how the parts fit together.

Nightkite is three repos, each with its own guide: this one, [NightKit](https://github.com/Patels-Labs/NightKit/blob/main/CONTRIBUTING.md) (the controls and design tokens) and [nightkite-relay](https://github.com/Patels-Labs/nightkite-relay/blob/main/CONTRIBUTING.md) (the relay server).

## Before you start

- **Bugs and small fixes:** go ahead and open a PR. If there's an issue for it, link it.
- **Anything you can see in the app, and any large change:** open [an issue](https://github.com/Patels-Labs/nightkite/issues/new/choose) first. See [Changes to the interface](#changes-to-the-interface).
- **Security problems:** report them privately, as [SECURITY.md](SECURITY.md) says. Never in an issue or a PR.

## Using AI

Use whatever tools you like; Nightkite is an app for running agents. But the PR is yours. You should be able to say what it does and why it's done that way, and answer review questions yourself. We don't expect you to have read every line of the diff. We do expect you to have used the result.

## Test it yourself

**A person has to try the change before the PR is opened.** Passing tests, or an agent saying it works, isn't enough.

- Build the app and use the feature, or reproduce the bug and see that it's gone.
- Try what's around it too: the empty state, a lot of data, cancelling halfway, quitting and reopening.
- Run the checks [AGENTS.md](AGENTS.md#build-and-test) lists for what you changed.
- In the PR, say what you tried and what you couldn't. “Not tested on an iPhone” is useful. Silence isn't.

## Changes to the interface

**A change to the interface has to be discussed before its PR can be approved.** Start with an issue, ideally before you build it: what you're trying to do, and a sketch or screenshot. It saves you from building something we can't take.

The discussion settles two things:

1. **Does it fit?** It should look and behave like the rest of the app, and follow [Glass & Motion](https://github.com/Patels-Labs/glint/blob/main/docs/design-system.md).
2. **Does it belong in NightKit?** A control that another app could use goes there, in a PR of its own that merges first. Something only Nightkite needs stays here, built from NightKit's controls and tokens.

Then try it in the app, in light and dark, with the keyboard, and with Reduce Motion on. Put screenshots in the PR, or a recording if it moves.

## Keep it light

Nightkite stays open all day beside agents that need the machine more than it does. **If you change the interface or Relay, measure what it costs and put the numbers in the PR.**

- Measure a Release build, which `./build.sh` makes. Debug builds are slower and will mislead you.
- Use a hard case: a long chat, a huge repository, several agents working at once.
- **Interface:** check that scrolling and animation don't drop frames. A frame has 8.3 ms on a 120 Hz screen and 16.7 ms on a 60 Hz one. Check too that it uses next to no CPU when nothing is happening.
- **Relay:** check CPU, memory and traffic, both idle and with a busy session on a paired device, and that they settle again after it disconnects.
- Compare before and after, and say which Mac you used.

[The commit graph](https://github.com/Patels-Labs/nightkite/pull/119) is a good example. Its first version, in SwiftUI rows, missed about half its frames in a hard fling through a large repository. Measuring showed that, the list was rebuilt, and the PR has both sets of numbers.

## Commits

- **Use [Conventional Commits](https://www.conventionalcommits.org)**: `feat: …`, `fix: …`, `perf: …`, `refactor: …`, `docs: …`, `test: …`, `ci: …`, `chore: …`.
- **One piece of work per commit.** Don't put a whole PR in a single commit. A feature might be the protocol change, then the service with its tests, then the interface. A small fix can be one commit.
- Each commit should build by itself, so a reviewer can follow them in order and `git bisect` works.
- Say what changed: `fix: keep the draft when switching tabs`, not `fix: updates` or `wip`. Tidy up the history before you ask for a review.

## Pull requests

**Keep each PR to one thing.** Two unrelated fixes are two PRs.

**The title is a Conventional Commit too**, because releases and their notes are written from it. Say what changed for the person using the app: `feat: choose the starting model in New Agent`. Add `!` for a breaking change.

**Write the description for the person reviewing it.** It should say:

- what changes, and why it's needed
- how it works, where the diff doesn't make that obvious
- what you tested, and what you couldn't
- anything you're unsure of, or want looked at closely
- screenshots and measurements, where the sections above ask for them

A few honest sentences are better than a page of headings. Please don't paste an agent's summary that lists the files changed, repeats the diff or calls the change “robust” and “comprehensive”. We'll ask you to rewrite it.

## Review

A PR needs passing CI and an approval to merge, and pushing new commits clears the approval. Reply to review comments, even if only to say why you disagree. We may turn down a change that works but doesn't fit the app, which is why it's worth asking first.

Be kind, and assume the other person means well.

## Licence

What you contribute is under this repo's licence, [Apache 2.0](LICENSE). Only send work you have the right to give, and say where any code you copied came from.
