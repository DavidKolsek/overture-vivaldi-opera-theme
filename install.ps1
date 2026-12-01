<#
.SYNOPSIS
  Install, update or remove the Overture mod in a Vivaldi installation (Windows).

.DESCRIPTION
  Copies mod\ into <Vivaldi>\Application\<version>\resources\vivaldi\overture and adds one line of
  <link>/<script> tags to window.html. Restart Vivaldi after installing.

  Every Vivaldi update installs into a new <version> folder without Overture, while Overture's settings stay:
  the browser then looks broken. -AutoRepatch registers a scheduled task that runs this script at logon and
  each time Vivaldi starts, never on a timer. It only writes when a version folder lacks Overture. If the
  running Vivaldi is the one it just repaired, it asks in a Windows notification for one restart.

.EXAMPLE
  .\install.ps1                                   # auto-detect a per-user or system Vivaldi
.EXAMPLE
  .\install.ps1 -VivaldiPath D:\Portable\Vivaldi  # standalone/portable copy (folder holding Application\)
.EXAMPLE
  .\install.ps1 -AutoRepatch                      # keep Overture installed across Vivaldi updates
.EXAMPLE
  .\install.ps1 -FromOpera                        # copy workspaces, sidebar and icons from the Opera on this PC
.EXAMPLE
  .\install.ps1 -Uninstall                        # remove the mod and its scheduled task
.EXAMPLE
  .\install.ps1 -Check                            # which Vivaldi is the default, and which ones have Overture
#>
param(
  [string]$VivaldiPath,
  [switch]$Uninstall,
  [switch]$AutoRepatch,
  [switch]$FromOpera,
  [switch]$Check,
  [switch]$Quiet
)
$ErrorActionPreference = 'Stop'
$mod = Join-Path $PSScriptRoot 'mod'
$saved = Join-Path $PSScriptRoot 'from-opera.js' # read from Opera once, reused for every Vivaldi version
$marker = '<!-- overture -->'
$head = $marker + '<link rel="stylesheet" href="overture/overture.css" /><script src="overture/layout.js"></script>'
$tail = '<script src="overture/icons.js"></script><script src="overture/overture.js"></script>'
$logFile = Join-Path $env:LOCALAPPDATA 'Overture\overture.log'
function Say($m) {
  if (-not $Quiet) { Write-Host $m; return }
  # the scheduled task has no window: keep a short record of what it did
  New-Item -ItemType Directory -Force (Split-Path $logFile) | Out-Null
  Add-Content $logFile "$(Get-Date -Format s)  $m"
  $lines = @(Get-Content $logFile)
  if ($lines.Count -gt 200) { $lines[-200..-1] | Set-Content $logFile }
}
$vivaldiStarted = "*[System[Provider[@Name='Vivaldi'] and EventID=256]]"
# The version that is running was just repaired: it only picks Overture up after a restart.
function Tell-Restart($version) {
  try {
    $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    $xml = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent([Windows.UI.Notifications.ToastTemplateType]::ToastText02)
    $text = $xml.GetElementsByTagName('text')
    $null = $text.Item(0).AppendChild($xml.CreateTextNode('Overture is back after a Vivaldi update'))
    $null = $text.Item(1).AppendChild($xml.CreateTextNode("Restart Vivaldi $version once to use it."))
    $app = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe' # an app id Windows already knows
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($app).Show([Windows.UI.Notifications.ToastNotification]::new($xml))
  } catch { Say "Could not show a notification: $($_.Exception.Message)" }
}
# Plain .NET: Get-FileHash isn't always loadable when the scheduled task runs Windows PowerShell.
function Same($a, $b) { (Test-Path $b) -and [Linq.Enumerable]::SequenceEqual([IO.File]::ReadAllBytes($a), [IO.File]::ReadAllBytes($b)) }

