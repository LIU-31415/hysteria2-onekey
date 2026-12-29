#!/usr/bin/env bash
# shellcheck disable=SC2034
set -Eeuo pipefail
# shellcheck source=fixture.sh
source "$(dirname "$0")/fixture.sh"
root="$HY2_TEST_ROOT"
trap 'echo "FAIL at line $LINENO" >&2' ERR
fail() { echo "FAIL: $*" >&2; exit 1; }
require_root() { :; }
restorecon() { :; }
sleep() { :; }
core_verify_running() { [[ ! -f "$root/fail" ]]; }
journalctl() { printf '%s\n' "$PUBLIC_IP" "$AUTH_PASSWORD"; }
live_certificate() { echo "$PUBLIC_IP"; }
stat() {
    if [[ "$2" == '%a %u %G' ]]; then
        if [[ "$4" == "$KEY_FILE" && -f "$root/open" ]]; then echo '644 0 root'
        else echo '600 0 root'; fi
    else command stat "$@"; fi
}
systemctl() {
    case "$1" in
        is-enabled) return 0 ;;
        is-active) [[ ! -e "$root/stopped" ]] ;;
        show)
            if [[ "$4" == NRestarts ]]; then echo 3
            elif [[ -f "$drop" && ! -e "$root/override" ]]; then echo null
            else echo journal; fi ;;
        restart|stop|start|enable|daemon-reload) echo "$*" >>"$root/events" ;;
        *) fail "systemctl $*" ;;
    esac
}
run() {
    network_command "$@" >"$root/report" 2>&1 || { echo "Failed $*" >&2; return 1; }
}
reject() { if run "$@" 2>/dev/null; then fail "accepted $*"; fi; }
mkdir -p "$CONFIG_DIR" "$CLIENT_DIR" "${SERVICE_FILE%/*}"
PUBLIC_IP=203.0.113.7; SERVER_ADDRESS="$PUBLIC_IP"; TLS_SNI="$PUBLIC_IP"; SERVER_PORT=31415
AUTH_PASSWORD='hy-auth'; OBFS_PASSWORD='hy-obfs'; CERT_MODE=existing
render_server_config "$CONFIG_FILE"
render_service_unit "$SERVICE_NAME" >"$SERVICE_FILE"
save_installer_state
generate_client_configs
drop="$SERVICE_FILE.d/90-hy2-privacy.conf"
touch "$KEY_FILE" "$root/events"
echo 65536 >"$root/r.limit"; echo 33554432 >"$root/w.limit"
sha256sum "$CONFIG_FILE" "$STATE_FILE" "$CLIENT_DIR"/* "$SERVICE_FILE" >"$root/original"

for cmd in status health history; do
    run "$cmd"
    if grep -Eq '203[.]0[.]113|hy-auth|hy-obfs|://' "$root/report"; then fail "unsafe report"; fi
done
grep -q '自动重启计数 3.*2 条' "$root/report"
touch "$root/open"; reject status; rm "$root/open"
reject sample 0
reject sample 121
reject logs anytls quiet
network_menu 1 0 <<< $'2\nn\n3\nn\n7\n1\nn\n0' >"$root/menu"
[[ ! -s "$root/events" && ! -e "$UDP_TRIAL" && ! -e "$drop" ]]

run buffers trial
[[ "$(udp_limit r)" == 16777216 && "$(udp_limit w)" == 33554432 ]]
reject buffers trial
run buffers restore
[[ "$(udp_limit r)" == 65536 && ! -f "$UDP_TRIAL" ]]
run buffers trial
echo 1048576 >"$root/r.limit"
run buffers restore
[[ "$(udp_limit r)" == 1048576 ]]
printf 'owner=other\nr=1\nw=2\n' >"$UDP_TRIAL"
reject buffers restore
rm "$UDP_TRIAL"
echo 65536 >"$root/w.limit"
(
    # A kernel rejecting the second write must not leave the first one applied.
    udp_limit() {
        if [[ $# == 1 ]]; then cat "$root/$1.limit"
        elif [[ "$1" == w ]]; then return 1
        else echo "$2" >"$root/$1.limit"; fi
    }
    reject buffers trial
)
[[ "$(udp_limit r)" == 1048576 && ! -e "$UDP_TRIAL" && ! -s "$root/events" ]]

if [[ -r /proc/net/snmp ]]; then
    check_udp_port_available() { :; }
    ss() { echo "$PUBLIC_IP ino:123 skmem:(r0,rb4096,d7)"; }
    [[ "$(udp_snapshot)" == '123 7 '* ]]
fi
sleep() { touch "$root/second"; }
udp_snapshot() {
    if [[ -f "$root/second" ]]; then echo "$next_snapshot"; else echo '123 7 8 9 10 11'; fi
}
sample() { rm -f "$root/second"; next_snapshot="$1"; run sample 1; }
sample '123 7 8 9 10 11'
grep -q '无法判断' "$root/report"
sample '123 9 11 13 20 30'
grep -q '丢弃增加 2' "$root/report"
grep -q '收到 10、发出 19，收缓冲错误 3、发缓冲错误 4' "$root/report"
if sample '125 9 11 13 20 30' 2>/dev/null || sample '123 0 11 13 20 30' 2>/dev/null; then fail "counter reset"; fi

cp "$CONFIG_FILE" "$root/base"
touch "$root/fail"
reject quic expanded
reject logs hy2 quiet
[[ ! -e "$drop" ]]; cmp "$CONFIG_FILE" "$root/base"
rm "$root/fail"
run quic expanded
[[ "$(quic_status)" == expanded ]]
sed -i '4a\  maxIdleTimeout: 30s' "$CONFIG_FILE"
reject quic default
grep -q 'maxIdleTimeout' "$CONFIG_FILE"
cp "$root/base" "$CONFIG_FILE"
printf 'quic:\n  maxIdleTimeout: 30s\n' >>"$CONFIG_FILE"
reject quic expanded
cp "$root/base" "$CONFIG_FILE"
touch "$root/stopped"
: >"$root/events"
run quic expanded
run quic default
run logs hy2 quiet
cmp "$drop" <(privacy_unit)
touch "$root/override"; reject logs hy2 quiet; rm "$root/override"
run logs hy2 normal
[[ ! -f "$drop" ]]
if grep -Eq '^(restart|start) ' "$root/events"; then fail "started stopped unit"; fi
echo 'foreign' >"$drop"
reject logs hy2 normal
reject logs hy2 quiet
privacy_cleanup "$SERVICE_FILE" >/dev/null 2>&1
grep -qx foreign "$drop"
sha256sum -c "$root/original" >/dev/null
echo 'Network tests passed.'
