Describe 'Update flow safety' {
    BeforeAll {
        $script:Root = Join-Path $PSScriptRoot '..'
        $script:Definitions = @{}
        foreach ($scriptName in @('WindowsUpdateFull.ps1', 'Update-HyperVHost.ps1')) {
            $path = Join-Path $script:Root $scriptName
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
            if (@($errors).Count -gt 0) {
                throw "Parser errors in ${scriptName}: $errors"
            }
            $definitions = @{}
            foreach ($functionAst in $ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
            }, $true)) {
                $definitions[$functionAst.Name] = $functionAst
            }
            $script:Definitions[$scriptName] = $definitions
        }

        $fullPrefix = @'
param([object[]]$UpdateResults, [int]$ElapsedSeconds = 0, [string[]]$RetryIds = @())
$UpdateFilterString = 'IsInstalled=0 and IsHidden=0'
$UpdateTimeoutSeconds = 7200
$script:State = [pscustomobject]@{ Phase = 'Updates'; LastNote = ''; RetryUpdateIds = $RetryIds }
$script:CallLog = [System.Collections.Generic.List[string]]::new()
$script:ResultIndex = 0
$script:Now = [datetime]'2026-01-01'
function Get-Date {
    return $script:Now
}
function Invoke-WindowsUpdate {
    param($Filter, $TimeoutSeconds, [switch]$DownloadOnly, [string[]]$RequiredUpdateIds = @(), [switch]$SkipDownload)
    $script:CallLog.Add("WUA=Download:$DownloadOnly;Skip:$SkipDownload;Timeout:$TimeoutSeconds;Ids:$($RequiredUpdateIds -join ';')")
    $result = $UpdateResults[$script:ResultIndex]
    $script:ResultIndex++
    $script:Now = $script:Now.AddSeconds($ElapsedSeconds)
    return $result
}
function Invoke-Failure {
    param([string]$Message, [int]$ExitCode = 1)
    $script:CallLog.Add("Failure=$ExitCode")
    return $ExitCode
}
function Invoke-UpdateTimeout {
    param($UpdateResult)
    $script:CallLog.Add('Timeout')
    return 4
}
function Register-UpdateResume {
    $script:CallLog.Add('RegisterResume')
}
function Invoke-HostRestart {
    $script:CallLog.Add('Restart')
    return $true
}
function Clear-WindowsUpdateCache {
    $script:CallLog.Add('CacheClear')
}
function Invoke-Cleanup {
    $script:CallLog.Add('Cleanup')
    return 0
}
function Write-UpdateState {
    param($State)
}
function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
}
'@
        $fullSuffix = @'
$exitCode = Invoke-Updates
return [pscustomobject]@{
    ExitCode = $exitCode
    Calls = @($script:CallLog)
    WuaCalls = @($script:CallLog | Where-Object { $_ -like 'WUA=*' })
    RetryIds = @($script:State.RetryUpdateIds)
}
'@
        $script:FullUpdatesInvoker = [scriptblock]::Create(
            $fullPrefix + [Environment]::NewLine +
            $script:Definitions['WindowsUpdateFull.ps1']['Get-WuaSingleResultClassification'].Extent.Text + [Environment]::NewLine +
            $script:Definitions['WindowsUpdateFull.ps1']['Get-FailedUpdateIds'].Extent.Text + [Environment]::NewLine +
            $script:Definitions['WindowsUpdateFull.ps1']['Invoke-Updates'].Extent.Text +
            [Environment]::NewLine + $fullSuffix
        )

        $failurePrefix = @'
param([int]$ExitCode)
$ResumeTaskName = 'Task'
$legacyStepFile = 'C:\legacy.step'
$logFile = 'C:\log.txt'
$script:CallLog = [System.Collections.Generic.List[string]]::new()
function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
}
function Remove-ResumeTask {
    param([string]$TaskName)
    $script:CallLog.Add('RemoveTask')
}
function Remove-UpdateState {
    $script:CallLog.Add('RemoveState')
}
function Test-Path {
    param([string]$LiteralPath)
    return $false
}
function Send-LogByMail {
    param($LogFilePath, $Subject)
    $script:CallLog.Add('Email')
}
function Get-ErrorSubject {
    return 'Error'
}
'@
        $failureSuffix = @'
$code = Invoke-Failure -Message 'download timeout' -ExitCode $ExitCode
return [pscustomobject]@{
    ExitCode = $code
    Calls = @($script:CallLog)
}
'@
        $script:FullFailureInvoker = [scriptblock]::Create(
            $failurePrefix + [Environment]::NewLine +
            $script:Definitions['WindowsUpdateFull.ps1']['Invoke-Failure'].Extent.Text +
            [Environment]::NewLine + $failureSuffix
        )

        $hypervPrefix = @'