# Every Vivaldi Windows knows about: the usual folders, any folder registered as a browser
# (custom install folders and standalone copies), and any that is running.
function Get-Registered {
  foreach ($hive in 'HKCU:', 'HKLM:') {
    Get-ChildItem "$hive\Software\Clients\StartMenuInternet" -ErrorAction SilentlyContinue | Where-Object PSChildName -like 'Vivaldi*' | ForEach-Object {
      $cmd = (Get-ItemProperty "$($_.PSPath)\shell\open\command" -ErrorAction SilentlyContinue).'(default)'
      if ($cmd -match '^"?([^"]+\\vivaldi\.exe)') { [pscustomobject]@{ Id = $_.PSChildName; Exe = $Matches[1] } }
    }
  }
}
function Get-AppDirs {
  $cands = if ($VivaldiPath) { @($VivaldiPath, (Join-Path $VivaldiPath 'Application')) }
           else {
             @("$env:LOCALAPPDATA\Vivaldi\Application", "$env:ProgramFiles\Vivaldi\Application", "${env:ProgramFiles(x86)}\Vivaldi\Application") +
             @(Get-Registered | ForEach-Object { Split-Path $_.Exe }) +
             @(Get-Process vivaldi -ErrorAction SilentlyContinue | Where-Object Path | ForEach-Object { Split-Path $_.Path })
           }
  $cands | Where-Object { $_ -and (Test-Path (Join-Path $_ 'vivaldi.exe')) } | ForEach-Object { (Resolve-Path $_).Path } | Select-Object -Unique
}
# One task per Vivaldi installation, so a portable copy and a normal install are both kept up to date.
function Get-TaskName($app) {
  $md5 = [Security.Cryptography.MD5]::Create()
  $id = [BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($app.ToLowerInvariant()))).Replace('-', '').Substring(0, 8)
  "Overture re-patch $id"
}

$apps = @(Get-AppDirs)
if ($Check) {
  $report = @("Overture check, $(Get-Date -Format s), repository $PSScriptRoot")
  $choice = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\Shell\Associations\UrlAssociations\https\UserChoice' -ErrorAction SilentlyContinue).ProgId
  $defaultExe = if ($choice) { (Get-ItemProperty "HKCU:\Software\Classes\$choice\shell\open\command", "Registry::HKEY_CLASSES_ROOT\$choice\shell\open\command" -ErrorAction SilentlyContinue | Select-Object -First 1).'(default)' }
  $report += "Default browser: $choice $defaultExe"
  $running = @(Get-Process vivaldi -ErrorAction SilentlyContinue | Where-Object Path | Select-Object -ExpandProperty Path -Unique)
  if (-not $apps) { $report += 'No Vivaldi found. Pass -VivaldiPath <folder containing Application\>.' }
  foreach ($app in $apps) {
    $exe = Join-Path $app 'vivaldi.exe'
    $tags = @()
    if ($defaultExe -and $defaultExe -like "*$exe*") { $tags += 'DEFAULT BROWSER' }
    if ($running -contains $exe) { $tags += 'running now' }
    if (Get-ScheduledTask -TaskName (Get-TaskName $app) -ErrorAction SilentlyContinue) { $tags += 'kept after updates' }
    $report += ''
    $report += "$exe  $($tags -join ', ')"
    foreach ($v in Get-ChildItem $app -Directory | Where-Object { Test-Path (Join-Path $_.FullName 'resources\vivaldi\window.html') }) {
      $res = Join-Path $v.FullName 'resources\vivaldi'
      $on = Select-String -Path (Join-Path $res 'window.html') -Pattern $marker -SimpleMatch -Quiet
      $stale = @(Get-ChildItem $mod -File | Where-Object { -not (Same $_.FullName (Join-Path $res "overture\$($_.Name)")) }).Count
      $state = if (-not $on) { 'NO OVERTURE' } elseif ($stale) { "Overture, $stale file(s) older than this repository" } else { 'Overture, current' }
      $report += "  version $($v.Name): $state$(if (Test-Path (Join-Path $res 'overture\from-opera.js')) { ', with Opera copy' })"
    }
  }
  # Did Overture run? Its one-time setup leaves traces in each Vivaldi profile's settings.
  $dataDirs = @($apps | ForEach-Object { Join-Path (Split-Path $_) 'User Data' }) + "$env:LOCALAPPDATA\Vivaldi\User Data" | Where-Object { Test-Path $_ } | Select-Object -Unique
  foreach ($prefsFile in $dataDirs | ForEach-Object { Get-ChildItem $_ -Directory } | ForEach-Object { Join-Path $_.FullName 'Preferences' } | Where-Object { Test-Path $_ }) {
    try {
      $text = [IO.File]::ReadAllText($prefsFile)
      $p = if ($PSVersionTable.PSVersion.Major -ge 6) { $text | ConvertFrom-Json -AsHashtable } else {
        Add-Type -AssemblyName System.Web.Extensions
        $js = New-Object Web.Script.Serialization.JavaScriptSerializer; $js.MaxJsonLength = [int]::MaxValue; $js.RecursionLimit = 500; $js.DeserializeObject($text) }
      $get = { param($path) $o = $p; foreach ($k in $path.Split('.')) { if ($null -eq $o) { break }; $o = $o[$k] }; $o } # missing = not set, default
      $modes = @{ 0 = 'off'; 1 = 'dotted'; 2 = 'two-level'; 3 = 'islands' }
      $raw = & $get 'vivaldi.tabs.stacking.mode'
      $mode = if ($null -eq $raw) { 'two-level (default)' } else { $modes[[int]$raw] }
      $theme = @(& $get 'vivaldi.themes.user' | Where-Object { $_ -and $_['id'] -like 'overture-*' }).Count -gt 0
      $ws = @(& $get 'vivaldi.workspaces.list' | Where-Object { $_ }).Count
      $panels = @(& $get 'vivaldi.toolbars.panel' | Where-Object { "$_" -like 'WEBPANEL_*' }).Count
      $ran = $theme -and $mode -eq 'islands'
      $report += ''
      $report += "Profile $prefsFile"
      $report += "  Overture setup ran: $(if ($ran) { 'yes' } else { 'NO' })  (tab stacking: $mode, Overture theme: $(if ($theme) { 'yes' } else { 'no' }), workspaces: $ws, sidebar services: $panels)"
    } catch { $report += "Profile $prefsFile : could not read ($($_.Exception.Message))" }
  }
  $report | ForEach-Object { Write-Host $_ }
  try { $report -join "`r`n" | Set-Clipboard; Write-Host "`n(Copied to the clipboard.)" } catch { }
  return
}
if (-not $apps) { throw "Vivaldi not found. Pass -VivaldiPath <folder containing vivaldi.exe or Application\>." }

