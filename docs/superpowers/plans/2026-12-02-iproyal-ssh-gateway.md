# IPRoyal SSH gateway implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox syntax for tracking.

**Goal:** Support two independent credential-free IPRoyal routes over existing SSH access, and deploy the configured US route.

**Architecture:** A separate local gateway registry supplies existing SSH aliases and private server ports. Relay contexts use two local SSH forwards instead of dynamic SOCKS forwarding. A pinned GOST engine injects credentials on the server, with one isolated service per configured route.

**Tech Stack:** PowerShell 5.1/WPF, portable Bash, Python 3 server tooling, systemd, GOST v3.3.3.

**Spec:** `docs/superpowers/specs/2026-12-02-iproyal-ssh-gateway-design.md`

## Global Constraints

- Preserve existing SSH aliases, keys, direct nodes, active direct workers, and operation/ownership locks.
- Server listeners bind 127.0.0.1 only: US HTTP 13128/SOCKS 13129; Japan HTTP 13138/SOCKS 13139.
- Japan stays disabled/unregistered until a real endpoint is supplied and verified.
- Relay mode never uses SSH -D or falls back to direct egress, tinyproxy, or another route.
- No provider credentials in client metadata, process arguments, logs, or Git. No new client dependencies.
- Dedicated UTF-8 ASCII-compatible registry `~/.claude-proxy.gateways`: comment header `# claude-proxy gateways v1`; four tab-separated fields NAME SSH_ALIAS REMOTE_HTTP_PORT REMOTE_SOCKS_PORT. Ignore empty/comment lines; reject malformed/duplicate records with an actionable error.
- Commands: `proxy-nodes gateway add NAME SSH_ALIAS HTTP_PORT SOCKS_PORT`, `proxy-nodes gateway list`, `proxy-nodes gateway remove NAME`. No remote shell command during registration. Registry is not the ordinary node catalogue and creates no SSH alias.
- Canonical mode settings: PS `SSH_SOCKS_MODE` (`dynamic` default or `relay`) and `REMOTE_SOCKS_PORT` (0 default); Bash `CLAUDE_SSH_SOCKS_MODE`, `CLAUDE_REMOTE_SOCKS_PORT`.
- Registration validates ASCII names/aliases `[A-Za-z0-9][A-Za-z0-9_.-]*`, ports 1..65535 and distinct, rejects main/ordinary-node/SSH-alias name collisions, duplicate routes and unsupported modes. Updates/removal must not silently disrupt active/default gateways.
- Local ports use existing stable slot allocator and NODE_PORTS collision validation. Shared SSH aliases must not conflate route identity or change ordinary nodes.
- Old descriptors missing mode fields restore dynamic/0 even if current defaults are relay. Malformed relay descriptors fail closed.
- Windows PowerShell 5.1, Bash on Linux/WSL/macOS; regenerate downloadable shell profiles from scripts/lib.
- Deploy only operator's opt-in US gateway; keep Clash selection Singapore and remove vendor credentials from its active IPRoyal entry after verification. No new logon autostart.

## Review Focus

1. Same SSH alias across direct/US/JP contexts: exact route identity and restart must remain distinct (Tasks 1/2 context tests).
2. Missing/new/corrupt descriptor fields: old dynamic compatibility must never become a direct escape for malformed relay records (Tasks 1/2 descriptor tests).
3. Foreign listeners, stale process IDs and concurrent operations: port checks must preserve foreign processes and locks (Tasks 1/2 ownership tests).
4. Password punctuation, DNS-only target names, upstream failure: credentials stay private, upstream resolves target, and no direct/cross-route fallback occurs (Task 3 integration tests).
5. Invalid/ambiguous registry entries and case differences: reject unsafe names and preserve unmodified catalogue/SSH files (Tasks 1/2 registry tests).

### Task 1: Windows relay nodes

Files: modify `scripts/claude-proxy.ps1`; add `tests/proxy-gateways.ps1`. Follow existing AST extraction test pattern. Registry path `$script:GATEWAYS_FILE`, default `$HOME/.claude-proxy.gateways`.

- [ ] Add behavioral tests for registration/list/removal, strict validation, catalogue merge, two routes using one alias, stable distinct local ports, and no changes to SSH/config catalogue. Run `powershell -NoProfile -ExecutionPolicy Bypass -File tests/proxy-gateways.ps1`. Expected: failure because feature missing.
- [ ] Implement registry and command handling, and normalize gateway nodes with Gateway=true, Alias=existing alias, ProxyPort=HTTP, RemoteSocksPort=SOCKS, SocksMode=relay. Preserve user SSH configuration and skip alias provisioning for gateways.
- [ ] Add failing tests for normal -L/-D versus relay -L/-L argv, missing/invalid fields, context/descriptor/restart round trips and ownership matching both relayed endpoints. Keep tests behavioral rather than source matching. Expected: fail at unimplemented relay behavior.
- [ ] Propagate fields through CONF_KEYS, contexts, save/restore, worker descriptors, manual and recovery SSH launch, process ownership and diagnostics. Factor SSH argv construction if useful so real launch paths share it. Make gateway identity include both remote ports. Retain operation confirmation and worker lifetime.
- [ ] Run gateway test plus existing node-port, node-parallel, recovery, status-view and desktop-native focused tests; document pre-existing failures separately. Expected: new tests green and no regression in passing baseline tests.
- [ ] Self-review diff and commit only Task 1 files as `feat(windows): support SSH relay gateway nodes`.

