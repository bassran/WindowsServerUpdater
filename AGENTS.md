# Agent Guide – WindowsServerUpdater

Diese Datei ist die dauerhafte Projektgrundlage für künftige Code-Sessions. Halte sie bei wesentlichen Änderungen an Architektur, Sicherheitsregeln, Arbeitsweise oder Validierungsstand aktuell. Datierte Testinformationen sind von zeitlosen Projektregeln getrennt.

## Kommunikation und Arbeitsweise

- Kommuniziere mit dem Projektinhaber auf Deutsch.
- Bei breiten, riskanten oder mehrdeutigen Änderungen lieber eine kurze Rückfrage stellen als Annahmen treffen.
- Änderungen fokussiert halten und bestehendes Sicherheitsverhalten bewahren. Keine unbezogenen Refactorings oder Cleanup-Arbeiten beginnen.
- Vorhandene Arbeit nicht zurücksetzen oder überschreiben. Vor Commits Status und Diff auf fremde oder unbeabsichtigte Dateien prüfen.

## Projektüberblick

- `Update-Windows.ps1`: zustandsbasierte Updates für physische Maschinen und normale VMs über die native WUA-COM-API, inklusive Download, Installation, bedarfsabhängiger Neustarts, Resume-Task und Cleanup.
- `Update-HyperVHost.ps1`: kontrollierte Updates eines Hyper-V-Hosts mit Download vor dem VM-Shutdown, Installation der heruntergeladenen Update-IDs, VM-Wiederherstellung und Multi-Reboot-Behandlung.
- `Mail-SetPassword.ps1`: erstellt den AES-Schlüssel und das verschlüsselte SMTP-Passwort im Skriptverzeichnis und beschränkt deren Dateiberechtigungen auf SYSTEM/Administratoren.
- `Mail-TestSettings.ps1`: prüft SMTP-Zugangsdaten, DNS, TCP-Konnektivität und den E-Mail-Versand mit detaillierter Diagnose.
- Runtime-Ziel ist Windows PowerShell 5.1+; zur Laufzeit sind keine externen PowerShell-Module erforderlich.
- Failover-Cluster werden nicht unterstützt.
- E-Mail ist in produktiven Läufen immer konfiguriert. Fehlende AES-Dateien in manuellen Tests und der daraus resultierende Mailfehler am Ende sind akzeptiert. Das Mailverhalten deshalb nicht allein für diese Tests ändern; das frühere Thema „optionales `-SendEmail`" ist erledigt.

## Update-Allowlist

- Freigegeben sind erkannte Microsoft-Updates über Produktkategorien, einschließlich Microsoft Defender Antivirus, Security Intelligence und MSRT/KB890830.
- Treiber, Previews sowie Windows-Feature-Upgrades und Feature Packs bleiben ausgeschlossen.
- Die Microsoft-Erkennung erfolgt kategorienbasiert über Namen mit `Microsoft`/`Windows` und bekannte Produktfamilien. WUA `IUpdate` stellt kein zuverlässig dokumentiertes `Publisher`-Feld bereit; keine solche Property annehmen.
- Keine breiten Titel-only-Matches wie `Microsoft`, `Windows` oder `MSRT` als Publisher-Ersatz verwenden; sie sind sprach- und produktabhängig und unzuverlässig.
- Generische Klassifikationen wie `Definition Updates` allein reichen für die Microsoft-Produktfreigabe nicht. Die separaten Regeln für Security/Critical und ausgewählte Qualitätsupdates bleiben bestehen.
- Die echte `Drivers`-Kategorie wird immer abgelehnt. Security/Critical darf weiterhin ein Update mit dem Wort `Driver` im Titel erlauben, etwa ein ODBC-Sicherheitsupdate; das ist nicht mit einem echten Treiber-Update gleichzusetzen.
- Preview-, Treiber- und Feature-Ausschlüsse haben Vorrang vor der Microsoft-Produktfreigabe.
- Die frühere Beschränkung auf Defender-Definitionstitel, der Ausschluss anderer Defender-Updates und der MSRT-Ausschluss wurden ausdrücklich verworfen und dürfen nicht wieder eingeführt werden.
- Wegen wechselnder WUA-/WSUS-Kategoriedaten vor produktiven Änderungen die echten `ALLOW`-/`SKIP`-Entscheidungen mit `-PreviewOnly` prüfen.

