# WindowsServerUpdater

> **Sprache / Language:** [Deutsch](#deutsch) | [English](#english)

---

## Deutsch

PowerShell-Werkzeugsammlung zur zuverlässigen und nachvollziehbaren Verwaltung von Windows-Server-Updates.

## Übersicht

Dieses Repository enthält zwei unabhängige Update-Skripte und unterstützende Werkzeuge:

| Skript | Zweck |
|--------|-------|
| **`Update-HyperVHost.ps1`** | Aktualisiert einen **Hyper-V-Host**: Fahrt laufende VMs kontrolliert herunter, installiert freigegebene Sicherheits- und Qualitätsupdates über die WUA-COM-API, führt bei Bedarf mehrere Neustarts durch und startet die VMs anschließend wieder. Der Zustand wird über Neustarts hinweg per Zustandsdatei und Boot-Scheduled-Task persisted. |
| **`WindowsUpdateFull.ps1`** | **Allgemeines** Update für physische Maschinen und normale VMs (NuGet bei Bedarf → freigegebene Sicherheits- und Qualitätsupdates via PSWindowsUpdate → bedarfsabhängige Neustarts/Resume → Cleanup) mit E-Mail-Bericht. Die VM-Behandlung auf dem Hyper-V-Host bleibt dem Hyper-V-Skript vorbehalten. |
| **`Setup-MailPassword.ps1`** | Einmalige Einrichtung: Verschlüsselt das SMTP-Passwort (AES-256) und beschränkt die Dateiberechtigungen auf SYSTEM/Administratoren. |
| **`Test-MailVersand.ps1`** | SMTP-Diagnosewerkzeug: Testet DNS, TCP-Konnektivität und sendet eine Test-E-Mail. |
| **`WindowsUpdateFull_Starter.cmd`** | Starter für `WindowsUpdateFull.ps1` mit automatischer UAC-Erhöhung. |

---

## Update-HyperVHost.ps1 (Hyper-V-Host-Update)

### Features

- **Kontrolliertes VM-Herunterfahren**: Laufende VMs werden per Gast-Shutdown mit konfigurierbarem Timeout heruntergefahren (`-VmShutdownTimeoutSeconds`, Standard 600s). Diese Zeit gilt für den kontrollierten Gast-Shutdown; ein erlaubter Force-Shutdown erfolgt danach ohne zusätzliche Wartezeit. Bei Timeout oder einem Shutdown-Fehler bricht das Skript standardmäßig ab und stellt die zuvor laufenden VMs nach Möglichkeit wieder her. Ein hartes Abschalten erfolgt nur mit ausdrücklich gesetztem `-AllowForceVmShutdown`; vorher wird eine Warnung protokolliert und bei aktivierter E-Mail-Benachrichtigung versendet.
- **Windows Update über WUA-COM-API**: Kein externes Modul erforderlich. Nur freigegebene Updates werden über die native `Microsoft.Update.Session`-COM-Schnittstelle gesucht, heruntergeladen und installiert. Läuft als Hintergrund-Job mit konfigurierbarem Timeout (`-UpdateTimeoutSeconds`, Standard 7200s).
- **Multi-Reboot-Unterstützung**: Wenn Updates mehrere Neustarts erfordern (z. B. CBS/Servicing-Stack-Updates), setzt das Skript nach jedem Neustart automatisch über einen Boot-Scheduled-Task fort. Konfigurierbare maximale Runden (`-MaxRestartRounds`, Standard 3).
- **Umfassende Neustart-Erkennung**: Prüft CBS (`RebootPending`, `PackagesPending`), Windows Update (`RebootRequired`), `PendingFileRenameOperations` und ausstehende Computernamen-Änderungen.
- **Zustandspersistenz**: Eine JSON-Zustandsdatei (`%ProgramData%\HyperVHostUpdate\state.json`) verfolgt den Fortschritt über Neustarts hinweg. Bei einem Absturz werden die zuvor laufenden VMs gespeichert und wiederhergestellt.
- **VM-Wiederherstellung**: Nach der Installation aller freigegebenen Updates werden die zuvor laufenden VMs neu gestartet. Einzelne Startfehler werden protokolliert, ohne die übrigen Starts abzubrechen.
- **E-Mail-Benachrichtigung** (optional): Status-E-Mail mit Log-Datei als Anhang bei Abschluss oder Fehler.
- **Log-Rotation**: Log-Dateien, die älter als `-LogRetentionDays` (Standard 14) Tage sind, werden automatisch aufgeräumt.
- **Einzelinstanz-Sicherstellung**: Ein globaler Mutex verhindert parallele Ausführungen.
- **WhatIf-Unterstützung**: `-WhatIf` zeigt, was passieren würde, ohne Änderungen vorzunehmen (vollständig unterstützt in Initial- und Resume-Pfad).

### Verwendung

```powershell
# Probelauf (zeigt, was passieren würde)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 -WhatIf

# Nur Update-Auswahl prüfen, ohne Installation oder VM-/Host-Aktionen
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 -PreviewOnly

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
| `-PreviewOnly` | `$false` | Nur suchen und Entscheidungen protokollieren; keine Installation, VMs, Neustarts, Tasks, State- oder E-Mail-Aktionen |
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

Zustandsbasierte Ausführung mit bedarfsabhängigen Neustarts:

- **Initial**: Prüft den NuGet-Paketprovider und installiert ihn nur bei Bedarf; für diesen Schritt ist kein eigener Neustart vorgesehen.
- **Updates**: Prüft und installiert ausschließlich freigegebene Updates über `PSWindowsUpdate` mit Kompatibilitätsprüfung; eine Neuinstallation verwendet ausschließlich `2.2.1.5`. Danach wird der tatsächliche Neustartbedarf ausgewertet.
- **RebootPending**: Startet nur bei ausstehendem Neustart neu und setzt über einen Scheduled Task fort. Mehrere Neustart-Runden sind über `-MaxRestartRounds` begrenzbar (Standard 3).
- **Cleanup**: Startet optional ausschließlich die über `-RestartNetworkAdapter` ausgewählten Netzwerkadapter neu, entfernt Task und State und versendet das Log per E-Mail.
- **Robustheit**: Globaler Mutex, atomar geschriebener JSON-State unter `%ProgramData\WindowsUpdateScript\state.json`, WhatIf und sicherer Abbruch bei unlesbarem oder ungültigem State.
- **Legacy-Migration**: Ein vorhandener Schrittmarker `%ProgramData\WindowsUpdateScript_step.txt` wird beim nächsten Start in den JSON-State überführt.

> **Hinweis**: Dieses Skript ist für physische Maschinen und normale VMs vorgesehen. Die kontrollierte Behandlung der VMs auf einem Hyper-V-Host übernimmt `Update-HyperVHost.ps1`.

### Verwendung

1. Kopiere `Setup-MailPassword.ps1`, `WindowsUpdateFull.ps1` und `WindowsUpdateFull_Starter.cmd` in denselben Ordner auf dem Zielsystem (z. B. `C:\Scripts`)
2. Führe `Setup-MailPassword.ps1` als Administrator aus, um die verschlüsselten Passwortdateien zu erstellen
3. Bearbeite den **SMTP-Konfigurationsabschnitt** in `WindowsUpdateFull.ps1` (Server, Port, Absender, Empfänger)
4. Führe `WindowsUpdateFull_Starter.cmd` als Administrator aus (oder direkt: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\WindowsUpdateFull.ps1`)
5. Warte auf die Status-E-Mail

