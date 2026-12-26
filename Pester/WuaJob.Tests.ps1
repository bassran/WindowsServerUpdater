class MockWuaUpdate {
    [string]$Title
    [object]$Identity
    [string[]]$KBArticleIDs
    [object[]]$Categories
    [bool]$IsBeta
    [bool]$EulaAccepted = $true

    [void] AcceptEula() {
        $this.EulaAccepted = $true
    }
}

class MockWuaResult {
    [int]$HResult
    [int]$ResultCode
    [bool]$RebootRequired
}

class MockWuaSearchResult {
    [int]$ResultCode
    [object[]]$Updates
    [object[]]$Warnings
}

class MockWuaOperationResult {
    [int]$HResult
    [int]$ResultCode
    [bool]$RebootRequired
    [object[]]$Results

    [object] GetUpdateResult([int]$Index) {
        return $this.Results[$Index]
    }
}

class MockWuaSearcher {
    [bool]$Online
    [object]$SearchResult

    [object] Search([string]$Filter) {
        return $this.SearchResult
    }
}

class MockWuaDownloader {
    [object]$Updates
    [object]$DownloadResult
    [int]$DownloadCallCount

    [object] Download() {
        $this.DownloadCallCount++
        return $this.DownloadResult
    }
}

class MockWuaInstaller {
    [object]$Updates
    [object]$InstallResult
    [int]$InstallCallCount

    [object] Install() {
        $this.InstallCallCount++
        return $this.InstallResult
    }
}

class MockWuaSession {
    [object]$Searcher
    [object]$Downloader
    [object]$Installer

    [object] CreateUpdateSearcher() {
        return $this.Searcher
    }

    [object] CreateUpdateDownloader() {
        return $this.Downloader
    }

    [object] CreateUpdateInstaller() {
        return $this.Installer
    }
}

Describe 'WUA job orchestration' {
    BeforeAll {
        $script:Root = Join-Path $PSScriptRoot '..'
        $script:JobInvokers = @{}
        $script:JobScripts = @{}
        $script:JobFunctionTexts = @{}
        $script:PolicyInitializationTexts = @{}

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

            $script:JobFunctionTexts[$scriptName] = $definitions['Invoke-WuaUpdateJob'].Extent.Text
            $startJob = $definitions['Invoke-WuaUpdateJob'].FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Start-Job'
            }, $true) | Select-Object -First 1
            $elements = @($startJob.CommandElements)
            $jobScriptText = $null
            for ($i = 0; $i -lt $elements.Count - 1; $i++) {
                if ($elements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and
                    $elements[$i].ParameterName -eq 'ScriptBlock') {
                    $jobScriptText = $elements[$i + 1].Extent.Text
                    break
                }
            }
            if ([string]::IsNullOrWhiteSpace($jobScriptText)) {
                throw "Could not extract job scriptblock from $scriptName"
            }
            $jobScriptText = $jobScriptText.Trim()
            if ($jobScriptText.StartsWith('{') -and $jobScriptText.EndsWith('}')) {
                $jobScriptText = $jobScriptText.Substring(1, $jobScriptText.Length - 2)
            }
            $script:JobScripts[$scriptName] = [scriptblock]::Create($jobScriptText)

            $prefix = @'
param($Filter, [bool]$PreviewOnly, [bool]$DownloadOnly = $false, [string[]]$RequiredUpdateIds = @(), [bool]$SkipDownload = $false, [string]$PolicyInitializationText = '', $MockSession, [scriptblock]$JobScript)
function New-Object {
    param([string]$ComObject)
    if ($ComObject -eq 'Microsoft.Update.Session') {
        return $MockSession
    }
    if ($ComObject -eq 'Microsoft.Update.UpdateColl') {
        $collection = [System.Collections.Generic.List[object]]::new()
        return ,$collection
    }
    throw "Unexpected ComObject: $ComObject"
}
'@
            $functionText = @(
                $definitions['Get-UpdatePropertyValue'].Extent.Text
                $definitions['Get-UpdatePolicyDecision'].Extent.Text
                $definitions['Get-WuaSingleResultClassification'].Extent.Text
                $definitions['Get-WuaOperationOutcome'].Extent.Text
                $definitions['New-WuaUpdateResult'].Extent.Text
            ) -join [Environment]::NewLine
            $script:PolicyInitializationTexts[$scriptName] = $functionText
            $suffix = @'
