$script:MsixTrayNativeSource = Join-Path $PSScriptRoot 'msix-tray.cs'

function Test-MsixTrayPlatform {
  # Explorer's private notification-area interface was exercised on this workstation build only.
  try {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    return ($os.ProductType -eq 1 -and $os.BuildNumber -eq '19045' -and [Environment]::Is64BitProcess)
  } catch { return $false }
}

function Get-MsixTrayItems {
  if (-not ('CodexWindowsFastPatch.MsixTray' -as [type])) {
    Add-Type -Path $script:MsixTrayNativeSource -ErrorAction Stop
  }
  return [CodexWindowsFastPatch.MsixTray]::Read()
}

function Get-MsixTrayOwner {
  param($Item)
  return [CodexWindowsFastPatch.MsixTray]::Owner($Item.Window)
}

function Remove-MsixTrayItem {
  param($Item)
  return [CodexWindowsFastPatch.MsixTray]::RemoveDead($Item)
}

function Get-MsixPackageTraySnapshot {
  param([object[]]$Processes)
  if (-not (Test-MsixTrayPlatform)) {
    Write-Log 'Tray integration skipped: only verified on 64-bit Windows 10 build 19045.'
    return
  }
  try {
    $items = @(Get-MsixTrayItems)
  } catch {
    # This undocumented enumeration interface is not available in every shell.
    Write-Log "tray enumeration unavailable; tray cleanup is unverified: $($_.Exception.Message)"
    return
  }
  foreach ($item in $items) {
    if ($item.Window -eq [IntPtr]::Zero) { continue }
    $ownerId = Get-MsixTrayOwner $item
    foreach ($candidate in $Processes) {
      $process = $candidate.Process
      if ($process.Id -ne $ownerId) { continue }
      try {
        $null = $process.Handle
        $process.Refresh()
        if (-not $process.HasExited -and $process.StartTime -eq $candidate.StartedAt) {
          [pscustomobject]@{
            Window=$item.Window; Id=$item.Id; Guid=$item.Guid; Preference=$item.Preference
            OwnerProcess=$process
          }
        }
      } catch { continue }
    }
  }
}

function Wait-MsixDesktopTray {
  param(
    [string]$Executable, [string]$ProcessName, [object[]]$ExpectedItems,
    [ValidateRange(0, 120)][int]$TimeoutSeconds = 45
  )
  $sessionId = (Get-Process -Id $PID -ErrorAction Stop).SessionId
  $timer = [Diagnostics.Stopwatch]::StartNew()
  do {
    try {
      $items = @(Get-MsixTrayItems | Where-Object { $_.Window -ne [IntPtr]::Zero })
    } catch {
      throw "Desktop tray enumeration unavailable after restart; verification failed: $($_.Exception.Message)"
    }
    foreach ($process in @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)) {
      try {
        $null = $process.Handle
        $process.Refresh()
        if ($process.HasExited -or $process.SessionId -ne $sessionId -or $process.Path -ine $Executable -or
            $process.MainWindowHandle -eq 0 -or -not $process.Responding) { continue }
        $matchesAll = $true
        foreach ($expected in $ExpectedItems) {
          $registered = @($items | Where-Object {
            $_.Guid -eq $expected.Guid -and ($expected.Guid -ne [guid]::Empty -or $_.Id -eq $expected.Id)
          })
          if ($registered.Count -ne 1 -or (Get-MsixTrayOwner $registered[0]) -ne $process.Id -or
              $registered[0].Preference -ne $expected.Preference) {
            $matchesAll = $false
            break
          }
        }
        $process.Refresh()
        if ($matchesAll -and -not $process.HasExited -and $process.MainWindowHandle -ne 0) {
          Write-Log "Desktop tray verified: pid=$($process.Id) items=$($ExpectedItems.Count) preference preserved"
          return $process
        }
      } catch { continue } # Short-lived renderers can disappear during enumeration.
    }
    if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) { break }
    Start-Sleep -Milliseconds 500
  } while ($true)
  throw 'Desktop tray verification failed: expected a live registration owned by the responsive package window with the original preference.'
}

function Remove-MsixStoppedTrayItems {
  param([object[]]$Items)
  if (-not $Items.Count) { return }
  foreach ($item in $Items) {
    # A child can outlive the tray owner. Check the original held handle, not its PID.
    if ($item.PSObject.Properties['OwnerProcess'] -and $item.OwnerProcess.HasExited -ne $true) { continue }
    $all = @(Get-MsixTrayItems)
    # NIF_GUID addresses the GUID even when the captured HWND no longer exists.
    if ($item.Guid -ne [guid]::Empty -and @($all | Where-Object {
      $_.Guid -eq $item.Guid -and $_.Window -ne [IntPtr]::Zero -and (Get-MsixTrayOwner $_) -ne 0
    }).Count) { continue }
    $current = @($all | Where-Object {
      $_.Window -ne [IntPtr]::Zero -and $_.Window -eq $item.Window -and
      $_.Id -eq $item.Id -and $_.Guid -eq $item.Guid
    })
    foreach ($entry in $current) {
      if ((Get-MsixTrayOwner $entry) -ne 0) { continue }
      $removed = Remove-MsixTrayItem $entry
      if (-not $removed) {
        # A false result is harmless only when Explorer already discarded it.
        $stale = @(Get-MsixTrayItems | Where-Object {
          $_.Window -eq $entry.Window -and $_.Id -eq $entry.Id -and $_.Guid -eq $entry.Guid -and
          (Get-MsixTrayOwner $_) -eq 0
        })
        if ($stale.Count) { throw 'The stopped package tray icon could not be removed; refusing an immediate restart.' }
      }
      Write-Log "stopped package tray icon cleared: window=$($entry.Window) id=$($entry.Id) guid=$($entry.Guid)"
    }
  }
}
