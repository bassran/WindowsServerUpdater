Describe 'Hyper-V recovery after a failed VM shutdown' {
    BeforeAll {
        $path = Join-Path (Join-Path $PSScriptRoot '..') 'Update-HyperVHost.ps1'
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

        # The clock only advances through Start-Sleep, so the tests do not wait.
        $prefix = @'
param([hashtable]$VmStates, [string]$LateOffVm = '', [string]$BrokenVm = '', [string]$QueryBrokenVm = '', [string]$StartWithoutRunningVm = '', [switch]$RebootPending)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:VmStates = $VmStates
$script:Now = [datetime]'2026-01-01'
$script:Slept = 0
$script:CallLog = [System.Collections.Generic.List[string]]::new()
$script:LogFile = 'C:\Scripts\Logs\test.log'
$VmRecoveryWaitSeconds = 60
function Get-Date { return $script:Now }
function Start-Sleep {
    param([int]$Seconds)
    $script:Now = $script:Now.AddSeconds($Seconds)
    $script:Slept += $Seconds
    if ($LateOffVm -ne '' -and $script:Slept -eq 30) { $script:VmStates[$LateOffVm] = 'Off' }
}
function Get-VM {
    param([string]$Name, [string]$ErrorAction)
    if ($Name -eq $QueryBrokenVm) { throw 'Mock query failure' }
    if ($script:VmStates.ContainsKey($Name)) {
        return [pscustomobject]@{ Name = $Name; State = $script:VmStates[$Name] }
    }
}
function Start-VM {
    param([string]$Name, [string]$ErrorAction)
    if ($Name -eq $BrokenVm) { throw 'Mock start failure' }
    $script:CallLog.Add("Start=$Name@$($script:Slept)")
    if ($Name -eq $StartWithoutRunningVm) { return }
    $script:VmStates[$Name] = 'Running'
}
function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
}
function Invoke-HyperVCleanup {
    param([string[]]$VmNames = @(), [string]$TaskName, [hashtable]$EmailConfig, [string]$Subject, [switch]$RestoreVms)
    $script:CallLog.Add('Cleanup')
}
function Send-LogByMail {
    param([string]$LogFilePath, [string]$Subject, [string]$SmtpServer, [int]$SmtpPort, [string]$SmtpFrom, [string]$SmtpTo, [string]$SmtpUser)
    $script:CallLog.Add('Email')
}
'@
        $suffix = @'

$emailConfig = @{ SendEmail = $true; SmtpServer = 's'; SmtpPort = 25; SmtpFrom = 'f'; SmtpTo = 't'; SmtpUser = 'u' }
$output = @(Invoke-VmShutdownFailure -VmNames @('DC01', 'SQL01', 'WEB01') -TaskName 'Task' -EmailConfig $emailConfig -RebootPending:$RebootPending)
return [pscustomobject]@{
    Output = $output
    Calls = @($script:CallLog)
    States = $script:VmStates
    Slept = $script:Slept
}
'@
        $script:RecoveryInvoker = [scriptblock]::Create((@(
            $prefix
            $definitions['Invoke-VmRestore'].Extent.Text
            $definitions['Restore-VmsAfterShutdownFailure'].Extent.Text
            $definitions['Invoke-VmShutdownFailure'].Extent.Text
            $suffix
        ) -join [Environment]::NewLine))

        $restoreSuffix = @'
$succeeded = Invoke-VmRestore -VmNames @('DC01', 'SQL01', 'WEB01')
return [pscustomobject]@{
    Succeeded = [bool]$succeeded
    Calls = @($script:CallLog)
    States = $script:VmStates
}
'@
        $script:RestoreInvoker = [scriptblock]::Create((@(
            $prefix
            $definitions['Invoke-VmRestore'].Extent.Text
            $restoreSuffix
        ) -join [Environment]::NewLine))
    }

    It 'accepts running VMs and verifies VMs started from Off' {
        $result = & $script:RestoreInvoker -VmStates @{ DC01 = 'Running'; SQL01 = 'Off'; WEB01 = 'Running' }
        $result.Succeeded | Should -BeTrue
        $result.Calls | Should -Contain 'Start=SQL01@0'
        $result.Calls | Should -Not -Contain 'Start=DC01@0'
        $result.Calls | Should -Not -Contain 'Start=WEB01@0'
    }

    It 'fails restore when a saved VM cannot be found or queried' {
        $result = & $script:RestoreInvoker -VmStates @{ DC01 = 'Off'; WEB01 = 'Running' }
        $result.Succeeded | Should -BeFalse
        $result.States['DC01'] | Should -Be 'Running'
        $result.Calls | Should -Contain 'Start=DC01@0'
    }

    It 'fails restore when Get-VM throws a query error' {
        $result = & $script:RestoreInvoker -VmStates @{ DC01 = 'Running'; SQL01 = 'Off'; WEB01 = 'Running' } -QueryBrokenVm 'SQL01'
        $result.Succeeded | Should -BeFalse
        $result.Calls | Should -Not -Contain 'Start=SQL01@0'
    }

    It 'fails restore when a VM does not reach Running after Start-VM' {
        $result = & $script:RestoreInvoker -VmStates @{ DC01 = 'Off'; SQL01 = 'Off'; WEB01 = 'Running' } -StartWithoutRunningVm 'SQL01'
        $result.Succeeded | Should -BeFalse
        $result.States['SQL01'] | Should -Be 'Off'
        $result.States['DC01'] | Should -Be 'Running'
    }

    It 'restarts stopped VMs at once while another VM hangs' {
        $result = & $script:RecoveryInvoker -VmStates @{ DC01 = 'Off'; SQL01 = 'Off'; WEB01 = 'Running' }
        $result.Calls | Should -Contain 'Start=DC01@0'
        $result.Calls | Should -Contain 'Start=SQL01@0'
        $result.Calls[-1] | Should -Be 'Cleanup'
        $result.Slept | Should -Be 60
        $result.Output.Count | Should -Be 0
    }

    It 'restarts a hanging VM that powers off after the timeout' {
        $result = & $script:RecoveryInvoker -VmStates @{ DC01 = 'Off'; SQL01 = 'Off'; WEB01 = 'Running' } -LateOffVm 'WEB01'
        $result.Calls | Should -Contain 'Start=WEB01@30'
        $result.States['WEB01'] | Should -Be 'Running'
        $result.Calls[-1] | Should -Be 'Cleanup'
    }

    It 'keeps task and state when a VM cannot be started' {
        $result = & $script:RecoveryInvoker -VmStates @{ DC01 = 'Off'; SQL01 = 'Off'; WEB01 = 'Running' } -BrokenVm 'SQL01'
        $result.States['DC01'] | Should -Be 'Running'
        $result.Calls | Should -Not -Contain 'Cleanup'
        $result.Calls[-1] | Should -Be 'Email'
    }

    It 'keeps task and state when a VM status is unknown' {
        $result = & $script:RecoveryInvoker -VmStates @{ DC01 = 'Off'; WEB01 = 'Running' }
        $result.Calls | Should -Not -Contain 'Cleanup'
        $result.Calls[-1] | Should -Be 'Email'
    }

    It 'keeps task and state when a VM query fails' {
        $result = & $script:RecoveryInvoker -VmStates @{ DC01 = 'Off'; SQL01 = 'Off'; WEB01 = 'Running' } -QueryBrokenVm 'SQL01'
        $result.Calls | Should -Not -Contain 'Cleanup'
        $result.Calls[-1] | Should -Be 'Email'
    }

    It 'preserves recovery state after restore when a host reboot is pending' {
        $result = & $script:RecoveryInvoker -VmStates @{ DC01 = 'Off'; SQL01 = 'Off'; WEB01 = 'Running' } -RebootPending
        $result.States['DC01'] | Should -Be 'Running'
        $result.States['SQL01'] | Should -Be 'Running'
        $result.Calls | Should -Not -Contain 'Cleanup'
        $result.Calls[-1] | Should -Be 'Email'
    }
}
