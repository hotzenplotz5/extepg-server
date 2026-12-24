-- Keine Schreibvorgänge mehr durch ON CONFLICT DO UPDATE bei unveränderten Zeilen.
--
-- INSERT ... ON CONFLICT DO UPDATE ... WHERE sperrt jede kollidierende Zeile, auch wenn die WHERE-Bedingung das
-- UPDATE verhindert. Die Sperre schreibt die Zeile (xmax), erzeugt WAL und macht die Seite schmutzig. Gemessen:
-- 10.000 unveränderte Zeilen ergaben rund 900 kB WAL, mit Vorfilterung 40 Bytes. Die Absicherungen aus V8 sparten
-- dadurch zwar die neuen Zeilenversionen, aber nicht die Schreibvorgänge.
--
-- Jetzt werden unveränderte Zeilen vorher herausgefiltert (insert_vdr_epg, insert_episodes) oder zuerst mit
-- UPDATE ... WHERE (...) IS DISTINCT FROM geändert und nur neue Zeilen eingefügt (insert_vdr_channel, update_vdr,
-- update_timer). Vor jedem INSERT wird geprüft, ob es die Zeile schon gibt: auch INSERT ... ON CONFLICT DO NOTHING
-- holt für eine vorhandene Zeile eine neue id aus der Sequenz und schreibt damit WAL (fill_categories,
-- Stargate-Korrektur in insert_episodes, update_vdr, update_timer). Außerdem schreiben get_timer_update,
-- mark_update_timer und update_timer (timer_duplicate_done) nicht mehr, wenn sich nichts ändert.

CREATE OR REPLACE procedure insert_vdr_epg(channelId text, input text) AS $$
BEGIN
    WITH src AS (
        SELECT channelId AS channel_id, event_id, start_time,
               start_time+duration as stop_time, duration, table_id, version,
               CASE WHEN title = '""' or length(title) = 0 THEN 'Kein Titel vorhanden'
                    ELSE trim((regexp_match(title, '(.*?)(\((.*)?\))?$'))[1])
                   END AS title,
               CASE WHEN title = '""' or length(title) = 0 THEN null
                    ELSE trim((regexp_match(title, '(.*?)(\((.*)?\))?$'))[3])
                   END AS title_episode,
               CASE WHEN short_text = '""' or length(short_text) = 0 THEN null
                    ELSE short_text
                   END AS short_text,
               CASE WHEN description = '""' or length(description) = 0 THEN null
                    ELSE description
                   END AS description,
               parental_rating,
               vps,
               CASE WHEN aux = '""' or length(aux) = 0 THEN null
                    ELSE aux
                   END AS aux
          FROM json_table(input, '$[*]'
            COLUMNS (
                event_id INT PATH '$.event_id',
                start_time BIGINT PATH '$.start_time',
                duration INT PATH '$.duration',
                table_id INT PATH '$.table_id',
                version INT PATH '$.version',
                title TEXT PATH '$.title',
                short_text TEXT PATH '$.short_text',
                description TEXT PATH '$.description',
                parental_rating INT PATH '$.parental_rating',
                vps BIGINT PATH '$.vps',
                aux TEXT PATH '$.aux'
            )
        )
    )
    INSERT INTO vdr_epg (channel_id, event_id, start_time, stop_time, duration, table_id, version, title, title_episode,short_text, description, parental_rating, vps, aux, status)
        SELECT s.channel_id, s.event_id, s.start_time, s.stop_time, s.duration, s.table_id, s.version, s.title,
               s.title_episode, s.short_text, s.description, s.parental_rating, s.vps, s.aux, 1
          FROM src s
         -- unveränderte Sendungen gar nicht erst anbieten: ON CONFLICT DO UPDATE sperrt (= schreibt) jede
         -- kollidierende Zeile, auch wenn die WHERE-Bedingung das UPDATE verhindert. '&amp;' wie der Trigger
         -- fix_epg_description ersetzen.
         WHERE NOT EXISTS (
                   SELECT 1 FROM vdr_epg v
                    WHERE v.channel_id = s.channel_id
                      AND v.event_id = s.event_id
                      AND v.start_time = s.start_time
                      AND v.table_id = s.table_id
                      AND (v.stop_time, v.duration, v.version, v.title, v.title_episode, v.short_text, v.description,
                           v.parental_rating, v.vps, v.aux)
                          IS NOT DISTINCT FROM
                          (s.stop_time, s.duration, s.version, replace(s.title, '&amp;', '&'), s.title_episode,
                           replace(s.short_text, '&amp;', '&'), s.description, s.parental_rating, s.vps, s.aux))
    ON CONFLICT (channel_id, event_id, start_time, table_id)
        DO UPDATE SET
            stop_time = EXCLUDED.stop_time,
            duration = EXCLUDED.duration,
            version = EXCLUDED.version,
            title = EXCLUDED.title,
            title_episode = EXCLUDED.title_episode,
            short_text = EXCLUDED.short_text,
            description = EXCLUDED.description,
            parental_rating = EXCLUDED.parental_rating,
            vps = EXCLUDED.vps,
            aux = EXCLUDED.aux,
            status = 2
        -- unveränderte Sendungen nicht neu schreiben (der VDR schickt sie z.B. nach einem Neustart erneut)
        WHERE (vdr_epg.stop_time, vdr_epg.duration, vdr_epg.version, vdr_epg.title, vdr_epg.title_episode,
               vdr_epg.short_text, vdr_epg.description, vdr_epg.parental_rating, vdr_epg.vps, vdr_epg.aux)
              IS DISTINCT FROM
              (EXCLUDED.stop_time, EXCLUDED.duration, EXCLUDED.version, EXCLUDED.title, EXCLUDED.title_episode,
               EXCLUDED.short_text, EXCLUDED.description, EXCLUDED.parental_rating, EXCLUDED.vps, EXCLUDED.aux);
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure insert_vdr_channel(input text) AS $$
DECLARE
    chan RECORD;