## Update- und Wiederherstellungssicherheit

- Installations-Timeouts und unklare WUA-Zustände konservativ behandeln. Installationen nicht blind wiederholen und bei unklarem Zustand keinen automatischen Host-Neustart oder VM-Restore auslösen.
- `Update-Windows.ps1` trennt Download und Installation mit einem gemeinsamen Zeitbudget. Für die Installation werden die heruntergeladenen Update-IDs und `SkipDownload` verwendet; keinen zweiten Download einführen, der Timeout-Ursachen verfälschen könnte.
- Ein Timeout vor dem ersten erfolgreichen Download setzt Task und State automatisch zurück, damit der nächste unbeaufsichtigte Lauf ohne manuelle Cleanup-Arbeit starten kann.
- Nach Beginn der Installation blockiert ein unklarer Timeout-Zustand die automatische Fortsetzung bis zur manuellen Prüfung.
- `PendingFileRenameOperations` ist nur eine Warnung und löst allein keinen Neustart aus.
- Unbekannter oder nicht abfragbarer VM-Status zählt nicht als erfolgreiche Wiederherstellung. Keine speziellen Deleted-VM-Sonderregeln einbauen. Task und State werden erst nach nachweislich erfolgreicher Wiederherstellung entfernt; ein Restore-Fehler führt zu Exitcode 1.
- Vor Resume-Aktionen nach einem Neustart mit `-HyperVReadyTimeoutSeconds` begrenzt auf `vmms` und die Abfragbarkeit aller gespeicherten VMs warten. Keinen Dienst automatisch starten; bei Timeout keine VM-/Update-Aktionen ausführen und Task/State unverändert erhalten.
- Skript- und State-Pfade müssen gegen Schreibzugriffe unvertrauenswürdiger Konten geschützt sein. `-RepairPermissions` nur für dedizierte eigene Pfade verwenden; Wurzeln, Systemordner, Benutzerprofile und Reparse Points nicht rekursiv umberechtigen.
- Eindeutige Installationsfehler einzelner Updates (ExitCode 1) brechen den Lauf nicht mehr ab: `Get-FailedUpdateIds` sammelt die fehlgeschlagenen Update-IDs aus den Einzelergebnissen, sie werden im State (`RetryUpdateIds`) persistiert, `Clear-WindowsUpdateCache` leert best-effort den WUA-Downloadcache (`SoftwareDistribution\Download`, Dienste `wuauserv`/`bits` nur kurz stoppen, wenn sie liefen, danach wieder starten), und nach einem Host-Neustart folgt genau ein Wiederholungsversuch nur dieser IDs. Schlägt dieser letzte Versuch fehl, endet der Lauf wie bisher als fehlgeschlagen (Hyper-V: VM-Restore). Timeouts (ExitCode 4), unklare Stati (ExitCode 3) und Download-Fehler bleiben unverändert fail-closed beziehungsweise Abbruch. Keine automatische Tiefenreparatur (DISM/SFC/WU-Reset) – manueller Eskalationsschritt. Bei Hyper-V bleiben die VMs während Neustart und Retry gestoppt.

## Hintergrundjobs und Code-Struktur

- Große `-InitializationScript`-Blöcke nicht wieder für `Start-Job` verwenden. Windows PowerShell codiert sie Base64 als `-EncodedCommand`; dadurch wurde das Prozess-Kommandozeilenlimit von 32.767 Zeichen überschritten.
- Die Policy-Initialisierung wird stattdessen als Job-Argument über stdin übergeben und im Job mit `[scriptblock]::Create(...)` dot-gesourced. Der reale `Start-Job`-Test mit voller Initialisierung und produktiver Argumentstruktur muss erhalten bleiben.
- `Start-Job`- und `Wait-Job`-Dauern in beiden Skripten mit `Stopwatch` sowie Job-ID und Job-Status protokollieren. Anhand dieser Messungen entscheiden, ob ein Update-Timeout zu knapp ist oder nicht durchgesetzt wird; nicht allein durch Erhöhen des Werts „beheben“.
- Die beiden Skripte enthalten bewusst parallel gepflegte Funktionen. Policy- und Job-Änderungen in beiden Skripten synchron halten und mit den vorhandenen Tests vergleichen.
- Eine Deduplizierung nach `.psm1` wurde ausdrücklich zurückgestellt. Damit nicht ohne neue ausdrückliche Beauftragung beginnen.
- Vorhandene Dateikodierung und BOMs nicht unbeabsichtigt ändern. Derzeit haben `Update-HyperVHost.ps1`, `Pester/UpdatePolicy.Tests.ps1` und `Mail-SetPassword.ps1` UTF-8 mit BOM; `Update-Windows.ps1` und `Mail-TestSettings.ps1` sind ASCII ohne BOM.

