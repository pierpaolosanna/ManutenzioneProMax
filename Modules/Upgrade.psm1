# ============================================================
# UPGRADE.psm1 - Gestione aggiornamenti
# Versione: 1.3.0 - MONITORAGGIO MICROSOFT STORE
# ============================================================

function Test-WingetAvailable {
    try {
        $null = Get-Command winget -ErrorAction Stop
        $test = winget --version 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Winget non risponde" }
        return $true
    } catch {
        Log "[X] Winget non disponibile: $($_.Exception.Message)"
        Update-Status "[X] Winget non trovato" $warningColor
        Flush-LogBuffer; Pump-UI
        return $false
    }
}

function Do-Winget {
    if (Test-Cancel) { return }
    if (-not (Test-WingetAvailable)) { return }
    Update-Progress 10
    Update-Status "[...] Winget..." $fgColor
    Flush-LogBuffer; Pump-UI
    Run-ProcessRealtime "winget" "upgrade --all --force --accept-package-agreements --accept-source-agreements --include-unknown" "Winget Upgrade" 10 25
    Set-StepProgress 100 10 25
    Update-Progress 100
    Update-Status "[OK] Winget" $successColor
    Flush-LogBuffer; Pump-UI
}


function Do-RepairWinget {
    <#
    .SYNOPSIS
    Ripristina le origini di winget e risolve gli errori comuni (cache corrotta, 404, ecc.)
    #>
    [CmdletBinding()]
    param()
    
    if ($script:isClosing -or (Test-Cancel)) { return }
    
    Log ""
    Log "==============================================================================================="
    Log "[>] RIPRISTINO WINGET"
    Log "==============================================================================================="
    Update-Progress 10
    Update-Status "[...] Ripristino winget..." $maintColor
    Flush-LogBuffer; Pump-UI
    
    # Timeout per i comandi winget (120 secondi)
    $wingetTimeout = 120000  # millisecondi
    
    # 1. Verifica che winget sia disponibile
    try {
        Log "[...] Verifica winget..."
        Flush-LogBuffer; Pump-UI
        
        $proc = Start-Process -FilePath "winget" -ArgumentList "--version" -NoNewWindow -PassThru -RedirectStandardOutput "$env:TEMP\winget_ver.txt" -RedirectStandardError "$env:TEMP\winget_ver.err"
        $proc.WaitForExit($wingetTimeout)
        
        if ($proc.ExitCode -ne 0) {
            $errContent = Get-Content "$env:TEMP\winget_ver.err" -ErrorAction SilentlyContinue -Raw
            Log "[X] winget non risponde (timeout dopo $([Math]::Round($wingetTimeout/1000))s)"
            if ($errContent) { Log "[X] Errore: $errContent" }
            Remove-Item "$env:TEMP\winget_ver*" -Force -ErrorAction SilentlyContinue
            Update-Status "[!] winget non risponde" $warningColor
            Flush-LogBuffer; Update-Progress 100; Pump-UI
            return
        }
        
        $ver = (Get-Content "$env:TEMP\winget_ver.txt" -ErrorAction SilentlyContinue).Trim()
        Remove-Item "$env:TEMP\winget_ver*" -Force -ErrorAction SilentlyContinue
        Log "[OK] winget trovato (v$ver)"
    } catch {
        Log "[X] Errore verifica: $($_.Exception.Message)"
        Update-Status "[X] Errore" $exitColor
        Flush-LogBuffer; Update-Progress 100; Pump-UI
        return
    }
    
    # 2. Pulisci la cache di winget
    Log "[...] Pulizia cache..."
    Flush-LogBuffer; Pump-UI
    
    try {
        $cachePaths = @(
            "$env:LOCALAPPDATA\Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\LocalCache",
            "$env:LOCALAPPDATA\Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\LocalState\DiagOutputDir",
            "$env:LOCALAPPDATA\Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\TempState"
        )
        
        $cleaned = 0
        foreach ($path in $cachePaths) {
            if (Test-Path $path) {
                $items = Get-ChildItem -Path $path -Force -ErrorAction SilentlyContinue
                if ($items.Count -gt 0) {
                    Remove-Item -Path "$path\*" -Recurse -Force -ErrorAction SilentlyContinue
                    $cleaned += $items.Count
                }
            }
        }
        
        if ($cleaned -gt 0) {
            Log "[OK] Cache pulita ($cleaned file)"
        } else {
            Log "[OK] Cache già pulita"
        }
    } catch {
        Log "[!] Pulizia cache: $($_.Exception.Message)"
    }
    
    # 3. Imposta lingua italiana (per l'output)
    $originalCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
    try {
        $itCulture = [System.Globalization.CultureInfo]::GetCultureInfo("it-IT")
        [System.Threading.Thread]::CurrentThread.CurrentCulture = $itCulture
    } catch { }
    
    # 4. Resetta le origini
    Log "[...] Reset origini..."
    Flush-LogBuffer; Pump-UI
    
    $resetCommands = @(
        @{ Cmd = "source reset --name winget"; Name = "winget" },
        @{ Cmd = "source reset --name msstore"; Name = "msstore" },
        @{ Cmd = "source reset --force"; Name = "tutte" }
    )
    
    foreach ($item in $resetCommands) {
        if (Test-Cancel) { break }
        
        try {
            Log "[...] $($item.Name)..."
            Flush-LogBuffer; Pump-UI
            
            $proc = Start-Process -FilePath "winget" -ArgumentList $item.Cmd -NoNewWindow -PassThru -RedirectStandardOutput "$env:TEMP\winget_out.txt" -RedirectStandardError "$env:TEMP\winget_err.txt"
            
            # Attendi con timeout
            if (-not $proc.WaitForExit($wingetTimeout)) {
                Log "[!] Timeout reset $($item.Name) ($([Math]::Round($wingetTimeout/1000))s)"
                $proc.Kill()
                continue
            }
            
            $output = Get-Content "$env:Temp\winget_out.txt" -ErrorAction SilentlyContinue | Where-Object { $_.Trim() }
            $errors = Get-Content "$env:TEMP\winget_err.txt" -ErrorAction SilentlyContinue | Where-Object { $_.Trim() }
            
            if ($proc.ExitCode -eq 0 -and -not $errors) {
                Log "[OK] $($item.Name): Reset completato"
            } else {
                Log "[!] $($item.Name): Codice $($proc.ExitCode)"
                if ($errors) {
                    $errors | Select-Object -First 3 | ForEach-Object { Log "    $_" }
                }
            }
            
            Remove-Item "$env:TEMP\winget_*.txt" -Force -ErrorAction SilentlyContinue
        } catch {
            Log "[!] Errore reset: $($_.Exception.Message)"
        }
        
        Pump-UI
    }
    
    # 5. Aggiorna le origini
    Log "[...] Aggiornamento origini..."
    Flush-LogBuffer; Pump-UI
    
    try {
        $proc = Start-Process -FilePath "winget" -ArgumentList "source update" -NoNewWindow -PassThru -RedirectStandardOutput "$env:TEMP\winget_out.txt" -RedirectStandardError "$env:TEMP\winget_err.txt"
        
        if (-not $proc.WaitForExit($wingetTimeout)) {
            Log "[!] Timeout aggiornamento ($([Math]::Round($wingetTimeout/1000))s)"
            $proc.Kill()
        }
        
        $output = Get-Content "$env:TEMP\winget_out.txt" -ErrorAction SilentlyContinue | Where-Object { $_.Trim() }
        foreach ($line in $output) {
            Log "   $line"
            Pump-UI
        }
        
        $errors = Get-Content "$env:TEMP\winget_err.txt" -ErrorAction SilentlyContinue | Where-Object { $_.Trim() }
        if ($errors) {
            Log "[!] Errori:"
            $errors | Select-Object -First 3 | ForEach-Object { Log "    $_" }
        }
        
        if ($proc.ExitCode -eq 0) {
            Log "[OK] Origini aggiornate"
        } else {
            Log "[!] Completato con codice: $($proc.ExitCode)"
        }
        
        Remove-Item "$env:TEMP\winget_*.txt" -Force -ErrorAction SilentlyContinue
    } catch {
        Log "[!] Errore aggiornamento: $($_.Exception.Message)"
    }
    
    # 6. Mostra stato finale
    Log ""
    Log "[...] Stato finale..."
    Flush-LogBuffer; Pump-UI
    
    try {
        $proc = Start-Process -FilePath "winget" -ArgumentList "source list" -NoNewWindow -PassThru -RedirectStandardOutput "$env:TEMP\winget_out.txt"
        $proc.WaitForExit($wingetTimeout)
        
        $output = Get-Content "$env:TEMP\winget_out.txt" -ErrorAction SilentlyContinue | Where-Object { $_.Trim() }
        
        if ($output.Count -gt 0) {
            Log "   Origini configurate:"
            foreach ($line in $output) {
                Log "   $line"
            }
        } else {
            Log "   [i] Nessuna origine configurata"
        }
        
        Remove-Item "$env:TEMP\winget_out.txt" -Force -ErrorAction SilentlyContinue
    } catch {
        Log "[!] Impossibile elencare origini: $($_.Exception.Message)"
    }
    
    # Ripristina cultura originale
    try {
        [System.Threading.Thread]::CurrentThread.CurrentCulture = $originalCulture
    } catch { }
    
    Log ""
    Log "==============================================================================================="
    Log "[OK] Ripristino winget completato"
    Log "==============================================================================================="
    Log ""
    
    Update-Progress 100
    Update-Status "[OK] Winget ripristinato" $successColor
    Flush-LogBuffer; Pump-UI
}



