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
param($UpdateResult)
$mockResult = $UpdateResult
$UpdateFilterString = 'IsInstalled=0 and IsHidden=0'
$UpdateTimeoutSeconds = 7200
$script:State = [pscustomobject]@{ Phase = 'Updates'; LastNote = '' }
$script:CallLog = [System.Collections.Generic.List[string]]::new()
function Invoke-WindowsUpdate {
    param($Filter, $TimeoutSeconds)
    return $mockResult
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
}
'@
        $script:FullUpdatesInvoker = [scriptblock]::Create(
            $fullPrefix + [Environment]::NewLine +
            $script:Definitions['WindowsUpdateFull.ps1']['Invoke-Updates'].Extent.Text +
            [Environment]::NewLine + $fullSuffix
        )

        $hypervPrefix = @'
param($UpdateResult, $State, [switch]$DownloadOnly)
$script:CallLog = [System.Collections.Generic.List[string]]::new()
$emailConfig = @{ SendEmail = $false }
function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
}
function Invoke-VmRestore {
    param([string[]]$VmNames)
    $script:CallLog.Add('VmRestore')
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
    }

    It 'does not reboot a general server after update failure or partial success' {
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

    It 'uses the timeout path without reboot or cleanup' {
        $updateResult = [pscustomobject]@{
            ExitCode = 4
            RebootRequired = $true
            Outcome = 'InProgress'
            Message = 'Mock timeout'
        }
        $result = & $script:FullUpdatesInvoker $updateResult
        $result.ExitCode | Should -Be 4
        $result.Calls | Should -Contain 'Timeout'
        ($result.Calls -contains 'Restart') | Should -BeFalse
        ($result.Calls -contains 'Cleanup') | Should -BeFalse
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
