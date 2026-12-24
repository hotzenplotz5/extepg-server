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

-- extracts all channels in XMLTV and returns a set of rows
CREATE or REPLACE function extractChannelFromXml(src text, doc xml)
    RETURNS setof xmltv_channel as $$
DECLARE
    channel xml;
    looper xml;
    count integer;
    result xmltv_channel%rowtype;
BEGIN
    DELETE FROM xmltv_channel
    WHERE configured = false
      AND source = src;

    FOREACH channel IN ARRAY xpath('/tv/channel', doc) LOOP
            -- xml_tv_id
            result.ext_id := xml_unescape((xpath('/channel/@id', channel::xml))[1]::text);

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

            -- check if ext_id exists in channel_mapping
            SELECT count(*) INTO count
            FROM channel_mapping cm
            WHERE cm.ext_id = result.ext_id
            and   cm.source = src;

            -- channel is not configured -> add channel
            INSERT INTO xmltv_channel (ext_id, source, display_name, icon, url, status, configured) values
                (result.ext_id , src, result.display_name, result.icon, result.url, 1, count > 0)
            ON CONFLICT (ext_id, source)
            DO UPDATE SET configured = count > 0,
                          status = 2,
                          display_name = EXCLUDED.display_name,
                          icon = EXCLUDED.icon,
                          url = EXCLUDED.url
                WHERE xmltv_channel.ext_id = EXCLUDED.ext_id
                AND xmltv_channel.source = EXCLUDED.source;

            IF count = 0 THEN
                CONTINUE;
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
    chan  xmltv_channel%ROWTYPE;
    prog  xmltv_epg%ROWTYPE;
    xmltv_id integer;
    error_entry jsonb;
    conf boolean;
    input XML;