function Do-InstallChocolatey {
    <#
    .SYNOPSIS
    Verifica/installa Chocolatey automaticamente tramite PowerShell, senza aprire browser.
    #>
    [CmdletBinding()]
    param(
        [switch]$ForceUpdate
    )
    
    if ($script:isClosing -or (Test-Cancel)) { return }
    
    Log ""
    Log "==============================================================================================="
    Log "[>] CHOCOLATEY - Gestore Pacchetti Alternativo"
    Log "==============================================================================================="
    Update-Progress 10
    Update-Status "[...] Chocolatey..." $maintColor
    Flush-LogBuffer; Pump-UI
    
    # 1. Cerca Chocolatey (Nessun ForEach-Object, nessun break)
    $chocoExe = $null
    $chocoPaths = @(
        "$env:ProgramData\chocolatey\bin\choco.exe",
        "$env:ProgramData\chocolatey\choco.exe"
    )
    foreach ($path in $chocoPaths) {
        if (-not $chocoExe -and (Test-Path $path -ErrorAction SilentlyContinue)) {
            $chocoExe = $path
        }
    }
    
    # ================== INSTALLAZIONE AUTOMATICA ==================
    if (-not $chocoExe) {
        Log "[i] Chocolatey non installato. Avvio dell'installazione automatica..."
        Log "[i] Questo potrebbe richiedere alcuni minuti..."
        Flush-LogBuffer; Pump-UI
        
        try {
            # Imposta lingua italiana
            $originalCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
            try {
                $itCulture = [System.Globalization.CultureInfo]::GetCultureInfo("it-IT")
                [System.Threading.Thread]::CurrentThread.CurrentCulture = $itCulture
            } catch { }
            
            # Comando di installazione ufficiale
            $installScript = "Set-ExecutionPolicy Bypass -Scope Process -Force; [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072; iex ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))"
            
            # Determina quale PowerShell usare
            $psExe = if ($PSVersionTable.PSEdition -eq 'Core') { "pwsh.exe" } else { "powershell.exe" }
            
            Log "[...] Esecuzione script di installazione (richiede privilegi admin)..."
            Flush-LogBuffer; Pump-UI
            
            # Avvia il processo in modo sicuro
            try {
                $proc = Start-Process -FilePath $psExe -ArgumentList "-NoProfile -Command `"$installScript`"" -Wait -PassThru -NoNewWindow -ErrorAction Stop
            } catch {
                Log "[X] Errore nell'avvio del processo di installazione: $($_.Exception.Message)"
                try { [System.Threading.Thread]::CurrentThread.CurrentCulture = $originalCulture } catch { }
                Update-Status "[X] Errore installazione" $exitColor
                Flush-LogBuffer; Update-Progress 100; Pump-UI
                return
            }
            
            # Verifica esito
            if ($proc.ExitCode -eq 0) {
                # Cerca l'eseguibile nuovamente (senza break)
                $newPaths = @("$env:ProgramData\chocolatey\bin\choco.exe", "$env:ProgramData\chocolatey\choco.exe")
                foreach ($path in $newPaths) {
                    if (Test-Path $path -ErrorAction SilentlyContinue) {
                        $chocoExe = $path
                    }
                }
                
                if ($chocoExe) {
                    Log "[OK] Chocolatey installato con successo"
                } else {
                    Log "[!] Installazione completata ma eseguibile non trovato (verifica manuale necessaria)"
                }
            } else {
                Log "[X] Installazione fallita (codice: $($proc.ExitCode))"
            }
            
            # Ripristina lingua
            try { [System.Threading.Thread]::CurrentThread.CurrentCulture = $originalCulture } catch { }
            
        } catch {
            Log "[X] Errore installazione: $($_.Exception.Message)"
            try { [System.Threading.Thread]::CurrentThread.CurrentCulture = $originalCulture } catch { }
            Update-Status "[X] Errore installazione" $exitColor
            Flush-LogBuffer; Update-Progress 100; Pump-UI
            return
        }
    } else {
        Log "[OK] Chocolatey trovato: $chocoExe"
    }
    # ================== FINE INSTALLAZIONE ==================
    
    # 2. Ottieni versione
    $version = "N/D"
    if ($chocoExe) {
        try {
            $proc = Start-Process -FilePath $chocoExe -ArgumentList "--version" -NoNewWindow -PassThru -RedirectStandardOutput "$env:TEMP\choco_ver.txt" -RedirectStandardError "$env:TEMP\choco_err.txt"
            if ($proc.WaitForExit(30000)) {
                $version = (Get-Content "$env:TEMP\choco_ver.txt" -ErrorAction SilentlyContinue).Trim()
            }
            Remove-Item "$env:TEMP\choco_*.txt" -Force -ErrorAction SilentlyContinue
        } catch { }
        Log "[OK] Trovato in: $($chocoExe)"
        if ($version -ne "N/D") { Log "[OK] Versione: $version" }
    }
    Log ""
    
    # 3. Configurazione base
    Log "[...] Configurazione..."
    Flush-LogBuffer; Pump-UI
    
    try {
        $configDir = "$env:ProgramData\chocolatey\config"
        if (-not (Test-Path $configDir)) {
            New-Item -ItemType Directory -Force -Path $configDir | Out-Null
        }
        
        $configPath = "$configDir\chocolatey.config"
        if (-not (Test-Path $configPath)) {
            @"
<?xml version="1.0" encoding="utf-8"?>
<chocolatey xmlns="http://schemas.datacontract.org/2004/07/chocolatey">
  <config>
    <proxy />
    <timeout>300</timeout>
    <shutdown_timeout>30</shutdown_timeout>
  </config>
"@ | Out-File -FilePath $configPath -Encoding UTF8 -Force
            Log "[OK] Configurazione base creata"
        } else {
            Log "[OK] Configurazione già presente"
        }
    } catch {
        Log "[!] Impossibile creare configurazione: $($_.Exception.Message)"
    }
    
    # 4. Aggiorna se richiesto
    if ($ForceUpdate -and $chocoExe) {
        Log "[...] Aggiornamento Chocolatey (potrebbe richiedere parecchi minuti)..."
        Flush-LogBuffer; Pump-UI
        
        try {
            $proc = Start-Process -FilePath $chocoExe -ArgumentList "upgrade chocolatey -y" -NoNewWindow -PassThru -RedirectStandardOutput "$env:TEMP\choco_upg.txt" -RedirectStandardError "$env:TEMP\choco_err.txt"
            
            if (-not $proc.WaitForExit(300000)) {
                Log "[!] Timeout, forzato arresto"
                $proc.Kill()
            }
            
            $output = Get-Content "$env:TEMP\choco_upg.txt" -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -and $_ -notmatch "^Chocolatey upgraded" }
            foreach ($line in $output) { Log "   $line"; Pump-UI }
            
            $errors = Get-Content "$env:TEMP\choco_err.txt" -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -and $_ -notmatch "Progress" }
            if ($errors) {
                Log "[!] Errori:"
                $errors | Select-Object -First 5 | ForEach-Object { Log "   $_" }
            }
            
            Log ""
            if ($proc.ExitCode -eq 0) {
                Log "[OK] Chocolatey aggiornato"
            } else {
                Log "[!] Completato con avvisi (codice: $($proc.ExitCode))"
            }
            
            Remove-Item "$env:TEMP\choco_*.txt" -Force -ErrorAction SilentlyContinue
        } catch {
            Log "[!] Errore aggiornamento: $($_.Exception.Message)"
        }
    }
    
    # 5. Pulizia cache vecchi
    Log "[...] Pulizia cache..."
    Flush-LogBuffer; Pump-UI
    
    try {
        $cachePath = "$env:LOCALAPPDATA\chocolatey\cache"
        if (Test-Path $cachePath) {
            $oldFiles = Get-ChildItem -Path $cachePath -File -ErrorAction SilentlyContinue | 
                        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-30) }
            if ($oldFiles.Count -gt 0) {
                $oldFiles | Remove-Item -Force -ErrorAction SilentlyContinue
                Log "[OK] Rimossi $($oldFiles.Count) file cache vecchi"
            } else {
                Log "[OK] Cache pulita"
            }
        }
    } catch {
        Log "[!] Pulizia cache: $($_.Exception.Message)"
    }
    
    # 6. Stato finale
    Log "[...] Stato..."
    Flush-LogBuffer; Pump-UI
    
    try {
        $proc = Start-Process -FilePath $chocoExe -ArgumentList "list --local-only" -NoNewWindow -PassThru -RedirectStandardOutput "$env:TEMP\choco_list.txt" -RedirectStandardError "$env:TEMP\choco_err.txt"
        $proc.WaitForExit(60000)
        
        $output = Get-Content "$env:TEMP\choco_list.txt" -ErrorAction SilentlyContinue | Where-Object { $_.Trim() }
        
        if ($output.Count -gt 0) {
            $installed = ($output | Where-Object { $_ -notmatch "^Chocolatey v" }).Count
            Log "[OK] Pacchetti installati: $installed"
        } else {
            Log "[i] Nessun pacchetto installato"
        }
        
        Remove-Item "$env:TEMP\choco_*.txt" -Force -ErrorAction SilentlyContinue
    } catch {
        Log "[!] Impossibile elencare pacchetti"
    }
    
    Log ""
    Log "==============================================================================================="
    Log "[OK] Chocolatey pronto"
    Log ""
    Log "╔═══════════════════════════════════════════════════════════════════════════════╗"
    Log "║  COMANDI CHOCOLATEY:                                                      ║"
    Log "╠═══════════════════════════════════════════════════════════════════════════════╣"
    Log "║                                                                           ║"
    Log "║  choco install <pacchetto>        Installa un pacchetto                      ║"
    Log "║  choco upgrade <pacchetto>        Aggiorna un pacchetto                    ║"
    Log "║  choco uninstall <pacchetto>      Disinstalla un pacchetto                 ║"
    Log "║  choco search <pacchetto>         Cerca un pacchetto                     ║"
    Log "║  choco list --local-only         Elenca pacchetti installati           ║"
    Log "║                                                                       ║"
    Log "║  Alternativa veloce:                                                         ║"
    Log "║    choco upgrade all -y            Aggiorna TUTTI i pacchetti              ║"
    Log "║                                                                       ║"
    Log "╚═════════════════════════════════════════════════════════════════════════════╝"
    Log "==============================================================================================="
    Log ""
    
    Update-Progress 100
    Update-Status "[OK] Chocolatey pronto" $successColor
    Flush-LogBuffer; Pump-UI
}

function Do-ChocolateyUpgrade {
    <#
    .SYNOPSIS
    Aggiorna tutti i pacchetti installati con Chocolatey.
    Mostra prima i pacchetti con aggiornamenti disponibili.
    Equivalente a: choco upgrade all -y (o con --force se specificato)
    #>
    [CmdletBinding()]
    param(
        [switch]$Force,
        [switch]$DryRun
    )
    
    if ($script:isClosing -or (Test-Cancel)) { return }
    
    Log ""
    Log "==============================================================================================="
    Log "[>] CHOCOLATEY - Aggiornamento Pacchetti$(if ($DryRun) { ' [SIMULAZIONE]' } else { '' })"
    Log "==============================================================================================="
    Update-Progress 10
    Update-Status "[...] Verifica Chocolatey..." $maintColor
    Flush-LogBuffer; Pump-UI
    
    # 1. Verifica che Chocolatey sia installato
    $chocoExe = $null
    @(
        "$env:ProgramData\chocolatey\bin\choco.exe",
        "$env:ProgramData\chocolatey\choco.exe"
    ) | ForEach-Object {
        if (-not $chocoExe -and (Test-Path $_)) { $chocoExe = $_ }
    }
    
    if (-not $chocoExe) {
        Log "[X] Chocolatey non installato. Usa 'Installa Chocolatey' prima."
        Update-Status "[X] Chocolatey non trovato" $warningColor
        Flush-LogBuffer; Update-Progress 100; Pump-UI
        return
    }
    
    # Ottieni versione di Chocolatey
    try {
        $proc = Start-Process -FilePath $chocoExe -ArgumentList "--version" -NoNewWindow -PassThru -RedirectStandardOutput "$env:TEMP\choco_ver.txt"
        [void]$proc.WaitForExit(30000)
        $ver = (Get-Content "$env:TEMP\choco_ver.txt" -ErrorAction SilentlyContinue).Trim()
        Remove-Item "$env:TEMP\choco_ver.txt" -Force -ErrorAction SilentlyContinue
        Log "[OK] Chocolatey v$ver"
    } catch {
        Log "[i] Impossibile ottenere versione"
    }
    
    # 2. Verifica se ci sono pacchetti installati
    Log "[...] Verifica pacchetti installati..."
    Flush-LogBuffer; Pump-UI
    
    $packages = Get-ChocolateyPackages
    
    if (-not $packages -or $packages.Count -eq 0) {
        Log "[i] Nessun pacchetto installato con Chocolatey."
        Update-Status "[OK] Nessun pacchetto" $successColor
        Flush-LogBuffer; Update-Progress 100; Pump-UI
        return
    }
    
    Log "[OK] Trovati $($packages.Count) pacchetti installati"
    foreach ($pkg in $packages) {
        Log "   - $($pkg.Name) ($($pkg.Version))"
        Pump-UI
    }
    Log ""
    
    # 3. Verifica pacchetti obsoleti
    Log "[...] Controllo aggiornamenti disponibili..."
    Flush-LogBuffer; Pump-UI
    
    $outdated = Get-ChocolateyOutdated
    
    if ($outdated -and $outdated.Count -gt 0) {
        Log "[OK] Trovati $($outdated.Count) pacchetti con aggiornamenti:"
        foreach ($pkg in $outdated) {
            Log "   - $($pkg.Name): $($pkg.Current) → $($pkg.Latest)"
            Pump-UI
        }
        Log ""
    } else {
        if ($Force) {
            Log "[i] Nessun aggiornamento disponibile, ma il flag -Force eseguirà il re-install."
        } else {
            Log "[OK] Nessun pacchetto da aggiornare."
            Log "   Suggerimento: usa -Force per forzare il re-install anche senza aggiornamenti."
            Update-Status "[OK] Già aggiornato" $successColor
            Flush-LogBuffer; Update-Progress 100; Pump-UI
            return
        }
    }
    
    # 4. Se è una simulazione, termina qui
    if ($DryRun) {
        Log ""
        if ($outdated -and $outdated.Count -gt 0) {
            Log "[SIM] Verrebbero aggiornati $($outdated.Count) pacchetti:"
            foreach ($pkg in $outdated) {
                Log "   - $($pkg.Name): $($pkg.Current) → $($pkg.Latest)"
            }
        } elseif ($Force) {
            Log "[SIM] Forzato re-install di tutti i $($packages.Count) pacchetti."
        } else {
            Log "[SIM] Nessuna operazione da eseguire."
        }
        Update-Status "[OK] Simulazione completata" $successColor
        Flush-LogBuffer; Update-Progress 100; Pump-UI
        return
    }
    
    # 5. Chiedi conferma solo se ci sono aggiornamenti o se è forzato
    if ($outdated -and $outdated.Count -gt 0) {
        $msg = "Trovati $($outdated.Count) pacchetti aggiornabili:`n`n"
        $outdated | ForEach-Object { $msg += "$($_.Name): $($_.Current) → $($_.Latest)`n" }
        $msg += "`nProcedere con l'aggiornamento?"
        $confirm = [System.Windows.Forms.MessageBox]::Show($msg, "Conferma Aggiornamento", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    } elseif ($Force) {
        $msg = "Nessun aggiornamento disponibile, ma il flag -Force forzerà il re-install.`n`nProcedere?"
        $confirm = [System.Windows.Forms.MessageBox]::Show($msg, "Conferma Forzatura", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Warning)
    } else {
        return
    }
    
    if ($confirm -ne "Yes") {
        Log "[i] Operazione annullata dall'utente"
        Update-Status "[OK] Annullato" $successColor
        Flush-LogBuffer; Update-Progress 100; Pump-UI
        return
    }
    
    # 6. Esegui l'aggiornamento
    Log ""
    Log "[...] Aggiornamento pacchetti Chocolatey in corso..."
    Log "[i] Questo potrebbe richiedere diversi minuti..."
    Flush-LogBuffer; Pump-UI
    
    try {
        # Costruisci il comando
        $args = "upgrade all -y"
        if ($Force) { $args += " --force" }
        
        # Aggiungi --limit-output per facilitare il parsing (opzionale)
        # $args += " --limit-output"
        
        $proc = Start-Process -FilePath $chocoExe -ArgumentList $args -NoNewWindow -PassThru -RedirectStandardOutput "$env:TEMP\choco_upgrade.txt" -RedirectStandardError "$env:TEMP\choco_upgrade.err"
        
        # Timeout 10 minuti
        $timeout = 600000
        $elapsed = 0
        while (-not $proc.HasExited -and $elapsed -lt $timeout) {
            Start-Sleep -Milliseconds 500
            $elapsed += 500
            if ($elapsed % 5000 -eq 0) {
                Update-Status "[...] Chocolatey in corso... $([Math]::Round($elapsed/1000))s" $maintColor
                Flush-LogBuffer; Pump-UI
            }
            if (Test-Cancel) { $proc.Kill(); return }
        }
        
        if (-not $proc.HasExited) {
            Log "[!] Timeout superato ($([Math]::Round($timeout/60000)) minuti), forzato arresto..."
            $proc.Kill()
            Start-Sleep -Milliseconds 500
            Log "[!] Processo terminato forzatamente"
        }
        
        # Leggi output
        $output = Get-Content "$env:TEMP\choco_upgrade.txt" -ErrorAction SilentlyContinue | Where-Object { $_.Trim() }
        $errors = Get-Content "$env:TEMP\choco_upgrade.err" -ErrorAction SilentlyContinue | Where-Object { $_.Trim() }
        
        # Mostra le righe significative (escludi quelle di progresso)
        $showLines = $output | Where-Object { 
            $_ -notmatch "^Progress" -and 
            $_ -notmatch "^  \(" -and
            $_ -notmatch "_____" -and
            $_.Trim() -ne ""
        }
        
        $counter = 0
        foreach ($line in $showLines) {
            if ($counter -ge 30) { 
                Log "   ... (altre righe omesse)"
                break 
            }
            if ($line -match "\[(OK|FAIL|WARN)\]" -or $line -match "upgraded|success|error|warning" -or $line -match "Installing|Downloading") {
                Log "   $line"
                $counter++
            }
            Pump-UI
        }
        
        if ($errors) {
            Log "[!] Errori riscontrati:"
            $errors | Select-Object -First 5 | ForEach-Object { Log "   $_" }
        }
        
        if ($proc.ExitCode -eq 0) {
            Log ""
            Log "[OK] Aggiornamento Chocolatey completato con successo"
        } else {
            Log ""
            Log "[!] Aggiornamento completato con codice: $($proc.ExitCode)"
        }
        
        Remove-Item "$env:TEMP\choco_upgrade.txt" -Force -ErrorAction SilentlyContinue
        Remove-Item "$env:TEMP\choco_upgrade.err" -Force -ErrorAction SilentlyContinue
        
        # Mostra riepilogo finale
        $newOutdated = Get-ChocolateyOutdated
        if ($newOutdated -and $newOutdated.Count -gt 0) {
            Log ""
            Log "[!] Attenzione: alcuni pacchetti non sono stati aggiornati:"
            foreach ($pkg in $newOutdated) {
                Log "   - $($pkg.Name): $($pkg.Current) (latest: $($pkg.Latest))"
            }
        } else {
            Log "[OK] Tutti i pacchetti sono aggiornati!"
        }
        
    } catch {
        Log "[X] Errore durante l'aggiornamento: $($_.Exception.Message)"
    }
    
    Log ""
    Log "==============================================================================================="
    Log "[OK] Chocolatey Upgrade completato"
    Log "==============================================================================================="
    Log ""
    
    Update-Progress 100
    Update-Status "[OK] Chocolatey Upgrade" $successColor
    Flush-LogBuffer; Pump-UI
}

function Get-ChocolateyPackages {
    $chocoExe = $null
    @("$env:ProgramData\chocolatey\bin\choco.exe", "$env:ProgramData\chocolatey\choco.exe") | ForEach-Object {
        if (-not $chocoExe -and (Test-Path $_)) { $chocoExe = $_ }
    }
    if (-not $chocoExe) { return @() }

    # IMPORTANTE: tutta la logica "a rischio" (Start-Process, WaitForExit, chiamate a Log, ecc.)
    # viene eseguita in uno script block isolato. Qualsiasi output non catturato da quelle
    # istruzioni (es. un booleano da WaitForExit, o un valore di ritorno non soppresso da Log)
    # finisce in $rawOutput invece di sporcare direttamente il return della funzione.
    # Alla fine filtriamo SOLO gli oggetti pacchetto validi, scartando qualunque altra cosa.
    $rawOutput = & {
        try {
            $tempFile = "$env:TEMP\choco_list_$([guid]::NewGuid().ToString('N')).txt"
            $proc = Start-Process -FilePath $chocoExe -ArgumentList "list --local-only --limit-output --no-color --no-progress" -NoNewWindow -PassThru -RedirectStandardOutput $tempFile -RedirectStandardError "$tempFile.err"
            $null = $proc.WaitForExit(30000)

            $packages = @()
            $rawLines = @(Get-Content $tempFile -ErrorAction SilentlyContinue)
            Log "[DEBUG] choco list output raw: $($rawLines.Count) linee"
            foreach ($line in $rawLines) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $parts = $line -split "\|" | ForEach-Object { $_.Trim() }
                $firstField = $parts[0]
                # NON escludere "chocolatey"! È un pacchetto valido.
                if ([string]::IsNullOrWhiteSpace($firstField) -or $firstField -eq "-") {
                    Log "[DEBUG] Riga scartata (vuota o '-'): '$line'"
                    continue
                }
                if ($parts.Count -ge 2 -and -not [string]::IsNullOrWhiteSpace($parts[1])) {
                    $packages += [PSCustomObject]@{
                        Name    = $firstField
                        Version = $parts[1]
                    }
                    Log "[DEBUG] Pacchetto accettato: $firstField|$($parts[1])"
                } else {
                    Log "[DEBUG] Riga scartata (versione mancante): '$line'"
                }
            }

            Remove-Item $tempFile, "$tempFile.err" -Force -ErrorAction SilentlyContinue
            $packages
        } catch {
            Log "[!] Errore Get-ChocolateyPackages: $($_.Exception.Message)"
        }
    }

    return ,@($rawOutput | Where-Object { $_ -is [PSCustomObject] -and $_.PSObject.Properties.Name -contains 'Name' -and $_.PSObject.Properties.Name -contains 'Version' })
}


function Get-ChocolateyOutdated {
    [CmdletBinding()]
    param()
    
    $chocoExe = $null
    @("$env:ProgramData\chocolatey\bin\choco.exe", "$env:ProgramData\chocolatey\choco.exe") | ForEach-Object {
        if (-not $chocoExe -and (Test-Path $_)) { $chocoExe = $_ }
    }
    if (-not $chocoExe) { return @() }

    # --- PULIZIA VOCI CORROTTE (ma senza toccare chocolatey) ---
    # Isolata in uno script block: qualunque output non soppresso al suo interno
    # (WaitForExit, chiamate a Log, ecc.) resta confinato qui e non raggiunge il return finale.
    & {
        try {
            $localTemp = "$env:TEMP\choco_local_$([guid]::NewGuid().ToString('N')).txt"
            $proc = Start-Process -FilePath $chocoExe -ArgumentList "list --local-only --limit-output --no-color --no-progress" -NoNewWindow -PassThru -RedirectStandardOutput $localTemp -RedirectStandardError "$localTemp.err"
            $null = $proc.WaitForExit(30000)

            $corruptedNames = @()
            foreach ($line in (Get-Content $localTemp -ErrorAction SilentlyContinue)) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $parts = $line -split "\|" | ForEach-Object { $_.Trim() }
                # Solo righe con nome vuoto o "-" sono corrotte. NON rimuovere chocolatey.
                if ([string]::IsNullOrWhiteSpace($parts[0]) -or $parts[0] -eq "-") {
                    if ($parts.Count -ge 2 -and -not [string]::IsNullOrWhiteSpace($parts[1])) {
                        $corruptedNames += $parts[1]
                    }
                }
            }
            if ($corruptedNames.Count -gt 0) {
                Log "[i] Rilevate voci corrotte: $($corruptedNames -join ', ')"
                foreach ($id in $corruptedNames) {
                    try {
                        Log "[...] Rimozione voce corrotta: $id"
                        $uninstallProc = Start-Process -FilePath $chocoExe -ArgumentList "uninstall $id -y --skip-autouninstaller --no-color" -NoNewWindow -PassThru
                        $null = $uninstallProc.WaitForExit(60000)
                    } catch { Log "[!] Impossibile rimuovere $id" }
                }
                Start-Process -FilePath $chocoExe -ArgumentList "cache remove --all" -NoNewWindow -Wait -ErrorAction SilentlyContinue | Out-Null
            }
            Remove-Item $localTemp, "$localTemp.err" -Force -ErrorAction SilentlyContinue
        } catch {
            Log "[!] Errore pulizia voci corrotte: $($_.Exception.Message)"
        }
    } | Out-Null
    # --- FINE PULIZIA ---

    # --- RICERCA AGGIORNAMENTI ---
    # Anche qui: tutto l'output "a rischio" viene catturato in $rawOutput e filtrato alla fine,
    # così qualunque leak (booleani, valori di Log non soppressi, ecc.) viene scartato.
    $rawOutput = & {
        try {
            $tempFile = "$env:TEMP\choco_outdated_$([guid]::NewGuid().ToString('N')).txt"
            $proc = Start-Process -FilePath $chocoExe -ArgumentList "outdated --limit-output --no-color --no-progress" -NoNewWindow -PassThru -RedirectStandardOutput $tempFile -RedirectStandardError "$tempFile.err"
            $null = $proc.WaitForExit(60000)

            $outdated = @()
            $rawLines = @(Get-Content $tempFile -ErrorAction SilentlyContinue)
            Log "[DEBUG] choco outdated output raw: $($rawLines.Count) linee"
            foreach ($line in $rawLines) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $parts = $line -split "\|" | ForEach-Object { $_.Trim() }
                $firstField = $parts[0]
                # NON escludere "chocolatey"!
                if ([string]::IsNullOrWhiteSpace($firstField) -or $firstField -eq "-") {
                    Log "[DEBUG] Riga outdated scartata (vuota o '-'): '$line'"
                    continue
                }
                if ($parts.Count -ge 3 -and -not [string]::IsNullOrWhiteSpace($parts[1]) -and -not [string]::IsNullOrWhiteSpace($parts[2])) {
                    $outdated += [PSCustomObject]@{
                        Name    = $firstField
                        Current = $parts[1]
                        Latest  = $parts[2]
                        Pin     = if ($parts.Count -ge 4) { $parts[3] } else { $false }
                    }
                    Log "[DEBUG] Pacchetto outdated accettato: $firstField|$($parts[1])|$($parts[2])"
                } else {
                    Log "[DEBUG] Riga outdated scartata (dati incompleti): '$line'"
                }
            }

            Remove-Item $tempFile, "$tempFile.err" -Force -ErrorAction SilentlyContinue
            $outdated
        } catch {
            Log "[!] Errore Get-ChocolateyOutdated: $($_.Exception.Message)"
        }
    }

    return ,@($rawOutput | Where-Object { $_ -is [PSCustomObject] -and $_.PSObject.Properties.Name -contains 'Name' -and $_.PSObject.Properties.Name -contains 'Current' -and $_.PSObject.Properties.Name -contains 'Latest' })
}

