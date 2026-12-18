-- Indizes auf stop_time für das Aufräumen abgelaufener Sendungen.
--
-- delete_outdated_epg() läuft in jedem EPG-Zyklus (alle 10 Minuten) und löscht
-- mit "stop_time < jetzt - 1 Stunde" aus epg_merge, xmltv_epg und vdr_epg.
-- Ohne Index liest jedes dieser DELETEs die ganze Tabelle, obwohl nur wenige
-- Zeilen abgelaufen sind; in Produktion waren das rund 1,5 GB gelesene Daten
-- pro Stunde allein für xmltv_epg und epg_merge.
--
-- Die Tabellen sind klein genug, dass CREATE INDEX nur wenige Sekunden dauert;
-- Schreibzugriffe auf die jeweilige Tabelle warten so lange.
CREATE INDEX IF NOT EXISTS i_epg_merge_stop_time ON epg_merge (stop_time);
CREATE INDEX IF NOT EXISTS i_xmltv_epg_stop_time ON xmltv_epg (stop_time);
CREATE INDEX IF NOT EXISTS i_vdr_epg_stop_time ON vdr_epg (stop_time);

-- aktuelle Statistiken, damit der Planer die neuen Indizes sofort nutzt
ANALYZE epg_merge;
ANALYZE xmltv_epg;
ANALYZE vdr_epg;
