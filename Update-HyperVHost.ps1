#Requires -Version 5.1
<#
.SYNOPSIS
    Installiert Windows-Updates auf einem Hyper-V-Host und fuehrt die Host-Neustarts durch.

.DESCRIPTION
    Ablauf:
      1. Sichert die Liste laufender VMs (Zustandsdatei unter %ProgramData%\HyperVHostUpdate).
      2. Fahrt alle laufenden VMs kontrolliert herunter (Gast-Shutdown per Stop-VM, nach Timeout hart per -TurnOff).
      3. Installiert alle verfuegbaren Windows-Updates (Windows Update API).
      4. Falls ein Neustart noetig ist: legt einen Boot-Scheduled-Task an, der dieses
         Skript nach dem Start erneut ausfuehrt, und startet den Host neu.
      5. Nach jedem Neustart prueft das Skript, ob (z. B. wegen CBS/Kernel) weitere
         Neustarts ausstehen. Erst wenn keine Neustart-Pflicht mehr besteht,
         werden die zuvor laufenden VMs wieder gestartet und der Task entfernt.

    Logging:
      Alle Aktionen (Info/Verbose/Warning/Error) werden nach
      <Skriptordner>\Logs\Update-HyperVHost-<Zeitstempel>.log geschrieben
      und zugleich auf die Konsole ausgegeben. -Verbose gibt die Verbose-Zeilen
      auch auf der Konsole aus.

    Rollback / Wiederaufnahme:
      - Abbruch jederzeit moeglich; Zustandsdatei und Boot-Task erlauben automatische
        Fortsetzung nach dem Neustart.
      - Manuelle Beendigung: VMs manuell starten, Scheduled Task 'HyperVHostUpdateResume'
        und Zustandsdatei unter %ProgramData%\HyperVHostUpdate loeschen.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 -WhatIf

.NOTES
    Korrekturfassung:
      - Alle Funktionen mit $PSCmdlet.ShouldProcess sind jetzt Advanced Functions
        ([CmdletBinding(SupportsShouldProcess)]) - vorher Absturz unter StrictMode.
      - Windows-Update-COM korrekt verwendet: Updates-Collection an
        CreateUpdateDownloader()/CreateUpdateInstaller() uebergeben,
        Fehlerueberpruefung ueber HResult statt Cast auf Errors-Sammlung.
      - Stop-VM-Parameter korrigiert (-TimeToForceStop existierte nicht):
        kontrollierter Stopp als Job mit Wait-Job-Timeout, danach hart per -TurnOff.
      - Get-SavedVmNames robust gegen PS5.1-ConvertFrom-Json-Skalierung
        (JSON-Array mit einem Element wird zum String).
      - Restart-Computer hinter ShouldProcess (WhatIf im Resume-Pfad).
      - Resume-Task gibt alle relevanten Parameter an das Skript weiter
        (StateDirectory, MaxRestartRounds, VmShutdownTimeoutSeconds,
        UpdateFilterString, ResumeTaskName, LogDirectory), damit der
        Resume-Lauf die Zustandsdatei findet und mit denselben Einstellungen laeuft.
      - Invoke-VmRestore behandelt Start-Fehler pro VM (try/catch) und bricht
        nicht beim ersten Fehler ab; Fehler werden gesammelt protokolliert.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateRange(1, 10)]
    [int]$MaxRestartRounds = 3,

    [ValidateRange(30, 1800)]
    [int]$VmShutdownTimeoutSeconds = 120,

    [string]$UpdateFilterString = 'IsInstalled=0 and IsHidden=0',

    [string]$StateDirectory = (Join-Path $env:ProgramData 'HyperVHostUpdate'),

    [string]$ResumeTaskName = 'HyperVHostUpdateResume',

    # Zielverzeichnis der Log-Dateien. Default: <Skriptordner>\Logs.
    # Kann leer bleiben - wird unten robust aufgelöst
    # (Fuer Fall, dass $PSScriptRoot beim Aufruf leer ist).
    [string]$LogDirectory = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Skript- und Log-Pfade robust auflösen
# ---------------------------------------------------------------------------

