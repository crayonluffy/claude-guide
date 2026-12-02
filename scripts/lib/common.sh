# ============================================================
# claude-proxy.sh - Claude/Codex SSH tunnel + HTTP proxy + SOCKS5 (Chrome)
# (source from ~/.zshrc or ~/.bashrc - works in zsh AND bash)
# ============================================================
# One SSH connection carries two forwards:
#   -L 8080:127.0.0.1:8888  ->  VM's HTTP proxy (tinyproxy)  ->  used by Claude & Codex (HTTPS_PROXY)
#   -D 1080                 ->  SOCKS5 on the VM              ->  used by Chrome / other apps
#
# Claude Code only speaks HTTP proxies, so it uses the -L forward to the VM's
# HTTP proxy (see webproxy-manager: https://github.com/crayonluffy/forge/tree/main/webproxy-manager).
# Codex reads the same HTTP(S)_PROXY env vars, so it shares that forward too.
# Chrome is happier on SOCKS5 (full traffic, remote DNS), so it uses the -D forward.
#
# YOUR SETTINGS LIVE IN ~/.claude-proxy.conf, NOT IN THIS FILE.
#   proxy-config        show / edit them
#   proxy-update        replace this file with the latest version (settings are kept)
#
# NODES (v2.1): the admin publishes a catalogue of VMs (jp / sg / us ...) as
# scripts/nodes.json. 'proxy-nodes --refresh' downloads it and creates the
# matching ~/.ssh/config aliases; 'proxy-nodes use sg' makes sg the node that cc / cx
# use; 'chrome-proxy sg' opens a Chrome window through sg on its OWN tunnel and
# profile, so several regions can be open side by side.
#
# v2.2: nodes can come from YOUR DOMAIN instead of GitHub (DNS TXT records at
# _claude-proxy.<domain>, see CLAUDE_PROXY_DOMAIN), a region can have several
# VMs (jp, jp2, jp3 ...), and 'chrome-proxy jp --profile work' opens another
# Chrome profile that goes out through the same node.
#
# v2.3: the node list can come PRIVATELY from one of your VMs over SSH
# ('proxy-nodes --from jpvpn', see CLAUDE_NODES_FROM) - only people who can log
# in can read it, and you choose (and can change) which VM serves it.
# ============================================================

CLAUDE_PROXY_VERSION="2.14.0"
# Where proxy-update fetches from (override in the conf file to use a mirror/fork).
CLAUDE_PROXY_REPO_RAW="${CLAUDE_PROXY_REPO_RAW:-https://raw.githubusercontent.com/crayonluffy/claude-guide/main/scripts}"

# Where THIS file lives (so proxy-update can replace it). bash and zsh expose it differently.
if [ -n "${BASH_SOURCE:-}" ]; then
    CLAUDE_PROXY_SELF="${BASH_SOURCE[0]}"
elif [ -n "${ZSH_VERSION:-}" ]; then
    eval 'CLAUDE_PROXY_SELF="${(%):-%x}"'
fi
[ -n "${CLAUDE_PROXY_SELF:-}" ] || CLAUDE_PROXY_SELF="$HOME/.claude-proxy.sh"
case "$CLAUDE_PROXY_SELF" in ~*) CLAUDE_PROXY_SELF="$HOME${CLAUDE_PROXY_SELF#\~}" ;; esac

# ============================================================
# Settings - built-in defaults. DO NOT EDIT HERE: put overrides in
# ~/.claude-proxy.conf (created by the setup wizard / 'proxy-config edit').
# That file survives 'proxy-update', so you never re-enter anything.
# ============================================================
CLAUDE_PROXY_CONF="${CLAUDE_PROXY_CONF:-$HOME/.claude-proxy.conf}"

CLAUDE_SSH_HOST="jpvpn"          # an ~/.ssh/config alias, OR a raw host/IP
CLAUDE_SSH_USER=""               # leave blank when CLAUDE_SSH_HOST is a config alias
CLAUDE_SSH_KEY=""                # leave blank when CLAUDE_SSH_HOST is a config alias
CLAUDE_SSH_PORT=22
CLAUDE_HTTP_PORT=8080            # local HTTP port -> forwarded to the VM's HTTP proxy (Claude/Codex)
CLAUDE_REMOTE_PROXY_PORT=8888    # tinyproxy port on the VM (webproxy-manager)
CLAUDE_SOCKS_PORT=1080           # local SOCKS5 port (Chrome / other apps)
# How the SOCKS side is made. dynamic: 'ssh -D' (traffic leaves from the VM).
# relay: a second -L to a SOCKS listener on the server (a gateway node, see
# 'proxy-nodes gateway'); REMOTE_SOCKS_PORT is that listener's port.
CLAUDE_SSH_SOCKS_MODE=dynamic
CLAUDE_REMOTE_SOCKS_PORT=0

# Node catalogue (jp / sg / us ...): downloaded by 'proxy-nodes --refresh' from
# $CLAUDE_PROXY_REPO_RAW/nodes.json. 'chrome-proxy <node>' opens a SEPARATE
# SOCKS-only tunnel per node so several regions can be open at once; node i
# (0-based, catalogue order) listens on NODE_SOCKS_BASE + i.
CLAUDE_PROXY_NODES="${CLAUDE_PROXY_NODES:-$HOME/.claude-proxy.nodes.json}"
# A plain ssh alias that is not in the node list can be a node too ('cc --node
# devbox'). It gets a fixed slot from 100 up, saved here as "alias slot" lines.
CLAUDE_PROXY_LOCAL_NODES="${CLAUDE_PROXY_LOCAL_NODES:-$HOME/.claude-proxy.local-nodes}"
# 2.14: gateway nodes, registered per user with 'proxy-nodes gateway add'. One
# line per route: NAME, existing ssh alias, the server's HTTP port and its SOCKS
# port, separated by tabs. No address and no login is ever stored here.
CLAUDE_PROXY_GATEWAYS="${CLAUDE_PROXY_GATEWAYS:-$HOME/.claude-proxy.gateways}"
CLAUDE_NODE_SOCKS_BASE=1180
# 2.10: every node can have its own tunnel at the same time ('cc --node sg' in
# one terminal, the default node in another). Node i (its catalogue slot) uses
# HTTP NODE_HTTP_BASE + i and SOCKS NODE_SOCKS_BASE + i; the default node keeps
# HTTP_PORT / SOCKS_PORT.
CLAUDE_NODE_HTTP_BASE=8180
CLAUDE_NODE_PORTS=''             # editable rows: node HTTP SOCKS; empty uses base + slot
CLAUDE_CHROME_BIN=""             # Chrome binary/app, only if it isn't in the usual place (macOS: app name or path)
CLAUDE_CHROME_TZ="auto"          # Chrome time zone: auto (the proxy exit IP's), an IANA name (Asia/Tokyo), or off
CLAUDE_CHROME_BYPASS="on"        # on: Chrome reaches NO_PROXY hosts (your LAN) directly; off: all through the proxy
CLAUDE_TELEMETRY="on"            # off: cc runs Claude with CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1

# Where 'proxy-nodes --refresh' gets the node list from (set with 'proxy-nodes --from / --domain'):
#   CLAUDE_NODES_FROM="jpvpn"        -> PRIVATE: asks that VM over SSH ('ssh jpvpn claude-proxy-nodes',
#                                       forge proxynodes-manager). If it doesn't answer, the other
#                                       VMs already in your list are tried.
#   CLAUDE_PROXY_DOMAIN="example.com" -> PUBLIC DNS TXT records at _claude-proxy.example.com
#   both empty                       -> $CLAUDE_PROXY_REPO_RAW/nodes.json (this guide's list - empty)
CLAUDE_NODES_FROM=""
CLAUDE_PROXY_DOMAIN=""

# Also write the proxy into Claude's settings.json while the tunnel is up, so
# `claude` launched from ANY shell (not just this one) uses it. Removed again on
# proxy-off / cc-stop, so a down tunnel never leaves Claude pointed at a dead proxy.
# Needs `jq`; set to 0 to disable and rely on shell env vars only.
CLAUDE_SYNC_SETTINGS=1
CLAUDE_SETTINGS="${CLAUDE_SETTINGS:-$HOME/.claude/settings.json}"

# Kill switch (2.9): Claude and Codex fail closed. While 'on', Claude's
# settings.json keeps the proxy permanently - proxy-off / cc-stop clear only the
# shell - so plain 'claude' and the IDE extensions go through the tunnel or get
# "connection refused", never out from your own IP. cc / cx also refuse to start
# when something would leak (a NO_PROXY that exempts the API, another program on
# the proxy port). 'off' = the pre-2.9 behaviour. See 'proxy-config killswitch'.
CLAUDE_KILLSWITCH=on
# auto = plain 'claude' and 'codex' also start through the tunnel (like cc --safe /
# cx --safe, but quiet: only the app writes to stdout). off = they run untouched:
# Claude is still protected by its pinned settings; plain 'codex' is not.
CLAUDE_PLAIN_COMMANDS=off
CLAUDE_PROXY_MODE=managed       # managed SSH owner, or explicit shared proxy client

# WSL only: ALSO keep the WINDOWS-side Claude (%USERPROFILE%\.claude\settings.json)
# pointed at this tunnel while it is up. Windows reaches WSL's 127.0.0.1 ports
# through WSL2 localhost forwarding (on by default). 1 to enable.
CLAUDE_SYNC_WINDOWS_SETTINGS=0

# Hosts that must NOT go through the proxy. Append company intranet ranges/domains
# in the conf file, e.g.  CLAUDE_NO_PROXY="$CLAUDE_NO_PROXY,172.20.0.0/24,*.mycorp.example"
CLAUDE_NO_PROXY="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,*.local,*.internal,*.corp"

# One-line notice when a new shell loads this file (0 = silent).
CLAUDE_PROXY_BANNER=1

# Where the background ssh writes its errors (auth failure vs. network timeout).
# Per-UID: a single shared /tmp/claude-tunnel.log is created by whoever runs
# first (often root, mode 644), and then every `ssh 2>$CLAUDE_TUNNEL_LOG` by any
# other user fails on the REDIRECT - before ssh even starts - so the tunnel dies
# with no usable error. The pidfile below derives from this, so it splits too.
CLAUDE_TUNNEL_LOG="${CLAUDE_TUNNEL_LOG:-${TMPDIR:-/tmp}/claude-tunnel-$(id -u).log}"

# v2.5: every terminal tab shares ONE tunnel, so one hung tunnel used to freeze
# them all. A small background watchdog now owns the ssh process: it restarts
# ssh the moment it exits, and also when the proxy stops answering for
# WATCHDOG_FAILS checks in a row (ssh still alive but the link is dead - typical
# after sleep or a Wi-Fi change). Every tab heals on its own; nobody needs
# cc-stop. 0 = old behaviour (plain 'ssh -f', no auto-restart).
CLAUDE_TUNNEL_WATCHDOG=1
CLAUDE_WATCHDOG_INTERVAL=5      # seconds between health checks
CLAUDE_WATCHDOG_FAILS=2          # failed checks in a row before the tunnel is restarted
CLAUDE_WATCHDOG_IDLE_INTERVAL=60 # seconds between checks while no cc/cx session uses the tunnel

CLAUDE_WATCHDOG_NOTICE_AFTER=60
CLAUDE_WATCHDOG_PROBE_TIMEOUT=3
CLAUDE_WATCHDOG_PROGRESS_INTERVAL=30
CLAUDE_WATCHDOG_MAX_BACKOFF=30
# A freshly started ssh gets this long (its ConnectTimeout 15s + margin) to bring
# the forwards up before failed checks count as an outage or get it killed.
CLAUDE_WATCHDOG_STARTUP_GRACE=20
CLAUDE_DESKTOP_NOTIFICATIONS=auto  # auto (long outages only), verbose (every drop) or off; never changes CLI input
CLAUDE_TERMINAL_NOTIFICATIONS=quiet  # quiet, verbose or off; actionable warnings always show

# --- personal overrides ------------------------------------------------------
if [ -f "$CLAUDE_PROXY_CONF" ]; then
    . "$CLAUDE_PROXY_CONF"
fi
# Keep the saved values distinct from the live owner's settings adopted below.
_CLAUDE_SAVED_HTTP_PORT=$CLAUDE_HTTP_PORT
_CLAUDE_SAVED_SOCKS_PORT=$CLAUDE_SOCKS_PORT
_CLAUDE_SAVED_REMOTE_PROXY_PORT=$CLAUDE_REMOTE_PROXY_PORT
_CLAUDE_SAVED_SSH_SOCKS_MODE=$CLAUDE_SSH_SOCKS_MODE
_CLAUDE_SAVED_REMOTE_SOCKS_PORT=$CLAUDE_REMOTE_SOCKS_PORT
_CLAUDE_SAVED_SSH_PORT=$CLAUDE_SSH_PORT
_CLAUDE_SAVED_NODE_HTTP_BASE=$CLAUDE_NODE_HTTP_BASE
_CLAUDE_SAVED_NODE_SOCKS_BASE=$CLAUDE_NODE_SOCKS_BASE
export CLAUDE_SSH_HOST CLAUDE_SSH_USER CLAUDE_SSH_KEY CLAUDE_SSH_PORT \
       CLAUDE_HTTP_PORT CLAUDE_REMOTE_PROXY_PORT CLAUDE_SOCKS_PORT \
       CLAUDE_SSH_SOCKS_MODE CLAUDE_REMOTE_SOCKS_PORT \
       CLAUDE_SYNC_SETTINGS CLAUDE_SETTINGS CLAUDE_NO_PROXY CLAUDE_PROXY_CONF \
       CLAUDE_PROXY_NODES CLAUDE_NODE_SOCKS_BASE CLAUDE_CHROME_BIN CLAUDE_PROXY_DOMAIN CLAUDE_NODES_FROM \
       CLAUDE_TUNNEL_WATCHDOG CLAUDE_WATCHDOG_INTERVAL CLAUDE_WATCHDOG_FAILS
CLAUDE_TUNNEL_PIDFILE="${CLAUDE_TUNNEL_LOG%.log}.watchdog.pid"

# The keys a conf file may carry (used by proxy-config / migration).
_CLAUDE_CONF_KEYS="CLAUDE_SSH_HOST CLAUDE_SSH_USER CLAUDE_SSH_KEY CLAUDE_SSH_PORT CLAUDE_HTTP_PORT CLAUDE_REMOTE_PROXY_PORT CLAUDE_SSH_SOCKS_MODE CLAUDE_REMOTE_SOCKS_PORT CLAUDE_SOCKS_PORT CLAUDE_NODE_SOCKS_BASE CLAUDE_NODE_HTTP_BASE CLAUDE_NODE_PORTS CLAUDE_CHROME_BIN CLAUDE_CHROME_TZ CLAUDE_CHROME_BYPASS CLAUDE_TELEMETRY CLAUDE_NODES_FROM CLAUDE_PROXY_DOMAIN CLAUDE_SYNC_SETTINGS CLAUDE_SYNC_WINDOWS_SETTINGS CLAUDE_KILLSWITCH CLAUDE_PLAIN_COMMANDS CLAUDE_PROXY_MODE CLAUDE_PROXY_BANNER CLAUDE_TUNNEL_WATCHDOG CLAUDE_WATCHDOG_INTERVAL CLAUDE_WATCHDOG_IDLE_INTERVAL CLAUDE_WATCHDOG_FAILS CLAUDE_WATCHDOG_NOTICE_AFTER CLAUDE_WATCHDOG_PROBE_TIMEOUT CLAUDE_WATCHDOG_PROGRESS_INTERVAL CLAUDE_WATCHDOG_MAX_BACKOFF CLAUDE_WATCHDOG_STARTUP_GRACE CLAUDE_TUNNEL_LOG CLAUDE_DESKTOP_NOTIFICATIONS CLAUDE_TERMINAL_NOTIFICATIONS"

# ============================================================
# Helpers
# ============================================================

# PIDs listening on a TCP port, one per line (empty if none).
# Minimal Linux images ship without lsof; ss -p names the same processes (our own).
# awk condition: an ss line listening on <port> at loopback or any address.
_SS_LOOPBACK_AWK='function lb(x) { sub(/:[0-9]+$/, "", x); sub(/%.*/, "", x); return x ~ /^(127\.0\.0\.1|0\.0\.0\.0|\*|\[::\]|\[::1\]|\[::ffff:127\.0\.0\.1\]|\[::ffff:0\.0\.0\.0\])$/ } NR > 1 && $4 ~ ("[:.]" port "$") && lb($4)'
_listeners() {
    if command -v lsof >/dev/null 2>&1; then lsof -ti:"$1" -sTCP:LISTEN 2>/dev/null; return 0; fi
    ss -ltnp 2>/dev/null | awk -v port="$1" "$_SS_LOOPBACK_AWK" \
        | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u
}

# TCP ports a PID listens on, one per line.
_pid_listen_ports() {
    if command -v lsof >/dev/null 2>&1; then
        lsof -aPn -p "$1" -iTCP -sTCP:LISTEN -Fn 2>/dev/null | sed -n 's/^n.*:\([0-9][0-9]*\)$/\1/p' | sort -u
        return 0
    fi
    # "pid=12," never matches pid=123.
    ss -ltnp 2>/dev/null | awk -v pid="pid=$1," 'NR > 1 && index($0, pid) { n = split($4, a, ":"); print a[n] }' | sort -u
}

# Is ANYONE listening on this TCP port - including another user?
# lsof and ss only NAME processes you own, but both still SEE the socket, so
# "can I bind here?" must not be answered from a PID list. A root-owned :8080
# looked FREE to a normal user, so the fallback below never fired and ssh died
# with "bind: Address already in use" seconds AFTER reporting [OK].
_port_bound() {
    local p=$1
    if command -v ss >/dev/null 2>&1; then
        # $4 is "Local Address:Port" ([::1]:8080, 0.0.0.0:8080, *:8080). Only a
        # loopback or any-address listener clashes with the tunnel's 127.0.0.1
        # forward; one on a LAN address (10.0.0.5:1080) does not.
        ss -ltn 2>/dev/null | awk -v port="$p" "$_SS_LOOPBACK_AWK"' { f = 1 } END { exit !f }'
        return $?
    fi
    if type _platform_port_bound >/dev/null 2>&1; then
        local bound_rc=0
        _platform_port_bound "$p" || bound_rc=$?
        [ "$bound_rc" -eq 2 ] || return "$bound_rc"
    fi
    # Last fallback when the platform has no system-wide socket listing.
    [ -n "$(_listeners "$p")" ]
}

_port_in_use() {
    _port_bound "$1"
}

# Short command name of a PID ("" if gone).
_proc_name() {
    ps -p "$1" -o comm= 2>/dev/null | tr -d ' '
}

# A tunnel ssh whose parent is a leftover loop of an older profile: a shell with
# no terminal that launchd/init adopted after its window closed. Such a loop
# restarts ssh as soon as it dies (it can run for weeks), so it is stopped first.
# A shell with a terminal, or one whose parent is still alive, is never touched.
_orphan_loop_parent() {  # <ssh pid> -> the loop's PID
    local ppid pp tty uid comm gp
    ppid=$(ps -o ppid= -p "$1" 2>/dev/null | tr -d ' ')
    case "$ppid" in ''|0|1|*[!0-9]*) return 1;; esac
    read -r pp tty uid comm <<< "$(ps -o ppid=,tty=,uid=,comm= -p "$ppid" 2>/dev/null)"
    case "$tty" in '??'|'?'|'-'|'') ;; *) return 1;; esac
    [ "$uid" = "$(id -u)" ] || return 1
    case "${comm##*/}" in -zsh|zsh|-bash|bash|-sh|sh|-dash|dash) ;; *) return 1;; esac
    # Adopted by PID 1, or by a per-user subreaper (systemd --user, launchd).
    if [ "$pp" != 1 ]; then
        gp=$(ps -o comm= -p "$pp" 2>/dev/null); gp=${gp##*/}
        case "$gp" in systemd|launchd|init) ;; *) return 1;; esac
    fi
    echo "$ppid"
}
_stop_orphan_loop() {  # <pid>: TERM, then KILL (old loops trapped TERM)
    local i=0
    kill "$1" 2>/dev/null || :
    while kill -0 "$1" 2>/dev/null && [ "$i" -lt 10 ]; do sleep .2; i=$((i+1)); done
    kill -0 "$1" 2>/dev/null && kill -9 "$1" 2>/dev/null
    i=0; while kill -0 "$1" 2>/dev/null && [ "$i" -lt 10 ]; do sleep .1; i=$((i+1)); done
    ! kill -0 "$1" 2>/dev/null
}
# Accounts (other than this one) whose ssh forwards <port>: on a shared Mac the
# second account must use PROXY_MODE shared instead of running its own tunnel.
_port_other_account() {  # <port> -> user name(s)
    ps -axo uid=,user=,command= 2>/dev/null | awk -v me="$(id -u)" -v p="$1" '
        $1 != me && $3 ~ /(^|\/)ssh$/ {
            line = " " $0 " "
            if (line ~ (" -[LD] ?([^ ]*:)?" p "[: ]") || line ~ (" -[LD]" p "[: ]")) print $2
        }' | sort -u | tr '\n' ' ' | sed 's/ $//'
}
_other_account_hint() {  # <port> -> one line, or nothing
    local who
    who=$(_port_other_account "$1")
    [ -n "$who" ] || return 1
    echo "Account '$who' runs its own proxy tunnel on port $1. On a shared computer only one account owns the tunnel: in '$who', run 'cc-stop --force', then 'proxy-config set PROXY_MODE shared'."
}

_is_ssh_name() {
    case "$1" in ssh|*/ssh) return 0 ;; *) return 1 ;; esac
}

# Number of non-empty lines in $1 (portable: mac's wc pads with spaces).
_count() {
    printf '%s\n' "$1" | sed '/^$/d' | wc -l | tr -d ' '
}

