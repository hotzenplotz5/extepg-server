-- Alle Funktionen, Prozeduren und Trigger der Anwendung.
--
-- Wiederholbares Skript: Flyway führt es nach den V-Skripten aus und erneut, sobald sich der Inhalt ändert.
-- Funktionen werden deshalb direkt hier geändert, nicht in neuen V-Skripten. Alle Anweisungen müssen
-- wiederholbar sein (CREATE OR REPLACE).
--
-- Zu beachten:
-- - CREATE OR REPLACE setzt Eigenschaften wie ROWS, COST oder SET zurück: sie gehören in die Definition selbst.
-- - Ändern sich Rückgabetyp oder Parameternamen, muss die alte Funktion vorher gelöscht werden
--   (DROP FUNCTION IF EXISTS ... in diesem Skript, vor der neuen Definition).
-- - Eine Funktion, die wegfällt, braucht ein DROP FUNCTION IF EXISTS hier.
-- - V-Skripte laufen vor diesem Skript: eine Datenmigration in einem V-Skript sieht noch die alte Fassung.
-- - description_change und create_searchtimer_filename stehen in R__0_before_deploy.sql und R__after_deploy.sql
--   (sie können durch eigene Dateien ersetzt werden).

-- Funktionsrümpfe erst beim Aufruf prüfen: SQL-Funktionen werden sonst schon beim Anlegen gegen die übrigen
-- Funktionen geprüft, und die Reihenfolge in dieser Datei müsste alle Abhängigkeiten berücksichtigen.
SET check_function_bodies = off;

-- globals
CREATE OR REPLACE FUNCTION const_internalGrabber1() RETURNS text AS $$ SELECT 'web.magentatv.de' $$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION const_internalGrabber2() RETURNS text AS $$ SELECT 'sample1' $$ LANGUAGE sql IMMUTABLE;

-- guard dynamic select sql for search timers
CREATE OR REPLACE FUNCTION guard_dynamic_select_epg_merge(query text) RETURNS SETOF epg_merge AS $$
BEGIN
    SET ROLE read_only;
    RETURN QUERY EXECUTE query;
    RESET ROLE;
EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    RAISE;
END;
$$ LANGUAGE plpgsql;

-- trim a string
CREATE OR REPLACE function texttrim(input text)
    RETURNS text AS $$
DECLARE result text;
BEGIN
    result := replace(input, E'\n', '');
    result := btrim(result);
    RETURN result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE PROCEDURE parse_episode_header(INOUT p_text TEXT, OUT p_staffel INTEGER, OUT p_episode INTEGER, OUT p_folge INTEGER, OUT p_short_text TEXT) AS $$
DECLARE
    v_first_line TEXT;
    v_matched    BOOLEAN := FALSE;
    v_match      TEXT[];
BEGIN
    -- Initialisierung der Ausgabeparameter
    p_staffel    := NULL;
    p_episode    := NULL;
    p_folge      := NULL;
    p_short_text := NULL;

    IF p_text IS NULL OR length(p_text) = 0 OR (LEFT(p_text, 1) <> 'S' AND LEFT(p_text,1) <> 'E') THEN
        RETURN;
    END IF;

    -- Erste Zeile ermitteln
    v_first_line := (regexp_match(p_text, '^([^\r\n]*)'))[1];

    -- 1. Pattern: Beginnt mit Staffel 'S<Nummer>'
    -- Deckt ab: 'S1', 'S13 E5', 'S12 E8 — Vertrauensbruch', 'S13 — Gemüse-Omelett', 'S10 E2/28 — Getrennte Wege'
    v_match := regexp_match(v_first_line, '^\s*S(\d+)(?:\s+E(\d+)(?:\/(\d+))?)?(?:\s*[-–—]\s*(.+))?\s*$');

    IF v_match IS NOT NULL THEN
        p_staffel    := v_match[1]::INTEGER;
        p_episode    := v_match[2]::INTEGER;
        p_folge      := v_match[3]::INTEGER;
        p_short_text := nullif(btrim(v_match[4]), '');
        v_matched    := TRUE;
    ELSE
        -- 2. Pattern: Beginnt mit Episode/Folge 'E<Nummer>' (ohne 'S')
        -- Deckt ab: 'E8635 — Auf Echtheit geprüft', 'E8635', 'E2/28 — Getrennte Wege'
        v_match := regexp_match(v_first_line, '^\s*E(\d+)(?:\/(\d+))?(?:\s*[-–—]\s*(.+))?\s*$');

        IF v_match IS NOT NULL THEN
            IF v_match[2] IS NOT NULL THEN
                -- Format E<Episode>/<Folge>
                p_episode := v_match[1]::INTEGER;
                p_folge   := v_match[2]::INTEGER;
            ELSE
                -- Format E<Folge> (z. B. E8635 -> Folge 8635)
                p_folge   := v_match[1]::INTEGER;
            END IF;
            p_short_text := nullif(btrim(v_match[3]), '');
            v_matched    := TRUE;
        END IF;
    END IF;

    -- Falls ein Pattern zutraf: Erste Zeile inkl. folgendem Zeilenumbruch entfernen
    IF v_matched THEN
        p_text := regexp_replace(p_text, '^[^\r\n]*(\r?\n)?', '');
    END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION parse_episode_header_func(p_text TEXT)
    RETURNS TABLE (
                      remaining_text TEXT,
                      staffel        INTEGER,
                      episode        INTEGER,
                      folge          INTEGER,
                      short_text     TEXT
                  )
AS $$
DECLARE
    v_text TEXT := p_text;
BEGIN
    CALL parse_episode_header(v_text, staffel, episode, folge, short_text);
    remaining_text := v_text;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION parse_shorttext_staffel_folge(p_text TEXT)
    RETURNS TABLE (
                      remaining_text TEXT,
                      staffel        INTEGER,
                      episode        INTEGER
                  )
AS $$
DECLARE
    v_match TEXT[];
    le TEXT;
BEGIN
    -- Standardwerte: Text bleibt unverändert, Staffel/Episode NULL
    remaining_text := p_text;
    staffel        := NULL;
    episode        := NULL;

    le := LEFT(p_text, 5);

    IF p_text IS NULL OR length(btrim(p_text)) = 0
           OR (le <> 'Staff' AND le <> 'Folge' AND le <> 'Episo')
    THEN
        RETURN NEXT;
        RETURN;
    END IF;

    -- Pattern-Prüfung: 'Staffel <Nr>, Folge/Episode <Nr>' am Anfang des Textes
    -- Unterstützt Trennzeichen wie '-', '–', '—', ':' oder reinen Text
    v_match := regexp_match(
            p_text,
            '^\s*Staffel\s+(\d+)\s*,\s*(?:Folge|Episode)\s+(\d+)(?:\s*[-–—:]\s*)?',
            'i'
               );

    IF v_match IS NOT NULL THEN
        staffel := v_match[1]::INTEGER;
        episode := v_match[2]::INTEGER;

        -- Entfernt das 'Staffel X, Folge Y - ' Präfix am Anfang
        remaining_text := regexp_replace(
                p_text,
                '^\s*Staffel\s+\d+\s*,\s*(?:Folge|Episode)\s+\d+(?:\s*[-–—:]\s*)?',
                '',
                'i'
                          );
    END IF;

    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION description_season_episode(INOUT p_text TEXT, OUT p_episode_num TEXT)
AS $$
DECLARE
    v_match TEXT[];
    p_season INTEGER;
    p_episode INTEGER;
BEGIN
    p_season := NULL;
    p_episode := NULL;

    IF p_text IS NULL OR length(trim(p_text)) = 0 THEN
        RETURN;
    END IF;

    -- 1. Muster: "Dies ist die X. Episode der Y. Staffel."
    -- Erfasst vorangehende echte Umbrüche ([\r\n\s]), wörtliche '\n' und Whitespaces
    v_match := regexp_match(p_text, '(?i)(?:\\n|[\r\n\s])*(?:Dies ist die\s+)?(\d+)\.\s*(?:Episode|Folge)\s+der\s+(\d+)\.\s*Staffel\.?');
    IF v_match IS NOT NULL THEN
        p_episode := v_match[1]::INTEGER;
        p_season  := v_match[2]::INTEGER;
        p_text    := regexp_replace(p_text, '(?i)(?:\\n|[\r\n\s])*(?:Dies ist die\s+)?\d+\.\s*(?:Episode|Folge)\s+der\s+\d+\.\s*Staffel\.?\s*', ' ', 'g');
    END IF;

    -- 2. Muster: "Diese Episode ist Teil der Staffel Y."
    IF p_season IS NULL THEN
        v_match := regexp_match(p_text, '(?i)(?:\\n|[\r\n\s])*(?:Diese Episode ist Teil der\s+|Teil der\s+)?Staffel\s+(\d+)\.?');
        IF v_match IS NOT NULL THEN
            p_season := v_match[1]::INTEGER;
            p_text   := regexp_replace(p_text, '(?i)(?:\\n|[\r\n\s])*(?:Diese Episode ist Teil der\s+|Teil der\s+)?Staffel\s+\d+\.?\s*', ' ', 'g');
        END IF;
    END IF;

    -- 3. Muster: Isolierte Episode/Folge
    IF p_episode IS NULL THEN
        v_match := regexp_match(p_text, '(?i)(?:\\n|[\r\n\s])*(?:Diese\s+)?(?:Episode|Folge)\s+(\d+)\.?');
        IF v_match IS NOT NULL THEN
            p_episode := v_match[1]::INTEGER;
            p_text    := regexp_replace(p_text, '(?i)(?:\\n|[\r\n\s])*(?:Diese\s+)?(?:Episode|Folge)\s+\d+\.?\s*', ' ', 'g');
        END IF;
    END IF;

    -- Bereinigung: Mehrfache Leerzeichen/Umbrüche auf ein einzelnes Leerzeichen reduzieren
    p_text := trim(regexp_replace(p_text, '\s+', ' ', 'g'));
    IF p_text = '' THEN
        p_text := NULL;
    END IF;

    IF p_season IS NOT NULL AND p_episode IS NOT NULL THEN
        p_episode_num := 'S' || coalesce(p_season::text, '')  || 'E'|| coalesce(p_episode::text, '');
    END IF;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE or REPLACE function xml_unescape(p text)
    RETURNS text as $$
DECLARE
    m text[];
    r text;
