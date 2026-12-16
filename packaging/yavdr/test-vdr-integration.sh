#!/bin/bash
# Called only by native package tests in the disposable, networkless container.
set -euo pipefail
[[ -f /.dockerenv && $(id -u) == 0 ]] || exit 2
test "$(awk 'NR>1 && $2=="00000000"{n++} END{print n+0}' /proc/net/route)" = 0
test "$(dpkg-query -W -f='${Version}' vdr-dev | grep -c '^2\.8\.4-.*yavdr')" = 1
cp -a /src/plugin-ci /home/pkgbuild/plugin
chown -R pkgbuild:pkgbuild /home/pkgbuild/plugin
runuser -u pkgbuild -- bash -c 'cd /home/pkgbuild/plugin; dpkg-buildpackage -us -uc -b'
deb=$(find /home/pkgbuild -maxdepth 1 -name 'vdr-plugin-extepg_*.deb' -print -quit)
test -n "$deb"
dpkg -i "$deb"
dir=$(mktemp -d)
mkdir -p "$dir"/{config,video,cache,resource}
cat >"$dir/config/channels.conf" <<'EOF'
:CI Test
EXTEPG CI;Synthetic:450000:M256:C:6900:101=2:102=deu@3:0:0:10301:1:1051:0
EOF
cat >"$dir/config/setup.conf" <<'EOF'
SVDRPHostName = extepg-ci
EPGScanTimeout = 0
UpdateChannels = 0
CurrentChannel = 1
EOF
printf '127.0.0.1\n' >"$dir/config/svdrphosts.conf"
now=$(date +%s)
cat >"$dir/cache/epg.data" <<EOF
C C-1-1051-10301 EXTEPG CI
E 100 $((now+60)) 1800 4E 1
T EXTEPG CI baseline
S Fixture
D Synthetic baseline event
V $((now+60))
e
c
EOF
plugins=()
if [[ ${EXTEPG_COMPAT:-0} == 1 ]]; then
    dpkg-query -W vdr-plugin-epgsearch vdr-plugin-tvscraper
    mkdir -p "$dir/config/plugins/epgsearch" "$dir/config/plugins/tvscraper" "$dir/cache/tvscraper"
    touch "$dir/config/plugins/tvscraper/channelmap.conf"
    cat >>"$dir/config/setup.conf" <<'EOF'
tvscraper.writeEpisodeToEpg = 0
tvscraper.enableAutoTimers = 0
epgsearch.UseSearchTimers = 0
EOF
    plugins+=(-P epgsearch -P "tvscraper -d $dir/cache/tvscraper")
fi
chown -R vdr:vdr "$dir"
if compgen -G '/usr/lib/vdr/plugins/libvdr-dummydevice.so.*' >/dev/null; then plugins+=(-P dummydevice); fi
log="$dir/vdr.log"
runuser -u vdr -- vdr --no-kbd -D- --port=6419 --config="$dir/config" --video="$dir/video" --cachedir="$dir/cache" --resdir="$dir/resource" --epgfile="$dir/cache/epg.data" --lib=/usr/lib/vdr/plugins "${plugins[@]}" -P 'extepg --serverUrl=http://127.0.0.1:8080 --localServerHost=127.0.0.1 --localServerPort=8090 --channel --epg' >"$log" 2>&1 &
runner=$!
cleanup() {
    rc=$?
    trap - EXIT
    pkill -TERM -u vdr -x vdr || true
    wait "$runner" || true
    if (( rc != 0 )); then cat "$log"; fi
    rm -rf "$dir"
    exit "$rc"
}
trap cleanup EXIT
sql() { runuser -u postgres -- psql -At -v ON_ERROR_STOP=1 -d extepg -c "$1"; }
for ((i=0;i<90;i++)); do
    kill -0 "$runner"
    if [[ $(sql "select count(*) from extepg.vdr_channels where vdr='extepg-ci' and channel_id='C-1-1051-10301'") == 1 ]]; then break; fi
    sleep 1
done
test "$(sql "select count(*) from extepg.vdrs where name='extepg-ci' and host='127.0.0.1' and port='8090'")" = 1
test "$(sql "select count(*) from extepg.vdr_channels where vdr='extepg-ci' and channel_id='C-1-1051-10301'")" = 1
python3 /src/packaging/yavdr/test-vdr-callback.py
python3 /src/packaging/yavdr/test-xmltv-merge.py
test "$(sql 'select count(*) from extepg.timers')" = 0
echo "Real VDR registration, channel upload, callback and synthetic EPG checks passed (timer sync disabled)."
