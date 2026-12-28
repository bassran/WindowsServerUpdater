Describe 'WUA result evaluation' {
    BeforeAll {
        $script:ScriptPaths = @{
            'WindowsUpdateFull.ps1' = Join-Path $PSScriptRoot '../WindowsUpdateFull.ps1'
            'Update-HyperVHost.ps1' = Join-Path $PSScriptRoot '../Update-HyperVHost.ps1'
        }
        $script:ParseErrors = @{}
        $script:Invokers = @{}
        $script:ScriptTexts = @{}
        $script:FunctionTexts = @{}

        foreach ($scriptName in $script:ScriptPaths.Keys) {
            $path = $script:ScriptPaths[$scriptName]
            $script:ScriptTexts[$scriptName] = Get-Content -LiteralPath $path -Raw
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
            $script:ParseErrors[$scriptName] = @($errors)

            $definitions = @{}
            foreach ($functionAst in $ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
            }, $true)) {
                $definitions[$functionAst.Name] = $functionAst
            }
            $script:FunctionTexts[$scriptName] = @{}
            foreach ($functionName in $definitions.Keys) {
                $script:FunctionTexts[$scriptName][$functionName] = $definitions[$functionName].Extent.Text
            }

            foreach ($requiredFunction in @(
                'ConvertTo-HResultText',
                'Get-WuaSingleResultClassification',
                'Get-WuaOperationOutcome',
                'Get-FailedUpdateIds',
                'Clear-WindowsUpdateCache',
                'New-WuaUpdateResult'
            )) {
                if (-not $definitions.ContainsKey($requiredFunction)) {
                    throw "Missing function $requiredFunction in $scriptName"
                }
            }

            $classificationInvoker = [scriptblock]::Create(@(
                'param($HResult, $ResultCode)'
                $definitions['Get-WuaSingleResultClassification'].Extent.Text
                'Get-WuaSingleResultClassification -HResult $HResult -ResultCode $ResultCode'
            ) -join [Environment]::NewLine)

            $outcomeInvoker = [scriptblock]::Create(@(
                'param($HResult, $ResultCode, $UpdateResults, $ResultCodeProperty, $HResultProperty)'
                $definitions['Get-WuaSingleResultClassification'].Extent.Text
                $definitions['Get-WuaOperationOutcome'].Extent.Text
                'Get-WuaOperationOutcome -HResult $HResult -ResultCode $ResultCode -UpdateResults $UpdateResults -ResultCodeProperty $ResultCodeProperty -HResultProperty $HResultProperty'
            ) -join [Environment]::NewLine)

            $hresultInvoker = [scriptblock]::Create(@(
                'param($HResult)'
                $definitions['ConvertTo-HResultText'].Extent.Text
                'ConvertTo-HResultText -HResult $HResult'
            ) -join [Environment]::NewLine)

            $resultInvoker = [scriptblock]::Create(@(
                'param($PreviewOnly)'
                $definitions['New-WuaUpdateResult'].Extent.Text
                'New-WuaUpdateResult -PreviewOnly $PreviewOnly'
            ) -join [Environment]::NewLine)

            $failedIdsInvoker = [scriptblock]::Create(@(
                'param($UpdateResult)'
                $definitions['Get-WuaSingleResultClassification'].Extent.Text
                $definitions['Get-FailedUpdateIds'].Extent.Text
                'Get-FailedUpdateIds -UpdateResult $UpdateResult'
            ) -join [Environment]::NewLine)

            $script:Invokers[$scriptName] = @{
                Classification = $classificationInvoker
                Outcome = $outcomeInvoker
                HResult = $hresultInvoker
                NewResult = $resultInvoker
                FailedIds = $failedIdsInvoker
            }
        }

        function New-MockOperationUpdate {
            param(
                [object]$ResultCode,
                [object]$HResult = 0,
                [string]$ResultCodeProperty = 'InstallResultCode',
                [string]$HResultProperty = 'InstallHResult'
            )
            $properties = [ordered]@{
                Title = 'Mock update'
                UpdateID = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
            }
            $properties[$ResultCodeProperty] = $ResultCode
            $properties[$HResultProperty] = $HResult
            return [pscustomobject]$properties
        }
    }

    It 'has no parser errors' {
        foreach ($scriptName in $script:ScriptPaths.Keys) {
            @($script:ParseErrors[$scriptName]).Count | Should -Be 0 -Because $scriptName
        }
    }

    It 'treats positive WUA success HRESULTs as successful' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $classification = & $script:Invokers[$scriptName].Classification 2359301 2
            $classification | Should -Be 'Succeeded' -Because $scriptName
        }
    }

    It 'rejects a negative HRESULT even when ResultCode says succeeded' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $classification = & $script:Invokers[$scriptName].Classification -1 2
            $classification | Should -Be 'Failed' -Because $scriptName
        }
    }

    It 'handles positive WUA warning and pending HRESULTs conservatively' {
        foreach ($scriptName in $script:Invokers.Keys) {
            (& $script:Invokers[$scriptName].Classification 2359299 2) | Should -Be 'Warning' -Because $scriptName
            (& $script:Invokers[$scriptName].Classification 2359300 2) | Should -Be 'Unknown' -Because $scriptName
            (& $script:Invokers[$scriptName].Classification 2367509 2) | Should -Be 'InProgress' -Because $scriptName
        }
    }

    It 'maps all OperationResultCode values conservatively' {
        $expected = @{
            0 = 'Unknown'
            1 = 'InProgress'
            2 = 'Succeeded'
            3 = 'Warning'
            4 = 'Failed'
            5 = 'Aborted'
            99 = 'Unknown'
        }
        foreach ($scriptName in $script:Invokers.Keys) {
            foreach ($resultCode in $expected.Keys) {
                $classification = & $script:Invokers[$scriptName].Classification 0 $resultCode
                $classification | Should -Be $expected[$resultCode] -Because "$scriptName ResultCode=$resultCode"
            }
            (& $script:Invokers[$scriptName].Classification $null 2) | Should -Be 'Unknown' -Because $scriptName
            (& $script:Invokers[$scriptName].Classification 0 $null) | Should -Be 'Unknown' -Because $scriptName
        }
    }

    It 'formats HRESULTs as eight-digit hexadecimal values' {
        foreach ($scriptName in $script:Invokers.Keys) {
            (& $script:Invokers[$scriptName].HResult 2359301) | Should -Be '0x00240005' -Because $scriptName
            (& $script:Invokers[$scriptName].HResult -1) | Should -Be '0xFFFFFFFF' -Because $scriptName
            (& $script:Invokers[$scriptName].HResult $null) | Should -Be 'n/a' -Because $scriptName
        }
    }

    It 'accepts an operation only when overall and every update succeeded' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $updates = @(
                New-MockOperationUpdate -ResultCode 2
                New-MockOperationUpdate -ResultCode 2
            )
            $outcome = & $script:Invokers[$scriptName].Outcome 0 2 $updates 'InstallResultCode' 'InstallHResult'
            $outcome.Outcome | Should -Be 'Succeeded' -Because $scriptName
            $outcome.ExitCode | Should -Be 0 -Because $scriptName
            $outcome.SucceededCount | Should -Be 2 -Because $scriptName
        }
    }

    It 'reports partial success and counts only successful updates' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $updates = @(
                New-MockOperationUpdate -ResultCode 2
                New-MockOperationUpdate -ResultCode 4 -HResult -1
            )
            $outcome = & $script:Invokers[$scriptName].Outcome 0 2 $updates 'InstallResultCode' 'InstallHResult'
            $outcome.Outcome | Should -Be 'PartialSuccess' -Because $scriptName
            $outcome.ExitCode | Should -Be 1 -Because $scriptName
            $outcome.SucceededCount | Should -Be 1 -Because $scriptName
            $outcome.FailedCount | Should -Be 1 -Because $scriptName
        }
    }

    It 'reports failure when no update succeeded' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $updates = @(
                New-MockOperationUpdate -ResultCode 4 -HResult -1
                New-MockOperationUpdate -ResultCode 4 -HResult -1
            )
            $outcome = & $script:Invokers[$scriptName].Outcome 0 4 $updates 'InstallResultCode' 'InstallHResult'
            $outcome.Outcome | Should -Be 'Failed' -Because $scriptName
            $outcome.ExitCode | Should -Be 1 -Because $scriptName
            $outcome.SucceededCount | Should -Be 0 -Because $scriptName
        }
    }

    It 'does not count SucceededWithErrors as fully installed' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $updates = @(
                New-MockOperationUpdate -ResultCode 2
                New-MockOperationUpdate -ResultCode 3
            )
            $outcome = & $script:Invokers[$scriptName].Outcome 0 2 $updates 'InstallResultCode' 'InstallHResult'
            $outcome.Outcome | Should -Be 'PartialSuccess' -Because $scriptName
            $outcome.ExitCode | Should -Be 3 -Because $scriptName
            $outcome.SucceededCount | Should -Be 1 -Because $scriptName
            $outcome.WarningCount | Should -Be 1 -Because $scriptName
        }
    }

    It 'returns Unknown for missing individual results' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $updates = @(
                New-MockOperationUpdate -ResultCode $null -HResult $null
            )
            $outcome = & $script:Invokers[$scriptName].Outcome 0 2 $updates 'InstallResultCode' 'InstallHResult'
            $outcome.Outcome | Should -Be 'Unknown' -Because $scriptName
            $outcome.ExitCode | Should -Be 3 -Because $scriptName
            $outcome.UnknownCount | Should -Be 1 -Because $scriptName
        }
    }

    It 'prioritizes an in-progress result over other outcomes' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $updates = @(
                New-MockOperationUpdate -ResultCode 4 -HResult -1
                New-MockOperationUpdate -ResultCode 1
            )
            $outcome = & $script:Invokers[$scriptName].Outcome 0 2 $updates 'InstallResultCode' 'InstallHResult'
            $outcome.Outcome | Should -Be 'InProgress' -Because $scriptName
            $outcome.ExitCode | Should -Be 4 -Because $scriptName
        }
    }

    It 'maps an aborted operation to exit code 1' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $outcome = & $script:Invokers[$scriptName].Outcome 0 5 @() 'InstallResultCode' 'InstallHResult'
            $outcome.Outcome | Should -Be 'Aborted' -Because $scriptName
            $outcome.ExitCode | Should -Be 1 -Because $scriptName
        }
    }

    It 'does not let a failed overall result pass because updates succeeded' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $updates = @(
                New-MockOperationUpdate -ResultCode 2
            )
            $outcome = & $script:Invokers[$scriptName].Outcome -1 2 $updates 'InstallResultCode' 'InstallHResult'
            $outcome.Outcome | Should -Be 'PartialSuccess' -Because $scriptName
            $outcome.ExitCode | Should -Be 1 -Because $scriptName
        }
    }

    It 'creates a structured result with safe defaults' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $result = & $script:Invokers[$scriptName].NewResult $false
            $result.Outcome | Should -Be 'NotStarted' -Because $scriptName
            $result.ExitCode | Should -Be 3 -Because $scriptName
            $result.Installed | Should -Be 0 -Because $scriptName
            $result.RebootRequired | Should -BeFalse -Because $scriptName
            $result.SearchWarningCount | Should -Be 0 -Because $scriptName
            @($result.UpdateResults).Count | Should -Be 0 -Because $scriptName
        }
    }

    It 'uses individual WUA results instead of counting selected updates' {
        foreach ($scriptName in $script:ScriptPaths.Keys) {
            $jobText = $script:FunctionTexts[$scriptName]['Invoke-WuaUpdateJob']
            $jobText | Should -Match 'GetUpdateResult' -Because $scriptName
            $jobText | Should -Not -Match 'installedCount\s*=\s*\[int\]\$selectedUpdates\.Count' -Because $scriptName
            $script:ScriptTexts[$scriptName] | Should -Match 'if \(\$updateResult\.ExitCode -ne 0\)' -Because $scriptName
        }
    }

    It 'blocks automatic continuation after an unclear WUA state' {
        foreach ($scriptName in $script:ScriptPaths.Keys) {
            $script:ScriptTexts[$scriptName] | Should -Match 'UpdateTimeout' -Because $scriptName
            $script:ScriptTexts[$scriptName] | Should -Match 'automatischer Lauf blockiert' -Because $scriptName
        }
    }

    It 'collects only failed or aborted update IDs for the retry' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $updateResult = [pscustomobject]@{
                UpdateResults = @(
                    [pscustomobject]@{ UpdateID = 'id-failed'; InstallHResult = -1; InstallResultCode = 4 }
                    [pscustomobject]@{ UpdateID = 'id-ok'; InstallHResult = 0; InstallResultCode = 2 }
                    [pscustomobject]@{ UpdateID = 'id-aborted'; InstallHResult = 0; InstallResultCode = 5 }
                    [pscustomobject]@{ UpdateID = 'id-warning'; InstallHResult = 2359299; InstallResultCode = 2 }
                    [pscustomobject]@{ UpdateID = 'id-failed'; InstallHResult = -1; InstallResultCode = 4 }
                )
            }
            $ids = @(& $script:Invokers[$scriptName].FailedIds $updateResult)
            $ids.Count | Should -Be 2 -Because $scriptName
            $ids | Should -Contain 'id-failed' -Because $scriptName
            $ids | Should -Contain 'id-aborted' -Because $scriptName
        }
    }

    It 'returns no retry IDs without failed per-update results' {
        foreach ($scriptName in $script:Invokers.Keys) {
            @(& $script:Invokers[$scriptName].FailedIds $null).Count | Should -Be 0 -Because $scriptName
            $updateResult = [pscustomobject]@{
                UpdateResults = @(
                    [pscustomobject]@{ UpdateID = 'id-ok'; InstallHResult = 0; InstallResultCode = 2 }
                )
            }
            @(& $script:Invokers[$scriptName].FailedIds $updateResult).Count | Should -Be 0 -Because $scriptName
        }
    }
}

