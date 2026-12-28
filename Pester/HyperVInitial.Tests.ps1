Describe 'Hyper-V initial flow' {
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
    [object[]]$UpdateResults,
    [bool]$CleanupSucceeds = $true,
    [string[]]$RunningVms = @('VM1'),
    [string[]]$StoppedVms = $null,
    [switch]$FailTask,
    [switch]$FailShutdown,
    [switch]$FailRestart,
    [switch]$WhatIf
)
$script:CallLog = [System.Collections.Generic.List[string]]::new()
$script:ResultIndex = 0
$script:State = $null
$script:LastState = $null
$script:ScriptDir = 'C:\Scripts'
$script:LogFile = 'C:\Scripts\Logs\test.log'
$MaxRestartRounds = 3
$AllowForceVmShutdown = $false
$StateDirectory = 'C:\ProgramData\HyperVHostUpdate'
$ResumeTaskName = 'Task'
$LogDirectory = 'C:\Scripts\Logs'
$UpdateTimeoutSeconds = 7200
$StartupDelaySeconds = 0
$LogRetentionDays = 14
$VmShutdownTimeoutSeconds = 600
$UpdateFilterString = 'IsInstalled=0'
$SendEmail = $false
$SmtpServer = ''
$SmtpPort = 587
$SmtpFrom = ''
$SmtpTo = ''
$SmtpUser = ''
function Get-VM {
    param([string]$Name)
    return @($RunningVms | ForEach-Object { [pscustomobject]@{ Name = $_; State = 'Running' } })
}
function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
}
function Write-UpdateState {
    param($State)
    $script:LastState = $State
    $script:CallLog.Add("State=$($State.Phase)")
}
function Invoke-WindowsUpdate {
    param(
        [string]$Filter,
        [int]$TimeoutSeconds,
        [switch]$DownloadOnly,
        [string[]]$RequiredUpdateIds = @()
    )
    if ($DownloadOnly) {
        $script:CallLog.Add('Download')
    }
    else {
        $script:CallLog.Add("Install=$($RequiredUpdateIds -join ';')")
    }
    $result = $UpdateResults[$script:ResultIndex]
    $script:ResultIndex++
    return $result
}
function Register-HyperVResumeTask {
    param([string]$TaskName, [string]$ScriptPath)
    $script:CallLog.Add('AddTask')
    if ($FailTask) { throw 'Mock task failure' }
}
function Invoke-VmShutdown {
    param([int]$TimeoutSeconds, [switch]$AllowForceVmShutdown, [hashtable]$EmailConfig)
    $script:CallLog.Add('VmShutdown')
    if ($FailShutdown) { throw 'Mock shutdown failure' }
    if ($null -ne $StoppedVms) { return $StoppedVms }
    return $RunningVms
}
function Invoke-VmShutdownFailure {
    param([string[]]$VmNames, [string]$TaskName, [hashtable]$EmailConfig, [string]$Context = '')
    $script:CallLog.Add("ShutdownFailure=$($VmNames -join ';')")
}
function Invoke-HostRestart {
    $script:CallLog.Add('Restart')
    if ($FailRestart) { throw 'Mock restart failure' }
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
    if ($RestoreVms) {
        $script:CallLog.Add("CleanupRestore=$($VmNames -join ';')")
    }
    else {
        $script:CallLog.Add('Cleanup')
    }
    if ($ResetNetworkAdapters) {
        $script:CallLog.Add("NetworkReset=$(@($NetworkResetState.NetworkResetPending) -join ';')")
    }
    return $CleanupSucceeds
}
function Invoke-HyperVUpdateFailure {
    param($UpdateResult, [string[]]$VmNames, $State, [hashtable]$EmailConfig, [string]$TaskName, [int]$Round = 0, [switch]$DownloadOnly)
    $script:CallLog.Add("Failure=$($UpdateResult.ExitCode);DownloadOnly=$DownloadOnly")
    return [int]$UpdateResult.ExitCode
}
function Send-LogByMail {
    param([string]$LogFilePath, [string]$Subject, [string]$SmtpServer, [int]$SmtpPort, [string]$SmtpFrom, [string]$SmtpTo, [string]$SmtpUser)
    $script:CallLog.Add('Email')
}
'@
        $suffix = @'

