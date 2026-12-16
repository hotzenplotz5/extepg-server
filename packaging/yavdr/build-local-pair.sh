#!/bin/bash
# Build the selected committed server revision and pinned plugin on a separate build machine.
# Never install packages or start VDR/PostgreSQL on the build host.
set -euo pipefail
server_sha=$(git -C "$(dirname "$0")" rev-parse HEAD)
plugin_sha=737218a4f9850e0179c286b5d5a5bf0afa6a9d86
server_version=0.1+git20261216.0a5dc2d-1~local2
plugin_version=0.0.1+git20261216.5378d22-1~exp1
[[ $# == 1 ]] || { echo "Usage: $0 NEW_OUTPUT_DIRECTORY" >&2; exit 2; }
[[ $(uname -m) == x86_64 ]] || { echo "amd64 build machine required" >&2; exit 2; }
[[ $(id -u) != 0 ]] || { echo "Run on the separate build machine as its ordinary user" >&2; exit 2; }
for cmd in git java docker realpath; do command -v "$cmd" >/dev/null; done
java -version 2>&1 | grep -Eq 'version "21([."]|-)'
docker info >/dev/null
repo=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
out=$(realpath -m -- "$1")
mkdir -- "$out"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
git clone --quiet --no-checkout --no-local "$repo" "$tmp/server"
git -C "$tmp/server" checkout --quiet --detach "$server_sha"
git clone --quiet --no-checkout https://github.com/hotzenplotz5/vdr-plugin-extepg.git "$tmp/plugin"
git -C "$tmp/plugin" checkout --quiet --detach "$plugin_sha"
(
    cd "$tmp/server"
    ./gradlew build -x test --no-daemon --stacktrace \
      -Pvaadin.productionMode -Dvaadin.productionMode=true \
      -Dquarkus.native.enabled=true -Dquarkus.package.jar.enabled=false \
      -Dquarkus.native.container-build=true -Dquarkus.native.container-runtime=docker \
      -Dquarkus.native.march=compatibility
    shopt -s nullglob
    binaries=(build/*-runner)
    test "${#binaries[@]}" -eq 1
    test -x "${binaries[0]}"
    cp "${binaries[0]}" "$tmp/extepg-server"
)
image=$(docker build -q -f "$tmp/server/packaging/yavdr/native-test.Dockerfile" "$tmp/server/packaging/yavdr")
docker run --rm --network none \
    -v "$tmp/server:/server:ro" -v "$tmp/plugin:/plugin:ro" \
    -v "$tmp/extepg-server:/native/extepg-server:ro" -v "$out:/output" \
    -e OUTPUT_UID="$(id -u)" -e OUTPUT_GID="$(id -g)" \
    -e SERVER_VERSION="$server_version" -e PLUGIN_VERSION="$plugin_version" \
    -e SERVER_SHA="$server_sha" -e PLUGIN_SHA="$plugin_sha" \
    "$image" bash -c '
        set -euo pipefail
        test "$(dpkg-query -W -f="${Version}" vdr-dev)" = 2.8.4-0yavdr1~resolute
        useradd --create-home --shell /bin/bash pkgbuild
        mkdir -p /home/pkgbuild/output
        cp -a /plugin /home/pkgbuild/plugin
        chown -R pkgbuild:pkgbuild /home/pkgbuild
        runuser -u pkgbuild -- /server/packaging/yavdr/build-local-deb /native/extepg-server "$SERVER_VERSION" /home/pkgbuild/output
        runuser -u pkgbuild -- bash -c "cd /home/pkgbuild/plugin && dpkg-buildpackage -us -uc -b"
        server="/home/pkgbuild/output/extepg-server_${SERVER_VERSION}_amd64.deb"
        plugin="/home/pkgbuild/vdr-plugin-extepg_${PLUGIN_VERSION}_amd64.deb"
        test -f "$server" && test -f "$plugin"
        dpkg-deb -f "$plugin" Depends | grep -F vdr-abi-2.8.4-0yavdr
        dpkg-deb --contents "$server" >/tmp/server-contents
        grep -F ./usr/share/doc/extepg-server/COPYING /tmp/server-contents
        dpkg-deb --info "$server"
        dpkg-deb --info "$plugin"
        install -m 0644 -o "$OUTPUT_UID" -g "$OUTPUT_GID" "$server" "$plugin" /output/
        cd /output
        sha256sum "$(basename "$server")" "$(basename "$plugin")" >SHA256SUMS
        printf "server_source=%s\nplugin_source=%s\nvdr_dev=%s\n" "$SERVER_SHA" "$PLUGIN_SHA" "$(dpkg-query -W -f="${Version}" vdr-dev)" >SOURCE-REVISIONS
        chown "$OUTPUT_UID:$OUTPUT_GID" SHA256SUMS SOURCE-REVISIONS
    '
printf '\nLocal-only package pair: %s\n' "$out"
