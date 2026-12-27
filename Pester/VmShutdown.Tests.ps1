Describe 'Hyper-V VM shutdown' {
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
    [string[]]$VmNames,
    [string[]]$OffVms = @(),
    [switch]$LeaveJobsRunning,
    [switch]$AllowForce,
    [switch]$WhatIf
)
$script:VmStates = @{}
foreach ($name in $VmNames) { $script:VmStates[$name] = 'Running' }
$script:StartCalls = [System.Collections.Generic.List[string]]::new()
$script:HardStopCalls = [System.Collections.Generic.List[string]]::new()
$script:WaitCalls = [System.Collections.Generic.List[int]]::new()
$script:Jobs = [System.Collections.Generic.List[object]]::new()
$script:LogFile = 'C:\Scripts\Logs\test.log'
function Get-VM {
    param([string]$Name, [string]$ErrorAction)
    if ([string]::IsNullOrWhiteSpace($Name)) {
        return @($script:VmStates.GetEnumerator() | ForEach-Object {
            [pscustomobject]@{ Name = $_.Key; State = $_.Value }
        })
    }
    if ($script:VmStates.ContainsKey($Name)) {
        return [pscustomobject]@{ Name = $Name; State = $script:VmStates[$Name] }
    }
    return $null
}
function Stop-VM {
    param(
        [string]$Name,
        [switch]$AsJob,
        [switch]$TurnOff,
        [switch]$Force,
        [switch]$Confirm,
        [string]$ErrorAction
    )
    if ($AsJob) {
        [void]$script:StartCalls.Add($Name)
        $job = [pscustomobject]@{ Name = $Name; State = 'Running' }
        [void]$script:Jobs.Add($job)
        return $job
    }
    [void]$script:HardStopCalls.Add($Name)
    $script:VmStates[$Name] = 'Off'
}
function Wait-Job {
    param([object]$Job, [int]$Timeout, [string]$ErrorAction)
    [void]$script:WaitCalls.Add($script:Jobs.Count)
    if (-not $LeaveJobsRunning) {
        foreach ($job in $script:Jobs) {
            $job.State = 'Completed'
            $script:VmStates[$job.Name] = 'Off'
        }
    }
    else {
        foreach ($name in $OffVms) { $script:VmStates[$name] = 'Off' }
    }
}
function Stop-Job {
    param([object]$Job, [string]$ErrorAction)
    $Job.State = 'Stopped'
}
function Remove-Job {
    param([object]$Job, [switch]$Force, [string]$ErrorAction)
}
function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
}
function Send-LogByMail {
    param([string]$LogFilePath, [string]$Subject, [string]$SmtpServer, [int]$SmtpPort, [string]$SmtpFrom, [string]$SmtpTo, [string]$SmtpUser)
}
'@
        $suffix = @'

$exitCode = 0
$errorMessage = ''
$stoppedVms = @()
try {
    $stoppedVms = @(Invoke-VmShutdown -TimeoutSeconds 30 -AllowForceVmShutdown:$AllowForce -EmailConfig @{ SendEmail = $false } -WhatIf:$WhatIf)
}
catch {
    $exitCode = 1
    $errorMessage = $_.Exception.Message
}
return [pscustomobject]@{
    ExitCode = $exitCode
    ErrorMessage = $errorMessage
    StoppedVms = @($stoppedVms)
    StartCalls = @($script:StartCalls)
    HardStopCalls = @($script:HardStopCalls)
    WaitCalls = @($script:WaitCalls)
}
'@
        $script:ShutdownInvoker = [scriptblock]::Create(
            $prefix + [Environment]::NewLine +
            $definitions['Invoke-VmShutdown'].Extent.Text + [Environment]::NewLine +
            $suffix
        )
    }

    It 'starts all guest shutdowns before one shared wait' {
        $result = & $script:ShutdownInvoker -VmNames @('VM1', 'VM2', 'VM3')
        $result.ExitCode | Should -Be 0 -Because $result.ErrorMessage
        $result.StartCalls.Count | Should -Be 3
        $result.WaitCalls.Count | Should -Be 1
        $result.WaitCalls[0] | Should -Be 3
        $result.HardStopCalls.Count | Should -Be 0
        $result.StoppedVms.Count | Should -Be 3
        $result.StoppedVms | Should -Contain 'VM1'
        $result.StoppedVms | Should -Contain 'VM2'
        $result.StoppedVms | Should -Contain 'VM3'
    }

    It 'accepts an Off VM even when its job is still running' {
        $result = & $script:ShutdownInvoker -VmNames @('VM1') -OffVms @('VM1') -LeaveJobsRunning
        $result.ExitCode | Should -Be 0
        $result.ErrorMessage | Should -Be ''
        $result.HardStopCalls.Count | Should -Be 0
    }

    It 'fails closed after a real timeout without force' {
        $result = & $script:ShutdownInvoker -VmNames @('VM1') -LeaveJobsRunning
        $result.ExitCode | Should -Be 1
        $result.ErrorMessage | Should -Match 'Timeout'
        $result.ErrorMessage | Should -Match 'abgebrochen'
        $result.HardStopCalls.Count | Should -Be 0
    }

    It 'hard-stops only after a real timeout when force is allowed' {
        $result = & $script:ShutdownInvoker -VmNames @('VM1') -LeaveJobsRunning -AllowForce
        $result.ExitCode | Should -Be 0
        $result.HardStopCalls | Should -Contain 'VM1'
        $result.StoppedVms | Should -Be @('VM1')
    }
}
