#Requires -Version 5.1
# ======================================================================================================
#  WindowsUpdateFull.ps1
# .SYNOPSIS: Performs a state-based Windows system update with resume handling.
#            Installs only allowlisted security and quality updates. Prerequisites
#            are installed only when required, restarts only when pending, and a
#            status email is sent to the specified recipient.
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
    [int]$StartupDelaySeconds = 60,

    [switch]$PreviewOnly,

    [switch]$RequireExactPSWindowsUpdate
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

function Get-UpdatePropertyValue {
    param($InputObject, [string]$Name)

    if ($null -eq $InputObject) {
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }
    return $property.Value
}

function Get-UpdatePolicyDecision {
    param($Update)

    $title = [string](Get-UpdatePropertyValue -InputObject $Update -Name 'Title')
    $identity = Get-UpdatePropertyValue -InputObject $Update -Name 'Identity'
    $updateID = [string](Get-UpdatePropertyValue -InputObject $identity -Name 'UpdateID')
    $revisionNumber = 0
    $revisionValue = Get-UpdatePropertyValue -InputObject $identity -Name 'RevisionNumber'
    if ($null -ne $revisionValue) {
        try {
            $revisionNumber = [int]$revisionValue
        }
        catch {
            $revisionNumber = 0
        }
    }

    $kbIds = @()
    foreach ($kb in @(Get-UpdatePropertyValue -InputObject $Update -Name 'KBArticleIDs')) {
        if (-not [string]::IsNullOrWhiteSpace([string]$kb)) {
            $kbIds += [string]$kb
        }
    }

    $categoryNames = @()
    foreach ($category in @(Get-UpdatePropertyValue -InputObject $Update -Name 'Categories')) {
        $name = Get-UpdatePropertyValue -InputObject $category -Name 'Name'
        if ($null -eq $name -and $category -is [string]) {
            $name = $category
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$name)) {
            $categoryNames += [string]$name
        }
    }
    $normalizedCategories = @($categoryNames | ForEach-Object {
        $_.Trim().ToLowerInvariant() -replace '\s+', ' '
    })

    $isBeta = $false
    $betaValue = Get-UpdatePropertyValue -InputObject $Update -Name 'IsBeta'
    if ($null -ne $betaValue) {
        $isBeta = [bool]$betaValue
    }

    $previewPattern = '(?i)\b(?:preview\w*|vorabversion\w*|vorschau\w*|insider\s+preview)\b'
    $driverPattern = '(?i)\b(?:driver|treiber)\w*\b'
    $featurePattern = '(?i)\b(?:feature\s+update|feature\s+upgrade|feature\s+pack|funktionsupdate\w*|upgrade\w*)\b'
    $qualityPattern = '(?i)(servicing[ -]stack|wartungs[ -]?stack|cumulative\s+update|kumulatives\s+update|quality\s+update|qualit(?:\u00e4|ae)tsupdate|monthly\s+quality|monthly\s+rollup|update\s+rollup|security\s+only\s+update|security\s+monthly|\.NET\s+Framework\b|\.NET\s+(?:Core|Desktop\s+Runtime|Runtime)\b|\.NET\s*\d|security\s+update|sicherheitsupdate|critical\s+update|kritisches\s+update)'

    $isAllowed = $false
    $reason = ''
    $securityCategory = @($normalizedCategories | Where-Object {
        @('security updates', 'security update', 'sicherheitsupdates', 'sicherheitsupdate', 'critical updates', 'critical update', 'kritische updates', 'kritische update', 'kritisches update') -contains $_
    } | Select-Object -First 1)
    $generalCategory = @($normalizedCategories | Where-Object {
        @('updates', 'update') -contains $_
    } | Select-Object -First 1)
    $rollupCategory = @($normalizedCategories | Where-Object {
        @('update rollups', 'update rollup', 'updaterollups', 'updaterollup') -contains $_
    } | Select-Object -First 1)
    $driverCategory = @($normalizedCategories | Where-Object {
        @('drivers', 'driver', 'treiber') -contains $_
    } | Select-Object -First 1)
    $previewCategory = @($normalizedCategories | Where-Object {
        @('preview', 'previews', 'vorabversion', 'vorschau', 'insider preview') -contains $_
    } | Select-Object -First 1)
    $featureCategory = @($normalizedCategories | Where-Object {
        @('upgrades', 'upgrade', 'feature packs', 'feature pack', 'featurepacks', 'featurepack', 'feature updates', 'feature update', 'funktionsupdates', 'funktionsupdate') -contains $_
    } | Select-Object -First 1)

    if ([string]::IsNullOrWhiteSpace($title)) {
        $reason = 'Denied: the update title is missing.'
    }
    elseif ($isBeta -or $previewCategory.Count -gt 0 -or $title -match $previewPattern) {
        $reason = 'Denied: preview updates are excluded.'
    }
    elseif ($driverCategory.Count -gt 0 -or $title -match $driverPattern) {
        $reason = 'Denied: drivers are excluded.'
    }
    elseif ($featureCategory.Count -gt 0 -or $title -match $featurePattern) {
        $reason = 'Denied: feature upgrades and feature packs are excluded.'
    }
    elseif ($securityCategory.Count -gt 0) {
        $isAllowed = $true
        $reason = "Allowed by security/critical category '$($securityCategory[0])'."
    }
    elseif ($generalCategory.Count -gt 0 -or $rollupCategory.Count -gt 0) {
        if ($title -match $qualityPattern) {
            $isAllowed = $true
            $reason = 'Allowed by a security, servicing-stack, cumulative-quality, rollup, or .NET title.'
        }
        else {
            $reason = 'Denied: the general Updates category requires an allowlisted security/quality title.'
        }
    }
    else {
        $categoryText = if ($categoryNames.Count -gt 0) { $categoryNames -join ', ' } else { '(none)' }
        $reason = "Denied: no allowlisted category was found ($categoryText)."
    }

    $parsedUpdateID = [guid]::Empty
    if ($isAllowed -and (-not [guid]::TryParse($updateID, [ref]$parsedUpdateID) -or $revisionNumber -le 0)) {
        $isAllowed = $false
        $reason = 'Denied: a valid UpdateID and RevisionNumber are required.'
    }

    return [pscustomobject]@{
        Title = $title
        UpdateID = $updateID
        RevisionNumber = $revisionNumber
        KbIds = [string[]]$kbIds
        CategoryNames = [string[]]$categoryNames
        IsBeta = $isBeta
        IsAllowed = $isAllowed
        Reason = $reason
    }
}

