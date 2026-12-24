# REST-API

*English version: [rest-api_en.md](rest-api_en.md)*

Alle Endpunkte liegen unter dem Basispfad `/extepg`, festgelegt in `MyApplication` mit `@ApplicationPath("/extepg")`. Die Klassen befinden sich im Package `extepg.rest` (`src/main/java/extepg/rest`).

Aufrufer ist fast ausschließlich das VDR-Plugin `vdr-plugin-extepg`. Ausnahme sind die Endpunkte für Such-Timer, Timer-Duplikate und `getchannelsconf`. Eine Authentifizierung gibt es nicht.

Eine OpenAPI-Beschreibung liegt unter `/q/openapi` (YAML, mit `?format=json` als JSON), eine interaktive Swagger-Oberfläche unter `/q/swagger-ui`. Quelle ist `src/main/resources/META-INF/openapi.yaml`. Die REST-Klassen werden nicht gescannt: ein neuer oder geänderter Endpunkt muss dort mit eingetragen werden.

## Allgemeines

- **Threads:** Alle Endpunkte laufen mit `@RunOnVirtualThread` auf virtuellen Threads, blockierende JDBC-Aufrufe sind also erlaubt.
- **Datenbank:** Die eigentliche Arbeit erledigen gespeicherte Prozeduren und Funktionen in PostgreSQL, fast alle in `src/main/resources/db/migration/V3__create_functions.sql`.
- **Sperre:** Nur `insertxmltvepg` nimmt zusätzlich die globale Sperre `extepg.common.DbLock.lock` und läuft damit nicht parallel zu den internen Jobs. `insertvdrepg` und `dropoutdated` schreiben bewusst ohne diese Sperre: Das Plugin sendet laufend, und während eines längeren Jobs (Merge, Suchtimer usw.) würde seine EPG-Queue sonst überlaufen. PostgreSQL regelt gleichzeitige Zugriffe selbst; der Merge liest einen konsistenten Stand, neue Events übernimmt der nächste Merge. `hello`, `updatemargins` und `insertvdrchannel` schreiben ebenfalls ohne Sperre.
- **Autocommit:** Die Datenbankaufrufe laufen ohne eigene Transaktion im Autocommit. Ein einzelner Prozeduraufruf ist damit atomar und bei der Antwort bereits committet.
- **Fehler:** Datenbankfehler werden geloggt und mit `500` beantwortet. Bei einigen Endpunkten wird zusätzlich der Body geloggt.
- **Zeitangaben:** Zeitangaben sind Unix-Zeitstempel in Sekunden.

## Übersicht

| Methode | Pfad | Klasse | Zweck | DbLock |
|---|---|---|---|---|
| GET | `/extepg/hello` | `Hello` | VDR meldet sich an und aktualisiert Host, Port und Zeitzone | nein |
| GET | `/extepg/updatemargins` | `UpdateMargins` | Vor- und Nachlaufzeiten eines VDR speichern | nein |
| POST | `/extepg/insertvdrchannel` | `InsertVdrChannel` | Kanalliste eines VDR speichern | nein |
| GET | `/extepg/getchannelsconf` | `GetChannelsConf` | Kanalliste eines VDR im Format der `channels.conf` | nein |
| POST | `/extepg/insertvdrepg` | `InsertVdrEpg` | EPG-Events eines VDR-Kanals speichern | nein |
| GET | `/extepg/dropoutdated` | `DropOutdated` | Veraltete EPG-Events eines Segments löschen | nein |
| POST | `/extepg/insertxmltvepg` | `InsertXmltvEpg` | XMLTV-Daten einer Quelle importieren | ja |
| POST | `/extepg/collectedepg` | `CollectedEpg` | Event-IDs eines VDR abgleichen, Ergebnis per Rückruf an den VDR | nein |
| GET | `/extepg/getepgcache` | `GetEpgCache` | Titel, Kurztext und Beschreibung aller Events als JSON | nein |
| GET | `/extepg/getallepg` | `GetAllEpg` | Gesamtes EPG im Format von VDRs `epg.data` | nein |
| POST | `/extepg/timerupdate` | `TimerUpdate` | Aktuelle Timerliste eines VDR übernehmen | nein |
| GET | `/extepg/gettimerupdates` | `GetTimerUpdates` | Ausstehende Timer-Änderungen für einen VDR abrufen | nein |
| POST | `/extepg/marktimerupdate` | `MarkTimerUpdate` | Ausgeführte Timer-Änderungen bestätigen | nein |
| GET | `/extepg/getsearchtimers` | `GetSearchTimers` | Alle Such-Timer abrufen | nein |
| POST | `/extepg/updatesearchtimer` | `UpdateSearchTimer` | Such-Timer anlegen oder ändern | nein |
| GET | `/extepg/gettimerduplicates` | `GetTimerDuplicates` | Alle Timer-Duplikate abrufen | nein |
| POST | `/extepg/deletetimerduplicates` | `DeleteTimerDuplicates` | Timer-Duplikate nach ID löschen | nein |

