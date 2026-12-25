Describe 'Hyper-V cleanup' {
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
param([switch]$FailTaskRemoval)
$script:CallLog = [System.Collections.Generic.List[string]]::new()
$script:LogFile = 'C:\Scripts\Logs\test.log'
function Invoke-VmRestore {
    param([string[]]$VmNames)
    $script:CallLog.Add("Restore=$($VmNames -join ';')")
}
function Remove-ResumeTask {
    param([string]$TaskName)
    $script:CallLog.Add('RemoveTask')
    if ($FailTaskRemoval) { throw 'Mock task removal failure' }
}
function Remove-UpdateState {
    $script:CallLog.Add('RemoveState')
}
function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
}
function Send-LogByMail {
    param([string]$LogFilePath, [string]$Subject, [string]$SmtpServer, [int]$SmtpPort, [string]$SmtpFrom, [string]$SmtpTo, [string]$SmtpUser)
    $script:CallLog.Add('Email')
}
'@
        $suffix = @'

Invoke-HyperVCleanup -VmNames @('VM1') -RestoreVms -TaskName 'Task' -EmailConfig @{ SendEmail = $false } -Subject 'Test'
return @($script:CallLog)
'@
        $script:CleanupInvoker = [scriptblock]::Create(
            $prefix + [Environment]::NewLine +
            $definitions['Invoke-HyperVCleanup'].Extent.Text + [Environment]::NewLine +
            $suffix
        )
    }

    It 'removes task and state after successful task removal' {
        $calls = & $script:CleanupInvoker
        $calls | Should -Contain 'Restore=VM1'
        $calls | Should -Contain 'RemoveTask'
        $calls | Should -Contain 'RemoveState'
    }

    It 'preserves state when task removal fails' {
        $calls = & $script:CleanupInvoker -FailTaskRemoval
        $calls | Should -Contain 'Restore=VM1'
        $calls | Should -Contain 'RemoveTask'
        $calls | Should -Not -Contain 'RemoveState'
    }
}
