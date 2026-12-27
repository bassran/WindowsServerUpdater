Describe 'WUA job timing diagnostics' {
    BeforeAll {
        $script:Invokers = @{}
        foreach ($scriptName in @('WindowsUpdateFull.ps1', 'Update-HyperVHost.ps1')) {
            $path = Join-Path (Join-Path $PSScriptRoot '..') $scriptName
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

            $prefix = @'
param([bool]$WaitSucceeds)
$script:Logs = [System.Collections.Generic.List[string]]::new()
$script:ReceiveResult = [pscustomobject]@{
    Outcome = 'Succeeded'
    ExitCode = 0
    Message = ''
    RebootRequired = $false
}
function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
    $script:Logs.Add("[$Level] $Message")
}
function Get-UpdatePropertyValue { }
function Get-UpdatePolicyDecision { }
function Get-WuaSingleResultClassification { }
function Get-WuaOperationOutcome { }
function New-WuaUpdateResult {
    param($PreviewOnly)
    return [pscustomobject]@{
        Outcome = 'NotStarted'
        ExitCode = 3
        Message = ''
        RebootRequired = $false
    }
}
function Start-Job {
    param($Name, $ScriptBlock, $ArgumentList)
    return [pscustomobject]@{ Id = 42; State = 'Running' }
}
function Wait-Job {
    param($Job, [int]$Timeout)
    if ($WaitSucceeds) {
        $Job.State = 'Completed'
        return $Job
    }
    return $null
}
function Receive-Job {
    param($Job, $ErrorAction)
    return $script:ReceiveResult
}
function Remove-Job {
    param($Job, [switch]$Force, $ErrorAction)
}
'@
            $suffix = @'
$result = Invoke-WuaUpdateJob -Filter 'IsInstalled=0' -TimeoutSeconds 7200 -DownloadOnly
return [pscustomobject]@{
    Result = $result
    Logs = @($script:Logs)
}
'@
            $script:Invokers[$scriptName] = [scriptblock]::Create(
                $prefix + [Environment]::NewLine +
                $definitions['Invoke-WuaUpdateJob'].Extent.Text + [Environment]::NewLine +
                $suffix
            )
        }
    }

    It 'logs start and wait durations when the job times out' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $result = & $script:Invokers[$scriptName] -WaitSucceeds $false
            $result.Result.ExitCode | Should -Be 4 -Because $scriptName
            $logText = $result.Logs -join "`n"
            $logText | Should -Match 'Start-Job-Dauer=' -Because $scriptName
            $logText | Should -Match 'Wait-Job-Dauer=' -Because $scriptName
            $logText | Should -Match 'Done=False; JobState=Running' -Because $scriptName
        }
    }

    It 'logs start and wait durations when the job succeeds' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $result = & $script:Invokers[$scriptName] -WaitSucceeds $true
            $result.Result.ExitCode | Should -Be 0 -Because $scriptName
            $logText = $result.Logs -join "`n"
            $logText | Should -Match 'Start-Job-Dauer=' -Because $scriptName
            $logText | Should -Match 'Wait-Job-Dauer=' -Because $scriptName
            $logText | Should -Match 'Done=True; JobState=Completed' -Because $scriptName
        }
    }
}
