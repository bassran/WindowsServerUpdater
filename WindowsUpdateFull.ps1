#Requires -Version 5.1
# ======================================================================================================
#  WindowsUpdateFull.ps1
# .SYNOPSIS: Performs a state-based Windows system update with resume handling.
#            Installs only allowlisted Microsoft updates via the
#            native WUA COM API (no external module required). Restarts when
#            pending or once to retry failed updates, and a status email is
#            sent to the specified recipient.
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

    [string]$UpdateFilterString = 'IsInstalled=0 and IsHidden=0',

    [ValidateRange(0, 43200)]
    [int]$UpdateTimeoutSeconds = 7200,

    [switch]$PreviewOnly,

    # One-time setup: restrict the dedicated script folder, then exit.
    [switch]$RepairPermissions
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

function Get-UpdateSid {
    param([string]$Value)
    return New-Object System.Security.Principal.SecurityIdentifier -ArgumentList $Value
}

function Test-UpdateOwner {
    param($Acl)
    $owner = $Acl.GetOwner([System.Security.Principal.SecurityIdentifier])
    return @('S-1-5-18', 'S-1-5-32-544') -contains $owner.Value
}

function Test-UpdateAcl {
    param($Acl)

    $systemSid = Get-UpdateSid -Value 'S-1-5-18'
    $adminSid = Get-UpdateSid -Value 'S-1-5-32-544'
    $systemFullControl = $false
    $adminFullControl = $false
    foreach ($rule in @($Acl.Access)) {
        if ([string]$rule.AccessControlType -ne 'Allow') {
            return $false
        }
        $sid = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier])
        $fullControl = ([string]$rule.FileSystemRights -eq 'FullControl')
        if ($sid.Value -eq $systemSid.Value) {
            $systemFullControl = $systemFullControl -or $fullControl
        }
        elseif ($sid.Value -eq $adminSid.Value) {
            $adminFullControl = $adminFullControl -or $fullControl
        }
        else {
            return $false
        }
    }
    return $systemFullControl -and $adminFullControl
}

