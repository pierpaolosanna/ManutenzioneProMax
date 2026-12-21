# ============================================================
# PULIZIA.psm1 - Pulizia Completa Sistema (AUTOMATICA E ROBUSTA)
# Versione: 7.2.0 - ROBOCOPY FAST PURGE, SC.EXE SILENZIOSO, FASI CHIARE
# ============================================================

#region ===== FUNZIONI HELPER =====

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return "{0:N2} GB" -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return "{0:N2} MB" -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return "{0:N2} KB" -f ($Bytes / 1KB) }
    return "$Bytes B"
}

if (-not (Get-Command Test-Cancel -ErrorAction SilentlyContinue)) {
    function Test-Cancel {
        if ($global:isClosing -eq $true) { return $true }
        if (Get-Variable -Name global:CancelClean -Scope Global -ErrorAction SilentlyContinue) {
            return $global:CancelClean
        }
        return $false
    }
}

function Invoke-SafeNativeProcess {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string]$Arguments = "",
        [int]$TimeoutSeconds = 0
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    try {
        [void]$proc.Start()
        try { $proc.StandardInput.Close() } catch { }

        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()

        $timedOut = $false
        $cancelled = $false
        $elapsedMs = 0
        $pollMs = 250
        $timeoutMs = if ($TimeoutSeconds -gt 0) { $TimeoutSeconds * 1000 } else { 0 }

        while (-not $proc.WaitForExit($pollMs)) {
            $elapsedMs += $pollMs
            if (Get-Command Test-Cancel -ErrorAction SilentlyContinue) {
                if (Test-Cancel) {
                    $cancelled = $true
                    try { $proc.Kill() } catch { }
                    break
                }
            }
            if ($timeoutMs -gt 0 -and $elapsedMs -ge $timeoutMs) {
                $timedOut = $true
                try { $proc.Kill() } catch { }
                break
            }
            if (Get-Command Pump-UI -ErrorAction SilentlyContinue) {
                Pump-UI
            }
        }

        if (-not $cancelled -and -not $timedOut) {
            try { $proc.WaitForExit() } catch { }
        }

        try { [void]$outTask.Wait(2000) } catch { }
        try { [void]$errTask.Wait(2000) } catch { }

        $exitCode = if ($proc.HasExited) { $proc.ExitCode } else { -1 }
        return [pscustomobject]@{
            ExitCode  = $exitCode
            TimedOut  = $timedOut
            Cancelled = $cancelled
            Output    = if ($outTask.IsCompleted) { $outTask.Result } else { "" }
            Error     = if ($errTask.IsCompleted) { $errTask.Result } else { "" }
        }
    } catch {
        return [pscustomobject]@{
            ExitCode  = -99
            TimedOut  = $false
            Cancelled = $false
            Output    = ""
            Error     = $_.Exception.Message
        }
    } finally {
        try { $proc.Dispose() } catch { }
    }
}

function Stop-ServiceIfExists {
    param([string]$ServiceName, [switch]$Force)
    try {
        $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') {
            $forceFlag = if ($Force) { " force" } else { "" }
            [void](Invoke-SafeNativeProcess -FilePath "sc.exe" -Arguments "stop `"$ServiceName`"$forceFlag" -TimeoutSeconds 15)
            for ($i = 0; $i -lt 15; $i++) {
                $svc.Refresh()
                if ($svc.Status -eq 'Stopped') { break }
                Start-Sleep -Milliseconds 300
            }
            return $true
        }
    } catch { }
    return $false
}

function Start-ServiceIfWasRunning {
    param([string]$ServiceName, [bool]$WasRunning)
    if ($WasRunning) {
        try {
            [void](Invoke-SafeNativeProcess -FilePath "sc.exe" -Arguments "start `"$ServiceName`"" -TimeoutSeconds 15)
        } catch { }
    }
}