BEGIN
    IF p IS NULL OR position('&' in p) = 0 THEN
        RETURN p;
    END IF;

    r := p;
    -- numeric character references (libxml2 writes e.g. &#10; / &#13; in attributes)
    FOR m IN SELECT DISTINCT regexp_matches(p, '&#([xX]?)([0-9a-fA-F]+);', 'g') LOOP
        BEGIN
            r := replace(r, '&#' || m[1] || m[2] || ';',
                         chr(CASE WHEN m[1] = '' THEN m[2]::integer
                                  ELSE ('x' || lpad(m[2], 8, '0'))::bit(32)::integer END));
        EXCEPTION WHEN OTHERS THEN
            NULL; -- leave invalid references untouched
        END;
    END LOOP;

    -- &amp; last, so that "&amp;lt;" becomes "&lt;" and not "<"
    RETURN replace(replace(replace(replace(replace(r,
               '&lt;', '<'), '&gt;', '>'), '&quot;', '"'), '&apos;', ''''), '&amp;', '&');
END;
$$ LANGUAGE plpgsql IMMUTABLE;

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

-- extract all events from XMLTV and returns a set of events
CREATE OR REPLACE FUNCTION xmltv_parse_time(t text) RETURNS bigint AS $$
DECLARE
    m text[];
    local_ts timestamp;
BEGIN
    m := regexp_match(trim(t), '^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})?\s*([+-])?(\d{2})?(\d{2})?$');
    IF m IS NULL THEN
        RETURN NULL;
    END IF;

    local_ts := make_timestamp(m[1]::int, m[2]::int, m[3]::int, m[4]::int, m[5]::int, coalesce(m[6], '0')::int);

    IF m[7] IS NULL OR m[8] IS NULL OR m[9] IS NULL THEN
        RETURN extract(epoch from (local_ts at time zone 'UTC'))::bigint;
    END IF;

    -- Ortszeit minus Offset = UTC
    RETURN extract(epoch from (local_ts at time zone 'UTC'))::bigint
           - (CASE WHEN m[7] = '-' THEN -1 ELSE 1 END) * (m[8]::int * 3600 + m[9]::int * 60);
EXCEPTION WHEN others THEN
    RETURN NULL;
END;
$$ LANGUAGE plpgsql STABLE;

CREATE OR REPLACE FUNCTION xmltv_parse_date(d text) RETURNS timestamp AS $$
DECLARE
    m text[];
BEGIN
    m := regexp_match(trim(d), '^(\d{4})(?:-?(\d{2})(?:-?(\d{2}))?)?');
    IF m IS NULL THEN
        RETURN NULL;
    END IF;

    BEGIN
        RETURN make_date(m[1]::int, coalesce(m[2], '1')::int, coalesce(m[3], '1')::int)::timestamp;
    EXCEPTION WHEN others THEN
        -- z.B. "2019-2020": Monat 20 gibt es nicht, das Jahr stimmt aber
        RETURN make_date(m[1]::int, 1, 1)::timestamp;
    END;
EXCEPTION WHEN others THEN
    RETURN NULL;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- episode-num im Format xmltv_ns ("2.11.0/1", Staffel und Folge ab 0 gezählt, ggf. "/Anzahl") als "S3E12";
-- NULL, wenn Staffel oder Folge fehlt
CREATE OR REPLACE FUNCTION xmltv_ns_to_se(ns text) RETURNS text AS $$
    SELECT CASE WHEN m IS NULL THEN NULL ELSE format('S%sE%s', m[1]::int + 1, m[2]::int + 1) END
      FROM (SELECT regexp_match(replace(coalesce(ns, ''), ' ', ''), '^(\d+)(?:/\d+)?\.(\d+)(?:/\d+)?\.') m) x;
$$ LANGUAGE sql IMMUTABLE;

CREATE or REPLACE function extractProgramFromXml(src text, doc xml)
    RETURNS SETOF xmltv_epg AS $$
DECLARE
    program xml;
    looper xml;
    looper2 xml;
    actor actor_type;
    fixdesc RECORD;
    fixshort RECORD;
    v_colour text;
    v_aspect text;
    v_quality text;
    a_stereo text;
    v_channel text;
    v_start text;
    v_image text;

    result xmltv_epg%ROWTYPE;
BEGIN
    FOREACH program IN ARRAY xpath('/tv/programme', doc) LOOP
        -- mehrfach benötigte Werte nur einmal auswerten
        v_channel := xml_unescape((xpath('/programme/@channel', program))[1]::text);

        SELECT id
          INTO result.xmltv_channel_id
          FROM xmltv_channel
         WHERE ext_id = v_channel
           AND source = src
           AND configured;

        IF result.xmltv_channel_id IS NULL THEN
            RAISE INFO 'Channel % not found. Ignore programme', v_channel;
            CONTINUE;
        END IF;

        -- start, stop
        v_start := xml_unescape((xpath('/programme/@start', program))[1]::text);
        result.start_time := xmltv_parse_time(v_start);
        result.stop_time := xmltv_parse_time(xml_unescape((xpath('/programme/@stop', program))[1]::text));

        IF result.start_time IS NULL THEN
            RAISE WARNING 'insert_xml: programme of channel % with invalid start % skipped', v_channel, v_start;
            CONTINUE;
        END IF;

        -- title, sub_title
        result.title := xml_unescape((xpath('/programme/title/text()', program))[1]::text);
        result.short_text := xml_unescape((xpath('/programme/sub-title/text()', program))[1]::text);

        --
        result.created_at := xmltv_parse_date(xml_unescape((xpath('/programme/date/text()', program::xml))[1]::text));
        result.language := xml_unescape((xpath('/programme/language/text()', program::xml))[1]::text);
        result.orig_language := xml_unescape((xpath('/programme/orig-language/text()', program::xml))[1]::text);
        result.country := xml_unescape((xpath('/programme/country/text()', program::xml))[1]::text);

        -- icon
        result.icon := regexp_replace(xml_unescape((xpath('/programme/icon/@src', program))[1]::text), '512px', '500px');

        -- image
        result.image := null;
        FOREACH looper IN ARRAY xpath('/programme/image', program) LOOP
            IF result.image IS NULL THEN
                result.image := xml_unescape((xpath('/image/text()', looper::xml))[1]::text);
            END IF;
        END LOOP;

        -- description
        result.description := null;
        FOREACH looper IN ARRAY xpath('/programme/desc', program) LOOP
            IF result.description IS NULL THEN
                result.description := xml_unescape((xpath('/desc/text()', looper::xml))[1]::text);
            END IF;
        END LOOP;

        -- director
        result.director := null;
        FOREACH looper IN ARRAY xpath('/programme/credits/director', program) LOOP
            result.director := result.director ||  xml_unescape((xpath('/director/text()', looper::xml))[1]::text);
        END LOOP;

        -- writer
        result.writer := null;
        FOREACH looper IN ARRAY xpath('/programme/credits/writer', program) LOOP
            result.writer := result.writer ||  xml_unescape((xpath('/writer/text()', looper::xml))[1]::text);
        END LOOP;

        -- adapter
        result.adapter := null;
        FOREACH looper IN ARRAY xpath('/programme/credits/adapter', program) LOOP
            result.adapter := result.adapter ||  xml_unescape((xpath('/adapter/text()', looper::xml))[1]::text);
        END LOOP;

        -- producer
        result.producer := null;
        FOREACH looper IN ARRAY xpath('/programme/credits/producer', program) LOOP
            result.producer := result.producer ||  xml_unescape((xpath('/producer/text()', looper::xml))[1]::text);
        END LOOP;

        -- composer
        result.composer := null;
        FOREACH looper IN ARRAY xpath('/programme/credits/composer', program) LOOP
            result.composer := result.composer ||  xml_unescape((xpath('/composer/text()', looper::xml))[1]::text);
        END LOOP;

        -- presenter
        result.presenter := null;
        FOREACH looper IN ARRAY xpath('/programme/credits/presenter', program) LOOP
            result.presenter := result.presenter ||  xml_unescape((xpath('/presenter/text()', looper::xml))[1]::text);
        END LOOP;

        -- commentator
        result.commentator := null;
        FOREACH looper IN ARRAY xpath('/programme/credits/commentator', program) LOOP
            result.commentator := result.commentator ||  xml_unescape((xpath('/commentator/text()', looper::xml))[1]::text);
        END LOOP;

        -- guest
        result.guest := null;
        FOREACH looper IN ARRAY xpath('/programme/credits/guest', program) LOOP
            result.guest := result.guest ||  xml_unescape((xpath('/guest/text()', looper::xml))[1]::text);
        END LOOP;

        -- editor
        result.editor := null;
        FOREACH looper IN ARRAY xpath('/programme/credits/editor', program) LOOP
            result.editor := result.editor ||  xml_unescape((xpath('/editor/text()', looper::xml))[1]::text);
        END LOOP;

        -- actors
        result.actor := null;
        FOREACH looper IN ARRAY xpath('/programme/credits/actor', program) LOOP
            -- je Darsteller neu beginnen: sonst erbt er z.B. das Bild des vorherigen
            actor := NULL;
            actor.name := texttrim(xml_unescape((xpath('/actor/text()', looper::xml))[1]::text));
            actor.role := texttrim(xml_unescape((xpath('/actor/@role', looper::xml))[1]::text));
            actor.guest := xml_unescape((xpath('/actor/@guest', looper::xml))[1]::text);

            actor.url := null;
            FOREACH looper2 IN ARRAY xpath('/actor/url', looper) LOOP
                actor.url := actor.url || (
                                            coalesce(xml_unescape((xpath('/url/@system', looper2::xml))[1]::text), 'default'),
                                            xml_unescape((xpath('/url/text()', looper2::xml))[1]::text)
                                          )::url_type;
            END LOOP;

            v_image := xml_unescape((xpath('/actor/image/text()', looper))[1]::text);
            IF v_image IS NOT NULL THEN
                actor.image := (
                                 xml_unescape((xpath('/actor/image/@type', looper))[1]::text),
                                 xml_unescape((xpath('/actor/image/@size', looper))[1]::text),
                                 xml_unescape((xpath('/actor/image/@orient', looper))[1]::text),
                                 xml_unescape((xpath('/actor/image/@system', looper))[1]::text),
                                 v_image
                               )::image_type;
            END IF;

            result.actor = result.actor || actor;
        END LOOP;

        -- category
        result.category := null;
        FOREACH looper IN ARRAY xpath('/programme/category', program) LOOP
            result.category := result.category || xml_unescape((xpath('/category/text()', looper::xml))[1]::text);
        END LOOP;

        -- keywords
        result.keyword := null;
        FOREACH looper IN ARRAY xpath('/programme/keyword', program) LOOP
            result.keyword := result.keyword || xml_unescape((xpath('/keyword/text()', looper::xml))[1]::text);
        END LOOP;

        -- url
        result.url := null;
        FOREACH looper IN ARRAY xpath('/programme/url', program) LOOP
            IF result.url IS NULL OR coalesce(xml_unescape((xpath('/url/@system', looper::xml))[1]::text), 'default') = 'imdb' THEN
                result.url := xml_unescape((xpath('/url/text()', looper::xml))[1]::text);
            END IF;
        END LOOP;

        -- video: XMLTV <colour>/<aspect>/<quality> auf die Felder von video_type abbilden
        v_colour  := lower(trim(xml_unescape((xpath('/programme/video/colour/text()', program::xml))[1]::text)));
        v_aspect  := trim(xml_unescape((xpath('/programme/video/aspect/text()', program::xml))[1]::text));
        v_quality := upper(trim(xml_unescape((xpath('/programme/video/quality/text()', program::xml))[1]::text)));

        IF v_colour IS NULL AND v_aspect IS NULL AND v_quality IS NULL THEN
            result.video := null;
        ELSE
            result.video := ROW(
                                null,                                                   -- dolby
                                CASE WHEN v_aspect IS NULL THEN null ELSE v_aspect = '16:9' END, -- f16zu9
                                CASE WHEN v_quality IS NULL THEN null ELSE v_quality LIKE '%HD%' END, -- hdtv
                                CASE WHEN v_colour IS NULL THEN null ELSE v_colour = 'no' END,  -- schwarzweiss
                                null, null, null, null, null, null, null, null            -- untertitel .. live
                            )::video_type;
        END IF;

        -- audio: XMLTV <stereo> (mono, stereo, dolby, dolby digital, bilingual, surround)
        a_stereo := lower(trim(xml_unescape((xpath('/programme/audio/stereo/text()', program::xml))[1]::text)));

        IF a_stereo IS NULL THEN
            result.audio := null;
        ELSE
            result.audio := ROW(
                                a_stereo IN ('stereo', 'joint stereo'),  -- stereo
                                a_stereo = 'bilingual',                  -- zweikanal
                                a_stereo = 'dolby digital',              -- dolbydigital
                                a_stereo IN ('dolby', 'surround'),       -- dolbysurround
                                null                                     -- audiodescription
                            )::audio_type;
        END IF;

        -- episode_num
        result.episode_num := null;
        FOREACH looper IN ARRAY xpath('/programme/episode-num', program) LOOP
            IF result.episode_num IS NULL OR coalesce(xml_unescape((xpath('/episode-num/@system', looper::xml))[1]::text), 'default') = 'onscreen' THEN
                result.episode_num := xml_unescape((xpath('/episode-num/text()', looper::xml))[1]::text);
            END IF;
        END LOOP;

        IF result.episode_num IS NULL OR result.episode_num !~ 'S\d+\W?E\d+' THEN
            FOREACH looper IN ARRAY xpath('/programme/episode-num[@system="xmltv_ns"]', program) LOOP
                result.episode_num := coalesce(xmltv_ns_to_se(xml_unescape((xpath('/episode-num/text()', looper::xml))[1]::text)),
                                               result.episode_num);
            END LOOP;
        END IF;

        -- rating
        result.rating := null;
        FOREACH looper IN ARRAY xpath('/programme/rating', program) LOOP
            result.rating := result.rating ||
                             (
                                coalesce(xml_unescape((xpath('/rating/@system', looper::xml))[1]::text), 'default'),
                                xml_unescape((xpath('/rating/value/text()', looper::xml))[1]::text),
                                xml_unescape((xpath('/rating/icon/@src', looper::xml))[1]::text)
                             )::rating_type;
        END LOOP;

        -- star_rating
        result.star_rating := null;
        FOREACH looper IN ARRAY xpath('/programme/star-rating', program) LOOP
            result.star_rating := result.star_rating ||
                             (
                                coalesce(xml_unescape((xpath('/star-rating/@system', looper::xml))[1]::text), 'default'),
                                xml_unescape((xpath('/star-rating/value/text()', looper::xml))[1]::text),
                                xml_unescape((xpath('/star-rating/icon/@src', looper::xml))[1]::text)
                             )::rating_type;
        END LOOP;

        -- review
        result.review := null;
        FOREACH looper IN ARRAY xpath('/programme/review', program) LOOP
                result.review := result.review ||
                                    (
                                       coalesce(xml_unescape((xpath('/review/@type', looper::xml))[1]::text), 'default'),
                                       xml_unescape((xpath('/review/@source', looper::xml))[1]::text),
                                       xml_unescape((xpath('/review/@lang', looper::xml))[1]::text),
                                       xml_unescape((xpath('/review/@reviewer', looper::xml))[1]::text),
                                       xml_unescape((xpath('/review/text()', looper::xml))[1]::text)
                                    )::review_type;
        END LOOP;

        /*
         * Some fixes
         */

        -- Description
        SELECT * INTO fixdesc FROM parse_episode_header_func(result.description);
        result.description := fixdesc.remaining_text;

        IF result.episode_num IS NULL AND fixdesc.staffel IS NOT NULL THEN
            result.episode_num := 'S' || fixdesc.staffel || 'E' || fixdesc.episode;
        END IF;

        IF result.short_text IS NULL AND fixdesc.short_text IS NOT NULL THEN
            result.short_text := fixdesc.short_text;
        END IF;

        -- short_text
        SELECT * INTO fixshort FROM parse_shorttext_staffel_folge(result.short_text);
        result.short_text := fixshort.remaining_text;

        IF fixshort.staffel IS NOT NULL THEN
            result.episode_num = 'S' || fixshort.staffel || 'E' || fixshort.episode;
        END IF;

        RETURN NEXT result;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure update_xmltv_epg_channel_ids(p_source text, p_ext_id text) AS $$
BEGIN
    UPDATE xmltv_epg e
       SET channel_id = m.ids
      FROM (SELECT xc.id,
                   array_agg(DISTINCT cm.channel_id ORDER BY cm.channel_id) FILTER (WHERE cm.channel_id IS NOT NULL) ids
              FROM xmltv_channel xc
              LEFT JOIN channel_mapping cm ON cm.ext_id = xc.ext_id AND cm.source = xc.source
             WHERE xc.source = p_source
               AND (p_ext_id IS NULL OR xc.ext_id = p_ext_id)
             GROUP BY xc.id) m
     WHERE e.xmltv_channel_id = m.id
       AND e.channel_id IS DISTINCT FROM m.ids;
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

CREATE OR REPLACE FUNCTION get_vdr_channels_conf(p_vdr text) RETURNS text AS $$
    WITH c AS (SELECT channel_number n,
                      coalesce(channel_group, '') g,
                      rtrim(raw, E'\r\n') line,
                      lag(channel_number, 1, 0) OVER w pn,
                      lag(coalesce(channel_group, ''), 1, '') OVER w pg,
                      row_number() OVER w rn
                 FROM vdr_channels
                WHERE vdr = p_vdr
                  AND raw IS NOT NULL
                  AND channel_number IS NOT NULL
               WINDOW w AS (ORDER BY channel_number, channel_id))
    SELECT string_agg(CASE WHEN g <> pg OR n <> pn + 1
                           THEN rtrim(':' || CASE WHEN n <> pn + 1 THEN '@' || n || ' ' ELSE '' END
                                      || g) || E'\n'
                           ELSE ''
                      END || line,
                      E'\n' ORDER BY rn) || E'\n'
      FROM c;
$$ LANGUAGE sql STABLE;

-- Sendungen eines Kanals vom VDR speichern. Geschrieben werden nur neue oder geänderte Sendungen: unveränderte
-- werden vorher herausgefiltert, weil INSERT ... ON CONFLICT DO UPDATE jede kollidierende Zeile sperrt und damit
-- schreibt, auch wenn die WHERE-Bedingung das UPDATE verhindert.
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

-- insert or update the channelmap
CREATE OR REPLACE procedure insert_channel_map(input text) AS $$
    DECLARE
        mappingCursor CURSOR FOR
            SELECT ext_id, channel_id, source, merge, channel_name, format, 0, 1
             FROM json_table(input, '$[*]'
             COLUMNS (
                ext_id text         PATH '$.extId',
                channel_id text     PATH '$.channelId',
                source text         PATH '$.source',
                merge integer       PATH '$.merge',
                channel_name text   PATH '$.channelName',
                format text         PATH '$.format'
                )
            );

BEGIN
    UPDATE channel_mapping
    SET status = 0
    WHERE source <> 'vdr';

    FOR toinsert IN mappingCursor LOOP
        BEGIN
            INSERT INTO channel_mapping (ext_id, channel_id, source, merge, channel_name, format, last_merge, status, channel_number)
            VALUES (toinsert.ext_id, toinsert.channel_id, toinsert.source, toinsert.merge, toinsert.channel_name, toinsert.format, 0, 1, 0);
        EXCEPTION WHEN unique_violation THEN
            BEGIN
                UPDATE channel_mapping SET status = 2
                WHERE ext_id = toinsert.ext_id
                  AND channel_id = toinsert.channel_id
                  AND source = toinsert.source
                  AND merge = toinsert.merge;
            EXCEPTION WHEN others THEN
                RAISE NOTICE 'Could not update channel mapping for %, %, %, %', toinsert.ext_id, toinsert.channel_id, toinsert.source, toinsert.merge;
            END;
        END;
    END LOOP;

    DELETE FROM channel_mapping
    WHERE status = 0
      AND source <> 'vdr';
END;
$$ LANGUAGE plpgsql;

-- EPG eines Kanals zusammenführen (vdr_epg, xmltv_epg, eplists -> epg_merge). Geschrieben werden nur Unterschiede.
-- SET jit = off: die große Anweisung würde sonst bei jedem Aufruf per JIT kompiliert (rund 1,2 s je Kanal).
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
$$ LANGUAGE plpgsql SET jit = off;

-- Altersfreigabe als Zahl aus Angaben wie "12", "12+", "FSK 12" oder "ab 12"; ohne Zahl NULL
CREATE OR REPLACE FUNCTION parse_rating(value text) RETURNS integer AS $$
    SELECT (substring(value from '\d{1,3}'))::integer;
$$ LANGUAGE sql IMMUTABLE;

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

CREATE OR REPLACE FUNCTION epg_merge_fingerprint() RETURNS text AS $$
    SELECT (SELECT count(*) || ':' || coalesce(sum(hashtextextended(
                       row(e.channel_id, e.vdr_event_id, e.xmltv_event_id, e.start_time, e.stop_time, e.title,
                           e.short_text, e.description, e.parental_rating, e.aux)::text, 0)), 0)
              FROM epg_merge e)
           || ':' ||
           (SELECT coalesce(sum(hashtextextended(c.channel_id, 0)), 0)
              FROM (SELECT DISTINCT channel_id FROM channel_mapping) c);
$$ LANGUAGE sql STABLE;

-- merge all XMTV and epg events for all channels
CREATE OR REPLACE procedure merge_all() AS $$
DECLARE
    channel record;
BEGIN
    FOR channel IN (SELECT distinct channel_id FROM channel_mapping)
    LOOP
        CALL merge(channel.channel_id);
    END LOOP;

    CALL fill_categories();

    -- find overlaps and gaps. Needed for analysis.
    call epg_merge_find_overlap();
    call epg_merge_find_gaps();
END;
$$ LANGUAGE plpgsql;

-- fix some epg descriptions
CREATE OR REPLACE FUNCTION fix_epg_description() RETURNS trigger AS $$
BEGIN
    -- NEW.description := replace(NEW.description, chr(10), '|');
    NEW.title := replace(NEW.title, '&amp;', '&');
    NEW.short_text := replace(NEW.short_text, '&amp;', '&');
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- returns the events for a channel in a format VDR understands
CREATE OR REPLACE FUNCTION get_channel_epg_data(channelId text) RETURNS text AS $$
    SELECT coalesce(string_agg(
               'E  ' || coalesce(e.vdr_event_id, e.xmltv_event_id) || ' ' || e.start_time || ' ' || e.stop_time-e.start_time || ' ' || 51 || ' ' || 0 || chr(10) ||
               coalesce('T  ' || nullif(regexp_replace(e.title, E'[\\n\\r]+', ' ', 'g'), '""') || chr(10), '') ||
               coalesce('S  ' || nullif(regexp_replace(e.short_text, E'[\\n\\r]+', ' ', 'g'), '""') || chr(10), '') ||
               coalesce('D  ' || nullif(regexp_replace(regexp_replace(e.description, E'(^[\\n\\r]+)|([\\n\\r]+$)', '', 'g'), E'([\\n\\r]+)', '|', 'g') , '""') || chr(10), '') ||
               coalesce('R  ' || e.parental_rating || chr(10), '') ||
                   -- coalesce('G  ' || e.genre || chr(10), '') ||
                   -- coalesce('X  ' || e.stream || chr(10), '') || -- Mehrere
                   -- coalesce('V  ' || e.vps || chr(10), '') || -- Zur Sicherheit weglassen
               coalesce('@  ' || nullif(regexp_replace(e.aux, E'[\\n\\r]+', ' ', 'g'), '""') || chr(10), '') ||
               'e' || chr(10),
               '' ORDER BY e.start_time), '')
    FROM epg_merge e
    WHERE e.channel_id = channelId;
$$ LANGUAGE sql STABLE;

-- returns the events for a channel in a format VDR understands
CREATE OR REPLACE FUNCTION get_epg_data_channelid(channelId text) RETURNS text AS $$
DECLARE
    result text;
BEGIN
    result := get_channel_epg_data(channelId);

    IF (length(result) > 0) THEN
        return 'C  ' || channelId || chr(10) || result || 'c' || chr(10);
    ELSE
        return '';
    END IF;
END;
$$ LANGUAGE plpgsql;

-- returns all events in a format VDR understands
CREATE OR REPLACE FUNCTION get_all_epg_data() RETURNS text AS $$
BEGIN
    -- string_agg statt "result := result || chepg" in einer Schleife (kopiert den wachsenden String jedes Mal)
    RETURN (SELECT coalesce(string_agg(chepg, '' ORDER BY channel_id), '')
            FROM (SELECT channel_id, get_epg_data_channelid(channel_id) chepg
                  FROM (SELECT DISTINCT channel_id FROM channel_mapping) c) e
            WHERE length(chepg) > 0);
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

CREATE OR REPLACE procedure drop_outdated_segments(channelId text, segmentStart bigint, segmentEnd bigint, tableId integer, vers integer) AS $$
BEGIN
    DELETE FROM vdr_epg
    WHERE channel_id = channelId
     AND  stop_time > segmentStart
     AND  start_time < segmentEnd
     AND  (table_id > tableId OR (table_id = tableId AND version <> vers));
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure delete_outdated_epg() AS $$
DECLARE
    oldtime bigint;
BEGIN
    -- abgelaufene Sendungen: epg_merge wird hier direkt bereinigt, die Kanäle müssen nicht neu zusammengeführt werden
    PERFORM set_config('extepg.skip_merge_pending', 'on', true);
    PERFORM set_config('extepg.skip_change_counter', 'on', true); -- siehe note_change()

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
    PERFORM set_config('extepg.skip_change_counter', 'off', true);
END;
$$ LANGUAGE plpgsql;

-- update last modified timestamp for eplist data
CREATE OR REPLACE procedure update_lastmodified_eplist(input bigint) AS $$
BEGIN
    INSERT INTO status (key, value)
                VALUES ('last_eplist', input::text)
    ON CONFLICT (key)
    DO UPDATE SET
        value = EXCLUDED.value;

END;
$$ LANGUAGE plpgsql;

-- update last modified timestamp for channelmap.conf
CREATE OR REPLACE procedure update_lastmodified_channelmap(input bigint) AS $$
BEGIN
    INSERT INTO status (key, value)
    VALUES ('last_channel_mapping', input::text)
    ON CONFLICT (key)
        DO UPDATE SET
        value = EXCLUDED.value;

END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure update_lastgrab(name text, ti bigint) AS $$
BEGIN
    INSERT INTO status (key, value)
    VALUES (name, ti::text)
    ON CONFLICT (key)
        DO UPDATE SET
        value = EXCLUDED.value;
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

CREATE OR REPLACE FUNCTION timer_epg_merge(p_channel_id text, p_event_id integer,
                                           p_start_time bigint, p_stop_time bigint) RETURNS SETOF epg_merge AS $$
    (SELECT e.* FROM epg_merge e
      WHERE e.channel_id = p_channel_id
        AND (e.vdr_event_id = p_event_id OR e.xmltv_event_id = p_event_id)
        AND abs(e.start_time - p_start_time) < 43200
      ORDER BY abs(e.start_time - p_start_time)
      LIMIT 1)
    UNION ALL
    (SELECT e.* FROM epg_merge e
      WHERE e.channel_id = p_channel_id
        AND e.start_time >= p_start_time
        AND coalesce(e.stop_time, e.start_time) <= p_stop_time
      ORDER BY e.start_time
      LIMIT 1)
    UNION ALL
    (SELECT e.* FROM epg_merge e
      WHERE e.channel_id = p_channel_id
        AND (e.vdr_event_id = p_event_id OR e.xmltv_event_id = p_event_id)
      ORDER BY abs(e.start_time - p_start_time)
      LIMIT 1)
    LIMIT 1;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION get_timer() RETURNS text AS $$
DECLARE
    result text;
BEGIN
    SELECT json_agg(timer) FROM (
            SELECT et.id,
                   ev.name vdr,
                   et.timer_id,
                   et.flags,
                   et.channel_id,
                   et.searchtimer_id,
                   (SELECT s.name FROM searchtimer s WHERE s.id = et.searchtimer_id) searchtimer_name,
                   coalesce(cm.channel_name, et.channel_id) channel_name,
                   et.day,
                   et.first_day,
                   et.weekdays,
                   et.event_id,
                   et.start,
                   et.stop,
                   et.start_time,
                   et.stop_time,
                   et.priority,
                   et.lifetime,
                   et.filename,
                   et.pattern,
                   et.aux,
                   et.raw_data,
                   et.status,
                   em.title,
                   em.short_text,
                   em.description,
                   em.season,
                   em.episode,
                   dup.searchtimer_name duplicate_searchtimer,
                   dup.channel_name duplicate_channel_name,
                   dup.start_time duplicate_start_time
            FROM timers et
            JOIN vdrs ev ON ev.id = et.vdr_id
            LEFT JOIN channel_mapping cm ON cm.channel_id = et.channel_id AND cm.source = 'vdr'
            LEFT JOIN LATERAL (SELECT e.title, e.short_text, e.description, e.season, e.episode,
                                      e.vdr_event_id, e.xmltv_event_id, e.start_time
                                 FROM timer_epg_merge(et.channel_id, et.event_id, et.start_time, et.stop_time) e) em ON true
            LEFT JOIN LATERAL (SELECT s.name searchtimer_name,
                                      d.start_time,
                                      (SELECT m.channel_name FROM channel_mapping m
                                        WHERE m.channel_id = d.channel_id AND m.channel_name IS NOT NULL
                                        ORDER BY m.merge LIMIT 1) channel_name
                                 FROM timer_duplicate_done d
                                 JOIN searchtimer s ON s.id = d.searchtimer_id
                                WHERE et.searchtimer_id IS NULL
                                  AND coalesce(et.weekdays, 0) = 0
                                  -- wie is_timer_duplicate: fehlend = fehlend, mindestens ein geprüftes Feld mit Wert
                                  AND ((s.check_dups_title AND dup_text(em.title) IS NOT NULL)
                                       OR (s.check_dups_short_text AND dup_text(em.short_text) IS NOT NULL)
                                       OR (s.check_dups_season AND em.season IS NOT NULL)
                                       OR (s.check_dups_episode AND em.episode IS NOT NULL))
                                  AND (NOT coalesce(s.check_dups_title, false) OR dup_text(d.title) IS NOT DISTINCT FROM dup_text(em.title))
                                  AND (NOT coalesce(s.check_dups_short_text, false) OR dup_text(d.short_text) IS NOT DISTINCT FROM dup_text(em.short_text))
                                  AND (NOT coalesce(s.check_dups_season, false) OR d.season IS NOT DISTINCT FROM em.season)
                                  AND (NOT coalesce(s.check_dups_episode, false) OR d.episode IS NOT DISTINCT FROM em.episode)
                                  AND NOT coalesce(d.channel_id = et.channel_id
                                                   AND (d.xmltv_event_id = et.event_id
                                                        OR (d.vdr_event_id = et.event_id
                                                            AND abs(d.start_time - et.start_time) < 43200)), false)
                                  AND NOT coalesce(d.channel_id = et.channel_id
                                                   AND (d.xmltv_event_id = em.xmltv_event_id
                                                        OR (d.vdr_event_id = em.vdr_event_id
                                                            AND abs(d.start_time - em.start_time) < 43200)), false)
                                ORDER BY d.start_time
                                LIMIT 1) dup ON true
            WHERE (et.pattern IS NULL OR length(et.pattern) = 0)
              and et.stop_time >= extract(epoch from now())
            order by start_time
        ) timer
    INTO result;

    return result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION channel_id_by_name(name text) RETURNS text AS $$
    SELECT cm.channel_id
    FROM channel_mapping cm
    WHERE cm.channel_name = name
    ORDER BY cm.channel_number NULLS LAST, cm.channel_id
    LIMIT 1;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION timer_gui_channel(p_channel_id text, p_channel_name text, p_current text) RETURNS text AS $$
    SELECT CASE
        WHEN p_channel_id IS NOT NULL AND p_channel_id <> ''
             AND EXISTS (SELECT 1 FROM channel_mapping cm WHERE cm.channel_id = p_channel_id AND cm.source = 'vdr')
            THEN p_channel_id
        WHEN p_current IS NOT NULL AND p_channel_id = p_current
            THEN p_current
        WHEN p_current IS NOT NULL
             AND EXISTS (SELECT 1 FROM channel_mapping cm WHERE cm.channel_id = p_current AND cm.channel_name = p_channel_name)
            THEN p_current
        ELSE channel_id_by_name(p_channel_name)
    END;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION timer_gui_times_fixed(cur timers, new_start bigint, new_stop bigint) RETURNS boolean AS $$
    SELECT CASE WHEN cur.id IS NULL THEN true
                ELSE cur.times_fixed
                     OR (cur.start_time / 60, cur.stop_time / 60) IS DISTINCT FROM (new_start / 60, new_stop / 60)
           END;
$$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE procedure update_timer_gui(timer text) AS $$
DECLARE
    newValues record;
    cur timers%rowtype;
    newVdrId INT;
    vdrFileName TEXT;
    tgtChannel TEXT;
    tgtDay BIGINT;
    tgtFirstDay BIGINT;
    deletedId INT;
BEGIN
    SELECT id, flags, channel_id, channel_name, vdr, filename, weekdays, day, start_time,  stop_time, start,  stop,  priority, lifetime, event_id
    INTO newValues
    FROM json_table(timer, '$[*]'
        COLUMNS (
                id            INT    PATH '$.id',
                flags         INT    PATH '$.flags',
                channel_id    TEXT   PATH '$.channel_id',
                channel_name  TEXT   PATH '$.channel_name',
                vdr           TEXT   PATH '$.vdr',
                filename      TEXT   PATH '$.filename',
                weekdays      int    PATH '$.weekdays',
                day           BIGINT PATH '$.day',
                start_time    BIGINT PATH '$.start_time',
                stop_time     BIGINT PATH '$.stop_time',
                start         INT    PATH '$.start',
                stop          INT    PATH '$.stop',
                priority      INT    PATH '$.priority',
                lifetime      INT    PATH '$.lifetime',
                event_id      INT    PATH '$.event_id'
          )
    );

    vdrFileName := replace(newValues.fileName, ':', '|');
    tgtDay := case when newValues.weekdays = 0 then newValues.day else 0 end;
    tgtFirstDay := case when newValues.weekdays > 0 then newValues.day else 0 end;

    SELECT id INTO newVdrId FROM vdrs WHERE name = newValues.vdr;
    IF newVdrId IS NULL THEN
        RAISE EXCEPTION 'update_timer_gui: unknown VDR %', newValues.vdr;
    END IF;

    IF newValues.id != 0 THEN
        SELECT * INTO cur FROM timers WHERE id = newValues.id FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'update_timer_gui: unknown timer %', newValues.id;
        END IF;
        tgtChannel := timer_gui_channel(newValues.channel_id, newValues.channel_name, cur.channel_id);
    ELSE
        tgtChannel := timer_gui_channel(newValues.channel_id, newValues.channel_name, null);
    END IF;

    SELECT id INTO deletedId
      FROM timers
     WHERE vdr_id = newVdrId AND status = 'D' AND id <> newValues.id
       AND channel_id IS NOT DISTINCT FROM tgtChannel AND day IS NOT DISTINCT FROM tgtDay
       AND start IS NOT DISTINCT FROM newValues.start AND stop IS NOT DISTINCT FROM newValues.stop
       AND weekdays IS NOT DISTINCT FROM newValues.weekdays;

    IF deletedId IS NOT NULL THEN
        UPDATE timers SET
            flags = newValues.flags,
            filename = vdrFileName,
            start_time = newValues.start_time,
            stop_time = newValues.stop_time,
            first_day = tgtFirstDay,
            priority = newValues.priority,
            lifetime = newValues.lifetime,
            searchtimer_id = coalesce(cur.searchtimer_id, searchtimer_id),
            event_id = coalesce(cur.event_id, nullif(newValues.event_id, 0), event_id),
            pattern = coalesce(cur.pattern, pattern),
            aux = coalesce(cur.aux, aux),
            times_fixed = timer_gui_times_fixed(cur, newValues.start_time, newValues.stop_time),
            -- raw_data vorhanden: der Timer ist im VDR, also ändern statt neu anlegen
            status = CASE WHEN raw_data IS NULL THEN 'A' ELSE 'U' END
        WHERE id = deletedId;

        IF newValues.id != 0 THEN
            IF cur.status = 'A' AND cur.sent_at IS NULL THEN
                DELETE FROM timers WHERE id = newValues.id;
            ELSE
                UPDATE timers SET status = 'D' WHERE id = newValues.id;
            END IF;
        END IF;
        RETURN;
    END IF;

    IF newValues.id != 0 THEN
        IF newVdrId = cur.vdr_id OR (cur.status = 'A' AND cur.sent_at IS NULL) THEN
            UPDATE timers SET
                vdr_id = newVdrId,
                flags = newValues.flags,
                filename = vdrFileName,
                channel_id = tgtChannel,
                start_time = newValues.start_time,
                stop_time = newValues.stop_time,
                day = tgtDay,
                first_day = tgtFirstDay,
                start = newValues.start,
                stop = newValues.stop,
                weekdays = newValues.weekdays,
                priority = newValues.priority,
                lifetime = newValues.lifetime,
                times_fixed = timer_gui_times_fixed(cur, newValues.start_time, newValues.stop_time),
                status = CASE status WHEN 'A' THEN 'A' ELSE 'U' END
            WHERE id = newValues.id;
        ELSE
            UPDATE timers SET status = 'D' WHERE id = newValues.id;

            INSERT INTO timers (vdr_id, flags, channel_id, searchtimer_id, day, first_day, weekdays, event_id, start, stop, start_time, stop_time, priority, lifetime, fileName, pattern, aux, raw_data, times_fixed, status)
                VALUES (newVdrId,
                        newValues.flags,
                        tgtChannel,
                        cur.searchtimer_id,
                        tgtDay,
                        tgtFirstDay,
                        newValues.weekdays,
                        cur.event_id,
                        newValues.start,
                        newValues.stop,
                        newValues.start_time,
                        newValues.stop_time,
                        newValues.priority,
                        newValues.lifetime,
                        vdrFileName,
                        cur.pattern,
                        cur.aux,
                        null,
                        timer_gui_times_fixed(cur, newValues.start_time, newValues.stop_time),
                        'A');
        END IF;
    ELSE
        -- New timer
        INSERT INTO timers (flags, vdr_id, filename, channel_id, day, start_time, stop_time, start, stop,
                            first_day, weekdays, priority, lifetime, event_id, status)
            VALUES (newValues.flags,
                    newVdrId,
                    vdrFileName,
                    tgtChannel,
                    tgtDay,
                    newValues.start_time,
                    newValues.stop_time,
                    newValues.start,
                    newValues.stop,
                    tgtFirstDay,
                    newValues.weekdays,
                    newValues.priority,
                    newValues.lifetime,
                    nullif(newValues.event_id, 0),
                    'A');
    END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE function weekdays_to_text(input int)
    RETURNS text AS $$
DECLARE result text;
BEGIN
    IF get_bit(input::bit(8), 7) = 1 THEN result := 'M'; ELSE result := '-'; END IF;
    IF get_bit(input::bit(8), 6) = 1 THEN result := result || 'T'; ELSE result := result || '-'; END IF;
    IF get_bit(input::bit(8), 5) = 1 THEN result := result || 'W'; ELSE result := result || '-'; END IF;
    IF get_bit(input::bit(8), 4) = 1 THEN result := result || 'T'; ELSE result := result || '-'; END IF;
    IF get_bit(input::bit(8), 3) = 1 THEN result := result || 'F'; ELSE result := result || '-'; END IF;
    IF get_bit(input::bit(8), 2) = 1 THEN result := result || 'S'; ELSE result := result || '-'; END IF;
    IF get_bit(input::bit(8), 1) = 1 THEN result := result || 'S'; ELSE result := result || '-'; END IF;

    RETURN result;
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

CREATE OR REPLACE PROCEDURE update_margins(vdr TEXT, mstart INT, mstop INT) AS $$
BEGIN
    UPDATE vdrs
       SET margin_start = mstart,
           margin_stop  = mstop
    WHERE  name = vdr
      AND  (margin_start, margin_stop) IS DISTINCT FROM (mstart, mstop);
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION get_epg_data(tid integer) RETURNS text AS $$
DECLARE
    timer timers%rowtype;
    result text;
BEGIN
    SELECT * INTO timer FROM timers WHERE id = tid;

    SELECT json_build_object('start_time',  e.start_time,
                             'stop_time',   e.stop_time,
                             'title',       e.title,
                             'short_text',  e.short_text,
                             'description', e.description,
                             'timezone',    (SELECT tz from vdrs WHERE id = timer.vdr_id))
    INTO result
    FROM timer_epg_merge(timer.channel_id, timer.event_id, timer.start_time, timer.stop_time) e;

    RETURN result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION local_midnight(t bigint, tz text) RETURNS bigint AS $$
    SELECT extract(epoch from (date_trunc('day', to_timestamp(t) at time zone tz) at time zone tz))::bigint;
$$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION timer_event_times(p_vdr_id integer, p_flags integer, p_weekdays integer,
                                             p_event_start bigint, p_event_stop bigint, p_vps bigint,
                                             OUT start_time bigint, OUT stop_time bigint,
                                             OUT day bigint, OUT start integer, OUT stop integer) AS $$
DECLARE
    mstart integer;
    mstop  integer;
    vdrtz text;
BEGIN
    SELECT tz, coalesce(margin_start, 0), coalesce(margin_stop, 0) INTO vdrtz, mstart, mstop
    FROM vdrs
    WHERE id = p_vdr_id;

    IF coalesce(p_flags, 0) & 4 > 0 THEN
        IF coalesce(p_vps, 0) > 0 THEN
            start_time := p_vps;
            stop_time := p_vps + (p_event_stop - p_event_start);
        ELSE
            start_time := p_event_start;
            stop_time := p_event_stop;
        END IF;
    ELSE
        start_time := p_event_start - mstart * 60;
        stop_time := p_event_stop + mstop * 60;
    END IF;

    IF coalesce(p_weekdays, 0) = 0 THEN
        day := local_midnight(start_time, vdrtz);
    END IF;

    start := date_part('hours', timezone(vdrtz, to_timestamp(start_time))) * 100 +
             date_part('minutes', timezone(vdrtz, to_timestamp(start_time)));
    stop :=  date_part('hours', timezone(vdrtz, to_timestamp(stop_time))) * 100 +
             date_part('minutes', timezone(vdrtz, to_timestamp(stop_time)));
END;
$$ LANGUAGE plpgsql STABLE;

CREATE OR REPLACE FUNCTION timer_vps_change() RETURNS trigger AS $$
DECLARE
    event_start_time bigint;
    event_stop_time bigint;
    event_vps bigint;
    t record;
BEGIN
    IF NEW.status IN ('V', 'X') THEN
        RETURN NEW;
    END IF;

    IF TG_OP = 'UPDATE'
       AND (NEW.vdr_id, NEW.flags, NEW.channel_id, NEW.day, NEW.first_day, NEW.weekdays, NEW.start, NEW.stop,
            NEW.start_time, NEW.stop_time, NEW.priority, NEW.lifetime, NEW.filename, NEW.pattern, NEW.aux, NEW.status)
           IS DISTINCT FROM
           (OLD.vdr_id, OLD.flags, OLD.channel_id, OLD.day, OLD.first_day, OLD.weekdays, OLD.start, OLD.stop,
            OLD.start_time, OLD.stop_time, OLD.priority, OLD.lifetime, OLD.filename, OLD.pattern, OLD.aux, OLD.status)
    THEN
        NEW.version := OLD.version + 1;
    END IF;

    IF TG_OP = 'INSERT' AND coalesce(NEW.flags, 0) & 4 = 0 THEN
        RETURN NEW;
    END IF;

    IF TG_OP = 'INSERT' OR (NEW.flags & 4 <> OLD.flags & 4) OR OLD.flags IS NULL OR OLD.event_id IS NULL
    THEN
        IF NEW.event_id IS NULL OR NEW.event_id = 0 THEN
            RETURN NEW;
        END IF;

        SELECT em.start_time, em.stop_time, ve.vps INTO event_start_time, event_stop_time, event_vps
        FROM epg_merge em
        LEFT JOIN LATERAL (SELECT v.vps FROM vdr_epg v
                            WHERE v.channel_id = em.channel_id AND v.event_id = em.vdr_event_id
                            ORDER BY abs(v.start_time - em.start_time)
                            LIMIT 1) ve ON true
        WHERE (NEW.event_id = em.vdr_event_id OR NEW.event_id = em.xmltv_event_id)
          AND em.channel_id = NEW.channel_id
        ORDER BY abs(em.start_time - coalesce(NEW.start_time, em.start_time))
        LIMIT 1;

        IF NOT FOUND THEN
            RETURN NEW;
        END IF;

        SELECT * INTO t FROM timer_event_times(NEW.vdr_id, NEW.flags, NEW.weekdays, event_start_time, event_stop_time, event_vps);
        NEW.start_time := t.start_time;
        NEW.stop_time := t.stop_time;
        IF coalesce(NEW.weekdays, 0) = 0 THEN
            NEW.day := t.day;
        END IF;
        NEW.start := t.start;
        NEW.stop := t.stop;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION epg_merge_channelgroup() RETURNS trigger AS $$
BEGIN
    SELECT max(em.channel_group)
      INTO NEW.channel_group
      FROM channel_mapping em
     WHERE em.channel_id = NEW.channel_id
       AND em.channel_group IS NOT NULL;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION get_vdrchannel_xmltv_mapping() RETURNS text AS $$
DECLARE
    result text;
BEGIN
    select json_agg(a.*) into result from (
          WITH channels AS (SELECT DISTINCT ON (channel_id) channel_id, channel_name, channel_group, channel_number
                              FROM vdr_channels
                             WHERE channel_number > 0
                             ORDER BY channel_id, channel_number),
               CTE as (SELECT vc.channel_id, json_agg(json_build_object('display_name', xc.display_name, 'ext_id', cm.ext_id, 'source', cm.source, 'merge', cm.merge) ORDER BY cm.merge) FILTER (WHERE cm.ext_id IS NOT NULL) xmltv
                       FROM channels vc
                       LEFT JOIN channel_mapping cm ON cm.channel_id = vc.channel_id and cm.source <> 'vdr'
                       LEFT JOIN xmltv_channel xc ON xc.source = cm.source AND xc.ext_id = cm.ext_id
                       GROUP BY vc.channel_id)
          SELECT vc.channel_name, cte.channel_id, vc.channel_group, vc.channel_number, cte.xmltv
          FROM CTE, channels vc
          WHERE cte.channel_id = vc.channel_id
          ORDER BY vc.channel_number, vc.channel_id) a;

    RETURN result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure update_channel_mapping(map1 text, map2 text) AS $$
DECLARE
    channelName    TEXT;
    channelId      TEXT;
    channelGroup   TEXT;
    channelNumber  INTEGER;
    mc             RECORD;
    count          INTEGER;
    old_pairs      JSONB;
BEGIN
    -- read map 1: Channel configuration
    SELECT cName, cId, cGroup, cNumber into channelName, channelId, channelGroup, channelNumber
    FROM json_table(map1, '$[*]'
        COLUMNS (
            cName    TEXT PATH '$.channel_name',
            cId      TEXT PATH '$.channel_id',
            cGroup   TEXT PATH '$.channel_group',
            cNumber  INT  PATH '$.channel_number'
          )
         );

    SELECT jsonb_agg(jsonb_build_array(source, ext_id)) INTO old_pairs
      FROM channel_mapping
     WHERE channel_id = channelId
       AND source <> 'vdr';

    UPDATE channel_mapping
       SET status = 0
     WHERE channel_id = channelId
      AND  source <> 'vdr';

    -- loop over map 2: mapping configuration
    FOR mc IN SELECT extId, source, merge
                FROM json_table(map2, '$[*]'
                    COLUMNS (
                        extId    TEXT PATH '$.ext_id',
                        source   TEXT PATH '$.source',
                        merge    INT  PATH '$.merge'
                      )
                     )
    LOOP
        SELECT count(*) into count FROM channel_mapping cm
         WHERE cm.channel_id = channelId
          AND  cm.ext_id = mc.extId
          AND  cm.source = mc.source;

        IF count > 0 THEN
            -- only update merge
            UPDATE channel_mapping
               SET merge = mc.merge, status = 3
             WHERE channel_id = channelId
              AND  ext_id = mc.extId
              AND  source = mc.source;
        ELSE
            -- insert a new entry
            INSERT INTO channel_mapping (ext_id,
                                                channel_id,
                                                channel_number,
                                                channel_group,
                                                source,
                                                merge,
                                                channel_name,
                                                status)
                        values (mc.extId,
                                channelId,
                                channelNumber,
                                channelGroup,
                                mc.source,
                                mc.merge,
                                channelName,
                                3)
            ON CONFLICT DO NOTHING
            ;
        END IF;
    END LOOP;

    -- delete old entries
    DELETE FROM channel_mapping
    WHERE status = 0
     AND  channel_id = channelId
     AND  source <> 'vdr';

    FOR mc IN SELECT DISTINCT p.source, p.ext_id
                FROM (SELECT o->>0 source, o->>1 ext_id
                        FROM jsonb_array_elements(coalesce(old_pairs, '[]'::jsonb)) o
                      UNION
                      SELECT source, ext_id FROM channel_mapping
                       WHERE channel_id = channelId AND source <> 'vdr') p
    LOOP
        CALL update_xmltv_epg_channel_ids(mc.source, mc.ext_id);
    END LOOP;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION get_channel_mapping_export() RETURNS text AS $$
DECLARE
    result TEXT;
    c      RECORD;
    lcg    TEXT;
    lcn    TEXT;
BEGIN
    lcg := '';
    lcn := '';
    result := '';

    FOR c IN SELECT cm.source, cm.ext_id, cm.merge, vc.channel_id, vc.channel_name, vc.channel_group
             FROM (SELECT DISTINCT ON (channel_id) channel_id, channel_name, channel_group, channel_number
                     FROM vdr_channels
                    ORDER BY channel_id, channel_number) vc
             JOIN channel_mapping cm ON cm.channel_id = vc.channel_id
             WHERE cm.source <> 'vdr'
             ORDER BY vc.channel_number, vc.channel_id, cm.merge
    LOOP
        IF lcg <> c.channel_group THEN
            result := result || chr(10) || chr(10);

            -- add channel group header
            result := result || '// ================================================' || chr(10);
            result := result || '// Kanalgruppe: ' || c.channel_group || chr(10);
            result := result || '// ================================================' || chr(10);

            lcg = c.channel_group;
        END IF;

        IF lcn <> c.channel_name THEN
            result := result || chr(10);

            -- add channel name
            result := result || '// ------------------------------------------------' || chr(10);
            result := result || '// Kanal: ' || c.channel_name || chr(10);
            result := result || '// ------------------------------------------------' || chr(10);

            lcn := c.channel_name;
        END IF;

        -- add mapping
        result := result || c.source || ':' || c.ext_id || ':' || c.merge || ' = ' || c.channel_id || chr(10);
    END LOOP;

    RETURN regexp_replace(result, E'(^[\\n\\r]+)|([\\n\\r]+$)', '', 'g' ) || chr(10);
END;
$$ LANGUAGE plpgsql;

-- Vergleicht die von einem VDR gemeldeten Event-IDs (collectedepg) mit epg_merge und liefert die vier Listen
-- zeilenweise: eine Zeile je Liste und Kanal (list 1 bis 4, siehe classify_event_ids). So kann der Server die Antwort
-- an den VDR beim Lesen aufbauen, ohne das ganze, mehrere zehn MB große JSON auf einmal im Speicher zu halten.
CREATE OR REPLACE FUNCTION classify_event_ids_rows(p_input jsonb)
    RETURNS TABLE (
                      list       integer,
                      channel_id text,
                      j          jsonb
                  )
AS $$
WITH input AS (
    SELECT DISTINCT e.key AS channel_id, (v.value #>> '{}')::int AS id
    FROM jsonb_each(p_input) AS e(key, value),
         jsonb_array_elements(CASE WHEN jsonb_typeof(e.value) = 'array' THEN e.value ELSE '[]'::jsonb END) AS v(value)
    WHERE jsonb_typeof(v.value) = 'number'
      AND (v.value #>> '{}') ~ '^[0-9]{1,10}$'
      AND (v.value #>> '{}')::bigint <= 2147483647
),
     -- 1. xmltv_event_id nicht in der Parameterliste, xmltv NOT NULL, vdr NULL
     l1 AS (
         SELECT m.channel_id,
                jsonb_agg(jsonb_build_object('title', coalesce(m.title, ''),
                                             'duration', m.stop_time - m.start_time,
                                             'event_id', coalesce(m.vdr_event_id, 0),
                                             'start_time', m.start_time,
                                             'description', coalesce(m.description, ''),
                                             'short_text', coalesce(m.short_text, ''),
                                             'parental_rating', coalesce(m.parental_rating, 0),
                                             'xmltv_event_id', coalesce(m.xmltv_event_id, 0),
                                             'aux', coalesce(m.aux, ''))
                          ORDER BY m.xmltv_event_id) AS j
         FROM epg_merge m
         WHERE m.channel_id IN (SELECT jsonb_object_keys(p_input))
           AND m.xmltv_event_id IS NOT NULL
           AND m.vdr_event_id IS NULL
           -- bereits beendete Sendungen nicht nachliefern (epg_merge enthält noch die letzte Stunde)
           AND m.stop_time > extract(epoch from now())
           AND NOT EXISTS (SELECT 1 FROM input i
                           WHERE i.channel_id = m.channel_id
                             AND i.id = m.xmltv_event_id)
         GROUP BY m.channel_id
     ),
     -- 2. Parameterwerte > 0xFFFF, die nicht als xmltv_event_id in der Tabelle stehen
     l2 AS (
         SELECT i.channel_id, jsonb_agg(i.id ORDER BY i.id) AS j
         FROM input i
         WHERE i.id > 65535
           AND NOT EXISTS (SELECT 1 FROM epg_merge m
                           WHERE m.channel_id = i.channel_id
                             AND m.xmltv_event_id = i.id)
         GROUP BY i.channel_id
     ),
     -- 3. Parameterwerte (xmltv), für die es eine Zeile mit vdr UND xmltv NOT NULL gibt
     l3 AS (
         SELECT m.channel_id,
                jsonb_agg(jsonb_build_object('vdr_event_id',   coalesce(m.vdr_event_id, 0),
                                             'xmltv_event_id', coalesce(m.xmltv_event_id, 0))
                          ORDER BY m.xmltv_event_id) AS j
         FROM input i
                  JOIN epg_merge m
                       ON m.channel_id = i.channel_id
                           AND m.xmltv_event_id = i.id
         WHERE i.id > 65535
           AND m.vdr_event_id IS NOT NULL
         GROUP BY m.channel_id
     ),
     -- 4. Parameterwerte (vdr). Im Idealfall ist diese Liste leer. Sie sollte nur gefüllt werden,
     --                          wenn der VDR selbst keinen EPG Scan macht.
     l4 AS (
         SELECT m.channel_id,
                jsonb_agg(jsonb_build_object('title', coalesce(m.title, ''),
                                             'duration', m.stop_time - m.start_time,
                                             'event_id', m.vdr_event_id,
                                             'start_time', m.start_time,
                                             'description', coalesce(m.description, ''),
                                             'short_text', coalesce(m.short_text, ''),
                                             'parental_rating', coalesce(m.parental_rating, 0),
                                             'xmltv_event_id', coalesce(m.xmltv_event_id, 0),
                                             'aux', coalesce(m.aux, ''))
                          ORDER BY m.vdr_event_id) AS j
         FROM epg_merge m
         WHERE m.channel_id IN (SELECT jsonb_object_keys(p_input))
           AND m.vdr_event_id IS NOT NULL
           AND m.stop_time > extract(epoch from now())
           AND NOT EXISTS (SELECT 1 FROM input i
                           WHERE i.channel_id = m.channel_id
                             AND i.id = m.vdr_event_id)
         GROUP BY m.channel_id
     )
SELECT 1, channel_id, j FROM l1
UNION ALL
SELECT 2, channel_id, j FROM l2
UNION ALL
SELECT 3, channel_id, j FROM l3
UNION ALL
SELECT 4, channel_id, j FROM l4
$$ LANGUAGE sql STABLE;

-- Die vier Listen aus classify_event_ids_rows als je ein JSON-Objekt (Kanal -> Array).
CREATE OR REPLACE FUNCTION classify_event_ids(p_input jsonb)
    RETURNS TABLE (
                      epg_new_xmltv          jsonb, -- Liste 1
                      epg_unknown_xmltv      jsonb, -- Liste 2
                      epg_xmltv_vdr          jsonb, -- Liste 3
                      epg_new_vdr            jsonb  -- Liste 4
                  )
AS $$
SELECT
    COALESCE(jsonb_object_agg(r.channel_id, r.j) FILTER (WHERE r.list = 1), '{}'::jsonb),
    COALESCE(jsonb_object_agg(r.channel_id, r.j) FILTER (WHERE r.list = 2), '{}'::jsonb),
    COALESCE(jsonb_object_agg(r.channel_id, r.j) FILTER (WHERE r.list = 3), '{}'::jsonb),
    COALESCE(jsonb_object_agg(r.channel_id, r.j) FILTER (WHERE r.list = 4), '{}'::jsonb)
FROM classify_event_ids_rows(p_input) r
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION is_nonempty_array(x jsonb) RETURNS boolean AS $$
    SELECT CASE WHEN jsonb_typeof(x) = 'array' THEN jsonb_array_length(x) > 0 ELSE false END;
$$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE FUNCTION epg_search_comparator(type integer, exclude boolean, match_case boolean) RETURNS text AS $$
BEGIN
    CASE type
        WHEN 1 THEN
            RETURN CASE WHEN exclude THEN '<>' ELSE '=' END;
        WHEN 2 THEN
            RETURN CASE WHEN exclude THEN 'NOT LIKE' ELSE 'LIKE' END;
        WHEN 3 THEN
            IF match_case THEN
                RETURN CASE WHEN exclude THEN '!~' ELSE '~' END;
            END IF;
            RETURN CASE WHEN exclude THEN '!~*' ELSE '~*' END;
        ELSE
            RETURN '';
    END CASE;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION epg_text_search_part(field text, str text, str_type integer, match_case boolean, exclude boolean) RETURNS text AS $$
BEGIN
    IF coalesce(str, '') = '' THEN
        RETURN '';
    END IF;

    IF str_type = 2 THEN
        str := '%' || replace(replace(replace(str, '\', '\\'), '%', '\%'), '_', '\_') || '%';
    END IF;

    IF coalesce(match_case, false) OR str_type = 3 THEN
        RETURN format(' AND coalesce(%s, '''') %s %L' || chr(10),
                      field,
                      epg_search_comparator(str_type, exclude, coalesce(match_case, false)),
                      str);
    END IF;

    RETURN format(' AND coalesce(upper(%s), '''') %s upper(%L)' || chr(10),
                  field,
                  epg_search_comparator(str_type, exclude, false),
                  str);
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION epg_text_search_condition(field text, str text, str_exclude text, str_type integer, str_exclude_type integer, str_case boolean, str_exclude_case boolean) RETURNS text AS $$
BEGIN
    RETURN epg_text_search_part(field, str, str_type, str_case, false)
        || epg_text_search_part(field, str_exclude, str_exclude_type, str_exclude_case, true);
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION epg_text_search_season(season_text text, episode_text text) RETURNS text AS $$
DECLARE
    result text := '';

    season_from text;
    season_to text;
    episode_from text;
    episode_to text;
BEGIN
    SELECT trim(SPLIT_PART(season_text, '-',1)),
           trim(SPLIT_PART(season_text, '-',2)),
           trim(SPLIT_PART(episode_text, '-',1)),
           trim(SPLIT_PART(episode_text, '-',2))
    INTO season_from, season_to, episode_from, episode_to;

    IF length(season_from) > 0 AND length(season_to) = 0 AND strpos(season_text, '-') = 0 THEN
        result := result || format(' AND season = %s', season_from::integer) || chr(10);
    END IF;

    IF length(season_from) > 0 AND length(season_to) = 0 AND strpos(season_text, '-') > 0 THEN
        result := result || format(' AND season >= %s', season_from::integer) || chr(10);
    END IF;

    IF length(season_from) = 0 AND length(season_to) > 0 AND strpos(season_text, '-') > 0 THEN
        result := result || format(' AND season <= %s', season_to::integer) || chr(10);
    END IF;

    IF length(season_from) > 0 AND length(season_to) > 0 AND strpos(season_text, '-') > 0 THEN
        result := result || format(' AND season >= %s', season_from::integer)
                         || format(' AND season <= %s', season_to::integer) || chr(10);
    END IF;

    IF length(episode_from) > 0 AND length(episode_to) = 0 AND strpos(episode_text, '-') = 0 THEN
        result := result || format(' AND episode = %s', episode_from::integer) || chr(10);
    END IF;

    IF length(episode_from) > 0 AND length(episode_to) = 0 AND strpos(episode_text, '-') > 0 THEN
        result := result || format(' AND episode >= %s', episode_from::integer) || chr(10);
    END IF;

    IF length(episode_from) = 0 AND length(episode_to) > 0 AND strpos(episode_text, '-') > 0 THEN
        result := result || format(' AND episode <= %s', episode_to::integer) || chr(10);
    END IF;

    IF length(episode_from) > 0 AND length(episode_to) > 0 AND strpos(episode_text, '-') > 0 THEN
        result := result || format(' AND episode >= %s', episode_from::integer)
                      || format(' AND episode <= %s', episode_to::integer) || chr(10);
    END IF;

    return result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION epg_text_search_day_time(day jsonb, time_from_from time, time_from_to time, time_to_from time, time_to_to time, vdrtz text) RETURNS text AS $$
DECLARE
    result text := '';
BEGIN
    IF is_nonempty_array(day) THEN
        result := result || format(' AND %L::jsonb ? to_char(to_timestamp(start_time) at time zone %L, ''dy'')', day, vdrtz) || chr(10);
    END IF;

    -- start
    IF time_from_from IS NOT NULL OR time_from_to IS NOT NULL THEN
        result := result || 'AND (';

        IF time_from_from IS NOT NULL THEN
            result := result || format('(to_timestamp(start_time) at time zone %L)::time >= %L::time', vdrtz, time_from_from);

            IF time_from_to IS NOT NULL THEN
                IF time_from_from <= time_from_to THEN
                    result := result || ' AND ';
                ELSE
                    result := result || ' OR ';
                END IF;
            END IF;
        END IF;

        IF time_from_to IS NOT NULL THEN
            result := result || format('(to_timestamp(start_time) at time zone %L)::time <= %L::time', vdrtz, time_from_to);
        END IF;

        result := result || ')' || chr(10);
    END IF;

    -- stop
    IF time_to_from IS NOT NULL OR time_to_to IS NOT NULL THEN
        result := result || 'AND (';

        IF time_to_from IS NOT NULL THEN
            result := result || format('(to_timestamp(stop_time) at time zone %L)::time >= %L::time', vdrtz, time_to_from);

            IF time_to_to IS NOT NULL THEN
                IF time_to_from <= time_to_to THEN
                    result := result || ' AND ';
                ELSE
                    result := result || ' OR ';
                END IF;
            END IF;
        END IF;

        IF time_to_to IS NOT NULL THEN
            result := result || format('(to_timestamp(stop_time) at time zone %L)::time <= %L::time', vdrtz, time_to_to);
        END IF;

        result := result || ')' || chr(10);
    END IF;

    return result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION epg_text_search_channel(channel jsonb, channel_exclude jsonb) RETURNS text AS $$
DECLARE
    result text := '';
BEGIN
    IF is_nonempty_array(channel) THEN
        result := result || format(' AND %L::jsonb ? channel_id', channel) || chr(10);
    END IF;

    IF is_nonempty_array(channel_exclude) THEN
        result := result || format(' AND NOT %L::jsonb ? channel_id', channel_exclude) || chr(10);
    END IF;

    return result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION epg_text_search_channel_group(channel_group jsonb, channel_group_exclude jsonb) RETURNS text AS $$
DECLARE
    result text := '';
BEGIN
    IF is_nonempty_array(channel_group) THEN
        result := result || format(' AND %L::jsonb ? channel_group', channel_group) || chr(10);
    END IF;

    IF is_nonempty_array(channel_group_exclude) THEN
        result := result || format(' AND (channel_group IS NULL OR NOT %L::jsonb ? channel_group)', channel_group_exclude) || chr(10);
    END IF;

    return result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION epg_text_search_category(cat jsonb, cat_exclude jsonb, cat_all bool, cat_exclude_all bool) RETURNS text AS $$
DECLARE
    result text := '';
BEGIN
    IF is_nonempty_array(cat) THEN
        IF cat_all THEN
            result := result || format(' AND cardinality(category) > 0 AND %L::jsonb ?& category::text[]', cat) || chr(10);
        ELSE
            result := result || format(' AND %L::jsonb ?| category::text[]', cat) || chr(10);
        END IF;
    END IF;

    IF is_nonempty_array(cat_exclude) THEN
        IF cat_exclude_all THEN
            result := result || format(' AND (coalesce(cardinality(category), 0) = 0 OR NOT %L::jsonb ?& category::text[])', cat_exclude) || chr(10);
        ELSE
            result := result || format(' AND (category IS NULL OR NOT %L::jsonb ?| category::text[])', cat_exclude) || chr(10);
        END IF;
    END IF;

    return result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION epg_search_compile(search record) RETURNS text AS $$
DECLARE
    result text := null;
    vdrtz text;
BEGIN
    -- get vdr time zone
    SELECT tz INTO vdrtz FROM vdrs where id = search.vdr_id;

    -- title
    result := 'SELECT * FROM epg_merge WHERE stop_time > extract(epoch from now())' || chr(10);
    result := result || epg_text_search_condition('title', search.title, search.title_exclude, search.title_type, search.title_exclude_type, search.title_case, search.title_exclude_case);

    -- short_text
    result := result || epg_text_search_condition('short_text', search.shorttext, search.shorttext_exclude, search.shorttext_type, search.shorttext_exclude_type, search.shorttext_case, search.shorttext_exclude_case);

    -- description
    result := result || epg_text_search_condition('description', search.description, search.description_exclude, search.description_type, search.description_exclude_type, search.description_case, search.description_exclude_case);

    -- season/episode
    result := result || epg_text_search_season(search.search_season, search.search_episode);

    -- keine Serie: weder Staffel noch Folge
    IF coalesce(search.no_series, false) THEN
        result := result || ' AND season IS NULL AND episode IS NULL' || chr(10);
    END IF;

    -- FSK ab: nur Sendungen mit mindestens dieser Altersfreigabe (ohne Freigabe: kein Treffer)
    IF search.fsk IS NOT NULL AND search.fsk > 0 THEN
        result := result || format(' AND parental_rating >= %s', search.fsk::integer) || chr(10);
    END IF;

    -- date/time
    result := result || epg_text_search_day_time(search.search_days, search.search_time_from_from, search.search_time_from_to, search.search_time_to_from, search.search_time_to_to, vdrtz);

    -- channel
    result := result || epg_text_search_channel(search.channel_id, search.channel_exclude);

    -- channel group
    result := result || epg_text_search_channel_group(search.channel_group, search.channel_group_exclude);

    -- category
    result := result || epg_text_search_category(search.search_category, search.search_category_exclude, search.search_category_all, search.search_category_exclude_all);

    -- only VDR EPG
    IF search.only_vdr IS NOT NULL AND search.only_vdr THEN
        result := result || ' AND vdr_event_id IS NOT NULL' || chr(10);
    END IF;

    return result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION search_condition_compiler() RETURNS trigger AS $$
BEGIN
    NEW.compiled := epg_search_compile(NEW);

    IF (TG_OP = 'INSERT' OR NEW.compiled IS DISTINCT FROM OLD.compiled)
       AND current_setting('extepg.dry_run', true) IS DISTINCT FROM 'on' THEN
        NEW.hits := searchtimer_hits(NEW.compiled);
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION searchtimer_hits(compiled text) RETURNS bigint AS $$
BEGIN
    IF compiled IS NULL THEN
        RETURN 0;
    END IF;

    RETURN (SELECT count(*) FROM guard_dynamic_select_epg_merge(compiled));
EXCEPTION WHEN others THEN
    RAISE WARNING 'searchtimer_hits: %', SQLERRM;
    RETURN -1;
END;
$$ LANGUAGE plpgsql;

-- Timer eines Such-Timers, die nicht mehr zu ihm passen (z.B. nach einer Änderung der Suchkriterien):
-- - der Such-Timer gehört inzwischen zu einem anderen VDR, oder
-- - die Sendung des Timers (timer_epg_merge) ist kein Treffer der Suche mehr.
-- Nur künftige Einzeltimer, die nicht gerade gelöscht werden. Timer ohne gefundene Sendung lassen sich nicht prüfen
-- und zählen nicht. Die Suche jedes Such-Timers läuft dafür einmal, ein ungültiger Suchausdruck wird übersprungen.
CREATE OR REPLACE FUNCTION get_searchtimer_mismatch_timers() RETURNS integer[] AS $$
DECLARE
    s       record;
    hits    text[];
    ids     integer[];
    result  integer[] := '{}';
BEGIN
    FOR s IN SELECT st.id, st.vdr_id, st.compiled
               FROM searchtimer st
              WHERE EXISTS (SELECT 1 FROM timers t
                             WHERE t.searchtimer_id = st.id
                               AND t.status <> 'D'
                               AND coalesce(t.weekdays, 0) = 0
                               AND t.stop_time >= extract(epoch from now()))
    LOOP
        BEGIN
            hits := '{}';
            IF s.compiled IS NOT NULL THEN
                SELECT coalesce(array_agg(r.channel_id || '|' || r.start_time), '{}') INTO hits
                  FROM guard_dynamic_select_epg_merge(s.compiled) r;
            END IF;

            SELECT array_agg(t.id) INTO ids
              FROM timers t
              LEFT JOIN LATERAL (SELECT e.channel_id, e.start_time
                                   FROM timer_epg_merge(t.channel_id, t.event_id, t.start_time, t.stop_time) e) em ON true
             WHERE t.searchtimer_id = s.id
               AND t.status <> 'D'
               AND coalesce(t.weekdays, 0) = 0
               AND t.stop_time >= extract(epoch from now())
               AND (t.vdr_id IS DISTINCT FROM s.vdr_id
                    OR (em.channel_id IS NOT NULL AND NOT (em.channel_id || '|' || em.start_time) = ANY (hits)));

            result := result || coalesce(ids, '{}');
        EXCEPTION WHEN others THEN
            RAISE WARNING 'get_searchtimer_mismatch_timers: search timer %: %', s.id, SQLERRM;
        END;
    END LOOP;

    RETURN result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION get_searchtimer() RETURNS text AS $$
DECLARE
    result text;
BEGIN
    select json_agg(t) from (
            select id,
                   name,

                   channel_id,
                   channel_exclude,
                   channel_group,
                   channel_group_exclude,

                   title,
                   title_type,
                   title_case,
                   title_exclude,
                   title_exclude_type,
                   title_exclude_case,

                   shorttext,
                   shorttext_type,
                   shorttext_case,
                   shorttext_exclude,
                   shorttext_exclude_type,
                   shorttext_exclude_case,

                   description,
                   description_type,         -- exact, contains, regex
                   description_case,
                   description_exclude,
                   description_exclude_type, -- exact, contains, regex
                   description_exclude_case,

                   search_season,
                   search_episode,
                   fsk,

                   search_days,
                   search_time_from_from,
                   search_time_from_to,
                   search_time_to_from,
                   search_time_to_to,

                   check_dups_title,
                   check_dups_short_text,
                   check_dups_season,
                   check_dups_episode,

                   search_category,
                   search_category_exclude,
                   search_category_all,
                   search_category_exclude_all,

                   enabled,
                   active,
                   vps,
                   only_vdr,
                   no_series,
                   priority,
                   lifetime,

                   vdr_id,
                   (select name from vdrs where id = vdr_id) vdr_name,
                   coalesce(hits, 0) hits
            from searchtimer
        ) t
    into result;

    return result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure update_searchtimer(timer text) AS $$
DECLARE
    newValues record;

BEGIN
    SELECT id, name, vdr_id, vdr_name, channel_id, channel_exclude, channel_group, channel_group_exclude,
            title, title_type, title_case, title_exclude,  title_exclude_type, title_exclude_case,
            shorttext, shorttext_type, shorttext_case, shorttext_exclude, shorttext_exclude_type, shorttext_exclude_case,
            description, description_type, description_case, description_exclude, description_exclude_type, description_exclude_case,
            search_season, search_episode, fsk, search_days, search_time_from_from, search_time_from_to, search_time_to_from, search_time_to_to,
            check_dups_title, check_dups_short_text, check_dups_season, check_dups_episode,
            enabled, active, vps, only_vdr, no_series, priority, lifetime, search_category, search_category_exclude, search_category_all, search_category_exclude_all
    INTO newvalues
    FROM json_table(timer, '$[*]'
        COLUMNS (
            id                          INT     PATH '$.id',
            name                        TEXT    PATH '$.name',
            vdr_id                      INT     PATH '$.vdr_id',
            vdr_name                    TEXT    PATH '$.vdr_name',
            channel_id                  JSONB   PATH '$.channel_id',
            channel_exclude             JSONB   PATH '$.channel_exclude',
            channel_group               JSONB   PATH '$.channel_group',
            channel_group_exclude       JSONB   PATH '$.channel_group_exclude',
            title                       TEXT    PATH '$.title',
            title_type                  INT     PATH '$.title_type',
            title_case                  BOOL    PATH '$.title_case',
            title_exclude               TEXT    PATH '$.title_exclude',
            title_exclude_type          INT     PATH '$.title_exclude_type',
            title_exclude_case          BOOL    PATH '$.title_exclude_case',
            shorttext                   TEXT    PATH '$.shorttext',
            shorttext_type              INT     PATH '$.shorttext_type',
            shorttext_case              BOOL    PATH '$.shorttext_case',
            shorttext_exclude           TEXT    PATH '$.shorttext_exclude',
            shorttext_exclude_type      INT     PATH '$.shorttext_exclude_type',
            shorttext_exclude_case      BOOL    PATH '$.shorttext_exclude_case',
            description                 TEXT    PATH '$.description',
            description_type            INT     PATH '$.description_type',
            description_case            BOOL    PATH '$.description_case',
            description_exclude         TEXT    PATH '$.description_exclude',
            description_exclude_type    INT     PATH '$.description_exclude_type',
            description_exclude_case    BOOL    PATH '$.description_exclude_case',
            search_season               TEXT    PATH '$.search_season',
            search_episode              TEXT    PATH '$.search_episode',
            fsk                         INT     PATH '$.fsk',
            search_days                 JSONB   PATH '$.search_days',
            search_time_from_from       TIME    PATH '$.search_time_from_from',
            search_time_from_to         TIME    PATH '$.search_time_from_to',
            search_time_to_from         TIME    PATH '$.search_time_to_from',
            search_time_to_to           TIME    PATH '$.search_time_to_to',
            check_dups_title            BOOL    PATH '$.check_dups_title',
            check_dups_short_text       BOOL    PATH '$.check_dups_short_text',
            check_dups_season           BOOL    PATH '$.check_dups_season',
            check_dups_episode          BOOL    PATH '$.check_dups_episode',
            enabled                     BOOL    PATH '$.enabled',
            active                      BOOL    PATH '$.active',
            vps                         BOOL    PATH '$.vps',
            only_vdr                    BOOL    PATH '$.only_vdr',
            no_series                   BOOL    PATH '$.no_series',
            priority                    INT     PATH '$.priority',
            lifetime                    INT     PATH '$.lifetime',
            search_category             JSONB   PATH '$.search_category',
            search_category_exclude     JSONB   PATH '$.search_category_exclude',
            search_category_all         BOOL    PATH '$.search_category_all',
            search_category_exclude_ALL BOOL    PATH '$.search_category_exclude_all'
        )
    );

    IF newValues.id > 0 THEN
        UPDATE searchtimer
        SET name = newValues.name,
            vdr_id = coalesce((select id from vdrs where name = newValues.vdr_name), newValues.vdr_id),
            channel_id = newValues.channel_id,
            channel_exclude = newValues.channel_exclude,
            channel_group = newValues.channel_group,
            channel_group_exclude = newValues.channel_group_exclude,
            title = newValues.title,
            title_type = newValues.title_type,
            title_case = newValues.title_case,
            title_exclude = newValues.title_exclude,
            title_exclude_type = newValues.title_exclude_type,
            title_exclude_case = newValues.title_exclude_case,
            shorttext = newValues.shorttext,
            shorttext_type = newValues.shorttext_type,
            shorttext_case = newValues.shorttext_case,
            shorttext_exclude = newValues.shorttext_exclude,
            shorttext_exclude_type = newValues.shorttext_exclude_type,
            shorttext_exclude_case = newValues.shorttext_exclude_case,
            description = newValues.description,
            description_type = newValues.description_type,
            description_case = newValues.description_case,
            description_exclude = newValues.description_exclude,
            description_exclude_type = newValues.description_exclude_type,
            description_exclude_case = newValues.description_exclude_case,
            search_season = newValues.search_season,
            search_episode = newValues.search_episode,
            fsk = newValues.fsk,
            search_days = newValues.search_days,
            search_time_from_from = newValues.search_time_from_from,
            search_time_from_to = newValues.search_time_from_to,
            search_time_to_from = newValues.search_time_to_from,
            search_time_to_to = newValues.search_time_to_to,
            check_dups_title = newValues.check_dups_title,
            check_dups_short_text = newValues.check_dups_short_text,
            check_dups_season = newValues.check_dups_season,
            check_dups_episode = newValues.check_dups_episode,
            enabled = coalesce(newValues.enabled, enabled),
            active = newValues.active,
            vps = newValues.vps,
            only_vdr = newValues.only_vdr,
            no_series = coalesce(newValues.no_series, false),
            priority = newValues.priority,
            lifetime = newValues.lifetime,
            search_category = newValues.search_category,
            search_category_exclude = newValues.search_category_exclude,
            search_category_all = newValues.search_category_all,
            search_category_exclude_all = newValues.search_category_exclude_all
        WHERE id = newValues.id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'update_searchtimer: unknown searchtimer %', newValues.id;
        END IF;
    ELSE
        INSERT INTO searchtimer (name, channel_id, channel_exclude, channel_group, channel_group_exclude,
                                        title, title_type, title_case,
                                        title_exclude, title_exclude_type, title_exclude_case,
                                        shorttext, shorttext_type, shorttext_case,
                                        shorttext_exclude, shorttext_exclude_type, shorttext_exclude_case,
                                        description, description_type, description_case,
                                        description_exclude, description_exclude_type, description_exclude_case,
                                        search_season, search_episode, fsk, search_days,
                                        search_time_from_from, search_time_from_to, search_time_to_from, search_time_to_to,
                                        check_dups_title, check_dups_short_text, check_dups_season, check_dups_episode,
                                        enabled, active, vps, only_vdr, no_series, priority, lifetime,
                                        vdr_id, search_category, search_category_exclude,
                                        search_category_all, search_category_exclude_all
                                        )
        VALUES (newValues.name, newValues.channel_id, newValues.channel_exclude, newValues.channel_group, newValues.channel_group_exclude,
                newValues.title,newValues.title_type, newValues.title_case,
                newValues.title_exclude, newValues.title_exclude_type, newValues.title_exclude_case,
                newValues.shorttext, newValues.shorttext_type, newValues.shorttext_case,
                newValues.shorttext_exclude, newValues.shorttext_exclude_type, newValues.shorttext_exclude_case,
                newValues.description, newValues.description_type, newValues.description_case,
                newValues.description_exclude, newValues.description_exclude_type, newValues.description_exclude_case,
                newValues.search_season, newValues.search_episode, newValues.fsk, newValues.search_days,
                newValues.search_time_from_from, newValues.search_time_from_to,
                newValues.search_time_to_from, newValues.search_time_to_to,
                newValues.check_dups_title,newValues.check_dups_short_text,newValues.check_dups_season, newValues.check_dups_episode,
                coalesce(newValues.enabled, true), newValues.active, newValues.vps, newValues.only_vdr,
                coalesce(newValues.no_series, false), newValues.priority, newValues.lifetime,
                (select id from vdrs where name = newValues.vdr_name),
                newValues.search_category, newValues.search_category_exclude,
                newValues.search_category_all, newValues.search_category_exclude_all
               );
    END IF;
END;
$$ LANGUAGE plpgsql;

-- Wert für die Duplikatprüfung: leerer Text gilt als fehlend
CREATE OR REPLACE FUNCTION dup_text(t text) RETURNS text AS $$
    SELECT nullif(btrim(t), '');
$$ LANGUAGE sql IMMUTABLE;

-- Duplikatprüfung: die angekreuzten Felder müssen übereinstimmen. Ein fehlendes Feld (z.B. kein Kurztext, keine
-- Staffel) stimmt nur mit einem ebenfalls fehlenden Feld überein. Mindestens eines der angekreuzten Felder muss
-- einen Wert haben, sonst wäre jede Sendung ohne diese Angaben ein Duplikat jeder anderen.
CREATE OR REPLACE FUNCTION is_timer_duplicate(ti text, sh text, se integer, ep integer,
                                              chk_ti boolean, chk_sh boolean, chk_se boolean, chk_ep boolean) RETURNS boolean AS $$
BEGIN
    chk_ti := coalesce(chk_ti, false);
    chk_sh := coalesce(chk_sh, false);
    chk_se := coalesce(chk_se, false);
    chk_ep := coalesce(chk_ep, false);

    ti := dup_text(ti);
    sh := dup_text(sh);

    RAISE DEBUG 'title %, short_text %, season %, episode %', ti, sh, se, ep;

    IF NOT ((chk_ti AND ti IS NOT NULL) OR (chk_sh AND sh IS NOT NULL)
            OR (chk_se AND se IS NOT NULL) OR (chk_ep AND ep IS NOT NULL)) THEN
        RETURN false;
    END IF;

    RETURN EXISTS (SELECT 1 FROM timer_duplicate_done
                    WHERE (NOT chk_ti OR dup_text(title) IS NOT DISTINCT FROM ti)
                      AND (NOT chk_sh OR dup_text(short_text) IS NOT DISTINCT FROM sh)
                      AND (NOT chk_se OR season IS NOT DISTINCT FROM se)
                      AND (NOT chk_ep OR episode IS NOT DISTINCT FROM ep));
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure execute_searchtimer(sid integer) AS $$
DECLARE
    stimer searchtimer%rowtype;
    epg epg_merge%rowtype;
    filename text;
    vdr_epg record;
    xml_epg record;
    tid integer;
    adopted integer;
    count integer;
    hit_count integer := 0;
    tflags integer;
    tt record;
    v_vps bigint;
    vdrname text;
    has_channels boolean;
BEGIN
    SELECT * INTO stimer FROM searchtimer WHERE id = sid;

    SELECT name INTO vdrname FROM vdrs WHERE id = stimer.vdr_id;
    has_channels := EXISTS (SELECT 1 FROM vdr_channels WHERE vdr = vdrname);

    FOR epg IN select * from guard_dynamic_select_epg_merge(stimer.compiled) ORDER BY start_time, channel_id
    LOOP
        hit_count := hit_count + 1;

        IF has_channels AND NOT EXISTS (SELECT 1 FROM vdr_channels vc
                                         WHERE vc.vdr = vdrname AND vc.channel_id = epg.channel_id) THEN
            RAISE DEBUG 'channel % not on vdr %', epg.channel_id, vdrname;
            CONTINUE;
        END IF;

        -- first duplicate check
        IF is_timer_duplicate(epg.title, epg.short_text, epg.season, epg.episode,
                              stimer.check_dups_title, stimer.check_dups_short_text,
                              stimer.check_dups_season, stimer.check_dups_episode)
        THEN
            RAISE DEBUG 'is_timer_duplicate';
            CONTINUE;
        END IF;

        -- Second duplicate check
        SELECT count(*) INTO count
        FROM timer_duplicate_done
        WHERE channel_id = epg.channel_id
          AND vdr_id = stimer.vdr_id
          AND (xmltv_event_id = epg.xmltv_event_id
               OR (vdr_event_id = epg.vdr_event_id AND abs(start_time - epg.start_time) < 43200));

        IF count > 0 THEN
            RAISE DEBUG 'count > 0';
            CONTINUE;
        END IF;

        UPDATE timers et
           SET searchtimer_id = sid,
               times_fixed = true
         WHERE et.id = (SELECT t2.id FROM timers t2
                         WHERE t2.vdr_id = stimer.vdr_id
                           AND t2.channel_id = epg.channel_id
                           AND t2.searchtimer_id IS NULL
                           AND coalesce(t2.weekdays, 0) = 0
                           AND t2.status NOT IN ('D', 'X')
                           AND abs(t2.start_time - epg.start_time) < 43200
                           -- Event-ID passt, oder die Sendung liegt ganz im Timer-Zeitraum (fremde Event-ID,
                           -- z.B. von epgd/epg2vdr)
                           AND (t2.event_id = epg.vdr_event_id OR t2.event_id = epg.xmltv_event_id
                                OR (t2.start_time <= epg.start_time
                                    AND t2.stop_time >= coalesce(epg.stop_time, epg.start_time)))
                         ORDER BY coalesce(t2.event_id = epg.vdr_event_id OR t2.event_id = epg.xmltv_event_id, false) DESC,
                                  abs(t2.start_time - epg.start_time)
                         LIMIT 1)
        RETURNING et.id INTO adopted;

        IF adopted IS NOT NULL THEN
            RAISE DEBUG 'adopted timer % for searchtimer %', adopted, sid;
            INSERT INTO timer_duplicate_done(vdr_id, channel_id, xmltv_event_id, vdr_event_id, searchtimer_id,
                                             start_time, stop_time, title, short_text, season, episode)
            VALUES (stimer.vdr_id, epg.channel_id, epg.xmltv_event_id, epg.vdr_event_id, sid,
                    extract(epoch from date_trunc('minutes', to_timestamp(epg.start_time))),
                    extract(epoch from date_trunc('minutes', to_timestamp(epg.stop_time))),
                    epg.title, epg.short_text, epg.season, epg.episode);
            CONTINUE;
        END IF;

        SELECT id INTO tid from timers et
        WHERE et.channel_id = epg.channel_id
          AND et.vdr_id = stimer.vdr_id
          AND et.start_time <= epg.start_time
          AND et.stop_time >= coalesce(epg.stop_time, epg.start_time)
        LIMIT 1;

        RAISE DEBUG 'TID is %, channel_id %, epg.start_time %', tid, epg.channel_id, epg.start_time;

        IF tid IS NULL THEN
            vdr_epg := NULL;
            xml_epg := NULL;
            v_vps := NULL;
            IF epg.vdr_event_id IS NOT NULL THEN
                SELECT * INTO vdr_epg FROM vdr_epg ve
                WHERE ve.channel_id = epg.channel_id
                  AND ve.event_id = epg.vdr_event_id
                ORDER BY abs(ve.start_time - epg.start_time)
                LIMIT 1;
                v_vps := vdr_epg.vps;
            END IF;

            IF epg.xmltv_event_id IS NOT NULL THEN
                SELECT * INTO xml_epg FROM xmltv_epg WHERE id = epg.xmltv_event_id;
            END IF;

            -- create filename
            filename := create_searchtimer_filename(epg, vdr_epg, xml_epg);

            tflags := case when stimer.active then 1 else 0 end + case when stimer.vps then 4 else 0 end;
            SELECT * INTO tt FROM timer_event_times(stimer.vdr_id, tflags, 0, epg.start_time, epg.stop_time, v_vps);

            BEGIN
                INSERT INTO timers (flags,
                                           vdr_id,
                                           filename,
                                           channel_id,
                                           searchtimer_id,
                                           day,
                                           start,
                                           stop,
                                           start_time,
                                           stop_time,
                                           first_day,
                                           weekdays,
                                           priority,
                                           lifetime,
                                           status,
                                           event_id) values (
                     tflags,
                     stimer.vdr_id,
                     filename,
                     epg.channel_id,
                     sid,
                     tt.day,  -- Tagesbeginn beim VDR, wie ihn der VDR meldet
                     tt.start,
                     tt.stop,
                     tt.start_time,
                     tt.stop_time,
                     null,
                     0,
                     stimer.priority,
                     stimer.lifetime,
                     'A',
                     coalesce(epg.vdr_event_id, epg.xmltv_event_id)
                     );

                -- timer_duplicate_done füllen
                INSERT INTO timer_duplicate_done(vdr_id,
                                                       channel_id,
                                                       xmltv_event_id,
                                                       vdr_event_id,
                                                       searchtimer_id,
                                                       start_time,
                                                       stop_time,
                                                       title,
                                                       short_text,
                                                       season,
                                                       episode
                                                   )
                                        VALUES (stimer.vdr_id,
                                                epg.channel_id,
                                                epg.xmltv_event_id,
                                                epg.vdr_event_id,
                                                sid,
                                                extract(epoch from date_trunc('minutes', to_timestamp(epg.start_time))),
                                                extract(epoch from date_trunc('minutes', to_timestamp(epg.stop_time))),
                                                epg.title,
                                                epg.short_text,
                                                epg.season,
                                                epg.episode);
            EXCEPTION WHEN unique_violation THEN
                -- don't allow multiple timers for the same event
                null;
            END;
        END IF;
    END LOOP;

    UPDATE searchtimer SET hits = hit_count WHERE id = sid AND hits IS DISTINCT FROM hit_count;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure adjust_searchtimer_timers() AS $$
DECLARE
    t record;
    tt record;
BEGIN
    FOR t IN SELECT tm.id, tm.vdr_id, tm.flags, tm.start_time, tm.stop_time, em.start_time ev_start, em.stop_time ev_stop, ve.vps
               FROM timers tm
               JOIN LATERAL (SELECT e.start_time, e.stop_time, e.vdr_event_id
                               FROM epg_merge e
                              WHERE e.channel_id = tm.channel_id
                                AND (e.vdr_event_id = tm.event_id OR e.xmltv_event_id = tm.event_id)
                                AND abs(e.start_time - tm.start_time) < 43200
                              ORDER BY abs(e.start_time - tm.start_time)
                              LIMIT 1) em ON true
               LEFT JOIN LATERAL (SELECT v.vps FROM vdr_epg v
                                   WHERE v.channel_id = tm.channel_id AND v.event_id = em.vdr_event_id
                                   ORDER BY abs(v.start_time - em.start_time)
                                   LIMIT 1) ve ON true
              WHERE tm.searchtimer_id IS NOT NULL
                AND NOT tm.times_fixed
                AND tm.status IN ('A', 'U', 'V')
                AND coalesce(tm.weekdays, 0) = 0
                AND tm.start_time > extract(epoch from now())
    LOOP
        SELECT * INTO tt FROM timer_event_times(t.vdr_id, t.flags, 0, t.ev_start, t.ev_stop, t.vps);

        IF tt.start_time / 60 IS DISTINCT FROM t.start_time / 60 OR tt.stop_time / 60 IS DISTINCT FROM t.stop_time / 60 THEN
            BEGIN
                UPDATE timers
                   SET start_time = tt.start_time,
                       stop_time = tt.stop_time,
                       day = tt.day,
                       start = tt.start,
                       stop = tt.stop,
                       status = CASE WHEN status = 'A' THEN 'A' ELSE 'U' END
                 WHERE id = t.id;
            EXCEPTION WHEN unique_violation THEN
                RAISE DEBUG 'adjust_searchtimer_timers: timer % collides with an existing timer', t.id;
            END;
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure execute_all_searchtimer() AS $$
DECLARE
    stimer integer;
BEGIN
    -- eigene Änderungen an timers/timer_duplicate_done/searchtimer nicht zählen (siehe note_change())
    PERFORM set_config('extepg.skip_change_counter', 'on', true);

    BEGIN
        call adjust_searchtimer_timers();
    EXCEPTION WHEN others THEN
        RAISE WARNING 'adjust_searchtimer_timers failed: %', SQLERRM;
    END;

    FOR stimer IN SELECT id FROM searchtimer WHERE enabled LOOP
        BEGIN
            call execute_searchtimer(stimer);
        EXCEPTION WHEN others THEN
            RAISE WARNING 'execute_searchtimer(%) failed: %', stimer, SQLERRM;
        END;
    END LOOP;

    PERFORM set_config('extepg.skip_change_counter', 'off', true);
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION dry_run_searchtimer(timer text) RETURNS jsonb AS $$
DECLARE
    stimer          searchtimer%rowtype;
    tflags          integer;
    result_json     text;
    v_detail        text;
BEGIN
    BEGIN
        PERFORM set_config('extepg.dry_run', 'on', true);
        CALL update_searchtimer(timer);

        SELECT * INTO stimer
        FROM searchtimer
        WHERE name = (jsonb_path_query_first(timer::jsonb, 'lax $.name') #>> '{}');

        IF stimer.compiled IS NULL THEN
            result_json := '[]';
        ELSE
            tflags := case when stimer.active then 1 else 0 end + case when stimer.vps then 4 else 0 end;
            SELECT coalesce(jsonb_agg(to_jsonb(r) || jsonb_build_object(
                       'event_id',         coalesce(r.vdr_event_id, r.xmltv_event_id),
                       'timer_flags',      tflags,
                       'timer_start_time', tt.start_time,
                       'timer_stop_time',  tt.stop_time,
                       'timer_priority',   stimer.priority,
                       'timer_lifetime',   stimer.lifetime)), '[]'::jsonb)::text INTO result_json
            FROM guard_dynamic_select_epg_merge(stimer.compiled) r
            LEFT JOIN LATERAL (SELECT ve.vps FROM vdr_epg ve
                                WHERE ve.channel_id = r.channel_id AND ve.event_id = r.vdr_event_id
                                ORDER BY abs(ve.start_time - r.start_time)
                                LIMIT 1) ve ON true
            CROSS JOIN LATERAL timer_event_times(stimer.vdr_id, tflags, 0, r.start_time, r.stop_time, ve.vps) tt
            WHERE NOT EXISTS (SELECT 1 FROM vdr_channels vc JOIN vdrs v ON v.name = vc.vdr WHERE v.id = stimer.vdr_id)
               OR EXISTS (SELECT 1 FROM vdr_channels vc JOIN vdrs v ON v.name = vc.vdr
                           WHERE v.id = stimer.vdr_id AND vc.channel_id = r.channel_id);
        END IF;

        RAISE EXCEPTION 'extepg_dry_run_rollback' USING DETAIL = result_json;
    EXCEPTION WHEN raise_exception THEN
        GET STACKED DIAGNOSTICS v_detail = PG_EXCEPTION_DETAIL;
        IF SQLERRM <> 'extepg_dry_run_rollback' THEN
            RAISE;
        END IF;
        RETURN (
            SELECT coalesce(jsonb_agg(
                                    (r - 'aux' - 'eplist_id' - 'difference' - 'enhanced' - 'vdr_event_id' - 'other_xmltv_event_id' - 'xmltv_event_id' - 'status')
                                        || jsonb_build_object(
                                            'category', (
                                                SELECT string_agg(c, ', ')
                                                FROM jsonb_array_elements_text(
                                                             CASE WHEN jsonb_typeof(r -> 'category') = 'array' THEN r -> 'category' ELSE '[]'::jsonb END
                                                     ) c
                                            ),
                                            'channel_name', cm.channel_name,
                                            'channel_group', cm.channel_group)
                            ), '[]'::jsonb)
            FROM jsonb_array_elements(v_detail::jsonb) r
                     LEFT JOIN LATERAL (
                SELECT m.channel_name, m.channel_group
                FROM channel_mapping m
                WHERE m.channel_id = r ->> 'channel_id'
                ORDER BY m.merge
                LIMIT 1
                ) cm ON true
        );
    END;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION get_timer_duplicate_done() RETURNS text AS $$
DECLARE
    result text;
BEGIN
    select json_agg(t) from (
                                select tdd.id,
                                       (select name from vdrs where id = tdd.vdr_id) vdr_name,
                                       tdd.channel_id,
                                       (select cm.channel_name from channel_mapping cm
                                        where cm.channel_id = tdd.channel_id
                                          and cm.channel_name is not null
                                        order by cm.merge limit 1) channel_name,
                                       tdd.start_time,
                                       tdd.stop_time,
                                       tdd.title,
                                       tdd.short_text,
                                       tdd.season,
                                       tdd.episode,
                                       tdd.searchtimer_id,
                                       tdd.done
                                from timer_duplicate_done tdd
                                order by tdd.start_time desc nulls last
                            ) t
    into result;

    return result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE PROCEDURE epg_merge_find_overlap() AS $$
BEGIN
    DELETE FROM epg_merge_overlaps;

    INSERT INTO epg_merge_overlaps (
        channel_id,
        previous_start_time,
        previous_stop_time,
        previous_title,
        start_time,
        stop_time,
        title,
        overlap_seconds,
        previous_start_timestamp,
        previous_stop_timestamp,
        start_timestamp,
        stop_timestamp
    )
    WITH ordered_epg AS (
        SELECT
            channel_id,
            start_time,
            stop_time,
            title,
            LAG(start_time) OVER (
                PARTITION BY channel_id
                ORDER BY start_time, stop_time
                ) AS previous_start_time,
            LAG(stop_time) OVER (
                PARTITION BY channel_id
                ORDER BY start_time, stop_time
                ) AS previous_stop_time,
            LAG(title) OVER (
                PARTITION BY channel_id
                ORDER BY start_time, stop_time
                ) AS previous_title
        FROM epg_merge
        WHERE start_time IS NOT NULL
          AND stop_time IS NOT NULL
    )
    SELECT
        channel_id,
        previous_start_time,
        previous_stop_time,
        previous_title,
        start_time,
        stop_time,
        title,
        (previous_stop_time - start_time)::integer AS overlap_seconds,
        to_timestamp(previous_start_time)::timestamp AS previous_start_timestamp,
        to_timestamp(previous_stop_time)::timestamp AS previous_stop_timestamp,
        to_timestamp(start_time)::timestamp AS start_timestamp,
        to_timestamp(stop_time)::timestamp AS stop_timestamp
    FROM ordered_epg
    WHERE previous_stop_time IS NOT NULL
      AND previous_stop_time - start_time >= 10
    ORDER BY
        channel_id,
        start_time;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE PROCEDURE epg_merge_find_gaps() AS $$
BEGIN
    DELETE FROM epg_merge_gaps;

    INSERT INTO epg_merge_gaps (
        channel_id,

        previous_start_time,
        previous_stop_time,
        previous_title,

        next_start_time,
        next_stop_time,
        next_title,

        gap_start_time,
        gap_stop_time,
        gap_duration_seconds,

        previous_start_timestamp,
        previous_stop_timestamp,
        next_start_timestamp,
        next_stop_timestamp,
        gap_start_timestamp,
        gap_stop_timestamp
    )
    WITH ordered_epg AS (
        SELECT
            channel_id,
            start_time,
            stop_time,
            title,

            LEAD(start_time) OVER (
                PARTITION BY channel_id
                ORDER BY start_time, stop_time
                ) AS next_start_time,

            LEAD(stop_time) OVER (
                PARTITION BY channel_id
                ORDER BY start_time, stop_time
                ) AS next_stop_time,

            LEAD(title) OVER (
                PARTITION BY channel_id
                ORDER BY start_time, stop_time
                ) AS next_title
        FROM epg_merge
        WHERE start_time IS NOT NULL
          AND stop_time IS NOT NULL
    )
    SELECT
        channel_id,

        start_time AS previous_start_time,
        stop_time AS previous_stop_time,
        title AS previous_title,

        next_start_time,
        next_stop_time,
        next_title,

        stop_time AS gap_start_time,
        next_start_time AS gap_stop_time,
        (next_start_time - stop_time)::integer AS gap_duration_seconds,

        to_timestamp(start_time)::timestamp AS previous_start_timestamp,
        to_timestamp(stop_time)::timestamp AS previous_stop_timestamp,
        to_timestamp(next_start_time)::timestamp AS next_start_timestamp,
        to_timestamp(next_stop_time)::timestamp AS next_stop_timestamp,
        to_timestamp(stop_time)::timestamp AS gap_start_timestamp,
        to_timestamp(next_start_time)::timestamp AS gap_stop_timestamp
    FROM ordered_epg
    WHERE next_start_time IS NOT NULL
      AND next_start_time > stop_time
    ORDER BY
        channel_id,
        gap_start_time;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION epg_merge_xmltv_details_by_ids(p_xmltv_event_id integer, p_other_xmltv_event_id integer[])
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
BEGIN
    RETURN QUERY
    WITH event_ids AS (
        SELECT p_xmltv_event_id AS id
        WHERE p_xmltv_event_id IS NOT NULL
        UNION
        SELECT unnest(p_other_xmltv_event_id) AS id
    ),
    events AS (
        SELECT e.*
        FROM xmltv_epg e
        JOIN event_ids ei ON ei.id = e.id
    )
    SELECT
        ARRAY(SELECT DISTINCT x FROM events ev, unnest(ev.director) AS x) AS director,
        ARRAY(SELECT DISTINCT x FROM events ev, unnest(ev.writer) AS x) AS writer,
        ARRAY(SELECT DISTINCT x FROM events ev, unnest(ev.adapter) AS x) AS adapter,
        ARRAY(SELECT DISTINCT x FROM events ev, unnest(ev.producer) AS x) AS producer,
        ARRAY(SELECT DISTINCT x FROM events ev, unnest(ev.composer) AS x) AS composer,
        ARRAY(SELECT DISTINCT x FROM events ev, unnest(ev.editor) AS x) AS editor,
        ARRAY(SELECT DISTINCT x FROM events ev, unnest(ev.presenter) AS x) AS presenter,
        ARRAY(SELECT DISTINCT x FROM events ev, unnest(ev.commentator) AS x) AS commentator,
        ARRAY(SELECT DISTINCT x FROM events ev, unnest(ev.guest) AS x) AS guest,
        ARRAY(SELECT DISTINCT x FROM events ev, unnest(ev.actor) AS x) AS actor,
        (SELECT string_agg(DISTINCT ev.country, ', ') FROM events ev) AS country,
        (SELECT max(ev.created_at) FROM events ev) AS created_at,
        (SELECT ROW(
            bool_or((ev.video).dolby),
            bool_or((ev.video).f16zu9),
            bool_or((ev.video).hdtv),
            bool_or((ev.video).schwarzweiss),
            bool_or((ev.video).untertitel),
            bool_or((ev.video).wiederholung),
            bool_or((ev.video).film),
            bool_or((ev.video).series_premiere),
            bool_or((ev.video).series_finale),
            bool_or((ev.video).season_premiere),
            bool_or((ev.video).season_finale),
            bool_or((ev.video).live)
        )::video_type FROM events ev) AS video,
        (SELECT ROW(
            bool_or((ev.audio).stereo),
            bool_or((ev.audio).zweikanal),
            bool_or((ev.audio).dolbydigital),
            bool_or((ev.audio).dolbysurround),
            bool_or((ev.audio).audiodescription)
        )::audio_type FROM events ev) AS audio,
        ARRAY(SELECT DISTINCT x FROM events ev, unnest(ev.star_rating) AS x) AS star_rating,
        ARRAY(SELECT DISTINCT x FROM events ev, unnest(ev.review) AS x) AS review;
END;
$$ LANGUAGE plpgsql;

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

-- Übernimmt das Ergebnis eines Einlesens: p_data ist ein JSON-Array aller Aufnahmen.
-- Vorhandene Einträge werden aktualisiert (die id bleibt), neue angelegt, fehlende gelöscht.
CREATE OR REPLACE PROCEDURE update_recordings(p_data text) AS $$
BEGIN
    DROP TABLE IF EXISTS tmp_recordings;
    CREATE TEMP TABLE tmp_recordings ON COMMIT DROP AS
    select *
      from jsonb_to_recordset(p_data::jsonb) AS r(
               path text, name text, folder text, title text, edited bool, pes bool, start_time timestamp,
               channel_number int, resume_id int, priority int, lifetime int,
               has_info bool, channel_id text, channel_name text, event_id bigint, event_start bigint,
               event_duration int, table_id int, version int, info_title text, short_text text,
               description text, genres int[], parental_rating int, components jsonb, vps bigint,
               fps double precision, frame_parameters text, errors int, aux text, info_unknown jsonb,
               video_files int, video_size bigint, frames bigint, length int, resume_frame bigint,
               marks jsonb, recording bool, other_files jsonb);

    delete from recordings r
     where not exists (select 1 from tmp_recordings t where t.path = r.path);

    insert into recordings as r (
        path, name, folder, title, edited, pes, start_time, channel_number, resume_id, priority, lifetime,
        has_info, channel_id, channel_name, event_id, event_start, event_duration, table_id, version,
        info_title, short_text, description, genres, parental_rating, components, vps, fps,
        frame_parameters, errors, aux, info_unknown, video_files, video_size, frames, length,
        resume_frame, marks, recording, other_files)
    select path, name, folder, title, coalesce(edited, false), coalesce(pes, false), start_time,
           channel_number, resume_id, priority, lifetime,
           coalesce(has_info, false), channel_id, channel_name, event_id, event_start, event_duration,
           table_id, version, info_title, short_text, description, genres, parental_rating, components,
           vps, fps, frame_parameters, errors, aux, info_unknown, coalesce(video_files, 0),
           coalesce(video_size, 0), frames, length, resume_frame, marks, coalesce(recording, false),
           other_files
      from tmp_recordings
        on conflict (path) do update set
           name = excluded.name, folder = excluded.folder, title = excluded.title,
           edited = excluded.edited, pes = excluded.pes, start_time = excluded.start_time,
           channel_number = excluded.channel_number, resume_id = excluded.resume_id,
           priority = excluded.priority, lifetime = excluded.lifetime, has_info = excluded.has_info,
           channel_id = excluded.channel_id, channel_name = excluded.channel_name,
           event_id = excluded.event_id, event_start = excluded.event_start,
           event_duration = excluded.event_duration, table_id = excluded.table_id,
           version = excluded.version, info_title = excluded.info_title,
           short_text = excluded.short_text, description = excluded.description,
           genres = excluded.genres, parental_rating = excluded.parental_rating,
           components = excluded.components, vps = excluded.vps, fps = excluded.fps,
           frame_parameters = excluded.frame_parameters, errors = excluded.errors, aux = excluded.aux,
           info_unknown = excluded.info_unknown, video_files = excluded.video_files,
           video_size = excluded.video_size, frames = excluded.frames, length = excluded.length,
           resume_frame = excluded.resume_frame, marks = excluded.marks,
           recording = excluded.recording, other_files = excluded.other_files,
           last_seen = now();
END;
$$ LANGUAGE plpgsql;

-- Alle Aufnahmen als JSON-Array für die GUI, neueste zuerst.
CREATE OR REPLACE FUNCTION get_recordings() RETURNS text AS $$
    select json_agg(r order by r.start_time desc, r.name)
      from recordings r;
$$ LANGUAGE sql STABLE;

-- Aufnahmen, deren Titel und Kurztext (aus der info-Datei) in den eplists stehen, deren Name aber nicht dem
-- Schema aus create_searchtimer_filename entspricht. Je Aufnahme wird der erwartete Name geliefert.
--
-- Erwartet wird der Name, den create_searchtimer_filename mit Titel, Kurztext, Staffel und Folge aus den eplists
-- erzeugt (':' statt '|', wie der VDR ihn beim Aufnehmen umsetzt). Stehen Titel und Kurztext mehrfach in den
-- eplists, genügt es, wenn einer der Namen passt; geliefert wird dann der erste (kleinste Staffel/Folge).
-- Der Name passt auch, wenn die Aufnahme in einem Ordner liegt (Name endet auf '~' || erwartet), und bei
-- geschnittenen Aufnahmen wird das führende '%' des letzten Namensteils ignoriert.
CREATE OR REPLACE FUNCTION get_recordings_name_mismatch()
    RETURNS TABLE(id integer, expected text) AS $$
DECLARE
    rec            record;
    ep             record;
    v_name         text;
    v_expected     text;
    v_first        text;
    v_matched      bool;
BEGIN
    FOR rec IN
        SELECT r.id, r.name, r.info_title, r.short_text, r.channel_id, r.event_start, r.event_duration
          FROM recordings r
         WHERE r.info_title IS NOT NULL
           AND r.short_text IS NOT NULL
           AND EXISTS (SELECT 1 FROM eplists e WHERE e.title = r.info_title AND e.short_text = r.short_text)
         ORDER BY r.id
    LOOP
        v_name := regexp_replace(rec.name, '(^|~)%([^~]*)$', '\1\2');
        v_matched := false;
        v_first := NULL;

        FOR ep IN
            SELECT e.season, e.episode
              FROM eplists e
             WHERE e.title = rec.info_title
               AND e.short_text = rec.short_text
             ORDER BY e.season, e.episode
        LOOP
            v_expected := create_searchtimer_filename(
                    jsonb_populate_record(NULL::epg_merge, jsonb_build_object(
                            'title', rec.info_title,
                            'short_text', rec.short_text,
                            'season', ep.season,
                            'episode', ep.episode,
                            'channel_id', rec.channel_id,
                            'start_time', rec.event_start,
                            'stop_time', rec.event_start + rec.event_duration)),
                    NULL::vdr_epg,
                    NULL::xmltv_epg);
            CONTINUE WHEN v_expected IS NULL OR v_expected = '';

            v_expected := replace(v_expected, '|', ':');
            v_first := coalesce(v_first, v_expected);

            IF v_name = v_expected OR right(v_name, length(v_expected) + 1) = '~' || v_expected THEN
                v_matched := true;
                EXIT;
            END IF;
        END LOOP;

        IF NOT v_matched AND v_first IS NOT NULL THEN
            id := rec.id;
            expected := v_first;
            RETURN NEXT;
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql STABLE;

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

-- Zeile, die merge gerade einfügt. description_change läuft jetzt vor dem Einfügen; Hilfsfunktionen, die die Zeile
-- über Kanal und Startzeit in epg_merge suchen (epg_merge_xmltv_details, epg_merge_xmltv_descriptions), finden sie
-- so trotzdem. Außerhalb von merge wird wie bisher epg_merge gelesen.
-- ROWS 1: liefert höchstens eine Zeile. Ohne Angabe schätzt PostgreSQL 1000 Zeilen, und die Aufrufer lesen
-- xmltv_epg und vdr_epg komplett statt über den Index.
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
$$ LANGUAGE plpgsql STABLE ROWS 1;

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

-- ============================================================================
-- Trigger
-- ============================================================================

-- trigger to fix epg descriptions (VDR epg version)
CREATE OR REPLACE TRIGGER epg_vdr_trigger
    BEFORE INSERT OR UPDATE ON vdr_epg
    FOR EACH ROW
    EXECUTE FUNCTION fix_epg_description();

-- trigger to fix epg descriptions (XMLTV version)
CREATE OR REPLACE TRIGGER epg_xmltv_trigger
    BEFORE INSERT OR UPDATE ON xmltv_epg
    FOR EACH ROW
    EXECUTE FUNCTION fix_epg_description();

-- trigger to adjust timer start and stop
CREATE OR REPLACE TRIGGER timers_trigger
    BEFORE INSERT OR UPDATE ON timers
    FOR EACH ROW
    EXECUTE FUNCTION timer_vps_change();

CREATE OR REPLACE TRIGGER epg_merge_update_trigger
    BEFORE UPDATE OF channel_id ON epg_merge
    FOR EACH ROW
EXECUTE FUNCTION epg_merge_channelgroup();

CREATE OR REPLACE TRIGGER search_condition_compiler
    BEFORE INSERT OR UPDATE ON searchtimer
    FOR EACH ROW
EXECUTE FUNCTION search_condition_compiler();

CREATE OR REPLACE TRIGGER vdr_epg_merge_pending_ins
    AFTER INSERT ON vdr_epg REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION vdr_epg_merge_pending();

CREATE OR REPLACE TRIGGER vdr_epg_merge_pending_upd
    AFTER UPDATE ON vdr_epg REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION vdr_epg_merge_pending();

CREATE OR REPLACE TRIGGER vdr_epg_merge_pending_del
    AFTER DELETE ON vdr_epg REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION vdr_epg_merge_pending();

CREATE OR REPLACE TRIGGER xmltv_epg_merge_pending_ins
    AFTER INSERT ON xmltv_epg REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION xmltv_epg_merge_pending();

CREATE OR REPLACE TRIGGER xmltv_epg_merge_pending_upd
    AFTER UPDATE ON xmltv_epg REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION xmltv_epg_merge_pending();

CREATE OR REPLACE TRIGGER xmltv_epg_merge_pending_del
    AFTER DELETE ON xmltv_epg REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION xmltv_epg_merge_pending();

CREATE OR REPLACE TRIGGER channel_mapping_merge_pending_ins_del
    AFTER INSERT OR DELETE ON channel_mapping
    FOR EACH ROW EXECUTE FUNCTION channel_mapping_merge_pending();

CREATE OR REPLACE TRIGGER channel_mapping_merge_pending_upd
    AFTER UPDATE ON channel_mapping
    FOR EACH ROW
    WHEN ((OLD.ext_id, OLD.channel_id, OLD.source, OLD.merge, OLD.channel_group)
          IS DISTINCT FROM (NEW.ext_id, NEW.channel_id, NEW.source, NEW.merge, NEW.channel_group))
    EXECUTE FUNCTION channel_mapping_merge_pending();

CREATE OR REPLACE TRIGGER eplists_merge_pending_ins
    AFTER INSERT ON eplists REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION eplists_merge_pending();

CREATE OR REPLACE TRIGGER eplists_merge_pending_upd
    AFTER UPDATE ON eplists REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION eplists_merge_pending();

CREATE OR REPLACE TRIGGER eplists_merge_pending_del
    AFTER DELETE ON eplists REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION eplists_merge_pending();

-- Änderungszähler für den EPG-Zyklus (Sequenzen aus V17): jede geänderte Zeile erhöht den Zähler aus TG_ARGV[0].
-- EpgTasks vergleicht nur die Zählerstände und überspringt Fingerprint, fill_categories und Suchtimer, wenn sich
-- nichts geändert hat. Zeilentrigger statt Anweisungstrigger, weil merge viele Anweisungen ausführt, die oft keine
-- Zeile ändern; die Zahl der wirklich geänderten Zeilen ist klein. Schema aus TG_TABLE_SCHEMA, damit der Trigger
-- auch bei anderem search_path (z. B. psql) funktioniert.
-- Nicht gezählt wird, solange extepg.skip_change_counter = on ist:
-- - delete_outdated_epg: das Löschen abgelaufener Sendungen passiert in fast jedem Zyklus, und für Kategorien,
--   Suchtimer und den EPG-Cache der VDRs sind abgelaufene Sendungen bedeutungslos;
-- - execute_all_searchtimer: die Timer, die der Lauf selbst anlegt, sollen ihn nicht erneut auslösen. Das gilt auch
--   für Einfügungen, die er wegen Duplikaten wieder zurückrollt (eine Sequenz rollt nicht mit zurück).
CREATE OR REPLACE FUNCTION note_change() RETURNS trigger AS $$
BEGIN
    IF coalesce(current_setting('extepg.skip_change_counter', true), '') <> 'on' THEN
        PERFORM nextval(format('%I.%I', TG_TABLE_SCHEMA, TG_ARGV[0])::regclass);
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER epg_merge_change_counter
    BEFORE INSERT OR UPDATE OR DELETE ON epg_merge
    FOR EACH ROW EXECUTE FUNCTION note_change('epg_merge_change_seq');

CREATE OR REPLACE TRIGGER channel_mapping_change_counter_ins_del
    BEFORE INSERT OR DELETE ON channel_mapping
    FOR EACH ROW EXECUTE FUNCTION note_change('epg_merge_change_seq');

CREATE OR REPLACE TRIGGER channel_mapping_change_counter_upd
    BEFORE UPDATE ON channel_mapping
    FOR EACH ROW
    WHEN (OLD.channel_id IS DISTINCT FROM NEW.channel_id)
    EXECUTE FUNCTION note_change('epg_merge_change_seq');

CREATE OR REPLACE TRIGGER searchtimer_change_counter
    BEFORE INSERT OR UPDATE OR DELETE ON searchtimer
    FOR EACH ROW EXECUTE FUNCTION note_change('searchtimer_input_change_seq');

CREATE OR REPLACE TRIGGER timers_change_counter
    BEFORE INSERT OR UPDATE OR DELETE ON timers
    FOR EACH ROW EXECUTE FUNCTION note_change('searchtimer_input_change_seq');

CREATE OR REPLACE TRIGGER timer_duplicate_done_change_counter
    BEFORE INSERT OR UPDATE OR DELETE ON timer_duplicate_done
    FOR EACH ROW EXECUTE FUNCTION note_change('searchtimer_input_change_seq');

RESET check_function_bodies;
