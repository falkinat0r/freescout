# FreeScout auf srvdocker-core — Installation und Betrieb

Stand: 17.12.2026

## 1. Zielsystem und Entscheidungen

[Verifiziert anhand der übermittelten Hostausgabe] Ubuntu 24.04.4 LTS in einer KVM-VM, x86-64, Docker 29.5.2, Compose v5.1.4, 7,6 GiB RAM (5,9 GiB verfügbar), 20 GiB freier Platz auf dem Root-Dateisystem. Im Docker-Auszug ist Port 8085 unbelegt. Andere Dienste (u.a. Tautulli, Grafana, Dockhand, Uptime Kuma, Speedtest Tracker, Pi-hole Exporter) bleiben unverändert.

[Schlussfolgerung] Die Kapazität sollte für einen kleinen Helpdesk ausreichen, tatsächlicher Verbrauch hängt von Anhängen und Ticketaufkommen ab. Kein eigener VM-Neubau nötig. Die Portbelegung wird bei Installation nochmals geprüft.

| Einstellung | Vorgabe |
|---|---|
| Compose-Projekt | freescout |
| App-Image | ghcr.io/nfrastack/container-freescout:2.2.29-alpine (Community-Image, beim Pull per Digest fixiert) |
| DB-Image | docker.io/library/mariadb:11.8 (ebenfalls per Digest fixiert) |
| Installation | /opt/freescout |
| App-Daten | /opt/freescout/data |
| DB-Daten | /opt/freescout/db |
| Zugangsdaten/Parameter | /opt/freescout/.env (0600, root) |
| Backend-Port | TCP 8085 |
| Standardzugriff | Loopback + SSH-Tunnel |
| Empfohlen nach Tailscale-Setup | Tailscale Serve über HTTPS |
| Backups | /opt/freescout-backups, täglich optional 03:15 Uhr Europe/Berlin, 0–10 Min. Verzögerung, 14 Tage Aufbewahrung |
| Verwaltung | sudo freescoutctl |
| Sprache | Deutsch, sofern im Image/FreeScout verfügbar |
| Kostenpflichtige Erweiterungen | Keine |
| Mailboxen | Manuell im Webinterface (Provider noch nicht angegeben) |

FreeScout wird als eigener Compose-Stack mit eigener Bridge betrieben. Der DB-Port wird nicht veröffentlicht. Keine Änderungen an der Router-Firewall, DNS, Tailscale-ACLs, Docker-Daemon oder anderen Compose-Projekten. Der Docker-Host bleibt derselbe. Die Version des Community-Images ist nicht identisch mit der FreeScout-Anwendungsversion.

## 2. Skript übertragen (Windows, PowerShell)

Voraussetzung: der Computer erreicht den Docker-Host via SSH, direkt über LAN/Tailscale oder über Proxmox als Jump-Host. SSH-Server muss im Gast laufen. Bei Verwendung von Tailscale prüfen, dass der Gast online ist und der Windows-PC der gleichen Tailnet angehört bzw. Zugriff hat. Verwende den tatsächlichen Linux-Benutzer statt des Platzhalters.

Die Datei deploy-freescout.sh aus ChatGPT herunterladen. Falls sie im Downloads-Ordner liegt:

```powershell
cd $HOME\Downloads
$Target = "BENUTZER@100.x.x.x"
ssh $Target
```

Danach SSH mit exit verlassen. Falls der direkte Zugriff funktioniert:

```powershell
scp .\deploy-freescout.sh "${Target}:/tmp/deploy-freescout.sh"
ssh -t $Target "sudo bash /tmp/deploy-freescout.sh install"
```

Alternative über Proxmox als SSH-Jumphost (nur wenn Proxmox per SSH erreichbar ist und Gast aus dessen Netzwerk erreichbar ist):

```powershell
scp -J root@ATLAS-IP .\deploy-freescout.sh BENUTZER@VM-LAN-IP:/tmp/deploy-freescout.sh
ssh -J root@ATLAS-IP -t BENUTZER@VM-LAN-IP "sudo bash /tmp/deploy-freescout.sh install"
```

Keine öffentliche SSH-Portfreigabe einrichten. Die Proxmox-Gastkonsole ist nicht mehr notwendig. Alternativ können WinSCP und PuTTY genutzt werden.

Falls SSH nicht erreichbar ist, auf dem Ubuntu-Gast kurz testen:

