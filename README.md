# WindowsServerUpdater

> **Sprache / Language:** [Deutsch](#deutsch) | [English](#english)

---

## Deutsch

PowerShell-Werkzeugsammlung zur zuverlässigen und nachvollziehbaren Verwaltung von Windows-Server-Updates.

## Übersicht

Dieses Repository enthält zwei unabhängige Update-Skripte und unterstützende Werkzeuge:

| Skript | Zweck |
|--------|-------|
| **`Update-HyperVHost.ps1`** | Aktualisiert einen **Hyper-V-Host**: Fahrt laufende VMs kontrolliert herunter, installiert Windows-Updates über die WUA-COM-API, führt bei Bedarf mehrere Neustarts durch und startet die VMs anschließend wieder. Der Zustand wird über Neustarts hinweg per Zustandsdatei und Boot-Scheduled-Task persisted. |
| **`WindowsUpdateFull.ps1`** | **Allgemeines** 3-Schritt-Update (NuGet-Einrichtung → Windows-Updates via PSWindowsUpdate → Cleanup) mit E-Mail-Bericht. Behandelt **keine** Hyper-V-VMs. |
| **`Setup-MailPassword.ps1`** | Einmalige Einrichtung: Verschlüsselt das SMTP-Passwort (AES-256) und beschränkt die Dateiberechtigungen auf SYSTEM/Administratoren. |
| **`Test-MailVersand.ps1`** | SMTP-Diagnosewerkzeug: Testet DNS, TCP-Konnektivität und sendet eine Test-E-Mail. |
| **`WindowsUpdateFull_Starter.cmd`** | Starter für `WindowsUpdateFull.ps1` mit automatischer UAC-Erhöhung. |

---

## Update-HyperVHost.ps1 (Hyper-V-Host-Update)

### Features

- **Kontrolliertes VM-Herunterfahren**: Laufende VMs werden per Gast-Shutdown mit konfigurierbarem Timeout heruntergefahren (`-VmShutdownTimeoutSeconds`, Standard 600s). Diese Zeit gilt für den kontrollierten Gast-Shutdown; ein erlaubter Force-Shutdown erfolgt danach ohne zusätzliche Wartezeit. Bei Timeout oder einem Shutdown-Fehler bricht das Skript standardmäßig ab und stellt die zuvor laufenden VMs nach Möglichkeit wieder her. Ein hartes Abschalten erfolgt nur mit ausdrücklich gesetztem `-AllowForceVmShutdown`; vorher wird eine Warnung protokolliert und bei aktivierter E-Mail-Benachrichtigung versendet.
- **Windows Update über WUA-COM-API**: Kein externes Modul erforderlich. Updates werden über die native `Microsoft.Update.Session`-COM-Schnittstelle gesucht, heruntergeladen und installiert. Läuft als Hintergrund-Job mit konfigurierbarem Timeout (`-UpdateTimeoutSeconds`, Standard 7200s).
- **Multi-Reboot-Unterstützung**: Wenn Updates mehrere Neustarts erfordern (z. B. CBS/Servicing-Stack-Updates), setzt das Skript nach jedem Neustart automatisch über einen Boot-Scheduled-Task fort. Konfigurierbare maximale Runden (`-MaxRestartRounds`, Standard 3).
- **Umfassende Neustart-Erkennung**: Prüft CBS (`RebootPending`, `PackagesPending`), Windows Update (`RebootRequired`), `PendingFileRenameOperations` und ausstehende Computernamen-Änderungen.
- **Zustandspersistenz**: Eine JSON-Zustandsdatei (`%ProgramData%\HyperVHostUpdate\state.json`) verfolgt den Fortschritt über Neustarts hinweg. Bei einem Absturz werden die zuvor laufenden VMs gespeichert und wiederhergestellt.
- **VM-Wiederherstellung**: Nach der Installation aller Updates werden die zuvor laufenden VMs neu gestartet. Einzelne Startfehler werden protokolliert, ohne die übrigen Starts abzubrechen.
- **E-Mail-Benachrichtigung** (optional): Status-E-Mail mit Log-Datei als Anhang bei Abschluss oder Fehler.
- **Log-Rotation**: Log-Dateien, die älter als `-LogRetentionDays` (Standard 14) Tage sind, werden automatisch aufgeräumt.
- **Einzelinstanz-Sicherstellung**: Ein globaler Mutex verhindert parallele Ausführungen.
- **WhatIf-Unterstützung**: `-WhatIf` zeigt, was passieren würde, ohne Änderungen vorzunehmen (vollständig unterstützt in Initial- und Resume-Pfad).

### Verwendung

```powershell
# Probelauf (zeigt, was passieren würde)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 -WhatIf

# Standardlauf
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1

# Mit E-Mail-Benachrichtigung
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 `
    -SendEmail -SmtpServer 'smtp.example.com' -SmtpPort 587 `
    -SmtpFrom 'sender@example.com' -SmtpTo 'admin@example.com' `
    -SmtpUser 'sender@example.com'
```

### Parameter

| Parameter | Standard | Beschreibung |
|-----------|----------|--------------|
| `-MaxRestartRounds` | `3` | Maximale Anzahl Neustart-Zyklen (1–10) |
| `-VmShutdownTimeoutSeconds` | `600` | Timeout für kontrolliertes VM-Herunterfahren in Sekunden (30–1800) |
| `-AllowForceVmShutdown` | `$false` | Erlaubt hartes Abschalten nach Timeout oder Shutdown-Fehler; ohne diesen Schalter bricht das Skript ab |
| `-UpdateFilterString` | `'IsInstalled=0 and IsHidden=0'` | WUA-Suchfilter für Updates |
| `-StateDirectory` | `%ProgramData%\HyperVHostUpdate` | Verzeichnis für die Zustandsdatei |
| `-ResumeTaskName` | `HyperVHostUpdateResume` | Name des Boot-Scheduled-Tasks |
| `-LogDirectory` | `<Skriptordner>\Logs` | Log-Dateiverzeichnis |
| `-UpdateTimeoutSeconds` | `7200` | Timeout für den Windows-Update-Job (0–43200) |
| `-StartupDelaySeconds` | `60` | Wartezeit nach dem Boot vor dem Fortsetzen (0–600) |
| `-LogRetentionDays` | `14` | Tage zur Aufbewahrung der Log-Dateien (1–365) |
| `-SendEmail` | `$false` | E-Mail-Benachrichtigung aktivieren |
| `-SmtpServer` / `-SmtpPort` / `-SmtpFrom` / `-SmtpTo` / `-SmtpUser` | – | SMTP-Konfiguration (siehe E-Mail-Einrichtung unten) |

### Voraussetzungen

- Windows Server 2016+ oder Windows 10/11 mit installierter Hyper-V-Rolle
- PowerShell 5.1+
- Administratorrechte
- Für E-Mail: `mail_aes.key` und `mail_password.enc` im Skriptverzeichnis (erstellt über `Setup-MailPassword.ps1`)

### Manueller Abbruch / Rollback

Wenn du den Update-Prozess manuell abbrechen musst:

1. Starte die VMs manuell im Hyper-V-Manager
2. Lösche den Scheduled Task: `Unregister-ScheduledTask -TaskName 'HyperVHostUpdateResume' -Confirm:$false`
3. Lösche die Zustandsdatei: `Remove-Item "$env:ProgramData\HyperVHostUpdate\state.json" -Force`

---

## WindowsUpdateFull.ps1 (Allgemeines Update)

### Features

Dreistufige Ausführung mit Systemneustarts dazwischen:

- **Schritt 1**: Installiert den NuGet-Paketprovider (Voraussetzung für PSWindowsUpdate), erstellt dann einen Scheduled Task zur automatischen Fortsetzung nach dem Neustart
- **Schritt 2**: Prüft Windows-Updates und installiert sie über das `PSWindowsUpdate`-Modul, ohne Netzwerkadapter neu zu starten
- **Schritt 3**: Startet optional ausschließlich die über `-RestartNetworkAdapter` ausgewählten Netzwerkadapter neu, führt Cleanup und Entfernen des Scheduled Tasks durch und versendet das Log per E-Mail

> **Hinweis**: Dieses Skript behandelt **keine** Hyper-V-VMs. Für Hyper-V-Hosts verwende stattdessen `Update-HyperVHost.ps1`.

### Verwendung

1. Kopiere `Setup-MailPassword.ps1`, `WindowsUpdateFull.ps1` und `WindowsUpdateFull_Starter.cmd` in denselben Ordner auf dem Zielsystem (z. B. `C:\Scripts`)
2. Führe `Setup-MailPassword.ps1` als Administrator aus, um die verschlüsselten Passwortdateien zu erstellen
3. Bearbeite den **SMTP-Konfigurationsabschnitt** in `WindowsUpdateFull.ps1` (Server, Port, Absender, Empfänger)
4. Führe `WindowsUpdateFull_Starter.cmd` als Administrator aus (oder direkt: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\WindowsUpdateFull.ps1`)
5. Warte auf die Status-E-Mail