## Optionaler NIC-Neustart

- `-RestartNetworkAdapter` ist eine optionale Liste exakter Adapternamen, standardmäßig `@()`. Ohne Angabe erfolgt kein NIC-Neustart; die INFO-Meldung dazu ist erwartet und kein Fehler.
- Bei konfigurierten Adaptern erfolgt der Neustart einmalig im finalen Cleanup nach der letzten erforderlichen Neustart-Runde: 60 Sekunden warten, Adapter neu starten, 5 Sekunden warten. Die Auswahl bleibt über State und Resume-Task erhalten.
- Ein NIC-Neustart kann eine Remote-Verbindung unterbrechen; ihn nicht stillschweigend standardmäßig aktivieren.

## Hyper-V NIC-Reconnect nach dem letzten Boot

- Die zuletzt ausdrücklich bestätigte Scope-Entscheidung betrifft nur `Update-HyperVHost.ps1`. `Update-Windows.ps1` und Host-NICs bleiben unverändert. Die frühere Idee eines standardmäßigen NIC-Neustarts in beiden Skripten wurde vom Projektinhaber wieder zurückgenommen.
- Verarbeitet werden ausschließlich gespeicherte VMs, die im Skriptverlauf tatsächlich gestoppt wurden, und nur nach nachweislich erfolgreichem `Running`-Restore im erfolgreichen FinalCleanup. Update-Fehler-, Recovery- und Timeout-Pfade führen keine NIC-Aktion aus.
- Der Projektinhaber hat den Ablauf in der Hyper-V-GUI beschrieben: „Nicht verbunden“ → Übernehmen → zuvor ausgewählten Switch wieder auswählen. Daher `Disconnect-VMNetworkAdapter`/`Connect-VMNetworkAdapter` verwenden, nicht `Remove-VMNetworkAdapter`/`Add-VMNetworkAdapter` und nicht nur den NIC im Gast-OS neu starten.
- Alle zuvor verbundenen virtuellen NICs dieser VMs werden getrennt und mit ihrem gespeicherten Switch wieder verbunden. Bereits getrennte Adapter bleiben getrennt. Da dieselben Adapterobjekte erhalten bleiben, dürfen MAC-Adresse, dynamischer/statischer MAC-Typ, VLAN und übrige Konfiguration nicht durch ein Löschen/Neuanlegen verändert werden.
- Vor der ersten Änderung VM-Status und Adapteridentitäten prüfen sowie ID, Name, MAC, MAC-Typ und Switch-Zuordnung in `NetworkAdapterBackups` persistieren. Nach jedem Verbinden Identität und Switch prüfen. Erfolgreich abgeschlossene VMs aus `NetworkResetPending` entfernen; bei Fehler Rollback auf den gespeicherten Switch versuchen und Task/State erhalten.
- Die Phase `NetworkAdapterReset` darf nach einem Abbruch nur Restore, ausstehende NIC-Verbindungen und Cleanup fortsetzen, niemals erneut Updates installieren oder eine Neustart-Runde verbrauchen. Unbekannte oder veränderte Adapteridentitäten fail-closed behandeln und nicht mit einem anderen Switch überschreiben.

## Tests und Validierung

- Pester-Tests verwenden Mocks und installieren keine realen Updates. Neues Verhalten mit fokussierten Regressionstests absichern, danach die gesamte Suite und PSScriptAnalyzer ausführen.
- CI führt Pester 5.6.1 unter PowerShell 7 und Windows PowerShell 5.1 sowie PSScriptAnalyzer 1.22.0 aus. Test- und Analyzer-Fehler müssen den Prozess-Exitcode ungleich 0 erzeugen.
- Reale WUA-, ACL-, Scheduled-Task-, Hyper-V-, Neustart- und Timeout-Abläufe zusätzlich auf einem geeigneten Windows-Testsystem prüfen. Für Hyper-V Snapshot/Backup und einen kleinen VM-Umfang verwenden.
- Vor jedem PR mindestens die vollständige Pester-Suite, PSScriptAnalyzer mit Severity Error und `git diff --check` ausführen. Reale Tests nicht durch grüne Mock-CI ersetzen.