function Get-UpdateNormalizedPath {
    param([string]$Path)

    $normalized = $Path.Trim().Replace('/', '\')
    if ($normalized.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) {
        $normalized = '\\' + $normalized.Substring(8)
    }
    elseif ($normalized.StartsWith('\\?\', [StringComparison]::OrdinalIgnoreCase)) {
        $normalized = $normalized.Substring(4)
    }
    $isAbsolute = $normalized -match '^(?:[A-Za-z]:|\\\\)' -and $normalized -notmatch '(?:^|\\)\.{1,2}(?:\\|$)'
    if (-not $isAbsolute -and $env:OS -eq 'Windows_NT') {
        # Resolves relative paths and '..' segments against the PowerShell location.
        $normalized = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($normalized)
    }
    return $normalized.TrimEnd('\')
}

function Get-UpdateSharedLocationReason {
    param([string]$Path)

    foreach ($name in @('SystemRoot', 'ProgramFiles', 'ProgramData', 'PUBLIC')) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
            throw "Umgebungsvariable $name fehlt; der Pfad kann nicht sicher geprueft werden."
        }
    }

    $normalized = Get-UpdateNormalizedPath -Path $Path
    if ($normalized -notmatch '^[A-Za-z]:\\[^\\]' -and $normalized -notmatch '^\\\\[^\\]+\\[^\\]+\\[^\\]') {
        return 'Laufwerks- oder Freigabewurzel'
    }
    foreach ($exact in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramData)) {
        if (-not [string]::IsNullOrWhiteSpace($exact) -and $normalized -eq $exact.TrimEnd('\')) {
            return 'gemeinsam genutzter Systemordner'
        }
    }
    $trees = @($env:SystemRoot)
    $public = $env:PUBLIC.TrimEnd('\')
    $trees += $public.Substring(0, [Math]::Max(0, $public.LastIndexOf('\')))
    foreach ($tree in $trees) {
        if ([string]::IsNullOrWhiteSpace($tree)) {
            continue
        }
        $treeRoot = $tree.TrimEnd('\')
        if ($normalized -eq $treeRoot -or $normalized.StartsWith($treeRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
            return "Ordner unterhalb von $treeRoot"
        }
    }
    return ''
}

function Get-UpdateUntrustedWriter {
    # Lists owners and identities other than SYSTEM, Administrators and
    # TrustedInstaller that could change the object. Read access is accepted.
    param($Acl)

    $trustedSids = @(
        'S-1-5-18'
        'S-1-5-32-544'
        'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    )
    # WriteData, AppendData, DeleteSubdirectoriesAndFiles, Delete,
    # ChangePermissions, TakeOwnership, GENERIC_ALL, GENERIC_WRITE
    $writeMask = 0x500D0046

    $owner = $Acl.GetOwner([System.Security.Principal.SecurityIdentifier])
    if ($trustedSids -notcontains $owner.Value) {
        "Besitzer $($owner.Value)"
    }
    foreach ($rule in @($Acl.Access)) {
        if ([string]$rule.AccessControlType -ne 'Allow') {
            continue
        }
        $sid = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier])
        # CREATOR OWNER (S-1-3-0) is only a template for new child objects.
        if ($trustedSids -contains $sid.Value -or $sid.Value -eq 'S-1-3-0') {
            continue
        }
        $rights = [int][System.Security.AccessControl.FileSystemRights]$rule.FileSystemRights
        if (($rights -band $writeMask) -ne 0) {
            "Schreibrecht $($sid.Value)"
        }
    }
}

function Protect-UpdatePath {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$Path,
        [switch]$RequireTrustedOwner
    )

    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $ownerTrusted = Test-UpdateOwner -Acl $acl
    if ($RequireTrustedOwner -and -not $ownerTrusted) {
        throw "Besitzer von '$Path' ist nicht SYSTEM oder Administratoren. Zugriff aus Sicherheitsgruenden verweigert."
    }
    $aclTrusted = Test-UpdateAcl -Acl $acl
    if ($ownerTrusted -and $aclTrusted) {
        return $true
    }
    $sharedReason = Get-UpdateSharedLocationReason -Path $Path
    if ($sharedReason -ne '') {
        throw "Rechte von '$Path' werden nicht veraendert: $sharedReason."
    }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Rechte von '$Path' werden nicht veraendert: Reparse Points sind nicht zulaessig."
    }
    if (-not $PSCmdlet.ShouldProcess($Path, 'Besitzer und ACL auf SYSTEM/Administratoren beschraenken')) {
        throw "Pfad '$Path' ist nicht ausreichend abgesichert; im WhatIf-Modus wird nichts geaendert."
    }

    $acl.SetAccessRuleProtection($true, $false)
    foreach ($rule in @($acl.Access)) {
        [void]$acl.RemoveAccessRule($rule)
    }
    $systemSid = Get-UpdateSid -Value 'S-1-5-18'
    $adminSid = Get-UpdateSid -Value 'S-1-5-32-544'
    $inheritance = [System.Security.AccessControl.InheritanceFlags]::None
    if (Test-Path -LiteralPath $Path -PathType Container) {
        $inheritance = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
    }
    $rights = [System.Security.AccessControl.FileSystemRights]::FullControl
    $propagation = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow
    foreach ($sid in @($systemSid, $adminSid)) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule -ArgumentList $sid, $rights, $inheritance, $propagation, $allow
        [void]$acl.AddAccessRule($rule)
    }
    $acl.SetOwner($adminSid)
    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    return $true
}

function Initialize-UpdateSecurity {
    # Script and log folders are only checked. Permissions are replaced solely on
    # files and folders that belong to this tool (mail credentials, state).
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$ScriptPath,
        [string]$StateDirectory,
        [string]$LogDirectory = ''
    )

    $scriptDirectory = Split-Path -Path $ScriptPath -Parent
    foreach ($path in @($scriptDirectory, $ScriptPath)) {
        $writers = @(Get-UpdateUntrustedWriter -Acl (Get-Acl -LiteralPath $path -ErrorAction Stop))
        if ($writers.Count -eq 0) {
            continue
        }
        $message = "'$path' ist fuer nicht vertrauenswuerdige Konten aenderbar ($($writers -join ', ')). Skript in einen eigenen Ordner legen und einmalig mit -RepairPermissions starten."
        if (-not $WhatIfPreference) {
            throw $message
        }
        Write-Log -Level Warning -Message "WhatIf: $message"
    }

    if (-not [string]::IsNullOrWhiteSpace($LogDirectory) -and $LogDirectory -ne $scriptDirectory -and (Test-Path -LiteralPath $LogDirectory)) {
        $writers = @(Get-UpdateUntrustedWriter -Acl (Get-Acl -LiteralPath $LogDirectory -ErrorAction Stop))
        if ($writers.Count -gt 0) {
            Write-Log -Level Warning -Message "Log-Verzeichnis '$LogDirectory' ist fuer weitere Konten aenderbar ($($writers -join ', ')). Rechte werden nicht veraendert."
        }
    }

    foreach ($fileName in @('mail_aes.key', 'mail_password.enc')) {
        $path = Join-Path $scriptDirectory $fileName
        if (-not (Test-Path -LiteralPath $path)) {
            continue
        }
        if ($WhatIfPreference) {
            if (-not (Test-UpdateAcl -Acl (Get-Acl -LiteralPath $path -ErrorAction Stop))) {
                Write-Log -Level Warning -Message "WhatIf: Rechte von '$path' wuerden auf SYSTEM/Administratoren beschraenkt."
            }
            continue
        }
        Protect-UpdatePath -Path $path | Out-Null
    }

    $sharedReason = Get-UpdateSharedLocationReason -Path $StateDirectory
    if ($sharedReason -ne '') {
        throw "State-Verzeichnis '$StateDirectory' ist nicht zulaessig: $sharedReason."
    }
    if (-not (Test-Path -LiteralPath $StateDirectory)) {
        if (-not $PSCmdlet.ShouldProcess($StateDirectory, 'State-Verzeichnis anlegen')) {
            return $false
        }
        New-Item -ItemType Directory -Path $StateDirectory -Force -ErrorAction Stop | Out-Null
    }

    $statePaths = @($StateDirectory)
    $stateFile = Join-Path $StateDirectory 'state.json'
    if (Test-Path -LiteralPath $stateFile) {
        $statePaths += $stateFile
    }
    foreach ($path in $statePaths) {
        $acl = Get-Acl -LiteralPath $path -ErrorAction Stop
        if ((Test-UpdateOwner -Acl $acl) -and (Test-UpdateAcl -Acl $acl)) {
            continue
        }
        if ($WhatIfPreference) {
            if (-not (Test-UpdateOwner -Acl $acl)) {
                throw "Besitzer von '$path' ist nicht SYSTEM oder Administratoren. Zugriff aus Sicherheitsgruenden verweigert."
            }
            Write-Log -Level Warning -Message "WhatIf: Rechte von '$path' wuerden auf SYSTEM/Administratoren beschraenkt."
            continue
        }
        if ($path -eq $StateDirectory) {
            $foreignItems = @(Get-ChildItem -LiteralPath $StateDirectory -Force -ErrorAction Stop |
                Where-Object { $_.Name -notmatch '^state(?:_[0-9a-f]{32}\.tmp|\.json)$' })
            if ($foreignItems.Count -gt 0) {
                throw "State-Verzeichnis '$StateDirectory' enthaelt fremde Dateien. Rechte werden nicht veraendert; bitte einen eigenen Ordner verwenden."
            }
        }
        Protect-UpdatePath -Path $path -RequireTrustedOwner | Out-Null
    }
    return $true
}

function Repair-UpdatePermission {
    # Explicit one-time setup (-RepairPermissions) for a dedicated script folder.
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$ScriptPath)

    $scriptDirectory = Split-Path -Path $ScriptPath -Parent
    $sharedReason = Get-UpdateSharedLocationReason -Path $scriptDirectory
    if ($sharedReason -ne '') {
        throw "Rechte von '$scriptDirectory' werden nicht veraendert: $sharedReason. Skript in einen eigenen Ordner verschieben, z. B. C:\Scripts."
    }
    if (-not $PSCmdlet.ShouldProcess($scriptDirectory, 'Zugriff auf SYSTEM/Administratoren beschraenken')) {
        Write-Log -Message "WhatIf: Rechte von '$scriptDirectory' wurden NICHT veraendert."
        return
    }

    $paths = @($scriptDirectory, $ScriptPath)
    foreach ($fileName in @('mail_aes.key', 'mail_password.enc')) {
        $path = Join-Path $scriptDirectory $fileName
        if (Test-Path -LiteralPath $path) {
            $paths += $path
        }
    }
    foreach ($path in $paths) {
        Protect-UpdatePath -Path $path | Out-Null
        Write-Log -Message "Zugriff auf SYSTEM/Administratoren beschraenkt: $path"
    }
}

function Test-Admin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-RebootPending {
    foreach ($path in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\PackagesPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    )) {
        try {
            if (Test-Path -LiteralPath $path -ErrorAction SilentlyContinue) {
                Write-Log "Reboot Pending: $path gefunden." 'VERBOSE'
                return $true
            }
        }
        catch {
            Write-Log "Registry-Pruefung nicht moeglich: $_" 'VERBOSE'
        }
    }

    try {
        $val = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name 'PendingFileRenameOperations' -ErrorAction SilentlyContinue
        if ($val -and $val.PendingFileRenameOperations) {
            Write-Log 'PendingFileRenameOperations gefunden; allein wird kein automatischer Neustart ausgefuehrt.' 'WARN'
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
    $categoryIds = @()
    $categories = @()
    foreach ($category in @(Get-UpdatePropertyValue -InputObject $Update -Name 'Categories')) {
        $name = Get-UpdatePropertyValue -InputObject $category -Name 'Name'
        if ($null -eq $name -and $category -is [string]) {
            $name = $category
        }
        $id = Get-UpdatePropertyValue -InputObject $category -Name 'CategoryID'
        $normalizedName = [string]$name
        if (-not [string]::IsNullOrWhiteSpace($normalizedName)) {
            $normalizedName = $normalizedName.Trim().ToLowerInvariant() -replace '\s+', ' '
            $categoryNames += [string]$name
        }
        $normalizedId = [string]$id
        if (-not [string]::IsNullOrWhiteSpace($normalizedId)) {
            $normalizedId = $normalizedId.Trim().ToUpperInvariant()
            $categoryIds += $normalizedId
        }
        if (-not [string]::IsNullOrWhiteSpace($normalizedName) -or -not [string]::IsNullOrWhiteSpace($normalizedId)) {
            $categories += [pscustomobject]@{
                Name = [string]$name
                NormalizedName = $normalizedName
                Id = $normalizedId
            }
        }
    }

    $isBeta = $false
    $betaValue = Get-UpdatePropertyValue -InputObject $Update -Name 'IsBeta'
    if ($null -ne $betaValue) {
        $isBeta = [bool]$betaValue
    }

    $previewPattern = '(?i)\b(?:preview\w*|vorabversion\w*|vorschau\w*|insider\s+preview)\b'
    $driverPattern = '(?i)\b(?:driver|treiber)\w*\b'
    $featurePattern = '(?i)\b(?:feature\s+update|feature\s+upgrade|feature\s+pack|funktionsupdate\w*|upgrade\w*)\b'
    $microsoftProductPattern = '^(?:microsoft(?:\s|$)|windows(?:\s|$)|office(?:\s|$)|sql\s+server(?:\s|$)|exchange(?:\s+server|\s+online)?(?:\s|$)|sharepoint(?:\s|$)|visual\s+studio(?:\s|$)|\.net(?:\s|$)|azure(?:\s|$)|dynamics(?:\s|$)|skype\s+for\s+business(?:\s|$)|onedrive(?:\s|$)|edge(?:\s|$))'
    $qualityPattern = '(?i)(servicing[ -]stack|wartungs[ -]?stack|cumulative\s+update|kumulatives\s+update|quality\s+update|qualit(?:\u00e4|ae)tsupdate|monthly\s+quality|monthly\s+rollup|update\s+rollup|security\s+only\s+update|security\s+monthly|\.NET\s+Framework\b|\.NET\s+(?:Core|Desktop\s+Runtime|Runtime)\b|\.NET\s*\d|security\s+update|sicherheitsupdate|critical\s+update|kritisches\s+update)'

    $securityCategoryIds = @('0FA1201D-4330-4FA8-8AE9-B877473B6441', 'E6CF1350-C01B-414D-A61F-263D14D133B4')
    $securityCategoryNames = @('security updates', 'security update', 'sicherheitsupdates', 'sicherheitsupdate', 'critical updates', 'critical update', 'kritische updates', 'kritische update', 'kritisches update')
    $generalCategoryIds = @('CD5FFD1E-E932-4E3A-BF74-18BF0B1BBD83')
    $generalCategoryNames = @('updates', 'update', 'wichtige updates', 'wichtiges update')
    $rollupCategoryIds = @('28BC880E-0592-4CBF-8F95-C79B17911D5F')
    $rollupCategoryNames = @('update rollups', 'update rollup', 'updaterollups', 'updaterollup', 'update-rollups', 'update-rollup')
    $driverCategoryIds = @('EBFC1FC5-71A4-4F7B-9ACA-3B9A503104A0')
    $driverCategoryNames = @('drivers', 'driver', 'treiber')
    $previewCategoryNames = @('preview', 'previews', 'vorabversion', 'vorschau', 'insider preview')
    $featureCategoryIds = @('B54E7D24-7ADD-428F-8B75-90A396FA584F')
    $featureCategoryNames = @('upgrades', 'upgrade', 'feature packs', 'feature pack', 'featurepacks', 'featurepack', 'feature updates', 'feature update', 'funktionsupdates', 'funktionsupdate')

    $securityCategory = @($categories | Where-Object {
        $securityCategoryIds -contains $_.Id -or $securityCategoryNames -contains $_.NormalizedName
    } | Select-Object -First 1)
    $generalCategory = @($categories | Where-Object {
        $generalCategoryIds -contains $_.Id -or $generalCategoryNames -contains $_.NormalizedName
    } | Select-Object -First 1)
    $rollupCategory = @($categories | Where-Object {
        $rollupCategoryIds -contains $_.Id -or $rollupCategoryNames -contains $_.NormalizedName
    } | Select-Object -First 1)
    $driverCategory = @($categories | Where-Object {
        $driverCategoryIds -contains $_.Id -or $driverCategoryNames -contains $_.NormalizedName
    } | Select-Object -First 1)
    $previewCategory = @($categories | Where-Object {
        $previewCategoryNames -contains $_.NormalizedName
    } | Select-Object -First 1)
    $featureCategory = @($categories | Where-Object {
        $featureCategoryIds -contains $_.Id -or $featureCategoryNames -contains $_.NormalizedName
    } | Select-Object -First 1)
    $microsoftProduct = @($categories | Where-Object {
        $_.NormalizedName -match $microsoftProductPattern
    } | Select-Object -First 1)
    $microsoftUpdate = $microsoftProduct.Count -gt 0

    $isAllowed = $false
    $reason = ''
    if ([string]::IsNullOrWhiteSpace($title)) {
        $reason = 'Denied: the update title is missing.'
    }
    elseif ($isBeta -or $previewCategory.Count -gt 0 -or $title -match $previewPattern) {
        $reason = 'Denied: preview updates are excluded.'
    }
    elseif ($driverCategory.Count -gt 0) {
        $reason = 'Denied: the Drivers classification is excluded.'
    }
    elseif ($featureCategory.Count -gt 0 -or $title -match $featurePattern) {
        $reason = 'Denied: feature upgrades and feature packs are excluded.'
    }
    elseif ($securityCategory.Count -gt 0) {
        $isAllowed = $true
        $reason = 'Allowed by security/critical classification.'
    }
    elseif ($title -match $driverPattern) {
        $reason = 'Denied: drivers are excluded.'
    }
    elseif ($microsoftUpdate) {
        $isAllowed = $true
        $reason = "Allowed: Microsoft product category '$($microsoftProduct[0].Name)'."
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
        $categoryText = if ($categoryNames.Count -gt 0) { $categoryNames -join ', ' } elseif ($categoryIds.Count -gt 0) { $categoryIds -join ', ' } else { '(none)' }
        $reason = "Denied: no allowlisted category was found ($categoryText)"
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
        CategoryIds = [string[]]$categoryIds
        IsBeta = $isBeta
        IsAllowed = $isAllowed
        Reason = $reason
    }
}

function Write-UpdatePolicyDecision {
    param($Decision)

    $categoryText = if (@($Decision.CategoryNames).Count -gt 0) { @($Decision.CategoryNames) -join ', ' } elseif (@($Decision.CategoryIds).Count -gt 0) { @($Decision.CategoryIds) -join ', ' } else { '(none)' }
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

    if (@('Initial', 'Updates', 'RebootPending', 'Cleanup', 'UpdateTimeout') -notcontains [string]$State.Phase) {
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
        Protect-UpdatePath -Path $script:StateFile -WhatIf:$WhatIfPreference | Out-Null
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
        RetryUpdateIds = @()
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
    param([string]$Message, [int]$ExitCode = 1)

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
    return $ExitCode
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
        UpdateFilterString = $UpdateFilterString
        UpdateTimeoutSeconds = $UpdateTimeoutSeconds
    }
    $taskReady = Add-ResumeTask -TaskName $ResumeTaskName -ScriptPath $scriptPath -Parameters $resumeParameters
    if (-not $taskReady) {
        throw 'Resume-Task wurde nicht angelegt.'
    }
}

function ConvertTo-HResultText {
    param([object]$HResult)

    if ($null -eq $HResult) {
        return 'n/a'
    }
    return '0x{0:X8}' -f [int]$HResult
}

function Get-WuaResultCodeName {
    param([object]$ResultCode)

    if ($null -eq $ResultCode) {
        return 'n/a'
    }

    switch ([int]$ResultCode) {
        0 { return 'NotStarted' }
        1 { return 'InProgress' }
        2 { return 'Succeeded' }
        3 { return 'SucceededWithErrors' }
        4 { return 'Failed' }
        5 { return 'Aborted' }
        default { return "Unknown ($ResultCode)" }
    }
}

function Get-WuaSingleResultClassification {
    param(
        [object]$HResult,
        [object]$ResultCode
    )

    if ($null -eq $HResult -or $null -eq $ResultCode) {
        return 'Unknown'
    }
    if ([int]$HResult -lt 0) {
        return 'Failed'
    }
    if ([int]$HResult -eq 0x00242015) {
        return 'InProgress'
    }
    if ([int]$HResult -eq 0x00240003 -and [int]$ResultCode -eq 2) {
        return 'Warning'
    }
    if ([int]$HResult -eq 0x00240004 -and [int]$ResultCode -eq 2) {
        return 'Unknown'
    }

    switch ([int]$ResultCode) {
        0 { return 'Unknown' }
        1 { return 'InProgress' }
        2 { return 'Succeeded' }
        3 { return 'Warning' }
        4 { return 'Failed' }
        5 { return 'Aborted' }
        default { return 'Unknown' }
    }
}

function Get-WuaOperationOutcome {
    param(
        [object]$HResult,
        [object]$ResultCode,
        [object[]]$UpdateResults = @(),
        [string]$ResultCodeProperty = 'InstallResultCode',
        [string]$HResultProperty = 'InstallHResult'
    )

    $overallClassification = Get-WuaSingleResultClassification -HResult $HResult -ResultCode $ResultCode
    $succeededCount = 0
    $failedCount = 0
    $abortedCount = 0
    $warningCount = 0
    $unknownCount = 0
    $inProgressCount = 0
    $updateClassifications = @()

    foreach ($update in @($UpdateResults)) {
        $updateHResult = $null
        $updateResultCode = $null
        if ($null -ne $update) {
            if ($null -ne $update.PSObject.Properties[$HResultProperty]) {
                $updateHResult = $update.$HResultProperty
            }
            if ($null -ne $update.PSObject.Properties[$ResultCodeProperty]) {
                $updateResultCode = $update.$ResultCodeProperty
            }
        }

        $classification = Get-WuaSingleResultClassification -HResult $updateHResult -ResultCode $updateResultCode
        $updateClassifications += $classification
        switch ($classification) {
            'Succeeded' { $succeededCount++ }
            'Failed' { $failedCount++ }
            'Aborted' { $abortedCount++ }
            'Warning' { $warningCount++ }
            'InProgress' { $inProgressCount++ }
            default { $unknownCount++ }
        }
    }

    $classifications = @($overallClassification) + $updateClassifications
    if ($classifications -contains 'InProgress') {
        $outcome = 'InProgress'
        $exitCode = 4
    }
    elseif ($classifications -contains 'Failed' -or $classifications -contains 'Aborted') {
        $exitCode = 1
        if ($succeededCount -gt 0) {
            $outcome = 'PartialSuccess'
        }
        elseif ($overallClassification -eq 'Aborted' -or ($abortedCount -gt 0 -and $failedCount -eq 0)) {
            $outcome = 'Aborted'
        }
        else {
            $outcome = 'Failed'
        }
    }
    elseif ($classifications -contains 'Warning' -or $classifications -contains 'Unknown') {
        $exitCode = 3
        if ($succeededCount -gt 0) {
            $outcome = 'PartialSuccess'
        }
        else {
            $outcome = 'Unknown'
        }
    }
    else {
        $outcome = 'Succeeded'
        $exitCode = 0
    }

    $reason = "Overall=$overallClassification; Updates: Succeeded=$succeededCount, Failed=$failedCount, Aborted=$abortedCount, Warning=$warningCount, Unknown=$unknownCount, InProgress=$inProgressCount"
    return [pscustomobject]@{
        Outcome = $outcome
        ExitCode = $exitCode
        Reason = $reason
        OverallClassification = $overallClassification
        SucceededCount = $succeededCount
        FailedCount = $failedCount
        AbortedCount = $abortedCount
        WarningCount = $warningCount
        UnknownCount = $unknownCount
        InProgressCount = $inProgressCount
    }
}

function Get-FailedUpdateIds {
    param($UpdateResult)

    $failedIds = @()
    if ($null -eq $UpdateResult) {
        return $failedIds
    }
    foreach ($update in @($UpdateResult.UpdateResults)) {
        if ($null -eq $update) {
            continue
        }
        $classification = Get-WuaSingleResultClassification -HResult $update.InstallHResult -ResultCode $update.InstallResultCode
        if (@('Failed', 'Aborted') -contains $classification -and -not [string]::IsNullOrWhiteSpace([string]$update.UpdateID)) {
            $failedIds += [string]$update.UpdateID
        }
    }
    return @($failedIds | Select-Object -Unique)
}

function Clear-WindowsUpdateCache {
    Write-Log 'Fehlerbehandlung: Windows-Update-Downloadcache (SoftwareDistribution\Download) wird geleert.' 'WARN'
    $cacheDirectory = Join-Path $env:windir 'SoftwareDistribution\Download'
    $stoppedServices = @()
    try {
        foreach ($serviceName in @('wuauserv', 'bits')) {
            $service = Get-Service -Name $serviceName -ErrorAction Stop
            if ($service.Status -ne 'Stopped') {
                Stop-Service -Name $serviceName -Force -ErrorAction Stop
                $stoppedServices += $serviceName
            }
        }
        if (Test-Path -LiteralPath $cacheDirectory) {
            Get-ChildItem -LiteralPath $cacheDirectory -Force | Remove-Item -Recurse -Force -ErrorAction Stop
        }
        Write-Log 'Downloadcache geleert; der Wiederholungsversuch laedt die Updates erneut herunter.' 'INFO'
    }
    catch {
        Write-Log ("Downloadcache konnte nicht vollstaendig geleert werden: $_") 'WARN'
    }
    finally {
        foreach ($serviceName in $stoppedServices) {
            try {
                Start-Service -Name $serviceName -ErrorAction Stop
            }
            catch {
                Write-Log ("Dienst ${serviceName} konnte nicht neu gestartet werden: $_") 'WARN'
            }
        }
    }
}

function New-WuaUpdateResult {
    param([bool]$PreviewOnly = $false)

    return [pscustomobject]@{
        Found = 0
        Allowed = 0
        Selected = 0
        SelectedUpdateIds = @()
        Downloaded = 0
        Installed = 0
        Failed = 0
        Aborted = 0
        Warning = 0
        Unknown = 0
        InProgress = 0
        Outcome = 'NotStarted'
        ExitCode = 3
        Message = ''
        RebootRequired = $false
        PreviewOnly = $PreviewOnly
        SearchHResult = $null
        SearchResultCode = $null
        SearchWarningCount = 0
        DownloadHResult = $null
        DownloadResultCode = $null
        InstallHResult = $null
        InstallResultCode = $null
        Decisions = @()
        UpdateResults = @()
    }
}

function Write-WuaUpdateResult {
    param($Result)

    $level = 'Info'
    if ([int]$Result.ExitCode -eq 3) {
        $level = 'Warning'
    }
    elseif ([int]$Result.ExitCode -ne 0) {
        $level = 'Error'
    }
    Write-Log -Level $level -Message "WUA outcome: $($Result.Outcome) (ExitCode=$($Result.ExitCode)). $($Result.Message)"

    foreach ($update in @($Result.UpdateResults)) {
        $classification = Get-WuaSingleResultClassification -HResult $update.DownloadHResult -ResultCode $update.DownloadResultCode
        if ($null -ne $update.InstallResultCode -or $null -ne $update.InstallHResult) {
            $classification = Get-WuaSingleResultClassification -HResult $update.InstallHResult -ResultCode $update.InstallResultCode
        }

        $updateLevel = 'Info'
        if (@('Warning', 'Unknown', 'InProgress') -contains $classification) {
            $updateLevel = 'Warning'
        }
        elseif (@('Failed', 'Aborted') -contains $classification) {
            $updateLevel = 'Error'
        }

        $kbText = (@($update.KbIds) -join ', ')
        $downloadCode = Get-WuaResultCodeName -ResultCode $update.DownloadResultCode
        $installCode = Get-WuaResultCodeName -ResultCode $update.InstallResultCode
        $downloadHResult = ConvertTo-HResultText -HResult $update.DownloadHResult
        $installHResult = ConvertTo-HResultText -HResult $update.InstallHResult
        Write-Log -Level $updateLevel -Message "Update: $($update.Title) [$($update.UpdateID)] KB=$kbText Download=$downloadCode ($downloadHResult) Install=$installCode ($installHResult) RebootRequired=$($update.RebootRequired) Error=$($update.Error)"
    }

    if ([bool]$Result.RebootRequired) {
        Write-Log -Level Warning -Message 'WUA meldet: Neustart erforderlich.'
    }
}

function Invoke-WuaUpdateJob {
    param(
        [string]$Filter,
        [int]$TimeoutSeconds,
        [switch]$PreviewOnly,
        [switch]$DownloadOnly,
        [string[]]$RequiredUpdateIds = @(),
        [switch]$SkipDownload
    )

    $mode = if ($PreviewOnly) { 'Preview' } elseif ($DownloadOnly) { 'Download' } else { 'Install' }
    Write-Log -Level Info -Message "Windows Update: $mode search with filter '$Filter' (Timeout: ${TimeoutSeconds}s) ..."
    $policyInitialization = [scriptblock]::Create(@(
        'function Get-UpdatePropertyValue {'
        ${function:Get-UpdatePropertyValue}.ToString()
        '}'
        'function Get-UpdatePolicyDecision {'
        ${function:Get-UpdatePolicyDecision}.ToString()
        '}'
        'function Get-WuaSingleResultClassification {'
        ${function:Get-WuaSingleResultClassification}.ToString()
        '}'
        'function Get-WuaOperationOutcome {'
        ${function:Get-WuaOperationOutcome}.ToString()
        '}'
        'function New-WuaUpdateResult {'
        ${function:New-WuaUpdateResult}.ToString()
        '}'
    ) -join [Environment]::NewLine)
    $jobArguments = @($Filter, [bool]$PreviewOnly, [bool]$DownloadOnly, ($RequiredUpdateIds -join ','), [bool]$SkipDownload, $policyInitialization.ToString())

    $jobClock = [System.Diagnostics.Stopwatch]::StartNew()
    $job = Start-Job -Name 'WindowsUpdateFull_WUA' -ScriptBlock {
        param($Filter, [bool]$PreviewOnly, [bool]$DownloadOnly, [string]$RequiredUpdateIdsText, [bool]$SkipDownload, [string]$PolicyInitializationText)
        . ([scriptblock]::Create($PolicyInitializationText))
        $requiredUpdateIds = @($RequiredUpdateIdsText -split ',' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $ErrorActionPreference = 'Stop'
        $progressPreference = 'SilentlyContinue'

        $session = $null
        $searcher = $null
        $downloader = $null
        $installer = $null
        $selectedUpdates = $null
        $downloadResult = $null
        $installResult = $null
        try {
            $result = New-WuaUpdateResult -PreviewOnly $PreviewOnly
            $session = New-Object -ComObject 'Microsoft.Update.Session'
            $searcher = $session.CreateUpdateSearcher()
            $searcher.Online = $true
            $searchResult = $searcher.Search($Filter)
            $result.SearchHResult = 0
            $result.SearchResultCode = $searchResult.ResultCode
            $searchWarnings = $searchResult.Warnings
            $result.SearchWarningCount = if ($null -eq $searchWarnings) { 0 } else { [int]$searchWarnings.Count }
            $result.Found = [int]$searchResult.Updates.Count

            $searchOutcome = Get-WuaOperationOutcome -HResult $result.SearchHResult -ResultCode $result.SearchResultCode -UpdateResults @()
            $searchOutcomeName = $searchOutcome.Outcome
            $searchExitCode = $searchOutcome.ExitCode
            if ($searchExitCode -eq 0 -and $result.SearchWarningCount -gt 0) {
                $searchOutcomeName = 'Unknown'
                $searchExitCode = 3
            }
            if ($searchExitCode -ne 0) {
                $result.Outcome = $searchOutcomeName
                $result.ExitCode = $searchExitCode
                $result.Message = "Search: $($searchOutcome.Reason); Warnings=$($result.SearchWarningCount)"
                return $result
            }

            $selectedMetadata = @()
            if (-not $PreviewOnly -and $result.Found -gt 0) {
                $selectedUpdates = New-Object -ComObject 'Microsoft.Update.UpdateColl'
            }

            foreach ($update in $searchResult.Updates) {
                $decision = Get-UpdatePolicyDecision -Update $update
                $result.Decisions += $decision
                if (-not $PreviewOnly -and $decision.IsAllowed -and
                    ($requiredUpdateIds.Count -eq 0 -or $requiredUpdateIds -contains $decision.UpdateID)) {
                    $selectedUpdates.Add($update) | Out-Null
                    $selectedMetadata += $decision
                }
            }

            $result.Allowed = @($result.Decisions | Where-Object { $_.IsAllowed }).Count
            $result.Selected = @($selectedMetadata).Count
            $result.SelectedUpdateIds = @($selectedMetadata | ForEach-Object { $_.UpdateID })
            if ($requiredUpdateIds.Count -gt 0) {
                $selectedIds = @($result.SelectedUpdateIds)
                $missingUpdateIds = @($requiredUpdateIds | Where-Object { $selectedIds -notcontains $_ })
                if ($missingUpdateIds.Count -gt 0) {
                    $result.Outcome = 'Unknown'
                    $result.ExitCode = 3
                    $result.Message = "Install: previously downloaded updates are no longer available: $($missingUpdateIds -join ', ')"
                    return $result
                }
            }
            if ($PreviewOnly -or $result.Selected -eq 0) {
                $result.Outcome = 'Succeeded'
                $result.ExitCode = 0
                return $result
            }

            foreach ($update in $selectedUpdates) {
                if (-not $update.EulaAccepted) {
                    $update.AcceptEula()
                }
            }

            if (-not $SkipDownload) {
                $downloader = $session.CreateUpdateDownloader()
                $downloader.Updates = $selectedUpdates
                $downloadResult = $downloader.Download()
                $result.DownloadHResult = $downloadResult.HResult
                $result.DownloadResultCode = $downloadResult.ResultCode
            }
            else {
                $result.DownloadHResult = 0
                $result.DownloadResultCode = 2
            }

            for ($i = 0; $i -lt $result.Selected; $i++) {
                $metadata = $selectedMetadata[$i]
                $entry = [pscustomobject]@{
                    Title = [string]$metadata.Title
                    UpdateID = [string]$metadata.UpdateID
                    RevisionNumber = [int]$metadata.RevisionNumber
                    KbIds = [string[]]@($metadata.KbIds)
                    DownloadHResult = $null
                    DownloadResultCode = $null
                    InstallHResult = $null
                    InstallResultCode = $null
                    RebootRequired = $false
                    Error = ''
                }
                if ($SkipDownload) {
                    $entry.DownloadHResult = 0
                    $entry.DownloadResultCode = 2
                }
                $updateDownloadResult = $null
                try {
                    if (-not $SkipDownload) {
                        $updateDownloadResult = $downloadResult.GetUpdateResult($i)
                        $entry.DownloadHResult = $updateDownloadResult.HResult
                        $entry.DownloadResultCode = $updateDownloadResult.ResultCode
                    }
                }
                catch {
                    $entry.Error = [string]$_
                }
                finally {
                    if ($null -ne $updateDownloadResult) {
                        try {
                            [System.Runtime.InteropServices.Marshal]::ReleaseComObject($updateDownloadResult) | Out-Null
                        }
                        catch { }
                    }
                }
                $result.UpdateResults += $entry
            }

            $downloadOutcome = Get-WuaOperationOutcome -HResult $result.DownloadHResult -ResultCode $result.DownloadResultCode -UpdateResults $result.UpdateResults -ResultCodeProperty 'DownloadResultCode' -HResultProperty 'DownloadHResult'
            $result.Downloaded = $downloadOutcome.SucceededCount
            $result.Failed = $downloadOutcome.FailedCount
            $result.Aborted = $downloadOutcome.AbortedCount
            $result.Warning = $downloadOutcome.WarningCount
            $result.Unknown = $downloadOutcome.UnknownCount
            $result.InProgress = $downloadOutcome.InProgressCount
            if ($downloadOutcome.ExitCode -ne 0) {
                $result.Outcome = $downloadOutcome.Outcome
                $result.ExitCode = $downloadOutcome.ExitCode
                $result.Message = "Download: $($downloadOutcome.Reason)"
                return $result
            }
            if ($DownloadOnly) {
                $result.Outcome = 'Succeeded'
                $result.ExitCode = 0
                $result.Message = "Download: $($downloadOutcome.Reason)"
                return $result
            }

            $installer = $session.CreateUpdateInstaller()
            $installer.Updates = $selectedUpdates
            $installResult = $installer.Install()
            $result.InstallHResult = $installResult.HResult
            $result.InstallResultCode = $installResult.ResultCode
            $result.RebootRequired = [bool]$installResult.RebootRequired

            for ($i = 0; $i -lt $result.Selected; $i++) {
                $entry = $result.UpdateResults[$i]
                $updateInstallResult = $null
                try {
                    $updateInstallResult = $installResult.GetUpdateResult($i)
                    $entry.InstallHResult = $updateInstallResult.HResult
                    $entry.InstallResultCode = $updateInstallResult.ResultCode
                    $entry.RebootRequired = [bool]$updateInstallResult.RebootRequired
                    if ($entry.RebootRequired) {
                        $result.RebootRequired = $true
                    }
                }
                catch {
                    if (-not [string]::IsNullOrWhiteSpace($entry.Error)) {
                        $entry.Error += '; '
                    }
                    $entry.Error += [string]$_
                }
                finally {
                    if ($null -ne $updateInstallResult) {
                        try {
                            [System.Runtime.InteropServices.Marshal]::ReleaseComObject($updateInstallResult) | Out-Null
                        }
                        catch { }
                    }
                }
            }

            $installOutcome = Get-WuaOperationOutcome -HResult $result.InstallHResult -ResultCode $result.InstallResultCode -UpdateResults $result.UpdateResults -ResultCodeProperty 'InstallResultCode' -HResultProperty 'InstallHResult'
            $result.Outcome = $installOutcome.Outcome
            $result.ExitCode = $installOutcome.ExitCode
            $result.Message = "Installation: $($installOutcome.Reason)"
            $result.Installed = $installOutcome.SucceededCount
            $result.Failed = $installOutcome.FailedCount
            $result.Aborted = $installOutcome.AbortedCount
            $result.Warning = $installOutcome.WarningCount
            $result.Unknown = $installOutcome.UnknownCount
            $result.InProgress = $installOutcome.InProgressCount
            return $result
        }
        finally {
            foreach ($com in @($installResult, $downloadResult, $installer, $downloader, $selectedUpdates, $searcher, $session)) {
                if ($null -ne $com) {
                    try {
                        [System.Runtime.InteropServices.Marshal]::ReleaseComObject($com) | Out-Null
                    }
                    catch { }
                }
            }
        }
    } -ArgumentList $jobArguments
    Write-Log -Level Verbose -Message ("WUA-Job {0}: Start-Job-Dauer={1:F3}s." -f $job.Id, $jobClock.Elapsed.TotalSeconds)
    $waitStartElapsed = $jobClock.Elapsed.TotalSeconds

    try {
        $done = Wait-Job -Job $job -Timeout $TimeoutSeconds
        $waitElapsed = $jobClock.Elapsed.TotalSeconds - $waitStartElapsed
        Write-Log -Level Verbose -Message ("WUA-Job {0}: Wait-Job-Dauer={1:F3}s; Done={2}; JobState={3}." -f $job.Id, $waitElapsed, [bool]$done, $job.State)
        if (-not $done) {
            Write-Log -Level Error -Message "Windows Update: Timeout nach ${TimeoutSeconds}s ueberschritten - Job wird abgebrochen."
            $timeoutResult = New-WuaUpdateResult -PreviewOnly $PreviewOnly
            $timeoutResult.Outcome = 'InProgress'
            $timeoutResult.ExitCode = 4
            $timeoutResult.Message = "Windows Update: Timeout nach ${TimeoutSeconds}s ueberschritten. Der Installationszustand ist unklar."
            return $timeoutResult
        }

        $result = Receive-Job -Job $job -ErrorAction Stop | Select-Object -Last 1
        if ($null -eq $result) {
            throw 'Windows Update: Job hat kein Ergebnis geliefert.'
        }
        return $result
    }
    catch {
        $waitElapsed = $jobClock.Elapsed.TotalSeconds - $waitStartElapsed
        Write-Log -Level Error -Message ("WUA-Job {0}: Wait/Receive nach {1:F3}s fehlgeschlagen: {2}" -f $job.Id, $waitElapsed, $_)
        throw
    }
    finally {
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-WindowsUpdate {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$Filter,
        [int]$TimeoutSeconds,
        [switch]$DownloadOnly,
        [string[]]$RequiredUpdateIds = @(),
        [switch]$SkipDownload
    )

    $operation = if ($DownloadOnly) { 'Allowlisted Updates suchen und herunterladen' } else { 'Heruntergeladene Updates suchen und installieren' }
    if (-not $PSCmdlet.ShouldProcess('Windows Update', "$operation (Filter: $Filter)")) {
        Write-Log -Level Info -Message 'WhatIf: Windows Update NICHT ausgefuehrt.'
        $whatIfResult = New-WuaUpdateResult
        $whatIfResult.Outcome = 'WhatIf'
        $whatIfResult.ExitCode = 0
        $whatIfResult.Message = 'WhatIf: keine Update-Aktionen ausgefuehrt.'
        return $whatIfResult
    }

    $updateResult = Invoke-WuaUpdateJob -Filter $Filter -TimeoutSeconds $TimeoutSeconds -DownloadOnly:$DownloadOnly -RequiredUpdateIds $RequiredUpdateIds -SkipDownload:$SkipDownload
    foreach ($decision in @($updateResult.Decisions)) {
        Write-UpdatePolicyDecision -Decision $decision
    }
    Write-WuaUpdateResult -Result $updateResult

    if (-not [bool]$updateResult.PreviewOnly -and (Test-RebootPending)) {
        $updateResult.RebootRequired = $true
        Write-Log -Level Warning -Message 'System meldet: Neustart ausstehend.'
    }

    if ($updateResult.ExitCode -eq 0) {
        if ($DownloadOnly -and [int]$updateResult.Selected -gt 0) {
            Write-Log -Level Info -Message "Windows Update: $($updateResult.Downloaded) von $($updateResult.Selected) allowlisted Updates heruntergeladen."
        }
        elseif ([int]$updateResult.Found -eq 0) {
            Write-Log -Level Info -Message 'Windows Update: 0 Updates gefunden.'
        }
        elseif ([int]$updateResult.Selected -eq 0) {
            Write-Log -Level Info -Message "Windows Update: $($updateResult.Found) Update(s) gefunden, keine allowlisted Installation erforderlich."
        }
        else {
            Write-Log -Level Info -Message "Windows Update: $($updateResult.Installed) allowlisted Update(s) von $($updateResult.Selected) installiert."
        }
    }

    return $updateResult
}

function Invoke-UpdatePreview {
    try {
        Write-Log -Level Info -Message 'Preview only: searching for updates without installing them.'
        $updateResult = Invoke-WuaUpdateJob -Filter $UpdateFilterString -TimeoutSeconds $UpdateTimeoutSeconds -PreviewOnly
        foreach ($decision in @($updateResult.Decisions)) {
            Write-UpdatePolicyDecision -Decision $decision
        }
        Write-WuaUpdateResult -Result $updateResult
        if ($updateResult.ExitCode -eq 0) {
            Write-Log -Level Info -Message ("Preview completed: {0} found, {1} allowlisted, {2} excluded. No updates, reboots, tasks, state, cleanup, adapters, or email were changed." -f $updateResult.Found, $updateResult.Allowed, ([int]$updateResult.Found - [int]$updateResult.Allowed))
            return 0
        }
        Write-Log -Level Error -Message "Update preview failed: $($updateResult.Outcome). $($updateResult.Message)"
        return [int]$updateResult.ExitCode
    }
    catch {
        Write-Log -Level Error -Message "Update preview failed: $_"
        return 1
    }
}

function Invoke-UpdateTimeout {
    param($UpdateResult)

    Write-Log "Windows Update ended with outcome '$($UpdateResult.Outcome)' (ExitCode=4). $($UpdateResult.Message)" 'ERROR'
    if ([bool]$UpdateResult.RebootRequired) {
        Write-Log 'Neustart erforderlich; wegen des unklaren WUA-Status erfolgt kein automatischer Neustart.' 'WARN'
    }

    $script:State.Phase = 'UpdateTimeout'
    $script:State.LastNote = 'WUA-Timeout oder unklarer Installationszustand; manueller Eingriff erforderlich'
    Write-UpdateState $script:State

    try {
        Remove-ResumeTask -TaskName $ResumeTaskName
    }
    catch {
        Write-Log ("Resume-Task konnte nicht entfernt werden: $_") 'WARN'
    }

    Write-Log 'WUA-Status unklar: kein automatischer Neustart und kein Cleanup. Die Zustandsdatei bleibt zur Diagnose erhalten.' 'ERROR'
    Send-LogByMail -LogFilePath $logFile -Subject (Get-ErrorSubject)
    return 4
}

function Invoke-Updates {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if (-not $PSCmdlet.ShouldProcess('Windows Update', 'Updates suchen, herunterladen und installieren')) {
        Write-Log 'WhatIf: Windows Update NICHT ausgefuehrt.'
        return 0
    }
    if ($null -eq $script:State) {
        return Invoke-Failure -Message 'Updates abgebrochen: Zustandsdatei fehlt.'
    }

    try {
        $retryUpdateIds = @()
        if ($null -ne $script:State.PSObject.Properties['RetryUpdateIds']) {
            $retryUpdateIds = @($script:State.RetryUpdateIds | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        }
        $isRetry = $retryUpdateIds.Count -gt 0
        if ($isRetry) {
            Write-Log "Wiederholungsversuch nach Neustart fuer $($retryUpdateIds.Count) zuvor fehlgeschlagene(s) Update(s)." 'WARN'
        }

        $deadline = (Get-Date).AddSeconds($UpdateTimeoutSeconds)
        $downloadResult = Invoke-WindowsUpdate -Filter $UpdateFilterString -TimeoutSeconds $UpdateTimeoutSeconds -DownloadOnly -RequiredUpdateIds $retryUpdateIds
        if ($downloadResult.ExitCode -ne 0) {
            if ([bool]$downloadResult.RebootRequired) {
                Write-Log 'Neustart erforderlich; wegen des Download-Fehlers erfolgt kein automatischer Neustart.' 'WARN'
            }
            $failureMessage = "Windows Update download ended with outcome '$($downloadResult.Outcome)' (ExitCode=$($downloadResult.ExitCode)). $($downloadResult.Message)"
            if ($isRetry) {
                $failureMessage = "Letzter Installationsversuch nach Neustart abgebrochen. $failureMessage"
            }
            return Invoke-Failure -Message $failureMessage -ExitCode ([int]$downloadResult.ExitCode)
        }

        $updateResult = $downloadResult
        $requiredUpdateIds = @($downloadResult.SelectedUpdateIds | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        if ($requiredUpdateIds.Count -gt 0) {
            $remainingSeconds = [int][Math]::Ceiling(($deadline - (Get-Date)).TotalSeconds)
            if ($remainingSeconds -le 0) {
                return Invoke-Failure -Message 'Windows Update time budget expired before installation. Task and state were reset for the next unattended run.' -ExitCode 4
            }
            $updateResult = Invoke-WindowsUpdate -Filter $UpdateFilterString -TimeoutSeconds $remainingSeconds -RequiredUpdateIds $requiredUpdateIds -SkipDownload
        }

        if ($updateResult.ExitCode -ne 0) {
            if ([int]$updateResult.ExitCode -eq 4) {
                return Invoke-UpdateTimeout -UpdateResult $updateResult
            }
            if ($isRetry) {
                $failureMessage = "Letzter Installationsversuch nach Neustart fehlgeschlagen: Windows Update ended with outcome '$($updateResult.Outcome)' (ExitCode=$($updateResult.ExitCode)). $($updateResult.Message)"
                return Invoke-Failure -Message $failureMessage -ExitCode ([int]$updateResult.ExitCode)
            }
            if ([int]$updateResult.ExitCode -eq 1) {
                $failedUpdateIds = @(Get-FailedUpdateIds -UpdateResult $updateResult)
                if ($failedUpdateIds.Count -gt 0) {
                    Write-Log "Update-Fehler bei $($failedUpdateIds.Count) Update(s): Downloadcache wird geleert, danach folgen ein Neustart und genau ein Wiederholungsversuch. Erst wenn auch dieser fehlschlaegt, gilt das Skript als fehlgeschlagen." 'WARN'
                    Clear-WindowsUpdateCache
                    $script:State.RetryUpdateIds = $failedUpdateIds
                    $script:State.Phase = 'RebootPending'
                    $script:State.LastNote = 'Update-Fehler: Neustart und ein Wiederholungsversuch fuer fehlgeschlagene Updates'
                    Write-UpdateState $script:State
                    Register-UpdateResume
                    if (-not (Invoke-HostRestart)) {
                        return Invoke-Failure -Message 'Neustart abgebrochen: Host-Neustart wurde nicht bestaetigt.'
                    }
                    return 0
                }
            }
            if ([bool]$updateResult.RebootRequired) {
                Write-Log 'Neustart erforderlich; wegen des Update-Fehlers erfolgt kein automatischer Neustart.' 'WARN'
            }
            $failureMessage = "Windows Update ended with outcome '$($updateResult.Outcome)' (ExitCode=$($updateResult.ExitCode)). $($updateResult.Message)"
            return Invoke-Failure -Message $failureMessage -ExitCode ([int]$updateResult.ExitCode)
        }

        if ($isRetry) {
            $script:State.RetryUpdateIds = @()
            Write-Log 'Wiederholungsversuch nach Neustart erfolgreich abgeschlossen.' 'INFO'
        }

        if ([bool]$updateResult.RebootRequired) {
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
        return Invoke-Failure -Message ("Error during update processing: $_")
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

        $script:State.Phase = 'Updates'
        $script:State.LastNote = 'Initialisierung abgeschlossen'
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

if ($RepairPermissions) {
    try {
        Repair-UpdatePermission -ScriptPath $scriptPath -WhatIf:$WhatIfPreference
        exit 0
    }
    catch {
        Write-Log "Rechte konnten nicht gesetzt werden: $_" 'ERROR'
        exit 2
    }
}

try {
    Initialize-UpdateSecurity -ScriptPath $scriptPath -StateDirectory $StateDirectory -LogDirectory $scriptDir -WhatIf:$WhatIfPreference | Out-Null
}
catch {
    Write-Log "Skript- oder State-Pfade sind nicht sicher ($_): Abschluss aus Sicherheitsgruenden." 'ERROR'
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
        'UpdateTimeout' {
            Write-Log 'UpdateTimeout: automatischer Lauf blockiert. WUA-Zustand und Zustandsdatei manuell pruefen.' 'ERROR'
            4
        }
    }
}
else {
    $exitCode = Invoke-Initial
}

exit $exitCode
