BeforeAll {
    $repositoryRoot = Split-Path -Parent $PSScriptRoot
    $functionsToImport = @(
        @{
            Path = Join-Path $repositoryRoot 'WindowsUpdateFull.ps1'
            Names = @('Get-RestartNetworkAdapterArgument', 'Restart-SelectedNetworkAdapter')
        },
        @{
            Path = Join-Path $repositoryRoot 'Update-HyperVHost.ps1'
            Names = @('Invoke-VmShutdown')
        }
    )

    foreach ($item in $functionsToImport) {
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($item.Path, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count -gt 0) {
            throw ($parseErrors | Out-String)
        }

        foreach ($functionName in $item.Names) {
            $functionAst = $ast.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName
            }, $true)
            if ($null -eq $functionAst) {
                throw "Function '$functionName' not found in $($item.Path)."
            }
            . ([scriptblock]::Create($functionAst.Extent.Text))
        }
    }

    function Write-Log {
        param([string]$Message, [string]$Level = 'Info')
    }

    function Send-LogByMail {
        param(
            [string]$LogFilePath,
            [string]$Subject,
            [string]$SmtpServer,
            [int]$SmtpPort,
            [string]$SmtpFrom,
            [string]$SmtpTo,
            [string]$SmtpUser
        )
    }

    function Get-NetAdapter {
        [CmdletBinding()]
        param()
    }

    function Restart-NetAdapter {
        [CmdletBinding()]
        param([Parameter(ValueFromPipeline = $true)]$InputObject)
    }

    function Get-VM {
        [CmdletBinding()]
        param()
    }

    function Stop-VM {
        [CmdletBinding(SupportsShouldProcess)]
        param(
            [string]$Name,
            [switch]$AsJob,
            [switch]$TurnOff,
            [switch]$Force
        )
    }

    function Wait-Job {
        [CmdletBinding()]
        param($Job, [int]$Timeout)
    }

    function Stop-Job {
        [CmdletBinding()]
        param($Job)
    }

    function Remove-Job {
        [CmdletBinding()]
        param($Job, [switch]$Force)
    }
}

Describe 'WindowsUpdateFull network adapter safety' {
    BeforeEach {
        Mock Write-Log {}
    }

    It 'builds a resume argument for only the selected adapters' {
        $result = Get-RestartNetworkAdapterArgument -AdapterName @('Ethernet', 'Management Lane')

        $result | Should -Be '-RestartNetworkAdapter "Ethernet","Management Lane"'
    }

    It 'builds no resume argument without selected adapters' {
        Get-RestartNetworkAdapterArgument -AdapterName @() | Should -Be ''
    }

    It 'restarts only the selected adapter' {
        Mock Get-NetAdapter {
            [pscustomobject]@{ Name = 'Ethernet' }
            [pscustomobject]@{ Name = 'Management' }
        }
        Mock Restart-NetAdapter { param($InputObject) }

        Restart-SelectedNetworkAdapter -AdapterName @('Management')

        Should -Invoke Restart-NetAdapter -Exactly 1
        Should -Invoke Restart-NetAdapter -ParameterFilter { $InputObject.Name -eq 'Management' } -Exactly 1
    }

    It 'does not query or restart adapters without a selection' {
        Mock Get-NetAdapter {}
        Mock Restart-NetAdapter {}

        Restart-SelectedNetworkAdapter -AdapterName @()

        Should -Invoke Get-NetAdapter -Exactly 0
        Should -Invoke Restart-NetAdapter -Exactly 0
    }

    It 'does not restart another adapter when the selected name is missing' {
        Mock Get-NetAdapter { [pscustomobject]@{ Name = 'Ethernet' } }
        Mock Restart-NetAdapter {}

        Restart-SelectedNetworkAdapter -AdapterName @('Management')

        Should -Invoke Restart-NetAdapter -Exactly 0
        Should -Invoke Write-Log -ParameterFilter { $Message -eq 'Network adapter not found: Management' } -Exactly 1
    }
}

Describe 'Network adapter restart regressions' {
    It 'does not contain the former restart-all command' {
        $generalScript = Get-Content -LiteralPath (Join-Path $repositoryRoot 'WindowsUpdateFull.ps1') -Raw
        $hyperVScript = Get-Content -LiteralPath (Join-Path $repositoryRoot 'Update-HyperVHost.ps1') -Raw

        $generalScript | Should -Not -Match 'Get-NetAdapter\s*\|\s*Restart-NetAdapter'
        $hyperVScript | Should -Not -Match 'Restart-NetAdapter'
    }
}

