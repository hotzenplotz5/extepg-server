# Database ER diagram

*Deutsche Fassung: [database-er-diagram.md](database-er-diagram.md)*

The diagram shows the tables from the Flyway migrations under `src/main/resources/db/migration`. New databases are created from `B15__baseline.sql`, which combines all tables; they were originally created in:

- `V1__create_table.sql`: base tables
- `V2__searchtimer_tables.sql`: search timers
- `V5__helper_functions.sql`: helper tables for overlaps and gaps

The tables and columns are described in [tables_en.md](tables_en.md).

Only relationships defined as foreign keys are drawn as lines. All foreign keys may be `NULL`. The dotted lines therefore show non-identifying relationships with "zero or one" on the side of the referenced table.

A static SVG version is in [database-er-diagram_en.svg](database-er-diagram_en.svg). Its source is the Mermaid block below. After changing it, regenerate the Graphviz file and the SVG like this (requires Python 3 and Graphviz):

```sh
python3 docs/tools/er-mermaid2dot.py docs/database-er-diagram_en.md docs/database-er-diagram_en.dot en
dot -Tsvg docs/database-er-diagram_en.dot -o docs/database-er-diagram_en.svg
```

The script assigns the tables to four fixed groups. A new table must therefore also be added to the list `groups` in the script, otherwise it stops with an error message. Schema changes have to be made in both language versions of the Mermaid block.

![ER diagram](database-er-diagram_en.svg)

## Mermaid

```mermaid
erDiagram
    xmltv_channel {
        int id PK
        text ext_id
        text source
        text display_name
        text icon
        text url
        text grabber
        bool configured
        int status
    }

    xmltv_epg {
        int id PK
        int xmltv_channel_id FK
        text_array channel_id
        bigint start_time
        bigint stop_time
        int duration
        text title
        text title_episode
        text short_text
        text description
        text_array director
        text_array writer
        text_array adapter
        text_array producer
        text_array composer
        text_array editor
        text_array presenter
        text_array commentator
        text_array guest
        actor_array actor
        timestamp created_at
        text_array category
        text_array keyword
        text language
        text orig_language
        text icon
        text url
        text country
        video_type video
        audio_type audio
        text episode_num
        rating_array rating
        rating_array star_rating
        review_array review
        text image
        int status
    }

    xmltv_epg_errors {
        int id PK
        int xmltv_id
        jsonb xmltv_epg_entry
        timestamp time
    }

    vdr_epg {
        text channel_id
        int event_id
        bigint start_time
        bigint stop_time
        int duration
        int table_id
        int version
        text title
        text title_episode
        text short_text
        text description
        int parental_rating
        int vps
        text aux
        int status
    }

    vdr_channels {
        text channel_id
        int channel_number
        text channel_name
        int lcn
        text raw
        text vdr
        text channel_group
        int status
    }

    channel_mapping {
        text ext_id
        text channel_id
        int channel_number
        text channel_group
        text source
        int merge
        text channel_name
        text format
        bigint last_merge
        int status
    }

    eplists {
        int id PK
        text title
        text short_text
        int season
        int episode
        int nummer
        text ermittler
        text ort
        text sender
        int thetvdbseason
        int thetvdbnumber
    }
    eplist_files {
        text serie PK
        text hash
    }

    epg_merge {
        int vdr_event_id
        text channel_id
        text channel_group
        bigint start_time
        bigint stop_time
        int xmltv_event_id
        int_array other_xmltv_event_id
        text title
        text short_text
        text description
        text aux
        int season
        int episode
        int eplist_id FK
        int parental_rating
        text_array category
        int status
        int difference
        boolean enhanced
    }

    epg_merge_overlaps {
        text channel_id
        bigint previous_start_time
        bigint previous_stop_time
        text previous_title
        bigint start_time
        bigint stop_time
        text title
        int overlap_seconds
        timestamp previous_start_timestamp
        timestamp previous_stop_timestamp
        timestamp start_timestamp
        timestamp stop_timestamp
    }

    epg_merge_gaps {
        text channel_id
        bigint previous_start_time
        bigint previous_stop_time
        text previous_title
        bigint next_start_time
        bigint next_stop_time
        text next_title
        bigint gap_start_time
        bigint gap_stop_time
        int gap_duration_seconds
        timestamp previous_start_timestamp
        timestamp previous_stop_timestamp
        timestamp next_start_timestamp
        timestamp next_stop_timestamp
        timestamp gap_start_timestamp
        timestamp gap_stop_timestamp
    }

    categories {
        int id PK
        text category UK
    }
    epg_merge_pending {
        text channel_id PK
    }

    status {
        int id PK
        text key UK
        text value
    }
    debug_grabber_xml {
        text grabber
        text value
    }

    vdrs {
        int id PK
        text name UK
        text host
        text port
        text tz
        bigint last_seen
        int margin_start
        int margin_stop
    }

    timers {
        int id PK
        int vdr_id FK
        int timer_id
        int searchtimer_id
        int flags
        text channel_id
        bigint day
        bigint first_day
        int weekdays
        int event_id
        int start
        int stop
        bigint start_time
        bigint stop_time
        int priority
        int lifetime
        text filename
        text pattern
        text aux
        text raw_data
        char status
        int version
        boolean times_fixed
        timestamptz sent_at
        int sent_version
        text sent_data
    }

    timer_duplicate_done {
        int id PK
        int vdr_id FK
        text channel_id
        int xmltv_event_id
        int vdr_event_id
        int searchtimer_id
        bigint start_time
        bigint stop_time
        text title
        text short_text
        int season
        int episode
        bool done
    }

    searchtimer {
        int id PK
        text name UK
        jsonb channel_id
        jsonb channel_exclude
        jsonb channel_group
        jsonb channel_group_exclude
        text title
        int title_type
        bool title_case
        text title_exclude
        int title_exclude_type
        bool title_exclude_case
        text shorttext
        int shorttext_type
        bool shorttext_case
        text shorttext_exclude
        int shorttext_exclude_type
        bool shorttext_exclude_case
        text description
        int description_type
        bool description_case
        text description_exclude
        int description_exclude_type
        bool description_exclude_case
        text search_season
        text search_episode
        jsonb search_days
        time search_time_from_from
        time search_time_from_to
        time search_time_to_from
        time search_time_to_to
        jsonb search_category
        bool search_category_all
        jsonb search_category_exclude
        bool search_category_exclude_all
        bool check_dups_title
        bool check_dups_short_text
        bool check_dups_season
        bool check_dups_episode
        bool enabled
        bool active
        bool vps
        bool only_vdr
        bool no_series
        int priority
        int lifetime
        int vdr_id FK
        int fsk
        text filename
        text compiled
        int hits
    }

    xmltv_channel o|..o{ xmltv_epg : "has programmes"
    eplists o|..o{ epg_merge : "provides season/episode"
    vdrs o|..o{ timers : "owns timers"
    vdrs o|..o{ timer_duplicate_done : "owns duplicate status"
    vdrs o|..o{ searchtimer : "target VDR"
```

