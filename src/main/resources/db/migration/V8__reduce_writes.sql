-- Weniger Schreibzugriffe auf die Datenbank.
--
-- 1. Das EPG wird nur noch für Kanäle neu zusammengeführt (merge), deren Eingangsdaten sich geändert haben.
--    Trigger auf vdr_epg, xmltv_epg, channel_mapping und eplists tragen die betroffenen Kanäle in
--    epg_merge_pending ein; EpgTasks holt sie dort ab. Bisher wurde alle 3 Minuten das komplette EPG aller
--    Kanäle gelöscht, neu eingefügt und anschließend mehrfach aktualisiert.
-- 2. insert_vdr_epg, insert_vdr_channel, update_timer, update_vdr und update_margins schreiben nur noch,
--    wenn sich etwas geändert hat.

CREATE TABLE IF NOT EXISTS epg_merge_pending (
    channel_id text PRIMARY KEY
);

-- Beim ersten Start nach dem Update alle Kanäle einmal zusammenführen
INSERT INTO epg_merge_pending (channel_id)
SELECT DISTINCT channel_id FROM channel_mapping
ON CONFLICT DO NOTHING;

-- Ausschalten mit set_config('extepg.skip_merge_pending', 'on', true), z.B. beim Löschen abgelaufener Sendungen
CREATE OR REPLACE FUNCTION merge_pending_skipped() RETURNS boolean AS $$
    SELECT coalesce(current_setting('extepg.skip_merge_pending', true), '') = 'on';
$$ LANGUAGE sql STABLE;

-- Alle Kanäle vormerken (beim Start, weil sich description_change usw. geändert haben können)
CREATE OR REPLACE PROCEDURE epg_merge_mark_all() AS $$
BEGIN
    INSERT INTO epg_merge_pending (channel_id)
    SELECT DISTINCT channel_id FROM channel_mapping
    ON CONFLICT DO NOTHING;
END;
$$ LANGUAGE plpgsql;

-- vdr_epg: Kanäle mit neuen, gelöschten oder inhaltlich geänderten Sendungen (version, vps und status zählen nicht)
CREATE OR REPLACE FUNCTION vdr_epg_merge_pending() RETURNS trigger AS $$
BEGIN
    IF merge_pending_skipped() THEN
        RETURN NULL;
    END IF;

    IF TG_OP = 'INSERT' THEN
        INSERT INTO epg_merge_pending (channel_id)
        SELECT DISTINCT channel_id FROM new_rows
        ON CONFLICT DO NOTHING;
    ELSIF TG_OP = 'DELETE' THEN
        INSERT INTO epg_merge_pending (channel_id)
        SELECT DISTINCT channel_id FROM old_rows
        ON CONFLICT DO NOTHING;
    ELSE
        INSERT INTO epg_merge_pending (channel_id)
        SELECT DISTINCT n.channel_id
          FROM new_rows n
          LEFT JOIN old_rows o USING (channel_id, event_id, start_time, table_id)
         WHERE o.channel_id IS NULL
            OR (o.stop_time, o.title, o.title_episode, o.short_text, o.description, o.parental_rating, o.aux)
               IS DISTINCT FROM
               (n.stop_time, n.title, n.title_episode, n.short_text, n.description, n.parental_rating, n.aux)
        ON CONFLICT DO NOTHING;
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER vdr_epg_merge_pending_ins
    AFTER INSERT ON vdr_epg REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION vdr_epg_merge_pending();
CREATE OR REPLACE TRIGGER vdr_epg_merge_pending_upd
    AFTER UPDATE ON vdr_epg REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION vdr_epg_merge_pending();
CREATE OR REPLACE TRIGGER vdr_epg_merge_pending_del
    AFTER DELETE ON vdr_epg REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION vdr_epg_merge_pending();

