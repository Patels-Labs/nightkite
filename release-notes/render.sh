#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Turns a release-notes Markdown file into the HTML Sparkle shows in its "update available" window.
# Usage: release-notes/render.sh release-notes/0.5.0.md > notes.html   (needs `gh`, logged in or GH_TOKEN set)
set -eu
ACCENT='#0A84FF' DARK_ACCENT='#409CFF'   # Nightkite's default ink (system blue)
cat <<CSS
<style>
:root { color-scheme: light dark; }
body { font: 13px/1.5 -apple-system, system-ui, sans-serif; margin: 2px 16px 14px; color: #1d1d1f; background: transparent; -webkit-font-smoothing: antialiased; }
h1, h2, h3 { font-weight: 650; letter-spacing: -0.01em; }
h1 { font-size: 17px; margin: 12px 0 2px; }
h1 + p { color: #6e6e73; margin-top: 0; }
h2 { font-size: 12px; text-transform: uppercase; letter-spacing: 0.06em; color: $ACCENT; margin: 18px 0 6px; }
ul { padding-left: 0; margin: 0; list-style: none; }
li { position: relative; padding-left: 16px; margin: 5px 0; }
li::before { content: ""; position: absolute; left: 2px; top: 0.62em; width: 6px; height: 6px; border-radius: 3px; background: $ACCENT; }
strong { font-weight: 600; }
a { color: $ACCENT; text-decoration: none; }
code { font: 12px ui-monospace, SFMono-Regular, monospace; background: rgba(127,127,127,.14); padding: 1px 4px; border-radius: 4px; }
hr { border: 0; height: 1px; background: rgba(127,127,127,.25); margin: 16px 0; }
@media (prefers-color-scheme: dark) {
  body { color: #f5f5f7; }
  h1 + p { color: #a1a1a6; }
  h2, a { color: $DARK_ACCENT; }
  li::before { background: $DARK_ACCENT; }
}
</style>
CSS
gh api markdown -f mode=gfm -F text=@"$1"
