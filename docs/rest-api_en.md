# REST API

*Deutsche Fassung: [rest-api.md](rest-api.md)*

All endpoints are under the base path `/extepg`, set in `MyApplication` with `@ApplicationPath("/extepg")`. The classes are in the package `extepg.rest` (`src/main/java/extepg/rest`).

Almost all calls come from the VDR plugin `vdr-plugin-extepg`. The exceptions are the search timer and timer duplicate endpoints and `getchannelsconf`. There is no authentication.

An OpenAPI description is available at `/q/openapi` (YAML, `?format=json` for JSON), an interactive Swagger UI at `/q/swagger-ui`. The source is `src/main/resources/META-INF/openapi.yaml`. The REST classes are not scanned, so a new or changed endpoint must be added there as well.

## General

- **Threads:** All endpoints run on virtual threads (`@RunOnVirtualThread`), so blocking JDBC calls are fine.
- **Database:** The actual work is done by stored procedures and functions in PostgreSQL, almost all of them in `src/main/resources/db/migration/V3__create_functions.sql`.
- **Lock:** Only `insertxmltvepg` also takes the global lock `extepg.common.DbLock.lock`, so it does not run in parallel with the internal jobs. `insertvdrepg` and `dropoutdated` deliberately write without this lock: the plugin sends continuously, and during a longer job (merge, search timers, etc.) its EPG queue would otherwise overflow. PostgreSQL handles concurrent access itself; the merge reads a consistent state, and the next merge picks up new events. `hello`, `updatemargins` and `insertvdrchannel` also write without the lock.
- **Autocommit:** Database calls run without a transaction of their own, in autocommit. A single procedure call is therefore atomic and already committed when the response is sent.
- **Errors:** Database errors are logged and answered with `500`. Some endpoints also log the request body.
- **Times:** Times are Unix timestamps in seconds.

## Overview

| Method | Path | Class | Purpose | DbLock |
|---|---|---|---|---|
| GET | `/extepg/hello` | `Hello` | VDR registers and updates its host, port and time zone | no |
| GET | `/extepg/updatemargins` | `UpdateMargins` | Store a VDR's recording margins | no |
| POST | `/extepg/insertvdrchannel` | `InsertVdrChannel` | Store a VDR's channel list | no |
| GET | `/extepg/getchannelsconf` | `GetChannelsConf` | Channel list of a VDR in the format of `channels.conf` | no |
| POST | `/extepg/insertvdrepg` | `InsertVdrEpg` | Store EPG events of one VDR channel | no |
| GET | `/extepg/dropoutdated` | `DropOutdated` | Delete outdated EPG events of a segment | no |
| POST | `/extepg/insertxmltvepg` | `InsertXmltvEpg` | Import XMLTV data from one source | yes |
| POST | `/extepg/collectedepg` | `CollectedEpg` | Compare a VDR's event IDs, send the result back to the VDR | no |
| GET | `/extepg/getepgcache` | `GetEpgCache` | Title, short text and description of all events as JSON | no |
| GET | `/extepg/getallepg` | `GetAllEpg` | Complete EPG in the format of VDR's `epg.data` | no |
| POST | `/extepg/timerupdate` | `TimerUpdate` | Take over a VDR's current timer list | no |
| GET | `/extepg/gettimerupdates` | `GetTimerUpdates` | Fetch pending timer changes for a VDR | no |
| POST | `/extepg/marktimerupdate` | `MarkTimerUpdate` | Confirm executed timer changes | no |
| GET | `/extepg/getsearchtimers` | `GetSearchTimers` | Fetch all search timers | no |
| POST | `/extepg/updatesearchtimer` | `UpdateSearchTimer` | Create or change a search timer | no |
| GET | `/extepg/gettimerduplicates` | `GetTimerDuplicates` | Fetch all timer duplicates | no |
| POST | `/extepg/deletetimerduplicates` | `DeleteTimerDuplicates` | Delete timer duplicates by ID | no |

