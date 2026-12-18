-- Erneutes Anwenden von V9 bis V12.
--
-- V9 (und vermutlich V10) wurde in einem frühen Entwicklungsstand auf einem Server eingespielt und danach noch
-- geändert. Flyway führt eine bereits eingetragene Version nicht noch einmal aus; durch repair-at-start wird nur die
-- Prüfsumme angeglichen. Dadurch lief dort weiter der alte merge (alle Zeilen löschen und neu einfügen, last_merge
-- schreiben) statt des differenziellen merge aus V9.
--
-- Dieses Skript enthält deshalb die endgültigen Fassungen aller Objekte aus V9, V10 und V11 noch einmal. Alle
-- Anweisungen sind wiederholbar (CREATE OR REPLACE, DROP ... IF EXISTS, SET UNLOGGED auf bereits ungeloggten Tabellen
-- ist ohne Wirkung). Auf Installationen, die V9 bis V11 schon in der endgültigen Fassung haben, ändert sich nichts.
--
-- CREATE OR REPLACE setzt ROWS und SET-Klauseln zurück: die Einstellungen aus V12 stehen deshalb am Ende noch einmal.

-- ============================================================================
-- aus V9__merge_single_write.sql
-- ============================================================================

-- Zusammenführen mit einem einzigen Schreibvorgang je Zeile, abgeleitete Tabellen ohne WAL.
--
-- 1. merge berechnet jede Zeile vollständig in einer Anweisung: eplists-Abgleich (Status 3/4, Staffel/Folge, Kurztext),
--    weitere XMLTV-IDs (bisher fill_other_xmltv_id), Beschreibung (bisher enhance_description) und FSK aus XMLTV
--    (bisher update_parental_rating). Bisher wurde jede eingefügte Zeile danach noch bis zu viermal geändert.
--    Reihenfolge und Ergebnis entsprechen dem bisherigen Ablauf: description_change sieht wie bisher die Zeile
--    nach eplists-Abgleich und weiteren XMLTV-IDs, aber vor dem Ergänzen der FSK aus XMLTV.
--    Geschrieben werden nur Unterschiede zum bisherigen Stand des Kanals (DELETE/UPDATE/INSERT in einer Anweisung).
--    MERGE ... WHEN NOT MATCHED BY SOURCE würde in PostgreSQL 17 jedes Mal ganz epg_merge lesen (Hash Full Join).
-- 2. epg_merge, epg_merge_overlaps, epg_merge_gaps und epg_merge_pending sind UNLOGGED: Ihr Inhalt lässt sich
--    jederzeit neu berechnen. Nach einem Absturz von PostgreSQL sind sie leer; take_epg_merge_pending merkt dann
--    alle Kanäle neu vor.

ALTER TABLE epg_merge SET UNLOGGED;
ALTER TABLE epg_merge_overlaps SET UNLOGGED;
ALTER TABLE epg_merge_gaps SET UNLOGGED;
ALTER TABLE epg_merge_pending SET UNLOGGED;

-- bisherige Nacharbeiten nach dem Zusammenführen, jetzt Teil von merge
DROP PROCEDURE IF EXISTS fill_other_xmltv_id();
DROP PROCEDURE IF EXISTS enhance_description(text);
DROP PROCEDURE IF EXISTS update_parental_rating();
DROP FUNCTION IF EXISTS get_enhance_pending_channels();

-- Zeile, die merge gerade einfügt. description_change läuft jetzt vor dem Einfügen; Hilfsfunktionen, die die Zeile
-- über Kanal und Startzeit in epg_merge suchen (epg_merge_xmltv_details, epg_merge_xmltv_descriptions), finden sie
-- so trotzdem. Außerhalb von merge wird wie bisher epg_merge gelesen.
CREATE OR REPLACE FUNCTION epg_merge_entry(p_channel_id text, p_start_time bigint) RETURNS SETOF epg_merge AS $$
DECLARE
    v_current text := current_setting('extepg.merge_row', true);
    v_row     epg_merge;
BEGIN
    IF coalesce(v_current, '') <> '' THEN
        v_row := jsonb_populate_record(NULL::epg_merge, v_current::jsonb);
        IF v_row.channel_id = p_channel_id AND v_row.start_time = p_start_time THEN
            RETURN NEXT v_row;
            RETURN;
        END IF;
    END IF;

    RETURN QUERY SELECT m.* FROM epg_merge m WHERE m.channel_id = p_channel_id AND m.start_time = p_start_time;
END;
$$ LANGUAGE plpgsql STABLE;

CREATE OR REPLACE FUNCTION epg_merge_xmltv_details(p_channel_id text, p_start_time bigint)
RETURNS TABLE (
    director        text[],
    writer          text[],
    adapter         text[],
    producer        text[],
    composer        text[],
    editor          text[],
    presenter       text[],
    commentator     text[],
    guest           text[],
    actor           actor_type[],
    country         text,
    created_at      timestamp,
    video           video_type,
    audio           audio_type,
    star_rating     rating_type[],
    review          review_type[]
) AS $$
    SELECT d.*
      FROM epg_merge_entry(p_channel_id, p_start_time) m,
           epg_merge_xmltv_details_by_ids(m.xmltv_event_id, m.other_xmltv_event_id) d;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION epg_merge_xmltv_descriptions(p_channel_id text, p_start_time bigint)
    RETURNS TABLE (
                      source          text,
                      description     text
                  ) AS $$
BEGIN
    RETURN QUERY
        WITH merge_entry AS (
            SELECT m.channel_id, m.vdr_event_id, m.start_time, m.xmltv_event_id, m.other_xmltv_event_id
            FROM epg_merge_entry(p_channel_id, p_start_time) m
        ),
             event_ids AS (
                 SELECT me.xmltv_event_id AS id
                 FROM merge_entry me
                 WHERE me.xmltv_event_id IS NOT NULL
                 UNION
                 SELECT unnest(me.other_xmltv_event_id) AS id
                 FROM merge_entry me
                 WHERE me.other_xmltv_event_id IS NOT NULL
             ),
             xmltv_desc AS (
                 SELECT c.source AS source, e.description AS description, e.start_time AS start_time
                 FROM xmltv_epg e
                          JOIN event_ids ei ON ei.id = e.id
                          LEFT JOIN xmltv_channel c ON c.id = e.xmltv_channel_id
                 WHERE e.description IS NOT NULL
             ),
             vdr_desc AS (
                 SELECT 'VDR'::text AS source, v.description AS description, v.start_time AS start_time
                 FROM merge_entry me
                          JOIN vdr_epg v ON v.channel_id = me.channel_id
                     AND v.event_id = me.vdr_event_id
                     AND v.start_time = me.start_time
                 WHERE v.description IS NOT NULL
             )
        SELECT x.source, x.description
        FROM (
                 SELECT xd.source, xd.description, xd.start_time FROM xmltv_desc xd
                 UNION ALL
                 SELECT vd.source, vd.description, vd.start_time FROM vdr_desc vd
             ) x
        ORDER BY x.start_time;
