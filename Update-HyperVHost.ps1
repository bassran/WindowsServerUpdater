#Requires -Version 5.1
<#
.SYNOPSIS
    Installiert Windows-Updates auf einem Hyper-V-Host und fuehrt die Host-Neustarts durch.

.DESCRIPTION
    Ablauf:
      1. Sichert die Liste laufender VMs (Zustandsdatei unter %ProgramData%\HyperVHostUpdate).
      2. Fahrt alle laufenden VMs kontrolliert herunter (Gast-Shutdown per Stop-VM; hartes Abschalten nur mit -AllowForceVmShutdown).
      3. Installiert alle verfuegbaren Windows-Updates (Windows Update API, als Job mit Timeout).
      4. Falls ein Neustart noetig ist: legt einen Boot-Scheduled-Task an, der dieses
         Skript nach dem Start erneut ausfuehrt (Resume ueber Zustandsdatei) und startet den Host neu.
      5. Nach jedem Neustart prueft das Skript, ob (z. B. wegen CBS/Kernel) weitere
         Neustarts ausstehen. Erst wenn keine Neustart-Pflicht mehr besteht,
         werden die zuvor laufenden VMs wieder gestartet und der Task entfernt.

    Logging:
      Alle Aktionen (Info/Verbose/Warning/Error) werden nach
      <Skriptordner>\Logs\Update-HyperVHost-<Zeitstempel>.log geschrieben
      und zugleich auf die Konsole ausgegeben. -Verbose gibt die Verbose-Zeilen
      auch auf der Konsole aus. Log-Dateien, die aelter als -LogRetentionDays
      (Default: 14) Tage sind, werden bei jedem Start aufgeraeumt.

    Email-Benachrichtigung:
      Mit -SendEmail wird am Ende des gesamten Laufs (Erfolg oder Fehler)
      eine Status-Email mit der aktuellen Log-Datei als Anhang gesendet.
      SMTP-Zugangsdaten werden wie in WindowsUpdateFull.ps1 aus den Dateien
      mail_aes.key und mail_password.enc im Skriptordner gelesen
      (Erstellung mit Setup-MailPassword.ps1).

    Rollback / Wiederaufnahme:
      - Abbruch jederzeit moeglich; Zustandsdatei und Boot-Task erlauben automatische
        Fortsetzung nach dem Neustart.
      - Manuelle Beendigung: VMs manuell starten, Scheduled Task 'HyperVHostUpdateResume'
        und Zustandsdatei unter %ProgramData%\HyperVHostUpdate loeschen.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 -WhatIf

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 `
        -SendEmail -SmtpServer 'smtp.example.com' -SmtpFrom 'sender@example.com' `
        -SmtpTo 'admin@example.com' -SmtpUser 'sender@example.com'