# Vivaldi installed for all users (Program Files) needs Administrator rights: ask Windows (UAC) instead of failing.
function Test-Writable($dir) { try { $p = Join-Path $dir ".overture-$PID"; [IO.File]::WriteAllText($p, ''); Remove-Item $p; $true } catch { $false } }
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$locked = @($apps | Where-Object { -not (Test-Writable $_) })
if ($locked -and -not $admin) {
  if ($Quiet) { # the scheduled task: do what it can, note the rest
    $locked | ForEach-Object { Say "Skipped $_ : needs Administrator rights. Run install.cmd again." }
    $apps = @($apps | Where-Object { $locked -notcontains $_ })
  } else {
    Write-Host "Vivaldi in $($locked -join ', ') is installed for all users. Windows will ask for Administrator rights."
    $pass = ($PSBoundParameters.GetEnumerator() | ForEach-Object { if ($_.Value -is [switch]) { "-$($_.Key)" } else { "-$($_.Key) '$($_.Value)'" } }) -join ' '
    $out = Join-Path ([IO.Path]::GetTempPath()) "overture-install-$PID.txt"
    $cmd = "try { & '$PSCommandPath' $pass *> '$out'; exit 0 } catch { `$_ | Out-String | Add-Content '$out'; exit 1 }"
    try { $p = Start-Process powershell.exe -Verb RunAs -Wait -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $cmd }
    catch { throw 'Administrator rights were declined, so Overture was not installed.' }
    if (Test-Path $out) { Get-Content $out | ForEach-Object { Write-Host $_ }; Remove-Item $out }
    exit $p.ExitCode
  }
}

if ($FromOpera -and -not $Uninstall) { & (Join-Path $PSScriptRoot 'from-opera.ps1') -OutFile $saved }

