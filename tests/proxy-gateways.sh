#!/usr/bin/env bash
# Gateway nodes (2.14): a per-user registry of routes behind an existing ssh
# alias. A gateway forwards local HTTP and local SOCKS to two listeners on the
# server (two -L, never -D); several gateways can share one alias; ordinary
# nodes keep ssh -D.
set -eu
repo=$(cd "$(dirname "$0")/.." && pwd)
src="${PROXY_RECOVERY_SOURCE:-$repo/scripts/claude-proxy.sh}"
fn() { local f; for f in "$@"; do eval "$(sed -n '/^'"$f"'() [{(]/,/^[})]$/p' "$src")"; done; }
assert() { if ! "$@"; then echo "FAIL: $*" >&2; exit 1; fi; }
refuse() {  # <text the message must contain> <command...>: fails, says why, changes nothing
    local want="$1" out before after; shift
    before=$(cat "$CLAUDE_PROXY_GATEWAYS" "$CLAUDE_PROXY_LOCAL_NODES" 2>/dev/null || :)
    if out=$("$@" 2>&1); then echo "FAIL: accepted: $*" >&2; exit 1; fi
    case "$out" in *"$want"*) ;; *) echo "FAIL: '$*' said: $out (wanted: $want)" >&2; exit 1;; esac
    after=$(cat "$CLAUDE_PROXY_GATEWAYS" "$CLAUDE_PROXY_LOCAL_NODES" 2>/dev/null || :)
    assert test "$before" = "$after"
}
scratch=$(mktemp -d); trap 'rm -rf "$scratch"' EXIT
export HOME="$scratch/home" XDG_STATE_HOME="$scratch/state" CLAUDE_PROXY_CONF="$scratch/proxy.conf"   # absent: built-in defaults
mkdir -p "$HOME/.ssh" "$scratch/bin"
printf 'Host usvpn\n    HostName us.example.com\n    User alice\nHost jpvpn sgvpn\n    HostName jp.example.com\nHost devbox\n    HostName dev.example.com\n' > "$HOME/.ssh/config"
cp "$HOME/.ssh/config" "$scratch/ssh-config.before"
# Registration must not run ssh at all: any call is recorded.
printf '#!/bin/sh\necho "$@" >> "%s"\n' "$scratch/ssh.calls" > "$scratch/bin/ssh"; chmod +x "$scratch/bin/ssh"
PATH="$scratch/bin:$PATH"
eval "$(sed -n '/^# BEGIN PROXY RECOVERY$/,/^# END PROXY RECOVERY$/p' "$src")"
fn _ssh_dest_args _tunnel_ssh_args _nodes_catalogue_tsv _nodes_tsv _node_lookup _node_active_name _node_provisioned \
   _node_local_slot _node_slot _node_ctx _ssh_config_has_alias _node_ensure_alias _node_field_ok _conf_port_valid \
   _gateway_record_check _gateways_tsv _gateway_in_use _proxy_gateway proxy-nodes _ssh_cmd_is_tunnel \
   _node_line_is_gateway _gateway_name_reserved
cat > "$scratch/nodes.json" <<'EOF'
{ "nodes": [
{ "name": "jp", "alias": "jpvpn", "host": "jp.example.com", "user": "", "ssh_port": 22, "proxy_port": 8888, "region": "Japan", "note": "", "hostkey": "", "slot": 0 },
{ "name": "sg", "alias": "sgvpn", "host": "sg.example.com", "user": "", "ssh_port": 2222, "proxy_port": 8899, "region": "Singapore", "note": "", "hostkey": "", "slot": 1 },
{ "name": "us", "alias": "usvpn", "host": "us.example.com", "user": "", "ssh_port": 22, "proxy_port": 8888, "region": "US", "note": "", "hostkey": "", "slot": 2 }
] }
EOF
cp "$scratch/nodes.json" "$scratch/nodes.before"
CLAUDE_PROXY_NODES="$scratch/nodes.json" CLAUDE_PROXY_LOCAL_NODES="$scratch/local-nodes" CLAUDE_PROXY_GATEWAYS="$scratch/gateways"
CLAUDE_SSH_HOST=jpvpn CLAUDE_SSH_USER=alice CLAUDE_SSH_KEY=/k CLAUDE_SSH_PORT=22
CLAUDE_HTTP_PORT=8080 CLAUDE_SOCKS_PORT=1080 CLAUDE_REMOTE_PROXY_PORT=8888
CLAUDE_SSH_SOCKS_MODE=dynamic CLAUDE_REMOTE_SOCKS_PORT=0
CLAUDE_NODE_HTTP_BASE=8180 CLAUDE_NODE_SOCKS_BASE=1180 CLAUDE_NODE_PORTS=''
# The registry commands run under the shared operation lock; here the caller holds it.
_proxy_operation_owned() { return 0; }
tab=$(printf '\t')