# Only the ssh PIDs listening on a port.
_ssh_listeners() {
    local p
    for p in $(_listeners "$1"); do
        _is_ssh_name "$(_proc_name "$p")" || continue
        # On a gateway route only the ssh with the route's own forwards is the tunnel.
        [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" != relay ] || _relay_pid_ours "$p" || continue
        echo "$p"
    done
}

# First free port at or after $1 (fails if none within 20).
_find_free_port() {
    local p=$1 end=$(( $1 + 20 ))
    while [ "$p" -lt "$end" ]; do
        if ! _port_in_use "$p"; then
            echo "$p"
            return 0
        fi
        p=$((p+1))
    done
    return 1
}

# Classify what holds the tunnel ports, so callers can HEAL instead of guessing.
# Prints: "ok|down|stale|foreign [pid] [command] [http_port]"
#   ok      - our ssh tunnel is up; the 4th field is where the HTTP forward
#             actually listens (may be a fallback port like 8081)
#   down    - no tunnel, configured HTTP port is free
#   stale   - a broken leftover ssh holds a tunnel port - safe to kill/restart
#   foreign - a NON-ssh app holds the HTTP port - never killed; callers fall
#             back to another port instead
# Anchored on the SOCKS port: its ssh owner identifies OUR tunnel even when the
# HTTP forward went to a fallback port in an earlier shell.
_tunnel_health() {
    local socks_pids http_pids pid name other
    socks_pids=$(_listeners "$CLAUDE_SOCKS_PORT")
    if [ "$(_count "$socks_pids")" -eq 1 ]; then
        pid=$socks_pids
        name=$(_proc_name "$pid")
        if _is_ssh_name "$name"; then
            # A gateway route never adopts an ssh with other forwards (it may be a -D tunnel).
            if ! { [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" != relay ] || _relay_pid_ours "$pid"; }; then echo "foreign $pid $name"; return; fi
            other=$(_pid_listen_ports "$pid" | grep -vx "$CLAUDE_SOCKS_PORT")
            if [ "$(_count "$other")" -eq 1 ]; then
                echo "ok $pid $name $other"
            elif printf '%s\n' "$other" | grep -qx "$CLAUDE_HTTP_PORT"; then
                echo "ok $pid $name $CLAUDE_HTTP_PORT"
            else
                echo "stale $pid $name"
            fi
            return
        fi
    fi

    # No healthy ssh anchor - classify whatever sits on the configured HTTP port.
    http_pids=$(_listeners "$CLAUDE_HTTP_PORT")
    if [ -z "$http_pids" ]; then
        echo "down"
        return
    fi
    pid=$(printf '%s\n' "$http_pids" | head -1)
    name=$(_proc_name "$pid")
    if _is_ssh_name "$name" && { [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" != relay ] || _relay_pid_ours "$pid"; }; then
        echo "stale $pid $name"
    else
        echo "foreign $pid ${name:-unknown}"
    fi
}

# Does the proxy on a local port actually answer? A listening port is not enough:
# after sleep / a Wi-Fi change ssh can keep the port open while the link is dead.
# Prints: "ok|proxy|dead <curl exit> <CONNECT code> <HTTP code>"
#   ok    - api.anthropic.com answered through the proxy
#   proxy - the VM's proxy answered but the request still failed (refused CONNECT,
#           slow upstream ...) - the TUNNEL is fine, restarting it won't help
#   dead  - nothing came back at all - tunnel hung, or nothing on the VM's proxy port
_proxy_probe() {  # <local port> [timeout seconds]
    local out rc cc hc
    out=$(curl -s -o /dev/null --max-time "${2:-8}" -w '%{http_connect} %{http_code}' \
          -x "http://127.0.0.1:$1" https://api.anthropic.com/ 2>/dev/null)
    rc=$?
    read -r cc hc <<< "$out"
    cc=${cc:-000}; hc=${hc:-000}
    if [ $rc -eq 0 ]; then
        echo "ok $rc $cc $hc"
    elif [ "$cc" != "000" ] || [ "$hc" != "000" ]; then
        echo "proxy $rc $cc $hc"
    else
        echo "dead $rc 000 000"
    fi
}

# ssh arguments that reach the main server: key/port only when set explicitly,
# then the destination. Result in the array _CP_SSH_DEST.
_ssh_dest_args() {
    _CP_SSH_DEST=()
    [ -n "$CLAUDE_SSH_KEY" ] && _CP_SSH_DEST+=(-i "$CLAUDE_SSH_KEY" -p "$CLAUDE_SSH_PORT")
    if [ -n "$CLAUDE_SSH_USER" ]; then _CP_SSH_DEST+=("$CLAUDE_SSH_USER@$CLAUDE_SSH_HOST"); else _CP_SSH_DEST+=("$CLAUDE_SSH_HOST"); fi
}

# The full ssh command line of the main tunnel (without -f). Result in _CP_SSH_ARGS.
# ServerAlive 15s x 3: a dead link makes ssh exit within ~45s (was 3 minutes).
# A gateway route (relay) forwards both local ports to listeners on the server
# and has no -D. A route that fails _socks_route_check gives no command at all.
_tunnel_ssh_args() {
    _CP_SSH_ARGS=()
    _socks_route_check || return 1
    _ssh_dest_args
    _CP_SSH_ARGS=(-N -C)
    if [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" = relay ]; then
        _CP_SSH_ARGS+=(-L "127.0.0.1:${CLAUDE_HTTP_PORT}:127.0.0.1:${CLAUDE_REMOTE_PROXY_PORT}"
                       -L "127.0.0.1:${CLAUDE_SOCKS_PORT}:127.0.0.1:${CLAUDE_REMOTE_SOCKS_PORT}")
    else
        _CP_SSH_ARGS+=(-L "${CLAUDE_HTTP_PORT}:127.0.0.1:${CLAUDE_REMOTE_PROXY_PORT}" -D "${CLAUDE_SOCKS_PORT}")
    fi
    _CP_SSH_ARGS+=(
        -o ServerAliveInterval=15
        -o ServerAliveCountMax=3
        -o ConnectTimeout=15
        -o ExitOnForwardFailure=yes
        -o StrictHostKeyChecking=accept-new
        ${_CP_SSH_DEST[@]+"${_CP_SSH_DEST[@]}"})
}

# BEGIN PROXY RECOVERY
# @PLATFORM_ADAPTERS@
# State is data, never sourced/evaluated. Fields: phase/start/observed/notice/
# retries/next-retry/generation/failure/event. No application PID is signalled.
_recovery_now() {
    _platform_uptime
}
_recovery_step() {
    local phase=healthy start=- observed=0 notice=0 retries=0 next=0 gen=0 failure=healthy old_event kind event=none now="$3" grace="$4"
    [ -z "$1" ] || IFS='|' read -r phase start observed notice retries next gen failure old_event <<< "$1"
    IFS='|' read -r kind _ <<< "$2"
    [ "$now" -ge "$observed" ] || now=$observed
    if [ "$kind" = healthy ]; then
        if [ "$phase" != healthy ]; then event=restored; gen=$((gen+1)); fi
        phase=healthy; start=-; failure=healthy; retries=0; next=0
    else
        failure=$kind
        if [ "$phase" = healthy ]; then phase=recovering; start=$now; event=lost
        elif [ "$phase" = recovering ] && [ $((now-start)) -ge "$grace" ]; then phase=prolonged; event=prolonged
        elif [ $((now-notice)) -ge "${CLAUDE_WATCHDOG_PROGRESS_INTERVAL:-30}" ]; then event=progress; fi
        if [ "$event" != none ]; then notice=$now; gen=$((gen+1)); fi
    fi
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$phase" "$start" "$now" "$notice" "$retries" "$next" "$gen" "$failure" "$event"
}
_recovery_message() {  # <event> [pid|name|port, for takeover]
    local pid name port
    case "$1" in
        takeover)
            IFS='|' read -r pid name port <<< "${2:-}"
            echo "Another program (${name:-unknown}, PID $pid) took proxy port $port while the tunnel was down. Claude/Codex traffic may go to it - exit this session now; nothing was stopped." ;;
        lost) echo 'Proxy connection lost. Retrying; proxy settings remain enabled.' ;;
        prolonged) echo 'Proxy is still unavailable. Your session has not been terminated. Keep retrying, or exit normally and resume later.' ;;
        restored) echo 'Proxy connection restored. Your session is still running. Retry any failed request if the application did not retry it automatically.' ;;
        progress) echo 'Proxy recovery is still in progress; retrying without closing your session.' ;;
    esac
}
_recovery_probe() {
    local endpoint out rc cc hc kind=tunnel timeout="${CLAUDE_WATCHDOG_PROBE_TIMEOUT:-3}"
    case "$1" in claude) endpoint=https://api.anthropic.com/ ;; codex) endpoint=https://api.openai.com/ ;; *) return 2;; esac
    if out=$(curl -q -sS -o /dev/null --connect-timeout 2 --max-time "$timeout" --noproxy '' --proxy "http://127.0.0.1:$2" -w '%{http_connect} %{http_code}' "$endpoint" 2>/dev/null); then rc=0; else rc=$?; fi
    read -r cc hc <<< "$out"; cc=${cc:-000}; hc=${hc:-000}
    if [ "$rc" -eq 0 ] && [ "$cc" = 200 ] && [ "$hc" != 000 ]; then kind=healthy
    elif [ "$cc" != 000 ] && [ "$cc" != 200 ]; then kind=proxy
    elif [ "$cc" = 200 ]; then kind=proxy
    else
        # A second, explicitly proxied transport proves whether SSH still works.
        if out=$(curl -q -sS -o /dev/null --connect-timeout 2 --max-time "$timeout" --noproxy '' --proxy '' --socks5-hostname "127.0.0.1:$3" -w '%{http_code}' "$endpoint" 2>/dev/null); then kind=proxy; fi
    fi
    printf '%s|%s|%s|%s|%s\n' "$kind" "$rc" "$cc" "$hc" "$kind"
}
_recovery_process_identity() {
    case "$1" in ''|*[!0-9]*) return 1;; esac
    kill -0 "$1" 2>/dev/null || return 1
    _platform_process_start "$1"
}
_recovery_owner_pid() {
    local pid stamp actual
    [ -r "$1/lock/owner" ] || return 1
    { read -r pid; read -r stamp; } < "$1/lock/owner"
    actual=$(_recovery_process_identity "$pid") || return 1
    [ -n "$stamp" ] && [ "$stamp" = "$actual" ] || return 1
    echo "$pid"
}
_recovery_claim() {
    local dir="$1" pid="$2" stamp candidate snapshot current token gate
    stamp=$(_recovery_process_identity "$pid") || return 1
    mkdir -p "$dir/lock" || return 1
    candidate=$(umask 077; mktemp "$dir/claim.XXXXXX") || return 1
    printf '%s\n%s\n' "$pid" "$stamp" > "$candidate"
    if ln "$candidate" "$dir/lock/owner" 2>/dev/null; then rm -f "$candidate"; return 0; fi
    snapshot=$(cat "$dir/lock/owner" 2>/dev/null) || { rm -f "$candidate"; return 1; }
    if _recovery_owner_pid "$dir" >/dev/null; then rm -f "$candidate"; return 1; fi
    # One reaper for this exact stale generation. Keep its tombstone so a late
    # observer cannot remove a replacement owner's lease. No empty lease window
    # exists during publication: link(2) atomically publishes PID and identity.
    token=$(printf '%s' "$snapshot" | cksum | awk '{print $1}')
    gate="$dir/reaped.$token"
    if ! mkdir "$gate" 2>/dev/null; then rm -f "$candidate"; return 1; fi
    current=$(cat "$dir/lock/owner" 2>/dev/null) || current=''
    if [ "$current" != "$snapshot" ]; then rm -f "$candidate"; return 1; fi
    rm -f "$dir/lock/owner"
    if ln "$candidate" "$dir/lock/owner" 2>/dev/null; then rm -f "$candidate"; return 0; fi
    rm -f "$candidate"; return 1
}
_recovery_release() {
    local pid
    pid=$(_recovery_owner_pid "$1") || return 0
    [ "$pid" = "$2" ] || return 1
    rm -f "$1/lock/owner"; rmdir "$1/lock" 2>/dev/null || :
}
_recovery_signal_owned() {
    local actual
    actual=$(_recovery_process_identity "$1") || return 1
    [ -n "$2" ] && [ "$actual" = "$2" ] || return 1
    kill -TERM "$1" 2>/dev/null
}
# Stop the owner's own ssh without ever blocking on it: a stopped or wedged ssh
# leaves SIGTERM pending, and 'wait' on it would hang the owner - and recovery for
# every terminal. TERM, then KILL after 5s. A zombie (exited, not yet reaped) is gone.
_recovery_stop_ssh() {  # <pid> <start identity>
    local i=0
    _recovery_signal_owned "$1" "$2" || return 0
    while [ "$(_recovery_process_identity "$1" 2>/dev/null)" = "$2" ] && [ "$i" -lt 50 ]; do
        case "$(ps -o stat= -p "$1" 2>/dev/null)" in Z*) break;; esac
        sleep .1; i=$((i+1))
    done
    if [ "$i" -ge 50 ]; then kill -KILL "$1" 2>/dev/null || :; fi
    wait "$1" 2>/dev/null || :
}
_recovery_retry_record() { printf '%s\n' "$1" | awk -F'|' -v OFS='|' -v n="$2" -v t="$3" '{$5=n;$6=t;print}'; }
_recovery_root() { echo "${XDG_STATE_HOME:-$HOME/.local/state}/claude-proxy/recovery"; }
# One owner per user and slot. The slot is 'main' (the default node on the main
# ports). It must NOT depend on host or ports: a terminal with stale settings
# would otherwise get its own owner and fight the live one for the same ports.
_recovery_identity() {
    local root slot="${1:-main}"
    root=$(_recovery_root)
    (umask 077; mkdir -p "$root/$slot") || return 1
    chmod 700 "$root" "$root/$slot" || return 1
    printf '%s/%s\n' "$root" "$slot"
}
# The live owner publishes the tunnel it runs as key=value lines. Read back as
# literal text (never eval'd), so a value cannot execute anything.
# 2.14 adds mode/rsocks (the SOCKS side, see _socks_route_check).
_recovery_record_write() {
    _recovery_write "$1/tunnel.rec" "$(printf 'host=%s\nuser=%s\nport=%s\nkey=%s\nhttp=%s\nsocks=%s\nremote=%s\nmode=%s\nrsocks=%s' \
        "$CLAUDE_SSH_HOST" "$CLAUDE_SSH_USER" "$CLAUDE_SSH_PORT" "$CLAUDE_SSH_KEY" \
        "$CLAUDE_HTTP_PORT" "$CLAUDE_SOCKS_PORT" "$CLAUDE_REMOTE_PROXY_PORT" \
        "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" "${CLAUDE_REMOTE_SOCKS_PORT:-0}")" rec
}
# Is this ssh command line (from ps) the tunnel of the current settings? Used
# where no owner record tells: both forwards must be there. For a gateway route
# the server must match too and a -D anywhere disqualifies it, so an ordinary
# tunnel that happens to sit on the same ports is never taken for the route.
_ssh_cmd_is_tunnel() {  # <command line>
    local cmd=" $1 "
    if [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" != relay ]; then
        case "$cmd" in *" -L $CLAUDE_HTTP_PORT:127.0.0.1:"*" -D $CLAUDE_SOCKS_PORT "*) return 0;; esac
        return 1
    fi
    _socks_route_check 2>/dev/null || return 1
    case "$cmd" in *" -D "*|*" -D"[0-9]*) return 1;; esac
    case "$cmd" in
        *" -L 127.0.0.1:$CLAUDE_HTTP_PORT:127.0.0.1:$CLAUDE_REMOTE_PROXY_PORT -L 127.0.0.1:$CLAUDE_SOCKS_PORT:127.0.0.1:$CLAUDE_REMOTE_SOCKS_PORT "*" $CLAUDE_SSH_HOST ") return 0;;
    esac
    return 1
}
# On a gateway route: is this PID the route's ssh, by its command line?
_relay_pid_ours() {  # <pid>
    # -ww: without it ps cuts the line at COLUMNS, and the route's own ssh would look foreign.
    _ssh_cmd_is_tunnel "$(ps -ww -p "$1" -o command= 2>/dev/null)"
}
# Does the registry name this gateway in a line's first field, valid or not? Such
# a name is never used as a plain ssh alias: with a damaged registry (or an alias
# of the same name added later) it would become an ssh -D tunnel on the
# gateway's own local ports, and leave from the server's address unnoticed.
_gateway_name_reserved() {  # <name>
    local file="${CLAUDE_PROXY_GATEWAYS:-}"
    [ -n "$1" ] && [ -n "$file" ] && [ -f "$file" ] || return 1
    awk -v want="$1" 'BEGIN { want = tolower(want) }
        { sub(/\r$/, ""); if ($1 != "" && $1 !~ /^#/ && tolower($1) == want) found = 1 }
        END { exit !found }' "$file"
}
# For a gateway node: are its two local ports held by its own ssh? The owner's
# published ssh, or one with exactly this route's forwards. Anything else on the
# ports would carry the traffic somewhere else, so nothing is sent through it.
_gateway_ports_owned() (  # <node> <owner dir>
    _node_ctx "$1" >/dev/null 2>&1 || exit 1
    [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" = relay ] || exit 0
    own='' stamp=''
    if IFS='|' read -r own stamp < "$2/ssh.pid" 2>/dev/null; then
        [ -n "$stamp" ] && [ "$(_recovery_process_identity "$own" 2>/dev/null)" = "$stamp" ] || own=''
    fi
    for port in "$CLAUDE_HTTP_PORT" "$CLAUDE_SOCKS_PORT"; do
        for pid in $(_listeners "$port"); do
            [ "$pid" = "$own" ] && continue
            _relay_pid_ours "$pid" && continue
            echo "[Err] Gateway '$1': $(_proc_name "$pid" || :) (PID $pid) is on local port $port, and it is not this gateway's tunnel. Nothing was sent through it." >&2
            echo "      Close that program, then: proxy-restart $1" >&2
            exit 1
        done
        if [ -z "$(_listeners "$port")" ] && _port_bound "$port"; then
            echo "[Err] Gateway '$1': another user's program is on local port $port, and it is not this gateway's tunnel. Nothing was sent through it." >&2
            exit 1
        fi
    done
    exit 0
)
# A server that does not permit the forward says so only when a connection is
# opened: then ssh writes 'administratively prohibited' and stays up.
_gateway_forward_blocked() (  # <node> <owner dir>
    grep -q 'administratively prohibited' "$2/ssh.err" 2>/dev/null || exit 1
    _node_ctx "$1" >/dev/null 2>&1 || :
    echo "[Err] Gateway '$1': the server refuses the port forward for your login (ssh: administratively prohibited)." >&2
    echo "      Ask the server's administrator to permit the two gateway ports for your account: PermitOpen 127.0.0.1:$CLAUDE_REMOTE_PROXY_PORT 127.0.0.1:${CLAUDE_REMOTE_SOCKS_PORT:-0}" >&2
    exit 0
)
# The SOCKS side of a tunnel is 'dynamic' (ssh -D, remote SOCKS port 0) or
# 'relay' (a second -L to the server's SOCKS listener: a gateway route). Every
# other combination is refused, with the reason on stderr: a damaged setting
# or record must never turn a gateway route into a -D tunnel, which would leave
# from the server's own address.
_socks_route_check() {  # [mode] [remote socks port] [ssh host] [remote http port]; default: the current settings
    local mode="${1-${CLAUDE_SSH_SOCKS_MODE:-dynamic}}" rsocks="${2-${CLAUDE_REMOTE_SOCKS_PORT:-0}}"
    local host="${3-${CLAUDE_SSH_HOST:-}}" remote="${4-${CLAUDE_REMOTE_PROXY_PORT:-}}" p
    if [ "$mode" = dynamic ] && [ "$rsocks" = 0 ]; then return 0; fi
    if [ "$mode" != relay ]; then
        echo '[Err] SSH_SOCKS_MODE must be dynamic (with REMOTE_SOCKS_PORT 0) or relay. No tunnel was started. Fix: proxy-config edit, or choose the route again with proxy-nodes use <name>.' >&2
        return 1
    fi
    case "$host" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*)
        echo '[Err] A gateway route needs an ssh alias from ~/.ssh/config as its server. No tunnel was started.' >&2
        return 1;;
    esac
    for p in "$remote" "$rsocks"; do
        case "$p" in ''|*[!0-9]*|0*) p=''; esac
        if [ -z "$p" ] || [ "${#p}" -gt 5 ] || [ "$p" -gt 65535 ]; then
            echo '[Err] A gateway route needs the server HTTP and SOCKS ports, each from 1 to 65535. No tunnel was started.' >&2
            return 1
        fi
    done
    if [ "$remote" = "$rsocks" ]; then
        echo '[Err] A gateway route needs two different server ports for HTTP and SOCKS. No tunnel was started.' >&2
        return 1
    fi
}
_recovery_record_get() { sed -n "s/^$2=//p" "$1/tunnel.rec" 2>/dev/null | head -1; }
# A terminal whose settings are stale (old conf, fallback port, another node)
# must use the tunnel that is actually running, not recompute its own.
# Adopts only while the owner is live; otherwise changes nothing.
_proxy_shared() { [ "${CLAUDE_PROXY_MODE:-managed}" = shared ]; }
_proxy_socks_ready() {
    curl -q -sS -o /dev/null --connect-timeout 2 --max-time "${CLAUDE_WATCHDOG_PROBE_TIMEOUT:-3}" \
        --noproxy= --proxy= --socks5-hostname "127.0.0.1:$1" https://api.anthropic.com/ >/dev/null 2>&1
}
_recovery_adopt() {
    _proxy_shared && return 1
    local dir="${1:-}" v
    [ -n "$dir" ] || dir=$(_recovery_identity) || return 1
    _recovery_owner_pid "$dir" >/dev/null || return 1
    [ -r "$dir/tunnel.rec" ] || return 1
    v=$(_recovery_record_get "$dir" host);   [ -z "$v" ] || CLAUDE_SSH_HOST=$v
    CLAUDE_SSH_USER=$(_recovery_record_get "$dir" user)
    v=$(_recovery_record_get "$dir" port);   [ -z "$v" ] || CLAUDE_SSH_PORT=$v
    CLAUDE_SSH_KEY=$(_recovery_record_get "$dir" key)
    v=$(_recovery_record_get "$dir" http);   [ -z "$v" ] || CLAUDE_HTTP_PORT=$v
    v=$(_recovery_record_get "$dir" socks);  [ -z "$v" ] || CLAUDE_SOCKS_PORT=$v
    v=$(_recovery_record_get "$dir" remote); [ -z "$v" ] || CLAUDE_REMOTE_PROXY_PORT=$v
    # The route is the record's, never this shell's own: a record from before 2.14
    # has no route lines and is an ssh -D tunnel. A damaged route is kept as
    # 'invalid', which _tunnel_ssh_args refuses, so it cannot restart as -D.
    CLAUDE_SSH_SOCKS_MODE=$(_recovery_record_get "$dir" mode)
    CLAUDE_REMOTE_SOCKS_PORT=$(_recovery_record_get "$dir" rsocks)
    if [ -z "$CLAUDE_SSH_SOCKS_MODE$CLAUDE_REMOTE_SOCKS_PORT" ]; then
        CLAUDE_SSH_SOCKS_MODE=dynamic CLAUDE_REMOTE_SOCKS_PORT=0
    elif ! _socks_route_check 2>/dev/null; then
        CLAUDE_SSH_SOCKS_MODE=invalid CLAUDE_REMOTE_SOCKS_PORT=0
    fi
    export CLAUDE_SSH_HOST CLAUDE_SSH_USER CLAUDE_SSH_PORT CLAUDE_SSH_KEY \
           CLAUDE_HTTP_PORT CLAUDE_SOCKS_PORT CLAUDE_REMOTE_PROXY_PORT \
           CLAUDE_SSH_SOCKS_MODE CLAUDE_REMOTE_SOCKS_PORT
}
# Why an ssh exited, from its own stderr: auth|hostkey|forward|network|unknown.
# Auth and hostkey failures will not heal by retrying, so the owner waits longer
# for them; network trouble retries at the normal pace.
_recovery_ssh_class() {
    local f="$1"
    [ -s "$f" ] || { echo unknown; return; }
    if grep -qiE 'host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED' "$f"; then echo hostkey
    elif grep -qiE 'permission denied|too many authentication failures|load key|no such identity|bad permissions' "$f"; then echo auth
    elif grep -qiE 'address already in use|cannot listen to port|could not request local forwarding|forwarding failed' "$f"; then echo forward
    elif grep -qiE 'timed out|could not resolve|connection refused|no route to host|network is unreachable|connection closed|connection reset|broken pipe' "$f"; then echo network
    else echo unknown
    fi
}
_recovery_ssh_hint() {  # <class> <server>
    case "$1" in
        auth)    echo "SSH login to $2 was refused - load your key (ssh-add <key>) or check the user name, then 'proxy-restart'." ;;
        hostkey) echo "The host key of $2 changed. If your admin expected that: ssh-keygen -R $2, then run 'ssh $2' once." ;;
        forward) echo "A tunnel port is held by another program - see 'proxy-status'." ;;
        network) echo "Cannot reach $2 - network down, Wi-Fi changed, or the server is offline. Retrying." ;;
        *)       echo "ssh to $2 exited without a known reason - see $CLAUDE_TUNNEL_LOG" ;;
    esac
}
# Last exit reason, as 'class|time|last stderr line' (read by proxy-status and terminals).
_recovery_ssh_note() {  # <dir> <class> <now>
    local last
    last=$(tail -n 1 "$1/ssh.err" 2>/dev/null | tr -d '\r|')
    _recovery_write "$1/ssh.status" "$2|$3|$last" ssh
}
_recovery_status() { case "$2" in claude|codex) cat "$1/$2.state" 2>/dev/null;; *) return 1;; esac; }
_recovery_write() {
    local target="$1" value="$2" tmp="$1.tmp.$3"
    (umask 077; printf '%s\n' "$value" > "$tmp") && mv -f "$tmp" "$target"
}
_recovery_owner_stop() {
    local pid stamp dir="$1" i=0
    # Revoke first: even if the monitor is between retries it cannot respawn.
    : > "$dir/stopped"
    if pid=$(_recovery_owner_pid "$dir"); then
        stamp=$(sed -n '2p' "$dir/lock/owner")
        _recovery_signal_owned "$pid" "$stamp" || :
        while _recovery_owner_pid "$dir" >/dev/null && [ "$i" -lt 100 ]; do sleep .1; i=$((i+1)); done
        _recovery_owner_pid "$dir" >/dev/null && return 1
    fi
    return 0
}
# A tunnel started by an older profile (ssh on our ports, nothing that can heal it)
# is replaced by one with an owner, on the same ports. Only that ssh and the old
# watchdog are stopped; a foreign program on the ports is never touched.
_recovery_migrate() {
    local i=0 state port pid name key hint
    # As for nodes: a non-ssh program, or one this account can't see (another
    # user's), is never mistaken for an old tunnel.
    for port in "$CLAUDE_HTTP_PORT" "$CLAUDE_SOCKS_PORT"; do
        if [ "$port" = "$CLAUDE_HTTP_PORT" ]; then key=HTTP_PORT; else key=SOCKS_PORT; fi
        for pid in $(_listeners "$port"); do
            name=$(_proc_name "$pid")
            _is_ssh_name "$name" && { [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" != relay ] || _relay_pid_ours "$pid"; } && continue
            echo "[Err] ${name:-another program} (PID $pid) is on port $port, which the tunnel uses. Close it, or move the tunnel: proxy-config set $key <free port>" >&2
            return 1
        done
        if [ -z "$(_listeners "$port")" ] && _port_bound "$port"; then
            if hint=$(_other_account_hint "$port"); then echo "[Err] $hint" >&2
            else echo "[Err] Another user's program is on port $port, which the tunnel uses. Move the tunnel: proxy-config set $key <free port>" >&2; fi
            return 1
        fi
    done
    state=$(_tunnel_health | awk '{print $1}')
    case "$state" in
        ok|stale|down) ;;
        *) echo "[Err] Port $CLAUDE_HTTP_PORT or $CLAUDE_SOCKS_PORT is used by another program - see proxy-status." >&2; return 1 ;;
    esac
    echo '[Upgrade] Replacing the tunnel from an older profile with a self-healing one on the same ports (open sessions reconnect within seconds).' >&2
    tunnel-stop >/dev/null 2>&1 || { echo '[Err] The old tunnel could not be stopped - run proxy-status --fix.' >&2; return 1; }
    while { _port_in_use "$CLAUDE_HTTP_PORT" || _port_in_use "$CLAUDE_SOCKS_PORT"; } && [ "$i" -lt 50 ]; do sleep .1; i=$((i+1)); done
    if _port_in_use "$CLAUDE_HTTP_PORT" || _port_in_use "$CLAUDE_SOCKS_PORT"; then
        echo "[Err] Ports $CLAUDE_HTTP_PORT / $CLAUDE_SOCKS_PORT did not free up after the old tunnel stopped - run proxy-status --fix." >&2
        return 1
    fi
}
# A tunnel left on a node's ports by 2.9 'chrome-proxy <node>' (an ssh with no
# owner) is replaced. Anything that is not ssh is refused and never touched.
_recovery_migrate_node() {
    local port pid name fix i=0 found=0
    for port in "$CLAUDE_HTTP_PORT" "$CLAUDE_SOCKS_PORT"; do
        if [ "$port" = "$CLAUDE_HTTP_PORT" ]; then fix="NODE_HTTP_BASE $((port + 100))"; else fix="NODE_SOCKS_BASE $((port + 100))"; fi
        for pid in $(_listeners "$port"); do
            name=$(_proc_name "$pid")
            case "$name" in ssh|*/ssh) if { [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" != relay ] || _relay_pid_ours "$pid"; }; then found=1; continue; fi;; esac
            echo "[Err] ${name:-another program} (PID $pid) is on port $port, which this node's tunnel uses. Close it, or move the node ports: proxy-config set $fix" >&2
            return 1
        done
        if [ -z "$(_listeners "$port")" ] && _port_bound "$port"; then
            echo "[Err] Another user's program is on port $port, which this node's tunnel uses. Move the node ports: proxy-config set $fix" >&2
            return 1
        fi
    done
    [ "$found" -eq 1 ] || return 0
    echo "[Upgrade] Replacing the Chrome tunnel to $CLAUDE_SSH_HOST from an older profile with a self-healing one on the same ports." >&2
    for port in "$CLAUDE_HTTP_PORT" "$CLAUDE_SOCKS_PORT"; do
        for pid in $(_listeners "$port"); do kill "$pid" 2>/dev/null || :; done
    done
    while { _port_in_use "$CLAUDE_HTTP_PORT" || _port_in_use "$CLAUDE_SOCKS_PORT"; } && [ "$i" -lt 50 ]; do sleep .1; i=$((i+1)); done
    if _port_in_use "$CLAUDE_HTTP_PORT" || _port_in_use "$CLAUDE_SOCKS_PORT"; then
        echo "[Err] The old tunnel on ports $CLAUDE_HTTP_PORT / $CLAUDE_SOCKS_PORT did not stop - run proxy-status --fix." >&2
        return 1
    fi
}
# Start (or find) the owner of the default node, or of <node> on its own ports.
# A node's owner runs in a subshell with the node's settings, so this shell keeps its own.
_recovery_owner_start() {  # [provider] [node]
    local slot=main
    if [ -n "${2:-}" ]; then slot=$(_node_slot "$2") || return 1; fi
    if [ "$slot" != main ]; then
        ( _node_ctx "$2" || exit 1; _recovery_slot_start "$slot" )
        return
    fi
    _recovery_slot_start main
}
# A dead owner record can hide live loops: under zsh with a trap set, 2.11.1 and
# older recorded a helper's PID, so their loops are invisible to tunnel-stop and
# keep restarting ssh. Every loop leaves at its next check of 'stopped'; a session
# entry for this shell ends their idle sleep so that check comes within seconds.
_recovery_drain_stale() {  # <dir>
    local dir="$1"
    [ -e "$dir/lock/owner" ] || return 0
    echo '[Upgrade] Stopping tunnel loops left by an older profile (a few seconds) ...' >&2
    (umask 077; mkdir -p "$dir/sessions") || return 1
    : > "$dir/stopped"
    _recovery_process_identity $$ > "$dir/sessions/$$" || :
    sleep $(( ${CLAUDE_WATCHDOG_INTERVAL:-5} + 2 ))
    rm -f "$dir/sessions/$$"
}
_recovery_slot_start() {  # <slot>
    local dir pid i=0
    dir=$(_recovery_identity "$1") || return 1
    if ! _recovery_owner_pid "$dir" >/dev/null; then
        _recovery_drain_stale "$dir" || return 1
        if [ "$1" != main ]; then
            _recovery_migrate_node || return 1
        elif _legacy_watchdog_pid >/dev/null 2>&1 || _port_in_use "$CLAUDE_HTTP_PORT" || _port_in_use "$CLAUDE_SOCKS_PORT"; then
            _recovery_migrate || return 1
        fi
        rm -f "$dir/stopped"
        ( _recovery_worker "$dir" ) </dev/null >>"$CLAUDE_TUNNEL_LOG" 2>&1 &
        disown 2>/dev/null || :
        while ! _recovery_owner_pid "$dir" >/dev/null && [ "$i" -lt 30 ]; do sleep .1; i=$((i+1)); done
        _recovery_owner_pid "$dir" >/dev/null || return 1
    fi
    echo "$dir"
}
# First listener on a tunnel port that is not our ssh, as 'pid|name|port'.
# A socket with no visible PID (another user's) counts only while our ssh is
# down - otherwise it is our own forward, seen without lsof.
_recovery_port_conflict() {  # <owned ssh pid>
    local pid port alive=0
    _recovery_process_identity "$1" >/dev/null 2>&1 && alive=1
    for port in "$CLAUDE_HTTP_PORT" "$CLAUDE_SOCKS_PORT"; do
        for pid in $(_listeners "$port"); do
            [ "$pid" = "$1" ] || { printf '%s|%s|%s\n' "$pid" "$(_proc_name "$pid" | tr -d '|')" "$port"; return 0; }
        done
        if [ "$alive" -eq 0 ] && [ -z "$(_listeners "$port")" ] && _port_bound "$port"; then
            printf "%s|another user's program|%s\n" - "$port"; return 0
        fi
    done
    return 1
}
_recovery_worker() {
    local dir="$1" me spid='' stamp='' sshat=0 connecting now next=0 delay=2 retries=0 fails=0 provider sample state old event gen prior all_tunnel all_healthy conflict
    local takeover cinfo conflict_seen='' port hint
    local classified=1 sshclass='' lastclass=''
    local desktop_backend desktop_state='' desktop_event=none desktop_result=not-tested cs xs scope desktop_warned=0 desktop_notice
    # 'exec' is required: with any trap set (TRAPWINCH / trap WINCH from oh-my-zsh,
    # iTerm, p10k ...) zsh forks inside $( ) instead of exec'ing sh, so $PPID was a
    # helper that exits at once - the owner looked dead and every new tab replaced it.
    me=$(exec sh -c 'echo $PPID')
    _recovery_claim "$dir" "$me" || return 0
    # A damaged route (see _socks_route_check) gets no ssh and no owner: the reason is in the log.
    if ! _tunnel_ssh_args; then _recovery_release "$dir" "$me"; return 1; fi
    _recovery_record_write "$dir"
    trap '' HUP
    trap '_recovery_stop_ssh "$spid" "$stamp"; rm -f "$dir/ssh.status" "$dir/takeover" "$dir/ssh.pid"; _recovery_release "$dir" "$me"; exit 0' TERM INT
    desktop_backend=$(_recovery_desktop_backend)
    [ "$desktop_backend" != off ] || desktop_result=off
    while [ ! -e "$dir/stopped" ]; do
        now=$(_recovery_now)
        conflict=0 takeover=0
        if cinfo=$(_recovery_port_conflict "$spid"); then
            conflict=1
            # A new program on our port is announced once, loudly; it is never killed.
            if [ "$cinfo" != "$conflict_seen" ]; then takeover=1; conflict_seen=$cinfo; _recovery_write "$dir/takeover" "$cinfo" "$me"; fi
        else
            conflict_seen=''; rm -f "$dir/takeover"
        fi
        if [ "$classified" -eq 0 ] && ! _recovery_process_identity "$spid" >/dev/null; then
            # The ssh we started has exited: record why before deciding on a retry.
            sshclass=$(_recovery_ssh_class "$dir/ssh.err")
            _recovery_ssh_note "$dir" "$sshclass" "$now"
            if [ "$sshclass" != "$lastclass" ]; then
                echo "[ssh] $sshclass: $(_recovery_ssh_hint "$sshclass" "$CLAUDE_SSH_HOST")"
                if [ -s "$dir/ssh.err" ]; then tail -n 5 "$dir/ssh.err" | sed 's/^/[ssh]   /'; fi
                lastclass=$sshclass
            fi
            classified=1
            case "$sshclass" in auth|hostkey) next=$((now+${CLAUDE_WATCHDOG_MAX_BACKOFF:-30}));; esac
        fi
        if ! _recovery_process_identity "$spid" >/dev/null; then
            if [ "$now" -ge "$next" ] && [ "$conflict" -eq 0 ]; then
                ssh -o BatchMode=yes ${_CP_SSH_ARGS[@]+"${_CP_SSH_ARGS[@]}"} 2>"$dir/ssh.err" & spid=$!
                classified=0
                stamp=$(_recovery_process_identity "$spid") || stamp=''; sshat=$now
                # Published so launch checks can tell our ssh from anything else on the port.
                _recovery_write "$dir/ssh.pid" "$spid|$stamp" "$me"
                retries=$((retries+1)); next=$((now+delay))
                delay=$((delay*2)); [ "$delay" -le "${CLAUDE_WATCHDOG_MAX_BACKOFF:-30}" ] || delay=${CLAUDE_WATCHDOG_MAX_BACKOFF:-30}
            fi
        fi
        # A live ssh younger than the grace may still be connecting: its dead
        # checks are neither an outage notice nor a reason to kill it.
        connecting=0
        if [ $((now-sshat)) -lt "${CLAUDE_WATCHDOG_STARTUP_GRACE:-20}" ] && _recovery_process_identity "$spid" >/dev/null; then connecting=1; fi
        all_tunnel=1 all_healthy=1
        for provider in claude codex; do
            if [ "$conflict" -eq 1 ]; then sample='conflict|0|000|000|local-port-conflict'
            else sample=$(_recovery_probe "$provider" "$CLAUDE_HTTP_PORT" "$CLAUDE_SOCKS_PORT"); fi
            case "$sample" in healthy\|*) :;; *) all_healthy=0;; esac
            case "$connecting:$sample" in 1:tunnel\|*) all_tunnel=0; continue;; esac
            case "$sample" in tunnel\|*) :;; *) all_tunnel=0;; esac
            case "$sample" in healthy\|*) delay=2; retries=0; rm -f "$dir/ssh.status"; lastclass='';; esac
            old=$(_recovery_status "$dir" "$provider") || old=''
            state=$(_recovery_step "$old" "$sample" "$now" "${CLAUDE_WATCHDOG_NOTICE_AFTER:-60}")
            event=$(printf '%s' "$state" | cut -d'|' -f9)
            if [ "$takeover" -eq 1 ]; then
                # Overrides lost/progress: this is the notice terminals must show.
                [ "$event" != none ] || state=$(printf '%s\n' "$state" | awk -F'|' -v OFS='|' '{$7=$7+1;print}')
                state="${state%|*}|takeover"
                [ "$provider" != claude ] || printf '[Recovery] %s\n' "$(_recovery_message takeover "$cinfo")"
            elif [ "$event" = none ] && [ -n "$old" ]; then
                prior=$(printf '%s' "$old" | cut -d'|' -f9)
                state="${state%|*}|$prior"
            elif [ "$event" != none ]; then
                if [ "$conflict" -eq 1 ]; then
                    echo '[Recovery] Local port conflict: keeping the fixed ports and leaving the other process untouched.'
                    for port in "$CLAUDE_HTTP_PORT" "$CLAUDE_SOCKS_PORT"; do
                        if hint=$(_other_account_hint "$port"); then echo "[Recovery] $hint"; break; fi
                    done
                fi
                printf '[%s] %s\n' "$provider" "$(_recovery_message "$event")"
            fi
            state=$(_recovery_retry_record "$state" "$retries" "$next")
            _recovery_write "$dir/$provider.state" "$state" "$me"
        done
        cs=$(_recovery_status "$dir" claude) || cs=''; xs=$(_recovery_status "$dir" codex) || xs=''
        # Nothing observed yet (ssh still connecting) is not "unavailable".
        [ -z "$cs$xs" ] || desktop_state=$(_recovery_desktop_step "$desktop_state" "$cs" "$xs" "$now" "${CLAUDE_WATCHDOG_NOTICE_AFTER:-60}")
        case "$takeover:$cs$xs:${desktop_state##*|}" in
            1:*)
                # The end of a takeover is announced too, as after a long outage.
                desktop_event=takeover; desktop_warned=1
                if [ "$desktop_backend" != off ]; then
                    if _recovery_desktop_send "$desktop_backend" takeover "$cinfo"; then desktop_result=submitted; else desktop_result=failed; fi
                fi;;
            0::*) :;;
            *:lost|*:prolonged|*:restored)
                # auto: as the terminal - only an outage past NOTICE_AFTER, then its end.
                IFS='|' read -r desktop_warned desktop_notice <<< "$(_recovery_desktop_notice "${CLAUDE_DESKTOP_NOTIFICATIONS:-auto}" "$desktop_state" "$desktop_warned")"
                desktop_event=$desktop_notice; scope=$(_recovery_desktop_scope "$cs" "$xs")
                if [ "$desktop_backend" != off ] && [ "$desktop_notice" != none ]; then
                    if _recovery_desktop_send "$desktop_backend" "$desktop_event" "$scope"; then desktop_result=submitted
                    else desktop_result=failed; echo '[Notify] Desktop submission unavailable or failed; terminal/status/log fallbacks remain enabled. Try proxy-notify test.'; fi
                fi;;
        esac
        _recovery_write "$dir/desktop.status" "$desktop_backend|$desktop_result|$desktop_event|$now" "$me"
        if [ "$all_tunnel" -eq 1 ]; then fails=$((fails+1)); else fails=0; fi
        if [ "$fails" -ge "${CLAUDE_WATCHDOG_FAILS:-2}" ]; then
            _recovery_stop_ssh "$spid" "$stamp"; spid=''; stamp=''; fails=0
        fi
        # Nobody to protect and nothing to heal: probe rarely (Chrome may still use it).
        if [ "$all_healthy" -eq 1 ] && [ "$(_recovery_sessions "$dir")" -eq 0 ]; then
            _recovery_idle_sleep "${CLAUDE_WATCHDOG_IDLE_INTERVAL:-60}" "$dir" "$spid"
        else
            _wd_sleep "${CLAUDE_WATCHDOG_INTERVAL:-5}"
        fi
    done
    _recovery_stop_ssh "$spid" "$stamp"
    rm -f "$dir/ssh.status" "$dir/takeover" "$dir/ssh.pid"
    _recovery_release "$dir" "$me"
}
# Live cc/cx sessions on a slot. Each subscriber is one session; its entry holds
# the subscriber's start identity, so a dead or reused PID never counts.
_recovery_sessions() {  # <dir>
    local f pid stamp n=0
    # ls, not a glob: an empty directory is a fatal "no matches found" in zsh.
    # Entries are PIDs, so word splitting is safe.
    for pid in $(ls "$1/sessions" 2>/dev/null); do
        f="$1/sessions/$pid"
        [ -f "$f" ] || continue
        stamp=''
        read -r stamp < "$f" 2>/dev/null || :
        if [ -n "$stamp" ] && [ "$(_recovery_process_identity "$pid" 2>/dev/null)" = "$stamp" ]; then n=$((n+1)); else rm -f "$f"; fi
    done
    echo "$n"
}
# Sleep between probes while nobody uses the tunnel; end early when a terminal
# asks (<dir>/wake), a session starts, or the owned ssh exits.
_recovery_idle_sleep() {  # <seconds> <dir> [ssh pid]
    local i=0 dir="$2"
    while [ "$i" -lt "$1" ]; do
        if [ -e "$dir/wake" ]; then rm -f "$dir/wake"; return 0; fi
        [ "$(_recovery_sessions "$dir")" -eq 0 ] || return 0
        [ -z "${3:-}" ] || kill -0 "$3" 2>/dev/null || return 0
        _wd_sleep 1; i=$((i+1))
    done
}
_recovery_terminal_step() {  # <mode> <phase> <event> <warned: 0|1> -> warned|notice
    local warned="$4" notice=none
    if [ "$3" = takeover ]; then
        notice=takeover
    elif [ "$1" = verbose ]; then
        case "$3" in lost|prolonged|restored|progress) notice=$3;; esac
    elif [ "$1" != off ]; then
        case "$2:$warned" in
            prolonged:0) warned=1; notice=prolonged;;
            healthy:1) warned=0; notice=restored;;
        esac
    fi
    printf '%s|%s\n' "$warned" "$notice"
}
_recovery_subscribe() {
    local dir="$1" provider="$2" parent stamp sub
    parent=$$; stamp=$(_recovery_process_identity "$parent")
    (
        local me
        me=$(exec sh -c 'echo $PPID')
        trap 'rm -f "$dir/sessions/$me"; exit 0' TERM
        trap '' HUP
        local state gen event phase seen=-1 sshwhy seenssh='' warned=0 notice
        local mode="${CLAUDE_TERMINAL_NOTIFICATIONS:-quiet}"
        while [ "$(_recovery_process_identity "$parent")" = "$stamp" ]; do
            sshwhy=$(cut -d'|' -f1 "$dir/ssh.status" 2>/dev/null) || sshwhy=''
            if [ "$sshwhy" != "$seenssh" ]; then
                case "$sshwhy" in auth|hostkey) printf '\n[%s proxy] %s\n' "$provider" "$(_recovery_ssh_hint "$sshwhy" "$CLAUDE_SSH_HOST")" >&2;; esac
                seenssh=$sshwhy
            fi
            state=$(_recovery_status "$dir" "$provider") || state=''
            if [ -n "$state" ]; then
                IFS='|' read -r phase _ _ _ _ _ gen _ event <<< "$state"
                if [ "$gen" != "$seen" ]; then
                    if [ "$seen" != -1 ] || [ "$phase" != healthy ]; then
                        IFS='|' read -r warned notice <<< "$(_recovery_terminal_step "$mode" "$phase" "$event" "$warned")"
                        if [ "$notice" != none ]; then
                            printf '\n[%s proxy] %s\n' "$provider" "$(_recovery_message "$notice" "$(cat "$dir/takeover" 2>/dev/null)")" >&2
                        fi
                    fi
                    seen=$gen
                fi
            fi
            sleep 1 & wait $! || :
        done
        rm -f "$dir/sessions/$me"
    ) </dev/null >/dev/null &
    sub=$!
    # Registered here, before cc launches, so an idle owner sees the session at once.
    (umask 077; mkdir -p "$dir/sessions" && _recovery_process_identity "$sub" > "$dir/sessions/$sub") 2>/dev/null || :
    echo "$sub"
}
_recovery_unsubscribe() {
    # Caller supplies the start identity captured immediately after subscribing.
    _recovery_signal_owned "$1" "$2" || :
}
_recovery_demo_sleep() { sleep "$1"; }
proxy-test() {
    local scenario="${1:-}" fast=0 desktop=0 backend='' t end=20 state='' kind event retries=0 tick=5
    local usage='usage: proxy-test <recover|prolonged> [--fast] [--desktop]'
    case "$scenario" in recover) end=20;; prolonged) end=80;; *) echo "$usage"; return 2;; esac
    shift
    while [ $# -gt 0 ]; do
        case "$1" in --fast|-Fast) fast=1; tick=.5;; --desktop|-Desktop) desktop=1;; *) echo "$usage"; return 2;; esac
        shift
    done
    echo '[SIMULATION] Isolated in-memory demo; no real SSH, CLI, network, or settings changes.'
    [ "$fast" -eq 0 ] || echo '[SIMULATION] Fast mode: 60 simulated seconds = 6 wall-clock seconds.'
    if [ "$desktop" -eq 1 ]; then
        backend=$(_recovery_desktop_backend)
        echo "[SIMULATION] Real desktop alerts enabled ($backend); proxy/network/session actions remain simulated."
    fi
    for ((t=0; t<=end; t+=5)); do
        kind=healthy
        if [ "$t" -ge 5 ] && [ "$t" -lt "$end" ]; then kind=tunnel; retries=$((retries+1)); fi
        state=$(_recovery_step "$state" "$kind|0|000|000|simulation" "$t" 60)
        event=$(printf '%s' "$state" | cut -d'|' -f9)
        [ "$event" = none ] || printf '[SIMULATION] t=%s %s\n' "$t" "$(_recovery_message "$event")"
        if [ "$desktop" -eq 1 ]; then
            case "$event" in lost|prolonged|restored)
                if ! _recovery_desktop_send "$backend" "$event" 'Claude and Codex' 1; then echo '[SIMULATION] Desktop submission unavailable/failed; use proxy-notify status and check OS notification settings.'; fi;;
            esac
        fi
        [ "$kind" = healthy ] || printf '[SIMULATION] t=%s simulated retry %s; session stays open.\n' "$t" "$retries"
        [ "$t" -eq "$end" ] || _recovery_demo_sleep "$tick" || return
    done
    echo '[SIMULATION] Complete; no user session was launched or closed.'
}