### Task 2: Portable shell relay nodes

Files: modify `scripts/lib/common.sh`, `scripts/lib/node-ports.sh` and `scripts/lib/operations.sh` as needed; regenerate `scripts/claude-proxy{,-linux,-macos}.sh`; add `tests/proxy-gateways.sh`. Registry override `CLAUDE_PROXY_GATEWAYS`, default `$HOME/.claude-proxy.gateways`. Exactly match Task 1's public contract.

- [ ] Add registry/context/SSH argv/descriptor/ownership tests with fake SSH and isolated HOME. Run `bash tests/proxy-gateways.sh`. Expected: failure for missing implementation. Test two simultaneous routes, legacy descriptor under relay defaults, malformed relay, direct node compatibility and invalid/conflicting registrations.
- [ ] Implement registry, command parser, node integration and stable allocation, mode propagation through config keys/worker hydration/restarts/manual launch/ownership/diagnostics. Gateway commands never provision SSH aliases or execute remote metadata discovery.
- [ ] Regenerate with `python3 scripts/build-profiles.py`; run gateway tests and existing node-port/node-parallel/ownership/recovery tests appropriate to changed code. Expected: new tests green; generated profile check green.
- [ ] Self-review and commit only Task 2 files as `feat(shell): support SSH relay gateway nodes`.

### Task 3: Private multi-route server gateway

Files: add `scripts/gateway/iproyal_gateway.py`, `scripts/gateway/iproyal-gateway@.service`, `scripts/gateway/routes.example.json`, `tests/test_iproyal_gateway.py`, and meaningful mock upstream integration test utility if separate.

- [ ] Write unit tests for route validation, disabled Japan, shared or per-route credential file references, secret punctuation, private runtime config and loopback-only bindings. Run `python3 -m unittest tests.test_iproyal_gateway`. Expected: missing module/implementation failure.
- [ ] Implement Python stdlib generator/runner/admin setup helpers and systemd template. Each route runs its own GOST process with private config; credential file is referenced by systemd LoadCredential or read only by protected root setup. Fixed upstream chain, no bypass, no UDP/BIND. Errors never reveal secret contents. Existing US credential export `host:port:user:password` imported server-side only; support endpoint override with shared credentials. Example contains placeholders only.
- [ ] Pin GOST v3.3.3 download and SHA256 from official release; use verified prebuilt linux amd64 binary without compiling on small VM. Record provenance/checksum in install tooling/docs. Never download an unchecked latest binary.
- [ ] Add and run two-route integration tests using actual GOST and local mock authenticated SOCKS upstreams. Verify both local HTTP/SOCKS credential-free, distinct markers, target hostname reaches upstream unresolved, auth rejection/outage fails closed and leaves second route working, UDP/BIND rejected. Expected: all cases green; no secrets in argv or ordinary logs.
- [ ] Self-review and commit as `feat(gateway): add private IPRoyal route services`.

### Task 4: Documentation, release and production verification

Files: update `docs/troubleshooting.md`, applicable command/config docs, `CHANGELOG.md` and consistent version declarations (2.14.0). Do not alter unrelated fixture failures.

- [ ] Document installation/registration, exact PermitOpen destinations for forwarding-only accounts, distinct local ports, disabled Japan and no automatic startup. Add version/documentation checks where existing tests require them.
- [ ] Run focused Windows and portable checks, generator --check and applicable docs/version tests. Expected: feature tests pass and baseline exceptions explicitly recorded.
- [ ] Back up protected server/local files, stage actual US on temporary loopback ports, verify HTTP and SOCKS exit through SSH, then install production US listener pair and disabled Japan configuration. Wait for listeners before accepting readiness. Preserve rollback and unrelated services.
- [ ] Install updated standalone Windows profile, register only iproyal-us against existing usvpn, explicitly Connect its persistent worker. Verify both HTTP and SOCKS exits equal purchased US endpoint and existing direct workers remain live.
- [ ] Back up Clash source/runtime configs; replace only IPRoyal node with the connected gateway's local SOCKS port and remove username/password. Validate YAML with installed Mihomo, reload through authenticated named-pipe payload, verify selected Singapore/mode/TUN unchanged and gateway node delay succeeds. Do not print secret API token or YAML.
- [ ] Measure memory/swap/disk; add swap only if needed and disk space permits. Verify no public gateway listeners. Review whole branch through fresh reviewer, resolve material findings with tests, then commit documentation/release changes and publish approved update using existing authorized Git account. Report actual tests and limitations; Japan real egress is untested until supplied.