-- xmltv_epg: über xmltv_channel und channel_mapping auf die VDR-Kanäle. status und channel_id (Buchhaltung des
-- Imports) zählen nicht als Änderung.
CREATE OR REPLACE FUNCTION xmltv_epg_merge_pending() RETURNS trigger AS $$
BEGIN
    IF merge_pending_skipped() THEN
        RETURN NULL;
    END IF;

    IF TG_OP = 'INSERT' THEN
        INSERT INTO epg_merge_pending (channel_id)
        SELECT DISTINCT cm.channel_id
          FROM (SELECT DISTINCT xmltv_channel_id FROM new_rows) n
          JOIN xmltv_channel xc ON xc.id = n.xmltv_channel_id
          JOIN channel_mapping cm ON cm.ext_id = xc.ext_id AND cm.source = xc.source
        ON CONFLICT DO NOTHING;
    ELSIF TG_OP = 'DELETE' THEN
        INSERT INTO epg_merge_pending (channel_id)
        SELECT DISTINCT cm.channel_id
          FROM (SELECT DISTINCT xmltv_channel_id FROM old_rows) o
          JOIN xmltv_channel xc ON xc.id = o.xmltv_channel_id
          JOIN channel_mapping cm ON cm.ext_id = xc.ext_id AND cm.source = xc.source
        ON CONFLICT DO NOTHING;
    ELSE
        INSERT INTO epg_merge_pending (channel_id)
        SELECT DISTINCT cm.channel_id
          FROM (SELECT DISTINCT n.xmltv_channel_id
                  FROM new_rows n
                  JOIN old_rows o USING (id)
                 WHERE (to_jsonb(o) - 'status' - 'channel_id') IS DISTINCT FROM (to_jsonb(n) - 'status' - 'channel_id')
                UNION
                SELECT DISTINCT o.xmltv_channel_id
                  FROM new_rows n
                  JOIN old_rows o USING (id)
                 WHERE o.xmltv_channel_id IS DISTINCT FROM n.xmltv_channel_id) c
          JOIN xmltv_channel xc ON xc.id = c.xmltv_channel_id
          JOIN channel_mapping cm ON cm.ext_id = xc.ext_id AND cm.source = xc.source
        ON CONFLICT DO NOTHING;
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER xmltv_epg_merge_pending_ins
    AFTER INSERT ON xmltv_epg REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION xmltv_epg_merge_pending();
CREATE OR REPLACE TRIGGER xmltv_epg_merge_pending_upd
    AFTER UPDATE ON xmltv_epg REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION xmltv_epg_merge_pending();
CREATE OR REPLACE TRIGGER xmltv_epg_merge_pending_del
    AFTER DELETE ON xmltv_epg REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION xmltv_epg_merge_pending();

-- channel_mapping: nur Spalten, die merge verwendet (nicht last_merge, status, Name, Nummer, Format)
CREATE OR REPLACE FUNCTION channel_mapping_merge_pending() RETURNS trigger AS $$
BEGIN
    IF merge_pending_skipped() THEN
        RETURN NULL;
    END IF;

    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        INSERT INTO epg_merge_pending (channel_id) VALUES (OLD.channel_id) ON CONFLICT DO NOTHING;
    END IF;
    IF TG_OP IN ('UPDATE', 'INSERT') THEN
        INSERT INTO epg_merge_pending (channel_id) VALUES (NEW.channel_id) ON CONFLICT DO NOTHING;
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER channel_mapping_merge_pending_ins_del
    AFTER INSERT OR DELETE ON channel_mapping
    FOR EACH ROW EXECUTE FUNCTION channel_mapping_merge_pending();
CREATE OR REPLACE TRIGGER channel_mapping_merge_pending_upd
    AFTER UPDATE ON channel_mapping
    FOR EACH ROW
    WHEN ((OLD.ext_id, OLD.channel_id, OLD.source, OLD.merge, OLD.channel_group)
          IS DISTINCT FROM (NEW.ext_id, NEW.channel_id, NEW.source, NEW.merge, NEW.channel_group))
    EXECUTE FUNCTION channel_mapping_merge_pending();

-- eplists: Kanäle, in deren EPG ein betroffener Titel vorkommt (merge ergänzt Staffel/Folge über den Titel)
CREATE OR REPLACE FUNCTION eplists_merge_pending() RETURNS trigger AS $$
BEGIN
    IF merge_pending_skipped() THEN
        RETURN NULL;
    END IF;

    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        INSERT INTO epg_merge_pending (channel_id)
        SELECT DISTINCT em.channel_id
          FROM epg_merge em
         WHERE em.title IN (SELECT title FROM new_rows)
        ON CONFLICT DO NOTHING;
    END IF;
    IF TG_OP IN ('DELETE', 'UPDATE') THEN
        INSERT INTO epg_merge_pending (channel_id)
        SELECT DISTINCT em.channel_id
          FROM epg_merge em
         WHERE em.title IN (SELECT title FROM old_rows)
        ON CONFLICT DO NOTHING;
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER eplists_merge_pending_ins
    AFTER INSERT ON eplists REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION eplists_merge_pending();
CREATE OR REPLACE TRIGGER eplists_merge_pending_upd
    AFTER UPDATE ON eplists REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION eplists_merge_pending();
