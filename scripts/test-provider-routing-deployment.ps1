# Offline contract test. No UAC, signing, real backup or application launch.
param([Parameter(Mandatory=$true)][string]$TemporaryRoot)
$ErrorActionPreference='Stop'
. "$PSScriptRoot\lib\repair-storage.ps1"
. "$PSScriptRoot\lib\provider-routing-deployment.ps1"
. "$PSScriptRoot\lib\provider-artifacts.ps1"
function Get-AppxPackage([string]$Name) {
  if($Name -cne 'OpenAI.Codex'){throw 'Unexpected package'}
  return [pscustomobject]@{PackageFullName='fixture';Status='Ok';Version=[version]'26.1215.5372.2'}
}
function Test-Refusal([scriptblock]$Action,[string]$Reason){
  try { & $Action } catch { if($_.Exception.Message -match $Reason){return};throw }
  throw "Missing refusal for $Reason"
}
$run=Join-Path $TemporaryRoot ('routing-test-'+[guid]::NewGuid().ToString('N'))
New-ProviderRunDirectory $run
# Exercise the shared snapshot with an isolated Desktop home, never the real one.
$fake=Join-Path $run 'fixture-home'
$null=New-Item -ItemType Directory -Path "$fake\skills" -Force
[IO.File]::WriteAllText("$fake\config.toml",'model = "fixture"')
[IO.File]::WriteAllText("$fake\session_index.jsonl",'{}')
@'
from pathlib import Path
import sys, sqlite3
for name in ('state_5.sqlite', 'cwfp-provider-routing-v1.sqlite'):
    db=sqlite3.connect(Path(sys.argv[1])/name)
    db.execute('create table test(n integer)')
    db.execute('insert into test values (42)')
    db.commit()
    db.close()
'@ | & python -I -X utf8 - $fake
if($LASTEXITCODE){throw 'SQLite fixture setup failed'}
$snap=New-ProviderStateSnapshot -Run $run -Desktop $fake
if($snap.hashes.Count -ne 4 -or $snap.hashes['config.toml'] -cne (Get-FileHash "$fake\config.toml").Hash){throw 'Incomplete provider snapshot'}
foreach($db in @('state_5.sqlite','cwfp-provider-routing-v1.sqlite')){
  & python -I -c "import sqlite3,sys;assert sqlite3.connect(sys.argv[1]).execute('select n from test').fetchone()==(42,)" "$($snap.path)\$db"
  if($LASTEXITCODE){throw 'SQLite snapshot readback failed'}
}
Test-Refusal {New-ProviderStateSnapshot -Run $run -Desktop $fake} 'already has a backup'
Write-Host 'PASS isolated provider snapshot, config, index, both SQLite copies and duplicate refusal'
# Build the actual plan using only the isolated snapshot above.
function New-ProviderStateSnapshot([string]$Run){return $snap}
@{source='fixture';signer='fixture';version='26.1215.5372.3';path='patch.msix';sha256='A'*64} |
  ConvertTo-Json | Set-Content -LiteralPath "$run\patch.json" -Encoding UTF8
@{source='fixture';signer='fixture';path='recovery.msix';sha256='B'*64} |
  ConvertTo-Json | Set-Content -LiteralPath "$run\recovery.json" -Encoding UTF8
$prepared=New-ProviderRoutingPlan -Run $run -Expected 'fixture'
$id=$prepared.RunId
$dir=Join-Path $run $id
$hash=$prepared.PlanHash
$plan=Get-Content -LiteralPath "$dir\plan.json" -Raw -Encoding UTF8 | ConvertFrom-Json

# Import only the file checks, never the installer entry point.
$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile("$run\install-provider-routing.ps1",[ref]$null,[ref]$errors)
if($errors){throw 'Cannot parse the staged provider installer'}
foreach($name in @('Assert-OrdinaryPath','Assert-Pinned','Get-VerifiedProviderScripts')){
  $fn=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$false))
  if($fn.Count -ne 1){throw "Missing staged helper check: $name"}
  . ([scriptblock]::Create($fn[0].Extent.Text))
}
foreach($name in (Get-VerifiedProviderScripts $run $plan.helpers)){
  if($name -notlike '*.ps1'){throw "Non-script staged for execution: $name"}
  . (Join-Path $run "lib\$name")
}
if(!$script:MsixTrayNativeSource -or $script:MsixTrayNativeSource -ine (Join-Path $run 'lib\msix-tray.cs')){
  throw 'The staged MSIX helper did not import its own tray dependency'
}
foreach($name in @('msix-tray.ps1','msix-tray.cs')){
  $copy=Join-Path $run "lib\$name"
  if($plan.helpers.$name -cne (Get-FileHash -LiteralPath "$PSScriptRoot\lib\$name").Hash){throw "Incorrect source hash for $name"}
  $bytes=[IO.File]::ReadAllBytes($copy)
  try {
    [IO.File]::AppendAllText($copy,'changed')
    Test-Refusal {Get-VerifiedProviderScripts $run $plan.helpers} 'File has changed'
  } finally {
    [IO.File]::WriteAllBytes($copy,$bytes)
  }
}
Write-Host 'PASS staged provider helper loading, tray source hashes and change refusal'
$self=Get-Process -Id $PID
$pid|Set-Content -LiteralPath "$dir\pid.txt" -Encoding ASCII
$status=[ordered]@{stage='ready';run=$id;pid=$PID;session=$self.SessionId;started='not-the-right-process'}
$status|ConvertTo-Json|Set-Content -LiteralPath "$dir\status.json" -Encoding UTF8
Test-Refusal {Start-ProviderRoutingDeployment -Run $run -RunId $id -PlanHash $hash} 'authorization'
Test-Refusal {Complete-ProviderRoutingDeployment -Run $run -RunId $id -PlanHash ('0'*64) -Install} 'Plan changed'
Test-Refusal {Complete-ProviderRoutingDeployment -Run $run -RunId $id -PlanHash $hash -Install} 'identity mismatch'
if(Test-Path -LiteralPath "$dir\release.json"){throw 'Released a stale process'}
$status.started=$self.StartTime.ToUniversalTime().AddTicks(-1).ToString('o')
$status|ConvertTo-Json|Set-Content -LiteralPath "$dir\status.json" -Encoding UTF8
Test-Refusal {Complete-ProviderRoutingDeployment -Run $run -RunId $id -PlanHash $hash -Install} 'identity mismatch'
$status.started=$self.StartTime.ToUniversalTime().ToString('o')
$status|ConvertTo-Json|Set-Content -LiteralPath "$dir\status.json" -Encoding UTF8
Complete-ProviderRoutingDeployment -Run $run -RunId $id -PlanHash $hash -Install
$release=Get-Content -LiteralPath "$dir\release.json" -Raw -Encoding UTF8|ConvertFrom-Json
if ((Get-Content -LiteralPath "$dir\release.json" -Raw -Encoding UTF8) -notlike "*$($status.started)*"){throw 'Start timestamp lost precision'}
if($release.planHash -cne $hash -or $release.pid -ne $pid -or $release.handoffHash -cne (Get-FileHash -LiteralPath "$dir\handoff.md").Hash){throw 'Incorrect release'}
Test-Refusal {Complete-ProviderRoutingDeployment -Run $run -RunId $id -PlanHash $hash -Install} 'already released'
Write-Host 'PASS private directory, stale PID, plan hash, authorization, handoff and duplicate release'
