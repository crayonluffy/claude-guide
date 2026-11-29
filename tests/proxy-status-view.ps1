$ErrorActionPreference='Stop'
if ($env:OS -ne 'Windows_NT' -or -not [Environment]::UserInteractive) {
 'SKIP: status panel requires interactive Windows'; exit 0
}
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../scripts/claude-proxy.ps1'),[ref]$tokens,[ref]$errors)
if ($errors.Count) {throw ($errors|Out-String)}
foreach ($f in $ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
 if ($f.Name -like '*-Recovery*') {Invoke-Expression $f.Extent.Text}
}
function Assert($ok,$message) {if (-not $ok) {throw "FAIL: $message"}}
Assert ([bool](Get-Command New-RecoveryStatusView -ErrorAction SilentlyContinue)) 'connection cards and status panel are missing'
$scratch=Join-Path ([IO.Path]::GetTempPath()) ('proxy-view-'+[guid]::NewGuid())
$view=$null
try {
 foreach ($slot in @('main','node-sg')) {
  $dir=Join-Path $scratch $slot
  [IO.Directory]::CreateDirectory($dir)|Out-Null
  Write-RecoveryStatus $dir owner @{ProcessId=$PID;Started="$((Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks)"}
  Write-RecoveryStatus $dir descriptor @{HTTP_PORT=8181;SOCKS_PORT=1181}
  foreach ($provider in @('claude','codex')) {Write-RecoveryStatus $dir $provider @{phase='healthy'}}
 }
 $rows=@(Get-RecoveryTrayConnections $scratch)
 Assert ($rows.Count -eq 2) 'active connections not loaded'
 $view=New-RecoveryStatusView
 Assert ($null -ne $view.ConnectButton -and $null -ne $view.DisconnectButton -and $null -ne $view.ReconnectButton) 'connection actions are missing from the panel'
 Update-RecoveryStatusView $view $rows
 Assert ($view.DisconnectButton.IsEnabled -and -not $view.ConnectButton.IsEnabled) 'an active connection has the wrong available actions'
 $view.Window.Show()
 Add-Type -AssemblyName System.Windows.Forms
 Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class StatusViewKeys { [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l); }'
 $null=$view.Window.Activate()
 $handle=(New-Object Windows.Interop.WindowInteropHelper $view.Window).Handle
 $null=$view.MinimizeButton.Focus()
 [Windows.Forms.Application]::DoEvents()
 $null=[StatusViewKeys]::PostMessage($handle,0x100,[intptr]9,[intptr]0)
 $null=[StatusViewKeys]::PostMessage($handle,0x101,[intptr]9,[intptr]0)
 for ($i=0;$i -lt 10;$i++) {[Windows.Forms.Application]::DoEvents();Start-Sleep -Milliseconds 20}
 Assert ([Windows.Input.Keyboard]::FocusedElement -eq $view.CloseButton) 'Tab cannot reach the close button through the tray message pump'
 Assert ($view.Connections.Items.Count -eq 2) 'status window does not show both connections'
 Assert ($view.OverviewTitle.Text -eq 'All connections are online') 'healthy overview is incorrect'
 Write-RecoveryStatus (Join-Path $scratch 'node-sg') codex @{phase='recovering'}
 $rows=@(Get-RecoveryTrayConnections $scratch)
 Update-RecoveryStatusView $view $rows
 Assert ($view.OverviewTitle.Text -eq '1 connection needs attention') 'partial outage not reflected in overview'
 $sg=@($view.Connections.Items|Where-Object {$_.Slot -eq 'node-sg'})[0]
 Assert ($sg.Status -eq 'Reconnecting' -and $sg.Claude -eq 'Online' -and $sg.Codex -eq 'Reconnecting') 'provider states were collapsed incorrectly'
 Assert ($view.Window.IsVisible) 'refresh closed the status window'
 Write-RecoveryStatus (Join-Path $scratch 'node-sg') codex @{phase='healthy'}
 Update-RecoveryStatusView $view @(Get-RecoveryTrayConnections $scratch)
 Assert ($view.OverviewTitle.Text -eq 'All connections are online') 'recovery not reflected in overview'
 $conflict=(Get-RecoveryTransition -State $null -Sample @{kind='conflict'} -Now 10).State
 Write-RecoveryStatus (Join-Path $scratch 'node-sg') codex $conflict
 $rows=@(Get-RecoveryTrayConnections $scratch)
 $sg=@($rows|Where-Object {$_.Slot -eq 'node-sg'})[0]
 Assert ($sg.Status -eq 'Needs attention' -and $sg.Codex -eq 'Needs attention') 'a real port conflict is presented as an ordinary reconnect'
 Remove-Item -LiteralPath (Join-Path $scratch 'node-sg\codex.json')
 $rows=@(Get-RecoveryTrayConnections $scratch)
 Assert (@($rows|Where-Object {$_.Slot -eq 'node-sg'})[0].Codex -eq 'Checking') 'missing health falsely reported online'
 Update-RecoveryStatusView $view @()
 Assert ($view.Connections.Items.Count -eq 0 -and $view.OverviewTitle.Text -eq 'No active connections') 'empty state is incorrect'
 Update-RecoveryStatusView $view @([pscustomobject]@{Slot='main';Name='Default connection';Route='Primary route';Status='Disconnected';Claude='Offline';Codex='Offline'})
 Assert ($view.ConnectButton.IsEnabled -and -not $view.DisconnectButton.IsEnabled -and -not $view.ReconnectButton.IsEnabled) 'a disconnected route cannot be connected directly'
 $menu=New-RecoveryTrayMenu
 Assert ($menu.Items.Count -eq 4 -and $menu.Items[0].Tag -eq 'status' -and $menu.Items[0].Header -eq 'Manage connections') 'the tray menu does not expose the GUI as its main action'
 $view.CanManage=$false
 Update-RecoveryStatusActions $view
 Assert (-not $view.ConnectButton.IsEnabled) 'a shared proxy client can start a tunnel through the panel'
 $view.CanManage=$true
 $view.Window.Close()
 Assert (-not $view.Window.IsVisible) 'status window cannot be closed'

 # A reconnect must leave the watchdog running while a foreign app holds a port.
 function Get-RecoveryRoot {return $scratch}
 function Test-RecoveryOperation {return $true}
 function Test-RecoveryOwner {return $true}
 function Assert-ProxyRestartPorts {}
 function Test-RecoveryPortConflict {return @{Port=8181;Pid=0;Name='Another app'}}
 function Stop-RecoveryOwner {throw 'FAIL: reconnect stopped the worker despite a known port conflict'}
 $script:CONF_KEYS=@('HTTP_PORT','SOCKS_PORT')
 $owner=Get-RecoveryStatus (Join-Path $scratch 'node-sg') owner
 try {
  Invoke-RecoveryPanelAction reconnect 'node-sg' $owner.ProcessId $owner.Started
  throw 'FAIL: reconnect accepted an occupied port'
 } catch {
  if ($_.Exception.Message -notmatch '^Port 8181 is already in use') {throw}
 }
 'PASS: native status, connection actions, shared mode and safe reconnect under a port conflict'
} finally {
 if ($view -and $view.Window.IsVisible) {$view.Window.Close()}
 if (Test-Path -LiteralPath $scratch) {Remove-Item -LiteralPath $scratch -Recurse -Force}
}