function Write-UpdatePolicyDecision {
    param($Decision)

    $categoryText = if (@($Decision.CategoryNames).Count -gt 0) { @($Decision.CategoryNames) -join ', ' } else { '(none)' }
    if ($Decision.IsAllowed) {
        Write-Log "ALLOW: $($Decision.Title) [$categoryText] - $($Decision.Reason)"
    }
    else {
        Write-Log "SKIP: $($Decision.Title) [$categoryText] - $($Decision.Reason)"
    }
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
        RequireExactPSWindowsUpdate = [bool]$RequireExactPSWindowsUpdate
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
        elseif ($Parameters[$key] -is [bool]) {
            if ($Parameters[$key]) {
                $parts += ('-{0}' -f $key)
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
        RequireExactPSWindowsUpdate = [bool]$RequireExactPSWindowsUpdate
    }
    $taskReady = Add-ResumeTask -TaskName $ResumeTaskName -ScriptPath $scriptPath -Parameters $resumeParameters
    if (-not $taskReady) {
        throw 'Resume-Task wurde nicht angelegt.'
    }
}

function Test-PSWindowsUpdateCommandCompatibility {
    $requiredParameters = @{
        'Get-WindowsUpdate' = @('IgnoreReboot')
        'Install-WindowsUpdate' = @('Criteria', 'AcceptAll', 'IgnoreReboot', 'AutoReboot')
    }
    $missing = @()

    foreach ($commandName in $requiredParameters.Keys) {
        try {
            $command = Get-Command -Name $commandName -ErrorAction Stop
        }
        catch {
            $missing += "$commandName (command)"
            continue
        }

        if ($command.CommandType -eq 'Alias') {
            $command = $command.ResolvedCommand
        }
        foreach ($parameterName in $requiredParameters[$commandName]) {
            if ($null -eq $command -or -not $command.Parameters.ContainsKey($parameterName)) {
                $missing += "$commandName`:-$parameterName"
            }
        }
    }

    if ($missing.Count -gt 0) {
        throw "PSWindowsUpdate compatibility check failed. Missing: $($missing -join ', '). No updates will be installed."
    }
    return $true
}

function Test-UpdateObjectCompatibility {
    param($Update)

    $missing = @()
    if ($null -eq $Update) {
        throw 'PSWindowsUpdate returned no update object for the compatibility check.'
    }

    foreach ($propertyName in @('Title', 'Categories', 'Identity', 'KBArticleIDs', 'IsBeta')) {
        if ($null -eq $Update.PSObject.Properties[$propertyName]) {
            $missing += $propertyName
        }
    }

    $identity = Get-UpdatePropertyValue -InputObject $Update -Name 'Identity'
    if ($null -eq $identity) {
        if ($missing -notcontains 'Identity') {
            $missing += 'Identity'
        }
    }
    else {
        foreach ($propertyName in @('UpdateID', 'RevisionNumber')) {
            if ($null -eq $identity.PSObject.Properties[$propertyName]) {
                $missing += "Identity.$propertyName"
            }
        }
    }

    if ($missing.Count -gt 0) {
        throw "PSWindowsUpdate returned an incompatible update object. Missing: $($missing -join ', '). No updates will be installed."
    }
    return $true
}

function Import-PSWindowsUpdate {
    [CmdletBinding()]
    param(
        [switch]$AllowInstall,
        [switch]$RequireExact
    )

    $preferredVersion = [version]'2.2.1.5'
    $availableModules = @(Get-Module -ListAvailable -Name PSWindowsUpdate -ErrorAction Stop)
    $selectedModules = @($availableModules | Where-Object { $_.Version -eq $preferredVersion } | Select-Object -First 1)

    if ($selectedModules.Count -eq 0 -and $AllowInstall -and $availableModules.Count -eq 0) {
        Write-Log 'PSWindowsUpdate not found - installing exact version 2.2.1.5...'
        Install-Module -Name PSWindowsUpdate -RequiredVersion '2.2.1.5' -Force -Scope AllUsers -ErrorAction Stop | Out-Null
        $availableModules = @(Get-Module -ListAvailable -Name PSWindowsUpdate -ErrorAction Stop)
        $selectedModules = @($availableModules | Where-Object { $_.Version -eq $preferredVersion } | Select-Object -First 1)
    }

    if ($selectedModules.Count -eq 0 -and $availableModules.Count -gt 0 -and -not $RequireExact) {
        $selectedModules = @($availableModules | Sort-Object -Property Version -Descending | Select-Object -First 1)
        $selectedVersion = [version]$selectedModules[0].Version
        $modulePath = [string]$selectedModules[0].Path
        Write-Log "PSWindowsUpdate $selectedVersion detected instead of preferred version 2.2.1.5 at '$modulePath'. No module update will be installed; checking compatibility..." 'WARN'
    }

    if ($selectedModules.Count -eq 0) {
        $versions = @($availableModules | ForEach-Object { $_.Version.ToString() }) -join ', '
        if ([string]::IsNullOrWhiteSpace($versions)) {
            $versions = 'none'
        }
        if ($RequireExact) {
            throw "PSWindowsUpdate 2.2.1.5 is required in strict mode. Found: $versions."
        }
        if (-not $AllowInstall) {
            throw "PSWindowsUpdate is not available. Found: $versions. Preview mode does not install a module."
        }
        throw "PSWindowsUpdate 2.2.1.5 is not available after the installation attempt. Found: $versions."
    }

    $selectedVersion = [version]$selectedModules[0].Version
    Import-Module -Name PSWindowsUpdate -RequiredVersion $selectedVersion -Force -ErrorAction Stop
    $null = Test-PSWindowsUpdateCommandCompatibility
    Write-Log "PSWindowsUpdate $selectedVersion loaded; command compatibility check passed."
}

function Invoke-UpdatePreview {
    try {
        Write-Log 'Preview only: searching for updates without installing them.'
        Import-PSWindowsUpdate -RequireExact:$RequireExactPSWindowsUpdate
        $updates = @(Get-WindowsUpdate -IgnoreReboot)
        if ($updates.Count -gt 0) {
            $null = Test-UpdateObjectCompatibility -Update $updates[0]
        }
        $decisions = @($updates | ForEach-Object { Get-UpdatePolicyDecision -Update $_ })
        foreach ($decision in $decisions) {
            Write-UpdatePolicyDecision -Decision $decision
        }
        $allowedCount = @($decisions | Where-Object { $_.IsAllowed }).Count
        Write-Log ("Preview completed: {0} found, {1} allowlisted, {2} excluded. No updates, reboots, tasks, state, cleanup, adapters, or email were changed." -f $updates.Count, $allowedCount, ($updates.Count - $allowedCount))
        return 0
    }
    catch {
        Write-Log "Update preview failed: $_" 'ERROR'
        return 1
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
        Write-Log 'Checking PSWindowsUpdate availability and compatibility...'
        Import-PSWindowsUpdate -AllowInstall -RequireExact:$RequireExactPSWindowsUpdate

        $ConfirmPreference = 'None'
        Write-Log 'Searching for available Windows updates...'
        $updates = @(Get-WindowsUpdate -IgnoreReboot)
        if ($updates.Count -gt 0) {
            $null = Test-UpdateObjectCompatibility -Update $updates[0]
        }
        $decisions = @($updates | ForEach-Object { Get-UpdatePolicyDecision -Update $_ })
        $criteriaParts = @()
        foreach ($decision in $decisions) {
            Write-UpdatePolicyDecision -Decision $decision
            if ($decision.IsAllowed) {
                $criteriaParts += "(UpdateID = '$($decision.UpdateID)' and RevisionNumber = $($decision.RevisionNumber))"
            }
        }

        if ($criteriaParts.Count -gt 0) {
            $criteria = $criteriaParts -join ' or '
            Write-Log ("Installing {0} allowlisted update(s) out of {1} found..." -f $criteriaParts.Count, $updates.Count)
            Install-WindowsUpdate -Criteria $criteria -AcceptAll -IgnoreReboot -AutoReboot:$false | ForEach-Object {
                Write-Log ('  Update: ' + $_.Title + ' - Status: ' + $_.Status)
            }
            Write-Log 'Allowlisted update installation completed.'
        }
        else {
            Write-Log ("No allowlisted updates to install ({0} found, {1} excluded)." -f $updates.Count, $decisions.Count)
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

if ($PreviewOnly) {
    Write-Log '================================================================'
    Write-Log "Update preview started. Computer: $computerName"
    $previewExitCode = Invoke-UpdatePreview
    exit $previewExitCode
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

if ($null -ne $script:State -and $null -ne $script:State.PSObject.Properties['RequireExactPSWindowsUpdate']) {
    $RequireExactPSWindowsUpdate = [bool]$script:State.RequireExactPSWindowsUpdate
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