# Desktop alerts belong to the shared owner, never to individual CLI windows.
_recovery_desktop_step() {
    local kind=unavailable
    case "$2:$3" in healthy\|*:healthy\|*) kind=healthy;; esac
    _recovery_step "$1" "$kind" "$4" "$5"
}
_recovery_desktop_scope() {
    case "$1:$2" in
        healthy\|*:healthy\|*) echo 'Claude and Codex';;
        healthy\|*:*) echo Codex;;
        *:healthy\|*) echo Claude;;
        *) echo 'Claude and Codex';;
    esac
}
# Which outage events reach the desktop: auto = the terminal's quiet rule (an
# outage past NOTICE_AFTER, then its end; brief drops after sleep or a Wi-Fi
# change stay silent), verbose = every drop and recovery.
_recovery_desktop_notice() {  # <mode> <desktop state> <warned 0|1> -> warned|notice
    local phase="${2%%|*}" event="${2##*|}"
    if [ "$1" = verbose ]; then printf '%s|%s\n' "$3" "$event"; return; fi
    _recovery_terminal_step quiet "$phase" "$event" "$3"
}
_recovery_desktop_backend() {
    case "${CLAUDE_DESKTOP_NOTIFICATIONS:-auto}" in off|0) echo off; return;; auto|1|verbose) :;; *) echo invalid-setting; return;; esac
    _platform_desktop_backend
}
_recovery_desktop_message() {
    local pid name port
    case "$1" in
        takeover)
            IFS='|' read -r pid name port <<< "$2"
            printf 'Proxy port taken|%s (PID %s) took port %s. Exit Claude/Codex sessions now.\n' "${name:-unknown}" "$pid" "$port";;
        lost) printf 'Proxy connection lost|%s: reconnecting. Sessions stay open.\n' "$2";;
        prolonged) printf 'Proxy still unavailable|%s: retrying for a prolonged outage. Keep waiting or exit normally; sessions stay open.\n' "$2";;
        restored) printf 'Proxy connection restored|%s: connected again. Retry any failed request your CLI did not retry.\n' "$2";;
        test) echo '[TEST] Proxy desktop notifications|This is a test. No proxy, network, or session was changed.';;
        *) return 1;;
    esac
}
_recovery_desktop_cancel() {
    local pid="$1" stamp="$2" actual n=0
    [ -n "$pid" ] && [ -n "$stamp" ] || return 0
    if _recovery_signal_owned "$pid" "$stamp"; then
        while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 5 ]; do sleep .05; n=$((n+1)); done
    fi
    actual=$(_recovery_process_identity "$pid") || actual=''
    if [ -n "$actual" ] && [ "$actual" = "$stamp" ]; then
        kill -KILL "$pid" 2>/dev/null || :
    fi
    wait "$pid" 2>/dev/null || :
}
_recovery_desktop_exec() (
    # Isolate cancellation traps from the shell/CLI and own only this OS adapter.
    local pid='' stamp='' n=0 rc
    trap '_recovery_desktop_cancel "$pid" "$stamp"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    "$@" </dev/null >/dev/null 2>&1 & pid=$!
    stamp=$(_recovery_process_identity "$pid") || stamp=''
    while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 20 ]; do sleep .1; n=$((n+1)); done
    if kill -0 "$pid" 2>/dev/null; then return 1; fi
    if wait "$pid"; then return 0; else rc=$?; return "$rc"; fi
)
_recovery_desktop_send() {
    local backend="$1" event="$2" scope="$3" title body
    IFS='|' read -r title body <<< "$(_recovery_desktop_message "$event" "$scope")"
    [ -n "$title" ] || return 1
    [ "${4:-0}" != 1 ] || title="[SIMULATION] $title"
    _platform_desktop_send "$backend" "$event" "$title" "$body"
}
proxy-notify() {
    _recovery_adopt >/dev/null 2>&1 || :   # use the live owner's tunnel, not stale settings
    local action="${1:-status}" backend identity result
    [ $# -le 1 ] || { echo 'usage: proxy-notify [status|test]'; return 2; }
    case "$action" in status|test) :;; *) echo 'usage: proxy-notify [status|test]'; return 2;; esac
    backend=$(_recovery_desktop_backend)
    echo "[Notify] Desktop backend: $backend (setting: ${CLAUDE_DESKTOP_NOTIFICATIONS:-auto})."
    if [ "$backend" = unavailable ] || [ "$backend" = invalid-setting ]; then
        echo '[Notify] Requires macOS osascript, or Linux notify-send and a desktop D-Bus session. Headless/SSH/WSL shells may have no desktop service.'
    fi
    if [ "$action" = test ]; then
        if _recovery_desktop_send "$backend" test 'Claude and Codex'; then
            echo '[Notify] Test submitted to the desktop. Confirm you saw it; OS notification settings can hide it.'
        else
            echo '[Notify] Test could not be submitted. Terminal warnings, proxy-status, and logs remain available.'
            return 1
        fi
    else
        identity=$(_recovery_identity) || return 1
        if [ -r "$identity/desktop.status" ]; then
            printf '[Notify] Last owner result (backend | submission | event | observed): '
            cat "$identity/desktop.status"
        fi
        echo '[Notify] Try proxy-notify test in another terminal while cc/cx is open. Desktop alerts never take over CLI input.'
    fi
}
# @OPERATIONS@
# @NODE_PORTS@
# END PROXY RECOVERY

# Compatibility entry points all delegate to the single recovery owner.
_legacy_watchdog_pid() {
    local pid
    [ -n "${CLAUDE_TUNNEL_PIDFILE:-}" ] && [ -f "$CLAUDE_TUNNEL_PIDFILE" ] && [ ! -L "$CLAUDE_TUNNEL_PIDFILE" ] && [ -O "$CLAUDE_TUNNEL_PIDFILE" ] || return 1
    read -r pid < "$CLAUDE_TUNNEL_PIDFILE"
    case "$pid" in ''|*[!0-9]*) return 1;; esac
    _recovery_process_identity "$pid" >/dev/null || return 1
    case "$(_proc_name "$pid")" in *sh) echo "$pid";; *) return 1;; esac
}
_legacy_watchdog_stop() {
    local pid stamp child parent found=0 i=0
    pid=$(_legacy_watchdog_pid) || return 0
    # The old PID file has no start identity. Prove parentage to a tunnel SSH
    # before authorising its removal, so a reused shell PID is never enough.
    for child in $(_ssh_listeners "$CLAUDE_HTTP_PORT"); do
        parent=$(ps -p "$child" -o ppid= 2>/dev/null | tr -d ' ')
        [ "$parent" != "$pid" ] || found=1
    done
    [ "$found" -eq 1 ] || { echo '[Err] Legacy watchdog identity cannot be verified. Stop it from its old shell before retrying.' >&2; return 1; }
    stamp=$(_recovery_process_identity "$pid") || return 1
    _recovery_signal_owned "$pid" "$stamp" || return 1
    while _recovery_process_identity "$pid" >/dev/null && [ "$i" -lt 100 ]; do sleep .1; i=$((i+1)); done
    _recovery_process_identity "$pid" >/dev/null && return 1
    rm -f "$CLAUDE_TUNNEL_PIDFILE"
    return 0
}
_watchdog_pid() { local dir; dir=$(_recovery_identity) && _recovery_owner_pid "$dir"; }
# Live owners in every state directory (this slot and any left by older versions).
# Node tunnels (node-*) are included only with 'all': a plain tunnel-stop leaves
# the terminals that use another node alone.
_recovery_owned_dirs() {  # [all]
    local d
    find "$(_recovery_root)" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | while IFS= read -r d; do
        case "${d##*/}:${1:-}" in node-*:all) ;; node-*:*) continue;; esac
        _recovery_owner_pid "$d" >/dev/null && printf '%s\n' "$d"
    done
}
_recovery_stop_owners() {  # [all]
    local d rc=0
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        _recovery_owner_stop "$d" || rc=1
    done <<< "$(_recovery_owned_dirs "${1:-}")"
    return $rc
}
_wd_sleep() { sleep "$1" & wait $!; }
_wd_log() { echo "[watchdog] $*" >> "$CLAUDE_TUNNEL_LOG"; }
_tunnel_watchdog() { local dir; dir=$(_recovery_identity) && _recovery_worker "$dir"; }
_watchdog_spawn() { _recovery_owner_start claude >/dev/null; }
_watchdog_stop() { local dir; dir=$(_recovery_identity) && _recovery_owner_stop "$dir"; }

# PIDs of Claude / Codex sessions running anywhere (other tabs, IDEs ...).
# The [e]/[x] keep this awk from matching its own command line.
_other_agents() {
    ps -Ao pid=,args= 2>/dev/null | awk '{ b = $2; sub(/.*\//, "", b) }
        b == "claude" || b == "codex" || $0 ~ /anthropic-ai.claude-cod[e]|openai.code[x]/ { print $1 }'
}

_is_wsl() {
    _platform_is_wsl
}

# WSL: the Windows user's ~/.claude/settings.json as a Linux path ("" if unknown).
_win_claude_settings() {
    _is_wsl || return 1
    local cmd up
    cmd=$(command -v cmd.exe || echo /mnt/c/Windows/System32/cmd.exe)
    [ -x "$cmd" ] || return 1
    up=$("$cmd" /c "echo %USERPROFILE%" 2>/dev/null | tr -d '\r\n')
    [ -n "$up" ] || return 1
    up=$(wslpath -u "$up" 2>/dev/null) || return 1
    echo "$up/.claude/settings.json"
}

# All settings.json files the proxy should be written into.
_settings_targets() {
    echo "$CLAUDE_SETTINGS"
    if [ "${CLAUDE_SYNC_WINDOWS_SETTINGS:-0}" = "1" ]; then
        _win_claude_settings || echo "[Warn] CLAUDE_SYNC_WINDOWS_SETTINGS=1 but the Windows home folder could not be found (not WSL, or cmd.exe unavailable)" >&2
    fi
}

_ensure_ssh_agent() {
    # A backgrounded 'ssh -f' cannot answer a passphrase prompt, and WSL keeps no
    # ssh-agent across shells by default (no systemd unless you enabled it). Make
    # sure an agent is up with the key loaded so the tunnel won't silently hang.
    ssh-add -l >/dev/null 2>&1
    local rc=$?          # 0 = agent + keys, 1 = agent but no keys, 2 = no agent reachable
    if [ $rc -eq 2 ]; then
        eval "$(ssh-agent -s)" >/dev/null 2>&1
    fi
    if [ $rc -ne 0 ] && [ -n "$CLAUDE_SSH_KEY" ]; then
        ssh-add "$CLAUDE_SSH_KEY" 2>/dev/null
    fi
}

# Hosts Claude and Codex talk to. A NO_PROXY entry matching any of them would
# send that traffic DIRECT, from the user's real IP (telemetry included).
_CLAUDE_API_HOSTS="api.anthropic.com claude.ai statsig.anthropic.com api.openai.com chatgpt.com auth.openai.com"

# API hosts a NO_PROXY list exempts, one per line (nothing when it is safe).
# Same rules as curl and Node's proxy-from-env: '*' is everything; an entry
# matches the host itself and its subdomains; a leading '*' or '.' and a ':port'
# are ignored; IP ranges never match a host name.
_noproxy_exempts() {  # <NO_PROXY list>
    local list h e
    list=$(printf '%s' "$1" | tr 'A-Z,' 'a-z\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/:[0-9]*$//')
    for h in $(echo "$_CLAUDE_API_HOSTS"); do   # zsh does not split a bare $var
        while IFS= read -r e; do
            [ -n "$e" ] || continue
            if [ "$e" = '*' ]; then echo "$h"; break; fi
            e=${e#\*}; e=${e#.}
            [ -n "$e" ] || continue
            case "$h" in "$e"|*".$e") echo "$h"; break;; esac
        done <<< "$list"
    done
}

# --- Claude settings.json sync (toggle-synced with the proxy) ---------------
# Does this settings.json already carry exactly our proxy? (Then never rewrite it.)
_settings_file_pinned() {  # <settings.json>
    jq -e --arg url "http://127.0.0.1:$CLAUDE_HTTP_PORT" --arg np "$CLAUDE_NO_PROXY" \
        '.env.HTTPS_PROXY == $url and .env.HTTP_PROXY == $url and .env.NO_PROXY == $np' "$1" >/dev/null 2>&1
}

# Replace a JSON settings file with a finished temp file from the same folder.
# A symlinked file (dotfile managers) is written through, so the link stays.
# The first copy before this profile ever changed it is kept as .claude-proxy.orig;
# .bak is the copy before the latest change.
_settings_file_replace() {  # <settings.json> <temp in the same folder>
    local f="$1" tmp="$2"
    if [ -f "$f" ]; then
        [ -e "$f.claude-proxy.orig" ] || cp -p "$f" "$f.claude-proxy.orig" 2>/dev/null
        cp -p "$f" "$f.bak" 2>/dev/null
    fi
    if [ -L "$f" ]; then
        cat "$tmp" > "$f" && rm -f "$tmp"
    else
        chmod 600 "$tmp" 2>/dev/null
        mv -f "$tmp" "$f"
    fi
}

_settings_file_proxy_on() {  # <settings.json>
    local f="$1" url="http://127.0.0.1:$CLAUDE_HTTP_PORT" tmp src
    _settings_file_pinned "$f" && return 0
    mkdir -p "$(dirname "$f")"
    src=$f; [ -f "$f" ] || src=/dev/null
    tmp=$(mktemp "$f.tmp.XXXXXX") || return 1
    if { [ "$src" = /dev/null ] && echo '{}' || cat "$src"; } | jq --arg url "$url" --arg np "$CLAUDE_NO_PROXY" \
        '.env = (.env // {}) | .env.HTTPS_PROXY=$url | .env.HTTP_PROXY=$url | .env.NO_PROXY=$np' \
        > "$tmp" 2>/dev/null && _settings_file_replace "$f" "$tmp"; then
        echo "[OK] Proxy written into $f (env block)"
    else
        rm -f "$tmp"
        echo "[Warn] Could not update $f (invalid JSON?) - left it untouched"
        return 1
    fi
}

_settings_file_proxy_off() {  # <settings.json>
    local f="$1" tmp
    [ -f "$f" ] || return 0
    tmp=$(mktemp "$f.tmp.XXXXXX") || return 1
    if jq 'if .env then .env |= del(.HTTPS_PROXY, .HTTP_PROXY, .NO_PROXY) else . end' \
        "$f" > "$tmp" 2>/dev/null && _settings_file_replace "$f" "$tmp"; then
        echo "[OK] Proxy removed from $f"
    else
        rm -f "$tmp"
    fi
}

_claude_settings_proxy_on() {
    [ "${CLAUDE_SYNC_SETTINGS:-0}" = "1" ] || return 0
    if ! command -v jq >/dev/null 2>&1; then
        echo "[Info] jq not found - skipping ~/.claude/settings.json sync (shell env vars still set)"
        return 0
    fi
    local f
    while IFS= read -r f; do   # line-wise: Windows user folders can contain spaces
        [ -z "$f" ] || _settings_file_proxy_on "$f"
    done <<< "$(_settings_targets)"
}

_claude_settings_proxy_off() {
    [ "${CLAUDE_SYNC_SETTINGS:-0}" = "1" ] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    local f
    while IFS= read -r f; do
        [ -z "$f" ] || _settings_file_proxy_off "$f"
    done <<< "$(_settings_targets)"
}

# Anything but an explicit "off" counts as on: a typo must not open a leak.
_killswitch_on() { [ "${CLAUDE_KILLSWITCH:-on}" != off ]; }

# What Claude's own settings say: 'pinned <port>' (exactly our proxy),
# 'mismatch <port>' (a proxy, but not ours), or 'unpinned sync-off|no-jq|missing'.
_killswitch_pin_state() {
    local url port
    [ "${CLAUDE_SYNC_SETTINGS:-0}" = 1 ] || { echo 'unpinned sync-off'; return; }
    command -v jq >/dev/null 2>&1 || { echo 'unpinned no-jq'; return; }
    url=$(jq -r '.env.HTTPS_PROXY // empty' "$CLAUDE_SETTINGS" 2>/dev/null)
    [ -n "$url" ] || { echo 'unpinned missing'; return; }
    port=${url%/}; port=${port##*:}
    if _settings_file_pinned "$CLAUDE_SETTINGS"; then echo "pinned $port"; else echo "mismatch $port"; fi
}

# Pin every Claude settings file that is missing or wrong; silent when all are right.
_killswitch_ensure_pin() {
    _killswitch_on && [ "${CLAUDE_SYNC_SETTINGS:-0}" = 1 ] && command -v jq >/dev/null 2>&1 || return 0
    local f changed=0
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        _settings_file_pinned "$f" && continue
        _settings_file_proxy_on "$f" >/dev/null 2>&1 && changed=1
    done <<< "$(_settings_targets 2>/dev/null)"
    [ "$changed" -eq 0 ] || echo "[Kill switch] Claude's settings now point at the tunnel (127.0.0.1:$CLAUDE_HTTP_PORT): while it is down Claude cannot connect, so it never goes out directly. Details: proxy-config killswitch"
}

# ============================================================
# Nodes: catalogue (nodes.json) + ~/.ssh/config aliases + per-node Chrome tunnels
# ============================================================

# Every node as one line, '|'-separated:
#   idx|name|alias|host|user|ssh_port|proxy_port|region|note|hostkey|mode|remote_socks_port
# The catalogue's nodes first (mode empty: ssh -D), then the registered gateways
# (mode 'relay'; their slot is a local one from 100 up, their host is the alias).
# A damaged registry adds no gateway at all: 'proxy-nodes gateway list' says why.
_nodes_tsv() {
    local name alias http socks slot
    _nodes_catalogue_tsv
    while IFS='|' read -r name alias http socks; do
        [ -n "$name" ] || continue
        slot=$(_node_local_slot "$name") || continue
        printf '%s|%s|%s|%s||22|%s|gateway|||relay|%s\n' "$slot" "$name" "$alias" "$alias" "$http" "$socks"
    done <<< "$(_gateways_tsv 2>/dev/null)"
    return 0
}

# The catalogue as one line per node, '|'-separated:
#   idx|name|alias|host|user|ssh_port|proxy_port|region|note|hostkey
# idx is the node's 'slot' (its Chrome-tunnel port offset), or its position when
# the catalogue has no slots. jq when available; otherwise a small awk parser
# that relies on the file keeping ONE node object per line (which nodes.json promises).
_nodes_catalogue_tsv() {
    [ -f "$CLAUDE_PROXY_NODES" ] || return 1
    if command -v jq >/dev/null 2>&1; then
        jq -r '.nodes // [] | to_entries[] | [
            (.value.slot // .key), .value.name, .value.alias, (.value.host // ""), (.value.user // ""),
            (.value.ssh_port // 22), (.value.proxy_port // 8888),
            (.value.region // ""), (.value.note // ""), (.value.hostkey // "")
        ] | map(tostring) | join("|")' "$CLAUDE_PROXY_NODES" 2>/dev/null
    else
        awk '
        function f(k,   r, s) {
            r = "\"" k "\"[ \t]*:[ \t]*"
            if (match($0, r "\"[^\"]*\"")) { s = substr($0, RSTART, RLENGTH); sub(r "\"", "", s); sub(/"$/, "", s); return s }
            if (match($0, r "[0-9]+"))    { s = substr($0, RSTART, RLENGTH); sub(r, "", s); return s }
            return ""
        }
        /"name"[ \t]*:/ && /"alias"[ \t]*:/ {
            sp = f("ssh_port"); if (sp == "") sp = 22
            pp = f("proxy_port"); if (pp == "") pp = 8888
            sl = f("slot"); if (sl == "") sl = i + 0
            i++
            print sl "|" f("name") "|" f("alias") "|" f("host") "|" f("user") "|" sp "|" pp "|" f("region") "|" f("note") "|" f("hostkey")
        }' "$CLAUDE_PROXY_NODES"
    fi
}

# --- catalogue from DNS (CLAUDE_PROXY_DOMAIN) -----------------------------------
# One TXT value per node at _claude-proxy.<domain>, space-separated key=value:
#   v=cp1 name=jp2 slot=3 region=Japan [alias=jpvpn2] [host=jpvpn2.example.com]
#         [user=] [ssh=22] [proxy=8888] [note=Second_JP_VM] [hostkey=ssh-ed25519:AAAA...]
# Required: v=cp1, name, slot. alias defaults to <letters>vpn<digits> of the name
# (jp -> jpvpn, jp2 -> jpvpn2), host to <alias>.<domain>. '_' in region/note is a
# space; the ':' in hostkey stands for the space between key type and key.

# TXT records of a DNS name, one per line (multi-string records joined, quotes
# stripped). dig / host when present, else DNS-over-HTTPS through curl.
_dns_txt() {  # <fqdn>
    local q="$1" out="" url
    if command -v dig >/dev/null 2>&1; then
        out=$(dig +short +time=3 +tries=1 TXT "$q" 2>/dev/null | grep '^"' | sed 's/" "//g; s/^"//; s/"$//')
    fi
    if [ -z "$out" ] && command -v host >/dev/null 2>&1; then
        out=$(host -W 3 -t TXT "$q" 2>/dev/null | sed -n 's/.*descriptive text "\(.*\)"$/\1/p' | sed 's/" "//g')
    fi
    if [ -z "$out" ]; then
        for url in "https://cloudflare-dns.com/dns-query" "https://dns.google/resolve"; do
            out=$(curl -fsS --max-time 6 -H 'accept: application/dns-json' "$url?name=$q&type=TXT" 2>/dev/null \
                | grep -oE '"data": ?"(\\.|[^"\\])*"' \
                | sed 's/^"data": \{0,1\}"//; s/"$//; s/\\" *\\"//g; s/^\\"//; s/\\"$//; s/\\\\/\\/g')
            [ -n "$out" ] && break
        done
    fi
    [ -n "$out" ] && printf '%s\n' "$out"
}

# A nodes.json (same shape as the published one, one node per line, sorted by
# slot) built from the TXT records of _claude-proxy.<domain>. Fails when there are none.
_nodes_json_from_dns() {  # <domain>
    local domain="$1" txt body
    txt=$(_dns_txt "_claude-proxy.$domain") || return 1
    body=$(printf '%s\n' "$txt" | awk -v dom="$domain" '
        function esc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
        $1 != "v=cp1" { next }
        {
            split("", kv)
            for (i = 2; i <= NF; i++) { p = index($i, "="); if (p > 1) kv[substr($i, 1, p - 1)] = substr($i, p + 1) }
            name = kv["name"]; slot = kv["slot"]
            if (name !~ /^[A-Za-z][A-Za-z0-9]*$/ || slot !~ /^[0-9]+$/) {
                print "[Warn] Ignoring a TXT record without a valid name/slot: " $0 > "/dev/stderr"; next
            }
            letters = name; sub(/[0-9]+$/, "", letters); digits = substr(name, length(letters) + 1)
            alias = ("alias" in kv) ? kv["alias"] : letters "vpn" digits
            host  = ("host"  in kv) ? kv["host"]  : alias "." dom
            ssh   = (kv["ssh"]   ~ /^[0-9]+$/) ? kv["ssh"]   : 22
            proxy = (kv["proxy"] ~ /^[0-9]+$/) ? kv["proxy"] : 8888
            region = kv["region"]; gsub(/_/, " ", region)
            note   = kv["note"];   gsub(/_/, " ", note)
            hk     = kv["hostkey"]; sub(/:/, " ", hk)
            printf "%d\t    { \"name\": \"%s\", \"alias\": \"%s\", \"host\": \"%s\", \"user\": \"%s\", \"ssh_port\": %d, \"proxy_port\": %d, \"region\": \"%s\", \"note\": \"%s\", \"hostkey\": \"%s\", \"slot\": %d }\n", \
                slot, esc(name), esc(alias), esc(host), esc(kv["user"]), ssh, proxy, esc(region), esc(note), esc(hk), slot
        }' | sort -n | cut -f2- | sed '$!s/$/,/')
    [ -n "$body" ] || return 1
    printf '{\n  "_comment": "Generated by proxy-nodes from the DNS TXT records at _claude-proxy.%s - edit DNS, not this file.",\n' "$domain"
    printf '  "version": 1,\n  "source": "dns:%s",\n  "updated": "%s",\n  "nodes": [\n%s\n  ]\n}\n' "$domain" "$(date +%Y-%m-%d)" "$body"
}

# The node list from a VM over SSH (forge proxynodes-manager serves it to anyone
# who can log in, tunnel-only accounts included). Fails with a clear reason.
_nodes_fetch_ssh() {  # <ssh alias or host> <file>
    local target="$1" out="$2" err
    err=$(mktemp) || return 1
    echo "[Nodes] Fetching the node list from $target over SSH..."
    _is_wsl && _ensure_ssh_agent
    if ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new \
           "$target" claude-proxy-nodes > "$out" 2> "$err" && grep -q '"nodes"' "$out"; then
        sed -i.bak "s|\"source\": *\"ssh\"|\"source\": \"ssh:$target\"|" "$out" && rm -f "$out.bak"
        rm -f "$err"
        return 0
    fi
    if grep -qs "tunnel-only account" "$out" "$err"; then
        echo "[Err] $target answered, but doesn't serve the node list yet - admin: install forge proxynodes-manager there (and its sshd ForceCommand)"
    elif grep -qisE "claude-proxy-nodes.*not found|not found.*claude-proxy-nodes" "$out" "$err"; then
        echo "[Err] $target has no 'claude-proxy-nodes' command - admin: install forge proxynodes-manager there"
    else
        echo "[Err] Could not get the node list from $target: $(sed '/^[[:space:]]*$/d' "$err" | tail -1)"
        echo "      Try 'ssh $target' by hand (a key with a passphrase has to be loaded in ssh-agent)."
    fi
    rm -f "$err"
    return 1
}

# How the node list is currently sourced, in words.
_nodes_source_desc() {
    if [ -n "$CLAUDE_NODES_FROM" ]; then echo "VM $CLAUDE_NODES_FROM (over SSH)"
    elif [ -n "$CLAUDE_PROXY_DOMAIN" ]; then echo "the DNS of $CLAUDE_PROXY_DOMAIN"
    else echo "the guide's list"
    fi
}

# Download / discover the catalogue into <file>. With a 2nd argument only the
# configured source is tried (used when a new source is being set).
_nodes_fetch() {  # <file> [no-fallback]
    local idx name alias rest
    if [ -n "$CLAUDE_NODES_FROM" ]; then
        _nodes_fetch_ssh "$CLAUDE_NODES_FROM" "$1" && return 0
        [ -z "${2:-}" ] || return 1
        # The chosen VM is down / moved: ask the other VMs we already know.
        while IFS='|' read -r idx name alias rest; do
            [ -n "$alias" ] && [ "$alias" != "$CLAUDE_NODES_FROM" ] && _ssh_config_has_alias "$alias" || continue
            if _nodes_fetch_ssh "$alias" "$1"; then
                echo "[Info] $CLAUDE_NODES_FROM didn't answer - took the list from $alias instead (your setting is unchanged; 'proxy-nodes --from $alias' switches for good)"
                return 0
            fi
        done <<< "$(_nodes_catalogue_tsv)"
        return 1
    fi
    if [ -n "$CLAUDE_PROXY_DOMAIN" ]; then
        echo "[Nodes] Looking up the nodes of $CLAUDE_PROXY_DOMAIN (DNS TXT _claude-proxy.$CLAUDE_PROXY_DOMAIN)..."
        if ! _nodes_json_from_dns "$CLAUDE_PROXY_DOMAIN" > "$1"; then
            echo "[Err] No valid 'v=cp1' TXT records at _claude-proxy.$CLAUDE_PROXY_DOMAIN - check the domain (proxy-config set PROXY_DOMAIN <domain>) or ask your admin."
            return 1
        fi
        return 0
    fi
    echo "[Nodes] Fetching the node catalogue..."
    if ! curl -fsSL "$CLAUDE_PROXY_REPO_RAW/nodes.json" -o "$1"; then
        echo "[Err] Download failed. GitHub not reachable from here? Try 'proxy-up' first, then again."
        return 1
    fi
}

# The line (see _nodes_tsv) for a node NAME or ALIAS ("" if unknown). A gateway
# is found by its name only: its alias belongs to the server, and several
# gateways share it.
_node_lookup() {
    local want="$1" line idx name alias rest
    [ -n "$want" ] || return 1
    while IFS='|' read -r idx name alias rest; do
        [ -n "$idx" ] || continue
        if [ "$name" = "$want" ] || { [ "$alias" = "$want" ] && ! _node_line_is_gateway "$idx|$name|$alias|$rest"; }; then
            echo "$idx|$name|$alias|$rest"
            return 0
        fi
    done <<< "$(_nodes_tsv)"
    return 1
}
_node_line_is_gateway() {  # <node line>
    [ "$(printf '%s\n' "$1" | cut -d'|' -f11)" = relay ]
}

# Name of the node cc/cx currently use ("" when it is not in the node list). With
# a gateway as the default route, the name is the gateway's: alias and both
# server ports must match.
_node_active_name() {
    local line idx name alias host user sport pport region note hostkey mode rsocks
    if [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" != dynamic ]; then
        while IFS='|' read -r idx name alias host user sport pport region note hostkey mode rsocks; do
            if [ "$mode" = relay ] && [ "$alias" = "$CLAUDE_SSH_HOST" ] && [ "$pport" = "$CLAUDE_REMOTE_PROXY_PORT" ] && \
               [ "$rsocks" = "${CLAUDE_REMOTE_SOCKS_PORT:-0}" ]; then echo "$name"; return 0; fi
        done <<< "$(_nodes_tsv)"
        return 1
    fi
    line=$(_node_lookup "$CLAUDE_SSH_HOST") || return 1
    echo "$line" | cut -d'|' -f2
}

# --- gateway registry (2.14) ---------------------------------------------------
# A gateway is a route behind an ssh alias the user already has: the server
# listens on a loopback HTTP port and a loopback SOCKS port and adds the
# provider's login itself. The registry holds NAME, alias and the two ports.

# One registry record is valid when the name and the alias are plain ASCII names,
# the two server ports are different ports, and the name means nothing else:
# not 'main', not its own alias, not an ssh alias, not a node of the list and
# not another gateway. A node's owner directory and its local ports are found by
# name, so one name must never stand for two routes (compared without case: a
# Mac's file system does not tell 'US' from 'us').
_gateway_record_check() {  # <name> <alias> <http> <socks> <where> [records so far, name|alias|http|socks per line] [node names and aliases, lower case]
    local name="$1" alias="$2" http="$3" socks="$4" where="$5" low lowalias nodes n a h s cname calias
    case "$name" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*)
        echo "[Err] Invalid gateway name at $where: use letters, digits, '.', '_' and '-', starting with a letter or digit." >&2
        return 1;;
    esac
    case "$alias" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*)
        echo "[Err] Invalid ssh alias at $where: give the name of a Host entry in ~/.ssh/config (letters, digits, '.', '_' and '-')." >&2
        return 1;;
    esac
    if ! _conf_port_valid "$http" || ! _conf_port_valid "$socks" || [ "$http" = "$socks" ]; then
        echo "[Err] Invalid gateway ports at $where: give the server's HTTP port and its SOCKS port, two different ports from 1 to 65535." >&2
        return 1
    fi
    low=$(printf '%s' "$name" | tr 'A-Z' 'a-z'); lowalias=$(printf '%s' "$alias" | tr 'A-Z' 'a-z')
    if [ "$low" = main ] || [ "$low" = "$lowalias" ] || _ssh_config_has_alias "$name"; then
        echo "[Err] Gateway name '$name' at $where conflicts with 'main' or an ssh alias. A gateway needs a name that nothing else has." >&2
        return 1
    fi
    if [ $# -ge 7 ]; then nodes=$7; else nodes=$(_nodes_catalogue_tsv 2>/dev/null | cut -d'|' -f2,3 | tr 'A-Z' 'a-z'); fi
    while IFS='|' read -r cname calias; do
        if [ -n "$cname" ] && { [ "$cname" = "$low" ] || [ "$calias" = "$low" ]; }; then
            echo "[Err] Gateway name '$name' at $where conflicts with the node '$cname' of the node list. A gateway needs a name that nothing else has." >&2
            return 1
        fi
    done <<< "$nodes"
    while IFS='|' read -r n a h s; do
        [ -n "$n" ] || continue
        if [ "$n" = "$low" ]; then
            echo "[Err] Gateway '$name' is already registered ($where). Remove it first: proxy-nodes gateway remove <name>" >&2
            return 1
        fi
        if [ "$a" = "$lowalias" ] && [ "$h" = "$http" ] && [ "$s" = "$socks" ]; then
            echo "[Err] This route ($alias, ports $http and $socks) is already registered as '$n' ($where)." >&2
            return 1
        fi
    done <<< "$(printf '%s' "${6:-}" | tr 'A-Z' 'a-z')"
    return 0
}

# The registry as 'name|alias|http|socks' lines. Empty lines and '#' comments are
# skipped. One damaged line fails the whole registry: nothing is printed and the
# reason, with the line number, goes to stderr. The fields are data: they are
# compared and printed, never evaluated.
_gateways_tsv() {
    local file="${CLAUDE_PROXY_GATEWAYS:-}" line text n=0 rows='' name alias http socks extra tab cr nodes
    [ -n "$file" ] && [ -f "$file" ] || return 0
    tab=$(printf '\t'); cr=$(printf '\r')
    nodes=$(_nodes_catalogue_tsv 2>/dev/null | cut -d'|' -f2,3 | tr 'A-Z' 'a-z')
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n+1))
        line=${line%"$cr"}
        text=${line#"${line%%[! $tab]*}"}
        case "$text" in ''|'#'*) continue;; esac
        IFS="$tab" read -r name alias http socks extra <<< "$line"
        if [ -z "$socks" ] || [ -n "$extra" ]; then
            echo "[Err] $file line $n: expected NAME, SSH_ALIAS, HTTP_PORT and SOCKS_PORT separated by tabs. Fix that line, or delete it and register the gateway again (proxy-nodes gateway add)." >&2
            return 1
        fi
        _gateway_record_check "$name" "$alias" "$http" "$socks" "$file line $n" "$rows" "$nodes" || return 1
        rows="${rows}${name}|${alias}|${http}|${socks}
"
    done < "$file"
    printf '%s' "$rows"
}

# Why a gateway cannot be removed now ("" and failure when it can): its own
# tunnel runs, or it is the default route (saved, or run by the main owner).
_gateway_in_use() {  # <name> <alias> <http> <socks>
    local root saved dir
    root=$(_recovery_root)
    if _recovery_owner_pid "$root/node-$1" >/dev/null 2>&1; then
        echo "its tunnel is running. Stop it first: tunnel-stop $1"
        return 0
    fi
    saved=$(
        CLAUDE_SSH_HOST='' CLAUDE_REMOTE_PROXY_PORT='' CLAUDE_SSH_SOCKS_MODE=dynamic CLAUDE_REMOTE_SOCKS_PORT=0
        if [ -f "$CLAUDE_PROXY_CONF" ] && bash -n "$CLAUDE_PROXY_CONF" 2>/dev/null; then . "$CLAUDE_PROXY_CONF" >/dev/null 2>&1; fi
        printf '%s|%s|%s|%s' "$CLAUDE_SSH_SOCKS_MODE" "$CLAUDE_SSH_HOST" "$CLAUDE_REMOTE_PROXY_PORT" "$CLAUDE_REMOTE_SOCKS_PORT"
    )
    dir="$root/main"
    if [ "$saved" = "relay|$2|$3|$4" ] || {
           _recovery_owner_pid "$dir" >/dev/null 2>&1 &&
           [ "$(_recovery_record_get "$dir" mode)|$(_recovery_record_get "$dir" host)|$(_recovery_record_get "$dir" remote)|$(_recovery_record_get "$dir" rsocks)" = "relay|$2|$3|$4" ]; }; then
        echo "it is the default route. Switch the default first: proxy-nodes use <another node>"
        return 0
    fi
    return 1
}

# proxy-nodes gateway add NAME SSH_ALIAS HTTP_PORT SOCKS_PORT | list | remove NAME
# Registration reads and writes local files only: no ssh connection is made, no
# ssh alias is created and the node list is not touched.
_proxy_gateway() {
    if ! _proxy_operation_owned; then _proxy_operation_run _proxy_gateway "$@"; return; fi
    local usage='usage: proxy-nodes gateway add NAME SSH_ALIAS HTTP_PORT SOCKS_PORT | list | remove NAME'
    local rows kept='' name alias http socks slot why tmp ports found=0 tab
    tab=$(printf '\t')
    rows=$(_gateways_tsv) || return 1
    case "${1:-}:$#" in
        list:1)
            if [ -z "$rows" ]; then
                echo "[Info] No gateway is registered. Add one: proxy-nodes gateway add NAME SSH_ALIAS HTTP_PORT SOCKS_PORT" >&2
                return 0
            fi
            printf '%s\n' "$rows" | tr '|' '\t'
            return 0 ;;
        add:5)
            name=$2 alias=$3 http=$4 socks=$5
            _gateway_record_check "$name" "$alias" "$http" "$socks" 'gateway add' "$rows" || return 1
            if ! _ssh_config_has_alias "$alias"; then
                echo "[Err] The ssh alias '$alias' is not in ~/.ssh/config. A gateway uses an alias you already have; nothing was saved." >&2
                return 1
            fi
            # Its local ports must be free in the saved plan before anything is written.
            slot=$(_node_local_slot "$name" preview) || return 1
            if ! _node_ports_plan "$name" "$slot" >/dev/null; then
                echo "[Err] Gateway '$name' would get local ports that another node already has (see above). Nothing was saved. Free that pair, or give this gateway its own in CLAUDE_NODE_PORTS: proxy-config edit" >&2
                return 1
            fi
            slot=$(_node_local_slot "$name") || return 1
            rows="${rows:+$rows
}$name|$alias|$http|$socks" ;;
        remove:2)
            while IFS='|' read -r name alias http socks; do
                [ -n "$name" ] || continue
                if [ "$name" != "$2" ]; then kept="${kept:+$kept
}$name|$alias|$http|$socks"; continue; fi
                found=1
                if why=$(_gateway_in_use "$name" "$alias" "$http" "$socks"); then
                    echo "[Err] Gateway '$name' was not removed: $why" >&2
                    return 1
                fi
            done <<< "$rows"
            if [ "$found" -eq 0 ]; then
                echo "[Err] Unknown gateway '$2'. List them: proxy-nodes gateway list" >&2
                return 1
            fi
            rows=$kept ;;
        *) echo "$usage" >&2; return 1 ;;
    esac
    tmp=$(mktemp "$CLAUDE_PROXY_GATEWAYS.XXXXXX") || return 1
    if { echo '# claude-proxy gateways v1'; [ -z "$rows" ] || printf '%s\n' "$rows" | tr '|' '\t'; } > "$tmp" && chmod 600 "$tmp"; then
        mv -f "$tmp" "$CLAUDE_PROXY_GATEWAYS" || { rm -f "$tmp"; return 1; }
    else
        rm -f "$tmp"; return 1
    fi
    if [ "$1" = add ]; then
        ports=$(_node_ports_saved "$2" "$slot") || ports=''
        echo "[OK] Gateway '$2' registered: ssh alias $3, server ports HTTP $4 / SOCKS $5${ports:+, local ports HTTP ${ports% *} / SOCKS ${ports#* }}."
        echo "     Connect it: tunnel-start $2      Use it: cc --node $2 (or cx --node $2)      Make it the default: proxy-nodes use $2"
    else
        echo "[OK] Gateway '$2' removed from $CLAUDE_PROXY_GATEWAYS."
    fi
}

