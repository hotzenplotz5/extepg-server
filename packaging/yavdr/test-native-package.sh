#!/bin/bash
# Intended only for a disposable network-isolated test container.
set -euo pipefail
[[ -f /.dockerenv && $(id -u) == 0 ]] || { echo "Disposable Docker container required" >&2; exit 2; }
[[ $# == 1 && -f "$1" ]] || exit 2
if [[ $(ip_route_count=$(awk 'NR>1 && $2=="00000000"{n++} END{print n+0}' /proc/net/route); echo "$ip_route_count") != 0 ]]; then
    echo "Expected no default route; run with --network none" >&2
    exit 2
fi
version=0.1+git20261218.9aa0950-1~local1
useradd --create-home --shell /bin/bash pkgbuild
runuser -u pkgbuild -- /src/packaging/yavdr/build-local-deb "$1" "$version" /home/pkgbuild/output
deb="/home/pkgbuild/output/extepg-server_${version}_amd64.deb"
dpkg-deb --info "$deb"
dpkg-deb --contents "$deb" | tee /tmp/extepg-package-contents
grep -F "./usr/share/doc/extepg-server/COPYING" /tmp/extepg-package-contents
old_deb=/upgrade/extepg-server_0.1+git20261216.0a5dc2d-1~local2_amd64.deb
if [[ -f "$old_deb" ]]; then
    dpkg -i "$old_deb"
else
    dpkg -i "$deb"
fi
! pgrep -x extepg-server
test "$(stat -c '%a:%U:%G' /etc/extepg/extepg.properties)" = 640:root:extepg
pg_ctlcluster 18 main start
dbpass=$(python3 -c 'import secrets;print(secrets.token_hex(24))')
runuser -u postgres -- psql -v ON_ERROR_STOP=1 -q <<SQL
CREATE ROLE extepg LOGIN PASSWORD '$dbpass';
CREATE ROLE read_only NOLOGIN;
GRANT read_only TO extepg;
CREATE DATABASE extepg OWNER extepg TEMPLATE template0 ENCODING 'UTF8';
SQL
sed -i "s/^DB_PASS=$/DB_PASS=$dbpass/" /etc/extepg/extepg.properties
chown root:extepg /etc/extepg/extepg.properties
chmod 0640 /etc/extepg/extepg.properties
install -d -m 0750 -o extepg -g extepg /var/lib/extepg
log=/tmp/extepg-native.log
base=http://127.0.0.1:8080
runner=
cleanup() {
    rc=$?
    trap - EXIT
    if [[ -n "$runner" ]]; then
        pkill -TERM -u extepg -x extepg-server || true
        wait "$runner" || true
    fi
    if (( rc != 0 )); then tail -n 150 "$log" 2>/dev/null || true; fi
    pg_ctlcluster 18 main stop || true
    exit "$rc"
}
trap cleanup EXIT
start_server() {
    (cd /var/lib/extepg; exec runuser -u extepg -- env QUARKUS_HTTP_HOST=127.0.0.1 QUARKUS_HTTP_PORT=8080 /usr/bin/extepg-server) >>"$log" 2>&1 &
    runner=$!
    for ((i=0;i<120;i++)); do
        if curl -fsS --max-time 2 "$base/q/health" >/tmp/extepg-health.json 2>/dev/null &&
            python3 -c 'import json; assert json.load(open("/tmp/extepg-health.json"))["status"]=="UP"'; then return 0; fi
        kill -0 "$runner" || return 1
        sleep 1
    done
    return 1
}
stop_server() {
    pkill -TERM -u extepg -x extepg-server
    wait "$runner" || true
    runner=
    ! pgrep -u extepg -x extepg-server
}
check_api() {
    curl -fsS --max-time 15 "$base/extepg/getepgcache" | python3 -c 'import json,sys; assert isinstance(json.load(sys.stdin),dict)'
    curl -fsS --max-time 15 "$base/extepg/getallepg" >/tmp/extepg-empty-epg
    curl -fsS --max-time 15 "$base/q/openapi" >/tmp/extepg-openapi
    test -s /tmp/extepg-openapi
    test "$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' "$base/extepg/hello")" = 400
    runuser -u postgres -- psql -At -d extepg -c "select pg_has_role('extepg','read_only','SET')" | grep -Fx t
    runuser -u postgres -- psql -At -d extepg -c "select count(*) from extepg.flyway_schema_history where success" | grep -E '^[1-9][0-9]*$'
}
schema_version() {
    runuser -u postgres -- psql -At -v ON_ERROR_STOP=1 -d extepg -c \
        "SELECT max(version::integer) FROM extepg.flyway_schema_history WHERE success AND version IS NOT NULL"
}
if [[ -f "$old_deb" ]]; then
    start_server
    test "$(schema_version)" = 6
    runuser -u postgres -- psql -v ON_ERROR_STOP=1 -q -d extepg <<'SQL'
SET ROLE extepg;
SET search_path TO extepg,public;
INSERT INTO channel_mapping(ext_id,channel_id,channel_number,source,merge)
VALUES ('upgrade-fixture','C-1-1051-10302',2,'ci-upgrade',1);
INSERT INTO searchtimer(name,enabled) VALUES ('Upgrade fixture (disabled)',false);
SQL
    stop_server
    config_hash=$(sha256sum /etc/extepg/extepg.properties)
    dpkg --force-confold -i "$deb"
    test "$config_hash" = "$(sha256sum /etc/extepg/extepg.properties)"
    test "$(dpkg-query -W -f '${Version}' extepg-server)" = "$version"
fi
start_server
check_api
test "$(schema_version)" = 17
runuser -u postgres -- psql -At -v ON_ERROR_STOP=1 -d extepg -c     "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='extepg' AND c.relname IN ('epg_merge','epg_merge_overlaps','epg_merge_gaps','epg_merge_pending') AND c.relpersistence='u'" | grep -Fx 4
if [[ -f "$old_deb" ]]; then
    runuser -u postgres -- psql -At -v ON_ERROR_STOP=1 -d extepg -c \
        "SELECT count(*) FROM extepg.channel_mapping WHERE ext_id='upgrade-fixture' AND source='ci-upgrade'" | grep -Fx 1
    runuser -u postgres -- psql -At -v ON_ERROR_STOP=1 -d extepg -c \
        "SELECT count(*) FROM extepg.searchtimer WHERE name='Upgrade fixture (disabled)' AND NOT enabled" | grep -Fx 1
    echo "Real package upgrade: schema v6 -> v17, configuration and saved data retained."
fi
python3 - <<'PYGZIP'
import gzip, json, urllib.request
for path in ('getepgcache', 'getallepg'):
    url = 'http://127.0.0.1:8080/extepg/' + path
    req = urllib.request.Request(url, headers={'Accept-Encoding': 'gzip'})
    with urllib.request.urlopen(req, timeout=15) as result:
        assert result.headers.get('Content-Encoding') == 'gzip'
        raw = gzip.decompress(result.read())
    if path == 'getepgcache':
        assert isinstance(json.loads(raw), dict)
    else:
        raw.decode('utf-8')
print("Gzip API negotiation passed.")
PYGZIP
if [[ ${EXTEPG_VDR_INTEGRATION:-0} == 1 ]]; then
    bash /src/packaging/yavdr/test-vdr-integration.sh
fi
stop_server
start_server
check_api
test "$(schema_version)" = 17
stop_server
dpkg -r extepg-server
test -f /etc/extepg/extepg.properties
runuser -u postgres -- psql -At -d extepg -c 'select current_database()' | grep -Fx extepg
# Retain the actual tested packages only after all checks have passed.
if [[ ${EXTEPG_COMPAT:-0} == 1 && -d /package-output ]]; then
    shopt -s nullglob
    plugin_debs=(/home/pkgbuild/vdr-plugin-extepg_*_amd64.deb)
    test "${#plugin_debs[@]}" -eq 1
    dpkg-deb -f "${plugin_debs[0]}" Depends | grep -F vdr-abi-2.8.4-0yavdr
    install -m 0644 "$deb" "${plugin_debs[0]}" /package-output/
fi
echo "Native package, migrations, REST, restart and removal smoke tests passed."