```bash
ip -br a
tailscale status
tailscale ip -4
sudo systemctl status ssh
```

Wenn OpenSSH fehlt, nach Reparatur der DNS-Auflösung und mit eigenem administrativen Zugriff:

```bash
sudo apt update
sudo apt install openssh-server
sudo systemctl enable --now ssh
```

Nicht den zuvor geteilten Tailscale-Auth-Key erneut verwenden. Falls noch gültig, widerrufen.

## 3. Interaktive Installation

Das Skript fragt Backend-Port (8085), Zugriffsart, Admin-E-Mail, FreeScout-Image-Tag und eine Bestätigung ab. Datenbank- und Bootstrap-Admin-Passwörter werden lokal generiert. Es prüft Docker und freien Platz, lädt die Images, legt Compose und .env an, startet DB und App, wartet auf den Login (HTTP 200) und bietet einen täglichen systemd-Backup-Timer an.

Wähle zu Beginn einen dieser Modi:

1. **SSH-Forwarding** (Standard, funktioniert ohne öffentliche Freigabe). Nach Installation eine neue PowerShell offen lassen:
   ```powershell
   ssh -N -L 8085:127.0.0.1:8085 BENUTZER@100.x.x.x
   ```
   Browser: http://localhost:8085
2. **Private IP (LAN oder Tailnet-IP).** Der Port wird ausschließlich an die eingegebene lokale IPv4-Adresse gebunden. HTTP ist für normales LAN unverschlüsselt; nur vertrauenswürdige private Netze verwenden, bevorzugt HTTPS wählen. Bei Tailscale-IP ist der Transport im Tailnet verschlüsselt, Browser-Origin bleibt HTTP. Keine FRITZ!Box-Portweiterleitung. Bei Wechsel der Adresse muss das Binding angepasst werden. Bei Bindung an eine Tailscale-IP ist ggf. ein erneuter Start nach dem Boot erforderlich, wenn die Schnittstelle beim Docker-Start noch fehlt.
3. **Tailscale Serve (Empfehlung bei funktionierendem Tailscale).** Das Backend bleibt auf Loopback. Das Skript ermittelt den Tailscale-DNS-Namen und fragt 443 oder 8443 als HTTPS-Port ab; Standard 8443, damit vorhandene Dienste auf 443 nicht unmittelbar ersetzt werden. Vor Aktivierung bestehende Freigaben prüfen, ggf. einen anderen freien Port wählen. MagicDNS, HTTPS-Zertifikate und Tailnet-Regeln müssen geeignet sein. Das Skript verändert diese Einstellungen nicht.
   ```bash
   sudo tailscale serve status
   sudo tailscale serve --bg --https=8443 http://127.0.0.1:8085
   ```
   Verwende exakt die vom Installer ausgegebene URL und den gewählten Port. Von einem anderen berechtigten Tailscale-Gerät testen. Falls der Browser trotz Backend-Erfolg eine Weiterleitungs-/TLS-Schleife zeigt, Proxy- und Gateway-Konfiguration prüfen (Abschnitt 9).
4. **Vorhandener HTTPS-Reverse-Proxy auf dem selben Docker-Host.** URL eingeben, Proxy separat auf Loopback-Port konfigurieren. Weiterleitungsheader für Host und HTTPS korrekt setzen. Nur der von Docker ermittelte IPv4-Bridge-Gateway wird vom Stack als Proxy vertraut; bei abweichender Topologie muss die Einstellung angepasst werden. Keinen aus dem Internet erreichbaren HTTP-Backend-Port einrichten.

Später kann per `sudo freescoutctl access` die Zugriffsart und kanonische URL geändert werden. Vorher wird ein Backup erstellt. Eine vorhandene Serve-/Proxy-Konfiguration muss ggf. separat angepasst oder deaktiviert werden.

