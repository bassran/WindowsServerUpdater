#Requires -Version 5.1
<#
.SYNOPSIS
    Installs allowlisted Microsoft updates on a Hyper-V host and performs host reboots.

.DESCRIPTION
    Workflow:
      1. Saves the list of running VMs and downloads selected updates while the VMs are still running.
      2. Creates the state file and boot scheduled task before the first VM shutdown.
      3. Shuts down all running VMs gracefully and in parallel (forced shutdown only with -AllowForceVmShutdown).
      4. Installs only the previously downloaded update IDs (Windows Update API, as a job with a timeout).
      5. After each reboot, checks whether additional reboots are pending (e.g., due to CBS/kernel).
         Only when no reboot is pending anymore are previously running VMs restarted. For VMs stopped
         by the script, connected virtual NICs are then disconnected and reconnected to their saved
         switches before the task and state are removed.
      6. If single updates fail clearly during installation (exit code 1), the script does not abort:
         the WUA download cache is cleared, the host reboots once, and exactly one retry of only the
         failed update IDs follows with the VMs kept stopped. Only if this last attempt fails too,
         the run is treated as failed and the VMs are restored.

    Logging:
      All actions (Info/Verbose/Warning/Error) are written to
      <ScriptFolder>\Logs\Update-HyperVHost-<Timestamp>.log
      and output to the console at the same time. -Verbose also outputs verbose lines
      to the console. Log files older than -LogRetentionDays
      (default: 14) days are cleaned up on every start.

    Email notification:
      With -SendEmail, a status email with the current log file attached is sent
      at the end of the entire run (success or error).
      SMTP credentials are read like in WindowsUpdateFull.ps1 from the files
      mail_aes.key and mail_password.enc in the script folder
      (created with Setup-MailPassword.ps1).

    Rollback / resume:
      - Abort at any time; the state file and boot task allow automatic
        continuation after a reboot.
      - Manual termination: start VMs manually, delete scheduled task 'HyperVHostUpdateResume'
        and the state file under %ProgramData%\HyperVHostUpdate.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 -WhatIf

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 `
        -SendEmail -SmtpServer 'smtp.example.com' -SmtpFrom 'sender@example.com' `
        -SmtpTo 'admin@example.com' -SmtpUser 'sender@example.com'

.NOTES
    Corrected version (review round 2):
      - WhatIf protection in the resume path: Invoke-Resume exits early with -WhatIf;
        Invoke-WindowsUpdate and Write-UpdateState are additionally protected by ShouldProcess
        (previously updates were installed despite -WhatIf).
      - Fixed VM list loss: if a state file exists from an aborted run (phase 'Init'),
        the saved VMs are merged with currently running VMs instead of overwriting
        the list with an empty running list.
      - Test-RebootPending additionally checks WindowsUpdate\Auto Update\RebootRequired,
        PendingFileRenameOperations, PackagesPending, and pending computer name changes.
      - Resume path: startup delay (-StartupDelaySeconds, default 60) after boot
        so that WUA and the network are ready.
      - Invoke-WindowsUpdate runs as a PowerShell job with a timeout (-UpdateTimeoutSeconds,
        default 7200) so that a hanging WUA service cannot block the script.
        COM objects are finally released in the job (ReleaseComObject).
      - Resume scheduled task with settings (AllowStartIfOnBatteries,
        DontStopIfGoingOnBatteries, ExecutionTimeLimit, MultipleInstance IgnoreNew).
      - Write-Log writes Error level to the error stream (Write-Error -ErrorAction Continue).
      - Log rotation: files older than -LogRetentionDays (default 14) are cleaned up.
      - Get-ResumeTaskArguments escapes double quotes in parameter values.
      - Mutex (Global\HyperVHostUpdate_Mutex) prevents parallel execution.
      - Invoke-VmShutdown distinguishes job errors from timeouts and stops the job before
        forced shutdown (race condition fixed).
      - Email notification (-SendEmail) analogous to WindowsUpdateFull.ps1.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateRange(1, 10)]
    [int]$MaxRestartRounds = 3,

    [ValidateRange(30, 1800)]
    [int]$VmShutdownTimeoutSeconds = 600,

    # After a failed VM shutdown: how long to keep restarting VMs that still go off.
    [ValidateRange(0, 1800)]
    [int]$VmRecoveryWaitSeconds = 300,

    [switch]$AllowForceVmShutdown,

    [string]$UpdateFilterString = 'IsInstalled=0 and IsHidden=0',

    [switch]$PreviewOnly,

    # One-time setup: restrict the dedicated script folder, then exit.
    [switch]$RepairPermissions,

    [string]$StateDirectory = (Join-Path $env:ProgramData 'HyperVHostUpdate'),

    [string]$ResumeTaskName = 'HyperVHostUpdateResume',

    # Target directory for log files. Default: <ScriptFolder>\Logs.
    # Can be empty - is resolved robustly below
    # (for cases where $PSScriptRoot is empty when invoked).
    [string]$LogDirectory = '',

    [ValidateRange(0, 43200)]
    [int]$UpdateTimeoutSeconds = 7200,

    [ValidateRange(0, 600)]
    [int]$StartupDelaySeconds = 60,

    [ValidateRange(0, 900)]
    [int]$HyperVReadyTimeoutSeconds = 300,

    [ValidateRange(1, 365)]
    [int]$LogRetentionDays = 14,

    # --- Email notification (analogous to WindowsUpdateFull.ps1) ---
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
# Resolve script and log paths robustly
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
        # Logging must not abort the main run.
    }
    switch ($Level) {
        'Info'    { Write-Host $line }
        'Verbose' { Write-Verbose $line }
        'Warning' { Write-Warning $line }
        # Error stream without aborting the run (despite ErrorActionPreference=Stop).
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
# Email notification (analogous to WindowsUpdateFull.ps1)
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
# Helper functions
# ---------------------------------------------------------------------------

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
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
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
                Write-Log -Level Verbose "Reboot Pending: $path gefunden."
                return $true
            }
        } catch {
            Write-Log -Level Verbose "Registry-Pruefung nicht moeglich: $_"
        }
    }

    try {
        $val = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name 'PendingFileRenameOperations' -ErrorAction SilentlyContinue
        if ($val -and $val.PendingFileRenameOperations) {
            Write-Log -Level Warning 'PendingFileRenameOperations gefunden; allein wird kein automatischer Neustart ausgefuehrt.'
        }
    } catch {
        Write-Log -Level Verbose "PendingFileRename-Pruefung nicht moeglich: $_"
    }

    # 4) Pending computer name change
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
    # @() protects against PS5.1 ConvertFrom-Json behavior: a single element
    # would otherwise become a scalar string that foreach iterates character by character.
    foreach ($vm in @($State.VMs)) {
        $n = [string]$vm
        if ($n -ne '') { $names += $n }
    }
    return $names
}

function Get-HyperVObjectProperty {
    param(
        [object]$InputObject,
        [string]$Name,
        [object]$Default = $null
    )
    if ($null -eq $InputObject) {
        return $Default
    }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) {
            return $InputObject[$Name]
        }
        return $Default
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $Default
    }
    return $property.Value
}

function Set-HyperVObjectProperty {
    param(
        [object]$InputObject,
        [string]$Name,
        [object]$Value
    )
    if ($InputObject -is [System.Collections.IDictionary]) {
        $InputObject[$Name] = $Value
        return
    }
    if ($null -eq $InputObject.PSObject.Properties[$Name]) {
        $InputObject | Add-Member -NotePropertyName $Name -NotePropertyValue $Value
    }
    else {
        $InputObject.$Name = $Value
    }
}

function Get-NetworkResetPendingVmNames {
    param($State)
    $names = @()
    $pending = Get-HyperVObjectProperty -InputObject $State -Name 'NetworkResetPending' -Default @()
    foreach ($vm in @($pending)) {
        $name = [string]$vm
        if (-not [string]::IsNullOrWhiteSpace($name) -and $names -notcontains $name) {
            $names += $name
        }
    }
    return $names
}

function Merge-NetworkResetPendingVmNames {
    param(
        $State,
        [string[]]$VmNames,
        [string[]]$SavedVmNames
    )
    $pending = @(Get-NetworkResetPendingVmNames $State)
    foreach ($vm in @($VmNames)) {
        $name = [string]$vm
        if ([string]::IsNullOrWhiteSpace($name) -or $SavedVmNames -notcontains $name -or $pending -contains $name) {
            continue
        }
        $pending += $name
    }
    Set-HyperVObjectProperty -InputObject $State -Name 'NetworkResetPending' -Value @($pending)
}

