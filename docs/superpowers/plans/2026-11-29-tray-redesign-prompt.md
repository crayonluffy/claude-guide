# Prompt: redesign the Windows tray UI

Redesign the Windows tray UI for Claude Proxy in `scripts/claude-proxy.ps1`
(branch `fix/windows-recovery-tray`). The code is the `Recovery*` presentation
functions, roughly lines 724-1410: tray icon, right-click menu, and the WPF
status panel. Read those, plus `tests/proxy-status-view.ps1` and
`tests/proxy-desktop*.ps1`, before changing anything.

## Context

This is a small utility that keeps SSH proxy tunnels alive so Claude Code and
Codex work. Users are developers who are not network people. They open the tray
for one of three reasons: check that everything is fine, find out why something
is broken, or turn a connection on or off. Each should take one glance or one
click. The current UI was restyled twice by another agent and still fails at
this; the owner's verdict is that it is rubbish. Treat it as a redesign of the
interaction, not a reskin.

## The window

Build one window with one responsive layout, not two separate UIs. Two layouts
would double what has to be built and tested inside a single script.

- First open: compact (about 380px wide, height fits the content up to the work
  area), positioned above the tray icon, on whichever screen edge the taskbar
  is on.
- The user can resize it by dragging any edge and move it by dragging the
  header. Bigger is fine. Set a sensible minimum (about 340x280) and no fixed
  maximum.
- Remember size and position per user (a small JSON file under
  `~/.claude-proxy/`) and restore them on the next open. If the saved position
  is off-screen because a monitor was removed, fall back to the tray position.
  Offer "Reset window size" in the overflow or tray menu.
- A pin button in the header switches between two behaviours:
  - Unpinned (default): closes on Esc or when it loses focus, no taskbar
    button. This is the quick-glance mode.
  - Pinned: stays open, shows in the taskbar, can be minimised, so it can sit
    on a second monitor. Remember the pin state too.
- The layout adapts to width instead of stretching. Narrow: one line per
  connection with name, status and the on/off control. Wide (roughly 560px and
  up): the same rows also show the Claude and Codex states and the ports
  inline, so the extra space carries information. Rows never grow taller just
  because the window is taller; extra height shows more rows.
- Rounded corners and shadow must look right on Windows 11 and Windows 10. The
  current version draws a rounded border inside a rectangular window
  background; check the corners in a screenshot.

## What is wrong today

- Actions live in a footer far from the selected card. Put the action on the
  row: one obvious control per connection to turn it on or off, with Reconnect
  and secondary actions behind a per-row overflow.
- Progress and errors appear as one muted line of footer text. Show them on the
  affected row: a busy state while working, and a plain-language error with the
  cause and the next step. The worker already records the cause
  (`failure_kind`, port takeover details); surface it instead of "Needs
  attention".
- Disabled buttons have no disabled style; the window refuses to close while
  busy with no explanation.
- Type is 10-11px for the content and 30px for the title. Body text 13-14px
  minimum, one heading, no duplicate headings or banners.
- A healthy row says "connected" three times. Show one status per row and break
  out Claude vs Codex only when they differ (or when the window is wide).
- Remove jargon and filler: "Primary route", "Direct route", the monogram tile,
  upper-cased names, the ticking "Updated" clock. Use one noun ("connection")
  everywhere.
- The tray icon is the stock Windows info icon. Draw a state icon at runtime
  with System.Drawing (all connected / reconnecting / needs attention / none
  connected) and make the tooltip a summary such as "3 of 5 connected".
- The right-click menu has no quick actions and may not dismiss on click-away.
  List each connection with its state and a toggle, then Reconnect all, Open
  panel, Open logs, Hide tray icon.
- Notifications show raw slot IDs like `[node-sg]`; use the same display name
  as the panel.
- Each left-click starts a new PowerShell process. Measure time from click to
  visible panel and get repeat opens to feel instant (for example keep the
  panel process warm and hide rather than exit).
- Write a useful empty state, and make rows readable by screen readers and
  fully keyboard-operable.

## Constraints, and why

- Windows PowerShell 5.1, one standalone script, no new dependencies or asset
  files: the script is installed by copying a single file.
- Do not change tunnel ownership, recovery policy, the shared tray lease, or
  the safety checks in `Invoke-RecoveryPanelAction`. Those were hard-won and
  are covered by tests.
- Shared-proxy mode stays read-only, with a clear explanation why.
- Keep following the Windows light/dark theme and react while open.
- Disconnect and Reconnect can drop live sessions, so keep a confirmation,
  placed on the row, saying how many sessions are affected when that is known.
- The working tree has unrelated modified files. Leave them alone.

## How to work

1. Before coding, write a short design for the panel, menu and icon states with
   ASCII mockups at both compact and wide sizes of: all healthy, one
   reconnecting, one failed with a cause, action in progress, empty, shared
   mode. Show it to me and wait.
2. Implement, updating the existing tests to the new structure and adding
   coverage for per-row actions, busy and error states, pin behaviour, and
   saving and restoring size and position (including the off-screen fallback).
3. Render the real panel on Windows in both themes with five connections in
   mixed states, at compact, wide and very tall sizes. Screenshot each and look
   at the screenshots yourself. Fix what looks off and repeat. Do not report
   done from reading XAML alone. If you cannot reach Windows, stop and say so.
4. Report: before/after screenshots, measured open time, test results with the
   known baseline failures separated out, and anything you could not verify. Do
   not install into the live profile or restart running workers without asking.
