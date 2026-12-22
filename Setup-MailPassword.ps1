# ==============================================================================
# Setup-MailPassword.ps1
# Einmalig ausfuehren um das SMTP-Passwort AES-verschluesselt zu speichern.
# Die erzeugten Dateien (mail_aes.key + mail_password.enc) muessen im
# gleichen Ordner wie die Skripte liegen, die den Mailversand nutzen:
#   - WindowsUpdateFull.ps1
#   - Update-HyperVHost.ps1
#   - Test-MailVersand.ps1
# Benoetigt Administratorrechte (fuer das Setzen der Dateiberechtigungen).
# ==============================================================================

$ErrorActionPreference = 'Stop'

# --- Admin-Pruefung ---
$identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host ""
    Write-Host "FEHLER: Administratorrechte erforderlich." -ForegroundColor Red
    Write-Host "Bitte PowerShell als Administrator starten und erneut ausfuehren." -ForegroundColor Red
    Write-Host ""
    exit 1
}

$scriptDir  = Split-Path $MyInvocation.MyCommand.Path -Parent
$aesKeyFile = Join-Path $scriptDir "mail_aes.key"
$encPwdFile = Join-Path $scriptDir "mail_password.enc"

Write-Host ""
Write-Host "=== SMTP Passwort Setup ===" -ForegroundColor Cyan
Write-Host "Die Dateien werden gespeichert in: $scriptDir"
Write-Host ""

# Warnung bei vorhandenen Dateien
if ((Test-Path $aesKeyFile) -or (Test-Path $encPwdFile)) {
    Write-Host "Achtung: Es existieren bereits Schlüssel-/Passwortdateien." -ForegroundColor Yellow
    $overwrite = Read-Host "Ueberschreiben? (j/n)"
    if ($overwrite -ne 'j') {
        Write-Host "Abgebrochen." -ForegroundColor Yellow
        exit 0
    }
}

# Passwort sicher einlesen (wird nicht im Klartext angezeigt)
$securePassword = Read-Host -Prompt "SMTP-Passwort eingeben" -AsSecureString

try {
    # 256-Bit AES-Schluessel zufaellig generieren
    $aesKey = New-Object byte[] 32
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($aesKey)

    # Passwort mit AES-Key verschluesseln
    $encryptedPassword = $securePassword | ConvertFrom-SecureString -Key $aesKey

    # Dateien speichern
    [System.IO.File]::WriteAllBytes($aesKeyFile, $aesKey)
    Set-Content -Path $encPwdFile -Value $encryptedPassword -Encoding UTF8 -ErrorAction Stop

    Write-Host ""
    Write-Host "Fertig! Folgende Dateien wurden erstellt:" -ForegroundColor Green
    Write-Host "  AES-Key  : $aesKeyFile"
    Write-Host "  Passwort : $encPwdFile"
    Write-Host ""
    Write-Host "Hinweis: Beide Dateien sind vertraulich - Zugriff einschraenken!" -ForegroundColor Yellow

    # SIDs verwenden - sprachunabhaengig (funktioniert auf DE/EN/FR/...)
    # S-1-5-18          = SYSTEM
    # S-1-5-32-544      = Administratoren / Administrators (built-in)
    $sidSystem = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-18")
    $sidAdmins = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-544")

    foreach ($targetFile in @($aesKeyFile, $encPwdFile)) {
        $ruleSystem = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $sidSystem, "FullControl", "Allow")
        $ruleAdmins = New-Object System.Security.AccessControl.FileSystemAccessRule(
            $sidAdmins, "FullControl", "Allow")

        $acl = Get-Acl $targetFile -ErrorAction Stop
        $acl.SetAccessRuleProtection($true, $false)
        $acl.AddAccessRule($ruleSystem)
        $acl.AddAccessRule($ruleAdmins)
        Set-Acl -Path $targetFile -AclObject $acl -ErrorAction Stop
    }

    Write-Host "Berechtigungen gesetzt: Nur SYSTEM und Administratoren haben Zugriff." -ForegroundColor Green
    Write-Host ""
}
catch {
    Write-Host ""
    Write-Host "FEHLER bei der Einrichtung: $_" -ForegroundColor Red
    Write-Host ""
    exit 1
}