# 1) Registration writes the registry and nothing else.
assert proxy-nodes gateway add iproyal-us usvpn 13128 13129
assert proxy-nodes gateway add iproyal-jp usvpn 13138 13139
assert test "$(cat "$CLAUDE_PROXY_GATEWAYS")" = "# claude-proxy gateways v1
iproyal-us${tab}usvpn${tab}13128${tab}13129
iproyal-jp${tab}usvpn${tab}13138${tab}13139"
assert test "$(proxy-nodes gateway list)" = "iproyal-us${tab}usvpn${tab}13128${tab}13129
iproyal-jp${tab}usvpn${tab}13138${tab}13139"
assert cmp -s "$HOME/.ssh/config" "$scratch/ssh-config.before"
assert cmp -s "$scratch/nodes.json" "$scratch/nodes.before"
assert test ! -e "$scratch/ssh.calls"
echo 'PASS: gateway add writes the registry only: no ssh call, ssh config and node list unchanged'

# 2) Unsafe or ambiguous registrations are refused and change nothing.
refuse 'name'            proxy-nodes gateway add 'bad/name' usvpn 13148 13149
refuse 'name'            proxy-nodes gateway add -x usvpn 13148 13149
refuse 'name'            proxy-nodes gateway add 'iproyal us' usvpn 13148 13149
refuse 'name'            proxy-nodes gateway add 'ipröyal' usvpn 13148 13149
refuse 'ssh alias'       proxy-nodes gateway add iproyal-x 'us vpn' 13148 13149
refuse '~/.ssh/config'   proxy-nodes gateway add iproyal-x nowhere 13148 13149
refuse 'ports'           proxy-nodes gateway add iproyal-x usvpn 0 13149
refuse 'ports'           proxy-nodes gateway add iproyal-x usvpn 13148 65536
refuse 'ports'           proxy-nodes gateway add iproyal-x usvpn 013148 13149
refuse 'ports'           proxy-nodes gateway add iproyal-x usvpn 13148 socks
refuse 'ports'           proxy-nodes gateway add iproyal-x usvpn 13148 13148
refuse 'conflicts'       proxy-nodes gateway add main usvpn 13148 13149
refuse 'conflicts'       proxy-nodes gateway add usvpn usvpn 13148 13149
refuse 'conflicts'       proxy-nodes gateway add devbox usvpn 13148 13149     # an ssh alias
refuse 'conflicts'       proxy-nodes gateway add sgvpn usvpn 13148 13149      # second name on a Host line
refuse 'conflicts'       proxy-nodes gateway add sg usvpn 13148 13149         # a node of the list
refuse 'conflicts'       proxy-nodes gateway add SG usvpn 13148 13149         # slot directories may be case-insensitive
refuse 'already'         proxy-nodes gateway add iproyal-us usvpn 13148 13149
refuse 'already'         proxy-nodes gateway add IPRoyal-US usvpn 13148 13149
refuse 'already'         proxy-nodes gateway add iproyal-copy usvpn 13128 13129   # the same route under a second name
refuse 'usage'           proxy-nodes gateway add iproyal-x usvpn 13148
refuse 'usage'           proxy-nodes gateway
refuse 'usage'           proxy-nodes gateway rename iproyal-us other
refuse 'Unknown gateway' proxy-nodes gateway remove nothing-here
echo 'PASS: invalid names, aliases, ports, collisions and duplicates are refused; the registry is unchanged'

# 3) Gateways are nodes of their own: found by name only, each on its own slot and ports.
assert test "$(_nodes_catalogue_tsv | wc -l | tr -d ' ')" = 3
assert test "$(_nodes_tsv | wc -l | tr -d ' ')" = 5
assert test "$(_node_lookup usvpn | cut -d'|' -f2)" = us           # the alias still means the ordinary node
assert test -z "$(_node_lookup usvpn 2>&1 >/dev/null)"
assert test "$(_node_lookup iproyal-us | cut -d'|' -f2,3,7,11,12)" = 'iproyal-us|usvpn|13128|relay|13129'
assert test "$(_node_slot iproyal-us)" = node-iproyal-us
assert test "$(_node_slot iproyal-jp)" = node-iproyal-jp
ctx() { ( _node_ctx "$1" || exit 1; echo "$CLAUDE_SSH_HOST|$CLAUDE_SSH_USER|$CLAUDE_SSH_KEY|$CLAUDE_HTTP_PORT|$CLAUDE_SOCKS_PORT|$CLAUDE_REMOTE_PROXY_PORT|$CLAUDE_SSH_SOCKS_MODE|$CLAUDE_REMOTE_SOCKS_PORT" ); }
assert test "$(ctx iproyal-us)" = 'usvpn|||8280|1280|13128|relay|13129'
assert test "$(ctx iproyal-jp)" = 'usvpn|||8281|1281|13138|relay|13139'
assert test "$(ctx iproyal-us)" = 'usvpn|||8280|1280|13128|relay|13129'      # stable on the next call
assert test "$(ctx us)" = 'usvpn|||8182|1182|8888|dynamic|0'                 # same alias, ordinary node: ssh -D as before
assert test "$(ctx sg)" = 'sgvpn|||8181|1181|8899|dynamic|0'
assert test "$(ctx devbox)" = 'devbox|||8282|1282|8888|dynamic|0'            # a plain alias is ordinary too
assert test "$CLAUDE_SSH_HOST|$CLAUDE_HTTP_PORT|$CLAUDE_SSH_SOCKS_MODE|$CLAUDE_REMOTE_SOCKS_PORT" = 'jpvpn|8080|dynamic|0'
CLAUDE_NODE_PORTS='iproyal-us 9500 9501'
assert test "$(ctx iproyal-us)" = 'usvpn|||9500|9501|13128|relay|13129'
CLAUDE_NODE_PORTS=''
# With a gateway as the default route, a plain alias must not inherit the gateway's ports or mode.
got=$( CLAUDE_SSH_HOST=usvpn CLAUDE_REMOTE_PROXY_PORT=13128 CLAUDE_SSH_SOCKS_MODE=relay CLAUDE_REMOTE_SOCKS_PORT=13129; ctx devbox )
assert test "$got" = 'devbox|||8282|1282|8888|dynamic|0'
got=$( CLAUDE_SSH_HOST=usvpn CLAUDE_REMOTE_PROXY_PORT=13138 CLAUDE_SSH_SOCKS_MODE=relay CLAUDE_REMOTE_SOCKS_PORT=13139; _node_active_name )
assert test "$got" = iproyal-jp
assert test "$( CLAUDE_SSH_HOST=usvpn; _node_active_name )" = us
echo 'PASS: two gateways on one alias have their own names, slots and ports; ordinary nodes are unchanged'