BEGIN
    FOR chan IN SELECT channelId, channelName, channelNumber, channelGroup, lcn, raw, vdr
        FROM json_table(input, '$[*]'
          COLUMNS (
            channelId     TEXT PATH '$.channelId',
            channelName   TEXT PATH '$.channelName',
            channelNumber INT PATH  '$.channelNumber',
            channelGroup  TEXT PATH '$.group',
            lcn           INT PATH  '$.lcn',
            raw           TEXT PATH '$.raw',
            vdr           TEXT PATH '$.vdr'
          )
        )
        ORDER BY channelId
    LOOP
        -- erstmal versuchen einen neuen Eintrag zu erstellen
        INSERT INTO channel_mapping (ext_id, channel_id, channel_number, source, merge)
                VALUES (0, chan.channelId, chan.channelNumber, 'vdr', 0)
        ON CONFLICT (ext_id, channel_id, source, merge) DO NOTHING;

        UPDATE channel_mapping
           SET channel_name = chan.channelName,
               channel_number = chan.channelNumber,
               channel_group = chan.channelGroup
        WHERE channel_id = chan.channelId
          AND (channel_name, channel_number, channel_group)
              IS DISTINCT FROM (chan.channelName, chan.channelNumber, chan.channelGroup);

        -- erst ändern, nur wenn es den Kanal noch nicht gibt einfügen (ON CONFLICT DO UPDATE würde jede
        -- vorhandene Zeile sperren und damit schreiben)
        UPDATE vdr_channels
           SET channel_number = chan.channelNumber,
               channel_name = chan.channelName,
               lcn = chan.lcn,
               raw = chan.raw,
               channel_group = chan.channelGroup,
               status = 2
         WHERE vdr = chan.vdr
           AND channel_id = chan.channelId
           AND (channel_number, channel_name, lcn, raw, channel_group)
               IS DISTINCT FROM (chan.channelNumber, chan.channelName, chan.lcn, chan.raw, chan.channelGroup);

        IF NOT FOUND THEN
            INSERT INTO vdr_channels (channel_id, channel_number,  channel_name, lcn, raw, vdr, channel_group, status)
            VALUES (chan.channelId, chan.channelNumber, chan.channelName, chan.lcn, chan.raw, chan.vdr, chan.channelGroup, 1)
            ON CONFLICT (vdr, channel_id) DO NOTHING;
        END IF;
    END LOOP;

    -- Kanäle, die ein VDR nicht mehr meldet
    DELETE FROM vdr_channels vc
     WHERE vc.vdr IN (SELECT DISTINCT vdr FROM json_table(input, '$[*]' COLUMNS (vdr TEXT PATH '$.vdr')))
       AND NOT EXISTS (SELECT 1
                         FROM json_table(input, '$[*]'
                                COLUMNS (channelId TEXT PATH '$.channelId', vdr TEXT PATH '$.vdr')) j
                        WHERE j.vdr = vc.vdr
                          AND j.channelId = vc.channel_id);
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE PROCEDURE update_vdr(n text, h text, p text, t text)  AS $$
BEGIN
    -- der VDR meldet sich alle 20 Sekunden: last_seen nur alle 5 Minuten fortschreiben. Erst ändern, nur für
    -- einen neuen VDR einfügen (ON CONFLICT DO UPDATE würde die Zeile bei jeder Meldung sperren und damit schreiben).
    UPDATE vdrs
       SET last_seen = extract(epoch from now()),
           host = h,
           port = p,
           tz   = t
     WHERE name = n
       AND ((host, port, tz) IS DISTINCT FROM (h, p, t)
            OR last_seen < extract(epoch from now()) - 300);

    -- vorher prüfen: ein INSERT ... ON CONFLICT holt auch bei vorhandenem VDR eine neue id aus der Sequenz
    IF NOT FOUND AND NOT EXISTS (SELECT 1 FROM vdrs WHERE name = n) THEN
        INSERT INTO vdrs (name, host, port, tz, last_seen)
        VALUES (n, h, p, t, extract(epoch from now()))
        ON CONFLICT (name) DO NOTHING;
    END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE PROCEDURE update_timer(timerlist text)  AS $$
