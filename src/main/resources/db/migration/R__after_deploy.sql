-- Wird bei jedem Start neu ausgeführt (der Platzhalter ändert die Prüfsumme): so gelten wieder die
-- Standardfunktionen, wenn eigene Dateien entfernt wurden. DatabaseInit installiert vorhandene eigene Dateien danach erneut.
-- Stand: ${flyway:timestamp}

CREATE OR REPLACE FUNCTION description_change(vdr RECORD, xml RECORD, toinsert RECORD) RETURNS text AS
$$
DECLARE
    result       text;
    tmpres       text;
    details      record;
    descriptions record;
    dbg          record;
BEGIN
    result := '';

    -- Alle Informationen lesen
    select * into details from epg_merge_xmltv_details_by_ids(toinsert.xmltv_event_id, toinsert.other_xmltv_event_id);
    -- select * into descriptions from epg_merge_xmltv_descriptions(toinsert.channel_id, toinsert.start_time);

    -- Verfügbar sind jetzt die folgenden Informationen
    --    details.director        text[],
    --    details.writer          text[],
    --    details.adapter         text[],
    --    details.producer        text[],
    --    details.composer        text[],
    --    details.editor          text[],
    --    details.presenter       text[],
    --    details.commentator     text[],
    --    details.guest           text[],
    --    details.actor           actor_type[],
    --    details.country         text,
    --    details.created_at      timestamp,
    --    details.video           video_type,
    --    details.audio           audio_type,
    --    details.star_rating     rating_type[],
    --    details.review          review_type[]
    --
    --    Dabei gilt:
    --        CREATE TYPE audio_type AS (
    --                 stereo           BOOL,
    --                 zweikanal        BOOL,
    --                 dolbydigital     BOOL,
    --                 dolbysurround    BOOL,
    --                 audiodescription BOOL
    --             );
    --        CREATE TYPE video_type AS (
    --                 dolby           BOOL,
    --                 f16zu9          BOOL,
    --                 hdtv            BOOL,
    --                 schwarzweiss    BOOL,
    --                 untertitel      BOOL,
    --                 wiederholung    BOOL,
    --                 film            BOOL,
    --                 series_premiere BOOL,
    --                 series_finale   BOOL,
    --                 season_premiere BOOL,
    --                 season_finale   BOOL,
    --                 live            BOOL
    --             );
    --        CREATE TYPE actor_type AS (
    --                 name text,
    --                 role text,
    --                 guest text,
    --                 image image_type,
    --                 url url_type[]
    --             );
    --        CREATE TYPE review_type AS (
    --                 type text,
    --                 source text,
    --                 lang text,
    --                 reviewer text,
    --                 review text
    --             );
    --        CREATE TYPE rating_type AS (
    --                 system text,
    --                 value text,
    --                 icon text
    --             );

    --    Dies ist eine Liste aller Grabber, die Daten geliefert habem
    --    Eine Zeile ist z.B. 'VDR', 'Die tolle Sendungsinformation'
    --    descriptions.source          text,
    --    descriptions.description     text
    --
    --    Weitere nützliche Informationen direkt in toinsert (Parameter):
    --    toinsert.channel_id           TEXT,
    --    toinsert.channel_group        TEXT,
    --    toinsert.start_time           BIGINT,
    --    toinsert.stop_time            BIGINT,
    --    toinsert.title                TEXT,
    --    toinsert.short_text           TEXT,
    --    toinsert.description          TEXT,
    --    toinsert.aux                  TEXT,
    --    toinsert.season               INTEGER,
    --    toinsert.episode              INTEGER,
    --    toinsert.parental_rating      INTEGER,
    --    toinsert.category             TEXT[],

    -- Staffel und Episode, falls vorhanden
    IF toinsert.season IS NOT NULL AND toinsert.episode IS NOT NULL THEN
        result := result || 'Staffel: ' || toinsert.season || chr(10) || 'Folge: ' || toinsert.episode || chr(10) || chr(10);
    END IF;

    IF coalesce(toinsert.description, '') <> '' THEN
        result := result || toinsert.description || chr(10) || chr(10);
    END IF;

    IF details.star_rating IS NOT NULL AND cardinality(details.star_rating) > 0 THEN
        result := result || 'Bewertung: ' ||
                  coalesce((SELECT string_agg(concat_ws(' ', r.value), ', ') FROM unnest(details.star_rating) r), '') || chr(10);
    END IF;

    IF toinsert.category IS NOT NULL AND cardinality(toinsert.category) > 0 THEN
        result := result || 'Genre: ' || array_to_string(toinsert.category, ', ') || chr(10);
    END IF;

    CASE
        WHEN details.country IS NOT NULL AND details.created_at IS NOT NULL THEN result :=
                result || 'Land: ' || details.country || ', Jahr: ' || to_char(details.created_at, 'YYYY') || chr(10);
        WHEN details.country IS NOT NULL AND details.created_at IS NULL
            THEN result := result || 'Land: ' || details.country || chr(10) || chr(10);
        WHEN details.country IS NULL AND details.created_at IS NOT NULL
            THEN result := result || 'Jahr: ' || to_char(details.created_at, 'YYYY') || chr(10);
        ELSE NULL;
        END CASE;

    tmpres := '';
    CASE
        WHEN NOT (details.audio IS NULL)
            THEN tmpres := tmpres || 'Audio: [' ||
                array_to_string(ARRAY [
                    CASE WHEN (details.audio).stereo THEN 'Stereo' END,
                    CASE WHEN (details.audio).zweikanal THEN 'Zweikanalton' END,
                    CASE WHEN (details.audio).dolbydigital THEN 'Dolby Digital' END,
                    CASE WHEN (details.audio).dolbysurround THEN 'Dolby Surround' END,
                    CASE WHEN (details.audio).audiodescription THEN 'Audiodescription' END

                ], ', ') || ']' || chr(10);
        ELSE NULL;
        END CASE;

    IF POSITION('[]' IN tmpres) = 0 THEN
        result := result || tmpres;
    END IF;

    tmpres := '';
    CASE
        WHEN NOT (details.video IS NULL)
            THEN tmpres := tmpres || 'Video: [' ||
                array_to_string(ARRAY [
                    CASE WHEN (details.video).dolby THEN 'Dolby' END,
                    CASE WHEN (details.video).f16zu9 THEN '16:9' END,
                    CASE WHEN (details.video).hdtv THEN 'HDTV' END,
                    -- Es wird zu höufig SchwarzWeiß ausgegeben und ich weiß noch nicht warum
                    -- CASE WHEN (details.video).schwarzweiss    THEN 'Schwarzweiß'      END,
                    CASE WHEN (details.video).untertitel THEN 'Untertitel' END,
                    CASE WHEN (details.video).wiederholung THEN 'Wiederholung' END,
                    CASE WHEN (details.video).film THEN 'Film' END,
                    CASE WHEN (details.video).series_premiere THEN 'Serienpremiere' END,
                    CASE WHEN (details.video).series_finale THEN 'Serienfinale' END,
                    CASE WHEN (details.video).season_premiere THEN 'Staffelpremiere' END,
                    CASE WHEN (details.video).season_finale THEN 'Staffelfinale' END,
                    CASE WHEN (details.video).live THEN 'Live' END
                ], ', ') || ']' || chr(10);
        ELSE NULL;
        END CASE;

    IF POSITION('[]' IN tmpres) = 0 THEN
        result := result || tmpres;
    END IF;

    IF details.review IS NOT NULL AND cardinality(details.review) > 0 THEN
        result := result || 'Kritik: ' ||
                  coalesce((SELECT string_agg(concat_ws(', ', r.reviewer, r.source) || ': ' || r.review, chr(10))
                   FROM unnest(details.review) r), '') || chr(10);
    END IF;

    IF details.director IS NOT NULL AND cardinality(details.director) > 0 THEN
        result := result || 'Regie: ' || array_to_string(details.director, ', ') || chr(10);
    END IF;

    IF details.writer IS NOT NULL AND cardinality(details.writer) > 0 THEN
        result := result || 'Drehbuch: ' || array_to_string(details.writer, ', ') || chr(10);
    END IF;

    IF details.adapter IS NOT NULL AND cardinality(details.adapter) > 0 THEN
        result := result || 'Adaption: ' || array_to_string(details.adapter, ', ') || chr(10);
    END IF;

    IF details.producer IS NOT NULL AND cardinality(details.producer) > 0 THEN
        result := result || 'Produzent: ' || array_to_string(details.producer, ', ') || chr(10);
    END IF;

    IF details.composer IS NOT NULL AND cardinality(details.composer) > 0 THEN
        result := result || 'Komponist: ' || array_to_string(details.composer, ', ') || chr(10);
    END IF;

    IF details.editor IS NOT NULL AND cardinality(details.editor) > 0 THEN
        result := result || 'Schnitt: ' || array_to_string(details.editor, ', ') || chr(10);
    END IF;

    IF details.presenter IS NOT NULL AND cardinality(details.presenter) > 0 THEN
        result := result || 'Moderation: ' || array_to_string(details.presenter, ', ') || chr(10);
    END IF;

    IF details.commentator IS NOT NULL AND cardinality(details.commentator) > 0 THEN
        result := result || 'Kommentar: ' || array_to_string(details.commentator, ', ') || chr(10);
    END IF;

    IF details.guest IS NOT NULL AND cardinality(details.guest) > 0 THEN
        result := result || 'Gast: ' || array_to_string(details.guest, ', ') || chr(10);
    END IF;

    IF details.actor IS NOT NULL AND cardinality(details.actor) > 0 THEN
        result := result || 'Darsteller: ' || coalesce((SELECT string_agg(a.name || CASE
                                                                               WHEN coalesce(a.role, '') <> ''
                                                                                   THEN ' (' || a.role || ')'
                                                                               ELSE '' END, ', ')
                                               FROM unnest(details.actor) a), '') || chr(10);
    END IF;

    -- Debugging und zur Ansicht
    -- Auskommentieren oder entfernen, falls nicht gewünscht
    result := result || chr(10) || chr(10);
    FOR dbg IN select distinct d.* from epg_merge_xmltv_descriptions(toinsert.channel_id, toinsert.start_time) d
        LOOP
            result := result || '(Quelle: ' || dbg.source || ')' || chr(10);
            result := result || dbg.description || chr(10) || chr(10);
        END LOOP;

    RETURN result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION create_searchtimer_filename(merge RECORD, vdr RECORD, xml RECORD) RETURNS text AS $$
DECLARE
    result TEXT;
    season_text TEXT;
    episode_text TEXT;
BEGIN
    -- Default
    -- title ~ season 'x' episode ' - ' short_text

    result := coalesce(merge.title, '');

    IF merge.season > 0 AND merge.episode IS NOT NULL THEN
        IF merge.season < 100 THEN
            season_text := to_char(merge.season, 'FM00');
        ELSE
            season_text := merge.season;
        END IF;

        IF merge.episode < 100 THEN
            episode_text := to_char(merge.episode, 'FM00');
        ELSE
            episode_text := merge.episode;
        END IF;

        result = result || '~' || season_text || 'x' || episode_text;
    END IF;

    IF merge.short_text IS NOT NULL THEN
        result = result || ' - ' || merge.short_text;
    END IF;

    -- replace ':' with '|' in filename
    result := replace(result, ':', '|');

    RETURN result;
END;
$$ LANGUAGE plpgsql;