.NOTES
    Korrekturfassung (Review-Runde 2):
      - WhatIf-Schutz im Resume-Pfad: Invoke-Resume bricht bei -WhatIf fruehzeitig ab;
        Invoke-WindowsUpdate und Write-UpdateState sind zusaetzlich per ShouldProcess
        abgesichert (vorher wurden trotz -WhatIf Updates installiert).
      - VM-Listen-Verlust behoben: Existiert eine Zustandsdatei aus einem abgebrochenen
        Lauf (Phase 'Init'), werden die dort gespeicherten VMs mit den aktuell laufenden
        vereinigt, statt die Liste mit einer leeren Running-Liste zu ueberschreiben.
      - Test-RebootPending prueft zusaetzlich WindowsUpdate\Auto Update\RebootRequired,
        PendingFileRenameOperations, PackagesPending und ausstehende Computername-Aenderungen.
      - Resume-Pfad: Startup-Delay (-StartupDelaySeconds, Default 60) nach dem Boot,
        damit WUA und Netzwerk bereit sind.
      - Invoke-WindowsUpdate laeuft als PowerShell-Job mit Timeout (-UpdateTimeoutSeconds,
        Default 7200), damit ein haengender WUA-Dienst das Skript nicht blockiert.
        COM-Objekte werden im Job final freigegeben (ReleaseComObject).
      - Resume-Scheduled-Task mit Settings (AllowStartIfOnBatteries,
        DontStopIfGoingOnBatteries, ExecutionTimeLimit, MultipleInstance IgnoreNew).
      - Write-Log schreibt Error-Level auf den Error-Stream (Write-Error -ErrorAction Continue).
      - Log-Rotation: Dateien aelter als -LogRetentionDays (Default 14) werden aufgeraeumt.
      - Get-ResumeTaskArguments escaped doppelte Anfuehrungszeichen in Parameterwerten.
      - Mutex (Global\HyperVHostUpdate_Mutex) verhindert parallele Ausfuehrung.
      - Invoke-VmShutdown unterscheidet Job-Fehler von Timeout und stoppt den Job vor
        dem harten Abschalten (Race-Condition behoben).
      - Email-Benachrichtigung (-SendEmail) analog zu WindowsUpdateFull.ps1.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateRange(1, 10)]
    [int]$MaxRestartRounds = 3,

    [ValidateRange(30, 1800)]
    [int]$VmShutdownTimeoutSeconds = 600,

    [switch]$AllowForceVmShutdown,

    [string]$UpdateFilterString = 'IsInstalled=0 and IsHidden=0',

    [string]$StateDirectory = (Join-Path $env:ProgramData 'HyperVHostUpdate'),

    [string]$ResumeTaskName = 'HyperVHostUpdateResume',

    # Zielverzeichnis der Log-Dateien. Default: <Skriptordner>\Logs.
    # Kann leer bleiben - wird unten robust aufgelöst
    # (Fuer Fall, dass $PSScriptRoot beim Aufruf leer ist).
    [string]$LogDirectory = '',

    [ValidateRange(0, 43200)]
    [int]$UpdateTimeoutSeconds = 7200,

    [ValidateRange(0, 600)]
    [int]$StartupDelaySeconds = 60,

    [ValidateRange(1, 365)]
    [int]$LogRetentionDays = 14,

    # --- Email-Benachrichtigung (analog WindowsUpdateFull.ps1) ---
    [switch]$SendEmail,

    [string]$SmtpServer = '',

    [int]$SmtpPort = 587,

    [string]$SmtpFrom = '',

    [string]$SmtpTo = '',

    [string]$SmtpUser = ''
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
        # Error-Stream, aber ohne den Lauf abzubrechen (trotz ErrorActionPreference=Stop).
        'Error'   { Write-Error $line -ErrorAction Continue }
    }
}

function Remove-OldLogs {
    [CmdletBinding(SupportsShouldProcess)]
    param([int]$RetentionDays)

    if (-not (Test-Path -LiteralPath $script:LogDirectory)) {
        return
    }
    $cutoff = (Get-Date).AddDays(-$RetentionDays)
    $oldLogs = @(Get-ChildItem -LiteralPath $script:LogDirectory -Filter 'Update-HyperVHost-*.log' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $cutoff })
    if ($oldLogs.Count -eq 0) {
        return
    }
    foreach ($log in $oldLogs) {
        if ($PSCmdlet.ShouldProcess($log.FullName, "Log-Datei entfernen (aelter als $RetentionDays Tage)")) {
            Remove-Item -LiteralPath $log.FullName -Force -ErrorAction SilentlyContinue
            Write-Log -Level Verbose "Alte Log-Datei entfernt: $($log.Name)"
        }
    }
    Write-Log -Level Verbose "Log-Rotation: $($oldLogs.Count) Datei(en) aelter als $RetentionDays Tage verarbeitet."
}

# ---------------------------------------------------------------------------
# Email-Benachrichtigung (analog WindowsUpdateFull.ps1)
# ---------------------------------------------------------------------------