# 4) A gateway whose planned local ports are taken is refused before anything is saved.
CLAUDE_NODE_PORTS='manual 8283 1283'
refuse 'conflicts' proxy-nodes gateway add iproyal-x usvpn 13148 13149
CLAUDE_NODE_PORTS=''
# A gateway needs its alias: it is never created from the registry.
printf 'Host jpvpn sgvpn\n    HostName jp.example.com\n' > "$HOME/.ssh/config"
if out=$(ctx iproyal-us 2>&1); then echo 'FAIL: a gateway without its ssh alias got a context' >&2; exit 1; fi
case "$out" in *"usvpn"*'~/.ssh/config'*) ;; *) echo "FAIL: missing alias message: $out" >&2; exit 1;; esac
assert test "$(cat "$HOME/.ssh/config")" = 'Host jpvpn sgvpn
    HostName jp.example.com'
cp "$scratch/ssh-config.before" "$HOME/.ssh/config"
echo 'PASS: local port conflicts are refused at registration; a missing alias is reported, not created'

# 5) The ssh command: -L and -D for an ordinary node, two -L and no -D for a gateway.
args() { ( if [ -n "${1:-}" ]; then _node_ctx "$1" || exit 1; fi; _tunnel_ssh_args || exit 1; printf '%s ' "${_CP_SSH_ARGS[@]}" ); }
case "$(args)" in *' -L 8080:127.0.0.1:8888 -D 1080 '*' alice@jpvpn ') ;; *) echo "FAIL: default argv: $(args)" >&2; exit 1;; esac
case "$(args sg)" in *' -L 8181:127.0.0.1:8899 -D 1181 '*' sgvpn ') ;; *) echo "FAIL: node argv: $(args sg)" >&2; exit 1;; esac
got=$(args iproyal-us)
case "$got" in *' -L 127.0.0.1:8280:127.0.0.1:13128 -L 127.0.0.1:1280:127.0.0.1:13129 '*' usvpn ') ;; *) echo "FAIL: gateway argv: $got" >&2; exit 1;; esac
case "$got" in *' -D '*) echo "FAIL: gateway argv has -D: $got" >&2; exit 1;; esac
got=$(args iproyal-jp)
case "$got" in *' -L 127.0.0.1:8281:127.0.0.1:13138 -L 127.0.0.1:1281:127.0.0.1:13139 '*' usvpn ') ;; *) echo "FAIL: second gateway argv: $got" >&2; exit 1;; esac
badroute() {  # <mode> <remote socks> [host] [remote http]: no ssh command, and never a -D one
    local out
    if out=$( CLAUDE_SSH_SOCKS_MODE=$1 CLAUDE_REMOTE_SOCKS_PORT=$2 CLAUDE_SSH_HOST=${3:-usvpn} CLAUDE_SSH_USER='' CLAUDE_SSH_KEY='' CLAUDE_REMOTE_PROXY_PORT=${4:-13128}
              _tunnel_ssh_args 2>"$scratch/err"; rc=$?; printf '%s ' ${_CP_SSH_ARGS[@]+"${_CP_SSH_ARGS[@]}"}; exit $rc ); then
        echo "FAIL: route accepted: $*" >&2; exit 1
    fi
    assert test -z "${out// /}"
    assert test -s "$scratch/err"
}
badroute relay 0
badroute relay ''
badroute relay 13128            # the same port as HTTP
badroute relay 99999
badroute relay 13129 'alice@us.example.com'
badroute relay 13129 '-oProxyCommand=x'
badroute socks5 13129
badroute dynamic 13129          # a remote SOCKS port without relay mode is a damaged setting
badroute invalid 0
echo 'PASS: ordinary nodes get -L and -D, gateways two -L; a damaged route yields no ssh command'