Für externen Support braucht FreeScout zunächst keinen öffentlichen Webzugang: Kunden senden E-Mails an deine Support-Adresse. Die Bearbeitung erfolgt privat über Tailscale. Das offizielle FreeScout-Endkundenportal ist ein kostenpflichtiges Zusatzmodul. Das kostenlose Setup enthält es nicht. Eine öffentlich erreichbare Agenten-Oberfläche allein bringt daher für den Kunden keinen Portal-Mehrwert. Tailscale Funnel ermöglicht technisch öffentliche HTTPS-URLs ohne eigene Domain oder Router-Portweiterleitung. Für ein Ticketsystem mit potentiell sensiblen Inhalten empfehlen wir nicht, Funnel ohne gesonderte Absicherung zu aktivieren. Wenn du später eine öffentliche Portal-Lösung benötigst, prüfe zuerst Schutzbedarf, Authentifizierung, TLS, Datenminimierung, Patchstand und Modul-/Hostingkosten. Dieses Skript aktiviert weder Funnel noch öffentliches Routing.

## 4. Erster Login und Mailboxen

```bash
sudo freescoutctl credentials
sudo freescoutctl status
```

Das Bootstrap-Passwort separat und sicher speichern, E-Mail und Passwort im Webinterface nutzen, Passwort nach der ersten Anmeldung ändern. Der credentials-Befehl zeigt anschließend weiterhin das ursprüngliche Bootstrap-Passwort; die neue Anmeldung wird im Webinterface verwaltet. Die .env und das persistente FreeScout-Konfigurationsverzeichnis enthalten sensible Informationen. Keine Weitergabe oder Veröffentlichung (insbesondere nicht in GitHub/Chat). Root oder Docker-Zugriff kann Konfiguration lesen.

Mailboxen unter Manage/Verwalten > Mailboxes/Postfächer konfigurieren. Vorschlag:

| Postfach | Zweck |
|---|---|
| IT-Support | Familie und Freunde |
| Projects | ApolloSound und sonstige Projekte |
| Homelab | Monitoring, ArgOS, Störungen |

Ein einziges echtes Supportpostfach zum Start ist ebenfalls sinnvoll. Für getrennte Postfächer sind separate tatsächliche E-Mail-Adressen oder ein korrekt eingerichtetes Routing nötig. Eingangs- und Ausgangsserver hängen vom Mailprovider ab (IMAP/SMTP bzw. OAuth); der Provider wurde noch nicht angegeben. Keine Mail-Passwörter in das Deploymentskript schreiben. Einrichtung in FreeScout vornehmen und beide Richtungen mit Testnachrichten prüfen. Das Community-Image startet Scheduler und Queue-Worker bei AUTO-Setup. Überprüfe, dass E-Mails wirklich in Tickets umgewandelt und Antworten zugestellt werden; HTTP 200 beweist das nicht.

## 5. Monitoring (Uptime Kuma und Dockhand)

Der Compose-Stack erscheint bei laufendem Docker in Dockhand. Keine zusätzliche Agent-Installation vorgesehen. Nutze das Verwaltungsskript für Updates und Backups, damit der Datenstand vor Image-Wechsel gesichert wird.