Ein abschließender Netzwerkadapter-Neustart ist optional und wird nur für explizit benannte Adapter ausgeführt. Beispiel in einer administrativen PowerShell:

```powershell
.\WindowsUpdateFull.ps1 -RestartNetworkAdapter @('Ethernet', 'Management')
```

Ohne `-RestartNetworkAdapter` wird kein Adapter neu gestartet. Die Auswahl wird an den Scheduled Task übergeben und bleibt dadurch über die Neustarts hinweg erhalten.

---

## E-Mail-Einrichtung (von beiden Skripten gemeinsam genutzt)

Sowohl `WindowsUpdateFull.ps1` als auch `Update-HyperVHost.ps1` verwenden dieselben verschlüsselten Zugangsdaten:

1. Führe **`Setup-MailPassword.ps1`** als Administrator aus – dies erstellt:
   - `mail_aes.key` (256-Bit-AES-Schlüssel)
   - `mail_password.enc` (verschlüsseltes SMTP-Passwort)
2. Beide Dateien sind per ACL geschützt: Nur **SYSTEM** und **Administratoren** haben Zugriff
3. Lege die Dateien im gleichen Verzeichnis wie die Skripte ab

### E-Mail-Konfiguration testen

Führe **`Test-MailVersand.ps1`** aus, um die SMTP-Konnektivität zu diagnostizieren:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Test-MailVersand.ps1
```

Das Werkzeug prüft: Zugangsdaten → Passwort-Entschlüsselung → DNS-Auflösung → TCP-Konnektivität → Test-E-Mail-Versand. Bearbeite vorher den SMTP-Konfigurationsabschnitt oben im Skript.

---

## Dateiübersicht

```
WindowsServerUpdater/
├── Update-HyperVHost.ps1           # Hyper-V-Host-Update (VM-bewusst, Multi-Reboot)
├── WindowsUpdateFull.ps1           # Allgemeines 3-Schritt-Update
├── WindowsUpdateFull_Starter.cmd   # UAC-Startprogramm für WindowsUpdateFull.ps1
├── Setup-MailPassword.ps1          # SMTP-Zugangsdaten-Setup (AES-256-verschlüsselt)
├── Test-MailVersand.ps1            # SMTP-Diagnosewerkzeug
├── LICENSE
├── README.md                       # Zweisprachige Dokumentation
└── README.de.md                    # Verweis auf den deutschen Abschnitt
```

---

## English

PowerShell toolset to manage Windows Server updates, reliable and trackable.

## Overview

This repository contains two independent update scripts and supporting tools:

| Script | Purpose |
|--------|---------|
| **`Update-HyperVHost.ps1`** | Updates a **Hyper-V host**: shuts down running VMs gracefully, installs Windows updates via the WUA COM API, performs multiple reboots as needed, and restarts the VMs afterwards. State is persisted across reboots via a state file and a boot scheduled task. |
| **`WindowsUpdateFull.ps1`** | **General-purpose** 3-step update (NuGet setup → Windows updates via PSWindowsUpdate → cleanup) with email reporting. Does **not** handle Hyper-V VMs. |
| **`Setup-MailPassword.ps1`** | One-time setup: encrypts the SMTP password (AES-256) and restricts file permissions to SYSTEM/Administrators. |
| **`Test-MailVersand.ps1`** | SMTP diagnostic tool: tests DNS, TCP connectivity, and sends a test email. |
| **`WindowsUpdateFull_Starter.cmd`** | Launcher for `WindowsUpdateFull.ps1` with automatic UAC elevation. |

---

## Update-HyperVHost.ps1 (Hyper-V Host Update)

### Features

- **Graceful VM shutdown**: Running VMs are shut down via guest OS shutdown with configurable timeout (`-VmShutdownTimeoutSeconds`, default 600s). This is the wait time for the guest OS shutdown; an allowed forced shutdown follows immediately afterwards, with no additional delay. On timeout or shutdown failure, the script aborts by default and restores previously running VMs where possible. VMs are forcefully turned off only when `-AllowForceVmShutdown` is explicitly specified. Before a forced shutdown, a warning is logged and, if email notification is enabled, sent by email.
- **Windows Update via WUA COM API**: No external module required. Updates are searched, downloaded, and installed using the native `Microsoft.Update.Session` COM interface. Runs as a background job with configurable timeout (`-UpdateTimeoutSeconds`, default 7200s).
- **Multi-reboot support**: If updates require multiple reboots (e.g., CBS/servicing stack updates), the script automatically continues after each reboot via a boot scheduled task. Configurable maximum rounds (`-MaxRestartRounds`, default 3).
- **Comprehensive reboot detection**: Checks CBS (`RebootPending`, `PackagesPending`), Windows Update (`RebootRequired`), `PendingFileRenameOperations`, and pending computer name changes.
- **State persistence**: A JSON state file (`%ProgramData%\HyperVHostUpdate\state.json`) tracks progress across reboots. If the script crashes, previously running VMs are remembered and restored.
- **VM restore**: After all updates are installed, previously running VMs are restarted. Individual VM start failures are logged without aborting the remaining restores.
- **Email notification** (optional): Status email with log file attached on completion or failure.
- **Log rotation**: Log files older than `-LogRetentionDays` (default 14) are automatically cleaned up.
- **Single-instance enforcement**: A global mutex prevents concurrent executions.
- **WhatIf support**: `-WhatIf` shows what would happen without making changes (fully supported in both initial and resume paths).

### Usage

```powershell
# Dry run (shows what would happen)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 -WhatIf