$exitCode = Invoke-Initial -WhatIf:$WhatIf
return [pscustomobject]@{
    ExitCode = $exitCode
    Calls = @($script:CallLog)
    NetworkResetPending = @($script:LastState.NetworkResetPending)
    RetryUpdateIds = @($script:LastState.RetryUpdateIds)
}
'@
        $script:InitialInvoker = [scriptblock]::Create((@(
            $prefix
            $definitions['Get-HyperVObjectProperty'].Extent.Text
            $definitions['Set-HyperVObjectProperty'].Extent.Text
            $definitions['Get-NetworkResetPendingVmNames'].Extent.Text
            $definitions['Merge-NetworkResetPendingVmNames'].Extent.Text
            $definitions['Get-WuaSingleResultClassification'].Extent.Text
            $definitions['Get-FailedUpdateIds'].Extent.Text
            $definitions['Invoke-Initial'].Extent.Text
            $suffix
        ) -join [Environment]::NewLine))

        $recoveryPrefix = @'
param([string]$Phase)
$script:CallLog = [System.Collections.Generic.List[string]]::new()
$script:State = [pscustomobject]@{
    Phase = $Phase
    VMs = @('VM1', 'VM2')
    Round = 0
}
$ResumeTaskName = 'Task'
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
function Invoke-HyperVCleanup {
    param(
        [string[]]$VmNames = @(),
        [string]$TaskName,
        [hashtable]$EmailConfig,
        [string]$Subject,
        [switch]$RestoreVms
    )
    $script:CallLog.Add("CleanupRestore=$($VmNames -join ';')")
}
'@
        $recoverySuffix = @'