Describe 'Update cache clearing' {
    BeforeAll {
        $script:Root = Join-Path $PSScriptRoot '..'
        $script:CacheInvokers = @{}
        foreach ($scriptName in @('WindowsUpdateFull.ps1', 'Update-HyperVHost.ps1')) {
            $path = Join-Path $script:Root $scriptName
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
            if (@($errors).Count -gt 0) {
                throw "Parser errors in ${scriptName}: $errors"
            }
            $definition = $ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Clear-WindowsUpdateCache'
            }, $true) | Select-Object -First 1
            if ($null -eq $definition) {
                throw "Missing function Clear-WindowsUpdateCache in $scriptName"
            }

            $prefix = @'
param([bool]$ServiceRunning = $true, [bool]$CacheExists = $true, [switch]$FailRemove)
$script:CallLog = [System.Collections.Generic.List[string]]::new()
$env:windir = 'C:\Windows'
function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $script:CallLog.Add("Log=$Level")
}
function Get-Service {
    [CmdletBinding()]
    param([string]$Name)
    $script:CallLog.Add("GetService=$Name")
    $status = if ($ServiceRunning) { 'Running' } else { 'Stopped' }
    return [pscustomobject]@{ Name = $Name; Status = $status }
}
function Stop-Service {
    [CmdletBinding()]
    param([string]$Name, [switch]$Force)
    $script:CallLog.Add("Stop=$Name")
}
function Start-Service {
    [CmdletBinding()]
    param([string]$Name)
    $script:CallLog.Add("Start=$Name")
}
function Test-Path {
    param([string]$LiteralPath)
    return $CacheExists
}
function Get-ChildItem {
    [CmdletBinding()]
    param([string]$LiteralPath, [switch]$Force)
    $script:CallLog.Add('ListCache')
    return @([pscustomobject]@{ FullName = 'C:\Windows\SoftwareDistribution\Download\mock' })
}
function Remove-Item {
    [CmdletBinding()]
    param(
        [Parameter(ValueFromPipeline = $true)][object]$InputObject,
        [switch]$Recurse,
        [switch]$Force
    )
    $script:CallLog.Add('ClearCache')
    if ($FailRemove) { throw 'Mock remove failure' }
}
'@
            $suffix = @'