Describe 'Hyper-V VM shutdown safety' {
    BeforeEach {
        Mock Write-Log {}
        Mock Get-VM { [pscustomobject]@{ Name = 'VM1'; State = 'Running' } }
        Mock Stop-Job { param($Job) }
        Mock Remove-Job { param($Job, [switch]$Force) }
    }

    It 'uses a 600 second timeout and disables force shutdown by default' {
        $hyperVPath = Join-Path $repositoryRoot 'Update-HyperVHost.ps1'
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($hyperVPath, [ref]$tokens, [ref]$parseErrors)
        $timeoutParameter = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.ParameterAst] -and
                $node.Name.VariablePath.UserPath -eq 'VmShutdownTimeoutSeconds'
        }, $true)
        $forceParameter = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.ParameterAst] -and
                $node.Name.VariablePath.UserPath -eq 'AllowForceVmShutdown'
        }, $true)

        $parseErrors.Count | Should -Be 0
        $timeoutParameter.DefaultValue.Extent.Text | Should -Be '600'
        $forceParameter.DefaultValue | Should -BeNullOrEmpty
    }

    It 'aborts on timeout without force shutdown' {
        Mock Stop-VM {
            param($Name, [switch]$AsJob, [switch]$TurnOff, [switch]$Force)
            if ($AsJob) { return [pscustomobject]@{ State = 'Running' } }
        }
        Mock Wait-Job { param($Job, $Timeout) $null }

        { Invoke-VmShutdown -TimeoutSeconds 30 } | Should -Throw '*Erzwungenes Abschalten ist deaktiviert*'

        Should -Invoke Stop-VM -ParameterFilter { $TurnOff -and $Force } -Exactly 0
        Should -Invoke Stop-Job -Exactly 1
    }

    It 'aborts on a failed shutdown job without force shutdown' {
        Mock Stop-VM {
            param($Name, [switch]$AsJob, [switch]$TurnOff, [switch]$Force)
            if ($AsJob) { return [pscustomobject]@{ State = 'Failed' } }
        }
        Mock Wait-Job { param($Job, $Timeout) $Job }

        { Invoke-VmShutdown -TimeoutSeconds 30 } | Should -Throw '*Job-Status: Failed*'

        Should -Invoke Stop-VM -ParameterFilter { $TurnOff -and $Force } -Exactly 0
    }

    It 'turns off a VM on timeout only when explicitly allowed' {
        Mock Stop-VM {
            param($Name, [switch]$AsJob, [switch]$TurnOff, [switch]$Force)
            if ($AsJob) { return [pscustomobject]@{ State = 'Running' } }
        }
        Mock Wait-Job { param($Job, $Timeout) $null }

        { Invoke-VmShutdown -TimeoutSeconds 30 -AllowForceVmShutdown } | Should -Not -Throw

        Should -Invoke Stop-VM -ParameterFilter { $Name -eq 'VM1' -and $TurnOff -and $Force } -Exactly 1
    }

    It 'sends a warning before an allowed force shutdown' {
        Mock Stop-VM {
            param($Name, [switch]$AsJob, [switch]$TurnOff, [switch]$Force)
            if ($AsJob) { return [pscustomobject]@{ State = 'Running' } }
        }
        Mock Wait-Job { param($Job, $Timeout) $null }
        Mock Send-LogByMail { param($LogFilePath, $Subject, $SmtpServer, $SmtpPort, $SmtpFrom, $SmtpTo, $SmtpUser) }
        $script:LogFile = 'test.log'
        $emailConfig = @{
            SendEmail  = $true
            SmtpServer = 'smtp.example.com'
            SmtpPort   = 587
            SmtpFrom   = 'sender@example.com'
            SmtpTo     = 'admin@example.com'
            SmtpUser   = 'sender@example.com'
        }

        { Invoke-VmShutdown -TimeoutSeconds 30 -AllowForceVmShutdown -EmailConfig $emailConfig } | Should -Not -Throw

        Should -Invoke Send-LogByMail -ParameterFilter { $Subject -like '*VM1*' } -Exactly 1
        Should -Invoke Stop-VM -ParameterFilter { $TurnOff -and $Force } -Exactly 1
    }

    It 'does not stop a VM during WhatIf' {
        Mock Stop-VM {}
        Mock Wait-Job {}

        { Invoke-VmShutdown -TimeoutSeconds 30 -WhatIf } | Should -Not -Throw

        Should -Invoke Stop-VM -Exactly 0
        Should -Invoke Wait-Job -Exactly 0
    }

    It 'does not stop the job or turn off the VM after a graceful shutdown' {
        Mock Stop-VM {
            param($Name, [switch]$AsJob, [switch]$TurnOff, [switch]$Force)
            if ($AsJob) { return [pscustomobject]@{ State = 'Completed' } }
        }
        Mock Wait-Job { param($Job, $Timeout) $Job }

        { Invoke-VmShutdown -TimeoutSeconds 30 } | Should -Not -Throw

        Should -Invoke Stop-Job -Exactly 0
        Should -Invoke Stop-VM -ParameterFilter { $TurnOff -and $Force } -Exactly 0
    }
}
