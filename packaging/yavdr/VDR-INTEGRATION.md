# EXTEPG.2 — Real VDR integration gate

Extend the previously green native package CI with the real yaVDR VDR
2.8.4, plugin built from the pinned validated fork revision, and native
PostgreSQL server in a networkless disposable container. No real DVB
devices, production directories, external EPG providers or timer sync.
A synthetic cable channel and baseline EPG schedule are created for
registration, channel list upload, cache refresh, malformed callback,
synthetic callback addition/deduplication/deletion checked via SVDRP.
Direct callback injection tests the plugin receiver, not the complete
XMLTV or DVB ingest/merge path. No claims of VPS or full EPG compatibility
from this test. If dummydevice is available in the PPA, it is used.
The native package baseline previously passed; new gates await CI.

Next gates:
- End-to-end XMLTV import/merge and real DVB input; compare event ID,
  start time, VPS, episode fields, update and deletion.
- Existing DVB VPS and newly reconstructed events must be distinguished:
  epgreader.cpp updateEvent does not call SetVps for reconstructed events.
  Check the source payload and DVB running-status signaling before any fix.
- epgsearch coexistence, episode formatting, and single timer owner.
- tvscraper artwork-only configuration: verify exact installed version,
  external EPG provider settings and episode-write switches from source;
  test with existing perf/diag patches and compare baseline service/lock
  measurements including SQLite backup overlap, not just HTTP latency.
- VDR-Suite EPG API parity and frontend after these gates pass.
- real systemd service lifecycle and physical yaVDR hardware acceptance.

No production modifications, PPA upload, license patch or merges.