END;
$$ LANGUAGE plpgsql;

-- description_change für die Zeile, die merge gerade einfügt. Ein Fehler in einer eigenen Fassung soll nicht das
-- Zusammenführen des ganzen Kanals verhindern: dann bleibt die Beschreibung unverändert.
CREATE OR REPLACE FUNCTION merge_description(r epg_merge) RETURNS text AS $$
DECLARE
    v_result text;
BEGIN
    PERFORM set_config('extepg.merge_row', to_jsonb(r)::text, true);
    BEGIN
        v_result := description_change(r, r, r);
    EXCEPTION WHEN others THEN
        RAISE WARNING 'description_change failed for channel %, start %: %', r.channel_id, r.start_time, SQLERRM;
        v_result := r.description;
    END;
    PERFORM set_config('extepg.merge_row', '', true);
    RETURN v_result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure merge(p_channel_id text) AS $$
DECLARE
    v_channel_group text;
BEGIN
    SELECT max(cm.channel_group)
      INTO v_channel_group
      FROM channel_mapping cm
     WHERE cm.channel_id = p_channel_id
       AND cm.channel_group IS NOT NULL;

    -- Zeilen neu berechnen und nur Unterschiede schreiben: Zeilen, deren Startzeit wegfällt, löschen, geänderte
    -- Zeilen ändern, neue einfügen. Alle Teile sehen den Stand vor der Anweisung.
    WITH base AS (
        -- eine Zeile je Startzeit: dieselbe Auswahl wie bisher über ORDER BY und ON CONFLICT DO NOTHING
        SELECT DISTINCT ON (coalesce(ve.start_time, xe.start_time))
               ve.event_id AS vdr_event_id,
               coalesce(ve.channel_id, cm.channel_id) AS channel_id,
               v_channel_group AS channel_group,
               coalesce(ve.start_time, xe.start_time) AS start_time,
               coalesce(ve.stop_time, xe.stop_time) AS stop_time,
               xe.id AS xmltv_event_id,
               coalesce(ve.title, xe.title) AS title,
               coalesce(xe.short_text, ve.short_text) AS short_text, -- erst xmltv, dann vdr
               coalesce(xe.description, ve.description) AS description,
               ve.aux AS aux,
               (regexp_match(xe.episode_num, 'S(\d+)\W?E(\d+)'))[1]::integer AS season,
               (regexp_match(xe.episode_num, 'S(\d+)\W?E(\d+)'))[2]::integer AS episode,
               nullif(ve.parental_rating, 0) AS parental_rating, -- 0 = keine Angabe beim VDR
               CASE WHEN xe.rating IS NOT NULL AND (xe.rating[1]).value NOT IN ('0', '-1')
                    THEN parse_rating((xe.rating[1]).value)
                   END AS xmltv_rating,
               xe.category AS category,
               abs(xe.start_time - coalesce(ve.start_time, xe.start_time)) AS difference
          FROM channel_mapping cm
          LEFT JOIN xmltv_channel xc on cm.ext_id = xc.ext_id AND cm.merge = 1 AND xc.source = cm.source
          LEFT JOIN xmltv_epg xe on xc.id = xe.xmltv_channel_id
          LEFT JOIN LATERAL (
                    SELECT v.* FROM vdr_epg v
                     WHERE xe.id IS NULL
                       AND cm.source = 'vdr'
                       AND v.channel_id = cm.channel_id
                    UNION ALL
                    SELECT v.* FROM vdr_epg v
                     WHERE xe.id IS NOT NULL
                       AND v.channel_id = cm.channel_id
                       AND v.start_time BETWEEN xe.start_time - 899 AND xe.start_time + 899
                       AND (xe.stop_time IS NULL OR abs(xe.stop_time - v.stop_time) < 900)
                       AND public.similarity(coalesce(xe.title, v.title), v.title) > 0.8
                ) ve ON true
         WHERE cm.channel_id = p_channel_id
           AND coalesce(ve.start_time, xe.start_time) is not null
         ORDER BY coalesce(ve.start_time, xe.start_time), ve.event_id, abs(xe.start_time - ve.start_time) NULLS LAST, xe.id
    ),
    eplist AS (
        -- Status 3: Staffel/Folge aus XMLTV passen zu eplists; Status 4: passen nicht, Werte aus eplists
        SELECT b.*,
               CASE WHEN ex.id IS NOT NULL THEN 3 WHEN an.id IS NOT NULL THEN 4 ELSE 1 END AS status,
               coalesce(ex.id, an.id) AS eplist_id,
               CASE WHEN an.id IS NOT NULL THEN an.season ELSE b.season END AS new_season,
               CASE WHEN an.id IS NOT NULL THEN an.episode ELSE b.episode END AS new_episode
          FROM base b
          LEFT JOIN LATERAL (
                    SELECT e.id FROM eplists e
                     WHERE b.xmltv_event_id IS NOT NULL
                       AND e.title = b.title
                       AND e.short_text = b.short_text
                       AND e.season = coalesce(b.season, -1)
                       AND e.episode = coalesce(b.episode, -1)
                     ORDER BY e.id
                     LIMIT 1) ex ON true
          LEFT JOIN LATERAL (
                    SELECT e.id, e.season, e.episode FROM eplists e
                     WHERE ex.id IS NULL
                       AND b.xmltv_event_id IS NOT NULL
                       AND e.title = b.title
                       AND e.short_text = b.short_text
                     ORDER BY e.id
                     LIMIT 1) an ON true
    ),
    shorttext AS (
        -- Kurztext aus eplists, wenn er mit dem EPG-Kurztext und einem Komma beginnt (kleinste ID gewinnt)
        SELECT e1.vdr_event_id, e1.channel_id, e1.channel_group, e1.start_time, e1.stop_time, e1.xmltv_event_id,
               e1.title, coalesce(fx.short_text, e1.short_text) AS short_text, e1.description, e1.aux,
               e1.new_season AS season, e1.new_episode AS episode, coalesce(e1.eplist_id, fx.id) AS eplist_id,
               e1.parental_rating, e1.xmltv_rating, e1.category, e1.status, e1.difference
          FROM eplist e1
          LEFT JOIN LATERAL (
                    SELECT e.id, e.short_text FROM eplists e
                     WHERE e1.eplist_id IS NULL
                       AND e1.xmltv_event_id IS NOT NULL
                       AND e1.new_season IS NOT NULL
                       AND e1.new_episode IS NOT NULL
                       AND e.season = e1.new_season
                       AND e.episode = e1.new_episode
                       AND e.title = e1.title
                       AND e.short_text LIKE e1.short_text || ',%'
                     ORDER BY e.id
                     LIMIT 1) fx ON true
    ),
    other AS (
        -- weitere XMLTV-Sendungen (Zuordnungen mit merge > 1) mit gleichem Titel und ähnlicher Startzeit
        SELECT s.*,
               CASE WHEN s.xmltv_event_id IS NOT NULL THEN
                   (SELECT array_agg(xe2.id ORDER BY cm2.merge, xe2.id)
                      FROM channel_mapping cm2
                      JOIN xmltv_channel xc2 ON xc2.source = cm2.source AND xc2.ext_id = cm2.ext_id
                      JOIN xmltv_epg xe2 ON xe2.xmltv_channel_id = xc2.id
                     WHERE cm2.channel_id = p_channel_id
                       AND cm2.merge > 1
                       AND xe2.start_time BETWEEN s.start_time - 599 AND s.start_time + 599
                       AND xe2.title = s.title)
               END AS other_xmltv_event_id
          FROM shorttext s
    ),
    final AS (
        SELECT o.*,
               (o.other_xmltv_event_id IS NOT NULL OR o.xmltv_event_id IS NOT NULL) AS enhance
          FROM other o
    ),
    src AS (
        SELECT f.vdr_event_id, f.channel_id, f.channel_group, f.start_time, f.stop_time, f.xmltv_event_id,
               f.other_xmltv_event_id, f.title, f.short_text,
               CASE WHEN f.enhance
                    THEN merge_description(jsonb_populate_record(NULL::epg_merge,
                                                                  to_jsonb(f) || jsonb_build_object('enhanced', false)))
                    ELSE f.description
                   END AS description,
               f.aux, f.season, f.episode, f.eplist_id,
               coalesce(f.parental_rating, f.xmltv_rating) AS parental_rating,
               f.category, f.status, f.difference, f.enhance AS enhanced
          FROM final f
    ),
    del AS (
        DELETE FROM epg_merge t
         WHERE t.channel_id = p_channel_id
           AND NOT EXISTS (SELECT 1 FROM src s WHERE s.start_time = t.start_time)
    ),
    upd AS (
        UPDATE epg_merge t
           SET vdr_event_id = s.vdr_event_id,
               channel_group = s.channel_group,
               stop_time = s.stop_time,
               xmltv_event_id = s.xmltv_event_id,
               other_xmltv_event_id = s.other_xmltv_event_id,
               title = s.title,
               short_text = s.short_text,
               description = s.description,
               aux = s.aux,
               season = s.season,
               episode = s.episode,
               eplist_id = s.eplist_id,
               parental_rating = s.parental_rating,
               category = s.category,
               status = s.status,
               difference = s.difference,
               enhanced = s.enhanced
          FROM src s
         WHERE t.channel_id = p_channel_id
           AND t.start_time = s.start_time
           AND (t.vdr_event_id, t.channel_group, t.stop_time, t.xmltv_event_id, t.other_xmltv_event_id, t.title, t.short_text,
                t.description, t.aux, t.season, t.episode, t.eplist_id, t.parental_rating, t.category, t.status, t.difference, t.enhanced)
               IS DISTINCT FROM
               (s.vdr_event_id, s.channel_group, s.stop_time, s.xmltv_event_id, s.other_xmltv_event_id, s.title, s.short_text,
                s.description, s.aux, s.season, s.episode, s.eplist_id, s.parental_rating, s.category, s.status, s.difference, s.enhanced)
    )
    INSERT INTO epg_merge(vdr_event_id, channel_id, channel_group, start_time, stop_time, xmltv_event_id, other_xmltv_event_id,
                          title, short_text, description, aux, season, episode, eplist_id, parental_rating, category, status, difference, enhanced)
    SELECT s.vdr_event_id, s.channel_id, s.channel_group, s.start_time, s.stop_time, s.xmltv_event_id, s.other_xmltv_event_id,
           s.title, s.short_text, s.description, s.aux, s.season, s.episode, s.eplist_id, s.parental_rating, s.category, s.status, s.difference, s.enhanced
      FROM src s
     WHERE NOT EXISTS (SELECT 1 FROM epg_merge t WHERE t.channel_id = p_channel_id AND t.start_time = s.start_time)
    ON CONFLICT ON CONSTRAINT c_epg_merge DO NOTHING;

    -- channel_mapping.last_merge wird nicht mehr gesetzt: nirgends gelesen, aber bei jedem Lauf geschrieben