BEGIN
    input := xmlparse(CONTENT inputtext);

    UPDATE xmltv_channel
       SET status = 0
       WHERE source = src;

    UPDATE xmltv_epg
      SET status = 0
    WHERE xmltv_channel_id IN (SELECT id from xmltv_channel WHERE source = src);

    -- kurze Sendungen dieser Quelle löschen. Falls vorhanden, werden diese wieder eingetragen
    DELETE FROM xmltv_epg
    WHERE duration < 90
      AND xmltv_channel_id IN (SELECT id from xmltv_channel WHERE source = src);

    FOR chan IN SELECT * FROM extractChannelFromXml(src, input)
    LOOP
        INSERT INTO xmltv_channel (ext_id, source, display_name, icon, url, status, configured) values
            (chan.ext_id, src, chan.display_name, chan.icon, chan.url, 1, true)
        ON CONFLICT (ext_id, source)
        DO UPDATE SET
            display_name = EXCLUDED.display_name,
            icon = EXCLUDED.icon,
            url = EXCLUDED.url,
            source = src,
            status = 2;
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

        SELECT id
        INTO xmltv_id
        FROM xmltv_epg xe
        WHERE xe.xmltv_channel_id = prog.xmltv_channel_id
          AND xe.start_time BETWEEN prog.start_time - 120 AND prog.start_time + 120
          AND (xe.status = 0 OR xe.start_time = prog.start_time)
        ORDER BY abs(xe.start_time - prog.start_time), xe.id
        LIMIT 1;

        BEGIN
            IF xmltv_id IS NULL THEN
                -- INSERT
                INSERT INTO xmltv_epg (xmltv_channel_id,
                                              start_time,
                                              stop_time,
                                              duration,
                                              title,
                                              title_episode,
                                              short_text,
                                              created_at,
                                              language,
                                              orig_language,
                                              country,
                                              icon,
                                              image,
                                              description,
                                              director,
                                              writer,
                                              adapter,
                                              producer,
                                              composer,
                                              presenter,
                                              commentator,
                                              guest,
                                              editor,
                                              actor,
                                              category,
                                              keyword,
                                              url,
                                              video,
                                              audio,
                                              episode_num,
                                              rating,
                                              star_rating,
                                              review,
                                              status) values
                    (prog.xmltv_channel_id,
                     prog.start_time,
                     prog.stop_time,
                     prog.stop_time - prog.start_time,
                     trim((regexp_match(prog.title, '(.*?)(\((.*)?\))?$'))[1]),
                     trim((regexp_match(prog.title, '(.*?)(\((.*)?\))?$'))[3]),
                     prog.short_text,
                     prog.created_at,
                     prog.language,
                     prog.orig_language,
                     prog.country,
                     prog.icon,
                     prog.image,
                     prog.description,
                     prog.director,
                     prog.writer,
                     prog.adapter,
                     prog.producer,
                     prog.composer,
                     prog.presenter,
                     prog.commentator,
                     prog.guest,
                     prog.editor,
                     prog.actor,
                     prog.category,
                     prog.keyword,
                     prog.url,
                     prog.video,
                     prog.audio,
                     prog.episode_num,
                     prog.rating,
                     prog.star_rating,
                     prog.review,
                     1);
            ELSE
                -- UPDATE
                UPDATE xmltv_epg
                    SET xmltv_channel_id = prog.xmltv_channel_id,
                        start_time = prog.start_time,
                        stop_time = prog.stop_time,
                        duration = prog.stop_time - prog.start_time,
                        title = trim((regexp_match(prog.title, '(.*?)(\((.*)?\))?$'))[1]),
                        title_episode = trim((regexp_match(prog.title, '(.*?)(\((.*)?\))?$'))[3]),
                        short_text = prog.short_text,
                        created_at = prog.created_at,
                        language = prog.language,
                        orig_language = prog.orig_language,
                        country = prog.country,
                        icon = prog.icon,
                        image = prog.image,
                        description = prog.description,
                        director = prog.director,
                        writer = prog.writer,
                        adapter = prog.adapter,
                        producer = prog.producer,
                        composer = prog.composer,
                        presenter = prog.presenter,
                        commentator = prog.commentator,
                        guest = prog.guest,
                        editor = prog.editor,
                        actor = prog.actor,
                        category = prog.category,
                        keyword = prog.keyword,
                        url = prog.url,
                        video = prog.video,
                        audio = prog.audio,
                        episode_num = prog.episode_num,
                        rating = prog.rating,
                        star_rating = prog.star_rating,
                        review = prog.review,
                        status = 2
                    WHERE id = xmltv_id;
            END IF;
        EXCEPTION WHEN unique_violation THEN
            RAISE WARNING 'insert_xml: event of channel % at % skipped: %', prog.xmltv_channel_id, prog.start_time, SQLERRM;
        END;
    END LOOP;

    DELETE FROM xmltv_epg
     WHERE status = 0
       AND xmltv_channel_id IN (SELECT id FROM xmltv_channel WHERE source = src);

    DELETE FROM xmltv_channel xc
     WHERE xc.status = 0
       AND xc.source = src
       AND NOT EXISTS (SELECT 1 FROM xmltv_epg xe WHERE xe.xmltv_channel_id = xc.id);

    UPDATE xmltv_epg e
       SET stop_time = n.next_start,
           duration = n.next_start - e.start_time
      FROM (SELECT xe.id,
                   lead(xe.start_time) OVER (PARTITION BY xe.xmltv_channel_id ORDER BY xe.start_time) next_start
              FROM xmltv_epg xe
              JOIN xmltv_channel xc ON xc.id = xe.xmltv_channel_id
             WHERE xc.source = src) n
     WHERE e.id = n.id
       AND e.stop_time IS NULL
       AND n.next_start IS NOT NULL;

    -- set all channel_id in xmltv_epg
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
        INSERT INTO xmltv_channel (ext_id, source, display_name, icon, url, status, configured, grabber) values
            (result.ext_id , result.source, result.display_name, null, null, 1, count > 0, result.grabber)
        ON CONFLICT (ext_id, source)
            DO UPDATE SET configured = count > 0,
                          status = 2,
                          display_name = EXCLUDED.display_name;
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

    -- nur die zuletzt verarbeitete Eingabe zur Fehlersuche behalten, sonst wächst die Tabelle mit jedem Lauf
    DELETE FROM debug_grabber_xml WHERE grabber = 'internal1';
    INSERT INTO debug_grabber_xml (grabber, value) values ('internal1', input::text);

    UPDATE xmltv_epg
       SET status = 0
     WHERE xmltv_channel_id IN (SELECT id from xmltv_channel WHERE source = const_internalGrabber1() AND ext_id = sid);

    -- kurze Sendungen dieses Kanals löschen. Falls vorhanden, werden diese wieder eingetragen
    DELETE FROM xmltv_epg
    WHERE duration < 90
      AND xmltv_channel_id IN (SELECT id from xmltv_channel WHERE source = const_internalGrabber1() AND ext_id = sid);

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

        -- Leicht verschobene Sendung (±120 s, wie insert_xml): vorhandene Zeile auf die neue Startzeit
        -- setzen, damit sie ihre id behält (Event-ID für den VDR, timers.event_id, Duplikatprüfung)
        IF NOT EXISTS (SELECT 1 FROM xmltv_epg xe
                        WHERE xe.xmltv_channel_id = epg.xmltv_channel_id AND xe.start_time = epg.start_time) THEN
            UPDATE xmltv_epg
               SET start_time = epg.start_time
             WHERE id = (SELECT xe.id FROM xmltv_epg xe
                          WHERE xe.xmltv_channel_id = epg.xmltv_channel_id
                            AND xe.start_time BETWEEN epg.start_time - 120 AND epg.start_time + 120
                            AND xe.status = 0
                          ORDER BY abs(xe.start_time - epg.start_time), xe.id
                          LIMIT 1);
        END IF;

        -- INSERT
        INSERT INTO xmltv_epg
            ( xmltv_channel_id,
              start_time,
              stop_time,
              duration,
              title,
              title_episode,
              short_text,
              created_at,
              language,
              orig_language,
              country,
              icon,
              image,
              description,
              director,
              writer,
              adapter,
              producer,
              composer,
              presenter,
              commentator,
              guest,
              editor,
              actor,
              category,
              keyword,
              url,
              video,
              audio,
              episode_num,
              rating,
              star_rating,
              review,
              status)
          values
            ( epg.xmltv_channel_id,
              epg.start_time,
              epg.stop_time,
              epg.duration,
              trim((regexp_match(epg.title, '(.*?)(\((.*)?\))?$'))[1]),
              trim((regexp_match(epg.title, '(.*?)(\((.*)?\))?$'))[3]),
              epg.short_text,
              epg.created_at,
              epg.language,
              epg.orig_language,
              epg.country,
              epg.icon,
              epg.image,
              epg.description,
              epg.director,
              epg.writer,
              epg.adapter,
              epg.producer,
              epg.composer,
              epg.presenter,
              epg.commentator,
              epg.guest,
              epg.editor,
              epg.actor,
              epg.category,
              epg.keyword,
              epg.url,
              epg.video,
              epg.audio,
              epg.episode_num,
              epg.rating,
              epg.star_rating,
              epg.review,
              1)
        ON CONFLICT (xmltv_channel_id, start_time) DO UPDATE
            SET stop_time = EXCLUDED.stop_time,
                duration = EXCLUDED.duration,
                title = trim((regexp_match(EXCLUDED.title, '(.*?)(\((.*)?\))?$'))[1]),
                title_episode = trim((regexp_match(EXCLUDED.title, '(.*?)(\((.*)?\))?$'))[3]),
                short_text = EXCLUDED.short_text,
                created_at = EXCLUDED.created_at,
                language = EXCLUDED.language,
                orig_language = EXCLUDED.orig_language,
                country = EXCLUDED.country,
                icon = EXCLUDED.icon,
                image = EXCLUDED.image,
                description = EXCLUDED.description,
                director = EXCLUDED.director,
                writer = EXCLUDED.writer,
                adapter = EXCLUDED.adapter,
                producer = EXCLUDED.producer,
                composer = EXCLUDED.composer,
                presenter = EXCLUDED.presenter,
                commentator = EXCLUDED.commentator,
                guest = EXCLUDED.guest,
                editor = EXCLUDED.editor,
                actor = EXCLUDED.actor,
                category = EXCLUDED.category,
                keyword = EXCLUDED.keyword,
                url = EXCLUDED.url,
                video = EXCLUDED.video,
                audio = EXCLUDED.audio,
                episode_num = EXCLUDED.episode_num,
                rating = EXCLUDED.rating,
                star_rating = EXCLUDED.star_rating,
                review = EXCLUDED.review,
                status = 2;
    END LOOP;

    DELETE FROM xmltv_epg
     WHERE status = 0
       AND xmltv_channel_id IN (SELECT id from xmltv_channel WHERE source = const_internalGrabber1() AND ext_id = sid);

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

    -- nur die zuletzt verarbeitete Eingabe zur Fehlersuche behalten, sonst wächst die Tabelle mit jedem Lauf
    DELETE FROM debug_grabber_xml WHERE grabber = 'internal2';
    INSERT INTO debug_grabber_xml (grabber, value) values ('internal2', input::text);

    UPDATE xmltv_epg
    SET status = 0
    WHERE xmltv_channel_id IN (SELECT id from xmltv_channel WHERE source = const_internalGrabber2() AND ext_id = sid);

    -- kurze Sendungen dieses Kanals löschen. Falls vorhanden, werden diese wieder eingetragen
    DELETE FROM xmltv_epg
    WHERE duration < 90
      AND xmltv_channel_id IN (SELECT id from xmltv_channel WHERE source = const_internalGrabber2() AND ext_id = sid);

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

        -- Leicht verschobene Sendung (±120 s, wie insert_xml): vorhandene Zeile auf die neue Startzeit
        -- setzen, damit sie ihre id behält (Event-ID für den VDR, timers.event_id, Duplikatprüfung)
        IF NOT EXISTS (SELECT 1 FROM xmltv_epg xe
                        WHERE xe.xmltv_channel_id = epg.xmltv_channel_id AND xe.start_time = epg.start_time) THEN
            UPDATE xmltv_epg
               SET start_time = epg.start_time
             WHERE id = (SELECT xe.id FROM xmltv_epg xe
                          WHERE xe.xmltv_channel_id = epg.xmltv_channel_id
                            AND xe.start_time BETWEEN epg.start_time - 120 AND epg.start_time + 120
                            AND xe.status = 0
                          ORDER BY abs(xe.start_time - epg.start_time), xe.id
                          LIMIT 1);
        END IF;

        -- INSERT
        INSERT INTO xmltv_epg
        ( xmltv_channel_id,
          start_time,
          stop_time,
          duration,
          title,
          title_episode,
          short_text,
          created_at,
          language,
          orig_language,
          country,
          icon,
          image,
          description,
          director,
          writer,
          adapter,
          producer,
          composer,
          presenter,
          commentator,
          guest,
          editor,
          actor,
          category,
          keyword,
          url,
          video,
          audio,
          episode_num,
          rating,
          star_rating,
          review,
          status)
        values
            ( epg.xmltv_channel_id,
              epg.start_time,
              epg.stop_time,
              epg.duration,
              trim((regexp_match(epg.title, '(.*?)(\((.*)?\))?$'))[1]),
              trim((regexp_match(epg.title, '(.*?)(\((.*)?\))?$'))[3]),
              epg.short_text,
              epg.created_at,
              epg.language,
              epg.orig_language,
              epg.country,
              epg.icon,
              epg.image,
              epg.description,
              epg.director,
              epg.writer,
              epg.adapter,
              epg.producer,
              epg.composer,
              epg.presenter,
              epg.commentator,
              epg.guest,
              epg.editor,
              epg.actor,
              epg.category,
              epg.keyword,
              epg.url,
              epg.video,
              epg.audio,
              epg.episode_num,
              epg.rating,
              epg.star_rating,
              epg.review,
              1)
        ON CONFLICT (xmltv_channel_id, start_time) DO UPDATE
            SET stop_time = EXCLUDED.stop_time,
                duration = EXCLUDED.duration,
                title = trim((regexp_match(EXCLUDED.title, '(.*?)(\((.*)?\))?$'))[1]),
                title_episode = trim((regexp_match(EXCLUDED.title, '(.*?)(\((.*)?\))?$'))[3]),
                short_text = EXCLUDED.short_text,
                created_at = EXCLUDED.created_at,
                language = EXCLUDED.language,
                orig_language = EXCLUDED.orig_language,
                country = EXCLUDED.country,
                icon = EXCLUDED.icon,
                image = EXCLUDED.image,
                description = EXCLUDED.description,
                director = EXCLUDED.director,
                writer = EXCLUDED.writer,
                adapter = EXCLUDED.adapter,
                producer = EXCLUDED.producer,
                composer = EXCLUDED.composer,
                presenter = EXCLUDED.presenter,
                commentator = EXCLUDED.commentator,
                guest = EXCLUDED.guest,
                editor = EXCLUDED.editor,
                actor = EXCLUDED.actor,
                category = EXCLUDED.category,
                keyword = EXCLUDED.keyword,
                url = EXCLUDED.url,
                video = EXCLUDED.video,
                audio = EXCLUDED.audio,
                episode_num = EXCLUDED.episode_num,
                rating = EXCLUDED.rating,
                star_rating = EXCLUDED.star_rating,
                review = EXCLUDED.review,
                status = 2;
    END LOOP;

    -- nur dieser Kanal: ein Löschen über ganz xmltv_epg läse je Kanal die ganze Tabelle
    DELETE FROM xmltv_epg
     WHERE status = 0
       AND xmltv_channel_id IN (SELECT id from xmltv_channel WHERE source = const_internalGrabber2() AND ext_id = sid);

    -- set all channel_id in xmltv_epg
    CALL update_xmltv_epg_channel_ids(const_internalGrabber2(), sid);
