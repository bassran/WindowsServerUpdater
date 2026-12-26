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
            param([string]$SidValue, [string]$Rights = 'FullControl')
            $rule = [MockAccessRule]::new()
            $rule.FileSystemRights = $Rights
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

        # Fixed locations, so that the guards behave the same on every test machine.
        $script:SavedEnvironment = @{}
        $testEnvironment = @{
            SystemRoot = 'C:\Windows'
            ProgramFiles = 'C:\Program Files'
            ProgramData = 'C:\ProgramData'
            PUBLIC = 'C:\Users\Public'
        }
        foreach ($name in $testEnvironment.Keys) {
            $script:SavedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $testEnvironment[$name])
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
param($Acl, [switch]$RequireTrustedOwner, [switch]$WhatIf, [string]$Path = 'C:\Scripts\Update.ps1', [switch]$ReparsePoint)
$script:Acl = $Acl
$script:LogCalls = [System.Collections.Generic.List[string]]::new()
function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
    $script:LogCalls.Add("$Level $Message")
}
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
function Get-Item {
    param([string]$LiteralPath, [switch]$Force, [string]$ErrorAction)
    $attributes = [System.IO.FileAttributes]::Normal
    if ($ReparsePoint) { $attributes = [System.IO.FileAttributes]::ReparsePoint }
    return [pscustomobject]@{ Attributes = $attributes }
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
    $result = Protect-UpdatePath -Path $Path -RequireTrustedOwner:$RequireTrustedOwner -WhatIf:$WhatIf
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
                $definitions['Get-UpdateNormalizedPath'].Extent.Text
                $definitions['Get-UpdateSharedLocationReason'].Extent.Text
                $definitions['Get-UpdateUntrustedWriter'].Extent.Text
                $definitions['Protect-UpdatePath'].Extent.Text
            ) -join [Environment]::NewLine
            $script:SecurityInvokers[$scriptName] = [scriptblock]::Create(
                $prefix + [Environment]::NewLine + $functionText + [Environment]::NewLine + $suffix
            )

            $initializePrefix = $prefix.Replace('[switch]$WhatIf,', '[switch]$WhatIf, [switch]$Repair, [string]$ScriptDir = ''C:\Scripts'', [string]$StateDir = ''C:\ProgramData\HyperVHostUpdate'', [string[]]$StateItems,') + @'