# A node's host is "provisioned" once the admin replaced the <placeholder>.
_node_provisioned() {  # <host>
    [ -n "$1" ] && case "$1" in "<"*) return 1 ;; esac
}

_node_socks_port() {  # <idx>
    echo $((CLAUDE_NODE_SOCKS_BASE + $1))
}

# The fixed slot of a plain ssh alias (not in the node list): the saved one, or
# the lowest free slot from 100 up, saved. Slots below 100 belong to the node list.
_node_local_slot() {  # <alias or gateway name> [preview: say the slot it would get, save nothing]
    local a n used='' slot=100 i=0 lock="$CLAUDE_PROXY_LOCAL_NODES.lock"
    while read -r a n; do
        case "$n" in ''|*[!0-9]*) continue;; esac
        if [ "$a" = "$1" ]; then echo "$n"; return 0; fi
        used="$used $n "
    done 2>/dev/null < "$CLAUDE_PROXY_LOCAL_NODES"
    # Two terminals must not hand out the same slot: a short lock around the write.
    while ! mkdir "$lock" 2>/dev/null && [ "$i" -lt 50 ]; do sleep .1; i=$((i+1)); done
    while read -r a n; do
        [ "$a" = "$1" ] && { rmdir "$lock" 2>/dev/null; echo "$n"; return 0; }
        used="$used $n "
    done 2>/dev/null < "$CLAUDE_PROXY_LOCAL_NODES"
    used="$used $(_nodes_catalogue_tsv 2>/dev/null | cut -d'|' -f1 | tr '\n' ' ') "
    while case "$used" in *" $slot "*) true;; *) false;; esac; do slot=$((slot+1)); done
    [ -n "${2:-}" ] || printf '%s %s\n' "$1" "$slot" >> "$CLAUDE_PROXY_LOCAL_NODES"
    rmdir "$lock" 2>/dev/null
    echo "$slot"
}

# The recovery slot of a node: 'main' for the default node (main ports), else
# node-<name>. Fails, with the reason on stderr, for an unknown or unprovisioned node.
_node_slot() {  # <node name or alias>
    local line idx name alias host
    if ! line=$(_node_lookup "$1"); then
        # Not in the node list, but a plain ssh alias: a node of its own.
        # A damaged gateway registry hides every gateway: its reason comes first.
        _gateways_tsv >/dev/null || :
        if _gateway_name_reserved "$1"; then
            echo "[Err] '$1' is a gateway in $CLAUDE_PROXY_GATEWAYS, which cannot be used now (see above, or 'proxy-nodes gateway list'). It is not started as a plain ssh alias: that would not go through the gateway." >&2
            return 1
        fi
        if _ssh_config_has_alias "$1"; then echo "node-$1"; return 0; fi
        echo "[Err] Unknown node '$1'. It is not in the node list ('proxy-nodes') and not an alias in ~/.ssh/config." >&2
        return 1
    fi
    IFS='|' read -r idx name alias host _ <<< "$line"
    if ! _node_provisioned "$host"; then
        echo "[Err] Node '$name' has no address in the catalogue yet - ask your admin, then 'proxy-nodes --refresh'." >&2
        return 1
    fi
    echo "node-$name"
}

# Point this shell's tunnel settings at a node: its ssh alias (which carries
# user, key and port) and its fixed ports. Call it in a subshell - the worker
# that runs there then supervises that node. The default node changes nothing.
_node_ctx() {  # <node name or alias>
    local line idx name alias host user sport pport region note hostkey mode='' rsocks='' http socks slot dir
    slot=$(_node_slot "$1") || return 1
    [ "$slot" != main ] || return 0
    # Saved base changes apply to the next owner, never to a still-running one.
    dir=$(_recovery_identity "$slot") || return 1
    if _recovery_adopt "$dir"; then return 0; fi
    if line=$(_node_lookup "$1"); then
        IFS='|' read -r idx name alias host user sport pport region note hostkey mode rsocks <<< "$line"
        if [ "$mode" = relay ] && ! _ssh_config_has_alias "$alias"; then
            echo "[Err] Gateway '$name' uses the ssh alias '$alias', which is missing from ~/.ssh/config. Restore that alias (a gateway never creates one)." >&2
            return 1
        fi
    else
        # A plain ssh alias: its local slot; the alias carries user, key and port,
        # and its VM is assumed to run tinyproxy on the same port as the default node
        # (8888 when the default route is a gateway, whose port is not tinyproxy's).
        _node_slot "$1" >/dev/null || return 1
        idx=$(_node_local_slot "$1") || return 1
        name=$1 alias=$1 sport='' pport=$CLAUDE_REMOTE_PROXY_PORT
        [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" = dynamic ] || pport=8888
    fi
    read -r http socks <<< "$(_node_ports_saved "$name" "$idx")"
    [ -n "$http" ] && [ -n "$socks" ] || return 1
    if [ "$http" = "$socks" ]; then echo '[Err] A node needs different HTTP and SOCKS ports. Fix: proxy-config edit.' >&2; return 1; fi
    if [ "$http" = "$CLAUDE_HTTP_PORT" ] || [ "$http" = "$CLAUDE_SOCKS_PORT" ]; then
        echo "[Err] Node '$name' would use port $http, which the default tunnel uses. Fix: proxy-config set NODE_HTTP_BASE $((CLAUDE_HTTP_PORT + 100))" >&2
        return 1
    fi
    if [ "$socks" = "$CLAUDE_HTTP_PORT" ] || [ "$socks" = "$CLAUDE_SOCKS_PORT" ]; then
        echo "[Err] Node '$name' would use port $socks, which the default tunnel uses. Fix: proxy-config set NODE_SOCKS_BASE $((CLAUDE_SOCKS_PORT + 100))" >&2
        return 1
    fi
    CLAUDE_SSH_HOST=$alias CLAUDE_SSH_USER='' CLAUDE_SSH_KEY='' CLAUDE_SSH_PORT=${sport:-22}
    CLAUDE_HTTP_PORT=$http CLAUDE_SOCKS_PORT=$socks CLAUDE_REMOTE_PROXY_PORT=${pport:-8888}
    CLAUDE_SSH_SOCKS_MODE=dynamic CLAUDE_REMOTE_SOCKS_PORT=0
    if [ "$mode" = relay ]; then CLAUDE_SSH_SOCKS_MODE=relay CLAUDE_REMOTE_SOCKS_PORT=$rsocks; fi
    _socks_route_check || return 1
    export CLAUDE_SSH_HOST CLAUDE_SSH_USER CLAUDE_SSH_KEY CLAUDE_SSH_PORT CLAUDE_HTTP_PORT CLAUDE_SOCKS_PORT CLAUDE_REMOTE_PROXY_PORT \
           CLAUDE_SSH_SOCKS_MODE CLAUDE_REMOTE_SOCKS_PORT
}

_ssh_config_has_alias() {  # <alias>: any of the names on a Host line
    local re
    [ -n "$1" ] || return 1
    re=$(printf '%s' "$1" | sed 's/[][\\.*^$+?(){}|]/\\&/g')
    grep -qiE "^[[:space:]]*Host[[:space:]]+([^#[:space:]]+[[:space:]]+)*$re([[:space:]]|#|\$)" "$HOME/.ssh/config" 2>/dev/null
}

# A field (IdentityFile, User, ...) of an ~/.ssh/config alias ("" if none) - new
# nodes reuse the key AND the username the wizard set up for the first one, since
# sshu-manager gives every person their own account with one key for all nodes.
_ssh_config_field() {  # <alias> <Field>
    [ -f "$HOME/.ssh/config" ] || return 1
    awk -v a="$1" -v f="$(printf '%s' "$2" | tr 'A-Z' 'a-z')" '
        tolower($1) == "host" { inblk = 0; for (i = 2; i <= NF; i++) if ($i == a) inblk = 1; next }
        inblk && tolower($1) == f { $1 = ""; sub(/^[ \t]+/, ""); gsub(/^"|"$/, ""); print; exit }
    ' "$HOME/.ssh/config"
}
_ssh_config_identity() { _ssh_config_field "$1" IdentityFile; }

# Append a Host block (same shape as the setup wizard writes).
_ssh_config_add_alias() {  # <alias> <host> <user> <port> <identityfile>
    local alias="$1" host="$2" user="$3" port="$4" key="$5"
    mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
    {
        printf '\nHost %s\n' "$alias"
        printf '    HostName %s\n' "$host"
        [ -n "$user" ] && printf '    User %s\n' "$user"
        [ -n "$port" ] && [ "$port" != "22" ] && printf '    Port %s\n' "$port"
        [ -n "$key" ]  && printf '    IdentityFile %s\n' "$key"
        printf '    AddKeysToAgent yes\n'
        _platform_ssh_options
    } >> "$HOME/.ssh/config"
    chmod 600 "$HOME/.ssh/config"
}

# Node-list data is untrusted (DNS TXT can be spoofed on the networks this is
# for): only plain tokens may reach ~/.ssh/config or ~/.ssh/known_hosts.
_node_field_ok() {  # <alias|host|user|port|hostkey> <value>
    case "$1" in
        alias)   case "$2" in ''|-*|*[!A-Za-z0-9._-]*) return 1;; esac ;;
        host)    case "$2" in ''|-*|*[!A-Za-z0-9.:-]*) return 1;; esac ;;
        user)    case "$2" in -*|*[!A-Za-z0-9._-]*) return 1;; esac ;;
        port)    case "$2" in ''|*[!0-9]*) return 1;; esac; [ "${#2}" -le 5 ] && [ "$2" -ge 1 ] && [ "$2" -le 65535 ] ;;
        hostkey) printf '%s\n' "$2" | grep -qxE '(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-[a-z0-9@.-]+) [A-Za-z0-9+/]+={0,2}' ;;
        *) return 1 ;;
    esac
}

# Pin a node's host key so the first connection never stops at "Are you sure...?".
# Only for a host that has NO key yet: ssh accepts any key listed for a host, so
# adding a second one (e.g. from a spoofed node list) would weaken the pin.
_known_hosts_add() {  # <host> <port> <hostkey>
    local host="$1" port="$2" key="$3" entry kh="$HOME/.ssh/known_hosts" known
    [ -n "$key" ] && _node_provisioned "$host" || return 0
    if ! _node_field_ok host "$host" || ! _node_field_ok port "$port" || ! _node_field_ok hostkey "$key"; then
        echo "[Warn] Ignoring an invalid host key for '$host' in the node list." >&2
        return 0
    fi
    [ "$port" = "22" ] && entry="$host" || entry="[$host]:$port"
    command -v ssh-keygen >/dev/null 2>&1 || return 0   # ssh asks (accept-new) instead
    mkdir -p "$HOME/.ssh"
    known=$(ssh-keygen -F "$entry" -f "$kh" 2>/dev/null | grep -v '^#' || :)
    if [ -n "$known" ]; then
        printf '%s\n' "$known" | awk '{print $2" "$3}' | grep -qxF "$key" && return 0
        echo "[Warn] The node list has a different host key for $entry than ~/.ssh/known_hosts - kept yours." >&2
        echo "       If your admin rebuilt that VM: ssh-keygen -R '$entry', then connect once." >&2
        return 0
    fi
    printf '%s %s\n' "$entry" "$key" >> "$kh"
    chmod 600 "$kh"
    echo "[OK] Host key for $host pinned in ~/.ssh/known_hosts"
}

# Make sure a catalogue node has an ssh alias (creates it from the catalogue if
# missing, reusing the active alias's key). Fails when the node has no host yet.
_node_ensure_alias() {  # <node line>
    local idx name alias host user sport pport region note hostkey key mode rsocks
    IFS='|' read -r idx name alias host user sport pport region note hostkey mode rsocks <<< "$1"
    if [ "$mode" = relay ]; then
        # A gateway reuses an alias the user already has: nothing is written to ~/.ssh.
        if _ssh_config_has_alias "$alias"; then return 0; fi
        echo "[Err] Gateway '$name' uses the ssh alias '$alias', which is missing from ~/.ssh/config. Restore that alias (a gateway never creates one)." >&2
        return 1
    fi
    if ! _node_field_ok alias "$alias"; then
        echo "[Err] Node '$name' has an invalid ssh alias in the node list - ask your admin." >&2
        return 1
    fi
    if _ssh_config_has_alias "$alias"; then
        _known_hosts_add "$host" "$sport" "$hostkey"
        return 0
    fi
    if ! _node_provisioned "$host"; then
        echo "[Err] Node '$name' has no host in the catalogue yet (not provisioned) - ask your admin, then 'proxy-nodes --refresh'."
        return 1
    fi
    if ! _node_field_ok host "$host" || ! _node_field_ok user "$user" || \
       { [ -n "$sport" ] && ! _node_field_ok port "$sport"; }; then
        echo "[Err] Node '$name' has an invalid host, user or SSH port in the node list - nothing was written to ~/.ssh/config. Ask your admin." >&2
        return 1
    fi
    key=$(_ssh_config_identity "$CLAUDE_SSH_HOST")
    [ -n "$key" ] || key="$CLAUDE_SSH_KEY"
    # Catalogue 'user' empty = everyone has their own account: reuse the User of the active alias.
    if [ -z "$user" ]; then
        user=$(_ssh_config_field "$CLAUDE_SSH_HOST" User)
        [ -n "$user" ] || user="$CLAUDE_SSH_USER"
    fi
    _ssh_config_add_alias "$alias" "$host" "$user" "$sport" "$key"
    if [ -n "$key" ]; then
        echo "[OK] ssh alias '$alias' -> ${user:+$user@}$host written to ~/.ssh/config (key: $key)"
    else
        echo "[OK] ssh alias '$alias' -> ${user:+$user@}$host written to ~/.ssh/config (no IdentityFile found on '$CLAUDE_SSH_HOST' - ssh will use your default key)"
    fi
    _known_hosts_add "$host" "$sport" "$hostkey"
}

# --- node tunnels (2.10: one self-healing owner per node, see _recovery_owner_start) ---

# proxy-status: one line per node tunnel (2.10 owners), then any unsupervised
# Chrome tunnel a profile before 2.10 left behind.
_node_status_lines() {
    local d slot host http socks why n nname nport npid header=0 owned='' route
    for slot in $(ls "$(_recovery_root)" 2>/dev/null); do
        case "$slot" in node-*) ;; *) continue;; esac
        d="$(_recovery_root)/$slot"
        _recovery_owner_pid "$d" >/dev/null || continue
        [ "$header" -eq 1 ] || { echo "=== Node tunnels (cc --node / chrome-proxy <node>) ==="; header=1; }
        host=$(_recovery_record_get "$d" host); http=$(_recovery_record_get "$d" http); socks=$(_recovery_record_get "$d" socks)
        n=$(_recovery_sessions "$d"); owned="$owned $socks"
        route=''
        [ "$(_recovery_record_get "$d" mode)" != relay ] || route="  gateway (server ports $(_recovery_record_get "$d" remote)/$(_recovery_record_get "$d" rsocks))"
        echo "[ON]  ${slot#node-}  $host  HTTP 127.0.0.1:$http  SOCKS 127.0.0.1:$socks$route  sessions: $n  (tunnel-stop ${slot#node-} stops it)"
        why=$(cut -d'|' -f1 "$d/ssh.status" 2>/dev/null)
        [ -z "$why" ] || echo "[!!]    last ssh error: $(_recovery_ssh_hint "$why" "$host")"
    done
    while IFS='|' read -r nname nport npid; do
        [ -n "$npid" ] || continue
        case " $owned " in *" $nport "*) continue;; esac
        echo "[ON]  Chrome tunnel : $nname -> 127.0.0.1:$nport (PID $npid, from an older profile - not self-healing; 'cc-stop' ends it)"
    done <<< "$(_node_tunnels_running)"
}

# Running per-node tunnels: "name|port|pid" per line.
_node_tunnels_running() {
    local idx name rest port pid
    while IFS='|' read -r idx name rest; do
        [ -n "$idx" ] || continue
        port=$(_node_socks_port "$idx")
        for pid in $(_ssh_listeners "$port"); do echo "$name|$port|$pid"; done
    done <<< "$(_nodes_catalogue_tsv)"
}

_node_tunnels_stop() {
    local name port pid
    while IFS='|' read -r name port pid; do
        [ -n "$pid" ] || continue
        kill "$pid" 2>/dev/null
        echo "[Kill] PID $pid (ssh, $name Chrome tunnel :$port)"
    done <<< "$(_node_tunnels_running)"
}

# --- commands ----------------------------------------------------------------
proxy-nodes() {  # [--refresh ...] | use [--force] [node] | gateway add|list|remove ...
    if [ "${1:-}" = use ]; then shift; _proxy_node_use "$@"; return; fi
    if [ "${1:-}" = gateway ]; then shift; _proxy_gateway "$@"; return; fi
    # (zsh prints a variable when 'local' re-declares it - declare everything once)
    local refresh=0 tmp updated source line idx name alias host user sport pport region note hostkey mode rsocks active
    local tstate hpid hname hport running mark target where found_active=0 cur dups
    local set_src="" new_val="" force=0 prev_domain prev_from prev_desc ok current
    local usage="usage: proxy-nodes [--refresh] [--from <vm alias>] [--domain <domain>] [--force]   ('' as the value = back to the guide's list)"
    # (the PowerShell spellings -Refresh / -From / -Domain / -Force work too)
    while [ $# -gt 0 ]; do
        case "$1" in
            --refresh|-r|-Refresh|refresh) refresh=1 ;;
            --force|-f|-Force) force=1 ;;
            --domain|-Domain|--from|-From)
                [ $# -ge 2 ] || { echo "$usage"; return 1; }
                case "$1" in *omain) set_src=domain ;; *) set_src=from ;; esac
                shift; new_val="$1" ;;
            --domain=*) new_val="${1#--domain=}"; set_src=domain ;;
            --from=*)   new_val="${1#--from=}"; set_src=from ;;
            list) ;;
            *) echo "[Err] Unknown argument '$1'. $usage"; return 1 ;;
        esac
        shift
    done
    if [ "$set_src" = domain ]; then
        new_val=$(printf '%s' "$new_val" | tr 'A-Z' 'a-z' | sed 's/[[:space:]]//g; s/\.$//')
        if [ -n "$new_val" ] && ! printf '%s' "$new_val" | grep -Eq '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$'; then
            echo "[Err] '$new_val' is not a domain name (example: proxy-nodes --domain example.com) - nothing changed."
            return 1
        fi
    elif [ "$set_src" = from ]; then
        if [ -n "$new_val" ] && ! printf '%s' "$new_val" | grep -Eq '^[A-Za-z0-9_][A-Za-z0-9._@-]*$'; then
            echo "[Err] '$new_val' is not an ssh alias or host (example: proxy-nodes --from jpvpn) - nothing changed."
            return 1
        fi
    fi
    [ -n "$set_src" ] && refresh=1

    if [ $refresh -eq 1 ]; then
        tmp=$(mktemp) || return 1
        prev_domain="$CLAUDE_PROXY_DOMAIN"; prev_from="$CLAUDE_NODES_FROM"; prev_desc=$(_nodes_source_desc)
        # One source at a time: setting one clears the other.
        case "$set_src" in
            domain) CLAUDE_PROXY_DOMAIN="$new_val"; CLAUDE_NODES_FROM="" ;;
            from)   CLAUDE_NODES_FROM="$new_val"; CLAUDE_PROXY_DOMAIN="" ;;
        esac
        ok=1
        _nodes_fetch "$tmp" "$set_src" || ok=0
        if [ $ok -eq 1 ] && { ! grep -q '"nodes"' "$tmp" || { command -v jq >/dev/null 2>&1 && ! jq -e '.nodes | type == "array"' "$tmp" >/dev/null 2>&1; }; }; then
            echo "[Err] Downloaded file doesn't look like a node catalogue - nothing changed."
            ok=0
        fi
        if [ $ok -eq 0 ]; then
            rm -f "$tmp"
            if [ -n "$set_src" ] && [ $force -eq 1 ]; then
                _conf_set CLAUDE_NODES_FROM "$CLAUDE_NODES_FROM"; _conf_set CLAUDE_PROXY_DOMAIN "$CLAUDE_PROXY_DOMAIN"; _conf_reload
                echo "[OK] Node list source saved anyway (--force): $(_nodes_source_desc) - run 'proxy-nodes --refresh' once it answers."
            elif [ -n "$set_src" ]; then
                CLAUDE_PROXY_DOMAIN="$prev_domain"; CLAUDE_NODES_FROM="$prev_from"
                echo "[Info] Node list source not changed (still: $prev_desc). Fix the problem above, or add --force to save it anyway."
            fi
            return 1
        fi
        # A node of the new list must not take the name of a registered gateway.
        if ! ( CLAUDE_PROXY_NODES=$tmp; _gateways_tsv >/dev/null ); then
            rm -f "$tmp"
            CLAUDE_PROXY_DOMAIN="$prev_domain"; CLAUDE_NODES_FROM="$prev_from"
            echo "[Err] The new node list was not saved: it clashes with your gateway registry (above). Remove or rename that gateway ('proxy-nodes gateway remove <name>'), then refresh again." >&2
            return 1
        fi
        if [ -n "$set_src" ]; then
            _conf_set CLAUDE_NODES_FROM "$CLAUDE_NODES_FROM"; _conf_set CLAUDE_PROXY_DOMAIN "$CLAUDE_PROXY_DOMAIN"; _conf_reload
            echo "[OK] Node list now comes from $(_nodes_source_desc) (saved to $CLAUDE_PROXY_CONF)"
        fi
        mv "$tmp" "$CLAUDE_PROXY_NODES"
        echo "[OK] Catalogue saved: $CLAUDE_PROXY_NODES"
        # Create the ssh aliases the catalogue promises (never touches existing ones).
        while IFS='|' read -r line; do
            [ -n "$line" ] || continue
            IFS='|' read -r idx name alias host user sport pport region note hostkey <<< "$line"
            if _ssh_config_has_alias "$alias"; then
                _node_ensure_alias "$line" >/dev/null   # pins the host key if given
                # Existing aliases are never rewritten - but say so when they point elsewhere.
                cur=$(_ssh_config_field "$alias" HostName)
                if _node_provisioned "$host" && [ -n "$cur" ] && [ "$cur" != "$host" ]; then
                    echo "[Warn] ssh alias '$alias' points to $cur, the catalogue says $host - edit ~/.ssh/config (or delete that Host block and refresh again)"
                fi
            elif _node_provisioned "$host"; then
                _node_ensure_alias "$line"
            else
                echo "[Info] Node '$name' is listed but has no host yet - skipped"
            fi
        done <<< "$(_nodes_catalogue_tsv)"
    fi

    cur=$(_ssh_config_field "$CLAUDE_SSH_HOST" HostName)
    current="$CLAUDE_SSH_HOST${cur:+ -> $cur}"
    _gateways_tsv >/dev/null || echo "[Warn] No gateway is available until that line is fixed." >&2
    if [ ! -f "$CLAUDE_PROXY_NODES" ] && [ -z "$(_nodes_tsv)" ]; then
        echo ""
        echo "[Info] No node list yet - get it from one of your VMs: proxy-nodes --from $CLAUDE_SSH_HOST"
        echo "       Current server: $current"
        echo ""
        return 0
    fi
    if [ -z "$(_nodes_tsv)" ]; then
        echo ""
        if [ -n "$CLAUDE_NODES_FROM" ]; then
            echo "[Info] $CLAUDE_NODES_FROM doesn't list any nodes yet - admin: 'sudo proxynodes-add ...' there, then 'proxy-nodes --refresh'."
        elif [ -n "$CLAUDE_PROXY_DOMAIN" ]; then
            echo "[Info] $CLAUDE_PROXY_DOMAIN lists no nodes (yet) - 'proxy-nodes --refresh' after your admin registers the VMs."
        else
            echo "[Info] No nodes listed. This guide doesn't publish any VMs - get your list privately from one of your VMs:"
            echo "       proxy-nodes --from $CLAUDE_SSH_HOST          (or from public DNS: proxy-nodes --domain <domain>)"
        fi
        echo "       Current server: $current (cc / cx / chrome-proxy keep using it)"
        echo ""
        return 0
    fi

    updated=$(sed -n 's/.*"updated"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CLAUDE_PROXY_NODES" 2>/dev/null | head -1)
    source=$(sed -n 's/.*"source"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CLAUDE_PROXY_NODES" 2>/dev/null | head -1)
    where="the guide's nodes.json"
    [ -n "$source" ] && where="$source"
    [ -n "$updated" ] && where="$where, updated $updated"
    echo ""
    echo "=== Proxy nodes (catalogue: $CLAUDE_PROXY_NODES, from $where) ==="
    if [ -n "$CLAUDE_NODES_FROM" ] && [ "$source" != "ssh:$CLAUDE_NODES_FROM" ]; then
        echo "[Info] Your list source is $CLAUDE_NODES_FROM, but this copy came from ${source:-elsewhere} - 'proxy-nodes --refresh' reloads it"
    elif [ -n "$CLAUDE_PROXY_DOMAIN" ] && [ "$source" != "dns:$CLAUDE_PROXY_DOMAIN" ]; then
        echo "[Info] PROXY_DOMAIN is '$CLAUDE_PROXY_DOMAIN' but this list came from elsewhere - 'proxy-nodes --refresh' reloads it"
    fi
    dups=$(_nodes_catalogue_tsv | cut -d'|' -f1 | sort | uniq -d | tr '\n' ' ')
    [ -n "$dups" ] && echo "[Warn] Several nodes share slot(s) $dups- their Chrome tunnels would collide. Tell your admin."
    echo ""
    read -r tstate hpid hname hport <<< "$(_tunnel_health)"
    running=$(_node_tunnels_running)
    active=$(_node_active_name)
    while IFS='|' read -r idx name alias host user sport pport region note hostkey mode rsocks; do
        [ -n "$idx" ] || continue
        mark=" "; where=""
        # By name: a gateway shares its alias with the server's ordinary node.
        if [ "$name" = "$active" ]; then
            mark="*"; found_active=1
            case "$tstate" in
                ok) where="ACTIVE - cc/cx tunnel UP (127.0.0.1:${hport:-$CLAUDE_HTTP_PORT} / :$CLAUDE_SOCKS_PORT)" ;;
                *)  where="ACTIVE - tunnel down ('cc' starts it)" ;;
            esac
        fi
        if printf '%s\n' "$running" | grep -q "^$name|"; then
            where="${where:+$where; }Chrome tunnel UP (:$(_node_socks_port "$idx"))"
        fi
        if [ "$mode" = relay ]; then
            target="$alias, server ports $pport/$rsocks"
            _ssh_config_has_alias "$alias" || where="${where:+$where; }the ssh alias '$alias' is missing from ~/.ssh/config (restore it)"
        elif _node_provisioned "$host"; then
            target="${user:+$user@}$host"
            _ssh_config_has_alias "$alias" || where="${where:+$where; }no ssh alias yet ('proxy-nodes --refresh' creates it)"
        else
            # no address in the list, but your ~/.ssh/config may have one
            target=$(_ssh_config_field "$alias" HostName)
            if [ -n "$target" ]; then target="$target (your alias)"; else target="<not provisioned>"; fi
        fi
        printf '  %s %-5s %-8s %-11s %-30s %s\n' "$mark" "$name" "$alias" "$region" "$target" "$where"
    done <<< "$(_nodes_tsv | sort -t'|' -k8,8 -k1,1n)"
    if [ $found_active -eq 0 ]; then
        echo "  * ($current)  - current server, not in this list"
    fi
    echo ""
    echo "  proxy-nodes use <name>             make it the node cc / cx use (restarts the tunnel if it's up)"
    echo "  chrome-proxy <name>                open a Chrome window through that node (own tunnel; several nodes can be open)"
    echo "  chrome-proxy <name> --profile <p>  another Chrome profile through the same node ('chrome-proxy --list' lists them)"
    echo "  proxy-nodes --refresh              reload the list and create any missing ssh aliases"
    echo "  proxy-nodes --from <vm>            take the list (privately, over SSH) from another VM from now on"
    echo "  proxy-nodes gateway list           your gateways ('gateway add NAME SSH_ALIAS HTTP_PORT SOCKS_PORT', 'gateway remove NAME')"
    echo ""
}

