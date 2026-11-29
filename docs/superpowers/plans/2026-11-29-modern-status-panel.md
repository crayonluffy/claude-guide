# Modern Windows status panel

Replace the plain text status window with a native WPF panel: rounded connection
cards, clear provider states, an overview, automatic refresh and compact actions.
Follow the Windows app theme by default. Keep one shared tray owner, the existing
worker processes and standalone PowerShell 5.1 installation. No external packages.

WPF gives scalable layout and native accessibility without embedding a browser.
Restyling the old text box would retain its scanning problems; a web dashboard
would require another runtime and service for this small local utility.

- [x] Add a regression for connection/provider states, refresh, empty state and close.
- [x] Implement the panel and style the existing tray menu.
- [x] Run UI and notification regressions; inspect the actual rendered panel.
- [x] Review, back up and install the UI change; verify the five existing tunnels.

## Validation

- The user selected **Follow Windows light/dark theme**. The panel reads the
  Windows app theme and updates its dynamic brush resources while open.
- Inspected actual WPF renderings in both themes. The panel provides individual
  Claude/Codex states, online count, connection cards, refresh/log actions,
  scalable layout, and a close button that leaves recovery running.
- Independent review identified two functional issues, both reproduced by failing
  tests and fixed: modeless WPF keyboard interop and port conflicts recorded in
  `failure_kind` rather than `phase`.
- Native regressions cover Tab navigation through the WinForms message pump,
  real recovery-state records, healthy/partial outage/recovery/unknown/empty
  views, and closing/reopening through the accessible Close button. Five-worker
  sharing, cross-process notifications, hide/re-show and owner handoff still pass.
- Full Windows result: **19/24 scripts pass**. The same five baseline failures
  remain: `proxy-commands.ps1`, `proxy-config.ps1`, `proxy-operations.ps1`,
  `proxy-recovery-hotfix.ps1`, `proxy-sessions.ps1`. Their existing fixture and
  environment issues are detailed in the preceding tray-repair plan.
- Backed up the installed profile to
  `C:\Users\Crayon\.claude-proxy\backups\modern-status-20261129-155130` and
  applied only the presentation functions. Restarted the five existing owners
  on their original HTTP/SOCKS ports.
- Real Windows tray-click verification found one icon and five Connected cards
  in the installed panel. All five workers report healthy Claude/Codex transport;
  one owns the tray; the open panel reports no view error.
- The clean light-theme preview is available locally at
  `C:\Users\Crayon\temp\claude-tray-tests\modern-status-system.png`.

Changes stay on local branch `fix/windows-recovery-tray`; nothing was published.
