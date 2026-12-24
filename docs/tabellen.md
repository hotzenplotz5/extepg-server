# Tabellenbeschreibung

*English version: [tables_en.md](tables_en.md)*

Diese Übersicht beschreibt alle Tabellen der Datenbank. Die Definitionen stehen in den Flyway-Migrationen unter `src/main/resources/db/migration`.

Eine neue, leere Datenbank wird mit `B15__baseline.sql` angelegt: Sie enthält das vollständige Schema auf dem Stand von V15 (Typen, Tabellen, Indizes, Rechte). Danach folgen die V-Skripte ab V16. Alle Funktionen, Prozeduren und Trigger stehen in `R__1_functions.sql`. Flyway führt dieses Skript nach den V-Skripten aus und erneut, sobald sich sein Inhalt ändert; Funktionen werden deshalb direkt dort geändert. Änderungen an Tabellen gehören in neue V-Skripte.

Bestehende Installationen wurden mit den einzelnen Migrationen aufgebaut und werden weiter mit ihnen aktualisiert:


- `V1__create_table.sql`: Basistabellen und zusammengesetzte Typen
- `V2__searchtimer_tables.sql`: Such-Timer
- `V5__helper_functions.sql`: Hilfstabellen für Überschneidungen und Lücken
- `V8__reduce_writes.sql`: Vormerkliste für das Zusammenführen
- `V9__merge_single_write.sql`: `epg_merge` und Hilfstabellen als `UNLOGGED`
- `V10__xml_import_writes.sql`: XMLTV-Import und interne Grabber schreiben nur noch Änderungen
- `V11__avoid_conflict_locks.sql`: VDR-EPG, Kanäle, VDRs, Timer und Episoden ohne Schreibvorgänge bei unveränderten Daten
- `V12__merge_performance.sql`: Laufzeit von `merge` (Zeilenschätzung, kein JIT)
- `V13__role_jit_off.sql`: JIT für die Rolle der Anwendung abschalten
- `V14__role_async_commit.sql`: `synchronous_commit` für die Rolle der Anwendung abschalten
- `V15__reapply_v9_to_v12.sql`: V9 bis V12 erneut anwenden (Server, auf denen ein früher Stand von V9 lief)
- `V16__stop_time_indexes.sql`: Indizes auf `stop_time` in `epg_merge`, `xmltv_epg` und `vdr_epg`, damit das Aufräumen abgelaufener Sendungen nicht jedes Mal die ganzen Tabellen liest
- `V17__change_counters.sql`: Änderungszähler (`epg_merge_change_seq`, `searchtimer_input_change_seq`, UNLOGGED). Trigger in `R__1_functions.sql` erhöhen sie bei Änderungen an `epg_merge`, an Kanälen in `channel_mapping` bzw. an `searchtimer`, `timers` und `timer_duplicate_done`; der EPG-Zyklus überspringt Fingerprint, `fill_categories` und Suchtimer, solange sie sich nicht ändern

Die Tabellen liegen im Schema aus `DB_SCHEMA` und haben kein Präfix. Zeitangaben vom Typ `bigint` (`start_time`, `stop_time`, `last_seen` usw.) sind Unix-Zeitstempel in Sekunden.

Das ER-Diagramm mit allen Spalten und Fremdschlüsseln steht in [database-er-diagram.md](database-er-diagram.md), als Bild in [database-er-diagram.svg](database-er-diagram.svg).

## Übersicht

