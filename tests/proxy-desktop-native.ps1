$ErrorActionPreference='Stop'
if ($env:OS -ne 'Windows_NT' -or -not [Environment]::UserInteractive) {
 'SKIP: native Windows tray regression requires an interactive Windows session'; exit 0
}
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../scripts/claude-proxy.ps1'),[ref]$tokens,[ref]$errors)
if ($errors.Count) {throw ($errors|Out-String)}
foreach ($f in $ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
 if ($f.Name -like '*-Recovery*') {Invoke-Expression $f.Extent.Text}
}
function Assert($ok,$message) {if (-not $ok) {throw "FAIL: $message"}}
function Wait-Until($condition,$message) {
 $timer=[Diagnostics.Stopwatch]::StartNew()
 while (-not (& $condition)) {
  if ($timer.Elapsed.TotalSeconds -gt 10) {throw "FAIL: timed out: $message"}
  Start-Sleep -Milliseconds 50
 }
}
$testRoot=Join-Path ([IO.Path]::GetTempPath()) ('proxy-tray-'+[guid]::NewGuid())
function Get-RecoveryRoot {return $testRoot}
$script:DESKTOP_NOTIFICATIONS='auto'
$contexts=@()
$child=$null
try {
 for ($i=0;$i -lt 5;$i++) {
  $contexts+=New-RecoveryDesktopContext
  Assert ($contexts[-1].Backend -eq 'windows-tray') "native context $i unavailable: $($contexts[-1].Reason)"
 }
 $leaders=@($contexts|Where-Object {$_.Sync.Leader})
 Assert ($leaders.Count -eq 1) "five workers must share one tray owner; got $($leaders.Count)"
 $leader=$leaders[0]
 $follower=@($contexts|Where-Object {-not $_.Sync.Leader})[0]
 Assert (Send-RecoveryDesktopNotification $follower test 'Codex') 'follower notification rejected'
 Wait-Until {$leader.Sync.SubmittedCount -ge 1 -and $leader.Sync.Visible} 'follower delivery to shared tray'
 Assert ($leader.Sync.LastEvent -eq 'test') 'wrong notification delivered'
 # Exercise the file relay across a genuine process boundary as well as runspaces.
 $childScript=Join-Path $testRoot 'sender.ps1'
 $ready=Join-Path $testRoot 'sender-ready.json'
 $childCode=@'
param($ProfilePath,$Root,$Ready)
$ErrorActionPreference='Stop'
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($ProfilePath,[ref]$tokens,[ref]$errors)
foreach ($f in $ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
 if ($f.Name -like '*-Recovery*') {Invoke-Expression $f.Extent.Text}
}
function Get-RecoveryRoot {return $Root}
$script:DESKTOP_NOTIFICATIONS='auto'
$c=New-RecoveryDesktopContext
try {
 if (-not (Send-RecoveryDesktopNotification $c test 'cross-process')) {throw 'cross-process enqueue failed'}
 [IO.File]::WriteAllText($Ready,(@{Backend=$c.Backend;Leader=$c.Sync.Leader}|ConvertTo-Json))
 Start-Sleep -Seconds 2
} finally {Stop-RecoveryDesktopContext $c}
'@
 [IO.File]::WriteAllText($childScript,$childCode)
 $before=$leader.Sync.SubmittedCount
 $exe=(Get-Process -Id $PID).Path
 $profile=Join-Path $PSScriptRoot '../scripts/claude-proxy.ps1'
 $child=Start-Process -FilePath $exe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',('"'+$childScript+'"'),('"'+$profile+'"'),('"'+$testRoot+'"'),('"'+$ready+'"')) -WindowStyle Hidden -PassThru
 Wait-Until {Test-Path -LiteralPath $ready} 'separate notifier process starts'
 $childState=[IO.File]::ReadAllText($ready)|ConvertFrom-Json
 Assert ($childState.Backend -eq 'windows-tray' -and -not $childState.Leader) 'separate process created a duplicate tray'
 Wait-Until {$leader.Sync.SubmittedCount -gt $before} 'notification crosses the process boundary'
 Assert ($child.WaitForExit(5000)) 'sender did not dispose its notifier'
 $leader.Commands.Enqueue('hide')
 Wait-Until {-not $leader.Sync.Visible} 'Hide icon action'
 Assert ($contexts.PowerShell.InvocationStateInfo.State -notcontains 'Completed') 'hide stopped a notifier'
 $before=$leader.Sync.SubmittedCount
 Assert (Send-RecoveryDesktopNotification $follower test 'Claude') 'notification after hide rejected'
 Wait-Until {$leader.Sync.Visible -and $leader.Sync.SubmittedCount -gt $before} 'new alert re-shows the icon'
 $leader.Commands.Enqueue('status')
 Wait-Until {$leader.Sync.StatusOpen} 'status window opens without blocking the notification pump'
 Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
 $processCondition=New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::ProcessIdProperty,$PID)
 $titleCondition=New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::NameProperty,'Claude Proxy - Connection status')
 $windowCondition=New-Object Windows.Automation.AndCondition($processCondition,$titleCondition)
 $statusWindow=[Windows.Automation.AutomationElement]::RootElement.FindFirst([Windows.Automation.TreeScope]::Children,$windowCondition)
 Assert ($null -ne $statusWindow) 'native status window is inaccessible'
 $closeButton=$statusWindow.FindFirst([Windows.Automation.TreeScope]::Descendants,(New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::NameProperty,'Close')))
 Assert ($null -ne $closeButton) 'accessible close button is missing'
 $closeButton.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
 try {Wait-Until {-not $leader.Sync.StatusOpen} 'native close action'} catch {throw "$_; notifier state: $($leader.Sync|ConvertTo-Json -Compress)"}
 $leader.Commands.Enqueue('status')
 Wait-Until {$leader.Sync.StatusOpen} 'status window reopens after close'
 $before=$leader.Sync.SubmittedCount
 Assert (Send-RecoveryDesktopNotification $follower test 'Codex') 'notification with status open rejected'
 Wait-Until {$leader.Sync.SubmittedCount -gt $before} 'status window keeps processing alerts'
 Stop-RecoveryDesktopContext $leader
 Wait-Until {@($contexts|Where-Object {-not $_.Closed -and $_.Sync.Leader}).Count -eq 1} 'tray ownership handoff'
 $successor=@($contexts|Where-Object {-not $_.Closed -and $_.Sync.Leader})[0]
 $sender=@($contexts|Where-Object {-not $_.Closed -and -not $_.Sync.Leader})[0]
 [IO.File]::WriteAllText((Join-Path $successor.Directory 'malformed.json'),'{broken')
 Assert (Send-RecoveryDesktopNotification $sender test 'Claude') 'successor notification rejected'
 Wait-Until {$successor.Sync.SubmittedCount -ge 1} 'delivery after owner handoff and malformed message'
 Assert (-not $successor.Sync.Error) "tray failed: $($successor.Sync.Error)"
 'PASS: five native workers share one tray, relay alerts, hide/re-show, open status, and hand off ownership'
} finally {
 if ($child) {if (-not $child.HasExited) {$child.Kill();$null=$child.WaitForExit(5000)};$child.Dispose()}
 foreach ($context in $contexts) {Stop-RecoveryDesktopContext $context}
 if (Test-Path -LiteralPath $testRoot) {Remove-Item -LiteralPath $testRoot -Recurse -Force}
}
