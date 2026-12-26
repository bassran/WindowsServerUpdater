Describe 'Update allowlist policy' {
    BeforeAll {
        $script:Root = Join-Path $PSScriptRoot '..'
        $script:PolicyInvokers = @{}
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
            $functionText = @(
                $definitions['Get-UpdatePropertyValue'].Extent.Text
                $definitions['Get-UpdatePolicyDecision'].Extent.Text
            ) -join [Environment]::NewLine
            $script:PolicyInvokers[$scriptName] = [scriptblock]::Create(
                "param(`$Update)`n$functionText`nGet-UpdatePolicyDecision -Update `$Update"
            )
        }

        function New-PolicyUpdate {
            param([string]$Title, [object[]]$Categories)
            return [pscustomobject]@{
                Title = $Title
                Identity = [pscustomobject]@{
                    UpdateID = '8f3c2f6d-72f2-4f3d-9f3f-2f28f3f0f111'
                    RevisionNumber = 1
                }
                KBArticleIDs = @('501234')
                Categories = $Categories
                IsBeta = $false
            }
        }

        function New-Category {
            param([string]$Name = '', [string]$Id = '')
            return [pscustomobject]@{ Name = $Name; CategoryID = $Id }
        }

        $script:SecurityId = '0FA1201D-4330-4FA8-8AE9-B877473B6441'
        $script:CriticalId = 'E6CF1350-C01B-414D-A61F-263D14D133B4'
        $script:UpdatesId = 'CD5FFD1E-E932-4E3A-BF74-18BF0B1BBD83'
        $script:RollupsId = '28BC880E-0592-4CBF-8F95-C79B17911D5F'
        $script:DriversId = 'EBFC1FC5-71A4-4F7B-9ACA-3B9A503104A0'
        $script:FeatureId = 'B54E7D24-7ADD-428F-8B75-90A396FA584F'
    }

    It 'allows a security classification despite Driver in the title' {
        foreach ($scriptName in $script:PolicyInvokers.Keys) {
            $update = New-PolicyUpdate -Title 'Security Update for Microsoft ODBC Driver 17 for SQL Server' -Categories @((New-Category -Id $script:SecurityId))
            $decision = & $script:PolicyInvokers[$scriptName] -Update $update
            $decision.IsAllowed | Should -BeTrue -Because $scriptName
            $decision.CategoryIds | Should -Contain $script:SecurityId -Because $scriptName
        }
    }

    It 'keeps the real Drivers classification excluded even with Security classification' {
        foreach ($scriptName in $script:PolicyInvokers.Keys) {
            $update = New-PolicyUpdate -Title 'Security Update for Example Device' -Categories @(
                (New-Category -Id $script:SecurityId),
                (New-Category -Id $script:DriversId)
            )
            $decision = & $script:PolicyInvokers[$scriptName] -Update $update
            $decision.IsAllowed | Should -BeFalse -Because $scriptName
            $decision.Reason | Should -Match 'Drivers classification' -Because $scriptName
        }
    }

    It 'rejects a driver title without a security classification' {
        foreach ($scriptName in $script:PolicyInvokers.Keys) {
            $update = New-PolicyUpdate -Title 'Security Update for Microsoft ODBC Driver 17 for SQL Server' -Categories @((New-Category -Id $script:UpdatesId))
            $decision = & $script:PolicyInvokers[$scriptName] -Update $update
            $decision.IsAllowed | Should -BeFalse -Because $scriptName
        }
    }

    It 'supports the name fallback for security classifications' {
        foreach ($scriptName in $script:PolicyInvokers.Keys) {
            $update = New-PolicyUpdate -Title 'Security Update for Microsoft ODBC Driver 17 for SQL Server' -Categories @((New-Category -Name 'Security Updates'))
            $decision = & $script:PolicyInvokers[$scriptName] -Update $update
            $decision.IsAllowed | Should -BeTrue -Because $scriptName
        }
    }

    It 'accepts critical and rollup classification IDs' {
        foreach ($scriptName in $script:PolicyInvokers.Keys) {
            $critical = New-PolicyUpdate -Title 'Critical Update for Windows Server' -Categories @((New-Category -Id $script:CriticalId))
            (& $script:PolicyInvokers[$scriptName] -Update $critical).IsAllowed | Should -BeTrue -Because $scriptName
            $rollup = New-PolicyUpdate -Title 'Update Rollup for Windows Server' -Categories @((New-Category -Id $script:RollupsId))
            (& $script:PolicyInvokers[$scriptName] -Update $rollup).IsAllowed | Should -BeTrue -Because $scriptName
        }
    }

    It 'accepts German general and rollup category names with quality titles' {
        foreach ($scriptName in $script:PolicyInvokers.Keys) {
            $general = New-PolicyUpdate -Title 'Kumulatives Update für Windows Server' -Categories @((New-Category -Name 'Wichtige Updates'))
            (& $script:PolicyInvokers[$scriptName] -Update $general).IsAllowed | Should -BeTrue -Because $scriptName
            $rollup = New-PolicyUpdate -Title 'Update Rollup für .NET Framework' -Categories @((New-Category -Name 'Update-Rollups'))
            (& $script:PolicyInvokers[$scriptName] -Update $rollup).IsAllowed | Should -BeTrue -Because $scriptName
        }
    }

    It 'allows Microsoft Defender Antivirus definition updates' {
        $cases = @(
            @{ Title = 'Security Intelligence-Update für Microsoft Defender Antivirus – KB2267602'; Product = 'Microsoft Defender Antivirus' },
            @{ Title = 'Security Intelligence Update for Microsoft Defender Antivirus'; Product = 'Microsoft Defender Antivirus' },
            @{ Title = 'Definition Update for Windows Defender Antivirus'; Product = 'Windows Defender Antivirus' },
            @{ Title = 'Definitionsupdate für Microsoft Defender Antivirus'; Product = 'Microsoft Defender Antivirus' }
        )
        foreach ($scriptName in $script:PolicyInvokers.Keys) {
            foreach ($case in $cases) {
                $update = New-PolicyUpdate -Title $case.Title -Categories @(
                    (New-Category -Name 'Definition Updates'),
                    (New-Category -Name $case.Product)
                )
                $decision = & $script:PolicyInvokers[$scriptName] -Update $update
                $decision.IsAllowed | Should -BeTrue -Because "$scriptName $($case.Title)"
            }
        }
    }

    It 'allows Defender platform and engine updates without definition classification' {
        foreach ($scriptName in $script:PolicyInvokers.Keys) {
            foreach ($title in @('Microsoft Defender Antivirus Platform Update', 'Microsoft Defender Antivirus Engine Update')) {
                $update = New-PolicyUpdate -Title $title -Categories @((New-Category -Name 'Microsoft Defender Antivirus'))
                $decision = & $script:PolicyInvokers[$scriptName] -Update $update
                $decision.IsAllowed | Should -BeTrue -Because "$scriptName $title"
            }
        }
    }

    It 'allows MSRT and other recognizable Microsoft product categories' {
        $cases = @(
            @{ Title = 'Windows Malicious Software Removal Tool x64 - KB890830'; Categories = @('Definition Updates', 'Microsoft Windows') },
            @{ Title = 'Windows Malicious Software Removal Tool x64 - KB890830'; Categories = @('Definition Updates', 'Windows') },
            @{ Title = 'Update for Microsoft Office'; Categories = @('Microsoft Office') },
            @{ Title = 'Update for Office'; Categories = @('Office 2019') },
            @{ Title = 'Update for SQL Server'; Categories = @('SQL Server 2019') },
            @{ Title = 'Update for Exchange Server'; Categories = @('Exchange Server 2019') },
            @{ Title = 'Update for SharePoint'; Categories = @('SharePoint Server 2019') },
            @{ Title = 'Update for Visual Studio'; Categories = @('Visual Studio 2022') },
            @{ Title = 'Update for Azure'; Categories = @('Azure') },
            @{ Title = 'Update for Dynamics'; Categories = @('Dynamics 365') },
            @{ Title = 'Update for Skype for Business'; Categories = @('Skype for Business') },
            @{ Title = 'Update for OneDrive'; Categories = @('OneDrive') },
            @{ Title = 'Update for Edge'; Categories = @('Edge') },
            @{ Title = 'Microsoft .NET Framework Repair Tool'; Categories = @('.NET Framework') }
        )
        foreach ($scriptName in $script:PolicyInvokers.Keys) {
            foreach ($case in $cases) {
                $categories = @($case.Categories | ForEach-Object { New-Category -Name $_ })
                $update = New-PolicyUpdate -Title $case.Title -Categories $categories
                $decision = & $script:PolicyInvokers[$scriptName] -Update $update
                $decision.IsAllowed | Should -BeTrue -Because "$scriptName $($case.Title)"
                $decision.Reason | Should -Match 'Microsoft product category' -Because "$scriptName $($case.Title)"
            }
        }
    }

    It 'keeps unrelated products and generic classifications excluded' {
        foreach ($scriptName in $script:PolicyInvokers.Keys) {
            $updates = @(
                (New-PolicyUpdate -Title 'Definition Update for Contoso Product' -Categories @((New-Category -Name 'Definition Updates'))),
                (New-PolicyUpdate -Title 'Update for Contoso Product' -Categories @((New-Category -Name 'Definition Updates'), (New-Category -Name 'Contoso Product'))),
                (New-PolicyUpdate -Title 'Update for Microsoft Office' -Categories @((New-Category -Name 'Contoso Office'))),
                (New-PolicyUpdate -Title 'Update for MicrosoftContoso' -Categories @((New-Category -Name 'MicrosoftContoso')))
            )
            foreach ($update in $updates) {
                $decision = & $script:PolicyInvokers[$scriptName] -Update $update
                $decision.IsAllowed | Should -BeFalse -Because "$scriptName $($update.Title)"
            }
        }
    }

    It 'keeps Microsoft drivers, previews, and feature upgrades excluded' {
        foreach ($scriptName in $script:PolicyInvokers.Keys) {
            $updates = @(
                (New-PolicyUpdate -Title 'Microsoft Defender Antivirus Feature Upgrade' -Categories @((New-Category -Name 'Microsoft Defender Antivirus'))),
                (New-PolicyUpdate -Title 'Microsoft Defender Antivirus Preview Update' -Categories @((New-Category -Name 'Microsoft Defender Antivirus'))),
                (New-PolicyUpdate -Title 'Security Intelligence Update for Microsoft Defender Antivirus' -Categories @((New-Category -Name 'Microsoft Defender Antivirus'), (New-Category -Id $script:DriversId))),
                (New-PolicyUpdate -Title 'Windows Malicious Software Removal Tool x64 - KB890830' -Categories @((New-Category -Name 'Microsoft Windows'), (New-Category -Name 'Previews'))),
                (New-PolicyUpdate -Title 'Update for Windows 11' -Categories @((New-Category -Name 'Microsoft Windows'), (New-Category -Id $script:FeatureId))),
                (New-PolicyUpdate -Title 'Microsoft Office Driver Update' -Categories @((New-Category -Name 'Microsoft Office')))
            )
            foreach ($update in $updates) {
                $decision = & $script:PolicyInvokers[$scriptName] -Update $update
                $decision.IsAllowed | Should -BeFalse -Because "$scriptName $($update.Title)"
            }
        }
    }

    It 'requires a quality title for the general Updates classification' {
        foreach ($scriptName in $script:PolicyInvokers.Keys) {
            $update = New-PolicyUpdate -Title 'Random utility package' -Categories @((New-Category -Id $script:UpdatesId))
            $decision = & $script:PolicyInvokers[$scriptName] -Update $update
            $decision.IsAllowed | Should -BeFalse -Because $scriptName
        }
    }
}