END;
$$ LANGUAGE plpgsql;

-- updates channel_mapping with the name of the channel
-- received by VDR
CREATE OR REPLACE procedure insert_vdr_channel(input text) AS $$
DECLARE
    chan RECORD;
BEGIN
    UPDATE vdr_channels
       SET status = 0
     WHERE vdr IN (SELECT DISTINCT vdr FROM json_table(input, '$[*]' COLUMNS (vdr TEXT PATH '$.vdr')));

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
        WHERE channel_id = chan.channelId;

        INSERT INTO vdr_channels (channel_id, channel_number,  channel_name, lcn, raw, vdr, channel_group, status)
        VALUES (chan.channelId, chan.channelNumber, chan.channelName, chan.lcn, chan.raw, chan.vdr, chan.channelGroup, 1)
        ON CONFLICT (vdr, channel_id) DO
        UPDATE SET channel_number = EXCLUDED.channel_number,
                   channel_name = EXCLUDED.channel_name,
                   lcn = EXCLUDED.lcn,
                   raw = EXCLUDED.raw,
                   channel_group = EXCLUDED.channel_group,
                   status = 2;
    END LOOP;

    DELETE FROM vdr_channels WHERE status = 0;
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

-- insert or update the events of a channel
-- received by VDR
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
            status = 2;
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

