#!/usr/bin/env bash
# shellcheck disable=SC2034
# Never contact a CA or the host systemd. Check the policy using local fixtures.
set -Eeuo pipefail
# shellcheck source=fixture.sh
source "$(dirname "$0")/fixture.sh"
root="$HY2_TEST_ROOT"
mkdir -p "$CONFIG_DIR" "$ACME_HOME" "${WATCH_UNIT%/*}" "$CLIENT_DIR"
fail() { echo "FAIL $*" >&2; exit 1; }
require_root() { :; }
restorecon() { :; }
install_management_command() { :; }
atomic_install_file() { cp "$1" "$2"; }
sleep() { :; }
systemctl() {
    echo "$*" >>"$root/events"
    case "$1" in
        cat|is-failed) return 1 ;;
        is-active)
            if [[ "$2" != --quiet ]]; then echo "$service_state"; return 0; fi
            if [[ "$3" == "$WATCH_TIMER" ]]; then [[ -e "$root/active" ]]; fi ;;
        is-enabled) [[ -e "$root/enabled" ]] ;;
        enable) touch "$root/enabled" ;;
        disable) rm -f "$root/enabled" "$root/active" ;;
        restart) [[ ! -f "$root/failstart" ]] && touch "$root/active" ;;
        stop) rm -f "$root/active" ;;
        start) touch "$root/active" ;;
        show) echo 0 ;;
        daemon-reload|try-restart) : ;;
        *) fail "unexpected systemctl $*" ;;
    esac
}
service_state=active
trap 'echo "FAIL at line $LINENO" >&2' ERR
TLS_SNI=203.0.113.7; SERVER_ADDRESS="$TLS_SNI"; PUBLIC_IP="$TLS_SNI"; SERVER_PORT=31415
AUTH_PASSWORD=old-auth; OBFS_PASSWORD=old-obfs
save_installer_state
any_check_cert() { [[ "$1" == "$CERT_FILE" && "$2" == "$KEY_FILE" && "$3" == "$TLS_SNI" ]]; }
shared_ip_source
[[ "$ANY_HOST" == "$TLS_SNI" && "$ANY_CERT" == "$CERT_FILE" && "$ANY_KEY" == "$KEY_FILE" ]]
ANY_PORT=8443; ANY_PASS="$(printf '%048d' 1)"
[[ "$(any_url)" == "anytls://$ANY_PASS@203.0.113.7:8443/?sni=203.0.113.7#AnyTLS-203.0.113.7" ]]
(
    TLS_SNI=2001:db8::1
    shared_ip_source
    [[ "$(any_url)" == *'@[2001:db8::1]:8443/?sni=2001%3Adb8%3A%3A1#'* ]]
    TLS_INSECURE=1
    if shared_ip_source 2>/dev/null; then fail 'insecure IP accepted'; fi
    TLS_INSECURE=0; TLS_SNI=host.example.org
    if shared_ip_source 2>/dev/null; then fail 'domain accepted as IP'; fi
    TLS_SNI=203.0.113.7
    any_check_cert() { return 1; }
    if shared_ip_source 2>/dev/null; then fail 'bad chain accepted'; fi
)

echo external >"$WATCH_UNIT"
if watch_change enable 2>/dev/null || watch_change disable 2>/dev/null; then fail 'unmanaged service changed'; fi
[[ "$(cat "$WATCH_UNIT")" == external && ! -e "$WATCH_SCHEDULE" ]]
rm "$WATCH_UNIT"
touch "$root/failstart"
if watch_change enable >/dev/null 2>&1; then fail 'failed timer start reported success'; fi
[[ ! -e "$WATCH_UNIT" && ! -e "$WATCH_SCHEDULE" && ! -e "$root/enabled" ]]
rm "$root/failstart"
watch_change enable >/dev/null
watch_active
grep -Fq -- '--cert-watch run' "$WATCH_UNIT"
grep -Fq 'Persistent=true' "$WATCH_SCHEDULE"
watch_change enable >/dev/null
[[ "$(grep -c '^restart hy2-cert-watch.timer' "$root/events")" == 2 ]]
watch_change disable >/dev/null
[[ ! -e "$WATCH_SCHEDULE" && ! -e "$WATCH_UNIT" && ! -e "$root/active" ]]
watch_change disable
echo "Timer lifecycle passed."