DECLARE
    timer     RECORD;
    timerdesc JSONB;
    mod       TEXT;
    vdrname   TEXT;
    maxid     INTEGER;
    vid       INTEGER;
    tvid      INTEGER;
    v_day        BIGINT;
    v_start_time BIGINT;
    v_stop_time  BIGINT;
    v_pattern    TEXT;
BEGIN
    SELECT vdr, type, data
    INTO vdrname, mod, timerdesc
    FROM json_table(timerlist, '$[*]'
        COLUMNS (
            vdr   TEXT PATH '$.vdr',
            type  TEXT PATH '$.type',
            data  JSONB PATH '$.data'
        )
    );

    SELECT id INTO vid FROM vdrs WHERE name = vdrname;

    IF mod = 'upd' THEN
        -- Timer markieren, die der VDR nicht mehr meldet. Früher wurden alle auf X und danach wieder auf V
        -- gesetzt, also jeder Timer bei jedem Abgleich zweimal geschrieben.
        -- Gemeldet = gleicher Schlüssel wie beim Abgleich unten und nicht über raw_data einem
        -- ausstehenden U/D-Timer zugeordnet (diese überspringt die Schleife).
        UPDATE timers t
           SET status = 'X'
         WHERE t.vdr_id = vid
           AND t.status = 'V'
           AND NOT EXISTS (
                   SELECT 1
                     FROM json_table(timerdesc, '$[*]'
                            COLUMNS (
                               vdr        TEXT PATH '$.vdr',
                               channel_id TEXT PATH '$.channelId',
                               day        BIGINT PATH '$.day',
                               weekdays   INT PATH '$.weekdays',
                               start      INT PATH '$.start',
                               stop       INT PATH '$.stop',
                               raw        TEXT PATH '$.text'
                            )) j
                     JOIN vdrs jv ON jv.name = j.vdr
                    WHERE jv.id = vid
                      AND coalesce(j.channel_id, '') <> ''
                      AND j.channel_id = t.channel_id
                      AND CASE WHEN coalesce(j.weekdays, 0) > 0 THEN 0 ELSE j.day END = t.day
                      AND j.start = t.start
                      AND j.stop = t.stop
                      AND j.weekdays = t.weekdays
                      AND NOT EXISTS (SELECT 1 FROM timers u
                                       WHERE u.vdr_id = vid
                                         AND u.status IN ('U', 'D')
                                         AND u.raw_data = j.raw));
    END IF;

    -- Zeilen mit größerer id wurden in diesem Aufruf neu angelegt (Schlüssel im VDR geändert)
    SELECT coalesce(max(id), 0) INTO maxid FROM timers;

    FOR timer IN SELECT vdr, timer_id, update_type, flags, channel_id, day, first_day, weekdays, event_id, start, stop, start_time, stop_time,
                        priority, lifetime, pattern, file, aux, raw
                 FROM json_table(timerdesc, '$[*]'
                     COLUMNS (
                        vdr             TEXT PATH '$.vdr',
                        timer_id        INT PATH '$.timerId',
                        update_type     TEXT PATH '$.updateType',
                        flags           INT PATH '$.flags',
                        channel_id      TEXT PATH '$.channelId',
                        day             BIGINT PATH '$.day',
                        first_day       BIGINT PATH '$.firstDay',
                        weekdays        INT PATH '$.weekdays',
                        event_id        INT PATH '$.eventId',
                        start           INT PATH '$.start',
                        stop            INT PATH '$.stop',
                        start_time      BIGINT PATH '$.startTime',
                        stop_time       BIGINT PATH '$.stopTime',
                        priority        INT  PATH '$.priority',
                        lifetime        INT  PATH '$.lifetime',
                        file            TEXT PATH '$.file',
                        pattern         TEXT PATH '$.pattern',
                        aux             TEXT PATH '$.aux',
                        raw             TEXT PATH '$.text'
                    )
                )
    LOOP
        tvid := NULL;
        IF coalesce(timer.vdr, '') <> '' THEN
            SELECT id INTO tvid FROM vdrs WHERE name = timer.vdr;
        END IF;
        IF tvid IS NULL OR coalesce(timer.channel_id, '') = '' THEN
            CONTINUE;
        END IF;

        -- Ausstehende Änderung (U) oder Löschung (D) mit geändertem Schlüssel: der VDR meldet noch die alte
        -- Zeile (= raw_data). Keine zweite Zeile anlegen, nur die Timer-ID nachführen.
        PERFORM 1
           FROM timers
          WHERE vdr_id = tvid
            AND status IN ('U', 'D')
            AND raw_data = timer.raw;
        IF FOUND THEN
            -- nur schreiben, wenn sich die Timer-ID wirklich geändert hat
            UPDATE timers
               SET timer_id = timer.timer_id
             WHERE vdr_id = tvid
               AND status IN ('U', 'D')
               AND raw_data = timer.raw
               AND timer_id IS DISTINCT FROM timer.timer_id;
            CONTINUE;
        END IF;

        v_day        := CASE WHEN coalesce(timer.weekdays, 0) > 0 THEN 0 ELSE timer.day END;
        v_start_time := extract(epoch from date_trunc('minutes', to_timestamp(timer.start_time)))::bigint;
        v_stop_time  := extract(epoch from date_trunc('minutes', to_timestamp(timer.stop_time)))::bigint;
        v_pattern    := CASE WHEN length(timer.pattern) > 0 THEN timer.pattern ELSE null END;

        -- vorhandenen Timer (Schlüssel wie c_timers, NULLS NOT DISTINCT) nur bei Änderungen schreiben. Kein
        -- ON CONFLICT DO UPDATE: das sperrt (= schreibt) jede vorhandene Zeile, auch wenn sich nichts ändert.
        UPDATE timers
           SET flags = CASE WHEN status IN ('U', 'D') THEN flags ELSE timer.flags END,
               timer_id = timer.timer_id,
               event_id = CASE WHEN status IN ('U', 'D') THEN event_id ELSE timer.event_id END,
               first_day = CASE WHEN status IN ('U', 'D') THEN first_day ELSE timer.first_day END,
               weekdays = CASE WHEN status IN ('U', 'D') THEN weekdays ELSE timer.weekdays END,
               start_time = CASE WHEN status IN ('U', 'D') THEN start_time ELSE v_start_time END,
               stop_time = CASE WHEN status IN ('U', 'D') THEN stop_time ELSE v_stop_time END,
               priority = CASE WHEN status IN ('U', 'D') THEN priority ELSE timer.priority END,
               lifetime = CASE WHEN status IN ('U', 'D') THEN lifetime ELSE timer.lifetime END,
               filename = CASE WHEN status IN ('U', 'D') THEN filename ELSE timer.file END,
               pattern = CASE WHEN status IN ('U', 'D') THEN pattern ELSE v_pattern END,
               aux = CASE WHEN status IN ('U', 'D') THEN aux ELSE timer.aux END,
               raw_data = timer.raw,
               status = CASE WHEN status IN ('U', 'D') THEN status ELSE 'V' END
         WHERE vdr_id = tvid
           AND channel_id = timer.channel_id
           AND day IS NOT DISTINCT FROM v_day
           AND start IS NOT DISTINCT FROM timer.start
           AND stop IS NOT DISTINCT FROM timer.stop
           AND weekdays IS NOT DISTINCT FROM timer.weekdays
           AND CASE WHEN status IN ('U', 'D')
                    THEN (timer_id, raw_data) IS DISTINCT FROM (timer.timer_id, timer.raw)
                    ELSE status <> 'V'
                         OR (flags, timer_id, event_id, first_day, weekdays, start_time, stop_time, priority, lifetime,
                             filename, pattern, aux, raw_data)
                            IS DISTINCT FROM
                            (timer.flags, timer.timer_id, timer.event_id, timer.first_day, timer.weekdays, v_start_time,
                             v_stop_time, timer.priority, timer.lifetime, timer.file, v_pattern, timer.aux, timer.raw)
               END;

        -- neuer Timer. Vorher prüfen statt nur ON CONFLICT DO NOTHING: das INSERT holt sonst auch für vorhandene
        -- Timer eine neue id aus der Sequenz (WAL).
        IF NOT FOUND AND NOT EXISTS (SELECT 1 FROM timers
                                      WHERE vdr_id = tvid
                                        AND channel_id = timer.channel_id
                                        AND day IS NOT DISTINCT FROM v_day
                                        AND start IS NOT DISTINCT FROM timer.start
                                        AND stop IS NOT DISTINCT FROM timer.stop
                                        AND weekdays IS NOT DISTINCT FROM timer.weekdays) THEN
            INSERT INTO timers
                (vdr_id, timer_id, flags, channel_id, "day", first_day, weekdays, event_id, start, stop, start_time,
                 stop_time, priority, lifetime, filename, pattern, aux, raw_data, status)
            VALUES
                (tvid, timer.timer_id, timer.flags, timer.channel_id, v_day, timer.first_day, timer.weekdays,
                 timer.event_id, timer.start, timer.stop, v_start_time, v_stop_time, timer.priority, timer.lifetime,
                 timer.file, v_pattern, timer.aux, timer.raw, 'V')
            ON CONFLICT (vdr_id, channel_id, day, start, stop, weekdays) DO NOTHING;
        END IF;
        END LOOP;

    IF mod = 'upd' THEN
        UPDATE timers n
           SET searchtimer_id = o.searchtimer_id,
               times_fixed = true
          FROM timers o
         WHERE o.status = 'X'
           AND o.vdr_id = vid
           AND n.vdr_id = o.vdr_id
           AND n.id > maxid
           AND n.status <> 'X'
           AND n.timer_id = o.timer_id
           AND n.channel_id = o.channel_id
           AND abs(n.start_time - o.start_time) < 43200
           AND n.searchtimer_id IS NULL
           AND o.searchtimer_id IS NOT NULL;

        UPDATE timer_duplicate_done d
        SET done = true
        FROM timers t
        WHERE t.status = 'X'
          AND d.done IS DISTINCT FROM true
          AND NOT EXISTS (SELECT 1 FROM timers n
                           WHERE n.vdr_id = t.vdr_id AND n.id > maxid AND n.status <> 'X' AND n.timer_id = t.timer_id
                             AND n.channel_id = t.channel_id AND abs(n.start_time - t.start_time) < 43200)
          AND t.vdr_id = vid
          AND d.vdr_id = t.vdr_id
          AND d.channel_id = t.channel_id
          AND (d.xmltv_event_id = t.event_id
               OR (d.vdr_event_id = t.event_id AND abs(d.start_time - t.start_time) < 43200)
               OR (t.searchtimer_id IS NOT NULL AND d.searchtimer_id = t.searchtimer_id
                   AND d.start_time >= t.start_time AND d.stop_time <= t.stop_time));

        DELETE FROM timers
        WHERE status = 'X'
          AND vdr_id = vid;
    END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE PROCEDURE mark_update_timer(vdrname text, timerdesc text, mod text)  AS $$
