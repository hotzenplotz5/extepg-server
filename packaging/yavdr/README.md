# EXTEPG.0 — local native package evaluation (Ubuntu resolute)

This is an experimental packaging recipe, not a PPA-ready source package.
Upstream commit 0a5dc2d05e2322a2d3c21f58ccb4f01b09203182 adds COPYING
(GNU GPL version 2) and the separate Staffel/Folge description lines.
The local package includes the upstream COPYING. Dependency licenses and
corresponding-source obligations still need review before redistribution.

## Build design

Upstream builds Quarkus/Vaadin with Gradle and Maven repositories; the
native variant uses GraalVM 25 or a Mandrel container. Launchpad builders
cannot fetch arbitrary Internet dependencies during a source build.
A locally supplied native executable can be packaged by the helper in
this directory for an authorized, isolated test only. Do not upload
this binary package to Launchpad; a separately reviewed source-package
strategy and a complete dependency/source compliance review are required.

Target: Ubuntu 26.04 (resolute), amd64, PostgreSQL 18 (upstream requires
17+). Use a clean VM, not production. Supply the executable built from
the matching upstream source, or a separately verified upstream release.
Record its SHA256 and upstream revision. The helper does not download
anything or run the supplied executable.

The service is deliberately neither started nor enabled by installation.
Both built-in grabbers are disabled. HTTP binds to loopback by default
on 8080; change the port if occupied. Keep the unauthenticated API
and the VDR callback inaccessible to untrusted clients.

## Local build

Install dpkg-dev, binutils and python3 in the test build environment.
From the repository root:

    packaging/yavdr/build-local-deb /absolute/path/to/native-executable 0.1+git20261218.9aa0950-1~local1 /tmp/extepg-local

The output path is printed. Review dpkg-deb --info and dpkg-deb --contents
before installation in a disposable VM. Verify executable architecture
and dependencies; the native runtime still depends on system libraries.
The helper uses dpkg-shlibdeps to derive dynamic library dependencies.

## Initialization after installation

Install PostgreSQL 18 locally or configure a separate PostgreSQL 17+
instance. As the database administrator, create a dedicated extepg role
and UTF-8 database named extepg (owned by extepg), plus the NOLOGIN
role read_only and GRANT read_only TO extepg. Use a unique password,
not a password in shell history. Check for an existing read_only role
before creating or changing it; do not modify an unrelated cluster.

Edit /etc/extepg/extepg.properties as root (0640, root:extepg).
Set DB_PASS to the database password and check DB_HOST/DB_PORT.
Follow upstream Java Properties escaping rules. The service will not
be started automatically. On the isolated test host only, use
systemctl start extepg-server, then inspect journalctl -u extepg-server
and curl http://127.0.0.1:8080/q/health. Verify database migrations
and readiness. Enable only after successful acceptance.

The package installs the upstream configuration SQL templates as
examples, not active configuration. Channel mappings are initially
empty and should be configured using the upstream UI.

## Acceptance

- Validate source/license, ELF dependencies, PostgreSQL migrations,
  first startup, restart and shutdown, package install/upgrade/removal.
- Confirm loopback HTTP listener; secure the plugin's callback separately.
- Test plugin EPG imports first without timer sync. Check event IDs,
  VPS and epgsearch episode fields. Disable external EPG providers
  and episode writes in tvscraper, retain artwork and existing patches.
- Test timer ownership, duplicates, dry-run, rollback, and outage recovery
  on a disposable VDR instance before considering production.
- Verify that VDR-Suite consumes enriched EPG unchanged before designing
  an optional REST adapter.
- Public source packages: audit transitive dependencies and license compliance,
  establish an offline reproducible build and PPA signing/upload path.

Database and configuration must survive service/package removal.
Never automatically delete or recreate a PostgreSQL database.

## Local package pair (EXTEPG.3)

The helper `packaging/yavdr/build-local-pair.sh NEW_OUTPUT_DIRECTORY`
builds the selected committed server checkout and
plugin commit f59aa5c1533a3b829278e3b13a3e5952fba1da8f. Run as the
ordinary user on a separate amd64 build machine with Java 21, Git and
working Docker access. It builds the native application using the
same Gradle flags as CI, then builds both Debian packages in the
network-isolated Resolute package container. The source checkout and
host VDR configuration are untouched. Output includes both exact
package names, SHA256SUMS and SOURCE-REVISIONS. It does not publish
artifacts or install packages on any host. Transfer the output locally
to the yaVDR only for the authorized installation. The server source revision is recorded in SOURCE-REVISIONS; use the CI-verified revision.

### CI installation candidates

The native integration workflow retains the actual server and plugin .deb
files from the successful compatibility run, with SHA256SUMS, source
revision metadata and both project source archives. The artifact expires
after three days. GitHub artifacts on this public fork may be accessible
to other authenticated GitHub users. This is a test candidate, not a
release, repository or PPA publication. A full third-party dependency
license and reproducibility audit is still outstanding.

## CPU compatibility correction (local2)

The local1 native build used GraalVM's default x86-64-v3 target and
failed at startup on the maintainer's pre-AVX yaVDR. Build with
`quarkus.native.march=compatibility` (portable baseline); CI checks the
actual Graal compiler target in its build output, not merely the requested
flag. Package version local2 supersedes local1; the plugin version and
PostgreSQL schema are unchanged. Existing configuration and database must
be retained on upgrade. CI tests still use hosted CPUs; physical pre-AVX
hardware startup is separately unverified until the operator tests it.

## December 18 upstream update

Server upstream 9aa09501c558a71b04d23c4311ecf38a7002bdc0 and plugin
fc627e00628dddaddffe365d04910ed20f3d1b41 introduce incremental SQL merges,
gzip transport/cache and reduced writes. Use the paired tested packages
0.1+git20261218.9aa0950-1~local1 and
0.0.1+git20261218.fc627e0-1~exp1. CPU compatibility remains mandatory.
Back up the extEPG PostgreSQL database and /etc/extepg before upgrading;
the schema moves from v6 to v17. Do not start the old executable against
the migrated schema as a rollback: restore the matching pre-upgrade backup
instead. The previous tested local2 artifact is used for a real upgrade
test while it is available. SOURCE-REVISIONS records whether it ran; a
fresh database test alone is not proof of an upgrade.

The upstream migration sets jit=off and synchronous_commit=off for the
application database role. On abrupt failure recently committed updates
can be lost; reconstructible UNLOGGED derived EPG tables are rebuilt.
New connections acquire role settings, so restart the server after migration.
The package does not change PostgreSQL global settings. For a dedicated
extEPG cluster, review upstream OPTIMIZATION (checkpoint_timeout=30min,
max_wal_size=2GB, wal_compression=zstd); measure and coordinate with any
other PostgreSQL users before applying cluster-level tuning. The JVM
-Xmx recommendation does not apply to the native service.
