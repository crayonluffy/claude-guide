# ============================================================
# Interactive setup wizard - Claude SSH tunnel proxy (Windows)
# ============================================================
# Run with:
#   irm https://raw.githubusercontent.com/crayonluffy/claude-guide/main/scripts/setup.ps1 | iex
# The node list (jp / jp2 / sg ...) is then fetched privately from your VM over SSH.
# Only if your company publishes its nodes in PUBLIC DNS instead, name its domain first:
#   $env:CLAUDE_PROXY_DOMAIN = 'example.com'; irm https://raw.githubusercontent.com/crayonluffy/claude-guide/main/scripts/setup.ps1 | iex
#
# First run: prompts for your VM details, installs and locks your SSH key,
# writes an ~/.ssh/config alias, installs the cc/cx profile, and tests the
# connection.
#
# Later runs: finds your existing settings (~\.claude-proxy.conf.psd1, or the
# Settings block of an older profile) and offers to just update the profile -
# nothing to type again.
#
# Prefer the paste-blocks in the guide if you'd rather not run a downloaded script.
# ============================================================

$ErrorActionPreference = 'Stop'
$repoRaw     = 'https://raw.githubusercontent.com/crayonluffy/claude-guide/main/scripts'
$confPath    = Join-Path $HOME '.claude-proxy.conf.psd1'
$profilePath = Join-Path $HOME '.claude-proxy.ps1'   # the profile code lives in HOME, not Documents
$domainArg   = "$env:CLAUDE_PROXY_DOMAIN"
if ($env:CLAUDE_PROXY_REPO_RAW) { $repoRaw = $env:CLAUDE_PROXY_REPO_RAW }

# Any unexpected error: say WHAT failed and WHERE, instead of dying with a bare
# one-line exception (the wizard runs via 'irm | iex', so users can't see a stack).
trap {
    Write-Host ""
    Write-Host "[FAIL] Setup stopped unexpectedly." -ForegroundColor Red
    Write-Host "       Windows said: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "       Where: $("$($_.InvocationInfo.PositionMessage)".Trim())" -ForegroundColor DarkGray
    Write-Host "       Fix the cause above and re-run the wizard - it is safe to run again." -ForegroundColor Yellow
    break
}

function Read-Required($prompt) {
    do { $v = (Read-Host $prompt).Trim() } while (-not $v)
    return $v
}
function Read-Default($prompt, $default) {
    $v = (Read-Host "$prompt [$default]").Trim()
    if ($v) { return $v } else { return $default }
}
function Confirm-Yes($prompt, [bool]$defaultYes = $true) {
    $hint = if ($defaultYes) { '[Y/n]' } else { '[y/N]' }
    $v = (Read-Host "$prompt $hint").Trim()
    if (-not $v) { return $defaultYes }
    return ($v -match '^(y|yes)$')
}

# Kill switch (profile 2.9+): stays on unless the user turned it off. Plain
# 'claude' / 'codex' through the proxy: asked on a full run (the saved answer is
# the default); a quick update only mentions it when it was never chosen.
function Set-WizardKillswitch([hashtable]$Conf, [bool]$Quick) {
    if (-not $Conf.ContainsKey('KILLSWITCH')) { $Conf['KILLSWITCH'] = 'on' }
    if ($Quick) {
        if (-not $Conf.ContainsKey('PLAIN_COMMANDS')) {
            Write-Host "[Info] New: plain 'claude' / 'codex' can start through the proxy too - proxy-config set PLAIN_COMMANDS auto" -ForegroundColor DarkGray
        }
        return
    }
    Write-Host ""
    Write-Host "Kill switch: Claude and Codex never go out directly - without the tunnel they cannot connect." -ForegroundColor Cyan
    if (Confirm-Yes "Make plain 'claude' and 'codex' start through the proxy too (recommended)?" ("$($Conf['PLAIN_COMMANDS'])" -ne 'off')) {
        $Conf['PLAIN_COMMANDS'] = 'auto'
    } else {
        $Conf['PLAIN_COMMANDS'] = 'off'
        Write-Host "[Info] Use cc / cx to start them through the proxy. Plain 'claude' still cannot go direct; plain 'codex' can." -ForegroundColor DarkGray
    }
}

