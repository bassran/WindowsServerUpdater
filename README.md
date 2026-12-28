# WindowsServerUpdater

> **Sprache / Language:** [Deutsch](#deutsch) | [English](#english)

---

## Deutsch

PowerShell-Werkzeugsammlung zur zuverlässigen und nachvollziehbaren Verwaltung von Windows-Server-Updates.

## Übersicht

Dieses Repository enthält zwei unabhängige Update-Skripte und unterstützende Werkzeuge:

| Skript | Zweck |
|--------|-------|
| **`Update-HyperVHost.ps1`** | Aktualisiert einen **Hyper-V-Host**: Fährt laufende VMs kontrolliert herunter, installiert freigegebene Microsoft-Updates über die WUA-COM-API, führt bei Bedarf mehrere Neustarts durch und startet die VMs anschließend wieder. Der Zustand wird über Neustarts hinweg per Zustandsdatei und Boot-Scheduled-Task persistiert. |
| **`WindowsUpdateFull.ps1`** | **Allgemeines** Update für physische Maschinen und normale VMs (freigegebene Microsoft-Updates via WUA-COM-API → bedarfsabhängige Neustarts/Resume → Cleanup) mit E-Mail-Bericht. Kein externes PowerShell-Modul erforderlich. Die VM-Behandlung auf dem Hyper-V-Host bleibt dem Hyper-V-Skript vorbehalten. |
| **`Setup-MailPassword.ps1`** | Einmalige Einrichtung: Verschlüsselt das SMTP-Passwort (AES-256) und beschränkt die Dateiberechtigungen auf SYSTEM/Administratoren. |
| **`Test-MailVersand.ps1`** | SMTP-Diagnosewerkzeug: Testet DNS, TCP-Konnektivität und sendet eine Test-E-Mail. |
| **`WindowsUpdateFull_Starter.cmd`** | Starter für `WindowsUpdateFull.ps1` mit automatischer UAC-Erhöhung. |

> **Wichtig:** Failover-Cluster werden von beiden Skripten nicht unterstützt. Host-Neustarts und die Wiederherstellung von VMs müssen in Cluster-Umgebungen manuell geplant werden.

---

## Update-HyperVHost.ps1 (Hyper-V-Host-Update)

### Features

- **Kontrolliertes VM-Herunterfahren**: Laufende VMs werden parallel per Gast-Shutdown mit einem gemeinsamen konfigurierbaren Timeout heruntergefahren (`-VmShutdownTimeoutSeconds`, Standard 600s). Zusätzlich wird der tatsächliche Hyper-V-Zustand geprüft. Bei Timeout oder einem Shutdown-Fehler bricht das Skript standardmäßig ab, startet bereits gestoppte VMs sofort wieder und beobachtet alle VMs noch `-VmRecoveryWaitSeconds` (Standard 300s), falls eine hängende VM verspätet ausgeht. Resume-Task und Recovery-State bleiben bei unbekanntem VM-Status, fehlgeschlagener Wiederherstellung oder einem ausstehenden Host-Neustart erhalten. Ein hartes Abschalten erfolgt nur mit ausdrücklich gesetztem `-AllowForceVmShutdown`.
- **Windows Update über WUA-COM-API**: Kein externes Modul erforderlich. Ausgewählte Updates werden über die native `Microsoft.Update.Session`-COM-Schnittstelle zunächst heruntergeladen, während die VMs noch laufen. Nach dem VM-Shutdown installiert das Skript genau diese Update-IDs aus dem Cache. Beide Phasen laufen als Hintergrund-Job mit konfigurierbarem Timeout (`-UpdateTimeoutSeconds`, Standard 7200s).
- **Multi-Reboot-Unterstützung**: Wenn Updates mehrere Neustarts erfordern (z. B. CBS/Servicing-Stack-Updates), setzt das Skript nach jedem Neustart automatisch über einen Boot-Scheduled-Task fort. Konfigurierbare maximale Runden (`-MaxRestartRounds`, Standard 3).
- **Hyper-V-Bereitschaft nach Neustart**: Nach `-StartupDelaySeconds` prüft der Resume-Lauf bis zu `-HyperVReadyTimeoutSeconds` (Standard 300s) im 10-Sekunden-Rhythmus, ob `vmms` läuft und alle gespeicherten VMs abfragbar sind. Es wird kein Dienst automatisch gestartet. Bei Timeout erfolgen keine VM- oder Update-Aktionen; Resume-Task und State bleiben erhalten.
- **Umfassende Neustart-Erkennung**: Prüft CBS (`RebootPending`, `PackagesPending`), Windows Update (`RebootRequired`) und ausstehende Computernamen-Änderungen. `PendingFileRenameOperations` wird nur als Warnung protokolliert und löst allein keinen Neustart aus.
- **Zustandspersistenz**: Eine JSON-Zustandsdatei (`%ProgramData%\HyperVHostUpdate\state.json`) verfolgt die Phasen `Init`, `ReadyToInstall`, `VmShutdown`, `Install`, `RebootPending` und `NetworkAdapterReset`. Der Resume-Task wird vor dem ersten VM-Shutdown angelegt. Abbrüche vor der Installation führen zur VM-Wiederherstellung; ein Abbruch während `Install` wird konservativ über den Resume-Pfad fortgesetzt.
- **VM-Wiederherstellung**: Nach der Installation aller freigegebenen Updates werden die zuvor laufenden VMs neu gestartet. Bereits laufende VMs gelten als wiederhergestellt; nach `Start-VM` wird der Status `Running` geprüft. Einzelne Fehler brechen die übrigen Starts nicht ab. Ist für eine VM nicht nachweislich der Status `Running` erreicht, bleiben Resume-Task und State erhalten und der Lauf endet mit einem Fehler.
- **Virtuelle NICs nach dem letzten Boot**: Ausschließlich gespeicherte VMs, die im Skriptverlauf tatsächlich gestoppt wurden, werden nach nachweislich erfolgreichem `Running`-Restore behandelt. Wie in der Hyper-V-GUI („Nicht verbunden“ → Übernehmen → vorherigen Switch auswählen) trennt `Disconnect-VMNetworkAdapter` jeden bisher verbundenen virtuellen NIC und `Connect-VMNetworkAdapter` stellt genau den gespeicherten Switch wieder her. Die Adapter werden nicht entfernt; dadurch bleiben MAC-Adresse, dynamischer/statischer MAC-Typ, VLAN und übrige Adapterkonfiguration erhalten. Bereits getrennte Adapter bleiben getrennt. Host-NICs und `WindowsUpdateFull.ps1` sind nicht betroffen. Die Aktion läuft nur im erfolgreichen FinalCleanup, nicht in Update-Fehler- oder Recovery-Pfaden. Adapteridentität und Switch-Zuordnung werden vor der ersten Änderung im State gesichert, nach jedem Verbinden geprüft und bei Fehler nach Möglichkeit zurückgerollt. Task/State bleiben bei einem Fehler erhalten; die Phase `NetworkAdapterReset` setzt ohne erneute Update-Installation fort.
- **E-Mail-Benachrichtigung** (optional): Status-E-Mail mit Log-Datei als Anhang bei Abschluss oder Fehler.
- **Log-Rotation**: Log-Dateien, die älter als `-LogRetentionDays` (Standard 14) Tage sind, werden automatisch aufgeräumt.
- **Einzelinstanz-Sicherstellung**: Ein globaler Mutex verhindert parallele Ausführungen.
- **WhatIf-Unterstützung**: `-WhatIf` zeigt, was passieren würde, ohne Änderungen vorzunehmen (vollständig unterstützt in Initial- und Resume-Pfad).

### Verwendung

```powershell
# Einmalig: eigenen Skriptordner absichern
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 -RepairPermissions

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
| `-VmRecoveryWaitSeconds` | `300` | Beobachtungszeit nach einem fehlgeschlagenen VM-Shutdown, in der ausgehende VMs wieder gestartet werden (0–1800) |
| `-AllowForceVmShutdown` | `$false` | Erlaubt hartes Abschalten nach Timeout oder Shutdown-Fehler; ohne diesen Schalter bricht das Skript ab |
| `-UpdateFilterString` | `'IsInstalled=0 and IsHidden=0'` | WUA-Suchfilter für Updates |
| `-PreviewOnly` | `$false` | Nur suchen und Entscheidungen protokollieren; keine Installation, VMs, Neustarts, Tasks, State- oder E-Mail-Aktionen |
| `-RepairPermissions` | `$false` | Einmalige Einrichtung: beschränkt den eigenen Skriptordner auf SYSTEM/Administratoren und beendet sich danach |
| `-StateDirectory` | `%ProgramData%\HyperVHostUpdate` | Verzeichnis für die Zustandsdatei |
| `-ResumeTaskName` | `HyperVHostUpdateResume` | Name des Boot-Scheduled-Tasks |
| `-LogDirectory` | `<Skriptordner>\Logs` | Log-Dateiverzeichnis |
| `-UpdateTimeoutSeconds` | `7200` | Timeout für den Windows-Update-Job (0–43200) |
| `-StartupDelaySeconds` | `60` | Wartezeit nach dem Boot vor dem Fortsetzen (0–600) |
| `-HyperVReadyTimeoutSeconds` | `300` | Zusätzliche maximale Wartezeit, bis `vmms` läuft und gespeicherte VMs abfragbar sind (0–900) |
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

Bei einem `UpdateTimeout` während der Installation ist dieser manuelle Eingriff erforderlich. Ein Timeout bereits beim Download vor der Installation entfernt Task und State automatisch; die VMs bleiben laufen und ein erneuter Start ist möglich.

Bei einem Fehler in `NetworkAdapterReset` bleiben Task und State absichtlich erhalten. Prüfe vor einem manuellen Cleanup in den VM-Einstellungen, ob jeder virtuelle NIC wieder mit dem gespeicherten Switch verbunden ist. Die Datei `state.json` enthält dafür die Einträge `NetworkAdapterBackups`; ein erneuter Skriptstart setzt die ausstehenden Verbindungen ohne weitere Update-Installation fort.

---

## WindowsUpdateFull.ps1 (Allgemeines Update)

### Features

Zustandsbasierte Ausführung mit bedarfsabhängigen Neustarts:

- **Windows Update über WUA-COM-API**: Kein externes Modul erforderlich. Nur freigegebene Updates werden über die native `Microsoft.Update.Session`-COM-Schnittstelle gesucht, heruntergeladen und installiert. Download und Installation laufen nacheinander als Hintergrund-Jobs mit gemeinsamem konfigurierbarem Timeout (`-UpdateTimeoutSeconds`, Standard 7200s).
- **Initial**: Initialisiert den JSON-State; es sind keine zusätzlichen Voraussetzungen (z. B. NuGet oder PowerShell-Module) erforderlich.
- **Updates**: Sucht und installiert ausschließlich freigegebene Updates über die WUA-COM-API. Danach wird der tatsächliche Neustartbedarf ausgewertet (WUA-Ergebnis und System-Flags).
- **RebootPending**: Startet nur bei ausstehendem Neustart neu und setzt über einen Scheduled Task fort. Mehrere Neustart-Runden sind über `-MaxRestartRounds` begrenzbar (Standard 3).
- **Cleanup**: Startet optional ausschließlich die über `-RestartNetworkAdapter` ausgewählten Netzwerkadapter neu, entfernt Task und State und versendet das Log per E-Mail.
- **Robustheit**: Globaler Mutex, atomar geschriebener JSON-State unter `%ProgramData\WindowsUpdateScript\state.json`, WhatIf und sicherer Abbruch bei unlesbarem oder ungültigem State.
- **Legacy-Migration**: Ein vorhandener Schrittmarker `%ProgramData\WindowsUpdateScript_step.txt` wird beim nächsten Start in den JSON-State überführt.

> **Hinweis**: Dieses Skript ist für physische Maschinen und normale VMs vorgesehen. Die kontrollierte Behandlung der VMs auf einem Hyper-V-Host übernimmt `Update-HyperVHost.ps1`.

### Verwendung

1. Kopiere `Setup-MailPassword.ps1`, `WindowsUpdateFull.ps1` und `WindowsUpdateFull_Starter.cmd` in denselben Ordner auf dem Zielsystem (z. B. `C:\Scripts`)
2. Führe `Setup-MailPassword.ps1` als Administrator aus, um die verschlüsselten Passwortdateien zu erstellen
3. Sichere den Ordner einmalig als Administrator ab: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\WindowsUpdateFull.ps1 -RepairPermissions`
4. Bearbeite den **SMTP-Konfigurationsabschnitt** in `WindowsUpdateFull.ps1` (Server, Port, Absender, Empfänger)
5. Führe `WindowsUpdateFull_Starter.cmd` als Administrator aus (oder direkt: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\WindowsUpdateFull.ps1`)
6. Warte auf die Status-E-Mail

Es ist keine Installation von PowerShell-Modulen (z. B. PSWindowsUpdate) oder des NuGet-Paketproviders erforderlich – das Skript verwendet ausschließlich die native WUA-COM-API.

### Voraussetzungen

- Windows 10 Version 1809+ oder Windows Server 2019+
- PowerShell 5.1+
- Administratorrechte
- Für E-Mail: `mail_aes.key` und `mail_password.enc` im Skriptverzeichnis (erstellt über `Setup-MailPassword.ps1`)

### Parameter

| Parameter | Standard | Beschreibung |
|-----------|----------|--------------|
| `-MaxRestartRounds` | `3` | Maximale Anzahl von Resume-Runden nach Neustarts (1–10) |
| `-RestartNetworkAdapter` | `@()` | Exakte Namen der Adapter, die abschließend optional neu gestartet werden |
| `-StateDirectory` | `%ProgramData%\WindowsUpdateScript` | Verzeichnis für die JSON-Zustandsdatei |
| `-ResumeTaskName` | `WindowsUpdate-Script` | Name des Scheduled Tasks für die Fortsetzung nach dem Start |
| `-StartupDelaySeconds` | `60` | Wartezeit nach dem Systemstart vor dem Resume (0–600) |
| `-UpdateFilterString` | `'IsInstalled=0 and IsHidden=0'` | WUA-Suchfilter für Updates |
| `-UpdateTimeoutSeconds` | `7200` | Gesamt-Timeout für Download und Installation in Sekunden (0–43200) |
| `-PreviewOnly` | `$false` | Nur suchen und Entscheidungen protokollieren; keine Installation, Neustarts, Tasks, State-, Cleanup-, Adapter- oder E-Mail-Aktionen |
| `-RepairPermissions` | `$false` | Einmalige Einrichtung: beschränkt den eigenen Skriptordner auf SYSTEM/Administratoren und beendet sich danach |
| `-WhatIf` | `$false` | Probelauf ohne Installationen, Neustarts, Task- oder State-Änderungen |

Ein abschließender Netzwerkadapter-Neustart ist optional und wird nur für explizit benannte Adapter ausgeführt. Beispiel in einer administrativen PowerShell:

```powershell
.\WindowsUpdateFull.ps1 -WhatIf
.\WindowsUpdateFull.ps1 -PreviewOnly
.\WindowsUpdateFull.ps1 -RestartNetworkAdapter @('Ethernet', 'Management')
```

Ohne `-RestartNetworkAdapter` wird kein Adapter neu gestartet. Die Auswahl wird an den Scheduled Task übergeben und bleibt dadurch über die Neustarts hinweg erhalten.

### Manueller Abbruch / UpdateTimeout

Nach einem Abbruch oder `UpdateTimeout` zuerst den WUA-Zustand prüfen. Erst danach mit einem neuen Lauf fortfahren:

1. Scheduled Task löschen: `Unregister-ScheduledTask -TaskName 'WindowsUpdate-Script' -Confirm:$false`
2. Zustandsdatei löschen: `Remove-Item "$env:ProgramData\WindowsUpdateScript\state.json" -Force`

---

## Update-Auswahl und Preview (beide Skripte)

Beide Skripte verwenden dieselbe Allowlist-Logik und die native WUA-COM-API (`Microsoft.Update.Session`) – es sind keine externen PowerShell-Module erforderlich.

- **Allowlist:** Freigegeben sind erkannte Microsoft-Updates aller Produktfamilien, einschließlich Defender Antivirus, Security Intelligence und MSRT (KB890830). Die bisherigen Regeln für Sicherheits-/kritische Updates und ausgewählte Qualitätsupdates bleiben bestehen. Treiber, Previews sowie Windows-Feature-Upgrades und Feature Packs werden ausgeschlossen.
- **Kategorisierung:** Sicherheits-, Treiber- und Feature-Klassifikationen werden primär über sprachunabhängige WUA-`CategoryID`-GUIDs erkannt; englische und deutsche Kategorienamen dienen als Fallback. Die Microsoft-weite Freigabe nutzt Produktkategorienamen und bekannte Microsoft-Produktfamilien, nicht den Update-Titel. Generische Klassifikationen wie `Definition Updates` allein reichen nicht. Die Security-/Critical-Kategorie hat Vorrang vor dem Wort `Driver` im Titel, die echte `Drivers`-Kategorie bleibt dagegen immer ausgeschlossen. Bei `Updates` und `Update Rollups` ohne erkennbare Microsoft-Produktkategorie muss zusätzlich der Titel zur Quality-Allowlist passen. Updates ohne erkennbare freigegebene Kategorie werden mit Begründung im Log übersprungen.
- **Skript- und State-Sicherheit:** Der Resume-Task läuft als SYSTEM, deshalb dürfen nur SYSTEM und Administratoren den Skriptordner ändern; Leserechte für andere sind erlaubt. Das Skript prüft das bei jedem Lauf und bricht sonst mit Exitcode 2 ab, ohne Rechte zu ändern. Lege es in einen eigenen Ordner und führe es einmalig mit `-RepairPermissions` aus. Dabei werden Laufwerkswurzeln, `%SystemRoot%`, `%ProgramFiles%`, `%ProgramData%`, Benutzerprofile und Reparse Points immer abgelehnt. Automatisch beschränkt werden nur die eigenen Dateien: Mailschlüssel, Mailpasswort und das State-Verzeichnis (sofern es keine fremden Dateien enthält). Für ein beschreibbares Log-Verzeichnis gibt es nur eine Warnung. Unter `-WhatIf` werden unsichere Skriptpfade nur als Warnung gemeldet.
- **Update-Quelle und WSUS:** Beide Skripte setzen `IUpdateSearcher.Online = $true` und konfigurieren keinen WSUS-Server. Prüfe in WSUS-Umgebungen vor dem produktiven Einsatz mit `-PreviewOnly`, welche Updates die konfigurierte WUA-Quelle liefert.
- **Microsoft-Erkennung:** Ausgewertet werden Kategorien, die mit `Microsoft` oder `Windows` beginnen, sowie bekannte Produktfamilien wie Office, SQL Server, Exchange, SharePoint, Visual Studio, .NET, Azure, Dynamics, Skype for Business, OneDrive und Edge. Dadurch sind auch Defender-Definitionsupdates und das Malicious Software Removal Tool (MSRT) enthalten. WUA stellt kein verlässliches Publisher-Feld bereit; prüfe die `ALLOW`-/`SKIP`-Entscheidungen vor dem produktiven Einsatz mit `-PreviewOnly`, besonders bei WSUS oder abweichenden Kategorienamen.
- **`-PreviewOnly`:** Suche und Protokollierung der `ALLOW`-/`SKIP`-Entscheidungen ohne Installation, Neustart, VM-, Task-, State-, Cleanup-, Adapter- oder E-Mail-Aktionen.
- **Suchfilter:** Über `-UpdateFilterString` kann der WUA-Suchfilter angepasst werden (Standard: `IsInstalled=0 and IsHidden=0`).
- **Timeout:** Die Update-Phasen laufen als Hintergrund-Jobs mit konfigurierbarem Timeout (`-UpdateTimeoutSeconds`, Standard 7200s), damit ein hängender WUA-Dienst das Skript nicht blockieren kann. Bei `WindowsUpdateFull` teilen Download und Installation dasselbe Zeitbudget. Zur Diagnose protokollieren beide Skripte mit einer monotonen Stoppuhr die Dauern von `Start-Job` und `Wait-Job` sowie Job-ID und Job-Status.
- **Ergebnisbewertung:** Suche, Download und Installation werden jeweils über das Gesamtergebnis und die Einzelergebnisse aller ausgewählten Updates bewertet (`GetUpdateResult(index)`). Als installiert zählen nur Updates mit `orcSucceeded` und ohne fehlerhaften HRESULT. Positive `WU_S_*`-HRESULTs werden nicht pauschal als Fehler behandelt; Warn- und Pending-Sonderfälle wie `WU_S_UPDATE_ERROR` werden konservativ bewertet.
- **Konservative Fehlerbehandlung:** Bei fehlenden oder widersprüchlichen Ergebnissen gibt es keinen OK-Abschluss. Nach einem Timeout oder unklarem WUA-Status während der Installation blockiert der Zustand `UpdateTimeout` die automatische Fortsetzung; bei Hyper-V werden dann auch keine VMs automatisch gestartet. Ein Timeout vor dem ersten erfolgreichen Download setzt Task und State automatisch zurück und blockiert keinen nächsten unbeaufsichtigten Start. Download-Fehler brechen den Lauf weiterhin ab.
- **Wiederholung fehlgeschlagener Updates:** Schlägt die Installation einzelner Updates eindeutig fehl (Exitcode 1, etwa `0x800F0983` oder `0x80070306`), bricht das Skript nicht mehr sofort ab. Die fehlgeschlagenen Update-IDs werden im State (`RetryUpdateIds`) gespeichert, der WUA-Downloadcache (`SoftwareDistribution\Download`; die Dienste `wuauserv` und `bits` werden dafür kurz gestoppt und danach wieder gestartet) wird geleert, und nach einem Host-Neustart folgt genau ein Wiederholungsversuch nur dieser IDs – bei Hyper-V bei gestoppten VMs. Schlägt auch dieser letzte Versuch fehl, gilt das Skript als fehlgeschlagen (Hyper-V: VMs werden wiederhergestellt). Eine automatische Tiefenreparatur (DISM/SFC/WU-Reset) erfolgt nicht; sie bleibt manueller Eskalationsschritt.

### Exitcodes

| Code | Bedeutung |
|------|-----------|
| `0` | Vollständig erfolgreich, keine Updates erforderlich oder Preview erfolgreich |
| `1` | Suche, Download oder Installation fehlgeschlagen beziehungsweise abgebrochen |
| `2` | Aufruf- oder Voraussetzungfehler, beispielsweise fehlende Admin-Rechte, parallele Instanz oder ungültiger State |
| `3` | Teilerfolg oder unklares Ergebnis, beispielsweise `orcSucceededWithErrors` oder fehlende Einzelergebnisse |
| `4` | Timeout oder unklarer WUA-Zustand; nach einem Installations-Timeout ist die automatische Fortsetzung blockiert |

Nach einem `UpdateTimeout` während der Installation müssen WUA-Zustand und bei Hyper-V die VMs manuell geprüft werden. Vor einem neuen Lauf sind der jeweilige Resume-Task und die Zustandsdatei nach dieser Prüfung zu entfernen. Nach einem Timeout vor dem ersten erfolgreichen Download sind bei beiden Skripten keine manuellen Cleanup-Schritte nötig.

### Pester-Tests

Die Tests unter `Pester/` verwenden gemockte WUA- und Hyper-V-Objekte und installieren keine echten Updates:

```powershell
Invoke-Pester -Path .\Pester -Output Detailed
```

Sie decken die Ergebnisbewertung, Search-/Download-/Install-Gates, Teilerfolge, fehlende Einzelergebnisse, Reboot-Flags, Timeout-Pfade, die Verhinderung automatischer Neustarts beziehungsweise VM-Wiederherstellungen sowie die Retry-Pfade nach Update-Fehlern (Cache-Leerung, Neustart, genau ein letzter Versuch) ab. Eigene Hyper-V-NIC-Tests prüfen Disconnect/Connect, unveränderte MAC-/Adapteridentität, Pre-Flight-Abbrüche, Rollback, persistierte Switch-Backups und die Sperre gegen Netzwerkaktionen in Fehlerpfaden. Die echte COM- und Hyper-V-Anbindung ist zusätzlich auf einem Windows-Testsystem zu prüfen.

### CI

`.github/workflows/ci.yml` läuft bei Pushes auf `main`, bei Pull Requests und manuell über `workflow_dispatch`. Die Test-Matrix führt Pester 5.6.1 mit PowerShell 7 (`pwsh`) und Windows PowerShell 5.1 (`powershell`) aus. Ein zweiter Job prüft alle PowerShell-Dateien mit PSScriptAnalyzer 1.22.0 auf Errors. Echte WUA-COM-, ACL-, Scheduled-Task- und Hyper-V-Abläufe sind weiterhin auf einem dedizierten Windows-Testhost zu prüfen.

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
├── WindowsUpdateFull.ps1           # Zustandsbasiertes Update für physische Maschinen und VMs (WUA-COM)
├── WindowsUpdateFull_Starter.cmd   # UAC-Startprogramm für WindowsUpdateFull.ps1
├── Setup-MailPassword.ps1          # SMTP-Zugangsdaten-Setup (AES-256-verschlüsselt)
├── Test-MailVersand.ps1            # SMTP-Diagnosewerkzeug
├── Pester/
│   ├── WuaResult.Tests.ps1         # Tests für WUA-Ergebnisbewertung
│   ├── WuaJob.Tests.ps1            # Tests für Search-/Download-/Install-Gates mit WUA-Mocks
│   └── UpdateFlow.Tests.ps1        # Tests für Neustart-, Timeout- und Recovery-Pfade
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
| **`Update-HyperVHost.ps1`** | Updates a **Hyper-V host**: shuts down running VMs gracefully, installs allowlisted Microsoft updates via the WUA COM API, performs multiple reboots as needed, and restarts the VMs afterwards. State is persisted across reboots via a state file and a boot scheduled task. |
| **`WindowsUpdateFull.ps1`** | **General-purpose** update for physical machines and normal VMs (allowlisted Microsoft updates via WUA COM API → needs-based reboots/resume → cleanup) with email reporting. No external PowerShell module required. VM handling on the Hyper-V host remains with the Hyper-V script. |
| **`Setup-MailPassword.ps1`** | One-time setup: encrypts the SMTP password (AES-256) and restricts file permissions to SYSTEM/Administrators. |
| **`Test-MailVersand.ps1`** | SMTP diagnostic tool: tests DNS, TCP connectivity, and sends a test email. |
| **`WindowsUpdateFull_Starter.cmd`** | Launcher for `WindowsUpdateFull.ps1` with automatic UAC elevation. |

> **Important:** Failover clusters are not supported by either script. Host reboots and VM recovery must be planned manually in cluster environments.

---

## Update-HyperVHost.ps1 (Hyper-V Host Update)

### Features

- **Graceful VM shutdown**: Running VMs are shut down in parallel via guest OS shutdown with one shared configurable timeout (`-VmShutdownTimeoutSeconds`, default 600s). The actual Hyper-V state is verified as well. On timeout or shutdown failure, the script aborts by default, restarts already stopped VMs at once, and watches all VMs for another `-VmRecoveryWaitSeconds` (default 300s) in case a hanging VM powers off late. The resume task and recovery state are preserved for an unknown VM status, a failed restore, or a pending host reboot. VMs are forcefully turned off only when `-AllowForceVmShutdown` is explicitly specified.
- **Windows Update via WUA COM API**: No external module required. Selected updates are downloaded through the native `Microsoft.Update.Session` COM interface while VMs are still running. After the VM shutdown, exactly those update IDs are installed from cache. Both phases run as background jobs with configurable timeout (`-UpdateTimeoutSeconds`, default 7200s).
- **Multi-reboot support**: If updates require multiple reboots (e.g., CBS/servicing stack updates), the script automatically continues after each reboot via a boot scheduled task. Configurable maximum rounds (`-MaxRestartRounds`, default 3).
- **Hyper-V readiness after reboot**: After `-StartupDelaySeconds`, the resume run checks every 10 seconds for up to `-HyperVReadyTimeoutSeconds` (default 300s) whether `vmms` is running and every saved VM can be queried. No service is started automatically. On timeout, no VM or update actions occur, and the resume task and state are preserved.
- **Comprehensive reboot detection**: Checks CBS (`RebootPending`, `PackagesPending`), Windows Update (`RebootRequired`), and pending computer name changes. `PendingFileRenameOperations` only logs a warning and does not trigger a reboot by itself.
- **State persistence**: A JSON state file (`%ProgramData%\HyperVHostUpdate\state.json`) tracks the phases `Init`, `ReadyToInstall`, `VmShutdown`, `Install`, `RebootPending`, and `NetworkAdapterReset`. The resume task is created before the first VM shutdown. Interruptions before installation trigger VM recovery; an interruption during `Install` conservatively continues through the resume path.
- **VM restore**: After all allowlisted updates are installed, previously running VMs are restarted. VMs that are already running count as restored, and `Running` is verified after `Start-VM`. Individual failures do not abort the remaining restores. If any VM is not provably running, the resume task and state are preserved and the run exits with an error.
- **Virtual NICs after the final boot**: Only saved VMs actually stopped by the script are processed, and only after their `Running` state has been proven. Equivalent to the Hyper-V GUI (“Not connected” → Apply → reselect the previous switch), `Disconnect-VMNetworkAdapter` disconnects every previously connected virtual NIC and `Connect-VMNetworkAdapter` restores its saved switch. Adapters are not removed, so MAC address, dynamic/static MAC type, VLAN, and the remaining adapter configuration stay intact. Already disconnected adapters remain disconnected. Host NICs and `WindowsUpdateFull.ps1` are unaffected. This runs only in the successful final cleanup, never in update-error or recovery paths. Adapter identity and switch mappings are saved in state before the first change and verified after every reconnect. Failures trigger rollback where possible and preserve task/state; the `NetworkAdapterReset` phase resumes without another update installation.
- **Email notification** (optional): Status email with log file attached on completion or failure.
- **Log rotation**: Log files older than `-LogRetentionDays` (default 14) are automatically cleaned up.
- **Single-instance enforcement**: A global mutex prevents concurrent executions.
- **WhatIf support**: `-WhatIf` shows what would happen without making changes (fully supported in both initial and resume paths).

### Usage

```powershell
# Once: secure the dedicated script folder
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Update-HyperVHost.ps1 -RepairPermissions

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
| `-VmRecoveryWaitSeconds` | `300` | Observation time after a failed VM shutdown during which VMs that power off are restarted (0–1800) |
| `-AllowForceVmShutdown` | `$false` | Allows forceful shutdown after timeout or shutdown failure; without this switch, the script aborts |
| `-UpdateFilterString` | `'IsInstalled=0 and IsHidden=0'` | WUA search filter for updates |
| `-PreviewOnly` | `$false` | Search and log decisions only; no installation, VM, reboot, task, state, or email actions |
| `-RepairPermissions` | `$false` | One-time setup: restricts the dedicated script folder to SYSTEM/Administrators, then exits |
| `-StateDirectory` | `%ProgramData%\HyperVHostUpdate` | Directory for the state file |
| `-ResumeTaskName` | `HyperVHostUpdateResume` | Name of the boot scheduled task |
| `-LogDirectory` | `<script dir>\Logs` | Log file directory |
| `-UpdateTimeoutSeconds` | `7200` | Timeout for the Windows Update job (0–43200) |
| `-StartupDelaySeconds` | `60` | Wait time after boot before continuing (0–600) |
| `-HyperVReadyTimeoutSeconds` | `300` | Additional maximum wait until `vmms` is running and saved VMs can be queried (0–900) |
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

After an `UpdateTimeout` during installation, this manual intervention is required. A timeout during the earlier download removes the task and state automatically; the VMs keep running and a new start is possible.

After a failure in `NetworkAdapterReset`, task and state are intentionally preserved. Before manual cleanup, verify in each VM's settings that every virtual NIC is connected to its saved switch. The `NetworkAdapterBackups` entries in `state.json` record those mappings; starting the script again resumes only the pending connections without another update installation.

---

## WindowsUpdateFull.ps1 (General-Purpose Update)

### Features

State-based execution with needs-based reboots:

- **Windows Update via WUA COM API**: No external module required. Only allowlisted updates are searched, downloaded, and installed using the native `Microsoft.Update.Session` COM interface. Download and installation run sequentially as background jobs with one shared configurable timeout (`-UpdateTimeoutSeconds`, default 7200s).
- **Initial**: Initializes the JSON state; no additional prerequisites (e.g., NuGet or PowerShell modules) are required.
- **Updates**: Searches for and installs only allowlisted updates via the WUA COM API. It then evaluates the actual reboot requirement (WUA result and system flags).
- **RebootPending**: Reboots only when a reboot is pending and continues via a scheduled task. Multiple reboot rounds can be limited with `-MaxRestartRounds` (default 3).
- **Cleanup**: Optionally restarts only the network adapters selected with `-RestartNetworkAdapter`, removes the task and state, and emails the log.
- **Robustness**: Global mutex, atomically written JSON state under `%ProgramData\WindowsUpdateScript\state.json`, WhatIf, and a safe abort for unreadable or invalid state.
- **Legacy migration**: An existing step marker at `%ProgramData\WindowsUpdateScript_step.txt` is converted to the JSON state on the next start.

> **Note**: This script is intended for physical machines and normal VMs. Controlled handling of VMs on a Hyper-V host is performed by `Update-HyperVHost.ps1`.

### Usage

1. Copy `Setup-MailPassword.ps1`, `WindowsUpdateFull.ps1`, and `WindowsUpdateFull_Starter.cmd` into the same folder on the target server (e.g., `C:\Scripts`)
2. Run `Setup-MailPassword.ps1` as administrator to create the encrypted password files
3. Secure the folder once as administrator: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\WindowsUpdateFull.ps1 -RepairPermissions`
4. Edit the **SMTP configuration** section in `WindowsUpdateFull.ps1` (server, port, sender, recipient)
5. Run `WindowsUpdateFull_Starter.cmd` as administrator (or directly: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\WindowsUpdateFull.ps1`)
6. Wait for the status email

No installation of PowerShell modules (e.g., PSWindowsUpdate) or the NuGet package provider is required – the script uses only the native WUA COM API.

### Requirements

- Windows 10 version 1809+ or Windows Server 2019+
- PowerShell 5.1+
- Administrator rights
- For email: `mail_aes.key` and `mail_password.enc` in the script directory (created via `Setup-MailPassword.ps1`)

### Parameters

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-MaxRestartRounds` | `3` | Maximum number of resume rounds after reboots (1–10) |
| `-RestartNetworkAdapter` | `@()` | Exact names of adapters to restart optionally at the end |
| `-StateDirectory` | `%ProgramData%\WindowsUpdateScript` | Directory for the JSON state file |
| `-ResumeTaskName` | `WindowsUpdate-Script` | Name of the scheduled task used to continue after startup |
| `-StartupDelaySeconds` | `60` | Wait time after startup before resuming (0–600) |
| `-UpdateFilterString` | `'IsInstalled=0 and IsHidden=0'` | WUA search filter for updates |
| `-UpdateTimeoutSeconds` | `7200` | Shared timeout for download and installation in seconds (0–43200) |
| `-PreviewOnly` | `$false` | Search and log decisions only; no installation, reboot, task, state, cleanup, adapter, or email actions |
| `-RepairPermissions` | `$false` | One-time setup: restricts the dedicated script folder to SYSTEM/Administrators, then exits |
| `-WhatIf` | `$false` | Dry run without installations, reboots, task changes, or state changes |

A final network adapter restart is optional and runs only for explicitly named adapters. Example in an administrative PowerShell:

```powershell
.\WindowsUpdateFull.ps1 -WhatIf
.\WindowsUpdateFull.ps1 -PreviewOnly
.\WindowsUpdateFull.ps1 -RestartNetworkAdapter @('Ethernet', 'Management')
```

Without `-RestartNetworkAdapter`, no adapter is restarted. The selection is passed to the scheduled task and preserved across reboots.

### Manual abort / UpdateTimeout

After an abort or `UpdateTimeout`, verify the WUA state first. Only then continue with a new run:

1. Delete the scheduled task: `Unregister-ScheduledTask -TaskName 'WindowsUpdate-Script' -Confirm:$false`
2. Delete the state file: `Remove-Item "$env:ProgramData\WindowsUpdateScript\state.json" -Force`

---

## Update Selection and Preview (both scripts)

Both scripts use the same allowlist logic and the native WUA COM API (`Microsoft.Update.Session`) – no external PowerShell modules are required.

- **Allowlist:** Recognized Microsoft updates across all product families are allowed, including Defender Antivirus, Security Intelligence, and MSRT (KB890830). The existing rules for security/critical updates and selected quality updates remain in place. Drivers, previews, Windows feature upgrades, and feature packs are excluded.
- **Categorization:** Security, driver, and feature classifications primarily use language-independent WUA `CategoryID` GUIDs; English and German category names are fallbacks. The Microsoft-wide allowlist uses product category names and known Microsoft product families, not the update title. Generic classifications such as `Definition Updates` alone are insufficient. Security/Critical classification takes precedence over the word `Driver` in the title, while the actual `Drivers` classification remains excluded. `Updates` and `Update Rollups` without a recognized Microsoft product category additionally require an allowlisted quality title. Updates without a recognized allowlisted category are skipped with a logged reason.
- **Script and state security:** The resume task runs as SYSTEM, so only SYSTEM and Administrators may modify the script folder; read access for others is fine. The script checks this on every run and otherwise aborts with exit code 2 without changing permissions. Put it into a dedicated folder and run it once with `-RepairPermissions`. Drive roots, `%SystemRoot%`, `%ProgramFiles%`, `%ProgramData%`, user profiles, and reparse points are always rejected. Only the tool's own files are restricted automatically: mail key, mail password, and the state directory (unless it contains foreign files). A writable log directory only causes a warning. Under `-WhatIf`, insecure script paths are reported as warnings only.
- **Update source and WSUS:** Both scripts set `IUpdateSearcher.Online = $true` and do not configure a WSUS server. In WSUS environments, use `-PreviewOnly` before production to verify which updates the configured WUA source returns.
- **Microsoft detection:** Categories beginning with `Microsoft` or `Windows` are evaluated, along with known product families such as Office, SQL Server, Exchange, SharePoint, Visual Studio, .NET, Azure, Dynamics, Skype for Business, OneDrive, and Edge. This includes Defender definition updates and the Malicious Software Removal Tool (MSRT). WUA does not provide a reliable publisher field; review the `ALLOW`/`SKIP` decisions with `-PreviewOnly` before production use, especially with WSUS or unusual category names.
- **`-PreviewOnly`:** Searches and logs `ALLOW`/`SKIP` decisions without installation, reboot, VM, task, state, cleanup, adapter, or email actions.
- **Search filter:** The WUA search filter can be customized via `-UpdateFilterString` (default: `IsInstalled=0 and IsHidden=0`).
- **Timeout:** Update phases run as background jobs with a configurable timeout (`-UpdateTimeoutSeconds`, default 7200s) so that a hanging WUA service cannot block the script. In `WindowsUpdateFull`, download and installation share the same time budget. For diagnostics, both scripts use a monotonic stopwatch to log `Start-Job` and `Wait-Job` durations together with the job ID and job state.
- **Result evaluation:** Search, download, and installation are evaluated using both the overall result and the individual result of every selected update (`GetUpdateResult(index)`). Only updates with `orcSucceeded` and no failing HRESULT count as installed. Positive `WU_S_*` HRESULTs are not blanket-treated as errors; warning and pending special cases such as `WU_S_UPDATE_ERROR` are evaluated conservatively.
- **Conservative failure handling:** Missing or contradictory results never produce an OK completion. After a timeout or unclear WUA state during installation, the `UpdateTimeout` state blocks automatic continuation; on Hyper-V, VMs are not started automatically either. A timeout before the first successful download automatically resets the task and state and does not block the next unattended start. Download failures still abort the run.
- **Retry of failed updates:** If the installation of individual updates clearly fails (exit code 1, e.g. `0x800F0983` or `0x80070306`), the script no longer aborts immediately. The failed update IDs are persisted in the state (`RetryUpdateIds`), the WUA download cache (`SoftwareDistribution\Download`; the `wuauserv` and `bits` services are stopped briefly and restarted afterwards) is cleared, and exactly one retry of only those IDs follows after a host reboot – on Hyper-V with the VMs kept stopped. If this last attempt fails as well, the script is treated as failed (Hyper-V: VMs are restored). No automatic deep repair (DISM/SFC/WU reset) is performed; that remains a manual escalation step.

### Exit codes

| Code | Meaning |
|------|---------|
| `0` | Fully successful, no updates required, or successful preview |
| `1` | Search, download, or installation failed or was aborted |
| `2` | Invocation or prerequisite error, such as missing administrator rights, a parallel instance, or invalid state |
| `3` | Partial success or unclear result, such as `orcSucceededWithErrors` or missing individual results |
| `4` | Timeout or unclear WUA state; automatic continuation is blocked after an installation timeout |

After an `UpdateTimeout` during installation, manually verify the WUA state and, on Hyper-V, the VMs. Before a new run, remove the respective resume task and state file after this verification. After a timeout before the first successful download, no manual cleanup is required in either script.

### Pester tests

The tests under `Pester/` use mocked WUA and Hyper-V objects and do not install real updates:

```powershell
Invoke-Pester -Path .\Pester -Output Detailed
```

They cover result evaluation, search/download/install gates, partial success, missing individual results, reboot flags, timeout paths, prevention of automatic reboots or VM restores, as well as the retry paths after update failures (cache clearing, reboot, exactly one final attempt). Dedicated Hyper-V NIC tests cover disconnect/connect, unchanged MAC and adapter identity, preflight aborts, rollback, persisted switch backups, and the block against network actions in error paths. Real COM and Hyper-V integration must also be verified on a Windows test system.

### CI

`.github/workflows/ci.yml` runs on pushes to `main`, pull requests, and manually via `workflow_dispatch`. The test matrix runs Pester 5.6.1 with PowerShell 7 (`pwsh`) and Windows PowerShell 5.1 (`powershell`). A second job checks all PowerShell files for errors with PSScriptAnalyzer 1.22.0. Real WUA COM, ACL, scheduled-task, and Hyper-V workflows must still be verified on a dedicated Windows test host.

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
├── WindowsUpdateFull.ps1           # State-based update for physical machines and VMs (WUA COM)
├── WindowsUpdateFull_Starter.cmd   # UAC-elevating launcher for WindowsUpdateFull.ps1
├── Setup-MailPassword.ps1          # SMTP credential setup (AES-256 encrypted)
├── Test-MailVersand.ps1            # SMTP diagnostic tool
├── Pester/
│   ├── WuaResult.Tests.ps1         # WUA result evaluation tests
│   ├── WuaJob.Tests.ps1            # Search/download/install gate tests with WUA mocks
│   └── UpdateFlow.Tests.ps1        # Reboot, timeout, and recovery path tests
├── LICENSE
├── README.md                       # Bilingual documentation
└── README.de.md                    # Link to the German section
```
