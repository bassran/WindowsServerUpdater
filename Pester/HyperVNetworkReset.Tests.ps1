Describe 'Hyper-V virtual network adapter reconnect' {
    BeforeAll {
        $path = Join-Path (Join-Path $PSScriptRoot '..') 'Update-HyperVHost.ps1'
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        if (@($errors).Count -gt 0) {
            throw "Parser errors in Update-HyperVHost.ps1: $errors"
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
    [hashtable]$VmStates,
    [hashtable]$Adapters,
    [string[]]$PendingVms,
    [object[]]$BackupItems = @(),
    [bool]$BackupInitialized = $false,
    [string]$QueryFailVm = '',
    [string]$FailConnectAdapter = '',
    [int]$FailConnectCount = 0,
    [switch]$AlwaysFailConnect
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:CallLog = [System.Collections.Generic.List[string]]::new()
$script:LogEntries = [System.Collections.Generic.List[string]]::new()
$script:StateWrites = 0
$script:ConnectAttempts = @{}
function Get-VM {
    param([string]$Name, [string]$ErrorAction)
    if ($Name -eq $QueryFailVm) { throw 'Mock VM query failure' }
    if ($VmStates.ContainsKey($Name)) {
        return [pscustomobject]@{ Name = $Name; State = $VmStates[$Name] }
    }
    return $null
}
function Get-VMNetworkAdapter {
    param([string]$VMName, [string]$ErrorAction)
    if ($VMName -eq $QueryFailVm) { throw 'Mock adapter query failure' }
    if ($Adapters.ContainsKey($VMName)) { return @($Adapters[$VMName]) }
    return @()
}
function Disconnect-VMNetworkAdapter {
    param([object[]]$VMNetworkAdapter, [switch]$Confirm, [string]$ErrorAction)
    foreach ($adapter in $VMNetworkAdapter) {
        $script:CallLog.Add("Disconnect=$($adapter.VMName):$($adapter.Name)")
        $adapter.SwitchName = ''
    }
}
function Connect-VMNetworkAdapter {
    param([object[]]$VMNetworkAdapter, [string]$SwitchName, [switch]$Confirm, [string]$ErrorAction)
    foreach ($adapter in $VMNetworkAdapter) {
        $key = "$($adapter.VMName):$($adapter.Name)"
        if (-not $script:ConnectAttempts.ContainsKey($key)) { $script:ConnectAttempts[$key] = 0 }
        $script:ConnectAttempts[$key]++
        $script:CallLog.Add("Connect=$key@$SwitchName")
        if ($key -eq $FailConnectAdapter -and ($AlwaysFailConnect -or $script:ConnectAttempts[$key] -le $FailConnectCount)) {
            throw 'Mock connect failure'
        }
        $adapter.SwitchName = $SwitchName
    }
}
function Remove-VMNetworkAdapter { throw 'Remove-VMNetworkAdapter must not be called' }
function Add-VMNetworkAdapter { throw 'Add-VMNetworkAdapter must not be called' }
function Set-VMNetworkAdapter { throw 'Set-VMNetworkAdapter must not be called' }
function Write-UpdateState {
    param($State)
    $script:StateWrites++
    $script:CallLog.Add("StateWrite=$($State.Phase);Pending=$(@($State.NetworkResetPending) -join ';')")
    $null = $State | ConvertTo-Json -Depth 4
}
function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
    $script:LogEntries.Add("$Level=$Message")
}
'@
        $suffix = @'
$state = [pscustomobject]@{
    Phase = 'NetworkAdapterReset'
    Round = 0
    UpdateIds = @('completed-update')
    NetworkResetPending = $PendingVms
    NetworkAdapterBackups = $BackupItems
    NetworkAdapterBackupInitialized = $BackupInitialized
    LastNote = ''
}
$succeeded = Invoke-VmNetworkAdapterReconnect -State $state -VmNames $PendingVms
return [pscustomobject]@{
    Succeeded = [bool]$succeeded
    State = $state
    Calls = @($script:CallLog)
    Logs = @($script:LogEntries)
    StateWrites = $script:StateWrites
    ConnectAttempts = $script:ConnectAttempts
    Adapters = $Adapters
}
'@
        $functionNames = @(
            'Get-HyperVObjectProperty',
            'Set-HyperVObjectProperty',
            'Get-NetworkResetPendingVmNames',
            'Get-NetworkAdapterBackupItems',
            'Get-VmNetworkAdapterKey',
            'Get-VmNetworkAdapterSnapshot',
            'Test-VmNetworkAdapterConfiguration',
            'Invoke-VmNetworkAdapterReconnect'
        )
        $script:NetworkInvoker = [scriptblock]::Create((@(
            $prefix
            foreach ($name in $functionNames) { $definitions[$name].Extent.Text }
            $suffix
        ) -join [Environment]::NewLine))

        function New-TestAdapter {
            param(
                [string]$VMName,
                [string]$Name,
                [string]$AdapterId,
                [string]$SwitchName,
                [string]$MacAddress,
                [bool]$Dynamic = $true
            )
            return [pscustomobject]@{
                VMName = $VMName
                Name = $Name
                AdapterId = $AdapterId
                Id = $AdapterId
                SwitchName = $SwitchName
                MacAddress = $MacAddress
                DynamicMacAddressEnabled = $Dynamic
                IsManagementOs = $false
            }
        }

        function New-TestBackup {
            param($Adapter)
            return [pscustomobject]@{
                VMName = $Adapter.VMName
                Key = "AdapterId=$($Adapter.AdapterId)"
                Name = $Adapter.Name
                MacAddress = $Adapter.MacAddress
                DynamicMacAddressEnabled = $Adapter.DynamicMacAddressEnabled
                SwitchName = $Adapter.SwitchName
            }
        }
    }

    It 'disconnects and reconnects every connected adapter while preserving identity and MAC' {
        $adapters = @{
            VM1 = @(
                (New-TestAdapter -VMName 'VM1' -Name 'Domain' -AdapterId 'vm1-domain' -SwitchName 'DomainSwitch' -MacAddress '00155D000001'),
                (New-TestAdapter -VMName 'VM1' -Name 'Backup' -AdapterId 'vm1-backup' -SwitchName 'BackupSwitch' -MacAddress '00155D000002' -Dynamic $false),
                (New-TestAdapter -VMName 'VM1' -Name 'Offline' -AdapterId 'vm1-offline' -SwitchName '' -MacAddress '00155D000003')
            )
            VM2 = @(
                (New-TestAdapter -VMName 'VM2' -Name 'Domain' -AdapterId 'vm2-domain' -SwitchName 'DomainSwitch' -MacAddress '00155D000004')
            )
        }
        $result = & $script:NetworkInvoker -VmStates @{ VM1 = 'Running'; VM2 = 'Running' } -Adapters $adapters -PendingVms @('VM1', 'VM2')
        $result.Succeeded | Should -BeTrue
        $result.State.NetworkResetPending.Count | Should -Be 0
        $result.State.NetworkAdapterBackups.Count | Should -Be 0
        $result.State.NetworkAdapterBackupInitialized | Should -BeFalse
        $result.StateWrites | Should -Be 3
        $result.Adapters['VM1'][0].SwitchName | Should -Be 'DomainSwitch'
        $result.Adapters['VM1'][1].SwitchName | Should -Be 'BackupSwitch'
        $result.Adapters['VM1'][2].SwitchName | Should -Be ''
        $result.Adapters['VM1'][0].MacAddress | Should -Be '00155D000001'
        $result.Adapters['VM1'][0].DynamicMacAddressEnabled | Should -BeTrue
        $result.Adapters['VM1'][1].DynamicMacAddressEnabled | Should -BeFalse
        $result.Calls[0] | Should -Be 'StateWrite=NetworkAdapterReset;Pending=VM1;VM2'
        $result.Calls[1] | Should -Be 'Disconnect=VM1:Domain'
        $result.Calls[2] | Should -Be 'Disconnect=VM1:Backup'
        $result.Calls[3] | Should -Be 'Connect=VM1:Domain@DomainSwitch'
        $result.Calls[4] | Should -Be 'Connect=VM1:Backup@BackupSwitch'
        ($result.Calls -match 'VM1:Offline').Count | Should -Be 0
    }

    It 'completes a pending VM that has no virtual adapters' {
        $result = & $script:NetworkInvoker -VmStates @{ VM1 = 'Running' } -Adapters @{ VM1 = @() } -PendingVms @('VM1')
        $result.Succeeded | Should -BeTrue
        $result.State.NetworkResetPending.Count | Should -Be 0
        $result.StateWrites | Should -Be 2
        ($result.Calls -match '^(Disconnect|Connect)=').Count | Should -Be 0
    }

    It 'makes no network changes when any pending VM fails preflight' {
        $adapters = @{
            VM1 = @((New-TestAdapter -VMName 'VM1' -Name 'Domain' -AdapterId 'vm1-domain' -SwitchName 'DomainSwitch' -MacAddress '00155D000001'))
            VM2 = @((New-TestAdapter -VMName 'VM2' -Name 'Domain' -AdapterId 'vm2-domain' -SwitchName 'DomainSwitch' -MacAddress '00155D000002'))
        }
        $result = & $script:NetworkInvoker -VmStates @{ VM1 = 'Running'; VM2 = 'Off' } -Adapters $adapters -PendingVms @('VM1', 'VM2')
        $result.Succeeded | Should -BeFalse
        $result.StateWrites | Should -Be 0
        ($result.Calls -match '^(Disconnect|Connect)=').Count | Should -Be 0
        $result.State.NetworkResetPending.Count | Should -Be 2
        $result.Adapters['VM1'][0].SwitchName | Should -Be 'DomainSwitch'
    }

    It 'restores the original switch when the first connect fails' {
        $adapters = @{
            VM1 = @((New-TestAdapter -VMName 'VM1' -Name 'Domain' -AdapterId 'vm1-domain' -SwitchName 'DomainSwitch' -MacAddress '00155D000001'))
        }
        $result = & $script:NetworkInvoker -VmStates @{ VM1 = 'Running' } -Adapters $adapters -PendingVms @('VM1') -FailConnectAdapter 'VM1:Domain' -FailConnectCount 1
        $result.Succeeded | Should -BeFalse
        $result.Adapters['VM1'][0].SwitchName | Should -Be 'DomainSwitch'
        $result.State.NetworkResetPending | Should -Be @('VM1')
        $result.State.NetworkAdapterBackups.Count | Should -Be 1
        $result.State.NetworkAdapterBackupInitialized | Should -BeTrue
        $result.ConnectAttempts['VM1:Domain'] | Should -Be 2
        $result.StateWrites | Should -Be 1
    }

    It 'preserves pending state and reports manual checks when rollback also fails' {
        $adapters = @{
            VM1 = @((New-TestAdapter -VMName 'VM1' -Name 'Domain' -AdapterId 'vm1-domain' -SwitchName 'DomainSwitch' -MacAddress '00155D000001'))
        }
        $result = & $script:NetworkInvoker -VmStates @{ VM1 = 'Running' } -Adapters $adapters -PendingVms @('VM1') -FailConnectAdapter 'VM1:Domain' -AlwaysFailConnect
        $result.Succeeded | Should -BeFalse
        $result.Adapters['VM1'][0].SwitchName | Should -Be ''
        $result.State.NetworkResetPending | Should -Be @('VM1')
        $result.State.NetworkAdapterBackups.Count | Should -Be 1
        ($result.Logs -match 'manuell pruefen').Count | Should -Be 1
    }

    It 'uses the persisted switch backup after an earlier partial disconnect' {
        $adapter = New-TestAdapter -VMName 'VM1' -Name 'Domain' -AdapterId 'vm1-domain' -SwitchName '' -MacAddress '00155D000001'
        $backup = New-TestBackup -Adapter $adapter
        $backup.SwitchName = 'DomainSwitch'
        $result = & $script:NetworkInvoker -VmStates @{ VM1 = 'Running' } -Adapters @{ VM1 = @($adapter) } -PendingVms @('VM1') -BackupItems @($backup) -BackupInitialized $true
        $result.Succeeded | Should -BeTrue
        ($result.Calls -match '^Disconnect=').Count | Should -Be 0
        ($result.Calls -match '^Connect=VM1:Domain@DomainSwitch$').Count | Should -Be 1
        $result.Adapters['VM1'][0].SwitchName | Should -Be 'DomainSwitch'
        $result.State.NetworkResetPending.Count | Should -Be 0
    }

    It 'aborts before changes when adapter identity differs from the persisted backup' {
        $adapter = New-TestAdapter -VMName 'VM1' -Name 'Domain' -AdapterId 'vm1-domain' -SwitchName 'DomainSwitch' -MacAddress '00155D000099'
        $backup = New-TestBackup -Adapter $adapter
        $backup.MacAddress = '00155D000001'
        $result = & $script:NetworkInvoker -VmStates @{ VM1 = 'Running' } -Adapters @{ VM1 = @($adapter) } -PendingVms @('VM1') -BackupItems @($backup) -BackupInitialized $true
        $result.Succeeded | Should -BeFalse
        ($result.Calls -match '^(Disconnect|Connect)=').Count | Should -Be 0
        $result.State.NetworkResetPending | Should -Be @('VM1')
        $result.Adapters['VM1'][0].SwitchName | Should -Be 'DomainSwitch'
    }

    It 'does not overwrite an unexpected switch with the persisted backup' {
        $adapter = New-TestAdapter -VMName 'VM1' -Name 'Domain' -AdapterId 'vm1-domain' -SwitchName 'OtherSwitch' -MacAddress '00155D000001'
        $backup = New-TestBackup -Adapter $adapter
        $backup.SwitchName = 'DomainSwitch'
        $result = & $script:NetworkInvoker -VmStates @{ VM1 = 'Running' } -Adapters @{ VM1 = @($adapter) } -PendingVms @('VM1') -BackupItems @($backup) -BackupInitialized $true
        $result.Succeeded | Should -BeFalse
        ($result.Calls -match '^(Disconnect|Connect)=').Count | Should -Be 0
        $result.Adapters['VM1'][0].SwitchName | Should -Be 'OtherSwitch'
        $result.State.NetworkResetPending | Should -Be @('VM1')
    }
}

