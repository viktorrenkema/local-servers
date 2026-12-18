# Product

<!-- impeccable:product-schema 1 -->

## Platform

macos (native SwiftUI menu bar app; not one of web/ios/android/adaptive)

## Users

One developer (the owner) running many local dev servers at once across repos, git worktrees and agent sessions (Claude Code, Codex, Cursor) plus plain terminals (iTerm). Opens the popover for a few seconds to see what is running, what eats memory, and to stop what is forgotten.

## Product Purpose

A menu bar overview of every local TCP listener started by the user, focused on dev servers. Success: in two seconds you know how many servers run, which ones hog RAM or are forgotten, and you can open, copy, reveal, jump to, or stop one in a single click.

## Positioning

Knows where a server came from: the repo and worktree (from its cwd), and which agent or terminal started it (parent process chain), plus which apps are connected to it (Chrome, WebKit, Claude...). Generic port lists cannot show that.

## Capabilities and Constraints

- Per server: project name (`repo / worktree` or package), ports, origin, executable, PID, cwd path, RAM (phys footprint), CPU %, estimated power, start time (uptime), TCP clients per app, dev vs other process.
- Stop sends SIGTERM only after re-verifying PID identity; never force-kills. Inline confirm required.
- Scans every 3s while open, every 60s while closed. Menu bar title shows the dev server count.
- Confirmed for the redesign: hygiene warnings for high RAM per server, long-running servers, and duplicate instances of the same repo; row actions open in browser, copy URL/port, reveal in Finder/editor, jump to originating session, stop.
- Follows macOS light/dark appearance.
- Undecided: exact warning thresholds (prototype uses RAM > 2 GB warn / > 6 GB critical, uptime > 24h, > 2 instances of one repo).

## Product Principles

1. Glance first: the menu bar icon alone should say "fine" or "look at me".
2. Point at the fix, not just the number: every warning names the server and the action.
3. Safe by default: stopping is deliberate and verified.
4. Native and quiet: it lives beside system menu bar items and should feel like one.
