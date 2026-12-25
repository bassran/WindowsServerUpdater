# ======================================================================================================
#  WindowsUpdateFull.ps1
# .SYNOPSYS: Performs a complete Windows system update. Prerequisites are checked
#            and installed, two restarts are performed and upon completion a status email
#            is sent to the specified recipient.
# .REQUIRES: Windows 10 Version 1809 or higher, Windows Server 2019 or higher, Powershell 5.1 or higher
# .AUTHOR:   bassran
# .REVISION: 02/24/2026
# ======================================================================================================

[CmdletBinding()]
param(
    [string[]]$RestartNetworkAdapter = @()
)

$ErrorActionPreference = 'Stop'

$scriptPath = $MyInvocation.MyCommand.Path
$scriptDir  = Split-Path $scriptPath -Parent
$taskName   = "WindowsUpdate-Script"
$stepFile   = "$env:ProgramData\WindowsUpdateScript_step.txt"

$computerName = $env:COMPUTERNAME
$date         = Get-Date -Format "yyyy-MM-dd"
$logFile      = Join-Path $scriptDir ($computerName + "_" + $date + "_WindowsUpdate.log")

# ==============================================================================
# SMTP Configuration
# Password files are created via Setup script (Setup-MailPassword.ps1).
# ==============================================================================
$smtpServer   = "smtp.example.com"
$smtpPort     = 587 # Adjust if your SMTP server uses a different port (e.g., 465 for SSL)
$smtpFrom     = "sender@example.com"
$smtpTo       = "recipient@example.com"
$smtpUser     = "sender@example.com"
$aesKeyFile = Join-Path $scriptDir "mail_aes.key"
$encPwdFile = Join-Path $scriptDir "mail_password.enc"

# ==============================================================================
# Logging
# ==============================================================================
function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $entry = "[$timestamp] [$Level] $Message"
    Write-Host $entry
    Add-Content -Path $logFile -Value $entry -Encoding UTF8
}

function Get-RestartNetworkAdapterArgument {
    param([string[]]$AdapterName)

    if (@($AdapterName).Count -eq 0) {
        return ''
    }

    $escapedAdapters = @($AdapterName | ForEach-Object {
        '"' + ($_ -replace '"', '\"') + '"'
    })
    return '-RestartNetworkAdapter ' + ($escapedAdapters -join ',')
}

function Restart-SelectedNetworkAdapter {
    param([string[]]$AdapterName)

    foreach ($name in @($AdapterName)) {
        if ([string]::IsNullOrWhiteSpace($name)) {
            continue
        }

        try {
            $adapter = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Name -eq $name })
            if ($adapter.Count -eq 0) {
                Write-Log "Network adapter not found: $name" "WARN"
                continue
            }

            Write-Log "Restarting network adapter '$name'..."
            $adapter | Restart-NetAdapter -ErrorAction Stop
            Write-Log "Network adapter '$name' restarted."
        }
        catch {
            Write-Log ("Warning restarting network adapter '" + $name + "': " + $_) "WARN"
        }
    }
}

# ==============================================================================
# Email sending
# $Subject: if empty, the file name is used as the subject (success case).
#           In case of error, "ERROR <HOSTNAME> <DATE>" is passed.
# ==============================================================================
function Send-LogByMail {
    param(
        [string]$LogFilePath,
        [string]$Subject = ""
    )

    Write-Log "Sending log file via email..."

    if (-not (Test-Path $aesKeyFile)) {
        Write-Log ("AES key file not found: " + $aesKeyFile) "ERROR"
        return
    }
    if (-not (Test-Path $encPwdFile)) {
        Write-Log ("Encrypted password not found: " + $encPwdFile) "ERROR"
        return
    }
    if (-not (Test-Path $LogFilePath)) {
        Write-Log ("Log file not found: " + $LogFilePath) "ERROR"
        return
    }

    try {
        $aesKey         = [System.IO.File]::ReadAllBytes($aesKeyFile)
        $encPwdString   = Get-Content $encPwdFile -Raw
        $securePassword = $encPwdString | ConvertTo-SecureString -Key $aesKey
        $credential     = New-Object System.Management.Automation.PSCredential($smtpUser, $securePassword)

        if ([string]::IsNullOrWhiteSpace($Subject)) {
            $Subject = [System.IO.Path]::GetFileName($LogFilePath)
            $body    = "Windows Update log from computer $computerName ($date). Log file attached."
        }
        else {
            $body = "Windows Update script ERROR on $computerName on $date. See attached log file for details."
        }

        $mailParams = @{
            SmtpServer  = $smtpServer
            Port        = $smtpPort
            UseSsl      = $true
            Credential  = $credential
            From        = $smtpFrom
            To          = $smtpTo
            Subject     = $Subject
            Body        = $body
            Attachments = $LogFilePath
        }

        Send-MailMessage @mailParams -ErrorAction Stop
        Write-Log "Email sent successfully to: $smtpTo"
    }
    catch {
        Write-Log ("Error sending email: " + $_) "ERROR"
    }
}

# Helper function: builds the error subject
function Get-ErrorSubject {
    $d = Get-Date -Format "yyyy-MM-dd"
    return "ERROR $computerName $d"
}