# Standard run
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1

# With email notification
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 `
    -SendEmail -SmtpServer 'smtp.example.com' -SmtpPort 587 `
    -SmtpFrom 'sender@example.com' -SmtpTo 'admin@example.com' `
    -SmtpUser 'sender@example.com'
```

### Parameters

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-MaxRestartRounds` | `3` | Maximum number of reboot cycles (1–10) |
| `-VmShutdownTimeoutSeconds` | `600` | Graceful VM shutdown timeout in seconds (30–1800) |
| `-AllowForceVmShutdown` | `$false` | Allows forceful shutdown after timeout or shutdown failure; without this switch, the script aborts |
| `-UpdateFilterString` | `'IsInstalled=0 and IsHidden=0'` | WUA search filter for updates |
| `-StateDirectory` | `%ProgramData%\HyperVHostUpdate` | Directory for the state file |
| `-ResumeTaskName` | `HyperVHostUpdateResume` | Name of the boot scheduled task |
| `-LogDirectory` | `<script dir>\Logs` | Log file directory |
| `-UpdateTimeoutSeconds` | `7200` | Timeout for the Windows Update job (0–43200) |
| `-StartupDelaySeconds` | `60` | Wait time after boot before continuing (0–600) |
| `-LogRetentionDays` | `14` | Days to keep log files (1–365) |
| `-SendEmail` | `$false` | Enable email notification |
| `-SmtpServer` / `-SmtpPort` / `-SmtpFrom` / `-SmtpTo` / `-SmtpUser` | – | SMTP configuration (see email setup below) |

### Requirements

- Windows Server 2016+ or Windows 10/11 with Hyper-V role installed
- PowerShell 5.1+
- Administrator rights
- For email: `mail_aes.key` and `mail_password.enc` in the script directory (created via `Setup-MailPassword.ps1`)

### Manual abort / rollback

If you need to abort the update process manually:

1. Start the VMs manually in Hyper-V Manager
2. Delete the scheduled task: `Unregister-ScheduledTask -TaskName 'HyperVHostUpdateResume' -Confirm:$false`
3. Delete the state file: `Remove-Item "$env:ProgramData\HyperVHostUpdate\state.json" -Force`

---

## WindowsUpdateFull.ps1 (General-Purpose Update)

### Features

Three-stage execution separated by system restarts:

- **Step 1**: Installs the NuGet package provider (required for PSWindowsUpdate), then creates a scheduled task for automatic continuation after reboot
- **Step 2**: Checks for Windows updates and installs them via the `PSWindowsUpdate` module without restarting network adapters
- **Step 3**: Optionally restarts only the network adapters selected with `-RestartNetworkAdapter`, performs cleanup, removes the scheduled task, and emails the log

> **Note**: This script does **not** handle Hyper-V VMs. For Hyper-V hosts, use `Update-HyperVHost.ps1` instead.

### Usage

1. Copy `Setup-MailPassword.ps1`, `WindowsUpdateFull.ps1`, and `WindowsUpdateFull_Starter.cmd` into the same folder on the target server (e.g., `C:\Scripts`)
2. Run `Setup-MailPassword.ps1` as administrator to create the encrypted password files
3. Edit the **SMTP configuration** section in `WindowsUpdateFull.ps1` (server, port, sender, recipient)
4. Run `WindowsUpdateFull_Starter.cmd` as administrator (or directly: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\WindowsUpdateFull.ps1`)
5. Wait for the status email