function Get-NetworkAdapterBackupItems {
    param($State)
    $items = @()
    $savedItems = Get-HyperVObjectProperty -InputObject $State -Name 'NetworkAdapterBackups' -Default @()
    foreach ($item in @($savedItems)) {
        if ($null -eq $item) {
            continue
        }
        $items += [pscustomobject]@{
            VMName = [string](Get-HyperVObjectProperty -InputObject $item -Name 'VMName' -Default '')
            Key = [string](Get-HyperVObjectProperty -InputObject $item -Name 'Key' -Default '')
            Name = [string](Get-HyperVObjectProperty -InputObject $item -Name 'Name' -Default '')
            MacAddress = [string](Get-HyperVObjectProperty -InputObject $item -Name 'MacAddress' -Default '')
            DynamicMacAddressEnabled = [bool](Get-HyperVObjectProperty -InputObject $item -Name 'DynamicMacAddressEnabled' -Default $false)
            SwitchName = [string](Get-HyperVObjectProperty -InputObject $item -Name 'SwitchName' -Default '')
        }
    }
    return $items
}

function Get-VmNetworkAdapterKey {
    param($Adapter)
    $adapterId = [string](Get-HyperVObjectProperty -InputObject $Adapter -Name 'AdapterId' -Default '')
    if (-not [string]::IsNullOrWhiteSpace($adapterId)) {
        return "AdapterId=$adapterId"
    }
    $name = [string](Get-HyperVObjectProperty -InputObject $Adapter -Name 'Name' -Default '')
    $macAddress = [string](Get-HyperVObjectProperty -InputObject $Adapter -Name 'MacAddress' -Default '')
    if (-not [string]::IsNullOrWhiteSpace($name) -or -not [string]::IsNullOrWhiteSpace($macAddress)) {
        return "Name=$name;MacAddress=$macAddress"
    }
    $id = [string](Get-HyperVObjectProperty -InputObject $Adapter -Name 'Id' -Default '')
    if (-not [string]::IsNullOrWhiteSpace($id)) {
        return "Id=$id"
    }
    return "Name=$name;MacAddress=$macAddress"
}

function Get-VmNetworkAdapterSnapshot {
    param([string]$VmName)
    $snapshots = @()
    $adapters = @(Get-VMNetworkAdapter -VMName $VmName -ErrorAction Stop)
    foreach ($adapter in $adapters) {
        if ($null -eq $adapter -or [bool](Get-HyperVObjectProperty -InputObject $adapter -Name 'IsManagementOs' -Default $false)) {
            continue
        }
        $snapshots += [pscustomobject]@{
            Key = Get-VmNetworkAdapterKey -Adapter $adapter
            Name = [string](Get-HyperVObjectProperty -InputObject $adapter -Name 'Name' -Default '')
            MacAddress = [string](Get-HyperVObjectProperty -InputObject $adapter -Name 'MacAddress' -Default '')
            DynamicMacAddressEnabled = [bool](Get-HyperVObjectProperty -InputObject $adapter -Name 'DynamicMacAddressEnabled' -Default $false)
            SwitchName = [string](Get-HyperVObjectProperty -InputObject $adapter -Name 'SwitchName' -Default '')
            Adapter = $adapter
        }
    }
    return $snapshots
}

function Test-VmNetworkAdapterConfiguration {
    param(
        [object[]]$Expected,
        [object[]]$Actual,
        [switch]$IncludeSwitch
    )
    if (@($Expected).Count -ne @($Actual).Count) {
        return $false
    }
    foreach ($expectedItem in @($Expected)) {
        $matches = @($Actual | Where-Object { $_.Key -eq $expectedItem.Key })
        if ($matches.Count -ne 1) {
            return $false
        }
        $actualItem = $matches[0]
        if ([string]$actualItem.Name -ne [string]$expectedItem.Name -or
            [string]$actualItem.MacAddress -ne [string]$expectedItem.MacAddress -or
            [bool]$actualItem.DynamicMacAddressEnabled -ne [bool]$expectedItem.DynamicMacAddressEnabled) {
            return $false
        }
        if ($IncludeSwitch -and [string]$actualItem.SwitchName -ne [string]$expectedItem.SwitchName) {
            return $false
        }
    }
    return $true
}