Uptime Kuma: HTTP(s)-Monitor der tatsächlichen URL (z.B. https://srvdocker-core.<tailnet>.ts.net:8443/login, Platzhalter durch reale URL ersetzen) anlegen; Statuscode 200, Intervall 60–120 Sekunden. Bei Loopback ist 127.0.0.1 in Kuma-Container nicht der Docker-Host. Bei Tailscale Serve testen, dass Kuma den Host und URL innerhalb seines Containers wirklich erreichen kann; ggf. Monitor von einem anderen Tailnet-Host verwenden oder über die ausdrücklich gewählte LAN-Adresse überwachen. Keine Loopback-Bindung auf 0.0.0.0 öffnen nur für Monitoring.

Optional E-Mail-Benachrichtigungen von Uptime Kuma an Homelab-Mailbox senden. Vorher eine getrennte Alarm-Eskalation für FreeScout selbst wählen, weil dessen Ausfall sonst möglicherweise nicht gemeldet werden kann. Benachrichtigungen/ArgOS sind noch nicht automatisch konfiguriert.

## 6. Betrieb

```bash
sudo freescoutctl help
sudo freescoutctl doctor
sudo freescoutctl status
sudo freescoutctl logs app
sudo freescoutctl logs db
sudo freescoutctl stop
sudo freescoutctl start
sudo freescoutctl restart
```

Direkte, lesende Compose-Abfragen:

```bash
cd /opt/freescout
sudo docker compose ps
sudo docker compose logs --tail=100 app
sudo docker compose logs --tail=100 db
```

Der Dienst verwendet eigene Docker-Logs, rotiert auf je drei Dateien à 10 MB. App-interne Logs können zusätzlich im Container liegen und sollten beobachtet werden. Die Datenbank ist nicht von außerhalb des Compose-Netzes veröffentlicht.

## 7. Backup und Restore

```bash
sudo freescoutctl backup
sudo freescoutctl backups
sudo freescoutctl timer-on
sudo systemctl list-timers freescout-backup.timer
sudo journalctl -u freescout-backup.service -n 50 --no-pager
```

Backup-Verfahren: App stoppen, MariaDB sauber stoppen, App-Konfiguration, Anhänge, Module, DB-Dateien, Compose und .env als gzip-komprimiertes TAR archivieren; SHA-256-Prüfsumme erstellen und prüfen, Archivstruktur kontrollieren, vorher laufende Dienste wieder starten. Täglicher Job löscht Archive, die mindestens 14 Tage alt sind, außer dem zuletzt markierten Pre-Update-Backup. Verbleibende Backups sind lokal. Bei größerer Datenmenge dauert die Downtime länger. Das Backup ist eine physische Kopie und auf denselben kompatiblen, im Archiv gepinnten MariaDB-Stand ausgelegt. Kein Datenbank-Upgrade automatisch durchführen.

Wichtig: Ein lokales Backup ersetzt kein externes Backup. Kopiere vollständige Archiv-/Prüfsummenpaare auf die Synology und anschließend ins externe Backup. Mountpfad/NAS-Authentifizierung sind unbekannt und werden nicht automatisiert. Backups enthalten Zugangsdaten, Nachrichten und eventuell Kundendaten; Zugriffsrechte und Verschlüsselung am externen Speicher beachten. Prüfe freien Speicher regelmäßig:

```bash
df -h /opt
sudo du -sh /opt/freescout /opt/freescout-backups
```

Restore nur mit einem selbst erstellten, vertrauenswürdigen Backup. Der genaue Dateiname steht in der backups-Ausgabe. Archiv und zugehörige .sha256-Datei müssen gemeinsam vorhanden sein.

```bash
sudo freescoutctl restore /opt/freescout-backups/DATEINAME.tar.gz
```

Das Skript prüft die Integrität, entpackt zunächst in ein temporäres Verzeichnis und bewahrt die bisherige Installation als /opt/freescout.retired.* auf. Ein Restore kann deshalb vorübergehend viel Speicher brauchen. Nach dem Wiederanlauf Anmeldung, Mailboxen, Anhänge und E-Mail-Fluss testen. Erst danach alte Verzeichnisse manuell entfernen. Ein echter Restore-Test auf einem getrennten Host ist noch erforderlich. Keine Backups aus unbekannter Quelle einspielen; SHA-256 ist Integritätsprüfung, keine Signatur.

## 8. Updates, Rollback und Außerbetriebnahme

Keine automatischen Image-Upgrades per Watchtower/Dockhand einrichten. Die App-Version wird durch das jeweilige Container-Image bestimmt und beim Installieren auf den heruntergeladenen Digest fixiert. Der Image-Parameter ENABLE_AUTO_UPDATE sorgt für die zur Image-Version passende FreeScout-Migration beim Versionswechsel; er zieht nicht selbst ein neues Docker-Image. Webinterface-Updates außerhalb des Container-Wartungsablaufs vermeiden.

Release Notes des Container-Maintainers und FreeScout prüfen, dann den gewünschten geprüften Image-Tag angeben:

```bash
sudo freescoutctl update NEUER-IMAGE-TAG
```

Vor dem Update wird ein konsistentes Kaltbackup erstellt. Die Datenbank bleibt gepinnt. Wenn das neue Image nicht startet, werden Fehler ausgegeben und der Betrieb ggf. gestoppt; bewusst auf den alten Datenstand zurückgehen:

```bash
sudo freescoutctl rollback
```

Rollback setzt Daten auf den Stand vor dem Update zurück. Spätere Änderungen (z.B. eingegangene Tickets) bleiben im separat aufbewahrten alten Verzeichnis, werden aber nicht automatisch zusammengeführt. Bei Mailbox-Replay auf Duplikate achten. Keine alten Images oder Backups löschen, bis der neue Stand getestet ist. MariaDB-Sicherheits-/Patchupdates separat planen und testen.

Stack entfernen, Daten behalten:

```bash
sudo freescoutctl uninstall
```

Die Funktion stoppt/entfernt nur FreeScout-Container und eigenes Compose-Netzwerk, deaktiviert den eigenen Backup-Timer und belässt Daten/Images/Backups. Separate Tailscale-Freigaben und Proxy-Regeln müssen eigenständig entfernt werden. Bei Serve nur die konkret eingerichtete Freigabe löschen, nicht pauschal alle bestehenden Services resetten. Wiederanlauf: `sudo freescoutctl install`.

## 9. Troubleshooting und Abnahme

| Problem | Prüfen |
|---|---|
| curl: Could not resolve host | getent hosts ghcr.io; getent hosts registry-1.docker.io; cat /etc/resolv.conf; ip route. Pi-hole/Upstream prüfen, keine DNS-Änderung im Skript. |
| Port belegt | sudo ss -ltnp; docker ps; anderen Port bei Erstinstallation wählen. |
| DB unhealthy | sudo freescoutctl logs db; Speicher, Bind-Mount-Rechte und DB-Initialisierung prüfen, keinesfalls DB-Verzeichnis einfach löschen. |
| Browser zeigt 500/kein Login | sudo freescoutctl logs app; sudo freescoutctl status; DB, Image-Pull, Speicher prüfen. |
| HTTPS-Redirect oder Login-Fehler | APP_URL exakt wie Browser-URL, HTTPS-Proxy-Weiterleitungsheader, tatsächliche Proxy-IP und Secure-Cookie-Einstellung prüfen. Backend-Prüfung mit Host-Header ersetzt keinen Browser-Test. |
| Mailbox leer | IMAP/OAuth, Provider-Anforderungen, Scheduler, Logs und Provider-Verbindung prüfen. |
| Backup schlägt fehl | freier Speicher, DB-Shutdown, Timer-Journal, Rechte; kein ungeprüftes Archiv als gültig behandeln. |
| Install unterbrochen | sudo freescoutctl install bzw. originale Datei erneut mit install ausführen. Bestehende .env bleibt erhalten, kein automatisches Löschen. |

Abnahmekriterien:
- [ ] Weblogin erreichbar (vom PC, optional Handy via Tailscale).
- [ ] Admin-Passwort geändert.
- [ ] E-Mail an Support-Adresse erzeugt Ticket; Antwort kommt an.
- [ ] Offene/geschlossene Tickets, interne Notiz, Anhänge funktionieren.
- [ ] Container-Neustart erhält Daten.
- [ ] Backup und Prüfsumme erstellt; Restore-Test separat erfolgreich.
- [ ] Uptime Kuma überwacht erreichbare URL.
- [ ] Keine versehentlich öffentliche Freigabe; nur vorgesehene Clients haben Zugriff.
- [ ] Falls Tailscale verwendet wird: zuvor geteilter Auth-Key widerrufen, Geräte prüfen.

## 10. Prüfstatus und Quellen

Das Skript wurde mit bash -n geprüft; Hilfe ausgeführt; die generierte Compose-Datei als YAML geparst und strukturell geprüft. Konfigurationsschreibvorgang, IPv4-Validierung mit nachgebildeter IP-Ausgabe, Archivierung, Prüfsummenvalidierung, Extraktion und Erkennung eines manipulierten Archivs wurden lokal mit Testdaten geprüft. Docker ist in der Erstellungsumgebung nicht verfügbar. Kein echter Containerstart, Mailversand, Update, Rollback, Systemd-Timer oder produktiver Restore auf srvdocker-core getestet. Die Live-Abnahme muss auf dem Ziel erfolgen.

- FreeScout: https://github.com/freescout-help-desk/freescout/wiki/Installation-Guide
- Container-Image, dokumentierte Parameter und Compose-Beispiel: https://github.com/nfrastack/container-freescout
- Verifizierter Image-Tag: https://github.com/nfrastack/container-freescout/pkgs/container/container-freescout
- MariaDB Official Image: https://hub.docker.com/_/mariadb
- MariaDB Healthcheck: https://mariadb.com/docs/server/server-management/automated-mariadb-deployment-and-administration/docker-and-mariadb/using-healthcheck-sh
- Tailscale Serve: https://tailscale.com/docs/reference/tailscale-cli/serve
- Tailscale Funnel und Grenzen: https://tailscale.com/docs/features/tailscale-funnel
- FreeScout Module: https://freescout.net/modules/