DECLARE
    ids integer[];
    vid integer;
BEGIN
    SELECT id INTO vid FROM vdrs WHERE name = vdrname;
    ids := ARRAY(SELECT jsonb_array_elements_text(timerdesc::jsonb)::integer);

    IF mod = 'del' THEN
        WITH reset AS (
            UPDATE timers SET status = 'A', raw_data = NULL, timer_id = NULL,
                              sent_at = NULL, sent_version = NULL, sent_data = NULL
             WHERE id = ANY (ids) AND vdr_id = vid AND version <> sent_version AND status <> 'D'
            RETURNING id
        )
        DELETE FROM timers
         WHERE id = ANY (ids) AND vdr_id = vid
           AND id NOT IN (SELECT id FROM reset);
    ELSIF mod = 'upd' OR mod = 'add' THEN
        UPDATE timers
           SET status = CASE WHEN coalesce(version <> sent_version, false)
                             THEN CASE WHEN status = 'D' THEN 'D' ELSE 'U' END
                             ELSE 'V' END,
               raw_data = CASE WHEN coalesce(version <> sent_version, false)
                               THEN sent_data
                               ELSE coalesce(sent_data, raw_data) END
         WHERE id = ANY (ids) AND vdr_id = vid
           -- bereits bestätigte Timer nicht erneut schreiben
           AND (status, raw_data) IS DISTINCT FROM
               (CASE WHEN coalesce(version <> sent_version, false)
                     THEN CASE WHEN status = 'D' THEN 'D' ELSE 'U' END
                     ELSE 'V' END,
                CASE WHEN coalesce(version <> sent_version, false)
                     THEN sent_data
                     ELSE coalesce(sent_data, raw_data) END);
    END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION get_timer_update(vdr TEXT, type TEXT) RETURNS text AS $$
