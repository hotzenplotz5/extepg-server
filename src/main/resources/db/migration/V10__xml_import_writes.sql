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