-- merge XMLTV and epg events for the the specific channel
CREATE OR REPLACE procedure merge(p_channel_id text) AS $$
DECLARE
    v_channel_group text;
BEGIN
    SELECT max(cm.channel_group)
      INTO v_channel_group
      FROM channel_mapping cm
     WHERE cm.channel_id = p_channel_id
       AND cm.channel_group IS NOT NULL;

    -- Altdaten löschen
    DELETE FROM epg_merge
    WHERE channel_id = p_channel_id;

    INSERT INTO epg_merge(vdr_event_id, channel_id, channel_group, start_time, stop_time, xmltv_event_id, title, short_text,
                          description, aux, season, episode, parental_rating, category, status, difference)
    SELECT ve.event_id,
           coalesce(ve.channel_id, cm.channel_id),
           v_channel_group,
           coalesce(ve.start_time, xe.start_time),
           coalesce(ve.stop_time, xe.stop_time),
           xe.id,
           coalesce(ve.title, xe.title),
           coalesce(xe.short_text, ve.short_text), -- erst xmltv, dann vdr
           coalesce(xe.description, ve.description),
           ve.aux,
           (regexp_match(xe.episode_num, 'S(\d+)\W?E(\d+)'))[1]::integer, -- season
           (regexp_match(xe.episode_num, 'S(\d+)\W?E(\d+)'))[2]::integer, -- episode
           nullif(ve.parental_rating, 0), -- 0 = keine Angabe beim VDR: dann füllt update_parental_rating aus XMLTV
           xe.category,
           1,
           abs(xe.start_time - coalesce(ve.start_time, xe.start_time))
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
    ON CONFLICT ON CONSTRAINT c_epg_merge DO NOTHING;

    -- set status to 3 where season/episode of xmltv matches eplists
    UPDATE epg_merge em
    SET status = 3,
        eplist_id = ep.id
    FROM eplists ep
    WHERE em.title = ep.title
      AND em.short_text = ep.short_text
      AND coalesce(em.season, -1) = ep.season
      AND coalesce(em.episode, -1) = ep.episode
      AND em.channel_id = p_channel_id
      AND em.status NOT IN (3, 4)
      AND em.xmltv_event_id IS NOT NULL;

    -- set status to 4 where season/episode of xmltv doesn't match eplists and fix season/episode
    UPDATE epg_merge em
    SET status = 4,
        season = ep.season,
        episode = ep.episode,
        eplist_id = ep.id
    FROM eplists ep
    WHERE em.title = ep.title
      AND em.short_text = ep.short_text
      AND ( coalesce(em.season, -1) <> ep.season OR coalesce(em.episode, -1) <> ep.episode )
      AND em.channel_id = p_channel_id
      AND em.status NOT IN (3, 4)
      AND em.xmltv_event_id IS NOT NULL;

    -- fix shorttext (mengenbasiert; bei mehreren passenden Episoden gewinnt die mit der kleinsten ID)
    UPDATE epg_merge em
       SET short_text = el.short_text, eplist_id = el.id
      FROM (SELECT DISTINCT ON (m.xmltv_event_id) m.xmltv_event_id, e.id, e.short_text
              FROM epg_merge m
              JOIN eplists e ON e.season = m.season
                            AND e.episode = m.episode
                            AND e.title = m.title
                            AND e.short_text LIKE m.short_text || ',%'
             WHERE m.channel_id = p_channel_id
               AND m.season IS NOT NULL AND m.episode IS NOT NULL
               AND m.eplist_id IS NULL
             ORDER BY m.xmltv_event_id, e.id) el
     WHERE em.channel_id = p_channel_id
       AND em.xmltv_event_id = el.xmltv_event_id;

    UPDATE channel_mapping
    SET last_merge = extract(epoch from now())
    WHERE channel_id = p_channel_id;

