#Requires -Version 5.1
# ======================================================================================================
#  WindowsUpdateFull.ps1
# .SYNOPSIS: Performs a state-based Windows system update with resume handling.
#            Prerequisites are installed only when required, restarts are performed
#            only when pending, and a status email is sent to the specified recipient.
# .REQUIRES: Windows 10 Version 1809 or higher, Windows Server 2019 or higher, PowerShell 5.1 or higher
# .AUTHOR:   bassran
# .REVISION: 12/25/2026
# ======================================================================================================

[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateRange(1, 10)]
    [int]$MaxRestartRounds = 3,

    [string[]]$RestartNetworkAdapter = @(),

    [string]$StateDirectory = (Join-Path $env:ProgramData 'WindowsUpdateScript'),

    [string]$ResumeTaskName = 'WindowsUpdate-Script',

    [ValidateRange(0, 600)]
    [int]$StartupDelaySeconds = 60
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptPath = $PSCommandPath
if ([string]::IsNullOrWhiteSpace($scriptPath)) {
    $scriptPath = $MyInvocation.MyCommand.Path
}
$scriptDir = Split-Path $scriptPath -Parent
$legacyStepFile = "$env:ProgramData\WindowsUpdateScript_step.txt"
$computerName = $env:COMPUTERNAME
$date = Get-Date -Format 'yyyy-MM-dd'
$logFile = Join-Path $scriptDir ($computerName + '_' + $date + '_WindowsUpdate.log')

$smtpServer = 'smtp.example.com'
$smtpPort = 587
$smtpFrom = 'sender@example.com'
$smtpTo = 'recipient@example.com'
$smtpUser = 'sender@example.com'
$aesKeyFile = Join-Path $scriptDir 'mail_aes.key'
$encPwdFile = Join-Path $scriptDir 'mail_password.enc'

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $entry = "[$timestamp] [$Level] $Message"
    Write-Host $entry
    Add-Content -LiteralPath $logFile -Value $entry -Encoding UTF8
}

function Get-RestartNetworkAdapterArgument {
    param([string[]]$AdapterName)

    if (@($AdapterName).Count -eq 0) {
        return ''
    }

    $escapedAdapters = @($AdapterName | ForEach-Object {
        '"' + ($_ -replace '"', '\"') + '"'
    })
    return '-RestartNetworkAdapter ' + ($escapedAdapters -join ',')
}

function Restart-SelectedNetworkAdapter {
    param([string[]]$AdapterName)

    foreach ($name in @($AdapterName)) {
        if ([string]::IsNullOrWhiteSpace($name)) {
            continue
        }

        try {
            $adapter = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Name -eq $name })
            if ($adapter.Count -eq 0) {
                Write-Log "Network adapter not found: $name" 'WARN'
                continue
            }

            Write-Log "Restarting network adapter '$name'..."
            $adapter | Restart-NetAdapter -ErrorAction Stop
            Write-Log "Network adapter '$name' restarted."
        }
        catch {
            Write-Log ("Warning restarting network adapter '" + $name + "': " + $_) 'WARN'
        }
    }
}

function Send-LogByMail {
    param(
        [string]$LogFilePath,
        [string]$Subject = ''
    )

    Write-Log 'Sending log file via email...'

    if (-not (Test-Path -LiteralPath $aesKeyFile)) {
        Write-Log ('AES key file not found: ' + $aesKeyFile) 'ERROR'
        return
    }
    if (-not (Test-Path -LiteralPath $encPwdFile)) {
        Write-Log ('Encrypted password not found: ' + $encPwdFile) 'ERROR'
        return
    }
    if (-not (Test-Path -LiteralPath $LogFilePath)) {
        Write-Log ('Log file not found: ' + $LogFilePath) 'ERROR'
        return
    }

    try {
        $aesKey = [System.IO.File]::ReadAllBytes($aesKeyFile)
        $encPwdString = Get-Content -LiteralPath $encPwdFile -Raw
        $securePassword = $encPwdString | ConvertTo-SecureString -Key $aesKey
        $credential = New-Object System.Management.Automation.PSCredential($smtpUser, $securePassword)

        if ([string]::IsNullOrWhiteSpace($Subject)) {
            $Subject = [System.IO.Path]::GetFileName($LogFilePath)
            $body = "Windows Update log from computer $computerName ($date). Log file attached."
        }
        else {
            $body = "Windows Update script ERROR on $computerName on $date. See attached log file for details."
        }

        $mailParams = @{
            SmtpServer = $smtpServer
            Port = $smtpPort
            UseSsl = $true
            Credential = $credential
            From = $smtpFrom
            To = $smtpTo
            Subject = $Subject
            Body = $body
            Attachments = $LogFilePath
        }

        Send-MailMessage @mailParams -ErrorAction Stop
        Write-Log "Email sent successfully to: $smtpTo"
    }
    catch {
        Write-Log ("Error sending email: " + $_) 'ERROR'
    }
}

