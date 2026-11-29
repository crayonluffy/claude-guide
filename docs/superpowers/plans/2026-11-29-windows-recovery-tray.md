# Windows recovery tray repair

**Goal:** Multiple recovery workers share one usable Windows tray icon.

**Design:** Keep the independent tunnel owners. Their existing STA notification
threads elect one tray owner using an exclusive file lease in a per-user,
per-Windows-session directory. Other threads submit atomic JSON notifications to
that directory. If the tray owner exits, another takes over. Clicking opens a
nonmodal status window; the right-click menu offers status, logs and Hide icon.
Hiding affects only presentation; the next notification can show the icon again.

**Alternatives:** Hiding all desktop notifications loses useful outage alerts.
Combining the tunnel workers would change tunnel ownership and session behavior.
Sharing only the presentation fixes the reported duplication without those changes.

**Constraints:** Windows PowerShell 5.1; standalone installed script; no new
dependencies; no changes to tunnel ownership or recovery policy. Tests use a
temporary recovery root. Installation backs up the current script and restarts
existing owners one at a time, retaining their saved descriptors and session files.

**Review focus:** Concurrent workers; owner handoff; malformed notifications;
hidden icon reappearing on a new alert; disposal without stopping another owner.

## Task 1: Shared tray and usable controls

- [x] Add a native Windows regression with five contexts: one lease holder,
  follower notification delivery, hide/re-show, handoff and cleanup.
- [x] Run it against the old implementation and confirm duplication fails.
- [x] Implement the shared tray transport and status/menu actions in
  `scripts/claude-proxy.ps1`; document controls in `docs/troubleshooting.md`.
- [x] Run native regressions, portable tests where supported, and review the diff.
- [x] Back up and install the script locally; restart the five known workers in
  sequence and verify one tray owner and healthy existing tunnel ports.

## Verification

- Native Windows PowerShell 5.1 regression passed, including a separate sender
  process, five contexts, hide/re-show, a nonmodal status window, owner handoff,
  malformed JSON and notifier cleanup. The existing desktop suite also passed.
- Independent code review found no Critical or Important issues; it also checked
  the STA callback bindings. `git diff --check` passed.
- The full Windows run passed 18/23 scripts. The five failures were reproduced
  against the unmodified base: `proxy-commands.ps1` (unset Chrome base in its
  fixture), `proxy-config.ps1` (UTF-8 fixture read as the Windows legacy code page),
  `proxy-operations.ps1` (expects pwsh), `proxy-recovery-hotfix.ps1` (PowerShell 5.1
  treats curl's intentional closed-port stderr as a terminating error), and
  `proxy-sessions.ps1` (Start-ThreadJob unavailable).
- The portable suite in WSL passed 38/40 checks after providing jq in an isolated
  temporary tool directory. `proxy-commands.sh` and `proxy-plain.sh` also fail on
  the unmodified base in this environment. No Bash implementation was changed.
- Applied only the notification functions to the installed 2.13.8 profile, keeping
  its other behavior and configuration. Backup:
  `C:\Users\Crayon\.claude-proxy\backups\tray-20261129-134055`.
- All five workers now use the shared tray backend; exactly one reports
  `tray_owner=true`. All ten original HTTP/SOCKS ports are owned by the respective
  SSH process, and both provider health states are healthy for all five slots.
- Windows UI Automation found exactly one actual shell tray icon. A real mouse
  click opened the status window showing all five healthy connections, and the
  window was closed normally afterward.
- The main owner's migration met an existing process-exit race in the lifecycle
  helper; an existing shell started its replacement. Final verification confirmed
  the new owner, matching original ports, shared notifier and healthy transports.

Changes remain on local branch `fix/windows-recovery-tray`; nothing was published.