CREATE OR REPLACE TRIGGER eplists_merge_pending_del
    AFTER DELETE ON eplists REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION eplists_merge_pending();

-- Vorgemerkte Kanäle abholen (EpgTasks); was danach geändert wird, landet wieder in epg_merge_pending
CREATE OR REPLACE FUNCTION take_epg_merge_pending() RETURNS SETOF text AS $$
    DELETE FROM epg_merge_pending RETURNING channel_id;
$$ LANGUAGE sql;

-- Kanäle mit noch nicht ergänzten Beschreibungen (enhance_description)
CREATE OR REPLACE FUNCTION get_enhance_pending_channels() RETURNS SETOF text AS $$
    SELECT DISTINCT channel_id
      FROM epg_merge
     WHERE NOT enhanced
       AND (other_xmltv_event_id IS NOT NULL OR xmltv_event_id IS NOT NULL);
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE procedure insert_vdr_epg(channelId text, input text) AS $$
BEGIN
    /*
    UPDATE vdr_epg
       SET status = 0
     WHERE channel_id = channelId;
    */

    INSERT INTO vdr_epg (channel_id, event_id, start_time, stop_time, duration, table_id, version, title, title_episode,short_text, description, parental_rating, vps, aux, status)
        SELECT channelId, event_id, start_time,
               start_time+duration as stop_time, duration, table_id, version,
               CASE WHEN title = '""' or length(title) = 0 THEN 'Kein Titel vorhanden'
                    ELSE trim((regexp_match(title, '(.*?)(\((.*)?\))?$'))[1])
                   END,
               CASE WHEN title = '""' or length(title) = 0 THEN null
                    ELSE trim((regexp_match(title, '(.*?)(\((.*)?\))?$'))[3])
                   END,
               CASE WHEN short_text = '""' or length(short_text) = 0 THEN null
                    ELSE short_text
                   END,
               CASE WHEN description = '""' or length(description) = 0 THEN null
                    ELSE description
                   END,
               parental_rating,
               vps,
               CASE WHEN aux = '""' or length(aux) = 0 THEN null
                    ELSE aux
                   END,
               1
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

        INSERT INTO vdr_channels (channel_id, channel_number,  channel_name, lcn, raw, vdr, channel_group, status)
        VALUES (chan.channelId, chan.channelNumber, chan.channelName, chan.lcn, chan.raw, chan.vdr, chan.channelGroup, 1)
        ON CONFLICT (vdr, channel_id) DO
        UPDATE SET channel_number = EXCLUDED.channel_number,
                   channel_name = EXCLUDED.channel_name,
                   lcn = EXCLUDED.lcn,
                   raw = EXCLUDED.raw,
                   channel_group = EXCLUDED.channel_group,
                   status = 2
        WHERE (vdr_channels.channel_number, vdr_channels.channel_name, vdr_channels.lcn, vdr_channels.raw,
               vdr_channels.channel_group)
              IS DISTINCT FROM
              (EXCLUDED.channel_number, EXCLUDED.channel_name, EXCLUDED.lcn, EXCLUDED.raw, EXCLUDED.channel_group);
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

CREATE OR REPLACE procedure delete_outdated_epg() AS $$
DECLARE
    oldtime bigint;
BEGIN
    -- abgelaufene Sendungen: epg_merge wird hier direkt bereinigt, die Kanäle müssen nicht neu zusammengeführt werden
    PERFORM set_config('extepg.skip_merge_pending', 'on', true);

    SELECT extract(epoch from now() - 1 * interval '1 hours')
    INTO oldtime;

    DELETE from epg_merge
    where stop_time < oldtime;

    DELETE from epg_merge
    WHERE vdr_event_id IS NULL
     AND  xmltv_event_id IS NULL;

    DELETE from xmltv_epg xe
    where xe.stop_time < oldtime;

    DELETE from vdr_epg
    where stop_time < oldtime;

    PERFORM set_config('extepg.skip_merge_pending', 'off', true);
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE PROCEDURE update_vdr(n text, h text, p text, t text)  AS $$
BEGIN
    INSERT INTO vdrs (name, host, port, tz, last_seen)
    VALUES (n, h, p, t, extract(epoch from now()))
    ON CONFLICT (name)
        DO UPDATE
        SET last_seen = EXCLUDED.last_seen,
            host = EXCLUDED.host,
            port = EXCLUDED.port,
            tz   = EXCLUDED.tz
        -- der VDR meldet sich alle 20 Sekunden: last_seen nur alle 5 Minuten fortschreiben
        WHERE (vdrs.host, vdrs.port, vdrs.tz) IS DISTINCT FROM (EXCLUDED.host, EXCLUDED.port, EXCLUDED.tz)
           OR vdrs.last_seen < EXCLUDED.last_seen - 300;