### Parameter

| Parameter | Standard | Beschreibung |
|-----------|----------|--------------|
| `-MaxRestartRounds` | `3` | Maximale Anzahl von Resume-Runden nach Neustarts (1–10) |
| `-RestartNetworkAdapter` | `@()` | Exakte Namen der Adapter, die abschließend optional neu gestartet werden |
| `-StateDirectory` | `%ProgramData%\WindowsUpdateScript` | Verzeichnis für die JSON-Zustandsdatei |
| `-ResumeTaskName` | `WindowsUpdate-Script` | Name des Scheduled Tasks für die Fortsetzung nach dem Start |
| `-StartupDelaySeconds` | `60` | Wartezeit nach dem Systemstart vor dem Resume (0–600) |
| `-PreviewOnly` | `$false` | Nur suchen und Entscheidungen protokollieren; installiert weder Modul/NuGet noch Updates und führt keine weiteren Aktionen aus |
| `-RequireExactPSWindowsUpdate` | `$false` | Erzwingt optional exakt `2.2.1.5`; andere installierte Versionen brechen dann vor der Update-Suche ab |
| `-WhatIf` | `$false` | Probelauf ohne Installationen, Neustarts, Task- oder State-Änderungen |

Ein abschließender Netzwerkadapter-Neustart ist optional und wird nur für explizit benannte Adapter ausgeführt. Beispiel in einer administrativen PowerShell:

```powershell
.\WindowsUpdateFull.ps1 -WhatIf
.\WindowsUpdateFull.ps1 -PreviewOnly
.\WindowsUpdateFull.ps1 -RestartNetworkAdapter @('Ethernet', 'Management')
```

Ohne `-RestartNetworkAdapter` wird kein Adapter neu gestartet. Die Auswahl wird an den Scheduled Task übergeben und bleibt dadurch über die Neustarts hinweg erhalten.

---

## Update-Auswahl und Preview (beide Skripte)

- **Allowlist:** Freigegeben sind Sicherheits-/kritische Updates, Servicing-Stack-Updates, kumulative Qualitätsupdates und Quality Rollups sowie .NET-Updates. Treiber, Previews sowie Feature-Upgrades und Feature Packs werden ausgeschlossen.
- **Lokalisierung und unbekannte Updates:** Englische und deutsche Kategorienamen werden berücksichtigt. Bei der allgemeinen Kategorie `Updates` muss zusätzlich der Titel zur Allowlist passen. Updates ohne erkennbare freigegebene Kategorie werden mit Begründung im Log übersprungen.
- **`-PreviewOnly`:** Suche und Protokollierung der `ALLOW`-/`SKIP`-Entscheidungen ohne Installation, Neustart, VM-, Task-, State-, Cleanup-, Adapter- oder E-Mail-Aktionen. `WindowsUpdateFull.ps1` benötigt dafür bereits ein installiertes, kompatibles `PSWindowsUpdate`; fehlendes Modul oder NuGet wird im Preview nicht installiert. `Update-HyperVHost.ps1` verwendet weiterhin nur WUA-COM.
- **Modulversionen:** `2.2.1.5` bleibt der **Testkandidat** und wird als einzige Version automatisch aus der Gallery installiert, wenn keine Version vorhanden ist. Ist `2.2.1.5` vorhanden, wird diese Version bevorzugt. Bei einer anderen installierten Version – auch einer höheren – erfolgt kein automatisches Update; Version und Pfad werden als Warnung protokolliert. Cmdlets, Parameter und Update-Objekte werden vor der Installation auf Kompatibilität geprüft. `latest` und automatische Modulupdates werden nicht verwendet.
- **Streng-Modus und Pilot:** `-RequireExactPSWindowsUpdate` erzwingt optional weiter ausschließlich `2.2.1.5` und wird über Neustarts im State und Resume-Task erhalten. Andernfalls bricht das Skript nur bei tatsächlicher Inkompatibilität vor der Installation ab. Vor dem produktiven Rollout sind die Modulausführung, jede abweichende Modulversion und die Kategorie-/Titelzuordnung auf repräsentativen Systemen zu pilotieren.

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
├── .gitignore                      # Lokales Tests-Verzeichnis ausgeschlossen
├── Update-HyperVHost.ps1           # Hyper-V-Host-Update (VM-bewusst, Multi-Reboot)
├── WindowsUpdateFull.ps1           # Zustandsbasiertes Update für physische Maschinen und VMs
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
| **`Update-HyperVHost.ps1`** | Updates a **Hyper-V host**: shuts down running VMs gracefully, installs allowlisted security and quality updates via the WUA COM API, performs multiple reboots as needed, and restarts the VMs afterwards. State is persisted across reboots via a state file and a boot scheduled task. |
| **`WindowsUpdateFull.ps1`** | **General-purpose** update for physical machines and normal VMs (NuGet when required → allowlisted security and quality updates via PSWindowsUpdate → needs-based reboots/resume → cleanup) with email reporting. VM handling on the Hyper-V host remains with the Hyper-V script. |
| **`Setup-MailPassword.ps1`** | One-time setup: encrypts the SMTP password (AES-256) and restricts file permissions to SYSTEM/Administrators. |
| **`Test-MailVersand.ps1`** | SMTP diagnostic tool: tests DNS, TCP connectivity, and sends a test email. |
| **`WindowsUpdateFull_Starter.cmd`** | Launcher for `WindowsUpdateFull.ps1` with automatic UAC elevation. |