DECLARE
    result  TEXT;
    localTz TEXT;
BEGIN
    SELECT tz INTO localTz FROM vdrs WHERE name = vdr;

    IF type = 'D' THEN
        WITH t AS (SELECT coalesce(raw_data, sent_data, '') f1, '' f2, id f3, version v
                     FROM timers
                    WHERE vdr_id = (SELECT id FROM vdrs WHERE name = vdr)
                      AND status = 'D'),
             sent AS (UPDATE timers tm SET sent_at = clock_timestamp(), sent_data = t.f1, sent_version = t.v FROM t
                       WHERE tm.id = t.f3
                         -- schon unverändert gesendet: nicht bei jedem Abruf neu schreiben (sent_at wird nur auf
                         -- NULL geprüft)
                         AND (tm.sent_at IS NULL OR (tm.sent_data, tm.sent_version) IS DISTINCT FROM (t.f1, t.v)))
        SELECT json_agg(json_build_object('f1', f1, 'f2', f2, 'f3', f3)) FROM t
        INTO result;
    ELSE
        WITH t AS (
                SELECT coalesce(flags, 1) || ':' || coalesce(channel_id, '') || ':' ||
                        (CASE WHEN coalesce(day, 0) = 0 OR coalesce(first_day, 0) <> 0
                                  THEN weekdays_to_text(coalesce(weekdays, 0)) || (CASE WHEN coalesce(first_day, 0) > local_midnight(extract(epoch from now())::bigint, localTz) THEN '@' || ((to_timestamp(first_day) at time zone localTz)::date)::text ELSE '' END)
                              ELSE ((to_timestamp(day) at time zone localTz)::date)::text
                            END) || ':' ||
                        trim(to_char(coalesce(start, 0), '0000')) || ':' || trim(to_char(coalesce(stop, 0), '0000')) || ':' ||
                        trim(to_char(coalesce(priority, 50), '00')) || ':' || trim(to_char(coalesce(lifetime, 99), '00')) || ':' ||
                        (CASE WHEN pattern IS NOT NULL
                                  THEN '{' || pattern || '}' || coalesce(nullif(filename, ''), 'TITLE')
                              ELSE coalesce(nullif(filename, ''), 'TITLE')
                            END) || ':' || trim(coalesce(aux,'')) f1,

                        (CASE WHEN type = 'U'
                                  THEN coalesce(raw_data, '')
                              ELSE ''
                            END) f2,
                        id f3,
                        version v
                FROM timers
                WHERE vdr_id = (SELECT id FROM vdrs WHERE name = vdr)
                  AND   status = type
            ),
             sent AS (UPDATE timers tm SET sent_at = clock_timestamp(), sent_data = t.f1, sent_version = t.v FROM t
                       WHERE tm.id = t.f3
                         -- schon unverändert gesendet: nicht bei jedem Abruf neu schreiben (sent_at wird nur auf
                         -- NULL geprüft)
                         AND (tm.sent_at IS NULL OR (tm.sent_data, tm.sent_version) IS DISTINCT FROM (t.f1, t.v)))
        SELECT json_agg(json_build_object('f1', f1, 'f2', f2, 'f3', f3)) FROM t
        INTO result;
    END IF;

    return result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure insert_episodes(input text) AS $$
