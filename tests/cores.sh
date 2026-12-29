#!/usr/bin/env bash
# Real binaries are covered in the isolated service test. Here only curl,
# service management and the two small executable fixtures are simulated.
# shellcheck disable=SC2034
set -Eeuo pipefail
# shellcheck source=fixture.sh
source "$(dirname "$0")/fixture.sh"
root="$HY2_TEST_ROOT"
fail() { echo "FAIL: $*" >&2; exit 1; }
trap 'echo "FAIL at line $LINENO" >&2' ERR
require_root() { :; }
restorecon() { :; }
sleep() { :; }
core_arch() { echo amd64; }
if [[ -n "${TEST_PYTHON:-}" ]]; then python3() { "$TEST_PYTHON" "$@"; }; fi

mkdir -p "$CONFIG_DIR" "$CLIENT_DIR" "$ANY_DIR" "${SERVICE_FILE%/*}" "${ANY_BIN%/*}"
PUBLIC_IP=203.0.113.7; SERVER_ADDRESS="$PUBLIC_IP"; TLS_SNI="$PUBLIC_IP"; SERVER_PORT=31415
AUTH_PASSWORD='hy-auth'; OBFS_PASSWORD='hy-obfs'; CERT_MODE=existing
render_server_config "$CONFIG_FILE"
render_service_unit "$SERVICE_NAME" >"$SERVICE_FILE"
save_installer_state
ANY_PORT=8443; ANY_PASS="$(printf '%048d' 1)"; ANY_VERSION=1.14.11
ANY_CERT="$CERT_FILE"; ANY_KEY="$KEY_FILE"; ANY_HOST="$TLS_SNI"
any_config >"$ANY_DIR/config.json"
any_url >"$ANY_LINK"
any_unit >"$ANY_UNIT"
make_core() {
    printf '#!/bin/sh\ncase "$1" in\nversion) echo "%s" ;;\ncheck) test ! -e "%s/reject" ;;\n*) exit 1 ;;\nesac\n' \
        "$2" "$root" >"$1"
    chmod 755 "$1"
}
make_core "$HYSTERIA_BIN" 'Version: v2.14.0'
make_core "$ANY_BIN" 'sing-box version 1.14.11'
ANY_DIGEST="$(file_digest "$ANY_BIN")"
any_write_state >"$ANY_STATE"
make_core "$root/hy" 'Version: v2.14.1'
pkg=sing-box-1.14.12-linux-amd64-musl
mkdir "$root/$pkg"
make_core "$root/$pkg/sing-box" 'sing-box version 1.14.12'
tar -czf "$root/any" -C "$root" "$pkg/sing-box"
hy_hash="$(file_digest "$root/hy")"; any_hash="$(file_digest "$root/any")"
hy_tag=app/v2.14.1; prerelease=false
curl() {
    local input
    echo fetch >>"$root/network"
    case "$*" in
        *api.github.com/repos/HyNetworks/hysteria/releases/latest*)
            printf '{"tag_name":"%s","draft":false,"prerelease":%s,"assets":[{"name":"hysteria-linux-amd64","digest":"sha256:%s"}]}\n' \
                "$hy_tag" "$prerelease" "$hy_hash"; return ;;
        *api.github.com/repos/SagerNet/sing-box/releases/latest*)
            printf '{"tag_name":"v1.14.12","draft":false,"prerelease":false,"assets":[{"name":"%s.tar.gz","digest":"sha256:%s"}]}\n' \
                "$pkg" "$any_hash"; return ;;
        *HyNetworks/hysteria/releases/download/app/v2.14.1/hysteria-linux-amd64*) input=hy ;;
        *SagerNet/sing-box/releases/download/v1.14.12/"$pkg".tar.gz*) input=any ;;
        *) return 1 ;;
    esac
    cp -- "$root/$input" "${!#}"
}
systemctl() {
    local unit="${!#}"
    case "$1" in
        is-active)
            if [[ "$2" == --quiet ]]; then [[ -f "$root/$unit" ]]
            elif [[ -f "$root/$unit" ]]; then echo active
            else echo inactive; return 3; fi ;;
        is-enabled) return 1 ;;
        show) echo 0 ;;
        start|stop|restart)
            echo "$*" >>"$root/events"
            if [[ "$1" == stop ]]; then rm -f "$root/$unit"; return; fi
            if [[ "$1" == restart && -f "$root/no-start" ]]; then return 1; fi
            touch "$root/$unit" ;;
        *) fail "unexpected systemctl $*" ;;
    esac
}
live_certificate() {
    if [[ -f "$root/no-handshake" ]]; then rm "$root/no-handshake"; return 1; fi
    [[ -e "$root/$1" ]]
}
run() { core_command "$@" >"$root/result" 2>&1; }
reject() { if run "$@"; then fail "accepted $*"; fi; }
touch "$root/$SERVICE_NAME" "$root/$ANY_SERVICE" "$root/events"
sha256sum "$CONFIG_FILE" "$STATE_FILE" "$SERVICE_FILE" "$ANY_DIR/config.json" "$ANY_UNIT" "$ANY_LINK" >"$root/stable"
sha256sum "$ANY_BIN" "$ANY_STATE" "$HYSTERIA_BIN" >"$root/old"
run status
reject update
reject rollback all
reject update wrong
reject update hy2 extra
[[ ! -f "$root/network" ]]
run check
grep -q 'v2.14.1' "$root/result"; grep -q 'v1.14.12' "$root/result"
prerelease=true reject update hy2
hy_tag=app/v2.14.1-beta reject update hy2
hy_hash="" reject update hy2
hy_hash="$any_hash" reject update hy2
touch "$root/reject"; reject update anytls; rm "$root/reject"
reject rollback hy2
echo other >"$ANY_BIN.hy2-previous"
reject update anytls
grep -Fxq other "$ANY_BIN.hy2-previous"
rm "$ANY_BIN.hy2-previous"
[[ ! -s "$root/events" ]]
sha256sum --quiet -c "$root/old"