$script:ScriptDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($script:ScriptDir) -and -not [string]::IsNullOrWhiteSpace($PSCommandPath)) {
    $script:ScriptDir = Split-Path -Parent $PSCommandPath
}
if ([string]::IsNullOrWhiteSpace($script:ScriptDir) -and $MyInvocation -and $MyInvocation.MyCommand -and $MyInvocation.MyCommand.Path) {
    $script:ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
if ([string]::IsNullOrWhiteSpace($script:ScriptDir)) {
    $script:ScriptDir = (Get-Location).Path
}

if ([string]::IsNullOrWhiteSpace($LogDirectory)) {
    $LogDirectory = Join-Path $script:ScriptDir 'Logs'
}

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

$script:LogDirectory = $LogDirectory
$script:LogRunStamp  = (Get-Date).ToString('yyyyMMdd-HHmmss')
$script:LogFile      = Join-Path $LogDirectory ('Update-HyperVHost-{0}.log' -f $script:LogRunStamp)

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('Info','Verbose','Warning','Error')][string]$Level = 'Info'
    )
    $line = '{0}  [{1,-7}]  {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try {
        if (-not (Test-Path -LiteralPath $script:LogDirectory)) {
            New-Item -ItemType Directory -Path $script:LogDirectory -Force -ErrorAction Stop | Out-Null
        }
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
    } catch {
        # Logging darf den Hauptlauf nicht abbrechen.
    }
    switch ($Level) {
        'Info'    { Write-Output $line }
        'Verbose' { Write-Verbose $line }
        'Warning' { Write-Warning $line }
        'Error'   { Write-Output $line }
    }
}

# ---------------------------------------------------------------------------
# Hilfsfunktionen
# ---------------------------------------------------------------------------