Describe 'Hyper-V network reset cleanup gate' {
    BeforeAll {
        $path = Join-Path (Join-Path $PSScriptRoot '..') 'Update-HyperVHost.ps1'
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        if (@($errors).Count -gt 0) { throw "Parser errors in Update-HyperVHost.ps1: $errors" }
        $definitions = @{}
        foreach ($functionAst in $ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
        }, $true)) {
            $definitions[$functionAst.Name] = $functionAst
        }

        $prefix = @'
param([bool]$NetworkResetSucceeds = $true, [bool]$RestoreSucceeds = $true, [string[]]$PendingVms = @('VM1'), [switch]$ResetNetwork)
Set-StrictMode -Version Latest
$script:CallLog = [System.Collections.Generic.List[string]]::new()
$script:LogFile = 'C:\Scripts\Logs\test.log'
function Invoke-VmRestore {
    param([string[]]$VmNames)
    $script:CallLog.Add('Restore')
    return $RestoreSucceeds
}
function Invoke-VmNetworkAdapterReconnect {
    param($State, [string[]]$VmNames)
    $script:CallLog.Add("NetworkReset=$($VmNames -join ';')")
    return $NetworkResetSucceeds
}
function Write-UpdateState {
    param($State)
    $script:CallLog.Add("StateWrite=$($State.Phase)")
}
function Remove-ResumeTask {
    param([string]$TaskName)
    $script:CallLog.Add('RemoveTask')
}
function Remove-UpdateState {
    $script:CallLog.Add('RemoveState')
}
function Write-Log {
    param([string]$Message, [string]$Level = 'Info')
}
function Send-LogByMail {
    param([string]$LogFilePath, [string]$Subject, [string]$SmtpServer, [int]$SmtpPort, [string]$SmtpFrom, [string]$SmtpTo, [string]$SmtpUser)
    $script:CallLog.Add('Email')
}
'@
        $suffix = @'