END;
$$ LANGUAGE plpgsql;

-- Vorgemerkte Kanäle abholen. Ist epg_merge leer, obwohl EPG vorhanden ist (UNLOGGED-Tabelle nach einem
-- Absturz von PostgreSQL), werden vorher alle Kanäle vorgemerkt.
CREATE OR REPLACE FUNCTION take_epg_merge_pending() RETURNS SETOF text AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM epg_merge)
       AND (EXISTS (SELECT 1 FROM vdr_epg) OR EXISTS (SELECT 1 FROM xmltv_epg)) THEN
        CALL epg_merge_mark_all();
    END IF;

    RETURN QUERY DELETE FROM epg_merge_pending RETURNING channel_id;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- aus V10__xml_import_writes.sql
-- ============================================================================

-- XMLTV-Import und interne Grabber: nur noch Änderungen schreiben.
--
-- Bisher schrieb jeder Import jede Sendung der Quelle (bzw. des Kanals) zwei- bis dreimal, auch unverändert:
-- alle auf status = 0 setzen, jede einzeln wieder mit allen Feldern und status = 2 überschreiben, kurze Sendungen
-- löschen und neu einfügen, fehlende Stoppzeiten erst auf NULL und dann neu setzen. Über die Trigger aus V8 wurden
-- dadurch betroffene Kanäle auch ohne Änderung neu zusammengeführt. Kanäle wurden ebenso jedes Mal geschrieben,
-- nicht zugeordnete XMLTV-Kanäle sogar gelöscht und neu eingefügt.
--
-- Jetzt merkt sich ein Import die gesehenen Sendungen in einer temporären Tabelle (xmltv_seen), schreibt nur
-- Abweichungen (xmltv_epg_store) und löscht danach, was nicht mehr geliefert wurde. Die Spalten status in
-- xmltv_epg und xmltv_channel werden nicht mehr gepflegt (nur beim Einfügen 1).
--
-- Außerdem: Beim Aktualisieren einer Sendung der internen Grabber ging bisher title_episode verloren (der Titel
-- wurde ein zweites Mal zerlegt). debug_grabber_xml schreibt jetzt die Anwendung, nur mit grabber.debug = enabled.