| Tabelle | Inhalt | Geschrieben von |
|---|---|---|
| `xmltv_channel` | Kanäle aus XMLTV-Quellen | `insert_xml` |
| `xmltv_epg` | Sendungen aus XMLTV-Quellen | `insert_xml` |
| `xmltv_epg_errors` | fehlerhafte XMLTV-Einträge | derzeit nicht genutzt |
| `vdr_epg` | EPG, das die VDRs selbst empfangen | REST `insertvdrepg`, `dropoutdated` |
| `vdr_channels` | Kanalliste je VDR | REST `insertvdrchannel`, gelesen von `getchannelsconf` |
| `channel_mapping` | Zuordnung externer Kanäle zu VDR-Kanälen | Kanalmapping, REST `insertvdrchannel` |
| `eplists` | Episodenlisten | Job `Episodes` |
| `eplist_files` | zuletzt importierter Stand je Seriendatei | Job `Episodes` |
| `epg_merge` | zusammengeführtes EPG aus VDR und XMLTV | Job `merge` |
| `epg_merge_overlaps` | sich überschneidende Sendungen | `epg_merge_find_overlap()` |
| `epg_merge_gaps` | Lücken zwischen Sendungen | `epg_merge_find_gaps()` |
| `categories` | bekannte EPG-Kategorien | beim Zusammenführen |
| `epg_merge_pending` | Kanäle, die neu zusammengeführt werden müssen | Trigger auf `vdr_epg`, `xmltv_epg`, `channel_mapping`, `eplists` |
| `vdrs` | registrierte VDRs | REST `hello`, `updatemargins` |
| `timers` | Timer aller VDRs | REST `timerupdate`, GUI, Such-Timer |
| `timer_duplicate_done` | Sendungen, für die ein Such-Timer schon einen Timer angelegt hat | Such-Timer, GUI, REST `deletetimerduplicates` |
| `searchtimer` | Such-Timer | GUI, REST `updatesearchtimer` |
| `status` | Schlüssel-Wert-Speicher für den Anwendungszustand | verschiedene Jobs |
| `debug_grabber_xml` | letzte Eingabe der internen Grabber zur Fehlersuche | Job `Grabber`, nur mit `grabber.debug = enabled` |

## EPG-Quellen

### xmltv_channel

Kanäle aus XMLTV-Quellen, eine Zeile je Kanal und Quelle. Eindeutig über `(ext_id, source)`.

| Spalte | Bedeutung |
|---|---|
| `id` | Primärschlüssel |
| `ext_id` | Kanal-ID innerhalb der Quelle, z. B. `DasErste.de` |
| `source` | Name der Quelle, wie bei `insertxmltvepg?src=` |
| `display_name`, `icon`, `url` | Angaben aus der XMLTV-Datei |
| `grabber` | Art des Grabbers: `external` (Standard), `internal1`, `internal2` oder `unknown` |
| `configured` | Nur für Kanäle mit `true` werden Sendungen übernommen |
| `status` | nicht mehr gepflegt, beim Einfügen `1` (bis V9: Stand beim letzten Import) |

### xmltv_epg

Sendungen aus XMLTV-Quellen. Eindeutig über `(xmltv_channel_id, start_time)`.

Die IDs beginnen bei `0x10000`. Damit sind sie immer größer als die 16-Bit-Event-IDs des DVB-EPG, und das Plugin erkennt an der ID, ob ein Event aus XMLTV stammt.

| Spalte | Bedeutung |
|---|---|
| `id` | Primärschlüssel, zugleich die XMLTV-Event-ID |
| `xmltv_channel_id` | Kanal, Fremdschlüssel auf `xmltv_channel` |
| `channel_id` | Array der VDR-Kanal-IDs, denen die Sendung über `channel_mapping` zugeordnet ist |
| `start_time`, `stop_time`, `duration` | Zeitraum, Dauer in Sekunden |
| `title`, `title_episode`, `short_text`, `description` | Texte |
| `director` … `guest`, `actor` | Mitwirkende. `actor` hat den Typ `actor_type[]` mit Name, Rolle, Bild und URLs |
| `category`, `keyword` | Kategorien und Schlagworte |
| `language`, `orig_language`, `country`, `created_at` | weitere Angaben aus XMLTV |
| `video`, `audio` | Merkmale als Typen `video_type` (HD, 16:9, Untertitel, Wiederholung, Live …) und `audio_type` (Stereo, Dolby …) |
| `episode_num` | Episodennummer im Format der Quelle |
| `rating`, `star_rating`, `review` | Altersfreigaben, Bewertungen und Kritiken als Typ-Arrays |
| `icon`, `url`, `image` | Bilder und Links |
| `status` | nicht mehr gepflegt, beim Einfügen `1` (bis V9: Stand beim letzten Import) |

Ein Import schreibt nur Sendungen, die neu sind oder sich geändert haben, und löscht danach die nicht mehr gelieferten. Eine Sendung, deren Startzeit sich um höchstens 120 Sekunden verschiebt, behält ihre ID.

### xmltv_epg_errors