now="$(date +%s)"
order_path="$ACME_HOME/${TLS_SNI}_ecc"
mkdir -p "$order_path"
order="$order_path/$TLS_SNI.conf"
printf '#!/bin/sh\nexit 1\n' >"$ACME_HOME/acme.sh"
chmod +x "$ACME_HOME/acme.sh"
make_order() {
    printf "Le_Domain='%s'\nLe_Webroot='alpn'\nLe_RealKeyPath='%s'\nLe_RealFullChainPath='%s'\nLe_ReloadCmd='test'\nLe_NextRenewTime='%s'\n" \
        "$TLS_SNI" "$KEY_FILE" "$CERT_FILE" "$1" >"$order"
}
acme_cron_present() { return 0; }
fixture_expiry=$((now+36000))
cert_expiry() { echo "$fixture_expiry"; }
ACME_CERT_OWNED=1
timeout() { echo "$*" >>"$root/attempts"; return 1; }
: >"$root/attempts"
echo original >"$CERT_FILE"; echo original >"$KEY_FILE"
make_order "$((now+900))"
inspect_acme run >/dev/null
make_order "$((now-300))"
inspect_acme run >/dev/null
for bad in 0 '$(true)' 9999999999; do
    make_order "$bad"
    if inspect_acme run >/dev/null 2>&1; then fail 'malformed or late schedule accepted'; fi
done
make_order "$((now-18000))"
if inspect_acme check >/dev/null 2>&1; then fail 'missed order not flagged'; fi
ACME_CERT_OWNED=0
if inspect_acme run >/dev/null 2>&1; then fail 'external missed order not flagged'; fi
ACME_CERT_OWNED=1
echo "Le_RealCertPath='/other/app.crt'" >>"$order"
if inspect_acme run >/dev/null 2>&1; then fail 'unrelated deployment accepted'; fi
make_order "$((now-18000))"
[[ ! -s "$root/attempts" && ! -e "$RENEW_STAMP" ]]
if inspect_acme run >/dev/null 2>&1; then fail 'failure ignored'; fi
if inspect_acme run >/dev/null 2>&1; then fail 'retry limit ignored'; fi
[[ "$(wc -l <"$root/attempts")" == 1 ]]
grep -Fq -- "--renew -d $TLS_SNI --ecc" "$root/attempts"
if grep -Eq -- '--force|--issue|--cron' "$root/attempts"; then fail 'broad renewal attempted'; fi
[[ "$(cat "$CERT_FILE")" == original && "$(cat "$KEY_FILE")" == original ]]
echo "Retry limits and ownership passed."

# A hook can contain arbitrary shell code. Only compare the two installer
# constants (including acme.sh's on-disk representation), never run a hook.
(
    acme_busy() { return 1; }
    make_order "$((now+900))"
    legacy="systemctl try-restart $SERVICE_NAME"
    sed -i "s|^Le_ReloadCmd=.*|Le_ReloadCmd='$legacy'|" "$order"
    echo "Le_PreHook='never-overwrite'" >>"$order"
    echo "Le_RealCertPath=''" >>"$order"
    cp "$order" "$root/legacy"
    ACME_CERT_OWNED=0
    update_owned_hook hot >/dev/null
    cmp "$root/legacy" "$order"
    ACME_CERT_OWNED=1
    if (acme_busy() { return 0; }; update_owned_hook hot) >/dev/null 2>&1; then fail 'busy renewal changed'; fi
    cmp "$root/legacy" "$order"
    echo "Le_RealCACertPath='/shared/ca.crt'" >>"$order"
    if update_owned_hook hot >/dev/null 2>&1; then fail 'shared order changed'; fi
    cp "$root/legacy" "$order"
    update_owned_hook hot >/dev/null
    [[ "$(acme_config_value "$TLS_SNI" Le_ReloadCmd)" == "$(acme_encoded_hook "$ACME_HOT_HOOK")" ]]
    cmp <(grep -v '^Le_ReloadCmd=' "$order") <(grep -v '^Le_ReloadCmd=' "$root/legacy")
    cp "$order" "$root/hot"
    update_owned_hook hot >/dev/null
    cmp "$root/hot" "$order"
    update_owned_hook legacy >/dev/null 2>&1
    [[ "$(acme_config_value "$TLS_SNI" Le_ReloadCmd)" == "$(acme_encoded_hook "$legacy")" ]]
    update_owned_hook hot >/dev/null
    cmp "$root/hot" "$order"
    echo "Le_ReloadCmd='another'" >>"$order"
    if update_owned_hook legacy >/dev/null 2>&1; then fail 'ambiguous order changed'; fi
    cp "$root/legacy" "$order"
    sed -i 's/^Le_Domain=.*/Le_Domain=wrong/' "$order"
    if update_owned_hook hot >/dev/null 2>&1; then fail 'wrong name accepted'; fi
    make_order "$((now+900))"
    cp "$order" "$root/custom"
    update_owned_hook hot >/dev/null
    cmp "$root/custom" "$order"
    if update_owned_hook legacy >/dev/null 2>&1; then fail 'custom command replaced'; fi
)
echo "ACME hook migration passed."