`TriggerClient` ist kein Endpunkt. Über diese Klasse ruft der Server den VDR auf, siehe [Aufrufe an den VDR](#aufrufe-an-den-vdr-triggerclient).

## VDR-Verwaltung

### GET /extepg/hello

Ein VDR meldet sich beim Server an oder aktualisiert seine Daten. Das Plugin ruft den Endpunkt regelmäßig auf: alle 10 Minuten aus dem Kanal- bzw. Hello-Thread, nach einem Fehlschlag schon nach 30 Sekunden, und zusätzlich vor jedem Timer-Abgleich (alle 20 Sekunden). Erst nach einem erfolgreichen `hello` sendet das Plugin Kanäle, Timer und `collectedepg`. Ruft die Prozedur `update_vdr(name, host, port, tz)` auf. Sie legt den Eintrag in `vdrs` an oder aktualisiert ihn, `last_seen` wird dabei auf die aktuelle Zeit gesetzt.

Query-Parameter:

| Name | Pflicht | Beschreibung |
|---|---|---|
| `machineName` | ja | Name des VDR (`SVDRPHostName`), Schlüssel in `vdrs` |
| `host` | ja | Host oder IP, unter der der Server den VDR erreicht. Nur `[A-Za-z0-9.-]+` erlaubt |
| `port` | ja | Port des HTTP-Servers im Plugin, 1–65535 |
| `tz` | ja | Zeitzone des VDR als IANA-ID, z. B. `Europe/Berlin`. Offsets wie `+01:00` oder `UTC+1` werden abgelehnt. Wird für die Datumsangaben in `gettimerupdates` und die Zeitfilter der Such-Timer gebraucht |

Antworten:
- `200`: gespeichert.
- `400`: `machineName`, `host`, `port` oder `tz` fehlt oder ist ungültig.
- `500`: Datenbankfehler.

### GET /extepg/updatemargins

Speichert die Vor- und Nachlaufzeit für Aufnahmen eines VDR. Ruft `update_margins(vdr, mstart, mstop)` auf, das `vdrs.margin_start` und `vdrs.margin_stop` setzt.

Query-Parameter:

| Name | Pflicht | Beschreibung |
|---|---|---|
| `machineName` | ja | Name des VDR |
| `marginStart` | ja | Vorlauf in Minuten, ganzzahlig 0–1440 |
| `marginEnd` | ja | Nachlauf in Minuten, ganzzahlig 0–1440 |

Antworten:
- `200`: gespeichert. Ein unbekannter VDR wird stillschweigend ignoriert.
- `400`: `machineName`, `marginStart` oder `marginEnd` fehlt, oder ein Wert ist keine ganze Zahl von 0 bis 1440.
- `500`: Datenbankfehler.

## EPG vom VDR

### POST /extepg/insertvdrchannel

Speichert die Kanalliste eines VDR. Ruft `insert_vdr_channel(input)` auf, das die Kanäle in `channel_mapping` mit `source = 'vdr'` anlegt oder aktualisiert. Zusätzlich wird die Kanalliste je VDR in `vdr_channels` gespeichert. Das Plugin sendet immer die vollständige Liste: Kanäle eines meldenden VDR, die darin fehlen, werden aus `vdr_channels` gelöscht.

Body: JSON-Array, ein Objekt pro Kanal:

```json
[
  {
    "channelId": "S19.2E-1-1019-10301",
    "channelName": "Das Erste HD",
    "channelNumber": 1,
    "group": "Öffentlich-Rechtliche",
    "lcn": 0,
    "raw": "<Kanalzeile aus channels.conf>",
    "vdr": "vdr1"
  }
]
```

Antworten:
- `200`: gespeichert.
- `500`: Fehler. Die ersten 2000 Zeichen des Body werden geloggt.

### GET /extepg/getchannelsconf

Liefert die Kanalliste eines VDR aus `vdr_channels` im Format seiner `channels.conf`. Ruft `get_vdr_channels_conf(vdr)` auf.

Die Kanalzeilen sind die Zeilen, die das Plugin in `raw` mitschickt (`cChannel::ToText`), sortiert nach Kanalnummer. Gruppentrenner sendet das Plugin nicht als eigene Zeilen, sondern als Gruppe der folgenden Kanäle. Daraus entstehen wieder Trennzeilen:

- `:Gruppe` vor dem ersten Kanal einer neuen Gruppe.
- `:@n Gruppe`, wenn die Kanalnummer nicht fortlaufend ist, damit der VDR beim Einlesen wieder dieselben Nummern vergibt. Liegt eine solche Lücke mitten in einer Gruppe, wird der Gruppenname wiederholt.
- Vor dem ersten Kanal steht ein Trenner nur, wenn er eine Gruppe hat oder nicht die Nummer 1.

Kanäle ohne Kanalzeile fehlen. Der Stand ist der der letzten Kanalliste, die der VDR gesendet hat (alle 10 Minuten).

Query-Parameter:

| Name | Pflicht | Beschreibung |
|---|---|---|
| `vdr` | ja | Name des VDR, wie er in `hello` gemeldet wurde |

Beispiel:

```
Das Erste HD;ARD:11494:HC23M5O35P0S1:S19.2E:22000:5101=27:5102=deu@3:5104;5105:2:6000:1019:10301:0
ZDF HD;ZDFvision:11362:HC23M5O35P0S1:S19.2E:22000:6110=27:6120=deu@3:6130;6131:2:6000:1011:11110:0
:Privat
RTL:12187:HC34M2S0:S19.2E:27500:163=2:104=deu@3:105:0:12003:1:1089:0
:@100 Radio
Radio1:12265:HC56M2S0:S19.2E:27500:0:101=deu@3:0:0:28721:1:1201:0
```

Antworten:
- `200`: `text/plain` in UTF-8, jede Zeile mit Zeilenumbruch. Leerer Body, wenn es für den VDR keine Kanäle gibt.
- `400`: `vdr` fehlt.
- `500`: Fehler.

### POST /extepg/insertvdrepg

Speichert EPG-Events eines Kanals, die der VDR selbst empfangen hat. Ruft `insert_vdr_epg(channelId, input)` auf und schreibt in `vdr_epg`. Schlüssel ist `(channel_id, event_id, start_time, table_id)`. Vorhandene Events werden aktualisiert.

- Steht im Titel ein Klammerzusatz am Ende, z. B. `Tatort (Folge 1234)`, wird er nach `title_episode` übernommen.
- Leere Titel werden zu `Kein Titel vorhanden`.

Header:

| Name | Pflicht | Beschreibung |
|---|---|---|
| `X-ChannelId` | ja | Kanal-ID im VDR-Format |

Body: JSON-Array der Events. Weitere Felder, die das Plugin mitschickt (z. B. `xmltv_event_id`), werden ignoriert:

```json
[
  {
    "event_id": 12345,
    "start_time": 1765101600,
    "duration": 5400,
    "table_id": 78,
    "version": 3,
    "title": "Tatort",
    "short_text": "...",
    "description": "...",
    "parental_rating": 12,
    "vps": 0,
    "aux": ""
  }
]
```

Antworten:
- `200`: gespeichert.
- `400`: `X-ChannelId` fehlt oder ist leer.
- `500`: Fehler. Die ersten 2000 Zeichen des Body werden geloggt.

### GET /extepg/dropoutdated

Der VDR meldet, dass für ein EPG-Segment eine neue Version gilt. Der Server löscht dann veraltete Events dieses Segments. Ruft `drop_outdated_segments(channelId, segmentStart, segmentEnd, tableId, vers)` auf.

Gelöscht werden die Zeilen in `vdr_epg` des Kanals, die zeitlich in das Segment fallen und für die eine der beiden Bedingungen gilt:
- Die `table_id` ist größer als die gemeldete.
- Die `table_id` ist gleich, aber die `version` weicht ab.

Das Plugin sendet diesen Aufruf erst, nachdem die zugehörigen Events per `insertvdrepg` übertragen wurden. Die neuen Events haben bereits die gemeldete Version und bleiben deshalb erhalten.

Query-Parameter, alle Pflicht:

| Name | Beschreibung |
|---|---|
| `channelid` | Kanal-ID |
| `segmentstart` | Beginn des Segments |
| `segmentend` | Ende des Segments |
| `tableid` | Table-ID des Segments |
| `version` | gültige Version des Segments |

Antworten:
- `200`: verarbeitet.
- `400`: `channelid` fehlt oder ein Zahlenwert fehlt oder ist nicht numerisch.
- `500`: Datenbankfehler.

### POST /extepg/collectedepg

Der VDR meldet alle Event-IDs, die er aktuell kennt. Das Plugin sendet diese Liste etwa alle 2 Minuten. Der Server sucht Host und Port des VDR in `vdrs`, antwortet dann mit `200` und rechnet in einem eigenen virtuellen Thread weiter:

1. `classify_event_ids_rows(input)` vergleicht die gemeldeten IDs mit `epg_merge` und bildet vier Listen, als eine Zeile je Liste und Kanal. Der Server fragt jede Liste einzeln ab, ohne Sortierung über das ganze Ergebnis und mit `work_mem = 64MB` für diese Transaktion, damit keine Temp-Dateien entstehen (`classify_event_ids` liefert dieselben Listen als je ein JSON-Objekt). Werte, die keine ganze Zahl im `int`-Bereich sind, und Kanäle, deren Wert kein Array ist, werden ignoriert:
   - `epg_new_xmltv` (Liste 1): XMLTV-Events, die dem VDR noch fehlen. Bereits beendete Sendungen werden nicht nachgeliefert.
   - `epg_unknown_xmltv` (Liste 2): IDs über `0xFFFF`, die es auf dem Server nicht mehr gibt.
   - `epg_xmltv_vdr` (Liste 3): XMLTV-IDs, zu denen es inzwischen ein VDR-Event gibt.
   - `epg_new_vdr` (Liste 4): noch nicht beendete VDR-Events, die dem VDR fehlen. Diese Liste ist normalerweise leer.
2. Der Server setzt aus den Zeilen das JSON `{"epg_new_xmltv": {...}, "epg_unknown_xmltv": {...}, "epg_xmltv_vdr": {...}, "epg_new_vdr": {...}}` zusammen und hält es nur gzip-komprimiert im Speicher; nach einem Neustart des VDR ist es oft mehrere zehn MB groß.
3. Das Ergebnis geht per `POST /triggerpost?name=epgupdate` an den VDR, mit `Content-Length` (der HTTP-Server im Plugin nimmt keine `chunked` übertragenen Anfragen an). Hat der VDR seine Meldung mit `Accept-Encoding: gzip` geschickt (neuere Plugins), geht es komprimiert mit `Content-Encoding: gzip`, sonst wird es beim Senden entpackt. Die Datenbankverbindung ist dabei schon wieder freigegeben. Sind alle vier Listen leer, wird nichts gesendet. Es wird immer nur eine Antwort gleichzeitig aufgebaut und gesendet; Meldungen weiterer VDRs warten so lange.

Query-Parameter:

| Name | Pflicht | Beschreibung |
|---|---|---|
| `vdr` | ja | Name des VDR, wie in `vdrs.name` |

Body: JSON-Objekt, Schlüssel ist die Kanal-ID, Wert ist ein Array der Event-IDs:

```json
{
  "S19.2E-1-1019-10301": [12345, 12346, 70001],
  "S19.2E-1-1019-10302": [4711]
}
```

Antworten:
- `200`: angenommen. Fehler bei der weiteren Verarbeitung erscheinen nur im Log.
- `400`: `vdr` fehlt, oder der Body ist kein JSON-Objekt.
- `404`: der VDR ist unbekannt (hat sich noch nicht per `hello` angemeldet).
- `500`: Datenbankfehler beim Nachschlagen des VDR.

Antwortet der VDR auf `epgupdate` mit `503`, weil er gerade selbst EPG verarbeitet, sendet der Server nichts erneut. Das nächste `collectedepg` berechnet die Listen ohnehin neu.

## XMLTV

### POST /extepg/insertxmltvepg

Importiert eine XMLTV-Datei. Ruft `insert_xml(src, inputtext)` auf. Der Import läuft als ein Prozeduraufruf unter `DbLock`.

Ablauf:
1. Die Prozedur markiert alle Kanäle und Events der Quelle zunächst als veraltet (`status = 0`). Kurze Sendungen (unter 90 Sekunden) der Quelle werden gelöscht und, falls noch geliefert, neu angelegt.
2. Sie legt die Kanäle aus der Datei in `xmltv_channel` an oder aktualisiert sie. Neue Kanäle erhalten `configured = true`.
3. Sie übernimmt die Sendungen nach `xmltv_epg`, aber nur für Kanäle mit `configured = true`.
4. Events der Quelle, die nicht mehr geliefert wurden, werden gelöscht, ebenso Kanäle ohne `<channel>`-Element und ohne Events. Fehlt bei einer Sendung das Ende, gilt der Beginn der nächsten Sendung auf dem Kanal.

Query-Parameter:

| Name | Pflicht | Beschreibung |
|---|---|---|
| `src` | ja | Name der Quelle, z. B. `sample1` |

Body: XMLTV-Dokument als Text.

Antworten:
- `200`: importiert.
- `400`: `src` fehlt. Antworttext `parameter src is required`.
- `500`: Fehler.

## EPG an den VDR

### GET /extepg/getepgcache

Liefert Titel, Kurztext und Beschreibung aller Einträge in `epg_merge`, die einen Titel haben. Das Plugin lädt diese Daten beim Start und immer dann, wenn der Server ihm `GET /trigger?name=epgcache` schickt.

Antwort: `200` mit einem JSON-Objekt. Der Schlüssel ist `<channel_id>.<event_id>`. Als Event-ID wird die VDR-Event-ID verwendet, fehlt sie, die XMLTV-Event-ID.

Der Server hält die Daten nur gzip-komprimiert im Speicher und entpackt sie beim Senden. Clients, die `Accept-Encoding: gzip` schicken, bekommen sie direkt komprimiert (`Content-Encoding: gzip`).

```json
{
  "S19.2E-1-1019-10301.12345": {
    "title": "Tatort",
    "short_text": "",
    "description": "..."
  }
}
```

Ohne Daten wird `{}` geliefert. Bei einem Fehler kommt `500`.

Das Ergebnis wird im Speicher zwischengespeichert und nur neu berechnet, wenn sich `epg_merge` seit der letzten Berechnung geändert hat. Ein Ergebnis, das während eines laufenden EPG-Zyklus berechnet wurde, wird ausgeliefert, aber nicht gespeichert.

### GET /extepg/getallepg

Liefert das gesamte EPG aller Kanäle aus `channel_mapping` im Textformat von VDRs `epg.data`, mit `C <channel> … c` je Kanal. Der Server liest es kanalweise über `get_epg_data_channelid()` (gleiches Ergebnis wie `get_all_epg_data()`, aber ohne den ganzen Text auf einmal).

Der Server hält das EPG nur gzip-komprimiert im Speicher und entpackt es beim Senden. Clients, die `Accept-Encoding: gzip` schicken (z. B. `curl --compressed`), bekommen es direkt komprimiert (`Content-Encoding: gzip`). Wird der Endpunkt 30 Minuten lang nicht aufgerufen, gibt der Server den Zwischenspeicher frei.

Das Ergebnis wird in `extepg.common.AllEpgCache` zwischengespeichert. Ohne `renew=true` liefert der Endpunkt den gespeicherten Stand, solange sich `epg_merge` seitdem nicht geändert hat. Sonst wird neu berechnet. Ein Ergebnis, das während eines laufenden EPG-Zyklus berechnet wurde, wird ausgeliefert, aber nicht gespeichert. Der Zwischenspeicher wird nicht vorab berechnet (das Plugin ruft den Endpunkt nicht auf), sondern beim ersten Aufruf nach einer Änderung. Parallele Aufrufe warten auf eine laufende Berechnung und nutzen deren Ergebnis.

Query-Parameter:

| Name | Pflicht | Beschreibung |
|---|---|---|
| `renew` | nein | `true` erzwingt das Neuberechnen, auch wenn sich `epg_merge` nicht geändert hat |

Antworten:
- `200`: EPG als Text, leer wenn keine Daten vorhanden sind.
- `500`: Fehler.

## Timer

Timer werden zwischen VDR und Server in mehreren Schritten abgeglichen. Den Zustand hält die Spalte `timers.status`:

| Status | Bedeutung |
|---|---|
| `V` | stimmt mit dem VDR überein |
| `A` | auf dem Server angelegt, muss im VDR hinzugefügt werden |
| `U` | auf dem Server geändert, muss im VDR geändert werden |
| `D` | auf dem Server gelöscht, muss im VDR gelöscht werden |
| `X` | nur intern während `timerupdate`: in der neuen Liste des VDR nicht mehr vorhanden |

Ablauf im Plugin, alle 20 Sekunden nach einem erfolgreichen `hello`:
1. Der VDR meldet seine Vor- und Nachlaufzeiten mit `updatemargins`.
2. Er holt mit `gettimerupdates` die ausstehenden Änderungen ab, nacheinander für `D`, `U` und `A`. Jede Gruppe führt er aus und bestätigt sie sofort mit `marktimerupdate`. Auch Einträge, die er nicht verarbeiten konnte, werden bestätigt.
3. Er meldet seine Timerliste mit `timerupdate`, wenn sie sich seit der letzten erfolgreichen Meldung geändert hat, spätestens aber alle 10 Minuten.

### POST /extepg/timerupdate

Übernimmt die vollständige Timerliste eines VDR. Ruft `update_timer(timerlist)` auf:

1. Bei `type = "upd"` werden alle Timer dieses VDR mit Status `V` zuerst auf `X` gesetzt.
2. Jeder gemeldete Timer wird eingefügt oder aktualisiert und erhält den Status `V`. Schlüssel ist `(vdr_id, channel_id, day, start, stop, weekdays)`. Bei Wiederholungstimern (`weekdays > 0`) wird `day` als `0` gespeichert. Hat der vorhandene Timer den Status `U` oder `D` (offene Änderung aus der GUI), werden nur `timer_id` und `raw_data` übernommen, Status und übrige Werte bleiben. Einträge ohne VDR oder Kanal und Timer unbekannter VDRs werden übersprungen.
3. Timer, die danach noch den Status `X` haben, gibt es im VDR nicht mehr. Sie werden in `timer_duplicate_done` als erledigt markiert und dann gelöscht.

Der VDR meldet nur seine eigenen lokalen Timer, keine Remote-Timer anderer VDRs. Nach erfolgreichem Speichern veröffentlicht der Server das Ereignis `TimerUpdate` mit dem Wert `VDR` auf dem Vert.x-Event-Bus, damit die GUI (`TimerGridView`) neu lädt.

Body: JSON-Objekt, so sendet es das Plugin. Ein JSON-Array mit diesem Objekt wird ebenfalls angenommen. Weitere Felder je Timer, die das Plugin mitschickt (`change`, `updateType`), werden ignoriert:

```json
{
  "vdr": "vdr1",
  "type": "upd",
  "data": [
    {
      "vdr": "vdr1",
      "timerId": 3,
      "flags": 1,
      "channelId": "S19.2E-1-1019-10301",
      "day": 1765062000,
      "firstDay": 0,
      "weekdays": 0,
      "eventId": 12345,
      "start": 2015,
      "stop": 2200,
      "startTime": 1765135500,
      "stopTime": 1765141200,
      "priority": 50,
      "lifetime": 99,
      "file": "Tatort",
      "pattern": "",
      "aux": "",
      "text": "<Timerzeile wie in timers.conf>"
    }
  ]
}
```

Antworten:
- `200`: übernommen.
- `500`: Fehler. Der Body wird geloggt, es wird kein Ereignis veröffentlicht.

### GET /extepg/gettimerupdates

Liefert die ausstehenden Timer-Änderungen eines Typs für einen VDR. Ruft `get_timer_update(vdr, type)` auf. Für jeden gelieferten Timer werden Zeitpunkt und Inhalt der Übergabe festgehalten (`timers.sent_at`, `timers.sent_version`, `timers.sent_data`), siehe `marktimerupdate`.

Query-Parameter:

| Name | Pflicht | Beschreibung |
|---|---|---|
| `vdr` | ja | Name des VDR |
| `type` | ja | `A`, `U` oder `D`, siehe Statustabelle oben |

Antwort: JSON-Array, ein Objekt pro Timer:

| Feld | Inhalt |
|---|---|
| `f1` | `A`/`U`: neue Timerzeile im Format von `timers.conf`. Datumsangaben sind in die Zeitzone des VDR umgerechnet (`vdrs.tz`). `D`: bisherige Timerzeile |
| `f2` | `U`: bisherige Timerzeile, damit der VDR den Timer findet. Sonst leer |
| `f3` | ID des Timers auf dem Server (`timers.id`). Wird in `marktimerupdate` zurückgemeldet |

Antworten:
- `200`: JSON-Array, oder leerer Body, wenn nichts ansteht.
- `400`: `vdr` oder `type` fehlt.
- `500`: Fehler.

### POST /extepg/marktimerupdate

Bestätigt die Timer-Änderungen, die der VDR ausgeführt hat. Ruft `mark_update_timer(vdr, timerdesc, mod)` auf:

- `del`: Die Timer werden aus `timers` gelöscht.
- `add` und `upd`: Die Timer erhalten den Status `V`.

Es werden nur Timer des meldenden VDR geändert. Wurde ein Timer in der GUI geändert, nachdem `gettimerupdates` ihn geliefert hat, gilt die Bestätigung nur für den gelieferten Stand:
- `add`/`upd`: Der Timer bleibt bzw. wird `U`. `raw_data` wird auf die gelieferte Timerzeile gesetzt, damit der VDR den Timer bei der nächsten Änderung findet. Eine inzwischen vorgemerkte Löschung (`D`) bleibt bestehen.
- `del`: Wurde der gelöschte Timer inzwischen wieder bearbeitet (Status nicht mehr `D`), wird er nicht gelöscht, sondern erhält den Status `A` und wird im VDR neu angelegt.

Danach wird wie bei `timerupdate` das Ereignis `TimerUpdate` veröffentlicht.

Header:

| Name | Pflicht | Beschreibung |
|---|---|---|
| `X-VDR` | ja | Name des VDR |
| `X-MOD` | ja | `add`, `upd` oder `del` |

Body: JSON-Array der Server-IDs (`f3` aus `gettimerupdates`), z. B. `[17, 18]`.

Antworten:
- `200`: verarbeitet.
- `400`: `X-VDR` fehlt, oder `X-MOD` ist nicht `add`, `upd` oder `del`.
- `500`: Fehler. Die ersten 2000 Zeichen des Body werden geloggt.

## Such-Timer

Diese beiden Endpunkte lesen und schreiben die Tabelle `searchtimer`. Im Repository und im Plugin gibt es noch keinen Aufrufer.

### GET /extepg/getsearchtimers

Liefert alle Such-Timer. Ruft `get_searchtimer()` auf.

Antwort: JSON-Array, ein Objekt je Such-Timer. Es enthält alle Spalten von `searchtimer` außer `filename` und `compiled`, siehe [tabellen.md](tabellen.md#searchtimer). Dazu kommt ein berechnetes Feld, außerdem hat `hits` eine besondere Bedeutung:

| Feld | Inhalt |
|---|---|
| `vdr_name` | Name des VDR zu `vdr_id` (berechnet) |
| `hits` | Spalte `hits`: Treffer in `epg_merge` beim letzten Ausführen bzw. Speichern des Such-Timers. `-1` bei einem ungültigen Suchausdruck, `0`, wenn noch nicht gezählt wurde |

Antworten:
- `200`: JSON-Array, oder leerer Body, wenn es keine Such-Timer gibt.
- `500`: Fehler.

### POST /extepg/updatesearchtimer

Legt einen Such-Timer an oder ändert ihn. Ruft `update_searchtimer(timer)` auf.

- Ist `id` größer als `0`, wird der Such-Timer mit dieser ID geändert. Der VDR wird dabei über `vdr_name` gesucht. Nur wenn es keinen VDR mit diesem Namen gibt, wird `vdr_id` übernommen. Gibt es keinen Such-Timer mit dieser ID, schlägt der Aufruf fehl (`500`).
- Sonst wird ein neuer Such-Timer angelegt. Der VDR wird dabei über `vdr_name` gesucht, `vdr_id` wird ignoriert.

Das Suchmuster in `compiled` erzeugt ein Trigger auf `searchtimer` bei jedem Schreiben neu. Hat sich das Suchmuster geändert, zählt er auch `hits` neu. `filename` lässt sich über diesen Endpunkt nicht setzen. Nach erfolgreichem Speichern veröffentlicht der Server das Ereignis `SearchTimerUpdate` mit dem Wert `VDR` auf dem Vert.x-Event-Bus, damit die GUI (`SearchTimerGridView`) neu lädt.

Body: JSON-Array mit einem Objekt, in derselben Form wie die Antwort von `getsearchtimers` (ohne `hits`). Das Beispiel enthält alle Felder, die `update_searchtimer` liest. Fehlende Felder werden als `null` übernommen, beim Ändern also auch geleert.

```json
[
  {
    "id": 0,
    "name": "Tatort",
    "vdr_id": 1,
    "vdr_name": "vdr1",

    "channel_id": ["S19.2E-1-1019-10301"],
    "channel_exclude": [],
    "channel_group": [],
    "channel_group_exclude": [],

    "title": "Tatort",
    "title_type": 1,
    "title_case": false,
    "title_exclude": null,
    "title_exclude_type": null,
    "title_exclude_case": false,

    "shorttext": null,
    "shorttext_type": null,
    "shorttext_case": false,
    "shorttext_exclude": "Wiederholung",
    "shorttext_exclude_type": 2,
    "shorttext_exclude_case": false,

    "description": null,
    "description_type": null,
    "description_case": false,
    "description_exclude": null,
    "description_exclude_type": null,
    "description_exclude_case": false,

    "search_season": null,
    "search_episode": null,
    "fsk": null,
    "no_series": false,

    "search_days": ["sun"],
    "search_time_from_from": "20:00:00",
    "search_time_from_to": "20:30:00",
    "search_time_to_from": null,
    "search_time_to_to": null,

    "check_dups_title": true,
    "check_dups_short_text": true,
    "check_dups_season": false,
    "check_dups_episode": false,

    "enabled": true,
    "active": true,
    "vps": false,
    "only_vdr": false,
    "priority": 50,
    "lifetime": 99,

    "search_category": [],
    "search_category_exclude": [],
    "search_category_all": false,
    "search_category_exclude_all": false
  }
]
```

`enabled` schaltet den Such-Timer ein oder aus (fehlt das Feld, bleibt der bisherige Wert, bei neuen Such-Timern `true`). `active` ist dagegen das Flag „aktiv“ der angelegten VDR-Timer.

Die Felder `*_type` legen die Suchart fest: `1` = exakt, `2` = enthält (`LIKE`), `3` = regulärer Ausdruck. Ist ein Suchbegriff `null` oder leer, wird das Feld nicht durchsucht.

`channel_id`, `channel_exclude`, `channel_group`, `channel_group_exclude`, `search_category` und `search_category_exclude` sind JSON-Arrays von Zeichenketten. Ein leeres Array oder `null` bedeutet: keine Einschränkung.

`search_season` und `search_episode` sind Text, entweder eine einzelne Zahl oder ein Bereich `von-bis`, z. B. `"1-3"`. Eine Seite des Bereichs darf fehlen, z. B. `"3-"` (ab 3) oder `"-3"` (bis 3).

`fsk` ist eine Altersfreigabe: Gefunden werden nur Sendungen mit `parental_rating >= fsk`. `null` bedeutet: keine Einschränkung.

`no_series` findet mit `true` nur Sendungen, bei denen weder Staffel noch Folge bekannt sind. Zusammen mit `search_season` oder `search_episode` gibt es keine Treffer. Fehlt das Feld, gilt `false`.

Die Zeitfelder haben das Format `HH:MM:SS`. `search_time_from_*` begrenzt den Beginn der Sendung, `search_time_to_*` das Ende, jeweils in der Zeitzone des VDR. Ist der Anfang des Fensters später als das Ende, z. B. `23:00:00` bis `01:00:00`, gilt das Fenster über Mitternacht.

`search_days` enthält die Wochentage als Kürzel, wie PostgreSQL sie mit `to_char(..., 'dy')` erzeugt, also `mon` bis `sun`. Ein leeres Array oder `null` bedeutet: alle Tage.

Antworten:
- `200`: gespeichert.
- `500`: Fehler, z. B. ein doppelter Name.

## Timer-Duplikate

Diese beiden Endpunkte lesen und löschen Einträge der Tabelle `timer_duplicate_done`, siehe [tabellen.md](tabellen.md#timer_duplicate_done). Dort merken sich die Such-Timer die Sendungen, für die sie schon einen Timer angelegt oder übernommen haben. Ein gelöschter Eintrag gilt nicht mehr als erledigt: Findet ein Such-Timer die Sendung wieder, legt er erneut einen Timer an. Das entspricht dem Löschen in der GUI unter „Timer-Duplikate“. Im Repository und im Plugin gibt es noch keinen Aufrufer.

### GET /extepg/gettimerduplicates

Liefert alle Einträge, die neuesten zuerst (`start_time` absteigend). Ruft `get_timer_duplicate_done()` auf.

Antwort: JSON-Array, ein Objekt je Eintrag:

| Feld | Inhalt |
|---|---|
| `id` | ID des Eintrags, für `deletetimerduplicates` |
| `vdr_name` | Name des VDR (berechnet aus `vdr_id`) |
| `channel_id` | Kanal-ID |
| `channel_name` | Kanalname aus `channel_mapping` (berechnet) |
| `start_time`, `stop_time` | Beginn und Ende der Sendung |
| `title`, `short_text`, `season`, `episode` | Daten der Sendung, mit denen die Dublettenprüfung vergleicht |
| `searchtimer_id` | Such-Timer, der den Timer angelegt oder übernommen hat |
| `done` | `true`, wenn der Timer vom VDR verschwunden ist, die Sendung also aufgenommen wurde |

```json
[
  {
    "id": 17,
    "vdr_name": "vdr1",
    "channel_id": "S19.2E-1-1019-10301",
    "channel_name": "Das Erste HD",
    "start_time": 1765101600,
    "stop_time": 1765107000,
    "title": "Tatort",
    "short_text": "Borowski und der Schatten des Mondes",
    "season": null,
    "episode": null,
    "searchtimer_id": 3,
    "done": false
  }
]
```

Antworten:
- `200`: JSON-Array, oder leerer Body, wenn es keine Einträge gibt.
- `500`: Fehler.

### POST /extepg/deletetimerduplicates

Löscht Einträge nach ID. Body: JSON-Array mit den IDs aus `gettimerduplicates`, z. B. `[17, 18]`. Unbekannte IDs werden ignoriert.

Antworten:
- `200`: Body ist die Anzahl der gelöschten Einträge als Zahl, z. B. `2`.
- `400`: Der Body ist kein JSON-Array aus ganzen Zahlen.
- `500`: Fehler.

## Aufrufe an den VDR (TriggerClient)

`TriggerClient` sendet HTTP-Anfragen an den HTTP-Server im Plugin. Host und Port stammen aus `vdrs`, so wie der VDR sie über `hello` gemeldet hat. Das Verbindungs-Timeout beträgt 5 Sekunden. Für `trigger` gilt bis zu den Antwort-Headern ebenfalls 5 Sekunden und für den ganzen Aufruf 15 Sekunden. Für `triggerpost` (`epgupdate`) gelten 120 Sekunden bis zu den Antwort-Headern und 180 Sekunden für den ganzen Aufruf, weil der VDR die Listen erst verarbeitet und dann antwortet.

| Aufruf | Auslöser | Wirkung im Plugin | Antwort des Plugins |
|---|---|---|---|
| `GET /trigger?name=epgcache` | Job `triggerEpgCache` (`VDRTrigger`) für alle VDRs, parallel | lädt `getepgcache` neu und wartet darauf bis zu 4 Sekunden | `200`, wenn der Cache in dieser Zeit ersetzt wurde; `202`, wenn das Laden im Hintergrund weiterläuft; `502`, wenn das Laden fehlschlug |
| `POST /triggerpost?name=epgupdate` | `collectedepg`, mit den vier Listen als JSON-Body | wendet die Listen auf das EPG des VDR an | `200`; `503` wenn gerade eine andere EPG-Operation läuft; `400` bei ungültigem JSON |

Logging:
- Ist der VDR nicht erreichbar, wird das nur auf `DEBUG` geloggt, weil VDRs nicht ständig laufen müssen.
- Ist der VDR bei `triggerpost` erreichbar, antwortet aber nicht rechtzeitig, wird das auf `WARN` geloggt, weil das Update dann evtl. nicht angekommen ist.
- `503` wird auf `INFO` geloggt.
- Alle anderen Antworten außer 2xx werden auf `WARN` geloggt, mit Antworttext.