# ==============================================================================
# Main logic
# ==============================================================================
if (Test-Path $stepFile) {
    try {
        $stepContent = Get-Content $stepFile -Raw -ErrorAction Stop
        $step = if ([string]::IsNullOrWhiteSpace($stepContent)) { "1" } else { $stepContent.Trim() }
    }
    catch {
        Write-Log "Step file lesen fehlgeschlagen: $_" -Level "ERROR"
        Send-LogByMail -LogFilePath $logFile -Subject (Get-ErrorSubject)
        exit 1
    }
}
else {
    $step = "1"
}

Write-Log "================================================================"
Write-Log "Script started. Current step: $step"

switch ($step) {

    "1" {
        Write-Log "STEP 1: Setting up NuGet package provider..."

        try {
            $progressPreference = 'SilentlyContinue'

            Write-Log "Installing NuGet PackageProvider..."
            Install-PackageProvider -Name NuGet -Force -ErrorAction Stop | Out-Null
            Write-Log "NuGet PackageProvider installed. Step 1 successful."
        }
        catch {
            Write-Log ("Error in step 1: " + $_) "ERROR"
            Send-LogByMail -LogFilePath $logFile -Subject (Get-ErrorSubject)
            exit 1
        }

        try {
            Set-Content -Path $stepFile -Value "2" -Encoding UTF8 -ErrorAction Stop
            Write-Log "Step marker set to 2."

            Write-Log "Creating scheduled task '$taskName'..."
            $taskArguments = "-NoProfile -ExecutionPolicy Bypass -NonInteractive -File `"" + $scriptPath + "`""
            $adapterArgument = Get-RestartNetworkAdapterArgument -AdapterName $RestartNetworkAdapter
            if (-not [string]::IsNullOrWhiteSpace($adapterArgument)) {
                $taskArguments += " " + $adapterArgument
            }
            $action    = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $taskArguments
            $trigger   = New-ScheduledTaskTrigger -AtStartup
            $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -RunLevel Highest -LogonType ServiceAccount
            $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
            Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
            Write-Log "Scheduled task created successfully."
        }
        catch {
            Write-Log ("Error creating step marker or scheduled task: " + $_) -Level "ERROR"
            Send-LogByMail -LogFilePath $logFile -Subject (Get-ErrorSubject)
            exit 1
        }

        Write-Log "Restarting in 10 seconds..."
        Start-Sleep -Seconds 2
        shutdown.exe /r /t 10 /c "WindowsUpdate-Script: Restart after step 1" /d p:4:1
    }

    "2" {
        Write-Log "STEP 2: Install Windows updates..."

        try {
            Write-Log "Checking PSWindowsUpdate module..."
            if (-not (Get-Module -ListAvailable -Name PSWindowsUpdate)) {
                Write-Log "PSWindowsUpdate not found - installing..."
                Install-Module -Name PSWindowsUpdate -Force -Scope AllUsers -ErrorAction Stop | Out-Null
                Write-Log "PSWindowsUpdate installed."
            }
            else {
                Write-Log "PSWindowsUpdate already present."
            }

            Import-Module PSWindowsUpdate -Force -ErrorAction Stop
            Write-Log "PSWindowsUpdate module loaded."

            $ConfirmPreference = 'None'
            Write-Log "Searching for available Windows updates..."
            $updates = Get-WindowsUpdate -AcceptAll -IgnoreReboot

            if ($updates) {
                Write-Log ("Updates found: " + $updates.Count + " update(s). Starting installation...")
                Install-WindowsUpdate -AcceptAll -IgnoreReboot -AutoReboot:$false | ForEach-Object {
                    Write-Log ("  Update: " + $_.Title + " - Status: " + $_.Status)
                }
                Write-Log "Update installation completed."
            }
            else {
                Write-Log "No updates available."
            }
        }
        catch {
            Write-Log ("Error in step 2: " + $_) "ERROR"
            Send-LogByMail -LogFilePath $logFile -Subject (Get-ErrorSubject)
            exit 1
        }

        try {
            Set-Content -Path $stepFile -Value "3" -Encoding UTF8 -ErrorAction Stop
            Write-Log "Step marker set to 3."
        }
        catch {
            Write-Log ("Error setting step marker: " + $_) -Level "ERROR"
            Send-LogByMail -LogFilePath $logFile -Subject (Get-ErrorSubject)
            exit 1
        }
        Write-Log "Restarting in 10 seconds..."
        shutdown.exe /r /t 10 /c "Installing Windows updates" /d p:4:1
    }

    "3" {
        Write-Log "STEP 3: Cleaning up after updates..."

        if (@($RestartNetworkAdapter).Count -gt 0) {
            Write-Log "Warte 60 Sekunden vor dem konfigurierten Netzwerkadapter-Neustart..."
            Start-Sleep -Seconds 60
            Restart-SelectedNetworkAdapter -AdapterName $RestartNetworkAdapter
            Start-Sleep -Seconds 5
        }
        else {
            Write-Log "Kein Netzwerkadapter-Neustart konfiguriert."
        }

        Remove-Item $stepFile -Force -ErrorAction SilentlyContinue
        Write-Log "Step marker file removed."

        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
        Write-Log "Scheduled task removed."

        Write-Log "================================================================"
        Write-Log "FINISHED: Windows Update process completed successfully!"

        # Success email - subject = file name.
        Send-LogByMail -LogFilePath $logFile
    }

    default {
        Write-Log ("Unknown step '" + $step + "' - aborting.") "ERROR"
        Send-LogByMail -LogFilePath $logFile -Subject (Get-ErrorSubject)
        exit 1
    }
}
