# User manual

*Deutsche Fassung: [handbuch.md](handbuch.md)*

This manual describes the web interface of the extepg server. Installation and configuration are in the
[README](../README.md), the REST interface in [rest-api_en.md](rest-api_en.md).

## Overview

The server collects EPG from several sources, merges it and passes it on to the VDRs:

1. **EPG of the VDRs:** The plugin `vdr-plugin-extepg` reports the EPG the VDR receives itself.
2. **External sources:** XMLTV files from external grabbers and the two internal grabbers.
3. **Merging:** About every three minutes the server merges the sources per VDR channel, but only for
   channels whose EPG or mapping has changed since. Which source belongs to which
   channel is set by the [channel mapping](#channel-mapping). Season and episode are added from the episode lists of
   eplists.de.
4. **Search timers:** Right after that the [search timers](#search-timers) run and create timers for matching
   programmes.
5. **VDR:** The VDRs fetch the merged EPG and the timer changes.

Timers are synchronised with the VDRs about every 20 seconds. Changes in the web interface therefore reach the VDR
shortly, but not instantly.

## General use

The web interface is available at `http://<server>:8080/`. The menu is on the left (☰ shows and hides it), the
buttons of the current page are at the top.

- **Language:** English or German. Initially the browser's language is used; it can be switched at the top right.
  The choice is stored in the browser.
- **Search fields** (with a magnifying glass) are available in all overviews. They search all columns and ignore case.
  With several words, every word must appear somewhere: `tatort ard` finds Tatort timers on ARD channels.
- **VDR selection:** In the timer and search timer overviews, the "All VDRs" selection next to the search field can
  limit the list to the entries of one VDR. It works together with the search field; the ✕ removes it again.
- **Sorting:** Clicking a column header with arrows sorts by that column.
- **Refresh:** The timer and search timer overviews update themselves when something changes, also through a VDR or a
  search timer run. Channel mapping and timer duplicates have a *Refresh* button for this.

## Timers

This page shows the timers of all VDRs.

### Columns

| Column | Content |
|---|---|
| Channel | Name of the channel. If no VDR has reported the channel (e.g. an outdated channel list), the channel ID is shown |
| ⚙ | State of the synchronisation with the VDR, see below |
| Days | For repeating timers the weekdays as letters (`MTWTFSS`, `-` = not set) |
| Time | Date and time from–to, in the VDR's time zone |
| Event | Title (the file name if there is no EPG), below it the short text and – for timers of a search timer – 🔍 with its name |
| Episode | Season and episode, e.g. `S02E05` |
| VDR | Name of the VDR, below it the file name of the recording |

On the right of each row: ✎ opens the timer for editing, 🗑 deletes it.

Clicking a row shows the EPG of the programme. Clicking the search timer name (🔍) opens the search timer.

### Synchronisation with the VDR

The ⚙ column and the font show whether the VDR already has the current state:

| Display | Meaning |
|---|---|
| no icon | the timer exists like this in the VDR |
| ＋ | new, will be added in the VDR |
| ± | changed, will be changed in the VDR |
| − | deleted, will be deleted in the VDR |
| normal font | timer active, synchronised |
| bold, violet | timer active, change not yet in the VDR |
| italic, red | timer inactive, synchronised |
| italic, violet | timer inactive, change not yet in the VDR |

### Duplicates

An icon ⧉ before the title marks a **duplicate**: a timer without a search timer whose programme a search timer is
already recording or has recorded elsewhere. The tooltip names the search timer, time and channel. Such timers are
usually unnecessary. With *Duplicates only* in the header the list shows only these timers.

### Timers that no longer match their search timer

When a search timer is changed, the timers it has already created are kept, even if their programme no longer meets the
new criteria. *No longer matching* in the header shows only such timers: timers of a search timer whose programme is no
longer a hit of its search, or whose search timer now belongs to another VDR. Future single timers for which a programme
is found in the EPG are considered. Timers of a search timer with an invalid search expression are not checked. With the
header checkbox the timers found can be selected and then deleted together.

### Editing several timers

Timers can be selected with the boxes on the left. *delete*, *activate* and *deactivate* in the header apply to all
selected timers. *invert selection* selects the visible timers that are not selected and deselects the others. When
the filter changes, the selection is cleared, so that no hidden timers are changed as well.

*Inactive only* in the header shows only timers that are inactive in the VDR, e.g. to activate them again together.

Next to the search field and the VDR selection there is a search timer selection ("All search timers"): it shows only
the timers of one search timer, with *(without search timer)* only the timers that belong to no search timer.

### Adding and editing timers

*New timer* opens an empty dialog, ✎ the dialog for an existing timer.

| Field | Meaning |
|---|---|
| Active | Timer active or inactive in the VDR |
| Channel | Channel of the recording. Cannot be changed for existing timers |
| Title, Short text | Display only, for existing timers |
| Server | VDR that records |
| Directory | File name of the recording; `~` separates directories, e.g. `Series~Tatort` |
| Weekday | For repeating timers the weekdays. Empty = single recording |
| Date | Day of the recording, for repeating timers the first day |
| Start, End | Time in format `HH:MM`. If the end is before the start, the recording ends on the next day |
| VPS | Control the recording via VPS |
| Priority, Lifetime | Values for the VDR, 0–99 |

A single timer that is already over is not saved.

If you change the times of a timer created by a search timer, these times stay fixed. Otherwise the server moves the
times of such timers along when the programme moves in the EPG.

## Search timers

Search timers search the merged EPG and create a timer on their VDR for each matching programme. They run after every
merge, i.e. about every three minutes.

### Overview

| Column | Content |
|---|---|
| Active | Switch the search timer on or off, directly with a click |
| Timers active | Whether new timers are created as active or inactive in the VDR, switchable directly with a click. Timers already created keep their state |
| Name | Name of the search timer |
| Search criteria | Summary of all criteria set, complete in the tooltip |
| Hits | Matching programmes at the last run or save; `-1` for an invalid search expression |
| VDR | VDR on which the timers are created |

On the right: ✎ edit, ▶ [test run](#test-run), 🗑 delete. Deleting a search timer keeps the timers it has already
created.

### Editing a search timer

The general settings are at the top, below them collapsible sections for the criteria. A collapsed section shows in one
line what is set, or *– no restriction –*. Sections with settings are expanded when the dialog opens.

**General**

| Field | Meaning |
|---|---|
| Name | Unique name |
| VDR | VDR on which the timers are created. Only channels known to this VDR are searched |
| Search timer active | When switched off, the search timer creates no new timers. Timers already created are kept and still follow moved programmes |
| Timer active | Whether the created timers are active or inactive in the VDR. Not to be confused with *Search timer active* |
| VPS | Created timers use VPS |
| Only VDR EPG | Only find programmes the VDR has in its own EPG, no pure XMLTV programmes |
| Priority, Lifetime | Values for the created timers, 0–99 |

All criteria must match at the same time. An empty criterion does not restrict.

**Title, Short text, Description**

Per field a search term (*Search for…*) and an exclusion term (*But not for…*), each with a kind of search:

| Kind | Matches if the field … |
|---|---|
| Exact | equals the term |
| Contains | contains the term |
| Regexp | matches the regular expression (PostgreSQL syntax). An invalid expression is reported when saving |

*Match case* distinguishes between `Tatort` and `tatort`.

Example: title *contains* `Tatort`, short text *but not* `Wiederholung`.

**Channels, Channel groups**

*Only search these …* limits the search to the selected channels or groups, *But not these …* excludes channels or
groups.

**Categories**

| Setting | Effect |
|---|---|
| Only search these categories | The programme has at least one of the selected categories |
| + Exactly these categories only | The programme only has categories from the selection (and at least one) |
| But not these categories | The programme has none of the selected categories |
| + Exclude exactly these categories only | Only programmes whose categories are all in the selection are excluded |

**Season/Episode/Rating**

- *Season* and *Episode* take a number or a range: `3`, `1-3`, `3-` (3 and up), `-3` (up to 3). Programmes without
  this information are then not found.
- *Rating from* only finds programmes with at least this parental rating; programmes without a rating are then not
  found.
- *Only programmes without season/episode* only finds programmes that belong to no series: neither season nor episode
  is known. Season and episode are then disabled. Daily soaps with an episode number but no season are left out as well.

**Days/Time**

- *Start from/until* limits the start of the programme, *End from/until* its end, both in the VDR's time zone. If the
  start of a window is later than its end, e.g. 23:00 to 01:00, it spans midnight.
- *Days* limits to weekdays. No selection means all days.

**Duplicates**

With *Check for duplicates* the search timer creates no timer for a programme that has already been recorded or
scheduled. The checked fields (title, short text, season, episode) are compared with all entries of the
[timer duplicates](#timer-duplicates) – across all search timers. If a checked field is missing for a programme (e.g. no
short text), it only matches entries where it is missing as well. At least one of the checked fields must have a value,
otherwise there is no duplicate check.

Typical for series: *Title* and *Short text*, or *Title*, *Season* and *Episode*.

Independently of this, a search timer never creates two timers for the same programme.

**Buttons**

*Test* starts a [test run](#test-run) with the values in the dialog, without saving. *Save* stores the search timer; it
runs at the next cycle. If an input is invalid, the section concerned is expanded and the field is marked.

### What happens during a run

For every programme found, the search timer checks in turn:

1. Is the channel on its VDR? If not, the programme is skipped.
2. Has it already been recorded or scheduled according to the duplicate check? Then it is skipped.
3. Is there already a timer without a search timer for it, e.g. created manually in the VDR? Then the search timer
   adopts this timer instead of creating a second one. Its times stay unchanged.
4. Otherwise it creates a new timer. Start and end include the VDR's margins, with VPS the VPS time. The file name is
   `Title~01x05 - Short text` (customisable, see README).

Every programme created or adopted is entered in the [timer duplicates](#timer-duplicates).

If a programme later moves in the EPG, the server adjusts the timer's times, as long as they were not changed manually.

### Test run

▶ in the overview or *Test* in the dialog shows all programmes the search timer would find now, with channel, time,
title, short text, episode, rating and category. The duplicate check is not applied, and no timers are created.

- Clicking a row shows the description.
- *Create timer* opens the timer dialog with the values of this programme, e.g. to record a single episode manually.

## Channel mapping

This page sets which external EPG channels belong to which VDR channel. Without a mapping, a channel only gets the EPG
the VDR receives itself.

### Overview

Per VDR channel: number, channel group, name, channel ID, and on the right the mappings in the form
`1. Display name, source (ext ID)`. ✎ opens the dialog.

### Editing a mapping

The current mappings are at the top, below them all channels of the external sources with logo, name, source and ext ID.

- ＋ in the list adds a channel, − removes a mapping.
- The filter field above the list searches name, source and ext ID.
- The number before each mapping is the **order**. The numbers must be unique, and `1` must be used (or there is no
  mapping at all).
- Mappings marked *[currently not delivered]* belong to channels their source does not deliver at the moment.

The order works like this:

- **Source 1** provides the programme grid. Its programmes are merged with those of the VDR if time and title match.
  Short text and description then preferably come from this source; title, event ID and VPS come from the VDR.
  Programmes known only to the VDR or only to source 1 are taken over as well.
- **Further sources** (2, 3, …) only add: their matching programmes provide additional descriptions and details such as
  cast and ratings.

The change applies immediately; the channel gets the new EPG at the next merge. The mapping can be
[exported](#export) as `channelmap.conf`; for how the file and the web interface relate, see the README.

## Timer duplicates

The list contains all programmes for which a search timer has created or adopted a timer. It is the memory of the
[duplicate check](#editing-a-search-timer): whatever is listed here is not recorded again by any search timer with a
matching duplicate check, even if the recording was deleted long ago.

Columns: VDR, channel, start, end, title, subtitle and episode (`S01E05`, `??` = unknown).

Entries are not deleted automatically. Deleting makes sense if a programme should be recorded again, e.g. because the
recording failed: select the entries, *Delete selected*. At the next run the search timer creates a timer again, if the
programme is still in the EPG.

## Export

- **Export EPG** downloads the complete merged EPG as `epg.data` in VDR format.
- **Export channel mapping** downloads the current mapping as `channelmap.conf`. Stored as
  `/etc/extepg/channelmap.conf` it serves as a backup, see README.
