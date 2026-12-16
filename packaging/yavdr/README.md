# EXTEPG.0 — local native package evaluation (Ubuntu resolute)

This is an experimental packaging recipe, not a PPA-ready source package.
No upstream source files are changed. Do not publish or redistribute a
server binary until upstream's licensing terms have been clarified.
The repository at a2c6bc7b7047d7f9153939793ac52e377ea3df3a has no explicit
license file and GitHub reports no detected license. Obtain permission
where needed before building or using a local copy.

## Build design

Upstream builds Quarkus/Vaadin with Gradle and Maven repositories; the
native variant uses GraalVM 25 or a Mandrel container. Launchpad builders
cannot fetch arbitrary Internet dependencies during a source build.
A locally supplied native executable can be packaged by the helper in
this directory for an authorized, isolated test only. Do not upload
this binary package to Launchpad; a separately reviewed source-package
strategy and redistribution permission are required.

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

    packaging/yavdr/build-local-deb /absolute/path/to/native-executable 0.1+git20261216.a2c6bc7-1~local1 /tmp/extepg-local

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
- Public source packages: clarify license, audit transitive dependencies,
  establish an offline reproducible build and PPA signing/upload path.

Database and configuration must survive service/package removal.
Never automatically delete or recreate a PostgreSQL database.