END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE PROCEDURE update_margins(vdr TEXT, mstart INT, mstop INT) AS $$
BEGIN
    UPDATE vdrs
       SET margin_start = mstart,
           margin_stop  = mstop
    WHERE  name = vdr
      AND  (margin_start, margin_stop) IS DISTINCT FROM (mstart, mstop);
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
        -- Gemeldet = gleicher Schlüssel wie im ON CONFLICT unten und nicht über raw_data einem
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

        INSERT INTO timers
            (vdr_id,
             timer_id,
             flags,
             channel_id,
             "day",
             first_day,
             weekdays,
             event_id,
             start,
             stop,
             start_time,
             stop_time,
             priority,
             lifetime,
             filename,
             pattern,
             aux,
             raw_data,
             status
            )
        values
            (
             tvid,
             timer.timer_id,
             timer.flags,
             timer.channel_id,
             CASE WHEN coalesce(timer.weekdays, 0) > 0 THEN 0 ELSE timer.day END,
             timer.first_day,
             timer.weekdays,
             timer.event_id,
             timer.start,
             timer.stop,
             extract(epoch from date_trunc('minutes', to_timestamp(timer.start_time))),
             extract(epoch from date_trunc('minutes', to_timestamp(timer.stop_time))),
             timer.priority,
             timer.lifetime,
             timer.file,
             CASE WHEN length(timer.pattern) > 0 THEN timer.pattern ELSE null END,
             timer.aux,
             timer.raw,
             'V'
            )
        ON CONFLICT(vdr_id, channel_id, day, start, stop, weekdays) DO UPDATE
            SET
                flags = CASE WHEN timers.status IN ('U', 'D') THEN timers.flags ELSE EXCLUDED.flags END,
                timer_id = EXCLUDED.timer_id,
                event_id = CASE WHEN timers.status IN ('U', 'D') THEN timers.event_id ELSE EXCLUDED.event_id END,
                first_day = CASE WHEN timers.status IN ('U', 'D') THEN timers.first_day ELSE EXCLUDED.first_day END,
                weekdays = CASE WHEN timers.status IN ('U', 'D') THEN timers.weekdays ELSE EXCLUDED.weekdays END,
                start_time = CASE WHEN timers.status IN ('U', 'D') THEN timers.start_time ELSE EXCLUDED.start_time END,
                stop_time = CASE WHEN timers.status IN ('U', 'D') THEN timers.stop_time ELSE EXCLUDED.stop_time END,
                priority = CASE WHEN timers.status IN ('U', 'D') THEN timers.priority ELSE EXCLUDED.priority END,
                lifetime = CASE WHEN timers.status IN ('U', 'D') THEN timers.lifetime ELSE EXCLUDED.lifetime END,
                filename = CASE WHEN timers.status IN ('U', 'D') THEN timers.filename ELSE EXCLUDED.filename END,
                pattern = CASE WHEN timers.status IN ('U', 'D') THEN timers.pattern ELSE EXCLUDED.pattern END,
                aux = CASE WHEN timers.status IN ('U', 'D') THEN timers.aux ELSE EXCLUDED.aux END,
                raw_data = EXCLUDED.raw_data,
                status = CASE WHEN timers.status IN ('U', 'D') THEN timers.status ELSE 'V' END
            -- unveränderte Timer nicht neu schreiben
            WHERE CASE WHEN timers.status IN ('U', 'D')
                       THEN (timers.timer_id, timers.raw_data) IS DISTINCT FROM (EXCLUDED.timer_id, EXCLUDED.raw_data)
                       ELSE timers.status <> 'V'
                            OR (timers.flags, timers.timer_id, timers.event_id, timers.first_day, timers.weekdays,
                                timers.start_time, timers.stop_time, timers.priority, timers.lifetime, timers.filename,
                                timers.pattern, timers.aux, timers.raw_data)
                               IS DISTINCT FROM
                               (EXCLUDED.flags, EXCLUDED.timer_id, EXCLUDED.event_id, EXCLUDED.first_day,
                                EXCLUDED.weekdays, EXCLUDED.start_time, EXCLUDED.stop_time, EXCLUDED.priority,
                                EXCLUDED.lifetime, EXCLUDED.filename, EXCLUDED.pattern, EXCLUDED.aux,
                                EXCLUDED.raw_data)
                  END;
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
