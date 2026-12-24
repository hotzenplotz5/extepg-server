# EXTEPG.2b compatibility test

CI repeats the same artificial EPG scenario with and without the packaged
yaVDR epgsearch and tvscraper plugins loaded. Package versions are logged;
this is not evidence for the locally patched tvscraper +perf/diag build.
The container has no external network, no real recordings, no tuner.
External EPG provider mappings are empty, tvscraper episode writes and
auto timers disabled; epgsearch search timer execution disabled. No
extepg timer sync. No actual artwork retrieval or timer execution.

The test POSTs a synthetic DVB-style event through the server REST API,
imports XMLTV, calls the real merge procedure (not scheduler timing),
checks DVB ID priority and S2E3, and exercises the real collectedepg
callback to VDR for an XMLTV-only addition and deletion. It checks an
existing VDR VPS field and server-side VPS timer calculation; no claim
about real DVB running status or newly reconstructed events with VPS.
The server classify_event_ids payload omits VPS and the VDR receiver
does not call SetVps for reconstructed events. Leave this unchanged
until the upstream intended policy is clarified.

Concurrent SVDRP and cache callback timings are logged for each run,
without a fabricated performance threshold. They are transport latency,
not tvscraper service lock or SQLite backup measurements. The patched
tvscraper backup-overlap test and VDR-Suite EPG API parity remain separate
gates, as do epgsearch episode-variable resolution, actual search timer
ownership, real artwork and systemd/DVB hardware acceptance.
