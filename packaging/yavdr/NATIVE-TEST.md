# Native server integration gate

CI builds the actual upstream native runner with the documented Gradle
and Mandrel flags, without publishing a binary. A disposable Ubuntu
26.04 container installs the local package and PostgreSQL 18, starts
the server as its dedicated service user, checks Flyway, basic REST,
invalid registration rejection, restart and config/database preservation
on removal. The container has no external network; eplist downloads
and external grabbers are not part of this test. Test DB credentials
are ephemeral. The test does not run systemd as PID 1; service startup
under real systemd, EPG ingestion, timers, VPS and plugin cooperation
remain separate acceptance gates. No production host is used.

The native binary and test .deb are not published as CI artifacts,
and neither a license patch nor a PPA upload is attempted.
