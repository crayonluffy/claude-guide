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
Assert ([bool](Get-Command New-RecoveryStatusView -ErrorAction SilentlyContinue)) 'the status panel is missing'
$scratch=Join-Path ([IO.Path]::GetTempPath()) ('proxy-view-'+[guid]::NewGuid())
function Get-RecoveryRoot {return $scratch}

# Names, summary, window placement and the tray icon need no window.
Assert ((Get-RecoveryDisplayName 'main') -eq 'Default' -and (Get-RecoveryDisplayName 'node-sg') -eq 'sg' -and (Get-RecoveryDisplayName 'node-sg-via-jp') -eq 'sg via jp') 'connections are not shown under their configured names'
$mixed=Get-RecoveryTraySummary @([pscustomobject]@{Status='Connected'},[pscustomobject]@{Status='Problem'},[pscustomobject]@{Status='Off'})
Assert ($mixed.State -eq 'problem' -and $mixed.Text -eq '1 of 2 connected, 1 problem') "summary counts a connection that is off or hides a problem: $($mixed.Text)"
Assert ((Get-RecoveryTraySummary @()).State -eq 'off' -and (Get-RecoveryTraySummary @()).Text -eq 'Nothing connected') 'empty summary is incorrect'
$waiting=Get-RecoveryTraySummary @([pscustomobject]@{Status='Connected'},[pscustomobject]@{Status='Reconnecting'})
Assert ($waiting.State -eq 'reconnecting' -and $waiting.Text -eq '1 of 2 connected') 'a reconnecting connection is not reflected in the summary'
$area=@{Left=0;Top=0;Width=1920;Height=1040};$screen=@{Left=0;Top=0;Width=1920;Height=1080}
$fresh=Resolve-RecoveryPanelBounds @{Width=0.0;Height=0.0;Left=$null;Top=$null} $area $screen 400
Assert ($fresh.Width -eq 420 -and $fresh.Height -eq 400 -and $fresh.Left -eq 1488 -and $fresh.Top -eq 628 -and -not $fresh.Restored) 'a first open is not compact and next to the tray'
$kept=Resolve-RecoveryPanelBounds @{Width=700.0;Height=500.0;Left=100.0;Top=120.0} $area $screen 300
Assert ($kept.Restored -and $kept.Width -eq 700 -and $kept.Height -eq 500 -and $kept.Left -eq 100 -and $kept.Top -eq 120) 'a saved size and position are not restored'
$lost=Resolve-RecoveryPanelBounds @{Width=700.0;Height=500.0;Left=2500.0;Top=120.0} $area $screen 300
Assert (-not $lost.Restored -and $lost.Width -eq 700 -and $lost.Left -eq 1208 -and $lost.Top -eq 528) 'a position on a removed monitor does not fall back to the tray'
$leftBar=Resolve-RecoveryPanelBounds $null @{Left=60;Top=0;Width=1860;Height=1080} $screen 400
Assert ($leftBar.Left -eq 72 -and $leftBar.Top -eq 668) 'the panel does not follow a taskbar on the left edge'
$tall=Resolve-RecoveryPanelBounds $null $area $screen 5000
Assert ($tall.Height -eq 1016) 'a long list makes the panel taller than the work area'
Add-Type -AssemblyName System.Drawing
foreach ($state in @('connected','reconnecting','problem','off')) {
 $drawn=New-RecoveryTrayIcon $state
 Assert ($drawn -is [Drawing.Icon] -and $drawn.Width -gt 0) "no tray icon for the $state state"
}