`TriggerClient` is not an endpoint. The server uses this class to call the VDR, see [Calls to the VDR](#calls-to-the-vdr-triggerclient).

## VDR management

### GET /extepg/hello

A VDR registers with the server or updates its data. The plugin calls this endpoint regularly: every 10 minutes from the channel or hello thread, after a failure already after 30 seconds, and additionally before each timer sync (every 20 seconds). The plugin sends channels, timers and `collectedepg` only after a successful `hello`. It calls the procedure `update_vdr(name, host, port, tz)`, which creates or updates the entry in `vdrs` and sets `last_seen` to the current time.

Query parameters:

| Name | Required | Description |
|---|---|---|
| `machineName` | yes | Name of the VDR (`SVDRPHostName`), key in `vdrs` |
| `host` | yes | Host or IP at which the server reaches the VDR. Only `[A-Za-z0-9.-]+` is allowed |
| `port` | yes | Port of the plugin's HTTP server, 1–65535 |
| `tz` | yes | Time zone of the VDR as IANA ID, e.g. `Europe/Berlin`. Offsets such as `+01:00` or `UTC+1` are rejected. Needed for the dates in `gettimerupdates` and the time filters of the search timers |

Responses:
- `200`: stored.
- `400`: `machineName`, `host`, `port` or `tz` is missing or invalid.
- `500`: database error.

### GET /extepg/updatemargins

Stores the recording margins of a VDR. Calls `update_margins(vdr, mstart, mstop)`, which sets `vdrs.margin_start` and `vdrs.margin_stop`.

Query parameters:

| Name | Required | Description |
|---|---|---|
| `machineName` | yes | Name of the VDR |
| `marginStart` | yes | Margin before the start in minutes, integer 0–1440 |
| `marginEnd` | yes | Margin after the end in minutes, integer 0–1440 |

Responses:
- `200`: stored. An unknown VDR is silently ignored.
- `400`: `machineName`, `marginStart` or `marginEnd` is missing, or a value is not an integer from 0 to 1440.
- `500`: database error.

## EPG from the VDR

### POST /extepg/insertvdrchannel

Stores a VDR's channel list. Calls `insert_vdr_channel(input)`, which creates or updates the channels in `channel_mapping` with `source = 'vdr'`. In addition, the channel list per VDR is stored in `vdr_channels`. The plugin always sends the complete list: channels of a reporting VDR that are missing from it are deleted from `vdr_channels`.

Body: JSON array with one object per channel:

```json
[
  {
    "channelId": "S19.2E-1-1019-10301",
    "channelName": "Das Erste HD",
    "channelNumber": 1,
    "group": "Öffentlich-Rechtliche",
    "lcn": 0,
    "raw": "<channel line from channels.conf>",
    "vdr": "vdr1"
  }
]
```

Responses:
- `200`: stored.
- `500`: error. The first 2000 characters of the body are logged.

### GET /extepg/getchannelsconf

Returns the channel list of a VDR from `vdr_channels` in the format of its `channels.conf`. Calls `get_vdr_channels_conf(vdr)`.

The channel lines are the lines the plugin sends in `raw` (`cChannel::ToText`), sorted by channel number. The plugin does not send group separators as lines of their own but as the group of the following channels. They are turned back into separator lines:

- `:Group` before the first channel of a new group.
- `:@n Group` if the channel number is not consecutive, so that the VDR assigns the same numbers when reading the file. If such a gap lies inside a group, the group name is repeated.
- Before the first channel there is a separator only if it has a group or is not number 1.

Channels without a channel line are left out. The data is as of the last channel list the VDR sent (every 10 minutes).

Query parameters:

| Name | Required | Description |
|---|---|---|
| `vdr` | yes | Name of the VDR as reported in `hello` |

Example:

```
Das Erste HD;ARD:11494:HC23M5O35P0S1:S19.2E:22000:5101=27:5102=deu@3:5104;5105:2:6000:1019:10301:0
ZDF HD;ZDFvision:11362:HC23M5O35P0S1:S19.2E:22000:6110=27:6120=deu@3:6130;6131:2:6000:1011:11110:0
:Privat
RTL:12187:HC34M2S0:S19.2E:27500:163=2:104=deu@3:105:0:12003:1:1089:0
:@100 Radio
Radio1:12265:HC56M2S0:S19.2E:27500:0:101=deu@3:0:0:28721:1:1201:0
```

Responses:
- `200`: `text/plain` in UTF-8, every line ends with a line break. Empty body if there are no channels for the VDR.
- `400`: `vdr` is missing.
- `500`: error.

### POST /extepg/insertvdrepg

Stores EPG events of one channel that the VDR received itself. Calls `insert_vdr_epg(channelId, input)` and writes to `vdr_epg`. The key is `(channel_id, event_id, start_time, table_id)`. Existing events are updated.

- If the title ends with a part in parentheses, e.g. `Tatort (Folge 1234)`, that part goes to `title_episode`.
- Empty titles become `Kein Titel vorhanden`.

Headers:

| Name | Required | Description |
|---|---|---|
| `X-ChannelId` | yes | Channel ID in VDR format |

Body: JSON array of events. Further fields the plugin sends (e.g. `xmltv_event_id`) are ignored:

```json
[
  {
    "event_id": 12345,
    "start_time": 1765101600,
    "duration": 5400,
    "table_id": 78,
    "version": 3,
    "title": "Tatort",
    "short_text": "...",
    "description": "...",
    "parental_rating": 12,
    "vps": 0,
    "aux": ""
  }
]
```

Responses:
- `200`: stored.
- `400`: `X-ChannelId` is missing or empty.
- `500`: error. The first 2000 characters of the body are logged.

### GET /extepg/dropoutdated

The VDR reports that a new version applies to an EPG segment. The server then deletes outdated events of that segment. Calls `drop_outdated_segments(channelId, segmentStart, segmentEnd, tableId, vers)`.

It deletes the rows in `vdr_epg` of the channel that fall within the segment and for which one of these conditions holds:
- The `table_id` is higher than the reported one.
- The `table_id` is the same, but the `version` differs.

The plugin sends this call only after it has sent the matching events with `insertvdrepg`. The new events already carry the reported version, so they are kept.

Query parameters, all required:

| Name | Description |
|---|---|
| `channelid` | Channel ID |
| `segmentstart` | Start of the segment |
| `segmentend` | End of the segment |
| `tableid` | Table ID of the segment |
| `version` | Valid version of the segment |

Responses:
- `200`: processed.
- `400`: `channelid` is missing, or a numeric value is missing or not a number.
- `500`: database error.

### POST /extepg/collectedepg

The VDR reports all event IDs it currently knows. The plugin sends this list about every 2 minutes. The server looks up the VDR's host and port in `vdrs`, then answers `200` and continues in its own virtual thread:

1. `classify_event_ids_rows(input)` compares the reported IDs with `epg_merge` and builds four lists, as one row per list and channel. The server queries each list separately, without sorting the whole result and with `work_mem = 64MB` for this transaction, so that no temporary files are written (`classify_event_ids` returns the same lists as one JSON object each). Values that are not integers in the `int` range, and channels whose value is not an array, are ignored:
   - `epg_new_xmltv` (list 1): XMLTV events the VDR does not have yet. Programmes that have already ended are not sent.
   - `epg_unknown_xmltv` (list 2): IDs above `0xFFFF` that no longer exist on the server.
   - `epg_xmltv_vdr` (list 3): XMLTV IDs for which a VDR event now exists.
   - `epg_new_vdr` (list 4): VDR events that have not ended yet and that the VDR is missing. This list is normally empty.
2. From these rows the server builds the JSON `{"epg_new_xmltv": {...}, "epg_unknown_xmltv": {...}, "epg_xmltv_vdr": {...}, "epg_new_vdr": {...}}` and keeps it in memory only gzip-compressed; after a VDR restart it is often several tens of MB.
3. The result goes to the VDR with `POST /triggerpost?name=epgupdate`, with a `Content-Length` (the HTTP server in the plugin does not accept requests with `chunked` transfer encoding). If the VDR sent its report with `Accept-Encoding: gzip` (newer plugins), it is sent compressed with `Content-Encoding: gzip`, otherwise it is decompressed while sending. The database connection has already been released at that point. If all four lists are empty, nothing is sent. Only one response is built and sent at a time; reports from other VDRs wait until it is done.

Query parameters:

| Name | Required | Description |
|---|---|---|
| `vdr` | yes | Name of the VDR, as in `vdrs.name` |

Body: JSON object. The key is the channel ID, the value is an array of event IDs:

```json
{
  "S19.2E-1-1019-10301": [12345, 12346, 70001],
  "S19.2E-1-1019-10302": [4711]
}
```

Responses:
- `200`: accepted. Errors in the later processing only show up in the log.
- `400`: `vdr` is missing, or the body is not a JSON object.
- `404`: the VDR is unknown (has not registered via `hello` yet).
- `500`: database error while looking up the VDR.

If the VDR answers `epgupdate` with `503` because it is busy with EPG itself, the server does not resend anything. The next `collectedepg` recalculates the lists anyway.

## XMLTV

### POST /extepg/insertxmltvepg

Imports an XMLTV file. Calls `insert_xml(src, inputtext)`. The import runs as one procedure call under `DbLock`.

Steps:
1. The procedure first marks all channels and events of the source as outdated (`status = 0`). Short programmes (under 90 seconds) of the source are deleted and created again if they are still delivered.
2. It creates or updates the channels from the file in `xmltv_channel`. New channels get `configured = true`.
3. It takes over the programmes into `xmltv_epg`, but only for channels with `configured = true`.
4. Events of the source that were no longer delivered are deleted, as are channels without a `<channel>` element and without events. If a programme has no end, the start of the next programme on the channel is used.

Query parameters:

| Name | Required | Description |
|---|---|---|
| `src` | yes | Name of the source, e.g. `sample1` |

Body: XMLTV document as text.

Responses:
- `200`: imported.
- `400`: `src` is missing. Response text `parameter src is required`.
- `500`: error.

## EPG to the VDR

### GET /extepg/getepgcache

Returns title, short text and description of all entries in `epg_merge` that have a title. The plugin loads this data at startup and whenever the server sends it `GET /trigger?name=epgcache`.

Response: `200` with a JSON object. The key is `<channel_id>.<event_id>`. The event ID is the VDR event ID, or the XMLTV event ID if there is none.

The server keeps the data in memory only gzip-compressed and decompresses it while sending. Clients that send `Accept-Encoding: gzip` get it compressed directly (`Content-Encoding: gzip`).

```json
{
  "S19.2E-1-1019-10301.12345": {
    "title": "Tatort",
    "short_text": "",
    "description": "..."
  }
}
```

Without data the response is `{}`. On error the response is `500`.

The result is cached in memory and only recalculated if `epg_merge` has changed since the last calculation. A result calculated while an EPG cycle is running is returned, but not cached.

### GET /extepg/getallepg

Returns the complete EPG of all channels in `channel_mapping` in the text format of VDR's `epg.data`, with `C <channel> … c` per channel. The server reads it channel by channel via `get_epg_data_channelid()` (same result as `get_all_epg_data()`, but without building the whole text at once).

The server keeps the EPG in memory only gzip-compressed and decompresses it while sending. Clients that send `Accept-Encoding: gzip` (e.g. `curl --compressed`) get it compressed directly (`Content-Encoding: gzip`). If the endpoint is not called for 30 minutes, the server releases the cache.

The result is cached in `extepg.common.AllEpgCache`. Without `renew=true`, the endpoint returns the stored result as long as `epg_merge` has not changed since. Otherwise it is recalculated. A result calculated while an EPG cycle is running is returned, but not stored. The cache is not precalculated (the plugin does not call this endpoint); it is calculated on the first call after a change. Parallel calls wait for a running calculation and use its result.

Query parameters:

| Name | Required | Description |
|---|---|---|
| `renew` | no | `true` forces a recalculation, even if `epg_merge` has not changed |

Responses:
- `200`: EPG as text, empty if there is no data.
- `500`: error.

## Timers

Timers are synchronised between VDR and server in several steps. The state is kept in the column `timers.status`:

| Status | Meaning |
|---|---|
| `V` | matches the VDR |
| `A` | created on the server, must be added in the VDR |
| `U` | changed on the server, must be changed in the VDR |
| `D` | deleted on the server, must be deleted in the VDR |
| `X` | only used internally during `timerupdate`: no longer in the VDR's new list |

Steps in the plugin, every 20 seconds after a successful `hello`:
1. The VDR reports its recording margins with `updatemargins`.
2. It fetches the pending changes with `gettimerupdates`, one after another for `D`, `U` and `A`. It executes each group and confirms it right away with `marktimerupdate`. Entries it could not process are confirmed as well.
3. It reports its timer list with `timerupdate` if it has changed since the last successful report, but at least every 10 minutes.

### POST /extepg/timerupdate

Takes over the complete timer list of a VDR. Calls `update_timer(timerlist)`:

1. With `type = "upd"`, all of this VDR's timers with status `V` are first set to `X`.
2. Each reported timer is inserted or updated and gets status `V`. The key is `(vdr_id, channel_id, day, start, stop, weekdays)`. For repeating timers (`weekdays > 0`), `day` is stored as `0`. If the existing timer has status `U` or `D` (pending change from the GUI), only `timer_id` and `raw_data` are taken over; the status and all other values are kept. Entries without VDR or channel, and timers of unknown VDRs, are skipped.
3. Timers that still have status `X` afterwards no longer exist in the VDR. They are marked as done in `timer_duplicate_done` and then deleted.

The VDR reports only its own local timers, not remote timers of other VDRs. After a successful update the server publishes the event `TimerUpdate` with the value `VDR` on the Vert.x event bus, so that the GUI (`TimerGridView`) reloads.

Body: JSON object, as the plugin sends it. A JSON array with this object is accepted as well. Further per-timer fields the plugin sends (`change`, `updateType`) are ignored:

```json
{
  "vdr": "vdr1",
  "type": "upd",
  "data": [
    {
      "vdr": "vdr1",
      "timerId": 3,
      "flags": 1,
      "channelId": "S19.2E-1-1019-10301",
      "day": 1765062000,
      "firstDay": 0,
      "weekdays": 0,
      "eventId": 12345,
      "start": 2015,
      "stop": 2200,
      "startTime": 1765135500,
      "stopTime": 1765141200,
      "priority": 50,
      "lifetime": 99,
      "file": "Tatort",
      "pattern": "",
      "aux": "",
      "text": "<timer line as in timers.conf>"
    }
  ]
}
```

Responses:
- `200`: taken over.
- `500`: error. The body is logged and no event is published.

### GET /extepg/gettimerupdates

Returns the pending timer changes of one type for a VDR. Calls `get_timer_update(vdr, type)`. For each timer returned, the time and content of the handover are recorded (`timers.sent_at`, `timers.sent_version`, `timers.sent_data`), see `marktimerupdate`.

Query parameters:

| Name | Required | Description |
|---|---|---|
| `vdr` | yes | Name of the VDR |
| `type` | yes | `A`, `U` or `D`, see the status table above |

Response: JSON array with one object per timer:

| Field | Content |
|---|---|
| `f1` | `A`/`U`: new timer line in `timers.conf` format. Dates are converted to the VDR's time zone (`vdrs.tz`). `D`: previous timer line |
| `f2` | `U`: previous timer line, so that the VDR can find the timer. Otherwise empty |
| `f3` | ID of the timer on the server (`timers.id`). Reported back in `marktimerupdate` |

Responses:
- `200`: JSON array, or an empty body if nothing is pending.
- `400`: `vdr` or `type` is missing.
- `500`: error.

### POST /extepg/marktimerupdate

Confirms the timer changes the VDR has executed. Calls `mark_update_timer(vdr, timerdesc, mod)`:

- `del`: The timers are deleted from `timers`.
- `add` and `upd`: The timers get status `V`.

Only timers of the reporting VDR are changed. If a timer was edited in the GUI after `gettimerupdates` delivered it, the confirmation only applies to the delivered state:
- `add`/`upd`: The timer stays or becomes `U`. `raw_data` is set to the delivered timer line, so that the VDR finds the timer for the next change. A deletion marked in the meantime (`D`) is kept.
- `del`: If the deleted timer has been edited again in the meantime (status no longer `D`), it is not deleted but gets status `A` and is created again in the VDR.

Afterwards the event `TimerUpdate` is published, as with `timerupdate`.

Headers:

| Name | Required | Description |
|---|---|---|
| `X-VDR` | yes | Name of the VDR |
| `X-MOD` | yes | `add`, `upd` or `del` |

Body: JSON array of server IDs (`f3` from `gettimerupdates`), e.g. `[17, 18]`.

Responses:
- `200`: processed.
- `400`: `X-VDR` is missing, or `X-MOD` is not `add`, `upd` or `del`.
- `500`: error. The first 2000 characters of the body are logged.

## Search timers

These two endpoints read and write the table `searchtimer`. There is no caller in the repository or in the plugin yet.

### GET /extepg/getsearchtimers

Returns all search timers. Calls `get_searchtimer()`.

Response: JSON array with one object per search timer. It holds all columns of `searchtimer` except `filename` and `compiled`, see [tables_en.md](tables_en.md#searchtimer). One computed field is added, and `hits` has a special meaning:

| Field | Content |
|---|---|
| `vdr_name` | Name of the VDR for `vdr_id` (computed) |
| `hits` | Column `hits`: matches in `epg_merge` when the search timer was last run or saved. `-1` for an invalid search expression, `0` if not counted yet |

Responses:
- `200`: JSON array, or an empty body if there are no search timers.
- `500`: error.

### POST /extepg/updatesearchtimer

Creates or changes a search timer. Calls `update_searchtimer(timer)`.

- If `id` is greater than `0`, the search timer with that ID is changed. The VDR is looked up by `vdr_name`. Only if there is no VDR with that name is `vdr_id` used. If there is no search timer with that ID, the call fails (`500`).
- Otherwise a new search timer is created. The VDR is looked up by `vdr_name`, and `vdr_id` is ignored.

A trigger on `searchtimer` regenerates the search pattern in `compiled` on every write. If the search pattern has changed, it also recounts `hits`. `filename` cannot be set through this endpoint. After a successful save the server publishes the event `SearchTimerUpdate` with the value `VDR` on the Vert.x event bus, so that the GUI (`SearchTimerGridView`) reloads.

Body: JSON array with one object, in the same form as the response of `getsearchtimers` (without `hits`). The example contains all fields that `update_searchtimer` reads. Missing fields are taken as `null`, so on a change they are cleared.

```json
[
  {
    "id": 0,
    "name": "Tatort",
    "vdr_id": 1,
    "vdr_name": "vdr1",

    "channel_id": ["S19.2E-1-1019-10301"],
    "channel_exclude": [],
    "channel_group": [],
    "channel_group_exclude": [],

    "title": "Tatort",
    "title_type": 1,
    "title_case": false,
    "title_exclude": null,
    "title_exclude_type": null,
    "title_exclude_case": false,

    "shorttext": null,
    "shorttext_type": null,
    "shorttext_case": false,
    "shorttext_exclude": "Wiederholung",
    "shorttext_exclude_type": 2,
    "shorttext_exclude_case": false,

    "description": null,
    "description_type": null,
    "description_case": false,
    "description_exclude": null,
    "description_exclude_type": null,
    "description_exclude_case": false,

    "search_season": null,
    "search_episode": null,
    "fsk": null,
    "no_series": false,

    "search_days": ["sun"],
    "search_time_from_from": "20:00:00",
    "search_time_from_to": "20:30:00",
    "search_time_to_from": null,
    "search_time_to_to": null,

    "check_dups_title": true,
    "check_dups_short_text": true,
    "check_dups_season": false,
    "check_dups_episode": false,

    "enabled": true,
    "active": true,
    "vps": false,
    "only_vdr": false,
    "priority": 50,
    "lifetime": 99,

    "search_category": [],
    "search_category_exclude": [],
    "search_category_all": false,
    "search_category_exclude_all": false
  }
]
```

`enabled` switches the search timer on or off (if the field is missing, the current value is kept; new search timers default to `true`). `active`, by contrast, is the "active" flag of the created VDR timers.

The `*_type` fields set the kind of search: `1` = exact, `2` = contains (`LIKE`), `3` = regular expression. If a search term is `null` or empty, that field is not searched.

`channel_id`, `channel_exclude`, `channel_group`, `channel_group_exclude`, `search_category` and `search_category_exclude` are JSON arrays of strings. An empty array or `null` means no restriction.

`search_season` and `search_episode` are text, either a single number or a range `from-to`, e.g. `"1-3"`. One side of the range may be left out, e.g. `"3-"` (3 and up) or `"-3"` (up to 3).

`fsk` is an age rating: only programmes with `parental_rating >= fsk` are found. `null` means no restriction.

`no_series` set to `true` finds only programmes for which neither season nor episode is known. Combined with `search_season` or `search_episode` there are no hits. If the field is missing, `false` applies.

The time fields use the format `HH:MM:SS`. `search_time_from_*` limits the start of the programme, `search_time_to_*` its end, both in the VDR's time zone. If the start of a window is later than its end, e.g. `23:00:00` to `01:00:00`, the window spans midnight.

`search_days` holds the weekdays as abbreviations as PostgreSQL produces them with `to_char(..., 'dy')`, i.e. `mon` to `sun`. An empty array or `null` means all days.

Responses:
- `200`: stored.
- `500`: error, e.g. a duplicate name.

## Timer duplicates

These two endpoints read and delete entries of the table `timer_duplicate_done`, see [tables_en.md](tables_en.md#timer_duplicate_done). The search timers record there the programmes for which they have already created or adopted a timer. A deleted entry no longer counts as done: if a search timer finds the programme again, it creates a timer again. This is the same as deleting in the GUI under "Timer duplicates". There is no caller in the repository or in the plugin yet.

### GET /extepg/gettimerduplicates

Returns all entries, newest first (`start_time` descending). Calls `get_timer_duplicate_done()`.

Response: JSON array, one object per entry:

| Field | Content |
|---|---|
| `id` | ID of the entry, for `deletetimerduplicates` |
| `vdr_name` | Name of the VDR (computed from `vdr_id`) |
| `channel_id` | Channel ID |
| `channel_name` | Channel name from `channel_mapping` (computed) |
| `start_time`, `stop_time` | Start and end of the programme |
| `title`, `short_text`, `season`, `episode` | Programme data the duplicate check compares |
| `searchtimer_id` | Search timer that created or adopted the timer |
| `done` | `true` once the timer has disappeared from the VDR, i.e. the programme was recorded |

```json
[
  {
    "id": 17,
    "vdr_name": "vdr1",
    "channel_id": "S19.2E-1-1019-10301",
    "channel_name": "Das Erste HD",
    "start_time": 1765101600,
    "stop_time": 1765107000,
    "title": "Tatort",
    "short_text": "Borowski und der Schatten des Mondes",
    "season": null,
    "episode": null,
    "searchtimer_id": 3,
    "done": false
  }
]
```

Responses:
- `200`: JSON array, or an empty body if there are no entries.
- `500`: error.

### POST /extepg/deletetimerduplicates

Deletes entries by ID. Body: JSON array with the IDs from `gettimerduplicates`, e.g. `[17, 18]`. Unknown IDs are ignored.

Responses:
- `200`: the body is the number of deleted entries, e.g. `2`.
- `400`: the body is not a JSON array of integers.
- `500`: error.

## Calls to the VDR (TriggerClient)

`TriggerClient` sends HTTP requests to the HTTP server in the plugin. Host and port come from `vdrs`, as the VDR reported them with `hello`. The connect timeout is 5 seconds. For `trigger`, the timeout until the response headers is also 5 seconds, and 15 seconds for the whole call. For `triggerpost` (`epgupdate`), it is 120 seconds until the response headers and 180 seconds for the whole call, because the VDR first processes the lists and then answers.

| Call | Triggered by | Effect in the plugin | Plugin's response |
|---|---|---|---|
| `GET /trigger?name=epgcache` | job `triggerEpgCache` (`VDRTrigger`) for all VDRs, in parallel | reloads `getepgcache` and waits for it up to 4 seconds | `200` if the cache was replaced within that time; `202` if loading continues in the background; `502` if loading failed |
| `POST /triggerpost?name=epgupdate` | `collectedepg`, with the four lists as JSON body | applies the lists to the VDR's EPG | `200`; `503` while another EPG operation is running; `400` for invalid JSON |

Logging:
- If the VDR is not reachable, this is only logged at `DEBUG`, because VDRs do not have to run all the time.
- If the VDR is reachable on `triggerpost` but does not answer in time, this is logged at `WARN`, because the update may not have arrived.
- `503` is logged at `INFO`.
- All other responses except 2xx are logged at `WARN`, with the response body.