END;
$$ LANGUAGE plpgsql;

-- Altersfreigabe als Zahl aus Angaben wie "12", "12+", "FSK 12" oder "ab 12"; ohne Zahl NULL
CREATE OR REPLACE FUNCTION parse_rating(value text) RETURNS integer AS $$
    SELECT (substring(value from '\d{1,3}'))::integer;
$$ LANGUAGE sql IMMUTABLE;

CREATE OR REPLACE procedure update_parental_rating() AS $$
BEGIN
    -- fill parental rating
    UPDATE epg_merge em
    SET parental_rating = parse_rating((xe.rating[1]).value)
    FROM xmltv_epg xe
    WHERE em.xmltv_event_id = xe.id
      AND em.parental_rating IS NULL
      AND xe.rating IS NOT NULL
      AND (xe.rating[1]).value NOT IN ('0', '-1')
      AND parse_rating((xe.rating[1]).value) IS NOT NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE procedure fill_categories() AS $$
BEGIN
    INSERT INTO categories (category)
        SELECT DISTINCT unnest(category) AS category
          FROM epg_merge
         WHERE category IS NOT NULL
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

CREATE OR REPLACE procedure fill_other_xmltv_id() AS $$
BEGIN
    UPDATE epg_merge em
       SET other_xmltv_event_id = a.alt_epg
      FROM (SELECT m.channel_id, m.xmltv_event_id, array_agg(xe.id ORDER BY cm.merge, xe.id) alt_epg
              FROM epg_merge m
              JOIN channel_mapping cm ON cm.channel_id = m.channel_id AND cm.merge > 1
              JOIN xmltv_channel xc ON xc.source = cm.source AND xc.ext_id = cm.ext_id
              JOIN xmltv_epg xe ON xe.xmltv_channel_id = xc.id
             WHERE m.xmltv_event_id IS NOT NULL
               AND xe.start_time BETWEEN m.start_time - 599 AND m.start_time + 599
               AND xe.title = m.title
             GROUP BY m.channel_id, m.xmltv_event_id) a
     WHERE em.channel_id = a.channel_id
       AND em.xmltv_event_id = a.xmltv_event_id
       AND em.other_xmltv_event_id IS DISTINCT FROM a.alt_epg;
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