param($UpdateResult, $State, [switch]$DownloadOnly, [bool]$RestoreSucceeds = $true)
$script:CallLog = [System.Collections.Generic.List[string]]::new()
$emailConfig = @{ SendEmail = $false }
function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
}
function Invoke-VmRestore {
    param([string[]]$VmNames)
    $script:CallLog.Add('VmRestore')
    return $RestoreSucceeds
}
function Remove-ResumeTask {
    param([string]$TaskName)
    $script:CallLog.Add('RemoveTask')
}
function Remove-UpdateState {
    $script:CallLog.Add('RemoveState')
}
function Write-UpdateState {
    param($State)
    $script:CallLog.Add('WriteState')
}
'@
        $hypervSuffix = @'
$exitCode = Invoke-HyperVUpdateFailure -UpdateResult $UpdateResult -VmNames @('VM1') -State $State -EmailConfig $emailConfig -TaskName 'Task' -DownloadOnly:$DownloadOnly
return [pscustomobject]@{
    ExitCode = $exitCode
    Calls = @($script:CallLog)
    StatePhase = [string]$State.Phase
}
'@
        $script:HyperVFailureInvoker = [scriptblock]::Create(
            $hypervPrefix + [Environment]::NewLine +
            $script:Definitions['Update-HyperVHost.ps1']['Invoke-HyperVUpdateFailure'].Extent.Text +
            [Environment]::NewLine + $hypervSuffix
        )

        function New-FlowUpdateResult {
            param(
                [int]$ExitCode,
                [bool]$RebootRequired = $false,
                [string[]]$SelectedUpdateIds = @(),
                [object[]]$PerUpdateResults = @()
            )
            return [pscustomobject]@{
                ExitCode = $ExitCode
                RebootRequired = $RebootRequired
                Outcome = 'Mock'
                Message = 'Mock'
                SelectedUpdateIds = $SelectedUpdateIds
                UpdateResults = $PerUpdateResults
            }
        }

        function New-FlowPerUpdateResult {
            param([string]$UpdateID, [object]$InstallHResult, [object]$InstallResultCode)
            return [pscustomobject]@{
                UpdateID = $UpdateID
                InstallHResult = $InstallHResult
                InstallResultCode = $InstallResultCode
            }
        }
    }

    It 'does not reboot a general server after a download failure' {
        foreach ($exitCode in @(1, 3)) {
            $updateResult = [pscustomobject]@{
                ExitCode = $exitCode
                RebootRequired = $true
                Outcome = 'Failed'
                Message = 'Mock'
            }
            $result = & $script:FullUpdatesInvoker $updateResult
            $result.ExitCode | Should -Be $exitCode
            $result.Calls | Should -Contain "Failure=$exitCode"
            ($result.Calls -contains 'Restart') | Should -BeFalse
            ($result.Calls -contains 'Cleanup') | Should -BeFalse
        }
    }

    It 'resets after a download timeout without reboot or installation' {
        $updateResult = [pscustomobject]@{
            ExitCode = 4
            RebootRequired = $true
            Outcome = 'InProgress'
            Message = 'Mock download timeout'
        }
        $result = & $script:FullUpdatesInvoker $updateResult
        $result.ExitCode | Should -Be 4
        $result.Calls | Should -Contain 'Failure=4'
        ($result.Calls -contains 'Timeout') | Should -BeFalse
        ($result.Calls -contains 'Restart') | Should -BeFalse
        ($result.Calls -contains 'Cleanup') | Should -BeFalse
        $result.WuaCalls.Count | Should -Be 1
    }

    It 'removes task and state in the automatic download failure path' {
        $result = & $script:FullFailureInvoker 4
        $result.ExitCode | Should -Be 4
        $result.Calls | Should -Contain 'RemoveTask'
        $result.Calls | Should -Contain 'RemoveState'
        $result.Calls | Should -Contain 'Email'
    }

    It 'uses the conservative timeout path after installation starts' {
        $downloadResult = [pscustomobject]@{
            ExitCode = 0
            RebootRequired = $false
            Outcome = 'Succeeded'
            Message = ''
            SelectedUpdateIds = @('update-1')
        }
        $installResult = [pscustomobject]@{
            ExitCode = 4
            RebootRequired = $true
            Outcome = 'InProgress'
            Message = 'Mock install timeout'
        }
        $result = & $script:FullUpdatesInvoker -UpdateResults @($downloadResult, $installResult)
        $result.ExitCode | Should -Be 4
        $result.Calls | Should -Contain 'Timeout'
        ($result.Calls -contains 'Failure=4') | Should -BeFalse
        ($result.Calls -contains 'Restart') | Should -BeFalse
        ($result.Calls -contains 'CacheClear') | Should -BeFalse
        $result.WuaCalls.Count | Should -Be 2
    }

    It 'downloads before installation and shares the time budget' {
        $downloadResult = [pscustomobject]@{
            ExitCode = 0
            RebootRequired = $false
            Outcome = 'Succeeded'
            Message = ''
            SelectedUpdateIds = @('update-1')
        }
        $installResult = [pscustomobject]@{
            ExitCode = 0
            RebootRequired = $false
            Outcome = 'Succeeded'
            Message = ''
            SelectedUpdateIds = @('update-1')
        }
        $result = & $script:FullUpdatesInvoker -UpdateResults @($downloadResult, $installResult) -ElapsedSeconds 30
        $result.ExitCode | Should -Be 0
        $result.WuaCalls.Count | Should -Be 2
        $result.WuaCalls[0] | Should -Be 'WUA=Download:True;Skip:False;Timeout:7200;Ids:'
        $result.WuaCalls[1] | Should -Be 'WUA=Download:False;Skip:True;Timeout:7170;Ids:update-1'
        $result.Calls | Should -Contain 'Cleanup'
    }

    It 'resets instead of starting installation after the time budget expires' {
        $downloadResult = [pscustomobject]@{
            ExitCode = 0
            RebootRequired = $false
            Outcome = 'Succeeded'
            Message = ''
            SelectedUpdateIds = @('update-1')
        }
        $result = & $script:FullUpdatesInvoker -UpdateResults @($downloadResult) -ElapsedSeconds 7200
        $result.ExitCode | Should -Be 4
        $result.Calls | Should -Contain 'Failure=4'
        ($result.Calls -contains 'Timeout') | Should -BeFalse
        $result.WuaCalls.Count | Should -Be 1
    }

    It 'restarts a general server after full success when reboot is required' {
        $updateResult = [pscustomobject]@{
            ExitCode = 0
            RebootRequired = $true
            Outcome = 'Succeeded'
            Message = ''
        }
        $result = & $script:FullUpdatesInvoker $updateResult
        $result.ExitCode | Should -Be 0
        $result.Calls | Should -Contain 'Restart'
    }

    It 'cleans up a general server after full success without reboot' {
        $updateResult = [pscustomobject]@{
            ExitCode = 0
            RebootRequired = $false
            Outcome = 'Succeeded'
            Message = ''
        }
        $result = & $script:FullUpdatesInvoker $updateResult
        $result.ExitCode | Should -Be 0
        $result.Calls | Should -Contain 'Cleanup'
        ($result.Calls -contains 'Restart') | Should -BeFalse
    }

    It 'restarts for exactly one retry when the installation fails with identifiable failed updates' {
        $downloadResult = New-FlowUpdateResult -ExitCode 0 -SelectedUpdateIds @('update-1', 'update-2')
        $installResult = New-FlowUpdateResult -ExitCode 1 -RebootRequired $true -PerUpdateResults @(
            (New-FlowPerUpdateResult -UpdateID 'update-1' -InstallHResult 0 -InstallResultCode 2)
            (New-FlowPerUpdateResult -UpdateID 'update-2' -InstallHResult -1 -InstallResultCode 4)
        )
        $result = & $script:FullUpdatesInvoker -UpdateResults @($downloadResult, $installResult)
        $result.ExitCode | Should -Be 0
        $result.Calls | Should -Contain 'CacheClear'
        $result.Calls | Should -Contain 'RegisterResume'
        $result.Calls | Should -Contain 'Restart'
        ($result.Calls | Where-Object { $_ -like 'Failure=*' }) | Should -BeNullOrEmpty
        ($result.Calls -contains 'Cleanup') | Should -BeFalse
        ($result.RetryIds -join ';') | Should -Be 'update-2'
    }

    It 'fails without reboot when an installation failure has no identifiable failed updates' {
        $downloadResult = New-FlowUpdateResult -ExitCode 0 -SelectedUpdateIds @('update-1')
        $installResult = New-FlowUpdateResult -ExitCode 1 -RebootRequired $true
        $result = & $script:FullUpdatesInvoker -UpdateResults @($downloadResult, $installResult)
        $result.ExitCode | Should -Be 1
        $result.Calls | Should -Contain 'Failure=1'
        ($result.Calls -contains 'Restart') | Should -BeFalse
        ($result.Calls -contains 'CacheClear') | Should -BeFalse
    }

    It 'fails the script when the last installation attempt after the reboot fails' {
        $downloadResult = New-FlowUpdateResult -ExitCode 0 -SelectedUpdateIds @('update-2')
        $installResult = New-FlowUpdateResult -ExitCode 1 -PerUpdateResults @(
            (New-FlowPerUpdateResult -UpdateID 'update-2' -InstallHResult -1 -InstallResultCode 4)
        )
        $result = & $script:FullUpdatesInvoker -UpdateResults @($downloadResult, $installResult) -RetryIds @('update-2')
        $result.ExitCode | Should -Be 1
        $result.Calls | Should -Contain 'Failure=1'
        ($result.Calls -contains 'Restart') | Should -BeFalse
        ($result.Calls -contains 'CacheClear') | Should -BeFalse
        $result.WuaCalls[0] | Should -Be 'WUA=Download:True;Skip:False;Timeout:7200;Ids:update-2'
        $result.WuaCalls[1] | Should -Be 'WUA=Download:False;Skip:True;Timeout:7200;Ids:update-2'
    }

    It 'cleans up when the retry after the reboot succeeds' {
        $downloadResult = New-FlowUpdateResult -ExitCode 0 -SelectedUpdateIds @('update-2')
        $installResult = New-FlowUpdateResult -ExitCode 0
        $result = & $script:FullUpdatesInvoker -UpdateResults @($downloadResult, $installResult) -RetryIds @('update-2')
        $result.ExitCode | Should -Be 0
        $result.Calls | Should -Contain 'Cleanup'
        ($result.Calls -contains 'Restart') | Should -BeFalse
        ($result.RetryIds -join ';') | Should -Be ''
    }

    It 'restarts again when the successful retry still requires a reboot' {
        $downloadResult = New-FlowUpdateResult -ExitCode 0 -SelectedUpdateIds @('update-2')
        $installResult = New-FlowUpdateResult -ExitCode 0 -RebootRequired $true
        $result = & $script:FullUpdatesInvoker -UpdateResults @($downloadResult, $installResult) -RetryIds @('update-2')
        $result.ExitCode | Should -Be 0
        $result.Calls | Should -Contain 'RegisterResume'
        $result.Calls | Should -Contain 'Restart'
        ($result.RetryIds -join ';') | Should -Be ''
    }

    It 'does not restore VMs after an unclear Hyper-V WUA state' {
        $updateResult = [pscustomobject]@{
            ExitCode = 4
            RebootRequired = $true
            Outcome = 'InProgress'
            Message = 'Mock timeout'
        }
        $state = [pscustomobject]@{ Phase = 'Updates'; LastNote = '' }
        $result = & $script:HyperVFailureInvoker $updateResult $state
        $result.ExitCode | Should -Be 4
        $result.StatePhase | Should -Be 'UpdateTimeout'
        $result.Calls | Should -Contain 'RemoveTask'
        ($result.Calls -contains 'VmRestore') | Should -BeFalse
        ($result.Calls -contains 'RemoveState') | Should -BeFalse
    }

    It 'clears the initial state after a Hyper-V download timeout' {
        $updateResult = [pscustomobject]@{
            ExitCode = 4
            RebootRequired = $false
            Outcome = 'InProgress'
            Message = 'Mock download timeout'
        }
        $state = [pscustomobject]@{ Phase = 'Init'; LastNote = '' }
        $result = & $script:HyperVFailureInvoker $updateResult $state -DownloadOnly
        $result.ExitCode | Should -Be 4
        $result.StatePhase | Should -Be 'Init'
        $result.Calls | Should -Contain 'RemoveTask'
        $result.Calls | Should -Contain 'RemoveState'
        ($result.Calls -contains 'VmRestore') | Should -BeFalse
        ($result.Calls -contains 'WriteState') | Should -BeFalse
    }

    It 'preserves task and state when restore after a Hyper-V update failure fails' {
        $updateResult = [pscustomobject]@{
            ExitCode = 1
            RebootRequired = $true
            Outcome = 'Failed'
            Message = 'Mock failure'
        }
        $state = [pscustomobject]@{ Phase = 'Updates'; LastNote = '' }
        $result = & $script:HyperVFailureInvoker $updateResult $state -RestoreSucceeds $false
        $result.ExitCode | Should -Be 1
        $result.Calls | Should -Contain 'VmRestore'
        $result.Calls | Should -Not -Contain 'RemoveTask'
        $result.Calls | Should -Not -Contain 'RemoveState'
    }

    It 'restores VMs after a completed Hyper-V update failure' {
        $updateResult = [pscustomobject]@{
            ExitCode = 1
            RebootRequired = $true
            Outcome = 'Failed'
            Message = 'Mock failure'
        }
        $state = [pscustomobject]@{ Phase = 'Updates'; LastNote = '' }
        $result = & $script:HyperVFailureInvoker $updateResult $state
        $result.ExitCode | Should -Be 1
        $result.Calls | Should -Contain 'VmRestore'
        $result.Calls | Should -Contain 'RemoveState'
    }
}
