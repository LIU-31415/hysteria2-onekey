#!/usr/bin/env bash
# shellcheck disable=SC2034
# Service operations and downloads are stubbed. Files and rollback run for real.
set -Eeu -o pipefail
# shellcheck source=fixture.sh
source "$(dirname "$0")/fixture.sh"
root="$HY2_TEST_ROOT"
fail() { echo "FAIL: $*" >&2; exit 1; }
trap 'echo "FAIL at line $LINENO" >&2' ERR
require_root() { :; }
detect_os() { :; }
install_dependencies() { :; }
check_crypto_capabilities() { :; }
restorecon() { :; }
sleep() { :; }
live_certificate() { [[ ! -e "$root/bad-handshake" ]]; }
cert_lifetime() { :; }
any_check_cert() {
    [[ -r "$1" && -r "$2" && "$3" == vpn.example.org && "$(cat "$1")" == "cert-$(cat "$2")" ]]
}
any_download() {
    [[ "$ANY_SHA" =~ ^[a-f0-9]{64}$ ]] || return 1
    echo download >>"$root/events"
    printf '#!/usr/bin/env bash\n[[ "$1" == check ]]\n' >"$1/core"
}
systemctl() {
    echo "$*" >>"$root/events"
    case "$1" in
        cat) return 1 ;;
        is-active) [[ -f "$root/active" ]] ;;
        is-enabled) [[ -f "$root/enabled" ]] ;;
        start|restart)
            if [[ "$1" == restart && -f "$root/fail" ]]; then return 1; fi
            touch "$root/active" ;;
        stop) rm -f "$root/active" ;;
        enable) touch "$root/enabled" ;;
        disable) rm -f "$root/enabled" "$root/active" ;;
        show)
            case "$*" in
                *MainPID*) echo 4242 ;;
                *NRestarts*) echo 0 ;;
                *) return 1 ;;
            esac ;;
        daemon-reload) : ;;
        *) fail "unexpected systemctl $*" ;;
    esac
}
ss() {
    if [[ "$*" == *:9999 ]]; then echo 'LISTEN users:(("other",pid=123,fd=1))'
    elif [[ -f "$root/active" && -f "$ANY_STATE" && "$*" == *":$(any_get port)" ]]; then
        echo 'LISTEN users:(("sing-box",pid=4242,fd=3))'
    fi
}
run_dual() { dual_install "$@" >"$root/dual.log" 2>&1; }
mkdir -p "$CONFIG_DIR" "$CLIENT_DIR" "$root/external" "${SERVICE_FILE%/*}"
PUBLIC_IP=203.0.113.8; SERVER_ADDRESS="$PUBLIC_IP"; TLS_SNI="$PUBLIC_IP"
SERVER_PORT=24443; AUTH_PASSWORD='hy-old'; OBFS_PASSWORD='old-obfs'
CERT_MODE=ip-acme; ACME_CHALLENGE_METHOD=alpn; ACME_CHALLENGE_PORT=443
save_installer_state
sed -i '/^obfs_type=/d; s/^version=.*/version=2.0.13/' "$STATE_FILE"
render_server_config "$CONFIG_FILE"
client_share_url >"$CLIENT_DIR/url.txt"
printf 'old cert\n' >"$CERT_FILE"; printf 'old key\n' >"$KEY_FILE"
sha256sum "$STATE_FILE" "$CONFIG_FILE" "$CERT_FILE" "$KEY_FILE" "$CLIENT_DIR/url.txt" >"$root/hy.sums"
cert="$root/external/full chain.pem"; key="$root/external/key.pem"
echo cert-1 >"$cert"; echo 1 >"$key"
opts=(vpn.example.org "$cert" "$key")
for bad in 0 65536 9999 00443 '8e3'; do
    if run_dual "${opts[@]}" "$bad"; then fail "accepted invalid/busy/reserved port $bad"; fi
done
if run_dual not.example.org "$cert" "$key"; then fail 'accepted wrong host'; fi
if run_dual 'bad"host.example.org' "$cert" "$key"; then fail 'accepted malformed host'; fi
if run_dual vpn.example.org relative.key "$key"; then fail 'accepted relative path'; fi
if run_dual </dev/null; then fail 'EOF started installation'; fi
printf 'protected\n' >"$ANY_LINK"
if run_dual "${opts[@]}"; then fail 'overwrote foreign file'; fi
grep -Fxq protected "$ANY_LINK"; rm -f "$ANY_LINK"
if grep -Fxq download "$root/events"; then fail 'preflight errors downloaded the core'; fi
touch "$root/fail"
if run_dual "${opts[@]}"; then fail 'failed start reported success'; fi
[[ ! -e "$ANY_BIN" && ! -e "$ANY_UNIT" && ! -e "$ANY_STATE" && ! -e "$ANY_LINK" && ! -e "$ANY_DIR" ]]
rm -f "$root/fail"
run_dual "${opts[@]}" || { cat "$root/dual.log"; fail 'add AnyTLS'; }
any_check_files
[[ "$ANY_PADDING" != default ]]
initial_padding="$ANY_PADDING"
grep -Fq '"padding_scheme"' "$ANY_DIR/config.json"
for bad in 'stop=6|0=30-40' "${initial_padding//,c,/,bad,}" "${initial_padding}|9=8-9" \
    "${initial_padding//0=/0=9-9999,}" "${initial_padding}\""; do
    if padding_json "$bad" >/dev/null; then fail 'bad padding accepted'; fi