# 6) The owner record carries the route; an old record is ssh -D; a damaged one is refused.
_recovery_owner_pid() { echo 1; }                       # the record's owner counts as live
dir="$scratch/state/rec"; mkdir -p "$dir"
( _node_ctx iproyal-us; _recovery_record_write "$dir" )
assert test "$(_recovery_record_get "$dir" mode)|$(_recovery_record_get "$dir" rsocks)" = 'relay|13129'
adopted() { ( "$@"; _recovery_adopt "$dir" || exit 1; echo "$CLAUDE_SSH_HOST|$CLAUDE_HTTP_PORT|$CLAUDE_SOCKS_PORT|$CLAUDE_REMOTE_PROXY_PORT|$CLAUDE_SSH_SOCKS_MODE|$CLAUDE_REMOTE_SOCKS_PORT" ); }
assert test "$(adopted :)" = 'usvpn|8280|1280|13128|relay|13129'
# A record written before 2.14 has no route lines. It is a -D tunnel even when this shell's default is a gateway.
relay_default() { CLAUDE_SSH_HOST=usvpn CLAUDE_REMOTE_PROXY_PORT=13128 CLAUDE_SSH_SOCKS_MODE=relay CLAUDE_REMOTE_SOCKS_PORT=13129; }
printf 'host=sgvpn\nuser=\nport=22\nkey=\nhttp=8181\nsocks=1181\nremote=8899\n' > "$dir/tunnel.rec"
assert test "$(adopted relay_default)" = 'sgvpn|8181|1181|8899|dynamic|0'
for bad in 'mode=relay' 'mode=relay\nrsocks=0' 'mode=relay\nrsocks=13128' 'mode=relay\nrsocks=x; touch NOT-RUN' 'mode=socks5\nrsocks=13129' 'rsocks=13129' 'mode=dynamic\nrsocks=13129'; do
    printf 'host=usvpn\nuser=\nport=22\nkey=\nhttp=8280\nsocks=1280\nremote=13128\n'"$bad"'\n' > "$dir/tunnel.rec"
    if out=$( _recovery_adopt "$dir" >/dev/null 2>&1 || :; _tunnel_ssh_args 2>/dev/null; rc=$?; printf '%s ' ${_CP_SSH_ARGS[@]+"${_CP_SSH_ARGS[@]}"}; exit $rc ); then
        echo "FAIL: damaged record gave an ssh command: $bad -> $out" >&2; exit 1
    fi
    assert test -z "${out// /}"
done
# An adopted gateway route restarts as the same route, on the same ports.
( _node_ctx iproyal-jp; _recovery_record_write "$dir" )
got=$( relay_default; _recovery_adopt "$dir"; _tunnel_ssh_args; printf '%s ' "${_CP_SSH_ARGS[@]}" )
case "$got" in *' -L 127.0.0.1:8281:127.0.0.1:13138 -L 127.0.0.1:1281:127.0.0.1:13139 '*' usvpn ') ;; *) echo "FAIL: restart argv: $got" >&2; exit 1;; esac
echo 'PASS: the route survives the owner record; an old record stays ssh -D; a damaged record gives no tunnel'

# 7) Which ssh is this route's tunnel: both forwards must match, and never a -D.
us='ssh -N -C -L 127.0.0.1:8280:127.0.0.1:13128 -L 127.0.0.1:1280:127.0.0.1:13129 -o ServerAliveInterval=15 usvpn'
ours() { ( _node_ctx "$1" >/dev/null 2>&1 || :; _ssh_cmd_is_tunnel "$2" ); }
assert ours iproyal-us "$us"
assert ours sg 'ssh -N -C -L 8181:127.0.0.1:8899 -D 1181 -o ServerAliveInterval=15 sgvpn'
if ours iproyal-us 'ssh -N -C -L 8280:127.0.0.1:13128 -D 1280 usvpn'; then echo 'FAIL: a -D ssh passed as the gateway tunnel' >&2; exit 1; fi
if ours iproyal-us 'ssh -N -C -L 127.0.0.1:8280:127.0.0.1:13138 -L 127.0.0.1:1280:127.0.0.1:13139 usvpn'; then echo 'FAIL: the other route passed as this one' >&2; exit 1; fi
if ours iproyal-us "${us% usvpn} -D 9999 usvpn"; then echo 'FAIL: an extra -D passed' >&2; exit 1; fi
if ours iproyal-us "${us% usvpn} jpvpn"; then echo 'FAIL: another server passed' >&2; exit 1; fi
if ours sg "$us"; then echo 'FAIL: a gateway ssh passed as an ordinary tunnel' >&2; exit 1; fi
echo 'PASS: a tunnel is recognised by both forwards and its server; -D never counts for a gateway'