function Test-Admin {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-RebootPending {
    try {
        $key = Get-Item -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing' -ErrorAction SilentlyContinue
        if ($key -and ($key.Property -contains 'RebootPending')) {
            return $true
        }
    } catch {
        Write-Log -Level Verbose "CBS-Pruefung nicht moeglich: $_"
    }
    return $false
}

function Write-UpdateState {
    param($State)
    if (-not (Test-Path -LiteralPath $script:StateDirectory)) {
        New-Item -ItemType Directory -Path $script:StateDirectory -Force | Out-Null
    }
    $State | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $script:StateFile -Encoding UTF8
    Write-Log -Level Verbose "Zustand geschrieben: $script:StateFile (Phase=$($State.Phase), Runde=$($State.Round))"
}

function Remove-UpdateState {
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if (Test-Path -LiteralPath $script:StateFile) {
        if ($PSCmdlet.ShouldProcess($script:StateFile, 'Zustandsdatei entfernen')) {
            Remove-Item -LiteralPath $script:StateFile -Force -Confirm:$false
            Write-Log "Zustandsdatei entfernt: $script:StateFile"
        } else {
            Write-Log "WhatIf: Zustandsdatei wurde NICHT entfernt: $script:StateFile"
        }
    }
}

function Get-SavedVmNames {
    param($State)
    $names = @()
    # @() schuetzt vor PS5.1-ConvertFrom-Json-Verhalten: Ein Element wird
    # sonst zum Skalar (String), der foreach dann zeichenweise iteriert.
    foreach ($vm in @($State.VMs)) {
        $n = [string]$vm
        if ($n -ne '') { $names += $n }
    }
    return $names
}

function Invoke-VmShutdown {
    [CmdletBinding(SupportsShouldProcess)]
    param([int]$TimeoutSeconds)

    $running = @(Get-VM | Where-Object { $_.State -eq 'Running' } | Select-Object -ExpandProperty Name)
    if ($running.Count -eq 0) {
        Write-Log -Level Verbose 'Keine laufenden VMs.'
        return
    }
    Write-Log ("Laufende VMs: {0}" -f ($running -join ', '))

    foreach ($name in $running) {
        if (-not $PSCmdlet.ShouldProcess($name, 'VM kontrolliert stoppen (Gast-Shutdown, nach Timeout hart)')) {
            Write-Log "WhatIf: VM $name NICHT gestoppt."
            continue
        }
        $job = $null
        try {
            # Kontrollierter Gast-Shutdown als Job, damit das Timeout gesteuert werden kann.
            # Stop-VM kennt keinen -TimeToForceStop-Parameter.
            $job = Stop-VM -Name $name -AsJob -ErrorAction Stop
            $done = Wait-Job -Job $job -Timeout $TimeoutSeconds
            if ($done -and $job.State -eq 'Completed') {
                Write-Log "VM $name wurde elegant gestoppt."
            } else {
                Write-Log -Level Warning "Timeout beim Stoppen von $name - zwinge Abschaltung."
                Stop-VM -Name $name -TurnOff -Force -ErrorAction Stop -Confirm:$false
                Write-Log "VM $name wurde hart gestoppt."
            }
        } catch {
            Write-Log -Level Warning "Elegantes Stoppen von $name fehlgeschlagen ($_) - zwinge Abschaltung."
            if ($PSCmdlet.ShouldProcess($name, 'VM hart stoppen')) {
                Stop-VM -Name $name -TurnOff -Force -ErrorAction Stop -Confirm:$false
                Write-Log "VM $name wurde hart gestoppt."
            } else {
                Write-Log "WhatIf: VM $name NICHT hart gestoppt."
            }
        } finally {
            if ($job) {
                Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

function Invoke-VmRestore {
    [CmdletBinding(SupportsShouldProcess)]
    param([string[]]$VmNames)

    $failures = @()
    foreach ($name in $VmNames) {
        try {
            $vm = Get-VM -Name $name -ErrorAction SilentlyContinue
            if (-not $vm) {
                Write-Log -Level Verbose "VM $name existiert nicht mehr - uebersprungen."
                continue
            }
            if ($vm.State -ne 'Off') {
                Write-Log -Level Verbose "VM $name ist nicht aus (State: $($vm.State)) - uebersprungen."
                continue
            }
            if ($PSCmdlet.ShouldProcess($name, 'VM starten')) {
                Start-VM -Name $name -ErrorAction Stop
                Write-Log "VM $name wurde gestartet."
            } else {
                Write-Log "WhatIf: VM $name NICHT gestartet."
            }
        } catch {
            # Pro VM weitermachen: ein fehlgeschlagener Start darf die
            # uebrigen VMs und das Cleanup nicht blockieren.
            Write-Log -Level Warning "Starten von VM $name fehlgeschlagen ($_) - naechste VM."
            $failures += $name
        }
    }
    if ($failures.Count -gt 0) {
        Write-Log -Level Warning ("VMs nicht gestartet: {0}" -f ($failures -join ', '))
    }
}

function Get-ResumeTaskArguments {
    param([string]$ScriptPath, [hashtable]$Parameters)
    $parts = @(
        '-NoProfile'
        '-ExecutionPolicy Bypass'
        '-WindowStyle Hidden'
        ('-File "{0}"' -f $ScriptPath)
    )
    foreach ($key in $Parameters.Keys) {
        # Werte in Anfuehrungszeichen, da z. B. Filter und Pfade Leerzeichen enthalten.
        $parts += ('-{0} "{1}"' -f $key, [string]$Parameters[$key])
    }
    return ($parts -join ' ')
}

function Add-ResumeTask {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$TaskName, [string]$ScriptPath, [hashtable]$Parameters)
    if ([string]::IsNullOrWhiteSpace($ScriptPath)) {
        throw 'Add-ResumeTask: Skriptpfad ist leer - Resume-Task koennte das Skript nie wieder aufrufen.'
    }
    # Ohne Parameter-Weitergabe wuerde der Resume-Lauf Standardwerte nutzen
    # und z. B. eine abweichende StateDirectory nicht finden.
    $arguments = Get-ResumeTaskArguments -ScriptPath $ScriptPath -Parameters $Parameters
    $action    = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments
    $trigger   = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    if ($PSCmdlet.ShouldProcess($TaskName, 'Scheduled Task anlegen (laeuft beim Systemstart)')) {
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Force -ErrorAction Stop | Out-Null
        Write-Log "Resume-Task '$TaskName' wurde angelegt."
    } else {
        Write-Log "WhatIf: Resume-Task '$TaskName' NICHT angelegt."
    }
}

function Remove-ResumeTask {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$TaskName)
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) { return }
    if ($PSCmdlet.ShouldProcess($TaskName, 'Scheduled Task entfernen')) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Log "Resume-Task '$TaskName' wurde entfernt."
    } else {
        Write-Log "WhatIf: Resume-Task '$TaskName' NICHT entfernt."
    }
}

function Invoke-HostRestart {
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'Host neu starten (Restart-Computer)')) {
        Write-Log 'Host wird neu gestartet ...'
        Restart-Computer -Force
    } else {
        Write-Log 'WhatIf: Host-Neustart NICHT ausgefuehrt.'
    }
}