_proxy_node_use() {  # [--force] [node]
    if ! _proxy_operation_owned; then _proxy_operation_run _proxy_node_use "$@"; return; fi
    if _proxy_shared; then
        echo '[Shared] The default server is controlled by the proxy owner. Use cc/cx --node <name> for a configured node endpoint.'
        [ $# -eq 0 ]; return
    fi
    local force=0 want='' line idx name alias host user sport pport region note hostkey mode='' rsocks='' newmode=dynamic newrs=0 n dir
    _recovery_adopt >/dev/null 2>&1 || :
    while [ $# -gt 0 ]; do
        case "$1" in --force|-f) force=1 ;; *) want="$1" ;; esac
        shift
    done
    if [ -z "$want" ]; then
        name=$(_node_active_name)
        if [ -n "$name" ]; then
            echo "[..] Active node: $name ($CLAUDE_SSH_HOST) - 'proxy-nodes use <name>' switches, 'proxy-nodes' lists them"
        else
            echo "[..] Active server: $CLAUDE_SSH_HOST (not in the node catalogue) - 'proxy-nodes' lists the known nodes"
        fi
        return 0
    fi

    if line=$(_node_lookup "$want"); then
        IFS='|' read -r idx name alias host user sport pport region note hostkey mode rsocks <<< "$line"
        _node_ensure_alias "$line" || return 1
    elif ! _gateway_name_reserved "$want" && _ssh_config_has_alias "$want"; then
        name="$want"; alias="$want"; pport=""
        # Leaving a gateway: its HTTP port is not the VM's tinyproxy port.
        [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" = dynamic ] || pport=8888
        echo "[Info] '$want' is not in the node catalogue but exists in ~/.ssh/config - using it as-is."
    else
        _gateways_tsv >/dev/null || :
        if _gateway_name_reserved "$want"; then
            echo "[Err] '$want' is a gateway in $CLAUDE_PROXY_GATEWAYS, which cannot be used now (see above, or 'proxy-nodes gateway list'). Nothing changed." >&2
        else
        echo "[Err] Unknown node '$want'. 'proxy-nodes' lists them ('proxy-nodes --refresh' fetches the latest)."
        fi
        return 1
    fi
    if [ "$mode" = relay ]; then newmode=relay newrs=$rsocks; fi

    # The same server is another route when one is a gateway, or a different gateway.
    if [ "$alias" = "$CLAUDE_SSH_HOST" ] && [ "$newmode" = "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" ] && \
       { [ "$newmode" = dynamic ] || { [ "$pport" = "$CLAUDE_REMOTE_PROXY_PORT" ] && [ "$newrs" = "${CLAUDE_REMOTE_SOCKS_PORT:-0}" ]; }; }; then
        echo "[OK] '$name' is already the active node ($alias)"
        return 0
    fi

    # Sessions on the default tunnel would move to the new node without notice.
    n=0
    if dir=$(_recovery_identity main 2>/dev/null); then n=$(_recovery_sessions "$dir"); fi
    if [ "$n" -gt 0 ] && [ "$force" -eq 0 ]; then
        echo "[Node] $n session(s) use the default node ($CLAUDE_SSH_HOST). They would move to $name."
        echo "       For this terminal only: cc --node $name   (or cx --node $name)"
        echo "       Move them anyway:        proxy-nodes use $name --force"
        return 1
    fi

    local was_up=0 env_on=0 stable_http=$CLAUDE_HTTP_PORT stable_socks=$CLAUDE_SOCKS_PORT
    [ "$(_tunnel_health | awk '{print $1}')" = "ok" ] && was_up=1
    [ -z "$dir" ] || ! _recovery_owner_pid "$dir" >/dev/null || was_up=1
    [ -n "${HTTPS_PROXY:-}" ] && env_on=1
    if [ "$was_up" -eq 1 ]; then
        echo '[Warn] Switching the main endpoint also moves untracked clients: plain CLI, extensions, default Chrome and other accounts using it.' >&2
        echo '       Explicit named-node clients keep their own node ports.' >&2
    fi

    _conf_set CLAUDE_SSH_HOST "$alias" || return 1
    _conf_set CLAUDE_SSH_SOCKS_MODE "$newmode" && _conf_set CLAUDE_REMOTE_SOCKS_PORT "$newrs" || return 1
    if [ "$newmode" = relay ]; then
        # A gateway is reached through its alias alone: a saved user, key or port belongs to the old server.
        _conf_set CLAUDE_SSH_USER '' && _conf_set CLAUDE_SSH_KEY '' && _conf_set CLAUDE_SSH_PORT 22 || return 1
    fi
    if [ -n "$pport" ]; then _conf_set CLAUDE_REMOTE_PROXY_PORT "$pport" || return 1; fi
    if [ $was_up -eq 1 ]; then
        echo "[Node] Switching the cc/cx tunnel to $name ($alias)..."
        tunnel-stop || return 1
    fi
    _conf_reload || return 1
    CLAUDE_HTTP_PORT=$stable_http CLAUDE_SOCKS_PORT=$stable_socks
    if [ $was_up -eq 1 ]; then
        tunnel-start || return 1
        _recovery_adopt >/dev/null 2>&1 || :
        if [ "$CLAUDE_SSH_HOST" != "$alias" ] || [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" != "$newmode" ] || \
           { [ "$newmode" = relay ] && [ "$(_node_active_name)" != "$name" ]; }; then
            echo '[Err] Default-node switch did not establish the requested route. Run proxy-status.' >&2
            return 1
        fi
        [ $env_on -eq 1 ] && proxy-on
    fi
    echo "[OK] Active node: $name ($alias) - HTTP :$CLAUDE_HTTP_PORT / SOCKS :$CLAUDE_SOCKS_PORT"
    echo "[Info] Open shells keep the old node until they run: source $CLAUDE_PROXY_SELF"
}

# ============================================================
# 1. SSH tunnel: -L (HTTP proxy for Claude) + -D (SOCKS5 for Chrome)
# ============================================================

# What to tell the user when the tunnel does not come up: the classified reason
# and its fix first, then the actual ssh output (owner's stderr, else the log).
_recovery_failure_report() {  # [slot dir]
    local dir="${1:-}" why=''
    [ -n "$dir" ] || dir=$(_recovery_identity 2>/dev/null) || dir=''
    if [ -n "$dir" ]; then why=$(cut -d'|' -f1 "$dir/ssh.status" 2>/dev/null); fi
    echo "[Err] SSH tunnel failed to start within 10s."
    if [ -n "$why" ]; then echo "       $(_recovery_ssh_hint "$why" "$CLAUDE_SSH_HOST")"; fi
    echo "       ssh said:"
    if [ -n "$dir" ] && [ -s "$dir/ssh.err" ]; then tail -n 5 "$dir/ssh.err" | sed 's/^/       /'
    else tail -n 5 "$CLAUDE_TUNNEL_LOG" 2>/dev/null | sed 's/^/       /'; fi
    echo "       (full log: $CLAUDE_TUNNEL_LOG - 'proxy-status --fix' for more)"
}

# tunnel-start <node> for a node that is not the default: its own owner and ports.
_node_tunnel_up() {  # <node>
    local line dir attempts=0 http='' socks='' alias='' fresh=1
    if ! command -v ssh >/dev/null 2>&1; then echo "[Err] 'ssh' not found - no tunnel is possible. Install an OpenSSH client."; return 1; fi
    if line=$(_node_lookup "$1"); then _node_ensure_alias "$line" || return 1; fi
    read -r http socks alias <<< "$(_node_ctx "$1" && echo "$CLAUDE_HTTP_PORT $CLAUDE_SOCKS_PORT $CLAUDE_SSH_HOST")"
    [ -n "$http" ] || return 1
    if _is_wsl 2>/dev/null; then _ensure_ssh_agent; fi
    ! _recovery_owner_pid "$(_recovery_root)/$(_node_slot "$1")" >/dev/null 2>&1 || fresh=0
    dir=$(_recovery_owner_start claude "$1") || return 1
    while ! _port_in_use "$http" && [ $attempts -lt 20 ]; do sleep 0.5; attempts=$((attempts+1)); done
    if _port_in_use "$http"; then
        _gateway_ports_owned "$1" "$dir" || return 1
        if [ "$fresh" -eq 1 ] && line=$(_node_lookup "$1") && _node_line_is_gateway "$line"; then
            # One request through a new gateway tunnel, so a refused forward is reported now.
            _proxy_probe "$http" 6 >/dev/null 2>&1 || :
            if _gateway_forward_blocked "$1" "$dir"; then _recovery_owner_stop "$dir" >/dev/null; return 1; fi
        fi
        echo "[OK]  $1 tunnel up: HTTP 127.0.0.1:$http  SOCKS 127.0.0.1:$socks  -> $alias  (self-healing; this node only)"
        return 0
    fi
    _recovery_failure_report "$dir"
    _recovery_owner_stop "$dir" >/dev/null
    return 1
}

tunnel-start() {  # [node]
    if ! _proxy_operation_owned; then _proxy_operation_run tunnel-start "$@"; return; fi
    if _proxy_shared; then
        echo '[Shared] Using the configured proxy endpoints; this account does not start or manage the tunnel.'
        return 0
    fi
    _recovery_adopt >/dev/null 2>&1 || :
    if [ -n "${1:-}" ]; then
        local nslot
        nslot=$(_node_slot "$1") || return 1
        if [ "$nslot" != main ]; then
            local ndir
            ndir=$(_recovery_identity "$nslot") || return 1
            if ! _recovery_owner_pid "$ndir" >/dev/null; then
                _conf_check_restart_ports "$nslot" "$1" || return 1
            fi
            _node_tunnel_up "$1"; return
        fi
    fi
    _recovery_adopt >/dev/null 2>&1 || :   # use the live owner's tunnel, not stale settings
    _socks_route_check || return 1
    # Everything below needs an ssh client, and without this guard the failure
    # is opaque: the backgrounded start swallows "command not found" and you get
    # a bare "tunnel failed to start" instead.
    if ! command -v ssh >/dev/null 2>&1; then
        echo "[Err] 'ssh' not found - no tunnel is possible. Install an OpenSSH client:"
        echo "       Debian/Ubuntu: sudo apt install openssh-client"
        echo "       Fedora/RHEL:   sudo dnf install openssh-clients"
        echo "       Alpine:        sudo apk add openssh-client"
        echo "       macOS:         included with the system (check your PATH)"
        return 1
    fi

    # Auto-heal: a HEALTHY tunnel is reused (adopting its port if it's on a
    # fallback), a STALE ssh is killed and replaced, and a FOREIGN app keeps its
    # port - the tunnel simply falls back to the next free port instead.
    if _watchdog_pid >/dev/null; then
        echo "[Info] Shared recovery owner is running; keeping HTTP :$CLAUDE_HTTP_PORT / SOCKS :$CLAUDE_SOCKS_PORT."
        return 0
    fi
    local tstate hpid hname hport newp healing=""
    read -r tstate hpid hname hport <<< "$(_tunnel_health)"
    if [ "$tstate" = "ok" ]; then
        # Listening is not enough: a tunnel that no longer answers is shared by
        # every tab, so replace it now instead of reusing it.
        [ -n "$hport" ] || hport=$CLAUDE_HTTP_PORT
        case "$(_proxy_probe "$hport" 6)" in
            dead*)
                echo "[Heal] SSH tunnel (PID $hpid) is up but not answering - restarting it for every window..."
                export CLAUDE_HTTP_PORT=$hport
                tstate=stale healing=1
                ;;
        esac
    fi
    case "$tstate" in
        ok)
            if [ "${CLAUDE_TUNNEL_WATCHDOG:-1}" = "1" ] && ! _watchdog_pid >/dev/null; then
                # Started by an older profile: give it an owner on the same ports (replaces it).
                [ "$hport" = "$CLAUDE_HTTP_PORT" ] || export CLAUDE_HTTP_PORT=$hport
                _watchdog_spawn >/dev/null || return 1
                echo "[OK]  Self-healing tunnel up on HTTP :$CLAUDE_HTTP_PORT / SOCKS :$CLAUDE_SOCKS_PORT"
                return 0
            fi
            if [ "$hport" != "$CLAUDE_HTTP_PORT" ]; then
                export CLAUDE_HTTP_PORT=$hport
                echo "[OK]  SSH tunnel already running (PID $hpid) on fallback port $hport - using it"
            else
                echo "[OK]  SSH tunnel already running (PID $hpid)"
            fi
            return 0
            ;;
        stale)
            [ -n "$healing" ] || echo "[Heal] Stale ssh tunnel (PID $hpid) - killing it and starting fresh..."
            tunnel-stop
            ;;
        foreign)
            if _killswitch_on; then
                # A moved port would no longer match Claude's pinned settings: refuse instead.
                echo "[Err] $hname (PID $hpid) is on proxy port $CLAUDE_HTTP_PORT. With the kill switch on the tunnel does not move silently."
                echo "      Fix: close that program, or move the tunnel for good: proxy-config set HTTP_PORT $((CLAUDE_HTTP_PORT+10))"
                return 1
            fi
            echo "[Info] Port $CLAUDE_HTTP_PORT is used by '$hname' (PID $hpid) - that's another app, leaving it alone."
            if ! newp=$(_find_free_port $((CLAUDE_HTTP_PORT+1))); then
                echo "[Err] No free port found in $((CLAUDE_HTTP_PORT+1))-$((CLAUDE_HTTP_PORT+20)) - free one up or change CLAUDE_HTTP_PORT (proxy-config edit)."
                return 1
            fi
            export CLAUDE_HTTP_PORT=$newp
            echo "[Info] Falling back to free port $newp for the HTTP proxy (this session)."
            ;;
    esac

    # The SOCKS port can be squatted by another app too (ssh owners were handled
    # above) - fall back the same way so ExitOnForwardFailure doesn't kill ssh.
    if _port_in_use "$CLAUDE_SOCKS_PORT"; then
        local spid sname snew
        spid=$(_listeners "$CLAUDE_SOCKS_PORT" | head -1)
        sname=$(_proc_name "$spid")
        if _killswitch_on; then
            echo "[Err] ${sname:-another program} (PID ${spid:-?}) is on SOCKS port $CLAUDE_SOCKS_PORT. With the kill switch on the tunnel does not move silently."
            echo "      Fix: close that program, or move the tunnel for good: proxy-config set SOCKS_PORT $((CLAUDE_SOCKS_PORT+10))"
            return 1
        fi
        if ! snew=$(_find_free_port $((CLAUDE_SOCKS_PORT+1))); then
            echo "[Err] SOCKS port $CLAUDE_SOCKS_PORT is used by '$sname' and no free port found nearby."
            return 1
        fi
        echo "[Info] SOCKS port $CLAUDE_SOCKS_PORT is used by '$sname' (PID $spid) - falling back to $snew."
        export CLAUDE_SOCKS_PORT=$snew
    fi

    # WSL: load the key first so 'ssh -f' won't block on a passphrase it can't answer.
    _is_wsl && _ensure_ssh_agent

    echo "[SSH] Starting tunnel to $CLAUDE_SSH_HOST..."
    # stderr -> log so a failed tunnel is debuggable (auth error vs. network timeout).
    if [ "${CLAUDE_TUNNEL_WATCHDOG:-1}" = "1" ]; then
        _watchdog_spawn
    else
        _tunnel_ssh_args || return 1
        ssh -f ${_CP_SSH_ARGS[@]+"${_CP_SSH_ARGS[@]}"} 2>"$CLAUDE_TUNNEL_LOG"
    fi

    local attempts=0
    while ! _port_in_use "$CLAUDE_HTTP_PORT" && [ $attempts -lt 20 ]; do
        sleep 0.5
        attempts=$((attempts+1))
    done

    if _port_in_use "$CLAUDE_HTTP_PORT"; then
        echo "[OK]  SSH tunnel up:"
        if [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" = relay ]; then
            echo "       HTTP  127.0.0.1:$CLAUDE_HTTP_PORT -> gateway HTTP port $CLAUDE_REMOTE_PROXY_PORT on $CLAUDE_SSH_HOST   (Claude / Codex)"
            echo "       SOCKS 127.0.0.1:$CLAUDE_SOCKS_PORT -> gateway SOCKS port $CLAUDE_REMOTE_SOCKS_PORT on $CLAUDE_SSH_HOST   (Chrome / apps)"
        else
        echo "       HTTP  127.0.0.1:$CLAUDE_HTTP_PORT -> VM tinyproxy:$CLAUDE_REMOTE_PROXY_PORT   (Claude / Codex)"
        echo "       SOCKS 127.0.0.1:$CLAUDE_SOCKS_PORT                                   (Chrome / apps)"
        fi
        if _watchdog_pid >/dev/null; then
            echo "       Watchdog on: reconnects by itself if the link drops (log: $CLAUDE_TUNNEL_LOG)"
        fi
    else
        # Report first (the owner's ssh.status is what explains it), then stop the
        # watchdog so it does not keep retrying a tunnel that can't start.
        _recovery_failure_report
        _watchdog_stop >/dev/null
        return 1
    fi
}

tunnel-stop() {  # [node]
    if ! _proxy_operation_owned; then _proxy_operation_run tunnel-stop "$@"; return; fi
    if _proxy_shared; then
        echo '[Shared] Tunnel stop is managed by the proxy owner; no tunnel was stopped.' >&2
        return 1
    fi
    if [ -n "${1:-}" ]; then
        local nslot ndir
        nslot=$(_node_slot "$1") || return 1
        if [ "$nslot" != main ]; then
            ndir=$(_recovery_identity "$nslot") || return 1
            if _recovery_owner_pid "$ndir" >/dev/null; then
                _recovery_owner_stop "$ndir" || return 1
                echo "[OK] $1 tunnel stopped (other nodes keep running)"
            else
                echo "[Info] No $1 tunnel running"
            fi
            return 0
        fi
    fi
    _recovery_adopt >/dev/null 2>&1 || :   # use the live owner's tunnel, not stale settings
    # Kill every SSH process listening on either forwarded port (ours, including
    # stale leftovers), then verify. Non-ssh apps that happen to sit on a tunnel
    # port are NOT ours - they are reported and left alone.
    local pid name port still p wd_msg loop
    local ssh_pids=() survivors=()

    # The owner goes first, or it would just start ssh again (it takes its ssh with it).
    # Every live owner under this profile's state root counts: after an upgrade the
    # previous version's owner can sit in a differently named directory.
    if [ -n "$(_recovery_owned_dirs)" ]; then
        _recovery_stop_owners || return 1
        echo "[OK] Recovery stopped; proxy settings remain enabled until proxy-off."
        return 0
    fi
    if _legacy_watchdog_pid >/dev/null; then
        _legacy_watchdog_stop || return 1
        echo '[OK] Previous watchdog stopped; new recovery can start on the same ports.'
        return 0
    fi
    wd_msg=$(_watchdog_stop)
    [ -n "$wd_msg" ] && echo "$wd_msg"

    for pid in $( { _listeners "$CLAUDE_HTTP_PORT"; _listeners "$CLAUDE_SOCKS_PORT"; } | sort -u ); do
        name=$(_proc_name "$pid")
        if { [ -z "$name" ] || _is_ssh_name "$name"; } && { [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" != relay ] || _relay_pid_ours "$pid"; }; then
            ssh_pids+=("$pid")
        else
            echo "[Skip] PID $pid ($name) on a tunnel port - another app, left alone"
        fi
    done

    if [ ${#ssh_pids[@]} -eq 0 ]; then
        if [ -n "$wd_msg" ]; then echo "[OK] Tunnel stopped"; else echo "[Info] No tunnel running on ports $CLAUDE_HTTP_PORT / $CLAUDE_SOCKS_PORT"; fi
        return 0
    fi

    # A leftover loop from an older profile would start ssh again at once.
    for pid in ${ssh_pids[@]+"${ssh_pids[@]}"}; do
        if loop=$(_orphan_loop_parent "$pid"); then
            if _stop_orphan_loop "$loop"; then echo "[Kill] PID $loop (leftover tunnel loop from an older profile, no terminal)"
            else echo "[Warn] Could not stop the leftover tunnel loop PID $loop - it will restart ssh. Try: kill -9 $loop"; fi
        fi
    done
    for pid in ${ssh_pids[@]+"${ssh_pids[@]}"}; do
        kill "$pid" 2>/dev/null
        echo "[Kill] PID $pid (ssh)"
    done

    # Verify the ssh listeners are actually gone; escalate to SIGKILL if one lingers.
    # Only SSH survivors count as failure - foreign apps are none of our business.
    sleep 0.5
    for port in "$CLAUDE_HTTP_PORT" "$CLAUDE_SOCKS_PORT"; do
        still=$(_ssh_listeners "$port")
        if [ -n "$still" ]; then
            for p in $(_ssh_listeners "$port"); do kill -9 "$p" 2>/dev/null; done
            sleep 0.3
            still=$(_ssh_listeners "$port")
        fi
        [ -n "$still" ] && survivors+=("$port held by ssh PID(s): $(printf '%s\n' "$still" | tr '\n' ' ')")
    done

    if [ ${#survivors[@]} -eq 0 ]; then
        echo "[OK] Tunnel stopped"
    else
        echo "[Err] Could not stop everything (even with SIGKILL):"
        for p in ${survivors[@]+"${survivors[@]}"}; do echo "       $p"; done
        echo "       Inspect: lsof -i:$CLAUDE_HTTP_PORT -i:$CLAUDE_SOCKS_PORT"
        echo "       A process you don't own needs sudo; a wedged one may need a re-login."
        return 1
    fi
}

# Back-compat stubs: the separate HTTP bridge is gone - the VM runs the proxy now,
# and 'tunnel-start' forwards straight to it.

# ============================================================
# 2. Proxy env vars (+ Claude settings.json sync)
# ============================================================

proxy-on() {
    local url="http://127.0.0.1:$CLAUDE_HTTP_PORT"
    export http_proxy="$url"
    export HTTP_PROXY="$url"
    export https_proxy="$url"
    export HTTPS_PROXY="$url"
    export no_proxy="$CLAUDE_NO_PROXY"
    export NO_PROXY="$CLAUDE_NO_PROXY"
    echo "[OK] Env vars set: HTTPS_PROXY=$url"
    _claude_settings_proxy_on
    if _is_wsl && [ "${CLAUDE_SYNC_WINDOWS_SETTINGS:-0}" != "1" ]; then
        echo "[Info] WSL: Windows apps can use this tunnel too at $url (Windows-side Claude: proxy-config set SYNC_WINDOWS_SETTINGS 1)"
    fi
}

proxy-off() {
    unset http_proxy HTTP_PROXY https_proxy HTTPS_PROXY no_proxy NO_PROXY
    echo "[OK] Env vars cleared"
    if ! _killswitch_on; then
        _claude_settings_proxy_off
    elif [ "${CLAUDE_SYNC_SETTINGS:-0}" = 1 ]; then
        echo "[Kill switch] Claude's settings keep the proxy, so plain 'claude' cannot go out directly ('proxy-config killswitch off' allows that)."
    fi
}

# Kill switch: everything that would let Claude/Codex traffic leak, checked right
# before launch. Prints one reason and one fix and fails; silent when all is well.
_killswitch_check() {  # <http port> <socks port> [slot dir]
    _killswitch_on || return 0
    local http="$1" socks="$2" hosts dir="${3:-}" own='' spid sstamp port pid fix state
    hosts=$(_noproxy_exempts "$CLAUDE_NO_PROXY" | tr '\n' ' ' | sed 's/ $//')
    if [ -n "$hosts" ]; then
        echo "[Kill switch] NO_PROXY would send $hosts DIRECT (from your own IP) - not launched."
        echo "              Fix: remove the matching entries from CLAUDE_NO_PROXY (proxy-config edit)."
        return 1
    fi
    # Our ssh is the one the owner published - checked by start identity, so a reused PID is not it.
    if ! _proxy_shared; then
    [ -n "$dir" ] || dir=$(_recovery_identity 2>/dev/null) || dir=''
    if [ -n "$dir" ] && IFS='|' read -r spid sstamp < "$dir/ssh.pid" 2>/dev/null; then
        # An owner started by 2.11.3 or older saved macOS ps padding: compare trimmed.
        sstamp=${sstamp%"${sstamp##*[! ]}"}
        if [ -n "$sstamp" ] && [ "$(_recovery_process_identity "$spid" 2>/dev/null)" = "$sstamp" ]; then own=$spid; fi
    fi
    for port in "$http" "$socks"; do
        if [ "$port" = "$http" ]; then fix="proxy-config set HTTP_PORT $((http+10))"; else fix="proxy-config set SOCKS_PORT $((socks+10))"; fi
        for pid in $(_listeners "$port"); do
            [ "$pid" = "$own" ] && continue
            # Without an owner (TUNNEL_WATCHDOG=0) there is no record: our tunnel is
            # the ssh that forwards this HTTP port and SOCKS port, as tunnel-start runs it.
            if [ "${CLAUDE_TUNNEL_WATCHDOG:-1}" != 1 ] && _is_ssh_name "$(_proc_name "$pid")"; then
                if ( CLAUDE_HTTP_PORT=$http CLAUDE_SOCKS_PORT=$socks; _ssh_cmd_is_tunnel "$(ps -ww -p "$pid" -o command= 2>/dev/null)" ); then continue; fi
            fi
            echo "[Kill switch] $(_proc_name "$pid" || :) (PID $pid) is on proxy port $port, not the tunnel - Claude/Codex traffic could go to it. Not launched."
            echo "              Fix: close that program, or move the tunnel: $fix"
            return 1
        done
        if [ -z "$(_listeners "$port")" ] && _port_bound "$port"; then
            echo "[Kill switch] another user's program is on proxy port $port, not the tunnel - Claude/Codex traffic could go to it. Not launched."
            echo "              Fix: move the tunnel: $fix"
            return 1
        fi
    done
    fi
    # Claude reads its settings.json over the shell, so it must name this same port.
    if [ "$http" = "$CLAUDE_HTTP_PORT" ] && [ "${CLAUDE_SYNC_SETTINGS:-0}" = 1 ] && command -v jq >/dev/null 2>&1; then
        _killswitch_ensure_pin >/dev/null
        state=$(_killswitch_pin_state)
        if [ "$state" != "pinned $http" ]; then
            echo "[Kill switch] Claude's settings ($CLAUDE_SETTINGS) could not be pointed at the tunnel on port $http ($state) - not launched."
            echo "              Fix: repair that file (valid JSON), or 'proxy-config killswitch off'."
            return 1
        fi
    fi
}

# proxy-status --fix's kill-switch lines, with its own ok / warn / fail markers.
_killswitch_report() {  # <ok> <warn> <bad>
    local ok="$1" warn="$2" bad="$3" state hosts
    if ! _killswitch_on; then
        echo "$warn Kill switch OFF - with the tunnel down, plain 'claude' / 'codex' go out from your own IP. Fix: proxy-config killswitch on"
        return 0
    fi
    state=$(_killswitch_pin_state)
    case "$state" in
        "pinned $CLAUDE_HTTP_PORT") echo "$ok  Kill switch on - Claude's settings pinned to 127.0.0.1:$CLAUDE_HTTP_PORT" ;;
        mismatch*) echo "$bad Kill switch on, but Claude's settings point at port ${state#mismatch } (tunnel: $CLAUDE_HTTP_PORT). Fix: proxy-config killswitch on" ;;
        'unpinned sync-off') echo "$warn Kill switch on, but settings.json is not managed (SYNC_SETTINGS=0): only cc-launched Claude is protected" ;;
        'unpinned no-jq') echo "$warn Kill switch on, but jq is missing: Claude's settings cannot be pinned. Fix: install jq" ;;
        *) echo "$bad Kill switch on, but Claude's settings are not pinned ($state). Fix: proxy-config killswitch on" ;;
    esac
    hosts=$(_noproxy_exempts "$CLAUDE_NO_PROXY" | tr '\n' ' ' | sed 's/ $//')
    [ -z "$hosts" ] || echo "$bad NO_PROXY would send $hosts DIRECT - cc/cx refuse to start. Fix: remove those entries (proxy-config edit)"
    [ "${CLAUDE_PLAIN_COMMANDS:-off}" = auto ] || \
        echo "$warn plain 'codex' is not protected (Codex reads only the shell). Fix: proxy-config set PLAIN_COMMANDS auto - or always use cx"
}

# Kill switch: show it, or switch it (saved to the conf file).
_proxy_killswitch() {
    local action="${1:-status}" running=0 f state hosts
    case "$action" in
        status) ;;
        on|off)
            # Decide before the reload, which re-reads every function and setting.
            _watchdog_pid >/dev/null 2>&1 && running=1
            _conf_set CLAUDE_KILLSWITCH "$action"
            _conf_reload
            if [ "$action" = on ]; then
                _killswitch_ensure_pin >/dev/null
                echo "[OK] Kill switch ON - Claude and Codex cannot go out directly. Saved to $CLAUDE_PROXY_CONF"
            elif [ "$running" -eq 1 ]; then
                echo "[OK] Kill switch OFF. A tunnel is running, so Claude keeps the proxy until 'proxy-off' / 'cc-stop'."
            else
                _claude_settings_proxy_off >/dev/null
                echo "[OK] Kill switch OFF - with no tunnel, plain 'claude' now goes out directly (from your own IP)."
            fi
            return 0 ;;
        *) echo 'usage: proxy-config killswitch [status|on|off]'; return 2 ;;
    esac

    if _killswitch_on; then echo "=== Kill switch: ON ==="; else echo "=== Kill switch: OFF (pre-2.9 behaviour) - 'proxy-config killswitch on' ==="; fi
    if [ "${CLAUDE_SYNC_SETTINGS:-0}" != 1 ]; then
        echo "[!!]  Claude : settings.json is not managed (SYNC_SETTINGS=0) - only cc-launched Claude is protected. Fix: proxy-config set SYNC_SETTINGS 1"
    elif ! command -v jq >/dev/null 2>&1; then
        echo "[!!]  Claude : jq is missing, so settings.json cannot be pinned - only cc-launched Claude is protected. Fix: install jq"
    else
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            if _settings_file_pinned "$f"; then
                echo "[ON]  Claude : pinned to 127.0.0.1:$CLAUDE_HTTP_PORT ($f) - plain 'claude' and IDEs use the tunnel or fail"
            elif _killswitch_on; then
                echo "[!!]  Claude : $f does not point at the tunnel - run 'proxy-config killswitch on' to fix it"
            else
                echo "[OFF] Claude : not pinned ($f) - plain 'claude' goes direct while no tunnel is up"
            fi
        done <<< "$(_settings_targets 2>/dev/null)"
    fi
    if [ "${CLAUDE_PLAIN_COMMANDS:-off}" = auto ]; then
        echo "[ON]  Codex  : protected when started with cx and as plain 'codex'"
    else
        echo "[..]  Codex  : protected when started with cx; plain 'codex' reads only your shell and may go direct (proxy-config set PLAIN_COMMANDS auto)"
    fi
    hosts=$(_noproxy_exempts "$CLAUDE_NO_PROXY" | tr '\n' ' ')
    if [ -z "$hosts" ]; then echo "[OK]  NO_PROXY : no API host is exempted"
    else echo "[!!]  NO_PROXY : would send $hosts DIRECT - remove those entries (proxy-config edit)"; fi
    echo "      Not covered: the Claude Desktop app, browsers and other apps (chrome-proxy has its own fail-closed rules)."
}

# --- Confirm the external IP really is the proxy's (VM's), not the client's ---
_verify_proxy_ip() {  # [http port]
    echo "[Check] Verifying the external IP is the proxy's..."
    local proxied direct
    # THROUGH the proxy (explicit -x, doesn't depend on env vars)...
    proxied=$(curl -s --max-time 10 -x "http://127.0.0.1:${1:-$CLAUDE_HTTP_PORT}" https://ipinfo.io/ip 2>/dev/null)
    # ...vs. straight out (bypassing any proxy).
    direct=$(curl -s --max-time 10 --noproxy '*' https://ipinfo.io/ip 2>/dev/null)

    if [ -z "$proxied" ]; then
        echo "[FAIL] Could not fetch your IP THROUGH the proxy - the proxy isn't working."
        echo "       Run 'proxy-status --fix'; check the VM with 'webproxy-status'."
        return 1
    fi
    if [ -n "$direct" ] && [ "$proxied" = "$direct" ]; then
        echo "[WARN] IP via proxy ($proxied) == your direct IP - traffic is NOT going through the VM!"
        echo "       (Only OK if the client and VM genuinely share this IP.)"
        return 1
    fi
    echo "[OK]  External IP via proxy: $proxied  (your direct IP: ${direct:-unknown})"
}

# ============================================================
# Bring the proxy stack up: tunnel + env vars + verify
# (everything 'cc' does EXCEPT launching Claude)
# ============================================================

# Mandatory authenticated-TLS transport check, even with --no-verify. An idle
# owner may not have noticed a dropped link yet: wake it and give it the
# startup grace to heal before refusing.
_proxy_transport_wait() {  # <provider> <http port> <socks port> [slot dir]
    local dir="${4:-}" waited=0 woke=0
    until _recovery_probe "$1" "$2" "$3" | grep -q '^healthy|'; do
        if [ "$woke" -eq 0 ]; then
            woke=1
            [ -n "$dir" ] || dir=$(_recovery_identity 2>/dev/null) || dir=''
            if _proxy_shared; then
                dir=shared
                echo '[Wait] Shared proxy is not answering yet; waiting for its owner to reconnect...'
            elif [ -n "$dir" ] && _recovery_owner_pid "$dir" >/dev/null; then
                : > "$dir/wake"; echo "[Wait] Proxy not answering yet - waiting for the recovery owner to reconnect..."
            else dir=-; fi
        fi
        if [ "$dir" = - ] || [ "$waited" -ge "${CLAUDE_WATCHDOG_STARTUP_GRACE:-20}" ]; then
            echo "[Err] $1 proxy transport unavailable; application was not launched. Run proxy-status --fix."; return 1
        fi
        sleep 1; waited=$((waited+1))
    done
}

# Claude reads its settings.json over the environment, and the kill switch pins
# that file to the default node - so a per-terminal node must reach Claude
# through --settings (which wins over settings.json).
_node_settings_json() {  # <http port>
    local url="http://127.0.0.1:$1" np
    if command -v jq >/dev/null 2>&1; then
        jq -cn --arg u "$url" --arg np "$CLAUDE_NO_PROXY" '{env:{HTTPS_PROXY:$u,HTTP_PROXY:$u,NO_PROXY:$np}}'
        return
    fi
    np=$(printf '%s' "$CLAUDE_NO_PROXY" | sed 's/\\/\\\\/g; s/"/\\"/g')
    printf '{"env":{"HTTPS_PROXY":"%s","HTTP_PROXY":"%s","NO_PROXY":"%s"}}\n' "$url" "$url" "$np"
}

# Bring a (non-default) node's tunnel up for this terminal and check it like
# proxy-up does. All messages on stderr; prints "<http> <socks> <slot dir>".
_node_up() {  # <node> <provider>
    local http='' socks='' dir
    read -r http socks <<< "$(_node_ctx "$1" && echo "$CLAUDE_HTTP_PORT $CLAUDE_SOCKS_PORT")"
    [ -n "$http" ] || return 1
    tunnel-start "$1" >&2 || return 1
    if _proxy_shared; then dir=shared
    else dir=$(_recovery_identity "$(_node_slot "$1")") || return 1; fi
    if ! _proxy_transport_wait "$2" "$http" "$socks" "$dir" >&2; then
        [ "$dir" = shared ] || _gateway_forward_blocked "$1" "$dir" || :
        return 1
    fi
    _killswitch_check "$http" "$socks" "$dir" >&2 || return 1
    echo "$http $socks $dir"
}

# '--node' with no name used to mean the default node, without saying so.
_node_arg_missing() {  # <command>
    echo "[Err] --node needs a node name, for example: $1 --node sg   ('proxy-nodes' lists the nodes)" >&2
}

proxy-up() {
    if ! _proxy_operation_owned; then _proxy_operation_run proxy-up "$@"; return; fi
    case "${CLAUDE_PROXY_MODE:-managed}" in managed|shared) :;; *) echo '[Err] PROXY_MODE must be managed or shared.' >&2; return 1;; esac
    if ! _recovery_adopt >/dev/null 2>&1 && ! _proxy_shared; then
        # Read the saved transport without replacing caller function adapters.
        CLAUDE_SSH_HOST=jpvpn CLAUDE_SSH_USER='' CLAUDE_SSH_KEY='' CLAUDE_SSH_PORT=22
        CLAUDE_HTTP_PORT=8080 CLAUDE_SOCKS_PORT=1080 CLAUDE_REMOTE_PROXY_PORT=8888
        CLAUDE_SSH_SOCKS_MODE=dynamic CLAUDE_REMOTE_SOCKS_PORT=0
        CLAUDE_NODE_HTTP_BASE=8180 CLAUDE_NODE_SOCKS_BASE=1180 CLAUDE_NODE_PORTS=''
        if [ -n "${CLAUDE_PROXY_CONF:-}" ] && [ -f "$CLAUDE_PROXY_CONF" ]; then
            bash -n "$CLAUDE_PROXY_CONF" 2>/dev/null && . "$CLAUDE_PROXY_CONF" || return 1
        fi
    fi
    local no_verify=0 node="" provider="${_CLAUDE_LAUNCH_PROVIDER:-claude}"
    while [ $# -gt 0 ]; do
        case "$1" in
            --no-verify) no_verify=1 ;;
            --node)
                case "${2:-}" in ''|-*) _node_arg_missing proxy-up; return 2;; esac
                node="$2"; shift ;;
            --node=*)
                node="${1#--node=}"
                [ -n "$node" ] || { _node_arg_missing proxy-up; return 2; } ;;
        esac
        shift
    done

    # --node <other node>: this shell only, through that node's own tunnel. The
    # default node, Claude's pinned settings and other terminals stay as they are.
    if [ -n "$node" ] && [ "$(_node_slot "$node" 2>/dev/null)" != main ]; then
        local nhttp nsocks ndir url
        read -r nhttp nsocks ndir <<< "$(_node_up "$node" "$provider")"
        [ -n "$ndir" ] || return 1
        url="http://127.0.0.1:$nhttp"
        export http_proxy="$url" HTTP_PROXY="$url" https_proxy="$url" HTTPS_PROXY="$url" no_proxy="$CLAUDE_NO_PROXY" NO_PROXY="$CLAUDE_NO_PROXY"
        echo "[OK] Env vars set: HTTPS_PROXY=$url (node $node, this shell only)"
        [ $no_verify -eq 1 ] || _verify_proxy_ip "$nhttp"
        echo "[OK]  This shell uses node $node. The default node ($CLAUDE_SSH_HOST) and other terminals are unchanged. To make $node the default: proxy-nodes use $node"
        return 0
    fi
    [ -z "$node" ] || _node_slot "$node" >/dev/null || return 1

    # Step 1: SSH tunnel (HTTP + SOCKS forwards).
    # tunnel-start no-ops when the tunnel is healthy, auto-heals a stale one,
    # and falls back to a free port when a foreign app holds the configured one -
    # so require actual health afterwards, not just "something is on the port".
    tunnel-start || return 1
    _proxy_transport_wait "$provider" "$CLAUDE_HTTP_PORT" "$CLAUDE_SOCKS_PORT" || return 1
    if ! _proxy_shared && [ "$(_tunnel_health | awk '{print $1}')" != "ok" ]; then
        echo "[Err] Tunnel ports are not ready (HTTP :$CLAUDE_HTTP_PORT / SOCKS :$CLAUDE_SOCKS_PORT)."
        echo "      Run proxy-status to see the ports in use, or proxy-status --fix for the cause."
        return 1
    fi

    _killswitch_check "$CLAUDE_HTTP_PORT" "$CLAUDE_SOCKS_PORT" || return 1
    # Step 2: Env vars (+ settings.json sync)
    proxy-on

    # Step 3: Verify the external IP really is the proxy's (VM's), not yours
    if [ $no_verify -eq 0 ]; then
        _verify_proxy_ip
    fi

    echo "[OK]  Proxy ready in this shell - run 'claude' or 'codex' yourself, or 'cc-stop' to tear it down."
}

# ============================================================
# All-in-one: proxy stack + launch Claude / Codex
# ============================================================

# Path of the real program, never a shell function of the same name
# (PLAIN_COMMANDS=auto defines 'claude' / 'codex' functions).
_bin_path() {
    if [ -n "${ZSH_VERSION:-}" ]; then whence -p "$1"; else type -P "$1"; fi
}

# Codex (0.16x+) runs a shared background server that keeps the proxy settings
# it was started with: a later cx would go through that old proxy - another
# node, a stopped tunnel, or no proxy at all. --no-daemon makes this Codex use
# the proxy cx sets. Checked once per shell; older Codex has no such option.
_codex_no_daemon() {
    if [ -z "${_CLAUDE_CODEX_NO_DAEMON:-}" ]; then
        if command codex --help 2>/dev/null | grep -q -- '--no-daemon'; then _CLAUDE_CODEX_NO_DAEMON=yes; else _CLAUDE_CODEX_NO_DAEMON=no; fi
    fi
    [ "$_CLAUDE_CODEX_NO_DAEMON" = yes ]
}