for failure in no-start no-handshake; do
    touch "$root/$failure"
    reject update anytls
    rm -f "$root/$failure"
    [[ -f "$root/$ANY_SERVICE" && ! -e "$ANY_BIN.hy2-previous" ]]
    sha256sum --quiet -c "$root/old"
    grep -Fqx "start $ANY_SERVICE" "$root/events"
done
: >"$root/events"
run update hy2
[[ "$(cat "$root/events")" == "restart $SERVICE_NAME" ]]
cmp "$root/hy" "$HYSTERIA_BIN"
run update all
[[ "$(wc -l <"$root/events")" == 2 ]]
any_check_files && [[ "$ANY_VERSION" == 1.14.12 ]] || fail 'incorrect version or broken AnyTLS state'
run update all
[[ "$(wc -l <"$root/events")" == 2 ]]
run status
grep -q '备份 v2.14.0' "$root/result"
grep -q '备份 v1.14.11' "$root/result"
: >"$root/network"
run rollback hy2
run rollback anytls
[[ ! -s "$root/network" ]]
sha256sum --quiet -c "$root/old" "$root/stable"
rm -f "$root/$ANY_SERVICE"
: >"$root/events"
run update anytls
[[ ! -s "$root/events" && ! -f "$root/$ANY_SERVICE" ]]
cp "$ANY_BIN.hy2-previous" "$root/previous"
echo corrupt >>"$ANY_BIN.hy2-previous"
reject rollback anytls
cmp "$ANY_BIN" "$root/$pkg/sing-box"
cp "$root/previous" "$ANY_BIN.hy2-previous"
run rollback anytls
[[ ! -s "$root/events" && ! -f "$root/$ANY_SERVICE" ]]
sha256sum --quiet -c "$root/old" "$root/stable"
core_backup_remove "$ANY_BIN" anytls
[[ ! -e "$ANY_BIN.hy2-previous" && ! -e "$ANY_BIN.hy2-previous.meta" ]]
rm "$SERVICE_FILE" "$CONFIG_FILE"
save_installer_state anytls
reject update hy2
run update all
any_check_files && [[ "$ANY_VERSION" == 1.14.12 ]] || fail 'incorrect version or broken AnyTLS state'
[[ ! -e "$CONFIG_FILE" && ! -s "$root/events" ]]
echo 'Core management tests passed.'