function Update-EdgeBrowser {
    if (Test-Cancel) { return }

    Log ""
    Log "==============================================================================================="
    Log "[>] AGGIORNAMENTO EDGE"
    Log "==============================================================================================="
    Update-Progress 10
    Update-Status "[...] Verifica versione Edge..." $fgColor
    Flush-LogBuffer; Pump-UI

    # Helper: legge la versione installata di Edge dalla cartella versionata
    $getEdgeVersion = {
        $dirs = @(
            "${env:ProgramFiles(x86)}\Microsoft\Edge\Application",
            "$env:ProgramFiles\Microsoft\Edge\Application"
        )
        foreach ($dir in $dirs) {
            if (Test-Path $dir) {
                $v = Get-ChildItem $dir -Directory -ErrorAction SilentlyContinue |
                     Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' } |
                     Sort-Object { [version]$_.Name } -Descending |
                     Select-Object -First 1 -ExpandProperty Name
                if ($v) { return $v }
            }
        }
        return $null
    }

    $verInstalled = & $getEdgeVersion
    if (-not $verInstalled) {
        Log "[!] Edge non trovato sul sistema."
        Update-Progress 100
        Update-Status "[!] Edge non trovato" $warningColor
        Flush-LogBuffer; Pump-UI
        return
    }

    Log "[i] Versione installata: $verInstalled"

    # 1. PRE-VERIFICA: confronta con l'ultima versione disponibile ufficiale
    $latestRelease = $null
    $latestVer = $null
    $latestMsiUrl = $null

    try {
        Log "[...] Controllo ultima versione disponibile..."
        Flush-LogBuffer; Pump-UI

        $arch = if ($env:PROCESSOR_ARCHITECTURE -match 'ARM64') { "arm64" } else { "x64" }
        $api = Invoke-RestMethod -Uri "https://edgeupdates.microsoft.com/api/products?view=enterprise" -TimeoutSec 20
        $stable = $api | Where-Object { $_.Product -eq "Stable" } | Select-Object -First 1
        $latestRelease = $stable.Releases |
                         Where-Object { $_.Platform -eq "Windows" -and $_.Architecture -eq $arch } |
                         Select-Object -First 1

        if ($latestRelease) {
            $latestVer = $latestRelease.ProductVersion
            $msiArtifact = $latestRelease.Artifacts | Where-Object { $_.ArtifactName -eq "msi" } | Select-Object -First 1
            if ($msiArtifact) { $latestMsiUrl = $msiArtifact.Location }
        }
    } catch {
        Log "[!] Impossibile interrogare l'API Microsoft: $($_.Exception.Message)"
    }

    if ($latestVer) {
        Log "[i] Ultima versione disponibile: $latestVer"

        if ([version]$verInstalled -ge [version]$latestVer) {
            Log "[OK] Edge è già aggiornato all'ultima versione ($verInstalled)."
            Log "==============================================================================================="
            Log ""
            Update-Progress 100
            Update-Status "[OK] Edge già aggiornato" $successColor
            Flush-LogBuffer; Pump-UI
            return
        }

        Log "[!] Aggiornamento disponibile: $verInstalled → $latestVer"
    } else {
        Log "[!] Versione più recente non determinata; procedo con tentativo di aggiornamento."
    }
    Flush-LogBuffer; Pump-UI

    # Da qui in poi l'aggiornamento serve davvero.
    # 2. Chiudi processi Edge
    Log "[...] Chiusura processi Edge..."
    Flush-LogBuffer; Pump-UI
    try {
        Get-Process -Name "msedge", "MicrosoftEdgeUpdate" -ErrorAction SilentlyContinue |
            Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
    } catch { }

    $updated = $false
    $verAfter = $verInstalled
    $targetVer = if ($latestVer) { [version]$latestVer } else { $null }

    # Helper per verificare se siamo arrivati alla versione target
    $checkUpdated = {
        param([string]$Before, $Target)
        $now = & $getEdgeVersion
        if (-not $now) { return $false }
        if ($Target) {
            return ([version]$now -ge $Target)
        }
        return ($now -ne $Before)
    }

    # 3. Tentativo 1: MicrosoftEdgeUpdate.exe con polling
    Log "[1/3] Aggiornatore nativo MicrosoftEdgeUpdate..."
    Flush-LogBuffer; Pump-UI
    $edgeUpdater = "${env:ProgramFiles(x86)}\Microsoft\EdgeUpdate\MicrosoftEdgeUpdate.exe"

    if (Test-Path $edgeUpdater) {
        try {
            $args = "/silent /install appguid={56EB18F8-B008-4CBD-B6D2-8C97FE7E9062}&appname=Microsoft%20Edge&needsadmin=True"
            Start-Process -FilePath $edgeUpdater -ArgumentList $args -NoNewWindow -ErrorAction SilentlyContinue | Out-Null
        } catch {
            Log "[!] Errore avvio updater nativo: $($_.Exception.Message)"
        }

        for ($i = 0; $i -lt 30; $i++) {
            if (Test-Cancel) { return }
            Start-Sleep -Seconds 1
            Pump-UI
            if (& $checkUpdated $verInstalled $targetVer) {
                $updated = $true
                break
            }
        }
        if ($updated) {
            $verAfter = & $getEdgeVersion
            Log "[OK] Aggiornato con updater nativo: $verInstalled → $verAfter"
        } else {
            Log "[i] Updater nativo non ha completato l'aggiornamento."
        }
    } else {
        Log "[!] MicrosoftEdgeUpdate.exe non trovato."
    }

    # 4. Tentativo 2: winget
    if (-not $updated) {
        Log "[2/3] Tentativo con winget..."
        Flush-LogBuffer; Pump-UI

        if (Test-WingetAvailable) {
            $wgArgs = "upgrade --id Microsoft.Edge -e --accept-package-agreements --accept-source-agreements --force --silent"
            if (Get-Command Run-ProcessRealtime -ErrorAction SilentlyContinue) {
                Run-ProcessRealtime "winget" $wgArgs "Winget Edge Upgrade" 20 60
            } else {
                $p = Start-Process -FilePath "winget" -ArgumentList $wgArgs -NoNewWindow -PassThru -Wait
                Log "[i] winget uscito con codice: $($p.ExitCode)"
            }
            Start-Sleep -Seconds 3

            if (& $checkUpdated $verInstalled $targetVer) {
                $updated = $true
                $verAfter = & $getEdgeVersion
                Log "[OK] Aggiornato con winget: $verInstalled → $verAfter"
            } else {
                Log "[i] winget non ha modificato la versione."
            }
        } else {
            Log "[!] winget non disponibile."
        }
    }

    # 5. Tentativo 3: MSI Enterprise ufficiale
    if (-not $updated) {
        Log "[3/3] Forzatura tramite MSI Enterprise Microsoft..."
        Flush-LogBuffer; Pump-UI

        try {
            if (-not $latestMsiUrl) {
                $arch = if ($env:PROCESSOR_ARCHITECTURE -match 'ARM64') { "arm64" } else { "x64" }
                $api = Invoke-RestMethod -Uri "https://edgeupdates.microsoft.com/api/products?view=enterprise" -TimeoutSec 30
                $stable = $api | Where-Object { $_.Product -eq "Stable" } | Select-Object -First 1
                $release = $stable.Releases | Where-Object { $_.Platform -eq "Windows" -and $_.Architecture -eq $arch } | Select-Object -First 1
                $artifact = $release.Artifacts | Where-Object { $_.ArtifactName -eq "msi" } | Select-Object -First 1
                $latestMsiUrl = $artifact.Location
            }

            if (-not $latestMsiUrl) { throw "URL MSI non disponibile." }

            $msiPath = Join-Path $env:TEMP "MicrosoftEdgeEnterprise.msi"
            $msiLog  = Join-Path $env:TEMP "MicrosoftEdgeEnterprise_install.log"

            Log "[...] Download MSI Edge..."
            Flush-LogBuffer; Pump-UI
            Invoke-WebRequest -Uri $latestMsiUrl -OutFile $msiPath -UseBasicParsing -TimeoutSec 300

            Log "[...] Installazione MSI silenziosa..."
            Flush-LogBuffer; Pump-UI
            $msiProc = Start-Process -FilePath "msiexec.exe" `
                -ArgumentList "/i `"$msiPath`" /qn /norestart /L*v `"$msiLog`"" `
                -PassThru -Wait
            Log "[i] msiexec codice uscita: $($msiProc.ExitCode)"
            Start-Sleep -Seconds 3

            if (& $checkUpdated $verInstalled $targetVer) {
                $updated = $true
                $verAfter = & $getEdgeVersion
                Log "[OK] Aggiornato tramite MSI: $verInstalled → $verAfter"
            } else {
                Log "[!] MSI eseguito ma versione non aggiornata."
            }

            Remove-Item $msiPath -Force -ErrorAction SilentlyContinue
        } catch {
            Log "[X] Errore fase MSI: $($_.Exception.Message)"
        }
    }

    # 6. Esito finale
    Log ""
    if ($updated) {
        Log "[OK] Edge aggiornato con successo: $verInstalled → $verAfter"
        Update-Status "[OK] Edge aggiornato" $successColor
    } else {
        Log "[!] Impossibile aggiornare Edge. Versione attuale: $(& $getEdgeVersion)"
        Update-Status "[!] Edge non aggiornato" $warningColor
    }

    Log "==============================================================================================="
    Log ""
    Update-Progress 100
    Flush-LogBuffer; Pump-UI
}

# ================================================================
# Helper: esecuzione asincrona del comando 'store'
# ================================================================
function Read-StoreOutputFile {
    param([string]$Path)
    if (-not (Test-Path $Path)) { return @() }
    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        if ($bytes.Length -eq 0) { return @() }

        try { [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance) } catch { }

        $candidates = @()
        try { $candidates += [System.Text.Encoding]::UTF8 } catch { }
        try { $candidates += [System.Text.Encoding]::GetEncoding(850) } catch { }
        try { $candidates += [System.Text.Encoding]::GetEncoding(437) } catch { }
        try { $candidates += [System.Text.Encoding]::GetEncoding(1252) } catch { }

        foreach ($enc in $candidates) {
            try {
                $text = $enc.GetString($bytes)
                if ($text -match 'Updates|Checking|Started|Microsoft|Publisher|Version|No updates|nessun aggiornamento') {
                    return ($text -split "`r?`n")
                }
            } catch { }
        }

        return ([System.Text.Encoding]::UTF8.GetString($bytes) -split "`r?`n")
    }
    catch { return @() }
}

function Invoke-StoreCliAsync {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Arguments,
        [int]$TimeoutSeconds = 180,
        [int]$HeartbeatSeconds = 30
    )

    $tempOut = Join-Path $env:TEMP "store_out_$([guid]::NewGuid().ToString('N')).txt"
    $tempErr = Join-Path $env:TEMP "store_err_$([guid]::NewGuid().ToString('N')).txt"
    $proc = $null

    try {
        $storeCmd = Get-Command store -ErrorAction Stop
        $psExe = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }

        switch ($storeCmd.CommandType) {
            'Application' {
                $proc = Start-Process -FilePath $storeCmd.Source -ArgumentList $Arguments -NoNewWindow -PassThru `
                    -RedirectStandardOutput $tempOut -RedirectStandardError $tempErr -ErrorAction Stop
            }
            'ExternalScript' {
                $proc = Start-Process -FilePath $psExe `
                    -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$($storeCmd.Source)`" $Arguments" `
                    -NoNewWindow -PassThru -RedirectStandardOutput $tempOut -RedirectStandardError $tempErr -ErrorAction Stop
            }
            default {
                Log "[i] Comando 'store' non è un eseguibile ($($storeCmd.CommandType)); esecuzione sincrona."
                Flush-LogBuffer; Pump-UI
                $out = @()
                try {
                    $out = @(Invoke-Expression "& store $Arguments" 2>&1 | ForEach-Object { [string]$_ })
                } catch {
                    $out = @("Errore: $($_.Exception.Message)")
                }
                return @{ Output = $out; ExitCode = $LASTEXITCODE; Sync = $true }
            }
        }

        $elapsedMs = 0
        $timeoutMs = $TimeoutSeconds * 1000
        $heartbeatMs = $HeartbeatSeconds * 1000
        $lastHeartbeatMs = 0

        while (-not $proc.HasExited) {
            if (Test-Cancel) {
                try { $proc.Kill() } catch { }
                return @{ Output = @(); ExitCode = -1; Cancelled = $true }
            }
            if ($elapsedMs -ge $timeoutMs) {
                try { $proc.Kill() } catch { }
                return @{ Output = @(); ExitCode = -2; TimedOut = $true }
            }

            Start-Sleep -Milliseconds 300
            $elapsedMs += 300
            Pump-UI

            if (($elapsedMs - $lastHeartbeatMs) -ge $heartbeatMs) {
                $lastHeartbeatMs = $elapsedMs
                $sec = [Math]::Round($elapsedMs / 1000)
                Log "[...] Comando Store in esecuzione da ${sec}s..."
                Flush-LogBuffer
                Pump-UI
            }
        }

        $output = @()
        if (Test-Path $tempOut) { $output = @(Read-StoreOutputFile -Path $tempOut) }
        if (Test-Path $tempErr) {
            $errLines = @(Read-StoreOutputFile -Path $tempErr | Where-Object { $_.Trim() })
            if ($errLines.Count -gt 0) { $output += $errLines }
        }

        return @{ Output = $output; ExitCode = $proc.ExitCode }
    }
    catch {
        return @{ Output = @("Errore: $($_.Exception.Message)"); ExitCode = -99 }
    }
    finally {
        Remove-Item $tempOut -Force -ErrorAction SilentlyContinue
        Remove-Item $tempErr -Force -ErrorAction SilentlyContinue
    }
}

function Do-StoreUpdate {
    if (Test-Cancel) { return }

    Log ""
    Log "==============================================================================================="
    Log "[>] AGGIORNAMENTO MICROSOFT STORE"
    Log "==============================================================================================="

    Update-Progress 30
    Update-Status "[...] Microsoft Store..." $fgColor
    Flush-LogBuffer
    Pump-UI

    $storeCommand = Get-Command store -ErrorAction SilentlyContinue
    if (-not $storeCommand) {
        Log "[X] Microsoft Store CLI non disponibile."
        Update-Status "[X] Store CLI non trovato" $warningColor
        Flush-LogBuffer
        Update-Progress 100
        Pump-UI
        return
    }

    $getUpdateCount = {
        param([object[]]$Lines)

        $allText = ($Lines | ForEach-Object { [string]$_ }) -join "`n"
        if ($allText -match '(?i)Updates\s+started\s*\((\d+)\)') {
            return [pscustomobject]@{ Known = $true; Count = [int]$Matches[1] }
        }

        $hasTable = $false
        $count = 0
        foreach ($lineObject in $Lines) {
            $line = [string]$lineObject
            if ($line -match '[│|]') {
                $cells = $line -split '[│|]'
                if ($cells.Count -ge 3) {
                    $firstCell = $cells[1].Trim()
                    if ($firstCell -eq 'Name') { $hasTable = $true; continue }
                    if ($firstCell) {
                        $hasTable = $true
                        $count++
                    }
                }
            }
        }

        if ($hasTable) {
            return [pscustomobject]@{ Known = $true; Count = $count }
        }

        if ($allText -match '(?i)no updates|no available updates|nessun aggiornamento|non sono disponibili aggiornamenti') {
            return [pscustomobject]@{ Known = $true; Count = 0 }
        }

        return [pscustomobject]@{ Known = $false; Count = -1 }
    }

    $oldConsoleEncoding = [Console]::OutputEncoding
    $oldOutputEncoding = $OutputEncoding
    $utf8 = New-Object System.Text.UTF8Encoding($false)

    $initialCount = 0
    $lastRemaining = -1
    $pollIntervalSeconds = 30
    $maxWaitSeconds = 1800
    $elapsedSeconds = 0
    $completed = $false
    $cancelled = $false
    $monitorError = $false

    try {
        [Console]::OutputEncoding = $utf8
        $OutputEncoding = $utf8

        Log "[OK] Microsoft Store CLI trovato."
        Log "[...] Ricerca e avvio installazione aggiornamenti..."
        Log "[i] Le app vengono rilevate dinamicamente su questo PC."
        Flush-LogBuffer
        Pump-UI

        # --- Avvio installazione (asincrono) ---
        $applyResult = Invoke-StoreCliAsync -Arguments "updates --apply" -TimeoutSeconds 300

        if ($applyResult.Cancelled) {
            $cancelled = $true
        }
        elseif ($applyResult.TimedOut) {
            Log "[X] Timeout durante l'avvio degli aggiornamenti."
            Update-Status "[!] Timeout avvio Store" $warningColor
            $monitorError = $true
        }
        else {
            foreach ($line in $applyResult.Output) {
                if ($null -ne $line -and ([string]$line).Trim()) {
                    Log ([string]$line)
                    Pump-UI
                }
            }

            if ($applyResult.ExitCode -ne 0) {
                Log "[X] La CLI ha restituito il codice $($applyResult.ExitCode) durante l'avvio."
                Update-Status "[!] Errore avvio aggiornamenti Store" $warningColor
                $monitorError = $true
            }
            else {
                $initialSnapshot = & $getUpdateCount $applyResult.Output
                if ($initialSnapshot.Known) {
                    $initialCount = [int]$initialSnapshot.Count
                }

                if ($initialCount -le 0) {
                    Log "[OK] Nessun aggiornamento da installare, oppure nessun aggiornamento segnalato dalla CLI."
                    $completed = $true
                }
                else {
                    Log ""
                    Log "[OK] Installazione avviata per $initialCount aggiornamenti."
                    Log "[i] Monitoraggio ogni $pollIntervalSeconds secondi; attesa massima 30 minuti."
                    Log "[i] L'avanzamento indica gli aggiornamenti non più segnalati dalla CLI, non la percentuale di download."
                    Flush-LogBuffer
                    Pump-UI

                    $lastRemaining = $initialCount
                    while ($elapsedSeconds -lt $maxWaitSeconds) {
                        for ($second = 0; $second -lt $pollIntervalSeconds; $second++) {
                            if (Test-Cancel) {
                                $cancelled = $true
                                break
                            }
                            $remainingWait = $pollIntervalSeconds - $second
                            Update-Status "[...] Store: prossimo controllo tra ${remainingWait}s" $fgColor
                            Pump-UI
                            Start-Sleep -Seconds 1
                        }
                        if ($cancelled) { break }
                        $elapsedSeconds += $pollIntervalSeconds

                        Log "[...] Verifica aggiornamenti residui..."
                        Flush-LogBuffer
                        Pump-UI

                        # --- Verifica (asincrona) ---
                        $checkResult = Invoke-StoreCliAsync -Arguments "updates" -TimeoutSeconds 120

                        if ($checkResult.Cancelled) {
                            $cancelled = $true
                            break
                        }
                        if ($checkResult.TimedOut) {
                            Log "[!] Timeout durante la verifica; riprovo al prossimo controllo."
                            continue
                        }

                        $checkOutput = $checkResult.Output
                        $checkExitCode = $checkResult.ExitCode
                        $snapshot = & $getUpdateCount $checkOutput

                        if ($checkExitCode -ne 0 -or -not $snapshot.Known) {
                            Log "[!] Verifica temporaneamente non disponibile; riprovo al prossimo controllo."
                            Update-Status "[...] Verifica Store in corso" $fgColor
                            Flush-LogBuffer
                            Pump-UI
                            continue
                        }

                        $remaining = [int]$snapshot.Count
                        $completedCount = [Math]::Max(0, $initialCount - $remaining)
                        $percent = [int][Math]::Round(($completedCount / [double]$initialCount) * 100)
                        $percent = [Math]::Min(100, [Math]::Max(0, $percent))

                        if ($remaining -lt $lastRemaining) {
                            Log "[OK] Aggiornamenti non più segnalati: $completedCount di $initialCount."
                            Log "[...] Aggiornamenti ancora disponibili: $remaining."
                            $lastRemaining = $remaining
                        }
                        else {
                            Log "[i] Stato invariato: $remaining aggiornamenti ancora segnalati dalla CLI."
                        }

                        Log "[AVANZAMENTO VERIFICATO] $completedCount/$initialCount ($percent%)."
                        Set-StepProgress $percent 30 40
                        Update-Status "[...] Store: $completedCount/$initialCount verificati" $fgColor
                        Flush-LogBuffer
                        Pump-UI

                        if ($remaining -eq 0) {
                            $completed = $true
                            break
                        }
                    }
                }
            }
        }
    }
    catch {
        Log "[X] Errore Microsoft Store: $($_.Exception.Message)"
        Update-Status "[X] Errore Store" $warningColor
        $monitorError = $true
    }
    finally {
        try {
            [Console]::OutputEncoding = $oldConsoleEncoding
            $OutputEncoding = $oldOutputEncoding
        }
        catch { }
    }

    Log ""
    Log "==============================================================================================="
    Log "[>] RIEPILOGO MICROSOFT STORE"
    Log "==============================================================================================="

    if ($cancelled) {
        Log "[!] Monitoraggio interrotto su richiesta. Le installazioni già avviate potrebbero continuare in background."
        Update-Status "[!] Monitoraggio Store interrotto" $warningColor
    }
    elseif ($completed -and -not $monitorError) {
        if ($initialCount -gt 0) {
            Log "[OK] La CLI non segnala più aggiornamenti disponibili."
            Log "[OK] Aggiornamenti non più segnalati come disponibili: $initialCount/$initialCount."
        }
        else {
            Log "[OK] Nessun aggiornamento residuo segnalato."
        }
        Update-Status "[OK] Store - nessun residuo segnalato" $successColor
    }
    elseif ($monitorError) {
        Log "[!] Impossibile confermare il completamento di tutti gli aggiornamenti."
        Update-Status "[!] Store - esito non verificato" $warningColor
    }
    else {
        $remainingAtEnd = if ($lastRemaining -ge 0) { $lastRemaining } else { $initialCount }
        Log "[!] Tempo massimo di monitoraggio raggiunto ($([Math]::Round($maxWaitSeconds / 60)) minuti)."
        Log "[!] Aggiornamenti ancora segnalati: $remainingAtEnd."
        Log "[i] Le installazioni possono continuare in background."
        Update-Status "[!] Store - aggiornamenti ancora in corso" $warningColor
    }

    Log "==============================================================================================="
    Set-StepProgress 100 30 40
    Update-Progress 100
    Flush-LogBuffer
    Pump-UI
}


function Do-SearchWU {
    if (Test-Cancel) { return }
    Log ""; Log "==============================================================================================="; Log "[>] RICERCA: Windows Update"; Log "==============================================================================================="
    Update-Progress 50
    Update-Status "[...] Ricerca WU..." $fgColor
    Flush-LogBuffer; Pump-UI
    if (-not $global:isAdmin) {
        Log "[!] Servono privilegi admin."
        Update-Status "[!] Privilegi insufficienti" $warningColor
        Flush-LogBuffer; Update-Progress 100; return
    }
    try {
        $session = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        Pump-UI
        $result = $searcher.Search("IsInstalled=0 and Type='Software'")
        Pump-UI
        if ($result.Updates.Count -gt 0) {
            Log "[OK] Trovati $($result.Updates.Count):"
            for ($i = 0; $i -lt $result.Updates.Count; $i++) {
                $u = $result.Updates.Item($i)
                $kb = ""
                if ($u.KBArticleIDs.Count -gt 0) { $kb = "KB$($u.KBArticleIDs.Item(0)) - " }
                Log " $($i+1). $kb$($u.Title)"
            }
            $script:pendingUpdates = $result
        } else {
            Log "[OK] Nessun aggiornamento."
            $script:pendingUpdates = $null
        }
    } catch {
        Log "[X] $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Update-Progress 100
    Update-Status "[OK] Ricerca completata" $successColor
    Flush-LogBuffer; Pump-UI
}

function Do-InstallWU {
    if (Test-Cancel) { return }
    Log ""; Log "==============================================================================================="; Log "[>] INSTALLAZIONE: Windows Update"; Log "==============================================================================================="
    Update-Progress 70
    Update-Status "[...] Installazione WU..." $fgColor
    Flush-LogBuffer; Pump-UI
    if (-not $global:isAdmin) {
        Log "[X] Servono privilegi admin."
        Update-Status "[!] Privilegi insufficienti" $warningColor
        Flush-LogBuffer; Update-Progress 100; return
    }
    try {
        if (-not $script:pendingUpdates) {
            $session = New-Object -ComObject Microsoft.Update.Session
            $script:pendingUpdates = $session.CreateUpdateSearcher().Search("IsInstalled=0 and Type='Software'")
            Pump-UI
        }
        $sr = $script:pendingUpdates
        if ($sr.Updates.Count -eq 0) {
            Log "[OK] Nessun aggiornamento."
        } else {
            Set-StepProgress 10 70 85
            $dlC = New-Object -ComObject Microsoft.Update.UpdateColl
            for ($i = 0; $i -lt $sr.Updates.Count; $i++) {
                $u = $sr.Updates.Item($i)
                if (-not $u.EulaAccepted) { $u.AcceptEula() }
                if (-not $u.IsDownloaded) { $dlC.Add($u) | Out-Null }
            }
            if ($dlC.Count -gt 0) {
                Log " [DL] Download..."
                Flush-LogBuffer; Pump-UI
                $session = New-Object -ComObject Microsoft.Update.Session
                $dl = $session.CreateUpdateDownloader()
                $dl.Updates = $dlC
                $dl.Download() | Out-Null
                Pump-UI
                Set-StepProgress 50 70 85
            }
            $iC = New-Object -ComObject Microsoft.Update.UpdateColl
            for ($i = 0; $i -lt $sr.Updates.Count; $i++) {
                $u = $sr.Updates.Item($i)
                if ($u.IsDownloaded) { $iC.Add($u) | Out-Null }
            }
            if ($iC.Count -gt 0) {
                Log " [PKG] Installazione..."
                Flush-LogBuffer; Pump-UI
                $session = New-Object -ComObject Microsoft.Update.Session
                $inst = $session.CreateUpdateInstaller()
                $inst.Updates = $iC
                Pump-UI
                $ir = $inst.Install()
                Pump-UI
                for ($i = 0; $i -lt $iC.Count; $i++) {
                    $rc = $ir.GetUpdateResult($i).ResultCode
                    $st = switch ($rc) { 2 { "[OK]" } 3 { "[OK*]" } 4 { "[X]" } 5 { "[!]" } default { "[?]" } }
                    Log " $st $($iC.Item($i).Title)"
                    Set-StepProgress ([Math]::Round((($i + 1) / $iC.Count) * 100)) 70 85
                    Pump-UI
                }
                if ($ir.RebootRequired) {
                    Log ""
                    Log "[!] RIAVVIO NECESSARIO."
                }
            }
        }
        $script:pendingUpdates = $null
    } catch {
        Log "[X] $($_.Exception.Message)"
    }
    Log "==============================================================================================="; Log ""
    Set-StepProgress 100 70 85
    Update-Progress 100
    Update-Status "[OK] Installazione completata" $successColor
    Flush-LogBuffer; Pump-UI
}

function Do-DriverUpdate {
    if (Test-Cancel) { return }
    
    Log ""
    Log "==============================================================================================="
    Log "[>] AGGIORNAMENTO DRIVER (WU + Winget)"
    Log "==============================================================================================="
    Update-Status "[...] Driver..." $accentColor
    Flush-LogBuffer; Pump-UI
    
    if (-not $global:isAdmin) {
        Log "[X] Richiesti privilegi admin per driver"
        Update-Status "[!] Admin richiesto" $warningColor
        Flush-LogBuffer; Update-Progress 100; return
    }
    
    $wuDrivers = @()
    $wingetDrivers = @()
    
    Log "[1/2] Ricerca driver via Windows Update..."
    Flush-LogBuffer; Pump-UI
    
    try {
        $session = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        $wuResult = $searcher.Search("IsInstalled=0 and Type='Driver'")
        Pump-UI
        
        if ($wuResult.Updates.Count -gt 0) {
            foreach ($d in $wuResult.Updates) {
                $wuDrivers += [PSCustomObject]@{ Source = "WU"; Title = $d.Title; Driver = $d }
            }
            Log "[OK] Windows Update: Trovati $($wuDrivers.Count) driver"
            foreach ($d in $wuDrivers) { Log "      → $($d.Title)"; Pump-UI }
        } else {
            Log "[OK] Windows Update: Nessun driver disponibile"
        }
    } catch {
        Log "[!] Windows Update: $($_.Exception.Message)"
    }
    
    Log ""
    Log "[2/2] Ricerca driver via Winget..."
    Flush-LogBuffer; Pump-UI
    
    if (Test-WingetAvailable) {
        try {
            $tempFile = "$env:TEMP\winget_drivers_$([guid]::NewGuid().ToString('N')).txt"
            $process = Start-Process -FilePath "winget" -ArgumentList "list --upgrade-available --accept-source-agreements" -NoNewWindow -Wait -PassThru -RedirectStandardOutput $tempFile -RedirectStandardError "$tempFile.err"
            $output = Get-Content $tempFile -ErrorAction SilentlyContinue
            
            foreach ($line in $output) {
                if ($line -and $line.Trim() -and 
                    $line -match "driver|Driver|GPU|NVIDIA|nvidia|AMD|amd|Intel|intel|Realtek|realtek|Audio|audio|Wireless|wireless|Bluetooth|bluetooth|Wi-Fi|LAN|Chipset|chipset|Graphics|graphics|Display|display|Network|network" -and
                    $line -notmatch "^---" -and $line -notmatch "^Nome" -and $line -notmatch "^Name" -and $line -notmatch "Nessun aggiornamento" -and $line -notmatch "non è stato trovato" -and $line -notmatch "include-unknown") {
                    $parts = $line -split "\s{2,}"
                    $id = if ($parts.Count -ge 2) { $parts[1].Trim() } else { $null }
                    $wingetDrivers += [PSCustomObject]@{ Source = "Winget"; Title = $line.Trim(); Id = $id }
                }
            }
            
            Remove-Item $tempFile -Force -ErrorAction SilentlyContinue
            Remove-Item "$tempFile.err" -Force -ErrorAction SilentlyContinue
            
            if ($wingetDrivers.Count -gt 0) {
                Log "[OK] Winget: Trovati $($wingetDrivers.Count) driver"
                foreach ($d in $wingetDrivers) { Log "      → $($d.Title)"; Pump-UI }
            } else {
                Log "[OK] Winget: Nessun driver disponibile"
            }
        } catch {
            Log "[!] Winget: $($_.Exception.Message)"
        }
    } else {
        Log "[!] Winget: Non disponibile"
    }
    
    Log ""
    Log "==============================================================================================="
    Log "[RIEPILOGO DRIVER]"
    Log "==============================================================================================="
    Log ""
    Log "   Fonte          │ Quantità"
    Log "   ───────────────┼──────────"
    Log "   Windows Update │ $($wuDrivers.Count)"
    Log "   Winget         │ $($wingetDrivers.Count)"
    Log "   ───────────────┼──────────"
    Log "   TOTALE         │ $($wuDrivers.Count + $wingetDrivers.Count)"
    Log ""
    
    $totalDrivers = $wuDrivers.Count + $wingetDrivers.Count
    
    if ($totalDrivers -eq 0) {
        Log "[OK] Nessun driver da aggiornare - Sistema aggiornato!"
        Log "==============================================================================================="
        Log ""
        Update-Progress 100
        Update-Status "[OK] Driver aggiornati" $successColor
        Flush-LogBuffer; Pump-UI
        return
    }
    
    $response = [System.Windows.Forms.MessageBox]::Show("Trovati $totalDrivers driver aggiornabili:`n`nWindows Update: $($wuDrivers.Count)`nWinget: $($wingetDrivers.Count)`n`nScegliere fonte:", "Aggiornamento Driver", "YesNoCancel", "Question")
    
    $installWU = $false
    $installWinget = $false
    
    if ($response -eq [System.Windows.Forms.DialogResult]::Cancel) {
        Log "[i] Operazione annullata dall'utente"
        Log "==============================================================================================="
        Log ""
        Update-Progress 100; Update-Status "[OK] Driver" $successColor; Flush-LogBuffer; Pump-UI
        return
    }
    
    if ($wuDrivers.Count -gt 0 -and $wingetDrivers.Count -gt 0) {
        if ($response -eq "Yes") { $installWU = $true; $installWinget = $true; Log "[i] Scelta: ENTRAMBI" }
        elseif ($response -eq "No") { $installWinget = $true; Log "[i] Scelta: Solo Winget" }
    } elseif ($wuDrivers.Count -gt 0) {
        if ($response -eq "Yes") { $installWU = $true; Log "[i] Scelta: Windows Update" }
    } elseif ($wingetDrivers.Count -gt 0) {
        if ($response -eq "Yes") { $installWinget = $true; Log "[i] Scelta: Winget" }
    }
    
    Log ""
    
    if ($installWU -and $wuDrivers.Count -gt 0) {
        Log "==============================================================================================="
        Log "[INSTALLAZIONE] Windows Update - $($wuDrivers.Count) driver"
        Log "==============================================================================================="
        Flush-LogBuffer; Pump-UI
        
        try {
            Log "[DL] Download driver in corso..."
            Flush-LogBuffer; Pump-UI
            $session = New-Object -ComObject Microsoft.Update.Session
            $downloader = $session.CreateUpdateDownloader()
            $downloader.Updates = $wuResult.Updates
            $downloadResult = $downloader.Download()
            
            if ($downloadResult.ResultCode -eq 2) {
                Log "[OK] Download completato"
                Log "[PKG] Installazione in corso..."
                Flush-LogBuffer; Pump-UI
                $installer = $session.CreateUpdateInstaller()
                $installer.Updates = $wuResult.Updates
                $installResult = $installer.Install()
                
                Log ""; Log "[RISULTATI WU]:"
                for ($i = 0; $i -lt $wuResult.Updates.Count; $i++) {
                    $res = $installResult.GetUpdateResult($i)
                    $status = if ($res.ResultCode -eq 2) { "[OK]" } else { "[X] Codice: $($res.ResultCode)" }
                    Log "   $status $($wuResult.Updates.Item($i).Title)"
                    Pump-UI
                }
                if ($installResult.RebootRequired) { Log ""; Log "[!] RIAVVIO NECESSARIO per attivare i driver WU" }
            } else {
                Log "[X] Errore download (codice: $($downloadResult.ResultCode))"
            }
        } catch {
            Log "[X] Errore installazione WU: $($_.Exception.Message)"
        }
        Log ""
    }
    
    if ($installWinget -and $wingetDrivers.Count -gt 0) {
        Log "==============================================================================================="
        Log "[INSTALLAZIONE] Winget - $($wingetDrivers.Count) driver"
        Log "==============================================================================================="
        Flush-LogBuffer; Pump-UI
        
        $installed = 0; $failed = 0
        foreach ($d in $wingetDrivers) {
            if (Test-Cancel) { break }
            if ($d.Id) {
                Log "[i] Installazione: $($d.Id)"
                Flush-LogBuffer; Pump-UI
                winget upgrade $d.Id --accept-package-agreements --accept-source-agreements --silent 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) { Log "[OK] Installato: $($d.Id)"; $installed++ }
                elseif ($LASTEXITCODE -eq -1978335189) { Log "[OK] Già aggiornato: $($d.Id)"; $installed++ }
                else { Log "[!] Errore ($LASTEXITCODE): $($d.Id)"; $failed++ }
                Pump-UI
            }
        }
        Log ""; Log "[RIEPILOGO WINGET]: Successo: $installed | Errori: $failed"; Log ""
    }
    
    Log "==============================================================================================="
    Log "[OK] Aggiornamento driver completato"
    Log "==============================================================================================="
    Log ""
    Update-Progress 100
    Update-Status "[OK] Driver" $successColor
    Flush-LogBuffer; Pump-UI
}

# ===== SDI DRIVER - PORTATILE =====
function Do-DriverSDI {
    if (Test-Cancel) { return }

    Log ""
    Log "==============================================================================================="
    Log "[>] SNAPPY DRIVER INSTALLER ORIGIN (via winget)"
    Log "==============================================================================================="
    Update-Status "[...] SDIO via winget..." $accentColor
    Flush-LogBuffer; Pump-UI

    # ----- 1. Verifica winget -----
    try {
        $null = Get-Command winget -ErrorAction Stop
        $wingetVersion = winget --version 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Winget non disponibile" }
        Log "[OK] winget trovato (v$($wingetVersion.Trim()))"
    } catch {
        Log "[X] winget non trovato. Impossibile installare SDIO."
        Update-Status "[X] winget mancante" $warningColor
        Flush-LogBuffer; Update-Progress 100; Pump-UI
        return
    }

    # ----- 2. Funzione helper per trovare sdio -----
    function Find-SdioCommand {
        $cmd = Get-Command "sdio" -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
        $where = where.exe sdio 2>$null
        if ($LASTEXITCODE -eq 0 -and $where) {
            return ($where -split "`r`n" | Select-Object -First 1).Trim()
        }
        return $null
    }

    # ----- 3. Cerca sdio (primo tentativo) -----
    $sdioExe = Find-SdioCommand
    if ($sdioExe) {
        Log "[OK] 'sdio' già disponibile: $sdioExe"
        
        # Avvia SDIO direttamente
        Log "[i] Avvio SDIO..."
        try {
            Start-Process "pwsh.exe" -ArgumentList "-NoExit -Command sdio" -Verb RunAs
            Log "[OK] SDIO avviato in una nuova finestra PowerShell (amministratore)."
        } catch {
            try {
                Start-Process "cmd.exe" -ArgumentList "/k sdio" -Verb RunAs
                Log "[OK] SDIO avviato in una nuova finestra CMD (amministratore)."
            } catch {
                Log "[X] Errore avvio: $($_.Exception.Message)"
            }
        }
        
        Log "==============================================================================================="
        Log "[OK] Snappy Driver Installer Origin avviato!"
        Log "     Comando: sdio"
        Log "==============================================================================================="
        Update-Progress 100
        Update-Status "[OK] SDIO" $successColor
        Flush-LogBuffer; Pump-UI
        return
    }

    # ----- 4. Installazione con winget (mostrando output in tempo reale) -----
    Log "[i] 'sdio' non trovato, installazione tramite winget..."
    Log "[i] Output di winget in tempo reale:"
    Log "───────────────────────────────────────────────────────────────────────────────"
    Flush-LogBuffer; Pump-UI

    # Usa Run-ProcessRealtime per mostrare l'output live
    $installArgs = "install --id=GlennDelahoy.SnappyDriverInstallerOrigin -e --accept-package-agreements --accept-source-agreements"
    
    # Esegui il processo e cattura l'output in tempo reale
    try {
        $proc = Start-Process -FilePath "winget" -ArgumentList $installArgs -NoNewWindow -PassThru -RedirectStandardOutput "$env:TEMP\winget_sdio_out.txt" -RedirectStandardError "$env:TEMP\winget_sdio_err.txt"
        
        # Leggi l'output in tempo reale
        $outputFile = "$env:TEMP\winget_sdio_out.txt"
        $errorFile = "$env:TEMP\winget_sdio_err.txt"
        
        # Crea un timer per leggere l'output mentre il processo è in esecuzione
        $lastSize = 0
        while (-not $proc.HasExited) {
            if (Test-Cancel) { 
                $proc.Kill() 
                Remove-Item $outputFile -Force -ErrorAction SilentlyContinue
                Remove-Item $errorFile -Force -ErrorAction SilentlyContinue
                return 
            }
            
            # Leggi nuovi output
            if (Test-Path $outputFile) {
                $content = Get-Content $outputFile -ErrorAction SilentlyContinue
                if ($content.Count -gt $lastSize) {
                    for ($i = $lastSize; $i -lt $content.Count; $i++) {
                        if ($content[$i] -and $content[$i].Trim()) {
                            Log "   $($content[$i])"
                            Pump-UI
                        }
                    }
                    $lastSize = $content.Count
                }
            }
            
            # Leggi errori
            if (Test-Path $errorFile) {
                $errors = Get-Content $errorFile -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -and $_ -notmatch "wmic" }
                foreach ($err in $errors) {
                    Log "   [!] $err"
                    Pump-UI
                }
                Remove-Item $errorFile -Force -ErrorAction SilentlyContinue
            }
            
            Start-Sleep -Milliseconds 200
            Pump-UI
        }
        
        # Leggi output rimanente dopo la chiusura
        if (Test-Path $outputFile) {
            $content = Get-Content $outputFile -ErrorAction SilentlyContinue
            for ($i = $lastSize; $i -lt $content.Count; $i++) {
                if ($content[$i] -and $content[$i].Trim()) {
                    Log "   $($content[$i])"
                    Pump-UI
                }
            }
        }
        
        # Leggi errori finali
        if (Test-Path $errorFile) {
            $errors = Get-Content $errorFile -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -and $_ -notmatch "wmic" }
            foreach ($err in $errors) {
                Log "   [!] $err"
                Pump-UI
            }
        }
        
        # Pulisci file temporanei
        Remove-Item $outputFile -Force -ErrorAction SilentlyContinue
        Remove-Item $errorFile -Force -ErrorAction SilentlyContinue
        
        Log "───────────────────────────────────────────────────────────────────────────────"
        
        if ($proc.ExitCode -ne 0) {
            Log "[X] winget install fallito (codice: $($proc.ExitCode))"
            Update-Status "[X] Errore installazione" $exitColor
            Flush-LogBuffer; Update-Progress 100; Pump-UI
            return
        }
        Log "[OK] Installazione winget completata con successo"
        Flush-LogBuffer; Pump-UI
        
    } catch {
        Log "[X] Errore durante winget: $($_.Exception.Message)"
        Update-Status "[X] Errore" $exitColor
        Flush-LogBuffer; Update-Progress 100; Pump-UI
        return
    }

    # ----- 5. RICARICA IL PATH E RIPROVA A CERCARE sdio -----
    Log "[...] Ricarica variabili d'ambiente e ricerca sdio..."
    Flush-LogBuffer; Pump-UI

    # Ricarica manualmente il PATH dal registro
    try {
        $machinePath = [Environment]::GetEnvironmentVariable("Path", "Machine")
        $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
        $combined = if ($machinePath -and $userPath) { "$machinePath;$userPath" } elseif ($machinePath) { $machinePath } else { $userPath }
        $env:Path = $combined
        Log "[OK] PATH ricaricato dal registro"
    } catch {
        Log "[!] Impossibile ricaricare il PATH: $($_.Exception.Message)"
    }

    # Attendere un attimo per i link di winget
    Start-Sleep -Milliseconds 500

    # Riprova a cercare sdio
    $sdioExe = Find-SdioCommand
    if (-not $sdioExe) {
        Log "[X] Impossibile trovare 'sdio' dopo il refresh."
        Update-Status "[X] sdio non trovato" $warningColor
        Flush-LogBuffer; Update-Progress 100; Pump-UI
        return
    }
    Log "[OK] 'sdio' ora disponibile: $sdioExe"

    # Verifica che il file esista
    if (-not (Test-Path $sdioExe)) {
        Log "[X] Percorso di 'sdio' non valido: $sdioExe"
        Update-Status "[X] Errore percorso" $exitColor
        Flush-LogBuffer; Update-Progress 100; Pump-UI
        return
    }

    # ----- 6. Copia i file nella cartella lib/SDI -----
    $libDir   = Join-Path $global:scriptRoot "lib"
    $sdiDir   = Join-Path $libDir "SDI"

    Log "[...] Copia file in $sdiDir..."
    Flush-LogBuffer; Pump-UI
    try {
        if (-not (Test-Path $sdiDir)) {
            New-Item -ItemType Directory -Force -Path $sdiDir | Out-Null
            Log "[OK] Creata cartella: $sdiDir"
        }
        $sourceDir = Split-Path $sdioExe -Parent
        Copy-Item -Path "$sourceDir\*" -Destination $sdiDir -Recurse -Force -ErrorAction Stop
        Log "[OK] File copiati in $sdiDir"
    } catch {
        Log "[!] Errore copia file: $($_.Exception.Message)"
    }

    # ----- 7. Assicura che la cartella sia nel PATH -----
    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    if ($userPath -notlike "*$sdiDir*") {
        try {
            $newPath = if ($userPath) { "$userPath;$sdiDir" } else { $sdiDir }
            [Environment]::SetEnvironmentVariable("Path", $newPath, "User")
            Log "[OK] Aggiunto $sdiDir al PATH dell'utente."
        } catch {
            Log "[!] Impossibile aggiornare il PATH: $($_.Exception.Message)"
        }
    } else {
        Log "[OK] $sdiDir già nel PATH."
    }
    # Aggiorna il PATH della sessione corrente
    $env:Path += ";$sdiDir"

    # Crea alias per PowerShell
    try {
        Set-Alias -Name sdio -Value $sdioExe -Scope Global -Force -ErrorAction Stop
        Log "[OK] Alias 'sdio' disponibile in questa sessione."
    } catch {
        Log "[!] Impossibile creare alias: $($_.Exception.Message)"
    }

    # Crea sdio.bat per comodità
    $batPath = Join-Path $sdiDir "sdio.bat"
    if (-not (Test-Path $batPath)) {
        try {
            "@echo off`n`"$sdioExe`" %*" | Out-File -FilePath $batPath -Encoding ASCII -Force
            Log "[OK] Creato script 'sdio.bat' in $sdiDir"
        } catch {
            Log "[!] Impossibile creare sdio.bat: $($_.Exception.Message)"
        }
    }

    # ----- 8. Avvia SDIO in una nuova finestra -----
    Log "[i] Avvio SDIO..."
    try {
        Start-Process "pwsh.exe" -ArgumentList "-NoExit -Command sdio" -Verb RunAs
        Log "[OK] SDIO avviato in una nuova finestra PowerShell (amministratore)."
    } catch {
        try {
            Start-Process "cmd.exe" -ArgumentList "/k sdio" -Verb RunAs
            Log "[OK] SDIO avviato in una nuova finestra CMD (amministratore)."
        } catch {
            Log "[X] Errore avvio: $($_.Exception.Message)"
        }
    }

    Log ""
    Log "==============================================================================================="
    Log "[OK] Snappy Driver Installer Origin pronto!"
    Log "     Comando: sdio"
    Log "==============================================================================================="
    Log ""

    Update-Progress 100
    Update-Status "[OK] SDIO" $successColor
    Flush-LogBuffer; Pump-UI
}



function Remove-SDITemp {
    Log "[i] Pulizia file SDI temporanei..."
    $removed = 0
    Get-ChildItem "$env:TEMP\SDI_*" -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        Remove-Item $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        Log "[OK] Rimosso: $($_.Name)"
        $removed++
    }
    Remove-Item "$env:TEMP\sdi_*.7z" -Force -ErrorAction SilentlyContinue
    
    if ($removed -eq 0) {
        Log "[OK] Nessun file SDI da pulire"
    } else {
        Log "[OK] Rimossi $removed cartelle SDI"
    }
}

function Do-FullUpdate {
    param([switch]$Force)
    if (Test-Cancel) { return }
    Log ""; Log "==============================================================================================="; if ($Force) { Log "[>] FULL UPDATE FORZATO" } else { Log "[>] FULL UPDATE - AGGIORNAMENTO COMPLETO" }; Log "==============================================================================================="
    Update-Status "[...] Verifica aggiornamento completo..." $infoColor
    Flush-LogBuffer; Pump-UI
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        
        if (-not $Force) {
            $remoteVersionUrl = $global:githubRawUrl + $global:versionFileName
            $remoteVersion = (Invoke-WebRequest -Uri $remoteVersionUrl -UseBasicParsing -TimeoutSec 20).Content.Trim()
            Log "[OK] Versione locale: $($global:currentVersion)"; Log "[OK] Versione remota: $remoteVersion"
            if ($remoteVersion -eq $global:currentVersion) {
                Log "[OK] Tutti i file sono già aggiornati."
                Update-Status "[OK] Già aggiornato" $successColor
                Update-Progress 100
                Flush-LogBuffer; Pump-UI
                return
            }
            Log "[!] Nuova versione completa disponibile!"
        } else {
            Log "[i] Modalità forzata: download di tutti i file indipendentemente dalla versione."
        }
        
        if (-not $Force) {
            $response = [System.Windows.Forms.MessageBox]::Show("Versione $remoteVersion disponibile.`n`nQuesta operazione aggiornerà TUTTI i file nella repository (escluse Prompt e Docs).`n`nProcedere?", "Full Update Disponibile", "YesNo", "Question")
            if ($response -ne "Yes") { Log "[i] Full Update annullato."; Update-Progress 100; return }
        }
        
        $localDir = $global:scriptRoot
        if (-not $localDir -or -not (Test-Path $localDir)) {
            Log "[X] Impossibile determinare la cartella di esecuzione (scriptRoot non valido)."
            Update-Status "[X] Errore percorso" $exitColor
            Update-Progress 100; return
        }
        
        $backupDir = Join-Path $localDir "backup_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
        New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
        Log "[OK] Backup creato in: $backupDir"

        Get-ChildItem -Path $localDir -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
            if ($_.FullName -match [regex]::Escape($backupDir)) { return }
            $relativePath = $_.FullName.Substring($localDir.Length + 1)
            $skip = $false
            $segments = $relativePath -split "\\"
            foreach ($seg in $segments) {
                if ($seg -match '^backup') {
                    $skip = $true
                    break
                }
            }
            if ($skip) { return }
            $backupFile = Join-Path $backupDir $relativePath
            if ($_.PSIsContainer) {
                New-Item -ItemType Directory -Force -Path $backupFile -ErrorAction SilentlyContinue | Out-Null
            } else {
                $backupParent = Split-Path $backupFile -Parent
                if (-not (Test-Path $backupParent)) {
                    New-Item -ItemType Directory -Force -Path $backupParent | Out-Null
                }
                Copy-Item -Path $_.FullName -Destination $backupFile -Force -ErrorAction SilentlyContinue
            }
        }
        Log "[OK] Backup di tutti i file completato."
        
        $apiUrl = "https://api.github.com/repos/$($global:repoOwner)/$($global:repoName)/contents/"
        Log "[>] Download ricorsivo della repository..."
        Invoke-GitHubDownloadRecursive -ApiUrl $apiUrl -LocalPath $localDir
        
        Log ""; Log "==============================================================================================="; Log "[OK] FULL UPDATE COMPLETATO!"; Log "     Backup salvato in: $backupDir"; Log "==============================================================================================="
        Update-Progress 100
        Update-Status "[OK] Full Update completato!" $successColor
        Flush-LogBuffer; Pump-UI
        
        $response = [System.Windows.Forms.MessageBox]::Show("Aggiornamento completato!`nRiavviare lo script con la nuova versione?", "Riavvio necessario", "YesNo", "Question")
        if ($response -eq "Yes") {
            $exe = if ($global:isPwsh7) { "pwsh.exe" } else { "powershell.exe" }
            $mainScriptPath = Join-Path $global:scriptRoot $global:scriptFileName
            if (Test-Path $mainScriptPath) {
                Start-Process -FilePath $exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$mainScriptPath`"" -WindowStyle Normal
                $global:isClosing = $true
                $global:form.Close()
            } else {
                Log "[X] Script principale non trovato: $mainScriptPath"
                Update-Status "[X] Errore riavvio" $exitColor
            }
        }
    } catch {
        Log "[X] Errore Full Update: $($_.Exception.Message)"
        Update-Status "[X] Errore" $exitColor
        Update-Progress 100
        Flush-LogBuffer; Pump-UI
    }
}

function Do-RunAll {
    if (Test-Cancel) { return }
    Log ""; Log "##################################################################################################"; Log "# UPGRADE PROGRAMMI #"; Log "##################################################################################################"; Log ""
    Update-Progress 0
    Flush-LogBuffer; Pump-UI
    Do-Winget
    if (Test-Cancel) { return }
    Update-EdgeBrowser
    if (Test-Cancel) { return }
    Do-StoreUpdate
    if (Test-Cancel) { return }
    Do-SearchWU
    if (Test-Cancel) { return }
    Do-InstallWU
    if (Test-Cancel) { return }
    Do-CleanTemp
    if (Test-Cancel) { return }
    Do-FlushDNS
    if (Test-Cancel) { return }
    Update-Progress 100
    Log ""; Log "##################################################################################################"; Log "# COMPLETATO #"; Log "##################################################################################################"; Log ""
    Update-Status "[OK] Completato!" $successColor
    Flush-LogBuffer; Pump-UI
}

Export-ModuleMember -Function @(
    'Do-Winget',
    'Update-EdgeBrowser',
    'Do-StoreUpdate',
    'Do-SearchWU',
    'Do-InstallWU',
    'Do-DriverUpdate',
    'Do-DriverSDI',
    'Do-InstallChocolatey',
    'Do-ChocolateyUpgrade',
    'Remove-SDITemp',
    'Do-RepairWinget',
    'Do-FullUpdate',
    'Do-RunAll',
    'Test-WingetAvailable'
)