# 8) Removal: not while it is the default route or its tunnel runs.
_recovery_owner_pid() { [ "${1##*/}" = node-iproyal-jp ]; }
refuse 'running' proxy-nodes gateway remove iproyal-jp
_recovery_owner_pid() { return 1; }
printf 'CLAUDE_SSH_HOST=usvpn\nCLAUDE_REMOTE_PROXY_PORT=13128\nCLAUDE_SSH_SOCKS_MODE=relay\nCLAUDE_REMOTE_SOCKS_PORT=13129\n' > "$CLAUDE_PROXY_CONF"
refuse 'default' proxy-nodes gateway remove iproyal-us
rm -f "$CLAUDE_PROXY_CONF"
assert proxy-nodes gateway remove iproyal-us
assert test "$(proxy-nodes gateway list)" = "iproyal-jp${tab}usvpn${tab}13138${tab}13139"
if out=$(_node_slot iproyal-us 2>&1); then echo 'FAIL: a removed gateway is still a node' >&2; exit 1; fi
assert test "$(ctx iproyal-jp)" = 'usvpn|||8281|1281|13138|relay|13139'      # the other route keeps its ports
echo 'PASS: a gateway is removed only when idle and not the default; the other route is untouched'

# 9) A registry edited by hand: errors name the line; no gateway is usable; ordinary nodes still are.
damaged() {  # <text the message must contain> <registry body>
    printf '# claude-proxy gateways v1\n\n  # a comment\n%b\n' "$2" > "$CLAUDE_PROXY_GATEWAYS"
    local out
    if out=$(proxy-nodes gateway list 2>&1); then echo "FAIL: damaged registry listed: $2" >&2; exit 1; fi
    case "$out" in *"$1"*) ;; *) echo "FAIL: damaged registry said: $out (wanted: $1)" >&2; exit 1;; esac
    case "$out" in *"$CLAUDE_PROXY_GATEWAYS"*) ;; *) echo "FAIL: the message does not name the file: $out" >&2; exit 1;; esac
    if out=$(_node_slot iproyal-jp 2>&1); then echo "FAIL: a gateway of a damaged registry is usable: $2" >&2; exit 1; fi
    case "$out" in *"$CLAUDE_PROXY_GATEWAYS"*) ;; *) echo "FAIL: the node error does not name the registry: $out" >&2; exit 1;; esac
    assert test "$(_node_slot sg)" = node-sg
    assert test "$(_nodes_tsv | wc -l | tr -d ' ')" = 3
}
damaged 'line 4' 'iproyal-jp\tusvpn\t13138'
damaged 'line 4' 'iproyal-jp usvpn 13138 13139'
damaged 'line 5' 'iproyal-jp\tusvpn\t13138\t13139\niproyal-jp\tusvpn\t13148\t13149'
damaged 'line 5' 'iproyal-jp\tusvpn\t13138\t13139\nIPROYAL-JP\tusvpn\t13148\t13149'
damaged 'line 5' 'iproyal-jp\tusvpn\t13138\t13139\nother\tusvpn\t13138\t13139'
damaged 'line 4' 'iproyal-jp\tusvpn\t13138\t13138'
damaged 'line 4' 'iproyal-jp\tusvpn\t13138\t$(touch NOT-RUN)'
damaged 'line 4' 'sg\tusvpn\t13138\t13139'
damaged 'line 5' 'iproyal-us\tusvpn\t13128\t13129\niproyal-jp\tusvpn\t13138\t13139\textra'
printf '# claude-proxy gateways v1\n\n  # a comment\niproyal-jp\tusvpn\t13138\t13139\n' > "$CLAUDE_PROXY_GATEWAYS"
assert test "$(proxy-nodes gateway list)" = "iproyal-jp${tab}usvpn${tab}13138${tab}13139"
assert test ! -e "$scratch/ssh.calls"
assert test ! -e NOT-RUN
echo 'PASS: a damaged registry is reported with its line and disables gateways only; nothing in it is executed'

