# Opens the Claude Proxy status panel with made-up connections, to check its
# look and behaviour by hand. It never reads or changes real connections: the
# data is invented, every action is simulated, and the window settings go to
# a temporary folder instead of the profile.
# It lives in tests\manual so the test runner, which runs tests\*.ps1, skips it.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\manual\proxy-status-preview.ps1
#     -Theme system|light|dark   colours to use (default: system)
#     -Size compact|wide|tall    starting size (default: compact); the window stays resizable
#     -Shared                    show the read-only shared-proxy mode
#     -Empty                     show the panel with no connections
#     -Ask                       open with a Disconnect question showing
#     -Screenshot file.png       save a picture of the window, then exit
#     -All folder                save a picture for every theme and size into the folder
param(
 [ValidateSet('system','light','dark')][string]$Theme='system',
 [ValidateSet('compact','wide','tall')][string]$Size='compact',
 [switch]$Shared,
 [switch]$Empty,
 [switch]$Ask,
 [string]$Screenshot='',
 [string]$All=''
)
$ErrorActionPreference='Stop'
if ($env:OS -ne 'Windows_NT' -or -not [Environment]::UserInteractive) {
 'SKIP: the preview requires interactive Windows'; exit 0
}
if ($All) {
 $null=[IO.Directory]::CreateDirectory($All)
 foreach ($t in @('light','dark')) {
  foreach ($s in @('compact','wide','tall')) {
   $file=Join-Path $All "preview-$t-$s.png"
   & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Theme $t -Size $s -Screenshot $file
  }
  $file=Join-Path $All "preview-$t-asking.png"
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Theme $t -Size compact -Ask -Screenshot $file
  $file=Join-Path $All "preview-$t-shared.png"
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Theme $t -Size compact -Shared -Screenshot $file
 }
 "Saved the pictures to $All"
 exit 0
}
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne [Threading.ApartmentState]::STA) {
 throw 'Run the preview with Windows PowerShell (powershell.exe), which uses the thread model the window needs.'
}
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../../scripts/claude-proxy.ps1'),[ref]$tokens,[ref]$errors)
if ($errors.Count) {throw ($errors|Out-String)}
foreach ($f in $ast.FindAll({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst]},$false)) {
 if ($f.Name -like '*-Recovery*') {Invoke-Expression $f.Extent.Text}
}

# Everything that could touch the real setup is replaced before the window opens.
$scratch=Join-Path ([IO.Path]::GetTempPath()) ('proxy-preview-'+[guid]::NewGuid())
$null=[IO.Directory]::CreateDirectory($scratch)
function Get-RecoveryRoot {return $scratch}
$script:FailSlot='node-us'
$script:Simulated=New-Object Collections.ArrayList
function Start-RecoveryPanelTask {
 param([hashtable]$Job)
 $null=$script:Simulated.Add($Job)
 $code=if ($Job.Slot -eq $script:FailSlot) {"Start-Sleep -Milliseconds 1500; throw 'Port 8184 is already in use. Close the app using it and try again.'"}
  else {"Start-Sleep -Milliseconds 1500; 'Done.'"}
 $shell=[PowerShell]::Create().AddScript($code)
 return @{PowerShell=$shell;Async=$shell.BeginInvoke()}
}
function New-Sample {
 param([string]$Slot,[string]$Status,[string]$Claude,[string]$Codex,[int]$Http,[int]$Socks,[string]$Detail='',[int]$Minutes=0,[int]$Sessions=0)
 return [pscustomobject]@{Slot=$Slot;Name=(Get-RecoveryDisplayName $Slot);HTTP=$Http;SOCKS=$Socks;Claude=$Claude;Codex=$Codex
  Status=$Status;Detail=$Detail;Minutes=$Minutes;Sessions=$Sessions;OwnerId=0;OwnerStarted=''}
}
$script:Sample=@(
 (New-Sample 'main' 'Connected' 'Connected' 'Connected' 8181 1181 '' 0 2)
 (New-Sample 'node-sg' 'Reconnecting' 'Connected' 'Reconnecting' 8182 1182 'Cannot reach the server. Retrying automatically.' 3 1)
 (New-Sample 'node-jp' 'Problem' 'Problem' 'Problem' 8183 1183 'Port 8183 is in use by clash. Close it, then reconnect.' 0 0)
 (New-Sample 'node-us' 'Connected' 'Connected' 'Connected' 8184 1184 '' 0 0)
 (New-Sample 'node-sg-via-jp' 'Off' 'Off' 'Off' 0 0)
)
if ($Empty) {$script:Sample=@()}
# A finished simulated action changes the made-up data, so the cards respond.
function Complete-Sample {
 param($View)
 foreach ($job in @($script:Simulated)) {
  if ($View.Task -and [object]::ReferenceEquals($View.Task.Job,$job)) {continue}
  $script:Simulated.Remove($job)
  if ($job.Slot -eq $script:FailSlot) {continue}
  $item=@($script:Sample | Where-Object {$_.Slot -eq $job.Slot})[0]
  if (-not $item) {continue}
  if ($job.Action -eq 'disconnect') {$item.Status='Off';$item.Claude='Off';$item.Codex='Off';$item.Sessions=0}
  else {
   $item.Status='Connected';$item.Claude='Connected';$item.Codex='Connected';$item.Detail='';$item.Minutes=0
   if (-not $item.HTTP) {$item.HTTP=8185;$item.SOCKS=1185}
  }
 }
}
function Save-PreviewPicture {
 param($Window,[string]$Path)
 Add-Type -AssemblyName System.Drawing
 $scale=[Windows.PresentationSource]::FromVisual($Window).CompositionTarget.TransformToDevice
 $pad=24
 $x=[int]($Window.Left*$scale.M11)-$pad;$y=[int]($Window.Top*$scale.M22)-$pad
 $w=[int]($Window.ActualWidth*$scale.M11)+2*$pad;$h=[int]($Window.ActualHeight*$scale.M22)+2*$pad
 $bitmap=New-Object Drawing.Bitmap $w,$h
 $graphics=[Drawing.Graphics]::FromImage($bitmap)
 try {
  $graphics.CopyFromScreen($x,$y,0,0,$bitmap.Size)
  $bitmap.Save($Path,[Drawing.Imaging.ImageFormat]::Png)
 } finally {$graphics.Dispose();$bitmap.Dispose()}
}