function Invoke-WindowsUpdate {
    param([string]$Filter)
    Write-Log "Windows Update: Suche mit Filter '$Filter' ..."
    $session         = New-Object -ComObject 'Microsoft.Update.Session'
    $searcher        = $session.CreateUpdateSearcher()
    $searcher.Online = $true
    $searchResult    = $searcher.Search($Filter)
    $updateCount     = [int]$searchResult.Updates.Count
    Write-Log "Windows Update: $updateCount Update(s) gefunden."

    if ($updateCount -eq 0) {
        if (Test-RebootPending) {
            Write-Log 'Keine neuen Updates, aber das System meldet ausstehende Neustarts.'
            return $true
        }
        Write-Log 'Keine Updates, kein Neustart ausstehend.'
        return $false
    }

    # Download und Installation erwartuen eine IUpdateCollection,
    # nicht das SearchResult-Objekt.
    $updates = $searchResult.Updates
    foreach ($update in $updates) {
        if (-not $update.EulaAccepted) {
            $update.AcceptEula()
        }
    }

    Write-Log 'Updates werden heruntergeladen ...'
    $downloader = $session.CreateUpdateDownloader()
    $downloader.Updates = $updates
    $downloadResult = $downloader.Download()
    if ([int]$downloadResult.HResult -ne 0) {
        $hr = [Convert]::ToString([int]$downloadResult.HResult, 16)
        Write-Log -Level Error "Windows Update: Download fehlgeschlagen (HRESULT 0x$hr)"
        throw "Windows Update: Download fehlgeschlagen (HRESULT 0x$hr)"
    }

    Write-Log 'Updates werden installiert ...'
    $installer = $session.CreateUpdateInstaller()
    $installer.Updates = $updates
    $installResult = $installer.Install()
    if ([int]$installResult.HResult -ne 0) {
        $hr = [Convert]::ToString([int]$installResult.HResult, 16)
        Write-Log -Level Error "Windows Update: Installation fehlgeschlagen (HRESULT 0x$hr)"
        throw "Windows Update: Installation fehlgeschlagen (HRESULT 0x$hr)"
    }

    if ([bool]$installResult.RebootRequired) {
        Write-Log 'Windows Update meldet: Neustart erforderlich.'
    }
    return (([bool]$installResult.RebootRequired) -or (Test-RebootPending))
}

# ---------------------------------------------------------------------------
# Hauptlogik
# ---------------------------------------------------------------------------

function Invoke-Initial {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $running = @(Get-VM | Where-Object { $_.State -eq 'Running' } | Select-Object -ExpandProperty Name)
    Write-Log ("Aktuell laufende VMs: {0}" -f ($running -join ', '))

    $scriptFilePath = $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($scriptFilePath) -and $MyInvocation -and $MyInvocation.MyCommand -and $MyInvocation.MyCommand.Path) {
        $scriptFilePath = $MyInvocation.MyCommand.Path
    }
    if ([string]::IsNullOrWhiteSpace($scriptFilePath)) {
        $scriptFilePath = Join-Path $script:ScriptDir 'Update-HyperVHost.ps1'
    }

    $state = [ordered]@{
        Phase      = 'Init'
        Round      = 0
        MaxRounds  = $MaxRestartRounds
        VMs        = @($running)
        ScriptPath = $scriptFilePath
        StartTime  = (Get-Date).ToUniversalTime().ToString('o')
        LogFile    = $script:LogFile
        LastNote   = 'Initialer Start'
    }

    if (-not $PSCmdlet.ShouldProcess('Hyper-V-Host', 'VMs stoppen und Windows Updates installieren')) {
        Write-Log 'WhatIf - Folgendes WUERDE geaendert:'
        Write-Log ("  - {0} VM(s) gestoppt: {1}" -f $running.Count, ($running -join ', '))
        Write-Log '  - verfuegbare Windows Updates installiert'
        Write-Log ("  - Host neu gestartet (bis zu {0} Nachneustarts)" -f $MaxRestartRounds)
        Write-Log ("  - danach VMs wieder gestartet: {0}" -f ($running -join ', '))
        Write-Log ("  - Logdatei: {0}" -f $script:LogFile)
        exit 0
    }

    Write-UpdateState $state
    Invoke-VmShutdown -TimeoutSeconds $VmShutdownTimeoutSeconds

    $rebootNeeded = $false
    try {
        $rebootNeeded = Invoke-WindowsUpdate -Filter $UpdateFilterString
    } catch {
        Write-Log -Level Error "Windows Update nicht abgeschlossen: $_"
        Invoke-VmRestore -VmNames $running
        exit 1
    }

    if ($rebootNeeded) {
        $state.Phase    = 'RebootPending'
        $state.LastNote = 'Updates installiert, Neustart ausstehend'
        Write-UpdateState $state
        $resumeParameters = @{
            StateDirectory           = $StateDirectory
            MaxRestartRounds         = $MaxRestartRounds
            VmShutdownTimeoutSeconds = $VmShutdownTimeoutSeconds
            UpdateFilterString       = $UpdateFilterString
            ResumeTaskName           = $ResumeTaskName
            LogDirectory             = $LogDirectory
        }
        Add-ResumeTask -TaskName $ResumeTaskName -ScriptPath $scriptFilePath -Parameters $resumeParameters
        Invoke-HostRestart
        exit 0
    }

    Invoke-VmRestore -VmNames $running
    Remove-UpdateState
    Write-Log 'Kein Neustart erforderlich - fertig.'
    exit 0
}