$state = [pscustomobject]@{
    Phase = 'Install'
    UpdateIds = @('completed-update')
    NetworkResetPending = $PendingVms
    NetworkAdapterBackups = @()
    NetworkAdapterBackupInitialized = $false
    LastNote = ''
}
$succeeded = Invoke-HyperVCleanup -VmNames @('VM1') -RestoreVms -ResetNetworkAdapters:$ResetNetwork -NetworkResetState $state -TaskName 'Task' -EmailConfig @{ SendEmail = $false } -Subject 'Test'
return [pscustomobject]@{
    Succeeded = [bool]$succeeded
    Calls = @($script:CallLog)
    State = $state
}
'@
        $script:CleanupInvoker = [scriptblock]::Create((@(
            $prefix
            $definitions['Get-HyperVObjectProperty'].Extent.Text
            $definitions['Get-NetworkResetPendingVmNames'].Extent.Text
            $definitions['Invoke-HyperVCleanup'].Extent.Text
            $suffix
        ) -join [Environment]::NewLine))
    }

    It 'runs network reconnect after restore and before task and state removal' {
        $result = & $script:CleanupInvoker -ResetNetwork
        $result.Succeeded | Should -BeTrue
        $result.Calls | Should -Be @('Restore', 'StateWrite=NetworkAdapterReset', 'NetworkReset=VM1', 'RemoveTask', 'RemoveState')
        $result.State.UpdateIds.Count | Should -Be 0
    }

    It 'preserves task and state when network reconnect fails' {
        $result = & $script:CleanupInvoker -ResetNetwork -NetworkResetSucceeds $false
        $result.Succeeded | Should -BeFalse
        $result.Calls | Should -Contain 'NetworkReset=VM1'
        $result.Calls | Should -Not -Contain 'RemoveTask'
        $result.Calls | Should -Not -Contain 'RemoveState'
    }

    It 'preserves task and state when pending contains an unsaved VM' {
        $result = & $script:CleanupInvoker -ResetNetwork -PendingVms @('VM1', 'UNSAVED')
        $result.Succeeded | Should -BeFalse
        ($result.Calls -match '^NetworkReset=').Count | Should -Be 0
        $result.Calls | Should -Not -Contain 'RemoveTask'
        $result.Calls | Should -Not -Contain 'RemoveState'
    }

    It 'does not run network reconnect without the explicit success gate' {
        $result = & $script:CleanupInvoker
        $result.Succeeded | Should -BeTrue
        ($result.Calls -match '^NetworkReset=').Count | Should -Be 0
        $result.Calls | Should -Contain 'RemoveTask'
        $result.Calls | Should -Contain 'RemoveState'
    }

    It 'does not start network reconnect when VM restore fails' {
        $result = & $script:CleanupInvoker -ResetNetwork -RestoreSucceeds $false
        $result.Succeeded | Should -BeFalse
        ($result.Calls -match '^NetworkReset=').Count | Should -Be 0
        $result.Calls | Should -Not -Contain 'RemoveTask'
        $result.Calls | Should -Not -Contain 'RemoveState'
    }
}