# 10) Another ssh on a gateway's local ports is a foreign program: not the tunnel, never replaced.
fn _is_ssh_name _count _tunnel_health _ssh_listeners _relay_pid_ours
cp "$scratch/ssh-config.before" "$HOME/.ssh/config"
printf '# claude-proxy gateways v1\niproyal-us\tusvpn\t13128\t13129\niproyal-jp\tusvpn\t13138\t13139\n' > "$CLAUDE_PROXY_GATEWAYS"
_proc_name() { echo ssh; }
_pid_listen_ports() { printf '%s\n' 8280 1280; }
_listeners() { case "$1" in 8280|1280) echo "$listener";; esac; }
_port_bound() { return 1; }
ps() {  # the command line of a PID: ps -ww -p <pid> -o command= (without -ww, ps cuts it at COLUMNS)
    [ "$1" = -ww ] || return 1
    case "$3" in
        501) echo 'ssh -N -C -L 127.0.0.1:8280:127.0.0.1:13128 -L 127.0.0.1:1280:127.0.0.1:13129 -o ServerAliveInterval=15 usvpn' ;;
        502) echo 'ssh -N -C -L 8280:127.0.0.1:8888 -D 1280 -o ServerAliveInterval=15 usvpn' ;;
    esac
}
health() { ( _node_ctx "$1" >/dev/null || exit 1; _tunnel_health ); }
listener=501
assert test "$(health iproyal-us)" = 'ok 501 ssh 8280'
assert test "$( _node_ctx iproyal-us; _ssh_listeners 1280 )" = 501
listener=502
assert test "$(health iproyal-us)" = 'foreign 502 ssh'
assert test -z "$( _node_ctx iproyal-us; _ssh_listeners 1280 )"
# For an ordinary node on those ports, any ssh is the tunnel, as before 2.14.
got=$( CLAUDE_HTTP_PORT=8280 CLAUDE_SOCKS_PORT=1280; _tunnel_health )
assert test "$got" = 'ok 502 ssh 8280'
kill() { echo "$*" >> "$scratch/kills"; }
if out=$( _node_ctx iproyal-us; _recovery_migrate_node 2>&1 ); then echo 'FAIL: a foreign ssh on a gateway port was accepted for replacement' >&2; exit 1; fi
case "$out" in *'PID 502'*'port 8280'*) ;; *) echo "FAIL: foreign ssh message: $out" >&2; exit 1;; esac
assert test ! -e "$scratch/kills"
unset -f kill ps
echo 'PASS: on a gateway route an ssh with other forwards is foreign: reported, never adopted or killed'

# 11) The owner starts ssh with the route's own forwards, and none at all for a damaged route.
export CLAUDE_TUNNEL_LOG="$scratch/tunnel.log" CLAUDE_DESKTOP_NOTIFICATIONS=off
CLAUDE_WATCHDOG_INTERVAL=0 CLAUDE_WATCHDOG_FAILS=2 CLAUDE_WATCHDOG_NOTICE_AFTER=60
CLAUDE_WATCHDOG_MAX_BACKOFF=30 CLAUDE_WATCHDOG_STARTUP_GRACE=0
eval "$(sed -n '/^# BEGIN PROXY RECOVERY$/,/^# END PROXY RECOVERY$/p' "$src")"   # the real owner functions again
_listeners() { :; }; _port_bound() { return 1; }; _wd_sleep() { :; }
_recovery_now() { local t; read -r t < "$scratch/clock"; echo "$t"; echo $((t+5)) > "$scratch/clock"; }
_recovery_probe() { touch "$wdir/stopped"; echo 'healthy|0|200|404|healthy'; }
_recovery_desktop_backend() { echo off; }
ssh() { printf '%s\n' "$*" >> "$scratch/ssh.argv"; exec sleep 100; }
wdir="$scratch/owner-us"; mkdir "$wdir"; echo 0 > "$scratch/clock"
( _node_ctx iproyal-us; _recovery_worker "$wdir" ) > "$scratch/owner.log" 2>&1
got=$(cat "$scratch/ssh.argv")
case " $got " in *' -o BatchMode=yes '*' -L 127.0.0.1:8280:127.0.0.1:13128 -L 127.0.0.1:1280:127.0.0.1:13129 '*' usvpn ') ;; *) echo "FAIL: owner ssh argv: $got" >&2; exit 1;; esac
case " $got " in *' -D '*) echo "FAIL: the owner started a gateway with -D: $got" >&2; exit 1;; esac
rm -f "$scratch/ssh.argv"
wdir="$scratch/owner-bad"; mkdir "$wdir"; echo 0 > "$scratch/clock"
( CLAUDE_SSH_HOST=usvpn CLAUDE_REMOTE_PROXY_PORT=13128 CLAUDE_SSH_SOCKS_MODE=invalid CLAUDE_REMOTE_SOCKS_PORT=0
  _recovery_worker "$wdir" ) > "$scratch/owner-bad.log" 2>&1 || :
assert test ! -e "$scratch/ssh.argv"
assert grep -q 'SSH_SOCKS_MODE' "$scratch/owner-bad.log"
assert test ! -e "$wdir/lock/owner"
unset -f ssh
echo 'PASS: the owner runs ssh with the gateway forwards; a damaged route starts no ssh and leaves no owner'

# 12) Starting a tunnel by hand refuses a damaged route before it touches anything.
fn tunnel-start
_recovery_owner_pid() { return 1; }
_proxy_operation_owned() { return 0; }   # the real one came back with the owner functions
if out=$( CLAUDE_SSH_SOCKS_MODE=relay CLAUDE_REMOTE_SOCKS_PORT=0 CLAUDE_TUNNEL_WATCHDOG=0; tunnel-start 2>&1 ); then
    echo 'FAIL: tunnel-start accepted a relay route without a SOCKS port' >&2; exit 1