: >"$root/events"
live_certificate() {
    if [[ -e "$root/no-handshake" ]]; then return 1; fi
    if ! grep -q '^try-restart' "$root/events"; then return 2; fi
}
service_state=inactive
check_served_certificate "$SERVICE_NAME" "$CERT_FILE" "$TLS_SNI" run 2>/dev/null
service_state=active
if check_served_certificate "$SERVICE_NAME" "$CERT_FILE" "$TLS_SNI" check; then fail 'stale leaf accepted'; fi
touch "$root/no-handshake"
if check_served_certificate "$SERVICE_NAME" "$CERT_FILE" "$TLS_SNI" run; then fail 'bad handshake accepted'; fi
rm "$root/no-handshake"
if grep -q '^try-restart' "$root/events"; then fail 'restarted without confirmed mismatch'; fi
check_served_certificate "$SERVICE_NAME" "$CERT_FILE" "$TLS_SNI" run 2>/dev/null
[[ "$(grep -c '^try-restart' "$root/events")" == 1 ]]
(
    : >"$root/events"
    live_certificate() {
        if [[ ! -e "$root/probed" ]]; then touch "$root/probed"; return 2; fi
        return "$next_result"
    }
    next_result=0
    confirm_hot_certificate "$SERVICE_NAME" "$CERT_FILE" "$TLS_SNI" changed >/dev/null
    rm "$root/probed"
    next_result=1
    if confirm_hot_certificate "$SERVICE_NAME" "$CERT_FILE" "$TLS_SNI" changed >/dev/null; then fail 'timeout accepted'; fi
    live_certificate() { echo updated >>"$CERT_FILE"; return 2; }
    if confirm_hot_certificate "$SERVICE_NAME" "$CERT_FILE" "$TLS_SNI" changed >/dev/null; then fail 'concurrent change accepted'; fi
    if grep -Eq '^(try-restart|restart) ' "$root/events"; then fail 'spurious restart'; fi
)
# Imported certificate source after removing Hy2. Synchronize files only.
(
    : >"$root/events"
    any_only() { return 0; }
    any_check_cert() { [[ -s "$1" && -s "$2" && "$3" == "$TLS_SNI" ]]; }
    cert_lifetime() { [[ -s "$2" ]]; }
    live_certificate() { fail 'attempted a handshake with an absent Hy2 service'; }
    CERT_MODE=existing
    echo new-cert >"$root/chain"; echo new-key >"$root/key"
    inspect_pair run "$SERVICE_NAME" "$CONFIG_DIR" "$TLS_SNI" "$root/chain" "$root/key" >/dev/null
    inspect_pair check "$SERVICE_NAME" "$CONFIG_DIR" "$TLS_SNI" "$root/chain" "$root/key" >/dev/null
    cmp "$CERT_FILE" "$root/chain"; cmp "$KEY_FILE" "$root/key"
    if grep -Fq "$SERVICE_NAME" "$root/events"; then fail 'checked absent Hy2 service'; fi
)
echo "Certificate tests passed."
