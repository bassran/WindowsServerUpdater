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

            $script:Invokers[$scriptName] = @{
                Classification = $classificationInvoker
                Outcome = $outcomeInvoker
                HResult = $hresultInvoker
                NewResult = $resultInvoker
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
}