---

## Update-HyperVHost.ps1 (Hyper-V Host Update)

### Features

- **Graceful VM shutdown**: Running VMs are shut down via guest OS shutdown with configurable timeout (`-VmShutdownTimeoutSeconds`, default 600s). This is the wait time for the guest OS shutdown; an allowed forced shutdown follows immediately afterwards, with no additional delay. On timeout or shutdown failure, the script aborts by default and restores previously running VMs where possible. VMs are forcefully turned off only when `-AllowForceVmShutdown` is explicitly specified. Before a forced shutdown, a warning is logged and, if email notification is enabled, sent by email.
- **Windows Update via WUA COM API**: No external module required. Only allowlisted updates are searched, downloaded, and installed using the native `Microsoft.Update.Session` COM interface. Runs as a background job with configurable timeout (`-UpdateTimeoutSeconds`, default 7200s).
- **Multi-reboot support**: If updates require multiple reboots (e.g., CBS/servicing stack updates), the script automatically continues after each reboot via a boot scheduled task. Configurable maximum rounds (`-MaxRestartRounds`, default 3).
- **Comprehensive reboot detection**: Checks CBS (`RebootPending`, `PackagesPending`), Windows Update (`RebootRequired`), `PendingFileRenameOperations`, and pending computer name changes.
- **State persistence**: A JSON state file (`%ProgramData%\HyperVHostUpdate\state.json`) tracks progress across reboots. If the script crashes, previously running VMs are remembered and restored.
- **VM restore**: After all allowlisted updates are installed, previously running VMs are restarted. Individual VM start failures are logged without aborting the remaining restores.
- **Email notification** (optional): Status email with log file attached on completion or failure.
- **Log rotation**: Log files older than `-LogRetentionDays` (default 14) are automatically cleaned up.
- **Single-instance enforcement**: A global mutex prevents concurrent executions.
- **WhatIf support**: `-WhatIf` shows what would happen without making changes (fully supported in both initial and resume paths).

### Usage

```powershell
# Dry run (shows what would happen)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 -WhatIf

# Preview the update selection without installation or VM/host actions
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 -PreviewOnly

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
| `-PreviewOnly` | `$false` | Search and log decisions only; no installation, VM, reboot, task, state, or email actions |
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

State-based execution with needs-based reboots:

- **Initial**: Checks the NuGet package provider and installs it only when required; no dedicated reboot is performed for this step.
- **Updates**: Checks for and installs only allowlisted updates via `PSWindowsUpdate` with a compatibility preflight; a new installation uses exactly `2.2.1.5`. It then evaluates the actual reboot requirement.
- **RebootPending**: Reboots only when a reboot is pending and continues via a scheduled task. Multiple reboot rounds can be limited with `-MaxRestartRounds` (default 3).
- **Cleanup**: Optionally restarts only the network adapters selected with `-RestartNetworkAdapter`, removes the task and state, and emails the log.
- **Robustness**: Global mutex, atomically written JSON state under `%ProgramData\WindowsUpdateScript\state.json`, WhatIf, and a safe abort for unreadable or invalid state.
- **Legacy migration**: An existing step marker at `%ProgramData\WindowsUpdateScript_step.txt` is converted to the JSON state on the next start.

> **Note**: This script is intended for physical machines and normal VMs. Controlled handling of VMs on a Hyper-V host is performed by `Update-HyperVHost.ps1`.

### Usage

1. Copy `Setup-MailPassword.ps1`, `WindowsUpdateFull.ps1`, and `WindowsUpdateFull_Starter.cmd` into the same folder on the target server (e.g., `C:\Scripts`)
2. Run `Setup-MailPassword.ps1` as administrator to create the encrypted password files
3. Edit the **SMTP configuration** section in `WindowsUpdateFull.ps1` (server, port, sender, recipient)
4. Run `WindowsUpdateFull_Starter.cmd` as administrator (or directly: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\WindowsUpdateFull.ps1`)
5. Wait for the status email