$script:NewItemCalls = [System.Collections.Generic.List[string]]::new()
function Split-Path {
    param([string]$Path, [switch]$Parent)
    return $ScriptDir
}
function Join-Path {
    param([string]$Path, [string]$ChildPath)
    return "$Path\$ChildPath"
}
function Test-Path {
    param([string]$LiteralPath, [string]$PathType, [string]$ErrorAction)
    return ($LiteralPath -eq $StateDir -and $null -ne $StateItems)
}
function Get-ChildItem {
    param([string]$LiteralPath, [switch]$Force, [string]$ErrorAction)
    return @($StateItems | ForEach-Object { [pscustomobject]@{ Name = $_ } })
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
    if ($Repair) {
        Repair-UpdatePermission -ScriptPath "$ScriptDir\Update.ps1" -WhatIf:$WhatIf
    }
    else {
        $result = Initialize-UpdateSecurity -ScriptPath "$ScriptDir\Update.ps1" -StateDirectory $StateDir -WhatIf:$WhatIf
    }
}
catch {
    $errorMessage = $_.Exception.Message
}
return [pscustomobject]@{
    Result = $result
    ErrorMessage = $errorMessage
    NewItemCalls = @($script:NewItemCalls)
    LogCalls = @($script:LogCalls)
    SetAclCalls = @($script:SetAclCalls)
}
'@
            $initializeFunctionText = @(
                $definitions['Get-UpdateSid'].Extent.Text
                $definitions['Test-UpdateOwner'].Extent.Text
                $definitions['Test-UpdateAcl'].Extent.Text
                $definitions['Get-UpdateNormalizedPath'].Extent.Text
                $definitions['Get-UpdateSharedLocationReason'].Extent.Text
                $definitions['Get-UpdateUntrustedWriter'].Extent.Text
                $definitions['Protect-UpdatePath'].Extent.Text
                $definitions['Initialize-UpdateSecurity'].Extent.Text
                $definitions['Repair-UpdatePermission'].Extent.Text
            ) -join [Environment]::NewLine
            $script:InitializeInvokers[$scriptName] = [scriptblock]::Create(
                $initializePrefix + [Environment]::NewLine + $initializeFunctionText + [Environment]::NewLine + $initializeSuffix
            )
        }
    }

    AfterAll {
        foreach ($name in $script:SavedEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $script:SavedEnvironment[$name])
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

    It 'rejects reparse points before changing an ACL' {
        foreach ($scriptName in $script:SecurityInvokers.Keys) {
            $acl = New-MockAcl -OwnerValue 'S-1-5-32-544' -Rules @((New-MockRule -SidValue 'S-1-5-21-1000'))
            $result = & $script:SecurityInvokers[$scriptName] -Acl $acl -ReparsePoint
            $result.ErrorMessage | Should -Match 'Reparse' -Because $scriptName
            $result.SetAclCalls.Count | Should -Be 0 -Because $scriptName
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

    It 'never replaces the ACL of shared locations' {
        $sharedPaths = @(
            'C:\', 'D:', '\\server\share', 'C:\Windows', 'c:\windows\Temp\x', 'C:\Program Files\',
            'C:\ProgramData', 'C:\Users', 'C:\Users\admin\Desktop', 'C:/Users/admin/Downloads', '\\?\C:\'
        )
        foreach ($scriptName in $script:SecurityInvokers.Keys) {
            foreach ($path in $sharedPaths) {
                $acl = New-MockAcl -OwnerValue 'S-1-5-32-544' -Rules @((New-MockRule -SidValue 'S-1-5-32-545'))
                $result = & $script:SecurityInvokers[$scriptName] -Acl $acl -Path $path
                $result.ErrorMessage | Should -Match 'nicht veraendert' -Because "$scriptName $path"
                $result.SetAclCalls.Count | Should -Be 0 -Because "$scriptName $path"
            }
        }
    }

    It 'still protects dedicated folders' {
        foreach ($scriptName in $script:SecurityInvokers.Keys) {
            foreach ($path in @('C:\Scripts', 'C:\Program Files\Updater', 'C:\ProgramData\HyperVHostUpdate', 'C:\WindowsTools')) {
                $acl = New-MockAcl -OwnerValue 'S-1-5-32-544' -Rules @((New-MockRule -SidValue 'S-1-5-32-545'))
                $result = & $script:SecurityInvokers[$scriptName] -Acl $acl -Path $path
                $result.ErrorMessage | Should -Be '' -Because "$scriptName $path"
                $result.SetAclCalls.Count | Should -Be 1 -Because "$scriptName $path"
            }
        }
    }

    It 'aborts on a writable script folder without changing it' {
        foreach ($scriptName in $script:InitializeInvokers.Keys) {
            $acl = New-MockAcl -OwnerValue 'S-1-5-32-544' -Rules @((New-MockRule -SidValue 'S-1-5-32-545' -Rights 'Modify'))
            $result = & $script:InitializeInvokers[$scriptName] -Acl $acl
            $result.ErrorMessage | Should -Match 'RepairPermissions' -Because $scriptName
            $result.SetAclCalls.Count | Should -Be 0 -Because $scriptName
            $result.NewItemCalls.Count | Should -Be 0 -Because $scriptName
        }
    }

    It 'accepts read access for other accounts on the script folder' {
        foreach ($scriptName in $script:InitializeInvokers.Keys) {
            $acl = New-MockAcl -OwnerValue 'S-1-5-32-544' -Rules @(
                (New-MockRule -SidValue 'S-1-5-32-544'),
                (New-MockRule -SidValue 'S-1-5-32-545' -Rights 'ReadAndExecute, Synchronize')
            )
            $result = & $script:InitializeInvokers[$scriptName] -Acl $acl -WhatIf
            $result.ErrorMessage | Should -Be '' -Because $scriptName
            $result.LogCalls.Count | Should -Be 0 -Because $scriptName
        }
    }

    It 'warns instead of failing under WhatIf' {
        foreach ($scriptName in $script:InitializeInvokers.Keys) {
            $acl = New-MockAcl -OwnerValue 'S-1-5-32-544' -Rules @((New-MockRule -SidValue 'S-1-5-32-545' -Rights 'Modify'))
            $result = & $script:InitializeInvokers[$scriptName] -Acl $acl -WhatIf
            $result.ErrorMessage | Should -Be '' -Because $scriptName
            ($result.LogCalls -match '^Warning WhatIf').Count | Should -Be 2 -Because $scriptName
            $result.SetAclCalls.Count | Should -Be 0 -Because $scriptName
        }
    }

    It 'rejects shared or foreign state directories' {
        foreach ($scriptName in $script:InitializeInvokers.Keys) {
            $trusted = New-MockAcl -OwnerValue 'S-1-5-32-544' -Rules @((New-MockRule -SidValue 'S-1-5-32-544'))
            $result = & $script:InitializeInvokers[$scriptName] -Acl $trusted -StateDir 'C:\ProgramData'
            $result.ErrorMessage | Should -Match 'nicht zulaessig' -Because $scriptName

            $result = & $script:InitializeInvokers[$scriptName] -Acl $trusted -StateDir 'D:\Shared' -StateItems @('state.json', 'other.docx')
            $result.ErrorMessage | Should -Match 'fremde Dateien' -Because $scriptName
            $result.SetAclCalls.Count | Should -Be 0 -Because $scriptName
        }
    }

    It 'repairs the script folder only on request and never shared locations' {
        foreach ($scriptName in $script:InitializeInvokers.Keys) {
            $acl = New-MockAcl -OwnerValue 'S-1-5-32-544' -Rules @((New-MockRule -SidValue 'S-1-5-32-545' -Rights 'Modify'))
            $result = & $script:InitializeInvokers[$scriptName] -Acl $acl -Repair -WhatIf
            $result.SetAclCalls.Count | Should -Be 0 -Because $scriptName

            $result = & $script:InitializeInvokers[$scriptName] -Acl $acl -Repair -ScriptDir 'C:'
            $result.ErrorMessage | Should -Match 'wurzel' -Because $scriptName
            $result.SetAclCalls.Count | Should -Be 0 -Because $scriptName

            $result = & $script:InitializeInvokers[$scriptName] -Acl $acl -Repair
            $result.ErrorMessage | Should -Be '' -Because $scriptName
            $result.SetAclCalls.Count | Should -BeGreaterThan 0 -Because $scriptName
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