Gedacht für fehlerhafte XMLTV-Einträge. `xmltv_epg_entry` enthält den Eintrag als JSON, `time` den Zeitpunkt. Das Schreiben in `insert_xml` ist derzeit auskommentiert, die Tabelle bleibt also leer.

### vdr_epg

EPG-Events, die die VDRs selbst empfangen und mit `insertvdrepg` melden. Es gibt keinen Primärschlüssel. Eindeutig über `(channel_id, event_id, start_time, table_id)`.

| Spalte | Bedeutung |
|---|---|
| `channel_id` | VDR-Kanal-ID |
| `event_id` | DVB-Event-ID |
| `start_time`, `stop_time`, `duration` | Zeitraum |
| `table_id`, `version` | Herkunft im DVB-EIT. `dropoutdated` löscht danach veraltete Events |
| `title`, `title_episode`, `short_text`, `description` | Texte. Ein Klammerzusatz am Ende des Titels steht in `title_episode` |
| `parental_rating`, `vps`, `aux` | Altersfreigabe, VPS-Zeit, Zusatzdaten |
| `status` | `1` nach dem Schreiben |

### vdr_channels

Kanalliste je VDR, wie mit `insertvdrchannel` gemeldet. Eindeutig über `(vdr, channel_id)`. Kanäle, die ein VDR nicht mehr meldet, werden gelöscht.

| Spalte | Bedeutung |
|---|---|
| `vdr` | Name des VDR (`vdrs.name`, kein Fremdschlüssel) |
| `channel_id`, `channel_number`, `channel_name`, `channel_group` | Kanaldaten aus dem VDR |
| `lcn` | Logical Channel Number |
| `raw` | Kanalzeile wie in `channels.conf` |
| `status` | `1` = neu, `2` = aktualisiert |

### channel_mapping

Ordnet Kanäle externer Quellen einem VDR-Kanal zu. Das Format der Konfiguration entspricht dem von `vdr-epg-daemon`, siehe `configuration/channelmap.conf`. Eindeutig über `(ext_id, channel_id, source, merge)`.

| Spalte | Bedeutung |
|---|---|
| `ext_id` | Kanal-ID in der Quelle. `0` für den VDR-Kanal selbst |
| `channel_id` | VDR-Kanal-ID |
| `source` | Quelle, z. B. `vdr`, `xmltv` oder `web.magentatv.de` |
| `merge` | Reihenfolge der Quellen beim Zusammenführen, `1` = erste Quelle. `0` beim VDR-Kanal |
| `channel_number`, `channel_group`, `channel_name`, `format` | Kanaldaten |
| `last_merge` | nicht mehr gepflegt (bis V8: Zeitpunkt der letzten Zusammenführung) |
| `status` | Stand beim letzten Einlesen von `channelmap.conf`: `0` = entfällt, `1` = neu, `2` = vorhanden. `3` = über die GUI geändert (`update_channel_mapping`) |

### eplists

Episodenlisten, aus denen Staffel und Episode einer Sendung ermittelt werden. Eindeutig über `(title, short_text, season, episode)`.

| Spalte | Bedeutung |
|---|---|
| `id` | Primärschlüssel, Ziel von `epg_merge.eplist_id` (beim Löschen wird der Verweis NULL) |
| `title`, `short_text` | Serientitel und Episodentitel |
| `season`, `episode`, `nummer` | Staffel, Episode in der Staffel, laufende Nummer |
| `ermittler`, `ort`, `sender` | Zusatzangaben, z. B. bei Krimiserien |
| `thetvdbseason`, `thetvdbnumber` | Staffel und Episode bei TheTVDB |

### eplist_files

Zuletzt importierter Stand je Seriendatei von eplists.de. Der Job `Episodes` überspringt Dateien, deren Inhalt sich seit dem letzten erfolgreichen Import nicht geändert hat. Eindeutig über `serie`.

| Spalte | Bedeutung |
|---|---|
| `serie` | Name der Seriendatei ohne `.episodes`, entspricht `eplists.title` |
| `hash` | SHA-256 des Dateiinhalts beim letzten erfolgreichen Import |

## Zusammengeführtes EPG

### epg_merge

Ergebnis der Zusammenführung von VDR- und XMLTV-EPG. Aus dieser Tabelle erhalten die VDRs ihr EPG (`collectedepg`, `getepgcache`). Eindeutig über `(channel_id, start_time)`.