function Send-LogByMail {
    param(
        [Parameter(Mandatory)][string]$LogFilePath,
        [string]$Subject = '',
        [string]$SmtpServer,
        [int]$SmtpPort,
        [string]$SmtpFrom,
        [string]$SmtpTo,
        [string]$SmtpUser
    )

    if ([string]::IsNullOrWhiteSpace($SmtpServer) -or [string]::IsNullOrWhiteSpace($SmtpFrom) -or
        [string]::IsNullOrWhiteSpace($SmtpTo) -or [string]::IsNullOrWhiteSpace($SmtpUser)) {
        Write-Log -Level Warning 'Email-Versand uebersprungen: SMTP-Konfiguration unvollstaendig (SmtpServer/SmtpFrom/SmtpTo/SmtpUser).'
        return
    }

    $aesKeyFile = Join-Path $script:ScriptDir 'mail_aes.key'
    $encPwdFile = Join-Path $script:ScriptDir 'mail_password.enc'

    if (-not (Test-Path -LiteralPath $aesKeyFile)) {
        Write-Log -Level Warning "Email-Versand uebersprungen: AES-Schluesseldatei nicht gefunden: $aesKeyFile"
        return
    }
    if (-not (Test-Path -LiteralPath $encPwdFile)) {
        Write-Log -Level Warning "Email-Versand uebersprungen: Passwortdatei nicht gefunden: $encPwdFile"
        return
    }
    if (-not (Test-Path -LiteralPath $LogFilePath)) {
        Write-Log -Level Warning "Email-Versand uebersprungen: Log-Datei nicht gefunden: $LogFilePath"
        return
    }

    try {
        $aesKey         = [System.IO.File]::ReadAllBytes($aesKeyFile)
        $encPwdString   = Get-Content -LiteralPath $encPwdFile -Raw
        $securePassword = $encPwdString | ConvertTo-SecureString -Key $aesKey
        $credential     = New-Object System.Management.Automation.PSCredential($SmtpUser, $securePassword)

        $computerName = $env:COMPUTERNAME
        if ([string]::IsNullOrWhiteSpace($Subject)) {
            $Subject = "Hyper-V Host Update: $computerName"
        }
        $body = "Hyper-V Host Update auf $computerName.`r`n`r`nSiehe Log-Datei im Anhang."

        $mailParams = @{
            SmtpServer  = $SmtpServer
            Port        = $SmtpPort
            UseSsl      = $true
            Credential  = $credential
            From        = $SmtpFrom
            To          = $SmtpTo
            Subject     = $Subject
            Body        = $body
            Attachments = $LogFilePath
        }

        Send-MailMessage @mailParams -ErrorAction Stop
        Write-Log "Status-Email gesendet an $SmtpTo (Betreff: $Subject)"
    }
    catch {
        Write-Log -Level Warning "Email-Versand fehlgeschlagen: $_"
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
    # 1) Component Based Servicing
    try {
        $key = Get-Item -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing' -ErrorAction SilentlyContinue
        if ($key -and ($key.Property -contains 'RebootPending')) {
            Write-Log -Level Verbose 'Reboot Pending: CBS RebootPending gefunden.'
            return $true
        }
        if ($key -and ($key.Property -contains 'PackagesPending')) {
            Write-Log -Level Verbose 'Reboot Pending: CBS PackagesPending gefunden.'
            return $true
        }
    } catch {
        Write-Log -Level Verbose "CBS-Pruefung nicht moeglich: $_"
    }

    # 2) Windows Update / Auto Update
    try {
        $key = Get-Item -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update' -ErrorAction SilentlyContinue
        if ($key -and ($key.Property -contains 'RebootRequired')) {
            Write-Log -Level Verbose 'Reboot Pending: WindowsUpdate Auto Update RebootRequired gefunden.'
            return $true
        }
    } catch {
        Write-Log -Level Verbose "WindowsUpdate-Pruefung nicht moeglich: $_"
    }

    # 3) Ausstehende Datei-Umbenennungen
    try {
        $val = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name 'PendingFileRenameOperations' -ErrorAction SilentlyContinue
        if ($val -and $val.PendingFileRenameOperations) {
            Write-Log -Level Verbose 'Reboot Pending: PendingFileRenameOperations gefunden.'
            return $true
        }
    } catch {
        Write-Log -Level Verbose "PendingFileRename-Pruefung nicht moeglich: $_"
    }

    # 4) Ausstehende Computername-Aenderung
    try {
        $active  = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName' -Name 'ComputerName' -ErrorAction SilentlyContinue
        $pending = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName' -Name 'ComputerName' -ErrorAction SilentlyContinue
        if ($active -and $pending -and $active.ComputerName -ne $pending.ComputerName) {
            Write-Log -Level Verbose 'Reboot Pending: Computername-Aenderung ausstehend.'
            return $true
        }
    } catch {
        Write-Log -Level Verbose "Computername-Pruefung nicht moeglich: $_"
    }

    return $false
}

function Write-UpdateState {
    [CmdletBinding(SupportsShouldProcess)]
    param($State)
    if (-not $PSCmdlet.ShouldProcess($script:StateFile, 'Zustandsdatei schreiben')) {
        Write-Log "WhatIf: Zustandsdatei wurde NICHT geschrieben: $script:StateFile"
        return
    }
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
    param(
        [int]$TimeoutSeconds,
        [switch]$AllowForceVmShutdown,
        [hashtable]$EmailConfig
    )

    $running = @(Get-VM | Where-Object { $_.State -eq 'Running' } | Select-Object -ExpandProperty Name)
    if ($running.Count -eq 0) {
        Write-Log -Level Verbose 'Keine laufenden VMs.'
        return
    }
    Write-Log ("Laufende VMs: {0}" -f ($running -join ', '))

    foreach ($name in $running) {
        $operation = 'VM kontrolliert stoppen (Gast-Shutdown)'
        if ($AllowForceVmShutdown) {
            $operation += '; bei Timeout oder Fehler hart abschalten'
        }
        if (-not $PSCmdlet.ShouldProcess($name, $operation)) {
            Write-Log "WhatIf: VM $name NICHT gestoppt."
            continue
        }

        $job = $null
        $shutdownSucceeded = $false
        $shutdownReason = ''
        try {
            $job = Stop-VM -Name $name -AsJob -ErrorAction Stop
            $done = Wait-Job -Job $job -Timeout $TimeoutSeconds
            if ($done -and $job.State -eq 'Completed') {
                $shutdownSucceeded = $true
            }
            elseif (-not $done) {
                $shutdownReason = "Timeout beim Stoppen von $name nach $TimeoutSeconds Sekunden"
            }
            else {
                $shutdownReason = "Stoppen von $name fehlgeschlagen (Job-Status: $($job.State))"
            }
        }
        catch {
            $shutdownReason = "Elegantes Stoppen von $name fehlgeschlagen ($_)"
        }

        if ($null -ne $job) {
            if (-not $shutdownSucceeded) {
                Stop-Job -Job $job -ErrorAction SilentlyContinue
            }
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        }

        if ($shutdownSucceeded) {
            Write-Log "VM $name wurde elegant gestoppt."
            continue
        }

        if ($AllowForceVmShutdown) {
            Write-Log -Level Warning "$shutdownReason - erzwinge Abschaltung."
            if (-not $PSCmdlet.ShouldProcess($name, 'VM hart stoppen')) {
                throw "Erzwungenes Abschalten von $name wurde nicht bestaetigt."
            }
            if ($null -ne $EmailConfig -and $EmailConfig.SendEmail) {
                Send-LogByMail -LogFilePath $script:LogFile `
                    -Subject "WARNING $env:COMPUTERNAME Hyper-V Update (VM $name wird hart abgeschaltet)" `
                    -SmtpServer $EmailConfig.SmtpServer -SmtpPort $EmailConfig.SmtpPort `
                    -SmtpFrom $EmailConfig.SmtpFrom -SmtpTo $EmailConfig.SmtpTo -SmtpUser $EmailConfig.SmtpUser
            }
            Stop-VM -Name $name -TurnOff -Force -ErrorAction Stop -Confirm:$false
            Write-Log "VM $name wurde hart gestoppt."
            continue
        }

        Write-Log -Level Error "$shutdownReason - Update-Prozess wird abgebrochen."
        throw "$shutdownReason. Erzwungenes Abschalten ist deaktiviert; Update-Prozess abgebrochen."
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

    # Windows-Kommandozeilen-Escaping: " innerhalb eines quoteten Arguments
    # wird als \" uebergeben, damit der Wert korrekt an powershell.exe ankommt.
    $scriptPathEscaped = $ScriptPath -replace '"', '\"'
    $parts = @(
        '-NoProfile'
        '-ExecutionPolicy Bypass'
        '-WindowStyle Hidden'
        ('-File "{0}"' -f $scriptPathEscaped)
    )
    foreach ($key in $Parameters.Keys) {
        # Werte in Anfuehrungszeichen, da z. B. Filter und Pfade Leerzeichen enthalten.
        $value = [string]$Parameters[$key] -replace '"', '\"'
        $parts += ('-{0} "{1}"' -f $key, $value)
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
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                    -ExecutionTimeLimit (New-TimeSpan -Hours 4) -MultipleInstance IgnoreNew
    if ($PSCmdlet.ShouldProcess($TaskName, 'Scheduled Task anlegen (laeuft beim Systemstart)')) {
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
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
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$Filter,
        [int]$TimeoutSeconds
    )

    if (-not $PSCmdlet.ShouldProcess('Windows Update', "Updates suchen und installieren (Filter: $Filter)")) {
        Write-Log 'WhatIf: Windows Update NICHT ausgefuehrt.'
        return $false
    }

    Write-Log "Windows Update: Suche mit Filter '$Filter' (Timeout: ${TimeoutSeconds}s) ..."

    # Die WUA-COM-Aufrufe (Search/Download/Install) sind synchron und koennen
    # bei einem haengenden WUA-Dienst unbegrenzt blockieren. Deshalb laufen sie
    # in einem eigenen PowerShell-Job mit Timeout. Die COM-Objekte werden im
    # Job final freigegeben; beim Job-Ende rauemt der Prozess alles auf.
    $job = Start-Job -Name 'HyperVHostUpdate_WUA' -ScriptBlock {
        param($Filter)
        $ErrorActionPreference = 'Stop'
        $progressPreference = 'SilentlyContinue'

        $session   = $null
        $searcher  = $null
        $downloader = $null
        $installer = $null
        try {
            $session  = New-Object -ComObject 'Microsoft.Update.Session'
            $searcher = $session.CreateUpdateSearcher()
            $searcher.Online = $true
            $searchResult = $searcher.Search($Filter)
            $updateCount  = [int]$searchResult.Updates.Count

            if ($updateCount -eq 0) {
                return [PSCustomObject]@{ Count = 0; RebootRequired = $false }
            }

            # Download und Installation erwarten eine IUpdateCollection,
            # nicht das SearchResult-Objekt.
            $updates = $searchResult.Updates
            foreach ($update in $updates) {
                if (-not $update.EulaAccepted) {
                    $update.AcceptEula()
                }
            }

            $downloader = $session.CreateUpdateDownloader()
            $downloader.Updates = $updates
            $downloadResult = $downloader.Download()
            if ([int]$downloadResult.HResult -ne 0) {
                $hr = [Convert]::ToString([int]$downloadResult.HResult, 16)
                throw "Download fehlgeschlagen (HRESULT 0x$hr)"
            }

            $installer = $session.CreateUpdateInstaller()
            $installer.Updates = $updates
            $installResult = $installer.Install()
            if ([int]$installResult.HResult -ne 0) {
                $hr = [Convert]::ToString([int]$installResult.HResult, 16)
                throw "Installation fehlgeschlagen (HRESULT 0x$hr)"
            }

            return [PSCustomObject]@{
                Count          = $updateCount
                RebootRequired = [bool]$installResult.RebootRequired
            }
        }
        finally {
            # COM-Objekte explizit freigeben (Reihenfolge: abhaengige zuerst).
            foreach ($com in @($installer, $downloader, $searcher, $session)) {
                if ($null -ne $com) {
                    try {
                        [System.Runtime.InteropServices.Marshal]::ReleaseComObject($com) | Out-Null
                    } catch { }
                }
            }
        }
    } -ArgumentList $Filter

    try {
        $done = Wait-Job -Job $job -Timeout $TimeoutSeconds
        if (-not $done) {
            Write-Log -Level Error "Windows Update: Timeout nach ${TimeoutSeconds}s ueberschritten - Job wird abgebrochen."
            throw "Windows Update: Timeout nach ${TimeoutSeconds}s ueberschritten."
        }

        # Receive-Job wirft bei Job-Fehlern (ErrorAction Stop), die Fehlermeldung
        # aus dem Job (z.B. HRESULT) wird dabei weitergereicht.
        $result = Receive-Job -Job $job -ErrorAction Stop | Select-Object -Last 1

        if ($null -eq $result) {
            throw 'Windows Update: Job hat kein Ergebnis geliefert.'
        }

        if ([int]$result.Count -eq 0) {
            Write-Log 'Windows Update: 0 Updates gefunden.'
            if (Test-RebootPending) {
                Write-Log 'Keine neuen Updates, aber das System meldet ausstehende Neustarts.'
                return $true
            }
            Write-Log 'Keine Updates, kein Neustart ausstehend.'
            return $false
        }

        Write-Log "Windows Update: $($result.Count) Update(s) installiert."
        if ([bool]$result.RebootRequired) {
            Write-Log 'Windows Update meldet: Neustart erforderlich.'
        }
        return (([bool]$result.RebootRequired) -or (Test-RebootPending))
    }
    finally {
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------------------
# Hauptlogik
# ---------------------------------------------------------------------------

function Invoke-Initial {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $running = @(Get-VM | Where-Object { $_.State -eq 'Running' } | Select-Object -ExpandProperty Name)
    Write-Log ("Aktuell laufende VMs: {0}" -f ($running -join ', '))

    # Fix (Review-Runde 2): Existiert eine Zustandsdatei aus einem abgebrochenen
    # Lauf (z.B. Phase 'Init' nach Absturz waehrend VM-Shutdown/Update), wuerde die
    # bisherige Liste mit der jetzt leeren Running-Liste ueberschrieben und die
    # ursprünglich laufenden VMs nie wieder gestartet. Daher: gespeicherte VMs
    # aus einer vorhandenen Zustandsdatei mit den aktuell laufenden vereinigen.
    $existingVms = @()
    if ($null -ne $script:State) {
        $existingVms = @(Get-SavedVmNames $script:State)
        if ($existingVms.Count -gt 0) {
            Write-Log -Level Warning ("Vorhandene Zustandsdatei (Phase={0}, Runde={1}) - uebernehme {2} gespeicherte VM(s): {3}" -f `
                $script:State.Phase, $script:State.Round, $existingVms.Count, ($existingVms -join ', '))
        }
    }
    $allVms = @(($running + $existingVms) | Select-Object -Unique)

    $scriptFilePath = $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($scriptFilePath) -and $MyInvocation -and $MyInvocation.MyCommand -and $MyInvocation.MyCommand.Path) {
        $scriptFilePath = $MyInvocation.MyCommand.Path
    }
    if ([string]::IsNullOrWhiteSpace($scriptFilePath)) {
        $scriptFilePath = Join-Path $script:ScriptDir 'Update-HyperVHost.ps1'
    }

    # Email-Konfiguration in die State-Datei aufnehmen, damit der Resume-Lauf
    # nach dem Neustart dieselben Einstellungen nutzt. (Uebergabe per Task-
    # Kommandozeile ist bei [switch]-Parametern nicht zuverlaessig.)
    $state = [ordered]@{
        Phase      = 'Init'
        Round      = 0
        MaxRounds  = $MaxRestartRounds
        AllowForceVmShutdown = [bool]$AllowForceVmShutdown
        VMs        = @($allVms)
        ScriptPath = $scriptFilePath
        StartTime  = (Get-Date).ToUniversalTime().ToString('o')
        LogFile    = $script:LogFile
        LastNote   = 'Initialer Start'
        SendEmail  = [bool]$SendEmail
        SmtpServer = $SmtpServer
        SmtpPort   = $SmtpPort
        SmtpFrom   = $SmtpFrom
        SmtpTo     = $SmtpTo
        SmtpUser   = $SmtpUser
    }

    if (-not $PSCmdlet.ShouldProcess('Hyper-V-Host', 'VMs stoppen und Windows Updates installieren')) {
        Write-Log 'WhatIf - Folgendes WUERDE geaendert:'
        Write-Log ("  - {0} VM(s) gestoppt: {1}" -f $allVms.Count, ($allVms -join ', '))
        Write-Log '  - verfuegbare Windows Updates installiert'
        Write-Log ("  - Host neu gestartet (bis zu {0} Nachneustarts)" -f $MaxRestartRounds)
        Write-Log ("  - danach VMs wieder gestartet: {0}" -f ($allVms -join ', '))
        Write-Log ("  - Logdatei: {0}" -f $script:LogFile)
        exit 0
    }

    Write-UpdateState $state
    $shutdownEmailConfig = @{
        SendEmail  = [bool]$SendEmail
        SmtpServer = $SmtpServer
        SmtpPort   = $SmtpPort
        SmtpFrom   = $SmtpFrom
        SmtpTo     = $SmtpTo
        SmtpUser   = $SmtpUser
    }
    try {
        Invoke-VmShutdown -TimeoutSeconds $VmShutdownTimeoutSeconds -AllowForceVmShutdown:$AllowForceVmShutdown -EmailConfig $shutdownEmailConfig
    }
    catch {
        Write-Log -Level Error "VM-Shutdown nicht abgeschlossen: $_"
        Invoke-VmRestore -VmNames $allVms
        Remove-ResumeTask -TaskName $ResumeTaskName
        Remove-UpdateState
        if ($SendEmail) {
            Send-LogByMail -LogFilePath $script:LogFile `
                -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (VM-Shutdown fehlgeschlagen)" `
                -SmtpServer $SmtpServer -SmtpPort $SmtpPort -SmtpFrom $SmtpFrom -SmtpTo $SmtpTo -SmtpUser $SmtpUser
        }
        exit 1
    }

    $rebootNeeded = $false
    try {
        $rebootNeeded = Invoke-WindowsUpdate -Filter $UpdateFilterString -TimeoutSeconds $UpdateTimeoutSeconds
    } catch {
        Write-Log -Level Error "Windows Update nicht abgeschlossen: $_"
        Invoke-VmRestore -VmNames $allVms
        if ($SendEmail) {
            Send-LogByMail -LogFilePath $script:LogFile `
                -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (Windows Update fehlgeschlagen)" `
                -SmtpServer $SmtpServer -SmtpPort $SmtpPort -SmtpFrom $SmtpFrom -SmtpTo $SmtpTo -SmtpUser $SmtpUser
        }
        exit 1
    }

    if ($rebootNeeded) {
        $state.Phase    = 'RebootPending'
        $state.LastNote = 'Updates installiert, Neustart ausstehend'
        Write-UpdateState $state
        # Email-Konfiguration wird ueber die State-Datei weitergereicht
        # (siehe $state oben), nicht ueber die Task-Kommandozeile.
        $resumeParameters = @{
            StateDirectory           = $StateDirectory
            MaxRestartRounds         = $MaxRestartRounds
            VmShutdownTimeoutSeconds = $VmShutdownTimeoutSeconds
            UpdateFilterString       = $UpdateFilterString
            ResumeTaskName           = $ResumeTaskName
            LogDirectory             = $LogDirectory
            UpdateTimeoutSeconds     = $UpdateTimeoutSeconds
            StartupDelaySeconds      = $StartupDelaySeconds
            LogRetentionDays         = $LogRetentionDays
        }
        Add-ResumeTask -TaskName $ResumeTaskName -ScriptPath $scriptFilePath -Parameters $resumeParameters
        Invoke-HostRestart
        exit 0
    }

    Invoke-VmRestore -VmNames $allVms
    Remove-UpdateState
    Write-Log 'Kein Neustart erforderlich - fertig.'
    if ($SendEmail) {
        Send-LogByMail -LogFilePath $script:LogFile `
            -Subject "OK $env:COMPUTERNAME Hyper-V Update abgeschlossen" `
            -SmtpServer $SmtpServer -SmtpPort $SmtpPort -SmtpFrom $SmtpFrom -SmtpTo $SmtpTo -SmtpUser $SmtpUser
    }
    exit 0
}