function Remove-FileOnReboot {
    param([string]$FilePath)
    if (-not (Test-Path -LiteralPath $FilePath)) { return $false }
    try {
        if (-not ('PuliziaNative.NativeMethods' -as [type])) {
            Add-Type -Namespace PuliziaNative -Name NativeMethods -MemberDefinition @"
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern bool MoveFileEx(string lpExistingFileName, string lpNewFileName, int dwFlags);
"@ -ErrorAction Stop
        }
        $MOVEFILE_DELAY_UNTIL_REBOOT = 0x4
        [PuliziaNative.NativeMethods]::MoveFileEx($FilePath, $null, $MOVEFILE_DELAY_UNTIL_REBOOT) | Out-Null
        return $true
    } catch {
        try {
            $regKey = "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager"
            $pending = @((Get-ItemProperty -Path $regKey -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations)
            if ($pending.Count -eq 1 -and [string]::IsNullOrEmpty($pending[0])) { $pending = @() }
            $pending += "\??\$FilePath"
            $pending += ""
            Set-ItemProperty -Path $regKey -Name PendingFileRenameOperations -Value ([string[]]$pending) -Type MultiString -Force
            return $true
        } catch { return $false }
    }
}

function Grant-FullAccessFast {
    param(
        [string]$Path,
        [switch]$Recurse
    )
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    if (-not $global:isAdmin) {
        Log "   [!] Permessi non concessi: non sei amministratore"
        return $false
    }

    $path = $Path.TrimEnd('\')
    $success = $false

    try {
        $takeArgs = "/F `"$path`" /A"
        if ($Recurse) { $takeArgs += " /R /D Y" }
        $r1 = Invoke-SafeNativeProcess -FilePath "takeown.exe" -Arguments $takeArgs -TimeoutSeconds 60
        if ($r1.ExitCode -eq 0) { $success = $true }
    } catch { }

    try {
        $icArgs = "`"$path`" /grant:r *S-1-5-32-544:F /T /C /Q"
        $r2 = Invoke-SafeNativeProcess -FilePath "icacls.exe" -Arguments $icArgs -TimeoutSeconds 60
        if ($r2.ExitCode -eq 0 -or $r2.ExitCode -eq 2) { $success = $true }
    } catch { }

    try {
        [void](Invoke-SafeNativeProcess -FilePath "attrib.exe" -Arguments "-R `"$path`" /S /D" -TimeoutSeconds 60)
    } catch { }

    return $success
}

function Stop-LockingProcesses {
    param(
        [string]$Path = "",
        [string[]]$ProcessNames = @("chrome","msedge","firefox","brave","opera","iexplore","SearchProtocolHost","SearchFilterHost")
    )
    foreach ($name in $ProcessNames) {
        Get-Process -Name $name -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 600
}

function Stop-AllBrowserAndIndexerProcesses {
    $processes = @(
        "chrome", "msedge", "firefox", "brave", "opera", "iexplore",
        "SearchProtocolHost", "SearchFilterHost", "SearchIndexer"
    )
    foreach ($name in $processes) {
        Get-Process -Name $name -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 1000
}

function Get-PathSizeBytes {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return [long]0 }
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        if (-not $item) { return [long]0 }
        if (-not $item.PSIsContainer) { return [long]$item.Length }
        $sum = (Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
        if ($null -eq $sum) { return [long]0 }
        return [long]$sum
    } catch { return [long]0 }
}

# Svuota una directory molto velocemente usando robocopy da cartella vuota.
# /XJ evita di seguire le junction, /R:1 /W:1 evita blocchi su file in uso.
function Clear-DirectoryFast {
    param(
        [string]$Path,
        [int]$TimeoutSeconds = 300
    )
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    $emptyDir = Join-Path $env:TEMP ("purge_empty_" + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Force -Path $emptyDir | Out-Null
        $args = "`"$emptyDir`" `"$Path`" /MIR /R:1 /W:1 /NFL /NDL /NJH /NJS /NC /NS /NP /XJ"
        $res = Invoke-SafeNativeProcess -FilePath "robocopy.exe" -Arguments $args -TimeoutSeconds $TimeoutSeconds
        return ($res.ExitCode -lt 8 -and -not $res.Cancelled)
    } catch {
        return $false
    } finally {
        Remove-Item -LiteralPath $emptyDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Remove-ContentSafe {
    param(
        [Parameter(Mandatory)][string]$Path,
        [switch]$KeepRoot,
        [string[]]$SkipPatterns = @('\.db-shm$', '\.db-wal$', '^mat-debug-.*\.log$'),
        [switch]$ScheduleOnReboot = $true,
        [switch]$DryRun,
        [switch]$SkipSizeCalc
    )

    $result = [pscustomobject]@{
        FreedBytes = [long]0
        Deleted    = 0
        Locked     = 0
        Scheduled  = 0
        Exists     = $false
    }

    if (-not (Test-Path -LiteralPath $Path)) { return $result }
    $result.Exists = $true

    $itemInfo = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $itemInfo) { return $result }

    if ($DryRun) {
        if (-not $SkipSizeCalc) { $result.FreedBytes = Get-PathSizeBytes -Path $Path }
        $result.Deleted = 1
        return $result
    }

    # Se è una directory e KeepRoot = true, usa robocopy per svuotarla in fretta
    if ($itemInfo.PSIsContainer -and $KeepRoot) {
        $sizeBefore = if ($SkipSizeCalc) { [long]0 } else { Get-PathSizeBytes -Path $Path }
        [void](Clear-DirectoryFast -Path $Path -TimeoutSeconds 300)

        $remaining = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue)
        $remainingFiles = @($remaining | Where-Object { -not $_.PSIsContainer })

        $result.Deleted = if ($remaining.Count -eq 0) { 1 } else { [Math]::Max(0, 1) }
        $result.Locked = $remaining.Count
        $result.FreedBytes = if ($remaining.Count -eq 0) { $sizeBefore } else { [long]([Math]::Max(0, $sizeBefore * 0.8)) }

        if ($ScheduleOnReboot -and $global:isAdmin -and $remainingFiles.Count -gt 0) {
            foreach ($rf in $remainingFiles) {
                $skip = $false
                foreach ($pat in $SkipPatterns) {
                    if ($rf.Name -match $pat) { $skip = $true; break }
                }
                if (-not $skip) {
                    if (Remove-FileOnReboot -FilePath $rf.FullName) { $result.Scheduled++ }
                }
            }
        }
        Pump-UI
        return $result
    }

    # Directory da eliminare interamente (es. Windows.old, cache browser) o singolo file
    $size = if ($SkipSizeCalc) { [long]0 } else { Get-PathSizeBytes -Path $Path }

    if ($itemInfo.PSIsContainer) {
        [void](Clear-DirectoryFast -Path $Path -TimeoutSeconds 300)
    }

    try {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
    } catch {
        if ($global:isAdmin) {
            Grant-FullAccessFast -Path $Path -Recurse | Out-Null
            try { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop } catch { }
        }
    }

    if (-not (Test-Path -LiteralPath $Path)) {
        $result.Deleted = 1
        $result.FreedBytes = $size
    } else {
        $result.Locked = 1
        if ($ScheduleOnReboot -and $global:isAdmin) {
            $remFiles = if ($itemInfo.PSIsContainer) {
                @(Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction SilentlyContinue)
            } else {
                @($itemInfo)
            }
            foreach ($rf in $remFiles) {
                if ($rf.Name -notmatch '\.(db-shm|db-wal)$') {
                    if (Remove-FileOnReboot -FilePath $rf.FullName) { $result.Scheduled++ }
                }
            }
        }
    }

    Pump-UI
    return $result
}

#endregion

#region ===== PULIZIA TEMP =====

function Do-CleanTemp {
    [CmdletBinding()]
    param([switch]$DryRun)
    if ($script:isClosing -or (Test-Cancel)) { return @{ MB = 0; Files = 0 } }

    Log ""; Log "==============================================================================================="; Log "[>] PULIZIA FILE TEMPORANEI$(if ($DryRun) { ' [SIMULAZIONE]' } else { '' })"; Log "==============================================================================================="
    Update-Progress 10; Update-Status "[...] Pulizia Temp..." $fgColor; Flush-LogBuffer; Pump-UI

    $rawPaths = @(
        @{ Path = $env:TEMP; Name = "User Temp" },
        @{ Path = "$env:LOCALAPPDATA\Temp"; Name = "Local Temp" },
        @{ Path = "$env:USERPROFILE\AppData\Local\Microsoft\Windows\INetCache"; Name = "IE/Edge Cache" },
        @{ Path = "$env:USERPROFILE\AppData\Local\Microsoft\Windows\Explorer"; Name = "Thumbnails" },
        @{ Path = "$env:USERPROFILE\AppData\Local\CrashDumps"; Name = "Crash Dumps" },
        @{ Path = "$env:USERPROFILE\AppData\LocalLow\Microsoft\CryptnetUrlCache"; Name = "Cryptnet Cache" },
        @{ Path = "$env:LOCALAPPDATA\Microsoft\Windows\WebCache"; Name = "WebCache" }
    )
    if ($global:isAdmin) {
        $rawPaths += @(
            @{ Path = "$env:WINDIR\Temp"; Name = "Windows Temp" },
            @{ Path = "$env:WINDIR\Prefetch"; Name = "Prefetch" }
        )
    }

    $seen = @{}
    $paths = @()
    foreach ($p in $rawPaths) {
        if (-not $p.Path) { continue }
        try { $norm = [System.IO.Path]::GetFullPath($p.Path).TrimEnd('\').ToLowerInvariant() } catch { $norm = $p.Path.ToLowerInvariant() }
        if (-not $seen.ContainsKey($norm)) {
            $seen[$norm] = $true
            $paths += $p
        }
    }

    $totalFreed = [long]0; $totalFiles = 0; $totalScheduled = 0

    if (-not $DryRun) {
        Log "[...] Chiusura processi che bloccano file temporanei..."
        Flush-LogBuffer; Pump-UI
        Stop-AllBrowserAndIndexerProcesses
    }

    foreach ($p in $paths) {
        if (Test-Cancel) { return @{ MB = 0; Files = 0 } }
        if (-not (Test-Path -LiteralPath $p.Path)) { Pump-UI; continue }

        try {
            $res = Remove-ContentSafe -Path $p.Path -KeepRoot:$true -ScheduleOnReboot:$true -DryRun:$DryRun
            if (-not $res.Exists) { continue }

            if ($DryRun) {
                Log "   [SIM] [$($p.Name)] Verrebbe cancellato ($(Format-Size $res.FreedBytes))"
            } elseif ($res.Locked -eq 0) {
                Log "   [OK] [$($p.Name)] Pulito ($(Format-Size $res.FreedBytes))"
            } elseif ($res.Deleted -gt 0) {
                Log "   [i] [$($p.Name)] Pulito parzialmente ($(Format-Size $res.FreedBytes)), $($res.Locked) elementi in uso"
            } else {
                Log "   [i] [$($p.Name)] $($res.Locked) elementi in uso (in coda al riavvio)"
            }

            $totalFreed += $res.FreedBytes
            $totalFiles += $res.Deleted
            $totalScheduled += $res.Scheduled
        } catch {
            Log "   [!] $($p.Name): $($_.Exception.Message)"
        }
        Pump-UI
    }

    if ($totalScheduled -gt 0) {
        Log "   [i] $totalScheduled file bloccati verranno rimossi al prossimo riavvio."
    }

    $mb = [Math]::Round($totalFreed / 1MB, 2)
    Log ""; Log "[OK] Temp: $(Format-Size $totalFreed)"; Log "==============================================================================================="; Log ""
    Update-Progress 25; Update-Status "[OK] Temp puliti" $successColor; Flush-LogBuffer; Pump-UI
    return @{ MB = $mb; Files = $totalFiles }
}

#endregion

#region ===== PULIZIA LOG =====

function Do-CleanLogs {
    [CmdletBinding()]
    param([switch]$DryRun)
    if ($script:isClosing -or (Test-Cancel)) { return @{ MB = 0; Files = 0 } }

    Log ""; Log "==============================================================================================="; Log "[>] PULIZIA LOG E REPORT$(if ($DryRun) { ' [SIMULAZIONE]' } else { '' })"; Log "==============================================================================================="
    Update-Progress 30; Update-Status "[...] Pulizia Log..." $maintColor; Flush-LogBuffer; Pump-UI

    $logPaths = @(
        @{ Path = "$env:WINDIR\Logs\CBS"; Name = "CBS Logs"; KeepRoot = $true },
        @{ Path = "$env:WINDIR\Logs\DISM"; Name = "DISM Logs"; KeepRoot = $true },
        @{ Path = "$env:WINDIR\Logs\WindowsUpdate"; Name = "Update Logs"; KeepRoot = $true },
        @{ Path = "$env:WINDIR\Panther"; Name = "Panther/Setup Logs"; KeepRoot = $true },
        @{ Path = "$env:WINDIR\SoftwareDistribution\ReportingEvents.log"; Name = "WU Report"; KeepRoot = $false },
        @{ Path = "$env:WINDIR\System32\LogFiles\WMI"; Name = "WMI Logs"; KeepRoot = $true },
        @{ Path = "$env:WINDIR\System32\LogFiles\AIMDB"; Name = "AIMDB Logs"; KeepRoot = $true },
        @{ Path = "$env:PROGRAMDATA\Microsoft\Windows\WER"; Name = "WER Reports"; KeepRoot = $true },
        @{ Path = "$env:LOCALAPPDATA\CrashDumps"; Name = "User CrashDumps"; KeepRoot = $true },
        @{ Path = "$env:PROGRAMDATA\Microsoft\Windows\WLXStoreLogs"; Name = "Store Logs"; KeepRoot = $true }
    )

    $totalFreed = [long]0; $totalFiles = 0; $totalScheduled = 0

    foreach ($entry in $logPaths) {
        if (Test-Cancel) { return @{ MB = 0; Files = 0 } }
        $path = $entry.Path; $name = $entry.Name; $keepRoot = $entry.KeepRoot
        if (-not (Test-Path -LiteralPath $path)) { Pump-UI; continue }

        try {
            if ($global:isAdmin -and $name -match "Panther|WMI|CBS|DISM|WER|Store Logs") {
                Grant-FullAccessFast -Path $path -Recurse | Out-Null
            }

            $res = Remove-ContentSafe -Path $path -KeepRoot:$keepRoot -ScheduleOnReboot:$true -DryRun:$DryRun
            if (-not $res.Exists) { continue }

            if ($DryRun) {
                Log "   [SIM] [$name] Verrebbe cancellato ($(Format-Size $res.FreedBytes))"
            } elseif ($res.Deleted -gt 0 -and $res.Locked -eq 0) {
                Log "   [OK] [$name] Pulito ($(Format-Size $res.FreedBytes))"
            } elseif ($res.Locked -gt 0) {
                Log "   [i] [$name] $($res.Locked) elementi in uso (in coda al riavvio)"
            } else {
                Log "   [OK] [$name] Già pulito"
            }

            $totalFreed += $res.FreedBytes
            $totalFiles += $res.Deleted
            $totalScheduled += $res.Scheduled
        } catch { Log "   [!] ${name} : $($_.Exception.Message)" }
        Pump-UI
    }

    if ($totalScheduled -gt 0) {
        Log "   [i] $totalScheduled file di log bloccati verranno rimossi al riavvio."
    }

    $mb = [Math]::Round($totalFreed / 1MB, 2)
    Log ""; Log "[OK] Log: $(Format-Size $totalFreed)"; Log "==============================================================================================="; Log ""
    Update-Progress 45; Update-Status "[OK] Log puliti" $successColor; Flush-LogBuffer; Pump-UI
    return @{ MB = $mb; Files = $totalFiles }
}

#endregion

#region ===== PULIZIA BROWSER =====

function Do-CleanBrowserCache {
    [CmdletBinding()]
    param([switch]$DryRun)
    if ($script:isClosing -or (Test-Cancel)) { return @{ MB = 0; Files = 0 } }

    Log ""; Log "==============================================================================================="; Log "[>] PULIZIA CACHE BROWSER$(if ($DryRun) { ' [SIMULAZIONE]' } else { '' })"; Log "==============================================================================================="
    Update-Progress 50; Update-Status "[...] Pulizia Browser..." $maintColor; Flush-LogBuffer; Pump-UI

    if (-not $DryRun) {
        Log "[...] Chiusura forzata di browser e indicizzatore..."
        Flush-LogBuffer; Pump-UI
        Stop-AllBrowserAndIndexerProcesses
    }

    $browserConfigs = @()

    $chromeBase = "$env:LOCALAPPDATA\Google\Chrome\User Data"
    if (Test-Path -LiteralPath $chromeBase) {
        $chromeProfiles = Get-ChildItem -LiteralPath $chromeBase -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^Default$|^Profile' }
        foreach ($prof in $chromeProfiles) {
            $browserConfigs += @(
                @{ Path = "$($prof.FullName)\Cache"; Name = "Chrome Cache" },
                @{ Path = "$($prof.FullName)\Code Cache"; Name = "Chrome Code Cache" },
                @{ Path = "$($prof.FullName)\GPUCache"; Name = "Chrome GPU Cache" }
            )
        }
    }

    $edgeBase = "$env:LOCALAPPDATA\Microsoft\Edge\User Data"
    if (Test-Path -LiteralPath $edgeBase) {
        $edgeProfiles = Get-ChildItem -LiteralPath $edgeBase -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^Default$|^Profile' }
        foreach ($prof in $edgeProfiles) {
            $browserConfigs += @(
                @{ Path = "$($prof.FullName)\Cache"; Name = "Edge Cache" },
                @{ Path = "$($prof.FullName)\Code Cache"; Name = "Edge Code Cache" },
                @{ Path = "$($prof.FullName)\GPUCache"; Name = "Edge GPU Cache" }
            )
        }
    }

    $braveBase = "$env:LOCALAPPDATA\BraveSoftware\Brave-Browser\User Data"
    if (Test-Path -LiteralPath $braveBase) {
        $braveProfiles = Get-ChildItem -LiteralPath $braveBase -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^Default$|^Profile' }
        foreach ($prof in $braveProfiles) {
            $browserConfigs += @(
                @{ Path = "$($prof.FullName)\Cache"; Name = "Brave Cache" },
                @{ Path = "$($prof.FullName)\Code Cache"; Name = "Brave Code Cache" }
            )
        }
    }

    $firefoxBase = "$env:LOCALAPPDATA\Mozilla\Firefox\Profiles"
    if (Test-Path -LiteralPath $firefoxBase) {
        $firefoxProfiles = Get-ChildItem -LiteralPath $firefoxBase -Directory -ErrorAction SilentlyContinue
        foreach ($prof in $firefoxProfiles) {
            $browserConfigs += @(
                @{ Path = "$($prof.FullName)\cache2"; Name = "Firefox Cache" },
                @{ Path = "$($prof.FullName)\thumbnails"; Name = "Firefox Thumbnails" }
            )
        }
    }

    $operaBase = "$env:APPDATA\Opera Software\Opera Stable"
    if (Test-Path -LiteralPath $operaBase) {
        $browserConfigs += @(
            @{ Path = "$operaBase\Cache"; Name = "Opera Cache" },
            @{ Path = "$operaBase\Code Cache"; Name = "Opera Code Cache" }
        )
    }

    $totalFreed = [long]0; $totalFiles = 0; $foundAny = $false; $totalScheduled = 0
    foreach ($entry in $browserConfigs) {
        if (Test-Cancel) { return @{ MB = 0; Files = 0 } }
        $path = $entry.Path; $name = $entry.Name
        if (-not (Test-Path -LiteralPath $path)) { Pump-UI; continue }
        $foundAny = $true

        if ($DryRun) {
            $sz = Get-PathSizeBytes -Path $path
            Log "   [SIM] [$name] Verrebbe cancellato ($(Format-Size $sz))"
            $totalFreed += $sz; $totalFiles += 1
        } else {
            $res = Remove-ContentSafe -Path $path -KeepRoot:$true -ScheduleOnReboot:$true
            if ($res.Locked -eq 0) {
                Log "   [OK] [$name] Pulito ($(Format-Size $res.FreedBytes))"
            } else {
                Log "   [i] [$name] Parziale ($(Format-Size $res.FreedBytes)), $($res.Locked) in uso"
            }
            $totalFreed += $res.FreedBytes
            $totalFiles += $res.Deleted
            $totalScheduled += $res.Scheduled
        }
        Pump-UI
    }

    if ($totalScheduled -gt 0) {
        Log "   [i] $totalScheduled file di cache browser verranno rimossi al riavvio."
    }

    $mb = [Math]::Round($totalFreed / 1MB, 2)
    Log ""
    if ($foundAny) { Log "[OK] Browser: $(Format-Size $totalFreed)" } else { Log "[i] Nessun browser rilevato" }
    Log "==============================================================================================="; Log ""

    Update-Progress 60; Update-Status "[OK] Browser puliti" $successColor; Flush-LogBuffer; Pump-UI
    return @{ MB = $mb; Files = $totalFiles }
}

#endregion

#region ===== CESTINO =====

function Do-EmptyRecycleBin {
    [CmdletBinding()]
    param([switch]$DryRun)
    if ($script:isClosing -or (Test-Cancel)) { return @{ MB = 0; Files = 0 } }

    Log ""; Log "==============================================================================================="; Log "[>] SVUOTAMENTO CESTINO$(if ($DryRun) { ' [SIMULAZIONE]' } else { '' })"; Log "==============================================================================================="
    Update-Progress 65; Update-Status "[...] Svuotamento Cestino..." $maintColor; Flush-LogBuffer; Pump-UI

    $totalFreed = [long]0; $totalFiles = 0
    try {
        $shell = New-Object -ComObject Shell.Application
        $recycleBin = $shell.NameSpace(0x0a)
        $items = $recycleBin.Items()
        $count = $items.Count

        if ($count -eq 0) {
            Log "   [i] Cestino già vuoto"
        } else {
            if ($DryRun) {
                $est = [long]0
                foreach ($it in $items) {
                    try {
                        $sz = $it.ExtendedProperty("Size")
                        if ($sz) { $est += [long]$sz }
                    } catch { }
                }
                if ($est -le 0) { $est = $count * 1MB }
                Log "   [SIM] $count elementi da svuotare ($(Format-Size $est))"
                $totalFreed = $est; $totalFiles = $count
            } else {
                foreach ($it in $items) {
                    try {
                        $sz = $it.ExtendedProperty("Size")
                        if ($sz) { $totalFreed += [long]$sz }
                    } catch { }
                }
                Clear-RecycleBin -Force -ErrorAction SilentlyContinue
                Log "   [OK] Cestino svuotato ($count elementi)"
                $totalFiles = $count
            }
        }
    } catch { Log "   [!] Errore: $($_.Exception.Message)" }

    $mb = [Math]::Round($totalFreed / 1MB, 2)
    Log ""; Log "[OK] Cestino: $(Format-Size $totalFreed)"; Log "==============================================================================================="; Log ""
    Update-Progress 70; Update-Status "[OK] Cestino svuotato" $successColor; Flush-LogBuffer; Pump-UI
    return @{ MB = $mb; Files = $totalFiles }
}

#endregion

#region ===== WINDOWS OLD (DISM + ROBOCOPY FAST PURGE) =====

function Do-CleanWindowsOld {
    [CmdletBinding()]
    param([switch]$DryRun)
    if ($script:isClosing -or (Test-Cancel)) { return @{ MB = 0; Files = 0 } }
    if (-not $global:isAdmin) {
        Log ""; Log "[X] Richiesti privilegi amministrativi per pulire vecchie versioni Windows"
        return @{ MB = 0; Files = 0 }
    }

    Log ""; Log "==============================================================================================="; Log "[>] PULIZIA VECCHIE VERSIONI WINDOWS$(if ($DryRun) { ' [SIMULAZIONE]' } else { '' })"; Log "==============================================================================================="
    Update-Progress 75; Update-Status "[...] Pulizia componenti Windows (DISM)..." $warningColor; Flush-LogBuffer; Pump-UI

    $totalFreed = [long]0; $totalFiles = 0

    if (-not $DryRun) {
        Log "   [i] Pulizia componenti WinSxS tramite DISM..."
        Flush-LogBuffer; Pump-UI
        try {
            $dismRes = Invoke-SafeNativeProcess -FilePath "dism.exe" -Arguments "/Online /Cleanup-Image /StartComponentCleanup /Quiet" -TimeoutSeconds 900
            if ($dismRes.Cancelled) {
                Log "   [!] DISM interrotto dall'utente."
                return @{ MB = 0; Files = 0 }
            } elseif ($dismRes.TimedOut) {
                Log "   [!] DISM timeout raggiunto."
            } elseif ($dismRes.ExitCode -eq 0) {
                Log "   [OK] DISM StartComponentCleanup completato"
            } else {
                Log "   [~] DISM completato con codice: $($dismRes.ExitCode)"
            }
        } catch { Log "   [!] Errore DISM: $($_.Exception.Message)" }
    } else {
        Log "   [SIM] DISM /StartComponentCleanup verrebbe eseguito"
    }

    $oldPaths = @(
        @{ Path = "C:\Windows.old"; Name = "Windows.old" },
        @{ Path = "C:\Windows.old.000"; Name = "Windows.old.000" },
        @{ Path = "C:\Windows.old.001"; Name = "Windows.old.001" },
        @{ Path = "C:\$WINDOWS.~BT"; Name = "Windows Setup Temp" },
        @{ Path = "C:\$WINDOWS.~Q"; Name = "Windows Rollback" },
        @{ Path = "C:\$WINDOWS.~WS"; Name = "Windows Setup WS" }
    )

    $wuWasRunning = $false; $bitsWasRunning = $false
    if (-not $DryRun) {
        $wuWasRunning = Stop-ServiceIfExists -ServiceName "wuauserv" -Force
        $bitsWasRunning = Stop-ServiceIfExists -ServiceName "Bits" -Force
        Start-Sleep -Seconds 1
    }

    $foundAnyOld = $false
    foreach ($entry in $oldPaths) {
        if (Test-Cancel) { break }
        $path = $entry.Path; $name = $entry.Name
        if (-not (Test-Path -LiteralPath $path)) { Pump-UI; continue }
        $foundAnyOld = $true

        $sizeEstimate = Get-PathSizeBytes -Path $path
        Log ""; Log "   [!] Trovato: ${name} - $(Format-Size $sizeEstimate)"

        if ($DryRun) {
            Log "   [SIM] Verrebbe cancellato: $(Format-Size $sizeEstimate)"
            $totalFreed += $sizeEstimate; $totalFiles += 1
        } else {
            Log "   [...] Rimozione veloce in corso..."
            Flush-LogBuffer; Pump-UI

            Grant-FullAccessFast -Path $path -Recurse | Out-Null
            $res = Remove-ContentSafe -Path $path -KeepRoot:$false -ScheduleOnReboot:$true -SkipSizeCalc

            if (-not (Test-Path -LiteralPath $path)) {
                Log "   [OK] ${name} rimosso: $(Format-Size $sizeEstimate)"
                $totalFreed += $sizeEstimate
                $totalFiles += 1
            } else {
                Log "   [i] ${name}: rimosso parzialmente (file residui in coda al riavvio)"
                $totalFreed += [long]($sizeEstimate * 0.8)
            }
        }
        Pump-UI
    }

    if (-not $foundAnyOld -and -not $DryRun) {
        Log "   [i] Nessuna cartella Windows.old o setup temp trovata."
    }

    if ($global:isAdmin -and -not $DryRun) {
        $compPath = "$env:WINDIR\WinSxS\Backup"
        if (Test-Path -LiteralPath $compPath) {
            $sizeBefore = Get-PathSizeBytes -Path $compPath
            if ($sizeBefore -gt 1MB) {
                Log ""; Log "   [i] WinSxS Backup: $(Format-Size $sizeBefore) - pulizia in corso..."
                Flush-LogBuffer; Pump-UI
                Grant-FullAccessFast -Path $compPath -Recurse | Out-Null
                $ok = Clear-DirectoryFast -Path $compPath -TimeoutSeconds 180
                $rem = @(Get-ChildItem -LiteralPath $compPath -Force -ErrorAction SilentlyContinue)
                if ($rem.Count -eq 0) {
                    Log "   [OK] WinSxS Backup pulito: $(Format-Size $sizeBefore)"
                    $totalFreed += $sizeBefore
                } else {
                    Log "   [i] WinSxS Backup pulito parzialmente (residui bloccati)"
                    $totalFreed += [long]($sizeBefore * 0.8)
                }
            } else {
                Log "   [i] WinSxS Backup già pulito"
            }
        }
    }

    if (-not $DryRun) {
        Start-ServiceIfWasRunning -ServiceName "wuauserv" -WasRunning $wuWasRunning
        Start-ServiceIfWasRunning -ServiceName "Bits" -WasRunning $bitsWasRunning
    }

    $mb = [Math]::Round($totalFreed / 1MB, 2)
    Log ""; Log "[OK] Vecchie versioni: $(Format-Size $totalFreed)"
    Log "==============================================================================================="; Log ""
    Update-Progress 85; Update-Status "[OK] Versioni precedenti" $successColor; Flush-LogBuffer; Pump-UI
    return @{ MB = $mb; Files = $totalFiles }
}

#endregion

#region ===== WINDOWS UPDATE CACHE =====

function Do-CleanWindowsUpdate {
    [CmdletBinding()]
    param([switch]$DryRun)
    if ($script:isClosing -or (Test-Cancel)) { return @{ MB = 0; Files = 0 } }
    if (-not $global:isAdmin) {
        Log ""; Log "[X] Richiesti privilegi amministrativi"
        return @{ MB = 0; Files = 0 }
    }

    Log ""; Log "==============================================================================================="; Log "[>] PULIZIA WINDOWS UPDATE$(if ($DryRun) { ' [SIMULAZIONE]' } else { '' })"; Log "==============================================================================================="
    Update-Progress 90; Update-Status "[...] Pulizia Windows Update..." $maintColor; Flush-LogBuffer; Pump-UI

    $totalFreed = [long]0; $totalFiles = 0; $totalScheduled = 0

    # Non fermiamo dosvc con Stop-Service (causa avvisi); lo gestisce Delete-DeliveryOptimizationCache
    $services = @("wuauserv", "bits", "cryptsvc", "appidsvc")
    $serviceStates = @{}
    if (-not $DryRun) {
        foreach ($svc in $services) {
            $serviceStates[$svc] = Stop-ServiceIfExists -ServiceName $svc -Force
        }
        Start-Sleep -Seconds 3
    }

    $targets = @(
        @{ Path = "$env:WINDIR\SoftwareDistribution\Download"; Name = "WU Download"; KeepRoot = $true },
        @{ Path = "$env:WINDIR\SoftwareDistribution\DeliveryOptimization"; Name = "WU DeliveryOptimization"; KeepRoot = $true },
        @{ Path = "$env:WINDIR\SoftwareDistribution\DataStore\DataStore.edb"; Name = "WU DataStore"; KeepRoot = $false }
    )

    foreach ($entry in $targets) {
        if (Test-Cancel) { break }
        $path = $entry.Path; $name = $entry.Name; $keepRoot = $entry.KeepRoot
        if (-not (Test-Path -LiteralPath $path)) { Pump-UI; continue }

        if ($DryRun) {
            $sz = Get-PathSizeBytes -Path $path
            Log "   [SIM] [$name] Verrebbe cancellato ($(Format-Size $sz))"
            $totalFreed += $sz; $totalFiles += 1
        } else {
            $res = Remove-ContentSafe -Path $path -KeepRoot:$keepRoot -ScheduleOnReboot:$true
            if ($res.Locked -eq 0) {
                Log "   [OK] [$name] Pulito ($(Format-Size $res.FreedBytes))"
            } else {
                Log "   [i] [$name] $($res.Locked) elementi in uso (in coda al riavvio)"
            }
            $totalFreed += $res.FreedBytes
            $totalFiles += $res.Deleted
            $totalScheduled += $res.Scheduled
        }
        Pump-UI
    }

    # Pulizia cache Delivery Optimization in processo isolato: nessun output o avviso nella UI
    if (-not $DryRun -and (Get-Command Delete-DeliveryOptimizationCache -ErrorAction SilentlyContinue)) {
        try {
            Log "   [i] Pulizia cache Delivery Optimization..."
            Flush-LogBuffer; Pump-UI
            $psExe = if ($PSVersionTable.PSEdition -eq 'Core') { "pwsh.exe" } else { "powershell.exe" }
            $cmd = "Import-Module DeliveryOptimization -ErrorAction SilentlyContinue; `$ProgressPreference='SilentlyContinue'; Delete-DeliveryOptimizationCache -Force -ErrorAction SilentlyContinue | Out-Null"
            $doRes = Invoke-SafeNativeProcess -FilePath $psExe -Arguments "-NoProfile -ExecutionPolicy Bypass -Command `"$cmd`"" -TimeoutSeconds 120
            if ($doRes.ExitCode -eq 0) {
                Log "   [OK] Cache Delivery Optimization rimossa"
            } else {
                Log "   [i] Cache Delivery Optimization: completata con codice $($doRes.ExitCode)"
            }
        } catch {
            Log "   [!] Cache Delivery Optimization: $($_.Exception.Message)"
        }
    }

    if (-not $DryRun) {
        foreach ($svc in $services) {
            Start-ServiceIfWasRunning -ServiceName $svc -WasRunning $serviceStates[$svc]
        }
    }

    if ($totalScheduled -gt 0) {
        Log "   [i] $totalScheduled file di Windows Update verranno rimossi al riavvio."
    }

    $mb = [Math]::Round($totalFreed / 1MB, 2)
    Log ""; Log "[OK] Windows Update: $(Format-Size $totalFreed)"; Log "==============================================================================================="; Log ""
    Update-Progress 95; Update-Status "[OK] WU pulito" $successColor; Flush-LogBuffer; Pump-UI
    return @{ MB = $mb; Files = $totalFiles }
}

#endregion

#region ===== DISK CLEANUP (SILENZIOSO) =====

function Do-DiskCleanup {
    [CmdletBinding()]
    param(
        [switch]$IncludeSystemFiles,
        [switch]$FromCleanAll
    )
    if ($script:isClosing -or (Test-Cancel)) { return }
    if (-not $global:isAdmin) {
        Log ""; Log "[X] Richiesti privilegi amministrativi per Disk Cleanup"
        Update-Status "[!] Admin richiesto" $warningColor; Flush-LogBuffer; Update-Progress 100; Pump-UI; return
    }

    Log ""; Log "==============================================================================================="; Log "[>] DISK CLEANUP WINDOWS (MODALITÀ SILENZIOSA)"; Log "==============================================================================================="
    Update-Status "[...] Configurazione Disk Cleanup..." $maintColor; Flush-LogBuffer; Pump-UI

    try {
        Log "   [i] Pulizia dump di memoria e report errori..."
        Flush-LogBuffer; Pump-UI
        $dumpPaths = @(
            "$env:WINDIR\Minidump",
            "$env:LOCALAPPDATA\CrashDumps",
            "$env:PROGRAMDATA\Microsoft\Windows\WER\ReportQueue",
            "$env:PROGRAMDATA\Microsoft\Windows\WER\ReportArchive",
            "$env:PROGRAMDATA\Microsoft\Windows\WER\Temp"
        )
        foreach ($dp in $dumpPaths) {
            if (Test-Path -LiteralPath $dp) {
                [void](Remove-ContentSafe -Path $dp -KeepRoot:$true -ScheduleOnReboot:$false)
            }
        }
        $memDmp = "$env:WINDIR\MEMORY.DMP"
        if (Test-Path -LiteralPath $memDmp) {
            try { Remove-Item -LiteralPath $memDmp -Force -ErrorAction SilentlyContinue } catch { }
        }

        if (-not $FromCleanAll) {
            Log "   [i] Esecuzione pulizia completa categorie..."
            [void](Do-CleanTemp)
            [void](Do-CleanLogs)
            [void](Do-CleanWindowsUpdate)
            if ($IncludeSystemFiles) {
                [void](Do-CleanWindowsOld)
            }
        } else {
            Log "   [i] Categorie base già eseguite da Do-CleanAll; completati solo dump/WER."
        }

        Log "   [OK] Disk Cleanup silenzioso completato"
    } catch { Log "   [X] Errore: $($_.Exception.Message)" }

    Log "==============================================================================================="; Log ""
    Update-Progress 100; Update-Status "[OK] Disk Cleanup" $successColor; Flush-LogBuffer; Pump-UI
}

#endregion

#region ===== ANALISI DISCO =====

function Do-DiskAnalysis {
    [CmdletBinding()]
    param()
    if ($script:isClosing -or (Test-Cancel)) { return }

    Log ""; Log "==============================================================================================="; Log "[>] ANALISI SPAZIO DISCO"; Log "==============================================================================================="
    Update-Status "[...] Analisi Disco..." $maintColor; Flush-LogBuffer; Pump-UI

    $drives = Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3"
    $totalSizeAll = [double]0; $totalFreeAll = [double]0

    foreach ($drive in $drives) {
        if (Test-Cancel) { return }
        $size = [double]$drive.Size
        $free = [double]$drive.FreeSpace
        $totalSizeAll += $size
        $totalFreeAll += $free

        $sizeGB = [Math]::Round($size / 1GB, 2)
        $freeGB = [Math]::Round($free / 1GB, 2)
        $usedGB = [Math]::Round(($size - $free) / 1GB, 2)
        $percent = if ($size -gt 0) { [Math]::Round((($size - $free) / $size) * 100, 1) } else { 0 }

        $barLen = 20
        $filled = [Math]::Floor($percent / 100 * $barLen)
        $empty = $barLen - $filled
        $bar = "[$('#' * $filled)$('.' * $empty)]"

        Log "   $($drive.DeviceID) $bar $percent%"
        Log "      Usato: ${usedGB}GB | Libero: ${freeGB}GB | Totale: ${sizeGB}GB"
        if ($percent -gt 90) { Log "      [!] SPAZIO CRITICO!" }
        elseif ($percent -gt 75) { Log "      [!] Spazio basso" }
        Pump-UI
    }

    $totalSizeGB = [Math]::Round($totalSizeAll / 1GB, 2)
    $totalFreeGB = [Math]::Round($totalFreeAll / 1GB, 2)
    $totalUsedGB = [Math]::Round(($totalSizeAll - $totalFreeAll) / 1GB, 2)
    $totalPercent = if ($totalSizeAll -gt 0) { [Math]::Round((($totalSizeAll - $totalFreeAll) / $totalSizeAll) * 100, 1) } else { 0 }

    Log ""
    Log "   -------------------------------------------------"
    Log "   TOTALE: ${totalUsedGB}GB / ${totalSizeGB}GB ($totalPercent%)"
    Log "   LIBERO: ${totalFreeGB}GB"

    if ($totalPercent -gt 80) {
        Log ""
        Log "   -------------------------------------------------"
        Log "   SUGGERIMENTI:"
        Log "      -> Esegui pulizia completa per liberare spazio"
    }

    Log "==============================================================================================="; Log ""
    Update-Progress 100; Update-Status "[OK] Analisi disco" $successColor; Flush-LogBuffer; Pump-UI
}

#endregion

#region ===== PULIZIA COMPLETA =====

function Do-CleanAll {
    [CmdletBinding()]
    param(
        [switch]$DryRun,
        [switch]$SkipBrowser,
        [switch]$SkipWindowsOld,
        [switch]$IncludeDiskCleanup,
        [switch]$IncludeSystemFiles
    )
    if ($script:isClosing -or (Test-Cancel)) { return }

    $mode = if ($DryRun) { "SIMULAZIONE" } else { "REALE" }
    $results = @{}
    $startTime = Get-Date
    $totalSteps = 6 + $(if ($IncludeDiskCleanup -and -not $DryRun) { 1 } else { 0 })
    $step = 0

    Log ""
    Log "==============================================================================================="
    Log "                    PULIZIA COMPLETA SISTEMA - AVVIO [$mode]"
    Log "==============================================================================================="
    Log "[i] Fasi previste: $totalSteps"
    Log "[i] Avvio: $(Get-Date -Format 'HH:mm:ss')"
    Flush-LogBuffer; Pump-UI

    $nextStep = {
        param([string]$Title)
        $script:_puliziaStep = [int]$script:_puliziaStep + 1
        $s = [int]$script:_puliziaStep
        $pct = [int][Math]::Round(($s / [double]$totalSteps) * 100)
        Update-Progress $pct
        Update-Status "[...] Fase $s/$totalSteps : $Title" $fgColor
        Log ""
        Log "==============================================================================================="
        Log "[FASE $s/$totalSteps] $Title"
        Log "==============================================================================================="
        Flush-LogBuffer; Pump-UI
    }
    $script:_puliziaStep = 0

    & $nextStep "File Temporanei"
    $results["1. File Temporanei"] = Do-CleanTemp -DryRun:$DryRun
    if (Test-Cancel) { return }

    & $nextStep "Log e Report"
    $results["2. Log e Report"] = Do-CleanLogs -DryRun:$DryRun
    if (Test-Cancel) { return }

    if (-not $SkipBrowser) {
        & $nextStep "Cache Browser"
        $results["3. Cache Browser"] = Do-CleanBrowserCache -DryRun:$DryRun
    } else {
        & $nextStep "Cache Browser (saltato)"
    }
    if (Test-Cancel) { return }

    & $nextStep "Cestino"
    $results["4. Cestino"] = Do-EmptyRecycleBin -DryRun:$DryRun
    if (Test-Cancel) { return }

    & $nextStep "Windows Update"
    $results["5. Windows Update"] = Do-CleanWindowsUpdate -DryRun:$DryRun
    if (Test-Cancel) { return }

    if (-not $SkipWindowsOld) {
        & $nextStep "Vecchie Versioni Windows / DISM"
        $results["6. Vecchie Versioni"] = Do-CleanWindowsOld -DryRun:$DryRun
    } else {
        & $nextStep "Vecchie Versioni (saltato)"
    }
    if (Test-Cancel) { return }

    if ($IncludeDiskCleanup -and -not $DryRun) {
        & $nextStep "Disk Cleanup Extra"
        Do-DiskCleanup -IncludeSystemFiles:$IncludeSystemFiles -FromCleanAll
    }

    $elapsed = (Get-Date) - $startTime
    Update-Progress 100
    Update-Status "[OK] Pulizia completa terminata" $successColor
    Log ""
    Log "[i] Tempo impiegato: $([Math]::Round($elapsed.TotalSeconds, 1)) secondi"
    Show-CleanupReport -Results $results -DryRun:$DryRun
    Log "==============================================================================================="
    Log "[OK] PULIZIA COMPLETA TERMINATA CON SUCCESSO"
    Log "     Fine: $(Get-Date -Format 'HH:mm:ss') | Durata: $([Math]::Round($elapsed.TotalSeconds, 1))s"
    Log "==============================================================================================="
    Log ""
    Flush-LogBuffer; Pump-UI
}

#endregion

#region ===== REPORT =====

function Show-CleanupReport {
    param([hashtable]$Results, [switch]$DryRun)

    Log ""
    Log "==============================================================================================="
    Log "                              REPORT PULIZIA"
    if ($DryRun) { Log "                         [MODALITA SIMULAZIONE]" }
    Log "==============================================================================================="
    Log "  Categoria                    Spazio          File"
    Log "  ---------------------------- --------------- ----------------"

    $totalMB = [double]0; $totalFiles = 0
    foreach ($key in ($Results.Keys | Sort-Object)) {
        $val = $Results[$key]
        $mb = [double]$val.MB
        $files = [int]$val.Files
        $totalMB += $mb; $totalFiles += $files

        $sizeStr = "{0,14} MB" -f [Math]::Round($mb, 2)
        $fileStr = "{0,16} file" -f $files
        $nameStr = "{0,-28}" -f $key.Substring(0, [Math]::Min($key.Length, 28))
        Log "  $nameStr $sizeStr $fileStr"
    }

    Log "==============================================================================================="
    $totalSizeStr = "{0,14} MB" -f [Math]::Round($totalMB, 2)
    $totalFileStr = "{0,16} file" -f $totalFiles
    Log ("  {0,-28} {1} {2}" -f "TOTALE", $totalSizeStr, $totalFileStr)
    if ($totalMB -ge 1024) {
        Log "                                         ~ $([Math]::Round($totalMB/1024, 2)) GB"
    }
    Log "==============================================================================================="
    Log ""
}

#endregion

#region ===== EXPORT =====

Export-ModuleMember -Function @(
    'Do-CleanTemp',
    'Do-CleanLogs',
    'Do-CleanBrowserCache',
    'Do-EmptyRecycleBin',
    'Do-CleanWindowsOld',
    'Do-CleanWindowsUpdate',
    'Do-DiskCleanup',
    'Do-DiskAnalysis',
    'Do-CleanAll',
    'Show-CleanupReport'
)

#endregion