$exitCode = Invoke-Recovery
return [pscustomobject]@{
    ExitCode = $exitCode
    Calls = @($script:CallLog)
}
'@
        $script:RecoveryInvoker = [scriptblock]::Create(
            $recoveryPrefix + [Environment]::NewLine +
            $definitions['Invoke-Recovery'].Extent.Text + [Environment]::NewLine +
            $recoverySuffix
        )

        function New-InitialUpdateResult {
            param(
                [int]$ExitCode = 0,
                [string[]]$SelectedUpdateIds = @(),
                [bool]$RebootRequired = $false,
                [object[]]$PerUpdateResults = @()
            )
            return [pscustomobject]@{
                ExitCode = $ExitCode
                SelectedUpdateIds = $SelectedUpdateIds
                RebootRequired = $RebootRequired
                Outcome = if ($ExitCode -eq 0) { 'Succeeded' } else { 'Unknown' }
                Message = ''
                UpdateResults = $PerUpdateResults
            }
        }
    }

    It 'keeps VMs running when no installation or reboot is needed' {
        $result = & $script:InitialInvoker -UpdateResults @(New-InitialUpdateResult)
        $result.ExitCode | Should -Be 0
        $result.Calls | Should -Contain 'Download'
        $result.Calls | Should -Contain 'Cleanup'
        $result.Calls | Should -Not -Contain 'AddTask'
        $result.Calls | Should -Not -Contain 'VmShutdown'
        ($result.Calls -match '^Install=').Count | Should -Be 0
        $result.Calls | Should -Not -Contain 'Restart'
    }

    It 'marks a download timeout as download-only' {
        $result = & $script:InitialInvoker -UpdateResults @(New-InitialUpdateResult -ExitCode 4)
        $result.ExitCode | Should -Be 4
        $result.Calls | Should -Contain 'Failure=4;DownloadOnly=True'
        ($result.Calls -match '^Install=').Count | Should -Be 0
    }

    It 'registers recovery before shutdown and installs only downloaded IDs' {
        $updateId = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
        $result = & $script:InitialInvoker -UpdateResults @(
            (New-InitialUpdateResult -SelectedUpdateIds @($updateId)),
            (New-InitialUpdateResult -SelectedUpdateIds @($updateId))
        )
        $result.ExitCode | Should -Be 0
        $result.Calls | Should -Contain "Install=$updateId"
        $result.Calls | Should -Contain 'State=ReadyToInstall'
        $result.Calls | Should -Contain 'State=VmShutdown'
        $result.Calls | Should -Contain 'State=Install'
        $result.Calls.IndexOf('AddTask') | Should -BeLessThan $result.Calls.IndexOf('VmShutdown')
        $result.Calls.IndexOf('VmShutdown') | Should -BeLessThan $result.Calls.IndexOf("Install=$updateId")
        $result.Calls | Should -Contain 'CleanupRestore=VM1'
    }

    It 'marks only stopped saved VMs for the final network reconnect' {
        $updateId = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
        $result = & $script:InitialInvoker -RunningVms @('VM1', 'VM2') -StoppedVms @('VM1', 'NEWVM') -UpdateResults @(
            (New-InitialUpdateResult -SelectedUpdateIds @($updateId)),
            (New-InitialUpdateResult -SelectedUpdateIds @($updateId))
        )
        $result.ExitCode | Should -Be 0
        $result.NetworkResetPending | Should -Be @('VM1')
        $result.Calls | Should -Contain 'NetworkReset=VM1'
        $result.Calls | Should -Not -Contain 'NetworkReset=VM1;NEWVM'
    }

    It 'returns failure when final VM restore cleanup fails' {
        $updateId = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
        $result = & $script:InitialInvoker -UpdateResults @(
            (New-InitialUpdateResult -SelectedUpdateIds @($updateId)),
            (New-InitialUpdateResult -SelectedUpdateIds @($updateId))
        ) -CleanupSucceeds $false
        $result.ExitCode | Should -Be 1
        $result.Calls | Should -Contain 'CleanupRestore=VM1'
    }

    It 'does not stop VMs when resume task creation fails' {
        $updateId = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
        $result = & $script:InitialInvoker -UpdateResults @(New-InitialUpdateResult -SelectedUpdateIds @($updateId)) -FailTask
        $result.ExitCode | Should -Be 1
        $result.Calls | Should -Contain 'AddTask'
        $result.Calls | Should -Contain 'CleanupRestore=VM1'
        $result.Calls | Should -Not -Contain 'VmShutdown'
        ($result.Calls -match '^Install=').Count | Should -Be 0
    }

    It 'hands over to VM recovery when VM shutdown fails' {
        $updateId = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
        $result = & $script:InitialInvoker -UpdateResults @(New-InitialUpdateResult -SelectedUpdateIds @($updateId)) -FailShutdown
        $result.ExitCode | Should -Be 1
        $result.Calls | Should -Contain 'AddTask'
        $result.Calls | Should -Contain 'VmShutdown'
        $result.Calls | Should -Contain 'State=VmShutdown'
        $result.Calls[-1] | Should -Be 'ShutdownFailure=VM1'
        ($result.Calls -match '^Cleanup').Count | Should -Be 0
        ($result.Calls -match '^Install=').Count | Should -Be 0
    }

    It 'restores VMs when the host restart fails' {
        $updateId = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
        $result = & $script:InitialInvoker -UpdateResults @(
            (New-InitialUpdateResult -SelectedUpdateIds @($updateId)),
            (New-InitialUpdateResult -SelectedUpdateIds @($updateId) -RebootRequired $true)
        ) -FailRestart
        $result.ExitCode | Should -Be 1
        $result.Calls | Should -Contain 'Restart'
        $result.Calls | Should -Contain 'CleanupRestore=VM1'
        ($result.Calls -match '^NetworkReset=').Count | Should -Be 0
    }

    It 'restarts for exactly one retry when the installation fails with identifiable failed updates' {
        $updateId = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
        $result = & $script:InitialInvoker -UpdateResults @(
            (New-InitialUpdateResult -SelectedUpdateIds @($updateId)),
            (New-InitialUpdateResult -ExitCode 1 -RebootRequired $true -PerUpdateResults @(
                [pscustomobject]@{ UpdateID = $updateId; InstallHResult = -1; InstallResultCode = 4 }
            ))
        )
        $result.ExitCode | Should -Be 0
        $result.Calls | Should -Contain 'CacheClear'
        $result.Calls | Should -Contain 'Restart'
        $result.Calls | Should -Contain 'State=RebootPending'
        ($result.Calls | Where-Object { $_ -like 'Failure=*' }) | Should -BeNullOrEmpty
        ($result.Calls -match '^Cleanup').Count | Should -Be 0
        ($result.RetryUpdateIds -join ';') | Should -Be $updateId
    }

    It 'does not change tasks, state, VMs, or updates under WhatIf' {
        $result = & $script:InitialInvoker -UpdateResults @(New-InitialUpdateResult) -WhatIf
        $result.ExitCode | Should -Be 0
        $result.Calls.Count | Should -Be 0
    }

    It 'recovers saved VMs from every pre-install phase' {
        foreach ($phase in @('Init', 'ReadyToInstall', 'VmShutdown')) {
            $result = & $script:RecoveryInvoker -Phase $phase
            $result.ExitCode | Should -Be 1 -Because $phase
            $result.Calls | Should -Contain 'CleanupRestore=VM1;VM2' -Because $phase
        }
    }
}