function Get-ErrorSubject {
    $d = Get-Date -Format 'yyyy-MM-dd'
    return "ERROR $computerName $d"
}

function Test-Admin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-RebootPending {
    try {
        $key = Get-Item -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing' -ErrorAction SilentlyContinue
        if ($key -and ($key.Property -contains 'RebootPending')) {
            Write-Log 'Reboot Pending: CBS RebootPending gefunden.' 'VERBOSE'
            return $true
        }
        if ($key -and ($key.Property -contains 'PackagesPending')) {
            Write-Log 'Reboot Pending: CBS PackagesPending gefunden.' 'VERBOSE'
            return $true
        }
    }
    catch {
        Write-Log "CBS-Pruefung nicht moeglich: $_" 'VERBOSE'
    }

    try {
        $key = Get-Item -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update' -ErrorAction SilentlyContinue
        if ($key -and ($key.Property -contains 'RebootRequired')) {
            Write-Log 'Reboot Pending: WindowsUpdate Auto Update RebootRequired gefunden.' 'VERBOSE'
            return $true
        }
    }
    catch {
        Write-Log "WindowsUpdate-Pruefung nicht moeglich: $_" 'VERBOSE'
    }

    try {
        $val = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name 'PendingFileRenameOperations' -ErrorAction SilentlyContinue
        if ($val -and $val.PendingFileRenameOperations) {
            Write-Log 'Reboot Pending: PendingFileRenameOperations gefunden.' 'VERBOSE'
            return $true
        }
    }
    catch {
        Write-Log "PendingFileRename-Pruefung nicht moeglich: $_" 'VERBOSE'
    }

    try {
        $active = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName' -Name 'ComputerName' -ErrorAction SilentlyContinue
        $pending = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName' -Name 'ComputerName' -ErrorAction SilentlyContinue
        if ($active -and $pending -and $active.ComputerName -ne $pending.ComputerName) {
            Write-Log 'Reboot Pending: Computername-Aenderung ausstehend.' 'VERBOSE'
            return $true
        }
    }
    catch {
        Write-Log "Computername-Pruefung nicht moeglich: $_" 'VERBOSE'
    }

    return $false
}

function Test-UpdateState {
    param($State)

    if ($null -eq $State) {
        return $false
    }

    foreach ($property in @('Phase', 'Round', 'MaxRounds', 'ScriptPath', 'RestartNetworkAdapter')) {
        if ($null -eq $State.PSObject.Properties[$property]) {
            return $false
        }
    }

    if (@('Initial', 'Updates', 'RebootPending', 'Cleanup') -notcontains [string]$State.Phase) {
        return $false
    }

    if ([int]$State.Round -lt 0 -or [int]$State.MaxRounds -lt 1) {
        return $false
    }

    return $true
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

    $tempFile = Join-Path $script:StateDirectory ("state_{0}.tmp" -f [guid]::NewGuid().ToString('N'))
    try {
        $State | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $tempFile -Encoding UTF8 -ErrorAction Stop
        Move-Item -LiteralPath $tempFile -Destination $script:StateFile -Force -ErrorAction Stop
    }
    finally {
        if (Test-Path -LiteralPath $tempFile) {
            Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
        }
    }
}

function Remove-UpdateState {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if (Test-Path -LiteralPath $script:StateFile) {
        if ($PSCmdlet.ShouldProcess($script:StateFile, 'Zustandsdatei entfernen')) {
            Remove-Item -LiteralPath $script:StateFile -Force -Confirm:$false
            $script:State = $null
        }
    }
    else {
        $script:State = $null
    }
}

function New-UpdateState {
    param(
        [string]$Phase,
        [int]$Round = 0
    )

    return [pscustomobject]@{
        Phase = $Phase
        Round = $Round
        MaxRounds = $MaxRestartRounds
        ScriptPath = $scriptPath
        StartTime = (Get-Date).ToUniversalTime().ToString('o')
        LogFile = $logFile
        LastNote = ''
        RestartNetworkAdapter = @($RestartNetworkAdapter)
    }
}

