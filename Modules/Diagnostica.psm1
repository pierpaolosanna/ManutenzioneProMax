# ============================================================
# DIAGNOSTICA.psm1 - Diagnostica completa sistema
# Versione: 2.1.0 - AGGIUNTA Do-HealthScore (16 FUNZIONI)
# ============================================================

#region ===== HELPER =====

if (-not (Get-Command Test-Cancel -ErrorAction SilentlyContinue)) {
    function Test-Cancel {
        if ($global:isClosing -eq $true) { return $true }
        if (Get-Variable -Name global:Cancel -Scope Global -ErrorAction SilentlyContinue) {
            return [bool]$global:Cancel
        }
        return $false
    }
}

function Get-SafeColor {
    param([string]$Name, [string]$Fallback = "White")
    $v = Get-Variable -Name $Name -Scope Global -ErrorAction SilentlyContinue
    if ($v -and $null -ne $v.Value) { return $v.Value }
    return $Fallback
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
            if (Test-Cancel) {
                $cancelled = $true
                try { $proc.Kill() } catch { }
                break
            }
            if ($timeoutMs -gt 0 -and $elapsedMs -ge $timeoutMs) {
                $timedOut = $true
                try { $proc.Kill() } catch { }
                break
            }
            Pump-UI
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

function Format-BytesLocal {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return "{0:N2} GB" -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return "{0:N1} MB" -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return "{0:N0} KB" -f ($Bytes / 1KB) }
    return "{0:N0} B" -f $Bytes
}

#endregion

#region ===== FUNZIONI DIAGNOSTICHE BASE =====