-- Gesehene Sendungen des laufenden Imports (statt alle Zeilen vorab mit status = 0 zu markieren). Die temporäre
-- Tabelle wird je Datenbankverbindung nur einmal angelegt und beim Commit geleert.
CREATE OR REPLACE PROCEDURE xmltv_seen_init() AS $$
BEGIN
    IF to_regclass('pg_temp.xmltv_seen') IS NULL THEN
        CREATE TEMP TABLE xmltv_seen (
            id      integer PRIMARY KEY,
            open    boolean NOT NULL      -- Stoppzeit fehlte in der Eingabe
        ) ON COMMIT DELETE ROWS;
    ELSE
        DELETE FROM pg_temp.xmltv_seen;
    END IF;
END;
$$ LANGUAGE plpgsql;

-- Eine Sendung speichern: vorhandene Zeile mit gleicher oder um höchstens 120 s verschobener Startzeit übernehmen
-- (behält ihre id: Event-ID für den VDR, timers.event_id, Duplikatprüfung), sonst neu einfügen. Geschrieben wird
-- nur, wenn sich etwas geändert hat. p_keep_stop: fehlt die Stoppzeit, bleibt die gespeicherte erhalten; der
-- Aufrufer berechnet sie danach aus der folgenden Sendung neu (insert_xml).
CREATE OR REPLACE FUNCTION xmltv_epg_store(e xmltv_epg, p_keep_stop boolean) RETURNS integer AS $$
DECLARE
    v_id              integer;
    v_old_stop        bigint;
    -- '&amp;' wie der Trigger fix_epg_description ersetzen, sonst wäre die Zeile bei jedem Vergleich verschieden
    v_title           text := replace(trim((regexp_match(e.title, '(.*?)(\((.*)?\))?$'))[1]), '&amp;', '&');
    v_title_episode   text := trim((regexp_match(e.title, '(.*?)(\((.*)?\))?$'))[3]);
    v_short_text      text := replace(e.short_text, '&amp;', '&');
    v_stop_time       bigint;
    v_duration        integer;
BEGIN
    SELECT xe.id, xe.stop_time
      INTO v_id, v_old_stop
      FROM xmltv_epg xe
     WHERE xe.xmltv_channel_id = e.xmltv_channel_id
       AND xe.start_time BETWEEN e.start_time - 120 AND e.start_time + 120
       AND (xe.start_time = e.start_time OR NOT EXISTS (SELECT 1 FROM pg_temp.xmltv_seen s WHERE s.id = xe.id))
     ORDER BY abs(xe.start_time - e.start_time), xe.id
     LIMIT 1;

    v_stop_time := CASE WHEN e.stop_time IS NULL AND p_keep_stop AND v_id IS NOT NULL THEN v_old_stop ELSE e.stop_time END;
    v_duration  := v_stop_time - e.start_time;

    IF v_id IS NULL THEN
        INSERT INTO xmltv_epg (xmltv_channel_id, channel_id,
                               start_time, stop_time, duration, title, title_episode, short_text,
                               created_at, language, orig_language, country, icon, image,
                               description, director, writer, adapter, producer, composer,
                               presenter, commentator, guest, editor, actor, category,
                               keyword, url, video, audio, episode_num, rating,
                               star_rating, review,
                               status)
        VALUES (e.xmltv_channel_id,
                (SELECT array_agg(DISTINCT cm.channel_id ORDER BY cm.channel_id)
                   FROM xmltv_channel xc
                   JOIN channel_mapping cm ON cm.ext_id = xc.ext_id AND cm.source = xc.source
                  WHERE xc.id = e.xmltv_channel_id),
                e.start_time, v_stop_time, v_duration, v_title, v_title_episode, v_short_text,
                e.created_at, e.language, e.orig_language, e.country, e.icon, e.image,
                e.description, e.director, e.writer, e.adapter, e.producer, e.composer,
                e.presenter, e.commentator, e.guest, e.editor, e.actor, e.category,
                e.keyword, e.url, e.video, e.audio, e.episode_num, e.rating,
                e.star_rating, e.review,
                1)
        RETURNING id INTO v_id;
    ELSE
        UPDATE xmltv_epg
           SET start_time = e.start_time,
               stop_time = v_stop_time,
               duration = v_duration,
               title = v_title,
               title_episode = v_title_episode,
               short_text = v_short_text,
               created_at = e.created_at,
               language = e.language,
               orig_language = e.orig_language,
               country = e.country,
               icon = e.icon,
               image = e.image,
               description = e.description,
               director = e.director,
               writer = e.writer,
               adapter = e.adapter,
               producer = e.producer,
               composer = e.composer,
               presenter = e.presenter,
               commentator = e.commentator,
               guest = e.guest,
               editor = e.editor,
               actor = e.actor,
               category = e.category,
               keyword = e.keyword,
               url = e.url,
               video = e.video,
               audio = e.audio,
               episode_num = e.episode_num,
               rating = e.rating,
               star_rating = e.star_rating,
               review = e.review
         WHERE id = v_id
           AND (start_time, stop_time, duration, title, title_episode, short_text,
                created_at, language, orig_language, country, icon, image,
                description, director, writer, adapter, producer, composer,
                presenter, commentator, guest, editor, actor, category,
                keyword, url, video, audio, episode_num, rating,
                star_rating, review)
               IS DISTINCT FROM
               (e.start_time, v_stop_time, v_duration, v_title, v_title_episode, v_short_text,
                e.created_at, e.language, e.orig_language, e.country, e.icon, e.image,
                e.description, e.director, e.writer, e.adapter, e.producer, e.composer,
                e.presenter, e.commentator, e.guest, e.editor, e.actor, e.category,
                e.keyword, e.url, e.video, e.audio, e.episode_num, e.rating,
                e.star_rating, e.review);
    END IF;

    INSERT INTO pg_temp.xmltv_seen (id, open) VALUES (v_id, e.stop_time IS NULL)
    ON CONFLICT (id) DO UPDATE SET open = EXCLUDED.open;   -- temporäre Tabelle: kein WAL

    RETURN v_id;