function Get-ResumeTaskArguments {
    param([string]$ScriptPath, [hashtable]$Parameters)

    $scriptPathEscaped = $ScriptPath -replace '"', '\"'
    $parts = @(
        '-NoProfile'
        '-ExecutionPolicy Bypass'
        '-NonInteractive'
        ('-File "{0}"' -f $scriptPathEscaped)
    )

    foreach ($key in $Parameters.Keys) {
        if ($key -eq 'RestartNetworkAdapter') {
            $adapterNames = [string[]]@($Parameters[$key])
            $adapterArgument = Get-RestartNetworkAdapterArgument -AdapterName $adapterNames
            if (-not [string]::IsNullOrWhiteSpace($adapterArgument)) {
                $parts += $adapterArgument
            }
        }
        else {
            $value = [string]$Parameters[$key] -replace '"', '\"'
            $parts += ('-{0} "{1}"' -f $key, $value)
        }
    }

    return ($parts -join ' ')
}

function Add-ResumeTask {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$TaskName, [string]$ScriptPath, [hashtable]$Parameters)

    if ([string]::IsNullOrWhiteSpace($ScriptPath)) {
        throw 'Add-ResumeTask: Skriptpfad ist leer.'
    }

    $arguments = Get-ResumeTaskArguments -ScriptPath $ScriptPath -Parameters $Parameters
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -RunLevel Highest -LogonType ServiceAccount
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Hours 4) -MultipleInstance IgnoreNew

    if (-not $PSCmdlet.ShouldProcess($TaskName, 'Resume-Scheduled-Task anlegen')) {
        Write-Log "WhatIf: Resume-Task '$TaskName' NICHT angelegt."
        return $false
    }

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    Write-Log "Resume-Task '$TaskName' wurde angelegt."
    return $true
}

function Remove-ResumeTask {
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$TaskName)

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        return
    }
    if ($PSCmdlet.ShouldProcess($TaskName, 'Resume-Scheduled-Task entfernen')) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
        Write-Log "Resume-Task '$TaskName' wurde entfernt."
    }
}

function Invoke-HostRestart {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if (-not $PSCmdlet.ShouldProcess($env:COMPUTERNAME, 'Host neu starten')) {
        Write-Log 'WhatIf: Host-Neustart NICHT ausgefuehrt.'
        return $false
    }

    Restart-Computer -Force
    return $true
}

function Invoke-Failure {
    param([string]$Message)

    Write-Log $Message 'ERROR'
    try {
        Remove-ResumeTask -TaskName $ResumeTaskName
    }
    catch {
        Write-Log ("Resume-Task konnte nicht entfernt werden: $_") 'WARN'
    }
    try {
        Remove-UpdateState
    }
    catch {
        Write-Log ("Zustandsdatei konnte nicht entfernt werden: $_") 'WARN'
    }
    try {
        if (Test-Path -LiteralPath $legacyStepFile) {
            Remove-Item -LiteralPath $legacyStepFile -Force -ErrorAction Stop
        }
    }
    catch {
        Write-Log ("Legacy-Schrittmarker konnte nicht entfernt werden: $_") 'WARN'
    }

    Send-LogByMail -LogFilePath $logFile -Subject (Get-ErrorSubject)
    return 1
}

function Invoke-Cleanup {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if (-not $PSCmdlet.ShouldProcess('Windows Update', 'Cleanup und Abschlussbenachrichtigung')) {
        Write-Log 'WhatIf: Cleanup NICHT ausgefuehrt.'
        return 0
    }

    try {
        $adapterNames = @($script:State.RestartNetworkAdapter)
        if ($adapterNames.Count -gt 0) {
            Write-Log 'Warte 60 Sekunden vor dem konfigurierten Netzwerkadapter-Neustart...'
            Start-Sleep -Seconds 60
            Restart-SelectedNetworkAdapter -AdapterName $adapterNames
            Start-Sleep -Seconds 5
        }
        else {
            Write-Log 'Kein Netzwerkadapter-Neustart konfiguriert.'
        }

        if (Test-Path -LiteralPath $legacyStepFile) {
            Remove-Item -LiteralPath $legacyStepFile -Force -ErrorAction Stop
        }
        Remove-ResumeTask -TaskName $ResumeTaskName
        Remove-UpdateState

        Write-Log '================================================================'
        Write-Log 'FINISHED: Windows Update process completed successfully!'
        Send-LogByMail -LogFilePath $logFile
        return 0
    }
    catch {
        return Invoke-Failure -Message ("Error during cleanup: $_")
    }
}