function Do-SystemInfo {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Sistema..." (Get-SafeColor "infoColor" "Cyan")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Info Sistema"; Log "==============================================================================================="
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
        $cpu = Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
        $ram = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction SilentlyContinue)
        $gpus = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue)
        $disks = @(Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction SilentlyContinue)
        Pump-UI

        Log " OS         : $($os.Caption) ($($os.Version))"
        Log " Architettura: $($os.OSArchitecture)"
        if ($cs) {
            Log " Hostname   : $($cs.Name) | Dominio: $($cs.Domain)"
            Log " Produttore : $($cs.Manufacturer) $($cs.Model)"
        }
        if ($cpu) {
            $cores = $cpu.NumberOfCores
            $logical = $cpu.NumberOfLogicalProcessors
            Log " CPU        : $($cpu.Name.Trim())"
            Log " Core/Thread: ${cores} / ${logical}"
        }
        if ($ram.Count -gt 0) {
            $ramTotal = ($ram | Measure-Object -Property Capacity -Sum).Sum
            $ramGB = [Math]::Round($ramTotal / 1GB, 1)
            $ramSpeed = ($ram | Select-Object -First 1).Speed
            Log " RAM        : ${ramGB} GB (${ramSpeed} MHz)"
        } else {
            Log " RAM        : N/D"
        }
        if ($gpus.Count -gt 0) {
            foreach ($g in $gpus) {
                if ($g.Name) { Log " GPU        : $($g.Name.Trim())" }
            }
        }
        Log ""
        Log " Unità disco:"
        foreach ($d in $disks) {
            $f = [Math]::Round($d.FreeSpace / 1GB, 1)
            $t = [Math]::Round($d.Size / 1GB, 1)
            $u = [Math]::Round(($d.Size - $d.FreeSpace) / 1GB, 1)
            $pct = if ($d.Size -gt 0) { [Math]::Round((($d.Size - $d.FreeSpace) / $d.Size) * 100, 0) } else { 0 }
            Log "   $($d.DeviceID) Usato ${u}/${t} GB (${pct}%) | Libero ${f} GB"
        }
    } catch {
        Log "[X] Errore Info Sistema: $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Sistema" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

function Do-BatteryReport {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Batteria..." (Get-SafeColor "infoColor" "Cyan")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Report Batteria"; Log "==============================================================================================="
    try {
        $bat = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue
        if (-not $bat) {
            Log "[i] Nessuna batteria rilevata (sistema desktop o alimentazione fissa)."
            Log "==============================================================================================="; Log ""
            Update-Progress 100
            Update-Status "[OK] Batteria (assente)" (Get-SafeColor "successColor" "Green")
            Flush-LogBuffer; Pump-UI
            return
        }

        $tempBase = if ($global:tempDir -and (Test-Path $global:tempDir)) { $global:tempDir } else { $env:TEMP }
        $rp = Join-Path $tempBase ("battery-report_" + (Get-Date -Format "yyyyMMdd_HHmmss") + ".html")

        Log "[...] Generazione report tramite powercfg..."
        Flush-LogBuffer; Pump-UI

        $res = Invoke-SafeNativeProcess -FilePath "powercfg.exe" -Arguments "/batteryreport /output `"$rp`"" -TimeoutSeconds 60
        if (Test-Path -LiteralPath $rp) {
            $size = (Get-Item -LiteralPath $rp).Length
            Log "[OK] Report generato: $rp ($(Format-BytesLocal $size))"
            try { Start-Process -FilePath $rp } catch { Log "[!] Impossibile aprire automaticamente il report." }
        } else {
            Log "[!] powercfg non ha generato il report (codice: $($res.ExitCode))."
            if ($res.Error) { Log "    Dettaglio: $($res.Error.Trim())" }
        }
    } catch {
        Log "[X] Errore batteria: $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Batteria" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

function Do-Uptime {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Uptime..." (Get-SafeColor "infoColor" "Cyan")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Uptime Sistema"; Log "==============================================================================================="
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $boot = $os.LastBootUpTime
        $up = (Get-Date) - $boot
        Log " Avvio      : $($boot.ToString('dd/MM/yyyy HH:mm:ss'))"
        Log " Uptime     : $($up.Days) giorni, $($up.Hours) ore, $($up.Minutes) minuti"
        if ($up.Days -gt 7) {
            Log " [!] Sistema acceso da più di 7 giorni: riavvio consigliato."
        } else {
            Log " [OK] Uptime regolare."
        }
    } catch {
        Log "[X] Errore Uptime: $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Uptime" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

function Do-TopProcesses {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Processi..." (Get-SafeColor "cpuColor" "Yellow")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Top Processi (CPU / RAM)"; Log "==============================================================================================="
    try {
        $procs = Get-Process -ErrorAction SilentlyContinue | Where-Object { $null -ne $_.CPU -and $_.CPU -gt 0 }
        $procs = $procs | Sort-Object CPU -Descending | Select-Object -First 12

        if ($procs.Count -eq 0) {
            Log " [i] Nessun processo con tempo CPU registrato."
        } else {
            Log (" {0,-28} {1,10} {2,10}" -f "Processo", "CPU (s)", "RAM (MB)")
            Log " ------------------------------------------------------"
            foreach ($p in $procs) {
                $cpuSec = [Math]::Round($p.CPU, 1)
                $ramMB = [Math]::Round($p.WorkingSet64 / 1MB, 1)
                Log (" {0,-28} {1,10} {2,10}" -f $p.ProcessName, $cpuSec, $ramMB)
            }
        }
    } catch {
        Log "[X] Errore Processi: $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Processi" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

function Do-StartupPrograms {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Startup..." (Get-SafeColor "cpuColor" "Yellow")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Programmi di Avvio (Startup)"; Log "==============================================================================================="
    $found = 0
    $regPaths = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run",
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce",
        "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run",
        "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce"
    )

    foreach ($rp in $regPaths) {
        try {
            if (Test-Path $rp) {
                $props = Get-ItemProperty -Path $rp -ErrorAction SilentlyContinue
                if ($props) {
                    $props.PSObject.Properties | Where-Object { $_.Name -notmatch '^PS' } | ForEach-Object {
                        $val = [string]$_.Value
                        if ($val.Length -gt 70) { $val = $val.Substring(0, 67) + "..." }
                        Log " [Reg] $($_.Name) -> $val"
                        $found++
                    }
                }
            }
        } catch { }
        Pump-UI
    }

    $startupFolders = @(
        "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\Startup",
        "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\Startup"
    )
    foreach ($sf in $startupFolders) {
        try {
            if (Test-Path -LiteralPath $sf) {
                $files = @(Get-ChildItem -LiteralPath $sf -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne "desktop.ini" })
                foreach ($f in $files) {
                    Log " [Dir] $($f.Name) ($(Format-BytesLocal $f.Length))"
                    $found++
                }
            }
        } catch { }
        Pump-UI
    }

    if ($found -eq 0) {
        Log " [i] Nessun programma di avvio trovato."
    } else {
        Log ""; Log " [OK] Totale voci di avvio: $found"
    }

    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Startup" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

function Do-DiskSpace {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Disco..." (Get-SafeColor "maintColor" "Yellow")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Analisi Spazio Cartelle"; Log "==============================================================================================="
    try {
        $up = $env:USERPROFILE
        $fl = @(
            "$up\Downloads",
            "$up\Desktop",
            "$up\Documents",
            "$up\Videos",
            "$up\Pictures",
            "$up\AppData\Local",
            "${env:SystemDrive}\Windows",
            "${env:SystemDrive}\Program Files",
            "${env:SystemDrive}\Program Files (x86)"
        )
        $res = @()
        foreach ($f in $fl) {
            if (Test-Cancel) { return }
            if (Test-Path -LiteralPath $f) {
                try {
                    $sz = (Get-ChildItem -LiteralPath $f -Recurse -Force -ErrorAction SilentlyContinue |
                           Measure-Object -Property Length -Sum -ErrorAction SilentlyContinue).Sum
                    if ($null -eq $sz) { $sz = [long]0 }
                    $res += [pscustomobject]@{ P = $f; S = [long]$sz }
                } catch { }
            }
            Pump-UI
        }

        $res = $res | Sort-Object S -Descending
        foreach ($r in $res) {
            $dispPath = if ($r.P.StartsWith($up, [System.StringComparison]::OrdinalIgnoreCase)) {
                $r.P.Replace($up, "~")
            } else {
                $r.P
            }
            $d = Format-BytesLocal $r.S
            Log (" {0,-42} {1,10}" -f $dispPath, $d)
        }
        if ($res.Count -eq 0) {
            Log " [i] Nessuna cartella analizzata."
        }
    } catch {
        Log "[X] Errore Analisi Disco: $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Disco" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

function Do-ServiceStatus {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Servizi..." (Get-SafeColor "infoColor" "Cyan")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Stato Servizi Chiave"; Log "==============================================================================================="
    $svcs = @(
        @{ N = "wuauserv"; D = "Windows Update" },
        @{ N = "WinDefend"; D = "Windows Defender" },
        @{ N = "mpssvc";   D = "Windows Firewall" },
        @{ N = "BITS";     D = "Background Intelligent Transfer" },
        @{ N = "Dnscache"; D = "DNS Client" },
        @{ N = "EventLog"; D = "Windows Event Log" },
        @{ N = "CryptSvc"; D = "Cryptographic Services" },
        @{ N = "Schedule"; D = "Task Scheduler" }
    )
    foreach ($svc in $svcs) {
        try {
            $s = Get-Service -Name $svc.N -ErrorAction Stop
            $st = if ($s.Status -eq "Running") { "[OK]" } else { "[--]" }
            Log (" {0} {1,-36} Stato: {2}" -f $st, $svc.D, $s.Status)
        } catch {
            Log (" [??] {0,-36} Non trovato" -f $svc.D)
        }
        Pump-UI
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Servizi" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

#endregion

#region ===== FUNZIONI DIAGNOSTICHE AVANZATE =====

function Do-DiskHealth {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Salute Dischi..." (Get-SafeColor "infoColor" "Cyan")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Salute Dischi (SMART / Storage)"; Log "==============================================================================================="
    try {
        $phys = @(Get-PhysicalDisk -ErrorAction SilentlyContinue)
        if ($phys.Count -gt 0) {
            foreach ($d in $phys) {
                if (Test-Cancel) { return }
                $sizeGB = [Math]::Round($d.Size / 1GB, 1)
                $health = $d.HealthStatus
                $media = $d.MediaType
                $bus = $d.BusType
                $usage = $d.Usage
                Log ""
                Log " Disco      : $($d.FriendlyName)"
                Log " Tipo/Bus   : ${media} / ${bus} | Uso: ${usage}"
                Log " Dimensione : ${sizeGB} GB"
                Log " Salute     : ${health} | Stato: $($d.OperationalStatus)"
                try {
                    $rel = Get-StorageReliabilityCounter -PhysicalDisk $d -ErrorAction SilentlyContinue
                    if ($rel) {
                        if ($null -ne $rel.Temperature) { Log " Temperatura: $($rel.Temperature) °C" }
                        if ($null -ne $rel.Wear)        { Log " Usura      : $($rel.Wear) %" }
                        if ($null -ne $rel.PowerOnHours){ Log " Ore acceso : $($rel.PowerOnHours) h" }
                        if ($null -ne $rel.ReadErrorsTotal)  { Log " Errori lett: $($rel.ReadErrorsTotal)" }
                        if ($null -ne $rel.WriteErrorsTotal) { Log " Errori scri: $($rel.WriteErrorsTotal)" }
                    }
                } catch { }
                Pump-UI
            }
        } else {
            Log "[i] Get-PhysicalDisk non disponibile, uso WMI Win32_DiskDrive..."
            $disks = @(Get-CimInstance Win32_DiskDrive -ErrorAction SilentlyContinue)
            if ($disks.Count -eq 0) {
                Log "[!] Nessun disco fisico rilevato."
            } else {
                foreach ($d in $disks) {
                    $szGB = if ($d.Size) { [Math]::Round($d.Size / 1GB, 1) } else { 0 }
                    Log " Modello : $($d.Model) | Dimensione: ${szGB} GB | Stato: $($d.Status)"
                }
            }
        }

        try {
            $predict = @(Get-CimInstance -Namespace root\wmi -ClassName MSStorageDriver_FailurePredictStatus -ErrorAction SilentlyContinue)
            foreach ($p in $predict) {
                $predictFail = if ($p.PredictFailure) { "POSSIBILE GUASTO" } else { "OK" }
                Log " SMART Predict: $($p.InstanceName) -> $predictFail"
            }
        } catch { }
    } catch {
        Log "[X] Errore Salute Dischi: $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Salute Dischi" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

function Do-EventLogCheck {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Controllo Log Eventi..." (Get-SafeColor "infoColor" "Cyan")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Log Eventi (Errori/Critici ultimi 7 giorni)"; Log "==============================================================================================="
    try {
        $since = (Get-Date).AddDays(-7)
        $logs = @("System", "Application")
        $totalFound = 0

        foreach ($logName in $logs) {
            if (Test-Cancel) { return }
            Log ""
            Log " --- Log: $logName ---"
            try {
                $events = @(Get-WinEvent -FilterHashtable @{
                    LogName   = $logName
                    Level     = 1, 2
                    StartTime = $since
                } -MaxEvents 15 -ErrorAction SilentlyContinue)

                if ($events.Count -eq 0) {
                    Log " [OK] Nessun errore critico negli ultimi 7 giorni."
                } else {
                    $totalFound += $events.Count
                    foreach ($ev in $events) {
                        $timeStr = $ev.TimeCreated.ToString("dd/MM HH:mm")
                        $msg = ""
                        if ($ev.Message) {
                            $msg = ($ev.Message -split "`r?`n")[0]
                            if ($msg.Length -gt 85) { $msg = $msg.Substring(0, 82) + "..." }
                        }
                        Log (" [{0}] Id:{1,-6} {2,-22} {3}" -f $timeStr, $ev.Id, $ev.ProviderName, $msg)
                        Pump-UI
                    }
                }
            } catch {
                Log " [!] Impossibile leggere $logName : $($_.Exception.Message)"
            }
            Pump-UI
        }

        Log ""
        if ($totalFound -eq 0) {
            Log "[OK] Nessun evento critico o errore rilevante negli ultimi 7 giorni."
        } else {
            Log "[i] Totale eventi critici/errore mostrati: $totalFound (limite 15 per log)."
        }
    } catch {
        Log "[X] Errore Log Eventi: $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Log Eventi" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

function Do-DefenderStatus {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Windows Defender..." (Get-SafeColor "infoColor" "Cyan")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Stato Windows Defender / Antivirus"; Log "==============================================================================================="
    try {
        $mp = $null
        if (Get-Command Get-MpComputerStatus -ErrorAction SilentlyContinue) {
            try { $mp = Get-MpComputerStatus -ErrorAction SilentlyContinue } catch { }
        }
        if (-not $mp) {
            try {
                $mp = Get-CimInstance -Namespace "root/Microsoft/Windows/Defender" -ClassName "MSFT_MpComputerStatus" -ErrorAction SilentlyContinue
            } catch { }
        }

        if (-not $mp) {
            Log "[!] Modulo Defender non disponibile su questo sistema."
            try {
                $svc = Get-Service -Name "WinDefend" -ErrorAction SilentlyContinue
                if ($svc) { Log " Servizio WinDefend: $($svc.Status)" }
            } catch { }
        } else {
            $avEnabled = $mp.AntivirusEnabled
            $rtp = $mp.RealTimeProtectionEnabled
            $bm = $mp.BehaviorMonitorEnabled
            $sigVer = $mp.AntivirusSignatureVersion
            $sigAge = $mp.AntivirusSignatureAge
            $lastScan = $mp.QuickScanEndTime

            Log " Antivirus attivo       : $avEnabled"
            Log " Protezione real-time   : $rtp"
            Log " Monitor comportamentale: $bm"
            Log " Firma antivirus        : $sigVer (età: ${sigAge} giorni)"
            if ($lastScan) { Log " Ultima scansione veloce: $($lastScan.ToString('dd/MM/yyyy HH:mm'))" }

            if ($avEnabled -eq $true -and $rtp -eq $true) {
                Log " [OK] Protezione attiva e aggiornata."
            } else {
                Log " [!] Attenzione: una o più protezioni risultano disattivate."
            }
        }
    } catch {
        Log "[X] Errore Defender: $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Defender" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

function Do-BitLockerStatus {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] BitLocker..." (Get-SafeColor "infoColor" "Cyan")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Stato Crittografia BitLocker"; Log "==============================================================================================="
    try {
        if (Get-Command Get-BitLockerVolume -ErrorAction SilentlyContinue) {
            $vols = @(Get-BitLockerVolume -ErrorAction SilentlyContinue)
            if ($vols.Count -eq 0) {
                Log "[i] Nessun volume BitLocker rilevato."
            } else {
                foreach ($v in $vols) {
                    Log " Volume: $($v.MountPoint)"
                    Log "   Stato protezione : $($v.ProtectionStatus)"
                    Log "   Stato crittogr.  : $($v.VolumeStatus)"
                    Log "   Percentuale      : $($v.EncryptionPercentage)%"
                    Log "   Metodo          : $($v.EncryptionMethod)"
                    Pump-UI
                }
            }
        } else {
            Log "[i] Cmdlet BitLocker non disponibile, uso manage-bde..."
            $res = Invoke-SafeNativeProcess -FilePath "manage-bde.exe" -Arguments "-status" -TimeoutSeconds 30
            $lines = @()
            if ($res.Output) { $lines += ($res.Output -split "`r?`n") }
            if ($res.Error)  { $lines += ($res.Error  -split "`r?`n") }

            $filtered = $lines | Where-Object {
                $_.Trim() -and ($_ -match "Volume|Conversion|Protection|Percentage|Size|BitLocker|Stato|Protezione|Crittografia")
            }
            if ($filtered.Count -eq 0) {
                Log "[i] Nessun dato BitLocker disponibile."
            } else {
                foreach ($l in ($filtered | Select-Object -First 40)) {
                    Log "  $($l.Trim())"
                }
            }
        }
    } catch {
        Log "[X] Errore BitLocker: $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] BitLocker" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

function Do-PagefileStatus {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Memoria Virtuale..." (Get-SafeColor "infoColor" "Cyan")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Memoria Virtuale (Pagefile)"; Log "==============================================================================================="
    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
        $usage = @(Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue)
        $setting = @(Get-CimInstance Win32_PageFileSetting -ErrorAction SilentlyContinue)

        if ($os) {
            $totalRamMB = [Math]::Round($os.TotalVisibleMemorySize / 1KB, 0)
            $freeRamMB  = [Math]::Round($os.FreePhysicalMemory / 1KB, 0)
            Log " RAM fisica : ${totalRamMB} MB totali | ${freeRamMB} MB liberi"
        }

        if ($cs) {
            Log " Gestione automatica pagefile: $($cs.AutomaticManagedPagefile)"
        }

        if ($usage.Count -gt 0) {
            Log ""
            foreach ($u in $usage) {
                Log " File: $($u.Name)"
                Log "   Allocato : $($u.AllocatedBaseSize) MB"
                Log "   In uso   : $($u.CurrentUsage) MB"
                Log "   Picco    : $($u.PeakUsage) MB"
                Pump-UI
            }
        } elseif ($setting.Count -gt 0) {
            Log ""
            foreach ($s in $setting) {
                Log " Configurato: $($s.Name) | Iniziale: $($s.InitialSize) MB | Massimo: $($s.MaximumSize) MB"
            }
        } else {
            Log ""
            if ($cs -and $cs.AutomaticManagedPagefile) {
                Log " [OK] Pagefile gestito automaticamente da Windows (nessuna voce attiva al momento)."
            } else {
                Log " [!] Nessun pagefile configurato o attivo."
            }
        }
    } catch {
        Log "[X] Errore Memoria Virtuale: $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Memoria Virtuale" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

function Do-RestorePoints {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Punti Ripristino..." (Get-SafeColor "infoColor" "Cyan")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Punti di Ripristino Sistema"; Log "==============================================================================================="
    try {
        $srKey = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore"
        $disabled = $null
        if (Test-Path $srKey) {
            $props = Get-ItemProperty -Path $srKey -ErrorAction SilentlyContinue
            if ($null -ne $props.DisableSR) { $disabled = ($props.DisableSR -eq 1) }
        }

        $points = @()
        try {
            if (Get-Command Get-ComputerRestorePoint -ErrorAction SilentlyContinue) {
                $points = @(Get-ComputerRestorePoint -ErrorAction SilentlyContinue)
            } else {
                $points = @(Get-CimInstance -Namespace "root/default" -ClassName "SystemRestore" -ErrorAction SilentlyContinue)
            }
        } catch { }

        if ($disabled -eq $true) {
            Log " [!] Protezione sistema (Ripristino configurazione di sistema) DISATTIVATA."
        } elseif ($disabled -eq $false) {
            Log " [OK] Protezione sistema ATTIVA."
        }

        Log ""
        if ($points.Count -eq 0) {
            Log " [i] Nessun punto di ripristino presente nel sistema."
            Log "     Suggerimento: abilita Protezione sistema e crea un punto prima di modifiche importanti."
        } else {
            Log " Punti di ripristino trovati: $($points.Count)"
            Log (" {0,-10} {1,-20} {2}" -f "Seq", "Data", "Descrizione")
            Log " ----------------------------------------------------------"
            foreach ($pt in ($points | Sort-Object CreationTime -Descending | Select-Object -First 15)) {
                $seq = $pt.SequenceNumber
                $ct = $pt.CreationTime
                $ctStr = if ($ct -is [datetime]) { $ct.ToString("dd/MM/yyyy HH:mm") } else { "$ct" }
                $desc = [string]$pt.Description
                if ($desc.Length -gt 45) { $desc = $desc.Substring(0, 42) + "..." }
                Log (" {0,-10} {1,-20} {2}" -f $seq, $ctStr, $desc)
                Pump-UI
            }
        }
    } catch {
        Log "[X] Errore Punti Ripristino: $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Punti Ripristino" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

function Do-SystemFileCheck {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Integrità Sistema..." (Get-SafeColor "infoColor" "Cyan")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Verifica Integrità Sistema (DISM CheckHealth + SFC Verify)"; Log "==============================================================================================="

    if (-not $global:isAdmin) {
        Log "[!] Privilegi di amministratore richiesti per verificare l'integrità del sistema."
        Log "==============================================================================================="; Log ""
        Update-Progress 100
        Update-Status "[!] Admin richiesto" (Get-SafeColor "warningColor" "Yellow")
        Flush-LogBuffer; Pump-UI
        return
    }

    try {
        Log "[...] 1/2: DISM /Online /Cleanup-Image /CheckHealth..."
        Flush-LogBuffer; Pump-UI
        $dism = Invoke-SafeNativeProcess -FilePath "dism.exe" -Arguments "/Online /Cleanup-Image /CheckHealth" -TimeoutSeconds 300
        $dismText = ($dism.Output + "`n" + $dism.Error)
        if ($dismText -match "(?i)No component store corruption detected|Nessuna corruzione") {
            Log " [OK] Archivio componenti Windows integro."
        } elseif ($dismText -match "(?i)repairable|riparabile") {
            Log " [!] Archivio componenti riparabile (eseguire DISM /RestoreHealth)."
        } elseif ($dism.ExitCode -eq 0) {
            Log " [OK] DISM CheckHealth completato (codice 0)."
        } else {
            Log " [!] DISM CheckHealth terminato con codice: $($dism.ExitCode)"
            if ($dism.TimedOut) { Log "     Timeout raggiunto." }
        }

        if (Test-Cancel) { return }

        Log ""
        Log "[...] 2/2: SFC /VERIFYONLY (sola lettura, nessuna riparazione)..."
        Flush-LogBuffer; Pump-UI
        $sfc = Invoke-SafeNativeProcess -FilePath "sfc.exe" -Arguments "/VERIFYONLY" -TimeoutSeconds 600
        $sfcText = ($sfc.Output + "`n" + $sfc.Error)

        if ($sfcText -match "(?i)Windows Resource Protection did not find any integrity violations|Nessuna violazione di integrità") {
            Log " [OK] SFC: nessuna violazione di integrità rilevata."
        } elseif ($sfcText -match "(?i)Windows Resource Protection found corrupt files|ha trovato file danneggiati") {
            Log " [!] SFC ha rilevato file danneggiati: eseguire SFC /SCANNOW per riparare."
        } elseif ($sfc.ExitCode -eq 0) {
            Log " [OK] SFC /VERIFYONLY completato."
        } else {
            Log " [!] SFC terminato con codice: $($sfc.ExitCode)"
            if ($sfc.TimedOut) { Log "     Timeout raggiunto." }
        }
    } catch {
        Log "[X] Errore Integrità Sistema: $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Integrità Sistema" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

function Do-WindowsUpdateStatus {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Windows Update..." (Get-SafeColor "infoColor" "Cyan")
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] Stato Windows Update"; Log "==============================================================================================="
    try {
        Log " Servizi:"
        foreach ($sn in @("wuauserv", "bits", "dosvc", "TrustedInstaller")) {
            try {
                $s = Get-Service -Name $sn -ErrorAction Stop
                Log ("   {0,-18} : {1}" -f $sn, $s.Status)
            } catch {
                Log ("   {0,-18} : Non trovato" -f $sn)
            }
        }
        Pump-UI

        Log ""
        $rebootPending = $false
        $pendingKeys = @(
            "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired",
            "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending"
        )
        foreach ($pk in $pendingKeys) {
            if (Test-Path $pk) { $rebootPending = $true }
        }
        try {
            $pfro = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager" -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
            if ($pfro) { $rebootPending = $true }
        } catch { }

        if ($rebootPending) {
            Log " [i] Riavvio in sospeso: SI (sono presenti aggiornamenti in attesa di riavvio)."
        } else {
            Log " [OK] Riavvio in sospeso: NO"
        }

        Log ""
        Log " Ultimi aggiornamenti installati:"
        try {
            $hotfixes = @(Get-HotFix -ErrorAction SilentlyContinue | Sort-Object InstalledOn -Descending | Select-Object -First 10)
            if ($hotfixes.Count -eq 0) {
                Log "   [i] Nessun hotfix elencato da Get-HotFix."
            } else {
                foreach ($hf in $hotfixes) {
                    $dt = if ($hf.InstalledOn) { $hf.InstalledOn.ToString("dd/MM/yyyy") } else { "N/D" }
                    Log ("   {0,-12} {1,-12} {2}" -f $hf.HotFixID, $dt, $hf.Description)
                }
            }
        } catch {
            Log "   [!] Impossibile leggere Get-HotFix: $($_.Exception.Message)"
        }
        Pump-UI

        Log ""
        Log " Ricerca aggiornamenti disponibili (timeout 45s)..."
        Flush-LogBuffer; Pump-UI

        $psExe = if ($PSVersionTable.PSEdition -eq 'Core') { "pwsh.exe" } else { "powershell.exe" }
        $innerScript = @'
try {
    $session = New-Object -ComObject Microsoft.Update.Session
    $searcher = $session.CreateUpdateSearcher()
    $result = $searcher.Search("IsInstalled=0 and Type='Software'")
    Write-Output ("COUNT=" + $result.Updates.Count)
} catch {
    Write-Output ("ERR=" + $_.Exception.Message)
}
'@
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($innerScript))
        $wuRes = Invoke-SafeNativeProcess -FilePath $psExe -Arguments "-NoProfile -EncodedCommand $encoded" -TimeoutSeconds 45

        if ($wuRes.Cancelled) {
            Log " [i] Ricerca interrotta dall'utente."
        } elseif ($wuRes.TimedOut) {
            Log " [!] Ricerca Windows Update scaduta (timeout 45s)."
        } else {
            $outStr = ($wuRes.Output + "`n" + $wuRes.Error)
            if ($outStr -match "COUNT=(\d+)") {
                $cnt = [int]$Matches[1]
                if ($cnt -eq 0) {
                    Log " [OK] Nessun aggiornamento software in sospeso."
                } else {
                    Log " [!] Aggiornamenti software disponibili: $cnt"
                }
            } elseif ($outStr -match "ERR=(.+)") {
                Log " [!] Ricerca WU non riuscita: $($Matches[1].Trim())"
            } else {
                Log " [i] Ricerca WU completata (esito non determinabile automaticamente)."
            }
        }
    } catch {
        Log "[X] Errore Windows Update Status: $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Windows Update" (Get-SafeColor "successColor" "Green")
    Flush-LogBuffer; Pump-UI
}

#endregion

#region ===== HEALTH SCORE =====

function Do-HealthScore {
    if ($script:isClosing -or (Test-Cancel)) { return }
    Update-Status "[...] Calcolo Health Score..." (Get-SafeColor "infoColor" "Cyan")
    Update-Progress 5
    Flush-LogBuffer; Pump-UI

    Log ""; Log "==============================================================================================="; Log "[>] HEALTH SCORE - VALUTAZIONE SALUTE SISTEMA"; Log "==============================================================================================="

    $score = 100
    $penalties = New-Object System.Collections.ArrayList

    # ---- 1. Dischi logici ----
    Log ""
    Log " [1/10] Spazio dischi logici..."
    try {
        $disks = @(Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction SilentlyContinue)
        if ($disks.Count -eq 0) {
            Log "   [i] Nessun disco logico rilevato."
        } else {
            foreach ($d in $disks) {
                if ($d.Size -le 0) { continue }
                $freePct = [Math]::Round(($d.FreeSpace / $d.Size) * 100, 1)
                $dev = $d.DeviceID
                if ($freePct -lt 10) {
                    $score -= 15; $m = "Disco $dev quasi pieno: libero $freePct%"
                    [void]$penalties.Add($m); Log "   [-15 pt] $m"
                } elseif ($freePct -lt 20) {
                    $score -= 8; $m = "Disco $dev spazio basso: libero $freePct%"
                    [void]$penalties.Add($m); Log "   [-8 pt] $m"
                } else {
                    Log "   [OK] Disco $dev libero: $freePct%"
                }
            }
        }
    } catch { Log "   [!] Verifica dischi non riuscita: $($_.Exception.Message)" }
    Update-Progress 15; Pump-UI

    # ---- 2. RAM e uptime ----
    Log ""
    Log " [2/10] Memoria RAM e Uptime..."
    $os = $null
    try { $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop } catch { }

    if ($os) {
        $totalKB = [double]$os.TotalVisibleMemorySize
        $freeKB = [double]$os.FreePhysicalMemory
        $freePct = if ($totalKB -gt 0) { [Math]::Round(($freeKB / $totalKB) * 100, 1) } else { 100 }
        if ($freePct -lt 10) {
            $score -= 10; $m = "RAM quasi esaurita: libera $freePct%"
            [void]$penalties.Add($m); Log "   [-10 pt] $m"
        } elseif ($freePct -lt 20) {
            $score -= 5; $m = "RAM libera bassa: $freePct%"
            [void]$penalties.Add($m); Log "   [-5 pt] $m"
        } else {
            Log "   [OK] RAM libera: $freePct%"
        }

        try {
            $upDays = ((Get-Date) - $os.LastBootUpTime).Days
            if ($upDays -gt 14) {
                $score -= 10; $m = "Sistema acceso da $upDays giorni (riavvio fortemente consigliato)"
                [void]$penalties.Add($m); Log "   [-10 pt] $m"
            } elseif ($upDays -gt 7) {
                $score -= 5; $m = "Sistema acceso da $upDays giorni (riavvio consigliato)"
                [void]$penalties.Add($m); Log "   [-5 pt] $m"
            } else {
                Log "   [OK] Uptime: $upDays giorni"
            }
        } catch { }
    } else {
        Log "   [!] Impossibile leggere dati OS."
    }
    Update-Progress 25; Pump-UI

    # ---- 3. Servizi critici ----
    Log ""
    Log " [3/10] Servizi critici..."
    $criticalSvcs = @("wuauserv", "WinDefend", "mpssvc", "BITS", "Dnscache", "EventLog", "CryptSvc")
    $downCount = 0
    foreach ($sn in $criticalSvcs) {
        try {
            $s = Get-Service -Name $sn -ErrorAction Stop
            if ($s.Status -ne 'Running') {
                $downCount++
                Log "   [!] Servizio $sn non attivo: $($s.Status)"
            }
        } catch {
            $downCount++
            Log "   [!] Servizio $sn non trovato"
        }
    }
    if ($downCount -gt 0) {
        $pen = [Math]::Min(20, $downCount * 5)
        $score -= $pen
        $m = "$downCount servizi critici non attivi"
        [void]$penalties.Add($m); Log "   [-$pen pt] $m"
    } else {
        Log "   [OK] Tutti i servizi critici sono attivi"
    }
    Update-Progress 35; Pump-UI

    # ---- 4. Defender ----
    Log ""
    Log " [4/10] Windows Defender..."
    try {
        $mp = $null
        if (Get-Command Get-MpComputerStatus -ErrorAction SilentlyContinue) {
            try { $mp = Get-MpComputerStatus -ErrorAction SilentlyContinue } catch { }
        }
        if (-not $mp) {
            try {
                $mp = Get-CimInstance -Namespace "root/Microsoft/Windows/Defender" -ClassName "MSFT_MpComputerStatus" -ErrorAction SilentlyContinue
            } catch { }
        }

        if ($mp) {
            if ($mp.AntivirusEnabled -eq $false) {
                $score -= 15; $m = "Antivirus Defender disattivato"
                [void]$penalties.Add($m); Log "   [-15 pt] $m"
            } else {
                Log "   [OK] Antivirus Defender attivo"
            }
            if ($mp.RealTimeProtectionEnabled -eq $false) {
                $score -= 10; $m = "Protezione real-time disattivata"
                [void]$penalties.Add($m); Log "   [-10 pt] $m"
            } else {
                Log "   [OK] Protezione real-time attiva"
            }
            if ($null -ne $mp.AntivirusSignatureAge -and $mp.AntivirusSignatureAge -gt 3) {
                $score -= 5; $m = "Firme antivirus vecchie ($($mp.AntivirusSignatureAge) giorni)"
                [void]$penalties.Add($m); Log "   [-5 pt] $m"
            } elseif ($null -ne $mp.AntivirusSignatureAge) {
                Log "   [OK] Firme antivirus aggiornate"
            }
        } else {
            Log "   [i] Defender non disponibile (possibile AV di terze parti)"
        }
    } catch { Log "   [!] Verifica Defender non riuscita" }
    Update-Progress 45; Pump-UI

    # ---- 5. Riavvio in sospeso ----
    Log ""
    Log " [5/10] Riavvio in sospeso..."
    $rebootPending = $false
    foreach ($pk in @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired",
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending"
    )) {
        if (Test-Path $pk) { $rebootPending = $true }
    }
    try {
        $pfro = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager" -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
        if ($pfro) { $rebootPending = $true }
    } catch { }

    if ($rebootPending) {
        $score -= 5; $m = "Riavvio in sospeso (aggiornamenti da completare)"
        [void]$penalties.Add($m); Log "   [-5 pt] $m"
    } else {
        Log "   [OK] Nessun riavvio in sospeso"
    }
    Update-Progress 55; Pump-UI

    # ---- 6. Eventi critici/errore ultimi 7 giorni ----
    Log ""
    Log " [6/10] Eventi critici/errore (ultimi 7 giorni)..."
    $errCount = 0
    $since = (Get-Date).AddDays(-7)
    foreach ($ln in @("System", "Application")) {
        try {
            $evs = @(Get-WinEvent -FilterHashtable @{ LogName = $ln; Level = 1, 2; StartTime = $since } -MaxEvents 50 -ErrorAction SilentlyContinue)
            $errCount += $evs.Count
        } catch { }
    }
    if ($errCount -gt 25) {
        $score -= 10; $m = "Molti errori nel registro eventi ($errCount nelle ultime 7g)"
        [void]$penalties.Add($m); Log "   [-10 pt] $m"
    } elseif ($errCount -gt 8) {
        $score -= 5; $m = "Errori moderati nel registro eventi ($errCount nelle ultime 7g)"
        [void]$penalties.Add($m); Log "   [-5 pt] $m"
    } else {
        Log "   [OK] Eventi critici/errore: $errCount (accettabile)"
    }
    Update-Progress 65; Pump-UI

    # ---- 7. Salute dischi fisici ----
    Log ""
    Log " [7/10] Salute dischi fisici..."
    try {
        $phys = @(Get-PhysicalDisk -ErrorAction SilentlyContinue)
        if ($phys.Count -gt 0) {
            foreach ($pd in $phys) {
                $name = $pd.FriendlyName
                if ($pd.HealthStatus -and $pd.HealthStatus -ne 'Healthy') {
                    $score -= 15; $m = "Disco $name stato salute: $($pd.HealthStatus)"
                    [void]$penalties.Add($m); Log "   [-15 pt] $m"
                } elseif ($pd.OperationalStatus -and ($pd.OperationalStatus -notcontains 'OK')) {
                    $score -= 10; $m = "Disco $name stato operativo anomalo: $($pd.OperationalStatus -join ',')"
                    [void]$penalties.Add($m); Log "   [-10 pt] $m"
                } else {
                    Log "   [OK] Disco ${name}: Healthy / OK"
                }
            }
        } else {
            Log "   [i] Get-PhysicalDisk non disponibile"
        }
    } catch { Log "   [!] Verifica dischi fisici non riuscita" }
    Update-Progress 75; Pump-UI

    # ---- 8. Protezione sistema / Punti ripristino ----
    Log ""
    Log " [8/10] Protezione sistema e Punti di ripristino..."
    $srDisabled = $null
    $srKey = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore"
    if (Test-Path $srKey) {
        $props = Get-ItemProperty -Path $srKey -ErrorAction SilentlyContinue
        if ($null -ne $props.DisableSR) { $srDisabled = ($props.DisableSR -eq 1) }
    }
    if ($srDisabled -eq $true) {
        $score -= 5; $m = "Protezione sistema (ripristino configurazione) disattivata"
        [void]$penalties.Add($m); Log "   [-5 pt] $m"
    } else {
        Log "   [OK] Protezione sistema attiva o non disabilitata"
    }

    $rpCount = 0
    try {
        if (Get-Command Get-ComputerRestorePoint -ErrorAction SilentlyContinue) {
            $rpCount = @(Get-ComputerRestorePoint -ErrorAction SilentlyContinue).Count
        }
    } catch { }
    if ($rpCount -eq 0) {
        $score -= 2; $m = "Nessun punto di ripristino presente"
        [void]$penalties.Add($m); Log "   [-2 pt] $m"
    } else {
        Log "   [OK] Punti di ripristino presenti: $rpCount"
    }
    Update-Progress 85; Pump-UI

    # ---- 9. Pagefile ----
    Log ""
    Log " [9/10] Memoria virtuale (Pagefile)..."
    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
        $pfUsage = @(Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue)
        if ($cs -and -not $cs.AutomaticManagedPagefile -and $pfUsage.Count -eq 0) {
            $score -= 5; $m = "Pagefile disattivato e non gestito automaticamente"
            [void]$penalties.Add($m); Log "   [-5 pt] $m"
        } else {
            Log "   [OK] Pagefile configurato correttamente"
        }
    } catch { Log "   [!] Verifica pagefile non riuscita" }
    Update-Progress 90; Pump-UI

    # ---- 10. Ultimo aggiornamento (Hotfix) ----
    Log ""
    Log " [10/10] Aggiornamenti recenti (Hotfix)..."
    try {
        $lastHf = Get-HotFix -ErrorAction SilentlyContinue | Sort-Object InstalledOn -Descending | Select-Object -First 1
        if ($lastHf -and $lastHf.InstalledOn) {
            $ageDays = ((Get-Date) - $lastHf.InstalledOn).Days
            if ($ageDays -gt 90) {
                $score -= 10; $m = "Ultimo aggiornamento installato oltre 90 giorni fa"
                [void]$penalties.Add($m); Log "   [-10 pt] $m"
            } elseif ($ageDays -gt 60) {
                $score -= 5; $m = "Ultimo aggiornamento installato oltre 60 giorni fa"
                [void]$penalties.Add($m); Log "   [-5 pt] $m"
            } else {
                Log "   [OK] Ultimo aggiornamento: $ageDays giorni fa"
            }
        } else {
            Log "   [i] Data ultimo hotfix non disponibile"
        }
    } catch { Log "   [!] Verifica hotfix non riuscita" }
    Update-Progress 95; Pump-UI

    # ---- Clamp e valutazione finale ----
    if ($score -lt 0)   { $score = 0 }
    if ($score -gt 100) { $score = 100 }

    if     ($score -ge 90) { $grade = "ECCELLENTE" }
    elseif ($score -ge 75) { $grade = "BUONO" }
    elseif ($score -ge 60) { $grade = "DISCRETO" }
    elseif ($score -ge 40) { $grade = "SCARSO" }
    else                   { $grade = "CRITICO" }

    $barLen = 30
    $filled = [Math]::Floor($score / 100 * $barLen)
    $bar = ("#" * $filled) + ("." * ($barLen - $filled))

    Log ""
    Log "==============================================================================================="
    Log " PUNTEGGIO SALUTE SISTEMA: $score / 100  [$grade]"
    Log " Barra: [$bar]"
    Log "-------------------------------------------------------------------------------------------------"
    if ($penalties.Count -gt 0) {
        Log " Penalità applicate: $($penalties.Count) (dettagli sopra)"
        $sumPen = 0
        foreach ($m in $penalties) { $sumPen += 0 } # dettagli già mostrati
    } else {
        Log " [OK] Nessuna penalità: sistema in ottime condizioni."
    }
    Log "==============================================================================================="
    Log ""

    Update-Progress 100
    $statusColor = if ($score -ge 75) {
        Get-SafeColor "successColor" "Green"
    } elseif ($score -ge 50) {
        Get-SafeColor "warningColor" "Yellow"
    } else {
        Get-SafeColor "exitColor" "Red"
    }
    Update-Status "[OK] Health Score: $score/100 ($grade)" $statusColor
    Flush-LogBuffer; Pump-UI
}

#endregion

#region ===== EXPORT =====

Export-ModuleMember -Function @(
    'Do-SystemInfo',
    'Do-BatteryReport',
    'Do-Uptime',
    'Do-TopProcesses',
    'Do-StartupPrograms',
    'Do-DiskSpace',
    'Do-ServiceStatus',
    'Do-DiskHealth',
    'Do-EventLogCheck',
    'Do-DefenderStatus',
    'Do-BitLockerStatus',
    'Do-PagefileStatus',
    'Do-RestorePoints',
    'Do-SystemFileCheck',
    'Do-WindowsUpdateStatus',
    'Do-HealthScore'
)

#endregion
