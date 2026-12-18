-- Aufnahmen aus dem Verzeichnis recording.dir (Job Recordings, Klasse RecordingReader).
-- Die Tabelle ist ein Abbild des Verzeichnisses: update_recordings ersetzt den Inhalt bei jedem Einlesen.

CREATE TABLE IF NOT EXISTS recordings (
    id               serial PRIMARY KEY,
    path             text NOT NULL UNIQUE,  -- Pfad des .rec-Verzeichnisses relativ zu recording.dir
    name             text NOT NULL,         -- Name wie im VDR, Ordner durch ~ getrennt
    folder           text NOT NULL,
    title            text NOT NULL,
    edited           bool NOT NULL DEFAULT false,
    pes              bool NOT NULL DEFAULT false,
    start_time       timestamp NOT NULL,    -- aus dem Verzeichnisnamen, lokale Zeit des VDR
    channel_number   int,
    resume_id        int,
    priority         int,
    lifetime         int,
    -- info-Datei
    has_info         bool NOT NULL DEFAULT false,
    channel_id       text,
    channel_name     text,
    event_id         bigint,
    event_start      bigint,
    event_duration   int,
    table_id         int,
    version          int,
    info_title       text,
    short_text       text,
    description      text,
    genres           int[],
    parental_rating  int,
    components       jsonb,
    vps              bigint,
    fps              double precision,
    frame_parameters text,
    errors           int,
    aux              text,
    info_unknown     jsonb,
    -- übrige Dateien
    video_files      int NOT NULL DEFAULT 0,
    video_size       bigint NOT NULL DEFAULT 0,
    frames           bigint,
    length           int,                   -- Sekunden, aus index und Framerate
    resume_frame     bigint,
    marks            jsonb,
    recording        bool NOT NULL DEFAULT false,
    other_files      jsonb,
    first_seen       timestamptz NOT NULL DEFAULT now(),
    last_seen        timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS recordings_start_time_idx ON recordings (start_time);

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