-- fix some epg descriptions
CREATE OR REPLACE procedure enhance_description(channelid TEXT) AS $$
BEGIN
    UPDATE epg_merge em
       SET description = description_change(em, em, em),
           enhanced = true
     WHERE em.channel_id = channelid
       AND NOT em.enhanced
       AND (em.other_xmltv_event_id IS NOT NULL OR em.xmltv_event_id IS NOT NULL);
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

-- insert/update new eplists data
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
        FROM eplists
        WHERE title = 'Stargate: SG1'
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
    INSERT INTO vdrs (name, host, port, tz, last_seen)
    VALUES (n, h, p, t, extract(epoch from now()))
    ON CONFLICT (name)
        DO UPDATE
        SET last_seen = EXCLUDED.last_seen,
            host = EXCLUDED.host,
            port = EXCLUDED.port,
            tz   = EXCLUDED.tz;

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
        -- mark all existing timers
        UPDATE timers
        SET status = 'X'
        WHERE vdr_id = vid
          and status = 'V';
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
        UPDATE timers
           SET timer_id = timer.timer_id
         WHERE vdr_id = tvid
           AND status IN ('U', 'D')
           AND raw_data = timer.raw;
        IF FOUND THEN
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
                status = CASE WHEN timers.status IN ('U', 'D') THEN timers.status ELSE 'V' END;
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
         WHERE id = ANY (ids) AND vdr_id = vid;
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
             sent AS (UPDATE timers tm SET sent_at = clock_timestamp(), sent_data = t.f1, sent_version = t.v FROM t WHERE tm.id = t.f3)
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
             sent AS (UPDATE timers tm SET sent_at = clock_timestamp(), sent_data = t.f1, sent_version = t.v FROM t WHERE tm.id = t.f3)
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
    WHERE  name = vdr;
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