`merge(channel_id)` berechnet die Zeilen eines Kanals neu, fertig mit eplists-Abgleich, weiteren XMLTV-Events, erweiterter Beschreibung (`description_change`) und FSK, und schreibt nur die Unterschiede: weggefallene Zeilen werden gelöscht, geänderte geändert, neue eingefügt. Unveränderte Zeilen bleiben unangetastet.

Die Tabelle ist `UNLOGGED` (kein WAL), weil sich ihr Inhalt jederzeit aus den Quellen neu berechnen lässt. Nach einem Absturz von PostgreSQL ist sie leer; der nächste Lauf führt dann alle Kanäle neu zusammen. Dasselbe gilt für `epg_merge_overlaps`, `epg_merge_gaps` und `epg_merge_pending`.

| Spalte | Bedeutung |
|---|---|
| `channel_id`, `channel_group` | VDR-Kanal und Kanalgruppe |
| `start_time`, `stop_time` | Zeitraum |
| `vdr_event_id` | Event-ID aus `vdr_epg`, wenn vorhanden |
| `xmltv_event_id` | ID aus `xmltv_epg`, wenn vorhanden |
| `other_xmltv_event_id` | weitere passende XMLTV-Events aus anderen Quellen |
| `title`, `short_text`, `description`, `aux` | Texte aus VDR, XMLTV oder selbst erzeugt |
| `season`, `episode`, `eplist_id` | Staffel und Episode, ggf. mit Verweis auf `eplists` |
| `parental_rating`, `category` | Altersfreigabe und Kategorien |
| `status` | Bearbeitungsstand beim Zusammenführen |
| `difference` | vorgesehen für die Abweichung zwischen den Quellen, wird derzeit nicht gesetzt |
| `enhanced` | die Beschreibung wurde mit `description_change` erweitert (Zeilen mit XMLTV-Event) |

Auf `vdr_epg` und `xmltv_epg` gibt es bewusst keine Fremdschlüssel, weil ein Eintrag auch ohne VDR-Event existieren kann.

### epg_merge_overlaps

Hilfstabelle, gefüllt von `epg_merge_find_overlap()`. Listet Sendungen, die sich mit der vorherigen Sendung desselben Kanals überschneiden. Enthält die Daten beider Sendungen, die Überschneidung in Sekunden (`overlap_seconds`) und die Zeiten zusätzlich als `timestamp`.

### epg_merge_gaps

Hilfstabelle, gefüllt von `epg_merge_find_gaps()`. Listet Lücken zwischen aufeinanderfolgenden Sendungen eines Kanals, mit der Sendung davor und danach, Beginn, Ende und Dauer der Lücke (`gap_duration_seconds`).

### categories

Alle bekannten EPG-Kategorien (`category`, eindeutig). Wird beim Zusammenführen ergänzt und dient der Auswahl in den Such-Timer-Filtern.

### epg_merge_pending

Kanäle (`channel_id`, eindeutig), deren EPG neu zusammengeführt werden muss. Der Job `merge` läuft alle drei Minuten, führt aber nur diese Kanäle zusammen und leert die Liste dabei (`take_epg_merge_pending()`). Eingetragen werden Kanäle von Triggern, und zwar nur bei inhaltlichen Änderungen:

- `vdr_epg`: neue, gelöschte oder geänderte Sendungen (Zeiten, Titel, Texte, FSK, Aux; eine neue `version` allein zählt nicht)
- `xmltv_epg`: neue, gelöschte oder geänderte Sendungen der zugeordneten Quellen (`status` und `channel_id` zählen nicht)
- `channel_mapping`: Änderungen an `ext_id`, `channel_id`, `source`, `merge` oder `channel_group`
- `eplists`: Kanäle, in deren EPG ein betroffener Titel vorkommt

Das Löschen abgelaufener Sendungen (`delete_outdated_epg`) trägt nichts ein, `epg_merge` wird dabei direkt bereinigt. Beim Start der Anwendung werden alle Kanäle eingetragen (`epg_merge_mark_all()`), weil sich z.B. `description_change` geändert haben kann.

## VDRs und Timer

### vdrs

Registrierte VDRs. Eindeutig über `name`.