function Invoke-Resume {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $state    = $script:State
    $round    = [int]$state.Round + 1
    $savedVms = @(Get-SavedVmNames $state)

    if ($round -gt [int]$state.MaxRounds) {
        Write-Log -Level Error ("Maximale Anzahl Neustarts ({0}) ueberschritten - Abbruch." -f $state.MaxRounds)
        Invoke-VmRestore -VmNames $savedVms
        Remove-ResumeTask -TaskName $ResumeTaskName
        Remove-UpdateState
        exit 1
    }

    $state.Round    = $round
    $state.LastNote = 'Wiederaufnahme nach Neustart'
    Write-UpdateState $state
    Write-Log ("Wiederaufnahme nach Neustart - Runde {0} von {1}." -f $round, $state.MaxRounds)

    if (Test-RebootPending) {
        Write-Log 'Neustart weiterhin erforderlich (CBS-Flag) - Host wird erneut neu gestartet.'
        Invoke-VmShutdown -TimeoutSeconds $VmShutdownTimeoutSeconds
        Invoke-HostRestart
        exit 0
    }

    $rebootNeeded = $false
    try {
        $rebootNeeded = Invoke-WindowsUpdate -Filter $UpdateFilterString
    } catch {
        Write-Log -Level Error "Windows Update in Runde $round fehlgeschlagen: $_"
        Invoke-VmRestore -VmNames $savedVms
        exit 1
    }

    if ($rebootNeeded) {
        Write-Log 'Weitere Updates installiert - Neustart erforderlich.'
        Invoke-VmShutdown -TimeoutSeconds $VmShutdownTimeoutSeconds
        Invoke-HostRestart
        exit 0
    }

    Write-Log 'Alle Updates installiert, keine Neustarts ausstehend - VMs werden wieder gestartet.'
    Invoke-VmRestore -VmNames $savedVms
    Remove-ResumeTask -TaskName $ResumeTaskName
    Remove-UpdateState
    Write-Log 'Fertig.'
    exit 0
}

# ---------------------------------------------------------------------------
# Start
# ---------------------------------------------------------------------------

Write-Log ("Skript-Start: {0}" -f $(if ($PSCommandPath) { $PSCommandPath } else { $script:ScriptDir }))
Write-Log ("Skript-Ordner: {0}" -f $script:ScriptDir)
Write-Log ("Log-Datei   : {0}" -f $script:LogFile)

if (-not (Test-Admin)) {
    Write-Log -Level Error 'VORAUSSETZUNG FEHLT: Administratorrechte erforderlich.'
    exit 2
}

if (-not (Get-Module -ListAvailable -Name 'Hyper-V' | Select-Object -First 1)) {
    Write-Log -Level Error 'VORAUSSETZUNG FEHLT: Hyper-V-Modul nicht vorhanden (Rolle nicht installiert?).'
    exit 2
}

$script:StateDirectory = $StateDirectory
$script:StateFile      = Join-Path $StateDirectory 'state.json'
$script:State          = $null

if (Test-Path -LiteralPath $script:StateFile) {
    try {
        $script:State = Get-Content -LiteralPath $script:StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
        Write-Log -Level Verbose "Zustandsdatei gelesen: $($script:State.Phase) / Runde $($script:State.Round)"
    } catch {
        Write-Log -Level Warning "Zustandsdatei nicht lesbar ($_) - Starte neu."
        $script:State = $null
    }
}

if ($script:State -and ("$($script:State.Phase)" -eq 'RebootPending')) {
    Write-Log ("Wiederaufnahme nach Neustart (dokumentierte Runde: {0})." -f $script:State.Round)
    Invoke-Resume
}
else {
    Invoke-Initial
}
