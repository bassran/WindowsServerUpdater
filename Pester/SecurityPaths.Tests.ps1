class MockSid {
    [string]$Value
    [object] Translate([type]$Type) { return $this }
}

class MockIdentity {
    [object]$Sid
    [object] Translate([type]$Type) { return $this.Sid }
}

class MockAccessRule {
    [object]$IdentityReference
    [string]$AccessControlType = 'Allow'
    [string]$FileSystemRights = 'FullControl'
}

class MockAcl {
    [object[]]$Access = @()
    [object]$Owner
    [object]$NewOwner
    [bool]$ProtectionSet

    [object] GetOwner([type]$Type) { return $this.Owner }
    [void] SetAccessRuleProtection([bool]$IsProtected, [bool]$PreserveInheritance) { $this.ProtectionSet = $IsProtected }
    [void] RemoveAccessRule($Rule) { $this.Access = @($this.Access | Where-Object { $_ -ne $Rule }) }
    [void] AddAccessRule($Rule) { $this.Access += $Rule }
    [void] SetOwner($Sid) { $this.NewOwner = $Sid; $this.Owner = $Sid }
}

Describe 'Update path security' {
    BeforeAll {
        function New-MockSid {
            param([string]$Value)
            $sid = [MockSid]::new()
            $sid.Value = $Value
            return $sid
        }

        function New-MockRule {
            param([string]$SidValue)
            $rule = [MockAccessRule]::new()
            $rule.IdentityReference = [MockIdentity]::new()
            $rule.IdentityReference.Sid = New-MockSid -Value $SidValue
            return $rule
        }

        function New-MockAcl {
            param([string]$OwnerValue, [object[]]$Rules)
            $acl = [MockAcl]::new()
            $acl.Owner = New-MockSid -Value $OwnerValue
            $acl.Access = $Rules
            return $acl
        }

        $script:Root = Join-Path $PSScriptRoot '..'
        $script:SecurityInvokers = @{}
        $script:InitializeInvokers = @{}
        $script:ScriptTexts = @{}
        foreach ($scriptName in @('WindowsUpdateFull.ps1', 'Update-HyperVHost.ps1')) {
            $path = Join-Path $script:Root $scriptName
            $script:ScriptTexts[$scriptName] = Get-Content -LiteralPath $path -Raw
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
param($Acl, [switch]$RequireTrustedOwner, [switch]$WhatIf)
$script:Acl = $Acl
$script:SetAclCalls = [System.Collections.Generic.List[object]]::new()
function New-Object {
    param([string]$TypeName, [object[]]$ArgumentList)
    if ($TypeName -eq 'System.Security.Principal.SecurityIdentifier') {
        return New-MockSid -Value ([string]$ArgumentList[0])
    }
    if ($TypeName -eq 'System.Security.AccessControl.FileSystemAccessRule') {
        $rule = New-MockRule -SidValue 'S-1-5-18'
        $rule.IdentityReference.Sid = $ArgumentList[0]
        $rule.FileSystemRights = [string]$ArgumentList[1]
        $rule.AccessControlType = [string]$ArgumentList[4]
        return $rule
    }
    throw "Unexpected type: $TypeName"
}
function Get-Acl {
    param([string]$LiteralPath, [string]$ErrorAction)
    return $script:Acl
}
function Set-Acl {
    param([string]$LiteralPath, $AclObject, [string]$ErrorAction)
    $script:SetAclCalls.Add($AclObject)
}
function Test-Path {
    param([string]$LiteralPath, [string]$PathType, [string]$ErrorAction)
    return $false
}
'@
            $suffix = @'

$result = $null
$errorMessage = ''
try {
    $result = Protect-UpdatePath -Path 'C:\Scripts\Update.ps1' -RequireTrustedOwner:$RequireTrustedOwner -WhatIf:$WhatIf
}
catch {
    $errorMessage = $_.Exception.Message
}
return [pscustomobject]@{
    Result = $result
    ErrorMessage = $errorMessage
    SetAclCalls = @($script:SetAclCalls)
    Acl = $script:Acl
}
'@
            $functionText = @(
                $definitions['Get-UpdateSid'].Extent.Text
                $definitions['Test-UpdateOwner'].Extent.Text
                $definitions['Test-UpdateAcl'].Extent.Text
                $definitions['Protect-UpdatePath'].Extent.Text
            ) -join [Environment]::NewLine
            $script:SecurityInvokers[$scriptName] = [scriptblock]::Create(
                $prefix + [Environment]::NewLine + $functionText + [Environment]::NewLine + $suffix
            )

            $initializePrefix = $prefix + @'
$script:NewItemCalls = [System.Collections.Generic.List[string]]::new()
function Split-Path {
    param([string]$Path, [switch]$Parent)
    return 'C:\Scripts'
}
function New-Item {
    param([string]$ItemType, [string]$Path, [switch]$Force, [string]$ErrorAction)
    $script:NewItemCalls.Add($Path)
    return [pscustomobject]@{ FullName = $Path }
}
'@
            $initializeSuffix = @'

$result = $null
$errorMessage = ''
try {
    $result = Initialize-UpdateSecurity -ScriptPath 'C:\Scripts\Update.ps1' -StateDirectory 'C:\ProgramData\HyperVHostUpdate' -WhatIf:$WhatIf
}
catch {
    $errorMessage = $_.Exception.Message
}
return [pscustomobject]@{
    Result = $result
    ErrorMessage = $errorMessage
    NewItemCalls = @($script:NewItemCalls)
    SetAclCalls = @($script:SetAclCalls)
}
'@
            $initializeFunctionText = @(
                $definitions['Get-UpdateSid'].Extent.Text
                $definitions['Test-UpdateOwner'].Extent.Text
                $definitions['Test-UpdateAcl'].Extent.Text
                $definitions['Protect-UpdatePath'].Extent.Text
                $definitions['Initialize-UpdateSecurity'].Extent.Text
            ) -join [Environment]::NewLine
            $script:InitializeInvokers[$scriptName] = [scriptblock]::Create(
                $initializePrefix + [Environment]::NewLine + $initializeFunctionText + [Environment]::NewLine + $initializeSuffix
            )
        }
    }

    It 'accepts a trusted owner and trusted ACL without changes' {
        foreach ($scriptName in $script:SecurityInvokers.Keys) {
            $acl = New-MockAcl -OwnerValue 'S-1-5-32-544' -Rules @(
                (New-MockRule -SidValue 'S-1-5-18'),
                (New-MockRule -SidValue 'S-1-5-32-544')
            )
            $result = & $script:SecurityInvokers[$scriptName] -Acl $acl
            $result.ErrorMessage | Should -Be '' -Because $scriptName
            $result.Result | Should -BeTrue -Because $scriptName
            $result.SetAclCalls.Count | Should -Be 0 -Because $scriptName
        }
    }

    It 'rejects an untrusted state owner before changing the ACL' {
        foreach ($scriptName in $script:SecurityInvokers.Keys) {
            $acl = New-MockAcl -OwnerValue 'S-1-5-21-1000' -Rules @((New-MockRule -SidValue 'S-1-5-21-1000'))
            $result = & $script:SecurityInvokers[$scriptName] -Acl $acl -RequireTrustedOwner
            $result.ErrorMessage | Should -Match 'Besitzer' -Because $scriptName
            $result.SetAclCalls.Count | Should -Be 0 -Because $scriptName
        }
    }

    It 'repairs an insecure ACL to exactly SYSTEM and Administrators' {
        foreach ($scriptName in $script:SecurityInvokers.Keys) {
            $acl = New-MockAcl -OwnerValue 'S-1-5-32-544' -Rules @((New-MockRule -SidValue 'S-1-5-21-1000'))
            $result = & $script:SecurityInvokers[$scriptName] -Acl $acl -RequireTrustedOwner
            $result.ErrorMessage | Should -Be '' -Because $scriptName
            $result.SetAclCalls.Count | Should -Be 1 -Because $scriptName
            $result.Acl.Access.Count | Should -Be 2 -Because $scriptName
            $result.Acl.Access[0].IdentityReference.Sid.Value | Should -Be 'S-1-5-18' -Because $scriptName
            $result.Acl.Access[1].IdentityReference.Sid.Value | Should -Be 'S-1-5-32-544' -Because $scriptName
            $result.Acl.NewOwner.Value | Should -Be 'S-1-5-32-544' -Because $scriptName
            $result.Acl.ProtectionSet | Should -BeTrue -Because $scriptName
        }
    }

    It 'does not repair an insecure ACL under WhatIf' {
        foreach ($scriptName in $script:SecurityInvokers.Keys) {
            $acl = New-MockAcl -OwnerValue 'S-1-5-32-544' -Rules @((New-MockRule -SidValue 'S-1-5-21-1000'))
            $result = & $script:SecurityInvokers[$scriptName] -Acl $acl -RequireTrustedOwner -WhatIf
            $result.ErrorMessage | Should -Match 'WhatIf' -Because $scriptName
            $result.SetAclCalls.Count | Should -Be 0 -Because $scriptName
            $result.Acl.Access.Count | Should -Be 1 -Because $scriptName
        }
    }

    It 'takes ownership of an insecure script path without a state-owner requirement' {
        foreach ($scriptName in $script:SecurityInvokers.Keys) {
            $acl = New-MockAcl -OwnerValue 'S-1-5-21-1000' -Rules @((New-MockRule -SidValue 'S-1-5-21-1000'))
            $result = & $script:SecurityInvokers[$scriptName] -Acl $acl
            $result.ErrorMessage | Should -Be '' -Because $scriptName
            $result.SetAclCalls.Count | Should -Be 1 -Because $scriptName
            $result.Acl.NewOwner.Value | Should -Be 'S-1-5-32-544' -Because $scriptName
        }
    }

    It 'creates a missing state directory during a normal run' {
        foreach ($scriptName in $script:InitializeInvokers.Keys) {
            $acl = New-MockAcl -OwnerValue 'S-1-5-32-544' -Rules @(
                (New-MockRule -SidValue 'S-1-5-18'),
                (New-MockRule -SidValue 'S-1-5-32-544')
            )
            $result = & $script:InitializeInvokers[$scriptName] -Acl $acl
            $result.ErrorMessage | Should -Be '' -Because $scriptName
            $result.Result | Should -BeTrue -Because $scriptName
            $result.NewItemCalls | Should -Contain 'C:\ProgramData\HyperVHostUpdate' -Because $scriptName
        }
    }

    It 'does not create a missing state directory under WhatIf' {
        foreach ($scriptName in $script:InitializeInvokers.Keys) {
            $acl = New-MockAcl -OwnerValue 'S-1-5-32-544' -Rules @(
                (New-MockRule -SidValue 'S-1-5-18'),
                (New-MockRule -SidValue 'S-1-5-32-544')
            )
            $result = & $script:InitializeInvokers[$scriptName] -Acl $acl -WhatIf
            $result.ErrorMessage | Should -Be '' -Because $scriptName
            $result.Result | Should -BeFalse -Because $scriptName
            $result.NewItemCalls.Count | Should -Be 0 -Because $scriptName
            $result.SetAclCalls.Count | Should -Be 0 -Because $scriptName
        }
    }

    It 'initializes path security before reading state in both scripts' {
        foreach ($scriptName in $script:ScriptTexts.Keys) {
            $script:ScriptTexts[$scriptName] | Should -Match 'Initialize-UpdateSecurity -ScriptPath' -Because $scriptName
        }
    }

    It 'removes existing mail-key permissions and sets a trusted owner' {
        $setupText = Get-Content -LiteralPath (Join-Path $script:Root 'Setup-MailPassword.ps1') -Raw
        $setupText | Should -Match 'RemoveAccessRule'
        $setupText | Should -Match 'SetOwner'
    }
}