fi
case "$out" in *'gateway route needs'*) ;; *) echo "FAIL: tunnel-start said: $out" >&2; exit 1;; esac
assert test ! -e "$scratch/ssh.calls"
echo 'PASS: tunnel-start refuses a damaged route with the reason'

# 13) Settings: the route is saved as a whole and never set half by hand.
fn proxy-config _conf_set _conf_write_line _recovery_adopt _recovery_record_get _socks_route_check
_conf_after_save() { :; }
eval "$(sed -n '/^_CLAUDE_CONF_KEYS=/p' "$src")"
: > "$CLAUDE_PROXY_CONF"
for kv in 'SSH_SOCKS_MODE relay' 'SSH_SOCKS_MODE dynamic' 'REMOTE_SOCKS_PORT 13129' 'CLAUDE_REMOTE_SOCKS_PORT 0'; do
    if out=$(proxy-config set $kv 2>&1); then echo "FAIL: proxy-config set $kv was accepted" >&2; exit 1; fi
    case "$out" in *'proxy-nodes use'*) ;; *) echo "FAIL: proxy-config set $kv said: $out" >&2; exit 1;; esac
done
assert test ! -s "$CLAUDE_PROXY_CONF"
# use-active keeps the running default route, gateway included.
_recovery_owner_pid() { echo 1; }
main="$(_recovery_root)/main"; mkdir -p "$main"
( CLAUDE_SSH_HOST=usvpn CLAUDE_SSH_USER='' CLAUDE_SSH_KEY='' CLAUDE_HTTP_PORT=8080 CLAUDE_SOCKS_PORT=1080
  CLAUDE_REMOTE_PROXY_PORT=13138 CLAUDE_SSH_SOCKS_MODE=relay CLAUDE_REMOTE_SOCKS_PORT=13139; _recovery_record_write "$main" )
( proxy-config use-active )
saved=$( . "$CLAUDE_PROXY_CONF"; echo "$CLAUDE_SSH_HOST|$CLAUDE_REMOTE_PROXY_PORT|$CLAUDE_SSH_SOCKS_MODE|$CLAUDE_REMOTE_SOCKS_PORT|$CLAUDE_HTTP_PORT|$CLAUDE_SOCKS_PORT" )
assert test "$saved" = 'usvpn|13138|relay|13139|8080|1080'
# ... and an ordinary running tunnel clears a saved gateway route instead of mixing the two.
( CLAUDE_SSH_HOST=jpvpn CLAUDE_REMOTE_PROXY_PORT=8888 CLAUDE_SSH_SOCKS_MODE=dynamic CLAUDE_REMOTE_SOCKS_PORT=0; _recovery_record_write "$main" )
( _CLAUDE_SAVED_SSH_SOCKS_MODE=relay; proxy-config use-active )   # as a profile loaded with the saved gateway route has it
saved=$( . "$CLAUDE_PROXY_CONF"; echo "$CLAUDE_SSH_HOST|$CLAUDE_REMOTE_PROXY_PORT|$CLAUDE_SSH_SOCKS_MODE|$CLAUDE_REMOTE_SOCKS_PORT" )
assert test "$saved" = 'jpvpn|8888|dynamic|0'
rm -f "$CLAUDE_PROXY_CONF"
echo 'PASS: SSH_SOCKS_MODE and REMOTE_SOCKS_PORT are not set by hand; use-active saves the running route whole'

# 14) What the user sees: a gateway shows its server ports, and diagnosis runs nothing on the server.
fn _node_status_lines _node_tunnels_running _node_socks_port _doctor_vm_check _conf_active_ports _conf_active_ssh_port
_recovery_sessions() { echo 2; }
_recovery_owned_dirs() { printf '%s\n' "$(_recovery_root)/node-iproyal-us"; }
ndir="$(_recovery_root)/node-iproyal-us"; mkdir -p "$ndir"
( _node_ctx iproyal-us; _recovery_record_write "$ndir" )
_recovery_owner_pid() { [ "${1##*/}" = node-iproyal-us ] && echo 1; }
out=$(_node_status_lines)
case "$out" in *'iproyal-us  usvpn  HTTP 127.0.0.1:8280  SOCKS 127.0.0.1:1280  gateway (server ports 13128/13129)'*) ;; *) echo "FAIL: status line: $out" >&2; exit 1;; esac
out=$(_conf_active_ports)
case "$out" in *'iproyal-us'*'13128/13129'*) ;; *) echo "FAIL: active ports: $out" >&2; exit 1;; esac
rm -f "$scratch/ssh.calls"
out=$( _node_ctx iproyal-us; _doctor_vm_check )
assert test ! -e "$scratch/ssh.calls"       # a forwarding-only account cannot run commands, and none is tried
case "$out" in *'gateway'*'13128'*) ;; *) echo "FAIL: gateway diagnosis: $out" >&2; exit 1;; esac
echo 'PASS: status shows a gateway with its server ports; its diagnosis makes no extra ssh connection'

