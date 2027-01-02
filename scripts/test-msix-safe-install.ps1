param([Parameter(Mandatory = $true)][string]$TemporaryRoot)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\msix-safe-install.ps1')
New-Item -ItemType Directory -Path $TemporaryRoot -Force | Out-Null
$root = Join-Path $TemporaryRoot ([guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root | Out-Null
Add-Type -AssemblyName System.IO.Compression.FileSystem
$script:checks = 0
function Assert([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw "ASSERT: $Message" }
  $script:checks++
}
function Expect-Failure([scriptblock]$Action, [string]$Pattern) {
  $caught = $null
  try { & $Action | Out-Null } catch { $caught = $_.Exception.Message }
  Assert ($caught -and $caught -match $Pattern) "expected failure '$Pattern', got '$caught'"
}
function Write-Log([string]$Message) { Write-Host "[safe-msix-test] $Message" }
function New-Fixture([string]$Name, [string]$Version, [bool]$Services = $true) {
  $dir = Join-Path $root $Name
  New-Item -ItemType Directory -Path $dir | Out-Null
  $service = if ($Services) { '<Extensions><Extension Category="windows.service" /></Extensions>' } else { '' }
  $xml = '<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"><Identity Name="OpenAI.Codex" Publisher="CN=fixture" ProcessorArchitecture="x64" Version="' + $Version + '" />' + $service + '</Package>'
  [IO.File]::WriteAllText((Join-Path $dir 'AppxManifest.xml'), $xml)
  $zip = Join-Path $root ($Name + '.msix')
  [IO.Compression.ZipFile]::CreateFromDirectory($dir, $zip)
  return $zip
}
$target = New-Fixture 'target' '26.917.9434.1'
$same = New-Fixture 'same' '26.917.9434.0'
$ordinary = New-Fixture 'ordinary' '26.917.9434.1' $false
$recovery = New-Fixture 'recovery' '26.917.9434.2'
$info = Get-MsixManifestInfo $target
Assert ($info.RequiresAdministrator -and $info.Version -eq [version]'26.917.9434.1') 'service manifest detection'
Assert (-not (Get-MsixManifestInfo $ordinary).RequiresAdministrator) 'ordinary manifests remain unelevated-compatible'
$manifestPath = Join-Path $root 'same\AppxManifest.xml'
$version = Set-MsixUpdateVersion $manifestPath
[xml]$changed = Get-Content -LiteralPath $manifestPath -Raw
Assert ($version -eq [version]'26.917.9434.1') 'version increment'
Assert ($changed.Package.Identity.Publisher -eq 'CN=fixture') 'publisher preserved'
Assert (@($changed.SelectNodes('//*[local-name()="Extension" and @Category="windows.service"]')).Count -eq 1) 'service declaration preserved'
Assert ((Set-MsixUpdateVersion $manifestPath -MinimumVersion '26.917.9434.7') -eq [version]'26.917.9434.8') 'higher version floor'
Expect-Failure { Set-MsixUpdateVersion $manifestPath -MinimumVersion '26.917.9434.65535' } 'Cannot increment'

$script:admin = $false
$script:signatureValid = $true
$script:addCalls = 0
$script:failDeployment = $false
$script:wrongResult = $false
$script:current = [pscustomobject]@{
  Name='OpenAI.Codex'; Publisher='CN=fixture'; Architecture='X64'; Version=[version]'26.917.9434.0'
  PackageFullName='original-package'; InstallLocation='C:\fixture\original'
}
function Test-MsixAdministrator { return $script:admin }
function Get-AuthenticodeSignature {
  param([string]$LiteralPath)
  [pscustomobject]@{Status=if($script:signatureValid){'Valid'}else{'HashMismatch'};SignerCertificate=[pscustomobject]@{Subject='CN=fixture'}}
}
function Get-AppxPackage { param($Name,$ErrorAction); return $script:current }
$script:ancestorPath='C:\fixture\original\app\ChatGPT.exe'
function Get-CimInstance {
  param($ClassName,$Filter,$ErrorAction)
  if($Filter -eq "ProcessId=$PID") {
    return [pscustomobject]@{ExecutablePath='C:\fixture\pwsh.exe';ParentProcessId=1000001}
  }
  return [pscustomobject]@{ExecutablePath=$script:ancestorPath;ParentProcessId=0}
}
Expect-Failure {Assert-MsixExternalExecutor $script:current} 'outside the Codex process tree'
$script:ancestorPath='C:\Program Files\WindowsApps\OpenAI.Codex_26.908.9136.0_x64__fixture\app\ChatGPT.exe'
Expect-Failure {Assert-MsixExternalExecutor $script:current} 'outside the Codex process tree'
Expect-Failure {Assert-MsixExternalExecutor $null} 'outside the Codex process tree'
$script:ancestorPath='C:\Windows\System32\wbem\WmiPrvSE.exe'
Assert-MsixExternalExecutor $script:current
Assert $true 'independent external executor accepted'
function Assert-MsixExternalExecutor { param($ExistingPackage) }
# Keep the transaction's tray checks isolated from the user's shell.
function Test-MsixTrayPlatform { return $true }
$script:trayProcess = $null
$script:cleanupAttempts = 0
function Get-MsixTrayItems {
  if ($script:trayProcess) {
    return [pscustomobject]@{Window=[intptr]71; Id=3; Guid=[guid]'e5768d8b-6936-4f45-b1ad-4c5fb414cb35'; Preference=0}
  }
}
function Get-MsixTrayOwner {
  param($Item)
  if ($script:trayProcess -and -not $script:trayProcess.HasExited) { return $script:trayProcess.Id }
  return 0
}
function Remove-MsixTrayItem {
  param($Item)
  $script:cleanupAttempts++
  throw 'synthetic tray cleanup failure'
}
$script:fakeProcesses = @()
$script:stopCalls = @()
$script:installerSession = 7
function New-FakeProcess {
  param([int]$Id, [string]$Path, [int]$SessionId = $script:installerSession,
        [int]$MainWindowHandle = 0, [bool]$CloseSucceeds = $true,
        [bool]$ExitOnClose = $true, [bool]$ExitOnForce = $true)
  $process = [pscustomobject]@{
    Id=$Id; Path=$Path; SessionId=$SessionId; MainWindowHandle=$MainWindowHandle
    HasExited=$false; StartTime=[DateTime]::new(2026, 11, 9, 0, 0, 0, [DateTimeKind]::Utc)
    CloseSucceeds=$CloseSucceeds; ExitOnClose=$ExitOnClose; ExitOnForce=$ExitOnForce; CloseCalls=0
    Handle=[IntPtr]1
  }
  $process | Add-Member ScriptMethod Refresh { }
  $process | Add-Member ScriptMethod CloseMainWindow {
    $this.CloseCalls++
    if ($this.CloseSucceeds -and $this.ExitOnClose) { $this.HasExited = $true }
    return $this.CloseSucceeds
  }
  return $process
}
function Get-Process {
  param([int]$Id, [string[]]$Name, [string]$ErrorAction)
  if ($PSBoundParameters.ContainsKey('Id')) {
    if ($Id -eq $PID) { return [pscustomobject]@{Id=$PID;SessionId=$script:installerSession} }
    if ($script:replacement -and $script:replacement.Id -eq $Id) {
      $script:fakeProcesses = @($script:replacement)
      return $script:replacement
    }
    return @($script:fakeProcesses | Where-Object Id -eq $Id)
  }
  return @($script:fakeProcesses)
}
function Stop-Process {
  param($InputObject, [switch]$Force, [string]$ErrorAction)
  $script:stopCalls += [int]$InputObject.Id
  if ($InputObject.ExitOnForce) { $InputObject.HasExited = $true }
}
$matchingRoot = 'C:\fixture\original\'
$graceful = New-FakeProcess 10 ($matchingRoot + 'app\ChatGPT.exe') 7 1
$script:fakeProcesses = @($graceful)
Stop-MsixPackageProcesses -ExistingPackage $script:current -GracefulTimeoutSeconds 0 -ForceTimeoutSeconds 0
Assert ($graceful.HasExited -and $script:stopCalls.Count -eq 0) 'graceful package shutdown avoids force termination'
$script:stopCalls = @()
$main = New-FakeProcess 11 ($matchingRoot + 'app\ChatGPT.exe') 7 1
$child = New-FakeProcess 12 ($matchingRoot + 'app\ChatGPT.exe') 7 0 $true $false $true
$unrelated = New-FakeProcess 13 'C:\other\ChatGPT.exe' 7 1
$otherSession = New-FakeProcess 14 ($matchingRoot + 'app\ChatGPT.exe') 8 1
$sibling = New-FakeProcess 16 'C:\fixture\original-other\app\ChatGPT.exe' 7 1
$unknown = New-FakeProcess 17 '' 7 1
$script:fakeProcesses = @($main, $child, $unrelated, $otherSession, $sibling, $unknown)
Stop-MsixPackageProcesses -ExistingPackage $script:current -GracefulTimeoutSeconds 0 -ForceTimeoutSeconds 0
Assert ($script:stopCalls -contains 12 -and $script:stopCalls.Count -eq 1) 'only residual matching-package child is force stopped'
foreach ($untouched in @($unrelated, $otherSession, $sibling, $unknown)) {
  Assert (-not $untouched.HasExited -and $untouched.CloseCalls -eq 0) "unrelated path, session or unknown path remains untouched: $($untouched.Id)"
}
$script:stopCalls = @()
$reused = New-FakeProcess 18 ($matchingRoot + 'app\ChatGPT.exe')
$script:fakeProcesses = @($reused)
$script:replacement = New-FakeProcess 18 'C:\other\ChatGPT.exe'
Stop-MsixPackageProcesses -ExistingPackage $script:current -GracefulTimeoutSeconds 0 -ForceTimeoutSeconds 0
Assert ($script:stopCalls.Count -eq 0 -and -not $script:replacement.HasExited) 'reused PID with another executable is never killed'
$script:fakeProcesses = @($reused)
$script:replacement = New-FakeProcess 18 ($matchingRoot + 'app\ChatGPT.exe')
$script:replacement.StartTime = $script:replacement.StartTime.AddSeconds(1)
Expect-Failure { Stop-MsixPackageProcesses -ExistingPackage $script:current -GracefulTimeoutSeconds 0 -ForceTimeoutSeconds 0 } 'did not exit before deployment'
Assert ($script:stopCalls.Count -eq 0 -and -not $script:replacement.HasExited) 'reused matching-package PID is not killed without matching start time'
$script:replacement = $null
$script:stopCalls = @()
foreach ($newId in @(20, 19)) {
  $original = New-FakeProcess 19 ($matchingRoot + 'app\ChatGPT.exe') 7 1
  $script:reopened = New-FakeProcess $newId $original.Path 7 2
  $script:reopened.StartTime = $original.StartTime.AddSeconds(1)
  $original | Add-Member -Force ScriptMethod CloseMainWindow {
    $this.CloseCalls++
    $this.HasExited = $true
    $script:fakeProcesses = @($script:reopened)
    return $true
  }
  $script:fakeProcesses = @($original)
  Expect-Failure { Stop-MsixPackageProcesses -ExistingPackage $script:current -GracefulTimeoutSeconds 0 -ForceTimeoutSeconds 0 } 'did not exit before deployment|reopened|new package process'
  Assert ($original.CloseCalls -eq 1 -and $script:reopened.CloseCalls -eq 0 -and
          -not $script:reopened.HasExited -and $script:stopCalls.Count -eq 0) "same-path restart during grace is preserved, including PID reuse: $newId"
}
# Simulate an Electron helper born while the original instance is closing.
foreach ($lateCase in @('helper','reopened','wrong-parent','after-parent-exit','other-path')) {
  $script:stopCalls = @()
  $parentApp = New-FakeProcess 25 ($matchingRoot + 'app\ChatGPT.exe') 7 1
  $parentApp | Add-Member NoteProperty ExitTime ($parentApp.StartTime.AddSeconds(3))
  $script:late = New-FakeProcess 26 $parentApp.Path
  $script:late.StartTime = $parentApp.StartTime.AddSeconds(1)
  $script:info = [pscustomobject]@{ExecutablePath=$parentApp.Path;ParentProcessId=25;CommandLine='"C:\fixture\original\app\ChatGPT.exe" --type=utility'}
  switch ($lateCase) {
    reopened          { $script:info.CommandLine = '"C:\fixture\original\app\ChatGPT.exe"' }
    wrong-parent      { $script:info.ParentProcessId = 100 }
    after-parent-exit { $script:late.StartTime = $parentApp.ExitTime.AddSeconds(1) }
    other-path        { $script:late.Path = $matchingRoot + 'second\ChatGPT.exe'; $script:info.ExecutablePath = $script:late.Path }
  }
  function Get-CimInstance { param($ClassName, $Filter, $ErrorAction); return $script:info }
  $parentApp | Add-Member -Force ScriptMethod CloseMainWindow {
    $this.HasExited = $true
    $script:fakeProcesses = @($script:late)
    return $true
  }
  $script:fakeProcesses = @($parentApp)
  $stop = { Stop-MsixPackageProcesses $script:current 0 0 }
  if ($lateCase -eq 'helper') {
    & $stop
    Assert ($script:late.HasExited -and ($script:stopCalls -join ',') -eq '26') 'verified late helper stopped once'
  } else {
    Expect-Failure $stop 'did not exit before deployment'
    Assert (-not $script:late.HasExited -and $script:stopCalls.Count -eq 0) "unverified new process is preserved: $lateCase"
  }
}
$stuck = New-FakeProcess 15 ($matchingRoot + 'app\ChatGPT.exe') 7 0 $false $false $false
$script:fakeProcesses = @($stuck)
Expect-Failure { Stop-MsixPackageProcesses -ExistingPackage $script:current -GracefulTimeoutSeconds 0 -ForceTimeoutSeconds 0 } 'did not exit before deployment'
Assert ($script:stopCalls -contains 15) 'stuck matching process is force attempted before fail closed'
Expect-Failure { Stop-MsixPackageProcesses ([pscustomobject]@{InstallLocation='C:\'}) } 'volume root'
Expect-Failure { Stop-MsixPackageProcesses ([pscustomobject]@{InstallLocation=''}) } 'package directory'
$script:shutdownCalls = 0
$script:stopPackageImplementation = ${function:Stop-MsixPackageProcesses}
function Stop-MsixPackageProcesses {
  param($ExistingPackage)
  $script:shutdownCalls++
  & $script:stopPackageImplementation -ExistingPackage $ExistingPackage -GracefulTimeoutSeconds 0 -ForceTimeoutSeconds 0
}
$script:fakeProcesses = @()
function Add-AppxPackage {
  param($Path,[switch]$ForceApplicationShutdown,$ErrorAction)
  $script:addCalls++
  Assert ([bool]$ForceApplicationShutdown) 'shutdown belongs to the transactional deployment'
  if($script:failDeployment){throw 'synthetic deployment failure'}
  $resultVersion=if($script:wrongResult){[version]'26.917.9434.3'}else{(Get-MsixManifestInfo $Path).Version}
  $script:current=[pscustomobject]@{
    Name='OpenAI.Codex'; Publisher='CN=fixture'; Architecture='X64'
    Version=$resultVersion
    PackageFullName="updated-package-$resultVersion"; InstallLocation='C:\fixture\updated'
  }
}
Expect-Failure { Invoke-TransactionalMsixInstall $target } 'packaged services'
Assert ($script:addCalls -eq 0 -and $script:current.PackageFullName -eq 'original-package') 'non-admin failure leaves installed package untouched'
$script:admin=$true
$script:signatureValid=$false
Expect-Failure { Invoke-TransactionalMsixInstall $target } 'signature is invalid'
Assert ($script:addCalls -eq 0) 'invalid signature never deploys'
$script:signatureValid=$true
Expect-Failure { Invoke-TransactionalMsixInstall $same } 'higher package version'
Assert ($script:addCalls -eq 0) 'equal version never triggers uninstall or deployment'
$script:current.Publisher='CN=other'
Expect-Failure { Invoke-TransactionalMsixInstall $target } 'publisher or architecture'
$script:current.Publisher='CN=fixture'
$script:current.Architecture='Arm64'
Expect-Failure { Invoke-TransactionalMsixInstall $target } 'publisher or architecture'
$script:current.Architecture='X64'
Assert ($script:shutdownCalls -eq 0) 'all deployment preflights complete before any window closure'
$script:fakeProcesses = @($stuck)
Expect-Failure { Invoke-TransactionalMsixInstall $target } 'did not exit before deployment'
Assert ($script:addCalls -eq 0 -and $script:current.PackageFullName -eq 'original-package') 'shutdown timeout never reaches deployment or changes registration'
function Assert-NoBlindRelaunch([string]$Cause) {
  $script:launchCalls = 0
  $problem = $null
  $outcome = $null
  try {
    $outcome = Invoke-RecoverableMsixInstall $target $recovery -ValidateInstalledPackage {
      param($package)
      $script:launchCalls++
    }
    $problem = $outcome.Error
  } catch { $problem = $_.Exception.Message }
  Assert ($problem -match $Cause -and -not $outcome.Success -and -not $outcome.Recovered) "unsafe shutdown preserves the failure without claiming recovery: $Cause"
  Assert ($script:launchCalls -eq 0 -and $script:addCalls -eq 0 -and $script:current.PackageFullName -eq 'original-package') "unsafe shutdown neither deploys nor reactivates Desktop: $Cause"
}
Assert-NoBlindRelaunch 'did not exit before deployment'
$script:trayProcess = New-FakeProcess 21 ($matchingRoot + 'app\ChatGPT.exe') 7 1
$script:fakeProcesses = @($script:trayProcess)
Assert-NoBlindRelaunch 'synthetic tray cleanup failure'
Assert ($script:trayProcess.HasExited -and $script:cleanupAttempts -gt 0) 'mock tray cleanup actually failed after owner exit'
$script:trayProcess = $null
$script:fakeProcesses = @()
$script:failDeployment=$true
Expect-Failure { Invoke-TransactionalMsixInstall $target } 'synthetic deployment failure'
Assert ($script:current.PackageFullName -eq 'original-package') 'failed update keeps original registration'
$script:failDeployment=$false
$installed=Invoke-TransactionalMsixInstall $target
Assert ($installed.Version -eq [version]'26.917.9434.1') 'successful update identity'
$script:current.Version=[version]'26.917.9434.0'
$script:wrongResult=$true
Expect-Failure { Invoke-TransactionalMsixInstall $target } 'expected package identity'
$script:wrongResult=$false
$script:current.Version=[version]'26.917.9434.0'
$script:current.PackageFullName='original-package'
$before=$script:addCalls
$outcome=Invoke-RecoverableMsixInstall $target $recovery -ValidateInstalledPackage {
  param($package)
  if($package.Version -eq [version]'26.917.9434.1'){throw 'synthetic startup failure'}
}
Assert (-not $outcome.Success -and $outcome.Recovered) 'failed startup reports recovery instead of success'
Assert ($outcome.Package.Version -eq [version]'26.917.9434.2') 'prepared higher-revision recovery is deployed'
Assert ($script:addCalls -eq $before+2) 'one update and one recovery, without retry loops'
$script:current.Version=[version]'26.917.9434.0'
$script:current.PackageFullName='original-package'
$script:failDeployment=$true
$before=$script:addCalls
$script:launchCalls=0
$outcome=Invoke-RecoverableMsixInstall $target $recovery -ValidateInstalledPackage {param($package); $script:launchCalls++}
Assert (-not $outcome.Success -and $outcome.Recovered -eq $false -and $outcome.Package.PackageFullName -eq 'original-package' -and $script:launchCalls -eq 1) 'ordinary deployment failure validates the retained original once without claiming recovery'
Assert ($script:addCalls -eq $before+1) 'no recovery deployment when the original remains registered'
$before=$script:addCalls
Expect-Failure {
  Invoke-RecoverableMsixInstall $target $recovery -ValidateInstalledPackage {
    param($package)
    throw 'synthetic original validation failure'
  }
} 'synthetic deployment failure; original package validation failed: synthetic original validation failure'
Assert ($script:addCalls -eq $before+1) 'original validation failure never triggers a recovery deployment'
$script:failDeployment=$false
$script:current.Version=[version]'26.917.9434.0'
$script:current.PackageFullName='original-package'
$before=$script:addCalls
Expect-Failure {
  Invoke-RecoverableMsixInstall $target $recovery -ValidateInstalledPackage {
    param($package)
    $stop=[OperationCanceledException]::new('synthetic resource boundary')
    $stop.Data['CodexResourceBoundary']=$true
    throw $stop
  }
} 'synthetic resource boundary'
Assert ($script:addCalls -eq $before+1) 'resource boundary never triggers recovery deployment'
Assert ($script:current.Version -eq [version]'26.917.9434.1') 'resource boundary preserves updated registration for later verification'
$script:current.Version=[version]'26.917.9434.0'
$script:current.PackageFullName='original-package'
$before=$script:addCalls
Expect-Failure {Invoke-RecoverableMsixInstall $target $target -ValidateInstalledPackage {param($package)}} 'Recovery must be validated'
Assert ($script:addCalls -eq $before) 'invalid recovery is rejected before changing the app'

foreach($name in @('patch_codex_fast_mode_windows_msix.ps1','patch-dynamic-tools-windows-msix.ps1','patch-remote-control-windows-msix.ps1')) {
  $tokens=$null; $errors=$null
  $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot $name),[ref]$tokens,[ref]$errors)
  Assert ($errors.Count -eq 0) "$name parses"
  $commands=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.CommandAst]},$true) | ForEach-Object {$_.GetCommandName()})
  Assert ($commands -notcontains 'Remove-AppxPackage') "$name never removes the registered package"
  Assert ($commands -notcontains 'Stop-CodexDesktopProcesses') "$name never stops Desktop before deployment preflight"
  Assert ($commands -contains 'Invoke-TransactionalMsixInstall') "$name uses shared guarded deployment"
  Assert ($commands -contains 'Set-MsixUpdateVersion') "$name builds a distinct update identity"
}
Write-Output "SAFE_MSIX_TESTS_PASSED checks=$script:checks fixtures=$root"
