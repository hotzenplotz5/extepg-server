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
