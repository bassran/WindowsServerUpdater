Describe 'Hyper-V resume flow' {
    BeforeAll {
        $script:Root = Join-Path $PSScriptRoot '..'
        $path = Join-Path $script:Root 'Update-HyperVHost.ps1'
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        if (@($errors).Count -gt 0) {
            throw "Parser errors in Update-HyperVHost.ps1: $errors"
        }
        $definitions = @{}
        foreach ($functionAst in $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
        }, $true)) {
            $definitions[$functionAst.Name] = $functionAst
        }

        $prefix = @'
param(
    [string]$Phase,
    [string[]]$UpdateIds = @(),
    [string[]]$RetryIds = @(),
    [bool]$RebootPending = $false,
    [bool]$UpdateRebootRequired = $false,
    [int]$UpdateExitCode = 0,
    [object[]]$PerUpdateResults = @(),
    [int]$Round = 0,
    [bool]$CleanupSucceeds = $true,
    [bool]$HyperVReady = $true,
    [string[]]$StoppedVms = $null,
    [string[]]$InitialPendingVms = @(),
    [switch]$FailShutdown
)
$script:CallLog = [System.Collections.Generic.List[string]]::new()
$script:State = [pscustomobject]@{
    Phase = $Phase
    Round = $Round
    MaxRounds = 3
    AllowForceVmShutdown = $false
    VMs = @('VM1', 'VM2')
    UpdateIds = $UpdateIds
    RetryUpdateIds = $RetryIds
    NetworkResetPending = $InitialPendingVms
    NetworkAdapterBackups = @()
    NetworkAdapterBackupInitialized = $false
    LastNote = ''
    SendEmail = $false
}
$AllowForceVmShutdown = $false
$ResumeTaskName = 'Task'
$UpdateFilterString = 'IsInstalled=0'
$UpdateTimeoutSeconds = 7200
$StartupDelaySeconds = 0
$HyperVReadyTimeoutSeconds = 300
$VmShutdownTimeoutSeconds = 600
$SendEmail = $false
$SmtpServer = ''
$SmtpPort = 587
$SmtpFrom = ''
$SmtpTo = ''
$SmtpUser = ''
$script:LogFile = 'C:\Scripts\Logs\test.log'
function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
}
function Get-SavedVmNames {
    param($State)
    return @($State.VMs)
}
function Get-EffectiveEmailConfig {
    param($State)
    return @{ SendEmail = $false }
}
function Write-UpdateState {
    param($State)
    $script:CallLog.Add("State=$($State.Phase)")
}
function Wait-ForHyperVReady {
    param([int]$TimeoutSeconds, [string[]]$RequiredVmNames = @())
    $script:CallLog.Add("Ready=$HyperVReady")
    return $HyperVReady
}
function Test-RebootPending {
    return $RebootPending
}
function Invoke-WindowsUpdate {
    param(
        [string]$Filter,
        [int]$TimeoutSeconds,
        [switch]$DownloadOnly,
        [string[]]$RequiredUpdateIds = @()
    )
    $script:CallLog.Add("Install=$($RequiredUpdateIds -join ';')")
    return [pscustomobject]@{
        ExitCode = $UpdateExitCode
        Outcome = if ($UpdateExitCode -eq 0) { 'Succeeded' } else { 'Failed' }
        Message = ''
        RebootRequired = $UpdateRebootRequired
        UpdateResults = $PerUpdateResults
    }
}
function Invoke-VmShutdown {
    param([int]$TimeoutSeconds, [switch]$AllowForceVmShutdown, [hashtable]$EmailConfig)
    $script:CallLog.Add('VmShutdown')
    if ($FailShutdown) { throw 'Mock shutdown failure' }
    if ($null -ne $StoppedVms) { return $StoppedVms }
    return @($script:State.VMs)
}
function Invoke-VmShutdownFailure {
    param([string[]]$VmNames, [string]$TaskName, [hashtable]$EmailConfig, [string]$Context = '', [switch]$RebootPending)
    $script:CallLog.Add("ShutdownFailure=$($VmNames -join ';')")
}
function Invoke-HostRestart {
    $script:CallLog.Add('Restart')
}
function Clear-WindowsUpdateCache {
    $script:CallLog.Add('CacheClear')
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
    $script:CallLog.Add("CleanupRestore=$($VmNames -join ';')")
    if ($ResetNetworkAdapters) {
        $script:CallLog.Add("NetworkReset=$(@($NetworkResetState.NetworkResetPending) -join ';')")
    }
    return $CleanupSucceeds
}
function Invoke-HyperVUpdateFailure {
    param($UpdateResult, [string[]]$VmNames, $State, [hashtable]$EmailConfig, [string]$TaskName, [int]$Round = 0)
    $script:CallLog.Add("Failure=$($UpdateResult.ExitCode)")
    return [int]$UpdateResult.ExitCode
}
function Send-LogByMail {
    param([string]$LogFilePath, [string]$Subject, [string]$SmtpServer, [int]$SmtpPort, [string]$SmtpFrom, [string]$SmtpTo, [string]$SmtpUser)
    $script:CallLog.Add('Email')
}
'@
        $suffix = @'

