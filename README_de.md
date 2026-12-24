# extepg-server

Ziel ist es das VDR EPG mit externen Datenquellen zu ergänzen. Dazu gibt es verschiedene Möglichkeiten:
- Die beiden internen Grabber nutzen (web.magenta.tv und sample1). Rechtlich sind diese vielleicht problematisch.
- XMLTV mit Hilfe von externen Grabbern erstellen lassen und das XML importieren. Dazu gibt es mindestens 2 gute Möglichkeiten:
  - Grabber von https://github.com/iptv-org/epg nutzen, oder 
  - falls 7 Tage EPG ausreichend sind, die statische Variante nutzen: https://iptv-epg.org/guides
- Das EPG wird mit Staffel/Episoden Information angereichert. Dazu wird https://www.eplists.de verwendet, das regelmäßig auf aktualisierte Daten geprüft wird.

Ein weiteres Ziel sind Suchtimer, die automatisch VDR Timer erstellen. Dazu gibt es nicht nur verschiedene
Suchkriterien, sondern auch Ausschlußkriterieren um bestimmte Timer eben nicht anlegen zu lassen. 
Duplikate können dabei auch ignoriert werden.  

Desweiteren ist die Kanalzuordnung (channelmap.conf) in der Web-Oberfläche konfigurierbar und wird sofort verwendet.
Als Sicherung empfiehlt sich ein Export nach /etc/extepg/channelmap.conf, siehe [unten](#etcextepgchannelmapconf).

Weitere wichtige Ziele waren 
- die Geschwindigkeit der gesamten Applikation und des Imports von Daten.
  Dazu wird Applikationsintern viel mit virtuellen Threads gearbeitet
  und ein Datenbank-Connection-Pool verwendet. 
  Die Hauptarbeit übernimmt PostgreSQL mit vielen Prozeduren in PL/pgSQL. Die Applikation selbst steuert im Wesentlichen
  nur den Aufruf der Prozeduren.
- genaues EPG möglichst ohne Lücken und Duplikaten
- Suchtimer die meine Wünschen und Anforderungen erfüllen. 

Bisher keine Anforderung und eine Umsetzung ist aktuell nicht geplant:
- Bilder
- Externes Scraping von EPG Informationen 

Bisher unbekannt und damit völlig ungetestet:
Das Zusammenspiel mit dem VDR Plugin tvscraper.

## Voraussetzungen
- Mindestens PostgreSQL in Version 17 oder höher wird benötigt.
- Java JDK 21 (nicht für die native Variante)
- unzip (nur für den internen Grabber sample1)

## Die Datenbank
Bevor die Anwendung verwendet werden kann, muss die Datenbank angelegt werden.
Die Anlage besteht aus mehreren verpflichtenden Schritten.

### PostgreSQL installieren
Dies gilt für Debian stable. Andere Distributionen haben eventuell eine ähnliche Installation.
```
apt update && apt install postgresql
```

### Benutzer und Datenbank anlegen
```
sudo -u postgres psql

CREATE USER extepg WITH PASSWORD 'verysecret';
CREATE DATABASE extepg
    WITH
    OWNER = extepg
    ENCODING = 'UTF8'
    TABLESPACE = pg_default
    CONNECTION LIMIT = -1
    TEMPLATE = template0;
```
Wir benötigen außerdem eine Rolle mit reinem Lesezugriff. Der Benutzer `extepg` muss Mitglied dieser Rolle sein:
die Suchtimer führen ihre Suchabfrage damit aus, damit sie nichts verändern kann.
```
CREATE ROLE read_only LOGIN PASSWORD 'super-secret-password';
GRANT read_only TO extepg;
```
Ohne `GRANT` schlagen Suchtimer und Testlauf mit `permission denied to set role "read_only"` fehl; der Server meldet
das auch beim Start. `LOGIN` und Passwort sind nur nötig, wenn man sich selbst mit dieser Rolle anmelden möchte,
z.B. für eigene Auswertungen.

Das Anlegen von Tabellen, Funktionen und Prozeduren sowie allem Weiteren erfolgt beim Start des Servers.
Man sollte dem Server ein paar Minuten geben, bevor man z.B. den VDR startet oder die Web-Applikation verwendet. 

## Konfigurationsdateien
### /etc/extepg/extepg.properties
Diese Datei enthält die Konfiguration für die PostgreSQL-Datenbank und den internen Grabber.

| Eintrag       | Beschreibung                    |
|-------------------------------------|----------------------------------------------------|
| `DB_HOST`     | Hostname des Datenbankservers, default 127.0.0.1   |
| `DB_PORT`     | Port des Datenbankservers, default 5432       |
| `DB_SCHEMA`     | Name des Datenbankschemas, default extepg|
| `DB_USER`     | Benutzername für die Datenbank  |
| `DB_PASS` | Passwort für die Datenbank (ein `\` im Passwort muss als `\\` geschrieben werden, Leerzeichen am Anfang und Ende werden entfernt) |
| `grabber.web.magentatv.de` | aktiviert oder deaktiviert |
| `grabber.web.magentatv.de.waittime` | Wartezeit in Stunden, default 24, mindestens 6 |
| `grabber.sample1` | aktiviert oder deaktiviert |
| `grabber.sample1.waittime` | Wartezeit in Stunden, default 24, mindestens 6 |
| `grabber.debug` | `enabled`: letzte Eingabe der internen Grabber in `debug_grabber_xml` speichern (Fehlersuche), default disabled |
| `eplist.waittime` | Prüfintervall für eplists.de in Tagen, default 7, mindestens 3 |

Beispielkonfiguration:
```
DB_HOST=localhost
DB_PORT=5432
DB_SCHEMA=extepg
DB_USER=extepg
DB_PASS=verysecret
grabber.web.magentatv.de=disabled
grabber.web.magentatv.de.waittime=24
grabber.sample1=disabled
grabber.sample1.waittime=24
grabber.debug=disabled
eplist.waittime=7
```

### /etc/extepg/channelmap.conf
Diese Datei enthält die Zuordnung zwischen den externen EPG-Kanälen und den VDR-Kanal-IDs.

```
// Kommentare beginnen mit // und werden ignoriert
// die Konfiguration ist exakt dieselbe wie in vdr-epg-daemon

// der VDR-Kanal
vdr:0:0 = C-1-1051-10301

// Zuordnung:
// web.magentatv.de => 373 mit Reihenfolge 1
// xmltv => DasErste.de mit Reihenfolge 2
// sample1 => 1 mit Reihenfolge 3
web.magentatv.de:373:1 = C-1-1051-10301
xmltv:DasErste.de:2 =    C-1-1051-10301
sample1:1:3 =            C-1-1051-10301

// beliebig viele Zuordnungen hinzufügen
// oder die Zuordnung mit dem extepg-server erstellen/exportieren
```

Die Zahl hinter der Kanal-ID der Quelle ist die Reihenfolge beim Zusammenführen. Die Quelle mit `1` liefert das
Programmraster mit Zeiten, Untertiteln und Beschreibungen; weitere Quellen ergänzen nur Beschreibungen und Details.
Siehe dazu auch das [Benutzerhandbuch](docs/handbuch.md#kanalzuordnung).

Der Server liest die Datei beim Start, aber nur, wenn sie seit dem letzten Einlesen geändert wurde. Änderungen in
der Web-Oberfläche bleiben also erhalten, solange die Datei nicht verändert wird. Wer die Datei später bearbeitet
(oder neu exportiert und ändert), überschreibt damit beim nächsten Start die Zuordnungen aus der Oberfläche.

### Eigene Beschreibung und eigene Dateinamen
Zwei Datenbankfunktionen lassen sich durch eigene Versionen ersetzen. Der Server spielt sie bei jedem Start ein,
sofern die Datei vorhanden ist; fehlt sie, gilt wieder die Standardfunktion.

| Datei | Funktion | Zweck |
|---|---|---|
| `/etc/extepg/change_description.sql` | `description_change` | Aufbau der Beschreibung im zusammengeführten EPG (Staffel/Folge, Genre, Darsteller, Bewertungen …) |
| `/etc/extepg/autotimer_filename.sql` | `create_searchtimer_filename` | Dateiname der Aufnahmen, die Suchtimer anlegen. Standard: `Titel~01x05 - Kurztext` |

Vorlagen mit der Standardfunktion liegen in `configuration/change_description.sql.template` und
`configuration/autotimer_filename.sql.template`. Die Datei muss die Funktion mit `CREATE OR REPLACE FUNCTION` und
unveränderter Signatur anlegen. Ist sie fehlerhaft, bricht der Server den Start mit einer Fehlermeldung ab.

## Interne Grabber
Es existieren 2 interne Grabber, die explizit eingeschaltet werden müssen, da es rechtliche Bedenken gibt.
Siehe dazu `/etc/extepg/extepg.properties`.

## Externe Grabber
Es können beliebig viele externe Grabber hinzugefügt werden. Jeder dieser Grabber muss ein XMLTV erzeugen,
das mittels curl in die Datenbank geladen werden kann. Dazu muss jeder Grabber allerdings einen eigenen Namen haben,
damit die Grabber sich die Daten nicht gegenseitig überschreiben.
Genutzt werden kann z.B. der Grabber von https://github.com/iptv-org/epg oder falls 7 Tage ausreichen, die statische Variante von https://iptv-epg.org/guides.
Geladen können dann die XMLTV XML (nach einer Generierung oder dem Download) mit curl
```
curl --data-binary @guide.xml http://localhost:8080/extepg/insertxmltvepg?src=xmltv
curl --data-binary @epg-fr.xml http://localhost:8080/extepg/insertxmltvepg?src=xmltv-fr
```
Dabei sind xmltv und xmltv-fr gültige Werte für den Parameter src. Die Namen sind beliebig, müssen aber eindeutig sein.

## Web-Oberfläche
Die Web-Oberfläche ist unter <http://localhost:8080/> erreichbar (der Pfad `/extepg` gehört zur REST-Schnittstelle).
Sie ist auf Deutsch und Englisch verfügbar: gewählt wird die Sprache des Browsers, umschalten lässt sie sich oben rechts.

Die Bedienung ist im [Benutzerhandbuch](docs/handbuch.md) beschrieben.

## REST-Schnittstelle
Die Schnittstelle für das VDR-Plugin und für eigene Skripte ist in [docs/rest-api.md](docs/rest-api.md) beschrieben.
Eine OpenAPI-Beschreibung gibt es unter <http://localhost:8080/q/openapi>, eine Oberfläche zum Ausprobieren unter
<http://localhost:8080/q/swagger-ui>. Die Datenbanktabellen sind in [docs/tabellen.md](docs/tabellen.md) beschrieben.

## Fertige Pakete
Für jeden Versions-Tag (z.B. `v1.0`) baut ein GitHub-Workflow fertige Pakete und hängt sie an das Release:

| Paket | Inhalt | Start |
|---|---|---|
| `extepg-server-<version>-uber-jar.tar.gz` | eine JAR-Datei, benötigt Java 21 | `java -jar extepg-server.jar` |
| `extepg-server-<version>-app.tar.gz` | Quarkus-App (fast-jar), benötigt Java 21 | `java -jar quarkus-app/quarkus-run.jar` |
| `extepg-server-<version>-native-linux-amd64.tar.gz` | native Datei für Linux x86_64, ohne Java | `./extepg-server` |

Jedes Paket enthält außerdem das Verzeichnis `configuration` mit Beispielen und Vorlagen sowie die READMEs.

## Anwendung im Entwicklungsmodus starten

Die Anwendung kann im Entwicklungsmodus mit Live-Coding gestartet werden:

```shell script
./gradlew quarkusDev
```

> **_HINWEIS:_**  Quarkus bringt jetzt eine Dev-UI mit, die im Entwicklungsmodus unter <http://localhost:8080/q/dev/> erreichbar ist.

## Paketieren und Starten der Anwendung

Die Anwendung kann wie folgt paketiert werden:

```shell script
./gradlew build -Pvaadin.productionMode
```
Dabei entsteht ein Uber-JAR (eine JAR-Datei, die alles enthält, was zum Starten benötigt wird).
Die als _Uber-JAR_ paketierte Anwendung kann mit `java -jar build/*-runner.jar` gestartet werden.

Alternativ kann Folgendes verwendet werden:
```shell script
./gradlew build -Pvaadin.productionMode -Dquarkus.package.jar.type=fast-jar
```

Dabei entsteht die Datei `quarkus-run.jar` im Verzeichnis `build/quarkus-app/`.
Es handelt sich dabei nicht um ein _Über-JAR_, da die Abhängigkeiten in das Verzeichnis `build/quarkus-app/lib/` kopiert werden.

Die Anwendung kann nun mit `java -jar build/quarkus-app/quarkus-run.jar` gestartet werden.

## Erstellen einer nativen Ausführbaren Datei
Eine native ausführbare Datei kann wie folgt erstellt werden.
Voraussetzung: GraalVM 25

```shell script
./gradlew build -Pvaadin.productionMode -Dquarkus.native.enabled=true -Dquarkus.package.jar.enabled=false
```

Oder, wenn GraalVM nicht installiert ist, kann der native Build in einem Container ausgeführt werden:

```shell script
./gradlew build -Pvaadin.productionMode -Dquarkus.native.enabled=true -Dquarkus.package.jar.enabled=false -Dquarkus.native.container-build=true
```

Die native ausführbare Datei kann dann mit `./build/extepg-server-<version>-runner` gestartet werden.
Weitere Informationen zum Erstellen nativer ausführbarer Dateien finden Sie unter <https://quarkus.io/guides/gradle-tooling>.