function Register-UpdateResume {
    param()

    $resumeParameters = @{
        StateDirectory = $StateDirectory
        MaxRestartRounds = $MaxRestartRounds
        RestartNetworkAdapter = @($script:State.RestartNetworkAdapter)
        ResumeTaskName = $ResumeTaskName
        StartupDelaySeconds = $StartupDelaySeconds
    }
    $taskReady = Add-ResumeTask -TaskName $ResumeTaskName -ScriptPath $scriptPath -Parameters $resumeParameters
    if (-not $taskReady) {
        throw 'Resume-Task wurde nicht angelegt.'
    }
}

function Invoke-Updates {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if (-not $PSCmdlet.ShouldProcess('Windows Update', 'Updates suchen und installieren')) {
        Write-Log 'WhatIf: Windows Update NICHT ausgefuehrt.'
        return 0
    }
    if ($null -eq $script:State) {
        return Invoke-Failure -Message 'Updates abgebrochen: Zustandsdatei fehlt.'
    }

    try {
        Write-Log 'Checking PSWindowsUpdate module...'
        if (-not (Get-Module -ListAvailable -Name PSWindowsUpdate)) {
            Write-Log 'PSWindowsUpdate not found - installing...'
            Install-Module -Name PSWindowsUpdate -Force -Scope AllUsers -ErrorAction Stop | Out-Null
            Write-Log 'PSWindowsUpdate installed.'
        }
        else {
            Write-Log 'PSWindowsUpdate already present.'
        }

        Import-Module PSWindowsUpdate -Force -ErrorAction Stop
        Write-Log 'PSWindowsUpdate module loaded.'

        $ConfirmPreference = 'None'
        Write-Log 'Searching for available Windows updates...'
        $updates = @(Get-WindowsUpdate -AcceptAll -IgnoreReboot)

        if ($updates.Count -gt 0) {
            Write-Log ("Updates found: " + $updates.Count + ' update(s). Starting installation...')
            Install-WindowsUpdate -AcceptAll -IgnoreReboot -AutoReboot:$false | ForEach-Object {
                Write-Log ('  Update: ' + $_.Title + ' - Status: ' + $_.Status)
            }
            Write-Log 'Update installation completed.'
        }
        else {
            Write-Log 'No updates available.'
        }

        if (Test-RebootPending) {
            $script:State.Phase = 'RebootPending'
            $script:State.LastNote = 'Updates installiert, Neustart ausstehend'
            Write-UpdateState $script:State

            Register-UpdateResume
            if (-not (Invoke-HostRestart)) {
                return Invoke-Failure -Message 'Neustart abgebrochen: Host-Neustart wurde nicht bestaetigt.'
            }
            return 0
        }

        $script:State.Phase = 'Cleanup'
        $script:State.LastNote = 'Updates abgeschlossen, kein Neustart ausstehend'
        Write-UpdateState $script:State
        return Invoke-Cleanup
    }
    catch {
        return Invoke-Failure -Message ("Error during update installation: $_")
    }
}

function Invoke-Initial {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if (-not $PSCmdlet.ShouldProcess('Windows Update', 'Voraussetzungen pruefen und Updates installieren')) {
        Write-Log 'WhatIf: Initialisierung und Windows Update NICHT ausgefuehrt.'
        return 0
    }

    try {
        $script:State = New-UpdateState -Phase 'Initial'
        $script:State.LastNote = 'Initialer Start'
        Write-UpdateState $script:State

        Write-Log 'Checking NuGet package provider...'
        if (-not (Get-PackageProvider -Name NuGet -ListAvailable -ErrorAction SilentlyContinue)) {
            Write-Log 'Installing NuGet PackageProvider...'
            Install-PackageProvider -Name NuGet -Force -ErrorAction Stop | Out-Null
            Write-Log 'NuGet PackageProvider installed.'
        }
        else {
            Write-Log 'NuGet PackageProvider already present.'
        }

        $script:State.Phase = 'Updates'
        $script:State.LastNote = 'Voraussetzungen abgeschlossen'
        Write-UpdateState $script:State
        return Invoke-Updates
    }
    catch {
        return Invoke-Failure -Message ("Error during initialization: $_")
    }
}

