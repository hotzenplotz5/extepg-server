-- Änderungszähler für den EPG-Zyklus (EpgTasks).
--
-- Der Zyklus läuft alle 10 Minuten und hat bisher jedes Mal epg_merge_fingerprint()
-- (liest und hasht ganz epg_merge), fill_categories() und alle Suchtimer
-- ausgeführt, auch wenn sich nichts geändert hatte. Trigger (in R__1_functions.sql)
-- erhöhen diese Zähler bei jeder Änderung; der Zyklus vergleicht nur die Zählerstände
-- und überspringt die teuren Schritte, wenn sie gleich geblieben sind.
--
-- epg_merge_change_seq:          Zeilen in epg_merge, Kanäle in channel_mapping
-- searchtimer_input_change_seq:  searchtimer, timers, timer_duplicate_done
--
-- UNLOGGED: kein WAL; nach einem Absturz beginnen die Zähler neu, die Anwendung
-- rechnet nach ihrem Neustart ohnehin zuerst alles einmal.
CREATE UNLOGGED SEQUENCE IF NOT EXISTS epg_merge_change_seq;
CREATE UNLOGGED SEQUENCE IF NOT EXISTS searchtimer_input_change_seq;
