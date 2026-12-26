$script:IsWindowsAdmin = $false
if ($env:OS -eq 'Windows_NT') {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    $script:IsWindowsAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

Describe 'Update path security integration' -Skip:(-not $script:IsWindowsAdmin) {
    BeforeAll {
        $script:Root = Join-Path $PSScriptRoot '..'
        $script:Invokers = @{}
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
param([string]$ScriptPath)
$ErrorActionPreference = 'Stop'
function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
}
'@
            $suffix = @'
Repair-UpdatePermission -ScriptPath $ScriptPath
$acl = Get-Acl -LiteralPath (Split-Path -Path $ScriptPath -Parent)
return [pscustomobject]@{
    Owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    Access = @($acl.Access | ForEach-Object {
        $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value
    })
}
'@
            $functionText = @(
                $definitions['Get-UpdateSid'].Extent.Text
                $definitions['Test-UpdateOwner'].Extent.Text
                $definitions['Test-UpdateAcl'].Extent.Text
                $definitions['Get-UpdateNormalizedPath'].Extent.Text
                $definitions['Get-UpdateSharedLocationReason'].Extent.Text
                $definitions['Get-UpdateUntrustedWriter'].Extent.Text
                $definitions['Protect-UpdatePath'].Extent.Text
                $definitions['Repair-UpdatePermission'].Extent.Text
            ) -join [Environment]::NewLine
            $script:Invokers[$scriptName] = [scriptblock]::Create(
                $prefix + [Environment]::NewLine + $functionText + [Environment]::NewLine + $suffix
            )
        }
    }

    It 'repairs only a real dedicated test folder' {
        foreach ($scriptName in $script:Invokers.Keys) {
            $tempRoot = Join-Path ($env:SystemDrive + '\') ('WindowsServerUpdaterTests-' + [guid]::NewGuid().ToString('N'))
            $scriptPath = Join-Path $tempRoot 'Update.ps1'
            New-Item -ItemType Directory -Path $tempRoot -ErrorAction Stop | Out-Null
            try {
                Set-Content -LiteralPath $scriptPath -Value 'test' -Encoding ASCII -ErrorAction Stop
                $result = & $script:Invokers[$scriptName] -ScriptPath $scriptPath
                $result.Owner | Should -Be 'S-1-5-32-544' -Because $scriptName
                @($result.Access).Count | Should -Be 2 -Because $scriptName
                $result.Access | Should -Contain 'S-1-5-18' -Because $scriptName
                $result.Access | Should -Contain 'S-1-5-32-544' -Because $scriptName
            }
            finally {
                Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
}
