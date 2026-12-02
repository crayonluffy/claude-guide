# ============================================================
# claude-proxy.ps1 - SSH Tunnel + HTTP proxy (Claude/Codex) + SOCKS5 (Chrome)
# Installed as ~\.claude-proxy.ps1 and dot-sourced from $PROFILE (one line),
# or loaded by the "Claude Proxy Shell" shortcut when $PROFILE can't be edited.
# ============================================================
# One SSH connection carries two forwards:
#   -L 8080:127.0.0.1:8888  ->  VM's HTTP proxy (tinyproxy)  ->  used by Claude & Codex (HTTPS_PROXY)
#   -D 1080                 ->  SOCKS5 on the VM              ->  used by Chrome / other apps
#
# Claude Code only speaks HTTP proxies, so it uses the -L forward to the VM's HTTP
# proxy (see webproxy-manager: https://github.com/crayonluffy/forge/tree/main/webproxy-manager).
# Codex reads the same HTTP(S)_PROXY env vars, so it shares that forward too.
# Chrome is happier on SOCKS5 (full traffic, remote DNS), so it uses the -D forward.
#
# YOUR SETTINGS LIVE IN ~\.claude-proxy.conf.psd1, NOT IN THIS FILE.
#   proxy-config        show / edit them
#   proxy-update        replace this file with the latest version (settings are kept)
#
# NODES (v2.1): the admin publishes a catalogue of VMs (jp / sg / us ...) as
# scripts/nodes.json. 'proxy-nodes -refresh' downloads it and creates the
# matching ~\.ssh\config aliases; 'proxy-nodes use sg' makes sg the node that cc / cx
# use; 'chrome-proxy sg' opens a Chrome window through sg on its OWN tunnel and
# profile, so several regions can be open side by side.
#
# v2.2: nodes can come from YOUR DOMAIN instead of GitHub (DNS TXT records at
# _claude-proxy.<domain>, see PROXY_DOMAIN), a region can have several VMs
# (jp, jp2, jp3 ...), and 'chrome-proxy jp --profile work' opens another Chrome
# profile that goes out through the same node.
#
# v2.3: the node list can come PRIVATELY from one of your VMs over SSH
# ('proxy-nodes -from jpvpn', see NODES_FROM) - only people who can log in can
# read it, and you choose (and can change) which VM serves it.
# ============================================================

param(
    [switch]$RecoveryWorker, [string]$RecoveryDescriptor,
    [switch]$RecoveryPanel, [ValidateSet('connect','reconnect','disconnect')][string]$PanelAction,
    [string]$PanelSlot, [int]$PanelOwnerId, [string]$PanelOwnerStarted
)
$script:RECOVERY_PROFILE = $PSCommandPath

$script:PROFILE_VERSION = '2.14.0'
$script:REPO_RAW     = 'https://raw.githubusercontent.com/crayonluffy/claude-guide/main/scripts'
$script:PROXY_CONF   = Join-Path $HOME '.claude-proxy.conf.psd1'
$script:PROFILE_PATH = Join-Path $HOME '.claude-proxy.ps1'   # where proxy-update writes
# The one line $PROFILE needs. Lives in your HOME, so a locked Documents folder
# (Controlled folder access / OneDrive / policy) never blocks an update.
$script:LOADER_LINE  = 'if (Test-Path "$HOME\.claude-proxy.ps1") { . "$HOME\.claude-proxy.ps1" }   # claude-proxy'

# ============================================================
# Settings - built-in defaults. DO NOT EDIT HERE: put overrides in
# ~\.claude-proxy.conf.psd1 (created by the setup wizard / 'proxy-config edit').
# That file survives 'proxy-update', so you never re-enter anything.
# ============================================================
# If you ran the setup wizard, you already have an ~/.ssh/config alias -
# SSH_HOST points at it and SSH_USER / SSH_KEY stay blank.
$script:SSH_HOST          = "jpvpn"   # an ~/.ssh/config alias, OR a raw host/IP
$script:SSH_USER          = ""        # leave blank when SSH_HOST is a config alias
$script:SSH_KEY           = ""        # leave blank when SSH_HOST is a config alias
$script:SSH_PORT          = 22
$script:HTTP_PORT         = 8080       # local HTTP port -> forwarded to the VM proxy (Claude)
$script:REMOTE_PROXY_PORT = 8888       # tinyproxy port on the VM (webproxy-manager)
$script:SSH_SOCKS_MODE    = 'dynamic'  # relay forwards SOCKS to an existing remote listener
$script:REMOTE_SOCKS_PORT = 0
$script:SOCKS_PORT        = 1080       # local SOCKS5 port (Chrome / other apps)

# Node catalogue (jp / sg / us ...): downloaded by 'proxy-nodes -refresh' from
# $REPO_RAW/nodes.json. 'chrome-proxy <node>' opens a SEPARATE SOCKS-only tunnel
# per node so several regions can be open at once; node i (0-based, catalogue
# order) listens on NODE_SOCKS_BASE + i.
$script:NODES_CACHE       = Join-Path $HOME '.claude-proxy.nodes.json'
$script:GATEWAYS_FILE     = Join-Path $HOME '.claude-proxy.gateways'
# A plain ssh alias that is not in the node list can be a node too ('cc --node
# devbox'). It gets a fixed slot from 100 up, saved here as "alias slot" lines.
$script:LOCAL_NODES       = Join-Path $HOME '.claude-proxy.local-nodes'
$script:NODE_SOCKS_BASE   = 1180
# 2.10: every node can have its own tunnel at the same time ('cc --node sg' in
# one window, the default node in another). Node i (its catalogue slot) uses
# HTTP NODE_HTTP_BASE + i and SOCKS NODE_SOCKS_BASE + i.
$script:NODE_HTTP_BASE    = 8180
$script:NODE_PORTS        = @{} # per-node HTTP_PORT / SOCKS_PORT overrides
$script:CHROME_EXE        = ''         # chrome.exe path, only if Chrome isn't in one of the usual places
$script:CHROME_BASE       = 'C:\ChromeVPNProfile'   # per-node Chrome data dirs are <this>-<node>

# Where 'proxy-nodes -refresh' gets the node list from (set with 'proxy-nodes -from / -domain'):
#   NODES_FROM   = 'jpvpn'       -> PRIVATE: asks that VM over SSH ('ssh jpvpn claude-proxy-nodes',
#                                   forge proxynodes-manager). If it doesn't answer, the other VMs
#                                   already in your list are tried.
#   PROXY_DOMAIN = 'example.com' -> PUBLIC DNS TXT records at _claude-proxy.example.com
#   both empty                   -> $REPO_RAW/nodes.json (this guide's list - empty)
$script:NODES_FROM        = ''
$script:PROXY_DOMAIN      = ''

# Also write the proxy into Claude's settings.json while the tunnel is up, so
# `claude` launched from ANY shell uses it. Removed again on proxy-off / cc-stop.
$script:SYNC_SETTINGS   = 1
$script:CLAUDE_SETTINGS = Join-Path $HOME ".claude\settings.json"

# Kill switch (2.9): Claude and Codex fail closed. While 'on', Claude's
# settings.json keeps the proxy permanently - proxy-off / cc-stop clear only the
# window - so plain 'claude' and the IDE extensions go through the tunnel or get
# "connection refused", never out from your own IP. cc / cx also refuse to start
# when something would leak. 'off' = the pre-2.9 behaviour. See 'proxy-config killswitch'.
$script:KILLSWITCH = 'on'
# auto = plain 'claude' and 'codex' also start through the tunnel (like cc-safe /
# cx-safe, but quiet). off = they run untouched: Claude is still protected by
# its pinned settings; plain 'codex' is not.
$script:PLAIN_COMMANDS = 'off'
$script:PROXY_MODE = 'managed'   # managed SSH owner, or explicit shared proxy client

$script:NO_PROXY_LIST = @(
    "localhost",
    "127.0.0.1",
    "::1",
    "10.0.0.0/8",
    "172.16.0.0/12",
    "192.168.0.0/16",
    "169.254.0.0/16",
    "*.local",
    "*.internal",
    "*.corp"
    # Company intranet ranges / domains go in the conf file as NO_PROXY_EXTRA, e.g.
    # NO_PROXY_EXTRA = '172.20.0.0/24,*.mycorp.example'
) -join ","

$script:BANNER         = 1     # one-line notice when a new window loads this profile (0 = silent)
$script:CHROME_BYPASS  = 'on'  # on: Chrome reaches NO_PROXY hosts (your LAN) directly; off: all through the proxy
$script:TELEMETRY      = 'on'  # off: cc runs Claude with CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
$script:NO_PROXY_EXTRA = ''    # appended to NO_PROXY_LIST

$script:TUNNEL_WATCHDOG=1
$script:WATCHDOG_INTERVAL=5
$script:WATCHDOG_FAILS=2
$script:WATCHDOG_IDLE_INTERVAL=60   # seconds between checks while no cc/cx session uses the tunnel
$script:WATCHDOG_NOTICE_AFTER=60
$script:WATCHDOG_PROBE_TIMEOUT=3
$script:WATCHDOG_PROGRESS_INTERVAL=30
$script:WATCHDOG_MAX_BACKOFF=30
# A freshly launched ssh gets this long (ssh ConnectTimeout 15s + margin) to bring
# its forwards up before failed probes count as an outage or get it killed.
$script:WATCHDOG_STARTUP_GRACE=20
$script:DESKTOP_NOTIFICATIONS='auto' # auto (long outages only), verbose (every drop) or off
$script:TERMINAL_NOTIFICATIONS='quiet' # quiet, verbose or off; actionable warnings always show
$script:TUNNEL_LOG=Join-Path $HOME '.claude-proxy-ssh.log'

# --- personal overrides (~\.claude-proxy.conf.psd1) ---------------------------
$script:CONF_KEYS = @('SSH_HOST','SSH_USER','SSH_KEY','SSH_PORT','HTTP_PORT','REMOTE_PROXY_PORT','SSH_SOCKS_MODE','REMOTE_SOCKS_PORT',
                      'SOCKS_PORT','NODE_SOCKS_BASE','NODE_HTTP_BASE','NODE_PORTS','CHROME_EXE','CHROME_BYPASS','TELEMETRY','NODES_FROM','PROXY_DOMAIN','SYNC_SETTINGS','KILLSWITCH','PLAIN_COMMANDS','PROXY_MODE','BANNER','NO_PROXY_EXTRA','TUNNEL_WATCHDOG','WATCHDOG_INTERVAL','WATCHDOG_IDLE_INTERVAL','WATCHDOG_FAILS','WATCHDOG_NOTICE_AFTER','WATCHDOG_PROBE_TIMEOUT','WATCHDOG_PROGRESS_INTERVAL','WATCHDOG_MAX_BACKOFF','WATCHDOG_STARTUP_GRACE','TUNNEL_LOG','DESKTOP_NOTIFICATIONS','TERMINAL_NOTIFICATIONS')
$script:CONFIG_DEFAULTS = @{}
foreach ($configKey in $script:CONF_KEYS) {
    $script:CONFIG_DEFAULTS[$configKey] = Get-Variable -Name $configKey -Scope Script -ValueOnly
}
$script:BASE_NO_PROXY_LIST = $script:NO_PROXY_LIST
if (Test-Path $script:PROXY_CONF) {
    try {
        $cfg = Import-PowerShellDataFile $script:PROXY_CONF
        foreach ($k in $script:CONF_KEYS) {
            if ($cfg.ContainsKey($k)) { Set-Variable -Name $k -Value $cfg[$k] -Scope Script }
        }
    } catch {
        Write-Host "[Warn] Could not read $($script:PROXY_CONF) ($($_.Exception.Message)) - using built-in defaults" -ForegroundColor Yellow
    }
}
if ($script:NO_PROXY_EXTRA) { $script:NO_PROXY_LIST = "$($script:NO_PROXY_LIST),$($script:NO_PROXY_EXTRA)" }

# ============================================================
# Helper: Check if a port is in use
# ============================================================

# Listeners that clash with the tunnel's 127.0.0.1 forward: loopback or any
# address (or unknown). One on a LAN address (10.0.0.5:1080) does not block the tunnel.
function Get-LoopbackListener { param([int]$Port)
    @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
      Where-Object { -not $_.LocalAddress -or $_.LocalAddress -in @('127.0.0.1', '0.0.0.0', '::', '::1', '::ffff:127.0.0.1') })
}
function Test-Port {
    param([int]$Port)
    # -State Listen: a port is only "in use" if something actually LISTENS on it.
    # Without it, half-dead connections make a broken tunnel look alive.
    # @(): one listener comes back as a single CIM object, and Windows PowerShell 5.1
    # gives that no .Count. A gateway's forwards listen on 127.0.0.1 only (one
    # listener); the usual IPv4 + IPv6 pair hid this.
    return (@(Get-LoopbackListener $Port).Count -gt 0)
}

# First free port at or after $Start (returns 0 if none within 20).
function Find-FreePort {
    param([int]$Start)
    for ($p = $Start; $p -lt $Start + 20; $p++) {
        if (-not @(Get-LoopbackListener $p).Count) { return $p }
    }
    return 0
}

# Classify what holds the tunnel ports, so callers can HEAL instead of guessing:
#   ok      - our ssh tunnel is up; HttpPort tells where the HTTP forward
#             actually listens (may be a fallback port like 8081)
#   down    - no tunnel, configured HTTP port is free
#   stale   - a broken leftover ssh holds a tunnel port - safe to kill/restart
#   foreign - a NON-ssh app holds the HTTP port - never killed; callers fall
#             back to another port instead
# Anchored on the SOCKS port: its ssh owner identifies OUR tunnel even when the
# HTTP forward went to a fallback port in an earlier shell.
# Operation coordinator: keep its file outside recovery/, whose children are tunnels.
function Test-RecoveryOperation {
    $handle=Get-Variable -Name RECOVERY_OPERATION_HANDLE -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    return ($null -ne $handle -and -not $handle.SafeFileHandle.IsClosed)
}
function Exit-RecoveryOperation {
    $handle=Get-Variable -Name RECOVERY_OPERATION_HANDLE -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    $script:RECOVERY_OPERATION_HANDLE=$null
    if ($null -ne $handle) { $handle.Dispose() }
}
function Invoke-RecoveryOperation {
    param([Parameter(Mandatory=$true)][string]$Operation,
          [hashtable]$Parameters=@{}, [object[]]$ExtraArguments=@())
    if (Test-RecoveryOperation) { & $Operation @Parameters @ExtraArguments; return }
    $parent=Split-Path -Parent (Get-RecoveryRoot)
    $null=[IO.Directory]::CreateDirectory($parent)
    if ($env:OS -ne 'Windows_NT') { & chmod 700 $parent }
    $path=Join-Path $parent 'operations.lock'
    $lease=$null
    for ($attempt=0; $attempt -le 300; $attempt++) {
        try { $lease=[IO.File]::Open($path,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None); break }
        catch [IO.IOException] {
            if ($attempt -ge 300) { throw 'Another window is still changing proxy settings or tunnels. Operation timed out after 30 seconds; retry when it finishes.' }
            Start-Sleep -Milliseconds 100
        }
    }
    $script:RECOVERY_OPERATION_HANDLE=$lease
    try { & $Operation @Parameters @ExtraArguments }
    finally {
        # An interactive launcher may dispose this lease before starting its app.
        # A later operation has a different handle, even when it reuses this process.
        $current=Get-Variable -Name RECOVERY_OPERATION_HANDLE -Scope Script -ValueOnly -ErrorAction SilentlyContinue
        if ([object]::ReferenceEquals($current,$lease)) { Exit-RecoveryOperation }
        else { $lease.Dispose() }
    }
}

# Recovery helpers never signal applications or change proxy settings.
function Get-RecoveryTime { return [Math]::Floor([Diagnostics.Stopwatch]::GetTimestamp() / [double][Diagnostics.Stopwatch]::Frequency) }
function Get-RecoveryTransition {
    param([hashtable]$State, [hashtable]$Sample, [double]$Now, [int]$NoticeAfter = 60)
    if (-not $State) { $State=@{phase='healthy';outage_start=$null;observed_at=0;last_notice_at=0;retry_count=0;next_retry=0;generation=0;failure_kind='healthy'} }
    $s=$State.Clone(); $Now=[Math]::Max($Now,$s.observed_at);$event='none'
    if ($Sample.kind -eq 'healthy') {
        if ($s.phase -ne 'healthy') {$event='restored';$s.generation++}
        $s.phase='healthy';$s.outage_start=$null;$s.failure_kind='healthy';$s.retry_count=0;$s.next_retry=0
    } else {
        $s.failure_kind=$Sample.kind
        if ($s.phase -eq 'healthy') {$s.phase='recovering';$s.outage_start=$Now;$event='lost'}
        elseif ($s.phase -eq 'recovering' -and $Now-$s.outage_start -ge $NoticeAfter) {$s.phase='prolonged';$event='prolonged'}
        elseif ($Now-$s.last_notice_at -ge $(if($script:WATCHDOG_PROGRESS_INTERVAL){$script:WATCHDOG_PROGRESS_INTERVAL}else{30})) {$event='progress'}
        if ($event -ne 'none') {$s.last_notice_at=$Now;$s.generation++}
    }
    $s.observed_at=$Now
    return @{State=$s;Event=$event}
}
function Get-RecoveryMessage {
    param([string]$Event,$Detail)   # Detail: @{Pid;Name;Port} for takeover
    switch ($Event) {
        takeover {"Another program ($(if ($Detail.Name) {$Detail.Name} else {'unknown'}), PID $($Detail.Pid)) took proxy port $($Detail.Port) while the tunnel was down. Claude/Codex traffic may go to it - exit this session now; nothing was stopped."}
        lost {'Proxy connection lost. Retrying; proxy settings remain enabled.'}
        prolonged {'Proxy is still unavailable. Your session has not been terminated. Keep retrying, or exit normally and resume later.'}
        restored {'Proxy connection restored. Your session is still running. Retry any failed request if the application did not retry it automatically.'}
        progress {'Proxy recovery is still in progress; retrying without closing your session.'}
    }
}
function Test-RecoveryTransport {
    param([string]$provider,[int]$HttpPort,[int]$SocksPort)
    $endpoint=switch($Provider){claude{'https://api.anthropic.com/'} codex{'https://api.openai.com/'} default{throw 'Unknown provider'}}
    $timeout=if($script:WATCHDOG_PROBE_TIMEOUT){$script:WATCHDOG_PROBE_TIMEOUT}else{3}
    # curl has no '--opt=value' form ('--noproxy=' is exit 2, "unknown option"), and
    # Windows PowerShell 5.1 drops an empty '' argument. A never-matching host list
    # still replaces an ambient NO_PROXY, so the probe can never go out direct.
    $common=@('-q','-sS','-o',$(if($IsLinux -or $IsMacOS){'/dev/null'}else{'NUL'}),'--connect-timeout','2','--max-time',"$timeout",'--noproxy','claude-proxy.invalid')
    $out=& curl.exe @common --proxy "http://127.0.0.1:$HttpPort" -w '%{http_connect} %{http_code}' $endpoint 2>$null
    $rc=$LASTEXITCODE;$parts=("$out".Trim() -split '\s+');$cc=if($parts.Count -gt 0 -and $parts[0]){$parts[0]}else{'000'};$hc=if($parts.Count -gt 1){$parts[1]}else{'000'}
    $kind='tunnel'
    if ($rc -eq 0 -and $cc -eq '200' -and $hc -ne '000') {$kind='healthy'}
    elseif ($cc -ne '000') {$kind='proxy'}
    else {
        # An explicit --socks5-hostname already overrides any HTTP(S)_PROXY in the env.
        $null=& curl.exe @common --socks5-hostname "127.0.0.1:$SocksPort" -w '%{http_code}' $endpoint 2>$null
        if ($LASTEXITCODE -eq 0) {$kind='proxy'}
    }
    return @{kind=$kind;curl_exit=$rc;connect_code=$cc;http_code=$hc;reason=$kind}
}

function Resolve-RecoveryProfile {
    param([string]$Path,[string]$Fallback=$script:PROFILE_PATH)
    if (-not $Path) { $Path=$Fallback }
    if (-not $Path -or -not [IO.File]::Exists($Path)) { throw 'Recovery profile file is missing; reload the installed profile.' }
    return [IO.Path]::GetFullPath($Path)
}
function Get-RecoveryRoot { return (Join-Path $HOME '.claude-proxy/recovery') }
# One owner per user and slot. The slot is 'main' (the default node on the main
# ports). It must NOT depend on host or ports: a window with stale settings
# would otherwise get its own owner and fight the live one for the same ports.
function Get-RecoveryIdentity {
    param([string]$Slot='main')
    $root = Get-RecoveryRoot
    $dir = Join-Path $root $Slot
    if (-not (Test-Path $dir)) {
        [IO.Directory]::CreateDirectory($dir) | Out-Null
        if ($env:OS -eq 'Windows_NT') {
            $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            & icacls.exe $root /inheritance:r /grant:r "*${sid}:(OI)(CI)F" /Q | Out-Null
            if ($LASTEXITCODE) { throw 'Cannot protect recovery state directory' }
        } else { & chmod 700 $root $dir }
    }
    return $dir
}
# A window whose settings are stale (old conf, fallback port, another node) must
# use the tunnel that is actually running. The live owner's descriptor is that
# record: written once by whoever started it, read as data. Adopts only while
# the owner is live; otherwise changes nothing.
function Test-RecoverySharedProxy { return ($script:PROXY_MODE -eq 'shared') }
function Get-RecoverySocksRoute {
    param($Record)
    if ($null -eq $Record) {
        $Record=@{SSH_HOST=$script:SSH_HOST;REMOTE_PROXY_PORT=$script:REMOTE_PROXY_PORT;HTTP_PORT=$script:HTTP_PORT;SOCKS_PORT=$script:SOCKS_PORT}
        foreach ($key in @('SSH_SOCKS_MODE','REMOTE_SOCKS_PORT')) {
            $var=Get-Variable -Name $key -Scope Script -ErrorAction SilentlyContinue
            if ($var) { $Record[$key]=$var.Value }
        }
    }
    $keys=if ($Record -is [Collections.IDictionary]) { $Record.Keys } else { $Record.PSObject.Properties.Name }
    $mode=if ($keys -contains 'SSH_SOCKS_MODE') { $Record.SSH_SOCKS_MODE } else { 'dynamic' }
    $port=if ($keys -contains 'REMOTE_SOCKS_PORT') { $Record.REMOTE_SOCKS_PORT } else { 0 }
    if ($mode -isnot [string]) { throw 'SSH_SOCKS_MODE must be dynamic or relay.' }
    if ($mode -ceq 'dynamic' -and "$port" -ceq '0') { return @{SSH_SOCKS_MODE='dynamic';REMOTE_SOCKS_PORT=0} }
    if ($mode -cne 'relay') { throw 'SSH_SOCKS_MODE must be dynamic (REMOTE_SOCKS_PORT=0) or relay.' }
    if ($Record.SSH_HOST -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_.-]*\z') { throw 'Relay requires a valid SSH host alias.' }
    foreach ($p in @($Record.REMOTE_PROXY_PORT,$port)) {
        if (-not (Test-ProxyNodePortValue $p)) { throw 'Relay requires valid remote HTTP and SOCKS ports from 1 to 65535.' }
    }
    if ([int]$port -eq [int]$Record.REMOTE_PROXY_PORT) { throw 'Relay HTTP and SOCKS ports must differ.' }
    if (-not (Test-ProxyNodePortValue $Record.HTTP_PORT) -or -not (Test-ProxyNodePortValue $Record.SOCKS_PORT) -or [int]$Record.HTTP_PORT -eq [int]$Record.SOCKS_PORT) {
        throw 'Relay requires different valid local HTTP and SOCKS ports.'
    }
    return @{SSH_SOCKS_MODE='relay';REMOTE_SOCKS_PORT=[int]$port}
}
function Use-RecoveryDescriptor {
    param($Record,[string[]]$Keys)
    $route=Get-RecoverySocksRoute $Record
    foreach ($key in $Keys) {
        if ($null -ne $Record.$key) { Set-Variable -Scope Script -Name $key -Value $Record.$key }
    }
    $script:SSH_SOCKS_MODE=$route.SSH_SOCKS_MODE
    $script:REMOTE_SOCKS_PORT=$route.REMOTE_SOCKS_PORT
}
function Test-RecoverySharedSocks { param([int]$Port)
    $null=& curl.exe -q -sS -o $(if ($env:OS -eq 'Windows_NT') {'NUL'} else {'/dev/null'}) --connect-timeout 2 --max-time 3 '--noproxy=' '--proxy=' --socks5-hostname "127.0.0.1:$Port" https://api.anthropic.com/ 2>$null
    return ($LASTEXITCODE -eq 0)
}
function Use-RecoveryRecord {
    param([string]$Identity)
    if (Test-RecoverySharedProxy) { return $false }
    # Read-only: never creates the state directory just to look.
    if (-not $Identity) { $Identity=Join-Path (Get-RecoveryRoot) 'main' }
    if (-not (Test-Path -LiteralPath $Identity) -or -not (Test-RecoveryOwner $Identity)) { return $false }
    try { $rec=[IO.File]::ReadAllText((Join-Path $Identity 'descriptor.json')) | ConvertFrom-Json -ErrorAction Stop }
    catch { throw 'Cannot read the running tunnel descriptor. Inspect its recovery state.' }
    Use-RecoveryDescriptor $rec @('SSH_HOST','SSH_USER','SSH_PORT','SSH_KEY','HTTP_PORT','SOCKS_PORT','REMOTE_PROXY_PORT')
    return $true
}
# Live owners in every state directory: this slot, and any left by 2.7, which
# keyed the directory by a hash of host and ports.
# Node tunnels (node-*) only with -All: a plain tunnel-stop leaves the windows
# that use another node alone.
function Get-RecoveryOwnedDirs {
    param([switch]$All)
    $root=Get-RecoveryRoot
    if (-not (Test-Path $root)) { return @() }
    return @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue |
        Where-Object { $All -or $_.Name -notlike 'node-*' } | ForEach-Object { $_.FullName } | Where-Object { Test-RecoveryOwner $_ })
}
function Open-RecoveryLock {
    param([string]$Identity)
    try { return [IO.File]::Open((Join-Path $Identity 'owner.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None) } catch [IO.IOException] { return $null }
}
function Write-RecoveryStatus {
    param([string]$Identity,[string]$provider,$State)
    if ($Provider -notin @('claude','codex','owner','descriptor','desktop','ssh','takeover','sshpid')) { throw 'Invalid recovery record' }
    $dest = Join-Path $Identity "$Provider.json"
    $tmp = "$dest.$([guid]::NewGuid()).tmp"
    try {
        [IO.File]::WriteAllText($tmp,($State | ConvertTo-Json -Depth 6 -Compress))
        # Antivirus, the indexer or a subscriber's read can hold $dest for a moment.
        for ($try=1; ; $try++) {
            try {
                if ([IO.File]::Exists($dest)) { [IO.File]::Replace($tmp,$dest,"$dest.bak"); [IO.File]::Delete("$dest.bak") }
                else { [IO.File]::Move($tmp,$dest) }
                break
            } catch [IO.IOException] { if ($try -ge 5) { throw }; Start-Sleep -Milliseconds 50 }
        }
    } finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
}
function Get-RecoveryStatus {
    param([string]$Identity,[string]$provider)
    if ($Provider -notin @('claude','codex','owner','descriptor','desktop','ssh','takeover','sshpid')) { throw 'Invalid recovery record' }
    try { return ([IO.File]::ReadAllText((Join-Path $Identity "$Provider.json")) | ConvertFrom-Json -ErrorAction Stop) }
    catch { return [pscustomobject]@{ phase='unknown'; generation=-1; event='none' } }
}
function Test-RecoveryProcess {
    param([int]$ProcessId,[string]$Started)
    if (-not $Started) {return $false}
    try {
        $process=Get-Process -Id $ProcessId -ErrorAction Stop
        return ("$($process.StartTime.ToUniversalTime().Ticks)" -eq $Started)
    } catch {return $false} # The process may exit between lookup and reading StartTime.
}
function Stop-RecoveryProcess {
    param([int]$ProcessId,[string]$Started)
    if (Test-RecoveryProcess $ProcessId $Started) { Stop-Process -Id $ProcessId -ErrorAction SilentlyContinue; return $true }
    return $false
}
function Test-RecoveryOwner {
    param([string]$Identity)
    $o = Get-RecoveryStatus $Identity owner
    if (-not $o.ProcessId -or -not (Test-RecoveryProcess $o.ProcessId $o.Started)) { return $false }
    $lease = Open-RecoveryLock $Identity
    if ($lease) { $lease.Dispose(); return $false }
    return $true
}
function Stop-RecoveryOwner {
    param([string]$Identity,[int]$WaitSeconds=60)
    # The stop marker is checked before every launch; shutdown never signals applications.
    [IO.File]::WriteAllText((Join-Path $Identity 'stopped'),'stop')
    $timer=[Diagnostics.Stopwatch]::StartNew()
    while ($timer.Elapsed.TotalSeconds -lt $WaitSeconds -and (Test-RecoveryOwner $Identity)) { Start-Sleep -Milliseconds 100 }
    if (Test-RecoveryOwner $Identity) { throw 'Recovery worker is still stopping; restart was not started. Retry after the probe finishes.' }
}
# A tunnel left on a node's ports by 2.9 'chrome-proxy <node>' (an ssh with no
# owner) is replaced. Anything that is not ssh is refused and never touched.
function Invoke-NodeMigration {
    $found = @()
    foreach ($port in @($script:HTTP_PORT, $script:SOCKS_PORT)) {
        $fix = if ($port -eq $script:HTTP_PORT) { "NODE_HTTP_BASE $($port + 100)" } else { "NODE_SOCKS_BASE $($port + 100)" }
        foreach ($c in @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) {
            $name = (Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue).ProcessName
            if ($name -match '^ssh') { $found += $c.OwningProcess; continue }
            throw "$(if ($name) {$name} else {'another program'}) (PID $($c.OwningProcess)) is on port $port, which this node's tunnel uses. Close it, or move the node ports: proxy-config set $fix"
        }
    }
    if (-not $found.Count) { return }
    Write-Host "[Upgrade] Replacing the Chrome tunnel to $($script:SSH_HOST) from an older profile with a self-healing one on the same ports." -ForegroundColor Yellow
    foreach ($p in ($found | Select-Object -Unique)) { Stop-Process -Id $p -Force -ErrorAction SilentlyContinue }
    for ($i=0; $i -lt 50 -and ((Test-Port $script:HTTP_PORT) -or (Test-Port $script:SOCKS_PORT)); $i++) { Start-Sleep -Milliseconds 100 }
    if ((Test-Port $script:HTTP_PORT) -or (Test-Port $script:SOCKS_PORT)) { throw "The old tunnel on ports $($script:HTTP_PORT) / $($script:SOCKS_PORT) did not stop - run proxy-status -fix." }
}
# Start (or find) the owner of the default node, or of -Node on its own ports.
function Start-RecoveryOwner {
    param([string]$provider='claude', [string]$node)
    $slot = 'main'
    if ($Node) { $slot = Get-NodeSlot $Node; if (-not $slot) { throw "Unknown or unprovisioned node '$Node'." } }
    if ($slot -ne 'main') {
        $ctx = Get-NodeContext $Node
        if (-not $ctx) { throw "Node '$Node' cannot use its ports - see the message above." }
        return (Use-NodeContext $ctx { Start-RecoverySlot $slot })
    }
    return (Start-RecoverySlot 'main')
}
function Start-RecoverySlot {
    param([string]$Slot,[switch]$RequireFreePorts)
    $null=Get-RecoverySocksRoute
    $dir = Get-RecoveryIdentity -Slot $Slot
    if (Test-RecoveryOwner $dir) {
        if (Test-Path (Join-Path $dir 'stopped')) { throw 'Recovery worker is still stopping; retry after it exits.' }
        return $dir
    }
    if ($RequireFreePorts -or $script:SSH_SOCKS_MODE -eq 'relay') {
        foreach ($port in @($script:HTTP_PORT,$script:SOCKS_PORT)) {
            if (Test-Port $port) {throw "Port $port is already in use. Close the app using it and try again."}
        }
    }
    elseif ($Slot -ne 'main') { Invoke-NodeMigration }
    elseif ((Test-Port $script:HTTP_PORT) -or (Test-Port $script:SOCKS_PORT)) {
        # A tunnel from an older profile (ssh on our ports, nothing that heals it) is
        # replaced by one with an owner on the same ports. A foreign program is never touched.
        $h = Get-TunnelHealth
        if ($h.Status -notin @('ok','stale')) {
            throw "Port $($script:HTTP_PORT)/$($script:SOCKS_PORT) is held by another program ($($h.OwnerName), PID $($h.OwnerPid)) - see proxy-status."
        }
        Write-Host '[Upgrade] Replacing the tunnel from an older profile with a self-healing one on the same ports (open sessions reconnect within seconds).' -ForegroundColor Yellow
        if (-not (tunnel-stop)) { throw 'The old tunnel could not be stopped - run proxy-status -fix.' }
        for ($i=0; $i -lt 50 -and ((Test-Port $script:HTTP_PORT) -or (Test-Port $script:SOCKS_PORT)); $i++) { Start-Sleep -Milliseconds 100 }
        if ((Test-Port $script:HTTP_PORT) -or (Test-Port $script:SOCKS_PORT)) { throw "Ports $($script:HTTP_PORT) / $($script:SOCKS_PORT) did not free up after the old tunnel stopped - run proxy-status -fix." }
    }
    # Serialise descriptor publication and worker startup separately from the worker lease.
    $gate = $null
    try { $gate = [IO.File]::Open((Join-Path $dir 'startup.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None) } catch [IO.IOException] { }
    if ($gate) {
        try {
            if (-not (Test-RecoveryOwner $dir)) {
                $cfg = @{}
                foreach ($k in $script:CONF_KEYS) { $cfg[$k] = Get-Variable -Name $k -Scope Script -ValueOnly }
                Write-RecoveryStatus $dir descriptor $cfg
                Remove-Item (Join-Path $dir 'stopped') -ErrorAction SilentlyContinue
                $profileFile=Resolve-RecoveryProfile $script:RECOVERY_PROFILE
                # The engine itself, not the current host: under the ISE the host is
                # powershell_ise.exe, which cannot run -File.
                $exe = Join-Path $PSHOME ($(if ($PSVersionTable.PSEdition -eq 'Core') {'pwsh'} else {'powershell'}) + $(if ($env:OS -eq 'Windows_NT') {'.exe'} else {''}))
                $launch = @{ FilePath=$exe; ArgumentList=@('-NoProfile','-ExecutionPolicy','Bypass','-File',('"'+$profileFile+'"'),'-RecoveryWorker','-RecoveryDescriptor',('"'+(Join-Path $dir 'descriptor.json')+'"')); PassThru=$true }
                if ($env:OS -eq 'Windows_NT') { $launch.WindowStyle='Hidden' }
                $proc = Start-Process @launch
                for ($i=0; $i -lt 50 -and -not (Test-RecoveryOwner $dir) -and -not $proc.HasExited; $i++) { Start-Sleep -Milliseconds 100 }
            }
        } finally { $gate.Dispose() }
    } else { for ($i=0; $i -lt 50 -and -not (Test-RecoveryOwner $dir); $i++) { Start-Sleep -Milliseconds 100 } }
    if (-not (Test-RecoveryOwner $dir)) { throw 'Recovery worker failed to start; inspect recovery state and SSH credentials.' }
    if (Test-Path (Join-Path $dir 'stopped')) { throw 'Recovery worker is still stopping; retry after it exits.' }
    return $dir
}
# First listener on a tunnel port that is not our ssh, as @{Pid;Name;Port}; $null if none.
function Test-RecoveryPortConflict {
    param([int]$OwnedProcessId=0)
    if (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue) {
        foreach ($port in @($script:HTTP_PORT,$script:SOCKS_PORT)) {
            foreach ($c in @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) {
                if ($c.OwningProcess -ne $OwnedProcessId) {
                    return @{Pid=$c.OwningProcess;Name="$((Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue).ProcessName)";Port=$port}
                }
            }
        }
    } elseif (-not $OwnedProcessId) {
        # Portable worker smoke tests have no Windows Get-NetTCPConnection.
        foreach ($c in [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()) {
            if ($c.Port -in @($script:HTTP_PORT,$script:SOCKS_PORT)) { return @{Pid='-';Name='another program';Port=$c.Port} }
        }
    }
    return $null
}
# Live cc/cx sessions on a slot. Each entry holds the window's PID and start
# ticks, so a closed window (or a reused PID) never counts.
function Get-RecoverySessionCount {
    param([string]$Identity)
    $sd=Join-Path $Identity 'sessions'; $n=0
    if (-not (Test-Path -LiteralPath $sd)) { return 0 }
    foreach ($f in @(Get-ChildItem -LiteralPath $sd -File -ErrorAction SilentlyContinue)) {
        $id,$ticks=("$(try { [IO.File]::ReadAllText($f.FullName) } catch { '' })".Trim() -split '\|',2)
        if ($id -match '^\d+$' -and (Test-RecoveryProcess ([int]$id) $ticks)) { $n++ }
        else { Remove-Item -LiteralPath $f.FullName -ErrorAction SilentlyContinue }
    }
    return $n
}
# Sleep between probes. While idle (nobody to protect), end early when a window
# asks (<dir>\wake), a session starts, or the owned ssh exits.
function Wait-RecoveryInterval {
    param([string]$Identity,[double]$Seconds,[switch]$Idle,$Ssh)
    $stop=Join-Path $Identity 'stopped'; $wake=Join-Path $Identity 'wake'
    for ($i=0; $i -lt $Seconds*10 -and -not (Test-Path $stop); $i++) {
        if ($Idle -and $i % 5 -eq 0) {
            if (Test-Path $wake) { Remove-Item $wake -ErrorAction SilentlyContinue; return }
            if ((Get-RecoverySessionCount $Identity) -gt 0) { return }
            if ($Ssh -and $Ssh.HasExited) { return }
        }
        Start-Sleep -Milliseconds 100
    }
}
# Why an ssh exited, from its own stderr: auth|hostkey|forward|network|unknown.
# Auth and hostkey failures will not heal by retrying, so the owner waits longer
# for them; network trouble retries at the normal pace.
function Get-RecoverySshClass {
    param([string]$ErrFile)
    $t=try { [IO.File]::ReadAllText($ErrFile) } catch { '' }
    if (-not $t.Trim()) { return 'unknown' }
    if ($t -match 'host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED') { return 'hostkey' }
    if ($t -match 'permission denied|too many authentication failures|load key|no such identity|bad permissions') { return 'auth' }
    if ($t -match 'address already in use|cannot listen to port|could not request local forwarding|forwarding failed') { return 'forward' }
    if ($t -match 'timed out|could not resolve|connection refused|no route to host|network is unreachable|connection closed|connection reset|broken pipe') { return 'network' }
    return 'unknown'
}
function Get-RecoverySshHint {
    param([string]$Class,[string]$Server)
    switch ($Class) {
        auth    { return "SSH login to $Server was refused - load your key (ssh-add <key>) or check the user name, then 'proxy-restart'." }
        hostkey { return "The host key of $Server changed. If your admin expected that: ssh-keygen -R $Server, then run 'ssh $Server' once." }
        forward { return "A tunnel port is held by another program - see 'proxy-status'." }
        network { return "Cannot reach $Server - network down, Wi-Fi changed, or the server is offline. Retrying." }
        default { return "ssh to $Server exited without a known reason - see $($script:TUNNEL_LOG)" }
    }
}
function Get-RecoverySshForwards { param($Context)
    $route=Get-RecoverySocksRoute $Context
    if (-not $Context) { $Context=@{HTTP_PORT=$script:HTTP_PORT;SOCKS_PORT=$script:SOCKS_PORT;REMOTE_PROXY_PORT=$script:REMOTE_PROXY_PORT} }
    if ($route.SSH_SOCKS_MODE -eq 'relay') {
        $alias=if ($Context.SSH_HOST) { $Context.SSH_HOST } else { $script:SSH_HOST }
        if (-not (Test-SshAlias $alias)) { throw "Relay SSH alias '$alias' is missing from ~/.ssh/config." }
        return @('-L',"127.0.0.1:$($Context.HTTP_PORT):127.0.0.1:$($Context.REMOTE_PROXY_PORT)",'-L',"127.0.0.1:$($Context.SOCKS_PORT):127.0.0.1:$($route.REMOTE_SOCKS_PORT)")
    }
    return @('-L',"$($Context.HTTP_PORT):127.0.0.1:$($Context.REMOTE_PROXY_PORT)",'-D',"$($Context.SOCKS_PORT)")
}
function Start-RecoverySsh {
    param([string]$ErrFile=$script:TUNNEL_LOG)
    $dest = if ($script:SSH_USER) { "$($script:SSH_USER)@$($script:SSH_HOST)" } else { $script:SSH_HOST }
    $a = @('-N','-C') + @(Get-RecoverySshForwards) + @('-o','BatchMode=yes','-o','ConnectTimeout=15','-o','ServerAliveInterval=15','-o','ServerAliveCountMax=3','-o','ExitOnForwardFailure=yes','-o','StrictHostKeyChecking=accept-new')
    if ($script:SSH_KEY) { $a += @('-i',('"'+$script:SSH_KEY+'"'),'-p',"$($script:SSH_PORT)") }
    $a += $dest
    $launch = @{FilePath='ssh';ArgumentList=$a;PassThru=$true;RedirectStandardError=$ErrFile}
    if ($env:OS -eq 'Windows_NT') { $launch.WindowStyle='Hidden' }
    $p = Start-Process @launch -ErrorAction Stop
    $null = $p.Handle   # Windows PowerShell keeps ExitCode only if the handle was opened while running
    return $p
}
function Invoke-RecoveryWorker {
    param([string]$DescriptorPath)
    $dir = Split-Path -Parent $DescriptorPath
    $lease = Open-RecoveryLock $dir
    if (-not $lease) { return }
    $ssh = $null; $started=''; $sshAt=0; $states=@{}; $next=0; $delay=2; $retries=0; $fails=0; $desktop=$null; $desktopState=$null; $desktopWarned=$false
    $classified=$true; $lastClass=''; $errFile=Join-Path $dir 'ssh.err'; $conflictSeen=''
    try {
        $cfg = [IO.File]::ReadAllText($DescriptorPath) | ConvertFrom-Json
        Use-RecoveryDescriptor $cfg $script:CONF_KEYS
        $grace=if ($null -ne $script:WATCHDOG_STARTUP_GRACE) {$script:WATCHDOG_STARTUP_GRACE} else {20}
        $desktop=New-RecoveryDesktopContext -Identity $dir
        Write-RecoveryStatus $dir desktop (Get-RecoveryDesktopStatus $desktop)
        Write-RecoveryStatus $dir owner @{ProcessId=$PID;Started="$((Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks)"}
        while (-not (Test-Path (Join-Path $dir 'stopped'))) {
          # Anything thrown in one pass (a file locked by antivirus/the indexer, a
          # missing curl.exe ...) is logged and retried. Letting it escape would run
          # the finally block below: ssh killed, lease gone, and nothing restarts it.
          try {
            $now = Get-RecoveryTime
            $ownedId=if ($ssh -and -not $ssh.HasExited) {$ssh.Id}else{0}
            $conflict=Test-RecoveryPortConflict $ownedId
            $takeover=$false
            if ($conflict) {
                # A new program on our port is announced once, loudly; it is never killed.
                $key="$($conflict.Pid)|$($conflict.Port)"
                if ($key -ne $conflictSeen) {
                    $takeover=$true; $conflictSeen=$key
                    Write-RecoveryStatus $dir takeover $conflict
                    Add-Content (Join-Path $dir 'events.log') "[Recovery] $(Get-RecoveryMessage takeover $conflict)"
                }
            } else { $conflictSeen=''; Remove-Item (Join-Path $dir 'takeover.json') -ErrorAction SilentlyContinue }
            if ($ssh -and $ssh.HasExited -and -not $classified) {
                # The ssh we started has exited: record why before deciding on a retry.
                $class=Get-RecoverySshClass $errFile
                $lines=@(try { Get-Content -LiteralPath $errFile -Tail 5 -ErrorAction Stop } catch { })
                Write-RecoveryStatus $dir ssh @{class=$class;exit=$ssh.ExitCode;at=$now;line="$(if ($lines.Count) { $lines[-1] })"}
                if ($class -ne $lastClass) {
                    Add-Content (Join-Path $dir 'events.log') "[ssh] ${class}: $(Get-RecoverySshHint $class $script:SSH_HOST)"
                    foreach ($l in $lines) { Add-Content (Join-Path $dir 'events.log') "[ssh]   $l" }
                    $lastClass=$class
                }
                $classified=$true
                if ($class -in @('auth','hostkey')) { $next=$now+$script:WATCHDOG_MAX_BACKOFF }
            }
            if ((-not $ssh -or $ssh.HasExited) -and $now -ge $next -and -not $conflict) {
                if ($ssh) { $ssh.Dispose(); $ssh=$null }
                $classified=$false
                try {
                    $ssh=Start-RecoverySsh $errFile; $started="$($ssh.StartTime.ToUniversalTime().Ticks)"; $sshAt=$now
                    # Published so launch checks can tell our ssh from anything else on the port.
                    Write-RecoveryStatus $dir sshpid @{Pid=$ssh.Id;Started=$started}
                }
                catch { $ssh=$null; Add-Content (Join-Path $dir 'events.log') "SSH launch failed: $($_.Exception.Message). Check SSH agent/credentials and TUNNEL_LOG." }
                $retries++; $next=$now+$delay; $delay=[Math]::Min($script:WATCHDOG_MAX_BACKOFF,$delay*2)
            }
            # A live ssh younger than the grace may still be connecting: its dead
            # probes are neither an outage notice nor a reason to kill it.
            $connecting=$ssh -and -not $ssh.HasExited -and ($now-$sshAt) -lt $grace
            $allTunnel=$true; $allHealthy=$true
            foreach ($provider in @('claude','codex')) {
                $sample=if ($conflict) {@{kind='conflict'}}else{Test-RecoveryTransport $provider $script:HTTP_PORT $script:SOCKS_PORT}
                if ($sample.kind -ne 'healthy') { $allHealthy=$false }
                if ($connecting -and $sample.kind -eq 'tunnel') { $allTunnel=$false; continue }
                if ($sample.kind -ne 'tunnel') { $allTunnel=$false }
                if ($sample.kind -eq 'healthy') { $delay=2; $retries=0; $lastClass=''; Remove-Item (Join-Path $dir 'ssh.json') -ErrorAction SilentlyContinue }
                $r=Get-RecoveryTransition -State $states[$provider] -Sample $sample -Now $now -NoticeAfter $script:WATCHDOG_NOTICE_AFTER
                $s=$r.State
                if ($takeover) {
                    # Overrides lost/progress: this is the notice windows must show.
                    if ($r.Event -eq 'none') { $s.generation++ }
                    $s.event='takeover'
                }
                elseif ($r.Event -eq 'none') { $s.event=if ($states[$provider]) { $states[$provider].event } else { 'none' } }
                else {
                    if ($conflict) {Add-Content (Join-Path $dir 'events.log') 'Local port conflict: keeping fixed ports and leaving the other process untouched.'}
                    $s.event=$r.Event; Add-Content (Join-Path $dir 'events.log') "[$provider] $(Get-RecoveryMessage $r.Event)" }
                $s.retry_count=$retries; $s.next_retry=$next
                $states[$provider]=$s
                Write-RecoveryStatus $dir $provider $s
            }
            # Nothing observed yet (ssh still connecting) is not "unavailable".
            $attention=if ($states.Count) {Get-RecoveryDesktopTransition -State $desktopState -States $states -Now $now -NoticeAfter $script:WATCHDOG_NOTICE_AFTER} else {@{State=$desktopState;Event='none'}}
            $desktopState=$attention.State
            if ($attention.Event -in @('lost','prolonged','restored')) {
                $dn=Get-RecoveryDesktopNotice "$script:DESKTOP_NOTIFICATIONS" $attention.Event $desktopState.phase $desktopWarned
                $desktopWarned=$dn.Warned; $attention=@{State=$desktopState;Event=$dn.Event}
            }
            if ($takeover) { $desktopWarned=$true }   # its end is announced too
            if ($takeover -and $desktop.Backend -ne 'off') {
                if (-not (Send-RecoveryDesktopNotification $desktop takeover "$($conflict.Pid)|$($conflict.Name)|$($conflict.Port)")) { $desktop.LastSubmission='failed' }
            }
            elseif ($attention.Event -in @('lost','prolonged','restored') -and $desktop.Backend -ne 'off') {
                if (-not (Send-RecoveryDesktopNotification $desktop $attention.Event (Get-RecoveryDesktopScope $states))) {
                    $desktop.LastSubmission='failed'
                    Add-Content (Join-Path $dir 'events.log') '[Notify] Desktop submission unavailable or failed; terminal/status/log fallbacks remain enabled. Try proxy-notify test.'
                }
            }
            Write-RecoveryStatus $dir desktop (Get-RecoveryDesktopStatus $desktop)
            if ($allTunnel) { $fails++ } else { $fails=0 }
            if ($fails -ge $script:WATCHDOG_FAILS -and $ssh -and -not $ssh.HasExited) {
                Stop-RecoveryProcess $ssh.Id $started | Out-Null
                $null=$ssh.WaitForExit(10000); $ssh.Dispose(); $ssh=$null; $fails=0
            }
          } catch {
            try { Add-Content (Join-Path $dir 'events.log') "[Recovery] Monitor error, retrying: $($_.Exception.Message)" } catch { }
          }
            # Nobody to protect and nothing to heal: probe rarely (Chrome may still use it).
            $idle=$allHealthy -and -not $conflict -and (Get-RecoverySessionCount $dir) -eq 0
            $secs=if ($idle) { if ($null -ne $script:WATCHDOG_IDLE_INTERVAL) {$script:WATCHDOG_IDLE_INTERVAL} else {60} } else { $script:WATCHDOG_INTERVAL }
            Wait-RecoveryInterval $dir $secs -Idle:$idle -Ssh $ssh
        }
    } finally {
        if ($ssh) {
            if (Stop-RecoveryProcess $ssh.Id $started) { $null=$ssh.WaitForExit(5000) }
            $ssh.Dispose()
        }
        Stop-RecoveryDesktopContext $desktop
        Remove-Item (Join-Path $dir 'ssh.json'),(Join-Path $dir 'takeover.json'),(Join-Path $dir 'sshpid.json') -ErrorAction SilentlyContinue
        $lease.Dispose()
    }
}
function proxy-restart {
    param([string]$node)
    if (-not (Test-RecoveryOperation)) { Invoke-RecoveryOperation -Operation 'proxy-restart' -Parameters $PSBoundParameters -ExtraArguments $args; return }
    if (Test-RecoverySharedProxy) { throw 'Shared proxy restart is managed by the owner; no tunnel was stopped.' }
    $null=Use-RecoveryRecord   # adopt the live main owner before reading saved settings
    $slot=if ($Node) { Get-NodeSlot $Node } else { 'main' }
    if (-not $slot) { throw "Unknown or unprovisioned node '$Node'." }
    # Named nodes always keep node-<name>, so a saved default-server change
    # cannot move this restart onto main; Assert-ProxyRestartPorts checks conflicts.
    $saved=Get-ProxySavedConfig
    $requested=if ($slot -eq 'main') {
        @{Slot='main';HTTP_PORT=$saved.HTTP_PORT;SOCKS_PORT=$saved.SOCKS_PORT}
    } else { Get-NodeContext -Name $Node -Settings $saved }
    if (-not $requested) { throw "Cannot use the requested ports for $Node. No tunnel was stopped." }
    Assert-ProxyRestartPorts $requested
    if ($slot -ne 'main') {
        $before=Get-NodeContext $Node
        Write-Host "[Restart] Replacing the $Node tunnel (other nodes keep running)..."
        if (-not (tunnel-stop -node $Node)) { throw "The $Node tunnel could not be stopped." }
        Use-ProxySavedConfig $saved
        if (-not (Start-NodeTunnelOwner $Node)) { throw "The $Node tunnel could not be started." }
        $after=Get-NodeContext $Node
    } else {
        $before=@{HTTP_PORT=$script:HTTP_PORT;SOCKS_PORT=$script:SOCKS_PORT}
        Write-Host '[Restart] Replacing the main SSH tunnel using saved settings...'
        if (-not (tunnel-stop)) { throw 'Previous tunnel could not be stopped; restart was not started.' }
        Use-ProxySavedConfig $saved
        tunnel-start
        $null=Use-RecoveryRecord
        $after=@{HTTP_PORT=$script:HTTP_PORT;SOCKS_PORT=$script:SOCKS_PORT}
        proxy-on
    }
    $changed="$($before.HTTP_PORT):$($before.SOCKS_PORT)" -ne "$($after.HTTP_PORT):$($after.SOCKS_PORT)"
    if ($changed) {
        Write-Host "[Ports changed] ${slot}: HTTP $($before.HTTP_PORT) -> $($after.HTTP_PORT); SOCKS $($before.SOCKS_PORT) -> $($after.SOCKS_PORT)." -ForegroundColor Yellow
        Write-Host '[Next] Relaunch existing Claude/Codex/Chrome instances using the changed ports.' -ForegroundColor Yellow
        Write-Host '       Other windows: . "$HOME\.claude-proxy.ps1" before launching again.' -ForegroundColor DarkGray
    }
    $identity=Join-Path (Get-RecoveryRoot) $slot
    if (-not (Wait-ProxyTransport claude $after.HTTP_PORT $after.SOCKS_PORT $identity)) { throw 'Proxy transport is unavailable after restart. Run proxy-status -fix.' }
    if ($changed) { Write-Host "[OK] Proxy transport answers on HTTP :$($after.HTTP_PORT)." -ForegroundColor Green }
    else { Write-Host '[OK] Restarted on the same ports; other windows can reconnect.' -ForegroundColor Green }
}

function Get-RecoveryDesktopTransition {
    param([hashtable]$State,[hashtable]$States,[double]$Now,[int]$NoticeAfter=60)
    $kind=if ($States.claude.phase -eq 'healthy' -and $States.codex.phase -eq 'healthy') {'healthy'}else{'unavailable'}
    return (Get-RecoveryTransition -State $State -Sample @{kind=$kind} -Now $Now -NoticeAfter $NoticeAfter)
}
# Which outage events reach the desktop: auto = the terminal's quiet rule (an
# outage past NOTICE_AFTER, then its end; brief drops after sleep or a Wi-Fi
# change stay silent), verbose = every drop and recovery.
function Get-RecoveryDesktopNotice {
    param([string]$Mode,[string]$Event,[string]$Phase,[bool]$Warned)
    if ($Mode -eq 'verbose') { return @{Event=$Event;Warned=$Warned} }
    if ($Event -eq 'prolonged' -and -not $Warned) { return @{Event='prolonged';Warned=$true} }
    if ($Event -eq 'restored' -and $Phase -eq 'healthy' -and $Warned) { return @{Event='restored';Warned=$false} }
    return @{Event='none';Warned=$Warned}
}
function Get-RecoveryDesktopScope {
    param([hashtable]$States)
    if ($States.claude.phase -eq 'healthy' -and $States.codex.phase -ne 'healthy') {return 'Codex'}
    if ($States.codex.phase -eq 'healthy' -and $States.claude.phase -ne 'healthy') {return 'Claude'}
    return 'Claude and Codex'
}
function Get-RecoveryDesktopMessage {
    param([string]$Event,[string]$Providers)
    switch ($Event) {
        lost {return @{Title='Proxy connection lost';Body="${Providers}: reconnecting. Sessions stay open.";Icon='Warning';Tooltip='Proxy recovery: reconnecting';Event=$Event}}
        prolonged {return @{Title='Proxy still unavailable';Body="${Providers}: retrying for a prolonged outage. Keep waiting or exit normally; sessions stay open.";Icon='Warning';Tooltip='Proxy recovery: reconnecting';Event=$Event}}
        restored {return @{Title='Proxy connection restored';Body="${Providers}: connected again. Retry any failed request your CLI did not retry.";Icon='Info';Tooltip='Proxy recovery: connected';Event=$Event}}
        takeover {
            $pid_,$name,$port=("$Providers" -split '\|',3)
            return @{Title='Proxy port taken';Body="$(if ($name) {$name} else {'unknown'}) (PID $pid_) took port $port. Exit Claude/Codex sessions now.";Icon='Warning';Tooltip='Proxy port taken by another program';Event=$Event}}
        test {return @{Title='[TEST] Proxy desktop notifications';Body='This is a test. No proxy, network, or session was changed.';Icon='Info';Tooltip='Proxy notification test';Event=$Event}}
    }
    return $null
}
# Names shown to people: 'main' is the default connection, a node is its own
# name as written in the settings, and a chained node reads "sg via jp".
function Get-RecoveryDisplayName {
    param([string]$Slot)
    if (-not $Slot -or $Slot -eq 'main') {return 'Default'}
    $parts=($Slot -replace '^node-','') -split '-via-',2
    if ($parts.Count -gt 1) {return "$($parts[0]) via $($parts[1])"}
    return $parts[0]
}
# One record per running connection. Status is Connected, Connecting,
# Reconnecting or Problem; Detail says why and what to do when the worker knows.
function Get-RecoveryTrayConnections {
    param([string]$Root,[switch]$WithSessions)
    $rows=@(foreach ($dir in Get-ChildItem -LiteralPath $Root -Directory -ErrorAction SilentlyContinue) {
        try {
            $owner=[IO.File]::ReadAllText((Join-Path $dir.FullName 'owner.json')) | ConvertFrom-Json -ErrorAction Stop
            $process=Get-Process -Id ([int]$owner.ProcessId) -ErrorAction SilentlyContinue
            if (-not $process -or "$($process.StartTime.ToUniversalTime().Ticks)" -ne "$($owner.Started)") {continue}
            $cfg=[IO.File]::ReadAllText((Join-Path $dir.FullName 'descriptor.json')) | ConvertFrom-Json -ErrorAction Stop
            $phases=@{};$conflict=$false;$outage=0.0
            foreach ($provider in @('claude','codex')) {
                $phase='unknown'
                try {
                    $healthPath=Join-Path $dir.FullName "$provider.json"
                    $state=$null
                    if ([IO.File]::GetLastWriteTimeUtc($healthPath).Ticks -ge [long]$owner.Started) {
                        $state=[IO.File]::ReadAllText($healthPath) | ConvertFrom-Json -ErrorAction Stop
                    }
                    if ($state.failure_kind -eq 'conflict' -and $state.phase -ne 'healthy') {$phase='conflict';$conflict=$true}
                    elseif ($state.phase) {$phase=[string]$state.phase}
                    if ($phase -ne 'healthy' -and $state.outage_start -and $state.observed_at) {
                        $outage=[Math]::Max($outage,[double]$state.observed_at-[double]$state.outage_start)
                    }
                } catch {$phase='unknown'}
                $phases[$provider]=switch ($phase) {healthy {'Connected'} conflict {'Problem'} unknown {'Connecting'} default {'Reconnecting'}}
            }
            $status=if ($phases.claude -eq 'Connected' -and $phases.codex -eq 'Connected') {'Connected'}
                elseif ($phases.Values -contains 'Problem') {'Problem'}
                elseif ($phases.Values -contains 'Reconnecting') {'Reconnecting'} else {'Connecting'}
            $detail=''
            if ($status -ne 'Connected') {
                # Records older than this worker belong to an earlier run.
                $extra=@{}
                foreach ($name in @('takeover','ssh')) {
                    try {
                        $path=Join-Path $dir.FullName "$name.json"
                        if ([IO.File]::GetLastWriteTimeUtc($path).Ticks -ge [long]$owner.Started) {
                            $extra[$name]=[IO.File]::ReadAllText($path) | ConvertFrom-Json -ErrorAction Stop
                        }
                    } catch { }
                }
                $taken=$extra['takeover'];$sshClass=[string]$extra['ssh'].class
                if ($conflict -or $taken.Port) {
                    $status='Problem'
                    $detail=if ($taken.Port) {"Port $($taken.Port) is in use by $(if ($taken.Name) {$taken.Name} else {'another program'}). Close it, then reconnect."}
                        else {'A proxy port is in use by another program. Close it, then reconnect.'}
                }
                elseif ($sshClass -eq 'auth') {$status='Problem';$detail='The server refused your SSH key. Load the key (ssh-add), then reconnect.'}
                elseif ($sshClass -eq 'hostkey') {$status='Problem';$detail="The server's host key changed. Check with your administrator before you trust it."}
                elseif ($sshClass -eq 'forward') {$status='Problem';$detail='A proxy port is in use by another program. Close it, then reconnect.'}
                elseif ($sshClass -eq 'network') {$detail='Cannot reach the server. Retrying automatically.'}
            }
            $sessions=-1
            if ($WithSessions) {$sessions=[int](Get-RecoverySessionCount $dir.FullName)}
            [pscustomobject]@{Slot=$dir.Name;Name=(Get-RecoveryDisplayName $dir.Name)
                HTTP=$cfg.HTTP_PORT;SOCKS=$cfg.SOCKS_PORT;Claude=$phases.claude;Codex=$phases.codex;Status=$status
                Detail=$detail;Minutes=[int][Math]::Floor($outage/60);Sessions=$sessions
                OwnerId=[int]$owner.ProcessId;OwnerStarted=[string]$owner.Started}
        } catch { } # A stopping worker or a partially written record is skipped.
    })
    return $rows
}
# One line and one state for the header, the tray tooltip and the tray icon.
function Get-RecoveryTraySummary {
    param([object[]]$Connections)
    $on=@($Connections | Where-Object {$_ -and $_.Status -ne 'Off'})
    $connected=@($on | Where-Object {$_.Status -eq 'Connected'}).Count
    $problems=@($on | Where-Object {$_.Status -eq 'Problem'}).Count
    $state=if (-not $on.Count) {'off'} elseif ($problems) {'problem'} elseif ($connected -lt $on.Count) {'reconnecting'} else {'connected'}
    $text=if (-not $on.Count) {'Nothing connected'}
        elseif ($connected -eq $on.Count) {if ($on.Count -eq 1) {'Connected'} else {"All $($on.Count) connected"}}
        else {"$connected of $($on.Count) connected"}
    if ($problems -eq 1) {$text+=', 1 problem'} elseif ($problems -gt 1) {$text+=", $problems problems"}
    return @{State=$state;Text=$text;Connected=$connected;On=$on.Count;Problems=$problems}
}
function Get-RecoveryStatusText {
    param($Route)
    switch ([string]$Route.Status) {
        'Connected' {return 'Connected'}
        'Off' {return 'Off'}
        'Connecting' {return 'Connecting...'}
        'Problem' {
            if ($Route.Detail) {return [string]$Route.Detail}
            return 'Something is blocking this connection. Open its log for details.'
        }
    }
    $text=if ($Route.Claude -eq 'Connected' -and $Route.Codex -ne 'Connected') {'Codex is reconnecting'}
        elseif ($Route.Codex -eq 'Connected' -and $Route.Claude -ne 'Connected') {'Claude is reconnecting'}
        else {'Reconnecting'}
    if ([int]$Route.Minutes -ge 1) {$text+=" for $([int]$Route.Minutes) min"}
    if ($Route.Detail) {$text+=". $($Route.Detail)"}
    return $text
}
# The tray icon shows the overall state by shape as well as colour: tick,
# open arc, exclamation mark, or a hollow ring when nothing is connected.
function New-RecoveryTrayIcon {
    param([string]$State='off')
    Add-Type -AssemblyName System.Drawing -ErrorAction Stop
    $color=switch ($State) {connected {'#2DA44E'} reconnecting {'#D4A017'} problem {'#D1343B'} default {'#8C959F'}}
    $bitmap=New-Object Drawing.Bitmap 32,32
    $g=[Drawing.Graphics]::FromImage($bitmap)
    $fill=New-Object Drawing.SolidBrush ([Drawing.ColorTranslator]::FromHtml($color))
    $white=New-Object Drawing.Pen ([Drawing.Color]::White),4
    $ring=New-Object Drawing.Pen ([Drawing.ColorTranslator]::FromHtml($color)),4
    try {
        $g.SmoothingMode=[Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear([Drawing.Color]::Transparent)
        $white.StartCap=[Drawing.Drawing2D.LineCap]::Round;$white.EndCap=[Drawing.Drawing2D.LineCap]::Round
        $white.LineJoin=[Drawing.Drawing2D.LineJoin]::Round
        if ($State -in @('connected','reconnecting','problem')) {$g.FillEllipse($fill,2,2,28,28)}
        if ($State -eq 'connected') {
            $g.DrawLine($white,9,17,14,22);$g.DrawLine($white,14,22,23,11)
        } elseif ($State -eq 'reconnecting') {
            $g.DrawArc($white,9,9,14,14,300,270)
        } elseif ($State -eq 'problem') {
            $g.DrawLine($white,16,8,16,17);$g.FillEllipse([Drawing.Brushes]::White,13,20,6,6)
        } else {
            $g.DrawEllipse($ring,5,5,22,22)
        }
        # The handle lives as long as the icon; a tray owner keeps four at most.
        return [Drawing.Icon]::FromHandle($bitmap.GetHicon())
    } finally {$ring.Dispose();$white.Dispose();$fill.Dispose();$g.Dispose();$bitmap.Dispose()}
}
function Get-RecoveryDesktopPalette {
    param([string]$Theme='system')
    $dark=$Theme -eq 'dark'
    if ($Theme -eq 'system') {
        try {$dark=(Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme -eq 0} catch { }
    }
    if ($dark) {return @{Background='#101722';Surface='#192333';Card='#18212F';Stroke='#2B374B';Text='#F0F4FC';Muted='#9BAAC0';Accent='#A1ABFF';AccentWash='#252F52';Hover='#1F2B3F';Green='#71DFB1';GreenWash='#183C34';Amber='#F2C777';AmberWash='#463B27';Red='#FF9A9A';RedWash='#4A2630';NeutralWash='#273246'}}
    return @{Background='#F5F7FB';Surface='#FFFFFF';Card='#FFFFFF';Stroke='#E2E7F0';Text='#1B263B';Muted='#5C687D';Accent='#4F5BD5';AccentWash='#ECEEFF';Hover='#E9EDF4';Green='#127E5A';GreenWash='#E4F5ED';Amber='#8A5A0B';AmberWash='#FFF2D9';Red='#B3261E';RedWash='#FCE8E6';NeutralWash='#EDF0F5'}
}
# @@Name@@ in a XAML text becomes a theme brush that can change while it shows.
function ConvertTo-RecoveryXaml {
    param([string]$Xaml,[hashtable]$Palette,[string]$ResourceTag)
    $brushes=@(foreach ($key in $Palette.Keys) {
        $Xaml=$Xaml.Replace("@@$key@@","{DynamicResource Proxy$key}")
        '<SolidColorBrush x:Key="Proxy'+$key+'" Color="'+$Palette[$key]+'"/>'
    }) -join "`n"
    if ($ResourceTag) {$Xaml=$Xaml.Replace("<$ResourceTag>","<$ResourceTag>`n$brushes")}
    return $Xaml
}
function New-RecoveryStatusView {
    param([string]$Theme='system')
    Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase,WindowsFormsIntegration -ErrorAction Stop
    $palette=Get-RecoveryDesktopPalette $Theme
    $xaml=@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Claude Proxy" Width="420" Height="480" MinWidth="360" MinHeight="320"
        WindowStartupLocation="Manual" ResizeMode="CanResize" ShowInTaskbar="False" Topmost="True"
        Background="@@Background@@" Foreground="@@Text@@" FontFamily="Segoe UI" FontSize="14"
        UseLayoutRounding="True" SnapsToDevicePixels="True" TextOptions.TextFormattingMode="Display">
 <WindowChrome.WindowChrome><WindowChrome CaptionHeight="46" ResizeBorderThickness="6" GlassFrameThickness="0,0,0,1" CornerRadius="0" UseAeroCaptionButtons="False"/></WindowChrome.WindowChrome>
 <Window.Resources>
  <Style x:Key="ProxyFocus">
   <Setter Property="Control.Template"><Setter.Value><ControlTemplate>
    <Rectangle Margin="-3" RadiusX="10" RadiusY="10" Stroke="@@Accent@@" StrokeThickness="2"/>
   </ControlTemplate></Setter.Value></Setter>
  </Style>
  <Style TargetType="ScrollBar">
   <Setter Property="Width" Value="8"/><Setter Property="Background" Value="Transparent"/>
   <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
    <Track x:Name="PART_Track" IsDirectionReversed="True" Orientation="Vertical" Minimum="{TemplateBinding Minimum}" Maximum="{TemplateBinding Maximum}" Value="{TemplateBinding Value}" ViewportSize="{TemplateBinding ViewportSize}">
     <Track.DecreaseRepeatButton><RepeatButton Command="ScrollBar.PageUpCommand" Focusable="False"><RepeatButton.Template><ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate></RepeatButton.Template></RepeatButton></Track.DecreaseRepeatButton>
     <Track.Thumb><Thumb><Thumb.Template><ControlTemplate TargetType="Thumb"><Border x:Name="ThumbBorder" Background="@@Muted@@" Opacity="0.35" CornerRadius="3" Margin="2,0"/><ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="ThumbBorder" Property="Opacity" Value="0.65"/></Trigger></ControlTemplate.Triggers></ControlTemplate></Thumb.Template></Thumb></Track.Thumb>
     <Track.IncreaseRepeatButton><RepeatButton Command="ScrollBar.PageDownCommand" Focusable="False"><RepeatButton.Template><ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate></RepeatButton.Template></RepeatButton></Track.IncreaseRepeatButton>
    </Track>
   </ControlTemplate></Setter.Value></Setter>
  </Style>
  <Style x:Key="ProxyButton" TargetType="Button">
   <Setter Property="Foreground" Value="@@Text@@"/><Setter Property="Background" Value="@@Surface@@"/>
   <Setter Property="BorderBrush" Value="@@Stroke@@"/><Setter Property="BorderThickness" Value="1"/>
   <Setter Property="Padding" Value="14,6"/><Setter Property="MinHeight" Value="32"/>
   <Setter Property="FontSize" Value="13"/><Setter Property="FontWeight" Value="SemiBold"/>
   <Setter Property="FocusVisualStyle" Value="{StaticResource ProxyFocus}"/>
   <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
    <Grid>
     <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="8"/>
     <Border x:Name="Tint" Background="{TemplateBinding Foreground}" CornerRadius="8" Opacity="0"/>
     <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center" RecognizesAccessKey="False"/>
    </Grid>
    <ControlTemplate.Triggers>
     <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Tint" Property="Opacity" Value="0.08"/></Trigger>
     <Trigger Property="IsPressed" Value="True"><Setter TargetName="Tint" Property="Opacity" Value="0.16"/></Trigger>
     <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.45"/></Trigger>
    </ControlTemplate.Triggers>
   </ControlTemplate></Setter.Value></Setter>
  </Style>
  <Style TargetType="Button" BasedOn="{StaticResource ProxyButton}"/>
  <Style x:Key="ProxyPrimaryButton" TargetType="Button" BasedOn="{StaticResource ProxyButton}">
   <Setter Property="Background" Value="@@Accent@@"/><Setter Property="BorderBrush" Value="@@Accent@@"/>
   <Setter Property="Foreground" Value="@@Background@@"/>
  </Style>
  <Style x:Key="ProxyIconButton" TargetType="Button" BasedOn="{StaticResource ProxyButton}">
   <Setter Property="Background" Value="Transparent"/><Setter Property="BorderBrush" Value="Transparent"/>
   <Setter Property="Padding" Value="0"/><Setter Property="Width" Value="34"/><Setter Property="Height" Value="30"/><Setter Property="MinHeight" Value="30"/>
  </Style>
  <Style x:Key="ProxyPinButton" TargetType="ToggleButton">
   <Setter Property="Foreground" Value="@@Muted@@"/><Setter Property="Width" Value="34"/><Setter Property="Height" Value="30"/>
   <Setter Property="FocusVisualStyle" Value="{StaticResource ProxyFocus}"/>
   <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ToggleButton">
    <Grid>
     <Border x:Name="Face" Background="Transparent" CornerRadius="6"/>
     <Border x:Name="Tint" Background="{TemplateBinding Foreground}" CornerRadius="6" Opacity="0"/>
     <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
    </Grid>
    <ControlTemplate.Triggers>
     <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Tint" Property="Opacity" Value="0.08"/></Trigger>
     <Trigger Property="IsChecked" Value="True"><Setter TargetName="Face" Property="Background" Value="@@AccentWash@@"/><Setter Property="Foreground" Value="@@Accent@@"/></Trigger>
    </ControlTemplate.Triggers>
   </ControlTemplate></Setter.Value></Setter>
  </Style>
 </Window.Resources>
 <Border x:Name="Frame" BorderBrush="@@Stroke@@" BorderThickness="1">
  <Grid>
   <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
   <Grid Margin="18,8,8,6">
    <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
    <TextBlock Text="Claude Proxy" FontSize="13" FontWeight="SemiBold" Foreground="@@Muted@@" VerticalAlignment="Center"/>
    <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
     <ToggleButton x:Name="PinButton" Style="{StaticResource ProxyPinButton}" AutomationProperties.Name="Keep this window open" WindowChrome.IsHitTestVisibleInChrome="True">
      <Path Data="M 5,1 L 9,1 L 9,2 L 8.2,2 L 8.2,6 L 10,8 L 10,9 L 7.4,9 L 7.4,13 L 7,14 L 6.6,13 L 6.6,9 L 4,9 L 4,8 L 5.8,6 L 5.8,2 L 5,2 Z" Fill="{Binding Foreground, RelativeSource={RelativeSource AncestorType=ToggleButton}}"/>
     </ToggleButton>
     <Button x:Name="MinimizeButton" Style="{StaticResource ProxyIconButton}" ToolTip="Minimize" AutomationProperties.Name="Minimize" WindowChrome.IsHitTestVisibleInChrome="True" Visibility="Collapsed"><Path Data="M 0,0 L 10,0" Stroke="@@Muted@@" StrokeThickness="1.5"/></Button>
     <Button x:Name="CloseButton" Style="{StaticResource ProxyIconButton}" ToolTip="Close" AutomationProperties.Name="Close" WindowChrome.IsHitTestVisibleInChrome="True"><Path Data="M 0,0 L 9,9 M 9,0 L 0,9" Stroke="@@Muted@@" StrokeThickness="1.5"/></Button>
    </StackPanel>
   </Grid>
   <StackPanel Grid.Row="1" Margin="16,2,16,12" MaxWidth="860">
    <Border x:Name="Overview" Background="@@NeutralWash@@" CornerRadius="12" Padding="16,13,16,14">
     <Grid>
      <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
      <Ellipse x:Name="OverviewDot" Width="12" Height="12" Fill="@@Muted@@" Margin="0,6,12,0" VerticalAlignment="Top"/>
      <StackPanel Grid.Column="1">
       <TextBlock x:Name="Summary" FontSize="17" FontWeight="SemiBold" TextWrapping="Wrap" AutomationProperties.LiveSetting="Polite"/>
       <TextBlock x:Name="SummaryDetail" Foreground="@@Muted@@" FontSize="13" Margin="0,3,0,0" TextWrapping="Wrap"/>
      </StackPanel>
     </Grid>
    </Border>
    <Border x:Name="Notice" Background="@@AccentWash@@" CornerRadius="10" Padding="14,10" Margin="0,8,0,0" Visibility="Collapsed">
     <TextBlock x:Name="NoticeText" TextWrapping="Wrap" FontSize="13"/>
    </Border>
   </StackPanel>
   <ScrollViewer x:Name="Scroller" Grid.Row="2" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" CanContentScroll="False" Focusable="False" PanningMode="VerticalOnly" AutomationProperties.Name="Connections">
    <ScrollViewer.Template><ControlTemplate TargetType="ScrollViewer">
     <Grid Background="Transparent">
      <ScrollContentPresenter x:Name="PART_ScrollContentPresenter" CanContentScroll="{TemplateBinding CanContentScroll}" Content="{TemplateBinding Content}" ContentTemplate="{TemplateBinding ContentTemplate}" Margin="{TemplateBinding Padding}"/>
      <ScrollBar x:Name="PART_VerticalScrollBar" Orientation="Vertical" HorizontalAlignment="Right" Cursor="Arrow" Minimum="0" Maximum="{TemplateBinding ScrollableHeight}" ViewportSize="{TemplateBinding ViewportHeight}" Value="{Binding VerticalOffset, Mode=OneWay, RelativeSource={RelativeSource TemplatedParent}}" Visibility="{TemplateBinding ComputedVerticalScrollBarVisibility}"/>
     </Grid>
    </ControlTemplate></ScrollViewer.Template>
    <StackPanel x:Name="RowsPanel" Margin="16,0,16,4" MaxWidth="860"/>
   </ScrollViewer>
   <Border x:Name="Empty" Grid.Row="2" Background="@@Card@@" BorderBrush="@@Stroke@@" BorderThickness="1" CornerRadius="12" Padding="18,16" Margin="16,0,16,12" MaxWidth="860" VerticalAlignment="Top" Visibility="Collapsed">
    <StackPanel>
     <TextBlock x:Name="EmptyTitle" FontSize="15" FontWeight="SemiBold" TextWrapping="Wrap"/>
     <TextBlock x:Name="EmptyDetail" Foreground="@@Muted@@" FontSize="13" TextWrapping="Wrap" Margin="0,5,0,12"/>
     <Button x:Name="EmptyButton" Content="Copy command" HorizontalAlignment="Left"/>
    </StackPanel>
   </Border>
   <Border Grid.Row="3" BorderBrush="@@Stroke@@" BorderThickness="0,1,0,0" Padding="16,10,16,12">
    <StackPanel MaxWidth="860">
     <TextBlock x:Name="FooterMessage" FontSize="13" TextWrapping="Wrap" Margin="0,0,0,8" Visibility="Collapsed" AutomationProperties.LiveSetting="Polite"/>
     <DockPanel x:Name="FooterActions" LastChildFill="False">
      <Button x:Name="ReconnectAllButton" Content="Reconnect all" DockPanel.Dock="Left"/>
      <Button x:Name="LogsButton" Content="Open logs" DockPanel.Dock="Right"/>
     </DockPanel>
     <StackPanel x:Name="FooterConfirm" Visibility="Collapsed">
      <TextBlock x:Name="FooterConfirmText" TextWrapping="Wrap" FontSize="13"/>
      <StackPanel Orientation="Horizontal" Margin="0,10,0,0">
       <Button x:Name="FooterYes" Content="Reconnect all" Style="{StaticResource ProxyPrimaryButton}" Margin="0,0,8,0"/>
       <Button x:Name="FooterNo" Content="Cancel"/>
      </StackPanel>
     </StackPanel>
    </StackPanel>
   </Border>
  </Grid>
 </Border>
</Window>
'@
    $xaml=ConvertTo-RecoveryXaml $xaml $palette 'Window.Resources'
    $reader=New-Object Xml.XmlNodeReader ([xml]$xaml)
    try {$window=[Windows.Markup.XamlReader]::Load($reader)} finally {$reader.Close()}
    [Windows.Forms.Integration.ElementHost]::EnableModelessKeyboardInterop($window)
    $view=@{Window=$window;Palette=$palette;Theme=$Theme;CanManage=$true;Pinned=$false;Wide=$false
        Rows=@{};Order=@();Connections=@();Requests=(New-Object Collections.Queue);Jobs=(New-Object Collections.ArrayList)
        Task=$null;AskingAll=$false;Message='';MessageUntil=[datetime]::MinValue;LayoutDirty=$false;Refresh=$false
        Saved=@{Width=0.0;Height=0.0;Left=$null;Top=$null;Pinned=$false};Applied=$null
        ShownAt=[datetime]::MinValue;HiddenAt=[datetime]::MinValue;HiddenBy='';Exiting=$false;Closed=$false
        Animate=[bool][Windows.SystemParameters]::ClientAreaAnimation;Banner=''}
    foreach ($name in @('Frame','Overview','OverviewDot','Summary','SummaryDetail','PinButton','MinimizeButton','CloseButton','Notice','NoticeText','Scroller','RowsPanel','Empty','EmptyTitle','EmptyDetail','EmptyButton','FooterMessage','FooterActions','ReconnectAllButton','LogsButton','FooterConfirm','FooterConfirmText','FooterYes','FooterNo')) {$view[$name]=$window.FindName($name)}
    # Handlers only record what was asked; Step-RecoveryPanel acts on it.
    $view.CloseButton.add_Click({$view.Requests.Enqueue(@{Kind='hide'})}.GetNewClosure())
    $view.MinimizeButton.add_Click({$view.Window.WindowState=[Windows.WindowState]::Minimized}.GetNewClosure())
    $view.PinButton.add_Click({$view.Requests.Enqueue(@{Kind='pin'})}.GetNewClosure())
    $view.LogsButton.add_Click({$view.Requests.Enqueue(@{Kind='logs'})}.GetNewClosure())
    $view.ReconnectAllButton.add_Click({$view.Requests.Enqueue(@{Kind='reconnect-all'})}.GetNewClosure())
    $view.FooterYes.add_Click({$view.Requests.Enqueue(@{Kind='confirm-all'})}.GetNewClosure())
    $view.FooterNo.add_Click({$view.Requests.Enqueue(@{Kind='cancel-all'})}.GetNewClosure())
    $view.EmptyButton.add_Click({$view.Requests.Enqueue(@{Kind='copy-command'})}.GetNewClosure())
    $window.add_PreviewKeyDown({
        param($sender,$e)
        if ($e.Key -eq [Windows.Input.Key]::Escape) {$view.Requests.Enqueue(@{Kind='escape'});$e.Handled=$true}
    }.GetNewClosure())
    $window.add_Deactivated({$view.Requests.Enqueue(@{Kind='deactivated'})}.GetNewClosure())
    $window.add_SizeChanged({$view.LayoutDirty=$true}.GetNewClosure())
    $window.add_StateChanged({
        # A maximized borderless window extends past the screen edge by its frame.
        $inset=if ($view.Window.WindowState -eq [Windows.WindowState]::Maximized) {7} else {0}
        $view.Frame.Margin=New-Object Windows.Thickness $inset
    }.GetNewClosure())
    $window.add_Closed({$view.Closed=$true}.GetNewClosure())
    # Wheel and touchpad input glide to their target instead of jumping a
    # notch at a time. The list scrolls by pixel, never by whole row.
    $scroll=@{Viewer=$view.Scroller;Target=0.0;Current=0.0;Animate=$view.Animate
        Timer=(New-Object Windows.Threading.DispatcherTimer ([Windows.Threading.DispatcherPriority]::Render))}
    $scroll.Timer.Interval=[TimeSpan]::FromMilliseconds(15)
    $scroll.Timer.add_Tick({
        $limit=$scroll.Viewer.ScrollableHeight
        $scroll.Target=[Math]::Max(0.0,[Math]::Min($limit,$scroll.Target))
        $gap=$scroll.Target-$scroll.Current
        if ([Math]::Abs($gap) -lt 0.5) {$scroll.Current=$scroll.Target;$scroll.Timer.Stop()}
        else {$scroll.Current+=$gap*0.3}
        $scroll.Viewer.ScrollToVerticalOffset($scroll.Current)
    }.GetNewClosure())
    $view.Scroller.add_PreviewMouseWheel({
        param($sender,$e)
        $limit=$scroll.Viewer.ScrollableHeight
        if ($limit -le 0) {return}
        if (-not $scroll.Timer.IsEnabled) {$scroll.Current=$scroll.Viewer.VerticalOffset;$scroll.Target=$scroll.Current}
        $scroll.Target=[Math]::Max(0.0,[Math]::Min($limit,$scroll.Target-($e.Delta*0.6)))
        $e.Handled=$true
        if ($scroll.Animate) {$scroll.Timer.Start()}
        else {$scroll.Current=$scroll.Target;$scroll.Viewer.ScrollToVerticalOffset($scroll.Target)}
    }.GetNewClosure())
    $view.Scroll=$scroll
    return $view
}
function New-RecoveryStatusRow {
    param($View,[string]$Slot)
    $xaml=@'
<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Background="@@Card@@" BorderBrush="@@Stroke@@" BorderThickness="1" CornerRadius="12" Padding="16,13,16,14" Margin="0,0,0,8">
 <Grid>
  <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
  <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <TextBlock x:Name="Title" FontSize="15" FontWeight="SemiBold" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
  <Border x:Name="Badge" Grid.Column="1" Background="@@GreenWash@@" CornerRadius="10" Padding="9,4,10,4" Margin="10,0,0,0" HorizontalAlignment="Right" VerticalAlignment="Center">
   <StackPanel Orientation="Horizontal">
    <Grid Width="12" Height="12" Margin="0,0,6,0" VerticalAlignment="Center">
     <Ellipse x:Name="DotOn" Width="8" Height="8" Fill="@@Green@@"/>
     <Ellipse x:Name="DotOff" Width="8" Height="8" Stroke="@@Muted@@" StrokeThickness="1.5" Visibility="Collapsed"/>
     <Path x:Name="DotProblem" Data="M 6,1 L 11.5,11 L 0.5,11 Z" Fill="@@Red@@" Visibility="Collapsed"/>
     <Path x:Name="DotBusy" Width="12" Height="12" Data="M 6,1.5 A 4.5,4.5 0 1 1 1.5,6" Stroke="@@Amber@@" StrokeThickness="1.8" StrokeStartLineCap="Round" StrokeEndLineCap="Round" RenderTransformOrigin="0.5,0.5" Visibility="Collapsed">
      <Path.RenderTransform><RotateTransform/></Path.RenderTransform>
     </Path>
    </Grid>
    <TextBlock x:Name="BadgeText" FontSize="12" FontWeight="SemiBold" Foreground="@@Green@@" VerticalAlignment="Center"/>
   </StackPanel>
  </Border>
  <WrapPanel x:Name="Info" Grid.Row="1" Grid.ColumnSpan="2" Margin="0,7,0,0" VerticalAlignment="Center">
   <StackPanel Orientation="Horizontal" Margin="0,2,18,0">
    <Ellipse x:Name="ClaudeDot" Width="7" Height="7" Margin="0,1,6,0" VerticalAlignment="Center" Fill="@@Muted@@"/>
    <TextBlock Text="Claude" Foreground="@@Muted@@" FontSize="13"/>
    <TextBlock x:Name="Claude" FontSize="13" Margin="5,0,0,0"/>
   </StackPanel>
   <StackPanel Orientation="Horizontal" Margin="0,2,18,0">
    <Ellipse x:Name="CodexDot" Width="7" Height="7" Margin="0,1,6,0" VerticalAlignment="Center" Fill="@@Muted@@"/>
    <TextBlock Text="Codex" Foreground="@@Muted@@" FontSize="13"/>
    <TextBlock x:Name="Codex" FontSize="13" Margin="5,0,0,0"/>
   </StackPanel>
   <TextBlock x:Name="Ports" Foreground="@@Muted@@" FontSize="13" Margin="0,2,0,0" Visibility="Collapsed"/>
  </WrapPanel>
  <TextBlock x:Name="Status" Grid.Row="2" Grid.ColumnSpan="2" FontSize="13" TextWrapping="Wrap" Margin="0,8,0,0" Visibility="Collapsed"/>
  <Grid x:Name="Actions" Grid.Row="3" Grid.ColumnSpan="2" Margin="0,12,0,0">
   <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
   <Button x:Name="Primary" Content="Disconnect" Margin="0,0,8,0"/>
   <Button x:Name="Reconnect" Grid.Column="1" Content="Reconnect"/>
   <Button x:Name="More" Grid.Column="3" Padding="0" Width="38" Margin="8,0,0,0" ToolTip="More actions" AutomationProperties.Name="More actions">
    <StackPanel Orientation="Horizontal">
     <Ellipse Width="3" Height="3" Margin="1.5,0" Fill="@@Muted@@"/><Ellipse Width="3" Height="3" Margin="1.5,0" Fill="@@Muted@@"/><Ellipse Width="3" Height="3" Margin="1.5,0" Fill="@@Muted@@"/>
    </StackPanel>
   </Button>
  </Grid>
  <Border x:Name="ConfirmPanel" Grid.Row="4" Grid.ColumnSpan="2" Background="@@AccentWash@@" CornerRadius="10" Padding="14,12" Margin="0,12,0,0" Visibility="Collapsed">
   <StackPanel>
    <TextBlock x:Name="ConfirmText" TextWrapping="Wrap" FontSize="13"/>
    <StackPanel Orientation="Horizontal" Margin="0,10,0,0">
     <Button x:Name="ConfirmYes" Style="{DynamicResource ProxyPrimaryButton}" Margin="0,0,8,0"/>
     <Button x:Name="ConfirmNo" Content="Cancel"/>
    </StackPanel>
   </StackPanel>
  </Border>
 </Grid>
</Border>
'@
    foreach ($key in $View.Palette.Keys) {$xaml=$xaml.Replace("@@$key@@","{DynamicResource Proxy$key}")}
    $root=[Windows.Markup.XamlReader]::Parse($xaml)
    $row=@{Root=$root;Slot=$Slot;Data=$null;Busy='';Asking='';Error='';ErrorUntil=[datetime]::MinValue;Note='';NoteUntil=[datetime]::MinValue;Spinning=$false;Emphasis=$null;Wide=$null}
    foreach ($name in @('Title','Badge','BadgeText','DotOn','DotOff','DotProblem','DotBusy','Info','Claude','ClaudeDot','Codex','CodexDot','Ports','Status','Actions','Primary','Reconnect','More','ConfirmPanel','ConfirmText','ConfirmYes','ConfirmNo')) {$row[$name]=$root.FindName($name)}
    $row.Primary.add_Click({$View.Requests.Enqueue(@{Kind='toggle';Slot=$Slot})}.GetNewClosure())
    $row.Reconnect.add_Click({$View.Requests.Enqueue(@{Kind='reconnect';Slot=$Slot})}.GetNewClosure())
    $row.More.add_Click({$View.Requests.Enqueue(@{Kind='more';Slot=$Slot})}.GetNewClosure())
    $row.ConfirmYes.add_Click({$View.Requests.Enqueue(@{Kind='confirm';Slot=$Slot})}.GetNewClosure())
    $row.ConfirmNo.add_Click({$View.Requests.Enqueue(@{Kind='cancel';Slot=$Slot})}.GetNewClosure())
    return $row
}
function Update-RecoveryStatusRow {
    param($View,$Row)
    $data=$Row.Data
    if (-not $data) {return}
    $name=[string]$data.Name
    $on=$data.Status -ne 'Off'
    $busy=[string]$Row.Busy
    $wide=[bool]$View.Wide
    $manage=[bool]$View.CanManage
    $asking=[string]$Row.Asking
    # One badge per connection says what it is doing, by shape, word and colour.
    $kind='busy';$tone='Amber';$label='Reconnecting'
    if ($busy -eq 'connect') {$tone='Accent';$label='Connecting...'}
    elseif ($busy -eq 'reconnect') {$tone='Accent';$label='Reconnecting...'}
    elseif ($busy) {$tone='Accent';$label='Disconnecting...'}
    elseif ($data.Status -eq 'Problem') {$kind='problem';$tone='Red';$label='Problem'}
    elseif ($Row.Error) {$kind='problem';$tone='Red';$label='Failed'}
    elseif ($data.Status -eq 'Connected') {$kind='on';$tone='Green';$label='Connected'}
    elseif ($data.Status -eq 'Off') {$kind='off';$tone='Neutral';$label='Off'}
    elseif ($data.Status -eq 'Connecting') {$label='Connecting'}
    $ink=if ($tone -eq 'Neutral') {'ProxyMuted'} else {"Proxy$tone"}
    $Row.Badge.SetResourceReference([Windows.Controls.Border]::BackgroundProperty,"Proxy$($tone)Wash")
    $Row.BadgeText.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty,$ink)
    $Row.BadgeText.Text=$label
    $Row.Root.SetResourceReference([Windows.Controls.Border]::BorderBrushProperty,$(if ($kind -eq 'problem') {'ProxyRed'} else {'ProxyStroke'}))
    $Row.DotOn.Visibility=if ($kind -eq 'on') {'Visible'} else {'Collapsed'}
    $Row.DotOff.Visibility=if ($kind -eq 'off') {'Visible'} else {'Collapsed'}
    $Row.DotProblem.Visibility=if ($kind -eq 'problem') {'Visible'} else {'Collapsed'}
    $Row.DotBusy.Visibility=if ($kind -eq 'busy') {'Visible'} else {'Collapsed'}
    $Row.DotBusy.SetResourceReference([Windows.Shapes.Shape]::StrokeProperty,$ink)
    if (($kind -eq 'busy') -ne $Row.Spinning) {
        $Row.Spinning=($kind -eq 'busy')
        $turn=$null
        if ($Row.Spinning -and $View.Animate) {
            $turn=New-Object Windows.Media.Animation.DoubleAnimation(0.0,360.0,(New-Object Windows.Duration([TimeSpan]::FromSeconds(1.1))))
            $turn.RepeatBehavior=[Windows.Media.Animation.RepeatBehavior]::Forever
        }
        try {$Row.DotBusy.RenderTransform.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty,$turn)} catch { }
    }
    # The line under the name appears only when it adds to the badge: the cause
    # of a problem, which side is reconnecting, or the result of an action.
    $text='';$shade='Muted'
    if ($busy) { }
    elseif ($Row.Error) {$text=[string]$Row.Error;$shade='Red'}
    elseif ($Row.Note -and [datetime]::UtcNow -lt $Row.NoteUntil) {$text=[string]$Row.Note}
    else {
        $text=Get-RecoveryStatusText $data
        if ($text -in @('Connected','Off','Connecting...','Reconnecting')) {$text=''}
        if ($data.Status -eq 'Problem') {$shade='Red'} elseif ($data.Status -eq 'Reconnecting') {$shade='Amber'}
    }
    $Row.Title.Text=$name
    foreach ($provider in @('Claude','Codex')) {
        $value=[string]$data.$provider
        $paint=switch ($value) {'Connected' {'ProxyGreen'} 'Reconnecting' {'ProxyAmber'} 'Connecting' {'ProxyAmber'} 'Problem' {'ProxyRed'} default {'ProxyMuted'}}
        $Row[$provider].Text=$value
        $Row[$provider].SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty,$paint)
        $Row["$($provider)Dot"].SetResourceReference([Windows.Shapes.Shape]::FillProperty,$paint)
    }
    $Row.Ports.Text=if ($data.HTTP) {"HTTP $($data.HTTP) / SOCKS $($data.SOCKS)"} else {''}
    $Row.Ports.Visibility=if ($wide -and $data.HTTP) {'Visible'} else {'Collapsed'}
    $Row.Info.Visibility=if ($on) {'Visible'} else {'Collapsed'}
    if ($asking) {
        $n=if ($null -ne $data.Sessions) {[int]$data.Sessions} else {-1}
        $impact=if ($n -eq 0) {'No Claude or Codex session is using it right now.'}
            elseif ($asking -eq 'disconnect') {
                if ($n -gt 1) {"$n open sessions will lose their connection."} elseif ($n -eq 1) {'1 open session will lose its connection.'} else {'Apps using it will lose their connection.'}
            } else {
                if ($n -gt 1) {"$n open sessions will pause until it is back."} elseif ($n -eq 1) {'1 open session will pause until it is back.'} else {'Apps using it will pause until it is back.'}
            }
        $verb=if ($asking -eq 'disconnect') {'Disconnect'} else {'Reconnect'}
        $Row.ConfirmText.Text="$verb $($name)? $impact"
        $Row.ConfirmYes.Content=$verb
    }
    $Row.ConfirmPanel.Visibility=if ($asking) {'Visible'} else {'Collapsed'}
    $Row.Status.Text=$text
    $Row.Status.SetResourceReference([Windows.Controls.TextBlock]::ForegroundProperty,"Proxy$shade")
    $Row.Status.Visibility=if ($text -and -not $asking) {'Visible'} else {'Collapsed'}
    # Every action is a labelled button on the card. The one that fixes the
    # card's current state is filled: Connect when off, Reconnect on a problem.
    $act=if ($on) {'Disconnect'} else {'Connect'}
    $emphasis=if (-not $on) {'connect'} elseif ($kind -eq 'problem') {'reconnect'} else {''}
    if ($Row.Emphasis -ne $emphasis) {
        $Row.Emphasis=$emphasis
        $Row.Primary.SetResourceReference([Windows.FrameworkElement]::StyleProperty,$(if ($emphasis -eq 'connect') {'ProxyPrimaryButton'} else {'ProxyButton'}))
        $Row.Reconnect.SetResourceReference([Windows.FrameworkElement]::StyleProperty,$(if ($emphasis -eq 'reconnect') {'ProxyPrimaryButton'} else {'ProxyButton'}))
    }
    $Row.Primary.Content=$act
    $Row.Primary.IsEnabled=-not $busy
    $Row.Reconnect.IsEnabled=-not $busy
    $Row.Reconnect.Visibility=if ($on) {'Visible'} else {'Collapsed'}
    $Row.Actions.Visibility=if ($manage -and -not $asking) {'Visible'} else {'Collapsed'}
    # A wide card puts its actions beside the details instead of under them.
    if ($Row.Wide -ne $wide) {
        $Row.Wide=$wide
        [Windows.Controls.Grid]::SetRow($Row.Actions,$(if ($wide) {1} else {3}))
        [Windows.Controls.Grid]::SetColumn($Row.Actions,$(if ($wide) {1} else {0}))
        [Windows.Controls.Grid]::SetColumnSpan($Row.Actions,$(if ($wide) {1} else {2}))
        [Windows.Controls.Grid]::SetColumnSpan($Row.Info,$(if ($wide) {1} else {2}))
        if ($wide) {
            $Row.Actions.Margin=New-Object Windows.Thickness 16,8,0,0
            $Row.Actions.HorizontalAlignment=[Windows.HorizontalAlignment]::Right
        } else {
            $Row.Actions.Margin=New-Object Windows.Thickness 0,12,0,0
            $Row.Actions.HorizontalAlignment=[Windows.HorizontalAlignment]::Stretch
        }
    }
    $state=if ($text) {"$label. $text"} else {$label}
    [Windows.Automation.AutomationProperties]::SetName($Row.Primary,"$act $name")
    [Windows.Automation.AutomationProperties]::SetHelpText($Row.Primary,$state)
    [Windows.Automation.AutomationProperties]::SetName($Row.Reconnect,"Reconnect $name")
    [Windows.Automation.AutomationProperties]::SetName($Row.More,"More actions for $name")
}
function Update-RecoveryStatusFooter {
    param($View)
    $onCount=@($View.Connections | Where-Object {$_ -and $_.Status -ne 'Off'}).Count
    if (-not $onCount) {$View.AskingAll=$false}
    $asking=[bool]$View.AskingAll
    $View.FooterActions.Visibility=if ($asking) {'Collapsed'} else {'Visible'}
    $View.FooterConfirm.Visibility=if ($asking) {'Visible'} else {'Collapsed'}
    $View.ReconnectAllButton.Visibility=if ($View.CanManage) {'Visible'} else {'Hidden'}
    $View.ReconnectAllButton.IsEnabled=($onCount -gt 0 -and -not $View.Task -and -not $View.Jobs.Count)
    $what=if ($onCount -eq 1) {'the connection'} else {"all $onCount connections"}
    $View.FooterConfirmText.Text="Reconnect $($what)? Open sessions pause until each one is back."
    if ($View.Message -and [datetime]::UtcNow -ge $View.MessageUntil) {$View.Message=''}
    $View.FooterMessage.Text=[string]$View.Message
    $View.FooterMessage.Visibility=if ($View.Message) {'Visible'} else {'Collapsed'}
}
# Narrow stacks each card's actions under its details; from 560 px they sit
# beside them and the card also shows the ports.
function Set-RecoveryStatusLayout {
    param($View,[double]$Width=0)
    if ($Width -le 0) {$Width=if ($View.Window.ActualWidth -gt 0) {$View.Window.ActualWidth} else {$View.Window.Width}}
    $wide=$Width -ge 560
    if ($wide -eq $View.Wide) {return}
    $View.Wide=$wide
    foreach ($row in @($View.Rows.Values)) {Update-RecoveryStatusRow $View $row}
    Update-RecoveryStatusFooter $View
}
function Update-RecoveryStatusView {
    param($View,[object[]]$Connections)
    $palette=Get-RecoveryDesktopPalette $View.Theme
    if ($palette.Background -ne $View.Palette.Background) {
        $converter=New-Object Windows.Media.BrushConverter
        foreach ($key in $palette.Keys) {$View.Window.Resources["Proxy$key"]=$converter.ConvertFromString($palette[$key])}
        $View.Palette=$palette
    }
    $rows=@($Connections | Where-Object {$_ -and $_.Slot})
    $View.Connections=$rows
    $order=@($rows | ForEach-Object {[string]$_.Slot})
    foreach ($slot in @($View.Rows.Keys)) {
        if ($order -notcontains $slot) {$View.Rows.Remove($slot)}
    }
    foreach ($data in $rows) {
        $slot=[string]$data.Slot
        $row=$View.Rows[$slot]
        if (-not $row) {$row=New-RecoveryStatusRow $View $slot;$View.Rows[$slot]=$row}
        $row.Data=$data
        if ($data.Status -eq 'Off') {$row.Asking=''}
        Update-RecoveryStatusRow $View $row
    }
    # Rows are updated in place, so the list keeps its scroll position and focus.
    if (($order -join '|') -ne ($View.Order -join '|')) {
        $View.RowsPanel.Children.Clear()
        foreach ($slot in $order) {$null=$View.RowsPanel.Children.Add($View.Rows[$slot].Root)}
        $View.Order=$order
    }
    $summary=Get-RecoveryTraySummary $rows
    $View.Summary.Text=$summary.Text
    $tone=switch ($summary.State) {'connected' {'Green'} 'reconnecting' {'Amber'} 'problem' {'Red'} default {'Neutral'}}
    $View.Overview.SetResourceReference([Windows.Controls.Border]::BackgroundProperty,"Proxy$($tone)Wash")
    $View.OverviewDot.SetResourceReference([Windows.Shapes.Shape]::FillProperty,$(if ($tone -eq 'Neutral') {'ProxyMuted'} else {"Proxy$tone"}))
    $detail=switch ($summary.State) {
        'connected' {'A dropped connection reconnects automatically.'}
        'reconnecting' {'Reconnecting automatically. Nothing to do yet.'}
        'problem' {'See the connection marked Problem below.'}
        default {if ($rows.Count -and $View.CanManage) {'Choose Connect on a connection below.'} else {''}}
    }
    $View.SummaryDetail.Text=[string]$detail
    $View.SummaryDetail.Visibility=if ($detail) {'Visible'} else {'Collapsed'}
    if ($rows.Count) {
        $View.Empty.Visibility='Collapsed';$View.Scroller.Visibility='Visible'
    } else {
        $View.Scroller.Visibility='Collapsed';$View.Empty.Visibility='Visible'
        if ($View.CanManage) {
            $View.EmptyTitle.Text='No connections set up yet'
            $View.EmptyDetail.Text='Run  proxy-nodes -refresh  in PowerShell to add them.'
            $View.EmptyButton.Visibility='Visible'
        } else {
            $View.EmptyTitle.Text='No connection is running'
            $View.EmptyDetail.Text='Your administrator manages the shared proxy on this PC.'
            $View.EmptyButton.Visibility='Collapsed'
        }
    }
    $note=if ($View.Banner) {[string]$View.Banner}
        elseif (-not $View.CanManage) {'Managed by your administrator. You can see the status here but not change it.'} else {''}
    $View.NoticeText.Text=$note
    $View.Notice.Visibility=if ($note) {'Visible'} else {'Collapsed'}
    Set-RecoveryStatusLayout $View
    Update-RecoveryStatusFooter $View
}
function New-RecoveryMenu {
    param([object[]]$Items,[string]$Theme='system')
    Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase -ErrorAction Stop
    $xaml=@'
<ContextMenu xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
 xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Placement="MousePoint"
 FontFamily="Segoe UI" FontSize="14" MinWidth="230" Background="@@Surface@@" Foreground="@@Text@@" BorderBrush="@@Stroke@@">
 <ContextMenu.Resources>
  <Style TargetType="MenuItem">
   <Setter Property="Foreground" Value="@@Text@@"/>
   <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="MenuItem">
    <Border x:Name="Row" Background="Transparent" Padding="10,7" CornerRadius="6">
     <Grid>
      <Grid.ColumnDefinitions><ColumnDefinition Width="20"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <ContentPresenter ContentSource="Icon" HorizontalAlignment="Left" VerticalAlignment="Center"/>
      <ContentPresenter Grid.Column="1" ContentSource="Header" RecognizesAccessKey="False" VerticalAlignment="Center"/>
      <TextBlock Grid.Column="2" Text="{TemplateBinding InputGestureText}" Foreground="@@Muted@@" FontSize="12" Margin="24,0,0,0" VerticalAlignment="Center"/>
     </Grid>
    </Border>
    <ControlTemplate.Triggers>
     <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="Row" Property="Background" Value="@@Hover@@"/></Trigger>
     <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.5"/></Trigger>
    </ControlTemplate.Triggers>
   </ControlTemplate></Setter.Value></Setter>
  </Style>
  <Style x:Key="{x:Static MenuItem.SeparatorStyleKey}" TargetType="Separator">
   <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Separator">
    <Border Height="1" Background="@@Stroke@@" Margin="8,4"/>
   </ControlTemplate></Setter.Value></Setter>
  </Style>
 </ContextMenu.Resources>
 <ContextMenu.Template><ControlTemplate TargetType="ContextMenu">
  <Border Margin="8" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="8" Padding="5">
   <Border.Effect><DropShadowEffect BlurRadius="12" ShadowDepth="2" Opacity="0.22"/></Border.Effect>
   <ItemsPresenter KeyboardNavigation.DirectionalNavigation="Cycle"/>
  </Border>
 </ControlTemplate></ContextMenu.Template>
</ContextMenu>
'@
    $xaml=ConvertTo-RecoveryXaml $xaml (Get-RecoveryDesktopPalette $Theme) 'ContextMenu.Resources'
    $menu=[Windows.Markup.XamlReader]::Parse($xaml)
    foreach ($entry in $Items) {
        if (-not $entry) {continue}
        if ($entry.Separator) {$null=$menu.Items.Add((New-Object Windows.Controls.Separator));continue}
        $item=New-Object Windows.Controls.MenuItem
        $item.Header=[string]$entry.Header;$item.Tag=[string]$entry.Tag
        if ($entry.Hint) {$item.InputGestureText=[string]$entry.Hint}
        if ($entry.ContainsKey('Enabled')) {$item.IsEnabled=[bool]$entry.Enabled}
        if ($entry.Bold) {$item.FontWeight=[Windows.FontWeights]::SemiBold}
        if ($entry.Dot) {
            $dot=New-Object Windows.Shapes.Ellipse
            $dot.Width=8;$dot.Height=8
            $dot.SetResourceReference([Windows.Shapes.Shape]::FillProperty,"Proxy$($entry.Dot)")
            $item.Icon=$dot
        }
        [Windows.Automation.AutomationProperties]::SetName($item,"$($entry.Header) $($entry.Hint)".Trim())
        $null=$menu.Items.Add($item)
    }
    # The comma keeps PowerShell from unrolling the menu into its items.
    return ,$menu
}
# Right-click menu: every connection with its state, then the panel actions.
# Choosing a connection opens the panel on it; nothing is dropped from here.
function New-RecoveryTrayMenu {
    param([object[]]$Connections,[string]$Theme='system')
    $rows=@($Connections | Where-Object {$_ -and $_.Slot})
    $items=@()
    foreach ($row in $rows) {
        $dot=switch ([string]$row.Status) {'Connected' {'Green'} 'Problem' {'Red'} 'Off' {'Muted'} default {'Amber'}}
        $items+=@{Header=[string]$row.Name;Hint=[string]$row.Status;Dot=$dot;Tag="toggle:$($row.Slot)"}
    }
    if ($items.Count) {$items+=@{Separator=$true}}
    $on=@($rows | Where-Object {$_.Status -ne 'Off'}).Count
    $items+=@{Header='Open Claude Proxy';Tag='status';Bold=$true}
    $items+=@{Header='Reconnect all';Tag='reconnect-all';Enabled=($on -gt 0)}
    $items+=@{Header='Open logs';Tag='logs'}
    $items+=@{Separator=$true}
    $items+=@{Header='Reset window size';Tag='reset'}
    $items+=@{Header='Hide tray icon';Tag='hide'}
    return ,(New-RecoveryMenu -Items $items -Theme $Theme)
}
# A tray menu closes on a click elsewhere only while its thread owns the active
# window, so a 1 px transparent window holds the focus for as long as it is open.
function Show-RecoveryTrayMenu {
    param($Menu)
    try {
        $anchor=New-Object Windows.Window
        $anchor.WindowStyle=[Windows.WindowStyle]::None;$anchor.AllowsTransparency=$true
        $anchor.Background=[Windows.Media.Brushes]::Transparent;$anchor.ResizeMode=[Windows.ResizeMode]::NoResize
        $anchor.ShowInTaskbar=$false;$anchor.Topmost=$true;$anchor.Width=1;$anchor.Height=1
        $opened=[Diagnostics.Stopwatch]::StartNew()
        $anchor.add_Deactivated({if ($opened.ElapsedMilliseconds -gt 200) {$Menu.IsOpen=$false}}.GetNewClosure())
        $Menu.add_Closed({try {$anchor.Close()} catch { }}.GetNewClosure())
        $anchor.Show()
        $null=$anchor.Activate()
    } catch { } # Without the anchor the menu still opens; it then closes on a choice or Esc.
    $Menu.IsOpen=$true
}
# Connections for the tray menu: the running ones, plus the ones the panel last
# listed as off (the tray thread cannot read the settings itself).
function Get-RecoveryTrayRoutes {
    param([string]$Root,[string]$Directory)
    $rows=@(Get-RecoveryTrayConnections $Root)
    $seen=@{}
    foreach ($row in $rows) {$seen[[string]$row.Slot]=$true}
    try {
        $cached=[IO.File]::ReadAllText((Join-Path $Directory 'routes.cache')) | ConvertFrom-Json -ErrorAction Stop
        foreach ($entry in @($cached)) {
            $slot=[string]$entry.Slot
            if ($slot -notmatch '^(main|node-[A-Za-z0-9][A-Za-z0-9._-]*)$' -or $seen.ContainsKey($slot)) {continue}
            $seen[$slot]=$true
            $rows+=[pscustomobject]@{Slot=$slot;Name=(Get-RecoveryDisplayName $slot);Status='Off';Claude='Off';Codex='Off';Detail='';Minutes=0;Sessions=0}
        }
    } catch { } # No panel has run yet: only running connections are listed.
    return @($rows | Sort-Object Slot)
}

function Get-RecoveryPanelRoutes {
    $active=@(Get-RecoveryTrayConnections (Get-RecoveryRoot) -WithSessions)
    if (Test-RecoverySharedProxy) {return $active}
    $catalogue=@(Get-ProxyNodes)
    $names=@($catalogue | Where-Object {Test-NodeProvisioned $_.Host} | ForEach-Object {$_.Name})
    $names+=@(Get-ChildItem -LiteralPath (Get-RecoveryRoot) -Directory -Filter 'node-*' -ErrorAction SilentlyContinue |
        Where-Object {Test-Path -LiteralPath (Join-Path $_.FullName 'descriptor.json')} | ForEach-Object {$_.Name.Substring(5)})
    $names+=@($script:NODE_PORTS.Keys)
    $slots=@('main')+@($names | Where-Object {$_ -match '^[A-Za-z0-9][A-Za-z0-9._-]*$'} | Sort-Object -Unique | ForEach-Object {"node-$_"})
    $bySlot=@{}
    foreach ($route in $active) {$bySlot[$route.Slot]=$route}
    foreach ($slot in $slots) {
        if ($bySlot.ContainsKey($slot)) {continue}
        if ($slot -ne 'main') {
            $name=$slot.Substring(5)
            $node=$catalogue | Where-Object {$_.Name -eq $name -or (-not $_.Gateway -and $_.Alias -eq $name)} | Select-Object -First 1
            if ($node) {
                if ($node.Name -ne $name -or -not (Test-NodeProvisioned $node.Host)) {continue}
            } elseif (-not (Test-SshAlias $name)) {continue}
        }
        $bySlot[$slot]=[pscustomobject]@{Slot=$slot;Name=(Get-RecoveryDisplayName $slot)
            Status='Off';Claude='Off';Codex='Off';Detail='';Minutes=0;Sessions=0}
    }
    foreach ($slot in $bySlot.Keys | Sort-Object) {$bySlot[$slot]}
}

function Invoke-RecoveryPanelAction {
    param([ValidateSet('connect','reconnect','disconnect')][string]$Action,[string]$Slot,[int]$OwnerId,[string]$OwnerStarted)
    if ($Slot -notmatch '^(main|node-[A-Za-z0-9][A-Za-z0-9._-]*)$') {throw 'Choose a valid connection.'}
    if (Test-RecoverySharedProxy) {throw 'This PC uses a shared proxy managed by its administrator.'}
    if (-not (Test-RecoveryOperation)) {
        Invoke-RecoveryOperation -Operation 'Invoke-RecoveryPanelAction' -Parameters $PSBoundParameters
        return
    }
    $dir=Join-Path (Get-RecoveryRoot) $Slot
    if ($Action -eq 'connect') {
        if (Test-RecoveryOwner $dir) {return 'This connection is already on.'}
        if (-not $script:TUNNEL_WATCHDOG) {throw 'Automatic recovery is off. Turn it on with proxy-config, then try again.'}
        if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {throw 'OpenSSH Client is missing. Install it in Windows Optional Features, then try again.'}
        if ($Slot -eq 'main') {
            Assert-ProxyRestartPorts @{Slot='main';HTTP_PORT=$script:HTTP_PORT;SOCKS_PORT=$script:SOCKS_PORT}
            $null=Start-RecoverySlot 'main' -RequireFreePorts
        } else {
            $name=$Slot.Substring(5)
            if ((Get-NodeSlot $name) -ne $Slot) {throw 'This connection is no longer in your settings.'}
            $catalogue=Find-ProxyNode $name
            if ($catalogue -and -not (Confirm-NodeAlias $catalogue)) {throw 'The SSH settings for this connection could not be prepared.'}
            $context=Get-NodeContext $name
            if (-not $context) {throw 'This connection could not use its configured ports.'}
            Assert-ProxyRestartPorts $context
            $null=Use-NodeContext $context {Start-RecoverySlot $Slot -RequireFreePorts}
        }
    } else {
        $current=Get-RecoveryStatus $dir owner
        if ($current.ProcessId -ne $OwnerId -or $current.Started -ne $OwnerStarted -or -not (Test-RecoveryOwner $dir)) {
            throw 'This connection changed a moment ago. Try again.'
        }
        if ($Action -eq 'reconnect') {
            # Hold the operation lock across stop/start, using the same ports
            # and SSH settings the running worker was using.
            $descriptor=Get-RecoveryStatus $dir descriptor
            if (-not $descriptor.HTTP_PORT -or -not $descriptor.SOCKS_PORT) {throw 'Could not read the running connection settings.'}
            Use-RecoveryDescriptor $descriptor $script:CONF_KEYS
            Assert-ProxyRestartPorts @{Slot=$Slot;HTTP_PORT=$script:HTTP_PORT;SOCKS_PORT=$script:SOCKS_PORT}
            $ssh=Get-RecoveryStatus $dir sshpid
            $ownedSsh=0
            if ($ssh.Pid -and (Test-RecoveryProcess $ssh.Pid $ssh.Started)) {$ownedSsh=$ssh.Pid}
            $conflict=Test-RecoveryPortConflict $ownedSsh
            if ($conflict) {throw "Port $($conflict.Port) is already in use. Close the app using it and try again."}
        }
        Stop-RecoveryOwner $dir
        if ($Action -eq 'disconnect') {return 'Turned off.'}
        $null=Start-RecoverySlot $Slot -RequireFreePorts
    }
    if (-not (Test-RecoveryOwner $dir)) {throw 'The connection did not start. Open its log for details.'}
    return 'Started.'
}

function Start-RecoveryPanelProcess {
    param([string]$ProfilePath)
    if (-not $ProfilePath -or -not (Test-Path -LiteralPath $ProfilePath)) {throw 'The installed proxy script could not be found.'}
    $engine=Join-Path $PSHOME $(if ($PSVersionTable.PSEdition -eq 'Core') {'pwsh.exe'} else {'powershell.exe'})
    Start-Process -FilePath $engine -WindowStyle Hidden -ArgumentList @('-NoProfile','-STA','-ExecutionPolicy','Bypass','-File',('"' + $ProfilePath + '"'),'-RecoveryPanel')
}
# Open the panel, optionally with something to do (toggle a connection,
# reconnect all, reset the window). A panel that is already running answers at
# once; otherwise one is started and reads the same request.
function Send-RecoveryPanelRequest {
    param([string]$Directory,[string]$ProfilePath,[string]$Kind='show',[string]$Slot='')
    if ($Kind -ne 'show') {
        $dest=Join-Path $Directory 'panel.request'
        $tmp="$dest.$([guid]::NewGuid().ToString('N'))"
        try {
            [IO.File]::WriteAllText($tmp,(@{Kind=$Kind;Slot=$Slot} | ConvertTo-Json -Compress))
            if ([IO.File]::Exists($dest)) {[IO.File]::Delete($dest)}
            [IO.File]::Move($tmp,$dest)
        } finally {if ([IO.File]::Exists($tmp)) {[IO.File]::Delete($tmp)}}
    }
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $signal=$null;$running=$false
    try {
        $running=[Threading.EventWaitHandle]::TryOpenExisting("Local\ClaudeProxyPanel-$sid",[ref]$signal)
        if ($running) {$null=$signal.Set()}
    } catch {$running=$false}
    finally {if ($signal) {$signal.Dispose()}}
    if (-not $running) {Start-RecoveryPanelProcess $ProfilePath;return}
    # Windows lets only the process that received the click hand over the
    # foreground, so the caller activates the panel window once it shows.
    try {
        $panel=[int]([IO.File]::ReadAllText((Join-Path $Directory 'panel.pid')).Trim())
        Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
        for ($i=0;$i -lt 10;$i++) {
            Start-Sleep -Milliseconds 40
            try {[Microsoft.VisualBasic.Interaction]::AppActivate($panel);break} catch { }
        }
    } catch { }
}
function Receive-RecoveryPanelRequest {
    param([string]$Directory)
    $path=Join-Path $Directory 'panel.request'
    try {
        if (-not [IO.File]::Exists($path)) {return $null}
        $fresh=[IO.File]::GetLastWriteTimeUtc($path) -ge [datetime]::UtcNow.AddSeconds(-30)
        $text=[IO.File]::ReadAllText($path)
        [IO.File]::Delete($path)
        if (-not $fresh) {return $null}   # A request nobody picked up is not acted on later.
        $request=$text | ConvertFrom-Json -ErrorAction Stop
        $kind=[string]$request.Kind;$slot=[string]$request.Slot
        if ($kind -notin @('toggle','reconnect-all','reset')) {return $null}
        if ($kind -eq 'toggle' -and $slot -notmatch '^(main|node-[A-Za-z0-9][A-Za-z0-9._-]*)$') {return $null}
        return @{Kind=$kind;Slot=$slot}
    } catch {return $null}
}

function New-RecoveryPanelShortcut {
    $apps=[Environment]::GetFolderPath('Programs')
    if (-not $apps) {throw 'Windows could not locate the Start menu folder.'}
    $path=Join-Path $apps 'Claude Proxy.lnk'
    $shell=New-Object -ComObject WScript.Shell
    $shortcut=$shell.CreateShortcut($path)
    $shortcut.TargetPath=Join-Path $PSHOME $(if ($PSVersionTable.PSEdition -eq 'Core') {'pwsh.exe'} else {'powershell.exe'})
    $shortcut.Arguments='-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $script:PROFILE_PATH + '" -RecoveryPanel'
    $shortcut.WorkingDirectory=$HOME
    $shortcut.Description='See Claude Proxy connections and turn them on or off'
    $shortcut.Save()
    return $path
}

# Window size, position and pin are kept per user next to the recovery records.
function Get-RecoveryPanelState {
    $state=@{Width=0.0;Height=0.0;Left=$null;Top=$null;Pinned=$false}
    try {
        $saved=[IO.File]::ReadAllText((Join-Path (Get-RecoveryRoot) 'panel.json')) | ConvertFrom-Json -ErrorAction Stop
        foreach ($key in @('Width','Height','Left','Top')) {
            if ($saved.$key -is [ValueType] -and $saved.$key -isnot [bool]) {$state[$key]=[double]$saved.$key}
        }
        $state.Pinned=($saved.Pinned -eq $true)
    } catch { }
    return $state
}
function Save-RecoveryPanelState {
    param([hashtable]$State)
    try {[IO.File]::WriteAllText((Join-Path (Get-RecoveryRoot) 'panel.json'),($State | ConvertTo-Json -Compress))} catch { }
}
# Where the panel opens. A saved size and position are used while the header
# can still be reached; otherwise the panel fits its content and sits next to
# the tray, on whichever edge the taskbar is on.
function Resolve-RecoveryPanelBounds {
    param([hashtable]$Saved,[hashtable]$WorkArea,[hashtable]$Screen,[double]$ContentHeight=420)
    $minWidth=360.0;$minHeight=320.0;$gap=12.0
    $sized=$Saved -and $Saved.Width -ge $minWidth -and $Saved.Height -ge $minHeight
    $width=if ($sized) {[double]$Saved.Width} else {420.0}
    $height=if ($sized) {[double]$Saved.Height} else {[Math]::Max($minHeight,[double]$ContentHeight)}
    if ($Saved -and $null -ne $Saved.Left -and $null -ne $Saved.Top) {
        $width=[Math]::Min($width,[Math]::Max($minWidth,[double]$Screen.Width))
        $height=[Math]::Min($height,[Math]::Max($minHeight,[double]$Screen.Height))
        $left=[double]$Saved.Left;$top=[double]$Saved.Top
        $right=[double]$Screen.Left+[double]$Screen.Width;$bottom=[double]$Screen.Top+[double]$Screen.Height
        if ($left+$width-80 -ge $Screen.Left -and $left+80 -le $right -and $top -ge $Screen.Top -and $top+48 -le $bottom) {
            if (-not $sized -and $top+$height -gt $bottom) {$top=[Math]::Max([double]$Screen.Top,$bottom-$height)}
            return @{Left=$left;Top=$top;Width=$width;Height=$height;Restored=$true}
        }
    }
    $width=[Math]::Min($width,[Math]::Max($minWidth,[double]$WorkArea.Width-2*$gap))
    $height=[Math]::Min($height,[Math]::Max($minHeight,[double]$WorkArea.Height-2*$gap))
    $left=if ($WorkArea.Left -gt 0) {[double]$WorkArea.Left+$gap} else {[double]$WorkArea.Left+[double]$WorkArea.Width-$width-$gap}
    $top=if ($WorkArea.Top -gt 0) {[double]$WorkArea.Top+$gap} else {[double]$WorkArea.Top+[double]$WorkArea.Height-$height-$gap}
    return @{Left=$left;Top=$top;Width=$width;Height=$height;Restored=$false}
}
function Get-RecoveryPanelContentHeight {
    param($View,[double]$Width=420)
    try {
        $content=$View.Window.Content
        $content.Measure((New-Object Windows.Size($Width,[double]::PositiveInfinity)))
        $height=$content.DesiredSize.Height
        if ($height -gt 0) {return [Math]::Ceiling($height)+2}
    } catch { }
    return 190.0+124.0*[Math]::Max(1,$View.Rows.Count)
}
function Set-RecoveryPanelBounds {
    param($View)
    $window=$View.Window
    $work=[Windows.SystemParameters]::WorkArea
    $area=@{Left=$work.Left;Top=$work.Top;Width=$work.Width;Height=$work.Height}
    $screen=@{Left=[Windows.SystemParameters]::VirtualScreenLeft;Top=[Windows.SystemParameters]::VirtualScreenTop
        Width=[Windows.SystemParameters]::VirtualScreenWidth;Height=[Windows.SystemParameters]::VirtualScreenHeight}
    $width=if ($View.Saved.Width -ge 360 -and $View.Saved.Height -ge 320) {[double]$View.Saved.Width} else {420.0}
    Set-RecoveryStatusLayout $View $width
    $bounds=Resolve-RecoveryPanelBounds $View.Saved $area $screen (Get-RecoveryPanelContentHeight $View $width)
    if ($window.WindowState -ne [Windows.WindowState]::Normal) {$window.WindowState=[Windows.WindowState]::Normal}
    $window.Width=$bounds.Width;$window.Height=$bounds.Height;$window.Left=$bounds.Left;$window.Top=$bounds.Top
    $View.Applied=$bounds
}
# Only what the user changed is remembered: a panel that was never resized
# keeps fitting its content, and one that was never moved stays by the tray.
function Save-RecoveryPanelBounds {
    param($View)
    $window=$View.Window;$saved=$View.Saved
    if ($window.IsVisible) {
        $now=$null
        if ($window.WindowState -eq [Windows.WindowState]::Normal) {
            $now=@{Left=$window.Left;Top=$window.Top;Width=$window.ActualWidth;Height=$window.ActualHeight}
        } else {
            $rect=$window.RestoreBounds
            if (-not $rect.IsEmpty) {$now=@{Left=$rect.Left;Top=$rect.Top;Width=$rect.Width;Height=$rect.Height}}
        }
        $was=$View.Applied
        if ($now) {
            if (-not $was -or $saved.Width -gt 0 -or [Math]::Abs($now.Width-$was.Width) -gt 1 -or [Math]::Abs($now.Height-$was.Height) -gt 1) {
                $saved.Width=[double]$now.Width;$saved.Height=[double]$now.Height
            }
            if (-not $was -or $null -ne $saved.Left -or [Math]::Abs($now.Left-$was.Left) -gt 1 -or [Math]::Abs($now.Top-$was.Top) -gt 1) {
                $saved.Left=[double]$now.Left;$saved.Top=[double]$now.Top
            }
        }
    }
    $saved.Pinned=[bool]$View.Pinned
    Save-RecoveryPanelState $saved
}
# Unpinned, the panel is a flyout: on top, no taskbar button, and it closes on
# Esc or a click elsewhere. Pinned, it is an ordinary window that stays open.
function Set-RecoveryPanelPin {
    param($View,[bool]$Pinned)
    $View.Pinned=$Pinned
    $View.PinButton.IsChecked=$Pinned
    $View.Window.ShowInTaskbar=$Pinned
    $View.Window.Topmost=-not $Pinned
    $View.MinimizeButton.Visibility=if ($Pinned) {'Visible'} else {'Collapsed'}
    $View.PinButton.ToolTip=if ($Pinned) {'Unpin: close when you click elsewhere'} else {'Pin: keep this window open'}
}
function Show-RecoveryPanelWindow {
    param($View)
    $window=$View.Window
    if (-not $window.IsVisible) {
        Set-RecoveryPanelBounds $View
        $window.Show()
        $View.ShownAt=[datetime]::UtcNow
    }
    if ($window.WindowState -eq [Windows.WindowState]::Minimized) {$window.WindowState=[Windows.WindowState]::Normal}
    $null=$window.Activate()
    if ($View.Order.Count -and $View.CanManage) {$null=$View.Rows[$View.Order[0]].Primary.Focus()}
    $View.Refresh=$true
}
# Whether the panel is the window in use right now.
function Test-RecoveryPanelActive {
    param($View)
    return [bool]$View.Window.IsActive
}
function Hide-RecoveryPanelWindow {
    param($View,[string]$Reason='close')
    if (-not $View.Window.IsVisible) {return}
    Save-RecoveryPanelBounds $View
    $View.AskingAll=$false
    foreach ($row in @($View.Rows.Values)) {
        if ($row.Asking) {$row.Asking='';Update-RecoveryStatusRow $View $row}
    }
    $View.Window.Hide()
    $View.HiddenAt=[datetime]::UtcNow;$View.HiddenBy=$Reason
}
# Runs the action in the background with the installed script, which takes the
# same operation lock and makes the same checks as the commands.
function Start-RecoveryPanelTask {
    param([hashtable]$Job)
    $shell=[PowerShell]::Create()
    $null=$shell.AddCommand($script:RECOVERY_PROFILE).AddParameter('PanelAction',$Job.Action).AddParameter('PanelSlot',$Job.Slot).AddParameter('PanelOwnerId',[int]$Job.OwnerId).AddParameter('PanelOwnerStarted',[string]$Job.OwnerStarted)
    return @{PowerShell=$shell;Async=$shell.BeginInvoke()}
}
function Add-RecoveryPanelJob {
    param($View,$Row,[string]$Action)
    $Row.Busy=$Action;$Row.Asking='';$Row.Error='';$Row.Note=''
    $null=$View.Jobs.Add(@{Action=$Action;Slot=[string]$Row.Slot;OwnerId=[int]$Row.Data.OwnerId;OwnerStarted=[string]$Row.Data.OwnerStarted})
    Update-RecoveryStatusRow $View $Row
}
# One pass of the panel: act on what was clicked, collect a finished action,
# start the next one. Actions run one at a time, in the order they were asked.
function Step-RecoveryPanel {
    param($View)
    if ($View.LayoutDirty) {$View.LayoutDirty=$false;Set-RecoveryStatusLayout $View}
    while ($View.Requests.Count) {
        $request=$View.Requests.Dequeue()
        $kind=[string]$request.Kind;$slot=[string]$request.Slot
        $row=$null
        if ($slot) {$row=$View.Rows[$slot]}
        $on=$row -and $row.Data -and $row.Data.Status -ne 'Off'
        if ($kind -eq 'show') {
            # A click on the tray icon while the panel is open closes it: the click
            # first takes the focus away, so the panel is not opened again.
            $justClosed=$View.HiddenBy -eq 'deactivate' -and ([datetime]::UtcNow-$View.HiddenAt).TotalMilliseconds -lt 500
            if ($request.Then -or -not $justClosed) {Show-RecoveryPanelWindow $View}
            if ($request.Then) {$View.Requests.Enqueue($request.Then)}
        }
        elseif ($kind -eq 'hide') {Hide-RecoveryPanelWindow $View 'close'}
        elseif ($kind -eq 'deactivated') {
            # The event only records that the focus left at some moment. The panel
            # closes when it is still in the background now, so a passing focus
            # change cannot close it and discard a question it is asking.
            if (-not $View.Pinned -and $View.Window.IsVisible -and -not (Test-RecoveryPanelActive $View) -and ([datetime]::UtcNow-$View.ShownAt).TotalMilliseconds -gt 250) {
                Hide-RecoveryPanelWindow $View 'deactivate'
            }
        }
        elseif ($kind -eq 'escape') {
            $open=@($View.Rows.Values | Where-Object {$_.Asking})
            if ($open.Count -or $View.AskingAll) {
                $View.AskingAll=$false
                foreach ($item in $open) {$item.Asking='';Update-RecoveryStatusRow $View $item;$null=$item.Primary.Focus()}
                Update-RecoveryStatusFooter $View
            } elseif (-not $View.Pinned) {Hide-RecoveryPanelWindow $View 'close'}
        }
        elseif ($kind -eq 'pin') {
            Set-RecoveryPanelPin $View (-not $View.Pinned)
            Save-RecoveryPanelBounds $View
        }
        elseif ($kind -eq 'reset') {
            $View.Saved.Width=0.0;$View.Saved.Height=0.0;$View.Saved.Left=$null;$View.Saved.Top=$null
            Save-RecoveryPanelState $View.Saved
            if ($View.Window.IsVisible) {Set-RecoveryPanelBounds $View} else {Show-RecoveryPanelWindow $View}
        }
        elseif ($kind -eq 'logs') {Start-Process -FilePath explorer.exe -ArgumentList ('"'+(Get-RecoveryRoot)+'"')}
        elseif ($kind -eq 'copy-command') {
            try {[Windows.Clipboard]::SetText('proxy-nodes -refresh');$View.Message='Copied. Paste it into PowerShell.'}
            catch {$View.Message='Could not copy. Type: proxy-nodes -refresh'}
            $View.MessageUntil=[datetime]::UtcNow.AddSeconds(6)
            Update-RecoveryStatusFooter $View
        }
        elseif ($kind -eq 'reconnect-all') {
            if (-not $View.CanManage) {
                $View.Message='This PC uses a shared proxy managed by its administrator.';$View.MessageUntil=[datetime]::UtcNow.AddSeconds(8)
            } elseif (@($View.Connections | Where-Object {$_.Status -ne 'Off'}).Count) {
                foreach ($item in @($View.Rows.Values | Where-Object {$_.Asking})) {$item.Asking='';Update-RecoveryStatusRow $View $item}
                $View.AskingAll=$true
            }
            Update-RecoveryStatusFooter $View
            if ($View.AskingAll) {$null=$View.FooterNo.Focus()}
        }
        elseif ($kind -eq 'confirm-all') {
            # Only an answer to the question on screen starts the reconnects.
            $asked=[bool]$View.AskingAll
            $View.AskingAll=$false
            if ($asked -and $View.CanManage) {
                foreach ($name in $View.Order) {
                    $item=$View.Rows[$name]
                    if ($item -and -not $item.Busy -and $item.Data.Status -ne 'Off') {Add-RecoveryPanelJob $View $item 'reconnect'}
                }
            }
            Update-RecoveryStatusFooter $View
        }
        elseif ($kind -eq 'cancel-all') {
            $View.AskingAll=$false
            Update-RecoveryStatusFooter $View
            $null=$View.ReconnectAllButton.Focus()
        }
        elseif (-not $row) { }   # The connection is no longer listed.
        elseif ($kind -eq 'toggle') {
            if (-not $View.CanManage) {
                $View.Message='This PC uses a shared proxy managed by its administrator.';$View.MessageUntil=[datetime]::UtcNow.AddSeconds(8)
                Update-RecoveryStatusFooter $View
            } elseif (-not $row.Busy) {
                foreach ($item in @($View.Rows.Values | Where-Object {$_.Asking})) {$item.Asking='';Update-RecoveryStatusRow $View $item}
                $View.AskingAll=$false
                if ($on) {
                    # Disconnecting can drop live sessions, so it is confirmed on the card.
                    $row.Asking='disconnect'
                    Update-RecoveryStatusRow $View $row
                    $null=$row.ConfirmNo.Focus()
                } else {Add-RecoveryPanelJob $View $row 'connect'}
                Update-RecoveryStatusFooter $View
                $row.Root.BringIntoView()
            } else {Update-RecoveryStatusRow $View $row}
        }
        elseif ($kind -eq 'reconnect') {
            if ($View.CanManage -and $on -and -not $row.Busy) {
                foreach ($item in @($View.Rows.Values | Where-Object {$_.Asking})) {$item.Asking='';Update-RecoveryStatusRow $View $item}
                $View.AskingAll=$false
                $row.Asking='reconnect'
                Update-RecoveryStatusRow $View $row
                Update-RecoveryStatusFooter $View
                $null=$row.ConfirmNo.Focus()
            }
        }
        elseif ($kind -eq 'confirm') {
            $action=[string]$row.Asking
            if ($action -and $View.CanManage -and $on -and -not $row.Busy) {Add-RecoveryPanelJob $View $row $action}
            else {$row.Asking='';Update-RecoveryStatusRow $View $row}
            Update-RecoveryStatusFooter $View
            $null=$row.More.Focus()
        }
        elseif ($kind -eq 'cancel') {
            $row.Asking=''
            Update-RecoveryStatusRow $View $row
            $null=$row.Primary.Focus()
        }
        elseif ($kind -eq 'more') {
            $address=if ($row.Data.HTTP) {"127.0.0.1:$($row.Data.HTTP)"} else {''}
            $menu=New-RecoveryMenu -Theme $View.Theme -Items @(
                @{Header='Copy proxy address';Tag='copy';Hint=$address;Enabled=[bool]$address}
                @{Header='View log';Tag='log'}
            )
            foreach ($entry in $menu.Items) {
                if ($entry -is [Windows.Controls.MenuItem]) {
                    $entry.add_Click({param($sender,$e) $View.Requests.Enqueue(@{Kind=[string]$sender.Tag;Slot=$slot})}.GetNewClosure())
                }
            }
            $menu.PlacementTarget=$row.More
            $menu.Placement=[Windows.Controls.Primitives.PlacementMode]::Bottom
            $menu.IsOpen=$true
        }
        elseif ($kind -eq 'copy') {
            if ($row.Data.HTTP) {
                $address="http://127.0.0.1:$($row.Data.HTTP)"
                try {[Windows.Clipboard]::SetText($address);$row.Note="Copied $address"} catch {$row.Note='Could not copy the address.'}
                $row.NoteUntil=[datetime]::UtcNow.AddSeconds(4)
                Update-RecoveryStatusRow $View $row
            }
        }
        elseif ($kind -eq 'log') {
            $log=Join-Path (Join-Path (Get-RecoveryRoot) $slot) 'events.log'
            if (Test-Path -LiteralPath $log) {Start-Process -FilePath notepad.exe -ArgumentList ('"'+$log+'"')}
            else {
                $row.Note='No log yet for this connection.';$row.NoteUntil=[datetime]::UtcNow.AddSeconds(4)
                Update-RecoveryStatusRow $View $row
            }
        }
    }
    if ($View.Task -and $View.Task.Async.IsCompleted) {
        $task=$View.Task;$View.Task=$null
        $failed=''
        try {$null=$task.PowerShell.EndInvoke($task.Async)}
        catch {$failed=[string]$_.Exception.GetBaseException().Message;if (-not $failed) {$failed='The action failed. Open the log for details.'}}
        finally {$task.PowerShell.Dispose()}
        $done=$View.Rows[[string]$task.Job.Slot]
        if ($done) {
            # A failure stays on the row long enough to read; a new action clears it.
            $done.Busy='';$done.Error=$failed;$done.ErrorUntil=[datetime]::UtcNow.AddSeconds(30)
            Update-RecoveryStatusRow $View $done
        } elseif ($failed) {$View.Message=$failed;$View.MessageUntil=[datetime]::UtcNow.AddSeconds(8)}
        $View.Refresh=$true
        Update-RecoveryStatusFooter $View
    }
    if (-not $View.Task -and $View.Jobs.Count) {
        $job=$View.Jobs[0];$View.Jobs.RemoveAt(0)
        try {
            $task=Start-RecoveryPanelTask $job
            $task.Job=$job
            $View.Task=$task
        } catch {
            $failedRow=$View.Rows[[string]$job.Slot]
            if ($failedRow) {
                $failedRow.Busy='';$failedRow.Error=[string]$_.Exception.GetBaseException().Message
                $failedRow.ErrorUntil=[datetime]::UtcNow.AddSeconds(30)
                Update-RecoveryStatusRow $View $failedRow
            }
        }
        Update-RecoveryStatusFooter $View
    }
    $now=[datetime]::UtcNow
    foreach ($item in @($View.Rows.Values | Where-Object {($_.Note -and $now -ge $_.NoteUntil) -or ($_.Error -and $now -ge $_.ErrorUntil)})) {
        if ($now -ge $item.NoteUntil) {$item.Note=''}
        if ($now -ge $item.ErrorUntil) {$item.Error=''}
        Update-RecoveryStatusRow $View $item
    }
}

# The panel process. The first click starts it; closing only hides the window,
# so the next click shows it at once. It exits after ten minutes out of sight.
function Show-RecoveryPanel {
    $scope=Get-RecoveryIdentity -Slot ('.desktop-'+(Get-Process -Id $PID).SessionId)
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $activate=New-Object Threading.EventWaitHandle($false,'AutoReset',("Local\ClaudeProxyPanel-$sid"))
    $lease=$null;$timer=$null;$view=$null
    try {
        try {$lease=[IO.File]::Open((Join-Path $scope 'panel.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)}
        catch [IO.IOException] {$null=$activate.Set();return}
        [IO.File]::WriteAllText((Join-Path $scope 'panel.pid'),"$PID")
        $view=New-RecoveryStatusView
        $view.CanManage=-not (Test-RecoverySharedProxy)
        $view.Saved=Get-RecoveryPanelState
        Set-RecoveryPanelPin $view ([bool]$view.Saved.Pinned)
        Update-RecoveryStatusView $view @(Get-RecoveryPanelRoutes)
        # Alt+F4 and the taskbar's Close hide the window like the Close button.
        $view.Window.add_Closing({
            param($sender,$e)
            if (-not $view.Exiting) {$e.Cancel=$true;$view.Requests.Enqueue(@{Kind='hide'})}
        })
        $view.Requests.Enqueue(@{Kind='show';Then=(Receive-RecoveryPanelRequest $scope)})
        $state=@{NextRefresh=[datetime]::UtcNow.AddSeconds(2);IdleSince=[datetime]::UtcNow;Cache=''}
        $timer=New-Object Windows.Threading.DispatcherTimer
        $timer.Interval=[TimeSpan]::FromMilliseconds(50)
        $timer.add_Tick({
            try {
                if ($activate.WaitOne(0)) {$view.Requests.Enqueue(@{Kind='show';Then=(Receive-RecoveryPanelRequest $scope)})}
                Step-RecoveryPanel $view
                $now=[datetime]::UtcNow
                $working=[bool]($view.Task -or $view.Jobs.Count)
                $visible=$view.Window.IsVisible
                if ($view.Refresh -or (($visible -or $working) -and $now -ge $state.NextRefresh)) {
                    $view.Refresh=$false;$state.NextRefresh=$now.AddSeconds(2)
                    $routes=@(Get-RecoveryPanelRoutes)
                    Update-RecoveryStatusView $view $routes
                    # The tray menu lists these, including the ones that are off.
                    $cache=ConvertTo-Json -InputObject @($routes | ForEach-Object {@{Slot=[string]$_.Slot}}) -Compress
                    if ($cache -ne $state.Cache) {
                        [IO.File]::WriteAllText((Join-Path $scope 'routes.cache'),$cache)
                        $state.Cache=$cache
                    }
                }
                if ($visible -or $working) {$state.IdleSince=$now}
                elseif (($now-$state.IdleSince).TotalMinutes -ge 10) {
                    $view.Exiting=$true
                    $timer.Stop()
                    [Windows.Threading.Dispatcher]::CurrentDispatcher.BeginInvokeShutdown([Windows.Threading.DispatcherPriority]::Normal)
                }
            } catch {
                $view.Message=[string]$_.Exception.GetBaseException().Message
                $view.MessageUntil=[datetime]::UtcNow.AddSeconds(8)
                try {Update-RecoveryStatusFooter $view} catch { }
            }
        })
        $timer.Start()
        [Windows.Threading.Dispatcher]::Run()
    } finally {
        if ($timer) {$timer.Stop()}
        if ($view) {
            $view.Exiting=$true
            if ($view.Scroll) {$view.Scroll.Timer.Stop()}
            if ($view.Task) {try {$view.Task.PowerShell.Dispose()} catch { }}
        }
        if ($lease) {
            try {[IO.File]::Delete((Join-Path $scope 'panel.pid'))} catch { }
            $lease.Dispose()
        }
        $activate.Dispose()
    }
}

function New-RecoveryDesktopContext {
    param([string]$Identity)
    $mode=if ($null -eq $script:DESKTOP_NOTIFICATIONS) {'auto'}else{"$script:DESKTOP_NOTIFICATIONS"}
    $ctx=@{Backend='unavailable';Reason='Windows desktop notifications require an interactive Windows session. Linux/macOS use the Bash profile.';LastSubmission='not-tested';PowerShell=$null;Runspace=$null}
    if ($mode -in @('off','0')) {$ctx.Backend='off';$ctx.Reason='Disabled in settings.';return $ctx}
    if ($mode -notin @('auto','1','verbose')) {$ctx.Reason='Use DESKTOP_NOTIFICATIONS=auto, verbose or off.';return $ctx}
    if ($env:OS -ne 'Windows_NT' -or -not [Environment]::UserInteractive) {return $ctx}
    try {
        # Independent tunnel owners share presentation, scoped to this user's
        # recovery directory and Windows session. A crashed owner releases its
        # file lease automatically; another UI thread takes over without SSH changes.
        $root=Get-RecoveryRoot
        $ctx.Directory=Get-RecoveryIdentity -Slot ('.desktop-'+(Get-Process -Id $PID).SessionId)
        $ctx.Source=if ($Identity) {Split-Path -Leaf $Identity} else {'proxy'}
        $ctx.Queue=New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
        $ctx.Commands=New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
        $ctx.Stop=New-Object System.Threading.ManualResetEventSlim($false)
        $ctx.Sync=[hashtable]::Synchronized(@{Ready=$false;Error='';ViewError='';LastSubmission='not-tested';Leader=$false;Visible=$false;SubmittedCount=0;LastEvent='';MenuOpen=$false;TrayState=''})
        # The tray thread has its own runspace, so it is given the functions it calls.
        $trayFunctions=@{}
        foreach ($name in @('Get-RecoveryDisplayName','Get-RecoveryTrayConnections','Get-RecoveryTraySummary','Get-RecoveryTrayRoutes','New-RecoveryTrayIcon','Get-RecoveryDesktopPalette','ConvertTo-RecoveryXaml','New-RecoveryMenu','New-RecoveryTrayMenu','Show-RecoveryTrayMenu','Start-RecoveryPanelProcess','Send-RecoveryPanelRequest')) {
            $trayFunctions[$name]=(Get-Command -Name $name -CommandType Function -ErrorAction Stop).ScriptBlock.ToString()
        }
        $ctx.Runspace=[RunspaceFactory]::CreateRunspace()
        $ctx.Runspace.ApartmentState='STA';$ctx.Runspace.ThreadOptions='ReuseThread';$ctx.Runspace.Open()
        $ctx.PowerShell=[PowerShell]::Create();$ctx.PowerShell.Runspace=$ctx.Runspace
        [void]$ctx.PowerShell.AddScript({
            param($queue,$commands,$stop,$sync,$directory,$root,$profilePath,$viewFunctions)
            $ErrorActionPreference='Stop'
            $icon=$null;$lease=$null;$menu=$null
            $icons=@{};$shown='';$nextSummary=[datetime]::MinValue
            $nextElection=[datetime]::MinValue
            foreach ($name in $viewFunctions.Keys) {Invoke-Expression "function $name { $($viewFunctions[$name]) }"}
            try {
                Add-Type -AssemblyName System.Windows.Forms,System.Drawing -ErrorAction Stop
                while (-not $stop.IsSet) {
                    if (-not $lease -and [datetime]::UtcNow -ge $nextElection) {
                        $nextElection=[datetime]::UtcNow.AddSeconds(1)
                        try {$lease=[IO.File]::Open((Join-Path $directory 'tray.lock'),[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)}
                        catch [IO.IOException] { }
                        if ($lease) {
                            $icon=New-Object System.Windows.Forms.NotifyIcon
                            # The icon and its tooltip show the overall state; see the refresh below.
                            try {$icons['off']=New-RecoveryTrayIcon 'off'} catch {$icons['off']=[Drawing.SystemIcons]::Information}
                            $icon.Icon=$icons['off'];$shown='off'
                            $icon.Text='Claude Proxy'
                            $icon.Visible=$true
                            $nextSummary=[datetime]::MinValue
                            $icon.add_MouseClick({
                                param($sender,$eventArgs)
                                if ($eventArgs.Button -eq 'Left') {$commands.Enqueue('status')}
                                if ($eventArgs.Button -eq 'Right') {$commands.Enqueue('menu')}
                            })
                            $sync.Leader=$true
                        }
                    }
                    # Report ready only after the first election attempt.
                    $sync.Ready=$true
                    $item=$null
                    while ($queue.TryDequeue([ref]$item)) {
                        $dest=Join-Path $directory ($([guid]::NewGuid().ToString('N'))+'.json')
                        $tmp="$dest.tmp"
                        try {
                            [IO.File]::WriteAllText($tmp,($item|ConvertTo-Json -Compress))
                            [IO.File]::Move($tmp,$dest)
                            $sync.LastSubmission='queued'
                        } finally {if ([IO.File]::Exists($tmp)) {[IO.File]::Delete($tmp)}}
                    }
                    if ($lease) {
                        if ([datetime]::UtcNow -ge $nextSummary) {
                            $nextSummary=[datetime]::UtcNow.AddSeconds(2)
                            try {
                                $summary=Get-RecoveryTraySummary @(Get-RecoveryTrayConnections $root)
                                $state=[string]$summary.State
                                if (-not $icons.ContainsKey($state)) {$icons[$state]=New-RecoveryTrayIcon $state}
                                if ($shown -ne $state) {$icon.Icon=$icons[$state];$shown=$state}
                                # Windows limits a tray tooltip to 63 characters.
                                $tooltip="Claude Proxy - $($summary.Text)"
                                if ($tooltip.Length -gt 63) {$tooltip=$tooltip.Substring(0,63)}
                                if ($icon.Text -ne $tooltip) {$icon.Text=$tooltip}
                                $sync.TrayState=$state
                            } catch {$sync.ViewError=$_.Exception.Message}
                        }
                        foreach ($file in @(Get-ChildItem -LiteralPath $directory -Filter '*.json' -File | Sort-Object LastWriteTimeUtc,Name | Select-Object -First 32)) {
                            try {
                                $notice=[IO.File]::ReadAllText($file.FullName)|ConvertFrom-Json -ErrorAction Stop
                                # Old or invalid messages must not poison the shared pump.
                                if ($file.LastWriteTimeUtc -lt [datetime]::UtcNow.AddMinutes(-2) -or $notice.Event -notin @('lost','prolonged','restored','takeover','test') -or $notice.Icon -notin @('Info','Warning')) {continue}
                                $icon.Visible=$true
                                $nextSummary=[datetime]::MinValue
                                # The same name the panel shows, not the internal slot.
                                $source=if ($notice.Source -and $notice.Source -ne 'proxy') {Get-RecoveryDisplayName ([string]$notice.Source)} else {''}
                                $title=if ($source) {"${source}: $($notice.Title)"} else {$notice.Title}
                                $tip=[Enum]::Parse([System.Windows.Forms.ToolTipIcon],$notice.Icon)
                                $icon.ShowBalloonTip(10000,$title,$notice.Body,$tip)
                                $sync.LastSubmission='submitted';$sync.SubmittedCount++;$sync.LastEvent=$notice.Event
                            } catch {
                                $sync.LastSubmission='failed'
                            } # A malformed message never disables recovery notifications.
                            finally {try {[IO.File]::Delete($file.FullName)} catch { }}
                        }
                        $command=''
                        while ($commands.TryDequeue([ref]$command)) {
                            try {
                                if ($command -eq 'hide') {
                                    if ($menu) {$menu.IsOpen=$false}
                                    $icon.Visible=$false
                                }
                                elseif ($command -eq 'logs') {Start-Process -FilePath explorer.exe -ArgumentList ('"'+$root+'"')}
                                elseif ($command -eq 'status') {Send-RecoveryPanelRequest $directory $profilePath}
                                elseif ($command -eq 'menu') {
                                    if ($menu) {$menu.IsOpen=$false}
                                    $menu=New-RecoveryTrayMenu -Connections @(Get-RecoveryTrayRoutes $root $directory)
                                    foreach ($entry in $menu.Items) {
                                        if ($entry -is [Windows.Controls.MenuItem]) {
                                            $entry.add_Click({param($sender) $commands.Enqueue([string]$sender.Tag)})
                                        }
                                    }
                                    Show-RecoveryTrayMenu $menu
                                }
                                # The panel does the work: it confirms before anything can drop a session.
                                elseif ($command -in @('reset','reconnect-all')) {Send-RecoveryPanelRequest $directory $profilePath $command}
                                elseif ($command -like 'toggle:*') {Send-RecoveryPanelRequest $directory $profilePath 'toggle' $command.Substring(7)}
                                $sync.ViewError=''
                            } catch {$sync.ViewError=$_.Exception.Message}
                        }
                        $sync.Visible=$icon.Visible
                        $sync.MenuOpen=($menu -and $menu.IsOpen)
                    }
                    # This dedicated UI thread owns the tray window and message pump.
                    [System.Windows.Forms.Application]::DoEvents()
                    $null=$stop.Wait(100)
                }
            } catch {$sync.Error=$_.Exception.Message;$sync.LastSubmission='failed'}
            finally {
                if ($icon) {$icon.Visible=$false;$icon.Dispose()}
                if ($menu) {$menu.IsOpen=$false}
                if ($lease) {$lease.Dispose()}
                $sync.Ready=$false;$sync.Leader=$false;$sync.Visible=$false;$sync.MenuOpen=$false
            }
        }).AddArgument($ctx.Queue).AddArgument($ctx.Commands).AddArgument($ctx.Stop).AddArgument($ctx.Sync).AddArgument($ctx.Directory).AddArgument($root).AddArgument($script:RECOVERY_PROFILE).AddArgument($trayFunctions)
        $ctx.Async=$ctx.PowerShell.BeginInvoke()
        for ($i=0;$i -lt 50 -and -not $ctx.Sync.Ready -and -not $ctx.Async.IsCompleted;$i++) {Start-Sleep -Milliseconds 100}
        # Only a UI thread that reported ready is a backend; a failed or stuck one is not.
        if (-not $ctx.Sync.Ready) {
            $why=if ($ctx.Sync.Error) {$ctx.Sync.Error} else {'the notification thread did not start'}
            $ctx.LastSubmission='failed'
            throw $why
        }
        $ctx.Backend='windows-tray';$ctx.Reason='One shared taskbar icon per Windows session; click it for the panel, right-click for quick actions. Windows notification settings control alerts.'
    } catch {
        $ctx.Reason="Desktop initialization failed: $($_.Exception.Message)"
        Stop-RecoveryDesktopContext $ctx
        $ctx.Backend='unavailable'
    }
    return $ctx
}
function Send-RecoveryDesktopNotification {
    param($Context,[string]$Event,[string]$Providers,[switch]$Simulation)
    $message=Get-RecoveryDesktopMessage $Event $Providers
    if (-not $message) {return $false}
    if ($Context.Source) {$message.Source=$Context.Source}
    if ($Simulation) {$message.Title="[SIMULATION] $($message.Title)"}
    try {
        if ($Context.Backend -ne 'windows-tray' -or $Context.Closed -or $Context.Sync.Error) {return $false}
        if (-not $Context.Sync.Ready -and (-not $Context.Async -or $Context.Async.IsCompleted)) {return $false}
        $Context.Queue.Enqueue($message)
        $Context.LastSubmission='queued'
        return $true
    } catch {$Context.LastSubmission='failed';return $false}
}
function Get-RecoveryDesktopStatus {
    param($Context)
    $result=$Context.LastSubmission;$reason=$Context.Reason
    if ($Context.Sync) {
        if ($Context.Sync.LastSubmission -ne 'not-tested') {$result=$Context.Sync.LastSubmission}
        if ($Context.Sync.Error) {$result='failed';$reason=$Context.Sync.Error}
    }
    return @{backend=$Context.Backend;submission=$result;reason=$reason;tray_owner=[bool]$Context.Sync.Leader;tray_visible=[bool]$Context.Sync.Visible;tray_menu_open=[bool]$Context.Sync.MenuOpen;panel_error="$($Context.Sync.ViewError)"}
}
function Stop-RecoveryDesktopContext {
    param($Context)
    if (-not $Context -or $Context.Closed) {return}
    $Context.Closed=$true
    try {if ($Context.Stop) {$Context.Stop.Set()}} catch { }
    try {if ($Context.Async) {$null=$Context.Async.AsyncWaitHandle.WaitOne(1500)}} catch { }
    if ($Context.PowerShell) {
        try {$Context.PowerShell.Stop()} catch { }
        try {$Context.PowerShell.Dispose()} catch { }
    }
    try {if ($Context.Runspace) {$Context.Runspace.Dispose()}} catch { }
    try {if ($Context.Stop) {$Context.Stop.Dispose()}} catch { }
}

function proxy-notify {
    param([string]$action='status')
    if ($Action -notin @('status','test') -or $args.Count) {throw 'usage: proxy-notify [status|test]'}
    $null=Use-RecoveryRecord   # use the live owner's tunnel, not stale settings
    $ctx=New-RecoveryDesktopContext
    try {
        $available=Get-RecoveryDesktopStatus $ctx
        Write-Host "[Notify] Desktop backend: $($available.backend). $($available.reason)"
        if ($Action -eq 'test') {
            if (-not (Send-RecoveryDesktopNotification $ctx test 'Claude and Codex')) {Write-Warning 'Test could not be submitted. Terminal warnings, proxy-status, and logs remain available.';return $false}
            Write-Host '[Notify] Test queued. Confirm you see a Windows taskbar notification; OS settings can hide it. Waiting 10 seconds to keep its tray icon alive.'
            Start-Sleep -Seconds 10
            $status=Get-RecoveryDesktopStatus $ctx
            if ($status.submission -eq 'failed') {Write-Warning $status.reason;return $false}
            return $true
        }
        $identity=Get-RecoveryIdentity
        Write-Host "[Notify] Last owner status: $((Get-RecoveryStatus $identity desktop) | ConvertTo-Json -Compress)"
        Write-Host '[Notify] Try proxy-notify test in another terminal while cc/cx is open. Desktop alerts never take over CLI input.'
    } finally {Stop-RecoveryDesktopContext $ctx}
}

function Get-RecoveryTerminalTransition {
    param([string]$Mode,[string]$Phase,[string]$Event,[bool]$Warned)
    $notice='none'
    if ($Event -eq 'takeover') { $notice='takeover' }
    elseif ($Mode -eq 'verbose') {
        if ($Event -in @('lost','prolonged','restored','progress')) { $notice=$Event }
    } elseif ($Mode -ne 'off') {
        if ($Phase -eq 'prolonged' -and -not $Warned) { $Warned=$true; $notice='prolonged' }
        elseif ($Phase -eq 'healthy' -and $Warned) { $Warned=$false; $notice='restored' }
    }
    return @{Warned=$Warned;Event=$notice}
}
function Start-RecoverySubscriber {
    param([string]$Identity,[string]$provider)
    $messages=@{}
    foreach ($e in @('lost','prolonged','restored','progress')) { $messages[$e]=Get-RecoveryMessage $e }
    $messages['takeover']=Get-RecoveryMessage takeover @{Pid='{pid}';Name='{name}';Port='{port}'}
    # Registered before the app launches, so an idle owner sees the session at once.
    $sd=Join-Path $Identity 'sessions'
    $session=Join-Path $sd "$PID-$([guid]::NewGuid().ToString('N'))"
    try {
        [IO.Directory]::CreateDirectory($sd) | Out-Null
        [IO.File]::WriteAllText($session,"$PID|$((Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks)")
    } catch { $session=$null }
    # Login and host-key failures do not heal by waiting: say so once per change.
    $hints=@{}
    foreach ($c in @('auth','hostkey')) { $hints[$c]=Get-RecoverySshHint $c $script:SSH_HOST }
    $lines=[Collections.ArrayList]::Synchronized([Collections.ArrayList]::new())
    $ps=[PowerShell]::Create()
    [void]$ps.AddScript({
        param($path,$provider,$messages,$sshPath,$hints,$lines,$takeoverPath,$mode,$terminalSource)
        $seen=-1; $seenSsh=''; $warned=$false
        $terminalStep=[scriptblock]::Create($terminalSource)
        function Say([string]$Text) { [void]$lines.Add($Text); [Console]::Error.WriteLine("`n[$provider proxy] $Text") }
        while ($true) {
            try {
                $why=try { ([IO.File]::ReadAllText($sshPath) | ConvertFrom-Json -ErrorAction Stop).class } catch { '' }
                if ("$why" -ne $seenSsh) { if ($hints.ContainsKey("$why")) { Say $hints["$why"] }; $seenSsh="$why" }
                $s=[IO.File]::ReadAllText($path) | ConvertFrom-Json -ErrorAction Stop
                if ($s.generation -ne $seen) {
                    if ($seen -ne -1 -or $s.phase -ne 'healthy') {
                        $r=& $terminalStep $mode $s.phase $s.event $warned
                        $warned=$r.Warned
                        if ($r.Event -eq 'takeover') {
                            $t=try { [IO.File]::ReadAllText($takeoverPath) | ConvertFrom-Json } catch { $null }
                            if ($t) { Say ($messages.takeover.Replace('{pid}',"$($t.Pid)").Replace('{name}',"$(if ($t.Name) {$t.Name} else {'unknown'})").Replace('{port}',"$($t.Port)")) }
                        }
                        elseif ($messages.ContainsKey($r.Event)) { Say $messages[$r.Event] }
                    }
                    $seen=$s.generation
                }
            } catch { }
            Start-Sleep -Milliseconds 500
        }
    }).AddArgument((Join-Path $Identity "$Provider.json")).AddArgument($Provider).AddArgument($messages).AddArgument((Join-Path $Identity 'ssh.json')).AddArgument($hints).AddArgument($lines).AddArgument((Join-Path $Identity 'takeover.json')).AddArgument($script:TERMINAL_NOTIFICATIONS).AddArgument(${function:Get-RecoveryTerminalTransition}.ToString())
    $async=$ps.BeginInvoke()
    return [pscustomobject]@{PowerShell=$ps;Async=$async;Lines=$lines;Session=$session}
}
function Stop-RecoverySubscriber {
    param($Handle)
    if ($Handle) {
        try { $Handle.PowerShell.Stop() } finally { $Handle.PowerShell.Dispose() }
        if ($Handle.Session) { Remove-Item -LiteralPath $Handle.Session -ErrorAction SilentlyContinue }
    }
}

function Wait-RecoveryDemo { param([double]$Seconds) Start-Sleep -Milliseconds ([int]($Seconds*1000)) }
function proxy-test {
    param([string]$scenario,[switch]$fast,[switch]$desktop)
    $usage='usage: proxy-test <recover|prolonged> [--fast] [--desktop]'
    if ($Scenario -notin @('recover','prolonged')) {throw $usage}
    foreach ($a in $args) {switch ($a) {'--fast' {$Fast=$true} '--desktop' {$Desktop=$true} default {throw $usage}}}
    $end=if($Scenario -eq 'recover'){20}else{80}
    $tick=if($Fast){.5}else{5};$state=$null;$retries=0;$context=$null
    '[SIMULATION] Isolated in-memory demo; no real SSH, CLI, network, or settings changes.'
    if ($Fast) {'[SIMULATION] Fast mode: 60 simulated seconds = 6 wall-clock seconds.'}
    try {
        if ($Desktop) {
            $context=New-RecoveryDesktopContext
            "[SIMULATION] Real desktop alerts enabled ($($context.Backend)); proxy/network/session actions remain simulated."
        }
        for ($t=0; $t -le $end; $t+=5) {
            $kind=if($t -ge 5 -and $t -lt $end){'tunnel'}else{'healthy'}
            $r=Get-RecoveryTransition -State $state -Sample @{kind=$kind} -Now $t -NoticeAfter 60
            $state=$r.State
            if ($r.Event -ne 'none') {"[SIMULATION] t=$t $(Get-RecoveryMessage $r.Event)"}
            if ($Desktop -and $r.Event -in @('lost','prolonged','restored')) {
                if (-not (Send-RecoveryDesktopNotification $context $r.Event 'Claude and Codex' -Simulation)) {'[SIMULATION] Desktop submission unavailable/failed; use proxy-notify status and check OS notification settings.'}
            }
            if ($kind -ne 'healthy') {$retries++;"[SIMULATION] t=$t simulated retry $retries; session stays open."}
            if ($t -lt $end) {Wait-RecoveryDemo $tick}
        }
        if ($context -and $context.Backend -eq 'windows-tray') {
            '[SIMULATION] Keeping the test tray icon alive for 10 seconds so the final alert can display; Ctrl+C cancels only this demo.'
            Wait-RecoveryDemo 10
        }
        '[SIMULATION] Complete; no user session was launched or closed.'
    } finally {if ($context) {Stop-RecoveryDesktopContext $context}}
}

function Test-RelaySshProcess { param([int]$ProcessId)
    if ($script:SSH_SOCKS_MODE -ne 'relay') { return $true }
    try { $line=(Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction Stop).CommandLine }
    catch { return $false }
    if (-not $line -or $line -cmatch '(?:^|\s)-D' -or [regex]::Matches($line,'(?:^|\s)-L\s+').Count -ne 2) { return $false }
    $forward=@(Get-RecoverySshForwards)
    foreach ($target in @($forward[1],$forward[3])) {
        if ($line -cnotmatch ('(?:^|\s)-L\s+"?'+[regex]::Escape($target)+'"?(?=\s|$)')) { return $false }
    }
    $dest=if ($script:SSH_USER) { "$($script:SSH_USER)@$($script:SSH_HOST)" } else { $script:SSH_HOST }
    return ($line -match ('\s"?'+[regex]::Escape($dest)+'"?\s*$'))
}
function Get-TunnelHealth {
    $socksPids = @((Get-NetTCPConnection -LocalPort $script:SOCKS_PORT -State Listen -ErrorAction SilentlyContinue).OwningProcess | Select-Object -Unique)
    if ($socksPids.Count -eq 1) {
        $owner = Get-Process -Id $socksPids[0] -ErrorAction SilentlyContinue
        if ($owner -and $owner.ProcessName -match '^ssh') {
            if (-not (Test-RelaySshProcess $socksPids[0])) {
                return @{ Status='foreign'; OwnerPid=$socksPids[0]; OwnerName=$owner.ProcessName }
            }
            $ports = @((Get-NetTCPConnection -OwningProcess $socksPids[0] -State Listen -ErrorAction SilentlyContinue).LocalPort |
                       Where-Object { $_ -ne $script:SOCKS_PORT } | Select-Object -Unique)
            if ($ports.Count -eq 1) {
                return @{ Status = 'ok'; OwnerPid = $socksPids[0]; OwnerName = $owner.ProcessName; HttpPort = $ports[0] }
            }
            if ($ports -contains $script:HTTP_PORT) {
                return @{ Status = 'ok'; OwnerPid = $socksPids[0]; OwnerName = $owner.ProcessName; HttpPort = $script:HTTP_PORT }
            }
            return @{ Status = 'stale'; OwnerPid = $socksPids[0]; OwnerName = $owner.ProcessName }
        }
    }

    # No healthy ssh anchor - classify whatever sits on the configured HTTP port.
    $httpPids = @((Get-NetTCPConnection -LocalPort $script:HTTP_PORT -State Listen -ErrorAction SilentlyContinue).OwningProcess | Select-Object -Unique)
    if (-not $httpPids) { return @{ Status = 'down' } }
    $owner = Get-Process -Id $httpPids[0] -ErrorAction SilentlyContinue
    $name  = if ($owner) { $owner.ProcessName } else { 'unknown' }
    if ($name -match '^ssh' -and (Test-RelaySshProcess $httpPids[0])) {
        return @{ Status = 'stale'; OwnerPid = $httpPids[0]; OwnerName = $name }
    }
    return @{ Status = 'foreign'; OwnerPid = $httpPids[0]; OwnerName = $name }
}

# --- Claude settings.json sync (toggle-synced with the proxy) ---------------
# Write Claude's settings.json: UTF-8 without BOM, from a temp file in the same
# folder; a symlinked file is written through so the link stays. The first copy
# before this profile changed it is kept as .claude-proxy.orig; .bak is the copy
# before the latest change.
function Write-ClaudeSettingsJson { param([string]$Path, $Object)
    $json = $Object | ConvertTo-Json -Depth 20
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $tmp = "$Path.tmp.$([guid]::NewGuid().ToString('N'))"
    [IO.File]::WriteAllText($tmp, $json, $utf8)
    try {
        if ([IO.File]::Exists($Path)) {
            if (-not (Test-Path -LiteralPath "$Path.claude-proxy.orig")) { Copy-Item -LiteralPath $Path "$Path.claude-proxy.orig" -ErrorAction SilentlyContinue }
            Copy-Item -LiteralPath $Path "$Path.bak" -Force -ErrorAction SilentlyContinue
            $item = Get-Item -LiteralPath $Path -Force
            if ($item.LinkType) { [IO.File]::WriteAllText($Path, $json, $utf8) }
            else {
                # Replace() works on .NET Framework (PowerShell 5.1) too; its backup is discarded.
                $old = "$Path.old.$([guid]::NewGuid().ToString('N'))"
                [IO.File]::Replace($tmp, $Path, $old); $tmp = $null
                [IO.File]::Delete($old)
            }
        } else { [IO.File]::Move($tmp, $Path); $tmp = $null }
    } finally { if ($tmp -and [IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
}

function _settings-sync-on {
    if ($script:SYNC_SETTINGS -ne 1) { return }
    if (Test-ClaudeSettingsPinned) { return }   # already ours: never rewrite the user's file
    $settings = $script:CLAUDE_SETTINGS
    $url = "http://127.0.0.1:$($script:HTTP_PORT)"
    New-Item -ItemType Directory -Force -Path (Split-Path $settings) | Out-Null
    if (Test-Path $settings) {
        try { $obj = Get-Content $settings -Raw | ConvertFrom-Json } catch {
            Write-Host "[Warn] $settings is invalid JSON - left it untouched" -ForegroundColor Yellow
            return
        }
    } else {
        $obj = [pscustomobject]@{}
    }
    if ($null -eq $obj.env) {
        $obj | Add-Member -NotePropertyName env -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    $obj.env | Add-Member -NotePropertyName HTTPS_PROXY -NotePropertyValue $url -Force
    $obj.env | Add-Member -NotePropertyName HTTP_PROXY  -NotePropertyValue $url -Force
    $obj.env | Add-Member -NotePropertyName NO_PROXY    -NotePropertyValue $script:NO_PROXY_LIST -Force
    Write-ClaudeSettingsJson $settings $obj
    Write-Host "[OK] Proxy written into $settings (env block)" -ForegroundColor Green
}

function _settings-sync-off {
    if ($script:SYNC_SETTINGS -ne 1) { return }
    $settings = $script:CLAUDE_SETTINGS
    if (-not (Test-Path $settings)) { return }
    try { $obj = Get-Content $settings -Raw | ConvertFrom-Json } catch { return }
    if ($obj.env) {
        foreach ($k in 'HTTPS_PROXY','HTTP_PROXY','NO_PROXY') {
            if ($obj.env.PSObject.Properties.Name -contains $k) {
                $obj.env.PSObject.Properties.Remove($k)
            }
        }
    }
    Write-ClaudeSettingsJson $settings $obj
    Write-Host "[OK] Proxy removed from $settings" -ForegroundColor Green
}

function Test-KillswitchOn { return ("$($script:KILLSWITCH)" -ne 'off') }

# Hosts Claude and Codex talk to. A NO_PROXY entry matching any of them would
# send that traffic DIRECT, from the user's real IP (telemetry included).
# Same rules as curl and Node's proxy-from-env: '*' is everything; an entry
# matches the host itself and its subdomains; a leading '*' or '.' and a ':port'
# are ignored; IP ranges never match a host name.
function Get-NoProxyExemption {
    param([string]$list)
    $entries = @("$List".ToLower() -split ',' | ForEach-Object { $_.Trim() -replace ':\d*$','' } | Where-Object { $_ })
    foreach ($h in @('api.anthropic.com','claude.ai','statsig.anthropic.com','api.openai.com','chatgpt.com','auth.openai.com')) {
        foreach ($e in $entries) {
            if ($e -eq '*') { $h; break }
            $d = $e.TrimStart('*').TrimStart('.')
            if ($d -and ($h -eq $d -or $h.EndsWith(".$d"))) { $h; break }
        }
    }
}

# Does Claude's settings.json carry exactly our proxy?
function Test-ClaudeSettingsPinned {
    try { $o = [IO.File]::ReadAllText($script:CLAUDE_SETTINGS) | ConvertFrom-Json -ErrorAction Stop } catch { return $false }
    $url = "http://127.0.0.1:$($script:HTTP_PORT)"
    return [bool]($o.env -and $o.env.HTTPS_PROXY -eq $url -and $o.env.HTTP_PROXY -eq $url -and $o.env.NO_PROXY -eq $script:NO_PROXY_LIST)
}

# 'pinned <port>' (exactly ours), 'mismatch <port>' (a proxy, not ours), or 'unpinned sync-off|missing'.
function Get-KillswitchPinState {
    if ($script:SYNC_SETTINGS -ne 1) { return 'unpinned sync-off' }
    try { $o = [IO.File]::ReadAllText($script:CLAUDE_SETTINGS) | ConvertFrom-Json -ErrorAction Stop } catch { return 'unpinned missing' }
    $u = "$($o.env.HTTPS_PROXY)"
    if (-not $u) { return 'unpinned missing' }
    $port = ($u.TrimEnd('/') -split ':')[-1]
    if (Test-ClaudeSettingsPinned) { return "pinned $port" }
    return "mismatch $port"
}

# Pin Claude's settings when missing or wrong. Returns a one-line notice when it
# changed something, nothing otherwise (so a new window stays quiet).
function Confirm-KillswitchPin {
    if (-not (Test-KillswitchOn) -or $script:SYNC_SETTINGS -ne 1 -or (Test-ClaudeSettingsPinned)) { return }
    try { _settings-sync-on 6>$null | Out-Null } catch { return }
    if (Test-ClaudeSettingsPinned) {
        return "[Kill switch] Claude's settings now point at the tunnel (127.0.0.1:$($script:HTTP_PORT)): while it is down Claude cannot connect, so it never goes out directly. Details: proxy-config killswitch"
    }
}

# Everything that would let Claude/Codex traffic leak, checked right before
# launch. Prints one reason and one fix and returns $false; $true when all is well.
function Test-KillswitchLaunch {
    param([int]$HttpPort, [int]$SocksPort, [string]$Identity)
    if (-not (Test-KillswitchOn)) { return $true }
    $hosts = @(Get-NoProxyExemption $script:NO_PROXY_LIST)
    if ($hosts.Count) {
        Write-Host "[Kill switch] NO_PROXY would send $($hosts -join ' ') DIRECT (from your own IP) - not launched." -ForegroundColor Red
        Write-Host "              Fix: remove the matching entries from NO_PROXY_EXTRA (proxy-config edit)." -ForegroundColor Yellow
        return $false
    }
    # Our ssh is the one the owner published - checked by start time, so a reused PID is not it.
    if (-not (Test-RecoverySharedProxy)) {
    $own = 0
    if (-not $Identity) { $Identity = Join-Path (Get-RecoveryRoot) 'main' }
    $rec = Get-RecoveryStatus $Identity sshpid
    if ($rec.Pid -and (Test-RecoveryProcess ([int]$rec.Pid) "$($rec.Started)")) { $own = [int]$rec.Pid }
    if (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue) {
        foreach ($port in @($HttpPort, $SocksPort)) {
            $fix = if ($port -eq $HttpPort) { "proxy-config set HTTP_PORT $($HttpPort + 10)" } else { "proxy-config set SOCKS_PORT $($SocksPort + 10)" }
            foreach ($c in @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue)) {
                if ($c.OwningProcess -eq $own) { continue }
                $name = (Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue).ProcessName
                Write-Host "[Kill switch] $name (PID $($c.OwningProcess)) is on proxy port $port, not the tunnel - Claude/Codex traffic could go to it. Not launched." -ForegroundColor Red
                Write-Host "              Fix: close that program, or move the tunnel: $fix" -ForegroundColor Yellow
                return $false
            }
        }
    }
    }
    # Claude reads its settings.json over the window's env, so it must name this same port.
    if ($HttpPort -eq $script:HTTP_PORT -and $script:SYNC_SETTINGS -eq 1) {
        $null = Confirm-KillswitchPin
        $state = Get-KillswitchPinState
        if ($state -ne "pinned $HttpPort") {
            Write-Host "[Kill switch] Claude's settings ($($script:CLAUDE_SETTINGS)) could not be pointed at the tunnel on port $HttpPort ($state) - not launched." -ForegroundColor Red
            Write-Host "              Fix: repair that file (valid JSON), or 'proxy-config killswitch off'." -ForegroundColor Yellow
            return $false
        }
    }
    return $true
}

# proxy-status -fix's kill-switch lines.
function Write-KillswitchReport {
    if (-not (Test-KillswitchOn)) {
        Write-Host "[WARN] Kill switch OFF - with the tunnel down, plain 'claude' / 'codex' go out from your own IP. Fix: proxy-config killswitch on" -ForegroundColor Yellow
        return
    }
    $state = Get-KillswitchPinState
    if ($state -eq "pinned $($script:HTTP_PORT)") { Write-Host "[ OK ]  Kill switch on - Claude's settings pinned to 127.0.0.1:$($script:HTTP_PORT)" -ForegroundColor Green }
    elseif ($state -like 'mismatch*') { Write-Host "[FAIL] Kill switch on, but Claude's settings point at port $($state.Substring(9)) (tunnel: $($script:HTTP_PORT)). Fix: proxy-config killswitch on" -ForegroundColor Red }
    elseif ($state -eq 'unpinned sync-off') { Write-Host "[WARN] Kill switch on, but settings.json is not managed (SYNC_SETTINGS=0): only cc-launched Claude is protected" -ForegroundColor Yellow }
    else { Write-Host "[FAIL] Kill switch on, but Claude's settings are not pinned ($state). Fix: proxy-config killswitch on" -ForegroundColor Red }
    $hosts = @(Get-NoProxyExemption $script:NO_PROXY_LIST)
    if ($hosts.Count) { Write-Host "[FAIL] NO_PROXY would send $($hosts -join ' ') DIRECT - cc/cx refuse to start. Fix: remove those entries (proxy-config edit)" -ForegroundColor Red }
    if ($script:PLAIN_COMMANDS -ne 'auto') { Write-Host "[WARN] plain 'codex' is not protected (Codex reads only the window's env). Fix: proxy-config set PLAIN_COMMANDS auto - or always use cx" -ForegroundColor Yellow }
}

# Kill switch: show it, or switch it (saved to the conf file).
function Set-ProxyKillswitch {
    param([string]$Action = 'status')
    if ($Action -notin @('status','on','off')) { throw 'usage: proxy-config killswitch [status|on|off]' }
    if ($Action -ne 'status') {
        $running = Test-RecoveryOwner (Join-Path (Get-RecoveryRoot) 'main')
        $script:KILLSWITCH = $Action
        Save-ProxyConfigValues @{KILLSWITCH=$script:KILLSWITCH} -NoApply
        if ($Action -eq 'on') {
            $null = Confirm-KillswitchPin
            Write-Host "[OK] Kill switch ON - Claude and Codex cannot go out directly. Saved to $($script:PROXY_CONF)" -ForegroundColor Green
        } elseif ($running) {
            Write-Host "[OK] Kill switch OFF. A tunnel is running, so Claude keeps the proxy until 'proxy-off' / 'cc-stop'." -ForegroundColor Yellow
        } else {
            _settings-sync-off 6>$null
            Write-Host "[OK] Kill switch OFF - with no tunnel, plain 'claude' now goes out directly (from your own IP)." -ForegroundColor Yellow
        }
        return
    }
    if (Test-KillswitchOn) { Write-Host '=== Kill switch: ON ===' -ForegroundColor Cyan }
    else { Write-Host "=== Kill switch: OFF (pre-2.9 behaviour) - 'proxy-config killswitch on' ===" -ForegroundColor Yellow }
    if ($script:SYNC_SETTINGS -ne 1) {
        Write-Host "[!!]  Claude : settings.json is not managed (SYNC_SETTINGS=0) - only cc-launched Claude is protected. Fix: proxy-config set SYNC_SETTINGS 1" -ForegroundColor Yellow
    } elseif (Test-ClaudeSettingsPinned) {
        Write-Host "[ON]  Claude : pinned to 127.0.0.1:$($script:HTTP_PORT) ($($script:CLAUDE_SETTINGS)) - plain 'claude' and IDEs use the tunnel or fail" -ForegroundColor Green
    } elseif (Test-KillswitchOn) {
        Write-Host "[!!]  Claude : $($script:CLAUDE_SETTINGS) does not point at the tunnel - run 'proxy-config killswitch on' to fix it" -ForegroundColor Yellow
    } else {
        Write-Host "[OFF] Claude : not pinned - plain 'claude' goes direct while no tunnel is up"
    }
    if ($script:PLAIN_COMMANDS -eq 'auto') { Write-Host "[ON]  Codex  : protected when started with cx and as plain 'codex'" -ForegroundColor Green }
    else { Write-Host "[..]  Codex  : protected when started with cx; plain 'codex' reads only your window and may go direct (proxy-config set PLAIN_COMMANDS auto)" }
    $hosts = @(Get-NoProxyExemption $script:NO_PROXY_LIST)
    if (-not $hosts.Count) { Write-Host '[OK]  NO_PROXY : no API host is exempted' -ForegroundColor Green }
    else { Write-Host "[!!]  NO_PROXY : would send $($hosts -join ' ') DIRECT - remove those entries (proxy-config edit)" -ForegroundColor Red }
    Write-Host '      Not covered: the Claude Desktop app, browsers and other apps (chrome-proxy has its own fail-closed rules).' -ForegroundColor DarkGray
}

# The real program, never a function of the same name (PLAIN_COMMANDS=auto
# defines 'claude' / 'codex' functions). npm installs claude.ps1 (ExternalScript)
# and claude.cmd (Application).
function Get-AppCommand {
    param([string]$Name)
    return (Get-Command $Name -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1)
}

# Codex (0.16x+) runs a shared background server that keeps the proxy settings
# it was started with: a later cx would go through that old proxy - another
# node, a stopped tunnel, or no proxy at all. --no-daemon makes this Codex use
# the proxy cx sets. Checked once per session; older Codex has no such option.
function Get-CodexPreArgs($Exe) {
    if ($null -eq $script:CODEX_NO_DAEMON) {
        $help = try { & $Exe --help 2>$null | Out-String } catch { '' }
        $script:CODEX_NO_DAEMON = [bool]($help -match '--no-daemon')
    }
    if ($script:CODEX_NO_DAEMON) { '--no-daemon' }
}

# Plain 'claude' / 'codex' with PLAIN_COMMANDS=auto: through the tunnel, in safe
# mode (the app's own prompts), quietly - profile messages only on failure, on
# stderr - so 'claude -p ... | ConvertFrom-Json' keeps working.
# TELEMETRY = 'off': Claude only, for this one run (no telemetry, error reports or auto-update).
# (Unusual parameter names: the script block reads the caller's $app, $pre, $exe.)
function Invoke-WithAppEnv { param([string]$AppEnvName, [scriptblock]$AppEnvRun)
    if ($AppEnvName -ne 'claude' -or $script:TELEMETRY -ne 'off') { & $AppEnvRun; return }
    $appEnvOld = $env:CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC
    $env:CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = '1'
    try { & $AppEnvRun } finally { $env:CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = $appEnvOld }
}

function Invoke-PlainLaunch {
    $name = "$($args[0])"
    $rest = @($args | Select-Object -Skip 1)
    $exe = Get-AppCommand $name
    if (-not $exe) {
        $pkg = if ($name -eq 'codex') { '@openai/codex' } else { '@anthropic-ai/claude-code' }
        [Console]::Error.WriteLine("[Err] '$name' not found - install it first: npm install -g $pkg")
        $global:LASTEXITCODE = 1; return
    }
    # Version/help need no network.
    if ($rest.Count -and "$($rest[0])" -in @('--version','-v','--help','-h')) { & $exe @rest; return }
    if (-not (Test-RecoveryOperation)) { Invoke-RecoveryOperation -Operation 'Invoke-PlainLaunch' -ExtraArguments $args; return }
    $out = @(proxy-up -noverify -provider $name 6>&1)
    $ok = @($out | Where-Object { $_ -is [bool] })
    if (-not ($ok.Count -and $ok[-1])) {
        foreach ($l in ($out | Where-Object { $_ -isnot [bool] })) { [Console]::Error.WriteLine("$l") }
        $global:LASTEXITCODE = 1; return
    }
    $subscriber = $null
    if ($script:TUNNEL_WATCHDOG -and -not (Test-RecoverySharedProxy)) {
        try { $identity = Start-RecoveryOwner $name 6>$null; $subscriber = Start-RecoverySubscriber $identity $name } catch { [Console]::Error.WriteLine("[Warn] $($_.Exception.Message)") }
    }
    Exit-RecoveryOperation
    if ($name -eq 'codex') { $rest = @(Get-CodexPreArgs $exe) + $rest }
    try { Invoke-WithAppEnv $name { & $exe @rest } }
    finally {
        $exitCode = $global:LASTEXITCODE
        Stop-RecoverySubscriber $subscriber
        $global:LASTEXITCODE = $exitCode
    }
}

# Define or remove the plain-command functions to match PLAIN_COMMANDS. Only our
# own functions are removed - a user's own 'claude' function is left alone.
function Set-PlainCommands {
    foreach ($n in @('claude','codex')) {
        if ($script:PLAIN_COMMANDS -eq 'auto') {
            Set-Item -Path "function:global:$n" -Value ([scriptblock]::Create("Invoke-PlainLaunch $n @args"))
        } else {
            # Lookup/removal need the unqualified path: with 'global:' Get-Item finds
            # nothing and Remove-Item silently removes nothing.
            $f = Get-Item -Path "function:$n" -ErrorAction SilentlyContinue
            if ($f -and "$($f.ScriptBlock)" -match 'Invoke-PlainLaunch') { Remove-Item -Path "function:$n" }
        }
    }
}

# ============================================================
# Nodes: catalogue (nodes.json) + ~\.ssh\config aliases + per-node Chrome tunnels
# ============================================================

# The catalogue as objects: Idx Name Alias Host User SshPort ProxyPort Region Note HostKey
# Idx is the node's 'slot' (its Chrome-tunnel port offset), or its position when
# the catalogue has no slots.
function Get-ProxyCatalogueNodes { param([string]$Path=$script:NODES_CACHE)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return @() }
    try { $cat = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json } catch { return @() }
    $out = @(); $i = 0
    foreach ($n in @($cat.nodes)) {
        $out += [pscustomobject]@{
            Idx = $(if ($null -ne $n.slot -and "$($n.slot)" -match '^\d+$') { [int]$n.slot } else { $i }); Name = "$($n.name)"; Alias = "$($n.alias)"; Host = "$($n.host)"; User = "$($n.user)"
            SshPort = $(if ($n.ssh_port) { [int]$n.ssh_port } else { 22 })
            ProxyPort = $(if ($n.proxy_port) { [int]$n.proxy_port } else { 8888 })
            Region = "$($n.region)"; Note = "$($n.note)"; HostKey = "$($n.hostkey)"
        }
        $i++
    }
    return $out
}

# The optional registry contains references to existing SSH aliases. Its routes
# have independent names and slots, even when several use the same SSH server.
function New-ProxyGatewayRecord {
    param([string[]]$Fields,[object[]]$Catalogue,[object[]]$Existing,[string]$Source)
    if ($Fields.Count -ne 4) { throw "Invalid gateway at ${Source}: expected four tab-separated fields." }
    $name,$alias,$http,$socks=$Fields
    foreach ($value in @($name,$alias)) {
        if ($value -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_.-]*\z') { throw "Invalid gateway name or SSH alias at $Source." }
    }
    if (-not (Test-ProxyNodePortValue $http) -or -not (Test-ProxyNodePortValue $socks) -or $http -eq $socks) {
        throw "Invalid gateway ports at ${Source}: use two distinct ports from 1 to 65535."
    }
    if ($name -eq 'main' -or $name -eq $alias -or (Test-SshAlias $name) -or @($Catalogue | Where-Object { $_.Name -eq $name -or $_.Alias -eq $name }).Count) {
        throw "Gateway name '$name' at $Source conflicts with main, a node, or an SSH alias."
    }
    foreach ($row in $Existing) {
        if ($row.Name -eq $name -or ($row.Alias -eq $alias -and $row.ProxyPort -eq $http -and $row.RemoteSocksPort -eq $socks)) {
            throw "Duplicate gateway name or route at $Source."
        }
    }
    return [pscustomobject]@{Name=$name;Alias=$alias;Host=$alias;User='';SshPort=22;Idx=-1;Region='';Note='';HostKey=''
        Gateway=$true;SocksMode='relay';ProxyPort=[int]$http;RemoteSocksPort=[int]$socks}
}
function Get-ProxyGatewayRecords { param([object[]]$Catalogue)
    if (-not $script:GATEWAYS_FILE -or -not [IO.File]::Exists($script:GATEWAYS_FILE)) { return }
    $records=@(); $number=0
    foreach ($line in [IO.File]::ReadAllLines($script:GATEWAYS_FILE,[Text.UTF8Encoding]::new($false,$true))) {
        $number++
        if (-not $line.Trim() -or $line.TrimStart().StartsWith('#')) { continue }
        $records+=New-ProxyGatewayRecord ($line -split "`t") $Catalogue $records "$($script:GATEWAYS_FILE) line $number"
    }
    return $records
}
function Get-ProxyNodes {
    $catalogue=@(Get-ProxyCatalogueNodes)
    $gateways=@(Get-ProxyGatewayRecords $catalogue)
    foreach ($row in $gateways) { $row.Idx=Get-NodeLocalSlot $row.Name }
    return ($catalogue+$gateways)
}
function Invoke-ProxyGatewayCommand {
    param([string[]]$Arguments)
    if (-not (Test-RecoveryOperation)) {
        Invoke-RecoveryOperation -Operation 'Invoke-ProxyGatewayCommand' -Parameters $PSBoundParameters
        return
    }
    $catalogue=@(Get-ProxyCatalogueNodes)
    $rows=@(Get-ProxyGatewayRecords $catalogue)
    $action=$Arguments[0]; $name=$Arguments[1]
    if ($action -eq 'list' -and $Arguments.Count -eq 1) {
        foreach ($row in $rows) { "$($row.Name)`t$($row.Alias)`t$($row.ProxyPort)`t$($row.RemoteSocksPort)" }
        return
    }
    if ($action -eq 'add' -and $Arguments.Count -eq 5) {
        $new=New-ProxyGatewayRecord $Arguments[1..4] $catalogue $rows 'gateway add'
        if (-not (Test-SshAlias $new.Alias)) { throw "Gateway SSH alias '$($new.Alias)' must already exist in ~/.ssh/config." }
        $new.Idx=Get-NodeLocalSlot $new.Name -Preview
        $saved=Get-ProxySavedConfig
        Assert-ProxyNodePorts $saved -AdditionalNode $new
        $null=Get-NodeLocalSlot $new.Name
        $rows+=$new
    } elseif ($action -eq 'remove' -and $Arguments.Count -eq 2) {
        $row=$rows | Where-Object Name -eq $name | Select-Object -First 1
        if (-not $row) { throw "Unknown gateway '$name'. Run proxy-nodes gateway list." }
        $saved=Get-ProxySavedConfig -SkipPortValidation
        $main=Join-Path (Get-RecoveryRoot) main
        $settings=@($saved)
        if (Test-RecoveryOwner $main) { $settings+=Get-RecoveryStatus $main descriptor }
        foreach ($cfg in $settings) {
            if ($cfg.SSH_SOCKS_MODE -eq 'relay' -and $cfg.SSH_HOST -eq $row.Alias -and $cfg.REMOTE_PROXY_PORT -eq $row.ProxyPort -and $cfg.REMOTE_SOCKS_PORT -eq $row.RemoteSocksPort) {
                throw "Gateway '$name' is the default route. Switch the default first."
            }
        }
        if (Test-RecoveryOwner (Join-Path (Get-RecoveryRoot) "node-$name")) { throw "Gateway '$name' is active. Stop it before removal." }
        $rows=@($rows | Where-Object Name -ne $name)
    } else { throw 'Usage: proxy-nodes gateway add NAME SSH_ALIAS HTTP_PORT SOCKS_PORT | list | remove NAME' }
    $lines=@('# claude-proxy gateways v1')+@(foreach ($row in $rows) { "$($row.Name)`t$($row.Alias)`t$($row.ProxyPort)`t$($row.RemoteSocksPort)" })
    $tmp="$($script:GATEWAYS_FILE).$([guid]::NewGuid()).tmp"
    try {
        [IO.File]::WriteAllLines($tmp,[string[]]$lines,[Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($script:GATEWAYS_FILE)) { [IO.File]::Replace($tmp,$script:GATEWAYS_FILE,"$tmp.bak") }
        else { [IO.File]::Move($tmp,$script:GATEWAYS_FILE) }
    } finally { [IO.File]::Delete($tmp); [IO.File]::Delete("$tmp.bak") }
    if ($action -eq 'add') {
        Write-Host "[OK] Gateway '$($new.Name)' registered: ssh alias $($new.Alias), server ports HTTP $($new.ProxyPort) / SOCKS $($new.RemoteSocksPort)." -ForegroundColor Green
        Write-Host "     Connect it: tunnel-start $($new.Name)      Use it: cc --node $($new.Name) (or cx --node $($new.Name))      Make it the default: proxy-nodes use $($new.Name)"
    } else { Write-Host "[OK] Gateway '$name' removed from $($script:GATEWAYS_FILE)." -ForegroundColor Green }
}

# --- catalogue from DNS (PROXY_DOMAIN) -------------------------------------------
# One TXT value per node at _claude-proxy.<domain>, space-separated key=value:
#   v=cp1 name=jp2 slot=3 region=Japan [alias=jpvpn2] [host=jpvpn2.example.com]
#         [user=] [ssh=22] [proxy=8888] [note=Second_JP_VM] [hostkey=ssh-ed25519:AAAA...]
# Required: v=cp1, name, slot. alias defaults to <letters>vpn<digits> of the name
# (jp -> jpvpn, jp2 -> jpvpn2), host to <alias>.<domain>. '_' in region/note is a
# space; the ':' in hostkey stands for the space between key type and key.

# TXT records of a DNS name (multi-string records joined). Windows' resolver
# first, then DNS-over-HTTPS.
function Get-DnsTxt { param([string]$Fqdn)
    $out = @()
    if (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue) {
        try {
            $out = @(Resolve-DnsName -Name $Fqdn -Type TXT -DnsOnly -QuickTimeout -ErrorAction Stop |
                     Where-Object { $_.Type -eq 'TXT' } | ForEach-Object { $_.Strings -join '' })
        } catch {}
    }
    if ($out.Count -eq 0) {
        $ProgressPreference = 'SilentlyContinue'   # see _fetch-file
        foreach ($u in 'https://cloudflare-dns.com/dns-query', 'https://dns.google/resolve') {
            try {
                $r = Invoke-RestMethod -UseBasicParsing -Uri "$($u)?name=$Fqdn&type=TXT" -Headers @{ accept = 'application/dns-json' } -TimeoutSec 6
                $out = @($r.Answer | Where-Object { $_.type -eq 16 } |
                         ForEach-Object { ($_.data -replace '"\s*"', '') -replace '^"|"$', '' })
                if ($out.Count -gt 0) { break }
            } catch {}
        }
    }
    return $out
}

# A nodes.json (same shape as the published one, one node per line, sorted by
# slot) built from the TXT records of _claude-proxy.<domain>. $null when there are none.
function ConvertTo-NodesJsonFromDns { param([string]$domain)
    $nodes = @()
    foreach ($rec in (Get-DnsTxt "_claude-proxy.$Domain")) {
        $words = @("$rec".Trim() -split '\s+')
        if ($words[0] -ne 'v=cp1') { continue }
        $kv = @{}
        foreach ($w in ($words | Select-Object -Skip 1)) {
            $i = $w.IndexOf('=')
            if ($i -gt 0) { $kv[$w.Substring(0, $i)] = $w.Substring($i + 1) }
        }
        if ("$($kv.name)" -notmatch '^[A-Za-z][A-Za-z0-9]*$' -or "$($kv.slot)" -notmatch '^\d+$') {
            Write-Host "[Warn] Ignoring a TXT record without a valid name/slot: $rec" -ForegroundColor Yellow
            continue
        }
        $null = $kv.name -match '^(.*?)(\d*)$'
        $alias = if ($kv.ContainsKey('alias')) { $kv.alias } else { "$($Matches[1])vpn$($Matches[2])" }
        $nodes += [pscustomobject][ordered]@{
            name       = $kv.name
            alias      = $alias
            host       = $(if ($kv.ContainsKey('host')) { $kv.host } else { "$alias.$Domain" })
            user       = "$($kv.user)"
            ssh_port   = $(if ("$($kv.ssh)" -match '^\d+$') { [int]$kv.ssh } else { 22 })
            proxy_port = $(if ("$($kv.proxy)" -match '^\d+$') { [int]$kv.proxy } else { 8888 })
            region     = "$($kv.region)" -replace '_', ' '
            note       = "$($kv.note)" -replace '_', ' '
            hostkey    = ([regex]'[:]').Replace("$($kv.hostkey)", ' ', 1)
            slot       = [int]$kv.slot
        }
    }
    if ($nodes.Count -eq 0) { return $null }
    $lines = @($nodes | Sort-Object slot | ForEach-Object { '    ' + ($_ | ConvertTo-Json -Compress) })
    return (@(
        '{',
        "  `"_comment`": `"Generated by proxy-nodes from the DNS TXT records at _claude-proxy.$Domain - edit DNS, not this file.`",",
        '  "version": 1,',
        "  `"source`": `"dns:$Domain`",",
        "  `"updated`": `"$(Get-Date -Format 'yyyy-MM-dd')`",",
        '  "nodes": [',
        ($lines -join ",`n"),
        '  ]',
        '}'
    ) -join "`n")
}

# 'ssh <target> claude-proxy-nodes' without any prompt; stdout / stderr go to files.
# Returns the exit code. (Start-Process: no Windows PowerShell stderr-wrapping quirks.)
function Invoke-NodesSsh { param([string]$Target, [string]$OutFile, [string]$ErrFile)
    try {
        $p = Start-Process -FilePath 'ssh' -NoNewWindow -Wait -PassThru -ErrorAction Stop `
            -RedirectStandardOutput $OutFile -RedirectStandardError $ErrFile `
            -ArgumentList @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8', '-o', 'StrictHostKeyChecking=accept-new', $Target, 'claude-proxy-nodes')
        return $p.ExitCode
    } catch {
        Set-Content -Path $ErrFile -Value $_.Exception.Message
        return 255
    }
}

# The node list from a VM over SSH (forge proxynodes-manager serves it to anyone
# who can log in, tunnel-only accounts included). $false with a clear reason.
function Get-NodesViaSsh { param([string]$Target, [string]$OutFile)
    Write-Host "[Nodes] Fetching the node list from $Target over SSH..." -ForegroundColor Cyan
    $errFile = "$OutFile.err"
    $rc  = Invoke-NodesSsh $Target $OutFile $errFile
    $out = if (Test-Path $OutFile) { "$(Get-Content $OutFile -Raw)" } else { '' }
    $err = if (Test-Path $errFile) { "$(Get-Content $errFile -Raw)" } else { '' }
    Remove-Item $errFile -Force -ErrorAction SilentlyContinue
    if ($rc -eq 0 -and $out -match '"nodes"') {
        $out = $out -replace '"source":\s*"ssh"', ('"source": "ssh:' + $Target + '"')
        [System.IO.File]::WriteAllText($OutFile, $out)
        return $true
    }
    if ("$out$err" -match 'tunnel-only account') {
        Write-Host "[Err] $Target answered, but doesn't serve the node list yet - admin: install forge proxynodes-manager there (and its sshd ForceCommand)" -ForegroundColor Red
    } elseif ("$out$err" -match 'claude-proxy-nodes.*not found|not found.*claude-proxy-nodes') {
        Write-Host "[Err] $Target has no 'claude-proxy-nodes' command - admin: install forge proxynodes-manager there" -ForegroundColor Red
    } else {
        $last = @($err -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1
        Write-Host "[Err] Could not get the node list from $($Target): $last" -ForegroundColor Red
        Write-Host "      Try 'ssh $Target' by hand (a key with a passphrase has to be loaded in ssh-agent)." -ForegroundColor Yellow
    }
    return $false
}

# How the node list is currently sourced, in words.
function Get-NodesSourceDesc {
    if ($script:NODES_FROM) { return "VM $($script:NODES_FROM) (over SSH)" }
    if ($script:PROXY_DOMAIN) { return "the DNS of $($script:PROXY_DOMAIN)" }
    return "the guide's list"
}

# Download / discover the catalogue into $OutFile. $false on failure.
# -NoFallback: only the configured source (used while a new source is being set).
function Get-NodesCatalogue { param([string]$OutFile, [switch]$NoFallback)
    if ($script:NODES_FROM) {
        if (Get-NodesViaSsh $script:NODES_FROM $OutFile) { return $true }
        if ($NoFallback) { return $false }
        # The chosen VM is down / moved: ask the other VMs we already know.
        foreach ($n in Get-ProxyCatalogueNodes) {
            if (-not $n.Alias -or $n.Alias -eq $script:NODES_FROM -or -not (Test-SshAlias $n.Alias)) { continue }
            if (Get-NodesViaSsh $n.Alias $OutFile) {
                Write-Host "[Info] $($script:NODES_FROM) didn't answer - took the list from $($n.Alias) instead (your setting is unchanged; 'proxy-nodes -from $($n.Alias)' switches for good)" -ForegroundColor Yellow
                return $true
            }
        }
        return $false
    }
    if ($script:PROXY_DOMAIN) {
        Write-Host "[Nodes] Looking up the nodes of $($script:PROXY_DOMAIN) (DNS TXT _claude-proxy.$($script:PROXY_DOMAIN))..." -ForegroundColor Cyan
        $json = ConvertTo-NodesJsonFromDns $script:PROXY_DOMAIN
        if (-not $json) {
            Write-Host "[Err] No valid 'v=cp1' TXT records at _claude-proxy.$($script:PROXY_DOMAIN) - check the domain (proxy-config set PROXY_DOMAIN <domain>) or ask your admin." -ForegroundColor Red
            return $false
        }
        [System.IO.File]::WriteAllText($OutFile, $json + "`n")
        return $true
    }
    Write-Host "[Nodes] Fetching the node catalogue..." -ForegroundColor Cyan
    try { _fetch-file "$($script:REPO_RAW)/nodes.json" $OutFile } catch {
        Write-Host "[Err] Download failed: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "       GitHub not reachable from here? Try 'proxy-up' first, then again." -ForegroundColor Yellow
        return $false
    }
    return $true
}

# Node object for a NAME or ALIAS ($null if unknown).
function Find-ProxyNode { param([string]$Want)
    if (-not $Want) { return $null }
    foreach ($n in Get-ProxyNodes) { if ($n.Name -eq $Want -or (-not $n.Gateway -and $n.Alias -eq $Want)) { return $n } }
    return $null
}

# Name of the node cc/cx currently use ('' when SSH_HOST isn't in the catalogue).
function Get-ActiveNodeName {
    if ($script:SSH_SOCKS_MODE -eq 'relay') {
        foreach ($row in Get-ProxyNodes) {
            if ($row.Gateway -and $row.Alias -eq $script:SSH_HOST -and $row.ProxyPort -eq $script:REMOTE_PROXY_PORT -and $row.RemoteSocksPort -eq $script:REMOTE_SOCKS_PORT) { return $row.Name }
        }
        return ''
    }
    $n = Find-ProxyNode $script:SSH_HOST
    if ($n) { return $n.Name } else { return '' }
}

# A node's host is "provisioned" once the admin replaced the <placeholder>.
function Test-NodeProvisioned { param([string]$NodeHost) return ($NodeHost -and -not $NodeHost.StartsWith('<')) }

function Get-NodeSocksPort { param([int]$Idx) return ($script:NODE_SOCKS_BASE + $Idx) }

# The fixed slot of a plain ssh alias (not in the node list): the saved one, or
# the lowest free slot from 100 up, saved. Slots below 100 belong to the node list.
function Get-NodeLocalSlot { param([string]$Alias,[switch]$Preview)
    $used = @{}
    foreach ($line in @(Get-Content -LiteralPath $script:LOCAL_NODES -ErrorAction SilentlyContinue)) {
        $a, $n = "$line".Trim() -split '\s+', 2
        if ("$n" -notmatch '^\d+$') { continue }
        if ($a -eq $Alias) { return [int]$n }
        $used[[int]$n] = $true
    }
    if (-not (Test-RecoveryOperation)) {
        return (Invoke-RecoveryOperation -Operation 'Get-NodeLocalSlot' -Parameters $PSBoundParameters)
    }
    foreach ($node in Get-ProxyCatalogueNodes) { $used[[int]$node.Idx] = $true }
    $slot = 100
    while ($used.ContainsKey($slot)) { $slot++ }
    if (-not $Preview) { Add-Content -LiteralPath $script:LOCAL_NODES -Value "$Alias $slot" -Encoding ascii }
    return $slot
}

# The recovery slot of a node: 'main' for the default node (main ports), else
# node-<name>. $null, with the reason, for an unknown or unprovisioned node.
function Get-NodeSlot { param([string]$Name)
    $n = Find-ProxyNode $Name
    if (-not $n) {
        # Not in the node list, but a plain ssh alias: a node of its own.
        if (Test-SshAlias $Name) { return "node-$Name" }
        Write-Host "[Err] Unknown node '$Name'. It is not in the node list ('proxy-nodes') and not an alias in ~\.ssh\config." -ForegroundColor Red
        return $null
    }
    if (-not (Test-NodeProvisioned $n.Host)) {
        Write-Host "[Err] Node '$($n.Name)' has no address in the catalogue yet - ask your admin, then 'proxy-nodes -refresh'." -ForegroundColor Red
        return $null
    }
    return "node-$($n.Name)"
}

# The tunnel settings of a (non-default) node: its ssh alias (which carries user,
# key and port) and its fixed ports. $null, with the fix, when a port collides.
function Get-NodeContext { param([string]$Name,[hashtable]$Settings)
    $slot=Get-NodeSlot $Name
    if (-not $slot) { return $null }
    if ($slot -eq 'main') {
        return (@{Name=$Name;Slot='main';SSH_HOST=$script:SSH_HOST;SSH_USER=$script:SSH_USER;SSH_KEY=$script:SSH_KEY;SSH_PORT=$script:SSH_PORT
            HTTP_PORT=$script:HTTP_PORT;SOCKS_PORT=$script:SOCKS_PORT;REMOTE_PROXY_PORT=$script:REMOTE_PROXY_PORT} + (Get-RecoverySocksRoute))
    }
    $identity=Join-Path (Get-RecoveryRoot) $slot
    if (-not $Settings -and -not (Test-RecoverySharedProxy) -and (Test-RecoveryOwner $identity)) {
        $record=Get-RecoveryStatus $identity descriptor
        $route=Get-RecoverySocksRoute $record
        if ($record.HTTP_PORT -and $record.SOCKS_PORT) {
            return (@{Name=($slot -replace '^node-','');Slot=$slot;SSH_HOST=$record.SSH_HOST;SSH_USER=$record.SSH_USER;SSH_KEY=$record.SSH_KEY;SSH_PORT=$record.SSH_PORT
                HTTP_PORT=$record.HTTP_PORT;SOCKS_PORT=$record.SOCKS_PORT;REMOTE_PROXY_PORT=$record.REMOTE_PROXY_PORT} + $route)
        }
    }
    $n = Find-ProxyNode $Name
    if (-not $n) {
        # A plain ssh alias: its local slot; the alias carries user, key and port, and
        # its VM is assumed to run tinyproxy on the same port as the default node.
        if (-not (Test-SshAlias $Name)) { return $null }
        $remote=if ($Settings) { $Settings.REMOTE_PROXY_PORT } else { $script:REMOTE_PROXY_PORT }
        if ($(if ($Settings) { $Settings.SSH_SOCKS_MODE } else { $script:SSH_SOCKS_MODE }) -eq 'relay') { $remote=8888 }
        $n = [pscustomobject]@{ Name=$Name; Alias=$Name; Idx=(Get-NodeLocalSlot $Name); SshPort=22; ProxyPort=$remote }
    }
    $portSettings=if ($Settings) { $Settings } else { @{NODE_PORTS=$script:NODE_PORTS;NODE_HTTP_BASE=$script:NODE_HTTP_BASE;NODE_SOCKS_BASE=$script:NODE_SOCKS_BASE} }
    $pair=Get-ProxyNodePorts -Name $n.Name -Index $n.Idx -Settings $portSettings
    $http=$pair.HTTP_PORT; $socks=$pair.SOCKS_PORT
    if ($http -eq $socks) { throw "Node '$($n.Name)' requires different HTTP and SOCKS ports. Fix: proxy-config edit." }
    if ($http -in @($script:HTTP_PORT, $script:SOCKS_PORT)) {
        Write-Host "[Err] Node '$($n.Name)' would use port $http, which the default tunnel uses. Fix: proxy-config set NODE_HTTP_BASE $($script:HTTP_PORT + 100)" -ForegroundColor Red
        return $null
    }
    if ($socks -in @($script:HTTP_PORT, $script:SOCKS_PORT)) {
        Write-Host "[Err] Node '$($n.Name)' would use port $socks, which the default tunnel uses. Fix: proxy-config set NODE_SOCKS_BASE $($script:SOCKS_PORT + 100)" -ForegroundColor Red
        return $null
    }
    return @{ Name=$n.Name; Slot="node-$($n.Name)"; SSH_HOST=$n.Alias; SSH_USER=''; SSH_KEY=''; SSH_PORT=$n.SshPort
              HTTP_PORT=$http; SOCKS_PORT=$socks; REMOTE_PROXY_PORT=$n.ProxyPort
              SSH_SOCKS_MODE=$(if ($n.Gateway) {'relay'} else {'dynamic'}); REMOTE_SOCKS_PORT=[int]$n.RemoteSocksPort }
}

# Run a script block with this window's tunnel settings pointed at a node, then
# put them back - the owner started inside writes the node's descriptor.
function Use-NodeContext { param([hashtable]$Context, [scriptblock]$Block)
    $keys = @('SSH_HOST','SSH_USER','SSH_KEY','SSH_PORT','HTTP_PORT','SOCKS_PORT','REMOTE_PROXY_PORT','SSH_SOCKS_MODE','REMOTE_SOCKS_PORT')
    $saved = @{}
    foreach ($k in $keys) { $saved[$k] = Get-Variable -Name $k -Scope Script -ValueOnly -ErrorAction SilentlyContinue }
    try {
        Use-RecoveryDescriptor $Context $keys
        & $Block
    } finally {
        foreach ($k in $keys) {
            if ($null -ne $saved[$k]) { Set-Variable -Name $k -Scope Script -Value $saved[$k] }
            else { Remove-Variable -Name $k -Scope Script -ErrorAction SilentlyContinue }
        }
    }
}

function Test-SshAlias { param([string]$Alias)
    $cfg = Join-Path $HOME '.ssh\config'
    $pattern='^\s*Host\s+(?:[^#\s]+\s+)*?"?'+[regex]::Escape($Alias)+'"?(?=\s|#|$)'
    return ((Test-Path $cfg) -and (Select-String -LiteralPath $cfg -Pattern $pattern -Quiet))
}

# A field (IdentityFile, User, ...) of an ~\.ssh\config alias ('' if none) - new
# nodes reuse the key AND the username the wizard set up for the first one.
function Get-SshField { param([string]$Alias, [string]$Field)
    $cfg = Join-Path $HOME '.ssh\config'
    if (-not (Test-Path $cfg)) { return '' }
    $in = $false
    foreach ($ln in (Get-Content $cfg)) {
        if ($ln -match '^\s*Host\s+(.+)$') { $in = (($Matches[1] -split '\s+') -contains $Alias); continue }
        if ($in -and $ln -match "^\s*$Field\s+(.+?)\s*$") { return ($Matches[1] -replace '^"|"$', '') }
    }
    return ''
}
function Get-SshIdentity { param([string]$Alias) return (Get-SshField $Alias 'IdentityFile') }

# Append a Host block (same shape as the setup wizard writes).
function Add-SshAlias { param([string]$Alias, [string]$NodeHost, [string]$User, [int]$Port, [string]$Key)
    $sshDir = Join-Path $HOME '.ssh'
    if (-not (Test-Path $sshDir)) { New-Item -ItemType Directory -Force -Path $sshDir | Out-Null }
    $entry  = "`nHost $Alias`n    HostName $NodeHost`n"
    if ($User)         { $entry += "    User $User`n" }
    if ($Port -ne 22)  { $entry += "    Port $Port`n" }
    if ($Key)          { $entry += "    IdentityFile `"$Key`"`n" }
    $entry += "    AddKeysToAgent yes`n"
    Add-Content -Path (Join-Path $sshDir 'config') -Value $entry -Encoding ascii
}

# Node-list data is untrusted (DNS TXT can be spoofed on the networks this is
# for): only plain tokens may reach ~\.ssh\config or ~\.ssh\known_hosts.
function Test-NodeField { param([string]$Kind, [string]$Value)
    switch ($Kind) {
        'alias'   { return ($Value -cmatch '^[A-Za-z0-9._][A-Za-z0-9._-]*$') }
        'host'    { return ($Value -cmatch '^[A-Za-z0-9.:][A-Za-z0-9.:-]*$') }
        'user'    { return ($Value -cmatch '^([A-Za-z0-9._][A-Za-z0-9._-]*)?$') }
        'port'    { return ("$Value" -match '^[0-9]{1,5}$' -and [int]$Value -ge 1 -and [int]$Value -le 65535) }
        'hostkey' { return ($Value -cmatch '^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-[a-z0-9@.-]+) [A-Za-z0-9+/]+={0,2}$') }
    }
    return $false
}

# Pin a node's host key so the first connection never stops at "Are you sure...?".
# Only for a host that has NO key yet: ssh accepts any key listed for a host, so
# adding a second one (e.g. from a spoofed node list) would weaken the pin.
function Add-KnownHost { param([string]$NodeHost, [int]$Port, [string]$HostKey)
    if (-not $HostKey -or -not (Test-NodeProvisioned $NodeHost)) { return }
    if (-not (Test-NodeField host $NodeHost) -or -not (Test-NodeField port $Port) -or -not (Test-NodeField hostkey $HostKey)) {
        Write-Host "[Warn] Ignoring an invalid host key for '$NodeHost' in the node list." -ForegroundColor Yellow
        return
    }
    $kh = Join-Path $HOME '.ssh\known_hosts'
    $entry = if ($Port -eq 22) { $NodeHost } else { "[$NodeHost]:$Port" }
    if (-not (Get-Command ssh-keygen -ErrorAction SilentlyContinue)) { return }   # ssh asks (accept-new) instead
    $known = @()
    if (Test-Path -LiteralPath $kh) { $known = @(& ssh-keygen -F $entry -f $kh 2>$null | Where-Object { $_ -and -not $_.StartsWith('#') }) }
    if ($known.Count) {
        foreach ($line in $known) { $f = "$line" -split '\s+'; if ($f.Count -ge 3 -and "$($f[1]) $($f[2])" -ceq $HostKey) { return } }
        Write-Host "[Warn] The node list has a different host key for $entry than ~\.ssh\known_hosts - kept yours." -ForegroundColor Yellow
        Write-Host "       If your admin rebuilt that VM: ssh-keygen -R '$entry', then connect once." -ForegroundColor Yellow
        return
    }
    $null = New-Item -ItemType Directory -Force -Path (Split-Path $kh)
    Add-Content -Path $kh -Value "$entry $HostKey" -Encoding ascii
    Write-Host "[OK] Host key for $NodeHost pinned in ~\.ssh\known_hosts" -ForegroundColor Green
}

# Make sure a catalogue node has an ssh alias (creates it from the catalogue if
# missing, reusing the active alias's key). $false when the node has no host yet.
function Confirm-NodeAlias { param($Node)
    if ($Node.Gateway) {
        if (Test-SshAlias $Node.Alias) { return $true }
        throw "Gateway SSH alias '$($Node.Alias)' is missing from ~/.ssh/config."
    }
    if (-not (Test-NodeField alias $Node.Alias)) {
        Write-Host "[Err] Node '$($Node.Name)' has an invalid ssh alias in the node list - ask your admin." -ForegroundColor Red
        return $false
    }
    if (Test-SshAlias $Node.Alias) { Add-KnownHost $Node.Host $Node.SshPort $Node.HostKey; return $true }
    if (-not (Test-NodeProvisioned $Node.Host)) {
        Write-Host "[Err] Node '$($Node.Name)' has no host in the catalogue yet (not provisioned) - ask your admin, then 'proxy-nodes -refresh'." -ForegroundColor Red
        return $false
    }
    if (-not (Test-NodeField host $Node.Host) -or -not (Test-NodeField user $Node.User) -or -not (Test-NodeField port $Node.SshPort)) {
        Write-Host "[Err] Node '$($Node.Name)' has an invalid host, user or SSH port in the node list - nothing was written to ~\.ssh\config. Ask your admin." -ForegroundColor Red
        return $false
    }
    $key = Get-SshIdentity $script:SSH_HOST
    if (-not $key) { $key = $script:SSH_KEY }
    # Catalogue 'user' empty = everyone has their own account: reuse the User of the active alias.
    $user = $Node.User
    if (-not $user) { $user = Get-SshField $script:SSH_HOST 'User' }
    if (-not $user) { $user = $script:SSH_USER }
    Add-SshAlias $Node.Alias $Node.Host $user $Node.SshPort $key
    $tgt = if ($user) { "$user@$($Node.Host)" } else { $Node.Host }
    if ($key) { Write-Host "[OK] ssh alias '$($Node.Alias)' -> $tgt written to ~\.ssh\config (key: $key)" -ForegroundColor Green }
    else      { Write-Host "[OK] ssh alias '$($Node.Alias)' -> $tgt written to ~\.ssh\config (no IdentityFile found on '$($script:SSH_HOST)' - ssh will use your default key)" -ForegroundColor Yellow }
    Add-KnownHost $Node.Host $Node.SshPort $Node.HostKey
    return $true
}

# --- per-node Chrome tunnels (SOCKS only; the main tunnel is untouched) ------

# proxy-status: one line per node tunnel (2.10 owners), then any unsupervised
# Chrome tunnel a profile before 2.10 left behind.
function Write-NodeStatusLines {
    $owned = @(); $header = $false
    if (Test-Path (Get-RecoveryRoot)) {
        foreach ($d in @(Get-ChildItem -LiteralPath (Get-RecoveryRoot) -Directory -Filter 'node-*' -ErrorAction SilentlyContinue)) {
            if (-not (Test-RecoveryOwner $d.FullName)) { continue }
            if (-not $header) { Write-Host '=== Node tunnels (cc --node / chrome-proxy <node>) ===' -ForegroundColor Cyan; $header = $true }
            $rec = Get-RecoveryStatus $d.FullName descriptor
            $owned += $rec.SOCKS_PORT
            $name = $d.Name.Substring(5)
            $relay=if ($rec.SSH_SOCKS_MODE -eq 'relay') { "  relay HTTP $($rec.REMOTE_PROXY_PORT) / SOCKS $($rec.REMOTE_SOCKS_PORT)" }
            Write-Host "[ON]  $name  $($rec.SSH_HOST)  HTTP 127.0.0.1:$($rec.HTTP_PORT)  SOCKS 127.0.0.1:$($rec.SOCKS_PORT)$relay  sessions: $(Get-RecoverySessionCount $d.FullName)  (tunnel-stop -node $name stops it)" -ForegroundColor Green
            $why = (Get-RecoveryStatus $d.FullName ssh).class
            if ($why) { Write-Host "[!!]    last ssh error: $(Get-RecoverySshHint $why $rec.SSH_HOST)" -ForegroundColor Yellow }
        }
    }
    foreach ($t in Get-NodeTunnels) {
        if ($t.Port -in $owned) { continue }
        Write-Host "[ON]  Chrome tunnel : $($t.Name) -> 127.0.0.1:$($t.Port) (PID $($t.Pid), from an older profile - not self-healing; 'cc-stop' ends it)" -ForegroundColor Yellow
    }
}

# Running per-node tunnels: objects {Name, Port, Pid}
function Get-NodeTunnels {
    $out = @()
    foreach ($n in Get-ProxyCatalogueNodes) {
        $port = Get-NodeSocksPort $n.Idx
        foreach ($p in @((Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue).OwningProcess | Select-Object -Unique)) {
            if ((Get-Process -Id $p -ErrorAction SilentlyContinue).ProcessName -match '^ssh') {
                $out += [pscustomobject]@{ Name = $n.Name; Port = $port; Pid = $p }
            }
        }
    }
    return $out
}

function Stop-NodeTunnels {
    foreach ($t in Get-NodeTunnels) {
        taskkill /PID $t.Pid /T /F 2>$null | Out-Null
        Write-Host "[Kill] PID $($t.Pid) (ssh, $($t.Name) Chrome tunnel :$($t.Port))" -ForegroundColor DarkGray
    }
}

# --- commands ----------------------------------------------------------------
function proxy-nodes {
    # -From <vm alias> : take the node list PRIVATELY from that VM (over SSH) from now on
    # -Domain <domain> : ... from that domain's public DNS
    # ('' as the value = back to the guide's list). Saved only when the lookup works
    # (-Force saves it anyway). The bash spellings --refresh / --from <vm> / --domain <d>
    # / --force / --from=<vm> work too. -From / -Domain are read from $args on purpose:
    # as declared [string] parameters, PowerShell would bind '--domain' positionally.
    param([switch]$refresh, [switch]$force)
    if ("$(@($args)[0])" -eq 'gateway') {
        Invoke-ProxyGatewayCommand -Arguments @($args | Select-Object -Skip 1)
        return
    }
    if ("$(@($args)[0])" -eq 'use') {   # proxy-nodes use sg [-force]: make sg the default
        $rest=@($args | Select-Object -Skip 1)
        $useForce=$Force -or [bool](@($rest) -match '^-{1,2}(f|force)$')
        $name="$(@($rest | Where-Object { "$_" -notmatch '^-' }) | Select-Object -First 1)"
        Set-ProxyDefaultNode -Name $name -Force:$useForce; return
    }
    $usage = "usage: proxy-nodes [-refresh] [-from <vm alias>] [-domain <domain>] [-force]   ('' as the value = back to the guide's list)"
    $setSrc = ''; $newVal = ''
    $rest = @($args)
    for ($i = 0; $i -lt $rest.Count; $i++) {
        $a = "$($rest[$i])"
        if ($a -match '^-{1,2}(r|refresh)$') { $Refresh = $true }
        elseif ($a -match '^-{1,2}(f|force)$') { $Force = $true }
        elseif ($a -match '^-{1,2}(from|domain)$') {
            if ($i + 1 -ge $rest.Count) { Write-Host $usage -ForegroundColor Yellow; return }
            $setSrc = $Matches[1].ToLower(); $i++; $newVal = "$($rest[$i])"
        }
        elseif ($a -match '^-{1,2}(from|domain)[=:](.*)$') { $setSrc = $Matches[1].ToLower(); $newVal = $Matches[2] }
        else { Write-Host "[Err] Unknown argument '$a'. $usage" -ForegroundColor Red; return }
    }
    if ($setSrc -eq 'domain') {
        $newVal = "$newVal".Trim().TrimEnd('.').ToLower()
        if ($newVal -and $newVal -notmatch '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$') {
            Write-Host "[Err] '$newVal' is not a domain name (example: proxy-nodes -domain example.com) - nothing changed." -ForegroundColor Red
            return
        }
    } elseif ($setSrc -eq 'from') {
        $newVal = "$newVal".Trim()
        if ($newVal -and $newVal -notmatch '^[A-Za-z0-9_][A-Za-z0-9._@-]*$') {
            Write-Host "[Err] '$newVal' is not an ssh alias or host (example: proxy-nodes -from jpvpn) - nothing changed." -ForegroundColor Red
            return
        }
    }
    if ($setSrc) { $Refresh = $true }
    if ($Refresh) {
        if (-not (Test-RecoveryOperation)) {
            Invoke-RecoveryOperation -Operation 'proxy-nodes' -Parameters $PSBoundParameters -ExtraArguments $args
            return
        }
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("claude-proxy.nodes.$([guid]::NewGuid()).json")
        $prevDomain = $script:PROXY_DOMAIN; $prevFrom = $script:NODES_FROM; $prevDesc = Get-NodesSourceDesc
        # One source at a time: setting one clears the other.
        if ($setSrc -eq 'domain') { $script:PROXY_DOMAIN = $newVal; $script:NODES_FROM = '' }
        elseif ($setSrc -eq 'from') { $script:NODES_FROM = $newVal; $script:PROXY_DOMAIN = '' }
        $ok = Get-NodesCatalogue $tmp -NoFallback:([bool]$setSrc)
        if ($ok) {
            $ok = $false
            try { $cat = Get-Content $tmp -Raw | ConvertFrom-Json; $ok = ($null -ne $cat.PSObject.Properties['nodes']) } catch {}
            if (-not $ok) { Write-Host "[Err] Downloaded file doesn't look like a node catalogue - nothing changed." -ForegroundColor Red }
        }
        if (-not $ok) {
            Remove-Item $tmp -Force -ErrorAction SilentlyContinue
            if ($setSrc -and $Force) {
                Save-ProxyConfigValues @{NODES_FROM=$script:NODES_FROM;PROXY_DOMAIN=$script:PROXY_DOMAIN} -NoApply
                Write-Host "[OK] Node list source saved anyway (-Force): $(Get-NodesSourceDesc) - run 'proxy-nodes -refresh' once it answers." -ForegroundColor Yellow
            } elseif ($setSrc) {
                $script:PROXY_DOMAIN = $prevDomain; $script:NODES_FROM = $prevFrom
                Write-Host "[Info] Node list source not changed (still: $prevDesc). Fix the problem above, or add -Force to save it anyway." -ForegroundColor Yellow
            }
            return
        }
        try { $null=Get-ProxyGatewayRecords @(Get-ProxyCatalogueNodes $tmp) }
        catch {
            [IO.File]::Delete($tmp)
            $script:PROXY_DOMAIN=$prevDomain; $script:NODES_FROM=$prevFrom
            throw
        }
        if ($setSrc) {
            Save-ProxyConfigValues @{NODES_FROM=$script:NODES_FROM;PROXY_DOMAIN=$script:PROXY_DOMAIN} -NoApply
            Write-Host "[OK] Node list now comes from $(Get-NodesSourceDesc) (saved to $($script:PROXY_CONF))" -ForegroundColor Green
        }
        Move-Item $tmp $script:NODES_CACHE -Force
        Write-Host "[OK] Catalogue saved: $($script:NODES_CACHE)" -ForegroundColor Green
        # Create the ssh aliases the catalogue promises (never touches existing ones).
        foreach ($n in Get-ProxyCatalogueNodes) {
            if (Test-SshAlias $n.Alias) {
                Confirm-NodeAlias $n | Out-Null   # pins the host key if given
                # Existing aliases are never rewritten - but say so when they point elsewhere.
                $cur = Get-SshField $n.Alias 'HostName'
                if ((Test-NodeProvisioned $n.Host) -and $cur -and $cur -ne $n.Host) {
                    Write-Host "[Warn] ssh alias '$($n.Alias)' points to $cur, the catalogue says $($n.Host) - edit ~\.ssh\config (or delete that Host block and refresh again)" -ForegroundColor Yellow
                }
            }
            elseif (Test-NodeProvisioned $n.Host)     { Confirm-NodeAlias $n | Out-Null }
            else { Write-Host "[Info] Node '$($n.Name)' is listed but has no host yet - skipped" -ForegroundColor DarkGray }
        }
    }

    $nodes = @(Get-ProxyNodes)
    $curHost = Get-SshField $script:SSH_HOST 'HostName'
    $current = "$($script:SSH_HOST)$(if ($curHost) { " -> $curHost" })"
    if (-not (Test-Path $script:NODES_CACHE) -and -not $nodes.Count) {
        Write-Host ""
        Write-Host "[Info] No node list yet - get it from one of your VMs: proxy-nodes -from $($script:SSH_HOST)" -ForegroundColor Yellow
        Write-Host "       Current server: $current"
        Write-Host ""
        return
    }
    if ($nodes.Count -eq 0) {
        Write-Host ""
        if ($script:NODES_FROM) {
            Write-Host "[Info] $($script:NODES_FROM) doesn't list any nodes yet - admin: 'sudo proxynodes-add ...' there, then 'proxy-nodes -refresh'." -ForegroundColor Yellow
        } elseif ($script:PROXY_DOMAIN) {
            Write-Host "[Info] $($script:PROXY_DOMAIN) lists no nodes (yet) - 'proxy-nodes -refresh' after your admin registers the VMs." -ForegroundColor Yellow
        } else {
            Write-Host "[Info] No nodes listed. This guide doesn't publish any VMs - get your list privately from one of your VMs:" -ForegroundColor Yellow
            Write-Host "       proxy-nodes -from $($script:SSH_HOST)          (or from public DNS: proxy-nodes -domain <domain>)" -ForegroundColor Yellow
        }
        Write-Host "       Current server: $current (cc / cx / chrome-proxy keep using it)"
        Write-Host ""
        return
    }
    $updated = ''; $source = ''
    try { $cat = Get-Content $script:NODES_CACHE -Raw -ErrorAction Stop | ConvertFrom-Json; $updated = "$($cat.updated)"; $source = "$($cat.source)" } catch {}
    $from = if ($source) { $source } else { "the guide's nodes.json" }
    if ($updated) { $from += ", updated $updated" }
    Write-Host ""
    Write-Host "=== Proxy nodes (catalogue: $($script:NODES_CACHE), from $from) ===" -ForegroundColor Cyan
    if ($script:NODES_FROM -and $source -ne "ssh:$($script:NODES_FROM)") {
        Write-Host "[Info] Your list source is $($script:NODES_FROM), but this copy came from $(if ($source) { $source } else { 'elsewhere' }) - 'proxy-nodes -refresh' reloads it" -ForegroundColor Yellow
    } elseif ($script:PROXY_DOMAIN -and $source -ne "dns:$($script:PROXY_DOMAIN)") {
        Write-Host "[Info] PROXY_DOMAIN is '$($script:PROXY_DOMAIN)' but this list came from elsewhere - 'proxy-nodes -refresh' reloads it" -ForegroundColor Yellow
    }
    $dups = @($nodes | Group-Object Idx | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
    if ($dups) { Write-Host "[Warn] Several nodes share slot(s) $($dups -join ', ') - their Chrome tunnels would collide. Tell your admin." -ForegroundColor Yellow }
    Write-Host ""
    $health  = Get-TunnelHealth
    $running = @(Get-NodeTunnels)
    $foundActive = $false
    $activeName=Get-ActiveNodeName
    foreach ($n in ($nodes | Sort-Object Region, Idx)) {
        $mark = ' '; $where = ''
        if ($n.Name -eq $activeName) {
            $mark = '*'; $foundActive = $true
            $hp = if ($health.HttpPort) { $health.HttpPort } else { $script:HTTP_PORT }
            $where = if ($health.Status -eq 'ok') { "ACTIVE - cc/cx tunnel UP (127.0.0.1:$hp / :$($script:SOCKS_PORT))" } else { "ACTIVE - tunnel down ('cc' starts it)" }
        }
        if ($running | Where-Object { $_.Name -eq $n.Name }) {
            $where = "$(if ($where) { "$where; " })Chrome tunnel UP (:$(Get-NodeSocksPort $n.Idx))"
        }
        if (Test-NodeProvisioned $n.Host) {
            $target = if ($n.User) { "$($n.User)@$($n.Host)" } else { $n.Host }
            if ($n.Gateway) { $target="$($n.Alias) relay $($n.ProxyPort)/$($n.RemoteSocksPort)" }
            if (-not (Test-SshAlias $n.Alias)) {
                $hint=if ($n.Gateway) { 'restore the existing SSH alias' } else { "'proxy-nodes -refresh' creates it" }
                $where = "$(if ($where) { "$where; " })no ssh alias ($hint)"
            }
        } elseif ($aliasHost = Get-SshField $n.Alias 'HostName') {
            $target = "$aliasHost (your alias)"     # no address in the list, but your ~/.ssh/config has one
        } else { $target = '<not provisioned>' }
        $color = if ($mark -eq '*') { 'Green' } else { 'Gray' }
        Write-Host ("  {0} {1,-5} {2,-8} {3,-11} {4,-30} {5}" -f $mark, $n.Name, $n.Alias, $n.Region, $target, $where) -ForegroundColor $color
    }
    if (-not $foundActive) { Write-Host "  * ($current)  - current server, not in this list" -ForegroundColor Green }
    Write-Host ""
    Write-Host "  proxy-nodes use <name>                  make it the node cc / cx use (restarts the tunnel if it's up)" -ForegroundColor DarkGray
    Write-Host "  chrome-proxy <name>                open a Chrome window through that node (own tunnel; several nodes can be open)" -ForegroundColor DarkGray
    Write-Host "  chrome-proxy <name> -profile <p>   another Chrome profile through the same node ('chrome-proxy -list' lists them)" -ForegroundColor DarkGray
    Write-Host "  proxy-nodes -refresh               reload the list and create any missing ssh aliases" -ForegroundColor DarkGray
    Write-Host "  proxy-nodes -from <vm>             take the list (privately, over SSH) from another VM from now on" -ForegroundColor DarkGray
    Write-Host "  proxy-nodes gateway list           your gateways ('gateway add NAME SSH_ALIAS HTTP_PORT SOCKS_PORT', 'gateway remove NAME')" -ForegroundColor DarkGray
    Write-Host ""
}

function Set-ProxyDefaultNode {
    param([string]$Name, [switch]$force)
    if (-not (Test-RecoveryOperation)) { Invoke-RecoveryOperation -Operation 'Set-ProxyDefaultNode' -Parameters $PSBoundParameters -ExtraArguments $args; return }
    if (Test-RecoverySharedProxy) {
        Write-Host '[Shared] The default server is controlled by the proxy owner. Use cc/cx -node <name> for a configured node endpoint.'
        return (-not $Name)
    }
    $null=Use-RecoveryRecord
    if ($Name -in @('--force','-f')) { $Name = "$($args | Select-Object -First 1)"; $Force = $true }
    if ($args -contains '--force') { $Force = $true }
    if (-not $Name) {
        $an = Get-ActiveNodeName
        if ($an) { Write-Host "[..] Active node: $an ($($script:SSH_HOST)) - 'proxy-nodes use <name>' switches, 'proxy-nodes' lists them" }
        else     { Write-Host "[..] Active server: $($script:SSH_HOST) (not in the node catalogue) - 'proxy-nodes' lists the known nodes" }
        return $true
    }
    $n = Find-ProxyNode $Name
    if ($n) {
        if (-not (Confirm-NodeAlias $n)) { return $false }
        $alias = $n.Alias; $label = $n.Name; $pport = $n.ProxyPort
    } elseif (Test-SshAlias $Name) {
        $alias = $Name; $label = $Name; $pport = 0
        Write-Host "[Info] '$Name' is not in the node catalogue but exists in ~\.ssh\config - using it as-is." -ForegroundColor Yellow
    } else {
        Write-Host "[Err] Unknown node '$Name'. 'proxy-nodes' lists them ('proxy-nodes -refresh' fetches the latest)." -ForegroundColor Red
        return $false
    }
    $mode=if ($n.Gateway) { 'relay' } else { 'dynamic' }
    $remoteSocks=[int]$n.RemoteSocksPort
    if (-not $pport -and $script:SSH_SOCKS_MODE -eq 'relay') { $pport=8888 }
    $currentRoute=Get-RecoverySocksRoute
    if ($alias -eq $script:SSH_HOST -and $mode -eq $currentRoute.SSH_SOCKS_MODE -and
        ($mode -eq 'dynamic' -or ($pport -eq $script:REMOTE_PROXY_PORT -and $remoteSocks -eq $script:REMOTE_SOCKS_PORT))) {
        Write-Host "[OK] '$label' is already the active node ($alias)" -ForegroundColor Green
        return $true
    }
    # Sessions on the default tunnel would move to the new node without notice.
    $sessions = Get-RecoverySessionCount (Join-Path (Get-RecoveryRoot) 'main')
    if ($sessions -gt 0 -and -not $Force) {
        Write-Host "[Node] $sessions session(s) use the default node ($($script:SSH_HOST)). They would move to $label." -ForegroundColor Yellow
        Write-Host "       For this window only: cc --node $label   (or cx --node $label)" -ForegroundColor Yellow
        Write-Host "       Move them anyway:       proxy-nodes use $label -force" -ForegroundColor Yellow
        return $false
    }
    $wasUp = ((Get-TunnelHealth).Status -eq 'ok') -or (Test-RecoveryOwner (Join-Path (Get-RecoveryRoot) 'main'))
    $stableHttp=$script:HTTP_PORT; $stableSocks=$script:SOCKS_PORT
    $envOn = [bool]$env:HTTPS_PROXY
    if ($wasUp) {
        Write-Host '[Warn] Switching the main endpoint also moves untracked clients: plain CLI, extensions, default Chrome and other accounts using it.' -ForegroundColor Yellow
        Write-Host '       Explicit named-node clients keep their own node ports.' -ForegroundColor DarkGray
        Write-Host "[Node] Switching the cc/cx tunnel to $label ($alias)..." -ForegroundColor Cyan
        if (-not (tunnel-stop)) { return $false }
    }
    $values=@{SSH_HOST=$alias;SSH_SOCKS_MODE=$mode;REMOTE_SOCKS_PORT=$remoteSocks}
    if ($n.Gateway) { $values.SSH_USER=''; $values.SSH_KEY=''; $values.SSH_PORT=22 }
    if ($pport) { $values.REMOTE_PROXY_PORT=$pport }
    Save-ProxyConfigValues $values -NoApply
    foreach ($key in $values.Keys) { Set-Variable -Scope Script -Name $key -Value $values[$key] }
    $script:HTTP_PORT=$stableHttp; $script:SOCKS_PORT=$stableSocks
    Write-Host "[OK] Active node: $label ($alias) - saved to $($script:PROXY_CONF)" -ForegroundColor Green
    if ($wasUp) {
        tunnel-start
        if ((Get-TunnelHealth).Status -ne 'ok') { return $false }
        $null=Use-RecoveryRecord
        if ($script:SSH_HOST -ne $alias -or $script:SSH_SOCKS_MODE -ne $mode -or ($mode -eq 'relay' -and (Get-ActiveNodeName) -ne $label)) {
            throw 'Default-node switch did not establish the requested route. Run proxy-status.'
        }
        if ($envOn) { proxy-on }
    }
    Write-Host "[Info] Other open windows keep the old node until they run:  . '$($script:PROFILE_PATH)'" -ForegroundColor DarkGray
    return $true
}

# ============================================================
# 1. Start SSH tunnel: -L (HTTP for Claude) + -D (SOCKS5 for Chrome)
# ============================================================

# tunnel-start -node for a node that is not the default: its own owner and ports.
# A gateway's local ports must be held by the ssh that forwards to this route's
# two server ports. Another ssh there (an old -D tunnel, another route) would send
# the traffic out from a different address, so it is refused before any probe.
function Test-GatewayTunnelOwned { param([hashtable]$Context,[switch]$Quiet)
    $health=$null
    for ($i=0; $i -lt 20; $i++) {
        $health=Use-NodeContext $Context { Get-TunnelHealth }
        if ($health.Status -eq 'ok') { return $true }
        if ($health.Status -eq 'foreign') { break }
        Start-Sleep -Milliseconds 100
    }
    if (-not $Quiet) {
        $who=if ($health.OwnerPid) { " (PID $($health.OwnerPid), $($health.OwnerName))" } else { '' }
        Write-Host "[Err] Gateway '$($Context.Name)': local port $($Context.HTTP_PORT) or $($Context.SOCKS_PORT) is held by another program$who, not by this gateway's tunnel. Nothing was sent through it." -ForegroundColor Red
        Write-Host "       Close that program, then: proxy-restart $($Context.Name)" -ForegroundColor Yellow
    }
    return $false
}

function Start-NodeTunnelOwner { param([string]$node)
    if (-not (Test-RecoveryOperation)) { Invoke-RecoveryOperation -Operation 'Start-NodeTunnelOwner' -Parameters $PSBoundParameters; return }
    if (Test-RecoverySharedProxy) {
        $sharedContext=Get-NodeContext $Node
        if (-not $sharedContext) { return $false }
        return (Test-RecoverySharedSocks $sharedContext.SOCKS_PORT)
    }
    if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
        Write-Host "[Err] 'ssh' not found - no tunnel is possible. Install the OpenSSH Client (Settings > Apps > Optional features)." -ForegroundColor Red
        return $false
    }
    $n = Find-ProxyNode $Node
    if ($n -and -not (Confirm-NodeAlias $n)) { return $false }
    $ctx = Get-NodeContext $Node
    if (-not $ctx) { return $false }
    if (-not (Test-RecoveryOwner (Join-Path (Get-RecoveryRoot) $ctx.Slot))) { Assert-ProxyRestartPorts $ctx }
    try { $dir = Start-RecoveryOwner claude $Node } catch { Write-Host "[Err] $($_.Exception.Message)" -ForegroundColor Red; return $false }
    for ($i=0; $i -lt 100 -and -not (Test-Port $ctx.HTTP_PORT); $i++) { Start-Sleep -Milliseconds 100 }
    if (Test-Port $ctx.HTTP_PORT) {
        if ($ctx.SSH_SOCKS_MODE -eq 'relay' -and -not (Test-GatewayTunnelOwned $ctx)) { return $false }
        Write-Host "[OK]  $Node tunnel up: HTTP 127.0.0.1:$($ctx.HTTP_PORT)  SOCKS 127.0.0.1:$($ctx.SOCKS_PORT)  -> $($ctx.SSH_HOST)  (self-healing; this node only)" -ForegroundColor Green
        return $true
    }
    Write-Host "[Err] The $Node tunnel did not start within 10s." -ForegroundColor Red
    $why = (Get-RecoveryStatus $dir ssh).class
    if ($why) { Write-Host "       $(Get-RecoverySshHint $why $ctx.SSH_HOST)" -ForegroundColor Yellow }
    try { Stop-RecoveryOwner $dir 15 } catch { }
    return $false
}

function tunnel-start {
    param([string]$node)
    if (-not (Test-RecoveryOperation)) { Invoke-RecoveryOperation -Operation 'tunnel-start' -Parameters $PSBoundParameters -ExtraArguments $args; return }
    if (Test-RecoverySharedProxy) {
        Write-Host '[Shared] Using configured proxy endpoints; this account does not manage the tunnel.'
        return
    }
    if ($Node) {
        $slot = Get-NodeSlot $Node
        if (-not $slot) { return }
        if ($slot -ne 'main') { $null = Start-NodeTunnelOwner $Node; return }
    }
    # Without ssh the background start fails silently and you only get "failed to start".
    if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
        Write-Host "[Err] 'ssh' not found - no tunnel is possible. Install the OpenSSH Client:" -ForegroundColor Red
        Write-Host "       Settings > Apps > Optional features > Add a feature > OpenSSH Client, then open a new window." -ForegroundColor Yellow
        return
    }
    if (Use-RecoveryRecord) {
        Write-Host '[Recovery] Shared owner running; retaining the established ports.'
        return
    }
    $null=Get-RecoverySocksRoute
    # Auto-heal: a HEALTHY tunnel is reused (adopting its port if it's on a
    # fallback), a STALE ssh is killed and replaced, and a FOREIGN app keeps its
    # port - the tunnel simply falls back to the next free port instead.
    $health = Get-TunnelHealth
    switch ($health.Status) {
        'ok' {
            if ($health.HttpPort -ne $script:HTTP_PORT) {
                $script:HTTP_PORT = $health.HttpPort
                Write-Host "[OK]  SSH tunnel already running (PID $($health.OwnerPid)) on fallback port $($health.HttpPort) - using it" -ForegroundColor DarkGreen
            } else {
                Write-Host "[OK]  SSH tunnel already running (PID $($health.OwnerPid))" -ForegroundColor DarkGreen
            }
            return
        }
        'stale' {
            Write-Host "[Heal] Stale ssh tunnel (PID $($health.OwnerPid)) - killing it and starting fresh..." -ForegroundColor Yellow
            tunnel-stop | Out-Null
        }
        'foreign' {
            if (Test-KillswitchOn) {
                # A moved port would no longer match Claude's pinned settings: refuse instead.
                Write-Host "[Err] $($health.OwnerName) (PID $($health.OwnerPid)) is on proxy port $($script:HTTP_PORT). With the kill switch on the tunnel does not move silently." -ForegroundColor Red
                Write-Host "      Fix: close that program, or move the tunnel for good: proxy-config set HTTP_PORT $($script:HTTP_PORT + 10)" -ForegroundColor Yellow
                return
            }
            Write-Host "[Info] Port $($script:HTTP_PORT) is used by '$($health.OwnerName)' (PID $($health.OwnerPid)) - that's another app, leaving it alone." -ForegroundColor Yellow
            $free = Find-FreePort ($script:HTTP_PORT + 1)
            if (-not $free) {
                Write-Host "[Err] No free port found in $($script:HTTP_PORT + 1)-$($script:HTTP_PORT + 20) - free one up or change `$script:HTTP_PORT in `$PROFILE." -ForegroundColor Red
                return
            }
            $script:HTTP_PORT = $free
            Write-Host "[Info] Falling back to free port $free for the HTTP proxy (this session)." -ForegroundColor Yellow
        }
    }

    # The SOCKS port can be squatted by another app too (ssh owners were handled
    # above) - fall back the same way so ExitOnForwardFailure doesn't kill ssh.
    if (Test-Port -Port $script:SOCKS_PORT) {
        $sPid   = @((Get-NetTCPConnection -LocalPort $script:SOCKS_PORT -State Listen -ErrorAction SilentlyContinue).OwningProcess | Select-Object -Unique)[0]
        $sName  = (Get-Process -Id $sPid -ErrorAction SilentlyContinue).ProcessName
        if (Test-KillswitchOn) {
            Write-Host "[Err] $sName (PID $sPid) is on SOCKS port $($script:SOCKS_PORT). With the kill switch on the tunnel does not move silently." -ForegroundColor Red
            Write-Host "      Fix: close that program, or move the tunnel for good: proxy-config set SOCKS_PORT $($script:SOCKS_PORT + 10)" -ForegroundColor Yellow
            return
        }
        $sFree  = Find-FreePort ($script:SOCKS_PORT + 1)
        if (-not $sFree) {
            Write-Host "[Err] SOCKS port $($script:SOCKS_PORT) is used by '$sName' and no free port found nearby." -ForegroundColor Red
            return
        }
        Write-Host "[Info] SOCKS port $($script:SOCKS_PORT) is used by '$sName' (PID $sPid) - falling back to $sFree." -ForegroundColor Yellow
        $script:SOCKS_PORT = $sFree
    }

    Write-Host "[SSH] Starting tunnel to $($script:SSH_HOST)..." -ForegroundColor Cyan

    if ($script:TUNNEL_WATCHDOG) {
        $dir = Start-RecoveryOwner
        for ($i=0; $i -lt 100 -and -not (Test-Port $script:HTTP_PORT); $i++) { Start-Sleep -Milliseconds 100 }
        if (-not (Test-Port $script:HTTP_PORT)) {
            # Report first (the owner's ssh.json explains it), then stop the owner
            # so it does not keep retrying a tunnel that can't start.
            Write-Host "[Err] SSH tunnel failed to start within 10s." -ForegroundColor Red
            $why = (Get-RecoveryStatus $dir ssh).class
            if ($why) { Write-Host "       $(Get-RecoverySshHint $why $script:SSH_HOST)" -ForegroundColor Yellow }
            Write-Host "       ssh said:" -ForegroundColor DarkGray
            $err = Join-Path $dir 'ssh.err'
            if (-not (Test-Path $err)) { $err = $script:TUNNEL_LOG }
            Get-Content -LiteralPath $err -Tail 5 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "       $_" -ForegroundColor DarkGray }
            try { Stop-RecoveryOwner $dir 15 } catch { }
        }
        return
    }
    Write-Warning 'Automatic recovery is disabled.'
    $sshArgs = @("-N","-C") + @(Get-RecoverySshForwards) + @(
        "-o", "ServerAliveInterval=60",
        "-o", "ServerAliveCountMax=3",
        "-o", "ExitOnForwardFailure=yes",
        "-o", "StrictHostKeyChecking=accept-new"
    )
    # Explicit key/port/user are optional - leave SSH_KEY/SSH_USER blank to use an ~/.ssh/config alias
    if ($script:SSH_KEY)  { $sshArgs += @("-i", $script:SSH_KEY, "-p", "$($script:SSH_PORT)") }
    if ($script:SSH_USER) { $sshArgs += "$($script:SSH_USER)@$($script:SSH_HOST)" }
    else                  { $sshArgs += $script:SSH_HOST }

    try {
        $proc = Start-Process -FilePath "ssh" -ArgumentList $sshArgs -PassThru -WindowStyle Hidden -ErrorAction Stop
    } catch {
        Write-Host "[Err] Failed to launch ssh: $($_.Exception.Message)" -ForegroundColor Red
        return
    }
    if (-not $proc) {
        Write-Host "[Err] ssh process did not start" -ForegroundColor Red
        return
    }
    $global:SSH_TUNNEL_PID = $proc.Id

    # Wait for the forwarded HTTP port to come up
    $attempts = 0
    while (-not (Test-Port -Port $script:HTTP_PORT) -and $attempts -lt 10) {
        Start-Sleep -Milliseconds 500
        $attempts++
    }

    if (Test-Port -Port $script:HTTP_PORT) {
        Write-Host "[OK]  SSH tunnel up (PID: $($proc.Id)):" -ForegroundColor Green
        $socksTarget=if ($script:SSH_SOCKS_MODE -eq 'relay') { " -> remote SOCKS:$($script:REMOTE_SOCKS_PORT)" }
        Write-Host "       HTTP  127.0.0.1:$($script:HTTP_PORT) -> remote HTTP:$($script:REMOTE_PROXY_PORT) (Claude)" -ForegroundColor Green
        Write-Host "       SOCKS 127.0.0.1:$($script:SOCKS_PORT)$socksTarget (Chrome / apps)" -ForegroundColor Green
    } else {
        Write-Host "[Err] SSH tunnel failed to start within 5s" -ForegroundColor Red
        Write-Host "      Accept the host key once with 'ssh $($script:SSH_HOST)', then retry." -ForegroundColor DarkGray
    }
}

# Back-compat stubs: the separate HTTP bridge is gone - the VM runs the proxy now.

# ============================================================
# 2. Set proxy env vars (+ Claude settings.json sync)
# ============================================================

function proxy-on {
    $url = "http://127.0.0.1:$($script:HTTP_PORT)"
    $env:http_proxy = $url
    $env:HTTP_PROXY = $url
    $env:https_proxy = $url
    $env:HTTPS_PROXY = $url
    $env:no_proxy = $script:NO_PROXY_LIST
    $env:NO_PROXY = $script:NO_PROXY_LIST
    Write-Host "[OK] Env vars set: HTTPS_PROXY=$url" -ForegroundColor Green
    _settings-sync-on
}

function proxy-off {
    $env:http_proxy = $null
    $env:HTTP_PROXY = $null
    $env:https_proxy = $null
    $env:HTTPS_PROXY = $null
    $env:no_proxy = $null
    $env:NO_PROXY = $null
    Write-Host "[OK] Env vars cleared" -ForegroundColor Green
    if (-not (Test-KillswitchOn)) { _settings-sync-off }
    elseif ($script:SYNC_SETTINGS -eq 1) {
        Write-Host "[Kill switch] Claude's settings keep the proxy, so plain 'claude' cannot go out directly ('proxy-config killswitch off' allows that)." -ForegroundColor DarkGray
    }
}

# ============================================================
# Bring the proxy stack up: tunnel + env vars + verify
# (everything 'cc' does EXCEPT launching Claude)
# ============================================================

# Mandatory authenticated-TLS transport check, even with -NoVerify. An idle owner
# may not have noticed a dropped link yet: wake it and give it the startup grace.
function Wait-ProxyTransport { param([string]$provider,[int]$HttpPort,[int]$SocksPort,[string]$Identity)
    $waited=0; $woke=$false
    $grace=if ($null -ne $script:WATCHDOG_STARTUP_GRACE) {$script:WATCHDOG_STARTUP_GRACE} else {20}
    while ((Test-RecoveryTransport $Provider $HttpPort $SocksPort).kind -ne 'healthy') {
        if (-not $woke) {
            $woke=$true
            if (Test-RecoverySharedProxy) {
                Write-Host '[Wait] Shared proxy is not answering yet; waiting for its owner to reconnect...'
            } elseif ((Test-Path -LiteralPath $Identity) -and (Test-RecoveryOwner $Identity)) {
                [IO.File]::WriteAllText((Join-Path $Identity 'wake'),'wake')
                Write-Host '[Wait] Proxy not answering yet - waiting for the recovery owner to reconnect...' -ForegroundColor Yellow
            } else { $waited=$grace }
        }
        if ($waited -ge $grace) {
            Write-Host "[Err] $Provider proxy transport unavailable; application was not launched. Run proxy-status / proxy-status -fix." -ForegroundColor Red
            return $false
        }
        Start-Sleep -Seconds 1; $waited++
    }
    return $true
}

function Set-ProxyEnv { param([string]$Url)
    $env:http_proxy=$Url; $env:HTTP_PROXY=$Url; $env:https_proxy=$Url; $env:HTTPS_PROXY=$Url
    $env:no_proxy=$script:NO_PROXY_LIST; $env:NO_PROXY=$script:NO_PROXY_LIST
}

function Show-ProxyIp { param([int]$Port)
    Write-Host "[Check] Verifying IP via proxy..." -ForegroundColor Cyan
    $ipResult = curl.exe -s --max-time 5 -x "http://127.0.0.1:$Port" ipinfo.io 2>$null
    if ($LASTEXITCODE -eq 0 -and $ipResult) {
        try { $json = $ipResult | ConvertFrom-Json; Write-Host "        IP: $($json.ip) | $($json.city), $($json.country)" -ForegroundColor Green }
        catch { Write-Host $ipResult -ForegroundColor Green }
    } else { Write-Host "[Warn] Could not verify" -ForegroundColor Yellow }
}

# Bring a (non-default) node's tunnel up for this window and check it like
# proxy-up does. Returns the node context, or $null.
function Invoke-NodeUp { param([string]$node,[string]$provider='claude')
    $ctx = Get-NodeContext $Node
    if (-not $ctx) { return $null }
    tunnel-start -node $Node
    if (Test-RecoverySharedProxy) {
        $dir=Join-Path (Join-Path $HOME '.claude-proxy/clients') $ctx.Slot
        $null=[IO.Directory]::CreateDirectory($dir)
    } else {
        $dir = Join-Path (Get-RecoveryRoot) $ctx.Slot
        # tunnel-start has said why; no request goes through a port another program holds.
        if ($ctx.SSH_SOCKS_MODE -eq 'relay' -and -not (Test-GatewayTunnelOwned $ctx -Quiet)) { return $null }
    }
    if (-not (Wait-ProxyTransport $Provider $ctx.HTTP_PORT $ctx.SOCKS_PORT $dir)) { return $null }
    if (-not (Test-KillswitchLaunch $ctx.HTTP_PORT $ctx.SOCKS_PORT $dir)) { return $null }
    $ctx.Identity = $dir
    return $ctx
}

# Claude reads its settings.json over the environment, and the kill switch pins
# that file to the default node - so a per-window node reaches Claude through
# --settings. A FILE, not inline JSON: npm's claude.ps1 / claude.cmd shims and
# Windows PowerShell 5.1 mangle embedded double quotes in native arguments.
function Write-NodeSettingsFile { param([hashtable]$Context)
    $url = "http://127.0.0.1:$($Context.HTTP_PORT)"
    $path = Join-Path $Context.Identity 'claude-settings.json'
    # Shared clients never start a local owner, so the slot folder may not exist yet.
    $null = [IO.Directory]::CreateDirectory($Context.Identity)
    [IO.File]::WriteAllText($path, (@{ env = @{ HTTPS_PROXY=$url; HTTP_PROXY=$url; NO_PROXY=$script:NO_PROXY_LIST } } | ConvertTo-Json -Depth 4 -Compress))
    return $path
}

# Run an app with a node's proxy for that one process; the window's values come back after.
function Invoke-WithNodeEnv { param([hashtable]$Context, [scriptblock]$Block)
    $names = @('http_proxy','HTTP_PROXY','https_proxy','HTTPS_PROXY','no_proxy','NO_PROXY')
    $saved = @{}
    foreach ($n in $names) { $saved[$n] = [Environment]::GetEnvironmentVariable($n) }
    try { Set-ProxyEnv "http://127.0.0.1:$($Context.HTTP_PORT)"; & $Block }
    finally { foreach ($n in $names) { [Environment]::SetEnvironmentVariable($n, $saved[$n]) } }
}

function proxy-up {
    param([switch]$noverify, [string]$node, [ValidateSet("claude","codex")][string]$provider="claude")
    if (-not (Test-RecoveryOperation)) { Invoke-RecoveryOperation -Operation 'proxy-up' -Parameters $PSBoundParameters -ExtraArguments $args; return }
    if ($script:PROXY_MODE -and $script:PROXY_MODE -notin @('managed','shared')) { throw 'PROXY_MODE must be managed or shared.' }
    # bash spellings too: --no-verify, --node <name>
    # A bash-style '--node' / '--no-verify' lands in $Node (PowerShell binds it as the
    # value of the first string parameter) - put it back in front of the rest.
    $rest = @($args)
    if ("$Node" -like '-*') { $rest = @("$Node") + $rest; $Node = '' }
    $o = _split-launch-args $rest
    if ($o.NodeMissing) { Write-NodeArgMissing proxy-up; return $false }
    if ($o.NoVerify) { $NoVerify = $true }
    if ($o.Node) { $Node = $o.Node }
    if ($o.App.Count) { Write-Host "[Err] Unknown argument(s): $($o.App -join ' ')   usage: proxy-up [-noverify] [-node <name>]" -ForegroundColor Red; return $false }
    $null=Use-RecoveryRecord   # use the live owner's tunnel, not stale settings

    # -Node <other node>: this window only, through that node's own tunnel. The
    # default node, Claude's pinned settings and other windows stay as they are.
    if ($Node) {
        $slot = Get-NodeSlot $Node
        if (-not $slot) { return $false }
        if ($slot -ne 'main') {
            $ctx = Invoke-NodeUp $Node $Provider
            if (-not $ctx) { return $false }
            Set-ProxyEnv "http://127.0.0.1:$($ctx.HTTP_PORT)"
            Write-Host "[OK] Env vars set: HTTPS_PROXY=http://127.0.0.1:$($ctx.HTTP_PORT) (node $Node, this window only)" -ForegroundColor Green
            if (-not $NoVerify) { Show-ProxyIp $ctx.HTTP_PORT }
            Write-Host "[OK]  This window uses node $Node. The default node ($($script:SSH_HOST)) and other windows are unchanged. To make $Node the default: proxy-nodes use $Node" -ForegroundColor Green
            return $true
        }
    }

    # Step 1: SSH tunnel (HTTP + SOCKS forwards).
    # tunnel-start no-ops when the tunnel is healthy, auto-heals a stale one,
    # and refuses (with a named culprit) when a foreign app holds the port -
    # so require actual health afterwards, not just "something is on the port".
    tunnel-start
    if (-not (Wait-ProxyTransport $Provider $script:HTTP_PORT $script:SOCKS_PORT (Join-Path (Get-RecoveryRoot) 'main'))) { return $false }
    if (-not (Test-RecoverySharedProxy) -and (Get-TunnelHealth).Status -ne 'ok') { return $false }
    if (-not (Test-KillswitchLaunch $script:HTTP_PORT $script:SOCKS_PORT)) { return $false }
    # Step 2: Env vars (+ settings.json sync)
    proxy-on

    # Step 3: Verify
    if (-not $NoVerify) {
        Write-Host "[Check] Verifying IP via proxy..." -ForegroundColor Cyan
        $ipResult = curl.exe -s --max-time 5 ipinfo.io 2>$null
        if ($LASTEXITCODE -eq 0 -and $ipResult) {
            try {
                $json = $ipResult | ConvertFrom-Json
                Write-Host "        IP: $($json.ip) | $($json.city), $($json.country)" -ForegroundColor Green
            } catch {
                Write-Host $ipResult -ForegroundColor Green
            }
        } else {
            Write-Host "[Warn] Could not verify" -ForegroundColor Yellow
        }
    }

    Write-Host "[OK]  Proxy ready in this shell - run 'claude' or 'codex' yourself, or 'cc-stop' to tear it down." -ForegroundColor Green
    return $true
}

# ============================================================
# All-in-one: proxy stack + launch Claude
# ============================================================

# Split wrapper flags (-Safe / -NoVerify, any dash style) from app arguments.
# Everything else is passed straight to the app, so 'cc -c', 'cc -r',
# 'cc --resume <id>', 'cx resume' ... all work.
function Write-NodeArgMissing { param([string]$command)
    Write-Host "[Err] -node needs a node name, for example: $command -node sg   ('proxy-nodes' lists the nodes)" -ForegroundColor Red
}

function _split-launch-args {
    param($ArgList)
    $r = @{ Safe = $false; NoVerify = $false; Node = ''; NodeMissing = $false; App = @() }
    # (an empty argument list can arrive as $null - never treat that as an argument)
    $list = @($ArgList | Where-Object { $null -ne $_ })
    for ($i = 0; $i -lt $list.Count; $i++) {
        $a = "$($list[$i])"
        switch -Regex ($a) {
            '^-{1,2}safe$'       { $r.Safe = $true }
            '^-{1,2}no-?verify$' { $r.NoVerify = $true }
            # '-node' with no name used to mean the default node, without saying so.
            '^-{1,2}node$'       { $i++; $r.Node = "$($list[$i])"; if (-not $r.Node -or $r.Node.StartsWith('-')) { $r.NodeMissing = $true } }
            '^-{1,2}node=(.*)$'  { $r.Node = $Matches[1]; if (-not $r.Node) { $r.NodeMissing = $true } }
            default              { $r.App += $a }
        }
    }
    return $r
}

function cc {
    if (-not (Test-RecoveryOperation)) { Invoke-RecoveryOperation -Operation 'cc' -ExtraArguments $args; return }
    $o = _split-launch-args $args
    if ($o.NodeMissing) { Write-NodeArgMissing cc; return }
    $exe = Get-AppCommand claude   # the real program, not a plain-command function
    if (-not $exe) {
        Write-Host "[Err] 'claude' not found - install it first: npm install -g @anthropic-ai/claude-code" -ForegroundColor Red
        return
    }

    # Steps 1-3: bring up tunnel + env vars + verify
    # -Node <other node>: this window only - the node's own tunnel, its proxy for
    # this one process. The window, the default node and the pin stay.
    $ctx = $null
    if ($o.Node) {
        $slot = Get-NodeSlot $o.Node
        if (-not $slot) { return }
        if ($slot -ne 'main') {
            $ctx = Invoke-NodeUp $o.Node claude
            if (-not $ctx) { return }
            if (-not $o.NoVerify) { Show-ProxyIp $ctx.HTTP_PORT }
            Write-Host "[Node] This window uses $($o.Node). To make it the default: proxy-nodes use $($o.Node)" -ForegroundColor DarkGray
        }
    }
    if (-not $ctx) { if (-not (proxy-up -noverify:$o.NoVerify -provider claude)) { return } }

    # Step 4: Launch Claude
    Write-Host "[Launch] Starting Claude $($o.App -join ' ')..." -ForegroundColor Cyan
    Write-Host ""

    $subscriber=$null
    if ($script:TUNNEL_WATCHDOG -and -not (Test-RecoverySharedProxy)) {
        $identity=if ($ctx) { $ctx.Identity } else { Start-RecoveryOwner claude }
        $subscriber=Start-RecoverySubscriber $identity claude
        $desktopBackend=(Get-RecoveryStatus $identity desktop).backend
        if ($desktopBackend -and $desktopBackend -notin @('off','windows-tray')) { Write-Host "[Notify] Desktop alerts: $desktopBackend. Terminal notices still work; see proxy-notify." }
    }
    elseif (Test-RecoverySharedProxy) { Write-Host '[Shared] Recovery is managed by the account serving this proxy.' }
    else { Write-Warning 'Automatic recovery and live notifications are disabled.' }
    Exit-RecoveryOperation
    try {
    $pre = @()
    if ($ctx) { $pre += @('--settings', (Write-NodeSettingsFile $ctx)) }
    if (-not $o.Safe) { $pre += '--dangerously-skip-permissions' }
    $app = $o.App
    Invoke-WithAppEnv claude { if ($ctx) { Invoke-WithNodeEnv $ctx { & $exe @pre @app } } else { & $exe @pre @app } }
    } finally {
        $exitCode=$global:LASTEXITCODE
        Stop-RecoverySubscriber $subscriber
        $global:LASTEXITCODE=$exitCode
    }

}


# ============================================================
# All-in-one: proxy stack + launch Codex (same tunnel as cc)
# ============================================================

function cx {
    if (-not (Test-RecoveryOperation)) { Invoke-RecoveryOperation -Operation 'cx' -ExtraArguments $args; return }
    $o = _split-launch-args $args
    if ($o.NodeMissing) { Write-NodeArgMissing cx; return }

    # Locate codex first, so we don't bring the tunnel up only to find it missing.
    $exe = Get-AppCommand codex   # the real program, not a plain-command function
    if (-not $exe) {
        Write-Host "[Err] 'codex' not found - install it first: npm install -g @openai/codex" -ForegroundColor Red
        return
    }

    # Steps 1-3: bring up tunnel + env vars + verify (the same stack cc uses)
    # -Node <other node>: this window only - the node's own tunnel, its proxy for
    # this one process. The window, the default node and the pin stay.
    $ctx = $null
    if ($o.Node) {
        $slot = Get-NodeSlot $o.Node
        if (-not $slot) { return }
        if ($slot -ne 'main') {
            $ctx = Invoke-NodeUp $o.Node codex
            if (-not $ctx) { return }
            if (-not $o.NoVerify) { Show-ProxyIp $ctx.HTTP_PORT }
            Write-Host "[Node] This window uses $($o.Node). To make it the default: proxy-nodes use $($o.Node)" -ForegroundColor DarkGray
        }
    }
    if (-not $ctx) { if (-not (proxy-up -noverify:$o.NoVerify -provider codex)) { return } }

    # Step 4: Launch Codex (it picks up HTTP(S)_PROXY from this shell's env)
    Write-Host "[Launch] Starting Codex $($o.App -join ' ')..." -ForegroundColor Cyan
    Write-Host ""

    $subscriber=$null
    if ($script:TUNNEL_WATCHDOG -and -not (Test-RecoverySharedProxy)) {
        $identity=if ($ctx) { $ctx.Identity } else { Start-RecoveryOwner codex }
        $subscriber=Start-RecoverySubscriber $identity codex
        $desktopBackend=(Get-RecoveryStatus $identity desktop).backend
        if ($desktopBackend -and $desktopBackend -notin @('off','windows-tray')) { Write-Host "[Notify] Desktop alerts: $desktopBackend. Terminal notices still work; see proxy-notify." }
    }
    elseif (Test-RecoverySharedProxy) { Write-Host '[Shared] Recovery is managed by the account serving this proxy.' }
    else { Write-Warning 'Automatic recovery and live notifications are disabled.' }
    Exit-RecoveryOperation
    try {
    $pre = @()
    $pre += @(Get-CodexPreArgs $exe)
    if (-not $o.Safe) { $pre += '--dangerously-bypass-approvals-and-sandbox' }
    $app = $o.App
    if ($ctx) { Invoke-WithNodeEnv $ctx { & $exe @pre @app } } else { & $exe @pre @app }
    } finally {
        $exitCode=$global:LASTEXITCODE
        Stop-RecoverySubscriber $subscriber
        $global:LASTEXITCODE=$exitCode
    }

}


# ============================================================
# Stop everything
# ============================================================

function tunnel-stop {
    param([string]$node)
    if (-not (Test-RecoveryOperation)) { Invoke-RecoveryOperation -Operation 'tunnel-stop' -Parameters $PSBoundParameters -ExtraArguments $args; return }
    if (Test-RecoverySharedProxy) { Write-Host '[Shared] Tunnel stop is managed by the proxy owner; no tunnel was stopped.'; return $false }
    if ($Node) {
        $slot = Get-NodeSlot $Node
        if (-not $slot) { return $false }
        if ($slot -ne 'main') {
            $d = Join-Path (Get-RecoveryRoot) $slot
            if ((Test-Path -LiteralPath $d) -and (Test-RecoveryOwner $d)) {
                Stop-RecoveryOwner $d
                Write-Host "[OK] $Node tunnel stopped (other nodes keep running)" -ForegroundColor Green
            } else { Write-Host "[Info] No $Node tunnel running" -ForegroundColor Yellow }
            return $true
        }
    }
    $null=Use-RecoveryRecord   # use the live owner's tunnel, not stale settings
    # The owner goes first, or it would just start ssh again (it takes its ssh with it).
    $owned=Get-RecoveryOwnedDirs
    if ($owned.Count) {
        foreach ($d in $owned) { Stop-RecoveryOwner $d }
        Write-Host '[OK] Recovery stopped; proxy settings remain enabled until proxy-off.' -ForegroundColor Green
        return $true
    }
    # Kill every SSH process listening on either forwarded port (ours, including
    # stale leftovers), then verify. Non-ssh apps that happen to sit on a tunnel
    # port are NOT ours - they are reported and left alone.
    $ports = @($script:HTTP_PORT, $script:SOCKS_PORT)
    $sshPids = @()
    foreach ($p in $ports) {
        $c = Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction SilentlyContinue
        foreach ($procId in @($c.OwningProcess | Select-Object -Unique)) {
            $name = (Get-Process -Id $procId -ErrorAction SilentlyContinue).ProcessName
            if ($name -match '^ssh' -and (Test-RelaySshProcess $procId)) {
                $sshPids += $procId
            } elseif ($name) {
                Write-Host "[Skip] PID $procId ($name) on port $p - another app, left alone" -ForegroundColor DarkGray
            }
        }
    }
    $sshPids = $sshPids | Select-Object -Unique

    if (-not $sshPids) {
        Write-Host "[Info] No tunnel running on ports $($script:HTTP_PORT) / $($script:SOCKS_PORT)" -ForegroundColor Yellow
        $global:SSH_TUNNEL_PID = $null
        return $true
    }

    foreach ($procId in $sshPids) {
        taskkill /PID $procId /T /F 2>$null | Out-Null
        Write-Host "[Kill] PID $procId (ssh)" -ForegroundColor DarkGray
    }
    Start-Sleep -Milliseconds 500

    # Only SSH survivors count as failure - foreign apps are none of our business.
    $survivors = @()
    foreach ($p in $ports) {
        $c = Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction SilentlyContinue
        foreach ($procId in @($c.OwningProcess | Select-Object -Unique)) {
            if ((Get-Process -Id $procId -ErrorAction SilentlyContinue).ProcessName -match '^ssh') { $survivors += $p }
        }
    }
    $global:SSH_TUNNEL_PID = $null

    if ($survivors.Count -eq 0) {
        Write-Host "[OK] Tunnel stopped" -ForegroundColor Green
        return $true
    } else {
        Write-Host "[Err] ssh still holds: $($survivors -join ', '). Inspect: Get-NetTCPConnection -LocalPort $($script:HTTP_PORT),$($script:SOCKS_PORT) | Select LocalPort,OwningProcess" -ForegroundColor Red
        return $false
    }
}

# cc-stop <node> / cx-stop <node>: stop the tunnel of one node only. The other
# nodes keep running. Refuses while a cc/cx session uses that node (-force).
function Stop-OneNode { param([string]$node, [bool]$Force)
    $slot = Get-NodeSlot $Node
    if (-not $slot) { return }
    $dir = Join-Path (Get-RecoveryRoot) $slot
    $n = if (Test-Path -LiteralPath $dir) { Get-RecoverySessionCount $dir } else { 0 }
    if ($n -gt 0 -and -not $Force) {
        Write-Host "[Stop] $n Claude/Codex session(s) use node $Node. Stopping its tunnel would cut them off." -ForegroundColor Yellow
        Write-Host "       Proxy stuck?  proxy-restart -node $Node     Stop anyway?  cc-stop $Node -force" -ForegroundColor Yellow
        return
    }
    if ($slot -eq 'main') { $null = tunnel-stop; proxy-off; return }
    $null = tunnel-stop -node $Node
    # This window went through that node ('proxy-up -node'): clear it too.
    $ctx = Get-NodeContext $Node
    if ($ctx -and $env:HTTPS_PROXY -eq "http://127.0.0.1:$($ctx.HTTP_PORT)") {
        foreach ($v in @('http_proxy','HTTP_PROXY','https_proxy','HTTPS_PROXY','no_proxy','NO_PROXY')) { [Environment]::SetEnvironmentVariable($v, $null) }
        Write-Host "[OK] Env vars cleared (this window used node $Node)" -ForegroundColor Green
    }
}

function cc-stop {
    param([string]$node, [switch]$force)
    if (-not (Test-RecoveryOperation)) { Invoke-RecoveryOperation -Operation 'cc-stop' -Parameters $PSBoundParameters -ExtraArguments $args; return }
    if (Test-RecoverySharedProxy) {
        proxy-off
        Write-Host '[Shared] This window was disconnected. The shared tunnel was kept running.'
        return
    }
    # bash spellings too: cc-stop sg --force / cc-stop --force sg
    $rest = @($args)
    if ($Node -in @('--force','-f')) { $Force = $true; $Node = "$($rest | Where-Object { "$_" -notin @('--force','-f') } | Select-Object -First 1)" }
    if ($rest | Where-Object { "$_" -in @('--force','-f') }) { $Force = $true }
    if ($Node) { Stop-OneNode $Node ([bool]$Force); return }
    # Registered cc/cx sessions count too: npm-installed Claude runs as node.exe.
    # Other users' processes are not ours to protect (-IncludeUserName needs admin).
    $sid=(Get-Process -Id $PID).SessionId
    $agents=@(Get-Process -Name claude,codex -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $sid })
    # Every slot counts: a 'cc --node sg' session uses the sg tunnel, which cc-stop stops too.
    $sessions=0
    if (Test-Path (Get-RecoveryRoot)) {
        foreach ($d in @(Get-ChildItem -LiteralPath (Get-RecoveryRoot) -Directory -ErrorAction SilentlyContinue)) { $sessions += Get-RecoverySessionCount $d.FullName }
    }
    $n=[Math]::Max($agents.Count,$sessions)
    if ($n -and -not $Force) { Write-Warning "$n Claude/Codex session(s) are still running. Use proxy-restart to reconnect, or cc-stop -force for explicit shutdown."; return }

    $stopped = tunnel-stop
    # Every node's tunnel; owners first, or they would restart their ssh.
    foreach ($d in Get-RecoveryOwnedDirs -All) { try { Stop-RecoveryOwner $d } catch { $stopped = $false } }
    Stop-NodeTunnels      # unsupervised Chrome tunnels left by profiles before 2.10
    proxy-off
    if ($stopped) {
        Write-Host "[OK] All proxy services stopped" -ForegroundColor Green
    } else {
        Write-Host "[Err] Env cleared, but the tunnel did NOT fully stop (see above). Run 'proxy-status -fix'." -ForegroundColor Red
    }
}

# ============================================================
# Status check
# ============================================================

# Shared clients cannot see (or manage) another account's ssh: only check that the endpoint answers.
function Write-ProxySharedTunnelStatus { param([string]$OkMark='[OK] ',[string]$BadMark='[!!] ')
    Write-Host "[SHARED] Tunnel     : served by another account on HTTP :$($script:HTTP_PORT) / SOCKS :$($script:SOCKS_PORT) (this account never starts or stops it)" -ForegroundColor Cyan
    $kind=(Test-RecoveryTransport claude $script:HTTP_PORT $script:SOCKS_PORT).kind
    if ($kind -eq 'healthy') { Write-Host "$OkMark Proxy answers : yes, through the shared tunnel" -ForegroundColor Green }
    else { Write-Host "$BadMark Proxy answers : NO ($kind) on :$($script:HTTP_PORT). The owning account must start its tunnel ('cc' there) or run 'proxy-status -fix'." -ForegroundColor Red }
}
function proxy-status {
    param([switch]$debug,[switch]$fix)
    if ($Fix -or (@($args) -match '^-{1,2}(fix|doctor)$')) { Invoke-ProxyDoctor; return }   # full diagnosis + exact fix
    $null=Use-RecoveryRecord   # use the live owner's tunnel, not stale settings
    $identity=Get-RecoveryIdentity
    if ($Debug) {
        proxy-notify status
        $now=Get-RecoveryTime
        foreach ($provider in @('claude','codex')) {
            $st=Get-RecoveryStatus $identity $provider
            $line="[Recovery] $($provider.PadRight(6)): $($st.phase)"
            if ($st.phase -in @('recovering','prolonged') -and $null -ne $st.outage_start) { $line+=" for $([int]($now-$st.outage_start))s, $($st.retry_count) retries" }
            if ($st.event -and $st.event -ne 'none') { $line+=" (last notice: $($st.event))" }
            Write-Host $line
        }
        Write-Host "[Recovery] Ports   : HTTP $($script:HTTP_PORT) / SOCKS $($script:SOCKS_PORT)   sessions: $(Get-RecoverySessionCount $identity)"
        Write-Host "[Recovery] Logs    : $(Join-Path $identity 'events.log')  ssh: $(Join-Path $identity 'ssh.err')"
    }
    $why=(Get-RecoveryStatus $identity ssh).class
    if ($why) { Write-Host "[!!]  Last ssh error : $(Get-RecoverySshHint $why $script:SSH_HOST)" -ForegroundColor Yellow }
    $t=Get-RecoveryStatus $identity takeover
    if ($t.Pid) { Write-Host "[!!]  $(Get-RecoveryMessage takeover $t)" -ForegroundColor Red }

    Write-Host ""
    Write-Host "=== Proxy Status (claude-proxy v$($script:PROFILE_VERSION)) ===" -ForegroundColor Cyan
    Write-Host ""
    try { foreach ($line in @(Get-ProxyConfigSummary (Get-ProxySavedConfig))) { Write-Host $line } }
    catch {
        Write-Host "[Err] Saved configuration cannot be read: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host '      Run proxy-config edit to repair it. Running tunnels were kept.' -ForegroundColor Yellow
    }

    $health = if (Test-RecoverySharedProxy) { @{Status='shared'} } else { Get-TunnelHealth }
    switch ($health.Status) {
        'shared' { Write-ProxySharedTunnelStatus }
        'ok' {
            $note = ''
            if ($health.HttpPort -ne $script:HTTP_PORT) { $script:HTTP_PORT = $health.HttpPort; $note = ' [fallback port]' }
            $socksTarget=if ($script:SSH_SOCKS_MODE -eq 'relay') { " -> remote SOCKS:$($script:REMOTE_SOCKS_PORT)" }
            Write-Host "[ON]  HTTP tunnel   : 127.0.0.1:$($script:HTTP_PORT) -> remote HTTP:$($script:REMOTE_PROXY_PORT) (Claude)$note" -ForegroundColor Green
            Write-Host "[ON]  SOCKS tunnel  : 127.0.0.1:$($script:SOCKS_PORT)$socksTarget (Chrome / apps)" -ForegroundColor Green
        }
        'down' {
            Write-Host "[OFF] HTTP tunnel   : not running" -ForegroundColor Red
            Write-Host "[OFF] SOCKS tunnel  : not running" -ForegroundColor Red
            Write-Host '      Run cc to start it; proxy-status -fix explains connection failures.' -ForegroundColor Yellow
        }
        'stale' {
            Write-Host "[!!]  Tunnel BROKEN : stale ssh (PID $($health.OwnerPid)) - run proxy-restart, then retry cc" -ForegroundColor Yellow
        }
        'foreign' {
            Write-Host "[!!]  No tunnel     : port $($script:HTTP_PORT) is used by '$($health.OwnerName)' (PID $($health.OwnerPid))" -ForegroundColor Red
            if (Test-KillswitchOn) { Write-Host '      Choose another port: proxy-config edit, then proxy-restart.' -ForegroundColor Yellow }
            else { Write-Host '      Run cc to use the next free port, or choose one with proxy-config edit.' -ForegroundColor Yellow }
        }
    }

    if ($env:HTTPS_PROXY) {
        Write-Host "[ON]  Env HTTPS_PROXY: $env:HTTPS_PROXY" -ForegroundColor Green
    } else {
        Write-Host "[OFF] Env HTTPS_PROXY: not set" -ForegroundColor Red
    }
    if (-not (Test-KillswitchOn)) { Write-Host "[OFF] Kill switch   : off - plain claude/codex go direct while the tunnel is down ('proxy-config killswitch on')" -ForegroundColor Yellow }
    elseif ((Get-KillswitchPinState) -eq "pinned $($script:HTTP_PORT)") { Write-Host "[ON]  Kill switch   : Claude pinned to 127.0.0.1:$($script:HTTP_PORT) - no direct connections ('proxy-config killswitch' for details)" -ForegroundColor Green }
    else { Write-Host "[!!]  Kill switch   : on, but Claude's settings are not pinned - run 'proxy-config killswitch'" -ForegroundColor Yellow }
    $an = Get-ActiveNodeName
    if ($an) { Write-Host "[..]  Node          : $an ($($script:SSH_HOST))  - 'proxy-nodes use <name>' switches, 'proxy-nodes' lists  (settings: $($script:PROXY_CONF))" }
    else     { Write-Host "[..]  Server        : $($script:SSH_HOST)  (settings: $($script:PROXY_CONF))" }
    Write-NodeStatusLines

    Write-Host ""
    Write-Host 'Next: proxy-config edit (ports), proxy-restart (reconnect), proxy-status -fix (diagnose).'
    Write-Host 'More detail: proxy-status -debug'
    Write-Host ""
}

# ============================================================
# Doctor - check every part and say exactly what's wrong + how to fix it
# ============================================================

function Invoke-ProxyDoctor {
    Write-Host ""
    Write-Host "=== Proxy Doctor (claude-proxy v$($script:PROFILE_VERSION)) ===" -ForegroundColor Cyan

    # --- profile + settings ---
    Write-Host "[ OK ]  Profile: $($script:PROFILE_PATH) (v$($script:PROFILE_VERSION)) - 'proxy-update -check' to see if a newer one exists" -ForegroundColor Green
    $profRaw = if ($PROFILE -and (Test-Path $PROFILE)) { Get-Content $PROFILE -Raw } else { '' }
    if ($profRaw -match '\.claude-proxy\.ps1') {
        Write-Host "[ OK ]  `$PROFILE loads it in every new window" -ForegroundColor Green
    } elseif ($profRaw -match '(?m)^\$script:(PROFILE_VERSION|SSH_HOST)\s*=') {
        Write-Host "[WARN] `$PROFILE still holds an OLD full copy of the profile - new windows load that, not $($script:PROFILE_PATH). Fix: proxy-update (or re-run the wizard)" -ForegroundColor Yellow
    } else {
        Write-Host "[WARN] `$PROFILE does not load $($script:PROFILE_PATH) - only this window has cc/cx. Fix: re-run the wizard, or use the 'Claude Proxy Shell' shortcut (proxy-shortcut)" -ForegroundColor Yellow
    }
    if (Test-Path $script:PROXY_CONF) {
        Write-Host "[ OK ]  Settings: $($script:PROXY_CONF) (server '$($script:SSH_HOST)', VM proxy port $($script:REMOTE_PROXY_PORT))" -ForegroundColor Green
    } else {
        Write-Host "[WARN] No $($script:PROXY_CONF) - using built-in defaults (server '$($script:SSH_HOST)'). Fix: proxy-config edit (or re-run the setup wizard)" -ForegroundColor Yellow
    }
    $sshCfg = Join-Path $HOME '.ssh\config'
    if ((Test-Path $sshCfg) -and (Select-String -Path $sshCfg -Pattern "^Host\s+$([regex]::Escape($script:SSH_HOST))(\s|$)" -Quiet)) {
        Write-Host "[ OK ]  ~/.ssh/config has an alias '$($script:SSH_HOST)'" -ForegroundColor Green
    } elseif (-not $script:SSH_USER) {
        Write-Host "[WARN] No 'Host $($script:SSH_HOST)' in ~/.ssh/config and SSH_USER is blank - ssh may not know how to reach it. Fix: re-run the setup wizard, or set SSH_USER/SSH_KEY (proxy-config edit)" -ForegroundColor Yellow
    }
    if ($script:NODES_FROM) {
        Write-Host "[ OK ]  Node list comes from VM $($script:NODES_FROM) over SSH ('proxy-nodes -from <vm>' changes it)" -ForegroundColor Green
    }
    if ($script:PROXY_DOMAIN) {
        $recs = @(Get-DnsTxt "_claude-proxy.$($script:PROXY_DOMAIN)" | Where-Object { $_ -match '^v=cp1\s' }).Count
        Write-Host "[ OK ]  Nodes come from DNS: TXT _claude-proxy.$($script:PROXY_DOMAIN) ($recs node records visible right now)" -ForegroundColor Green
    }
    if (Test-Path $script:NODES_CACHE) {
        $nn = @(Get-ProxyNodes).Count; $an = Get-ActiveNodeName
        $anTxt = if ($an) { $an } else { "none - '$($script:SSH_HOST)' is not a catalogue node" }
        Write-Host "[ OK ]  Node catalogue: $($script:NODES_CACHE) ($nn nodes, active: $anTxt) - 'proxy-nodes -refresh' updates it" -ForegroundColor Green
    } else {
        Write-Host "[WARN] No node catalogue ($($script:NODES_CACHE)) - only needed for 'proxy-nodes use' / 'chrome-proxy <node>'. Fix: proxy-nodes -refresh" -ForegroundColor Yellow
    }

    # --- tools ---
    if (Get-Command codex -ErrorAction SilentlyContinue) {
        Write-Host "[ OK ]  codex installed - 'cx' available" -ForegroundColor Green
    } else {
        Write-Host "[WARN] codex NOT installed (optional) - 'cx' won't work. Fix: npm install -g @openai/codex" -ForegroundColor Yellow
    }

    # --- tunnel / ports ---
    if (Test-RecoverySharedProxy) { Write-ProxySharedTunnelStatus '[ OK ]' '[FAIL]' } else {
    # If the tunnel runs on a fallback port (configured one was busy), adopt it
    # so every check below looks at the right port.
    $health = Get-TunnelHealth
    if ($health.Status -eq 'ok' -and $health.HttpPort -ne $script:HTTP_PORT) {
        $script:HTTP_PORT = $health.HttpPort
        Write-Host "[ OK ]  Tunnel runs on fallback port $($health.HttpPort) (configured port was busy) - checks use it" -ForegroundColor Green
    }
    $httpConn  = Get-NetTCPConnection -LocalPort $script:HTTP_PORT  -State Listen -ErrorAction SilentlyContinue
    $socksConn = Get-NetTCPConnection -LocalPort $script:SOCKS_PORT -State Listen -ErrorAction SilentlyContinue
    $httpPids  = @($httpConn.OwningProcess  | Select-Object -Unique)
    $socksPids = @($socksConn.OwningProcess | Select-Object -Unique)

    if ($httpPids) {
        Write-Host "[ OK ]  HTTP forward  :$($script:HTTP_PORT) listening (PID $($httpPids -join ','))" -ForegroundColor Green
    } else {
        Write-Host "[FAIL] HTTP forward  :$($script:HTTP_PORT) NOT listening - Claude has no proxy. Fix: tunnel-start (or cc)" -ForegroundColor Red
    }
    if ($socksPids) {
        Write-Host "[ OK ]  SOCKS forward :$($script:SOCKS_PORT) listening (PID $($socksPids -join ',')) - Chrome OK" -ForegroundColor Green
    } else {
        Write-Host "[WARN] SOCKS forward :$($script:SOCKS_PORT) NOT listening - chrome-proxy won't work. Fix: tunnel-start" -ForegroundColor Yellow
    }
    if ($httpPids -and $socksPids -and (Compare-Object $httpPids $socksPids)) {
        Write-Host "[WARN] Ports held by DIFFERENT PIDs - likely a stale process. Fix: run 'cc' (auto-heals stale ssh) or cc-stop" -ForegroundColor Yellow
    }
    if ($httpPids) {
        $ownerName = (Get-Process -Id $httpPids[0] -ErrorAction SilentlyContinue).ProcessName
        if ($ownerName -and $ownerName -notmatch '^ssh') {
            Write-Host "[FAIL] Port $($script:HTTP_PORT) is held by '$ownerName' (PID $($httpPids[0])) - NOT an ssh tunnel. Fix: run 'cc' - it uses the next free port automatically." -ForegroundColor Red
        }
    }
    if ($httpPids.Count -gt 1) {
        Write-Host "[WARN] Port $($script:HTTP_PORT) has MULTIPLE listeners ($($httpPids -join ',')) - stale process. Fix: cc-stop" -ForegroundColor Yellow
    }
    }   # managed

    # --- shell env ---
    if ($env:HTTPS_PROXY) {
        Write-Host "[ OK ]  Env HTTPS_PROXY=$env:HTTPS_PROXY" -ForegroundColor Green
    } else {
        Write-Host "[WARN] Env HTTPS_PROXY not set in THIS shell. Fix: proxy-on (or cc)" -ForegroundColor Yellow
    }

    # --- Claude settings.json (check it has an env block) ---
    $settings = $script:CLAUDE_SETTINGS
    if ($script:SYNC_SETTINGS -ne 1) {
        Write-Host "[ OK ]  settings.json sync disabled (SYNC_SETTINGS=0)" -ForegroundColor Green
    } elseif (-not (Test-Path $settings)) {
        Write-Host "[WARN] $settings does not exist yet (created on first proxy-on)" -ForegroundColor Yellow
    } else {
        try {
            $obj = Get-Content $settings -Raw | ConvertFrom-Json
            if ($null -eq $obj.env) {
                Write-Host "[WARN] $settings has no 'env' block yet - proxy-on will add it" -ForegroundColor Yellow
            } elseif ($obj.env.HTTPS_PROXY) {
                Write-Host "[ OK ]  settings.json env.HTTPS_PROXY=$($obj.env.HTTPS_PROXY)" -ForegroundColor Green
            } else {
                Write-Host "[WARN] settings.json has an 'env' block but no HTTPS_PROXY (proxy currently OFF in config)" -ForegroundColor Yellow
            }
        } catch {
            Write-Host "[FAIL] $settings is INVALID JSON - sync is skipped. Fix by hand, or restore $settings.bak" -ForegroundColor Red
        }
    }

    # --- kill switch ---
    Write-KillswitchReport

    # --- node tunnels: each one must answer through its own port ---
    if (Test-Path (Get-RecoveryRoot)) {
        foreach ($d in @(Get-ChildItem -LiteralPath (Get-RecoveryRoot) -Directory -Filter 'node-*' -ErrorAction SilentlyContinue)) {
            if (-not (Test-RecoveryOwner $d.FullName)) { continue }
            $rec = Get-RecoveryStatus $d.FullName descriptor; $name = $d.Name.Substring(5)
            if ((Test-RecoveryTransport claude $rec.HTTP_PORT $rec.SOCKS_PORT).kind -eq 'healthy') { Write-Host "[ OK ]  Node tunnel $name ($($rec.SSH_HOST), :$($rec.HTTP_PORT)) answers" -ForegroundColor Green }
            else { Write-Host "[FAIL] Node tunnel $name ($($rec.SSH_HOST), :$($rec.HTTP_PORT)) does not answer. Fix: proxy-restart -node $name" -ForegroundColor Red }
        }
    }

    # --- end-to-end: reach the API through the proxy ---
    if ($httpPids) {
        $code = curl.exe -s --max-time 8 -o NUL -w "%{http_code}" -x "http://127.0.0.1:$($script:HTTP_PORT)" https://api.anthropic.com/ 2>$null
        if ($code -and $code -ne "000") {
            Write-Host "[ OK ]  api.anthropic.com reachable through the proxy (HTTP $code)" -ForegroundColor Green
        } else {
            $hint=if ($script:SSH_SOCKS_MODE -eq 'relay') { "Check the HTTP relay on remote port $($script:REMOTE_PROXY_PORT)." } else { "Check the VM's tinyproxy (webproxy-status)." }
            Write-Host "[FAIL] Proxy up but can't reach api.anthropic.com (code $code). $hint" -ForegroundColor Red
        }
    }
    Write-Host ""
}

# ============================================================
# Settings file: show / edit / set  (~\.claude-proxy.conf.psd1)
# ============================================================

# Write EVERY current setting to the conf file (regenerated each time, so the
# format stays valid). Used by the wizard-less first update and proxy-config.
function _conf-write-all {
    $lines = @(
        '@{',
        '    # ~\.claude-proxy.conf.psd1 - YOUR settings for the cc/cx profile.',
        "    # 'proxy-update' replaces the profile but never touches this file.",
        "    # Remove a line to fall back to the profile's built-in default."
    )
    foreach ($k in $script:CONF_KEYS) {
        $v = Get-Variable -Name $k -Scope Script -ValueOnly -ErrorAction SilentlyContinue
        $lines += "    $k = $(ConvertTo-ProxyConfigLiteral -Value $v)"
    }
    $lines += '}'
    Set-Content -Path $script:PROXY_CONF -Value $lines -Encoding ascii
}

# Saved node assignments are native PSD1 data; plans never adopt running owners.
function Test-ProxyNodePortValue { param($Value)
    return (($Value -is [int] -or $Value -is [long] -or $Value -is [string]) -and "$Value" -match '^[1-9][0-9]{0,4}$' -and [long]$Value -le 65535)
}
function Get-ProxyNodePorts {
    param([string]$Name,[int]$Index,[hashtable]$Settings)
    if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { throw "Invalid node name: $Name" }
    $overrides=$Settings.NODE_PORTS
    if ($null -ne $overrides -and $overrides -isnot [hashtable]) { throw 'NODE_PORTS must be a hashtable.' }
    if ($overrides -and $overrides.ContainsKey($Name)) {
        $row=$overrides[$Name]
        if ($row -isnot [hashtable] -or $row.Count -ne 2 -or -not $row.ContainsKey('HTTP_PORT') -or -not $row.ContainsKey('SOCKS_PORT')) { throw "NODE_PORTS.$Name must contain HTTP_PORT and SOCKS_PORT." }
        $http=$row.HTTP_PORT; $socks=$row.SOCKS_PORT
    } else {
        if ($Index -lt 0 -or -not (Test-ProxyNodePortValue $Settings.NODE_HTTP_BASE) -or -not (Test-ProxyNodePortValue $Settings.NODE_SOCKS_BASE)) { throw "Invalid node port bases or slot for $Name." }
        $http=[long]$Settings.NODE_HTTP_BASE+$Index; $socks=[long]$Settings.NODE_SOCKS_BASE+$Index
    }
    if (-not (Test-ProxyNodePortValue $http) -or -not (Test-ProxyNodePortValue $socks)) { throw "Ports for $Name must be from 1 to 65535 without leading zeroes." }
    return @{HTTP_PORT=[int]$http;SOCKS_PORT=[int]$socks}
}
function Get-ProxyNodePortRows {
    param([hashtable]$Settings,$AdditionalNode)
    $rows=@{}; $known=@{}; $aliases=@{}
    if ($null -ne $Settings.NODE_PORTS -and $Settings.NODE_PORTS -isnot [hashtable]) { throw 'NODE_PORTS must be a hashtable.' }
    if ($Settings.NODE_PORTS) {
        foreach ($name in $Settings.NODE_PORTS.Keys) { $rows[$name]=Get-ProxyNodePorts -Name $name -Index 0 -Settings $Settings }
    }
    $nodes=@(Get-ProxyNodes)
    if ($AdditionalNode) { $nodes+=$AdditionalNode }
    foreach ($node in $nodes) {
        if ($known.ContainsKey($node.Name) -and $known[$node.Name] -ne $node.Idx) { throw "Conflicting catalogue slots for $($node.Name)." }
        $known[$node.Name]=$node.Idx
        if ($node.Alias -and -not $node.Gateway) { $aliases[$node.Alias]=$true }
        if (-not $rows.ContainsKey($node.Name)) { $rows[$node.Name]=Get-ProxyNodePorts -Name $node.Name -Index $node.Idx -Settings $Settings }
    }
    if ($script:LOCAL_NODES -and (Test-Path -LiteralPath $script:LOCAL_NODES)) {
        foreach ($line in @([IO.File]::ReadAllLines($script:LOCAL_NODES))) {
            if (-not $line.Trim() -or $line.Trim().StartsWith('#')) { continue }
            $parts=$line.Trim() -split '\s+'
            # Machine-written slot file: skip malformed lines like Get-NodeLocalSlot does.
            if ($parts.Count -ne 2 -or $parts[1] -notmatch '^[0-9]{1,5}$' -or $parts[0] -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { continue }
            $name=$parts[0]
            if ($known.ContainsKey($name) -or $aliases.ContainsKey($name)) { continue }
            if (-not $rows.ContainsKey($name)) { $rows[$name]=Get-ProxyNodePorts -Name $name -Index ([int]$parts[1]) -Settings $Settings }
        }
    }
    return $rows
}
function Assert-ProxyNodePorts {
    param([hashtable]$Settings,$AdditionalNode)
    $rows=Get-ProxyNodePortRows -Settings $Settings -AdditionalNode $AdditionalNode
    $used=@{}
    foreach ($key in @('HTTP_PORT','SOCKS_PORT','NODE_HTTP_BASE','NODE_SOCKS_BASE')) {
        if (-not (Test-ProxyNodePortValue $Settings[$key])) { throw "$key must be from 1 to 65535 without leading zeroes." }
    }
    foreach ($key in @('HTTP_PORT','SOCKS_PORT')) {
        $p=[int]$Settings[$key]
        if ($used.ContainsKey($p)) { throw "Main ports conflict on $p." }; $used[$p]="main $key"
    }
    foreach ($name in $rows.Keys) {
        foreach ($key in @('HTTP_PORT','SOCKS_PORT')) {
            $p=$rows[$name][$key]
            if ($used.ContainsKey($p)) { throw "$name $key conflicts with $($used[$p]) on port $p." }
            $used[$p]="$name $key"
        }
    }
}
function ConvertTo-ProxyConfigLiteral {
    param($Value,[int]$Indent=0)
    if ($Value -is [hashtable]) {
        if ($Value.Count -eq 0) { return '@{}' }
        $pad=' ' * $Indent
        $entryPad=' ' * ($Indent+4)
        $entries=@('@{')
        foreach ($key in @($Value.Keys | Sort-Object)) {
            if ($key -isnot [string]) { throw 'Configuration hashtable keys must be strings.' }
            $entries+=($entryPad+"'"+$key.Replace("'","''")+"' = "+(ConvertTo-ProxyConfigLiteral -Value $Value[$key] -Indent ($Indent+4)))
        }
        $entries+=($pad+'}')
        return $entries -join "`n"
    }
    if ($Value -is [int] -or $Value -is [long]) { return $Value.ToString([Globalization.CultureInfo]::InvariantCulture) }
    if ($Value -is [string]) { return "'"+$Value.Replace("'","''")+"'" }
    throw 'Configuration values must be strings, integers, or hashtables.'
}

function Test-ProxyConfigPort { param($Value)
    return ("$Value" -match '^[1-9][0-9]{0,4}$' -and [long]$Value -le 65535)
}
function Assert-ProxyRestartPorts { param([hashtable]$Context)
    $http=$Context.HTTP_PORT; $socks=$Context.SOCKS_PORT
    if (-not (Test-ProxyConfigPort $http) -or -not (Test-ProxyConfigPort $socks) -or $http -eq $socks) {
        throw 'Saved HTTP/SOCKS ports must be different valid ports. No tunnel was stopped. Fix: proxy-config edit.'
    }
    foreach ($dir in @(Get-RecoveryOwnedDirs -All)) {
        $slot=Split-Path -Leaf $dir
        if ($slot -eq $Context.Slot -or ($Context.Slot -eq 'main' -and $slot -notlike 'node-*')) { continue }
        $record=Get-RecoveryStatus $dir descriptor
        if ($http -in @($record.HTTP_PORT,$record.SOCKS_PORT) -or $socks -in @($record.HTTP_PORT,$record.SOCKS_PORT)) {
            throw "Requested HTTP :$http / SOCKS :$socks conflicts with active $slot (HTTP :$($record.HTTP_PORT) / SOCKS :$($record.SOCKS_PORT)). No tunnel was stopped. Fix: proxy-config edit."
        }
    }
}
function Get-ProxySavedConfig { param([string]$Path=$script:PROXY_CONF,[switch]$SkipPortValidation)
    $saved = @{}
    foreach ($k in $script:CONF_KEYS) {
        if ($script:CONFIG_DEFAULTS -and $script:CONFIG_DEFAULTS.ContainsKey($k)) { $saved[$k]=$script:CONFIG_DEFAULTS[$k] }
        else { $saved[$k]=Get-Variable -Name $k -Scope Script -ValueOnly -ErrorAction SilentlyContinue }
    }
    $ports = @{HTTP_PORT=8080;SOCKS_PORT=1080;REMOTE_PROXY_PORT=8888;SSH_PORT=22;NODE_HTTP_BASE=8180;NODE_SOCKS_BASE=1180}
    foreach ($k in $ports.Keys) { if (-not $saved.ContainsKey($k) -or $null -eq $saved[$k]) { $saved[$k]=$ports[$k] } }
    if (Test-Path -LiteralPath $Path) {
        $data=Import-PowerShellDataFile -LiteralPath $Path -ErrorAction Stop
        foreach ($k in $data.Keys) { $saved[$k]=$data[$k] }
    }
    if (-not $SkipPortValidation) {
        $route=Get-RecoverySocksRoute $saved
        foreach ($key in $route.Keys) { $saved[$key]=$route[$key] }
        foreach ($k in $ports.Keys) {
            if (-not (Test-ProxyConfigPort $saved[$k])) { throw "$k must be a port from 1 to 65535 without leading zeroes. Fix: proxy-config edit." }
            $saved[$k]=[int]$saved[$k]
        }
        Assert-ProxyNodePorts $saved
        if ($saved.PROXY_MODE -and $saved.PROXY_MODE -notin @('managed','shared')) { throw 'PROXY_MODE must be managed or shared.' }
    }
    return $saved
}
function Get-ProxyActiveSshPort { param($Record)
    try {
        $a=@('-G')
        if ($Record.SSH_KEY) { $a+=@('-i',"$($Record.SSH_KEY)",'-p',"$($Record.SSH_PORT)") }
        $destination=if ($Record.SSH_USER) { "$($Record.SSH_USER)@$($Record.SSH_HOST)" } else { "$($Record.SSH_HOST)" }
        $a+=$destination
        foreach ($line in @(& ssh @a 2>$null)) { if ("$line" -match '^port\s+(\d+)\s*$') { return $Matches[1] } }
    } catch { }
    return 'unknown'
}
function Get-ProxyPortUse { param([int]$Port,[string]$Identity)
    if (-not (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue)) { return 'unknown' }
    try { $connections=@(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop) }
    catch { return 'unknown' }
    if (-not $connections.Count) { return 'free' }
    $record=Get-RecoveryStatus $Identity sshpid
    $procId=$connections[0].OwningProcess
    if ($record.Pid -eq $procId -and (Test-RecoveryProcess $record.Pid "$($record.Started)")) { return 'this node' }
    if ($procId) { return "occupied:PID$procId" }
    return 'occupied:another account'
}
function Get-ProxyNodePlanSummary { param([hashtable]$Saved)
    try { $rows=Get-ProxyNodePortRows $Saved }
    catch { "[Err] Saved node assignments need repair in proxy-config edit: $($_.Exception.Message)"; return }
    'Named-node port plan (separate from main; named routes stay fixed across default switches):'
    '  {0,-14} {1,-7} {2,-7} {3,-15} {4}' -f 'Node','HTTP','SOCKS','Running','Local ports now'
    foreach ($name in @($rows.Keys | Sort-Object)) {
        $row=$rows[$name];$identity=Join-Path (Get-RecoveryRoot) "node-$name";$running='-/-'
        if (Test-RecoveryOwner $identity) { $live=Get-RecoveryStatus $identity descriptor; $running="$($live.HTTP_PORT)/$($live.SOCKS_PORT)" }
        '  {0,-14} {1,-7} {2,-7} {3,-15} HTTP {4}; SOCKS {5}' -f $name,$row.HTTP_PORT,$row.SOCKS_PORT,$running,(Get-ProxyPortUse $row.HTTP_PORT $identity),(Get-ProxyPortUse $row.SOCKS_PORT $identity)
    }
}
function Get-ProxyConfigSummary { param([hashtable]$Saved)
    "Proxy mode: $(if ($Saved.PROXY_MODE) {$Saved.PROXY_MODE} else {'managed'}) (shared clients never manage the serving account's tunnel)"
    "Saved default ports: HTTP $($Saved.HTTP_PORT) | SOCKS $($Saved.SOCKS_PORT) | remote proxy $($Saved.REMOTE_PROXY_PORT) | SSH $($Saved.SSH_PORT)"
    if ($Saved.SSH_SOCKS_MODE -eq 'relay') { "Saved SOCKS relay: $($Saved.SSH_HOST) remote port $($Saved.REMOTE_SOCKS_PORT)" }
    "Saved node bases: HTTP $($Saved.NODE_HTTP_BASE) | SOCKS $($Saved.NODE_SOCKS_BASE) (base + node slot)"
    'Active node ports (running owners; check connection with proxy-status):'
    '  {0,-16} {1,-22} {2,-7} {3,-7} {4,-7} {5}' -f 'Node','Server','HTTP','SOCKS','Remote','SSH'
    $found=$false; $different=$false
    foreach ($dir in @(Get-RecoveryOwnedDirs -All)) {
        $record=Get-RecoveryStatus $dir descriptor
        if (-not $record.HTTP_PORT) { continue }
        $name=(Split-Path -Leaf $dir) -replace '^node-',''
        $remote=if ($record.SSH_SOCKS_MODE -eq 'relay') { "$($record.REMOTE_PROXY_PORT)/$($record.REMOTE_SOCKS_PORT)" } else { $record.REMOTE_PROXY_PORT }
        '  {0,-16} {1,-22} {2,-7} {3,-7} {4,-7} {5}' -f $name,$record.SSH_HOST,$record.HTTP_PORT,$record.SOCKS_PORT,$remote,(Get-ProxyActiveSshPort $record)
        $found=$true
        if ((Split-Path -Leaf $dir) -eq 'main' -and (
            "$($record.HTTP_PORT):$($record.SOCKS_PORT):$($record.REMOTE_PROXY_PORT)" -ne "$($Saved.HTTP_PORT):$($Saved.SOCKS_PORT):$($Saved.REMOTE_PROXY_PORT)" -or
            [int]$record.REMOTE_SOCKS_PORT -ne [int]$Saved.REMOTE_SOCKS_PORT)) {
            $different=$true
        }
    }
    if (-not $found) { '  None. Run cc to start the default tunnel.' }
    Get-ProxyNodePlanSummary $Saved
    if ($different) {
        'Saved defaults differ from the running main tunnel.'
        '  Keep running ports: proxy-config use-active'
        '  Apply saved ports:  proxy-restart (relaunch apps afterward if local ports change)'
    }
}
function Update-ProxyConfigText { param([string]$Text,[hashtable]$Values)
    $body=$Text -replace '(?ms)^# BEGIN CLAUDE PROXY PORT STATUS\r?\n.*?^# END CLAUDE PROXY PORT STATUS\r?\n',''
    if (-not $body.Trim()) { $body="@{`r`n}`r`n" }
    $tokens=$null; $errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseInput($body,[ref]$tokens,[ref]$errors)
    if ($errors.Count) { throw 'Saved configuration contains invalid PowerShell syntax.' }
    $table=$ast.Find({param($n) $n -is [Management.Automation.Language.HashtableAst]},$false)
    if (-not $table) { throw 'Configuration must contain a PowerShell data hashtable.' }
    $edits=@(); $missing=@()
    foreach ($key in $Values.Keys) {
        $value=$Values[$key]
        $literal=ConvertTo-ProxyConfigLiteral -Value $value
        $pair=@($table.KeyValuePairs | Where-Object { $_.Item1.SafeGetValue() -ieq $key })
        if ($pair.Count) {
            $extent=$pair[0].Item2.Extent
            $edits+=@{Start=$extent.StartOffset;Length=$extent.EndOffset-$extent.StartOffset;Text=$literal}
        } else { $missing+="    $key = $literal`r`n" }
    }
    if ($missing.Count) { $edits+=@{Start=$table.Extent.EndOffset-1;Length=0;Text="`r`n"+($missing -join '')} }
    foreach ($edit in @($edits | Sort-Object { $_.Start } -Descending)) { $body=$body.Remove($edit.Start,$edit.Length).Insert($edit.Start,$edit.Text) }
    return $body
}
function Write-ProxyConfigCandidate { param([string]$Path,[string]$Body,[hashtable]$Saved)
    $ErrorActionPreference='Stop'
    $lines=@('# BEGIN CLAUDE PROXY PORT STATUS',"# Editing settings for: $($script:PROXY_CONF)")
    $lines+=@(Get-ProxyConfigSummary $Saved | ForEach-Object { "# $_" })
    $lines+=@('# Running node ports above are a snapshot. Edit the settings below.',
        '# Main ports serve unqualified cc/cx. Named nodes use the editable NODE_PORTS table.',
        '# Node bases apply only to nodes without an explicit NODE_PORTS row.',
        '# Shared clients only select endpoints; they never rebind or restart the serving account.',
        '# Save and exit, then proxy-restart (or proxy-restart -node sg) to apply changes.',
        '# If local ports change, relaunch affected applications after the restart.',
        '# SSH aliases can override SSH_PORT; edit their Port in ~/.ssh/config when needed.',
        '# END CLAUDE PROXY PORT STATUS')
    [IO.File]::WriteAllText($Path,($lines -join "`r`n")+"`r`n"+$Body,[Text.UTF8Encoding]::new($true))
}
function Use-ProxySavedConfig { param([hashtable]$Saved)
    foreach ($key in $script:CONF_KEYS) { if ($Saved.ContainsKey($key)) { Set-Variable -Name $key -Value $Saved[$key] -Scope Script } }
    if ($script:BASE_NO_PROXY_LIST) { $script:NO_PROXY_LIST=$script:BASE_NO_PROXY_LIST }
    if ($script:NO_PROXY_EXTRA) { $script:NO_PROXY_LIST="$($script:NO_PROXY_LIST),$($script:NO_PROXY_EXTRA)" }
    $null=Use-RecoveryRecord
    $message=Confirm-KillswitchPin
    if ($message) { Write-Host $message -ForegroundColor Yellow }
    Set-PlainCommands
}
function Complete-ProxyConfigSave { param([string]$Candidate,[string]$OriginalText,[bool]$OriginalExists,[switch]$NoApply)
    $ErrorActionPreference='Stop'
    $saved=Get-ProxySavedConfig -Path $Candidate
    $guard=$null
    try {
        try { $guard=[IO.File]::Open("$($script:PROXY_CONF).write.lock",[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None) }
        catch [IO.IOException] { throw 'Another window is saving configuration. Retry after it finishes.' }
        $exists=[IO.File]::Exists($script:PROXY_CONF)
        if ($exists -ne $OriginalExists -or ($exists -and [IO.File]::ReadAllText($script:PROXY_CONF) -cne $OriginalText)) {
            throw 'Configuration changed in another window. Its saved changes were kept; reopen proxy-config edit and retry.'
        }
        if ($exists) { [IO.File]::Replace($Candidate,$script:PROXY_CONF,"$($script:PROXY_CONF).bak") }
        else { [IO.File]::Move($Candidate,$script:PROXY_CONF) }
    } finally { if ($guard) { $guard.Dispose() } }
    if ($NoApply) { return }
    Use-ProxySavedConfig $saved
    Write-Host "[OK] Saved settings to $($script:PROXY_CONF). Running tunnels were kept." -ForegroundColor Green
    foreach ($line in @(Get-ProxyConfigSummary $saved)) { Write-Host $line }
    if (Test-RecoverySharedProxy) { Write-Host 'Shared client: the next cc/cx uses these endpoints; their owner manages any tunnel changes.' -ForegroundColor Yellow }
    else { Write-Host 'If you changed the server or ports: proxy-restart (or proxy-restart -node sg).' -ForegroundColor Yellow }
    Write-Host 'Changing local ports requires relaunching applications that use the old ports.' -ForegroundColor Yellow
    Write-Host 'Other windows: . "$HOME\.claude-proxy.ps1" before launching again.' -ForegroundColor DarkGray
}
function Invoke-ProxyConfigEditor { param([string]$Path)
    $process=Start-Process notepad.exe -ArgumentList ('"'+$Path+'"') -Wait -PassThru -ErrorAction Stop
    return $process.ExitCode
}
function Save-ProxyConfigValues { param([hashtable]$Values,[switch]$NoApply)
    $ErrorActionPreference='Stop'
    $saved=Get-ProxySavedConfig
    $parent=Split-Path $script:PROXY_CONF
    $null=[IO.Directory]::CreateDirectory($parent)
    $candidate=Join-Path $parent ('.claude-proxy-edit-'+[guid]::NewGuid()+'.psd1')
    try {
        $existed=[IO.File]::Exists($script:PROXY_CONF)
        $text=if ($existed) { [IO.File]::ReadAllText($script:PROXY_CONF) } else { '' }
        $body=Update-ProxyConfigText -Text $text -Values $Values
        foreach ($key in $Values.Keys) { $saved[$key]=$Values[$key] }
        Write-ProxyConfigCandidate $candidate $body $saved
        Complete-ProxyConfigSave $candidate $text $existed -NoApply:$NoApply
    } finally { if ([IO.File]::Exists($candidate)) { [IO.File]::Delete($candidate) } }
}
function Edit-ProxyConfig {
    $ErrorActionPreference='Stop'
    $parent=Split-Path $script:PROXY_CONF
    $null=[IO.Directory]::CreateDirectory($parent)
    $candidate=Join-Path $parent ('.claude-proxy-edit-'+[guid]::NewGuid()+'.psd1')
    $snapshot=Join-Path $parent ('.claude-proxy-snapshot-'+[guid]::NewGuid()+'.psd1')
    try {
        # Read the file ONCE: the parsed values, the editor body and the
        # concurrent-save check all come from this one snapshot.
        $existed=[IO.File]::Exists($script:PROXY_CONF)
        $text=if ($existed) { [IO.File]::ReadAllText($script:PROXY_CONF) } else { '' }
        if ($existed) { [IO.File]::WriteAllText($snapshot,$text,[Text.UTF8Encoding]::new($true)) }
        try { $saved=Get-ProxySavedConfig -Path $snapshot -SkipPortValidation }
        catch {
            $saved=Get-ProxySavedConfig -Path (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString()+'.psd1')) -SkipPortValidation
            Write-Host '[Warn] Saved PSD1 is malformed. Repair it in the editor; it is kept until valid changes are saved.' -ForegroundColor Yellow
        }
        try {
            $existing=if ($text) { Import-PowerShellDataFile -LiteralPath $snapshot } else { @{} }
            $missing=@{}
            foreach ($key in @('HTTP_PORT','SOCKS_PORT','REMOTE_PROXY_PORT','SSH_PORT','NODE_HTTP_BASE','NODE_SOCKS_BASE')) {
                if (-not $existing.ContainsKey($key)) { $missing[$key]=[int]$saved[$key] }
            }
            try { $missing.NODE_PORTS=Get-ProxyNodePortRows -Settings $saved }
            catch { Write-Host '[Warn] Existing node-port data needs repair; its saved text is preserved in the editor.' -ForegroundColor Yellow }
            $body=Update-ProxyConfigText -Text $text -Values $missing
        } catch {
            $body=$text -replace '(?ms)^# BEGIN CLAUDE PROXY PORT STATUS\r?\n.*?^# END CLAUDE PROXY PORT STATUS\r?\n',''
        }
        Write-ProxyConfigCandidate $candidate $body $saved
        $exitCode=Invoke-ProxyConfigEditor $candidate
        if ($exitCode -ne 0) { throw "Editor exited with code $exitCode; settings were not saved." }
        Complete-ProxyConfigSave $candidate $text $existed
    } finally {
        if ([IO.File]::Exists($candidate)) { [IO.File]::Delete($candidate) }
        if ([IO.File]::Exists($snapshot)) { [IO.File]::Delete($snapshot) }
    }
}

function proxy-config {
    param([string]$action = 'show', [string]$key, [string]$value)
    switch ($Action.ToLower()) {
        'killswitch' { Set-ProxyKillswitch $(if ($Key) { $Key } else { 'status' }) }
        'show' {
            Write-Host ""
            Write-Host "=== claude-proxy settings (v$($script:PROFILE_VERSION)) ===" -ForegroundColor Cyan
            if (Test-Path $script:PROXY_CONF) { Write-Host "  file: $($script:PROXY_CONF)" }
            else { Write-Host "  file: $($script:PROXY_CONF)  (not created yet - built-in defaults in use)" -ForegroundColor Yellow }
            Write-Host ""
            $saved=Get-ProxySavedConfig
            foreach ($line in @(Get-ProxyConfigSummary $saved)) { Write-Host $line }
            Write-Host "`nAll saved settings:"
            foreach ($k in $script:CONF_KEYS) {
                $v = $saved[$k]
                Write-Host ("  {0,-18} = {1}" -f $k, $v)
            }
            Write-Host ("  {0,-18} = {1}" -f 'NO_PROXY_LIST', $script:NO_PROXY_LIST)
            Write-Host ""
            Write-Host "  proxy-config edit              open the file in Notepad" -ForegroundColor DarkGray
            Write-Host "  proxy-config set KEY VALUE     e.g. proxy-config set SSH_HOST myvm" -ForegroundColor DarkGray
            Write-Host "  proxy-config use-active        save the main tunnel's running ports" -ForegroundColor DarkGray
            Write-Host "  proxy-config path              print the file path" -ForegroundColor DarkGray
            Write-Host "  proxy-config killswitch [on|off] show / change the kill switch" -ForegroundColor DarkGray
            Write-Host ""
        }
        'path' { $script:PROXY_CONF }
        'edit' {
            Edit-ProxyConfig
        }
        'use-active' {
            if (-not (Use-RecoveryRecord)) { throw 'No active main tunnel. Run cc first, or choose ports with proxy-config edit.' }
            $values=@{HTTP_PORT=$script:HTTP_PORT;SOCKS_PORT=$script:SOCKS_PORT;REMOTE_PROXY_PORT=$script:REMOTE_PROXY_PORT;SSH_PORT=$script:SSH_PORT} + (Get-RecoverySocksRoute)
            # The route is saved whole: when the running or the saved default is a gateway, the server
            # goes with it. A gateway's ports with another server (or the reverse) would be a route nobody chose.
            $savedMode=(Get-ProxySavedConfig -SkipPortValidation).SSH_SOCKS_MODE
            if ($script:SSH_SOCKS_MODE -eq 'relay' -or $savedMode -eq 'relay') { $values.SSH_HOST=$script:SSH_HOST; $values.SSH_USER=$script:SSH_USER; $values.SSH_KEY=$script:SSH_KEY }
            Save-ProxyConfigValues $values
        }
        'set' {
            if (-not $Key -or -not $PSBoundParameters.ContainsKey('Value')) { throw 'usage: proxy-config set KEY VALUE' }
            $k = $script:CONF_KEYS | Where-Object { $_ -ieq $Key } | Select-Object -First 1
            if (-not $k) {
                Write-Host "[Err] Unknown key '$Key'. Valid: $($script:CONF_KEYS -join ', ')" -ForegroundColor Red
                return
            }
            $portKeys=@('HTTP_PORT','SOCKS_PORT','REMOTE_PROXY_PORT','SSH_PORT','NODE_HTTP_BASE','NODE_SOCKS_BASE')
            if ($k -in $portKeys -and -not (Test-ProxyConfigPort $Value)) { throw "$k must be a port from 1 to 65535 without leading zeroes." }
            $v=if ($k -in $portKeys -or $Value -match '^\d{1,9}$') { [int]$Value } else { $Value }
            Save-ProxyConfigValues @{$k=$v}
        }
        default { Write-Host "usage: proxy-config [show|edit|set KEY VALUE|use-active|path]" -ForegroundColor Yellow }
    }
}

# ============================================================
# Self-update: fetch the latest profile, keep ~\.claude-proxy.conf.psd1
# ============================================================

# No progress bar: Windows PowerShell 5.1 draws it in the console, and in some
# windows (very short ones, some terminal panes) drawing it throws - which kills
# the download AND leaves Write-Host failing afterwards. Also much faster.
# ($ProgressPreference set here is local to this function.)
function _fetch-file { param($Uri, $OutFile)
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -UseBasicParsing -Uri $Uri -OutFile $OutFile
}

# Updates come from a release TAG, not the main branch (as in the Bash profile):
# GitHub's CDN caches a branch file for up to 5 minutes, so right after a release
# 'main' can still serve the previous version. A tag's file never changes.
function Get-UpdateRepo {   # owner/repo for the stock REPO_RAW; a custom mirror -> ''
    if ("$($script:REPO_RAW)" -match '^https://raw\.githubusercontent\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/main/scripts/*$') { return $Matches[1] }
    return ''
}
function Invoke-UpdateFetch { param([string]$Uri, [string]$OutFile, [switch]$Quiet)
    for ($i = 1; $i -le 3; $i++) {
        try { _fetch-file $Uri $OutFile; return } catch { $err = $_; if ($i -lt 3) { Start-Sleep -Seconds 2 } }
    }
    # GitHub blocked or flaky on this network: try once more through the tunnel.
    if (Test-Port -Port $script:HTTP_PORT) {
        if (-not $Quiet) { Write-Host "[Update] Direct download failed - trying through the tunnel (HTTP :$($script:HTTP_PORT))..." -ForegroundColor Yellow }
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -UseBasicParsing -Uri $Uri -OutFile $OutFile -Proxy "http://127.0.0.1:$($script:HTTP_PORT)"
        return
    }
    throw $err
}
function Get-UpdateRedirectTag { param([string]$Uri)   # the tag a releases/latest link redirects to
    try {
        $req = [System.Net.HttpWebRequest]::Create($Uri)
        $req.AllowAutoRedirect = $false; $req.Timeout = 20000   # GET: HEAD can hang in .NET
        $resp = $req.GetResponse()
        try { $loc = "$($resp.Headers['Location'])" } finally { $resp.Close() }
        if ($loc -match '/releases/tag/([^/?#]+)$') { return $Matches[1] }
    } catch {}
    return ''
}
function Get-UpdateLatestTag { param([string]$Repo)
    $out = [System.IO.Path]::GetTempFileName()
    try {
        Invoke-UpdateFetch "https://api.github.com/repos/$Repo/releases/latest" $out -Quiet
        $tag = "$((Get-Content -LiteralPath $out -Raw | ConvertFrom-Json).tag_name)"
        if ($tag -match '^v\d+\.\d+\.\d+$') { return $tag }
    } catch {} finally { Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue }
    # The API can be down or rate-limited: github.com/<repo>/releases/latest
    # redirects to .../releases/tag/<tag> and is not cached.
    $tag = Get-UpdateRedirectTag "https://github.com/$Repo/releases/latest"
    if ($tag -match '^v\d+\.\d+\.\d+$') { return $tag }
    return ''
}

function proxy-update {
    param([switch]$check, [switch]$force, [string]$version)
    $list = @($args)
    for ($i = 0; $i -lt $list.Count; $i++) {   # bash spellings too: --check / -n, --force / -f, --version X
        switch -Regex ("$($list[$i])") {
            '^-{1,2}(check|n)$' { $Check = $true }
            '^-{1,2}(force|f)$' { $Force = $true }
            '^-{1,2}(version|v)$' { $i++; $Version = "$($list[$i])" }
            '^--version=(.+)$' { $Version = $Matches[1] }
            default { Write-Host "[Err] Unknown argument '$($list[$i])'. usage: proxy-update [-check] [-force] [-version X.Y.Z]" -ForegroundColor Red; return }
        }
    }
    $repo = Get-UpdateRepo; $ref = ''
    if ($Version) {
        $ref = "v$($Version.TrimStart('v'))"
        if ($ref -notmatch '^v\d+\.\d+\.\d+$') { Write-Host "[Err] '$Version' is not a version like 2.13.3." -ForegroundColor Red; return }
        if (-not $repo) { Write-Host "[Err] -Version needs the GitHub source; REPO_RAW is a custom mirror ($($script:REPO_RAW))." -ForegroundColor Red; return }
        Write-Host "[Update] Fetching profile $ref from GitHub..." -ForegroundColor Cyan
    } elseif ($repo -and ($ref = Get-UpdateLatestTag $repo)) {
        Write-Host "[Update] Fetching the latest release ($ref) from GitHub..." -ForegroundColor Cyan
    } else {
        $ref = ''
        if ($repo) { Write-Host "[Info] Couldn't ask GitHub for the latest release (offline or rate-limited) - using the main branch, which can lag a new release by a few minutes." -ForegroundColor Yellow }
        Write-Host "[Update] Fetching latest profile from GitHub..." -ForegroundColor Cyan
    }
    $uri = if ($ref) { "https://raw.githubusercontent.com/$repo/$ref/scripts/claude-proxy.ps1" } else { "$($script:REPO_RAW)/claude-proxy.ps1" }
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) 'claude-proxy.ps1.new'
    try {
        Invoke-UpdateFetch $uri $tmp
    } catch {
        Write-Host "[Err] Download failed: $($_.Exception.Message)" -ForegroundColor Red
        if ($Version) { Write-Host "       Is $ref a released version? See https://github.com/$repo/releases" -ForegroundColor Yellow }
        else { Write-Host "       GitHub not reachable from here? Try 'proxy-up' first, then 'proxy-update' again." -ForegroundColor Yellow }
        return
    }
    # Sanity: must be this profile and must parse, or we'd brick every new window.
    $raw  = Get-Content $tmp -Raw
    $errs = $null
    [System.Management.Automation.Language.Parser]::ParseInput($raw, [ref]$null, [ref]$errs) | Out-Null
    if ($errs.Count -gt 0 -or $raw -notmatch '(?m)^\$script:PROFILE_VERSION\s*=') {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
        Write-Host "[Err] Downloaded file doesn't look like a valid profile - nothing changed." -ForegroundColor Red
        return
    }
    $newver  = [regex]::Match($raw, "(?m)^\`$script:PROFILE_VERSION\s*=\s*'([^']*)'").Groups[1].Value
    # Never step back by accident (a stale mirror); -Version or -Force may.
    $older = $false
    try { $older = $newver -and ([version]$newver -lt [version]$script:PROFILE_VERSION) } catch {}
    if (-not $Version -and -not $Force -and $older) {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
        Write-Host "[Info] GitHub served v$newver, older than your v$($script:PROFILE_VERSION) (a cache delay right after a release?) - nothing changed." -ForegroundColor Yellow
        Write-Host "       Try again in a few minutes. To go back on purpose: proxy-update -version $newver" -ForegroundColor Yellow
        return
    }
    # Compare with the installed profile ($PROFILE itself only holds the one-line loader).
    $current = if (Test-Path $script:PROFILE_PATH) { Get-Content $script:PROFILE_PATH -Raw } else { '' }
    if (-not $Force -and $current -eq $raw) {
        Remove-Item $tmp -Force
        # The file was already updated (e.g. from another window), but THIS window
        # still runs an older copy - load the installed one.
        $running = $script:PROFILE_VERSION
        if ($newver -and $newver -ne $running) {
            if ($Check) {
                Write-Host "[Info] $($script:PROFILE_PATH) is already v$newver, but this window runs v$running - 'proxy-update' loads it" -ForegroundColor Yellow
            } elseif (_reload-profile) {
                Write-Host "[OK] $($script:PROFILE_PATH) was already v$newver - loaded it into this window (it was running v$running)" -ForegroundColor Green
            } else {
                Write-Host "[Warn] $($script:PROFILE_PATH) is v$newver, but it could not be loaded here - open a new window, or run:  . '$($script:PROFILE_PATH)'" -ForegroundColor Yellow
            }
            return
        }
        Write-Host "[OK] Already up to date (v$running)" -ForegroundColor Green
        return
    }
    if ($Check) {
        Remove-Item $tmp -Force
        Write-Host "[Info] Update available: v$($script:PROFILE_VERSION) -> v$newver. Run 'proxy-update' to install it." -ForegroundColor Yellow
        return
    }
    # First update from an install that still had settings inside the profile:
    # snapshot them to the conf file so nothing has to be typed again.
    if (-not (Test-Path $script:PROXY_CONF)) {
        _conf-write-all
        Write-Host "[OK] Saved your current settings to $($script:PROXY_CONF) (they survive every future update)" -ForegroundColor Green
    }
    $dest = $script:PROFILE_PATH
    try {
        if (Test-Path $dest) { Copy-Item $dest "$dest.bak" -Force }
        # Stage beside the profile, then swap: never leave a half-written profile.
        $staged = "$dest.update.$([guid]::NewGuid().ToString('N'))"
        try {
            Copy-Item $tmp $staged -Force
            if (Test-Path $dest) {
                $old = "$dest.old.$([guid]::NewGuid().ToString('N'))"
                [IO.File]::Replace($staged, $dest, $old); [IO.File]::Delete($old)
            } else { [IO.File]::Move($staged, $dest) }
        } finally { if (Test-Path -LiteralPath $staged) { Remove-Item -LiteralPath $staged -Force } }
    } catch {
        Write-Host "[Err] Could not write $dest : $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "       The new version is saved at $tmp - copy it there by hand:  Copy-Item '$tmp' '$dest' -Force" -ForegroundColor Yellow
        return
    }
    Remove-Item $tmp -Force
    if ($env:OS -eq 'Windows_NT') { try { Unblock-File -Path $dest -ErrorAction SilentlyContinue } catch {} }
    Write-Host "[OK] Updated $dest : v$($script:PROFILE_VERSION) -> v$newver  (previous copy: $dest.bak)" -ForegroundColor Green
    # Make sure $PROFILE actually loads that file (older installs had the whole
    # profile INSIDE $PROFILE). Best effort - Documents may be locked.
    switch (_ensure-loader) {
        'ok'       { }
        'replaced' { Write-Host "[OK] `$PROFILE now just loads $dest (old copy kept at $PROFILE.bak)" -ForegroundColor Green }
        'added'    { Write-Host "[OK] Added the loader line to `$PROFILE" -ForegroundColor Green }
        'locked'   { Write-Host "[Warn] Could not edit `$PROFILE (locked Documents folder). New windows keep loading whatever is in it;" -ForegroundColor Yellow
                     Write-Host "       use the 'Claude Proxy Shell' shortcut (proxy-shortcut creates it) or run:  . '$dest'" -ForegroundColor Yellow }
    }
    if (_reload-profile) {
        Write-Host "[OK] v$($script:PROFILE_VERSION) is loaded in this window. Other open windows keep the old one until reopened (or: . '$dest')" -ForegroundColor Green
    } else {
        Write-Host "[Warn] Updated, but could not load it into this window - open a new window, or run:  . '$dest'" -ForegroundColor Yellow
    }
}

# Load ~\.claude-proxy.ps1 again into THIS window (after proxy-update / proxy-config edit).
# A dot-source from inside a function updates the $script: settings, but the
# functions it defines only live until this function returns - so every function
# the file defines is copied to global scope, where the prompt finds it.
function _reload-profile {
    $path = $script:PROFILE_PATH
    if (-not (Test-Path $path)) { return $false }
    $script:RELOADING = $true
    try {
        . $path
        $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errs)
        if ($errs.Count -gt 0) { return $false }
        $defs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
        foreach ($f in $defs) {
            $fn = Get-Item -Path "function:$($f.Name)" -ErrorAction SilentlyContinue   # the copy the dot-source just made
            if ($fn) { Set-Item -Path "function:global:$($f.Name)" -Value $fn.ScriptBlock }
        }
        return $true
    } catch {
        return $false
    } finally {
        $script:RELOADING = $false
    }
}

# Make $PROFILE load ~\.claude-proxy.ps1. Returns ok | added | replaced | locked.
#   - $PROFILE already has the loader line            -> ok
#   - $PROFILE IS an old full copy of this profile    -> back it up, replace with the loader
#   - anything else (user's own profile, or none)     -> append the loader
function _ensure-loader {
    try {
        $cur = if (Test-Path $PROFILE) { Get-Content $PROFILE -Raw } else { '' }
        if ($cur -match '\.claude-proxy\.ps1') { return 'ok' }
        $dir = Split-Path $PROFILE
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        if ($cur -match '(?m)^\$script:(PROFILE_VERSION|SSH_HOST)\s*=') {
            Copy-Item -LiteralPath $PROFILE -Destination "$PROFILE.bak" -Force
            Set-Content -Path $PROFILE -Value $script:LOADER_LINE -Encoding ascii
            return 'replaced'
        }
        Add-Content -Path $PROFILE -Value "`r`n$($script:LOADER_LINE)" -Encoding ascii
        return 'added'
    } catch {
        return 'locked'
    }
}

# Desktop shortcut "Claude Proxy Shell": a PowerShell window that loads
# ~\.claude-proxy.ps1 without needing $PROFILE or a script execution policy
# (the profile is read with Invoke-Expression, which policies don't gate).
function proxy-shortcut {
    $lnkPath = '(Desktop)\Claude Proxy Shell.lnk'
    try {
        $desktop = [Environment]::GetFolderPath('Desktop')
        $lnkPath = Join-Path $desktop 'Claude Proxy Shell.lnk'
        $exe = Join-Path $PSHOME $(if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' })
        $ws  = New-Object -ComObject WScript.Shell
        $lnk = $ws.CreateShortcut($lnkPath)
        $lnk.TargetPath       = $exe
        $lnk.Arguments        = "-NoExit -ExecutionPolicy Bypass -Command `"Invoke-Expression (Get-Content -Raw '$($script:PROFILE_PATH)')`""
        $lnk.WorkingDirectory = $HOME
        $lnk.Description      = 'PowerShell with the cc / cx proxy commands loaded'
        $lnk.Save()
        Write-Host "[OK] Shortcut created: $lnkPath  - double-click it to get a window with cc / cx ready" -ForegroundColor Green
        return $true
    } catch {
        Write-Host "[Warn] Could not create the shortcut ($($_.Exception.Message)). Manual alternative - open PowerShell and run:" -ForegroundColor Yellow
        Write-Host "       Invoke-Expression (Get-Content -Raw '$($script:PROFILE_PATH)')" -ForegroundColor White
        return $false
    }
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
function Get-ChromeProfileDir { param([string]$Base, [string]$Name)
    if (-not $Name) { return $Base }
    $target = "$Base-$Name"
    if (-not (Test-Path $target) -and (Test-Path $Base) -and $Name -eq (Get-ActiveNodeName)) {
        try {
            Move-Item -LiteralPath $Base -Destination $target -ErrorAction Stop
            Write-Host "[Info] Chrome profile moved to $target (per-node profiles since v2.1) - your logins are kept" -ForegroundColor DarkGray
        } catch { return $Base }
    }
    return $target
}

# Browser leak guards (2.13.2), as in the Bash profile. Chrome's SOCKS5 proxy
# carries TCP only: WebRTC 'disable_non_proxied_udp' stops direct UDP (STUN would
# reveal the real public IP; local IPs stay hidden too), --disable-quic stops HTTP/3.
function Get-ChromeLeakFlags { @('--force-webrtc-ip-handling-policy=disable_non_proxied_udp', '--disable-quic') }

# NO_PROXY as Chrome's direct list: -Mode bypass -> --proxy-bypass-list ('a;b'),
# resolver -> --host-resolver-rules (DNS via the proxy, except bypassed names).
# 'x' and '.x' mean x and its subdomains; catch-alls and odd characters are skipped.
function Get-ChromeDirectRules { param([ValidateSet('bypass','resolver')][string]$Mode, [string]$list = $script:NO_PROXY_LIST)
    if ($script:CHROME_BYPASS -eq 'off') { $List = 'localhost,127.0.0.1' }
    $out = [System.Collections.Generic.List[string]]::new()
    $add = { param($v) if (-not $out.Contains($v)) { $out.Add($v) } }
    if ($Mode -eq 'resolver') { & $add 'MAP * ~NOTFOUND' }
    $pre = if ($Mode -eq 'bypass') { '' } else { 'EXCLUDE ' }
    foreach ($raw in ($List -split ',')) {
        $e = $raw.Trim()
        if (-not $e -or $e -notmatch '^[][A-Za-z0-9.*:/_-]+$' -or $e -match '^[*.]+$') { continue }
        if ($e.Contains(':') -and -not $e.StartsWith('[') -and -not $e.Contains('/')) { $e = "[$e]" }
        if ($e -match '/' -or $e.StartsWith('[') -or $e -match '^[0-9.]+$') {
            if ($Mode -eq 'bypass') { & $add $e } elseif ($e -eq '127.0.0.1') { & $add 'EXCLUDE 127.0.0.1' }
            continue
        }
        $wild = $e.StartsWith('*.')
        $h = if ($wild) { $e.Substring(2) } else { $e.TrimStart('.') }
        if ($h.Contains('*')) { if ($Mode -eq 'bypass') { & $add $e }; continue }
        if (-not $wild) { & $add "$pre$h" }
        & $add "$pre*.$h"
    }
    $sep = if ($Mode -eq 'bypass') { ';' } else { ' , ' }
    return ($out -join $sep)
}

# The proxy exit IP's time zone, looked up through the tunnel (for -Check: Windows
# Chrome follows the Windows time zone, so it can only be suggested).
function Get-ProxyExitInfo { param([int]$Port, [string]$Field)
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if (-not $curl) { return '' }
    $v = (& $curl.Source -q -s --max-time 8 --noproxy '' --proxy '' --socks5-hostname "127.0.0.1:$Port" "https://ipinfo.io/$Field" 2>$null | Out-String).Trim()
    if ($Field -eq 'timezone' -and $v -notmatch '^[A-Za-z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+)*$') { return '' }
    if ($Field -eq 'ip' -and $v -notmatch '^[0-9A-Fa-f.:]+$') { return '' }
    return $v
}

# chrome-proxy [node] [-profile NAME] [-check] [url ...]
#   chrome-proxy            Chrome through the node cc/cx use (main tunnel; starts it if needed)
#   chrome-proxy sg         Chrome through node 'sg' on its OWN SOCKS tunnel + profile -
#                           the main tunnel and other nodes' windows are untouched
#   chrome-proxy sg -p work ...as Chrome profile 'work' (created on first use). Every profile
#                           of a node lives in that node's data dir, so all of them share its
#                           tunnel and IP but keep their own logins/cookies/extensions.
#   chrome-proxy sg URL     ...and open URL there (any other argument is passed to Chrome)
# chrome.exe: CHROME_EXE, Program Files, or the per-user install. $null if none.
function Find-ChromeExe {
    foreach ($c in @($script:CHROME_EXE,
                     "C:\Program Files\Google\Chrome\Application\chrome.exe",
                     "C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
                     $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA "Google\Chrome\Application\chrome.exe" }))) {
        if ($c -and (Test-Path $c)) { return $c }
    }
    return $null
}

function chrome-proxy {
    if ("$(@($args)[0])" -match '^(-{1,2}(l|list)|list)$') { Show-ChromeProfiles -Node "$(@($args)[1])"; return }
    # Locate Chrome first, so we don't start a tunnel only to find Chrome missing.
    $chrome = Find-ChromeExe
    if (-not $chrome) { Write-Host "[Err] Chrome not found - if it lives somewhere unusual: proxy-config set CHROME_EXE 'D:\path\to\chrome.exe'" -ForegroundColor Red; return }

    $node = $null; $extra = @(); $profileName = ''; $check = $false
    $list = @($args)
    for ($i = 0; $i -lt $list.Count; $i++) {
        $a = "$($list[$i])"
        if ($a -match '^-{1,2}(p|profile)$') {
            if ($i + 1 -ge $list.Count) {
                Write-Host "usage: chrome-proxy [node] -profile <name> [url]   ('chrome-proxy -list' lists the existing ones)" -ForegroundColor Yellow
                return
            }
            $i++; $profileName = "$($list[$i])"; continue
        }
        if ($a -match '^-{1,2}profile[=:](.+)$') { $profileName = $Matches[1]; continue }
        if ($a -match '^-{1,2}check$') { $check = $true; continue }
        $n = if ($null -eq $node) { Find-ProxyNode $a } else { $null }
        if (-not $n -and $null -eq $node -and $a -match '^[A-Za-z][A-Za-z0-9._-]*$' -and (Test-SshAlias $a)) { $n = [pscustomobject]@{ Name=$a; Alias=$a } }
        if ($n) { $node = $n }
        elseif ($null -eq $node -and $a -match '^[A-Za-z][A-Za-z0-9]*$') {
            Write-Host "[Err] Unknown proxy node '$a' - Chrome not launched. Run 'proxy-nodes -refresh' in this window and check the list. For a website, use an explicit URL such as https://$a/ ." -ForegroundColor Red
            return
        } else { $extra += $a }
    }
    if ($profileName -ieq 'default') { $profileName = 'Default' }
    if ($profileName -and ($profileName -notmatch '^[A-Za-z0-9_ -][A-Za-z0-9._ -]*$')) {
        Write-Host "[Err] Profile names may only use letters, digits, space, '.', '_' and '-' (got '$profileName')" -ForegroundColor Red
        return
    }
    $pargs = @(); if ($profileName) { $pargs = @("--profile-directory=$profileName") }

    if ($node -and (Get-NodeSlot $node.Name) -ne 'main') {
        # Another node: its own self-healing tunnel (the same one 'cc --node' uses).
        $name = $node.Name
        if (-not (Start-NodeTunnelOwner $name)) {
            Write-Host "[Err] $name tunnel could not be started - Chrome not launched. Try 'ssh $($node.Alias)' by hand to see why." -ForegroundColor Red
            return
        }
        $port = (Get-NodeContext $name).SOCKS_PORT
        $label = "$name (own tunnel)"
    } else {
        # Main tunnel (the node cc/cx use). Ensure it's up; bail if it won't start.
        if (-not (Test-Port -Port $script:SOCKS_PORT)) {
            Write-Host "[Info] SSH tunnel (SOCKS port $($script:SOCKS_PORT)) not running - starting it..." -ForegroundColor Yellow
            tunnel-start
            if (-not (Test-Port -Port $script:SOCKS_PORT)) {
                Write-Host "[Err] SSH tunnel could not be started - Chrome not launched. Run 'proxy-status -fix' to diagnose." -ForegroundColor Red
                return
            }
        } else {
            Write-Host "[OK]  SSH tunnel already running" -ForegroundColor DarkGreen
        }
        $port = $script:SOCKS_PORT
        $name = Get-ActiveNodeName
        $label = "$(if ($name) { $name } else { $script:SSH_HOST }) (main tunnel)"
    }

    if ((Test-RecoverySharedProxy) -and -not (Test-RecoverySharedSocks $port)) {
        Write-Host "[Err] Shared SOCKS proxy :$port is unavailable. Ask its owner to start this endpoint." -ForegroundColor Red
        return
    }
    $socks = "socks5://127.0.0.1:$port"
    $pdir  = Get-ChromeProfileDir $script:CHROME_BASE $name
    if ($profileName) { $label += ", profile '$profileName'" }
    if ($check) {
        $ip = Get-ProxyExitInfo $port ip; if (-not $ip) { $ip = 'the proxy IP' }
        $tz = Get-ProxyExitInfo $port timezone
        Write-Host "[Check] Opening leak tests. What a pass looks like:" -ForegroundColor Cyan
        Write-Host "        IP      : $ip - not your own"
        Write-Host "        WebRTC  : no public IP other than $ip, and no local (192.168.x / 10.x) address"
        Write-Host "        DNS     : servers near the proxy, not your ISP's"
        if ($tz) { Write-Host "        Time zone: Windows Chrome uses the Windows time zone; the proxy's is $tz" }
        $extra += @('https://browserleaks.com/ip', 'https://browserleaks.com/webrtc', 'https://browserleaks.com/dns', 'https://browserleaks.com/javascript')
    }
    if (Test-Path -LiteralPath ([IO.Path]::Combine($pdir, 'lockfile'))) {
        Write-Host "[Info] This Chrome was already open, so it keeps the settings it started with. Quit it (all its windows) and run chrome-proxy again to apply the current leak guards." -ForegroundColor Yellow
    }
    Write-Host "[Launch] Opening Chrome through $label - $socks, data dir $pdir" -ForegroundColor Cyan
    # DNS only through the tunnel, except the LAN names that bypass the proxy (NO_PROXY).
    $flags = @(Get-ChromeLeakFlags) + @("--proxy-bypass-list=$(Get-ChromeDirectRules bypass)")
    & $chrome --proxy-server="$socks" `
              --host-resolver-rules="$(Get-ChromeDirectRules resolver)" `
              --user-data-dir="$pdir" @pargs --no-first-run @flags @extra
}

# chrome-proxy -list [node]  - the Chrome profiles that exist in each node's data dir
function Show-ChromeProfiles {
    param([string]$node)
    Write-Host ""
    Write-Host "=== Chrome profiles per node (data dirs: $($script:CHROME_BASE)-<node>) ===" -ForegroundColor Cyan
    $found = $false
    foreach ($n in Get-ProxyNodes) {
        if ($Node -and $Node -ne $n.Name -and $Node -ne $n.Alias) { continue }
        $dir = "$($script:CHROME_BASE)-$($n.Name)"
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        $found = $true
        $open = if (Test-Path -LiteralPath (Join-Path $dir 'lockfile')) { '  (Chrome open)' } else { '' }
        Write-Host ""
        Write-Host "  $($n.Name) ($($n.Alias))$open" -ForegroundColor Green
        $info = $null
        try { $info = (Get-Content -LiteralPath (Join-Path $dir 'Local State') -Raw -ErrorAction Stop | ConvertFrom-Json).profile.info_cache } catch {}
        $profs = @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue |
                   Where-Object { (Test-Path -LiteralPath (Join-Path $_.FullName 'Preferences')) -and $_.Name -notin @('System Profile', 'Guest Profile') } |
                   Sort-Object Name)
        if ($profs.Count -eq 0) { Write-Host "      (no profile yet - opens as 'Default')" -ForegroundColor DarkGray; continue }
        foreach ($p in $profs) {
            $disp = if ($info -and $info.($p.Name)) { "`"$($info.($p.Name).name)`"" } else { '' }
            Write-Host ("      {0,-20} {1}" -f $p.Name, $disp)
        }
    }
    if (-not $found) {
        Write-Host ""
        Write-Host "  (none yet$(if ($Node) { " for '$Node'" }))" -ForegroundColor DarkGray
    }
    Write-Host ""
    Write-Host "  chrome-proxy <node> -profile <name>   open one (a new name creates it; 'Default' is the first)" -ForegroundColor DarkGray
    Write-Host "  Profiles added from Chrome's own profile menu show up here too (e.g. 'Profile 1')." -ForegroundColor DarkGray
    Write-Host ""
}

# ============================================================
# cc-install - check / install / update Node.js, Claude Code and Codex
# ============================================================
# Downloads go through the proxy (it's started first), so this works on a
# blocked network too. Nothing is changed without asking (unless -y).

$script:TOOLS_MIN_NODE_FALLBACK = 22   # used when the npm registry can't be asked

# Path of a program ('' if missing). npm / claude / codex are .cmd shims on
# Windows - calling those avoids execution-policy trouble with their .ps1 twins.
function _tool-exe { param([string]$Name)
    foreach ($n in @("$Name.cmd", "$Name.exe", $Name)) {
        $c = Get-Command $n -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($c) { return $c.Source }
    }
    return ''
}

# Run a program. Default: return its stdout as text. -Show: let it print (installs).
# $global:LASTEXITCODE is set either way (127 when the program is missing).
function _tool-run { param([string]$Name, [string[]]$ArgList, [switch]$Show)
    $exe = _tool-exe $Name
    if (-not $exe) { $global:LASTEXITCODE = 127; return '' }
    if ($Show) { & $exe @ArgList | Out-Host; return '' }
    return ((& $exe @ArgList 2>$null) | Out-String).Trim()
}

# Web request through the proxy when it's up (Windows PowerShell ignores HTTPS_PROXY).
function _tools-web { param([string]$Uri, [string]$OutFile)
    $ProgressPreference = 'SilentlyContinue'   # see _fetch-file
    $p = @{ UseBasicParsing = $true; Uri = $Uri; TimeoutSec = 20; ErrorAction = 'Stop' }
    if ($env:HTTPS_PROXY) { $p.Proxy = $env:HTTPS_PROXY }
    if ($OutFile) { $p.OutFile = $OutFile; $p.TimeoutSec = 900 }
    Invoke-WebRequest @p
}

function _tools-ask { param([string]$Question)
    if ($script:TOOLS_CHECK) { return $false }
    if ($script:TOOLS_YES) { return $true }
    $r = "$(Read-Host "$Question [Y/n]")".Trim()
    return (-not $r -or $r -match '^(y|yes)$')
}
function _tools-skip { param([string]$Why) if (-not $script:TOOLS_CHECK) { Write-Host "      Skipped$(if ($Why) { " - $Why" })" -ForegroundColor DarkGray } }

function _tools-semver { param([string]$Text) if ("$Text" -match '(\d+\.\d+\.\d+)') { return $Matches[1] } return '' }
function _tools-older { param([string]$A, [string]$B)   # true when version A < B
    if (-not $A -or -not $B) { return $false }
    try { return ([version]$A -lt [version]$B) } catch { return $false }
}

# Add PATH entries that installers just wrote (Machine / User) to this window.
function _tools-refresh-path {
    $parts = @($env:Path -split ';') +
             @([Environment]::GetEnvironmentVariable('Path', 'Machine') -split ';') +
             @([Environment]::GetEnvironmentVariable('Path', 'User') -split ';')
    $env:Path = (@($parts | Where-Object { $_ } | Select-Object -Unique)) -join ';'
}

# The Node.js major version Claude Code (and Codex) need, from their npm metadata.
function _tools-min-node {
    $best = 0
    foreach ($pkg in '@anthropic-ai/claude-code', '@openai/codex') {
        try {
            $j = (_tools-web "https://registry.npmjs.org/$pkg/latest").Content | ConvertFrom-Json
            if ("$($j.engines.node)" -match '(\d+)' -and [int]$Matches[1] -gt $best) { $best = [int]$Matches[1] }
        } catch {}
    }
    if ($best -le 0) { $best = $script:TOOLS_MIN_NODE_FALLBACK }
    return $best
}

# Newest Node.js LTS, e.g. v24.8.0 ('' if nodejs.org can't be reached).
function _tools-node-lts {
    try {
        # (parentheses: Windows PowerShell 5.1 pipes a JSON array as ONE object otherwise)
        $releases = ((_tools-web 'https://nodejs.org/dist/index.json').Content | ConvertFrom-Json)
        foreach ($r in $releases) { if ($r.lts) { return "$($r.version)" } }
    } catch {}
    return ''
}

function _tools-node-major {
    $v = _tool-run node @('--version')
    if ($v -match '^v?(\d+)') { return @{ Version = $v; Major = [int]$Matches[1] } }
    return @{ Version = ''; Major = 0 }
}

# Install / upgrade Node.js to the current LTS: winget first, the official MSI otherwise.
function _tools-install-node { param([int]$Min)
    if (_tool-exe winget) {
        Write-Host "[Tools] winget: Node.js LTS (Windows may ask for permission)..." -ForegroundColor Cyan
        $common = @('--id', 'OpenJS.NodeJS.LTS', '-e', '--accept-source-agreements', '--accept-package-agreements', '--silent')
        $null = _tool-run winget (@('install') + $common) -Show
        if ($LASTEXITCODE -ne 0) { $null = _tool-run winget (@('upgrade') + $common) -Show }
        _tools-refresh-path
        if ((_tools-node-major).Major -ge $Min) { return $true }
        Write-Host "[Warn] winget didn't get Node.js $Min+ in place - trying the official installer instead." -ForegroundColor Yellow
    }
    $ver = _tools-node-lts
    if (-not $ver) { Write-Host "[Err] Can't reach nodejs.org to find the LTS version." -ForegroundColor Red; return $false }
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
    $msi = Join-Path ([System.IO.Path]::GetTempPath()) "node-$ver-$arch.msi"
    Write-Host "[Tools] Downloading the official Node.js $ver installer..." -ForegroundColor Cyan
    try { _tools-web "https://nodejs.org/dist/$ver/node-$ver-$arch.msi" $msi | Out-Null }
    catch { Write-Host "[Err] Download failed: $($_.Exception.Message)" -ForegroundColor Red; return $false }
    Write-Host "[Tools] Running it (Windows will ask for permission)..." -ForegroundColor Cyan
    try {
        $p = Start-Process msiexec.exe -ArgumentList @('/i', "`"$msi`"", '/passive', '/norestart') -Verb RunAs -Wait -PassThru -ErrorAction Stop
    } catch {
        Write-Host "[Err] The installer didn't run: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    } finally {
        Remove-Item $msi -Force -ErrorAction SilentlyContinue
    }
    _tools-refresh-path
    return ($p.ExitCode -in 0, 3010)
}

function _tools-node { param([int]$Min)
    $n = _tools-node-major
    if ($n.Major -ge $Min) { Write-Host "[OK]  Node.js $($n.Version) (needs $Min or newer)" -ForegroundColor Green; return $true }
    if (-not $n.Version) {
        Write-Host "[..]  Node.js is not installed (Claude Code needs version $Min or newer)"
        if (-not (_tools-ask "Install Node.js LTS now?")) { _tools-skip "Claude Code and Codex can't be installed without it."; return $false }
    } else {
        Write-Host "[..]  Node.js $($n.Version) is too old (Claude Code needs $Min or newer)"
        if (-not (_tools-ask "Upgrade Node.js to the current LTS now?")) { _tools-skip; return $false }
    }
    if (-not (_tools-install-node $Min)) { Write-Host "[Err] Node.js installation failed (see above)." -ForegroundColor Red; return $false }
    $n = _tools-node-major
    if ($n.Major -ge $Min) { Write-Host "[OK]  Node.js $($n.Version) installed" -ForegroundColor Green; return $true }
    Write-Host "[Err] 'node' is still $(if ($n.Version) { $n.Version } else { 'missing' }) in this window - open a new PowerShell window and run cc-install again." -ForegroundColor Red
    return $false
}

function _tools-pkg { param([string]$Label, [string]$Bin, [string]$Pkg, [string]$Hint, [string]$Via)
    $latest = _tool-run npm @('view', $Pkg, 'version')
    if ($LASTEXITCODE -ne 0) { $latest = '' }
    $latest = _tools-semver $latest
    if (_tool-exe $Bin) {
        $cur = _tools-semver (_tool-run $Bin @('--version'))
        if (-not $latest) {
            Write-Host "[OK]  $Label $(if ($cur) { $cur } else { '(version unknown)' }) installed (npm registry not reachable - can't check for updates)" -ForegroundColor Green
            return $true
        }
        if (-not (_tools-older $cur $latest)) {
            Write-Host "[OK]  $Label $(if ($cur) { $cur } else { '?' }) (latest: $latest)" -ForegroundColor Green
            return $true
        }
        $null = _tool-run npm @('ls', '-g', $Pkg, '--depth=0')
        if ($LASTEXITCODE -ne 0) {
            Write-Host "[..]  $Label $cur is older than $latest, but wasn't installed with npm - update it with: $Hint"
            return $true
        }
        Write-Host "[..]  $Label $cur is out of date (latest: $latest)"
        if (-not (_tools-ask "Update $Label to $latest now?")) { _tools-skip; return $true }
    } else {
        if (-not $latest) {
            Write-Host "[Err] $Label is not installed and the npm registry can't be reached (is the proxy up? try 'proxy-up')." -ForegroundColor Red
            return $false
        }
        Write-Host "[..]  $Label is not installed (latest: $latest)"
        if (-not (_tools-ask "Install $Label now?")) { _tools-skip; return $true }
    }
    Write-Host "[Tools] npm install -g $Pkg@latest" -ForegroundColor Cyan
    $null = _tool-run npm @('install', '-g', "$Pkg@latest") -Show
    if ($LASTEXITCODE -ne 0) { Write-Host "[Err] npm install failed (see above)." -ForegroundColor Red; return $false }
    _tools-refresh-path
    $cur = _tools-semver (_tool-run $Bin @('--version'))
    if ($cur) { Write-Host "[OK]  $Label $cur ready - run it through the proxy with '$Via'" -ForegroundColor Green }
    else { Write-Host "[Warn] $Label installed, but '$Bin' isn't found in this window yet - open a new PowerShell window." -ForegroundColor Yellow }
    return $true
}

function cc-install {
    # cc-install [node] [claude] [codex] [-check] [-y] [-noproxy]  (bash spellings work too)
    $script:TOOLS_YES = $false; $script:TOOLS_CHECK = $false
    $useProxy = $true; $want = @()
    foreach ($a in $args) {
        switch -Regex ("$a") {
            '^-{1,2}(y|yes)$'        { $script:TOOLS_YES = $true }
            '^-{1,2}(n|check)$'      { $script:TOOLS_CHECK = $true }
            '^-{1,2}no-?proxy$'      { $useProxy = $false }
            '^(node|claude|codex)$'  { $want += "$a".ToLower() }
            '^-{1,2}(h|help)$'       {
                Write-Host "usage: cc-install [node] [claude] [codex] [-check] [-y] [-noproxy]"
                Write-Host "  checks Node.js, Claude Code and Codex; installs / updates what's missing or old (asks first)"
                return
            }
            default { Write-Host "[Err] Unknown argument '$a' - see: cc-install -help" -ForegroundColor Red; return }
        }
    }
    if (-not $want) { $want = @('node', 'claude', 'codex') }

    Write-Host ""
    Write-Host "=== Node.js / Claude Code / Codex$(if ($script:TOOLS_CHECK) { ' (check only)' }) ===" -ForegroundColor Cyan
    if ($useProxy -and -not $env:HTTPS_PROXY) {
        Write-Host "[Tools] Starting the proxy first, so downloads go through your VM..." -ForegroundColor Cyan
        $up = $false
        try { $up = [bool](proxy-up -noverify 6>$null | Select-Object -Last 1) } catch {}
        if ($up) { Write-Host "[OK]  Proxy is up" -ForegroundColor Green }
        else { Write-Host "[Warn] Proxy didn't start - trying the internet directly ('proxy-status -fix' explains why)" -ForegroundColor Yellow }
    }
    $min = _tools-min-node
    $nodeOk = $true
    if ($want -contains 'node') { $nodeOk = _tools-node $min }
    if ($nodeOk -and -not (_tool-exe npm)) {
        Write-Host "[Err] npm is missing - it comes with Node.js; reinstall Node.js (cc-install node)." -ForegroundColor Red
        $nodeOk = $false
    }
    if ($nodeOk) {
        if ($want -contains 'claude') { $null = _tools-pkg 'Claude Code' 'claude' '@anthropic-ai/claude-code' 'claude update' 'cc' }
        if ($want -contains 'codex')  { $null = _tools-pkg 'Codex' 'codex' '@openai/codex' 'your package manager' 'cx' }
    } elseif ($want -contains 'claude' -or $want -contains 'codex') {
        Write-Host "[..]  Claude Code / Codex skipped - they need Node.js $min or newer first."
    }
    Write-Host ""
    if ($script:TOOLS_CHECK) { Write-Host "Check only - nothing was changed. Run 'cc-install' to install / update." -ForegroundColor DarkGray }
}

# ============================================================
# Help / command list
# ============================================================

# Older names keep working for now; each says what replaced it.
function Write-ProxyRenamed { param([string]$Old,[string]$New) Write-Host "[Renamed] '$Old' is now '$New'; the old name still works for now." -ForegroundColor Yellow }
function cc-safe          { Write-ProxyRenamed cc-safe 'cc -safe'; cc -safe @args }
function cx-safe          { Write-ProxyRenamed cx-safe 'cx -safe'; cx -safe @args }
function cx-stop          { Write-ProxyRenamed cx-stop 'cc-stop'; cc-stop @args }
function proxy-doctor     { Write-ProxyRenamed proxy-doctor 'proxy-status -fix'; Invoke-ProxyDoctor @args }
function proxy-node       { Write-ProxyRenamed proxy-node 'proxy-nodes use <node>'; Set-ProxyDefaultNode @args }
function chrome-profiles  { Write-ProxyRenamed chrome-profiles 'chrome-proxy -list'; Show-ChromeProfiles @args }
function proxy-killswitch { Write-ProxyRenamed proxy-killswitch 'proxy-config killswitch'; Set-ProxyKillswitch @args }

function cc-help {
    param([string]$topic)
    $mainDir=Join-Path (Get-RecoveryRoot) 'main'
    $tunnel=if (Test-RecoverySharedProxy) { 'shared (served by another account)' }
        elseif (Test-RecoveryOwner $mainDir) { 'running' } else { 'not running (cc starts it)' }
    $node=Get-ActiveNodeName
    $mode=if ($script:PROXY_MODE) { $script:PROXY_MODE } else { 'managed' }
    Write-Host ""
    Write-Host "=== claude-proxy v$($script:PROFILE_VERSION): Claude / Codex through your SSH tunnel ===" -ForegroundColor Cyan
    Write-Host ("  Mode: {0} | default node: {1}{2} | HTTP :{3}  SOCKS :{4} | tunnel: {5}" -f $mode,$(if ($node) { "$node / " } else { '' }),$script:SSH_HOST,$script:HTTP_PORT,$script:SOCKS_PORT,$tunnel)
    Write-Host @'

  EVERYDAY
    cc                    Claude through the tunnel (starts the tunnel if needed)
    cx                    Codex, the same way
      -Safe                 keep the app's permission/approval prompts
      -Node sg              use node 'sg' in THIS window only (others keep theirs)
      -c / -r ...           anything else goes straight to claude / codex
    cc-stop [node]        stop the tunnel (or one node); refuses while sessions use it (-Force)

  SOMETHING WRONG?
    proxy-status          what is running, on which ports
    proxy-status -fix     check every part and print the exact fix
    proxy-restart [-node sg]  fresh tunnel; running Claude/Codex reconnect on their own
    cc-manual [node]      print plain ssh + claude/codex commands to run by hand

  NODES, CHROME, SETTINGS
    proxy-nodes           list nodes (-refresh: update the list; use sg: make sg the default)
    chrome-proxy [node]   Chrome through a node, own profile (-profile NAME, -list, -check)
    proxy-config          settings and ports (edit | set KEY VALUE | use-active | killswitch)

  Examples:  cc -c            continue the last Claude session
             cc -node sg      window 2 on Singapore while window 1 stays on the default
             cx -safe         Codex with approval prompts
'@
    if ($Topic -ne 'all') { Write-Host "`n  More (maintenance, low-level steps, renamed commands): cc-help all`n" -ForegroundColor DarkGray; return }
    Write-Host @'

  MAINTENANCE
    proxy-update          update this profile; your settings are kept (-Version X.Y.Z: a given release)
    cc-install [-check]   install / update Node.js, Claude Code and Codex
    proxy-shortcut        desktop shortcut that opens a window with cc/cx ready
    proxy-nodes -from jpvpn   fetch the node list privately over SSH

  LOW-LEVEL STEPS (cc / cc-stop already do these; useful in scripts)
    proxy-up [-node sg]   tunnel + proxy env in this window, without launching an app
    tunnel-start [-node sg]   start only the SSH tunnel    tunnel-stop [-node sg]  stop it
    proxy-on / proxy-off  set / clear proxy env vars in this window

  TESTING NOTIFICATIONS
    proxy-notify test     show a desktop test alert
    proxy-test prolonged -fast   preview outage warnings (no live changes)

  RENAMED (old names still work for now and print the new one)
    cc-safe, cx-safe   -> cc -safe, cx -safe        cx-stop          -> cc-stop
    proxy-doctor       -> proxy-status -fix          proxy-node sg    -> proxy-nodes use sg
    chrome-profiles    -> chrome-proxy -list         proxy-killswitch -> proxy-config killswitch

  OPTIONS (proxy-config set KEY VALUE)
    TERMINAL_NOTIFICATIONS quiet|verbose|off   quiet (default) hides brief outages
    DESKTOP_NOTIFICATIONS auto|verbose|off     auto (default) pops up only for long outages
    PROXY_MODE managed|shared   shared: use another account's tunnel on these ports

'@
}

# Print a manual, profile-free way to run everything: the exact ssh tunnel, a
# check, claude/codex with the proxy set, and Chrome. Nothing is started or
# changed. Each command is ONE line with no '#' or indent, so it copies cleanly;
# -Copy <block> puts one command on the clipboard instead.
function cc-manual {
    # Arguments by hand: [node] [-Copy|--copy <block>], in any order.
    $Node = ''; $Copy = ''; $list = @($args)
    for ($i = 0; $i -lt $list.Count; $i++) {
        $a = "$($list[$i])"
        if ($a -match '^-{1,2}copy$') { $i++; $Copy = "$($list[$i])"; if (-not $Copy) { $Copy = '?' } }
        elseif ($a -match '^-{1,2}copy[=:](.*)$') { $Copy = $Matches[1] }
        else { $Node = $a }
    }
    if ($Copy -and $Copy -notin 'tunnel','check','claude','codex','chrome') {
        Write-Host "usage: cc-manual [node] [-copy tunnel|check|claude|codex|chrome]" -ForegroundColor Yellow; return
    }
    $pinned=$script:HTTP_PORT
    if ($Node) {
        $ctx=Get-NodeContext $Node
        if (-not $ctx) { return }
        $label="node $Node"; $chromeName=$Node
    } else {
        $null=Use-RecoveryRecord
        $ctx=@{SSH_HOST=$script:SSH_HOST;SSH_USER=$script:SSH_USER;SSH_KEY=$script:SSH_KEY;SSH_PORT=$script:SSH_PORT
               HTTP_PORT=$script:HTTP_PORT;SOCKS_PORT=$script:SOCKS_PORT;REMOTE_PROXY_PORT=$script:REMOTE_PROXY_PORT} + (Get-RecoverySocksRoute)
        $label="default node ($($script:SSH_HOST))"; $chromeName=Get-ActiveNodeName
    }
    $http=$ctx.HTTP_PORT; $socks=$ctx.SOCKS_PORT; $url="http://127.0.0.1:$http"
    $dest=if ($ctx.SSH_USER) { "$($ctx.SSH_USER)@$($ctx.SSH_HOST)" } else { $ctx.SSH_HOST }
    $keyArgs=if ($ctx.SSH_KEY) { " -i `"$($ctx.SSH_KEY)`" -p $($ctx.SSH_PORT)" } else { '' }
    $claude=Get-Command claude -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    $codex=Get-Command codex -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    $claudeExe=if ($claude) { $claude.Source } else { 'claude' }
    $codexExe=if ($codex) { $codex.Source } else { 'codex' }
    $proxyEnv="`$env:HTTPS_PROXY='$url'; `$env:HTTP_PROXY='$url'; `$env:NO_PROXY='$($script:NO_PROXY_LIST)'"
    $claudeCmd="$proxyEnv; & `"$claudeExe`""
    if ($Node) {
        # Claude's settings.json pins the main port and wins over env, so a node needs --settings (a file: native-argument quoting is unreliable).
        $sf=Join-Path ([IO.Path]::GetTempPath()) "claude-$Node-settings.json"
        $json=@{ env=@{ HTTPS_PROXY=$url; HTTP_PROXY=$url; NO_PROXY=$script:NO_PROXY_LIST } } | ConvertTo-Json -Depth 4 -Compress
        $claudeCmd="$proxyEnv; Set-Content -LiteralPath `"$sf`" -Value '$json'; & `"$claudeExe`" --settings `"$sf`""
    }
    # Chrome as chrome-proxy starts it: this node's own data folder and the leak guards.
    $chromeExe=Find-ChromeExe; if (-not $chromeExe) { $chromeExe='C:\Program Files\Google\Chrome\Application\chrome.exe' }
    $pdir=if ($chromeName) { "$($script:CHROME_BASE)-$chromeName" } else { $script:CHROME_BASE }
    $chromeCmd="& `"$chromeExe`" --proxy-server=socks5://127.0.0.1:$socks --user-data-dir=`"$pdir`" --host-resolver-rules=`"$(Get-ChromeDirectRules resolver)`" --proxy-bypass-list=`"$(Get-ChromeDirectRules bypass)`" $((Get-ChromeLeakFlags) -join ' ') --no-first-run"
    $blocks=@()
    if (Test-RecoverySharedProxy) { $blocks += [pscustomobject]@{Name='tunnel';Title='Tunnel: shared mode - the account serving this proxy runs it. Nothing to start here.';Command=''} }
    else {
        $forwards=(Get-RecoverySshForwards $ctx) -join ' '
        $blocks += [pscustomobject]@{Name='tunnel';Title="1) Tunnel - run it in its own window and keep it open (Ctrl+C stops it). HTTP $http for Claude/Codex, SOCKS5 $socks for Chrome."
            Command="ssh -N -C $forwards -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o ConnectTimeout=15 -o ExitOnForwardFailure=yes -o StrictHostKeyChecking=accept-new$keyArgs $dest"}
    }
    $blocks += [pscustomobject]@{Name='check';Title='2) Check - prints a number such as 404 or 200 (000 means the tunnel is not up).';Command="curl.exe -sS -o NUL -w '%{http_code}' -x $url https://api.anthropic.com"}
    $blocks += [pscustomobject]@{Name='claude';Title='3) Claude - in another window. Add --dangerously-skip-permissions to skip the prompts, as cc does.';Command=$claudeCmd}
    $blocks += [pscustomobject]@{Name='codex';Title='4) Codex - in another window. Add --dangerously-bypass-approvals-and-sandbox to skip the prompts, as cx does.';Command="$proxyEnv; & `"$codexExe`""}
    $blocks += [pscustomobject]@{Name='chrome';Title='5) Chrome (optional) - a separate Chrome through the SOCKS5 proxy, with the leak guards of chrome-proxy.';Command=$chromeCmd}
    if ($Copy) {
        $b = $blocks | Where-Object Name -eq $Copy | Select-Object -First 1
        if (-not $b.Command) { Write-Host $b.Title; return }
        try { Set-Clipboard -Value $b.Command -ErrorAction Stop; Write-Host "[OK] Copied the $Copy command to the clipboard - paste it into PowerShell." -ForegroundColor Green }
        catch { Write-Host "[Info] The clipboard is not available here. The command:" -ForegroundColor Yellow; Write-Host $b.Command }
        return
    }
    Write-Host ""
    Write-Host "=== Manual fallback for $label ===" -ForegroundColor Cyan
    Write-Host "Nothing was run. Each command below is one line: copy it whole, or let cc-manual copy it:" -ForegroundColor DarkGray
    Write-Host "  cc-manual $(if ($Node) { "$Node " })-Copy tunnel   (also: check, claude, codex, chrome)" -ForegroundColor DarkGray
    foreach ($b in $blocks) {
        Write-Host ""
        Write-Host $b.Title -ForegroundColor Cyan
        if ($b.Command) { Write-Host $b.Command }
    }
    Write-Host ""
    if (Test-KillswitchOn) {
        Write-Host "Kill switch: Claude's settings.json is pinned to HTTP :$pinned, so without a tunnel Claude fails closed instead of going direct (proxy-config killswitch)." -ForegroundColor DarkGray
    } else { Write-Host "Kill switch is OFF: plain claude/codex without these variables go direct." -ForegroundColor DarkGray }
    Write-Host ""
}

# Internal entry is deliberately after definitions and before interactive initialization.
if ($PanelAction) {
    $ErrorActionPreference='Stop'
    Invoke-RecoveryPanelAction -Action $PanelAction -Slot $PanelSlot -OwnerId $PanelOwnerId -OwnerStarted $PanelOwnerStarted
    return
}
if ($RecoveryPanel) {
    $ErrorActionPreference='Stop'
    Show-RecoveryPanel
    return
}
if ($RecoveryWorker) {
    if (-not $RecoveryDescriptor) { throw 'Missing recovery descriptor' }
    Invoke-RecoveryWorker $RecoveryDescriptor
    return
}

# Existing installs also get the launcher the first time the updated profile loads.
if ($env:OS -eq 'Windows_NT' -and $PSCommandPath -eq $script:PROFILE_PATH) {
    try {
        $programs=[Environment]::GetFolderPath('Programs')
        if ($programs -and -not (Test-Path -LiteralPath (Join-Path $programs 'Claude Proxy.lnk'))) {
            $null=New-RecoveryPanelShortcut
        }
    } catch { }
}

# Kill switch: make sure Claude's settings point at the tunnel (also protects IDE
# launches that never run cc); silent when nothing changes. Then plain commands.
$null=Use-RecoveryRecord
try { $ksMsg = Confirm-KillswitchPin; if ($ksMsg) { Write-Host $ksMsg -ForegroundColor Yellow } } catch { }
Set-PlainCommands

# One line when a new window loads this profile. Silence it with BANNER = 0 in
# ~\.claude-proxy.conf.psd1.
if ($script:BANNER -eq 1 -and -not $script:RELOADING) {
    $bn = Get-ActiveNodeName
    Write-Host "claude-proxy v$($script:PROFILE_VERSION) ready (node: $(if ($bn) { "$bn / " })$($script:SSH_HOST)) - 'cc' launches Claude, 'cc-help' lists all commands" -ForegroundColor DarkGray
}
