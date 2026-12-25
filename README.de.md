# WindowsServerUpdater

> **Sprache / Language:** [Deutsch](README.de.md) | [English](README.md)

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

## Tests

Die Pester-Tests verwenden Mocks und führen keine Updates, Neustarts oder VM-Aktionen aus. Mit Pester 5 ausführen:

```powershell
Invoke-Pester -Path ./Tests
```

---

## Dateiübersicht

```
WindowsServerUpdater/
├── Update-HyperVHost.ps1           # Hyper-V-Host-Update (VM-bewusst, Multi-Reboot)
├── WindowsUpdateFull.ps1           # Allgemeines 3-Schritt-Update
├── WindowsUpdateFull_Starter.cmd   # UAC-Startprogramm für WindowsUpdateFull.ps1
├── Setup-MailPassword.ps1          # SMTP-Zugangsdaten-Setup (AES-256-verschlüsselt)
├── Test-MailVersand.ps1            # SMTP-Diagnosewerkzeug
├── Tests/                          # Pester-Tests für kritische Sicherheitsabläufe
├── LICENSE
├── README.md                       # Englische Dokumentation
└── README.de.md                    # Deutsche Dokumentation
```