END;
$$ LANGUAGE plpgsql;

-- liefert alle Kanäle der XMLTV-Datei (configured: in channel_mapping zugeordnet) und speichert sie, nur bei Änderungen.
-- Bisher wurden nicht zugeordnete Kanäle bei jedem Import gelöscht und neu eingefügt.
CREATE or REPLACE function extractChannelFromXml(src text, doc xml)
    RETURNS setof xmltv_channel as $$
DECLARE
    channel xml;
    looper xml;
    result xmltv_channel%rowtype;
BEGIN
    FOREACH channel IN ARRAY xpath('/tv/channel', doc) LOOP
            -- xml_tv_id
            result.ext_id := xml_unescape((xpath('/channel/@id', channel::xml))[1]::text);
            result.source := src;

            -- displayname
            result.display_name := null;
            FOREACH looper IN ARRAY xpath('/channel/display-name', channel) LOOP
                IF result.display_name IS NULL THEN
                    result.display_name := xml_unescape((xpath('/display-name/text()', looper::xml))[1]::text);
                END IF;
            END LOOP;

            -- icon
            result.icon := regexp_replace(xml_unescape((xpath('/channel/icon/@src', channel))[1]::text), '512px', '500px');

            -- url
            result.url := null;
            FOREACH looper IN ARRAY xpath('/channel/url', channel) LOOP
                IF result.url IS NULL THEN
                    result.url := xml_unescape((xpath('/url/text()', looper::xml))[1]::text);
                END IF;
            END LOOP;

            -- ist ext_id in channel_mapping zugeordnet?
            result.configured := EXISTS (SELECT 1 FROM channel_mapping cm
                                          WHERE cm.ext_id = result.ext_id AND cm.source = src);

            -- erst ändern, nur neue Kanäle einfügen: ON CONFLICT DO UPDATE würde jede vorhandene Zeile sperren
            -- und damit schreiben, auch wenn sich nichts ändert
            UPDATE xmltv_channel
               SET configured = result.configured,
                   display_name = result.display_name,
                   icon = result.icon,
                   url = result.url
             WHERE ext_id = result.ext_id
               AND source = src
               AND (configured, display_name, icon, url)
                   IS DISTINCT FROM (result.configured, result.display_name, result.icon, result.url);

            -- vorher prüfen: ein INSERT ... ON CONFLICT holt auch bei vorhandenem Kanal eine neue id aus der Sequenz
            IF NOT FOUND AND NOT EXISTS (SELECT 1 FROM xmltv_channel WHERE ext_id = result.ext_id AND source = src) THEN
                INSERT INTO xmltv_channel (ext_id, source, display_name, icon, url, status, configured) values
                    (result.ext_id, src, result.display_name, result.icon, result.url, 1, result.configured)
                ON CONFLICT (ext_id, source) DO NOTHING;
            END IF;

            RETURN NEXT result;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure insert_xml(src text, inputtext text) AS $$
DECLARE
    chan       xmltv_channel%ROWTYPE;
    prog       xmltv_epg%ROWTYPE;
    conf       boolean;
    input      XML;
    v_channels text[] := '{}';
BEGIN
    input := xmlparse(CONTENT inputtext);

    CALL xmltv_seen_init();

    FOR chan IN SELECT * FROM extractChannelFromXml(src, input)
    LOOP
        v_channels := v_channels || chan.ext_id;
    END LOOP;

    FOR prog in SELECT * FROM extractProgramFromXml(src,input)
    LOOP
        -- check at first if the channel is configured
        SELECT configured INTO conf
          FROM xmltv_channel
         WHERE id = prog.xmltv_channel_id;

        IF NOT conf THEN
            -- ignore this entry
            CONTINUE;
        END IF;

        BEGIN
            PERFORM xmltv_epg_store(prog, true);
        EXCEPTION WHEN unique_violation THEN
            RAISE WARNING 'insert_xml: event of channel % at % skipped: %', prog.xmltv_channel_id, prog.start_time, SQLERRM;
        END;
    END LOOP;

    -- Sendungen, die nicht mehr geliefert werden
    DELETE FROM xmltv_epg e
     WHERE e.xmltv_channel_id IN (SELECT id FROM xmltv_channel WHERE source = src)
       AND NOT EXISTS (SELECT 1 FROM pg_temp.xmltv_seen s WHERE s.id = e.id);

    -- Kanäle, die nicht mehr in der Datei stehen und kein EPG mehr haben
    DELETE FROM xmltv_channel xc
     WHERE xc.source = src
       AND NOT (xc.ext_id = ANY (v_channels))
       AND NOT EXISTS (SELECT 1 FROM xmltv_epg xe WHERE xe.xmltv_channel_id = xc.id);

    -- fehlende Stoppzeit: Beginn der folgenden Sendung
    UPDATE xmltv_epg e
       SET stop_time = n.next_start,
           duration = n.next_start - e.start_time
      FROM (SELECT xe.id,
                   lead(xe.start_time) OVER (PARTITION BY xe.xmltv_channel_id ORDER BY xe.start_time) next_start
              FROM xmltv_epg xe
              JOIN xmltv_channel xc ON xc.id = xe.xmltv_channel_id
             WHERE xc.source = src) n
      JOIN pg_temp.xmltv_seen s ON s.id = n.id AND s.open
     WHERE e.id = n.id
       AND e.stop_time IS DISTINCT FROM n.next_start;

    -- channel_id nach Änderungen im Kanalmapping nachziehen (schreibt nur Abweichungen)
    CALL update_xmltv_epg_channel_ids(src, null);
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure insert_epg_internalgrabber1(sid text, input jsonb) AS $$
DECLARE
    epg        xmltv_epg%ROWTYPE;
    epgrecord  RECORD;