$exitCode = Invoke-Resume
return [pscustomobject]@{
    ExitCode = $exitCode
    Calls = @($script:CallLog)
    StatePhase = [string]$script:State.Phase
    UpdateIds = @($script:State.UpdateIds)
    RetryUpdateIds = @($script:State.RetryUpdateIds)
    NetworkResetPending = @($script:State.NetworkResetPending)
}
'@
        $script:ResumeInvoker = [scriptblock]::Create((@(
            $prefix
            $definitions['Get-HyperVObjectProperty'].Extent.Text
            $definitions['Set-HyperVObjectProperty'].Extent.Text
            $definitions['Get-NetworkResetPendingVmNames'].Extent.Text
            $definitions['Merge-NetworkResetPendingVmNames'].Extent.Text
            $definitions['Get-WuaSingleResultClassification'].Extent.Text
            $definitions['Get-FailedUpdateIds'].Extent.Text
            $definitions['Invoke-Resume'].Extent.Text
            $suffix
        ) -join [Environment]::NewLine))
    }

    It 'preserves state without VM or update actions when Hyper-V is not ready' {
        $result = & $script:ResumeInvoker -Phase 'RebootPending' -HyperVReady $false
        $result.ExitCode | Should -Be 1
        $result.StatePhase | Should -Be 'RebootPending'
        $result.Calls | Should -Contain 'Ready=False'
        $result.Calls | Should -Not -Contain 'VmShutdown'
        $result.Calls | Should -Not -Contain 'Restart'
        ($result.Calls -match '^Install=').Count | Should -Be 0
        ($result.Calls -match '^Cleanup').Count | Should -Be 0
    }

    It 'uses saved update IDs when recovering an interrupted installation' {
        $updateId = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
        $result = & $script:ResumeInvoker -Phase 'Install' -UpdateIds @($updateId)
        $result.ExitCode | Should -Be 0
        $result.Calls | Should -Contain "Install=$updateId"
        $result.Calls | Should -Contain 'CleanupRestore=VM1;VM2'
    }

    It 'searches without ID restrictions after a completed reboot cycle' {
        $result = & $script:ResumeInvoker -Phase 'RebootPending'
        $result.ExitCode | Should -Be 0
        $result.Calls | Should -Contain 'Install='
        $result.Calls | Should -Contain 'CleanupRestore=VM1;VM2'
    }

    It 'installs only the failed IDs when resuming for the retry after a failure reboot' {
        $updateId = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
        $result = & $script:ResumeInvoker -Phase 'RebootPending' -RetryIds @($updateId)
        $result.ExitCode | Should -Be 0
        $result.Calls | Should -Contain "Install=$updateId"
        $result.Calls | Should -Contain 'CleanupRestore=VM1;VM2'
        ($result.RetryUpdateIds -join ';') | Should -Be ''
    }

    It 'fails the script when the last attempt after the failure reboot fails' {
        $updateId = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
        $result = & $script:ResumeInvoker -Phase 'RebootPending' -RetryIds @($updateId) -UpdateExitCode 1 -PerUpdateResults @(
            [pscustomobject]@{ UpdateID = $updateId; InstallHResult = -1; InstallResultCode = 4 }
        )
        $result.ExitCode | Should -Be 1
        ($result.Calls | Where-Object { $_ -like 'Failure=*' }) | Should -Not -BeNullOrEmpty
        ($result.Calls -contains 'Restart') | Should -BeFalse
        ($result.Calls -contains 'CacheClear') | Should -BeFalse
    }

    It 'starts exactly one retry round when a resume installation fails with identifiable failed updates' {
        $updateId = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
        $result = & $script:ResumeInvoker -Phase 'RebootPending' -UpdateExitCode 1 -PerUpdateResults @(
            [pscustomobject]@{ UpdateID = $updateId; InstallHResult = -1; InstallResultCode = 4 }
        )
        $result.ExitCode | Should -Be 0
        $result.Calls | Should -Contain 'CacheClear'
        $result.Calls | Should -Contain 'VmShutdown'
        $result.Calls | Should -Contain 'Restart'
        $result.StatePhase | Should -Be 'RebootPending'
        ($result.RetryUpdateIds -join ';') | Should -Be $updateId
        ($result.Calls | Where-Object { $_ -like 'Failure=*' }) | Should -BeNullOrEmpty
    }

    It 'clears downloaded IDs before another required restart' {
        $updateId = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
        $result = & $script:ResumeInvoker -Phase 'Install' -UpdateIds @($updateId) -RebootPending $true
        $result.ExitCode | Should -Be 0
        $result.StatePhase | Should -Be 'RebootPending'
        $result.UpdateIds.Count | Should -Be 0
        $result.Calls | Should -Contain 'VmShutdown'
        $result.Calls | Should -Contain 'Restart'
        ($result.Calls -match '^Install=').Count | Should -Be 0
    }

    It 'hands over to VM recovery when a later shutdown fails' {
        $result = & $script:ResumeInvoker -Phase 'RebootPending' -RebootPending $true -FailShutdown
        $result.ExitCode | Should -Be 1
        $result.StatePhase | Should -Be 'VmShutdown'
        $result.Calls | Should -Contain 'State=VmShutdown'
        $result.Calls[-1] | Should -Be 'ShutdownFailure=VM1;VM2'
        $result.Calls | Should -Not -Contain 'Restart'
        ($result.Calls -match '^Cleanup').Count | Should -Be 0
    }

    It 'reconnects only VMs pending from an actual script shutdown' {
        $result = & $script:ResumeInvoker -Phase 'RebootPending' -InitialPendingVms @('VM1')
        $result.ExitCode | Should -Be 0
        $result.Calls | Should -Contain 'NetworkReset=VM1'
        $result.Calls | Should -Not -Contain 'NetworkReset=VM1;VM2'
    }

    It 'continues a pending network reset without updates or another restart round' {
        $result = & $script:ResumeInvoker -Phase 'NetworkAdapterReset' -InitialPendingVms @('VM1') -Round 3 -RebootPending $true
        $result.ExitCode | Should -Be 0
        $result.Calls | Should -Contain 'NetworkReset=VM1'
        $result.Calls | Should -Not -Contain 'Restart'
        ($result.Calls -match '^Install=').Count | Should -Be 0
        $result.StatePhase | Should -Be 'NetworkAdapterReset'
    }

    It 'adds only stopped saved VMs to the existing network pending list' {
        $result = & $script:ResumeInvoker -Phase 'RebootPending' -RebootPending $true -InitialPendingVms @('VM2') -StoppedVms @('VM1', 'NEWVM')
        $result.ExitCode | Should -Be 0
        $result.NetworkResetPending.Count | Should -Be 2
        $result.NetworkResetPending | Should -Contain 'VM1'
        $result.NetworkResetPending | Should -Contain 'VM2'
        $result.NetworkResetPending | Should -Not -Contain 'NEWVM'
    }

    It 'returns failure when final VM restore cleanup fails' {
        $result = & $script:ResumeInvoker -Phase 'RebootPending' -CleanupSucceeds $false
        $result.ExitCode | Should -Be 1
        $result.Calls | Should -Contain 'CleanupRestore=VM1;VM2'
    }

    It 'restores VMs when the restart round limit is exceeded' {
        $result = & $script:ResumeInvoker -Phase 'RebootPending' -Round 3
        $result.ExitCode | Should -Be 1
        $result.Calls | Should -Contain 'CleanupRestore=VM1;VM2'
        ($result.Calls -match '^Install=').Count | Should -Be 0
        ($result.Calls -match '^NetworkReset=').Count | Should -Be 0
        $result.Calls | Should -Not -Contain 'Restart'
    }
}