DECLARE
    serie  TEXT;
BEGIN
    SELECT * INTO serie FROM json_extract_path_text(input::json, 'serie');

    WITH n AS (
        SELECT DISTINCT ON (title, staffel, episode)
               title short_text, staffel season, episode, coalesce(nummer, 0) nummer,
               ermittler, ort, sender, thetvdbseason, thetvdbnumber
        FROM json_table(input, '$.episodes[*]'
            COLUMNS (
                staffel       INTEGER PATH '$.staffel',
                episode       INTEGER PATH '$.episode',
                nummer        INTEGER PATH '$.nummer',
                title         TEXT PATH '$.Title',
                ermittler     TEXT PATH '$.Ermittler',
                ort           TEXT PATH '$.Ort',
                sender        TEXT PATH '$.Sender',
                thetvdbseason INTEGER PATH '$.TheTVDBSeason',
                thetvdbnumber INTEGER PATH '$.TheTVDBNumber'
            )
        )
        WHERE title IS NOT NULL AND staffel IS NOT NULL AND episode IS NOT NULL
    ),
    d AS (
        DELETE FROM eplists e
         WHERE e.title = serie
           AND NOT EXISTS (SELECT 1 FROM n
                            WHERE n.short_text = e.short_text AND n.season = e.season AND n.episode = e.episode)
    )
    INSERT INTO eplists (title, short_text, season, episode, nummer, ermittler, ort, sender, thetvdbseason, thetvdbnumber)
        SELECT serie, short_text, season, episode, nummer, ermittler, ort, sender, thetvdbseason, thetvdbnumber
        FROM n
        -- unveränderte Episoden nicht anbieten: ON CONFLICT DO UPDATE würde sie neu schreiben, und der Trigger
        -- auf eplists würde alle Kanäle mit dieser Serie neu zusammenführen lassen
        WHERE NOT EXISTS (SELECT 1 FROM eplists e
                           WHERE e.title = serie
                             AND e.short_text = n.short_text
                             AND e.season = n.season
                             AND e.episode = n.episode
                             AND (e.nummer, e.ermittler, e.ort, e.sender, e.thetvdbseason, e.thetvdbnumber)
                                 IS NOT DISTINCT FROM
                                 (n.nummer, n.ermittler, n.ort, n.sender, n.thetvdbseason, n.thetvdbnumber))
    ON CONFLICT (title, short_text, season, episode) DO
    UPDATE SET nummer = EXCLUDED.nummer,
               ermittler = EXCLUDED.ermittler,
               ort = EXCLUDED.ort,
               sender = EXCLUDED.sender,
               thetvdbseason = EXCLUDED.thetvdbseason,
               thetvdbnumber = EXCLUDED.thetvdbnumber;

    -- known fixes: Stargate: SG1 => Stargate SG-1
    INSERT INTO eplists (title, short_text, season, episode, nummer, ermittler, ort, sender, thetvdbseason, thetvdbnumber)
        SELECT 'Stargate SG-1',
               short_text,
               season,
               episode,
               nummer,
               ermittler,
               ort,
               sender,
               thetvdbseason,
               thetvdbnumber
        FROM eplists e
        WHERE title = 'Stargate: SG1'
          -- vorher prüfen: ON CONFLICT DO NOTHING holt sonst für jede vorhandene Episode eine neue id (WAL)
          AND NOT EXISTS (SELECT 1 FROM eplists x
                           WHERE x.title = 'Stargate SG-1' AND x.short_text = e.short_text
                             AND x.season = e.season AND x.episode = e.episode)
    ON CONFLICT(title, short_text, season, episode) DO NOTHING;

END;
$$ LANGUAGE plpgsql;

-- läuft nach jedem Zusammenführen: nur neue Kategorien einfügen. ON CONFLICT DO NOTHING allein holte für jede
-- vorhandene Kategorie bei jedem Lauf eine neue id aus der Sequenz.
CREATE OR REPLACE procedure fill_categories() AS $$
BEGIN
    INSERT INTO categories (category)
        SELECT DISTINCT c.category
          FROM epg_merge, unnest(epg_merge.category) AS c(category)
         WHERE epg_merge.category IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM categories k WHERE k.category = c.category)
         ORDER BY 1
    ON CONFLICT (category) DO NOTHING;
END;
$$ LANGUAGE plpgsql;