BEGIN
    -- Ohne Daten nichts tun, sonst würde das gesamte EPG des Kanals gelöscht
    IF COALESCE(CASE WHEN jsonb_typeof(input->'playbilllist') = 'array' THEN jsonb_array_length(input->'playbilllist') END, 0) = 0 THEN
        RAISE WARNING 'insert_epg_internalgrabber1: no EPG data for %, existing data kept', sid;
        RETURN;
    END IF;

    CALL xmltv_seen_init();

    FOR epgrecord IN
                SELECT audioAttribute, casting, channelid, country, endtime, episodeInformation,
                       externalContentCode, genres, id, introduce, lifetimeId, name, pictures,
                       producedate, ratingForeignsn, ratingid, seasonNum,
                       seriesID, starttime, subName, subNum, type, videoAttribute
                FROM json_table(input, '$.playbilllist[*]'
                COLUMNS
                    (
                        audioAttribute      TEXT        PATH '$.audioAttribute',
                        casting             JSONB       PATH '$.cast',
                        channelid           TEXT        PATH '$.channelid',
                        country             TEXT        PATH '$.country',
                        endtime             TEXT        PATH '$.endtime',
                        episodeInformation  TEXT        PATH '$.episodeInformation',
                        externalContentCode TEXT        PATH '$.externalContentCode',
                        genres              TEXT        PATH '$.genres',
                        id                  TEXT        PATH '$.id',
                        introduce           TEXT        PATH '$.introduce',
                        lifetimeId          TEXT        PATH '$.lifetimeId',
                        name                TEXT        PATH '$.name',
                        pictures            JSONB       PATH '$.pictures',
                        producedate         TEXT        PATH '$.producedate',
                        ratingForeignsn     TEXT        PATH '$.ratingForeignsn',
                        ratingid            TEXT        PATH '$.ratingid',
                        seasonNum           TEXT        PATH '$.seasonNum',
                        seriesID            TEXT        PATH '$.seriesID',
                        starttime           TEXT        PATH '$.starttime',
                        subName             TEXT        PATH '$.subName',
                        subNum              TEXT        PATH '$.subNum',
                        type                TEXT        PATH '$.type',
                        videoAttribute      TEXT        PATH '$.videoAttribute'
                    )
                )
    LOOP
        IF epgrecord.name = '-' THEN
            CONTINUE;
        END IF;

        SELECT id
          INTO epg.xmltv_channel_id
          FROM xmltv_channel
          WHERE source = const_internalGrabber1()
            AND ext_id = epgrecord.channelid;

        IF epg.xmltv_channel_id IS NULL THEN
            -- channel not found
            CONTINUE;
        END IF;

        epg.start_time := extract(epoch from (replace(epgrecord.starttime, ' UTC', '')::timestamp AT TIME ZONE 'Europe/Berlin'));
        epg.stop_time := extract(epoch from (replace(epgrecord.endtime, ' UTC', '')::timestamp AT TIME ZONE 'Europe/Berlin'));
        epg.duration := epg.stop_time - epg.start_time;
        epg.title := epgrecord.name;
        epg.short_text := epgrecord.subName;
        epg.created_at := epgrecord.produceDate::timestamp;
        epg.country := epgrecord.country;
        epg.description := epgrecord.introduce;
        epg.category := nullif(STRING_TO_ARRAY(epgrecord.genres, ','), '{}');

        IF coalesce(parse_rating(epgrecord.ratingid), 0) > 0 THEN
            epg.rating := ARRAY[('default', epgrecord.ratingid, NULL)::rating_type];
        ELSE
            epg.rating := NULL;
        END IF;

        IF epgrecord.seasonNum IS NOT NULL AND epgrecord.subNum IS NOT NULL THEN
            epg.episode_num := 'S' || coalesce(epgrecord.seasonNum, '')  || 'E'|| coalesce(epgrecord.subNum, '');
        ELSE
            epg.episode_num := null;
        END IF;

        epg.director := STRING_TO_ARRAY(epgrecord.casting->>'director', ',');
        epg.adapter := STRING_TO_ARRAY(epgrecord.casting->>'adapter', ',');
        epg.producer := STRING_TO_ARRAY(epgrecord.casting->>'producer', ',');

        IF epgrecord.casting->>'actor' IS NOT NULL THEN
            SELECT ARRAY_AGG(ROW(btrim(a), NULL, NULL, NULL, NULL)::actor_type)
            INTO epg.actor
            FROM unnest(STRING_TO_ARRAY(epgrecord.casting->>'actor', ',')) AS a;
        ELSE
            epg.actor := NULL;
        END IF;

        IF epgrecord.pictures IS NOT NULL AND jsonb_typeof(epgrecord.pictures) = 'array' AND jsonb_array_length(epgrecord.pictures) > 0 THEN
            epg.image := epgrecord.pictures->-1->>'href';
        ELSE
            epg.image := NULL;
        END IF;

        IF epgrecord.audioAttribute IS NOT NULL AND  jsonb_array_length(epgrecord.audioAttribute::jsonb) > 0 THEN
            epg.audio := ROW(coalesce((epgrecord.audioAttribute::jsonb)->0->>'mix', 'A') = 'stereo',
                              coalesce(jsonb_array_length(epgrecord.audioAttribute::jsonb), 0) > 1,
                              coalesce((epgrecord.audioAttribute::jsonb)->0->>'mix', 'A') = 'dolbydigital',
                              coalesce((epgrecord.audioAttribute::jsonb)->0->>'mix', 'A') = 'dolbysurround',
                              coalesce((epgrecord.audioAttribute::jsonb)->0->>'mix', 'A') = 'audiodescription'
                            )::audio_type;
        ELSE
            epg.audio := null;
        END IF;

        IF epgrecord.videoAttribute IS NOT NULL THEN
            epg.video := ROW(false,
                             coalesce((epgrecord.videoAttribute::jsonb)->>'aspectRatio', 'A') = '16:9',
                             false,
                             coalesce((epgrecord.videoAttribute::jsonb)->>'blackAndWhite', '0') = '1',
                             false,
                             false,
                             false,
                             coalesce((epgrecord.episodeInformation::jsonb)->>'seriesPremiere', '0') = '1', -- series_premiere
                             coalesce((epgrecord.episodeInformation::jsonb)->>'seriesFinale', '0') = '1', -- series_finale
                             coalesce((epgrecord.episodeInformation::jsonb)->>'seasonPremiere', '0') = '1', -- season_premiere
                             coalesce((epgrecord.episodeInformation::jsonb)->>'seasonFinale', '0') = '1', -- season_finale
                             false)::video_type;
        ELSE
            epg.video := null;
        END IF;

        PERFORM xmltv_epg_store(epg, false);
    END LOOP;

    DELETE FROM xmltv_epg e
     WHERE e.xmltv_channel_id IN (SELECT id from xmltv_channel WHERE source = const_internalGrabber1() AND ext_id = sid)
       AND NOT EXISTS (SELECT 1 FROM pg_temp.xmltv_seen s WHERE s.id = e.id);

    CALL update_xmltv_epg_channel_ids(const_internalGrabber1(), sid);
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure insert_epg_internalgrabber2(sid text, input jsonb) AS $$
DECLARE
    epg        xmltv_epg%ROWTYPE;
    epgrecord  RECORD;
