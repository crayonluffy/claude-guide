param([switch]$Isolated)
$ErrorActionPreference='Stop'
if (-not $Isolated) {
    $scratch=Join-Path ([IO.Path]::GetTempPath()) ('proxy-gateways-'+[guid]::NewGuid())
    $null=[IO.Directory]::CreateDirectory($scratch)
    # Windows PowerShell 5.1 builds $HOME from HOMEDRIVE and HOMEPATH, not from USERPROFILE.
    $previous=@{USERPROFILE=$env:USERPROFILE;HOMEDRIVE=$env:HOMEDRIVE;HOMEPATH=$env:HOMEPATH}
    try {
        $env:USERPROFILE=$scratch
        $env:HOMEDRIVE=[IO.Path]::GetPathRoot($scratch).TrimEnd('\')
        $env:HOMEPATH=$scratch.Substring($env:HOMEDRIVE.Length)
        & powershell -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Isolated
        if ($LASTEXITCODE) { throw 'Gateway tests failed in the isolated profile.' }
    } finally {
        foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name,$previous[$name]) }
        if ((Split-Path -Parent $scratch) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and (Split-Path -Leaf $scratch) -like 'proxy-gateways-*') {
            Remove-Item -LiteralPath $scratch -Recurse -Force
        }
    }
    return
}
if ((Split-Path -Leaf $env:USERPROFILE) -notlike 'proxy-gateways-*') { throw 'Expected isolated USERPROFILE.' }
if ($HOME -ne $env:USERPROFILE) { Set-Variable -Name HOME -Value $env:USERPROFILE -Force -Scope Global }   # as tests/proxy-node-trust.ps1 does
$profileSource=Join-Path $PSScriptRoot '../scripts/claude-proxy.ps1'
$tokens=$null; $errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($profileSource,[ref]$tokens,[ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
$inFunctions=$false
foreach ($statement in $ast.EndBlock.Statements) {
    if ($statement -is [Management.Automation.Language.FunctionDefinitionAst]) { $inFunctions=$true }
    elseif ($inFunctions) { continue }
    Invoke-Expression $statement.Extent.Text
}
function Assert($Condition,[string]$Message) { if (-not $Condition) { throw "FAIL: $Message" } }
function Assert-Throws([scriptblock]$Block,[string]$Pattern) {
    $reason=''
    try { & $Block | Out-Null } catch { $reason=$_.Exception.Message }
    Assert ($reason -match $Pattern) "Expected '$Pattern' rejection; got '$reason'."
}
function ssh { throw 'Unexpected network call during gateway tests' }
$sshDir=[IO.Directory]::CreateDirectory((Join-Path $HOME '.ssh')).FullName
$sshConfig=Join-Path $sshDir config
$sshText="Host relay`r`n    HostName relay.invalid`r`n    IdentityFile ~/.ssh/test-key`r`nHost plain`r`n    HostName plain.invalid`r`n"
[IO.File]::WriteAllText($sshConfig,$sshText)
$catText='{"nodes":[{"name":"base","alias":"relay","host":"relay.invalid","slot":1,"proxy_port":8888}]}'
[IO.File]::WriteAllText($script:NODES_CACHE,$catText)
$registry=Join-Path $HOME '.claude-proxy.gateways'
proxy-nodes gateway add route-a relay 13128 13129
Assert ([IO.File]::Exists($registry)) 'gateway add did not create its dedicated registry'
proxy-nodes gateway add route-b relay 13138 13139
$lines=[IO.File]::ReadAllLines($registry)
Assert ($lines[0] -ceq '# claude-proxy gateways v1' -and $lines -ccontains "route-a`trelay`t13128`t13129") 'registry header/TSV encoding'
$list=(proxy-nodes gateway list 6>&1 | Out-String)
Assert ($list -match 'route-a' -and $list -match 'route-b' -and $list -match '13139') 'gateway list omitted routes'
$first=Find-ProxyNode route-a; $second=Find-ProxyNode route-b
Assert ($first.Gateway -and $first.Alias -eq 'relay' -and $first.SocksMode -eq 'relay' -and $first.ProxyPort -eq 13128 -and $first.RemoteSocksPort -eq 13129) 'gateway normalization'
Assert ((Find-ProxyNode relay).Name -eq 'base') 'gateway shadowed the direct SSH alias'
$a=Get-NodeContext route-a; $b=Get-NodeContext route-b
Assert ($a.HTTP_PORT -eq 8280 -and $a.SOCKS_PORT -eq 1280 -and $b.HTTP_PORT -eq 8281 -and $b.SOCKS_PORT -eq 1281) 'separate stable local ports per route'
Assert ((Confirm-NodeAlias $first) -and [IO.File]::ReadAllText($sshConfig) -ceq $sshText -and [IO.File]::ReadAllText($script:NODES_CACHE) -ceq $catText) 'registration/provisioning changed SSH or catalogue'
foreach ($bad in @(
    @('main','relay',1,2),@('base','relay',1,2),@('plain','relay',1,2),@('route-a','relay',9,10),
    @('other','relay',13128,13129),@('unique','no-such-alias',1,2),@('bad name','relay',1,2),
    @('unique','-option',1,2),@('unique','relay',1,1),@('unique','relay',0,2),@('unique','relay',65536,2),@('unique','relay','1.2',2)
)) { Assert-Throws { proxy-nodes gateway add @bad } 'gateway|port|alias|node|route' }
Assert (([IO.File]::ReadAllLines($registry) -join '|') -ceq ($lines -join '|')) 'rejected registration changed registry'
foreach ($broken in @("bad relay 1 2","route-a`trelay`t1`t2","copy`trelay`t13128`t13129")) {
    [IO.File]::AppendAllText($registry,"$broken`n")
    Assert-Throws { Get-ProxyNodes } 'gateway'
    [IO.File]::WriteAllLines($registry,$lines)
}
proxy-nodes gateway remove route-a
Assert (-not (Find-ProxyNode route-a) -and (Get-NodeContext route-b).HTTP_PORT -eq 8281) 'remove disturbed another route or left removed route available'
proxy-nodes gateway add route-a relay 13128 13129
Assert ((Get-NodeContext route-a).HTTP_PORT -eq 8280) 're-registered route changed its ports'
'PASS: strict registry, shared aliases, separate stable ports and catalogue isolation'

# Exercise the SSH process boundary without opening a connection.
function Start-Process { param($FilePath,$ArgumentList,$PassThru,$WindowStyle,$RedirectStandardError,$ErrorAction)
    if ($FilePath -ne 'ssh') { throw "Unexpected process: $FilePath" }
    $script:sshArgv=@($ArgumentList)
    [pscustomobject]@{Id=42;Handle=1}
}
Use-NodeContext $a { $null=Start-RecoverySsh }
Assert (($script:sshArgv -join ' ') -match '-L (127\.0\.0\.1:)?8280:127\.0\.0\.1:13128 -L (127\.0\.0\.1:)?1280:127\.0\.0\.1:13129' -and $script:sshArgv -notcontains '-D' -and $script:sshArgv[-1] -eq 'relay') 'gateway worker did not request both local forwards'
$direct=Get-NodeContext base
Use-NodeContext $direct { $null=Start-RecoverySsh }
Assert (($script:sshArgv -join ' ') -match '-L 8181:127\.0\.0\.1:8888 -D 1181') 'direct worker forwarding changed'
Assert ($script:SSH_SOCKS_MODE -eq 'dynamic' -and $script:REMOTE_SOCKS_PORT -eq 0) 'scope leaked gateway settings'
$manual=(cc-manual route-a 6>&1 | Out-String -Width 2048)
Assert ($manual -match '1280:127\.0\.0\.1:13129' -and $manual -notmatch ' -D ') 'manual instructions select dynamic forwarding'
$dir=Get-RecoveryIdentity node-route-a
function Test-RecoveryOwner { param($Identity) [IO.File]::Exists((Join-Path $Identity 'owner.up')) }
[IO.File]::WriteAllText((Join-Path $dir 'owner.up'),'')
Write-RecoveryStatus $dir descriptor $a
$ctx=Get-NodeContext route-a
Assert ($ctx.SSH_SOCKS_MODE -eq 'relay' -and $ctx.REMOTE_SOCKS_PORT -eq 13129) 'running node context lost remote SOCKS port'
Assert-Throws { proxy-nodes gateway remove route-a } 'active'
$null=Use-RecoveryRecord $dir
Assert ((Get-ActiveNodeName) -eq 'route-a' -and $script:REMOTE_SOCKS_PORT -eq 13129) 'same-alias descriptor identity'
$legacy=$direct.Clone(); $legacy.Remove('SSH_SOCKS_MODE'); $legacy.Remove('REMOTE_SOCKS_PORT')
Write-RecoveryStatus $dir descriptor $legacy
$null=Use-RecoveryRecord $dir
Assert ($script:SSH_SOCKS_MODE -eq 'dynamic' -and $script:REMOTE_SOCKS_PORT -eq 0) 'legacy descriptors inherited relay settings'
foreach ($change in @(@{SSH_SOCKS_MODE='invalid'},@{REMOTE_SOCKS_PORT=13128},@{REMOTE_SOCKS_PORT=''},@{REMOTE_PROXY_PORT=0},@{SSH_HOST=''})) {
    $bad=$a.Clone()
    foreach ($key in $change.Keys) { $bad[$key]=$change[$key] }
    Write-RecoveryStatus $dir descriptor $bad
    Assert-Throws { Use-RecoveryRecord $dir } 'mode|port|alias|host|relay'
    Assert-Throws { Get-NodeContext route-a } 'mode|port|alias|host|relay'
}
$bad=$a.Clone(); $bad.Remove('SSH_SOCKS_MODE')
Write-RecoveryStatus $dir descriptor $bad
Assert-Throws { Use-RecoveryRecord $dir } 'mode|port|relay'
Write-RecoveryStatus $dir descriptor $a

function Get-NetTCPConnection { param($LocalPort,$OwningProcess,$State,$ErrorAction)
    if ($LocalPort) { [pscustomobject]@{LocalPort=$LocalPort;OwningProcess=42} }
    else { [pscustomobject]@{LocalPort=1280}; [pscustomobject]@{LocalPort=8280} }
}
function Get-Process { param($Id,$ErrorAction) [pscustomobject]@{ProcessName='ssh';Id=42} }
function Get-CimInstance { param($ClassName,$Filter,$ErrorAction) [pscustomobject]@{CommandLine=$script:processLine} }
Use-NodeContext $a {
    $null=Start-RecoverySsh
    $script:processLine='ssh '+($script:sshArgv -join ' ')
    Assert ((Get-TunnelHealth).Status -eq 'ok') 'correct relay owner not recognized'
    foreach ($wrong in @($script:processLine.Replace('13129','13139'),$script:processLine.Replace('13128','13138'),$script:processLine.Replace(' relay',' elsewhere'),$script:processLine.Replace('1280:127.0.0.1:13129','1280:127.0.0.1:131290'))) {
        $script:processLine=$wrong
        Assert ((Get-TunnelHealth).Status -eq 'foreign') 'accepted a distinct SSH route as the relay owner'
    }
}
'PASS: SSH forwards, manual commands, descriptor adoption and process ownership'

& {
    function Get-TunnelHealth { @{Status='down'} }
    function Get-LoopbackListener { param($Port) }
    function Get-RecoveryOwnedDirs { param([switch]$All) }
    function Get-NetTCPConnection { param($LocalPort,$State,$ErrorAction) }
    proxy-nodes use base 6>$null | Out-Null
    proxy-nodes use route-b 6>$null | Out-Null
    $saved=Get-ProxySavedConfig
    Assert ($saved.SSH_HOST -eq 'relay' -and $saved.SSH_SOCKS_MODE -eq 'relay' -and $saved.REMOTE_PROXY_PORT -eq 13138 -and $saved.REMOTE_SOCKS_PORT -eq 13139) 'same-alias default switch failed to save both gateway ports'
    Assert-Throws { proxy-nodes gateway remove route-b } 'default'
    proxy-nodes use route-a 6>$null | Out-Null
    Assert ((Get-ActiveNodeName) -eq 'route-a' -and (Get-ProxySavedConfig).REMOTE_SOCKS_PORT -eq 13129) 'default route-to-route switch'
    proxy-nodes use base 6>$null | Out-Null
    Assert ((Get-ActiveNodeName) -eq 'base' -and $script:SSH_SOCKS_MODE -eq 'dynamic' -and (Get-ProxySavedConfig).REMOTE_SOCKS_PORT -eq 0) 'switch back to direct retained relay mode'
    $saved=Get-ProxySavedConfig
    [IO.File]::WriteAllText($script:PROXY_CONF,"@{SSH_SOCKS_MODE='unknown'}")
    Assert-Throws { Get-ProxySavedConfig } 'SSH_SOCKS_MODE'
    [IO.File]::WriteAllText($script:PROXY_CONF,'@{NODE_PORTS=@{collision=@{HTTP_PORT=8282;SOCKS_PORT=9200}}}')
    Assert-Throws { proxy-nodes gateway add third relay 13200 13201 } 'conflict'
    Assert (-not (Find-ProxyNode third)) 'colliding local route published'
    [IO.File]::WriteAllText($script:PROXY_CONF,'@{}')
}
'PASS: same-alias default switches, saved-mode validation and planned port collisions'

& {
    $script:TUNNEL_WATCHDOG=0
    function Test-Port { param($Port) [bool]($script:manualStarted -and $Port -eq 8280) }
    function Get-NetTCPConnection { param($LocalPort,$State,$ErrorAction) }
    function Use-RecoveryRecord { $false }
    function Get-TunnelHealth { @{Status='down'} }
    function Start-Process { param($FilePath,$ArgumentList,[switch]$PassThru,$WindowStyle,$ErrorAction)
        $script:sshArgv=@($ArgumentList); $script:manualStarted=$true; [pscustomobject]@{Id=42}
    }
    Use-NodeContext $a { tunnel-start 3>$null 6>$null }
    Assert ($script:sshArgv -notcontains '-D' -and ($script:sshArgv -join ' ') -match '1280:127\.0\.0\.1:13129') 'watchdog-disabled launch used a different route'
}
& {
    function Test-Port { param($Port) $false }
    function Get-NetTCPConnection { param($LocalPort,$State,$ErrorAction) }
    function Resolve-RecoveryProfile { 'test-worker.ps1' }
    function Start-Process { param($FilePath,$ArgumentList,$PassThru,$WindowStyle)
        $descriptor=$ArgumentList[-1].Trim('"')
        [IO.File]::WriteAllText((Join-Path (Split-Path $descriptor) 'owner.up'),'')
        [pscustomobject]@{HasExited=$false}
    }
    function Stop-RecoveryOwner { param($Identity) [IO.File]::Delete((Join-Path $Identity 'owner.up')) }
    $script:TUNNEL_WATCHDOG=1
    [IO.File]::Delete((Join-Path $dir 'owner.up'))
    $null=Start-RecoveryOwner claude route-a
    $record=Get-RecoveryStatus $dir descriptor
    Assert ($record.REMOTE_SOCKS_PORT -eq 13129 -and $record.SSH_SOCKS_MODE -eq 'relay') 'owner descriptor omitted the relay during publication'
    Write-RecoveryStatus $dir owner @{ProcessId=77;Started='123'}
    $null=Invoke-RecoveryPanelAction reconnect node-route-a 77 '123'
    $record=Get-RecoveryStatus $dir descriptor
    Assert ($record.SSH_SOCKS_MODE -eq 'relay' -and $record.REMOTE_SOCKS_PORT -eq 13129 -and $record.REMOTE_PROXY_PORT -eq 13128) 'tray reconnect did not round trip relay descriptor'
    $legacy=$direct.Clone(); $legacy.Remove('SSH_SOCKS_MODE'); $legacy.Remove('REMOTE_SOCKS_PORT')
    Write-RecoveryStatus $dir descriptor $legacy
    $null=Invoke-RecoveryPanelAction reconnect node-route-a 77 '123'
    $record=Get-RecoveryStatus $dir descriptor
    Assert ($record.SSH_SOCKS_MODE -eq 'dynamic' -and $record.REMOTE_SOCKS_PORT -eq 0) 'tray reconnect inherited relay settings for legacy owner'
}
'PASS: watchdog-disabled SSH and tray restart with new and legacy descriptors'

& {
    Write-RecoveryStatus $dir descriptor $a
    function Get-NodeTunnels {}
    $status=Write-NodeStatusLines 6>&1 | Out-String
    Assert ($status -match '13128' -and $status -match '13129') 'node status omitted relayed endpoints'
    Use-NodeContext $a {
        function Get-TunnelHealth { @{Status='down'} }
        $listing=proxy-nodes 6>&1 | Out-String
        Assert ($listing -match '(?m)^\s*\* route-a\s' -and $listing -notmatch '(?m)^\s*\* (route-b|base)\s') 'node list marked other routes sharing the SSH host active'
    }
    function Get-NodesCatalogue { param($OutFile,[switch]$NoFallback)
        [IO.File]::WriteAllText($OutFile,'{"nodes":[{"name":"new","alias":"route-a","host":"other.invalid","slot":0}]}'); $true
    }
    Assert-Throws { proxy-nodes -refresh 6>$null } 'gateway'
    Assert ([IO.File]::ReadAllText($script:NODES_CACHE) -ceq $catText -and [IO.File]::ReadAllText($sshConfig) -ceq $sshText) 'refresh published a catalogue alias that shadows a registered route'
}
'PASS: gateway diagnostics and catalogue refresh collision protection'

& {
    $broken=$a.Clone(); $broken.Remove('HTTP_PORT')
    Write-RecoveryStatus $dir descriptor $broken
    Assert-Throws { Get-NodeContext route-a } 'port'
    Assert-Throws { Use-RecoveryRecord $dir } 'port'
    $descriptorPath=Join-Path $dir 'descriptor.json'
    function New-RecoveryDesktopContext { @{Backend='off';Reason='test'} }
    function Get-Process { param($Id,$ErrorAction) Microsoft.PowerShell.Management\Get-Process -Id $Id }
    [IO.File]::WriteAllText((Join-Path $dir 'stopped'),'stop')
    Assert-Throws { Invoke-RecoveryWorker $descriptorPath } 'port'
    Write-RecoveryStatus $dir descriptor $a
    Invoke-RecoveryWorker $descriptorPath
    Assert ($script:SSH_SOCKS_MODE -eq 'relay' -and $script:REMOTE_SOCKS_PORT -eq 13129) 'standalone worker discarded its descriptor route'
    Write-RecoveryStatus $dir descriptor $legacy
    Invoke-RecoveryWorker $descriptorPath
    Assert ($script:SSH_SOCKS_MODE -eq 'dynamic' -and $script:REMOTE_SOCKS_PORT -eq 0) 'standalone legacy worker inherited a relay route'
    [IO.File]::WriteAllText($sshConfig,"  Host primary second-alias # routes`r`n  HostName relay.invalid`r`n"+$sshText)
    proxy-nodes gateway add multihost second-alias 13000 13001
    Assert-Throws { proxy-nodes gateway add second-alias relay 15000 15001 } 'alias'
    proxy-nodes gateway remove multihost
}
'PASS: standalone worker descriptors and multi-alias SSH config'

& {
    Write-RecoveryStatus $dir descriptor $a
    function Start-RecoveryOwner { $dir }
    function Test-Port { $true }
    function Wait-ProxyTransport { throw 'Attempted a provider probe through an unowned relay' }
    $script:processLine='ssh -N -C -L 8280:127.0.0.1:8888 -D 1280 relay'
    Assert (-not (Start-NodeTunnelOwner route-a 6>$null)) 'Chrome would accept a direct SSH occupant of the gateway ports'
    Assert (-not (Invoke-NodeUp route-a 6>$null)) 'provider would accept a direct SSH occupant of the gateway ports'
}
'PASS: managed gateway clients reject a wrong-port owner before sending a probe'

& {
    # A gateway's forwards listen on 127.0.0.1 only: one listener, not the usual IPv4 + IPv6 pair.
    # The real cmdlet, not the stand-in from above: the fault was in counting its single result.
    function Get-NetTCPConnection { param($LocalPort,$State,$ErrorAction) NetTCPIP\Get-NetTCPConnection -LocalPort $LocalPort -State $State -ErrorAction SilentlyContinue }
    $listener=New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback),0
    $listener.Start()
    try {
        $port=$listener.LocalEndpoint.Port
        Assert (@(Get-NetTCPConnection -LocalPort $port -State Listen).Count -eq 1) 'the test listener is not a single loopback listener'
        Assert (Test-Port $port) 'a port with one IPv4 loopback listener is reported as free'
    } finally { $listener.Stop() }
    Assert (-not (Test-Port $port)) 'a closed port is reported as in use'
}
'PASS: a port with a single loopback listener counts as in use'