function Invoke-Resume {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if (-not $PSCmdlet.ShouldProcess('Windows Update', 'Resume nach Neustart')) {
        Write-Log 'WhatIf: Resume NICHT ausgefuehrt.'
        return 0
    }
    if ($null -eq $script:State) {
        return Invoke-Failure -Message 'Resume abgebrochen: Zustandsdatei fehlt.'
    }

    $round = [int]$script:State.Round + 1
    if ($round -gt [int]$script:State.MaxRounds) {
        return Invoke-Failure -Message "Maximale Anzahl Neustarts ($($script:State.MaxRounds)) ueberschritten."
    }

    try {
        if ($StartupDelaySeconds -gt 0) {
            Write-Log "Warte $StartupDelaySeconds Sekunden nach Systemstart..."
            Start-Sleep -Seconds $StartupDelaySeconds
        }

        $script:State.Round = $round
        $script:State.LastNote = "Wiederaufnahme nach Neustart - Runde $round"
        Write-UpdateState $script:State

        if (Test-RebootPending) {
            Write-Log 'Neustart weiterhin erforderlich - Host wird erneut neu gestartet.'
            Register-UpdateResume
            if (-not (Invoke-HostRestart)) {
                return Invoke-Failure -Message 'Neustart abgebrochen: Host-Neustart wurde nicht bestaetigt.'
            }
            return 0
        }

        $script:State.Phase = 'Updates'
        $script:State.LastNote = 'Resume nach Neustart, Updates pruefen'
        Write-UpdateState $script:State
        return Invoke-Updates
    }
    catch {
        return Invoke-Failure -Message ("Error during resume in round ${round}: $_")
    }
}

Write-Log '================================================================'
Write-Log "Script started. Computer: $computerName"

if (-not (Test-Admin)) {
    Write-Log 'VORAUSSETZUNG FEHLT: Administratorrechte erforderlich.' 'ERROR'
    exit 2
}

$mutex = $null
try {
    $createdNew = $false
    $mutex = New-Object System.Threading.Mutex($false, 'Global\WindowsUpdateFull_Mutex', [ref]$createdNew)
    if (-not $createdNew) {
        Write-Log 'Eine andere Instanz des Skripts laeuft bereits. Abbruch.' 'ERROR'
        exit 2
    }
}
catch {
    Write-Log "Mutex konnte nicht erstellt werden ($_): Abschluss aus Sicherheitsgruenden." 'ERROR'
    exit 2
}

$script:StateDirectory = $StateDirectory
$script:StateFile = Join-Path $StateDirectory 'state.json'
$script:State = $null

if (Test-Path -LiteralPath $script:StateFile) {
    try {
        $script:State = Get-Content -LiteralPath $script:StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not (Test-UpdateState $script:State)) {
            throw 'Ungueltige Struktur der Zustandsdatei.'
        }
        Write-Log "Zustandsdatei gelesen: Phase=$($script:State.Phase), Runde=$($script:State.Round)"
    }
    catch {
        Write-Log "Zustandsdatei nicht lesbar oder ungueltig ($_): Abschluss aus Sicherheitsgruenden." 'ERROR'
        exit 2
    }
}
elseif (Test-Path -LiteralPath $legacyStepFile) {
    if ($WhatIfPreference) {
        Write-Log "WhatIf: Legacy-Schrittmarker $legacyStepFile wuerde migriert."
        exit 0
    }

    try {
        $legacyStep = (Get-Content -LiteralPath $legacyStepFile -Raw -ErrorAction Stop).Trim()
        $phase = switch ($legacyStep) {
            '1' { 'Initial'; break }
            '2' { 'Updates'; break }
            '3' { 'Cleanup'; break }
            default { throw "Unbekannter Legacy-Schritt '$legacyStep'." }
        }
        $script:State = New-UpdateState -Phase $phase
        $script:State.LastNote = "Migration aus Legacy-Schritt '$legacyStep'"
        Write-UpdateState $script:State
        Remove-Item -LiteralPath $legacyStepFile -Force -ErrorAction Stop
        Write-Log "Legacy-Schritt '$legacyStep' zu Phase '$phase' migriert."
    }
    catch {
        Write-Log "Legacy-Schrittmarker konnte nicht migriert werden ($_): Abschluss aus Sicherheitsgruenden." 'ERROR'
        exit 2
    }
}

$exitCode = 0
if ($null -ne $script:State) {
    $exitCode = switch ($script:State.Phase) {
        'Initial' { Invoke-Initial }
        'Updates' { Invoke-Updates }
        'RebootPending' { Invoke-Resume }
        'Cleanup' { Invoke-Cleanup }
    }
}
else {
    $exitCode = Invoke-Initial
}

exit $exitCode