# _launch_via_proxy <label> <binary> <install hint> <skip-prompts flag> [args...]
# Flags the wrapper understands: --safe (keep the app's prompts), --no-verify.
# EVERYTHING ELSE is passed straight to the app, so 'cc -c', 'cc -r',
# 'cc --resume <id>', 'cx resume' ... all work.
_launch_via_proxy() {
    if ! _proxy_operation_owned; then _proxy_operation_run _launch_via_proxy "$@"; return; fi
    local label="$1" bin="$2" hint="$3" skip_flag="$4"
    shift 4
    local safe=0 quiet=0 node='' no_verify=0 cmd=cc
    local up_args=() app_args=() pre_args=()
    [ "$bin" != codex ] || cmd=cx
    while [ $# -gt 0 ]; do
        case "$1" in
            --safe)      safe=1 ;;
            --quiet)     quiet=1 ;;
            --no-verify) up_args+=(--no-verify); no_verify=1 ;;
            --node)
                case "${2:-}" in ''|-*) _node_arg_missing "$cmd"; return 2;; esac
                node="$2"; shift ;;
            --node=*)
                node="${1#--node=}"
                [ -n "$node" ] || { _node_arg_missing "$cmd"; return 2; } ;;
            *)           app_args+=("$1") ;;
        esac
        shift
    done

    _recovery_adopt >/dev/null 2>&1 || :   # use the live owner's tunnel, not stale settings
    # Locate the app first, so we don't bring the tunnel up only to find it missing.
    if ! _bin_path "$bin" >/dev/null 2>&1; then
        echo "[Err] '$bin' not found - install it first: $hint" >&2
        return 1
    fi

    # Steps 1-3: bring up tunnel + env vars + verify
    local _CLAUDE_LAUNCH_PROVIDER=claude subscriber='' subscriber_stamp='' rc=0 identity saved_int
    [ "$bin" != codex ] || _CLAUDE_LAUNCH_PROVIDER=codex
    # Quiet (plain claude/codex): the profile's own lines go to stderr, so stdout
    # carries only the app's output ('claude -p ... | jq' keeps working).
    local nslot=main nhttp='' nsocks='' url=''
    if [ -n "$node" ]; then nslot=$(_node_slot "$node") || return 1; fi
    if [ "$nslot" != main ]; then
        # This terminal only: the node's own tunnel, its proxy in the app's environment
        # (and in Claude's --settings). The shell, the default node and the pin stay.
        read -r nhttp nsocks identity <<< "$(_node_up "$node" "$_CLAUDE_LAUNCH_PROVIDER")"
        [ -n "$identity" ] || return 1
        if [ "$no_verify" -eq 0 ]; then
            if [ "$quiet" -eq 1 ]; then _verify_proxy_ip "$nhttp" >&2; else _verify_proxy_ip "$nhttp"; fi
        fi
        url="http://127.0.0.1:$nhttp"
        [ "$bin" != claude ] || pre_args=(--settings "$(_node_settings_json "$nhttp")")
        echo "[Node] This terminal uses $node. To make $node the default: proxy-nodes use $node" >&2
    elif [ "$quiet" -eq 1 ]; then proxy-up ${up_args[@]+"${up_args[@]}"} >&2 || return 1
    else proxy-up ${up_args[@]+"${up_args[@]}"} || return 1; fi
    if _proxy_shared; then
        [ "$quiet" -eq 1 ] || echo '[Shared] Recovery is managed by the account serving this proxy.'
    elif [ "${CLAUDE_TUNNEL_WATCHDOG:-1}" = 1 ]; then
        [ -n "$url" ] || identity=$(_recovery_owner_start "$_CLAUDE_LAUNCH_PROVIDER") || return 1
        subscriber=$(_recovery_subscribe "$identity" "$_CLAUDE_LAUNCH_PROVIDER")
        subscriber_stamp=$(_recovery_process_identity "$subscriber") || subscriber_stamp=''
        # Said only when alerts can't be shown; 'proxy-notify' reports the backend.
        if [ "$quiet" -ne 1 ]; then
            case "$(_recovery_desktop_backend)" in
                off|macos|linux) ;;
                *) echo "[Notify] Desktop alerts: $(_recovery_desktop_backend). Terminal notices still work; see proxy-notify." ;;
            esac
        fi
    else
        echo '[Warn] Automatic recovery and live notifications are disabled.' >&2
    fi

    _proxy_operation_release || return 1
    saved_int=$(trap -p INT)
    trap '_recovery_unsubscribe "$subscriber" "$subscriber_stamp"' INT
    # Step 4: launch (it picks up HTTP(S)_PROXY from this shell's env)
    [ "$quiet" -eq 1 ] || echo "[Launch] Starting $label${app_args:+ (${app_args[*]})}..."
    # 'command': the real program, not a plain-command wrapper of the same name.
    # A per-terminal node sets the proxy for this one process only.
    if [ "$bin" = codex ] && _codex_no_daemon; then pre_args+=(--no-daemon); fi
    [ $safe -eq 1 ] || pre_args+=("$skip_flag")
    # TELEMETRY=off: Claude only, this process only (no telemetry, error reports or auto-update).
    local app_env=()
    [ "$bin" != claude ] || [ "${CLAUDE_TELEMETRY:-on}" != off ] || app_env=(CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1)
    # An old Mac runs a pinned Claude Code (cc-install): it must not update itself.
    if [ "$bin" = claude ] && _platform_claude_legacy; then app_env+=(DISABLE_AUTOUPDATER=1); fi
    if [ -n "$url" ]; then
        if env http_proxy="$url" HTTP_PROXY="$url" https_proxy="$url" HTTPS_PROXY="$url" \
               no_proxy="$CLAUDE_NO_PROXY" NO_PROXY="$CLAUDE_NO_PROXY" ${app_env[@]+"${app_env[@]}"} \
               "$(_bin_path "$bin")" ${pre_args[@]+"${pre_args[@]}"} ${app_args[@]+"${app_args[@]}"}; then rc=0; else rc=$?; fi
    elif [ ${#app_env[@]} -gt 0 ]; then
        if env "${app_env[@]}" "$(_bin_path "$bin")" ${pre_args[@]+"${pre_args[@]}"} ${app_args[@]+"${app_args[@]}"}; then rc=0; else rc=$?; fi
    elif command "$bin" ${pre_args[@]+"${pre_args[@]}"} ${app_args[@]+"${app_args[@]}"}; then rc=0; else rc=$?; fi
    [ -z "$subscriber" ] || _recovery_unsubscribe "$subscriber" "$subscriber_stamp"
    trap - INT
    [ -z "$saved_int" ] || eval "$saved_int"  # restore the caller's own trap
    return "$rc"
}

cc() { _launch_via_proxy Claude claude "npm install -g @anthropic-ai/claude-code" --dangerously-skip-permissions "$@"; }
cx() { _launch_via_proxy Codex  codex  "npm install -g @openai/codex"            --dangerously-bypass-approvals-and-sandbox "$@"; }

# PLAIN_COMMANDS=auto: plain 'claude' / 'codex' start through the tunnel too, in
# safe mode (the app's own prompts) and quietly. Version/help need no network.
_plain_launch() {  # <label> <bin> <install hint> <skip flag> [app args]
    local bin="$2"
    case "${5:-}" in --version|-v|--help|-h) shift 4; command "$bin" "$@"; return;; esac
    _launch_via_proxy "$@" --safe --no-verify --quiet
}
if [ "${CLAUDE_PLAIN_COMMANDS:-off}" = auto ]; then
    claude() { _plain_launch Claude claude "npm install -g @anthropic-ai/claude-code" --dangerously-skip-permissions "$@"; }
    codex()  { _plain_launch Codex  codex  "npm install -g @openai/codex" --dangerously-bypass-approvals-and-sandbox "$@"; }
else
    # Also undoes 'auto' when the setting changes in a running shell.
    case "$(type -t claude 2>/dev/null; whence -w claude 2>/dev/null)" in *function*) unset -f claude;; esac
    case "$(type -t codex 2>/dev/null; whence -w codex 2>/dev/null)" in *function*) unset -f codex;; esac
fi

# cc-stop <node>: stop the tunnel of one node only. The other
# nodes keep running. Refuses while a cc/cx session uses that node (--force).
_node_stop() {  # <node> <force 0|1>
    local slot dir n url
    slot=$(_node_slot "$1") || return 1
    dir="$(_recovery_root)/$slot"
    n=$(_recovery_sessions "$dir" 2>/dev/null || echo 0)
    if [ "${n:-0}" -gt 0 ] && [ "$2" -eq 0 ]; then
        echo "[Stop] $n Claude/Codex session(s) use node $1. Stopping its tunnel would cut them off."
        echo "       Proxy stuck?  proxy-restart $1     Stop anyway?  cc-stop $1 --force"
        return 1
    fi
    if [ "$slot" = main ]; then
        tunnel-stop || return 1
        proxy-off
        return 0
    fi
    tunnel-stop "$1" || return 1
    # This shell went through that node ('proxy-up --node'): clear it too.
    url="http://127.0.0.1:$(_node_ctx "$1" && echo "$CLAUDE_HTTP_PORT")"
    if [ "${HTTPS_PROXY:-}" = "$url" ]; then
        unset http_proxy HTTP_PROXY https_proxy HTTPS_PROXY no_proxy NO_PROXY
        echo "[OK] Env vars cleared (this shell used node $1)"
    fi
}

cc-stop() {  # [--force] [node]
    if ! _proxy_operation_owned; then _proxy_operation_run cc-stop "$@"; return; fi
    if _proxy_shared; then
        proxy-off
        echo '[Shared] This shell was disconnected. The shared tunnel was kept running.'
        return 0
    fi
    # tunnel-stop does the hardened kill-all-on-both-ports + verify; honour its
    # result so cc-stop never falsely claims success when a port is still held.
    local rc=0 force=0 others n sessions dir node='' a
    for a in "$@"; do
        case "$a" in --force|-f) force=1 ;; *) node=$a ;; esac
    done
    if [ -n "$node" ]; then _node_stop "$node" "$force"; return; fi

    # The tunnel and settings.json are shared by every window. Stopping them
    # while Claude/Codex runs elsewhere is what used to kill the other tabs.
    # Registered cc/cx sessions count too: ps may not name an npm-installed app.
    others=$(_other_agents)
    n=$(_count "$others") sessions=0
    # Every slot counts: a 'cc --node sg' session uses the sg tunnel, which cc-stop stops too.
    for dir in $(ls "$(_recovery_root)" 2>/dev/null); do
        [ -d "$(_recovery_root)/$dir" ] || continue
        sessions=$((sessions + $(_recovery_sessions "$(_recovery_root)/$dir")))
    done
    [ "$sessions" -le "$n" ] || n=$sessions
    if [ "$n" -gt 0 ] && [ $force -eq 0 ]; then
        echo "[Stop] $n Claude/Codex session(s) still running in other windows${others:+ (PID $(printf '%s\n' "$others" | tr '\n' ' '| sed 's/ $//'))}."
        echo "       They use this same tunnel - stopping it would cut them off."
        echo "       Proxy stuck?  proxy-restart     (fresh tunnel for every window, sessions keep running)"
        echo "       Stop anyway?  cc-stop --force"
        return 1
    fi

    tunnel-stop || rc=1
    _recovery_stop_owners all || rc=1   # every node's tunnel; owners first, or they restart their ssh
    _node_tunnels_stop      # unsupervised Chrome tunnels left by profiles before 2.10
    proxy-off
    if [ $rc -eq 0 ]; then
        echo "[OK] All proxy services stopped"
    else
        echo "[Err] Env cleared, but the tunnel did NOT fully stop (see above). Run 'proxy-status --fix' to see what's stuck."
        return 1
    fi
}

# Restart explicitly using saved settings. Same endpoints let applications
# reconnect; changed local ports require affected applications to be relaunched.
proxy-restart() {  # [node]
    if ! _proxy_operation_owned; then _proxy_operation_run proxy-restart "$@"; return; fi
    if _proxy_shared; then
        echo '[Shared] Restart is managed by the proxy owner; no tunnel was stopped.' >&2
        return 1
    fi
    local state rc cc hc port old_http old_socks new_socks target=main
    if [ -n "${1:-}" ] && [ "$(_node_slot "$1" 2>/dev/null)" != main ]; then
        _node_slot "$1" >/dev/null || return 1
        target=$1
        read -r old_http old_socks <<< "$(_node_ctx "$1" && echo "$CLAUDE_HTTP_PORT $CLAUDE_SOCKS_PORT")"
        [ -n "$old_http" ] || return 1
        _conf_check_restart_ports "$(_node_slot "$1")" "$1" || return 1
        echo "[Restart] Replacing the $1 tunnel (other nodes keep running)..."
        tunnel-stop "$1" >/dev/null || return 1
        _conf_reload || return 1
        tunnel-start "$1" || return 1
        read -r port new_socks <<< "$(_node_ctx "$1" && echo "$CLAUDE_HTTP_PORT $CLAUDE_SOCKS_PORT")"
        [ -n "$port" ] || return 1
    else
        _recovery_adopt >/dev/null 2>&1 || :   # use the live owner's tunnel, not stale settings
        old_http=$CLAUDE_HTTP_PORT old_socks=$CLAUDE_SOCKS_PORT
        _conf_check_restart_ports main '' || return 1
        echo '[Restart] Replacing the main SSH tunnel using saved settings...'
        tunnel-stop >/dev/null || { tunnel-stop; return 1; }
        _conf_reload || return 1
        tunnel-start || return 1
        proxy-on || return 1
        port=$CLAUDE_HTTP_PORT new_socks=$CLAUDE_SOCKS_PORT
    fi
    if [ "$old_http:$old_socks" != "$port:$new_socks" ]; then
        echo "[Ports changed] $target: HTTP $old_http -> $port; SOCKS $old_socks -> $new_socks."
        echo '[Next] Relaunch existing Claude/Codex/Chrome instances using the changed ports.'
        echo '       Other terminal windows: source ~/.claude-proxy.sh before launching again.'
    fi
    read -r state rc cc hc <<< "$(_proxy_probe "$port" 10)"
    if [ "$state" = "ok" ]; then
        if [ "$old_http:$old_socks" = "$port:$new_socks" ]; then
            echo '[OK]  api.anthropic.com answers through the new tunnel - other windows recover on their next request.'
        else
            echo "[OK]  api.anthropic.com answers through the new tunnel on HTTP :$port."
        fi
    else
        echo "[FAIL] API check through HTTP :$port failed (curl exit $rc, CONNECT $cc). Run proxy-status --fix to locate the cause."
        return 1
    fi
}

# ============================================================
# Status check
# ============================================================

proxy-status() {
    local debug=0
    case "${1:-}" in
        '') ;; --debug) debug=1;;
        --fix|fix|--doctor) _proxy_doctor; return;;   # full diagnosis with the exact fix
        *) echo 'usage: proxy-status [--fix | --debug]'; return 2;;
    esac
    _recovery_adopt >/dev/null 2>&1 || :   # use the live owner's tunnel, not stale settings
    local identity provider
    identity=$(_recovery_identity)
    if [ "$debug" -eq 1 ]; then
        proxy-notify status
        echo "[Recovery] State: $identity (phase | outage start | observed | notice | retries | next | generation | failure | event)"
        for provider in claude codex; do printf '%s: ' "$provider"; _recovery_status "$identity" "$provider" || echo unknown; done
    fi

    echo ""
    echo "=== Proxy Status (claude-proxy v$CLAUDE_PROXY_VERSION) ==="
    echo ""
    _conf_port_summary
    local tstate hpid hname hport note=""
    # Shared clients cannot see (or manage) another account's ssh, so they only
    # check that the configured endpoint answers.
    if _proxy_shared; then tstate=shared; else read -r tstate hpid hname hport <<< "$(_tunnel_health)"; fi
    case "$tstate" in
        shared)
            echo "[SHARED] Tunnel     : served by another account on HTTP :$CLAUDE_HTTP_PORT / SOCKS :$CLAUDE_SOCKS_PORT (this account never starts or stops it)"
            case "$(_proxy_probe "$CLAUDE_HTTP_PORT" 6)" in
                ok*)    echo "[OK]  Proxy answers : yes, through the shared tunnel" ;;
                proxy*) echo "[!!]  Proxy answers : the proxy answers but the request fails - the owning account can run 'proxy-status --fix'" ;;
                *)      echo "[!!]  Proxy answers : NO - nothing answers on :$CLAUDE_HTTP_PORT. The owning account must start its tunnel ('cc' there)." ;;
            esac
            ;;
        ok)
            if [ -n "$hport" ] && [ "$hport" != "$CLAUDE_HTTP_PORT" ]; then
                export CLAUDE_HTTP_PORT=$hport
                note=" [fallback port]"
            fi
            if [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" = relay ]; then
                echo "[ON]  HTTP tunnel   : 127.0.0.1:$CLAUDE_HTTP_PORT -> gateway HTTP port $CLAUDE_REMOTE_PROXY_PORT on $CLAUDE_SSH_HOST (Claude / Codex)$note"
                echo "[ON]  SOCKS tunnel  : 127.0.0.1:$CLAUDE_SOCKS_PORT -> gateway SOCKS port $CLAUDE_REMOTE_SOCKS_PORT on $CLAUDE_SSH_HOST (Chrome / apps)"
            else
            echo "[ON]  HTTP tunnel   : 127.0.0.1:$CLAUDE_HTTP_PORT -> VM tinyproxy:$CLAUDE_REMOTE_PROXY_PORT (Claude / Codex)$note"
            echo "[ON]  SOCKS tunnel  : 127.0.0.1:$CLAUDE_SOCKS_PORT (Chrome / apps)"
            fi
            if _watchdog_pid >/dev/null; then
                echo "[ON]  Watchdog      : PID $(_watchdog_pid) - reconnects by itself"
            else
                echo "[OFF] Watchdog      : none - a dropped link won't heal by itself ('proxy-restart' adds it)"
            fi
            case "$(_proxy_probe "$CLAUDE_HTTP_PORT" 6)" in
                ok*)    echo "[OK]  Proxy answers : yes" ;;
                proxy*) echo "[!!]  Proxy answers : VM proxy answers but the request fails - run 'proxy-status --fix'" ;;
                *)      echo "[!!]  Proxy answers : NO - tunnel hung. Run 'proxy-restart' (safe with Claude open in other windows)" ;;
            esac
            ;;
        down)
            echo "[OFF] HTTP tunnel   : not running"
            echo "[OFF] SOCKS tunnel  : not running"
            echo "      Run cc to start it; proxy-status --fix explains connection failures."
            ;;
        stale)
            echo "[!!]  Tunnel BROKEN : stale ssh (PID $hpid) - run proxy-restart, then retry cc"
            ;;
        foreign)
            echo "[!!]  No tunnel     : port $CLAUDE_HTTP_PORT is used by '$hname' (PID $hpid)"
            if _killswitch_on; then
                echo "      Choose another port: proxy-config edit, then proxy-restart."
            else
                echo "      Run cc to use the next free port, or choose one with proxy-config edit."
            fi
            ;;
    esac

    local sdir swhy=''
    sdir=$(_recovery_identity 2>/dev/null) || sdir=''
    if [ -n "$sdir" ]; then swhy=$(cut -d'|' -f1 "$sdir/ssh.status" 2>/dev/null); fi
    if [ -n "$swhy" ]; then echo "[!!]  Last ssh error : $(_recovery_ssh_hint "$swhy" "$CLAUDE_SSH_HOST")"; fi
    if [ -n "${HTTPS_PROXY:-}" ]; then
        echo "[ON]  Env HTTPS_PROXY: $HTTPS_PROXY"
    else
        echo "[OFF] Env HTTPS_PROXY: not set"
    fi
    if ! _killswitch_on; then
        echo "[OFF] Kill switch   : off - plain claude/codex go direct while the tunnel is down ('proxy-config killswitch on')"
    else
        case "$(_killswitch_pin_state)" in
            "pinned $CLAUDE_HTTP_PORT") echo "[ON]  Kill switch   : Claude pinned to 127.0.0.1:$CLAUDE_HTTP_PORT - no direct connections ('proxy-config killswitch' for details)" ;;
            *) echo "[!!]  Kill switch   : on, but Claude's settings are not pinned - run 'proxy-config killswitch'" ;;
        esac
    fi
    local nname
    nname=$(_node_active_name)
    if [ -n "$nname" ]; then
        echo "[..]  Node          : $nname ($CLAUDE_SSH_HOST)  - 'proxy-nodes use <name>' switches, 'proxy-nodes' lists  (settings: $CLAUDE_PROXY_CONF)"
    else
        echo "[..]  Server        : $CLAUDE_SSH_HOST  (settings: $CLAUDE_PROXY_CONF)"
    fi
    _node_status_lines

    echo ""
    echo "Next: proxy-config edit (ports), proxy-restart (reconnect), proxy-status --fix (diagnose)."
    echo "More detail: proxy-status --debug"
    echo ""
}

# ============================================================
# Doctor - check every part and say exactly what's wrong + how to fix it
# ============================================================

_proxy_doctor() {
    local ok="[ OK ]" warn="[WARN]" bad="[FAIL]"
    echo ""
    echo "=== Proxy Doctor (claude-proxy v$CLAUDE_PROXY_VERSION) ==="

    # --- profile + settings ---
    echo "$ok  Profile: $CLAUDE_PROXY_SELF (v$CLAUDE_PROXY_VERSION) - 'proxy-update --check' to see if a newer one exists"
    if [ -f "$CLAUDE_PROXY_CONF" ]; then
        if [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" = dynamic ]; then
        echo "$ok  Settings: $CLAUDE_PROXY_CONF (server '$CLAUDE_SSH_HOST', VM proxy port $CLAUDE_REMOTE_PROXY_PORT)"
        elif _socks_route_check 2>/dev/null; then
            echo "$ok  Settings: $CLAUDE_PROXY_CONF (gateway on '$CLAUDE_SSH_HOST', server ports HTTP $CLAUDE_REMOTE_PROXY_PORT / SOCKS $CLAUDE_REMOTE_SOCKS_PORT)"
        else
            echo "$bad Settings: the default route is damaged (SSH_SOCKS_MODE '$CLAUDE_SSH_SOCKS_MODE', REMOTE_SOCKS_PORT '${CLAUDE_REMOTE_SOCKS_PORT:-}'). No tunnel starts until it is chosen again. Fix: proxy-nodes use <name>"
        fi
    else
        echo "$warn No $CLAUDE_PROXY_CONF - using built-in defaults (server '$CLAUDE_SSH_HOST'). Fix: proxy-config edit (or re-run the setup wizard)"
    fi
    if grep -qiE "^Host[[:space:]]+$CLAUDE_SSH_HOST([[:space:]]|$)" "$HOME/.ssh/config" 2>/dev/null; then
        echo "$ok  ~/.ssh/config has an alias '$CLAUDE_SSH_HOST'"
    elif [ -z "$CLAUDE_SSH_USER" ]; then
        echo "$warn No 'Host $CLAUDE_SSH_HOST' in ~/.ssh/config and CLAUDE_SSH_USER is blank - ssh may not know how to reach it. Fix: re-run the setup wizard, or set CLAUDE_SSH_USER/KEY (proxy-config edit)"
    fi
    if [ -n "$CLAUDE_NODES_FROM" ]; then
        echo "$ok  Node list comes from VM $CLAUDE_NODES_FROM over SSH ('proxy-nodes --from <vm>' changes it)"
    fi
    if [ -n "$CLAUDE_PROXY_DOMAIN" ]; then
        echo "$ok  Nodes come from DNS: TXT _claude-proxy.$CLAUDE_PROXY_DOMAIN ($(_count "$(_dns_txt "_claude-proxy.$CLAUDE_PROXY_DOMAIN" | grep '^v=cp1 ')") node records visible right now)"
    fi
    if [ -f "$CLAUDE_PROXY_NODES" ]; then
        local nn an
        nn=$(_count "$(_nodes_tsv)"); an=$(_node_active_name)
        echo "$ok  Node catalogue: $CLAUDE_PROXY_NODES ($nn nodes, active: ${an:-none - '$CLAUDE_SSH_HOST' is not a catalogue node}) - 'proxy-nodes --refresh' updates it"
    else
        echo "$warn No node catalogue ($CLAUDE_PROXY_NODES) - only needed for 'proxy-nodes use' / 'chrome-proxy <node>'. Fix: proxy-nodes --refresh"
    fi

    if _is_wsl; then
        local wf
        if [ "${CLAUDE_SYNC_WINDOWS_SETTINGS:-0}" = "1" ]; then
            if wf=$(_win_claude_settings); then
                echo "$ok  WSL: Windows-side Claude kept in sync too ($wf)"
            else
                echo "$warn WSL: SYNC_WINDOWS_SETTINGS=1 but the Windows home folder could not be found (cmd.exe / wslpath unavailable?)"
            fi
        else
            echo "$ok  WSL detected - Windows apps can use the tunnel at http://127.0.0.1:$CLAUDE_HTTP_PORT (Windows-side Claude: proxy-config set SYNC_WINDOWS_SETTINGS 1)"
        fi
    fi

    # --- tools ---
    if command -v ssh >/dev/null 2>&1; then
        echo "$ok  ssh installed ($(ssh -V 2>&1 | head -1))"
    else
        echo "$bad ssh NOT installed - the tunnel cannot be built. Check PATH or install OpenSSH."
    fi
    if command -v ss >/dev/null 2>&1; then
        echo "$ok  ss installed - ports held by OTHER users are detected (fallback works)"
    elif [ "$(uname -s)" != Darwin ]; then
        echo "$warn ss NOT installed - port checks fall back to lsof. Fix: $(_platform_install_hint iproute2)"
    fi
    if command -v lsof >/dev/null 2>&1; then
        echo "$ok  lsof installed"
    elif command -v ss >/dev/null 2>&1; then
        echo "$ok  lsof not installed - using ss to see which program holds a port"
    else
        echo "$bad lsof and ss NOT installed - status/teardown can't see ports. Fix: $(_platform_install_hint lsof)"
    fi
    if command -v jq >/dev/null 2>&1; then
        echo "$ok  jq installed ($(jq --version)) - settings.json sync available"
    else
        echo "$warn jq NOT installed - settings.json sync is skipped (shell env vars still work). Fix: $(_platform_install_hint jq)"
    fi
    if command -v claude >/dev/null 2>&1; then
        echo "$ok  claude installed - 'cc' available"
    else
        echo "$warn claude NOT installed - 'cc' won't work. Fix: npm install -g @anthropic-ai/claude-code"
    fi
    if command -v codex >/dev/null 2>&1; then
        echo "$ok  codex installed - 'cx' available"
    else
        echo "$warn codex NOT installed (optional) - 'cx' won't work. Fix: npm install -g @openai/codex"
    fi

    # --- tunnel / ports ---
    if _proxy_shared; then
    echo "$ok  Shared mode: another account serves HTTP :$CLAUDE_HTTP_PORT / SOCKS :$CLAUDE_SOCKS_PORT; this account never starts or stops it"
    case "$(_proxy_probe "$CLAUDE_HTTP_PORT" 6)" in
        ok*)    echo "$ok  Proxy answers : yes, through the shared tunnel" ;;
        proxy*) echo "$bad Proxy answers : the proxy answers but the request fails - the owning account can run 'proxy-status --fix'" ;;
        *)      echo "$bad Proxy answers : NO - nothing answers on :$CLAUDE_HTTP_PORT. The owning account must start its tunnel ('cc' there)." ;;
    esac
    else
    # If the tunnel runs on a fallback port (configured one was busy), adopt it
    # so every check below looks at the right port.
    local dstatus dpid dname dport
    read -r dstatus dpid dname dport <<< "$(_tunnel_health)"
    if [ "$dstatus" = "ok" ] && [ -n "$dport" ] && [ "$dport" != "$CLAUDE_HTTP_PORT" ]; then
        export CLAUDE_HTTP_PORT=$dport
        echo "$ok  Tunnel runs on fallback port $dport (configured port was busy) - checks use it"
    fi

    local http_pids socks_pids http_pid socks_pid dloop dhint
    http_pids=$(_listeners "$CLAUDE_HTTP_PORT")
    socks_pids=$(_listeners "$CLAUDE_SOCKS_PORT")
    http_pid=$(printf '%s\n' "$http_pids" | head -1)
    socks_pid=$(printf '%s\n' "$socks_pids" | head -1)

    if [ -n "$http_pid" ]; then
        echo "$ok  HTTP forward  :$CLAUDE_HTTP_PORT listening (PID $http_pid $(_proc_name "$http_pid"))"
        if dloop=$(_orphan_loop_parent "$http_pid"); then
            echo "$warn ssh PID $http_pid is kept alive by a leftover loop from an older profile (PID $dloop, no terminal). Fix: tunnel-stop (stops both), then cc"
        fi
    else
        echo "$bad HTTP forward  :$CLAUDE_HTTP_PORT NOT listening - Claude has no proxy. Fix: tunnel-start (or cc)"
        for dport in "$CLAUDE_HTTP_PORT" "$CLAUDE_SOCKS_PORT"; do
            if dhint=$(_other_account_hint "$dport"); then echo "       $dhint"; break; fi
        done
        if [ -s "$CLAUDE_TUNNEL_LOG" ]; then
            echo "       Last ssh error ($CLAUDE_TUNNEL_LOG): $(tail -1 "$CLAUDE_TUNNEL_LOG")"
        fi
    fi
    if [ -n "$socks_pid" ]; then
        echo "$ok  SOCKS forward :$CLAUDE_SOCKS_PORT listening (PID $socks_pid) - Chrome OK"
    else
        echo "$warn SOCKS forward :$CLAUDE_SOCKS_PORT NOT listening - chrome-proxy won't work. Fix: tunnel-start"
    fi
    # Both ports should belong to the SAME ssh process. Different PIDs => a stale
    # leftover (e.g. an old SOCKS+bridge session) is squatting on one of them.
    if [ -n "$http_pid" ] && [ -n "$socks_pid" ] && [ "$http_pid" != "$socks_pid" ]; then
        echo "$warn Ports held by DIFFERENT PIDs ($http_pid vs $socks_pid) - likely a stale process. Fix: run 'cc' (auto-heals stale ssh) or cc-stop"
    fi
    if [ -n "$http_pid" ]; then
        local http_owner
        http_owner=$(_proc_name "$http_pid")
        if [ -n "$http_owner" ] && ! _is_ssh_name "$http_owner"; then
            echo "$bad Port $CLAUDE_HTTP_PORT is held by '$http_owner' (PID $http_pid) - NOT an ssh tunnel. Fix: run 'cc' - it uses the next free port automatically."
        fi
    fi
    # More than one PID on a single port is also a leftover.
    if [ "$(_count "$http_pids")" -gt 1 ]; then
        echo "$warn Port $CLAUDE_HTTP_PORT has MULTIPLE listeners ($(printf '%s\n' "$http_pids" | tr '\n' ' ')) - stale process. Fix: cc-stop"
    fi
    fi   # managed

    # --- shell env ---
    if [ -n "${HTTPS_PROXY:-}" ]; then
        echo "$ok  Shell env HTTPS_PROXY=$HTTPS_PROXY"
    else
        echo "$warn Shell env HTTPS_PROXY not set in THIS shell. Fix: proxy-on (or cc)"
    fi

    # --- Claude settings.json ---
    if [ "${CLAUDE_SYNC_SETTINGS:-0}" != "1" ]; then
        echo "$ok  settings.json sync disabled (CLAUDE_SYNC_SETTINGS=0)"
    elif [ ! -f "$CLAUDE_SETTINGS" ]; then
        echo "$warn $CLAUDE_SETTINGS does not exist yet (created on first proxy-on)"
    elif ! command -v jq >/dev/null 2>&1; then
        echo "$warn Can't inspect $CLAUDE_SETTINGS without jq"
    elif ! jq empty "$CLAUDE_SETTINGS" >/dev/null 2>&1; then
        echo "$bad $CLAUDE_SETTINGS is INVALID JSON - sync is skipped. Fix by hand, or restore ${CLAUDE_SETTINGS}.bak"
    else
        if [ "$(jq 'has("env")' "$CLAUDE_SETTINGS")" != "true" ]; then
            echo "$warn $CLAUDE_SETTINGS has no \"env\" block yet - proxy-on will add it"
        else
            local sp
            sp=$(jq -r '.env.HTTPS_PROXY // empty' "$CLAUDE_SETTINGS")
            if [ -n "$sp" ]; then
                echo "$ok  settings.json env.HTTPS_PROXY=$sp"
            else
                echo "$warn settings.json has an \"env\" block but no HTTPS_PROXY (proxy currently OFF in config)"
            fi
        fi
    fi

    # --- kill switch ---
    _killswitch_report "$ok" "$warn" "$bad"

    # --- node tunnels: each one must answer through its own port ---
    local nd nslot nhttp nhost
    for nslot in $(ls "$(_recovery_root)" 2>/dev/null); do
        case "$nslot" in node-*) ;; *) continue;; esac
        nd="$(_recovery_root)/$nslot"
        _recovery_owner_pid "$nd" >/dev/null || continue
        nhttp=$(_recovery_record_get "$nd" http); nhost=$(_recovery_record_get "$nd" host)
        case "$(_proxy_probe "$nhttp" 8)" in
            ok*)    echo "$ok  Node tunnel ${nslot#node-} ($nhost, :$nhttp) answers" ;;
            proxy*) if [ "$(_recovery_record_get "$nd" mode)" = relay ]; then
                        echo "$bad Node tunnel ${nslot#node-} ($nhost): the gateway answers but the request fails - the provider refused it or cannot be reached. Ask the server's administrator; nothing falls back to a direct connection."
                    else
                        echo "$bad Node tunnel ${nslot#node-} ($nhost): the VM's proxy answers but the request fails - check webproxy-status on $nhost"
                    fi ;;
            *)      echo "$bad Node tunnel ${nslot#node-} ($nhost, :$nhttp) does not answer. Fix: proxy-restart ${nslot#node-}" ;;
        esac
    done

    # --- recovery owner ---
    if [ "${CLAUDE_TUNNEL_WATCHDOG:-1}" != "1" ]; then
        echo "$warn Tunnel watchdog disabled (CLAUDE_TUNNEL_WATCHDOG=0) - a dropped link freezes every window until 'proxy-restart'"
    elif _watchdog_pid >/dev/null; then
        echo "$ok  Tunnel watchdog running (PID $(_watchdog_pid)) - reconnects by itself"
    elif [ -n "$http_pid" ]; then
        echo "$warn Tunnel has no watchdog (started by an older profile) - a dropped link won't heal by itself. Fix: proxy-restart"
    fi
    if grep -q "administratively prohibited" "$CLAUDE_TUNNEL_LOG" 2>/dev/null; then
        echo "$bad The VM refuses port forwarding for this login ('administratively prohibited' in $CLAUDE_TUNNEL_LOG)."
        echo "       Fix on the VM: AllowTcpForwarding yes in /etc/ssh/sshd_config (or its Match block for this user), then restart sshd"
    fi

    # --- end-to-end: can we actually reach the API through the proxy? ---
    if [ -n "$http_pid" ]; then
        local pstate prc pcc phc
        read -r pstate prc pcc phc <<< "$(_proxy_probe "$CLAUDE_HTTP_PORT" 10)"
        case "$pstate" in
            ok)
                echo "$ok  api.anthropic.com reachable through the proxy (HTTP $phc)"
                ;;
            proxy)
                echo "$bad The VM's proxy answered but api.anthropic.com could not be reached (curl exit $prc, proxy CONNECT reply $pcc)."
                _doctor_vm_check
                ;;
            *)
                echo "$bad Proxy port is open but NOTHING comes back (curl exit $prc) - checking the VM directly..."
                _doctor_vm_check
                ;;
        esac
    fi
    echo ""
}