Clear-WindowsUpdateCache
return [pscustomobject]@{
    Calls = @($script:CallLog)
}
'@
            $script:CacheInvokers[$scriptName] = [scriptblock]::Create(
                $prefix + [Environment]::NewLine +
                $definition.Extent.Text + [Environment]::NewLine +
                $suffix
            )
        }
    }

    It 'stops the update services, clears the download cache and restarts the services' {
        foreach ($scriptName in $script:CacheInvokers.Keys) {
            $result = & $script:CacheInvokers[$scriptName]
            $result.Calls | Should -Contain 'Stop=wuauserv' -Because $scriptName
            $result.Calls | Should -Contain 'Stop=bits' -Because $scriptName
            $result.Calls | Should -Contain 'ClearCache' -Because $scriptName
            $result.Calls | Should -Contain 'Start=wuauserv' -Because $scriptName
            $result.Calls | Should -Contain 'Start=bits' -Because $scriptName
            $result.Calls.IndexOf('Stop=wuauserv') | Should -BeLessThan $result.Calls.IndexOf('ClearCache') -Because $scriptName
            $result.Calls.IndexOf('ClearCache') | Should -BeLessThan $result.Calls.IndexOf('Start=wuauserv') -Because $scriptName
        }
    }

    It 'does not stop or restart services that were already stopped' {
        foreach ($scriptName in $script:CacheInvokers.Keys) {
            $result = & $script:CacheInvokers[$scriptName] -ServiceRunning $false
            ($result.Calls -contains 'Stop=wuauserv') | Should -BeFalse -Because $scriptName
            ($result.Calls -contains 'Start=wuauserv') | Should -BeFalse -Because $scriptName
            $result.Calls | Should -Contain 'ClearCache' -Because $scriptName
        }
    }

    It 'restarts stopped services even when clearing the cache fails' {
        foreach ($scriptName in $script:CacheInvokers.Keys) {
            $result = & $script:CacheInvokers[$scriptName] -FailRemove
            $result.Calls | Should -Contain 'Stop=wuauserv' -Because $scriptName
            $result.Calls | Should -Contain 'Start=wuauserv' -Because $scriptName
            $result.Calls | Should -Contain 'Start=bits' -Because $scriptName
        }
    }
}