### Real validiert – Stand 2026-12-27

- Defender Security Intelligence wurde auf einem Non-Hyper-V-System real heruntergeladen und installiert; die Brother-Treiberkategorie wurde weiterhin abgelehnt.
- Auf einem weiteren Non-Hyper-V-System wurden vier Updates einschließlich MSRT/KB890830, Windows Security platform, .NET und einem kumulativen Update real installiert. Zwei Host-Neustarts und der abschließende Lauf ohne weitere Updates sowie Task-/State-Cleanup funktionierten.
- MSRT wurde dabei über die reale Kategorie `Windows Server 2019` erkannt.
- PR #17 ist in `main` gemergt. Seine CI lief mit jeweils 107 bestandenen Tests unter PowerShell 7 und Windows PowerShell 5.1; PSScriptAnalyzer bestand ebenfalls.

### Noch offen

- Die neue Update-Fehlerbehandlung (Downloadcache-Leerung mit Dienst-Stopp/-Start, Host-Neustart, genau ein Wiederholungsversuch der fehlgeschlagenen IDs) ist nur gemockt getestet. Auf einem Windows-Testsystem real prüfen: Fehlerfall wie 0x800F0983/0x80070306, Cache-Leerung, Retry nach Neustart, Fehlschlag des letzten Versuchs (Hyper-V: VM-Restore, VMs bleiben bis dahin gestoppt).

- Reale Hyper-V-Installation, VM-Shutdown/Wiederherstellung und Multi-Reboot-Abläufe. Ein protokollierter Lauf mit vier erfolgreich installierten Updates und anschließendem VMMS-/Recovery-Fehler muss mit Fail-closed-Restore und der neuen Bereitschaftsprüfung wiederholt werden.
- Der neue Hyper-V-NIC-Reconnect ist nur gemockt getestet. Auf einem Windows-Testhost mit Snapshot/Backup und kleiner VM-Auswahl prüfen: nur tatsächlich gestoppte VMs sind betroffen, Switch/MAC/MAC-Typ/VLAN bleiben identisch, bereits getrennte NICs bleiben getrennt, nach dem letzten Boot wird die Netzwerkkategorie wieder „Domäne“ statt „Privat“ erkannt, und ein erzwungener Connect-Fehler beweist Rollback sowie die Fortsetzung aus `NetworkAdapterReset`. Host-NICs und `Update-Windows.ps1` dürfen nicht verändert werden.
- Reale Download-/Installations-Timeouts, automatische Reset-Pfade und konservative Wiederherstellung nach unklarem WUA-Zustand. Ein realer Hyper-V-Installationslauf dauerte laut Log 7868 Sekunden trotz `UpdateTimeoutSeconds = 7200`; mit dem neuen Job-Dauerlogging sind Start-Job- und Wait-Job-Zeiten real zu messen, bevor über eine Timeout-Erhöhung entschieden wird.
- Der optionale einmalige NIC-Neustart mit `-RestartNetworkAdapter`.
- `[ValidateRange(0, 43200)]` erlaubt weiterhin `0` Sekunden und damit einen sofortigen Timeout. Zudem haben beide Resume-Tasks ein Ausführungslimit von 4 Stunden, während `-UpdateTimeoutSeconds` bis zu 43200 Sekunden/12 Stunden erlaubt. Diese Punkte vor einer Änderung mit dem Projektinhaber klären.

## Git und Pull Requests

- GitHub-Arbeit mit `gh` für `bassran/WindowsServerUpdater` erledigen; niemals ein GitHub-Repository erstellen.
- Fokussierte Task-Branches nach dem Schema `vibe/<slug>-<session-suffix>` verwenden und nicht direkt auf `main` pushen.
- Sofern nicht anders vereinbart, PRs als Draft öffnen. Es existiert kein PR-Template; die Beschreibung verwendet `## Summary` und `## Verification`.
- Nur die zur Aufgabe gehörenden Dateien explizit stagen. Keine Secrets, generierten Testreste oder unbezogenen Änderungen committen.
- Nach dem Push PR-URL und lokale Verifikation berichten. Vor der Übernahme einer CI-Überwachung kurz rückfragen.