## Notes

- **Composite types:** The PostgreSQL types are shown in simplified form. `actor_array` stands for `actor_type[]`, `rating_array` for `rating_type[]`, `review_array` for `review_type[]`, `text_array` and `int_array` for `text[]` and `integer[]`. `actor_type` in turn contains `image_type` and an array of `url_type`.
- **Logical references without foreign keys:** These references are not enforced by constraints and are therefore not drawn:
  - `channel_id` in `vdr_epg`, `vdr_channels`, `epg_merge`, `timers` etc. refers to `channel_mapping.channel_id`.
  - `channel_mapping.(ext_id, source)` refers to `xmltv_channel.(ext_id, source)`.
  - `epg_merge.vdr_event_id` refers to `vdr_epg.event_id`, `epg_merge.xmltv_event_id` to `xmltv_epg.id`.
  - `timers.searchtimer_id` and `timer_duplicate_done.searchtimer_id` refer to `searchtimer.id`.
  - `vdr_channels.vdr` refers to `vdrs.name`.
  - `xmltv_epg_errors.xmltv_id` refers to `xmltv_epg.id`.
- **Composite `UNIQUE` constraints:** Mermaid cannot mark them as keys. They are:
  - `xmltv_channel(ext_id, source)`
  - `xmltv_epg(xmltv_channel_id, start_time)`
  - `vdr_epg(channel_id, event_id, start_time, table_id)`
  - `vdr_channels(vdr, channel_id)`
  - `channel_mapping(ext_id, channel_id, source, merge)`
  - `eplists(title, short_text, season, episode)`
  - `epg_merge(channel_id, start_time)`
  - `timers(vdr_id, channel_id, day, start, stop)`