function Invoke-VmNetworkAdapterReconnect {
    param(
        $State,
        [string[]]$VmNames
    )

    $requested = @(Get-NetworkResetPendingVmNames $State)
    $pending = @($requested | Where-Object { $VmNames -contains $_ })
    if ($pending.Count -eq 0) {
        return $true
    }

    $backups = @(Get-NetworkAdapterBackupItems $State)
    $initialized = [bool](Get-HyperVObjectProperty -InputObject $State -Name 'NetworkAdapterBackupInitialized' -Default $false)
    if (-not $initialized -and $backups.Count -gt 0) {
        Write-Log -Level Error 'Netzwerkadapter-Backup ist inkonsistent; es werden keine Adapter veraendert.'
        return $false
    }

    $expectedByVm = @{}
    try {
        foreach ($vmName in $pending) {
            $vm = @(Get-VM -Name $vmName -ErrorAction Stop)
            if ($vm.Count -ne 1 -or $null -eq $vm[0] -or $vm[0].State -ne 'Running') {
                throw "VM $vmName laeuft nicht nachweislich; Netzwerkadapter bleiben unveraendert."
            }
            $current = @(Get-VmNetworkAdapterSnapshot -VmName $vmName)
            $expected = @($backups | Where-Object { $_.VMName -eq $vmName })
            if (-not $initialized) {
                $expected = @($current | ForEach-Object {
                    [pscustomobject]@{
                        VMName = $vmName
                        Key = $_.Key
                        Name = $_.Name
                        MacAddress = $_.MacAddress
                        DynamicMacAddressEnabled = $_.DynamicMacAddressEnabled
                        SwitchName = $_.SwitchName
                    }
                })
                $backups += $expected
            }
            elseif (-not (Test-VmNetworkAdapterConfiguration -Expected $expected -Actual $current)) {
                throw "Netzwerkadapter von VM $vmName entsprechen nicht dem gespeicherten Backup; es werden keine Adapter veraendert."
            }
            $expectedByVm[$vmName] = $expected
        }

        if (-not $initialized) {
            Set-HyperVObjectProperty -InputObject $State -Name 'NetworkAdapterBackups' -Value @($backups)
            Set-HyperVObjectProperty -InputObject $State -Name 'NetworkAdapterBackupInitialized' -Value $true
            Write-UpdateState $State
        }
    }
    catch {
        Write-Log -Level Error "Netzwerkadapter-Vorpruefung fehlgeschlagen: $_"
        return $false
    }

    foreach ($vmName in $pending) {
        $expected = @($expectedByVm[$vmName])
        try {
            foreach ($item in @($expected | Where-Object { -not [string]::IsNullOrWhiteSpace($_.SwitchName) })) {
                $current = @(Get-VmNetworkAdapterSnapshot -VmName $vmName)
                $matches = @($current | Where-Object { $_.Key -eq $item.Key })
                if ($matches.Count -ne 1) {
                    throw "Netzwerkadapter '$($item.Name)' von VM $vmName ist nicht eindeutig abfragbar."
                }
                $currentSwitch = [string]$matches[0].SwitchName
                if ($currentSwitch -eq $item.SwitchName) {
                    Disconnect-VMNetworkAdapter -VMNetworkAdapter $matches[0].Adapter -Confirm:$false -ErrorAction Stop
                }
                elseif (-not [string]::IsNullOrWhiteSpace($currentSwitch)) {
                    throw "Netzwerkadapter '$($item.Name)' von VM $vmName ist unerwartet mit '$currentSwitch' statt '$($item.SwitchName)' verbunden."
                }
            }

            foreach ($item in @($expected | Where-Object { -not [string]::IsNullOrWhiteSpace($_.SwitchName) })) {
                $current = @(Get-VmNetworkAdapterSnapshot -VmName $vmName)
                $matches = @($current | Where-Object { $_.Key -eq $item.Key })
                if ($matches.Count -ne 1) {
                    throw "Netzwerkadapter '$($item.Name)' von VM $vmName ist nach dem Trennen nicht eindeutig abfragbar."
                }
                $currentSwitch = [string]$matches[0].SwitchName
                if ($currentSwitch -ne $item.SwitchName) {
                    if (-not [string]::IsNullOrWhiteSpace($currentSwitch)) {
                        throw "Netzwerkadapter '$($item.Name)' von VM $vmName ist unerwartet mit '$currentSwitch' verbunden."
                    }
                    Connect-VMNetworkAdapter -VMNetworkAdapter $matches[0].Adapter -SwitchName $item.SwitchName -Confirm:$false -ErrorAction Stop
                }
            }

            $actual = @(Get-VmNetworkAdapterSnapshot -VmName $vmName)
            if (-not (Test-VmNetworkAdapterConfiguration -Expected $expected -Actual $actual -IncludeSwitch)) {
                throw "Netzwerkadapter von VM $vmName entsprechen nach dem Wiederverbinden nicht der Sicherung."
            }
        }
        catch {
            Write-Log -Level Error "Netzwerkadapter von VM $vmName konnten nicht neu verbunden werden: $_"
            $rollbackSucceeded = $true
            foreach ($item in @($expected | Where-Object { -not [string]::IsNullOrWhiteSpace($_.SwitchName) })) {
                try {
                    $current = @(Get-VmNetworkAdapterSnapshot -VmName $vmName)
                    $matches = @($current | Where-Object { $_.Key -eq $item.Key })
                    if ($matches.Count -ne 1) {
                        throw "Adapter ist nicht eindeutig abfragbar."
                    }
                    $currentSwitch = [string]$matches[0].SwitchName
                    if ([string]::IsNullOrWhiteSpace($currentSwitch)) {
                        Connect-VMNetworkAdapter -VMNetworkAdapter $matches[0].Adapter -SwitchName $item.SwitchName -Confirm:$false -ErrorAction Stop
                    }
                    elseif ($currentSwitch -ne $item.SwitchName) {
                        throw "Adapter ist mit '$currentSwitch' statt '$($item.SwitchName)' verbunden."
                    }
                }
                catch {
                    $rollbackSucceeded = $false
                    Write-Log -Level Error "Rollback fuer Netzwerkadapter '$($item.Name)' von VM $vmName fehlgeschlagen: $_"
                }
            }
            try {
                $rollbackActual = @(Get-VmNetworkAdapterSnapshot -VmName $vmName)
                if (-not (Test-VmNetworkAdapterConfiguration -Expected $expected -Actual $rollbackActual -IncludeSwitch)) {
                    $rollbackSucceeded = $false
                }
            }
            catch {
                $rollbackSucceeded = $false
                Write-Log -Level Error "Rollback-Pruefung fuer VM $vmName fehlgeschlagen: $_"
            }
            if ($rollbackSucceeded) {
                Write-Log -Level Warning "Ausgangskonfiguration der Netzwerkadapter von VM $vmName wurde wiederhergestellt. Task und Zustand bleiben erhalten."
            }
            else {
                Write-Log -Level Error "Netzwerkadapter von VM $vmName konnten nicht vollstaendig zurueckgesetzt werden. Konfiguration und Zustand manuell pruefen; Task und Zustand bleiben erhalten."
            }
            return $false
        }

        $remainingPending = @(Get-NetworkResetPendingVmNames $State | Where-Object { $_ -ne $vmName })
        $backups = @($backups | Where-Object { $_.VMName -ne $vmName })
        Set-HyperVObjectProperty -InputObject $State -Name 'NetworkResetPending' -Value $remainingPending
        Set-HyperVObjectProperty -InputObject $State -Name 'NetworkAdapterBackups' -Value @($backups)
        if ($remainingPending.Count -eq 0) {
            Set-HyperVObjectProperty -InputObject $State -Name 'NetworkAdapterBackupInitialized' -Value $false
        }
        try {
            Write-UpdateState $State
        }
        catch {
            Write-Log -Level Error "Netzwerkadapter von VM $vmName wurden neu verbunden, aber der Zustand konnte nicht geschrieben werden: $_"
            return $false
        }
        Write-Log "Virtuelle Netzwerkadapter von VM $vmName wurden mit der gesicherten Konfiguration neu verbunden."
    }
    return $true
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

    $operations = @()
    foreach ($name in $running) {
        $operation = 'VM kontrolliert stoppen (Gast-Shutdown)'
        if ($AllowForceVmShutdown) {
            $operation += '; bei Timeout oder Fehler hart abschalten'
        }
        if (-not $PSCmdlet.ShouldProcess($name, $operation)) {
            throw "Kontrolliertes Stoppen von $name wurde nicht bestaetigt."
        }

        $job = $null
        $reason = ''
        try {
            $job = Stop-VM -Name $name -AsJob -ErrorAction Stop
        }
        catch {
            $reason = "Elegantes Stoppen von $name fehlgeschlagen ($_)"
        }
        $operations += [pscustomobject]@{
            Name = $name
            Job = $job
            Reason = $reason
            Succeeded = $false
        }
    }

    $jobs = @($operations | Where-Object { $null -ne $_.Job } | Select-Object -ExpandProperty Job)
    if ($jobs.Count -gt 0) {
        Wait-Job -Job $jobs -Timeout $TimeoutSeconds -ErrorAction SilentlyContinue | Out-Null
    }

    foreach ($operation in $operations) {
        $vm = Get-VM -Name $operation.Name -ErrorAction SilentlyContinue
        if ($null -ne $vm -and $vm.State -eq 'Off') {
            $operation.Succeeded = $true
            $operation.Reason = ''
            Write-Log "VM $($operation.Name) wurde elegant gestoppt."
        }
        elseif ([string]::IsNullOrWhiteSpace($operation.Reason)) {
            if ($null -eq $vm) {
                $operation.Reason = "VM $($operation.Name) wurde beim Pruefen nicht gefunden"
            }
            elseif ($null -ne $operation.Job -and $operation.Job.State -eq 'Running') {
                $operation.Reason = "Timeout beim Stoppen von $($operation.Name) nach $TimeoutSeconds Sekunden (VM-Status: $($vm.State))"
            }
            else {
                $jobState = if ($null -eq $operation.Job) { 'nicht gestartet' } else { $operation.Job.State }
                $operation.Reason = "Stoppen von $($operation.Name) fehlgeschlagen (Job-Status: $jobState, VM-Status: $($vm.State))"
            }
        }

        if ($null -ne $operation.Job) {
            if ($operation.Job.State -ne 'Completed') {
                Stop-Job -Job $operation.Job -ErrorAction SilentlyContinue
            }
            Remove-Job -Job $operation.Job -Force -ErrorAction SilentlyContinue
        }
    }

    $failures = @($operations | Where-Object { -not $_.Succeeded })
    if ($failures.Count -eq 0) {
        return @($operations | Where-Object { $_.Succeeded } | Select-Object -ExpandProperty Name)
    }

    if ($AllowForceVmShutdown) {
        foreach ($operation in $failures) {
            Write-Log -Level Warning "$($operation.Reason) - erzwinge Abschaltung."
            if (-not $PSCmdlet.ShouldProcess($operation.Name, 'VM hart stoppen')) {
                throw "Erzwungenes Abschalten von $($operation.Name) wurde nicht bestaetigt."
            }
            if ($null -ne $EmailConfig -and $EmailConfig.SendEmail) {
                Send-LogByMail -LogFilePath $script:LogFile `
                    -Subject "WARNING $env:COMPUTERNAME Hyper-V Update (VM $($operation.Name) wird hart abgeschaltet)" `
                    -SmtpServer $EmailConfig.SmtpServer -SmtpPort $EmailConfig.SmtpPort `
                    -SmtpFrom $EmailConfig.SmtpFrom -SmtpTo $EmailConfig.SmtpTo -SmtpUser $EmailConfig.SmtpUser
            }
            $null = Stop-VM -Name $operation.Name -TurnOff -Force -ErrorAction Stop -Confirm:$false
            $stoppedVm = Get-VM -Name $operation.Name -ErrorAction Stop
            if ($null -eq $stoppedVm -or $stoppedVm.State -ne 'Off') {
                throw "VM $($operation.Name) ist nach dem erzwungenen Stoppen nicht nachweislich Off."
            }
            $operation.Succeeded = $true
            Write-Log "VM $($operation.Name) wurde hart gestoppt."
        }
        return @($operations | Where-Object { $_.Succeeded } | Select-Object -ExpandProperty Name)
    }

    Write-Log -Level Error "$($failures[0].Reason) - Update-Prozess wird abgebrochen."
    throw "$($failures[0].Reason). Erzwungenes Abschalten ist deaktiviert; der Update-Lauf wird abgebrochen."
}

function Invoke-VmRestore {
    [CmdletBinding(SupportsShouldProcess)]
    param([string[]]$VmNames)

    $failures = @()
    foreach ($name in $VmNames) {
        try {
            $vm = @(Get-VM -Name $name -ErrorAction Stop)
            if ($vm.Count -ne 1 -or $null -eq $vm[0]) {
                throw "VM $name wurde nicht eindeutig gefunden; ihr Status ist unbekannt."
            }
            if ($vm[0].State -eq 'Running') {
                Write-Log -Level Verbose "VM $name läuft bereits."
                continue
            }
            if ($vm[0].State -ne 'Off') {
                throw "VM $name hat den unerwarteten Status '$($vm[0].State)'."
            }
            if ($PSCmdlet.ShouldProcess($name, 'VM starten')) {
                Start-VM -Name $name -ErrorAction Stop
                $startedVm = @(Get-VM -Name $name -ErrorAction Stop)
                if ($startedVm.Count -ne 1 -or $null -eq $startedVm[0] -or $startedVm[0].State -ne 'Running') {
                    throw "VM $name läuft nach dem Start nicht; ihr Status ist unbekannt."
                }
                Write-Log "VM $name wurde gestartet."
            } else {
                Write-Log "WhatIf: VM $name NICHT gestartet."
            }
        } catch {
            Write-Log -Level Error "Wiederherstellen von VM $name fehlgeschlagen: $_"
            $failures += $name
        }
    }
    if ($failures.Count -gt 0) {
        Write-Log -Level Error ("VMs nicht nachweislich gestartet: {0}" -f ($failures -join ', '))
        return $false
    }
    return $true
}

function Get-ResumeTaskArguments {
    param([string]$ScriptPath, [hashtable]$Parameters)

    # Windows command-line escaping: a " inside a quoted argument
    # is passed as \" so that the value reaches powershell.exe correctly.
    $scriptPathEscaped = $ScriptPath -replace '"', '\"'
    $parts = @(
        '-NoProfile'
        '-ExecutionPolicy Bypass'
        '-WindowStyle Hidden'
        ('-File "{0}"' -f $scriptPathEscaped)
    )
    foreach ($key in $Parameters.Keys) {
        # Enclose values in quotes because filters and paths may contain spaces.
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
    # Without parameter forwarding, the resume run would use default values
    # and might not find a custom StateDirectory, for example.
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

function Wait-ForHyperVReady {
    param(
        [int]$TimeoutSeconds,
        [string[]]$RequiredVmNames = @(),
        [int]$PollSeconds = 10
    )

    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $lastError = ''
    while ($true) {
        try {
            $service = Get-Service -Name 'vmms' -ErrorAction Stop
            if ($service.Status -ne 'Running') {
                throw "Der Dienst vmms hat den Status '$($service.Status)'."
            }
            if ($RequiredVmNames.Count -eq 0) {
                $null = Get-VM -ErrorAction Stop
            }
            else {
                foreach ($name in $RequiredVmNames) {
                    $vm = @(Get-VM -Name $name -ErrorAction Stop)
                    if ($vm.Count -ne 1 -or $null -eq $vm[0]) {
                        throw "VM $name ist nicht eindeutig abfragbar."
                    }
                }
            }
            Write-Log -Level Verbose ("Hyper-V ist nach {0:F1}s bereit." -f $clock.Elapsed.TotalSeconds)
            return $true
        }
        catch {
            $lastError = [string]$_
        }

        $remaining = $TimeoutSeconds - $clock.Elapsed.TotalSeconds
        if ($remaining -le 0) {
            Write-Log -Level Error ("Hyper-V ist nach {0:F1}s nicht bereit: {1}" -f $clock.Elapsed.TotalSeconds, $lastError)
            return $false
        }
        Write-Log -Level Verbose ("Hyper-V ist noch nicht bereit ({0:F1}s): {1}" -f $clock.Elapsed.TotalSeconds, $lastError)
        Start-Sleep -Seconds ([int][Math]::Ceiling([Math]::Min($PollSeconds, $remaining)))
    }
}

function Register-HyperVResumeTask {
    param([string]$TaskName, [string]$ScriptPath)

    $parameters = @{
        StateDirectory           = $StateDirectory
        MaxRestartRounds         = $MaxRestartRounds
        VmShutdownTimeoutSeconds = $VmShutdownTimeoutSeconds
        VmRecoveryWaitSeconds    = $VmRecoveryWaitSeconds
        UpdateFilterString       = $UpdateFilterString
        ResumeTaskName           = $ResumeTaskName
        LogDirectory             = $LogDirectory
        UpdateTimeoutSeconds     = $UpdateTimeoutSeconds
        StartupDelaySeconds      = $StartupDelaySeconds
        HyperVReadyTimeoutSeconds = $HyperVReadyTimeoutSeconds
        LogRetentionDays         = $LogRetentionDays
    }
    Add-ResumeTask -TaskName $TaskName -ScriptPath $ScriptPath -Parameters $parameters
}

function Invoke-HyperVCleanup {
    param(
        [string[]]$VmNames = @(),
        [string]$TaskName,
        [hashtable]$EmailConfig,
        [string]$Subject,
        [switch]$RestoreVms,
        [switch]$ResetNetworkAdapters,
        [object]$NetworkResetState
    )

    $restoreSucceeded = $true
    if ($RestoreVms) {
        try {
            $restoreSucceeded = [bool](Invoke-VmRestore -VmNames $VmNames)
        }
        catch {
            Write-Log -Level Error "VM-Wiederherstellung fehlgeschlagen: $_"
            $restoreSucceeded = $false
        }
    }
    if (-not $restoreSucceeded) {
        Write-Log -Level Error 'VM-Wiederherstellung nicht erfolgreich. Resume-Task und Zustand bleiben zur erneuten Wiederherstellung erhalten.'
        if ($EmailConfig.SendEmail) {
            Send-LogByMail -LogFilePath $script:LogFile `
                -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (VM-Wiederherstellung unvollständig)" `
                -SmtpServer $EmailConfig.SmtpServer -SmtpPort $EmailConfig.SmtpPort `
                -SmtpFrom $EmailConfig.SmtpFrom -SmtpTo $EmailConfig.SmtpTo -SmtpUser $EmailConfig.SmtpUser
        }
        return $false
    }

    $networkResetPending = @()
    $unknownNetworkResetPending = @()
    if ($ResetNetworkAdapters) {
        $allNetworkResetPending = @(Get-NetworkResetPendingVmNames $NetworkResetState)
        $networkResetPending = @($allNetworkResetPending | Where-Object { $VmNames -contains $_ })
        $unknownNetworkResetPending = @($allNetworkResetPending | Where-Object { $VmNames -notcontains $_ })
    }
    if ($unknownNetworkResetPending.Count -gt 0) {
        Write-Log -Level Error ("Netzwerkadapter-Pending enthaelt nicht gespeicherte VMs: {0}. Task und Zustand bleiben erhalten." -f ($unknownNetworkResetPending -join ', '))
        if ($EmailConfig.SendEmail) {
            Send-LogByMail -LogFilePath $script:LogFile `
                -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (Ungueltige Netzwerkadapter-Pending-Liste)" `
                -SmtpServer $EmailConfig.SmtpServer -SmtpPort $EmailConfig.SmtpPort `
                -SmtpFrom $EmailConfig.SmtpFrom -SmtpTo $EmailConfig.SmtpTo -SmtpUser $EmailConfig.SmtpUser
        }
        return $false
    }
    if ($networkResetPending.Count -gt 0) {
        $networkResetSucceeded = $false
        try {
            $NetworkResetState.Phase = 'NetworkAdapterReset'
            if ($null -ne $NetworkResetState.PSObject.Properties['UpdateIds']) {
                $NetworkResetState.UpdateIds = @()
            }
            $NetworkResetState.LastNote = 'VMs laufen; virtuelle Netzwerkadapter werden neu verbunden'
            Write-UpdateState $NetworkResetState
            $networkResetSucceeded = [bool](Invoke-VmNetworkAdapterReconnect -State $NetworkResetState -VmNames $networkResetPending)
        }
        catch {
            Write-Log -Level Error "Netzwerkadapter-Aktion fehlgeschlagen: $_"
        }
        if (-not $networkResetSucceeded) {
            Write-Log -Level Error 'Netzwerkadapter nicht erfolgreich neu verbunden. Resume-Task und Zustand bleiben erhalten.'
            if ($EmailConfig.SendEmail) {
                Send-LogByMail -LogFilePath $script:LogFile `
                    -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (Netzwerkadapter-Wiederherstellung unvollständig)" `
                    -SmtpServer $EmailConfig.SmtpServer -SmtpPort $EmailConfig.SmtpPort `
                    -SmtpFrom $EmailConfig.SmtpFrom -SmtpTo $EmailConfig.SmtpTo -SmtpUser $EmailConfig.SmtpUser
            }
            return $false
        }
    }

    $taskRemoved = $false
    $stateRemoved = $false
    try {
        Remove-ResumeTask -TaskName $TaskName
        $taskRemoved = $true
    }
    catch {
        Write-Log -Level Warning "Resume-Task konnte nicht entfernt werden: $_"
    }
    if ($taskRemoved) {
        try {
            Remove-UpdateState
            $stateRemoved = $true
        }
        catch {
            Write-Log -Level Warning "Zustandsdatei konnte nicht entfernt werden: $_"
        }
    }
    else {
        Write-Log -Level Warning 'Zustandsdatei bleibt erhalten, damit ein verbleibender Resume-Task nicht als Initial-Lauf startet.'
    }
    if ($EmailConfig.SendEmail) {
        Send-LogByMail -LogFilePath $script:LogFile `
            -Subject $Subject `
            -SmtpServer $EmailConfig.SmtpServer -SmtpPort $EmailConfig.SmtpPort `
            -SmtpFrom $EmailConfig.SmtpFrom -SmtpTo $EmailConfig.SmtpTo -SmtpUser $EmailConfig.SmtpUser
    }
    return ($taskRemoved -and $stateRemoved)
}

function Restore-VmsAfterShutdownFailure {
    param(
        [string[]]$VmNames,
        [int]$WaitSeconds,
        [int]$PollSeconds = 10
    )

    $names = @($VmNames | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    Write-Log "Zuvor laufende VMs werden wiederhergestellt und $WaitSeconds Sekunden beobachtet."
    while ($true) {
        $offVms = @($names | Where-Object {
            $vm = Get-VM -Name $_ -ErrorAction Stop
            $null -ne $vm -and $vm.State -eq 'Off'
        })
        if ($offVms.Count -gt 0) {
            Invoke-VmRestore -VmNames $offVms | Out-Null
        }
        $remaining = ($deadline - (Get-Date)).TotalSeconds
        if ($remaining -le 0) {
            break
        }
        Start-Sleep -Seconds ([int][Math]::Ceiling([Math]::Min($PollSeconds, $remaining)))
    }

    $notRunning = @($names | Where-Object {
        $vm = Get-VM -Name $_ -ErrorAction Stop
        $null -eq $vm -or $vm.State -ne 'Running'
    })
    if ($notRunning.Count -gt 0) {
        Write-Log -Level Error ("VMs laufen nach der Wiederherstellung nicht oder ihr Status ist unbekannt: {0}" -f ($notRunning -join ', '))
        return $false
    }
    Write-Log 'Alle zuvor laufenden VMs laufen wieder.'
    return $true
}

function Invoke-VmShutdownFailure {
    param(
        [string[]]$VmNames,
        [string]$TaskName,
        [hashtable]$EmailConfig,
        [string]$Context = '',
        [switch]$RebootPending
    )

    $restored = $false
    try {
        $restored = Restore-VmsAfterShutdownFailure -VmNames $VmNames -WaitSeconds $VmRecoveryWaitSeconds
    }
    catch {
        Write-Log -Level Error "VM-Wiederherstellung nicht abgeschlossen: $_"
    }

    if ($restored) {
        if (-not $RebootPending) {
            Invoke-HyperVCleanup -TaskName $TaskName -EmailConfig $EmailConfig -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (VM-Shutdown$Context fehlgeschlagen, VMs laufen wieder)" | Out-Null
            return
        }
        Write-Log -Level Warning 'VMs laufen wieder. Resume-Task und Zustand bleiben wegen des ausstehenden Host-Neustarts erhalten.'
        if ($EmailConfig.SendEmail) {
            Send-LogByMail -LogFilePath $script:LogFile `
                -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (VM-Shutdown$Context fehlgeschlagen, VMs laufen wieder, Host-Neustart ausstehend)" `
                -SmtpServer $EmailConfig.SmtpServer -SmtpPort $EmailConfig.SmtpPort `
                -SmtpFrom $EmailConfig.SmtpFrom -SmtpTo $EmailConfig.SmtpTo -SmtpUser $EmailConfig.SmtpUser
        }
        return
    }

    Write-Log -Level Error 'Resume-Task und Zustand bleiben erhalten. Ein erneuter Start des Skripts oder Hosts versucht die Wiederherstellung erneut.'
    if ($EmailConfig.SendEmail) {
        Send-LogByMail -LogFilePath $script:LogFile `
            -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (VM-Shutdown$Context fehlgeschlagen, VMs NICHT vollstaendig gestartet)" `
            -SmtpServer $EmailConfig.SmtpServer -SmtpPort $EmailConfig.SmtpPort `
            -SmtpFrom $EmailConfig.SmtpFrom -SmtpTo $EmailConfig.SmtpTo -SmtpUser $EmailConfig.SmtpUser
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
    Write-Log -Level Warning -Message 'Fehlerbehandlung: Windows-Update-Downloadcache (SoftwareDistribution\Download) wird geleert.'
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
        Write-Log -Level Info -Message 'Downloadcache geleert; der Wiederholungsversuch lädt die Updates erneut herunter.'
    }
    catch {
        Write-Log -Level Warning -Message "Downloadcache konnte nicht vollständig geleert werden: $_"
    }
    finally {
        foreach ($serviceName in $stoppedServices) {
            try {
                Start-Service -Name $serviceName -ErrorAction Stop
            }
            catch {
                Write-Log -Level Warning -Message "Dienst ${serviceName} konnte nicht neu gestartet werden: $_"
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
    $job = Start-Job -Name 'HyperVHostUpdate_WUA' -ScriptBlock {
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
        [string[]]$RequiredUpdateIds = @()
    )

    $operation = if ($DownloadOnly) { 'Allowlisted Updates suchen und herunterladen' } else { 'Heruntergeladene Updates installieren' }
    if (-not $PSCmdlet.ShouldProcess('Windows Update', "$operation (Filter: $Filter)")) {
        Write-Log -Level Info -Message 'WhatIf: Windows Update NICHT ausgefuehrt.'
        $whatIfResult = New-WuaUpdateResult
        $whatIfResult.Outcome = 'WhatIf'
        $whatIfResult.ExitCode = 0
        $whatIfResult.Message = 'WhatIf: keine Update-Aktionen ausgefuehrt.'
        return $whatIfResult
    }

    $updateResult = Invoke-WuaUpdateJob -Filter $Filter -TimeoutSeconds $TimeoutSeconds -DownloadOnly:$DownloadOnly -RequiredUpdateIds $RequiredUpdateIds
    foreach ($decision in @($updateResult.Decisions)) {
        Write-UpdatePolicyDecision -Decision $decision
    }
    Write-WuaUpdateResult -Result $updateResult

    if (-not [bool]$updateResult.PreviewOnly -and (Test-RebootPending)) {
        $updateResult.RebootRequired = $true
        Write-Log -Level Warning -Message 'System meldet: Neustart ausstehend.'
    }

    if ($updateResult.ExitCode -eq 0) {
        if ($DownloadOnly) {
            Write-Log -Level Info -Message "Windows Update: $($updateResult.Downloaded) von $($updateResult.Selected) ausgewählten Updates heruntergeladen."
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
    param(
        [string]$Filter,
        [int]$TimeoutSeconds
    )

    try {
        $updateResult = Invoke-WuaUpdateJob -Filter $Filter -TimeoutSeconds $TimeoutSeconds -PreviewOnly
        foreach ($decision in @($updateResult.Decisions)) {
            Write-UpdatePolicyDecision -Decision $decision
        }
        Write-WuaUpdateResult -Result $updateResult
        if ($updateResult.ExitCode -eq 0) {
            Write-Log -Level Info -Message ("Preview completed: {0} found, {1} allowlisted, {2} excluded. No updates, reboots, VMs, tasks, state, or email were changed." -f $updateResult.Found, $updateResult.Allowed, ([int]$updateResult.Found - [int]$updateResult.Allowed))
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

function Invoke-HyperVUpdateFailure {
    param(
        $UpdateResult,
        [string[]]$VmNames,
        $State,
        [hashtable]$EmailConfig,
        [string]$TaskName,
        [int]$Round = 0,
        [switch]$DownloadOnly
    )

    $exitCode = [int]$UpdateResult.ExitCode
    if ($exitCode -eq 0) {
        $exitCode = 1
    }
    $roundText = ''
    if ($Round -gt 0) {
        $roundText = " in Runde $Round"
    }

    Write-Log -Level Error -Message "Windows Update$roundText ended with outcome '$($UpdateResult.Outcome)' (ExitCode=$exitCode). $($UpdateResult.Message)"
    if ([bool]$UpdateResult.RebootRequired) {
        Write-Log -Level Warning -Message 'Neustart erforderlich; wegen des Update-Fehlers erfolgt kein automatischer Neustart.'
    }

    if ($exitCode -eq 4 -and $DownloadOnly) {
        Write-Log -Level Error -Message 'Download-Timeout vor der Installation: Task und Zustand werden entfernt. Die VMs bleiben laufen, ein erneuter Start ist möglich.'
        $taskRemoved = $false
        try {
            Remove-ResumeTask -TaskName $TaskName
            $taskRemoved = $true
        }
        catch {
            Write-Log -Level Warning -Message "Resume-Task konnte nicht entfernt werden: $_"
        }
        if ($taskRemoved) {
            Remove-UpdateState
        }
        else {
            Write-Log -Level Warning -Message 'Zustandsdatei bleibt erhalten, damit ein verbleibender Resume-Task nicht als Initial-Lauf startet.'
        }
    }
    elseif ($exitCode -eq 4) {
        Write-Log -Level Error -Message 'WUA-Status unklar: keine automatische VM-Wiederherstellung und kein Host-Neustart. Die Zustandsdatei bleibt zur Diagnose erhalten.'
        if ($null -ne $State) {
            $State.Phase = 'UpdateTimeout'
            $State.LastNote = 'WUA-Timeout oder unklarer Installationszustand'
            Write-UpdateState $State
        }
        try {
            Remove-ResumeTask -TaskName $TaskName
        }
        catch {
            Write-Log -Level Warning -Message "Resume-Task konnte nicht entfernt werden: $_"
        }
    }
    else {
        $restoreSucceeded = $false
        try {
            $restoreSucceeded = [bool](Invoke-VmRestore -VmNames $VmNames)
        }
        catch {
            Write-Log -Level Error -Message "VM-Wiederherstellung fehlgeschlagen: $_"
        }
        if ($restoreSucceeded) {
            Remove-ResumeTask -TaskName $TaskName
            Remove-UpdateState
        }
        else {
            Write-Log -Level Error -Message 'VM-Wiederherstellung nicht erfolgreich: Resume-Task und Zustand bleiben erhalten.'
        }
    }

    if ($EmailConfig.SendEmail) {
        Send-LogByMail -LogFilePath $script:LogFile `
            -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (WUA $($UpdateResult.Outcome))" `
            -SmtpServer $EmailConfig.SmtpServer -SmtpPort $EmailConfig.SmtpPort `
            -SmtpFrom $EmailConfig.SmtpFrom -SmtpTo $EmailConfig.SmtpTo -SmtpUser $EmailConfig.SmtpUser
    }
    return $exitCode
}

# ---------------------------------------------------------------------------
# Main logic
# ---------------------------------------------------------------------------

function Invoke-Initial {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $running = @(Get-VM | Where-Object { $_.State -eq 'Running' } | Select-Object -ExpandProperty Name)
    $allVms = @($running | Select-Object -Unique)
    Write-Log ("Aktuell laufende VMs: {0}" -f ($allVms -join ', '))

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
        AllowForceVmShutdown = [bool]$AllowForceVmShutdown
        VMs        = @($allVms)
        UpdateIds  = @()
        RetryUpdateIds = @()
        NetworkResetPending = @()
        NetworkAdapterBackups = @()
        NetworkAdapterBackupInitialized = $false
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
    $emailConfig = @{
        SendEmail  = [bool]$SendEmail
        SmtpServer = $SmtpServer
        SmtpPort   = $SmtpPort
        SmtpFrom   = $SmtpFrom
        SmtpTo     = $SmtpTo
        SmtpUser   = $SmtpUser
    }

    if (-not $PSCmdlet.ShouldProcess('Hyper-V-Host', 'Updates herunterladen, VMs stoppen und Downloads installieren')) {
        Write-Log 'WhatIf - Folgendes WUERDE geaendert:'
        Write-Log ("  - Updates suchen und herunterladen, bevor {0} VM(s) gestoppt werden: {1}" -f $allVms.Count, ($allVms -join ', '))
        Write-Log ("  - Host neu starten (bis zu {0} Nachneustarts)" -f $MaxRestartRounds)
        Write-Log ("  - danach VMs wieder starten: {0}" -f ($allVms -join ', '))
        Write-Log ("  - Logdatei: {0}" -f $script:LogFile)
        return 0
    }

    Write-UpdateState $state
    $downloadResult = $null
    try {
        $downloadResult = Invoke-WindowsUpdate -Filter $UpdateFilterString -TimeoutSeconds $UpdateTimeoutSeconds -DownloadOnly
    }
    catch {
        Write-Log -Level Error "Windows Update Download nicht abgeschlossen: $_"
        Invoke-HyperVCleanup -VmNames $allVms -RestoreVms -TaskName $ResumeTaskName -EmailConfig $emailConfig -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (Download fehlgeschlagen)" | Out-Null
        return 1
    }
    if ($downloadResult.ExitCode -ne 0) {
        $failureExitCode = Invoke-HyperVUpdateFailure -UpdateResult $downloadResult -VmNames $allVms -State $state -EmailConfig $emailConfig -TaskName $ResumeTaskName -DownloadOnly
        return $failureExitCode
    }

    $state.UpdateIds = @($downloadResult.SelectedUpdateIds)
    if ($state.UpdateIds.Count -eq 0 -and -not [bool]$downloadResult.RebootRequired) {
        Write-Log 'Keine Installation und kein Neustart erforderlich - VMs bleiben laufen.'
        $cleanupSucceeded = Invoke-HyperVCleanup -TaskName $ResumeTaskName -EmailConfig $emailConfig -Subject "OK $env:COMPUTERNAME Hyper-V Update (keine Aktion erforderlich)"
        if (-not $cleanupSucceeded) { return 1 }
        return 0
    }

    $state.Phase = 'ReadyToInstall'
    $state.LastNote = 'Downloads abgeschlossen, Resume-Task wird angelegt'
    Write-UpdateState $state
    try {
        Register-HyperVResumeTask -TaskName $ResumeTaskName -ScriptPath $scriptFilePath
    }
    catch {
        Write-Log -Level Error "Resume-Task konnte nicht angelegt werden: $_"
        Invoke-HyperVCleanup -VmNames $allVms -RestoreVms -TaskName $ResumeTaskName -EmailConfig $emailConfig -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (Resume-Task fehlgeschlagen)" | Out-Null
        return 1
    }

    $state.Phase = 'VmShutdown'
    $state.LastNote = 'Resume-Task aktiv, VMs werden gestoppt'
    Write-UpdateState $state
    try {
        $stoppedVms = @(Invoke-VmShutdown -TimeoutSeconds $VmShutdownTimeoutSeconds -AllowForceVmShutdown:$AllowForceVmShutdown -EmailConfig $emailConfig)
        Merge-NetworkResetPendingVmNames -State $state -VmNames $stoppedVms -SavedVmNames $allVms
    }
    catch {
        Write-Log -Level Error "VM-Shutdown nicht abgeschlossen: $_"
        Invoke-VmShutdownFailure -VmNames $allVms -TaskName $ResumeTaskName -EmailConfig $emailConfig
        return 1
    }

    $state.Phase = 'Install'
    $state.LastNote = 'VMs gestoppt, Downloads werden installiert'
    Write-UpdateState $state
    $updateResult = $downloadResult
    if ($state.UpdateIds.Count -gt 0) {
        try {
            $updateResult = Invoke-WindowsUpdate -Filter $UpdateFilterString -TimeoutSeconds $UpdateTimeoutSeconds -RequiredUpdateIds $state.UpdateIds
        }
        catch {
            Write-Log -Level Error "Windows Update Installation nicht abgeschlossen: $_"
            Invoke-HyperVCleanup -VmNames $allVms -RestoreVms -TaskName $ResumeTaskName -EmailConfig $emailConfig -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (Installation fehlgeschlagen)" | Out-Null
            return 1
        }
        if ($updateResult.ExitCode -ne 0) {
            if ([int]$updateResult.ExitCode -eq 1) {
                $failedUpdateIds = @(Get-FailedUpdateIds -UpdateResult $updateResult)
                if ($failedUpdateIds.Count -gt 0) {
                    Write-Log -Level Warning -Message "Update-Fehler bei $($failedUpdateIds.Count) Update(s): Downloadcache wird geleert, danach folgen ein Host-Neustart und genau ein Wiederholungsversuch bei gestoppten VMs. Erst wenn auch dieser fehlschlägt, gilt das Skript als fehlgeschlagen."
                    Clear-WindowsUpdateCache
                    $state.RetryUpdateIds = $failedUpdateIds
                    $state.Phase = 'RebootPending'
                    $state.LastNote = 'Update-Fehler: Neustart und ein Wiederholungsversuch für fehlgeschlagene Updates'
                    Write-UpdateState $state
                    try {
                        Invoke-HostRestart
                    }
                    catch {
                        Write-Log -Level Error "Host-Neustart nicht abgeschlossen: $_"
                        Invoke-HyperVCleanup -VmNames $allVms -RestoreVms -TaskName $ResumeTaskName -EmailConfig $emailConfig -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (Host-Neustart fehlgeschlagen)" | Out-Null
                        return 1
                    }
                    return 0
                }
            }
            $failureExitCode = Invoke-HyperVUpdateFailure -UpdateResult $updateResult -VmNames $allVms -State $state -EmailConfig $emailConfig -TaskName $ResumeTaskName
            return $failureExitCode
        }
    }

    if ([bool]$updateResult.RebootRequired) {
        $state.Phase = 'RebootPending'
        $state.UpdateIds = @()
        $state.LastNote = 'Updates installiert, Neustart ausstehend'
        Write-UpdateState $state
        try {
            Invoke-HostRestart
        }
        catch {
            Write-Log -Level Error "Host-Neustart nicht abgeschlossen: $_"
            Invoke-HyperVCleanup -VmNames $allVms -RestoreVms -TaskName $ResumeTaskName -EmailConfig $emailConfig -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (Host-Neustart fehlgeschlagen)" | Out-Null
            return 1
        }
        return 0
    }

    Write-Log 'Installation abgeschlossen, kein Neustart erforderlich - VMs werden wieder gestartet.'
    $cleanupSucceeded = Invoke-HyperVCleanup -VmNames $allVms -RestoreVms -ResetNetworkAdapters -NetworkResetState $state -TaskName $ResumeTaskName -EmailConfig $emailConfig -Subject "OK $env:COMPUTERNAME Hyper-V Update abgeschlossen"
    if (-not $cleanupSucceeded) { return 1 }
    return 0
}

function Get-EffectiveEmailConfig {
    # Read the email configuration from the state file (saved by the initial run).
    # Fall back to the script parameters if the state file contains no email
    # fields (e.g., from an older version).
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

function Invoke-Recovery {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $state = $script:State
    $savedVms = @(Get-SavedVmNames $state)
    $emailCfg = Get-EffectiveEmailConfig -State $state
    $phase = [string]$state.Phase

    if (-not $PSCmdlet.ShouldProcess('Hyper-V-Host', "Wiederherstellung nach abgebrochenem Lauf in Phase $phase")) {
        Write-Log "WhatIf - Recovery in Phase $phase WUERDE $($savedVms.Count) VM(s) starten und Task/State entfernen."
        return 0
    }

    Write-Log -Level Error "Update-Lauf in Phase $phase wurde abgebrochen - gespeicherte VMs werden wieder gestartet."
    Invoke-HyperVCleanup -VmNames $savedVms -RestoreVms -TaskName $ResumeTaskName -EmailConfig $emailCfg -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (Recovery aus Phase $phase)" | Out-Null
    return 1
}

function Invoke-Resume {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $state = $script:State
    $statePhase = [string]$state.Phase
    $round = [int]$state.Round + 1
    $savedVms = @(Get-SavedVmNames $state)
    $emailCfg = Get-EffectiveEmailConfig -State $state
    $allowForceVmShutdown = [bool]$AllowForceVmShutdown
    if ($null -ne $state.PSObject.Properties['AllowForceVmShutdown']) {
        $allowForceVmShutdown = [bool]$state.AllowForceVmShutdown
    }

    if (-not $PSCmdlet.ShouldProcess('Hyper-V-Host', "Resume nach Neustart (Runde $round von $($state.MaxRounds))")) {
        Write-Log 'WhatIf - Resume WUERDE Folgendes tun:'
        Write-Log ("  - Runde {0} von {1}" -f $round, $state.MaxRounds)
        Write-Log ("  - gespeicherte VMs: {0}" -f ($savedVms -join ', '))
        Write-Log '  - pruefen ob weitere Neustarts noetig sind, ggf. Updates installieren und neu starten'
        Write-Log ("  - danach VMs wieder starten: {0}" -f ($savedVms -join ', '))
        return 0
    }

    if ($statePhase -ne 'NetworkAdapterReset' -and $round -gt [int]$state.MaxRounds) {
        Write-Log -Level Error ("Maximale Anzahl Neustarts ({0}) ueberschritten - Abbruch." -f $state.MaxRounds)
        Invoke-HyperVCleanup -VmNames $savedVms -RestoreVms -TaskName $ResumeTaskName -EmailConfig $emailCfg -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (MaxRestartRounds ueberschritten)" | Out-Null
        return 1
    }

    if ($StartupDelaySeconds -gt 0) {
        Write-Log "Warte $StartupDelaySeconds Sekunden nach Systemstart (WUA/Netzwerk-Bereitschaft) ..."
        Start-Sleep -Seconds $StartupDelaySeconds
    }

    if (-not (Wait-ForHyperVReady -TimeoutSeconds $HyperVReadyTimeoutSeconds -RequiredVmNames $savedVms)) {
        Write-Log -Level Error 'Hyper-V ist nicht bereit. Es erfolgen keine VM- oder Update-Aktionen; Resume-Task und Zustand bleiben erhalten.'
        if ($emailCfg.SendEmail) {
            Send-LogByMail -LogFilePath $script:LogFile `
                -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (Hyper-V nicht bereit)" `
                -SmtpServer $emailCfg.SmtpServer -SmtpPort $emailCfg.SmtpPort `
                -SmtpFrom $emailCfg.SmtpFrom -SmtpTo $emailCfg.SmtpTo -SmtpUser $emailCfg.SmtpUser
        }
        return 1
    }

    if ($statePhase -eq 'NetworkAdapterReset') {
        Write-Log 'Updates sind abgeschlossen; die ausstehende Netzwerkadapter-Aktion wird ohne erneute Installation fortgesetzt.'
        $cleanupSucceeded = Invoke-HyperVCleanup -VmNames $savedVms -RestoreVms -ResetNetworkAdapters -NetworkResetState $state -TaskName $ResumeTaskName -EmailConfig $emailCfg -Subject "OK $env:COMPUTERNAME Hyper-V Update abgeschlossen"
        if (-not $cleanupSucceeded) { return 1 }
        return 0
    }

    $state.Round = $round
    $state.LastNote = 'Wiederaufnahme nach Neustart'
    Write-UpdateState $state
    Write-Log ("Wiederaufnahme nach Neustart - Runde {0} von {1}" -f $round, $state.MaxRounds)

    $requiredUpdateIds = @()
    if ($statePhase -eq 'Install' -and $null -ne $state.PSObject.Properties['UpdateIds']) {
        $requiredUpdateIds = @($state.UpdateIds | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }

    $retryUpdateIds = @()
    if ($null -ne $state.PSObject.Properties['RetryUpdateIds']) {
        $retryUpdateIds = @($state.RetryUpdateIds | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    $isRetry = $retryUpdateIds.Count -gt 0
    if ($isRetry) {
        $requiredUpdateIds = $retryUpdateIds
        Write-Log -Level Warning -Message "Wiederholungsversuch nach Neustart für $($retryUpdateIds.Count) zuvor fehlgeschlagene(s) Update(s). Schlägt dieser letzte Versuch fehl, wird das Skript als fehlgeschlagen behandelt."
    }

    $restartRequired = $false
    if (Test-RebootPending) {
        Write-Log 'Neustart weiterhin erforderlich (Reboot-Pending-Flag) - Host wird erneut neu gestartet.'
        $restartRequired = $true
    }
    else {
        $state.Phase = 'Install'
        $state.LastNote = 'Resume installiert Updates'
        Write-UpdateState $state
        $updateResult = $null
        try {
            if ($requiredUpdateIds.Count -gt 0) {
                $updateResult = Invoke-WindowsUpdate -Filter $UpdateFilterString -TimeoutSeconds $UpdateTimeoutSeconds -RequiredUpdateIds $requiredUpdateIds
            }
            else {
                $updateResult = Invoke-WindowsUpdate -Filter $UpdateFilterString -TimeoutSeconds $UpdateTimeoutSeconds
            }
        }
        catch {
            Write-Log -Level Error "Windows Update in Runde $round fehlgeschlagen: $_"
            Invoke-HyperVCleanup -VmNames $savedVms -RestoreVms -TaskName $ResumeTaskName -EmailConfig $emailCfg -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (Update in Runde $round fehlgeschlagen)" | Out-Null
            return 1
        }
        if ($updateResult.ExitCode -ne 0) {
            if ($isRetry) {
                Write-Log -Level Error 'Letzter Installationsversuch nach dem Neustart fehlgeschlagen - das Skript wird als fehlgeschlagen behandelt.'
            }
            elseif ([int]$updateResult.ExitCode -eq 1) {
                $failedUpdateIds = @(Get-FailedUpdateIds -UpdateResult $updateResult)
                if ($failedUpdateIds.Count -gt 0) {
                    Write-Log -Level Warning -Message "Update-Fehler in Runde $round bei $($failedUpdateIds.Count) Update(s): Downloadcache wird geleert, danach folgen ein Host-Neustart und genau ein Wiederholungsversuch. Erst wenn auch dieser fehlschlägt, gilt das Skript als fehlgeschlagen."
                    Clear-WindowsUpdateCache
                    $state.RetryUpdateIds = $failedUpdateIds
                    $restartRequired = $true
                }
            }
            if (-not $restartRequired) {
                $failureExitCode = Invoke-HyperVUpdateFailure -UpdateResult $updateResult -VmNames $savedVms -State $state -EmailConfig $emailCfg -TaskName $ResumeTaskName -Round $round
                return $failureExitCode
            }
        }
        else {
            if ($isRetry) {
                $state.RetryUpdateIds = @()
                Write-Log -Level Info -Message 'Wiederholungsversuch nach Neustart erfolgreich abgeschlossen.'
            }
            if ([bool]$updateResult.RebootRequired) {
                Write-Log 'Weitere Updates installiert - Neustart erforderlich.'
                $restartRequired = $true
            }
        }
    }

    if ($restartRequired) {
        $state.Phase = 'RebootPending'
        $state.UpdateIds = @()
        $state.LastNote = 'Neustart ausstehend'
        Write-UpdateState $state
        try {
            $stoppedVms = @(Invoke-VmShutdown -TimeoutSeconds $VmShutdownTimeoutSeconds -AllowForceVmShutdown:$allowForceVmShutdown -EmailConfig $emailCfg)
            Merge-NetworkResetPendingVmNames -State $state -VmNames $stoppedVms -SavedVmNames $savedVms
            Write-UpdateState $state
        }
        catch {
            $state.Phase = 'VmShutdown'
            $state.LastNote = "VM-Shutdown in Runde $round nicht abgeschlossen"
            try {
                Write-UpdateState $state
            }
            catch {
                Write-Log -Level Warning "Recovery-Zustand konnte nicht geschrieben werden: $_"
            }
            Write-Log -Level Error "VM-Shutdown in Runde $round nicht abgeschlossen: $_"
            Write-Log -Level Warning 'Der ausstehende Host-Neustart wurde nicht ausgefuehrt und muss eingeplant werden.'
            Invoke-VmShutdownFailure -VmNames $savedVms -TaskName $ResumeTaskName -EmailConfig $emailCfg -Context " in Runde $round" -RebootPending
            return 1
        }
        try {
            Invoke-HostRestart
        }
        catch {
            Write-Log -Level Error "Host-Neustart in Runde $round fehlgeschlagen: $_"
            Invoke-HyperVCleanup -VmNames $savedVms -RestoreVms -TaskName $ResumeTaskName -EmailConfig $emailCfg -Subject "ERROR $env:COMPUTERNAME Hyper-V Update (Host-Neustart in Runde $round fehlgeschlagen)" | Out-Null
            return 1
        }
        return 0
    }

    Write-Log 'Alle Updates installiert, keine Neustarts ausstehend - VMs werden wieder gestartet.'
    $cleanupSucceeded = Invoke-HyperVCleanup -VmNames $savedVms -RestoreVms -ResetNetworkAdapters -NetworkResetState $state -TaskName $ResumeTaskName -EmailConfig $emailCfg -Subject "OK $env:COMPUTERNAME Hyper-V Update abgeschlossen"
    if (-not $cleanupSucceeded) { return 1 }
    return 0
}

# ---------------------------------------------------------------------------
# Start
# ---------------------------------------------------------------------------

if ($PreviewOnly) {
    $previewExitCode = Invoke-UpdatePreview -Filter $UpdateFilterString -TimeoutSeconds $UpdateTimeoutSeconds
    exit $previewExitCode
}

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

# Enforce a single instance: prevents a manual start and the resume task
# (or two manual starts) from accessing the state file and VMs in parallel.
# The mutex is released automatically when the process ends.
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
    Write-Log -Level Error "Mutex konnte nicht erstellt werden ($_): Abschluss aus Sicherheitsgruenden."
    exit 2
}

$securityScriptPath = $PSCommandPath
if ([string]::IsNullOrWhiteSpace($securityScriptPath)) {
    $securityScriptPath = Join-Path $script:ScriptDir 'Update-HyperVHost.ps1'
}
if ($RepairPermissions) {
    try {
        Repair-UpdatePermission -ScriptPath $securityScriptPath -WhatIf:$WhatIfPreference
        exit 0
    }
    catch {
        Write-Log -Level Error "Rechte konnten nicht gesetzt werden: $_"
        exit 2
    }
}

try {
    Initialize-UpdateSecurity -ScriptPath $securityScriptPath -StateDirectory $StateDirectory -LogDirectory $LogDirectory -WhatIf:$WhatIfPreference | Out-Null
}
catch {
    Write-Log -Level Error "Skript- oder State-Pfade sind nicht sicher ($_): Abschluss aus Sicherheitsgruenden."
    exit 2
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
        Write-Log -Level Error "Zustandsdatei nicht lesbar ($_): Abschluss aus Sicherheitsgruenden."
        exit 2
    }
}

if ($script:State -and ("$($script:State.Phase)" -eq 'UpdateTimeout')) {
    Write-Log -Level Error 'UpdateTimeout: automatischer Lauf blockiert. WUA-Zustand, VMs und Zustandsdatei manuell pruefen.'
    exit 4
}
elseif ($script:State -and @('RebootPending', 'Install', 'NetworkAdapterReset') -contains "$($script:State.Phase)") {
    Write-Log ("Wiederaufnahme nach Neustart in Phase {0} (dokumentierte Runde: {1})." -f $script:State.Phase, $script:State.Round)
    $exitCode = Invoke-Resume
    exit $exitCode
}
elseif ($null -ne $script:State) {
    Write-Log ("Wiederherstellung nach abgebrochenem Lauf in Phase {0}." -f $script:State.Phase)
    $exitCode = Invoke-Recovery
    exit $exitCode
}
else {
    $exitCode = Invoke-Initial
    exit $exitCode
}