BEGIN
    -- Ohne Daten nichts tun, sonst würde das gesamte EPG des Kanals gelöscht
    IF COALESCE(CASE WHEN jsonb_typeof(input->'all') = 'array' THEN jsonb_array_length(input->'all') END, 0) = 0 THEN
        RAISE WARNING 'insert_epg_internalgrabber2: no EPG data for %, existing data kept', sid;
        RETURN;
    END IF;

    CALL xmltv_seen_init();

    FOR epgrecord IN
        SELECT     beschreibung, bewertung, bewertungen, live, wiederholung, bild, darsteller, dauer, start, ende, fsk, genre,
                   jahr, land, html, kategorie, keywords, kurzbeschreibung, kurzkritik, f16zu9,
                   audiodescription, dolby, dolbydigital, dolbysurround, film, hdtv, schwarzweiss,
                   stereo, untertitel, zweikanal, originaltitel, regie, kanal, eventid, title, vps
        FROM json_table(input, '$.all[*]'
            COLUMNS
                    (
                        beschreibung      TEXT        PATH '$.Beschreibung',
                        bewertung         TEXT        PATH '$.Bewertung',
                        bewertungen       TEXT        PATH '$.Bewertungen',
                        live              TEXT        PATH '$.KzLive',
                        wiederholung      TEXT        PATH '$.KzWiederholung',
                        bild              TEXT        PATH '$.Bilddateiname',
                        darsteller        TEXT        PATH '$.Darsteller',
                        dauer             TEXT        PATH '$.Dauer',
                        start             TEXT        PATH '$.Beginn',
                        ende              TEXT        PATH '$.Ende',
                        fsk               TEXT        PATH '$.FSK',
                        genre             TEXT        PATH '$.Genre',
                        jahr              TEXT        PATH '$.Herstellungsjahr',
                        land              TEXT        PATH '$.Herstellungsland',
                        html              TEXT        PATH '$.HtmlSeite',
                        kategorie         TEXT        PATH '$.Kategorietext',
                        keywords          TEXT        PATH '$.Keywords',
                        kurzbeschreibung  TEXT        PATH '$.KurzBeschreibung',
                        kurzkritik        TEXT        PATH '$.Kurzkritik',
                        f16zu9            TEXT        PATH '$.Kz16zu9',
                        audiodescription  TEXT        PATH '$.KzAudiodescription',
                        dolby             TEXT        PATH '$.KzDolby',
                        dolbydigital      TEXT        PATH '$.KzDolbyDigital',
                        dolbysurround     TEXT        PATH '$.KzDolbySurround',
                        film              TEXT        PATH '$.KzFilm',
                        hdtv              TEXT        PATH '$.KzHDTV',
                        schwarzweiss      TEXT        PATH '$.KzSchwarzweis',
                        stereo            TEXT        PATH '$.KzStereo',
                        untertitel        TEXT        PATH '$.KzUntertitel',
                        zweikanal         TEXT        PATH '$.KzZweikanalton',
                        originaltitel     TEXT        PATH '$.Originaltitel',
                        regie             TEXT        PATH '$.Regie',
                        kanal             TEXT        PATH '$.SenderKennung',
                        eventid           TEXT        PATH '$.SendungID',
                        title             TEXT        PATH '$.Titel',
                        vps               TEXT        PATH '$.VPS'
                    )
             )
    LOOP
        IF epgrecord.title = '-' THEN
            CONTINUE;
        END IF;

        SELECT id
        INTO epg.xmltv_channel_id
        FROM xmltv_channel
        WHERE source = const_internalGrabber2()
          AND ext_id = sid;

        IF epg.xmltv_channel_id IS NULL THEN
            -- channel not found
            CONTINUE;
        END IF;

        -- die folgenden Werte werden ignoriert
        -- kategorie
        -- bewertungen
        -- kurzbeschreibung

        epg.start_time := epgrecord.start;
        epg.stop_time := epgrecord.ende;
        epg.duration := epg.stop_time - epg.start_time;
        epg.title := epgrecord.title;
        epg.short_text := epgrecord.originaltitel;
        -- "jahr" ist nicht immer nur eine Zahl ("seit 2005", "2005-2010", "2010/11"): erste plausible Jahreszahl nehmen
        epg.created_at := (SELECT make_date(y, 1, 1)::timestamp
                             FROM (SELECT (regexp_match(epgrecord.jahr, '\m(\d{4})\M'))[1]::integer AS y) j
                            WHERE y BETWEEN 1800 AND 2200);
        epg.country := epgrecord.land;
        epg.category := nullif(STRING_TO_ARRAY(epgrecord.keywords, ','), '{}');

        IF coalesce(parse_rating(epgrecord.fsk), 0) > 0 THEN
            epg.rating := ARRAY[('default', epgrecord.fsk, NULL)::rating_type];
        ELSE
            epg.rating := NULL;
        END IF;

        SELECT p_text, p_episode_num
          INTO epg.description, epg.episode_num
          FROM description_season_episode(epgrecord.beschreibung);

        WITH input(s) AS (VALUES (epgrecord.darsteller)),
             parts AS (                       -- am Semikolon trennen, "(beide ...)" entfernen
                 SELECT btrim(regexp_replace(t.p, '\s*\(beide[^)]*\)', '', 'gi')) AS p, t.ord
                 FROM   input, unnest(string_to_array(s, ';')) WITH ORDINALITY AS t(p, ord)
                 WHERE  btrim(regexp_replace(t.p, '\s*\(beide[^)]*\)', '', 'gi')) <> ''
             ),
             classified AS (                  -- Rolle (Musik/Autor/Buch/Regie/Darsteller) bestimmen
                 SELECT ord,
                        COALESCE(m[1], 'Darsteller') AS rolle,
                        CASE WHEN m IS NULL THEN p
                             ELSE btrim(regexp_replace(p, '\s*\(?\m(Musik|Autor|Buch|Regie)\M\)\s*$', ''))
                            END AS name
                 FROM   parts,
                        LATERAL regexp_match(p, '\(?\m(Musik|Autor|Buch|Regie)\M\)\s*$') AS m
             ),
             actors AS (                      -- Darsteller: Name, Rolle, Gast
                 SELECT ord,
                        COALESCE(btrim(d[1]), name)                                  AS name,
                        CASE WHEN btrim(d[2]) ~* '^gast$' THEN NULL
                             ELSE NULLIF(btrim(d[2]), '') END                        AS role,
                        CASE WHEN btrim(d[2]) ~* '^gast$' THEN 'Gast' END            AS guest
                 FROM   classified,
                        LATERAL regexp_match(name, '^(.*?)\s*\(([^()]*)\)\s*$') AS d
                 WHERE  rolle = 'Darsteller'
             )
        SELECT
            (SELECT array_agg(ROW(name, role, guest, NULL, NULL)::actor_type ORDER BY ord) FROM actors),
            (SELECT array_agg(name ORDER BY ord) FROM classified WHERE rolle = 'Regie'),
            (SELECT array_agg(name ORDER BY ord) FROM classified WHERE rolle = 'Buch'),
            (SELECT array_agg(name ORDER BY ord) FROM classified WHERE rolle = 'Musik'),
            (SELECT array_agg(name ORDER BY ord) FROM classified WHERE rolle = 'Autor')
        INTO epg.actor, epg.director, epg.editor, epg.composer, epg.writer;

        epg.director = epg.director || STRING_TO_ARRAY(epgrecord.regie, ',');

        IF coalesce(array_length(epg.director, 1), 0) = 0 THEN
            epg.director := null;
        END IF;

        epg.image := epgrecord.bild; -- TODO_README: Das ist nur ein Teil der URL. Nicht die komplette URL.

        epg.audio := ROW(epgrecord.stereo::bool,
                         epgrecord.zweikanal::bool,
                         epgrecord.dolbydigital::bool,
                         epgrecord.dolbysurround::bool,
                         epgrecord.audiodescription::bool)::audio_type;

        epg.video := ROW(epgrecord.dolby::bool,
                         epgrecord.f16zu9::bool,
                         epgrecord.hdtv::bool,
                         epgrecord.schwarzweiss::bool,
                         epgrecord.untertitel::bool,
                         epgrecord.wiederholung::bool,
                         epgrecord.film::bool,
                         false,
                         false,
                         false,
                         false,
                         epgrecord.live::bool)::video_type;

        epg.star_rating := CASE
                            WHEN epgrecord.kurzkritik IS NOT NULL AND length(epgrecord.kurzkritik) > 0
                                THEN ARRAY[ROW('star', epgrecord.kurzkritik, null)::rating_type]
                            ELSE null END;

        PERFORM xmltv_epg_store(epg, false);
    END LOOP;

    -- nur dieser Kanal: ein Löschen über ganz xmltv_epg läse je Kanal die ganze Tabelle
    DELETE FROM xmltv_epg e
     WHERE e.xmltv_channel_id IN (SELECT id from xmltv_channel WHERE source = const_internalGrabber2() AND ext_id = sid)
       AND NOT EXISTS (SELECT 1 FROM pg_temp.xmltv_seen s WHERE s.id = e.id);

    CALL update_xmltv_epg_channel_ids(const_internalGrabber2(), sid);
