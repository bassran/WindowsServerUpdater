Describe 'Pending reboot detection' {
    BeforeAll {
        $script:Root = Join-Path $PSScriptRoot '..'
        $script:RebootInvokers = @{}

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

            $prefix = @'
param(
    [string[]]$ExistingKeys = @(),
    [hashtable]$KeyProperties = @{},
    [hashtable]$ItemProperties = @{}
)
function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
}
function Get-Item {
    param([string]$Path, [string]$ErrorAction)
    if ($KeyProperties.ContainsKey($Path)) {
        return [pscustomobject]@{ Property = $KeyProperties[$Path] }
    }
    if ($ExistingKeys -contains $Path) {
        return [pscustomobject]@{ Property = @() }
    }
    return $null
}
function Test-Path {
    param([string]$LiteralPath, [string]$ErrorAction)
    return $ExistingKeys -contains $LiteralPath
}
function Get-ItemProperty {
    param([string]$Path, [string]$Name, [string]$ErrorAction)
    if ($ItemProperties.ContainsKey($Path)) {
        return $ItemProperties[$Path]
    }
    return $null
}
'@
            $suffix = @'

Test-RebootPending
'@
            $script:RebootInvokers[$scriptName] = [scriptblock]::Create(
                $prefix + [Environment]::NewLine +
                $definitions['Test-RebootPending'].Extent.Text + [Environment]::NewLine +
                $suffix
            )
        }
    }

    It 'detects reboot pending registry subkeys' {
        $cases = @(
            @{
                Parent = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
                Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
            },
            @{
                Parent = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
                Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\PackagesPending'
            },
            @{
                Parent = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update'
                Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
            }
        )

        foreach ($scriptName in $script:RebootInvokers.Keys) {
            foreach ($case in $cases) {
                $result = & $script:RebootInvokers[$scriptName] -ExistingKeys @($case.Parent, $case.Path)
                $result | Should -BeTrue -Because "$scriptName $($case.Path)"
            }
        }
    }

    It 'does not treat equally named registry values as reboot subkeys' {
        $cases = @(
            @{
                Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
                Property = 'RebootPending'
            },
            @{
                Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
                Property = 'PackagesPending'
            },
            @{
                Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update'
                Property = 'RebootRequired'
            }
        )

        foreach ($scriptName in $script:RebootInvokers.Keys) {
            foreach ($case in $cases) {
                $keyProperties = @{ $case.Path = @($case.Property) }
                $result = & $script:RebootInvokers[$scriptName] -ExistingKeys @($case.Path) -KeyProperties $keyProperties
                $result | Should -BeFalse -Because "$scriptName $($case.Property)"
            }
        }
    }

    It 'does not reboot solely for pending file rename operations' {
        $path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
        $itemProperties = @{
            $path = [pscustomobject]@{ PendingFileRenameOperations = @('C:\Windows\pending.txt') }
        }

        foreach ($scriptName in $script:RebootInvokers.Keys) {
            $result = & $script:RebootInvokers[$scriptName] -ItemProperties $itemProperties
            $result | Should -BeFalse -Because $scriptName
        }
    }

    It 'retains pending computer name change detection' {
        $activePath = 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName'
        $pendingPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName'
        $itemProperties = @{
            $activePath = [pscustomobject]@{ ComputerName = 'SERVER-OLD' }
            $pendingPath = [pscustomobject]@{ ComputerName = 'SERVER-NEW' }
        }

        foreach ($scriptName in $script:RebootInvokers.Keys) {
            $result = & $script:RebootInvokers[$scriptName] -ItemProperties $itemProperties
            $result | Should -BeTrue -Because $scriptName
        }
    }

    It 'returns false when no reboot indicators exist' {
        foreach ($scriptName in $script:RebootInvokers.Keys) {
            $result = & $script:RebootInvokers[$scriptName]
            $result | Should -BeFalse -Because $scriptName
        }
    }
}