done
for ((sample=0; sample<12; sample++)); do
    p="$(new_padding)"
    padding_json "$p" >/dev/null && [[ "$p" != "$initial_padding" ]] || fail 'bad random scheme'
done
[[ "$ANY_PORT" == 8443 && "$ANY_PASS" != "$AUTH_PASSWORD" ]]
stored="$ANY_PASS"
show_links >"$root/links"
[[ "$(wc -l <"$root/links")" -eq 2 ]]
cmp -s <(cat "$CLIENT_DIR/url.txt" "$ANY_LINK") "$root/links"
grep -Fqx "anytls://$stored@vpn.example.org:8443/?sni=vpn.example.org#AnyTLS-vpn.example.org" "$ANY_LINK"
grep -Fq '"listen_port": 8443' "$ANY_DIR/config.json"
grep -Fq "$stored" "$ANY_DIR/config.json"
any_diagnose >"$root/diag"
[[ "$(grep -c '^download' "$root/events")" == 2 ]]
n="$(grep -c '^restart' "$root/events")"
run_dual "${opts[@]}"
change_padding random >/dev/null
[[ "$(grep -c '^restart' "$root/events")" == "$n" && "$(grep -c '^download' "$root/events")" == 2 ]]
sha256sum "$ANY_DIR"/* "$ANY_LINK" "$ANY_BIN" "$ANY_UNIT" "$MANAGEMENT_BIN" >"$root/any.sums"
touch "$root/fail"
if run_dual "${opts[@]}" 9443; then fail 'failed change reported success'; fi
rm -f "$root/fail"
sha256sum --quiet -c "$root/any.sums"
[[ -f "$root/active" && -f "$root/enabled" ]]
run_dual "${opts[@]}" 9443
any_load
[[ "$ANY_PORT" == 9443 && "$ANY_PASS" == "$stored" ]]
[[ "$ANY_PADDING" == "$initial_padding" ]]
cp "$ANY_LINK" "$root/stable-link"
touch "$root/fail"
if change_padding rotate >/dev/null 2>&1; then fail 'failed restart applied new padding'; fi
rm -f "$root/fail"
any_check_files
[[ "$ANY_PADDING" == "$initial_padding" && -e "$root/active" ]]
change_padding rotate >/dev/null
any_check_files
[[ "$ANY_PADDING" != default && "$ANY_PADDING" != "$initial_padding" ]]
change_padding default >/dev/null
any_check_files
[[ "$ANY_PADDING" == default ]]
if grep -q '^padding=' "$ANY_STATE" || grep -q padding_scheme "$ANY_DIR/config.json"; then fail 'legacy representation changed'; fi
run_dual "${opts[@]}"
any_check_files
[[ "$ANY_PADDING" == default ]]
change_padding random >/dev/null
any_check_files
[[ "$ANY_PADDING" != default ]]
rotated="$ANY_PADDING"
cmp "$root/stable-link" "$ANY_LINK"
echo cert-2 >"$cert"
if refresh_imports >/dev/null 2>&1; then fail 'mismatched key applied'; fi
grep -Fxq cert-1 "$ANY_DIR/server.crt"
echo 2 >"$key"
cert_restarts="$(grep -Ec '^(restart|try-restart) ' "$root/events")"
touch "$root/bad-handshake"
if refresh_imports >/dev/null 2>&1; then fail 'certificate handshake error ignored'; fi
grep -Fxq cert-1 "$ANY_DIR/server.crt"
grep -Fxq 1 "$ANY_DIR/server.key"
[[ -e "$root/active" ]]
rm -f "$root/bad-handshake"
refresh_imports >/dev/null
any_check_files
[[ "$(grep -Ec '^(restart|try-restart) ' "$root/events")" == "$cert_restarts" ]] || fail 'hot update restarted the service'
echo 3 >"$key"
echo cert-3 >"$cert"
run_dual "${opts[@]}"
[[ "$(grep -Ec '^(restart|try-restart) ' "$root/events")" == "$cert_restarts" ]] || fail 'cert-only install restarted the service'
[[ "$rotated" == "$ANY_PADDING" ]]
cmp "$cert" "$ANY_DIR/server.crt"
cmp "$key" "$ANY_DIR/server.key"
echo other >"$ANY_LINK"
if show_links >"$root/bad-links" 2>/dev/null; then fail 'shared stale link'; fi
[[ ! -s "$root/bad-links" ]]
any_url >"$ANY_LINK"
any_remove <<<NO >/dev/null
[[ -s "$ANY_STATE" ]]
echo keep >"$ANY_DIR/unknown"
any_remove <<<REMOVE >/dev/null
[[ ! -e "$ANY_LINK" && ! -e "$ANY_UNIT" && ! -e "$ANY_BIN" && ! -e "$ANY_STATE" ]]
[[ -e "$ANY_DIR/unknown" && -f "$cert" && -f "$key" ]]
sha256sum --quiet -c "$root/hy.sums"
if grep -Fq "$SERVICE_NAME" "$root/events"; then fail 'touched the old Hy2 service'; fi
echo "AnyTLS tests passed."