# 15) A gateway name is never used as a plain ssh alias, also when the registry is damaged:
#     as an alias it would be an ssh -D tunnel on the gateway's own local ports.
_recovery_owner_pid() { return 1; }
printf 'Host iproyal-us\n    HostName us.example.com\n' >> "$HOME/.ssh/config"      # the registry now fails: the name is an alias too
nogw() {  # <node>: no slot, no context, no ssh command
    local out
    if out=$(_node_slot "$1" 2>&1); then echo "FAIL: '$1' got slot $out" >&2; exit 1; fi
    case "$out" in *"$CLAUDE_PROXY_GATEWAYS"*) ;; *) echo "FAIL: '$1' was refused without naming the registry: $out" >&2; exit 1;; esac
    if out=$(args "$1" 2>/dev/null); then echo "FAIL: '$1' got an ssh command: $out" >&2; exit 1; fi
}
nogw iproyal-us
nogw iproyal-jp           # the whole registry is off, and its names stay reserved
assert test "$(_node_slot devbox)" = node-devbox      # other aliases are still nodes
printf '# claude-proxy gateways v1\niproyal-us usvpn 13128 13129\n' > "$CLAUDE_PROXY_GATEWAYS"   # spaces, not tabs
nogw iproyal-us
fn _proxy_node_use
if out=$(_proxy_node_use iproyal-us 2>&1); then echo 'FAIL: a reserved gateway name became the default as a plain alias' >&2; exit 1; fi
assert test ! -e "$CLAUDE_PROXY_CONF"
cp "$scratch/ssh-config.before" "$HOME/.ssh/config"
printf '# claude-proxy gateways v1\niproyal-us\tusvpn\t13128\t13129\niproyal-jp\tusvpn\t13138\t13139\n' > "$CLAUDE_PROXY_GATEWAYS"
echo 'PASS: a name in the gateway registry never falls back to a plain ssh alias'

# 16) Starting a gateway: its ports must be held by its own ssh, and a refused forward is reported.
fn _node_tunnel_up _gateway_ports_owned _gateway_forward_blocked
ps() {
    [ "$1" = -ww ] || return 1
    case "$3" in
        501) echo 'ssh -N -C -L 127.0.0.1:8280:127.0.0.1:13128 -L 127.0.0.1:1280:127.0.0.1:13129 -o ServerAliveInterval=15 usvpn' ;;
        502) echo 'ssh -N -C -L 8280:127.0.0.1:8888 -D 1280 -o ServerAliveInterval=15 usvpn' ;;
    esac
}
_is_wsl() { return 1; }
ndir="$(_recovery_root)/node-iproyal-us"; mkdir -p "$ndir"; rm -f "$ndir/ssh.pid" "$ndir/ssh.err"
_recovery_owner_pid() { [ "${1##*/}" = node-iproyal-us ] && echo 1; }      # its owner already runs
_recovery_owner_start() { echo "$ndir"; }
_recovery_owner_stop() { echo stopped >> "$scratch/owner.stops"; }
_recovery_failure_report() { :; }
_port_in_use() { return 0; }
_proxy_probe() { echo probed >> "$scratch/probes"; echo 'ok 0 200 404'; }
( _node_ctx iproyal-us; _recovery_record_write "$ndir" )
_listeners() { case "$1" in 8280|1280) echo "$listener";; esac; }
listener=501
out=$(_node_tunnel_up iproyal-us 2>&1) || { echo "FAIL: the gateway's own tunnel was refused: $out" >&2; exit 1; }
case "$out" in *'[OK]  iproyal-us tunnel up'*) ;; *) echo "FAIL: start message: $out" >&2; exit 1;; esac
listener=502
if out=$(_node_tunnel_up iproyal-us 2>&1); then echo "FAIL: a foreign ssh on the gateway ports was reported as the tunnel: $out" >&2; exit 1; fi
case "$out" in *'PID 502'*'not this gateway'*) ;; *) echo "FAIL: foreign listener message: $out" >&2; exit 1;; esac
case "$out" in *'[OK]'*) echo "FAIL: [OK] printed for a foreign listener: $out" >&2; exit 1;; esac
assert test ! -e "$scratch/owner.stops"                # the owner is not ours to stop here: it waits for the port
# A new tunnel is tried once: a server that refuses the forward says so only when a connection is made.
_recovery_owner_pid() { return 1; }
listener=501
_proxy_probe() { echo 'channel 2: open failed: administratively prohibited: open failed' >> "$ndir/ssh.err"; echo 'dead 56 000 000'; }
if out=$(_node_tunnel_up iproyal-us 2>&1); then echo "FAIL: a refused forward was reported as up: $out" >&2; exit 1; fi
case "$out" in *'PermitOpen 127.0.0.1:13128 127.0.0.1:13129'*) ;; *) echo "FAIL: refused forward message: $out" >&2; exit 1;; esac
assert test -s "$scratch/owner.stops"
unset -f ps
echo 'PASS: a gateway start checks who holds its ports and reports a forward the server refuses'