# Ask the VM itself (over a separate ssh) whether ITS proxy reaches the API, to
# tell a hung local tunnel apart from a problem on the VM.
_doctor_vm_check() {
    local out rc cc hc direct
    if [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" != dynamic ]; then
        # No command is run on a gateway's server: the account may allow forwarding only.
        echo "       This route is a gateway: $CLAUDE_SSH_HOST forwards to its HTTP port $CLAUDE_REMOTE_PROXY_PORT and its SOCKS port ${CLAUDE_REMOTE_SOCKS_PORT:-0}, and the provider is reached from there."
        echo "       Try: proxy-restart. If it stays like this, the gateway on the server is down or the provider refuses it: ask the server's administrator. Nothing falls back to a direct connection."
        return
    fi
    _ssh_dest_args
    out=$(ssh -o BatchMode=yes -o ConnectTimeout=10 ${_CP_SSH_DEST[@]+"${_CP_SSH_DEST[@]}"} \
          "curl -s -o /dev/null -m 10 -w '%{http_connect} %{http_code}' -x http://127.0.0.1:$CLAUDE_REMOTE_PROXY_PORT https://api.anthropic.com/; echo \" \$?\"" 2>/dev/null)
    if [ -z "$out" ]; then
        echo "       Can't open a new ssh session to $CLAUDE_SSH_HOST right now (network down, VM down, or the key needs a passphrase: try 'ssh $CLAUDE_SSH_HOST')."
        echo "       Once ssh works again: proxy-restart"
        return
    fi
    read -r cc hc rc <<< "$out"
    if [ "$rc" = "0" ]; then
        echo "       On the VM, its proxy reaches api.anthropic.com fine (HTTP $hc) -> YOUR TUNNEL is the problem (hung after sleep / Wi-Fi change)."
        echo "       Fix: proxy-restart   (safe while Claude runs in other windows; they recover on their next request)"
    elif [ "$cc" = "403" ]; then
        echo "       On the VM, tinyproxy REFUSES the request (CONNECT 403)."
        echo "       Fix on the VM: /etc/tinyproxy/tinyproxy.conf needs 'Allow 127.0.0.1', and 'ConnectPort 443' if any ConnectPort lines exist; then 'webproxy-status'"
    elif [ "$cc" = "000" ] && [ "$hc" = "000" ] && { [ "$rc" = "7" ] || [ "$rc" = "52" ] || [ "$rc" = "56" ]; }; then
        echo "       On the VM, nothing answers on port $CLAUDE_REMOTE_PROXY_PORT (curl exit $rc) -> tinyproxy is down or on another port."
        echo "       Fix on the VM: run 'webproxy-status' and start it; or match the port here: proxy-config set REMOTE_PROXY_PORT <port>"
    else
        direct=$(ssh -o BatchMode=yes -o ConnectTimeout=10 ${_CP_SSH_DEST[@]+"${_CP_SSH_DEST[@]}"} \
                 "curl -s -o /dev/null -m 10 -w '%{http_code}' https://api.anthropic.com/" 2>/dev/null)
        if [ -n "$direct" ] && [ "$direct" != "000" ]; then
            echo "       On the VM, the API is reachable directly (HTTP $direct) but not through tinyproxy (curl exit $rc, CONNECT $cc)."
            echo "       Fix on the VM: check tinyproxy's log and config ('webproxy-status')"
        else
            echo "       The VM itself can't reach api.anthropic.com (curl exit $rc) - VM network / firewall / DNS problem, not your Mac."
            echo "       Try another node meanwhile: proxy-nodes, then proxy-nodes use <name>"
        fi
    fi
}

# ============================================================
# Settings file: show / edit / set  (~/.claude-proxy.conf)
# ============================================================

# Write KEY=VALUE into the conf file (replace the line if the key exists,
# append otherwise). Creates the file with a header on first use.
_conf_set() {
    if ! _proxy_operation_owned; then _proxy_operation_run _conf_set "$@"; return; fi
    local key="$1" val="$2" tmp
    case "$key" in CLAUDE_*) ;; *) key="CLAUDE_$key" ;; esac
    if [ ! -f "$CLAUDE_PROXY_CONF" ]; then
        {
            echo "# ~/.claude-proxy.conf - YOUR settings for claude-proxy.sh"
            echo "# 'proxy-update' replaces the script but never touches this file."
            echo "# Lines you leave out keep the script's built-in default."
        } > "$CLAUDE_PROXY_CONF"
    fi
    _conf_write_line "$CLAUDE_PROXY_CONF" "$key" "$val"
}
# The settings file is sourced as shell code: a value is always written inside
# double quotes with \ " $ ` escaped, and a newline is refused.
_conf_write_line() {  # <file> <KEY> <value>
    local file="$1" line tmp
    case "$3" in *"
"*) echo "[Err] ${2#CLAUDE_}: a value cannot contain a line break." >&2; return 1;; esac
    line="$2=\"$(printf '%s' "$3" | sed 's/[\\"$`]/\\&/g')\""
    tmp=$(mktemp "$file.XXXXXX") || return 1
    if K="$2=" L="$line" awk '
        index($0, ENVIRON["K"]) == 1 { if (!done) print ENVIRON["L"]; done = 1; next }
        { print }
        END { if (!done) print ENVIRON["L"] }' "$file" > "$tmp"; then
        mv -f "$tmp" "$file"
    else
        rm -f "$tmp"; return 1
    fi
}

# Snapshot every current setting into the conf file (used the first time an
# older install - settings embedded in the script - is updated, and by
# 'proxy-config edit' when no file exists yet, so the editor opens on a full template).
_conf_write_all() {
    local k v
    for k in $(echo "$_CLAUDE_CONF_KEYS"); do
        [ "$k" != CLAUDE_NODE_PORTS ] || continue # multiline data is materialized by the editor
        eval "v=\${$k}"
        _conf_set "$k" "$v"
    done
}

_conf_reload() {
    # Re-source the whole profile so defaults + conf apply in the right order.
    _CLAUDE_PROXY_QUIET=1
    . "$CLAUDE_PROXY_SELF"
    _CLAUDE_PROXY_QUIET=0
}

_conf_port_valid() {
    case "$1" in ''|*[!0-9]*|0*) return 1;; esac
    [ "${#1}" -le 5 ] && [ "$1" -le 65535 ]
}
_conf_requested_ports() (
    # Read saved values without adopting live owners or changing this shell.
    CLAUDE_HTTP_PORT=8080 CLAUDE_SOCKS_PORT=1080
    CLAUDE_NODE_HTTP_BASE=8180 CLAUDE_NODE_SOCKS_BASE=1180
    CLAUDE_NODE_PORTS=''
    if [ -f "$CLAUDE_PROXY_CONF" ]; then
        bash -n "$CLAUDE_PROXY_CONF" 2>/dev/null && . "$CLAUDE_PROXY_CONF" || return 1
    fi
    local line idx http=$CLAUDE_HTTP_PORT socks=$CLAUDE_SOCKS_PORT
    if [ -n "${1:-}" ]; then
        _conf_port_valid "$CLAUDE_NODE_HTTP_BASE" && _conf_port_valid "$CLAUDE_NODE_SOCKS_BASE" || return 1
        local name
        if line=$(_node_lookup "$1"); then IFS='|' read -r idx name _ <<< "$line"
        else idx=$(_node_local_slot "$1") || return 1; name=$1; fi
        case "$idx" in ''|*[!0-9]*) return 1;; esac
        [ "${#idx}" -le 5 ] || return 1
        idx=$((10#$idx))
        read -r http socks <<< "$(_node_ports_saved "$name" "$idx")"
    fi
    _conf_port_valid "$http" && _conf_port_valid "$socks" || return 1
    [ "$http" != "$socks" ] || return 1
    printf '%s %s\n' "$http" "$socks"
)
_conf_check_restart_ports() {  # <slot> <node or empty for main>
    # Named nodes always keep their node-<name> slot, so a saved default-server
    # change cannot move a named restart onto main; only port conflicts matter.
    local pending http socks dir other_http other_socks
    if [ -f "$CLAUDE_PROXY_CONF" ] && ! bash -n "$CLAUDE_PROXY_CONF" 2>/dev/null; then
        echo '[Err] Saved settings have a syntax error. No tunnel was stopped. Fix: proxy-config edit.' >&2
        return 1
    fi
    pending=$(_conf_requested_ports "$2") || {
        echo '[Err] Saved HTTP/SOCKS ports must be different valid ports. Fix: proxy-config edit.' >&2
        return 1
    }
    read -r http socks <<< "$pending"
    while IFS= read -r dir; do
        [ -n "$dir" ] && [ "${dir##*/}" != "$1" ] || continue
        other_http=$(_recovery_record_get "$dir" http)
        other_socks=$(_recovery_record_get "$dir" socks)
        if [ "$http" = "$other_http" ] || [ "$http" = "$other_socks" ] || \
           [ "$socks" = "$other_http" ] || [ "$socks" = "$other_socks" ]; then
            echo "[Err] Requested HTTP :$http / SOCKS :$socks conflicts with active ${dir##*/} (HTTP :$other_http / SOCKS :$other_socks)." >&2
            echo '      No tunnel was stopped. Choose other ports with proxy-config edit.' >&2
            return 1
        fi
    done <<< "$(_recovery_owned_dirs all || :)"
    return 0
}
_conf_saved_port() {
    case "$1" in
        HTTP_PORT|SOCKS_PORT|REMOTE_PROXY_PORT|SSH_PORT|NODE_HTTP_BASE|NODE_SOCKS_BASE)
            eval 'printf "%s\n" "${_CLAUDE_SAVED_'"$1"'}"';;
        *) return 1;;
    esac
}
_conf_active_ssh_port() (
    # With no explicit key, ssh uses the alias's Port, not CLAUDE_SSH_PORT.
    _recovery_adopt "$1" || return 1
    _ssh_dest_args
    ssh -G ${_CP_SSH_DEST[@]+"${_CP_SSH_DEST[@]}"} 2>/dev/null | awk '$1 == "port" {print $2; exit}'
)
_conf_active_ports() {
    local dir slot host http socks remote sshport found=0
    echo 'Active node ports (running owners; check connection with proxy-status):'
    printf '  %-16s %-22s %-7s %-7s %-7s %s\n' Node Server HTTP SOCKS Remote SSH
    while IFS= read -r dir; do
        [ -n "$dir" ] && [ -r "$dir/tunnel.rec" ] || continue
        slot=${dir##*/}; slot=${slot#node-}
        host=$(_recovery_record_get "$dir" host)
        http=$(_recovery_record_get "$dir" http)
        socks=$(_recovery_record_get "$dir" socks)
        remote=$(_recovery_record_get "$dir" remote)
        [ "$(_recovery_record_get "$dir" mode)" != relay ] || remote="$remote/$(_recovery_record_get "$dir" rsocks)"
        sshport=$(_conf_active_ssh_port "$dir"); sshport=${sshport:-unknown}
        printf '  %-16s %-22s %-7s %-7s %-7s %s\n' "$slot" "$host" "$http" "$socks" "$remote" "$sshport"
        found=1
    done <<< "$(_recovery_owned_dirs all || :)"
    [ "$found" -ne 0 ] || echo '  None. Run cc to start the default tunnel.'
}
_conf_port_use() {  # <port> [node owner directory]
    local pids pid own='' stamp='' dir="${2:-}"
    if [ -n "$dir" ] && _recovery_owner_pid "$dir" >/dev/null 2>&1; then
        if [ -r "$dir/ssh.pid" ]; then IFS='|' read -r own stamp < "$dir/ssh.pid" || own=''; fi
        [ -z "$own" ] || [ "$(_recovery_process_identity "$own" 2>/dev/null)" = "$stamp" ] || own=''
    fi
    pids=$(_listeners "$1")
    if [ -n "$pids" ]; then
        pid=$(printf '%s\n' "$pids" | head -1)
        if [ "$pid" = "$own" ]; then echo 'this node'
        else printf 'occupied:%s/PID%s\n' "$(_proc_name "$pid")" "$pid"; fi
    elif _port_bound "$1"; then echo 'occupied:another account'
    else echo free; fi
}
_conf_node_plan_summary() (
    local plan name http socks dir live_http live_socks
    CLAUDE_HTTP_PORT=$_CLAUDE_SAVED_HTTP_PORT CLAUDE_SOCKS_PORT=$_CLAUDE_SAVED_SOCKS_PORT
    CLAUDE_NODE_HTTP_BASE=$_CLAUDE_SAVED_NODE_HTTP_BASE CLAUDE_NODE_SOCKS_BASE=$_CLAUDE_SAVED_NODE_SOCKS_BASE
    plan=$(_node_ports_plan '' '' 1) || { echo '[Err] Saved node assignments need repair in proxy-config edit.'; return; }
    echo 'Named-node port plan (separate from main; named routes stay fixed across default switches):'
    printf '  %-14s %-7s %-7s %-15s %s\n' Node HTTP SOCKS Running 'Local ports now'
    while IFS='|' read -r name http socks; do
        [ -n "$name" ] || continue
        dir="$(_recovery_root)/node-$name"; live_http=-; live_socks=-
        if _recovery_owner_pid "$dir" >/dev/null 2>&1; then
            live_http=$(_recovery_record_get "$dir" http); live_socks=$(_recovery_record_get "$dir" socks)
        fi
        printf '  %-14s %-7s %-7s %-15s HTTP %s; SOCKS %s\n' "$name" "$http" "$socks" "$live_http/$live_socks" "$(_conf_port_use "$http" "$dir")" "$(_conf_port_use "$socks" "$dir")"
    done <<< "$plan"
)
_conf_port_summary() {
    printf 'Proxy mode: %s (shared clients never manage the serving account\047s tunnel)\n' "${CLAUDE_PROXY_MODE:-managed}"
    printf 'Saved default ports: HTTP %s | SOCKS %s | remote proxy %s | SSH %s\n' \
        "$_CLAUDE_SAVED_HTTP_PORT" "$_CLAUDE_SAVED_SOCKS_PORT" \
        "$_CLAUDE_SAVED_REMOTE_PROXY_PORT" "$_CLAUDE_SAVED_SSH_PORT"
    if [ "${_CLAUDE_SAVED_SSH_SOCKS_MODE:-dynamic}" = relay ]; then
        printf 'Saved default route: a gateway (server SOCKS port %s; the remote proxy port above is its HTTP port)\n' "${_CLAUDE_SAVED_REMOTE_SOCKS_PORT:-0}"
    fi
    printf 'Saved node bases: HTTP %s | SOCKS %s (base + node slot)\n' \
        "$_CLAUDE_SAVED_NODE_HTTP_BASE" "$_CLAUDE_SAVED_NODE_SOCKS_BASE"
    _conf_active_ports
    _conf_node_plan_summary
    if [ "$CLAUDE_HTTP_PORT:$CLAUDE_SOCKS_PORT:$CLAUDE_REMOTE_PROXY_PORT:$CLAUDE_SSH_PORT:${CLAUDE_SSH_SOCKS_MODE:-dynamic}:${CLAUDE_REMOTE_SOCKS_PORT:-0}" != \
         "$_CLAUDE_SAVED_HTTP_PORT:$_CLAUDE_SAVED_SOCKS_PORT:$_CLAUDE_SAVED_REMOTE_PROXY_PORT:$_CLAUDE_SAVED_SSH_PORT:${_CLAUDE_SAVED_SSH_SOCKS_MODE:-dynamic}:${_CLAUDE_SAVED_REMOTE_SOCKS_PORT:-0}" ]; then
        echo 'Saved defaults differ from the running main tunnel.'
        echo '  Keep running ports: proxy-config use-active'
        echo '  Apply saved ports:  proxy-restart (relaunch apps afterward if local ports change)'
    fi
}
_conf_after_save() {
    _conf_reload || return 1
    echo "[OK] Saved settings to $CLAUDE_PROXY_CONF. Running tunnels were kept."
    _conf_port_summary
    if _proxy_shared; then
        echo 'Shared client: the next cc/cx uses these endpoints; their owner manages any tunnel changes.'
    else echo 'If you changed the server or ports: proxy-restart (or proxy-restart <node> for another node).'; fi
    echo 'Changing local ports requires relaunching applications that use the old ports.'
    echo 'Other windows: source ~/.claude-proxy.sh to load these settings.'
}
_conf_commit_edit() {
    if ! _proxy_operation_owned; then _proxy_operation_run _conf_commit_edit "$@"; return; fi
    local candidate="$1" snapshot="$2" existed="$3"
    if { [ "$existed" -eq 1 ] && { [ ! -f "$CLAUDE_PROXY_CONF" ] || ! cmp -s "$snapshot" "$CLAUDE_PROXY_CONF"; }; } ||
       { [ "$existed" -eq 0 ] && [ -e "$CLAUDE_PROXY_CONF" ]; }; then
        echo '[Err] Configuration changed in another window. Its changes were kept; reopen proxy-config edit.' >&2
        return 1
    fi
    if [ "$existed" -eq 1 ]; then cp -p "$CLAUDE_PROXY_CONF" "$CLAUDE_PROXY_CONF.bak" || return 1; fi
    mv "$candidate" "$CLAUDE_PROXY_CONF" || return 1
    _conf_after_save
}
_conf_edit_run() {
    local key value editor="${VISUAL:-${EDITOR:-nano}}" rc node_section='' conf="$CLAUDE_PROXY_CONF"
    local editor_args=()
    # Load the snapshot, then name the real file again. Not 'VAR=value function':
    # the profile exports CLAUDE_PROXY_CONF, and bash 5.2 and older then keep the
    # temporary value after the call - the edit was saved into the snapshot file,
    # which is deleted, and the window kept that path.
    CLAUDE_PROXY_CONF="$original"
    _conf_reload >/dev/null 2>&1 || :
    CLAUDE_PROXY_CONF="$conf"
    node_section=$(_node_ports_editor_section) || node_section=''
    {
        echo '# BEGIN CLAUDE PROXY PORT STATUS'
        echo "# Editing settings for: $CLAUDE_PROXY_CONF"
        _conf_port_summary | sed 's/^/# /'
        echo '# Edit the CLAUDE_* port values below. Running node ports above are a snapshot.'
        echo '# Main ports serve unqualified cc/cx. Named nodes use the editable NODE_PORTS table.'
        echo '# Node bases apply only to nodes without an explicit NODE_PORTS row.'
        echo '# A shared client only selects endpoints; it never rebinds or restarts the owner.'
        echo '# Save and exit, then proxy-restart (or proxy-restart <node>) to apply port changes.'
        echo '# If local ports change, relaunch affected applications after the restart.'
        echo '# SSH aliases can override SSH_PORT; edit their Port in ~/.ssh/config when needed.'
        echo '# END CLAUDE PROXY PORT STATUS'
        if [ "$original_exists" -eq 1 ]; then
            awk -v replace_nodes="$([ -n "$node_section" ] && echo 1 || echo 0)" '
                 replace_nodes && /^# BEGIN CLAUDE NODE PORTS$/ {skip=1; next}
                 replace_nodes && /^# END CLAUDE NODE PORTS$/ {skip=0; next}
                 /^# BEGIN CLAUDE PROXY PORT STATUS$/ {skip=1; next}
                 /^# END CLAUDE PROXY PORT STATUS$/ {skip=0; next} !skip {print}' "$original"
        fi
    } > "$tmp"
    [ -z "$node_section" ] || printf '\n%s\n' "$node_section" >> "$tmp"
    for key in HTTP_PORT SOCKS_PORT REMOTE_PROXY_PORT SSH_PORT NODE_HTTP_BASE NODE_SOCKS_BASE; do
        if ! grep -q "^[[:space:]]*CLAUDE_${key}=" "$tmp"; then
            value=$(_conf_saved_port "$key")
            (CLAUDE_PROXY_CONF="$tmp"; _conf_set "$key" "$value") || { rm -f "$tmp"; return 1; }
        fi
    done
    if [ -x "$editor" ]; then editor_args=("$editor")
    elif [ -n "${ZSH_VERSION:-}" ]; then read -r -A editor_args <<< "$editor"
    else read -r -a editor_args <<< "$editor"; fi
    if ${editor_args[@]+"${editor_args[@]}"} "$tmp"; then :
    else
        rc=$?; rm -f "$tmp"
        echo '[Err] Editor did not finish successfully; settings were not saved.' >&2
        return "$rc"
    fi
    if ! bash -n "$tmp" 2>/dev/null || ! (
        . "$tmp" || exit 1
        for key in HTTP_PORT SOCKS_PORT REMOTE_PROXY_PORT SSH_PORT NODE_HTTP_BASE NODE_SOCKS_BASE; do
            eval 'value=$CLAUDE_'"$key"
            _conf_port_valid "$value" || { echo "[Err] $key must be a port from 1 to 65535, without leading zeroes." >&2; exit 1; }
        done
        _node_ports_validate || exit 1
        case "${CLAUDE_PROXY_MODE:-managed}" in managed|shared) :;; *) echo '[Err] PROXY_MODE must be managed or shared.' >&2; exit 1;; esac
    ); then
        rm -f "$tmp"
        echo '[Err] Invalid configuration; previous settings were kept.' >&2
        return 1
    fi
    _conf_commit_edit "$tmp" "$original" "$original_exists"
}
_conf_edit() {
    local tmp original original_exists=0 rc
    mkdir -p "$(dirname "$CLAUDE_PROXY_CONF")" || return 1
    tmp=$(mktemp "${CLAUDE_PROXY_CONF}.edit.XXXXXX") || return 1
    original=$(mktemp "${CLAUDE_PROXY_CONF}.original.XXXXXX") || { rm -f "$tmp"; return 1; }
    if [ -f "$CLAUDE_PROXY_CONF" ]; then
        original_exists=1
        cp -p "$CLAUDE_PROXY_CONF" "$original" || { rm -f "$tmp" "$original"; return 1; }
    fi
    if _conf_edit_run; then rc=0; else rc=$?; fi
    rm -f "$tmp" "$original"
    return "$rc"
}

proxy-config() {
    local k v
    case "${1:-show}" in
        killswitch) shift; _proxy_killswitch "$@" ;;
        show|"")
            echo ""
            echo "=== claude-proxy settings (v$CLAUDE_PROXY_VERSION) ==="
            if [ -f "$CLAUDE_PROXY_CONF" ]; then
                echo "  file: $CLAUDE_PROXY_CONF"
            else
                echo "  file: $CLAUDE_PROXY_CONF  (not created yet - built-in defaults in use)"
            fi
            echo ""
            _conf_port_summary
            echo ''
            echo 'All settings (saved port defaults; other values effective in this shell):'
            for k in $(echo "$_CLAUDE_CONF_KEYS"); do
                eval "v=\${$k}"
                case "$k" in
                    CLAUDE_HTTP_PORT|CLAUDE_SOCKS_PORT|CLAUDE_REMOTE_PROXY_PORT|CLAUDE_SSH_PORT|CLAUDE_NODE_HTTP_BASE|CLAUDE_NODE_SOCKS_BASE)
                        v=$(_conf_saved_port "${k#CLAUDE_}");;
                esac
                printf '  %-26s = %s\n' "$k" "$v"
            done
            printf '  %-26s = %s\n' "CLAUDE_NO_PROXY" "$CLAUDE_NO_PROXY"
            echo ""
            echo "  proxy-config edit               open the file in \$EDITOR"
            echo "  proxy-config set KEY VALUE      e.g. proxy-config set SSH_HOST myvm"
            echo "  proxy-config use-active         save the running main tunnel's ports"
            echo "  proxy-config path               print the file path"
            echo "  proxy-config killswitch [on|off]  show / change the kill switch"
            echo ""
            ;;
        path)
            echo "$CLAUDE_PROXY_CONF"
            ;;
        edit)
            _conf_edit
            ;;
        use-active)
            local dir
            dir=$(_recovery_identity) || return 1
            if ! _recovery_adopt "$dir"; then
                echo '[Err] No active main tunnel. Run cc first, or choose ports with proxy-config edit.' >&2
                return 1
            fi
            _socks_route_check || return 1
            _conf_set HTTP_PORT "$CLAUDE_HTTP_PORT" && \
                _conf_set SOCKS_PORT "$CLAUDE_SOCKS_PORT" && \
                _conf_set SSH_PORT "$CLAUDE_SSH_PORT" && \
                _conf_set REMOTE_PROXY_PORT "$CLAUDE_REMOTE_PROXY_PORT" || return 1
            # The route is saved whole: a server port of one route with the server or
            # SOCKS side of another is not a route.
            if [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" != "${_CLAUDE_SAVED_SSH_SOCKS_MODE:-dynamic}" ] || [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" = relay ]; then
                _conf_set SSH_HOST "$CLAUDE_SSH_HOST" && _conf_set SSH_USER "$CLAUDE_SSH_USER" && _conf_set SSH_KEY "$CLAUDE_SSH_KEY" || return 1
            fi
            _conf_set SSH_SOCKS_MODE "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" && \
                _conf_set REMOTE_SOCKS_PORT "${CLAUDE_REMOTE_SOCKS_PORT:-0}" || return 1
            _conf_after_save
            ;;
        set)
            if [ $# -lt 3 ]; then
                echo "usage: proxy-config set KEY VALUE   (KEY = one of: $_CLAUDE_CONF_KEYS NO_PROXY)"
                return 1
            fi
            k="$2"; case "$k" in CLAUDE_*) ;; *) k="CLAUDE_$k" ;; esac
            case " $_CLAUDE_CONF_KEYS CLAUDE_NO_PROXY " in
                *" $k "*) ;;
                *) echo "[Err] Unknown key '$2'. Valid: $_CLAUDE_CONF_KEYS CLAUDE_NO_PROXY"; return 1 ;;
            esac
            case "${k#CLAUDE_}" in
                NODE_PORTS) echo '[Err] Use proxy-config edit to change the per-node port table.' >&2; return 1;;
                PROXY_MODE) case "$3" in managed|shared) :;; *) echo '[Err] PROXY_MODE must be managed or shared.' >&2; return 1;; esac;;
                SSH_SOCKS_MODE|REMOTE_SOCKS_PORT)
                    # The two belong to one route, with its server and HTTP port: half a change would be refused at the next start.
                    echo "[Err] ${k#CLAUDE_} is part of the default route and is not set by hand. Choose the route: proxy-nodes use <name>  (a gateway from 'proxy-nodes gateway list', or an ordinary node)." >&2
                    return 1;;
                HTTP_PORT|SOCKS_PORT|REMOTE_PROXY_PORT|SSH_PORT|NODE_HTTP_BASE|NODE_SOCKS_BASE)
                    _conf_port_valid "$3" || { echo "[Err] ${k#CLAUDE_} must be a port from 1 to 65535, without leading zeroes." >&2; return 1; };;
            esac
            _conf_set "$k" "$3" || return 1
            _conf_after_save
            ;;
        *)
            echo "usage: proxy-config [show|edit|set KEY VALUE|use-active|path]"
            return 1
            ;;
    esac
}

# ============================================================
# Self-update: fetch the latest claude-proxy.sh, keep ~/.claude-proxy.conf
# ============================================================

_profile_download_name() {
    case "$_CLAUDE_PROXY_PLATFORM" in
        macos) echo claude-proxy-macos.sh;;
        linux) echo claude-proxy-linux.sh;;
        *) echo claude-proxy.sh;;
    esac
}

# Updates come from a release TAG, not the main branch: GitHub's CDN caches a
# branch file for up to 5 minutes per edge, so right after a release 'main'
# can still serve the previous version. A tag's file never changes.
#   _update_repo           owner/repo when CLAUDE_PROXY_REPO_RAW is the stock
#                          raw.githubusercontent.com/<owner>/<repo>/main/scripts
#                          (a custom mirror is used as is, without tags)
#   _update_latest_tag     the newest release tag, from the GitHub API
#   _update_fetch          curl with retries; through the tunnel if direct fails
_update_repo() {
    printf '%s\n' "$CLAUDE_PROXY_REPO_RAW" | sed -n 's#^https://raw\.githubusercontent\.com/\([A-Za-z0-9_.-]*/[A-Za-z0-9_.-]*\)/main/scripts/*$#\1#p'
}
_update_valid_tag() { printf '%s\n' "$1" | LC_ALL=C grep -Eqx 'v[0-9]+\.[0-9]+\.[0-9]+'; }
_update_fetch() {  # <url> <out file>
    curl -q -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 60 "$1" -o "$2" && return 0
    # GitHub blocked or flaky on this network: try once more through the tunnel.
    if _port_in_use "$CLAUDE_HTTP_PORT"; then
        echo "[Update] Direct download failed - trying through the tunnel (HTTP :$CLAUDE_HTTP_PORT)..." >&2
        curl -q -fsSL --retry 2 --connect-timeout 10 --max-time 60 --noproxy '' -x "http://127.0.0.1:$CLAUDE_HTTP_PORT" "$1" -o "$2" && return 0
    fi
    return 1
}
_update_latest_tag() {  # <owner/repo>
    local out tag=''
    out=$(mktemp) || return 1
    if _update_fetch "https://api.github.com/repos/$1/releases/latest" "$out" 2>/dev/null; then
        tag=$(tr ',' '\n' < "$out" | sed -n 's/^[{ ]*"tag_name": *"\([^"]*\)".*/\1/p' | head -1)
    fi
    rm -f "$out"
    # The API can be down or rate-limited: github.com/<repo>/releases/latest
    # redirects to .../releases/tag/<tag> and is not cached.
    if ! _update_valid_tag "$tag"; then
        tag=$(curl -q -sS -o /dev/null --retry 2 --connect-timeout 10 --max-time 20 -w '%{redirect_url}' \
              "https://github.com/$1/releases/latest" 2>/dev/null | sed -n 's#.*/releases/tag/##p')
    fi
    _update_valid_tag "$tag" || return 1
    printf '%s\n' "$tag"
}
# 0 when version $1 is older than $2 (x.y.z numbers).
_version_lt() {
    awk -v a="$1" -v b="$2" 'BEGIN { n=split(a,x,"."); m=split(b,y,"."); k=(n>m?n:m)
        for (i=1;i<=k;i++) { if (x[i]+0<y[i]+0) exit 0; if (x[i]+0>y[i]+0) exit 1 }; exit 1 }'
}

proxy-update() {  # [--check] [--force] [--version X.Y.Z]
    local check=0 force=0 want=''
    while [ $# -gt 0 ]; do
        case "$1" in
            --check|-n) check=1 ;;
            --force|-f) force=1 ;;
            --version|-v) shift; want="${1:-}"; [ -n "$want" ] || { echo "usage: proxy-update --version 2.13.3"; return 1; } ;;
            --version=*) want="${1#--version=}" ;;
            *) echo "usage: proxy-update [--check] [--force] [--version X.Y.Z]"; return 1 ;;
        esac
        shift
    done

    local self="$CLAUDE_PROXY_SELF" tmp newver repo ref='' url
    repo=$(_update_repo)
    if [ -n "$want" ]; then
        ref="v${want#v}"
        _update_valid_tag "$ref" || { echo "[Err] '$want' is not a version like 2.13.3."; return 1; }
        [ -n "$repo" ] || { echo "[Err] --version needs the GitHub source; CLAUDE_PROXY_REPO_RAW is a custom mirror ($CLAUDE_PROXY_REPO_RAW)."; return 1; }
        echo "[Update] Fetching profile $ref from GitHub..."
    elif [ -n "$repo" ] && ref=$(_update_latest_tag "$repo"); then
        echo "[Update] Fetching the latest release ($ref) from GitHub..."
    else
        ref=''
        [ -z "$repo" ] || echo "[Info] Couldn't ask GitHub for the latest release (offline or rate-limited) - using the main branch, which can lag a new release by a few minutes."
        echo "[Update] Fetching latest profile from GitHub..."
    fi
    if [ -n "$ref" ]; then url="https://raw.githubusercontent.com/$repo/$ref/scripts/$(_profile_download_name)"
    else url="$CLAUDE_PROXY_REPO_RAW/$(_profile_download_name)"; fi
    tmp=$(mktemp) || return 1
    if ! _update_fetch "$url" "$tmp"; then
        rm -f "$tmp"
        if [ -n "$want" ]; then
            echo "[Err] Could not download $ref - is it a released version? See https://github.com/$repo/releases"
        else
            echo "[Err] Download failed. GitHub not reachable from here? Try 'proxy-up' first, then 'proxy-update' again."
        fi
        return 1
    fi
    # Sanity: must be this profile and must parse, or we'd brick every new shell.
    if ! grep -q '^CLAUDE_PROXY_VERSION=' "$tmp" || ! bash -n "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        echo "[Err] Downloaded file doesn't look like a valid claude-proxy.sh - nothing changed."
        return 1
    fi
    newver=$(sed -n 's/^CLAUDE_PROXY_VERSION="\(.*\)"/\1/p' "$tmp")

    # Never step back by accident (a stale mirror); --version or --force may.
    if [ -z "$want" ] && [ $force -eq 0 ] && [ -n "$newver" ] && _version_lt "$newver" "$CLAUDE_PROXY_VERSION"; then
        rm -f "$tmp"
        echo "[Info] GitHub served v$newver, older than your v$CLAUDE_PROXY_VERSION (a cache delay right after a release?) - nothing changed."
        echo "       Try again in a few minutes. To go back on purpose: proxy-update --version $newver"
        return 0
    fi

    if [ $force -eq 0 ] && cmp -s "$tmp" "$self"; then
        rm -f "$tmp"
        # The file was already updated (e.g. from another shell), but THIS shell
        # still runs an older copy - load the installed one.
        local running="$CLAUDE_PROXY_VERSION"
        if [ -n "$newver" ] && [ "$newver" != "$running" ]; then
            if [ $check -eq 1 ]; then
                echo "[Info] $self is already v$newver, but this shell runs v$running - 'proxy-update' loads it"
            else
                _conf_reload
                echo "[OK] $self was already v$newver - loaded it into this shell (it was running v$running)"
            fi
            return 0
        fi
        echo "[OK] Already up to date (v$running)"
        return 0
    fi
    if [ $check -eq 1 ]; then
        rm -f "$tmp"
        if [ -n "$want" ]; then echo "[Info] v$newver is available. Run 'proxy-update --version $newver' to install it."
        else echo "[Info] Update available: v$CLAUDE_PROXY_VERSION -> v$newver. Run 'proxy-update' to install it."; fi
        return 0
    fi

    # First update from an install that still had settings inside the script:
    # snapshot them to the conf file so nothing has to be typed again.
    if [ ! -f "$CLAUDE_PROXY_CONF" ]; then
        _conf_write_all
        echo "[OK] Saved your current settings to $CLAUDE_PROXY_CONF (they survive every future update)"
    fi

    cp "$self" "$self.bak" 2>/dev/null
    # Stage the new profile beside the old one and rename it into place: a full
    # disk or an interrupted copy must never leave a half-written profile that
    # breaks every new shell.
    local staged
    staged=$(mktemp "$self.update.XXXXXX") || { rm -f "$tmp"; echo "[Err] Could not write next to $self"; return 1; }
    if ! cat "$tmp" > "$staged" || ! cmp -s "$tmp" "$staged" || ! chmod 644 "$staged" || ! mv -f "$staged" "$self"; then
        rm -f "$tmp" "$staged"
        echo "[Err] Could not write $self - the installed profile was not changed."
        return 1
    fi
    rm -f "$tmp"
    echo "[OK] Updated $self: v$CLAUDE_PROXY_VERSION -> v$newver  (previous copy: $self.bak)"
    _conf_reload
    echo "[OK] New version loaded in this shell; other open shells pick it up when reopened."
}

# ============================================================
# Launch Chrome through the SOCKS5 proxy (separate, isolated profile)
# ============================================================

# Chrome keys a RUNNING instance on its --user-data-dir, not on its flags: a
# second launch into the same dir just opens a window in the existing instance
# and silently ignores a different --proxy-server. So every node gets its own
# profile dir (<base>-<node>), which is also what keeps logins/cookies per region.
# The pre-2.1 dir (<base>) is renamed to the active node's dir once, so nobody
# loses their existing logins.
_chrome_profile_dir() {  # <base linux path> <node name>   (prints the dir to use)
    local base="$1" name="$2" target
    [ -n "$name" ] || { echo "$base"; return; }
    target="$base-$name"
    if [ ! -d "$target" ] && [ -d "$base" ] && [ "$name" = "$(_node_active_name)" ]; then
        if mv "$base" "$target" 2>/dev/null; then
            echo "[Info] Chrome profile moved to $target (per-node profiles since v2.1) - your logins are kept" >&2
        else
            echo "$base"; return
        fi
    fi
    echo "$target"
}

# Base of the per-node Chrome data dirs (a Linux path; under WSL it is on C:).
_chrome_base_dir() {
    _platform_chrome_base
}

# Browser leak guards (2.13.2). Chrome's SOCKS5 proxy carries TCP only, so:
#  - WebRTC 'disable_non_proxied_udp': no direct UDP, which is how STUN reveals the
#    real public IP. WebRTC then uses TCP through the proxy (TURN over TCP) or fails
#    closed. Local IPs are hidden too. This is Chromium's documented policy for
#    proxy users (the WebRtcIPHandling policy / chrome.privacy webRTCIPHandlingPolicy).
#  - --disable-quic: no HTTP/3 (UDP) next to the proxy.
_chrome_leak_flags() { echo '--force-webrtc-ip-handling-policy=disable_non_proxied_udp --disable-quic'; }

# CLAUDE_NO_PROXY as Chrome's direct (no proxy) list. <mode>:
#   bypass   -> --proxy-bypass-list value ('a;b;c'): the LAN stays reachable directly
#   resolver -> --host-resolver-rules: 'MAP * ~NOTFOUND' (DNS only via the proxy) plus
#               an EXCLUDE per bypassed host name, so those still resolve locally
# 'example.com' covers its subdomains too (as in curl); bare IPv6 gets brackets;
# a catch-all entry and anything with unusual characters is skipped.
# CHROME_BYPASS=off: everything, the LAN included, goes through the proxy.
_chrome_direct_rules() {  # <bypass|resolver>
    local list=$CLAUDE_NO_PROXY
    [ "${CLAUDE_CHROME_BYPASS:-on}" != off ] || list='localhost,127.0.0.1'
    printf '%s\n' "$list" | tr ',' '\n' | awk -v mode="$1" '
        function emit(v) { if (!(v in seen)) { seen[v]=1; out = out (out=="" ? "" : sep) v } }
        BEGIN { sep = (mode=="bypass") ? ";" : " , "; if (mode!="bypass") emit("MAP * ~NOTFOUND") }
        { gsub(/^[ \t]+|[ \t]+$/, "") }
        # Never a catch-all ("*", "*.*"): that would send all of Chrome direct.
        $0=="" || $0 !~ /^[][A-Za-z0-9.*:\/_-]+$/ || $0 ~ /^[*.]+$/ { next }
        index($0, ":") && $0 !~ /^\[/ && $0 !~ /\// { $0 = "[" $0 "]" }
        {
            ip = ($0 ~ /\// || $0 ~ /^\[/ || $0 ~ /^[0-9.]+$/)
            # "*.x" stays as is; "x" and ".x" mean x and its subdomains.
            h = $0; wild = sub(/^\*\./, "", h); if (!wild) sub(/^\./, "", h)
            if (ip) { if (mode=="bypass") emit($0); else if ($0=="127.0.0.1") emit("EXCLUDE 127.0.0.1"); next }
            if (h ~ /\*/) { if (mode=="bypass") emit($0); next }
            if (!wild) emit((mode=="bypass" ? "" : "EXCLUDE ") h)
            emit((mode=="bypass" ? "" : "EXCLUDE ") "*." h)
        }
        END { print out }'
}

# The proxy's time zone for Chrome (CHROME_TZ): auto = the exit IP's zone (looked
# up through the tunnel), an IANA name such as Asia/Tokyo, or off. A browser whose
# clock zone doesn't match its IP is a common "VPN user" signal.
_chrome_tz() {  # <socks port>
    local tz
    case "${CLAUDE_CHROME_TZ:-auto}" in
        off|'') return 1 ;;
        auto) tz=$(curl -q -s --max-time 6 --noproxy '' --proxy '' --socks5-hostname "127.0.0.1:$1" \
                   https://ipinfo.io/timezone 2>/dev/null) || return 1 ;;
        *) tz=$CLAUDE_CHROME_TZ ;;
    esac
    printf '%s\n' "$tz" | LC_ALL=C grep -Eqx '[A-Za-z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+)*' || return 1
    printf '%s\n' "$tz"
}

# A Chrome already running on this data dir gets the new window, but keeps the
# flags and time zone it started with.
_chrome_running_note() {  # <data dir>
    [ -L "$1/SingletonLock" ] || [ -e "$1/SingletonLock" ] || [ -e "$1/lockfile" ] || return 0
    echo "[Info] This Chrome was already open, so it keeps the settings it started with. Quit it (all its windows) and run chrome-proxy again to apply the current leak guards."
}

# chrome-proxy [node] [--profile NAME] [url ...]
#   chrome-proxy            Chrome through the node cc/cx use (main tunnel; starts it if needed)
#   chrome-proxy sg         Chrome through node 'sg' on its OWN SOCKS tunnel + profile -
#                           the main tunnel and other nodes' windows are untouched
#   chrome-proxy sg -p work ...as Chrome profile 'work' (created on first use). Every profile
#                           of a node lives in that node's data dir, so all of them share its
#                           tunnel and IP but keep their own logins/cookies/extensions.
#   chrome-proxy sg URL     ...and open URL there (any other argument is passed to Chrome)
chrome-proxy() {  # [node] [--profile name] [url] | --list [node]
    case "${1:-}" in --list|-l|list) shift; _chrome_profiles "$@"; return;; esac
    local a line node="" name idx alias host rest socks port label profile="" want_profile=0
    local extra=() pargs=() check=0 f tz='' ip
    for a in "$@"; do
        if [ $want_profile -eq 1 ]; then
            profile="$a"; want_profile=0
            continue
        fi
        case "$a" in
            -p|--profile) want_profile=1; continue ;;
            --profile=*)  profile="${a#--profile=}"; continue ;;
            --check)      check=1; continue ;;
        esac
        if [ -z "$node" ] && { line=$(_node_lookup "$a") || { ! _gateway_name_reserved "$a" && _ssh_config_has_alias "$a" && line="|$a|$a|"; }; }; then
            node="$a"
        else
            if [ -z "$node" ] && printf '%s\n' "$a" | LC_ALL=C grep -Eq '^[A-Za-z][A-Za-z0-9]*$'; then
                echo "[Err] Unknown proxy node '$a' - Chrome not launched. Run 'proxy-nodes --refresh' in this window and check the list. For a website, use an explicit URL such as https://$a/ ."
                return 1
            fi
            extra+=("$a")
        fi
    done
    if [ $want_profile -eq 1 ]; then
        echo "usage: chrome-proxy [node] --profile <name> [url]   ('chrome-proxy --list' lists the existing ones)"
        return 1
    fi
    case "$profile" in
        "") ;;
        default|Default) profile="Default" ;;
        *[!A-Za-z0-9._\ -]*|.*)
            echo "[Err] Profile names may only use letters, digits, space, '.', '_' and '-' (got '$profile')"
            return 1 ;;
    esac
    [ -n "$profile" ] && pargs=(--profile-directory="$profile")

    if [ -n "$node" ] && [ "$(_node_slot "$node" 2>/dev/null)" != main ]; then
        # Another node: its own self-healing tunnel (the same one 'cc --node' uses).
        IFS='|' read -r idx name alias host rest <<< "$line"
        port=$(_node_ctx "$node" && echo "$CLAUDE_SOCKS_PORT") || return 1
        tunnel-start "$node" || {
            echo "[Err] $name tunnel could not be started - Chrome not launched. Try 'ssh $alias' by hand to see why."
            return 1
        }
        label="$name (own tunnel)"
    else
        # Main tunnel (the node cc/cx use). Ensure it's up; bail if it won't start.
        if ! _port_in_use "$CLAUDE_SOCKS_PORT"; then
            echo "[Info] SSH tunnel (SOCKS port $CLAUDE_SOCKS_PORT) not running - starting it..."
            tunnel-start
            _port_in_use "$CLAUDE_SOCKS_PORT" || {
                echo "[Err] SSH tunnel could not be started - Chrome not launched. Run 'proxy-status --fix' to diagnose."
                return 1
            }
        else
            echo "[OK]  SSH tunnel already running"
        fi
        port="$CLAUDE_SOCKS_PORT"
        name=$(_node_active_name)
        label="${name:-$CLAUDE_SSH_HOST} (main tunnel)"
    fi
    socks="socks5://127.0.0.1:$port"

    if _proxy_shared && ! _proxy_socks_ready "$port"; then
        echo "[Err] Shared SOCKS proxy :$port is unavailable. Ask its owner to start this endpoint." >&2
        return 1
    fi

    for f in $(_chrome_leak_flags); do pargs+=("$f"); done
    pargs+=(--proxy-bypass-list="$(_chrome_direct_rules bypass)")
    if [ "${CLAUDE_CHROME_TZ:-auto}" != off ]; then
        if tz=$(_chrome_tz "$port"); then
            echo "[Privacy] Chrome time zone: $tz ($( [ "${CLAUDE_CHROME_TZ:-auto}" = auto ] && echo "the proxy's exit IP" || echo CHROME_TZ ))"
        else
            tz=''
            echo "[Warn] Couldn't look up the proxy's time zone - Chrome uses this computer's. Set one: proxy-config set CHROME_TZ Asia/Tokyo" >&2
        fi
    fi
    if [ "$check" -eq 1 ]; then
        ip=$(curl -q -s --max-time 8 --noproxy '' --proxy '' --socks5-hostname "127.0.0.1:$port" https://ipinfo.io/ip 2>/dev/null) || ip=''
        echo "[Check] Opening leak tests. What a pass looks like:"
        [ -n "$ip" ] || ip='the proxy IP'
        echo "        IP      : $ip - not your own"
        echo "        WebRTC  : no public IP other than $ip, and no local (192.168.x / 10.x) address"
        echo "        DNS     : servers near the proxy, not your ISP's"
        [ -z "$tz" ] || echo "        Time zone (JavaScript tab): $tz"
        extra+=(https://browserleaks.com/ip https://browserleaks.com/webrtc https://browserleaks.com/dns https://browserleaks.com/javascript)
    fi

    _CLAUDE_CHROME_LAUNCH_TZ=$tz _platform_chrome_launch "$name" "$socks" "$profile" "$label" ${pargs[@]+"${pargs[@]}"} ${extra[@]+"${extra[@]}"}
}

# chrome-proxy --list [node]  - the Chrome profiles that exist in each node's data dir
_chrome_profiles() {
    local want="${1:-}" base idx name alias rest dir prefs p disp state found=0
    base=$(_chrome_base_dir)
    echo ""
    echo "=== Chrome profiles per node (data dirs: $base-<node>) ==="
    while IFS='|' read -r idx name alias rest; do
        [ -n "$idx" ] || continue
        [ -z "$want" ] || [ "$want" = "$name" ] || [ "$want" = "$alias" ] || continue
        dir="$base-$name"
        [ -d "$dir" ] || continue
        found=1
        state=""
        if [ -L "$dir/SingletonLock" ] || [ -e "$dir/lockfile" ]; then state="  (Chrome open)"; fi
        echo ""
        echo "  $name ($alias)$state"
        prefs=$(find "$dir" -mindepth 2 -maxdepth 2 -name Preferences 2>/dev/null | sort)
        if [ -z "$prefs" ]; then
            echo "      (no profile yet - opens as 'Default')"
            continue
        fi
        while IFS= read -r p; do
            p=$(basename "$(dirname "$p")")
            case "$p" in "System Profile"|"Guest Profile") continue ;; esac
            disp=""
            if command -v jq >/dev/null 2>&1 && [ -f "$dir/Local State" ]; then
                disp=$(jq -r --arg k "$p" '.profile.info_cache[$k].name // empty' "$dir/Local State" 2>/dev/null)
            fi
            [ -n "$disp" ] && disp="\"$disp\""
            printf '      %-20s %s\n' "$p" "$disp"
        done <<< "$prefs"
    done <<< "$(_nodes_tsv)"
    if [ $found -eq 0 ]; then
        echo ""
        if [ -n "$want" ]; then echo "  (none yet for '$want')"; else echo "  (none yet)"; fi
    fi
    echo ""
    echo "  chrome-proxy <node> --profile <name>   open one (a new name creates it; 'Default' is the first)"
    echo "  Profiles added from Chrome's own profile menu show up here too (e.g. 'Profile 1')."
    echo ""
}

# ============================================================
# cc-install - check / install / update Node.js, Claude Code and Codex
# ============================================================
# Downloads go through the proxy (it's started first), so this works on a
# blocked network too. Nothing is changed without asking (unless -y).

CLAUDE_TOOLS_MIN_NODE_FALLBACK=22   # used when the npm registry can't be asked
# Older Macs (before macOS 13) cannot start the current Claude Code: since
# 2.1.113 it is a native program that needs macOS 13. They get the last release
# that is plain JavaScript (Node.js 18 or newer), and it must not update itself.
CLAUDE_LEGACY_CLAUDE_VERSION=2.1.112
CLAUDE_LEGACY_MIN_NODE_FALLBACK=18
_tools_claude_version() {
    if _platform_claude_legacy; then echo "$CLAUDE_LEGACY_CLAUDE_VERSION"; else echo latest; fi
}

_tools_ask() {  # <question> [Y|N] - honours $_TOOLS_YES / $_TOOLS_CHECK
    [ "${_TOOLS_CHECK:-0}" = 1 ] && return 1
    [ "${_TOOLS_YES:-0}" = 1 ] && return 0
    local def="${2:-Y}" hint r
    [ "$def" = Y ] && hint="[Y/n]" || hint="[y/N]"
    { printf '%s %s: ' "$1" "$hint" > /dev/tty; } 2>/dev/null || return 1
    IFS= read -r r < /dev/tty || r=""
    [ -n "$r" ] || r="$def"
    case "$r" in [Yy]*) return 0 ;; *) return 1 ;; esac
}

_tools_skip() { [ "${_TOOLS_CHECK:-0}" = 1 ] || echo "      Skipped${1:+ - $1}"; }

_tools_major() { printf '%s' "$1" | sed -n 's/^v\{0,1\}\([0-9][0-9]*\).*/\1/p'; }
_tools_semver() { printf '%s' "$1" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1; }
_tools_older() {  # <a> <b> : true when version a < b
    [ -n "$1" ] && [ -n "$2" ] && [ "$1" != "$2" ] &&
        [ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)" = "$1" ]
}

# The Node.js major version Claude Code (and Codex) need, from their npm metadata.
_tools_min_node() {  # [Claude Code version to install: latest (default) or a pinned one]
    local m best=0 spec fallback=$CLAUDE_TOOLS_MIN_NODE_FALLBACK
    [ "${1:-latest}" = latest ] || fallback=$CLAUDE_LEGACY_MIN_NODE_FALLBACK
    for spec in "@anthropic-ai/claude-code/${1:-latest}" @openai/codex/latest; do
        m=$(curl -fsS --max-time 8 "https://registry.npmjs.org/$spec" 2>/dev/null |
            sed -n 's/.*"engines":{[^}]*"node":"[^0-9]*\([0-9][0-9]*\).*/\1/p' | head -1)
        [ -n "$m" ] && [ "$m" -gt "$best" ] && best=$m
    done
    [ "$best" -gt 0 ] || best=$fallback
    echo "$best"
}

# Newest Node.js LTS, e.g. v24.8.0 ("" if nodejs.org can't be reached).
_tools_node_lts() {
    curl -fsS --max-time 10 https://nodejs.org/dist/index.json 2>/dev/null |
        tr '{' '\n' | grep -m1 '"lts":"' | sed -n 's/.*"version":"\(v[0-9.]*\)".*/\1/p'
}

# Newest release of one Node.js line, e.g. 22 -> v22.23.5 ("" if unreachable).
_tools_node_latest() {  # <major>
    curl -fsS --max-time 10 https://nodejs.org/dist/index.json 2>/dev/null |
        tr '{' '\n' | grep -m1 "\"version\":\"v$1\\." | sed -n 's/.*"version":"\(v[0-9.]*\)".*/\1/p'
}

_tools_node_version() { command -v node >/dev/null 2>&1 && node --version 2>/dev/null; }

# Install / upgrade Node.js with whatever this machine uses: the current LTS,
# or the newest release of line <major> when the system cannot run newer ones.
_tools_install_node() {  # [major]
    local major="${1:-}"
    if [ -s "${NVM_DIR:-$HOME/.nvm}/nvm.sh" ]; then
        if [ -n "$major" ]; then
            echo "[Tools] Using nvm: nvm install $major"
            # shellcheck disable=SC1090,SC1091
            . "${NVM_DIR:-$HOME/.nvm}/nvm.sh" && nvm install "$major" && nvm alias default "$major"
            return
        fi
        echo "[Tools] Using nvm: nvm install --lts"
        # shellcheck disable=SC1090,SC1091
        . "${NVM_DIR:-$HOME/.nvm}/nvm.sh" && nvm install --lts && nvm alias default 'lts/*'
        return
    fi
    _platform_install_node "$major"
}

_tools_node() {  # <min major>
    local min="$1" cur major cap
    cur=$(_tools_node_version)
    major=$(_tools_major "$cur")
    if [ -n "$major" ] && [ "$major" -ge "$min" ]; then
        echo "[OK]  Node.js $cur (needs $min or newer)"
        return 0
    fi
    # An older system (an old Mac) cannot run the newest Node.js: take the
    # newest line it can run, when that is new enough.
    cap=$(_platform_node_max)
    if [ "$cap" = 0 ]; then
        echo "[Err] This version of the operating system is too old for Node.js $min or newer (on a Mac: Node.js 20 needs macOS 10.15, Node.js 22 needs macOS 11)."
        return 1
    fi
    if [ -n "$cap" ] && [ "$cap" -lt "$min" ]; then
        echo "[Err] This version of the operating system can run Node.js $cap at most, but Claude Code and Codex need $min or newer."
        return 1
    fi
    if [ -z "$cur" ]; then
        echo "[..]  Node.js is not installed (Claude Code needs version $min or newer)"
        _tools_ask "Install Node.js ${cap:-LTS} now?" Y || { _tools_skip "Claude Code and Codex can't be installed without it."; return 1; }
    else
        echo "[..]  Node.js $cur is too old (Claude Code needs $min or newer)"
        _tools_ask "Upgrade Node.js to ${cap:-the current LTS} now?" Y || { _tools_skip; return 1; }
    fi
    [ -z "$cap" ] || echo "[Tools] Node.js $cap is the newest line that runs on this version of the operating system."
    _tools_install_node "$cap" || { echo "[Err] Node.js installation failed (see above)."; return 1; }
    hash -r 2>/dev/null
    cur=$(_tools_node_version); major=$(_tools_major "$cur")
    if [ -n "$major" ] && [ "$major" -ge "$min" ]; then
        echo "[OK]  Node.js $cur installed"
        return 0
    fi
    echo "[Err] 'node' is still ${cur:-missing} in this shell."
    command -v node >/dev/null 2>&1 && echo "      Another node comes first on PATH: $(command -v node) - open a new terminal, or remove the old one."
    return 1
}

# Global npm installs must not need sudo: offer npm's own ~/.npm-global setup.
_tools_npm_prefix() {
    local p rc
    p=$(npm prefix -g 2>/dev/null) || return 1
    if [ -w "$p/lib/node_modules" ] || { [ ! -e "$p/lib/node_modules" ] && [ -w "$p/lib" ]; } ||
       { [ ! -e "$p/lib" ] && [ -w "$p" ]; }; then
        return 0
    fi
    echo "[..]  Global npm packages go to $p, which needs sudo."
    _tools_ask "Use ~/.npm-global for them instead (npm's recommended fix, no sudo)?" Y || return 1
    mkdir -p "$HOME/.npm-global" && npm config set prefix "$HOME/.npm-global" || return 1
    export PATH="$HOME/.npm-global/bin:$PATH"
    case "$(basename "${SHELL:-}")" in zsh) rc="$HOME/.zshrc" ;; *) rc="$HOME/.bashrc" ;; esac
    if ! grep -q '.npm-global/bin' "$rc" 2>/dev/null; then
        printf '\nexport PATH="$HOME/.npm-global/bin:$PATH"   # npm global packages (cc-install)\n' >> "$rc"
    fi
    echo "[OK]  npm global prefix: ~/.npm-global (PATH added to $rc)"
}

_tools_pkg() {  # <label> <command> <npm package> <update hint when not installed by npm> [launch command] [pinned version]
    local label="$1" bin="$2" pkg="$3" hint="$4" pin="${6:-}" latest cur target=latest
    latest=$(npm view "$pkg" version 2>/dev/null)
    if [ -n "$pin" ]; then
        # A pinned release (an old Mac): that exact version, never a newer one.
        target=$pin
        [ -z "$latest" ] || latest=$pin
    fi
    if command -v "$bin" >/dev/null 2>&1; then
        cur=$(_tools_semver "$(command "$bin" --version 2>/dev/null)")
        if [ -n "$pin" ]; then
            if [ "$cur" = "$pin" ]; then
                echo "[OK]  $label $cur (the newest release that runs on this version of the operating system)"
                return 0
            fi
            if [ -z "$latest" ]; then
                echo "[Err] $label ${cur:-is installed but does not start}; this system needs $label $pin, and the npm registry can't be reached (is the proxy up? try 'proxy-up')."
                return 1
            fi
            echo "[..]  $label ${cur:-is installed but does not start}; this system needs $label $pin (newer releases do not start here)"
            _tools_ask "Install $label $pin now?" Y || { _tools_skip; return 0; }
        else
            if [ -z "$latest" ]; then
                echo "[OK]  $label ${cur:-(version unknown)} installed (npm registry not reachable - can't check for updates)"
                return 0
            fi
            if ! _tools_older "$cur" "$latest"; then
                echo "[OK]  $label ${cur:-?} (latest: $latest)"
                return 0
            fi
            if ! npm ls -g "$pkg" --depth=0 >/dev/null 2>&1; then
                echo "[..]  $label $cur is older than $latest, but wasn't installed with npm - update it with: $hint"
                return 0
            fi
            echo "[..]  $label $cur is out of date (latest: $latest)"
            _tools_ask "Update $label to $latest now?" Y || { _tools_skip; return 0; }
        fi
    else
        if [ -z "$latest" ]; then
            echo "[Err] $label is not installed and the npm registry can't be reached (is the proxy up? try 'proxy-up')."
            return 1
        fi
        if [ -n "$pin" ]; then echo "[..]  $label is not installed (this system gets version $pin)"
        else echo "[..]  $label is not installed (latest: $latest)"; fi
        _tools_ask "Install $label now?" Y || { _tools_skip; return 0; }
    fi
    _tools_npm_prefix || { echo "[Err] Can't install without a writable npm prefix."; return 1; }
    echo "[Tools] npm install -g $pkg@$target"
    npm install -g "$pkg@$target" || { echo "[Err] npm install failed (see above)."; return 1; }
    hash -r 2>/dev/null
    cur=$(_tools_semver "$(command "$bin" --version 2>/dev/null)")
    if [ -n "$cur" ]; then
        echo "[OK]  $label $cur ready - run it through the proxy with '${5:-$bin}'"
    else
        echo "[Warn] $label installed, but '$bin' isn't found in this shell yet - open a new terminal."
    fi
}

# A pinned Claude Code must not update itself: the newer release it would fetch
# does not start on this system. cc also starts it with DISABLE_AUTOUPDATER=1;
# the settings file covers plain 'claude' and the IDE extensions.
_tools_claude_no_autoupdate() {
    local f="$CLAUDE_SETTINGS" tmp
    [ "${CLAUDE_SYNC_SETTINGS:-0}" = 1 ] || return 0
    if ! command -v jq >/dev/null 2>&1; then
        echo "[Info] jq is missing: cc starts Claude Code with automatic updates off, plain 'claude' does not. Install jq and run cc-install again."
        return 0
    fi
    jq -e '.env.DISABLE_AUTOUPDATER == "1"' "$f" >/dev/null 2>&1 && return 0
    if [ "${_TOOLS_CHECK:-0}" = 1 ]; then
        echo "[..]  Automatic updates of Claude Code are still on in $f - cc-install turns them off"
        return 0
    fi
    mkdir -p "$(dirname "$f")" || return 1
    tmp=$(mktemp "$f.tmp.XXXXXX") || return 1
    if { if [ -s "$f" ]; then cat "$f"; else echo '{}'; fi; } |
        jq '.env = (.env // {}) | .env.DISABLE_AUTOUPDATER = "1"' > "$tmp" 2>/dev/null &&
        [ -s "$tmp" ] && _settings_file_replace "$f" "$tmp"; then
        echo "[OK]  Automatic updates of Claude Code are off ($f): a newer release would not start on this system"
    else
        rm -f "$tmp"
        echo "[Warn] Could not update $f (invalid JSON?) - left it untouched. Add \"DISABLE_AUTOUPDATER\": \"1\" to its env block."
    fi
}

cc-install() {
    local want="" a node_ok=1 min rc=0 claude_ver
    _TOOLS_YES=0 _TOOLS_CHECK=0
    local proxy=1
    for a in "$@"; do
        case "$a" in
            -y|--yes) _TOOLS_YES=1 ;;
            -n|--check) _TOOLS_CHECK=1 ;;
            --no-proxy) proxy=0 ;;
            node|claude|codex) want="$want $a" ;;
            -h|--help)
                echo "usage: cc-install [node] [claude] [codex] [--check] [-y] [--no-proxy]"
                echo "  checks Node.js, Claude Code and Codex; installs / updates what's missing or old (asks first)"
                return 0 ;;
            *) echo "[Err] Unknown argument '$a' - see: cc-install --help"; return 1 ;;
        esac
    done
    [ -n "$want" ] || want=" node claude codex"

    echo ""
    echo "=== Node.js / Claude Code / Codex$([ "$_TOOLS_CHECK" = 1 ] && echo ' (check only)') ==="
    if [ $proxy = 1 ] && [ -z "${HTTPS_PROXY:-}" ]; then
        echo "[Tools] Starting the proxy first, so downloads go through your VM..."
        proxy-up --no-verify >/dev/null 2>&1 && echo "[OK]  Proxy is up" ||
            echo "[Warn] Proxy didn't start - trying the internet directly ('proxy-status --fix' explains why)"
    fi
    claude_ver=$(_tools_claude_version)
    if [ "$claude_ver" != latest ]; then
        echo "[Info] The current Claude Code needs macOS 13 or newer; this Mac has an older macOS."
        echo "       It gets Claude Code $claude_ver, the last release that runs here. That release gets no more updates."
    fi
    min=$(_tools_min_node "$claude_ver")
    case "$want" in *node*) _tools_node "$min" || { node_ok=0; rc=1; } ;; esac
    if [ $node_ok = 1 ] && ! command -v npm >/dev/null 2>&1; then
        echo "[Err] npm is missing - it comes with Node.js; reinstall Node.js (cc-install node)."
        node_ok=0; rc=1
    fi
    if [ $node_ok = 1 ]; then
        case "$want:$claude_ver" in
            *claude*:latest) _tools_pkg "Claude Code" claude @anthropic-ai/claude-code "claude update" cc || rc=1 ;;
            *claude*) { _tools_pkg "Claude Code" claude @anthropic-ai/claude-code "claude update" cc "$claude_ver" && _tools_claude_no_autoupdate; } || rc=1 ;;
        esac
        case "$want" in *codex*)  _tools_pkg "Codex" codex @openai/codex "brew upgrade codex (or your package manager)" cx || rc=1 ;; esac
    else
        case "$want" in *claude*|*codex*) echo "[..]  Claude Code / Codex skipped - they need Node.js $min or newer first." ;; esac
    fi
    echo ""
    [ "$_TOOLS_CHECK" = 1 ] && echo "Check only - nothing was changed. Run 'cc-install' to install / update."
    return $rc
}

# ============================================================
# Help / command list
# ============================================================

# Older names keep working for now; each says once what replaced it.
_cc_renamed() { echo "[Renamed] '$1' is now '$2'; the old name still works for now." >&2; }
cc-safe()          { _cc_renamed cc-safe 'cc --safe'; cc --safe "$@"; }
cx-safe()          { _cc_renamed cx-safe 'cx --safe'; cx --safe "$@"; }
cx-stop()          { _cc_renamed cx-stop 'cc-stop'; cc-stop "$@"; }
proxy-doctor()     { _cc_renamed proxy-doctor 'proxy-status --fix'; _proxy_doctor "$@"; }
proxy-node()       { _cc_renamed proxy-node 'proxy-nodes use <node>'; _proxy_node_use "$@"; }
chrome-profiles()  { _cc_renamed chrome-profiles 'chrome-proxy --list'; _chrome_profiles "$@"; }
proxy-killswitch() { _cc_renamed proxy-killswitch 'proxy-config killswitch'; _proxy_killswitch "$@"; }

# One status line for cc-help: no network probes, only local owner state.
_cc_help_status() {
    local node tunnel dir mode="${CLAUDE_PROXY_MODE:-managed}"
    node=$(_node_active_name 2>/dev/null); node="${node:+$node / }$CLAUDE_SSH_HOST"
    if _proxy_shared; then tunnel='shared (served by another account)'
    elif dir=$(_recovery_identity main 2>/dev/null) && _recovery_owner_pid "$dir" >/dev/null 2>&1; then tunnel='running'
    else tunnel='not running (cc starts it)'; fi
    printf '  Mode: %s | default node: %s | HTTP :%s  SOCKS :%s | tunnel: %s\n' \
        "$mode" "$node" "$CLAUDE_HTTP_PORT" "$CLAUDE_SOCKS_PORT" "$tunnel"
}
cc-help() {  # [all]
    echo ""
    echo "=== claude-proxy v$CLAUDE_PROXY_VERSION: Claude / Codex through your SSH tunnel ==="
    _cc_help_status
    cat <<'EOF'

  EVERYDAY
    cc                    Claude through the tunnel (starts the tunnel if needed)
    cx                    Codex, the same way
      --safe                keep the app's permission/approval prompts
      --node sg             use node 'sg' in THIS terminal only (others keep theirs)
      -c / -r ...           anything else goes straight to claude / codex
    cc-stop [node]        stop the tunnel (or one node); refuses while sessions use it (--force)

  SOMETHING WRONG?
    proxy-status          what is running, on which ports
    proxy-status --fix    check every part and print the exact fix
    proxy-restart [node]  fresh tunnel; running Claude/Codex reconnect on their own
    cc-manual [node]      print plain ssh + claude/codex commands to run by hand

  NODES, CHROME, SETTINGS
    proxy-nodes           list nodes (--refresh: update the list; use sg: make sg the default)
    chrome-proxy [node]   Chrome through a node, own profile (--profile NAME, --list, --check)
    proxy-config          settings and ports (edit | set KEY VALUE | use-active | killswitch)

  Examples:  cc -c            continue the last Claude session
             cc --node sg     tab 2 on Singapore while tab 1 stays on the default
             cx --safe        Codex with approval prompts
EOF
    if [ "${1:-}" != all ]; then
        echo ""
        echo "  More (maintenance, low-level steps, renamed commands): cc-help all"
        echo ""
        return 0
    fi
    cat <<'EOF'

  MAINTENANCE
    proxy-update          update this profile; your settings are kept (--version X.Y.Z: a given release)
    cc-install [--check]  install / update Node.js, Claude Code and Codex
    proxy-nodes --from jpvpn   fetch the node list privately over SSH

  LOW-LEVEL STEPS (cc / cc-stop already do these; useful in scripts)
    proxy-up [--node sg]  tunnel + proxy env in this shell, without launching an app
    tunnel-start [node]   start only the SSH tunnel      tunnel-stop [node]  stop it
    proxy-on / proxy-off  set / clear proxy env vars in this shell

  TESTING NOTIFICATIONS
    proxy-notify test     show a desktop test alert
    proxy-test prolonged --fast   preview outage warnings (no live changes)

  RENAMED (old names still work for now and print the new one)
    cc-safe, cx-safe   -> cc --safe, cx --safe      cx-stop          -> cc-stop
    proxy-doctor       -> proxy-status --fix         proxy-node sg    -> proxy-nodes use sg
    chrome-profiles    -> chrome-proxy --list        proxy-killswitch -> proxy-config killswitch

  OPTIONS (proxy-config set KEY VALUE)
    TERMINAL_NOTIFICATIONS quiet|verbose|off   quiet (default) hides brief outages
    DESKTOP_NOTIFICATIONS auto|verbose|off     auto (default) pops up only for long outages
    PROXY_MODE managed|shared   shared: use another account's tunnel on these ports
EOF
    echo ""
}

# Print a manual, profile-free way to run everything: the exact ssh tunnel, a
# check, claude/codex with the proxy set, and Chrome. Nothing is started or
# changed. Each command is ONE line with no '#' or indent, so it copies cleanly;
# --copy <block> puts one command on the clipboard instead.
_clipboard_copy() {  # stdin -> the system clipboard
    if command -v pbcopy >/dev/null 2>&1; then pbcopy
    elif command -v clip.exe >/dev/null 2>&1; then clip.exe
    elif [ -n "${WAYLAND_DISPLAY:-}" ] && command -v wl-copy >/dev/null 2>&1; then wl-copy
    elif command -v xclip >/dev/null 2>&1; then xclip -selection clipboard
    elif command -v xsel >/dev/null 2>&1; then xsel --clipboard --input
    else cat >/dev/null; return 1; fi
}
cc-manual() {  # [node] [--copy tunnel|check|claude|codex|chrome]
    (
        local node='' copy='' label http socks np claude_bin codex_bin pinned=$CLAUDE_HTTP_PORT settings='' url
        local name chrome pdir rules bypass found=0 b t c
        while [ $# -gt 0 ]; do
            case "$1" in
                --copy|-c) copy="${2:-}"; shift ;;
                --copy=*) copy="${1#--copy=}" ;;
                *) node=$1 ;;
            esac
            shift
        done
        case "$copy" in ''|tunnel|check|claude|codex|chrome) ;;
            *) echo "usage: cc-manual [node] [--copy tunnel|check|claude|codex|chrome]" >&2; exit 1 ;; esac
        # Bare when safe, else in single quotes (a ' inside becomes '\''): pastes in bash and zsh.
        _q() { case "$1" in *[!A-Za-z0-9_./:@=,+-]*) printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")";; *) printf '%s' "$1";; esac; }
        if [ -n "$node" ]; then _node_ctx "$node" || exit 1; label="node $node"
        else _recovery_adopt >/dev/null 2>&1 || :; label="default node ($CLAUDE_SSH_HOST)"; fi
        http=$CLAUDE_HTTP_PORT socks=$CLAUDE_SOCKS_PORT url="http://127.0.0.1:$CLAUDE_HTTP_PORT"
        np=$(_q "$CLAUDE_NO_PROXY")
        # Claude's settings.json pins the main port and wins over shell variables,
        # so a named node needs its own --settings, exactly like cc --node does.
        [ -z "$node" ] || settings=" --settings $(_q "$(_node_settings_json "$http")")"
        claude_bin=$(_bin_path claude 2>/dev/null); claude_bin=${claude_bin:-claude}
        codex_bin=$(_bin_path codex 2>/dev/null); codex_bin=${codex_bin:-codex}
        # Chrome as chrome-proxy starts it: this node's own data folder and the leak guards.
        name=${node:-$(_node_active_name)}
        pdir=$(_chrome_base_dir); [ -z "$name" ] || pdir="$pdir-$name"
        rules=$(_chrome_direct_rules resolver); bypass=$(_chrome_direct_rules bypass)
        if [ "$_CLAUDE_PROXY_PLATFORM" = macos ]; then
            chrome="open -n -a $(_q "${CLAUDE_CHROME_BIN:-Google Chrome}") --args"
        elif _is_wsl; then
            chrome=${CLAUDE_CHROME_BIN:-'/mnt/c/Program Files/Google/Chrome/Application/chrome.exe'}
            chrome=$(_q "$chrome"); pdir="C:\\${pdir#/mnt/c/}"
        else
            chrome=${CLAUDE_CHROME_BIN:-$(command -v google-chrome || command -v google-chrome-stable || command -v chromium || command -v chromium-browser || echo google-chrome)}
            chrome=$(_q "$chrome")
        fi
        chrome="$chrome --proxy-server=socks5://127.0.0.1:$socks --user-data-dir=$(_q "$pdir") --host-resolver-rules='$rules' --proxy-bypass-list='$bypass' $(_chrome_leak_flags) --no-first-run"
        # name|title|command (command empty: nothing to run)
        {
            if _proxy_shared; then
                printf 'tunnel|Tunnel: shared mode - the account serving this proxy runs it. Nothing to start here.|\n'
            else
                _tunnel_ssh_args || exit 1
                if [ "${CLAUDE_SSH_SOCKS_MODE:-dynamic}" = relay ]; then
                    printf 'tunnel|1) Tunnel - run it in its own terminal and keep it open (Ctrl-C stops it). Port %s = HTTP proxy for Claude/Codex, port %s = SOCKS5 for Chrome, both through the gateway.|ssh' "$http" "$socks"
                else
                printf 'tunnel|1) Tunnel - run it in its own terminal and keep it open (Ctrl-C stops it). -L %s = HTTP proxy for Claude/Codex, -D %s = SOCKS5 for Chrome.|ssh' "$http" "$socks"
                fi
                printf ' %s' "$(for a in "${_CP_SSH_ARGS[@]}"; do printf '%s\n' "$(_q "$a")"; done | tr '\n' ' ' | sed 's/ $//')"; echo
            fi
            printf "check|2) Check - prints a number such as 404 or 200 (000 means the tunnel is not up).|curl -sS -o /dev/null -w '%%{http_code}\\\\n' -x %s https://api.anthropic.com\n" "$url"
            printf 'claude|3) Claude - in another terminal. Add --dangerously-skip-permissions to skip the prompts, as cc does.|HTTPS_PROXY=%s HTTP_PROXY=%s NO_PROXY=%s %s%s\n' "$url" "$url" "$np" "$(_q "$claude_bin")" "$settings"
            printf 'codex|4) Codex - in another terminal. Add --dangerously-bypass-approvals-and-sandbox to skip the prompts, as cx does.|HTTPS_PROXY=%s HTTP_PROXY=%s NO_PROXY=%s %s\n' "$url" "$url" "$np" "$(_q "$codex_bin")"
            printf 'chrome|5) Chrome (optional) - a separate Chrome through the SOCKS5 proxy, with the leak guards of chrome-proxy.|%s\n' "$chrome"
        } > "${TMPDIR:-/tmp}/cc-manual.$$"
        if [ -n "$copy" ]; then
            while IFS='|' read -r b t c; do
                [ "$b" = "$copy" ] || continue
                found=1
                if [ -z "$c" ]; then echo "$t"; exit 0; fi
                if printf '%s' "$c" | _clipboard_copy; then echo "[OK] Copied the $b command to the clipboard - paste it into a terminal."
                else echo "[Info] No clipboard tool here (pbcopy, clip.exe, wl-copy, xclip or xsel). The command:"; printf '%s\n' "$c"; fi
            done < "${TMPDIR:-/tmp}/cc-manual.$$"
            rm -f "${TMPDIR:-/tmp}/cc-manual.$$"
            exit 0
        fi
        echo ""
        echo "=== Manual fallback for $label ==="
        echo "Nothing was run. Each command below is one line: copy it whole, or let cc-manual copy it:"
        echo "  cc-manual ${node:+$node }--copy tunnel   (also: check, claude, codex, chrome)"
        while IFS='|' read -r b t c; do
            echo ""
            echo "$t"
            [ -z "$c" ] || printf '%s\n' "$c"
        done < "${TMPDIR:-/tmp}/cc-manual.$$"
        rm -f "${TMPDIR:-/tmp}/cc-manual.$$"
        echo ""
        if _killswitch_on; then
            echo "Kill switch: Claude's settings.json is pinned to HTTP :$pinned, so without a tunnel Claude fails closed instead of going direct (proxy-config killswitch)."
        else
            echo "Kill switch is OFF: plain claude/codex without these variables go direct."
        fi
        echo ""
    )
}

# Kill switch: make sure Claude's settings point at the tunnel (also protects IDE
# launches that never run cc). Writes only when missing or wrong; silent otherwise.
_recovery_adopt >/dev/null 2>&1 || :
{ _killswitch_ensure_pin 2>/dev/null; } >&2

# One line when a new shell loads this file. Silence it with
# CLAUDE_PROXY_BANNER=0 in ~/.claude-proxy.conf.
if [ "${CLAUDE_PROXY_BANNER:-1}" = "1" ] && [ "${_CLAUDE_PROXY_QUIET:-0}" != "1" ]; then
    _bn=$(_node_active_name)
    echo "claude-proxy v$CLAUDE_PROXY_VERSION ready (node: ${_bn:+$_bn / }$CLAUDE_SSH_HOST) - 'cc' launches Claude, 'cc-help' lists all commands"
    unset _bn
fi
