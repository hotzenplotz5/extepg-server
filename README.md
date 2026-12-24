# extepg-server

The goal is to supplement the VDR EPG with external data sources. There are several options for this:
- Use the two internal grabbers (web.magenta.tv and sample1). Legally, these may be problematic.
- Have XMLTV created with the help of external grabbers and import the XML. There are at least 2 good options for this:
  - Use the grabber from https://github.com/iptv-org/epg, or
  - if 7 days of EPG are sufficient, use the static variant: https://iptv-epg.org/guides
- The EPG is enriched with season/episode information. For this, https://www.eplists.de is used, which is regularly checked for updated data.

Another goal is search timers, which automatically create VDR timers. For this there are not only various
search criteria, but also exclusion criteria to prevent certain timers from being created.
Duplicates can also be ignored.

Furthermore, the channel mapping (channelmap.conf) can be configured in the web interface and is used immediately.
As a backup, it is recommended to export it to /etc/extepg/channelmap.conf, see [below](#etcextepgchannelmapconf).

Further important goals were
- the speed of the entire application and of the data import.
  To this end, the application internally makes heavy use of virtual threads
  and uses a database connection pool.
  The main work is done by PostgreSQL with many procedures in PL/pgSQL. The application itself mainly controls
  only the calling of the procedures.
- accurate EPG, ideally without gaps and duplicates
- search timers that meet my wishes and requirements.

Not a requirement so far, and an implementation is currently not planned:
- Images
- External scraping of EPG information

Unknown so far and therefore completely untested:
The interaction with the VDR plugin tvscraper.

## Requirements
- At least PostgreSQL version 17 or higher is required.
- Java JDK 21 (not for the native variant)
- unzip (only for the internal grabber sample1)

## The database
Before the application can be used, the database must be created.
The creation consists of several mandatory steps.

### Install PostgreSQL
This applies to Debian stable. Other distributions may have a similar installation.
```
apt update && apt install postgresql
```

### Create user and database
```
sudo -u postgres psql

CREATE USER extepg WITH PASSWORD 'verysecret';
CREATE DATABASE extepg
    WITH
    OWNER = extepg
    ENCODING = 'UTF8'
    TABLESPACE = pg_default
    CONNECTION LIMIT = -1
    TEMPLATE = template0;
```
We also need a role with read-only access. The user `extepg` must be a member of this role: the search timers run
their search query with it, so that the query cannot change anything.
```
CREATE ROLE read_only LOGIN PASSWORD 'super-secret-password';
GRANT read_only TO extepg;
```
Without the `GRANT`, search timers and the test run fail with `permission denied to set role "read_only"`; the server
also reports this at startup. `LOGIN` and the password are only needed if you want to log in with this role yourself,
e.g. for your own queries.

The creation of tables, functions and procedures, as well as everything else, takes place when the server starts.
Give the server a few minutes before starting e.g. the VDR or using the web application.

## Configuration files
### /etc/extepg/extepg.properties
This file contains the configuration for the PostgreSQL database and the internal grabber.

| Entry         | Description                     |
|-------------------------------------|----------------------------------------------------|
| `DB_HOST`     | Hostname of the database server, default 127.0.0.1 |
| `DB_PORT`     | Port of the database server, default 5432     |
| `DB_SCHEMA`     | Database schema, default extepg|
| `DB_USER`     | Username for the database       |
| `DB_PASS` | Password for the database (write a `\` in the password as `\\`, leading and trailing spaces are removed) |
| `grabber.web.magentatv.de` | enabled or disabled |
| `grabber.web.magentatv.de.waittime` | wait time in hours, default 24, at least 6 |
| `grabber.sample1` | enabled or disabled |
| `grabber.sample1.waittime` | wait time in hours, default 24, at least 6 |
| `grabber.debug` | `enabled`: store the last input of the internal grabbers in `debug_grabber_xml` (debugging), default disabled |
| `eplist.waittime` | check interval for eplists.de in days, default 7, at least 3 |

Sample configuration:
```
DB_HOST=127.0.0.1
DB_PORT=5432
DB_SCHEMA=extepg
DB_USER=extepg
DB_PASS=verysecret
grabber.web.magentatv.de=disabled
grabber.web.magentatv.de.waittime=24
grabber.sample1=disabled
grabber.sample1.waittime=24
grabber.debug=disabled
eplist.waittime=7
```

### /etc/extepg/channelmap.conf
This file contains the mapping between the external EPG channels and the VDR channel IDs.

```
// Comments start with // and are ignored
// the configuration is exactly the same as in vdr-epg-daemon

// the VDR channel
vdr:0:0 = C-1-1051-10301

// Mapping:
// web.magentatv.de => 373 with order 1
// xmltv => DasErste.de with order 2
// sample1 => 1 with order 3
web.magentatv.de:373:1 = C-1-1051-10301
xmltv:DasErste.de:2 =    C-1-1051-10301
sample1:1:3 =            C-1-1051-10301

// add as many mappings as you like
// or create/export the mapping with the extepg server
```

The number after the source's channel ID is the order when merging. The source with `1` provides the programme grid
with times, short texts and descriptions; further sources only add descriptions and details.
See also the [user manual](docs/manual_en.md#channel-mapping).

The server reads the file at startup, but only if it has changed since it was last read. Changes made in the web
interface are therefore kept as long as the file is not modified. Editing the file later (or exporting and changing
it) overwrites the mappings from the web interface at the next start.

### Custom description and custom file names
Two database functions can be replaced by your own versions. The server installs them at every start if the file
exists; if it is missing, the default function applies again.

| File | Function | Purpose |
|---|---|---|
| `/etc/extepg/change_description.sql` | `description_change` | Builds the description in the merged EPG (season/episode, genre, cast, ratings …) |
| `/etc/extepg/autotimer_filename.sql` | `create_searchtimer_filename` | File name of recordings created by search timers. Default: `Title~01x05 - Short text` |

Templates containing the default function are in `configuration/change_description.sql.template` and
`configuration/autotimer_filename.sql.template`. The file must create the function with `CREATE OR REPLACE FUNCTION`
and an unchanged signature. If it is faulty, the server aborts the start with an error message.

## Internal grabbers
There are 2 internal grabbers which must be explicitly enabled, due to legal concerns.
See `/etc/extepg/extepg.properties`.

## External grabbers
Any number of external grabbers can be added. Each of these grabbers must produce an XMLTV file
that can be loaded into the database using curl. Each grabber must have its own name,
so that the grabbers do not overwrite each other's data.
You can use, for example, the grabber from https://github.com/iptv-org/epg or, if 7 days are sufficient, the static variant from https://iptv-epg.org/guides.
The XMLTV XML (after generation or download) can then be loaded with curl:
```
curl --data-binary @guide.xml http://localhost:8080/extepg/insertxmltvepg?src=xmltv
curl --data-binary @epg-fr.xml http://localhost:8080/extepg/insertxmltvepg?src=xmltv-fr
```
xmltv and xmltv-fr are valid values for the parameter src. The names are arbitrary, but must be unique.

## Web interface
The web interface is available at <http://localhost:8080/> (the path `/extepg` belongs to the REST interface).
It is available in English and German: the browser's language is used, and it can be switched at the top right.

How to use it is described in the [user manual](docs/manual_en.md).

## REST interface
The interface for the VDR plugin and for your own scripts is described in [docs/rest-api_en.md](docs/rest-api_en.md).
An OpenAPI description is available at <http://localhost:8080/q/openapi>, an interface for trying it out at
<http://localhost:8080/q/swagger-ui>. The database tables are described in [docs/tables_en.md](docs/tables_en.md).

## Prebuilt packages
For every version tag (e.g. `v1.0`) a GitHub workflow builds packages and attaches them to the release:

| Package | Content | Start |
|---|---|---|
| `extepg-server-<version>-uber-jar.tar.gz` | a single JAR file, needs Java 21 | `java -jar extepg-server.jar` |
| `extepg-server-<version>-app.tar.gz` | Quarkus app (fast-jar), needs Java 21 | `java -jar quarkus-app/quarkus-run.jar` |
| `extepg-server-<version>-native-linux-amd64.tar.gz` | native executable for Linux x86_64, no Java needed | `./extepg-server` |

Each package also contains the `configuration` directory with samples and templates, and the READMEs.

## Running the application in dev mode

You can run the application in dev mode, which enables live coding, using:

```shell script
./gradlew quarkusDev
```

> **_NOTE:_**  Quarkus now ships with a Dev UI, which is available in dev mode at <http://localhost:8080/q/dev/>.

## Packaging and running the application

The application can be packaged as follows:

```shell script
./gradlew build -Pvaadin.productionMode
```
This produces an uber-JAR (a JAR file that contains everything needed to start).
The application packaged as an _uber-JAR_ can be started with `java -jar build/*-runner.jar`.

Alternatively, the following can be used:
```shell script
./gradlew build -Pvaadin.productionMode -Dquarkus.package.jar.type=fast-jar
```

This produces the file `quarkus-run.jar` in the directory `build/quarkus-app/`.
This is not an _uber-JAR_, because the dependencies are copied into the directory `build/quarkus-app/lib/`.

The application can now be started with `java -jar build/quarkus-app/quarkus-run.jar`.

## Building a native executable
A native executable can be created as follows.
Requirement: GraalVM 25

```shell script
./gradlew build -Pvaadin.productionMode -Dquarkus.native.enabled=true -Dquarkus.package.jar.enabled=false
```

Or, if GraalVM is not installed, the native build can be run in a container:

```shell script
./gradlew build -Pvaadin.productionMode -Dquarkus.native.enabled=true -Dquarkus.package.jar.enabled=false -Dquarkus.native.container-build=true
```

The native executable can then be started with `./build/extepg-server-<version>-runner`.
For more information on building native executables, see <https://quarkus.io/guides/gradle-tooling>.