CREATE OR REPLACE FUNCTION classify_event_ids(p_input jsonb)
    RETURNS TABLE (
                      epg_new_xmltv          jsonb, -- Liste 1
                      epg_unknown_xmltv      jsonb, -- Liste 2
                      epg_xmltv_vdr          jsonb, -- Liste 3
                      epg_new_vdr            jsonb  -- Liste 4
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
SELECT
    COALESCE((SELECT jsonb_object_agg(channel_id, j) FROM l1), '{}'::jsonb),
    COALESCE((SELECT jsonb_object_agg(channel_id, j) FROM l2), '{}'::jsonb),
    COALESCE((SELECT jsonb_object_agg(channel_id, j) FROM l3), '{}'::jsonb),
    COALESCE((SELECT jsonb_object_agg(channel_id, j) FROM l4), '{}'::jsonb)
$$ LANGUAGE sql STABLE;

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

-- trigger to set channel_group in epg_merge
DROP TRIGGER IF EXISTS epg_merge_trigger ON epg_merge;
-- kein INSERT-Trigger: merge (einziger Schreiber) setzt channel_group selbst, ohne Nachschlagen je Zeile
DROP TRIGGER IF EXISTS epg_merge_insert_trigger ON epg_merge;

CREATE OR REPLACE TRIGGER epg_merge_update_trigger
    BEFORE UPDATE OF channel_id ON epg_merge
    FOR EACH ROW
EXECUTE FUNCTION epg_merge_channelgroup();