& $JobScript $Filter $PreviewOnly $DownloadOnly ($RequiredUpdateIds -join ',') $SkipDownload $PolicyInitializationText
'@
            $script:JobInvokers[$scriptName] = [scriptblock]::Create(
                $prefix + [Environment]::NewLine + $functionText + [Environment]::NewLine + $suffix
            )
        }

        function New-MockWuaSession {
            param(
                [int[]]$DownloadCodes = @(2, 2),
                [int[]]$InstallCodes = @(2, 2),
                [int]$SearchCode = 2,
                [int]$DownloadOverallCode = 2,
                [int]$InstallOverallCode = 2,
                [object[]]$SearchWarnings = @(),
                [int]$DownloadOverallHResult = 0,
                [int]$InstallOverallHResult = 0,
                [bool]$OverallRebootRequired = $false,
                [bool]$FirstUpdateRebootRequired = $false
            )

            $updates = @()
            $downloadResults = @()
            $installResults = @()
            for ($i = 0; $i -lt 2; $i++) {
                $update = [MockWuaUpdate]::new()
                $update.Title = "Security Update $i"
                $update.Identity = [pscustomobject]@{
                    UpdateID = if ($i -eq 0) { '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111' } else { '9f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f222' }
                    RevisionNumber = 1
                }
                $update.KBArticleIDs = @("501234$i")
                $update.Categories = @([pscustomobject]@{ Name = 'Security Updates' })
                $update.IsBeta = $false
                $updates += $update

                $downloadResult = [MockWuaResult]::new()
                $downloadResult.HResult = if ($DownloadCodes[$i] -eq 4) { -1 } else { 0 }
                $downloadResult.ResultCode = $DownloadCodes[$i]
                $downloadResults += $downloadResult

                $installResult = [MockWuaResult]::new()
                $installResult.HResult = if ($InstallCodes[$i] -eq 4) { -1 } else { 0 }
                $installResult.ResultCode = $InstallCodes[$i]
                $installResult.RebootRequired = ($i -eq 0 -and $FirstUpdateRebootRequired)
                $installResults += $installResult
            }

            $searchResult = [MockWuaSearchResult]::new()
            $searchResult.ResultCode = $SearchCode
            $searchResult.Updates = $updates
            $searchResult.Warnings = $SearchWarnings

            $downloadResult = [MockWuaOperationResult]::new()
            $downloadResult.HResult = $DownloadOverallHResult
            $downloadResult.ResultCode = $DownloadOverallCode
            $downloadResult.Results = $downloadResults

            $installResult = [MockWuaOperationResult]::new()
            $installResult.HResult = $InstallOverallHResult
            $installResult.ResultCode = $InstallOverallCode
            $installResult.RebootRequired = $OverallRebootRequired
            $installResult.Results = $installResults

            $searcher = [MockWuaSearcher]::new()
            $searcher.SearchResult = $searchResult
            $downloader = [MockWuaDownloader]::new()
            $downloader.DownloadResult = $downloadResult
            $installer = [MockWuaInstaller]::new()
            $installer.InstallResult = $installResult

            $session = [MockWuaSession]::new()
            $session.Searcher = $searcher
            $session.Downloader = $downloader
            $session.Installer = $installer
            return $session
        }
    }

    It 'passes policy initialization as job input instead of an encoded initialization command' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $functionText = $script:JobFunctionTexts[$scriptName]
            $functionText | Should -Not -Match '-InitializationScript' -Because $scriptName
            $functionText | Should -Match ([regex]::Escape('$policyInitialization.ToString()')) -Because $scriptName
            $jobText = $script:JobScripts[$scriptName].ToString()
            $jobText | Should -Match '\[string\]\$PolicyInitializationText' -Because $scriptName
            $jobText | Should -Match ([regex]::Escape('. ([scriptblock]::Create($PolicyInitializationText))')) -Because $scriptName
        }
    }

    It 'loads the full policy initialization through job arguments' {
        foreach ($scriptName in $script:PolicyInitializationTexts.Keys) {
            $initializationText = $script:PolicyInitializationTexts[$scriptName]
            $jobArguments = @('IsInstalled=0', $false, $false, '', $false, $initializationText)
            $job = $null
            try {
                $job = Start-Job -ScriptBlock {
                    param($Filter, [bool]$PreviewOnly, [bool]$DownloadOnly, [string]$RequiredUpdateIdsText, [bool]$SkipDownload, [string]$PolicyInitializationText)
                    if ($Filter -ne 'IsInstalled=0' -or $PreviewOnly -or $DownloadOnly -or $RequiredUpdateIdsText -ne '' -or $SkipDownload) {
                        throw 'Job arguments were not bound correctly.'
                    }
                    . ([scriptblock]::Create($PolicyInitializationText))
                    if ($null -eq (Get-Command 'Get-UpdatePolicyDecision' -ErrorAction SilentlyContinue)) {
                        throw 'Policy initialization was not loaded.'
                    }
                    'OK'
                } -ArgumentList $jobArguments
                $result = Receive-Job -Job $job -Wait -ErrorAction Stop | Select-Object -Last 1
                $result | Should -Be 'OK' -Because $scriptName
            }
            finally {
                if ($null -ne $job) {
                    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    It 'installs only after successful search and download gates' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.Outcome | Should -Be 'Succeeded' -Because $scriptName
            $result.ExitCode | Should -Be 0 -Because $scriptName
            $result.Downloaded | Should -Be 2 -Because $scriptName
            $result.Installed | Should -Be 2 -Because $scriptName
            $session.Downloader.DownloadCallCount | Should -Be 1 -Because $scriptName
            $session.Installer.InstallCallCount | Should -Be 1 -Because $scriptName
        }
    }

    It 'does not install after an individual download failure' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession -DownloadCodes @(2, 4)
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.ExitCode | Should -Be 1 -Because $scriptName
            $result.Downloaded | Should -Be 1 -Because $scriptName
            $result.Installed | Should -Be 0 -Because $scriptName
            $session.Installer.InstallCallCount | Should -Be 0 -Because $scriptName
        }
    }

    It 'does not install after a download warning' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession -DownloadCodes @(2, 3)
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.ExitCode | Should -Be 3 -Because $scriptName
            $session.Installer.InstallCallCount | Should -Be 0 -Because $scriptName
        }
    }

    It 'counts only successful individual installations' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession -InstallCodes @(2, 4)
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.Outcome | Should -Be 'PartialSuccess' -Because $scriptName
            $result.ExitCode | Should -Be 1 -Because $scriptName
            $result.Installed | Should -Be 1 -Because $scriptName
            $session.Installer.InstallCallCount | Should -Be 1 -Because $scriptName
        }
    }

    It 'does not count SucceededWithErrors as installed' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession -InstallCodes @(2, 3)
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.ExitCode | Should -Be 3 -Because $scriptName
            $result.Installed | Should -Be 1 -Because $scriptName
        }
    }

    It 'returns Unknown when an individual install result is missing' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession
            $session.Installer.InstallResult.Results = @($session.Installer.InstallResult.Results[0])
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.Outcome | Should -Be 'PartialSuccess' -Because $scriptName
            $result.ExitCode | Should -Be 3 -Because $scriptName
            $result.Unknown | Should -Be 1 -Because $scriptName
        }
    }

    It 'combines individual and overall reboot flags' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession -FirstUpdateRebootRequired $true
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.RebootRequired | Should -BeTrue -Because $scriptName
            @($result.UpdateResults | Where-Object { $_.RebootRequired }).Count | Should -Be 1 -Because $scriptName
        }
    }

    It 'accepts positive overall HRESULTs' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession -InstallOverallHResult 2359301
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.Outcome | Should -Be 'Succeeded' -Because $scriptName
            $result.ExitCode | Should -Be 0 -Because $scriptName
        }
    }

    It 'rejects a negative overall HRESULT despite successful update results' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession -InstallOverallHResult -1
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.Outcome | Should -Be 'PartialSuccess' -Because $scriptName
            $result.ExitCode | Should -Be 1 -Because $scriptName
        }
    }

    It 'does not treat WU_S_UPDATE_ERROR as a clean success' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession -InstallOverallHResult 2359299
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.Outcome | Should -Be 'PartialSuccess' -Because $scriptName
            $result.ExitCode | Should -Be 3 -Because $scriptName
        }
    }

    It 'does not download or install in preview mode' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $true -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.Outcome | Should -Be 'Succeeded' -Because $scriptName
            $result.Allowed | Should -Be 2 -Because $scriptName
            $result.Selected | Should -Be 0 -Because $scriptName
            $session.Downloader.DownloadCallCount | Should -Be 0 -Because $scriptName
            $session.Installer.InstallCallCount | Should -Be 0 -Because $scriptName
        }
    }

    It 'stops after download when download-only is requested' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -DownloadOnly $true -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.Outcome | Should -Be 'Succeeded' -Because $scriptName
            $result.ExitCode | Should -Be 0 -Because $scriptName
            $result.Downloaded | Should -Be 2 -Because $scriptName
            $result.Installed | Should -Be 0 -Because $scriptName
            @($result.SelectedUpdateIds).Count | Should -Be 2 -Because $scriptName
            $session.Downloader.DownloadCallCount | Should -Be 1 -Because $scriptName
            $session.Installer.InstallCallCount | Should -Be 0 -Because $scriptName
        }
    }

    It 'installs only previously downloaded update IDs' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession
            $requiredId = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -RequiredUpdateIds @($requiredId) -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.Outcome | Should -Be 'Succeeded' -Because $scriptName
            $result.Selected | Should -Be 1 -Because $scriptName
            $result.Downloaded | Should -Be 1 -Because $scriptName
            $result.Installed | Should -Be 1 -Because $scriptName
            $result.SelectedUpdateIds | Should -Contain $requiredId -Because $scriptName
        }
    }

    It 'skips download when installing already downloaded updates' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession
            $requiredId = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -RequiredUpdateIds @($requiredId) -SkipDownload $true -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.Outcome | Should -Be 'Succeeded' -Because $scriptName
            $result.Downloaded | Should -Be 1 -Because $scriptName
            $result.Installed | Should -Be 1 -Because $scriptName
            $session.Downloader.DownloadCallCount | Should -Be 0 -Because $scriptName
            $session.Installer.InstallCallCount | Should -Be 1 -Because $scriptName
        }
    }

    It 'aborts when a previously downloaded update is missing' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession
            $missingId = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -RequiredUpdateIds @($missingId) -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.Outcome | Should -Be 'Unknown' -Because $scriptName
            $result.ExitCode | Should -Be 3 -Because $scriptName
            $session.Downloader.DownloadCallCount | Should -Be 0 -Because $scriptName
            $session.Installer.InstallCallCount | Should -Be 0 -Because $scriptName
        }
    }

    It 'stops after search warnings in install and preview modes' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            foreach ($previewOnly in @($false, $true)) {
                $session = New-MockWuaSession -SearchWarnings @([pscustomobject]@{ Message = 'Mock warning' })
                $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $previewOnly -MockSession $session -JobScript $script:JobScripts[$scriptName]
                $result.Outcome | Should -Be 'Unknown' -Because $scriptName
                $result.ExitCode | Should -Be 3 -Because $scriptName
                $result.SearchWarningCount | Should -Be 1 -Because $scriptName
                $result.Message | Should -Match 'Warnings=1' -Because $scriptName
                $session.Downloader.DownloadCallCount | Should -Be 0 -Because $scriptName
                $session.Installer.InstallCallCount | Should -Be 0 -Because $scriptName
            }
        }
    }

    It 'stops before download after a failed search' {
        foreach ($scriptName in $script:JobInvokers.Keys) {
            $session = New-MockWuaSession -SearchCode 4
            $result = & $script:JobInvokers[$scriptName] -Filter 'IsInstalled=0' -PreviewOnly $false -MockSession $session -JobScript $script:JobScripts[$scriptName]
            $result.ExitCode | Should -Be 1 -Because $scriptName
            $session.Downloader.DownloadCallCount | Should -Be 0 -Because $scriptName
            $session.Installer.InstallCallCount | Should -Be 0 -Because $scriptName
        }
    }
}