A final network adapter restart is optional and runs only for explicitly named adapters. Example in an administrative PowerShell:

```powershell
.\WindowsUpdateFull.ps1 -RestartNetworkAdapter @('Ethernet', 'Management')
```

Without `-RestartNetworkAdapter`, no adapter is restarted. The selection is passed to the scheduled task and preserved across reboots.

---

## Email Setup (shared by both scripts)

Both `WindowsUpdateFull.ps1` and `Update-HyperVHost.ps1` use the same encrypted credential files:

1. Run **`Setup-MailPassword.ps1`** as administrator – this creates:
   - `mail_aes.key` (256-bit AES key)
   - `mail_password.enc` (encrypted SMTP password)
2. Both files are ACL-protected: only **SYSTEM** and **Administrators** have access
3. Place the files in the same directory as the scripts

### Test email configuration

Run **`Test-MailVersand.ps1`** to diagnose SMTP connectivity:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Test-MailVersand.ps1
```

The tool checks: credential files → password decryption → DNS resolution → TCP connectivity → test email delivery. Edit the SMTP configuration section at the top of the script first.

---

## File Overview

```
WindowsServerUpdater/
├── Update-HyperVHost.ps1           # Hyper-V host update (VM-aware, multi-reboot)
├── WindowsUpdateFull.ps1           # General-purpose 3-step update
├── WindowsUpdateFull_Starter.cmd   # UAC-elevating launcher for WindowsUpdateFull.ps1
├── Setup-MailPassword.ps1          # SMTP credential setup (AES-256 encrypted)
├── Test-MailVersand.ps1            # SMTP diagnostic tool
├── LICENSE
├── README.md                       # Bilingual documentation
└── README.de.md                    # Link to the German section
```