### Parameters

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-MaxRestartRounds` | `3` | Maximum number of resume rounds after reboots (1–10) |
| `-RestartNetworkAdapter` | `@()` | Exact names of adapters to restart optionally at the end |
| `-StateDirectory` | `%ProgramData%\WindowsUpdateScript` | Directory for the JSON state file |
| `-ResumeTaskName` | `WindowsUpdate-Script` | Name of the scheduled task used to continue after startup |
| `-StartupDelaySeconds` | `60` | Wait time after startup before resuming (0–600) |
| `-PreviewOnly` | `$false` | Search and log decisions only; installs neither the module/NuGet nor updates and performs no other actions |
| `-RequireExactPSWindowsUpdate` | `$false` | Optionally requires exactly `2.2.1.5`; other installed versions then abort before the update search |
| `-WhatIf` | `$false` | Dry run without installations, reboots, task changes, or state changes |

A final network adapter restart is optional and runs only for explicitly named adapters. Example in an administrative PowerShell:

```powershell
.\WindowsUpdateFull.ps1 -WhatIf
.\WindowsUpdateFull.ps1 -PreviewOnly
.\WindowsUpdateFull.ps1 -RestartNetworkAdapter @('Ethernet', 'Management')
```

Without `-RestartNetworkAdapter`, no adapter is restarted. The selection is passed to the scheduled task and preserved across reboots.

---

## Update Selection and Preview (both scripts)

- **Allowlist:** Security/critical updates, servicing-stack updates, cumulative quality updates and quality rollups, and .NET updates are allowed. Drivers, previews, feature upgrades, and feature packs are excluded.
- **Localization and unknown updates:** English and German category names are recognized. The general `Updates` category additionally requires an allowlisted title. Updates without a recognized allowlisted category are skipped with a logged reason.
- **`-PreviewOnly`:** Searches and logs `ALLOW`/`SKIP` decisions without installation, reboot, VM, task, state, cleanup, adapter, or email actions. `WindowsUpdateFull.ps1` requires an installed, compatible `PSWindowsUpdate` already; preview does not install a missing module or NuGet. `Update-HyperVHost.ps1` continues to use WUA COM only.
- **Module versions:** `2.2.1.5` remains the **test candidate** and is the only version automatically installed from the Gallery when no version is present. If `2.2.1.5` is available, it is preferred. For any other installed version – including a higher one – no automatic update is performed; the version and path are logged as a warning. Cmdlets, parameters, and update objects are checked for compatibility before installation. `latest` and automatic module updates are never used.
- **Strict mode and pilot:** `-RequireExactPSWindowsUpdate` optionally continues to require exactly `2.2.1.5` and is preserved across reboots in state and the resume task. Otherwise, the script aborts before installation only for an actual incompatibility. Pilot module execution, every different module version, and the category/title mapping on representative systems before productive rollout.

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
├── .gitignore                      # Local Tests directory excluded
├── Update-HyperVHost.ps1           # Hyper-V host update (VM-aware, multi-reboot)
├── WindowsUpdateFull.ps1           # State-based update for physical machines and VMs
├── WindowsUpdateFull_Starter.cmd   # UAC-elevating launcher for WindowsUpdateFull.ps1
├── Setup-MailPassword.ps1          # SMTP credential setup (AES-256 encrypted)
├── Test-MailVersand.ps1            # SMTP diagnostic tool
├── LICENSE
├── README.md                       # Bilingual documentation
└── README.de.md                    # Link to the German section
```