$view=$null
$script:Started=@()
$script:TaskScript="'Turned off.'"
function Start-RecoveryPanelTask {
 param([hashtable]$Job)
 $script:Started+=$Job
 $shell=[PowerShell]::Create().AddScript($script:TaskScript)
 return @{PowerShell=$shell;Async=$shell.BeginInvoke()}
}
# The test decides whether the panel counts as the window in use, so the
# result does not depend on which window really has the focus while it runs.
$script:Active=$true
function Test-RecoveryPanelActive {return $script:Active}
function Pump([int]$Milliseconds=200) {
 $until=[datetime]::UtcNow.AddMilliseconds($Milliseconds)
 while ([datetime]::UtcNow -lt $until) {[Windows.Forms.Application]::DoEvents();Start-Sleep -Milliseconds 10}
}
function Click($button) {$button.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))}
function Wait-Task {
 for ($i=0;$i -lt 250;$i++) {
  Step-RecoveryPanel $view
  if (-not $view.Task -and -not $view.Jobs.Count) {return}
  Start-Sleep -Milliseconds 20
 }
 throw 'FAIL: a panel action never finished'
}
function Get-Rows {return @(Get-RecoveryTrayConnections $scratch -WithSessions)}
try {
 $ownerStartedTicks="$((Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks)"
 foreach ($slot in @('main','node-sg')) {
  $dir=Join-Path $scratch $slot
  [IO.Directory]::CreateDirectory($dir)|Out-Null
  Write-RecoveryStatus $dir owner @{ProcessId=$PID;Started=$ownerStartedTicks}
  Write-RecoveryStatus $dir descriptor @{HTTP_PORT=8181;SOCKS_PORT=1181}
  foreach ($provider in @('claude','codex')) {Write-RecoveryStatus $dir $provider @{phase='healthy'}}
 }
 $sgDir=Join-Path $scratch 'node-sg'
 $rows=Get-Rows
 Assert ($rows.Count -eq 2) 'active connections not loaded'
 Assert (@($rows|Where-Object {$_.Slot -eq 'node-sg'})[0].Name -eq 'sg' -and @($rows|Where-Object {$_.Slot -eq 'main'})[0].Name -eq 'Default') 'rows do not carry the display names'
 $view=New-RecoveryStatusView
 Update-RecoveryStatusView $view $rows
 Assert ($view.Rows.Count -eq 2 -and $view.RowsPanel.Children.Count -eq 2) 'the panel does not show both connections'
 Assert ($view.Summary.Text -eq 'All 2 connected') "healthy summary is incorrect: $($view.Summary.Text)"
 $sg=$view.Rows['node-sg']
 Assert ($sg.Title.Text -eq 'sg' -and $sg.BadgeText.Text -eq 'Connected' -and $sg.DotOn.Visibility -eq 'Visible' -and $sg.DotProblem.Visibility -eq 'Collapsed') 'a connected card has the wrong name or badge'
 Assert ($sg.Primary.Content -eq 'Disconnect' -and $sg.Primary.IsEnabled -and $sg.Reconnect.Visibility -eq 'Visible' -and $sg.Reconnect.IsEnabled -and -not $sg.Emphasis) 'a connected card does not offer Disconnect and Reconnect as plain labelled buttons'
 Assert ($sg.Info.Visibility -eq 'Visible' -and $sg.Claude.Text -eq 'Connected' -and $sg.Codex.Text -eq 'Connected' -and $sg.Status.Visibility -eq 'Collapsed') 'a connected card does not show Claude and Codex, or repeats its badge in a status line'
 Assert ($view.Overview.Visibility -eq 'Visible' -and $view.SummaryDetail.Text -match 'reconnects automatically') 'the overview does not explain the healthy state'
 $view.Window.Show()
 Add-Type -AssemblyName System.Windows.Forms
 Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class StatusViewKeys { [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l); }'
 $null=$view.Window.Activate()
 $handle=(New-Object Windows.Interop.WindowInteropHelper $view.Window).Handle
 $null=$view.PinButton.Focus()
 [Windows.Forms.Application]::DoEvents()
 $null=[StatusViewKeys]::PostMessage($handle,0x100,[intptr]9,[intptr]0)
 $null=[StatusViewKeys]::PostMessage($handle,0x101,[intptr]9,[intptr]0)
 for ($i=0;$i -lt 10;$i++) {[Windows.Forms.Application]::DoEvents();Start-Sleep -Milliseconds 20}
 Assert ([Windows.Input.Keyboard]::FocusedElement -eq $view.CloseButton) 'Tab cannot reach the close button through the tray message pump'

 # Status follows the worker's records, and a refresh updates rows in place.
 Write-RecoveryStatus $sgDir codex @{phase='recovering'}
 Update-RecoveryStatusView $view (Get-Rows)
 Assert ($view.Summary.Text -eq '1 of 2 connected') 'partial outage not reflected in the summary'
 Assert ($sg.Data.Status -eq 'Reconnecting' -and $sg.Data.Claude -eq 'Connected' -and $sg.Data.Codex -eq 'Reconnecting') 'provider states were collapsed incorrectly'
 Assert ($sg.Status.Text -eq 'Codex is reconnecting' -and $sg.Status.Visibility -eq 'Visible' -and $sg.BadgeText.Text -eq 'Reconnecting' -and $sg.DotBusy.Visibility -eq 'Visible' -and $sg.Codex.Text -eq 'Reconnecting') "a one-sided outage is not explained on the card: $($sg.Status.Text)"
 Assert ([object]::ReferenceEquals($sg,$view.Rows['node-sg']) -and $view.Window.IsVisible) 'a refresh rebuilt the row or closed the panel'
 Write-RecoveryStatus $sgDir codex @{phase='healthy'}
 Update-RecoveryStatusView $view (Get-Rows)
 Assert ($view.Summary.Text -eq 'All 2 connected') 'recovery not reflected in the summary'
 $conflict=(Get-RecoveryTransition -State $null -Sample @{kind='conflict'} -Now 10).State
 Write-RecoveryStatus $sgDir codex $conflict
 $row=@(Get-Rows|Where-Object {$_.Slot -eq 'node-sg'})[0]
 Assert ($row.Status -eq 'Problem' -and $row.Codex -eq 'Problem' -and $row.Detail -match 'in use by another program') 'a real port conflict is presented as an ordinary reconnect'
 Write-RecoveryStatus $sgDir takeover @{Pid=777;Name='clash';Port=8181}
 Update-RecoveryStatusView $view (Get-Rows)
 Assert ($sg.Status.Text -eq 'Port 8181 is in use by clash. Close it, then reconnect.') "the row does not name the program that holds the port: $($sg.Status.Text)"
 Assert ($sg.DotProblem.Visibility -eq 'Visible' -and $sg.BadgeText.Text -eq 'Problem' -and $sg.Status.Visibility -eq 'Visible' -and $sg.Emphasis -eq 'reconnect' -and $view.Summary.Text -eq '1 of 2 connected, 1 problem') 'a problem card does not stand out, does not lead with Reconnect, or is missing from the summary'
 Remove-Item -LiteralPath (Join-Path $sgDir 'takeover.json')
 Write-RecoveryStatus $sgDir codex @{phase='recovering'}
 Write-RecoveryStatus $sgDir ssh @{class='auth'}
 $row=@(Get-Rows|Where-Object {$_.Slot -eq 'node-sg'})[0]
 Assert ($row.Status -eq 'Problem' -and $row.Detail -match 'SSH key') 'a refused SSH key is shown as an ordinary reconnect'
 Remove-Item -LiteralPath (Join-Path $sgDir 'ssh.json')
 Remove-Item -LiteralPath (Join-Path $sgDir 'codex.json')
 $row=@(Get-Rows|Where-Object {$_.Slot -eq 'node-sg'})[0]
 Assert ($row.Codex -eq 'Connecting' -and $row.Status -eq 'Connecting') 'missing health falsely reported connected'
 Write-RecoveryStatus $sgDir codex @{phase='healthy'}
 Update-RecoveryStatusView $view (Get-Rows)

 # A wide window puts each card's actions beside its details and adds the ports.
 Set-RecoveryStatusLayout $view 700
 Assert ($view.Wide -and $sg.Ports.Visibility -eq 'Visible' -and $sg.Ports.Text -eq 'HTTP 8181 / SOCKS 1181' -and [Windows.Controls.Grid]::GetRow($sg.Actions) -eq 1 -and [Windows.Controls.Grid]::GetColumn($sg.Actions) -eq 1) 'a wide panel does not show the ports or keeps the actions under the details'
 Set-RecoveryStatusLayout $view 420
 Assert (-not $view.Wide -and $sg.Ports.Visibility -eq 'Collapsed' -and [Windows.Controls.Grid]::GetRow($sg.Actions) -eq 3 -and [Windows.Controls.Grid]::GetColumnSpan($sg.Actions) -eq 2 -and $sg.Info.Visibility -eq 'Visible') 'a narrow panel keeps the wide layout'

 # Turning a connection off is confirmed on its card and says who is affected.
 Click $sg.Primary;Step-RecoveryPanel $view
 Assert ($sg.Asking -eq 'disconnect' -and $sg.ConfirmPanel.Visibility -eq 'Visible' -and $script:Started.Count -eq 0) "turning off skipped the confirmation (asking='$($sg.Asking)', started=$($script:Started.Count), window visible=$($view.Window.IsVisible), hidden by='$($view.HiddenBy)')"
 Assert ($sg.ConfirmText.Text -eq 'Disconnect sg? No Claude or Codex session is using it right now.' -and $sg.ConfirmYes.Content -eq 'Disconnect' -and $sg.Actions.Visibility -eq 'Collapsed') "confirmation text: $($sg.ConfirmText.Text)"
 # A focus change that has already passed neither closes the panel nor drops the question.
 $view.Requests.Enqueue(@{Kind='deactivated'});Step-RecoveryPanel $view
 Assert ($view.Window.IsVisible -and $sg.Asking -eq 'disconnect' -and $script:Started.Count -eq 0) 'a passing focus change closed the panel and dropped its question'
 Click $sg.ConfirmNo;Step-RecoveryPanel $view
 Assert (-not $sg.Asking -and $sg.ConfirmPanel.Visibility -eq 'Collapsed' -and $sg.Actions.Visibility -eq 'Visible' -and $script:Started.Count -eq 0) 'Cancel did not close the confirmation'
 # An answer with no question on screen starts nothing.
 $view.Requests.Enqueue(@{Kind='confirm';Slot='node-sg'});$view.Requests.Enqueue(@{Kind='confirm-all'});Step-RecoveryPanel $view
 Assert ($script:Started.Count -eq 0 -and -not $view.Jobs.Count -and -not $sg.Busy) 'an action started without its confirmation being asked'
 [IO.Directory]::CreateDirectory((Join-Path $sgDir 'sessions'))|Out-Null
 [IO.File]::WriteAllText((Join-Path $sgDir 'sessions\one'),"$PID|$ownerStartedTicks")
 Update-RecoveryStatusView $view (Get-Rows)
 Click $sg.Primary;Step-RecoveryPanel $view
 Assert ($sg.ConfirmText.Text -eq 'Disconnect sg? 1 open session will lose its connection.') "confirmation does not count open sessions: $($sg.ConfirmText.Text)"
 Click $sg.ConfirmYes;Step-RecoveryPanel $view
 Assert ($script:Started.Count -eq 1 -and $script:Started[0].Action -eq 'disconnect' -and $script:Started[0].Slot -eq 'node-sg' -and $script:Started[0].OwnerId -eq $PID -and $script:Started[0].OwnerStarted -eq $ownerStartedTicks) 'confirming did not turn off the chosen connection'
 Assert ($sg.Busy -eq 'disconnect' -and -not $sg.Primary.IsEnabled -and -not $sg.Reconnect.IsEnabled -and $sg.BadgeText.Text -eq 'Disconnecting...' -and $sg.DotBusy.Visibility -eq 'Visible' -and $sg.Actions.Visibility -eq 'Visible') 'a running action is not shown on its card'
 Wait-Task
 Assert (-not $sg.Busy -and -not $sg.Error -and $sg.Primary.IsEnabled -and $view.Refresh) 'a finished action left the card busy'

 # A failed action explains itself on the row and clears once connected.
 $script:TaskScript="throw 'Port 8181 is already in use. Close the app using it and try again.'"
 $before=$script:Started.Count
 Click $sg.Reconnect;Step-RecoveryPanel $view
 Assert ($sg.Asking -eq 'reconnect' -and $sg.ConfirmYes.Content -eq 'Reconnect' -and $sg.ConfirmPanel.Visibility -eq 'Visible' -and $script:Started.Count -eq $before) "reconnect skipped the confirmation (asking='$($sg.Asking)', started=$($script:Started.Count-$before))"
 Click $sg.ConfirmYes;Step-RecoveryPanel $view
 Wait-Task
 Assert ($script:Started[-1].Action -eq 'reconnect' -and $sg.Error -match '^Port 8181 is already in use' -and $sg.Status.Text -eq $sg.Error -and $sg.Status.Visibility -eq 'Visible' -and $sg.BadgeText.Text -eq 'Failed' -and $sg.DotProblem.Visibility -eq 'Visible') "a failed action is not explained on its card: $($sg.Status.Text)"
 Update-RecoveryStatusView $view (Get-Rows)
 Assert ($sg.Error -and $sg.Status.Text -eq $sg.Error) 'a refresh removed the error before it could be read'
 $sg.ErrorUntil=[datetime]::UtcNow.AddSeconds(-1);Step-RecoveryPanel $view
 Assert (-not $sg.Error -and $sg.BadgeText.Text -eq 'Connected' -and $sg.Status.Visibility -eq 'Collapsed' -and $sg.DotOn.Visibility -eq 'Visible') 'an old error stays on a connected card'

 # Turning on needs no confirmation.
 $script:TaskScript="'Started.'"
 $off=[pscustomobject]@{Slot='node-us';Name='us';Status='Off';Claude='Off';Codex='Off';Detail='';Minutes=0;Sessions=0}
 Update-RecoveryStatusView $view (@(Get-Rows)+$off)
 $us=$view.Rows['node-us']
 Assert (($view.Order -join ',') -eq 'main,node-sg,node-us' -and $us.BadgeText.Text -eq 'Off' -and $us.DotOff.Visibility -eq 'Visible' -and $us.Info.Visibility -eq 'Collapsed') 'a connection that is off is not listed as off'
 Assert ($us.Primary.Content -eq 'Connect' -and $us.Emphasis -eq 'connect' -and $us.Reconnect.Visibility -eq 'Collapsed') 'a connection that is off does not lead with Connect'
 $before=$script:Started.Count
 Click $us.Primary;Step-RecoveryPanel $view
 Assert ($script:Started.Count -eq $before+1 -and $script:Started[-1].Action -eq 'connect' -and $script:Started[-1].Slot -eq 'node-us' -and $us.Busy -eq 'connect' -and $us.BadgeText.Text -eq 'Connecting...' -and -not $us.Primary.IsEnabled) 'a connection that is off cannot be turned on directly'
 Wait-Task

 # Reconnect all asks once, then reconnects only what is on, one at a time.
 $before=$script:Started.Count
 Click $view.ReconnectAllButton;Step-RecoveryPanel $view
 Assert ($view.AskingAll -and $view.FooterConfirm.Visibility -eq 'Visible' -and $script:Started.Count -eq $before) 'Reconnect all skipped the confirmation'
 Click $view.FooterYes;Step-RecoveryPanel $view
 Wait-Task
 $all=@($script:Started|Select-Object -Skip $before)
 Assert ($all.Count -eq 2 -and @($all|Where-Object {$_.Action -ne 'reconnect'}).Count -eq 0 -and (($all|ForEach-Object {$_.Slot}) -join ',') -eq 'main,node-sg') 'Reconnect all touched the wrong connections'

 # A shared proxy is read-only.
 $view.CanManage=$false
 Update-RecoveryStatusView $view (Get-Rows)
 Assert ($sg.Actions.Visibility -eq 'Collapsed' -and $view.Notice.Visibility -eq 'Visible' -and $view.NoticeText.Text -match 'administrator' -and $view.ReconnectAllButton.Visibility -eq 'Hidden') 'a shared proxy client is offered controls or is not told why they are missing'
 $before=$script:Started.Count
 $view.Requests.Enqueue(@{Kind='toggle';Slot='node-sg'});Step-RecoveryPanel $view
 Assert ($script:Started.Count -eq $before -and -not $sg.Asking -and $view.Message -match 'administrator') 'a shared proxy client can change a connection through the panel'
 $view.CanManage=$true
 Update-RecoveryStatusView $view (Get-Rows)

 # The list glides to its target instead of jumping a notch.
 $many=@(1..30|ForEach-Object {[pscustomobject]@{Slot=('node-n{0:d2}' -f $_);Name=('n{0:d2}' -f $_);Status='Off';Claude='Off';Codex='Off';Detail='';Minutes=0;Sessions=0}})
 Update-RecoveryStatusView $view $many
 $view.Window.UpdateLayout();Pump 100
 Assert ($view.Scroller.ScrollableHeight -gt 72) 'a long list does not scroll'
 $wheel=New-Object Windows.Input.MouseWheelEventArgs ([Windows.Input.Mouse]::PrimaryDevice,0,-120)
 $wheel.RoutedEvent=[Windows.UIElement]::PreviewMouseWheelEvent
 $view.Scroller.RaiseEvent($wheel)
 Assert ($wheel.Handled -and [Math]::Abs($view.Scroll.Target-72) -lt 0.01) 'the wheel is not handled by the smooth scroller'
 if ($view.Animate) {Assert ($view.Scroller.VerticalOffset -lt 72) 'the list jumps to its target in one step'}
 Pump 700
 Assert ([Math]::Abs($view.Scroller.VerticalOffset-72) -lt 1) "the list did not settle on its target: $($view.Scroller.VerticalOffset)"
 Update-RecoveryStatusView $view @()
 Assert ($view.Rows.Count -eq 0 -and $view.Empty.Visibility -eq 'Visible' -and $view.EmptyButton.Visibility -eq 'Visible' -and $view.Summary.Text -eq 'Nothing connected') 'empty state is incorrect'
 Update-RecoveryStatusView $view (Get-Rows)
 $sg=$view.Rows['node-sg']

 # Pinned stays open; unpinned closes on a click elsewhere, and a tray click
 # that caused that close does not open it again.
 $script:Active=$false
 Set-RecoveryPanelPin $view $true
 Assert ($view.Window.ShowInTaskbar -and -not $view.Window.Topmost -and $view.MinimizeButton.Visibility -eq 'Visible') 'a pinned panel is not an ordinary window'
 $view.Requests.Enqueue(@{Kind='deactivated'});Step-RecoveryPanel $view
 Assert ($view.Window.IsVisible) 'a pinned panel closed when it lost the focus'
 Click $view.PinButton;Step-RecoveryPanel $view
 Assert (-not $view.Pinned -and -not $view.Window.ShowInTaskbar -and $view.Window.Topmost -and -not (Get-RecoveryPanelState).Pinned) 'unpinning is not applied or not remembered'
 $view.ShownAt=[datetime]::UtcNow.AddSeconds(-5)
 $view.Requests.Enqueue(@{Kind='deactivated'});Step-RecoveryPanel $view
 Assert (-not $view.Window.IsVisible -and $view.HiddenBy -eq 'deactivate') 'an unpinned panel stayed open after a click elsewhere'
 $script:Active=$true
 $view.Requests.Enqueue(@{Kind='show'});Step-RecoveryPanel $view
 Assert (-not $view.Window.IsVisible) 'the tray click that closed the panel opened it again'
 $view.HiddenAt=[datetime]::UtcNow.AddSeconds(-2)
 $view.Requests.Enqueue(@{Kind='show'});Step-RecoveryPanel $view
 Assert ($view.Window.IsVisible) 'the panel does not open again from the tray'
 $view.Requests.Enqueue(@{Kind='escape'});Step-RecoveryPanel $view
 Assert (-not $view.Window.IsVisible) 'Esc does not close an unpinned panel'

 # Size and position are remembered, and can be reset.
 $view.HiddenAt=[datetime]::UtcNow.AddSeconds(-2)
 $view.Requests.Enqueue(@{Kind='show'});Step-RecoveryPanel $view
 $view.Window.Width=640;$view.Window.Height=500
 $view.Window.UpdateLayout();Pump 100
 $view.Requests.Enqueue(@{Kind='hide'});Step-RecoveryPanel $view
 $saved=Get-RecoveryPanelState
 Assert ([Math]::Abs($saved.Width-640) -lt 2 -and [Math]::Abs($saved.Height-500) -lt 2 -and $null -ne $saved.Left) "a resized panel is not remembered: $($saved|ConvertTo-Json -Compress)"
 $view.Saved=Get-RecoveryPanelState
 $view.Requests.Enqueue(@{Kind='show'});Step-RecoveryPanel $view
 Assert ($view.Window.IsVisible -and [Math]::Abs($view.Window.Width-640) -lt 2 -and $view.Wide) 'a remembered size is not restored with its wide layout'
 $view.Requests.Enqueue(@{Kind='reset'});Step-RecoveryPanel $view
 Assert ($view.Window.Width -eq 420 -and -not $view.Wide -and (Get-RecoveryPanelState).Width -eq 0 -and $null -eq (Get-RecoveryPanelState).Left) 'Reset window size keeps the old size'

 # Tray menu and the requests it sends to the panel.
 $menu=New-RecoveryTrayMenu -Connections (Get-Rows)
 $tags=@($menu.Items|Where-Object {$_ -is [Windows.Controls.MenuItem]}|ForEach-Object {[string]$_.Tag})
 Assert (($tags -join ',') -eq 'toggle:main,toggle:node-sg,status,reconnect-all,logs,reset,hide') "tray menu entries: $($tags -join ',')"
 Assert ($menu.Items[0].Header -eq 'Default' -and $menu.Items[0].InputGestureText -eq 'Connected') 'the tray menu does not show each connection with its state'
 $bare=New-RecoveryTrayMenu
 Assert ($bare.Items[0].Tag -eq 'status' -and -not $bare.Items[1].IsEnabled) 'an empty tray menu offers Reconnect all or lacks the panel'
 [IO.File]::WriteAllText((Join-Path $scratch 'routes.cache'),'[{"Slot":"main"},{"Slot":"node-us"},{"Slot":"bad slot"}]')
 $routes=@(Get-RecoveryTrayRoutes $scratch $scratch)
 Assert ((($routes|ForEach-Object {"$($_.Slot)=$($_.Status)"}) -join ',') -eq 'main=Connected,node-sg=Connected,node-us=Off') 'the tray menu does not merge running connections with the ones that are off'
 [IO.File]::WriteAllText((Join-Path $scratch 'panel.request'),'{"Kind":"toggle","Slot":"node-sg"}')
 $request=Receive-RecoveryPanelRequest $scratch
 Assert ($request.Kind -eq 'toggle' -and $request.Slot -eq 'node-sg' -and -not (Test-Path -LiteralPath (Join-Path $scratch 'panel.request'))) 'a tray request does not reach the panel'
 [IO.File]::WriteAllText((Join-Path $scratch 'panel.request'),'{"Kind":"toggle","Slot":"..\\elsewhere"}')
 Assert ($null -eq (Receive-RecoveryPanelRequest $scratch)) 'a request for an invalid connection is accepted'
 $view.Requests.Enqueue(@{Kind='show';Then=$request});Step-RecoveryPanel $view
 Assert ($view.Window.IsVisible -and $sg.Asking -eq 'disconnect') 'choosing a running connection in the tray menu does not ask on its row'
 $view.Requests.Enqueue(@{Kind='escape'});Step-RecoveryPanel $view
 Assert (-not $sg.Asking -and $view.Window.IsVisible) 'Esc does not cancel a confirmation first'
 $view.Window.Close()
 Assert (-not $view.Window.IsVisible) 'status window cannot be closed'

 # A reconnect must leave the watchdog running while a foreign app holds a port.
 function Test-RecoveryOperation {return $true}
 function Test-RecoveryOwner {return $true}
 function Assert-ProxyRestartPorts {}
 function Test-RecoveryPortConflict {return @{Port=8181;Pid=0;Name='Another app'}}
 function Stop-RecoveryOwner {throw 'FAIL: reconnect stopped the worker despite a known port conflict'}
 $script:CONF_KEYS=@('HTTP_PORT','SOCKS_PORT')
 $owner=Get-RecoveryStatus $sgDir owner
 try {
  Invoke-RecoveryPanelAction reconnect 'node-sg' $owner.ProcessId $owner.Started
  throw 'FAIL: reconnect accepted an occupied port'
 } catch {
  if ($_.Exception.Message -notmatch '^Port 8181 is already in use') {throw}
 }
 'PASS: status cards, per-connection actions and confirmations, busy and error states, layouts, pin, saved window, smooth scroll, tray menu, shared mode and safe reconnect'
} finally {
 if ($view -and $view.Scroll) {$view.Scroll.Timer.Stop()}
 if ($view -and $view.Window.IsVisible) {$view.Window.Close()}
 if (Test-Path -LiteralPath $scratch) {Remove-Item -LiteralPath $scratch -Recurse -Force}
}