$view=$null;$timer=$null
try {
 $view=New-RecoveryStatusView $Theme
 $view.CanManage=-not $Shared
 $view.Banner='SAMPLE DATA - preview only. Nothing here changes your real connections. Actions are simulated, and actions on "us" fail on purpose.'
 $view.Window.Title='Claude Proxy preview (sample data)'
 Set-RecoveryPanelPin $view $true
 Update-RecoveryStatusView $view $script:Sample
 $work=[Windows.SystemParameters]::WorkArea
 if ($Size -eq 'wide') {
  Set-RecoveryStatusLayout $view 760
  $view.Saved.Width=760.0;$view.Saved.Height=[Math]::Min($work.Height-24,[Math]::Max(320.0,(Get-RecoveryPanelContentHeight $view 760)))
 } elseif ($Size -eq 'tall') {
  $view.Saved.Width=420.0;$view.Saved.Height=[double]($work.Height-24)
 }
 Show-RecoveryPanelWindow $view
 if ($Ask -and $script:Sample.Count) {$view.Requests.Enqueue(@{Kind='toggle';Slot=[string]$script:Sample[0].Slot})}
 $state=@{Ticks=0}
 $timer=New-Object Windows.Threading.DispatcherTimer
 $timer.Interval=[TimeSpan]::FromMilliseconds(50)
 $timer.add_Tick({
  try {
   $state.Ticks++
   Step-RecoveryPanel $view
   if ($view.Refresh) {
    $view.Refresh=$false
    Complete-Sample $view
    Update-RecoveryStatusView $view $script:Sample
   }
   if ($Screenshot -and $state.Ticks -eq 24) {
    Save-PreviewPicture $view.Window $Screenshot
    $view.Window.Hide()
   }
   if (-not $view.Window.IsVisible) {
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
 if (-not $Screenshot) {'Preview open with sample data. Close the window to end it.'}
 [Windows.Threading.Dispatcher]::Run()
} finally {
 if ($timer) {$timer.Stop()}
 if ($view) {
  if ($view.Scroll) {$view.Scroll.Timer.Stop()}
  if ($view.Task) {try {$view.Task.PowerShell.Dispose()} catch { }}
  if ($view.Window.IsVisible) {$view.Window.Close()}
 }
 if (Test-Path -LiteralPath $scratch) {Remove-Item -LiteralPath $scratch -Recurse -Force}
}