function Get-EffectiveEmailConfig {
    # Liest die Email-Konfiguration aus der State-Datei (vom Initial-Lauf
    # gespeichert). Faellt auf die Skript-Parameter zurueck, wenn die State-
    # Datei keine Email-Felder enthaelt (z.B. von einer aelteren Version).
    param($State)

    $cfg = @{
        SendEmail  = [bool]$SendEmail
        SmtpServer = $SmtpServer
        SmtpPort   = $SmtpPort
        SmtpFrom   = $SmtpFrom
        SmtpTo     = $SmtpTo
        SmtpUser   = $SmtpUser
    }

    if ($null -ne $State) {
        if ($null -ne $State.PSObject.Properties['SendEmail']) {
            $cfg.SendEmail = [bool]$State.SendEmail
        }
        foreach ($prop in @('SmtpServer', 'SmtpPort', 'SmtpFrom', 'SmtpTo', 'SmtpUser')) {
            if ($null -ne $State.PSObject.Properties[$prop]) {
                $val = $State.$prop
                if (-not [string]::IsNullOrWhiteSpace([string]$val)) {
                    $cfg[$prop] = $val
                }
            }
        }
    }
    return $cfg
}

function Invoke-Resume {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $state    = $script:State
    $round    = [int]$state.Round + 1
    $savedVms = @(Get-SavedVmNames $state)
    $emailCfg = Get-EffectiveEmailConfig -State $state
    $allowForceVmShutdown = [bool]$AllowForceVmShutdown
    if ($null -ne $state.PSObject.Properties['AllowForceVmShutdown']) {
        $allowForceVmShutdown = [bool]$state.AllowForceVmShutdown
    }

    # Fix (Review-Runde 2): WhatIf-Schutz wie in Invoke-Initial - vorher lief der
    # Resume-Pfad bei -WhatIf ungebremst weiter (Updates wurden installiert).
    if (-not $PSCmdlet.ShouldProcess('Hyper-V-Host', "Resume nach Neustart (Runde $round von $($state.MaxRounds))")) {
        Write-Log 'WhatIf - Resume WUERDE Folgendes tun:'
        Write-Log ("  - Runde {0} von {1}" -f $round, $state.MaxRounds)
        Write-Log ("  - gespeicherte VMs: {0}" -f ($savedVms -join ', '))
        Write-Log '  - pruefen ob weitere Neustarts noetig sind, ggf. Updates installieren und neu starten'
        Write-Log ("  - danach VMs wieder starten: {0}" -f ($savedVms -join ', '))
        exit 0
    }

    if ($round -gt [int]$state.MaxRounds) {
        Write-Log -Level Error ("Maximale Anzahl Neustarts ({0}) ueberschritten - Abbruch." -f $state.MaxRounds)
        Invoke-VmRestore -VmNames $savedVms
        Remove-ResumeTask -TaskName $ResumeTaskName
        Remove-UpdateState
        if ($emailCfg.SendEmail) {
            Send-LogByMail -LogFilePath $script:LogFile `
                -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (MaxRestartRounds ueberschritten)" `
                -SmtpServer $emailCfg.SmtpServer -SmtpPort $emailCfg.SmtpPort -SmtpFrom $emailCfg.SmtpFrom -SmtpTo $emailCfg.SmtpTo -SmtpUser $emailCfg.SmtpUser
        }
        exit 1
    }

    # Nach Boot: Warten, bis WUA-Dienst und Netzwerk bereit sind, sonst schlaegt
    # die Update-Suche fehl.
    if ($StartupDelaySeconds -gt 0) {
        Write-Log "Warte $StartupDelaySeconds Sekunden nach Systemstart (WUA/Netzwerk-Bereitschaft) ..."
        Start-Sleep -Seconds $StartupDelaySeconds
    }

    $state.Round    = $round
    $state.LastNote = 'Wiederaufnahme nach Neustart'
    Write-UpdateState $state
    Write-Log ("Wiederaufnahme nach Neustart - Runde {0} von {1}." -f $round, $state.MaxRounds)

    $restartRequired = $false
    if (Test-RebootPending) {
        Write-Log 'Neustart weiterhin erforderlich (Reboot-Pending-Flag) - Host wird erneut neu gestartet.'
        $restartRequired = $true
    }
    else {
        $rebootNeeded = $false
        try {
            $rebootNeeded = Invoke-WindowsUpdate -Filter $UpdateFilterString -TimeoutSeconds $UpdateTimeoutSeconds
        } catch {
            Write-Log -Level Error "Windows Update in Runde $round fehlgeschlagen: $_"
            Invoke-VmRestore -VmNames $savedVms
            if ($emailCfg.SendEmail) {
                Send-LogByMail -LogFilePath $script:LogFile `
                    -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (Update in Runde $round fehlgeschlagen)" `
                    -SmtpServer $emailCfg.SmtpServer -SmtpPort $emailCfg.SmtpPort -SmtpFrom $emailCfg.SmtpFrom -SmtpTo $emailCfg.SmtpTo -SmtpUser $emailCfg.SmtpUser
            }
            exit 1
        }

        if ($rebootNeeded) {
            Write-Log 'Weitere Updates installiert - Neustart erforderlich.'
            $restartRequired = $true
        }
    }

    if ($restartRequired) {
        try {
            Invoke-VmShutdown -TimeoutSeconds $VmShutdownTimeoutSeconds -AllowForceVmShutdown:$allowForceVmShutdown -EmailConfig $emailCfg
        }
        catch {
            Write-Log -Level Error "VM-Shutdown in Runde $round fehlgeschlagen: $_"
            Invoke-VmRestore -VmNames $savedVms
            Remove-ResumeTask -TaskName $ResumeTaskName
            Remove-UpdateState
            if ($emailCfg.SendEmail) {
                Send-LogByMail -LogFilePath $script:LogFile `
                    -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (VM-Shutdown in Runde $round fehlgeschlagen)" `
                    -SmtpServer $emailCfg.SmtpServer -SmtpPort $emailCfg.SmtpPort -SmtpFrom $emailCfg.SmtpFrom -SmtpTo $emailCfg.SmtpTo -SmtpUser $emailCfg.SmtpUser
            }
            exit 1
        }
        Invoke-HostRestart
        exit 0
    }

    Write-Log 'Alle Updates installiert, keine Neustarts ausstehend - VMs werden wieder gestartet.'
    Invoke-VmRestore -VmNames $savedVms
    Remove-ResumeTask -TaskName $ResumeTaskName
    Remove-UpdateState
    Write-Log 'Fertig.'
    if ($emailCfg.SendEmail) {
        Send-LogByMail -LogFilePath $script:LogFile `
            -Subject "OK $env:COMPUTERNAME Hyper-V Update abgeschlossen" `
            -SmtpServer $emailCfg.SmtpServer -SmtpPort $emailCfg.SmtpPort -SmtpFrom $emailCfg.SmtpFrom -SmtpTo $emailCfg.SmtpTo -SmtpUser $emailCfg.SmtpUser
    }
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

# Einzelinstanz sicherstellen: Verhindert, dass ein manueller Start und der
# Resume-Task (oder zwei manuelle Starts) parallel auf State-Datei und VMs
# zugreifen. Der Mutex wird beim Prozessende automatisch freigegeben.
$mutex = $null
try {
    $createdNew = $false
    $mutex = New-Object System.Threading.Mutex($false, 'Global\HyperVHostUpdate_Mutex', [ref]$createdNew)
    if (-not $createdNew) {
        Write-Log -Level Error 'Eine andere Instanz des Skripts laeuft bereits (Mutex Global\HyperVHostUpdate_Mutex). Abbruch.'
        exit 2
    }
    Write-Log -Level Verbose 'Mutex acquired: Global\HyperVHostUpdate_Mutex'
} catch {
    Write-Log -Level Warning "Mutex konnte nicht erstellt werden ($_): Einzelinstanz-Pruefung deaktiviert."
    $mutex = $null
}

Remove-OldLogs -RetentionDays $LogRetentionDays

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
