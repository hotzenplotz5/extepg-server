-- Laufzeit von merge (V9) korrigieren. Ein Zusammenführen aller Kanäle dauerte über zehnmal so lange wie vorher;
-- beim Start reichten 20 Verbindungen nicht mehr ("Sorry, acquisition timeout!").
--
-- 1. epg_merge_entry liefert höchstens eine Zeile. Ohne ROWS schätzt PostgreSQL für Set-Returning-Funktionen 1000
--    Zeilen und liest in epg_merge_xmltv_descriptions/epg_merge_xmltv_details xmltv_epg und vdr_epg komplett
--    (Hash Join) statt über den Index: 35 ms statt unter 1 ms je Sendung.
-- 2. Die Anweisung in merge ist groß und wird hoch geschätzt, deshalb kompilierte PostgreSQL sie bei jedem Aufruf per
--    JIT: rund 1,2 s je Kanal, bei etwa 0,15 s eigentlicher Laufzeit.

ALTER FUNCTION epg_merge_entry(text, bigint) ROWS 1;

ALTER PROCEDURE merge(text) SET jit = off;