foreach ($app in $apps) {
  $versions = @(Get-ChildItem $app -Directory | Where-Object { Test-Path (Join-Path $_.FullName 'resources\vivaldi\window.html') })
  # Installs before this version kept the Opera copy inside a version folder: carry it over.
  if (-not (Test-Path $saved)) {
    $old = $versions | ForEach-Object { Join-Path $_.FullName 'resources\vivaldi\overture\from-opera.js' } | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($old) { Copy-Item $old $saved }
  }
  foreach ($v in $versions) {
    $res = Join-Path $v.FullName 'resources\vivaldi'
    $html = Join-Path $res 'window.html'
    $dir = Join-Path $res 'overture'
    try {
      $before = [IO.File]::ReadAllText($html)
      if (-not (Test-Path "$html.overture-bak") -and $before -notmatch [regex]::Escape($marker)) { Copy-Item $html "$html.overture-bak" }
      $text = [regex]::Replace($before, '\r?\n?' + [regex]::Escape($marker) + '[^\r\n]*', '')
      $changed = $false
      if ($Uninstall) {
        if (Test-Path $dir) { Remove-Item $dir -Recurse -Force; $changed = $true }
      } else {
        if ($text -notmatch '</body>') { throw "Unexpected window.html layout in $res (no </body>); not patching." }
        New-Item -ItemType Directory -Force $dir | Out-Null
        $files = @(Get-ChildItem $mod -File | ForEach-Object { @{ from = $_.FullName; to = Join-Path $dir $_.Name } })
        if (Test-Path $saved) { $files += @{ from = $saved; to = Join-Path $dir 'from-opera.js' } }
        foreach ($f in $files) { if (-not (Same $f.from $f.to)) { Copy-Item $f.from $f.to -Force; $changed = $true } }
        $opera = if (Test-Path (Join-Path $dir 'from-opera.js')) { '<script src="overture/from-opera.js"></script>' } else { '' }
        $text = $text -replace '</body>', "$head$opera$tail`n</body>"
      }
      if ($text -ne $before) { [IO.File]::WriteAllText($html, $text); $changed = $true } # UTF-8 without BOM on 5.1 and 7
      if ($changed) {
        Say "$(if ($Uninstall) { 'Removed Overture from' } else { 'Installed Overture into' }) $($v.FullName)"
        $running = Get-Process vivaldi -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq (Join-Path $app 'vivaldi.exe') } | Select-Object -First 1
        if ($Quiet -and -not $Uninstall -and $running -and $running.FileVersion -eq $v.Name) { Tell-Restart $v.Name }
      }
      elseif (-not $Quiet) { Say "Overture is already current in $($v.FullName)" }
    } catch [UnauthorizedAccessException] {
      throw "No write access to $res. Run this from an elevated (Administrator) PowerShell for system-wide installs."
    }
  }

  $taskName = Get-TaskName $app
  if ($Uninstall) {
    foreach ($t in @($taskName, 'Overture re-patch')) {
      if (-not (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue)) { continue }
      try { Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction Stop; Say "Removed scheduled task '$t'." }
      catch { Say "Could not remove scheduled task '$t' (it was set up with Administrator rights). Run this again as Administrator." }
    }
  } elseif ($AutoRepatch) {
    $root = Split-Path $app # the folder that holds Application\
    # conhost --headless: no console window flashes up at logon or when Vivaldi starts
    $argList = "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Quiet -VivaldiPath `"$root`""
    $action = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument $argList
    # No timer. At logon, which covers updates downloaded before a reboot, and on each Vivaldi start:
    # Vivaldi logs event 256 to the Application log about 30 seconds after it starts.
    $onStart = Get-CimClass -ClassName MSFT_TaskEventTrigger -Namespace Root/Microsoft/Windows/TaskScheduler | New-CimInstance -ClientOnly
    $onStart.Enabled = $true
    $onStart.Subscription = '<QueryList><Query Id="0" Path="Application"><Select Path="Application">' + $vivaldiStarted + '</Select></Query></QueryList>'
    $triggers = @((New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"), $onStart)
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -Hidden
    $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel $(if ($admin) { 'Highest' } else { 'Limited' })
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $triggers -Settings $settings -Principal $principal `
      -Description "Re-applies Overture to $root after Vivaldi updates. Remove with install.ps1 -Uninstall." -Force | Out-Null
    if (Get-ScheduledTask -TaskName 'Overture re-patch' -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName 'Overture re-patch' -Confirm:$false } # older, one-for-all task
    Say "Registered '$taskName': Overture is re-applied after Vivaldi updates. Keep this folder where it is."
  }
}

if ($Uninstall) { Say 'Done. Restart Vivaldi. (Settings Overture changed stay; see README "Uninstall and undo".)' }
elseif (-not $Quiet) { Say 'Done. Restart Vivaldi to load Overture.' }