# Read-Default that becomes Read-Required when there is no default to offer.
function Read-Smart($prompt, $default) {
    if ($default) { return Read-Default $prompt $default } else { return Read-Required $prompt }
}

Write-Host ""
Write-Host "=== Claude proxy setup wizard (Windows) ===" -ForegroundColor Cyan
Write-Host ""

# Fetch the profile now: the node lookup below reuses its functions. A failed
# download is reported (and stops the wizard) at step 6, as before.
$tmpProfile = Join-Path $env:TEMP 'claude-proxy.ps1'
$profileErr = $null
$raw = ''
try {
    # No progress bar: Windows PowerShell 5.1 can crash drawing it in some console windows.
    # From a release tag: the main branch can be CDN-cached for a few minutes after
    # a release. $env:CLAUDE_PROXY_INSTALL_VERSION picks one; a custom mirror is used as is.
    $profileUrl = "$repoRaw/claude-proxy.ps1"
    if ($repoRaw -match '^https://raw\.githubusercontent\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/main/scripts/*$') {
        $ghRepo = $Matches[1]; $tag = ''
        if ($env:CLAUDE_PROXY_INSTALL_VERSION) {
            $tag = "v$("$env:CLAUDE_PROXY_INSTALL_VERSION".TrimStart('v'))"
            if ($tag -notmatch '^v\d+\.\d+\.\d+$') { throw "CLAUDE_PROXY_INSTALL_VERSION '$env:CLAUDE_PROXY_INSTALL_VERSION' is not a version like 2.13.3" }
        } else {
            try { $tag = "$((Invoke-RestMethod -UseBasicParsing -TimeoutSec 20 "https://api.github.com/repos/$ghRepo/releases/latest").tag_name)" } catch { $tag = '' }
            if ($tag -notmatch '^v\d+\.\d+\.\d+$') {   # API down or rate-limited: the releases/latest page redirects to the tag
                try {
                    $req = [System.Net.HttpWebRequest]::Create("https://github.com/$ghRepo/releases/latest")
                    $req.AllowAutoRedirect = $false; $req.Timeout = 20000   # GET: HEAD can hang in .NET
                    $resp = $req.GetResponse(); try { if ("$($resp.Headers['Location'])" -match '/releases/tag/([^/?#]+)$') { $tag = $Matches[1] } } finally { $resp.Close() }
                } catch { $tag = '' }
            }
            if ($tag -notmatch '^v\d+\.\d+\.\d+$') { $tag = '' }
        }
        if ($tag) { $profileUrl = "https://raw.githubusercontent.com/$ghRepo/$tag/scripts/claude-proxy.ps1"; Write-Host "[Setup] Profile release: $tag" }
    }
    & { $ProgressPreference = 'SilentlyContinue'; Invoke-WebRequest -UseBasicParsing -Uri $profileUrl -OutFile $tmpProfile }
    $raw  = Get-Content $tmpProfile -Raw
    $errs = $null
    [System.Management.Automation.Language.Parser]::ParseInput($raw, [ref]$null, [ref]$errs) | Out-Null
    if ($errs.Count -gt 0 -or $raw -notmatch '(?m)^\$script:PROFILE_VERSION\s*=') { $profileErr = 'invalid' }
} catch {
    $profileErr = $_.Exception.Message
}

# Nodes a company publishes in DNS (TXT _claude-proxy.<domain>), sorted by slot. @() if none.
function Get-DomainNodes($domain) {
    if ($profileErr) { return @() }
    $json = & {
        $ErrorActionPreference = 'Continue'
        . $tmpProfile
        ConvertTo-NodesJsonFromDns $domain
    } 6>$null
    if (-not $json) { return @() }
    try { return @(($json | ConvertFrom-Json).nodes) } catch { return @() }
}

# Check the public-DNS domain ($env:CLAUDE_PROXY_DOMAIN, or the one saved before -
# never asked: the default is the private list from your VM). Returns
# @{ Domain; Node } - Node is the node the user picked as their main one (only when $pick is set).
function Select-Domain($current, [bool]$pick, $alias) {
    $d = if ($domainArg) { $domainArg } else { $current }
    $r = @{ Domain = $d; Node = $null }
    if (-not $d) { return $r }
    $nodes = Get-DomainNodes $d
    if ($nodes.Count -eq 0) {
        Write-Host "[Warn] No proxy nodes found at _claude-proxy.$d (DNS TXT)." -ForegroundColor Yellow
        if (-not (Confirm-Yes "Keep '$d' anyway (e.g. the records aren't published yet)?" $false)) { $r.Domain = '' }
        return $r
    }
    Write-Host "[OK] $d publishes these nodes:" -ForegroundColor Green
    foreach ($n in $nodes) { Write-Host ("       {0,-5} {1,-9} {2,-12} {3}" -f $n.name, $n.alias, $n.region, $n.host) }
    if (-not $pick) { return $r }
    # Default pick: the node behind the alias you already have, else the first one.
    $def = ($nodes | Where-Object { $_.alias -eq $alias } | Select-Object -First 1).name
    if (-not $def) { $def = $nodes[0].name }
    while (-not $r.Node) {
        $want = Read-Default "Your main node (the one cc / cx use)" $def
        $r.Node = $nodes | Where-Object { $_.name -eq $want -or $_.alias -eq $want } | Select-Object -First 1
        if (-not $r.Node) { Write-Host "  (not in the list above)" -ForegroundColor Yellow }
    }
    return $r
}

$downloads = Join-Path $HOME 'Downloads'
$sshDir    = Join-Path $HOME '.ssh'
New-Item -ItemType Directory -Force -Path $sshDir | Out-Null
$configPath = Join-Path $sshDir 'config'

# --- 0. Existing install? Pre-fill everything from it -----------------------
# Sources, in order of preference: ~\.claude-proxy.conf.psd1, the Settings block
# of an old-style profile, and the ~/.ssh/config alias itself.
$dAlias = 'jpvpn'; $dSshPort = '22'; $dProxyPort = '8888'; $dIp = ''; $dUser = ''; $dKey = ''; $dDomain = ''
$found = $null
$existingConf = @{}
if (Test-Path $confPath) {
    try {
        $existingConf = Import-PowerShellDataFile $confPath
        $found = $confPath
        if ($existingConf.SSH_HOST)          { $dAlias     = "$($existingConf.SSH_HOST)" }
        if ($existingConf.SSH_PORT)          { $dSshPort   = "$($existingConf.SSH_PORT)" }
        if ($existingConf.REMOTE_PROXY_PORT) { $dProxyPort = "$($existingConf.REMOTE_PROXY_PORT)" }
        if ($existingConf.PROXY_DOMAIN)      { $dDomain    = "$($existingConf.PROXY_DOMAIN)" }
    } catch { Write-Host "[Warn] Could not read $confPath - ignoring it." -ForegroundColor Yellow }
} elseif ((Test-Path $PROFILE) -and (Select-String -Path $PROFILE -Pattern '^\$script:SSH_HOST\s*=' -Quiet)) {
    $found = "$PROFILE (settings inside the old profile)"
    $old = Get-Content $PROFILE -Raw
    $m = [regex]::Match($old, '(?m)^\$script:SSH_HOST\s*=\s*"([^"]*)"');          if ($m.Success) { $dAlias     = $m.Groups[1].Value }
    $m = [regex]::Match($old, '(?m)^\$script:SSH_PORT\s*=\s*(\d+)');             if ($m.Success) { $dSshPort   = $m.Groups[1].Value }
    $m = [regex]::Match($old, '(?m)^\$script:REMOTE_PROXY_PORT\s*=\s*(\d+)');    if ($m.Success) { $dProxyPort = $m.Groups[1].Value }
}
$aliasExists = (Test-Path $configPath) -and
               (Select-String -Path $configPath -Pattern "^Host\s+$([regex]::Escape($dAlias))(\s|$)" -Quiet)
if ($aliasExists -and (Get-Command ssh -ErrorAction SilentlyContinue)) {
    # ssh -G resolves the alias exactly as ssh itself would.
    $g = @{}
    try { & ssh -G $dAlias 2>$null | ForEach-Object { $w = $_ -split '\s+', 2; if ($w.Count -eq 2 -and -not $g.ContainsKey($w[0])) { $g[$w[0]] = $w[1] } } } catch {}
    if ($g.hostname)     { $dIp = $g.hostname }
    if ($g.user)         { $dUser = $g.user }
    if ($g.port)         { $dSshPort = $g.port }
    if ($g.identityfile) { $dKey = $g.identityfile }
}

$quick = $false
if ($found) {
    Write-Host ""
    Write-Host "[Found] Existing setup: $found" -ForegroundColor Green
    Write-Host "        server alias '$dAlias' -> $(if ($dUser) { $dUser } else { '?' })@$(if ($dIp) { $dIp } else { '?' }) (ssh port $dSshPort), VM proxy port $dProxyPort" -ForegroundColor Green
    if ($dDomain) { Write-Host "        nodes from the DNS of: $dDomain" -ForegroundColor Green }
    if (Confirm-Yes "Keep these settings and only update the cc/cx profile?") { $quick = $true }
}

if ($quick) {
    $Alias = $dAlias; $SshPort = $dSshPort; $ProxyPort = $dProxyPort
    # Keep the saved domain unless $env:CLAUDE_PROXY_DOMAIN gives a new one.
    if ($domainArg) { $Domain = (Select-Domain $dDomain $false $dAlias).Domain }
    else { $Domain = $dDomain }
} else {

# --- 1. Collect VM details (defaults = whatever we found) ------------------
$sel = Select-Domain $dDomain $true $dAlias
$Domain = $sel.Domain
if ($sel.Node) {
    $dAlias = $sel.Node.alias; $dIp = $sel.Node.host
    $dSshPort = "$($sel.Node.ssh_port)"; $dProxyPort = "$($sel.Node.proxy_port)"
}
Write-Host ""
$ServerIp  = Read-Smart   "Server IP or hostname" $dIp
$SshUser   = Read-Smart   "SSH username" $dUser
$Alias     = Read-Default "SSH alias (the shortcut you'll type)" $dAlias
$SshPort   = Read-Default "SSH port" $dSshPort
$ProxyPort = Read-Default "VM proxy port (tinyproxy on the VM)" $dProxyPort

# --- 2. Find / choose the private key --------------------------------------

$key = Get-ChildItem -File $downloads -ErrorAction SilentlyContinue |
    Where-Object { $_.Extension -ne '.pub' -and $_.Length -lt 100KB } |
    Where-Object { (Get-Content $_.FullName -TotalCount 1 -ErrorAction SilentlyContinue) -match 'BEGIN .*PRIVATE KEY' } |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1

$keyPath = $null
if ($key) {
    Write-Host ""
    Write-Host "[Found] Newest private key in Downloads: $($key.FullName)" -ForegroundColor Green
    if (Confirm-Yes "Use this key?") { $keyPath = $key.FullName }
}
if (-not $keyPath -and $dKey -and (Test-Path -LiteralPath $dKey)) {
    Write-Host "[Found] Key already installed for '$dAlias': $dKey" -ForegroundColor Green
    if (Confirm-Yes "Keep using it?") { $keyPath = $dKey }
}
while (-not $keyPath -or -not (Test-Path -LiteralPath $keyPath)) {
    $keyPath = (Read-Host "Full path to your private key").Trim().Trim('"')
    if (-not (Test-Path -LiteralPath $keyPath)) { Write-Host "  (no file at: $keyPath)" -ForegroundColor Yellow }
}

# --- 3. Install + lock the key ---------------------------------------------
$keyName = [System.IO.Path]::GetFileName($keyPath)
$dest = Join-Path $sshDir $keyName
if ((Resolve-Path -LiteralPath $keyPath).Path -ne $dest) {
    # Never replace a different private key that already has this name
    # (e.g. your own id_ed25519): install this one next to it instead.
    $srcHash = (Get-FileHash -LiteralPath $keyPath).Hash
    $n = 0
    while ((Test-Path -LiteralPath $dest) -and (Get-FileHash -LiteralPath $dest).Hash -ne $srcHash) {
        $n++; $dest = Join-Path $sshDir ("$keyName-claude-proxy" + $(if ($n -gt 1) { $n } else { '' }))
    }
    if ($dest -ne (Join-Path $sshDir $keyName)) {
        Write-Host "[Info] ~\.ssh\$keyName is a different key - kept it. Installing yours as $dest" -ForegroundColor Yellow
    }
    if (-not (Test-Path -LiteralPath $dest)) { Copy-Item -LiteralPath $keyPath -Destination $dest }
}
# OpenSSH refuses keys that others can read - strip inheritance, grant only you.
# Grant by SID: a bare user name may not resolve for Microsoft-account, Entra ID
# or domain logins, and a failed grant after removing inheritance would leave a
# key that nobody - not even you - can read.
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
icacls $dest /grant:r "*${sid}:R" | Out-Null
$granted = ($LASTEXITCODE -eq 0)
if ($granted) {
    icacls $dest /inheritance:r           | Out-Null
    icacls $dest /remove "SYSTEM"         | Out-Null
    icacls $dest /remove "Administrators" | Out-Null
    Write-Host "[OK] Key installed and locked: $dest" -ForegroundColor Green
} else {
    Write-Host "[Warn] Could not restrict $dest to your account (icacls failed); its permissions were left unchanged." -ForegroundColor Yellow
    Write-Host "       If ssh says the key's permissions are too open, run: icacls `"$dest`" /inheritance:r /grant:r `"*${sid}:R`"" -ForegroundColor Yellow
}

# --- 4. Write the ~/.ssh/config alias --------------------------------------
$aliasExists = (Test-Path $configPath) -and
               (Select-String -Path $configPath -Pattern "^Host\s+$([regex]::Escape($Alias))(\s|$)" -Quiet)
$writeAlias = $true
if ($aliasExists) {
    if (Confirm-Yes "Alias '$Alias' already exists. Overwrite it?" $false) {
        # Drop the existing "Host <alias>" block (its Host line + indented body).
        $out = New-Object System.Collections.Generic.List[string]
        $skip = $false
        foreach ($ln in (Get-Content $configPath)) {
            if ($ln -match '^\s*Host\s+(.+)$') { $skip = (($matches[1] -split '\s+') -contains $Alias) }
            if (-not $skip) { $out.Add($ln) }
        }
        Set-Content -Path $configPath -Value $out -Encoding ascii
    } else {
        Write-Host "[Info] Keeping the existing '$Alias' alias." -ForegroundColor Yellow
        $writeAlias = $false
    }
}
if ($writeAlias) {
    $entry = "`nHost $Alias`n    HostName $ServerIp`n    User $SshUser`n"
    if ($SshPort -ne '22') { $entry += "    Port $SshPort`n" }
    $entry += "    IdentityFile `"$dest`"`n"
    Add-Content -Path $configPath -Value $entry -Encoding ascii
    Write-Host "[OK] SSH alias '$Alias' written - connect with: ssh $Alias" -ForegroundColor Green
}

} # end of the full (non-quick) path

# --- 5. Save the settings (~\.claude-proxy.conf.psd1) ------------------------
# The profile itself carries no personal settings anymore, so updating it
# (proxy-update, or re-running this wizard) never loses them.
$existingConf['SSH_HOST']          = $Alias
$existingConf['SSH_PORT']          = [int]$SshPort
$existingConf['REMOTE_PROXY_PORT'] = [int]$ProxyPort
$existingConf['PROXY_DOMAIN']      = "$Domain"
if ($Domain) { $existingConf['NODES_FROM'] = '' }      # one node-list source at a time
Set-WizardKillswitch $existingConf $quick
$confLines = @(
    '@{',
    '    # ~\.claude-proxy.conf.psd1 - YOUR settings for the cc/cx profile.',
    "    # 'proxy-update' replaces the profile but never touches this file.",
    "    # Remove a line to fall back to the profile's built-in default."
)
foreach ($k in ($existingConf.Keys | Sort-Object)) {
    $v = $existingConf[$k]
    if ($v -is [int]) { $confLines += "    $k = $v" } else { $confLines += "    $k = '$("$v" -replace "'", "''")'" }
}
$confLines += '}'
Set-Content -Path $confPath -Value $confLines -Encoding ascii
Write-Host "[OK] Settings saved: $confPath" -ForegroundColor Green

# --- 6. Install / update the cc profile ------------------------------------
# The profile code goes to ~\.claude-proxy.ps1 (your HOME - practically always
# writable). $PROFILE only gets ONE loader line. If Documents is locked
# (Defender Controlled folder access, OneDrive, company policy) or scripts are
# blocked by policy, a Desktop shortcut gives you a window with cc/cx anyway.
try {
    Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser -Force
} catch {
    Write-Host "[Warn] Could not set the execution policy (managed by group policy?)." -ForegroundColor Yellow
}
if ($profileErr -eq 'invalid') {
    Write-Host "[FAIL] The downloaded profile doesn't look valid - not installing it. Re-run the wizard later." -ForegroundColor Red
    return
} elseif ($profileErr) {
    Write-Host "[FAIL] Could not download the profile from GitHub." -ForegroundColor Red
    Write-Host "       Windows said: $profileErr" -ForegroundColor Red
    Write-Host "       Check your network / corporate proxy, then re-run the wizard." -ForegroundColor Yellow
    return
}
$newVer = [regex]::Match($raw, "(?m)^\`$script:PROFILE_VERSION\s*=\s*'([^']*)'").Groups[1].Value

$profileInstalled = $false
try {
    if ((Test-Path $profilePath) -and ((Get-Content $profilePath -Raw) -ne $raw)) {
        Copy-Item -LiteralPath $profilePath -Destination "$profilePath.bak" -Force
        Write-Host "[Info] Previous profile kept at $profilePath.bak" -ForegroundColor DarkGray
    }
    Copy-Item -LiteralPath $tmpProfile -Destination $profilePath -Force
    Unblock-File -Path $profilePath -ErrorAction SilentlyContinue
    Write-Host "[OK] Profile installed: $profilePath (v$newVer)" -ForegroundColor Green
    $profileInstalled = $true
} catch {
    Write-Host "[FAIL] Could not write $profilePath" -ForegroundColor Red
    Write-Host "       Windows said: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "       The downloaded profile is at $tmpProfile - copy it there by hand once access is fixed." -ForegroundColor Yellow
}

# Hook it into $PROFILE (one line). Loading the profile first gives us
# _ensure-loader and proxy-shortcut from the profile itself.
$needShortcut = $false
if ($profileInstalled) {
    . $profilePath
    if (Get-Command New-RecoveryPanelShortcut -ErrorAction SilentlyContinue) {
        try {
            $null=New-RecoveryPanelShortcut
            Write-Host '[OK] Open Claude Proxy from the Windows Start menu to manage your connections.' -ForegroundColor Green
        } catch {Write-Host "[Warn] Could not create the Claude Proxy Start menu shortcut: $($_.Exception.Message)" -ForegroundColor Yellow}
    }
    switch (_ensure-loader) {
        'ok'       { Write-Host "[OK] `$PROFILE already loads it" -ForegroundColor Green }
        'added'    { Write-Host "[OK] Added one loader line to `$PROFILE (your other profile content is untouched)" -ForegroundColor Green }
        'replaced' { Write-Host "[OK] `$PROFILE held the OLD full profile - replaced with the loader line (old copy: $PROFILE.bak)" -ForegroundColor Green }
        'locked'   {
            Write-Host "[Warn] Could not write to `$PROFILE ($PROFILE)." -ForegroundColor Yellow
            Write-Host "       Windows blocks PowerShell from editing your Documents folder - usually Defender's" -ForegroundColor Yellow
            Write-Host "       CONTROLLED FOLDER ACCESS (Windows Security > Virus & threat protection > Ransomware" -ForegroundColor Yellow
            Write-Host "       protection > 'Allow an app through Controlled folder access' > add powershell.exe)," -ForegroundColor Yellow
            Write-Host "       or OneDrive / company policy locking Documents. Nothing else is needed from Documents:" -ForegroundColor Yellow
            Write-Host "       the profile itself lives in $profilePath and updates there." -ForegroundColor Yellow
            $needShortcut = $true
        }
    }
    # Scripts blocked by policy? Then neither $PROFILE nor a dot-source will run in
    # new windows - the shortcut loads the profile with Invoke-Expression instead.
    $ep = Get-ExecutionPolicy
    if ($ep -in @('Restricted', 'AllSigned')) {
        Write-Host "[Warn] Execution policy is '$ep' (group policy) - new windows won't auto-load the profile." -ForegroundColor Yellow
        $needShortcut = $true
    }
    $shortcutOk = $false
    if ($needShortcut) {
        Write-Host "[Info] Creating a Desktop shortcut that opens PowerShell with cc/cx ready instead..." -ForegroundColor Cyan
        $shortcutOk = proxy-shortcut
    }

    # Node list (jp / jp2 / sg ...) + ssh aliases for the other nodes. Best effort,
    # done by the profile itself. First choice: privately from the VM just set up
    # (over SSH); if it doesn't serve a list (yet), this guide's (empty) list.
    # A saved source (-From / -Domain) is simply refreshed.
    Write-Host ""
    try {
        & {
            $ErrorActionPreference = 'Continue'
            if (-not $script:PROXY_DOMAIN -and -not $script:NODES_FROM) {
                proxy-nodes -from $Alias
                if ($script:NODES_FROM) { return }
                Write-Host "[Info] $Alias doesn't serve a node list (yet) - fine for now. Once your admin sets it up: proxy-nodes -from $Alias" -ForegroundColor DarkGray
            }
            proxy-nodes -refresh
        }
    } catch {
        Write-Host "[Info] Node catalogue not loaded (optional) - later: proxy-nodes -refresh" -ForegroundColor DarkGray
    }
}

# --- 7. Verify the connection ----------------------------------------------
Write-Host ""
Write-Host "[Check] Testing: ssh $Alias ..." -ForegroundColor Cyan
$sshOk = $false
try {
    & ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new $Alias exit
    $sshOk = ($LASTEXITCODE -eq 0)
} catch {
    Write-Host "[Warn] 'ssh' not found - install the OpenSSH client (Settings > Optional features)." -ForegroundColor Yellow
}
if ($sshOk) {
    Write-Host "[OK] SSH connection works." -ForegroundColor Green
} else {
    Write-Host "[Warn] Couldn't connect yet (passphrase, host key, or network)." -ForegroundColor Yellow
    Write-Host "       Try once manually:  ssh $Alias" -ForegroundColor Yellow
}

# --- 8. Node.js / Claude Code / Codex ------------------------------------------
# Done by the profile's cc-install (asks before changing anything; downloads go
# through the proxy).
if ($profileInstalled) {
    Write-Host ""
    if (Confirm-Yes "Check / install Node.js, Claude Code and Codex now (through the proxy)?") {
        try { & { $ErrorActionPreference = 'Continue'; cc-install } }
        catch { Write-Host "[Warn] cc-install stopped: $($_.Exception.Message) - run 'cc-install' again later." -ForegroundColor Yellow }
    } else {
        Write-Host "[Info] Skipped - run 'cc-install' any time to do it." -ForegroundColor DarkGray
    }
}

# --- 9. Next steps -----------------------------------------------------------
if (-not $profileInstalled) {
    Write-Host "[Warn] Profile NOT installed (see the [FAIL] above) - 'cc'/'cx' won't exist until you finish that step." -ForegroundColor Yellow
}
Write-Host ""
Write-Host "Done! The profile is loaded in this window - just run:" -ForegroundColor Cyan
Write-Host "    cc        (Claude)   or   cx        (Codex)" -ForegroundColor White
if ($needShortcut -and $shortcutOk) {
    Write-Host "(For new windows, double-click the 'Claude Proxy Shell' shortcut on your Desktop.)" -ForegroundColor DarkGray
} elseif ($needShortcut) {
    Write-Host "(For new windows, run:  Invoke-Expression (Get-Content -Raw '$profilePath')  - or fix the access issue above and re-run the wizard.)" -ForegroundColor DarkGray
} else {
    Write-Host "(New windows pick it up automatically.)" -ForegroundColor DarkGray
}
Write-Host "Later: 'cc-install' updates Node.js / Claude / Codex, 'proxy-update' updates this setup (settings kept)." -ForegroundColor DarkGray
Write-Host "       'proxy-config killswitch' shows how Claude and Codex are kept from going out directly." -ForegroundColor DarkGray
