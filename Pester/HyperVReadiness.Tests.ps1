Describe 'Hyper-V readiness' {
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

        $prefix = @'
param(
    [int]$TimeoutSeconds = 300,
    [int]$PollSeconds = 0,
    [int]$FailuresBeforeSuccess = 0,
    [string]$ServiceStatus = 'Running',
    [switch]$QueryFails,
    [switch]$VmMissing
)
$script:Attempt = 0
$script:Slept = 0
function Get-Service {
    param([string]$Name, [string]$ErrorAction)
    $script:Attempt++
    if ($script:Attempt -le $FailuresBeforeSuccess) { throw 'Mock not ready' }
    if ($ServiceStatus -eq 'Missing') { throw 'Mock service missing' }
    return [pscustomobject]@{ Status = $ServiceStatus }
}
function Get-VM {
    param([string]$Name, [string]$ErrorAction)
    if ($QueryFails) { throw 'Mock query failure' }
    if ($VmMissing) { return $null }
    return [pscustomobject]@{ Name = $Name; State = 'Off' }
}
function Start-Sleep {
    param([int]$Seconds)
    $script:Slept += $Seconds
    if ($Seconds -gt 0) { [System.Threading.Thread]::Sleep($Seconds * 1000) }
}
function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
}
'@
        $suffix = @'
$succeeded = Wait-ForHyperVReady -TimeoutSeconds $TimeoutSeconds -RequiredVmNames @('VM1') -PollSeconds $PollSeconds
return [pscustomobject]@{
    Succeeded = [bool]$succeeded
    Attempts = $script:Attempt
    Slept = $script:Slept
}
'@
        $script:ReadinessInvoker = [scriptblock]::Create(
            $prefix + [Environment]::NewLine +
            $definitions['Wait-ForHyperVReady'].Extent.Text + [Environment]::NewLine +
            $suffix
        )
        $script:WaitFunctionText = $definitions['Wait-ForHyperVReady'].Extent.Text
        $script:RegisterFunctionText = $definitions['Register-HyperVResumeTask'].Extent.Text
    }

    It 'accepts Hyper-V when the service and saved VM are immediately available' {
        $result = & $script:ReadinessInvoker
        $result.Succeeded | Should -BeTrue
        $result.Attempts | Should -Be 1
    }

    It 'retries until Hyper-V becomes ready' {
        $result = & $script:ReadinessInvoker -TimeoutSeconds 5 -FailuresBeforeSuccess 2
        $result.Succeeded | Should -BeTrue
        $result.Attempts | Should -Be 3
    }

    It 'stops retrying at the configured deadline' {
        $result = & $script:ReadinessInvoker -TimeoutSeconds 1 -PollSeconds 1 -QueryFails
        $result.Succeeded | Should -BeFalse
        $result.Attempts | Should -Be 2
        $result.Slept | Should -Be 1
    }

    It 'does not treat a missing saved VM as ready' {
        $result = & $script:ReadinessInvoker -TimeoutSeconds 0 -VmMissing
        $result.Succeeded | Should -BeFalse
    }

    It 'does not start or bypass a stopped vmms service' {
        $result = & $script:ReadinessInvoker -TimeoutSeconds 0 -ServiceStatus 'Stopped'
        $result.Succeeded | Should -BeFalse
        $script:WaitFunctionText | Should -Not -Match 'Start-Service'
    }

    It 'forwards the readiness timeout to the resume task' {
        $script:RegisterFunctionText | Should -Match 'HyperVReadyTimeoutSeconds\s*=\s*\$HyperVReadyTimeoutSeconds'
    }
}