| Spalte | Bedeutung |
|---|---|
| `id` | Primärschlüssel, Ziel von `timers.vdr_id` und anderen |
| `name` | Name des VDR (`SVDRPHostName`) |
| `host`, `port` | Adresse des HTTP-Servers im Plugin |
| `tz` | Zeitzone des VDR |
| `last_seen` | letzter `hello`-Aufruf |
| `margin_start`, `margin_stop` | Vor- und Nachlaufzeit aus `updatemargins` |

### timers

Timer aller VDRs. Eindeutig über `(vdr_id, channel_id, day, start, stop, weekdays)`, mit `NULLS NOT DISTINCT`: Zeilen mit `NULL` in einer dieser Spalten gelten ebenfalls als gleich.

| Spalte | Bedeutung |
|---|---|
| `id` | Primärschlüssel, im Timer-Abgleich als `f3` an den VDR übergeben |
| `vdr_id` | VDR, Fremdschlüssel auf `vdrs` |
| `timer_id` | ID des Timers im VDR |
| `searchtimer_id` | Such-Timer, der den Timer angelegt oder übernommen hat. Ein vorhandener Einzeltimer ohne Such-Timer wird übernommen, wenn ein Such-Timer dieselbe Sendung findet (gleiche Event-ID, ähnliche Startzeit); dabei wird `times_fixed` gesetzt |
| `flags`, `channel_id`, `day`, `first_day`, `weekdays`, `start`, `stop`, `priority`, `lifetime`, `filename`, `pattern`, `aux` | Timerfelder wie in VDRs `timers.conf`. `start` und `stop` im Format `HHMM` in der Zeitzone des VDR. `day` ist der Tagesbeginn (00:00 Ortszeit des VDR) des Aufnahmetags. Bei Wiederholungstimern (`weekdays > 0`) ist `day` immer `0`, weil der VDR den Wert selbst zurücksetzt. Der erste Tag steht dann in `first_day` |
| `event_id` | zugehöriges Event |
| `start_time`, `stop_time` | Zeitraum als Zeitstempel, auf Minuten gekürzt |
| `raw_data` | Timerzeile, wie sie der VDR gemeldet hat |
| `status` | Abgleichstatus: `V` = wie im VDR, `A` = hinzufügen, `U` = ändern, `D` = löschen, `X` = nur intern während `timerupdate`. Details in [rest-api.md](rest-api.md#timer) |
| `version` | Änderungszähler. Ein Trigger erhöht ihn, wenn sich Timerfelder oder der Status ändern |
| `times_fixed` | Zeiten wurden in der GUI oder im VDR geändert. Sonst passt `adjust_searchtimer_timers` die Zeiten von Suchtimer-Timern an verschobene Sendungen an |
| `sent_at`, `sent_version`, `sent_data` | Zeitpunkt, Version und Inhalt der letzten Übergabe an den VDR (`gettimerupdates`). Wurde der Timer danach noch geändert (`version <> sent_version`), setzt `marktimerupdate` ihn nicht auf `V`: er bleibt `U`, und `sent_data` wird zum neuen `raw_data`. Sonst wird er `V`, und `raw_data` wird ebenfalls auf `sent_data` gesetzt. Ein bereits übergebener `A`-Timer (`sent_at` gesetzt) wird beim Löschen oder Verschieben auf einen anderen VDR nicht direkt entfernt, sondern auf `D` gesetzt |

### timer_duplicate_done

Sendungen, für die ein Such-Timer bereits einen Timer angelegt oder übernommen hat. Die Such-Timer prüfen damit auf Dubletten über Titel, Kurztext, Staffel und Episode. Lesen und Löschen auch über die REST-Endpunkte `gettimerduplicates` und `deletetimerduplicates`.

| Spalte | Bedeutung |
|---|---|
| `vdr_id`, `searchtimer_id` | VDR und Such-Timer |
| `channel_id`, `vdr_event_id`, `xmltv_event_id` | Sendung |
| `start_time`, `stop_time`, `title`, `short_text`, `season`, `episode` | Daten der Sendung |
| `done` | markiert den Eintrag als erledigt (die Aufnahme ist gelaufen, der VDR meldet den Timer nicht mehr). Gesetzt wird es in `update_timer`; derzeit nur zur Anzeige in der GUI |

Einträge werden nicht automatisch gelöscht. In der GUI lassen sie sich von Hand entfernen.

### searchtimer

Such-Timer, die automatisch Timer anlegen. Eindeutig über `name`. Gelesen und geschrieben auch über die REST-Endpunkte `getsearchtimers` und `updatesearchtimer`.

| Spalten | Bedeutung |
|---|---|
| `channel_id`, `channel_exclude`, `channel_group`, `channel_group_exclude` | Kanalfilter als JSON |
| `title*`, `shorttext*`, `description*` | Suchbegriff und Ausschlussbegriff je Feld. `*_type` legt die Suchart fest: `1` = exakt, `2` = enthält, `3` = regulärer Ausdruck, `*_case` die Groß-/Kleinschreibung |
| `search_season`, `search_episode` | Filter auf Staffel und Episode |
| `search_days` | Wochentage als JSON-Array von Kürzeln (`mon` … `sun`) |
| `search_time_from_from` … `search_time_to_to` | Zeitfenster für Beginn und Ende |
| `search_category`, `search_category_exclude` und die `*_all`-Felder | Kategorienfilter, `*_all` = alle Kategorien müssen passen |
| `check_dups_title`, `check_dups_short_text`, `check_dups_season`, `check_dups_episode` | Welche Felder bei der Dublettenprüfung verglichen werden |
| `enabled` | Such-Timer eingeschaltet (Standard `true`). Abgeschaltet legt er keine neuen Timer an und übernimmt keine; bereits angelegte Timer bleiben erhalten und werden weiter an verschobene Sendungen angepasst |
| `active` | setzt das Flag „aktiv“ der angelegten VDR-Timer. Ob der Such-Timer läuft, steuert `enabled` |
| `vps`, `only_vdr` | VPS nutzen, nur VDR-EPG durchsuchen |
| `fsk` | Filter auf die Altersfreigabe: nur Sendungen mit `parental_rating >= fsk` |
| `no_series` | Nur Sendungen ohne Staffel und Folge (`season IS NULL AND episode IS NULL`), also keine Serienfolgen |
| `priority`, `lifetime`, `filename` | Werte für die angelegten Timer |
| `vdr_id` | VDR, auf dem die Timer angelegt werden |
| `compiled` | aus den Kriterien erzeugtes Suchmuster. Ein Trigger erzeugt es bei jedem `INSERT` und `UPDATE` neu |
| `hits` | Trefferzahl beim letzten Ausführen oder Speichern, `-1` bei ungültigem Ausdruck |

## Sonstiges

### status

Schlüssel-Wert-Speicher für den Anwendungszustand. Eindeutig über `key`. Verwendete Schlüssel:

| Schlüssel | Bedeutung |
|---|---|
| `version` | Schemaversion, bei einer Neuinstallation `1` |
| `last_channel_mapping` | Stand des zuletzt eingelesenen Kanalmappings |
| `last_eplist` | `Last-Modified` des zuletzt vollständig importierten Archivs von eplists.de, in Millisekunden |
| weitere Schlüssel | gesetzt mit `update_lastgrab(name, ti)`, z. B. der letzte Abruf eines Grabbers |

### debug_grabber_xml

Letzte Eingabe der internen Grabber zur Fehlersuche, eine Zeile je Grabber. Wird nur mit `grabber.debug = enabled` in `/etc/extepg/extepg.properties` geschrieben; dann ersetzt jeder Abruf eines Kanals die vorherige Zeile. Ohne den Schalter wird die Tabelle beim Start geleert.

| Spalte | Bedeutung |
|---|---|
| `grabber` | `internal1` (web.magentatv.de) oder `internal2` (sample1) |
| `value` | zuletzt verarbeitete Eingabe als JSON-Text |

## Zusammengesetzte Typen

`V1__create_table.sql` legt diese Typen für `xmltv_epg` an: `image_type`, `url_type`, `actor_type`, `video_type`, `audio_type`, `rating_type` und `review_type`.

## Lesezugriff

Die Rolle `read_only` darf das Schema nutzen und nur `epg_merge`, `xmltv_epg` und `vdr_epg` lesen. Die Suchtimer führen ihre dynamisch erzeugte Suchabfrage mit dieser Rolle aus (`guard_dynamic_select_epg_merge`), deshalb muss der Datenbankbenutzer der Anwendung Mitglied von `read_only` sein (`GRANT read_only TO extepg`).