END;
$$ LANGUAGE plpgsql;

CREATE or REPLACE procedure extractChannelFromInternalGrabber(number integer, src jsonb) AS $$
DECLARE
    count integer;
    result xmltv_channel%rowtype;
    chan RECORD;
BEGIN
    IF number = 2 THEN
        src := json_object('channellist' VALUE src);
    END IF;

    FOR chan IN SELECT contentId, channelName
                FROM json_table(src, '$.channellist[*]'
                    COLUMNS (
                                contentId     TEXT PATH '$.contentId',
                                channelName   TEXT PATH '$.name'
                            )
                )
    LOOP
        IF number = 1 THEN
            result.grabber = 'internal1';
            result.source = const_internalGrabber1();
        ELSIF number = 2 THEN
            result.grabber = 'internal2';
            result.source = const_internalGrabber2();
        ELSE
            result.grabber = 'unknown';
            result.source = 'unknown';
        END IF;

        result.ext_id = chan.contentId;
        result.display_name = chan.channelName;

        -- check if ext_id exists in channel_mapping
        SELECT count(*) INTO count
        FROM channel_mapping cm
        WHERE cm.ext_id = result.ext_id
          and cm.source = result.source;

        -- channel is not configured -> add channel
        -- erst ändern, nur neue Kanäle einfügen (ON CONFLICT DO UPDATE sperrt und schreibt jede vorhandene Zeile)
        UPDATE xmltv_channel
           SET configured = count > 0,
               display_name = result.display_name
         WHERE ext_id = result.ext_id
           AND source = result.source
           AND (configured, display_name) IS DISTINCT FROM (count > 0, result.display_name);

        -- vorher prüfen: ein INSERT ... ON CONFLICT holt auch bei vorhandenem Kanal eine neue id aus der Sequenz
        IF NOT FOUND AND NOT EXISTS (SELECT 1 FROM xmltv_channel WHERE ext_id = result.ext_id AND source = result.source) THEN
            INSERT INTO xmltv_channel (ext_id, source, display_name, icon, url, status, configured, grabber) values
                (result.ext_id , result.source, result.display_name, null, null, 1, count > 0, result.grabber)
            ON CONFLICT (ext_id, source) DO NOTHING;
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

-- ============================================================================
-- aus V11__avoid_conflict_locks.sql
-- ============================================================================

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

-- ============================================================================
-- aus V12__merge_performance.sql
-- ============================================================================

ALTER FUNCTION epg_merge_entry(text, bigint) ROWS 1;
ALTER PROCEDURE merge(text) SET jit = off;
