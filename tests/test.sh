#!/usr/bin/env bash
# Variables assigned here are consumed indirectly by functions from hysteria.sh.
# shellcheck disable=SC2034

set -Eeuo pipefail
trap 'printf "FAIL at line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

# Git Bash (MSYS2/MINGW) 会把 /CN=... 之类的参数误转成 Windows 路径；
# 关闭自动转换后，路径参数需手动转成 Windows 形式（openssl 是原生程序）。
# Linux 下无副作用（uname 不匹配则不设置）。
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
        export MSYS2_ARG_CONV_EXCL='*'
        openssl() {
            local a
            local -a openssl_args=()
            for a in "$@"; do
                case "$a" in
                    /tmp/*) a="$(cygpath -w "$a")" ;;
                esac
                openssl_args+=("$a")
            done
            command openssl "${openssl_args[@]}"
        }
        ;;
esac

# shellcheck source=fixture.sh
source "$(dirname "$0")/fixture.sh"
TEST_ROOT="$HY2_TEST_ROOT"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "expected [$2], got [$1]"; }
assert_contains() { grep -Fq -- "$2" "$1" || fail "$1 does not contain: $2"; }
assert_not_contains() { ! grep -Fq -- "$2" "$1" || fail "$1 unexpectedly contains: $2"; }

# Certificate names must match SANs, including on OpenSSL 1.1.1.
(
    cert="$TEST_ROOT/name-check.crt"; key="$TEST_ROOT/name-check.key"
    openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 2 \
        -keyout "$key" -out "$cert" -subj '/CN=example.com' \
        -addext 'subjectAltName=DNS:example.com,DNS:*.example.net,IP:203.0.113.10,IP:2001:db8::10' >/dev/null 2>&1
    for name in example.com sub.example.net 203.0.113.10 2001:db8::10; do
        certificate_matches_name "$cert" "$name" || fail "matching SAN was rejected: $name"
    done
    for name in other.example.com sub.sub.example.net 203.0.113.99 2001:db8::99; do
        if certificate_matches_name "$cert" "$name"; then fail "mismatched SAN was accepted: $name"; fi
    done
    openssl req -x509 -key "$key" -days 2 -out "$cert" -subj '/CN=cn-only.example.com' >/dev/null 2>&1
    if certificate_matches_name "$cert" cn-only.example.com; then fail "a CN-only certificate was accepted"; fi
    openssl req -x509 -key "$key" -days 2 -out "$cert" -subj '/CN=cn-only.example.com' \
        -addext 'subjectAltName=IP:203.0.113.10' >/dev/null 2>&1
    if certificate_matches_name "$cert" cn-only.example.com; then fail "an IP SAN enabled DNS fallback to CN"; fi
    openssl req -x509 -key "$key" -days 2 -out "$cert" -subj '/CN=cn-only.example.com' \
        -addext 'subjectAltName=URI:https://example.net/ DNS:cn-only.example.com' >/dev/null 2>&1
    if certificate_matches_name "$cert" cn-only.example.com; then fail "text inside a URI SAN was treated as a DNS SAN"; fi
    openssl req -x509 -key "$key" -days 2 -out "$cert" -subj '/CN=cn-only.example.com' \
        -addext 'subjectAltName=critical,DNS:example.com' >/dev/null 2>&1
    certificate_matches_name "$cert" example.com || fail "a critical DNS SAN was rejected"

    # OpenSSL 1.1.1 reports mismatches in stdout while returning zero.
    openssl() {
        if [[ "$1" == asn1parse ]]; then
            if [[ "$#" == 3 ]]; then
                printf '100:d=2 hl=2 l=30 cons: cont [ 3 ]\n105:d=5 hl=2 l=3 prim: OBJECT :X509v3 Subject Alternative Name\n110:d=5 hl=2 l=20 prim: OCTET STRING\n'
            else
                printf '0:d=0 hl=2 l=18 cons: SEQUENCE\n2:d=1 hl=2 l=16 prim: cont [ 2 ]\n'
            fi
            return 0
        fi
        case "$5" in
            -checkhost) printf 'Hostname %s does NOT match certificate\n' "$6" ;;
            -checkip) printf 'IP %s does NOT match certificate\n' "$6" ;;
            *) fail "unexpected certificate command: $*" ;;
        esac
    }
    for name in example.com 203.0.113.99; do
        if certificate_matches_name "$cert" "$name"; then fail "a zero-status name mismatch was accepted"; fi
    done
)

# A stale running copy cannot downgrade the installed management command.
(
    require_root() { return 0; }
    CONFIG_FILE="$TEST_ROOT/update-config.yaml"; STATE_FILE="$TEST_ROOT/update-state.conf"
    MANAGEMENT_BIN="$TEST_ROOT/update-hy2"
    : >"$CONFIG_FILE"
    printf 'version=%s\nuninstall_pending=0\n' "$SCRIPT_VERSION" >"$STATE_FILE"
    printf '#!/usr/bin/env bash\nreadonly SCRIPT_VERSION="99.0.0"\n' >"$MANAGEMENT_BIN"
    downloaded_version=50.0.0
    download_checked_script() {
        printf '#!/usr/bin/env bash\nreadonly SCRIPT_VERSION="%s"\n' "$downloaded_version" >"$2"
    }
    # Version comparisons do not require the root-only ownership change.
    atomic_install_file() { cp -- "$1" "$2"; }
    update_script >"$TEST_ROOT/update.log" 2>&1 || fail "a newer installed version was treated as an update failure"
    assert_contains "$MANAGEMENT_BIN" '99.0.0'

    printf '#!/usr/bin/env bash\nreadonly SCRIPT_VERSION="%s"\n' "$SCRIPT_VERSION" >"$MANAGEMENT_BIN"
    update_script >"$TEST_ROOT/update.log" 2>&1 || fail "a valid management update failed"
    assert_contains "$MANAGEMENT_BIN" '50.0.0'
    downloaded_version=1.0.0
    update_script >"$TEST_ROOT/update.log" 2>&1 || fail "an older remote version was treated as an update failure"
    assert_contains "$MANAGEMENT_BIN" '50.0.0'

    downloaded_version=100.0.0
    atomic_install_file() { return 1; }
    if update_script >"$TEST_ROOT/update.log" 2>&1; then fail "an unsuccessful script replacement reported success"; fi
    assert_contains "$MANAGEMENT_BIN" '50.0.0'
)

# Missing acme.sh cannot silently bypass removal of an active owned order.
(
    ACME_HOME="$TEST_ROOT/missing-acme-client"
    CERT_MODE=domain-acme; ACME_OWNED=0; ACME_CERT_OWNED=1
    identifier=example.com
    order="$ACME_HOME/${identifier}_ecc/$identifier.conf"
    mkdir -p "${order%/*}"
    printf 'active-order\n' >"$order"
    if remove_acme_assets "$identifier" 2>/dev/null; then fail "an active owned order survived successful cleanup"; fi
    assert_contains "$order" active-order
    mv "$order" "$order.removed"
    remove_acme_assets "$identifier" || fail "a previously removed order required the missing client"
    assert_eq "$ACME_CERT_OWNED" 0
    printf 'external-order\n' >"$order"
    remove_acme_assets "$identifier"
    assert_contains "$order" external-order
)

# The lock covers CLI/menu dispatch, survives competing processes, and releases on exit.
if has_cmd flock; then
    script_under_test="$(cd "$(dirname "$0")/.." && pwd)/hysteria.sh"
    (
        acquire_operation_lock || fail "first operation could not acquire its lock"
        if bash -c 'source "$1"; require_root() { return 0; }; main --uninstall' bash "$script_under_test" >"$TEST_ROOT/lock.log" 2>&1; then
            fail "a second operation entered while the lock was held"
        fi
        assert_contains "$TEST_ROOT/lock.log" '另一个 hy2 正在运行'
        bash "$script_under_test" --version >/dev/null || fail "version lookup required the operation lock"
    )
    if bash -c 'source "$1"; acquire_operation_lock || exit 99; exit 7' bash "$script_under_test"; then
        fail "lock-release fixture unexpectedly succeeded"
    else
        assert_eq "$?" 7
    fi
    (acquire_operation_lock) || fail "a terminated process left its lock held"
else
    printf 'SKIP: real flock checks require Linux.\n'
fi

# Port checks permit only the managed service, including when sockets share a port.
(
    SERVER_PORT=443
    has_valid_installer_state() { return 1; }
    ss() { return 0; }
    check_udp_port_available || fail "an unused UDP port was rejected"
    ss() { printf 'UNCONN 0 0 *:443 *:* users:(("panel",pid=99,fd=3))\n'; }
    if check_udp_port_available 2>/dev/null; then fail "a panel UDP listener was accepted"; fi
    has_valid_installer_state() { return 0; }
    systemctl() { printf '42\n'; }
    ss() { printf 'UNCONN 0 0 *:443 *:* users:(("hysteria",pid=42,fd=3))\n'; }
    check_udp_port_available || fail "the managed service blocked its own update"
    check_udp_port_available 1 || fail "live UDP owner was not recognized"
    (ss() { :; }; if check_udp_port_available 1 2>/dev/null; then fail "missing UDP listener accepted"; fi)
    ss() { printf 'UNCONN 0 0 *:443 *:* users:(("hysteria",pid=42,fd=3),("panel",pid=99,fd=4))\n'; }
    if check_udp_port_available 2>/dev/null; then fail "a shared foreign listener was accepted"; fi
    ss() { printf 'UNCONN 0 0 *:443 *:*\n'; }
    if check_udp_port_available 2>/dev/null; then fail "an unidentified UDP listener was accepted"; fi
    ss() { return 1; }
    if check_udp_port_available 2>/dev/null; then fail "a failed socket query was treated as a free port"; fi
    check_udp_port_available() { return 1; }
    begin_transaction() { fail "port conflict reached the transaction"; }
    if perform_install selfsigned; then fail "port conflict reached installation"; fi
)
(
    curl() {
        if [[ "$1" == --noproxy && "$2" == '*' ]]; then printf '203.0.113.10\n'
        else printf '198.51.100.99\n'; fi
    }
    fetch_public_ip || fail "direct public IP detection failed"
    assert_eq "$PUBLIC_IP" 203.0.113.10
)

# Comments, unrelated ACME homes, and text mentioning a command are not renewal jobs.
(
    cron_input="$TEST_ROOT/cron-input"
    crontab() { cat "$cron_input"; }
    for entry in \
        "# * * * * * $ACME_HOME/acme.sh --cron" \
        "* * * * * /other/acme.sh --cron" \
        "* * * * * $ACME_HOME/acme.sh --cron --home /other" \
        "* * * * * $ACME_HOME/acme.sh --cron --cert-home /other" \
        "* * * * * echo $ACME_HOME/acme.sh --cron"; do
        printf '%s\n' "$entry" >"$cron_input"
        if acme_cron_present; then fail "invalid renewal job accepted: $entry"; fi
    done
    printf '12 23 * * * "%s"/acme.sh --cron --home "%s" > /dev/null\n' "$ACME_HOME" "$ACME_HOME" >"$cron_input"
    acme_cron_present || fail "the official quoted cron entry was rejected"
    printf "@daily sh '%s/acme.sh' --cron\n" "$ACME_HOME" >"$cron_input"
    acme_cron_present || fail "a shell-wrapped cron entry was rejected"
    crontab() { return 1; }
    if acme_cron_present; then fail "a failed cron query was accepted"; fi
)

valid_ipv4 203.0.113.10 || fail "valid IPv4 rejected"
! valid_ipv4 203.0.113.999 || fail "invalid IPv4 accepted"
valid_ipv6 2001:db8::1 || fail "valid IPv6 rejected"
valid_ipv6 2001:db8:: || fail "trailing IPv6 compression rejected"
! valid_ipv6 2001:db8::1: || fail "IPv6 with a stray trailing colon accepted"
valid_ipv6 ::ffff:192.0.2.128 || fail "valid IPv4-mapped IPv6 rejected"
! valid_ipv6 2001:db8::1::2 || fail "IPv6 with two compression markers accepted"
! valid_ipv6 2001:db8:::1 || fail "IPv6 with triple colon accepted"
! valid_ipv6 2001:db8:1:2:3:4:5 || fail "short uncompressed IPv6 accepted"
! valid_ipv6 not:an:ipv6 || fail "non-hex IPv6 accepted"
valid_hostname example.com || fail "valid hostname rejected"
! valid_hostname '-bad.example' || fail "invalid hostname accepted"
valid_port 443 || fail "valid port rejected"
! valid_port 65536 || fail "invalid port accepted"
! valid_port 18446744073709551617 || fail "overflowing port accepted"
! valid_port 000443 || fail "overlong port accepted"
! valid_ipv4 $'1.2.3.4\n9.9.9.9' || fail "multiline IPv4 accepted"
! valid_ipv4 '1.2.3.4.' || fail "IPv4 with a trailing dot accepted"
valid_secret '中文-pass_123' || fail "valid secret rejected"
! valid_secret $'bad\tsecret' || fail "secret containing a control character was accepted"
! valid_secret $'two\nlines' || fail "line break in a state value was accepted"
version_at_least 2.9.2 2.9.2 || fail "equal safe version was rejected"
version_at_least 2.12.2 2.9.2 || fail "newer version was rejected"
! version_at_least 2.9.1 2.9.2 || fail "unsafe old version was accepted"
check_crypto_capabilities || fail "required OpenSSL capabilities are unavailable"

secret_a="$(random_secret 32)"
secret_b="$(random_secret 32)"
assert_eq "${#secret_a}" "32"
assert_eq "${#secret_b}" "32"
[[ "$secret_a" != "$secret_b" ]] || fail "random secrets unexpectedly matched"

quoted="$(yaml_quote 'a"b\c')"
assert_eq "$(yaml_unquote "$quoted")" 'a"b\c'
quoted="$(yaml_quote '  leading and trailing  ')"
assert_eq "$(yaml_unquote "$quoted")" '  leading and trailing  '
assert_eq "$(yaml_unquote "  '  single quoted  '  ")" '  single quoted  '
assert_eq "$(uri_encode '中文 pass')" '%E4%B8%AD%E6%96%87%20pass'
(
    od() { return 1; }
    if uri_encode nonempty; then fail "URI encoding swallowed an od failure"; fi
)

# Rotation keeps the newest three backups and reports listing/deletion failures.
(
    BACKUP_DIR="$TEST_ROOT/backups with spaces"
    rotate_backups || fail "missing backup directory was rejected"
    mkdir -p "$BACKUP_DIR"
    for index in 1 2 3 4 5 6; do
        touch -t "2020010${index}0000" "$BACKUP_DIR/config-${index} backup.yaml"
    done
    printf 'keep\n' >"$BACKUP_DIR/unmanaged.txt"
    rotate_backups
    assert_eq "$(find "$BACKUP_DIR" -name 'config-*.yaml' | wc -l | tr -d '[:space:]')" 3
    for index in 4 5 6; do
        [[ -f "$BACKUP_DIR/config-${index} backup.yaml" ]] || fail "a recent backup was deleted"
    done
    assert_contains "$BACKUP_DIR/unmanaged.txt" keep
    rotate_backups || fail "three backups triggered unnecessary removal"
    touch -t 200001010000 "$BACKUP_DIR/config-old.yaml"
    remove_calls=0
    rm() {
        remove_calls=$((remove_calls + 1))
        ((remove_calls == 1)) || fail "rotation retried a failed deletion"
        return 1
    }
    if rotate_backups; then fail "backup deletion failure was ignored"; fi
    unset -f rm
    find() { return 1; }
    if rotate_backups; then fail "backup listing failure was ignored"; fi
)
(
    require_root() { return 0; }
    CONFIG_FILE="$TEST_ROOT/missing-config"
    quick_install() { fail "EOF triggered the default install"; }
    main_menu </dev/null >/dev/null
    if prompt_value example default </dev/null 2>/dev/null; then fail "EOF was treated as Enter"; fi
    if prompt_port_settings </dev/null 2>/dev/null; then fail "port prompt ignored EOF"; fi
    if prompt_certificate_strategy <<<'2' >/dev/null; then fail "domain prompt ignored EOF"; fi
)
if bash -s -- --version <"$(dirname "$0")/../hysteria.sh" >"$TEST_ROOT/stdin.log" 2>&1; then
    fail "stdin invocation silently succeeded"
fi
assert_contains "$TEST_ROOT/stdin.log" '请先下载为 hysteria.sh'

# The same two keys always refer to the same protocol. The home screen
# never fetches an address or prints a password, even after an interrupted install.
(
    require_root() { :; }
    CONFIG_FILE="$TEST_ROOT/menu.yaml"; STATE_FILE="$TEST_ROOT/menu.state"
    ANY_STATE="$TEST_ROOT/any.state"; menu_log="$TEST_ROOT/menu-actions.log"
    screen="$TEST_ROOT/menu.log"
    systemctl() {
        case "$*" in
            "is-active $SERVICE_NAME") echo active ;;
            "is-active $ANY_SERVICE") echo inactive; return 3 ;;
            *) echo "$*" >>"$menu_log" ;;
        esac
    }
    fetch_public_ip() { echo network >>"$menu_log"; return 1; }
    quick_install() { echo "quick $*" >>"$menu_log"; }
    dual_install() { echo "install $*" >>"$menu_log"; }
    custom_install() { echo custom >>"$menu_log"; }
    show_config() { echo show >>"$menu_log"; }
    show_links() { echo links >>"$menu_log"; }
    check_export_source() { :; }
    read_current_config() { :; }
    generate_client_configs() { echo generate >>"$menu_log"; }
    diagnose() { echo diagnose >>"$menu_log"; }
    core_command() { echo "core $*" >>"$menu_log"; }
    uninstall_hysteria() { echo uninstall >>"$menu_log"; }
    remove_hy2() { echo remove-hy >>"$menu_log"; }
    any_guard() { :; }
    any_remove() { echo remove-any >>"$menu_log"; }
    certificate_cycle() { echo "cert $1" >>"$menu_log"; }
    watch_command() { echo "watch $1" >>"$menu_log"; }
    update_script() { echo script >>"$menu_log"; }
    : >"$menu_log"
    main_menu <<< $'9\n2\n\n1\n0\n0' >"$screen" 2>&1
    assert_eq "$(cat "$menu_log")" ''
    assert_contains "$screen" '1) 安装 Hy2'
    assert_contains "$screen" '2) 安装 AnyTLS'
    assert_contains "$screen" '3) 同时安装两个节点'
    assert_not_contains "$screen" '卸载全部'
    main_menu <<< $'1\n1\n2\n1\n\n2\n2\n3\n1\n9443\n0' >"$screen"
    assert_eq "$(cat "$menu_log")" $'quick 0\ninstall --anytls 8443\ninstall --anytls-domain\ninstall --dual-ip 9443'

    printf 'version=2.0.13\nserver_port=31415\nauth_password=secret-1\n' >"$STATE_FILE"
    touch "$CONFIG_FILE"
    : >"$menu_log"
    main_menu <<< $'2\n1\n0\n4\n3\n0' >"$screen"
    assert_eq "$(cat "$menu_log")" $'diagnose\nlinks'
    assert_contains "$screen" '1) 管理 Hy2'
    assert_contains "$screen" '2) 安装 AnyTLS'
    assert_contains "$screen" 'UDP 31415'
    assert_not_contains "$screen" 'secret-1'
    rm -f "$CONFIG_FILE"
    main_menu <<<0 >"$screen"
    assert_not_contains "$screen" '1) 安装 Hy2'
    assert_contains "$screen" '请检查安装记录'
    printf 'uninstall_pending=1\n' >>"$STATE_FILE"
    if main_menu <<<1 >"$screen" 2>&1; then fail "pending removal offered new install"; fi
    assert_contains "$screen" '上次卸载未完成'

    printf 'owner=hy2-anytls-v1\nport=8443\npassword=secret-2\n' >"$ANY_STATE"
    printf 'version=%s\nprofile=anytls\n' "$SCRIPT_VERSION" >"$STATE_FILE"
    : >"$menu_log"
    main_menu <<< $'2\n1\n1\n0\n6\n2\n0' >"$screen" 2>&1
    assert_eq "$(cat "$menu_log")" "status $ANY_SERVICE --no-pager --lines=0"$'\ncore status'
    assert_contains "$screen" '1) 安装 Hy2'
    assert_contains "$screen" '2) 管理 AnyTLS'
    assert_contains "$screen" '已停止'
    assert_contains "$screen" '3) 更新 sing-box（AnyTLS）'
    assert_not_contains "$screen" '2) 更新 Hysteria'
    assert_not_contains "$screen" '4) 更新全部内核'
    assert_not_contains "$screen" 'secret-2'

    touch "$CONFIG_FILE"
    printf 'version=2.0.13\nserver_port=31415\nauth_password=secret-1\n' >"$STATE_FILE"
    : >"$menu_log"
    main_menu <<< $'1\n1\n4\n2\n3\n4\n0\n5\n0\n2\n1\n4\n0\n5\n1\n5\n2\n6\n2\n1\n2\nn\n2\ny\n3\ny\n4\ny\n5\n1\ny\n5\n2\ny\n0\n6\n3\n1\n6\n3\n2\n6\n3\n9\n6\n1\n4\n0' >"$screen"
    assert_eq "$(cat "$menu_log")" "restart $SERVICE_NAME"$'\nshow\ncustom\ngenerate\n'"restart $ANY_SERVICE"$'\ncert check\nwatch status\ncore status\ncore check\ncore update hy2\ncore status\ncore update anytls\ncore status\ncore update all\ncore status\ncore rollback hy2\ncore status\ncore rollback anytls\ncore status\nremove-hy\nremove-any\nuninstall\nscript'
    assert_contains "$screen" '运行中'
    assert_contains "$screen" 'TCP 8443'
    assert_not_contains "$screen" 'secret-'
    assert_not_contains "$screen" '加装'

    : >"$menu_log"
    config_menu </dev/null >/dev/null
    config_menu <<<'0' >/dev/null
    config_menu <<<'' >/dev/null
    assert_eq "$(cat "$menu_log")" ''
    read_current_config() { return 1; }
    if config_menu <<<'5' >/dev/null 2>&1; then fail "config read failure was ignored"; fi
    assert_eq "$(cat "$menu_log")" ''
    read_current_config() { :; }
    generate_client_configs() { return 1; }
    if config_menu <<<'5' >"$screen" 2>&1; then fail "config generation failure was ignored"; fi
    assert_not_contains "$screen" '[完成]'
)

mkdir -p "$CONFIG_DIR" "$CLIENT_DIR"
managed_paths_are_safe || fail "normal managed paths were rejected"
PUBLIC_IP="203.0.113.10"
SERVER_ADDRESS="$PUBLIC_IP"
SERVER_PORT="24443"
AUTH_PASSWORD="auth-only-value"
OBFS_PASSWORD="obfs-only-value"
TLS_SNI="$PUBLIC_IP"
TLS_INSECURE="0"
TLS_PIN_SHA256=""
CERT_MODE="ip-acme"

render_server_config "$CONFIG_FILE"
assert_contains "$CONFIG_FILE" 'listen: :24443'
assert_contains "$CONFIG_FILE" 'password: "auth-only-value"'
assert_contains "$CONFIG_FILE" 'password: "obfs-only-value"'
assert_not_contains "$CONFIG_FILE" 'fastOpen'
assert_not_contains "$CONFIG_FILE" 'bandwidth:'
assert_not_contains "$CONFIG_FILE" 'quic:'
assert_not_contains "$CONFIG_FILE" 'sniff:'
assert_not_contains "$CONFIG_FILE" 'masquerade:'

AUTH_PASSWORD=""
OBFS_PASSWORD=""
SERVER_PORT=""
read_current_config || fail "legacy config read failed"
assert_eq "$AUTH_PASSWORD" "auth-only-value"
assert_eq "$OBFS_PASSWORD" "obfs-only-value"
assert_eq "$SERVER_PORT" "24443"

generate_client_configs
assert_contains "$CLIENT_DIR/hy-client.yaml" 'insecure: false'
assert_contains "$CLIENT_DIR/hy-client-tun.yaml" 'ipv4Exclude:'
assert_contains "$CLIENT_DIR/hy-client-tun.yaml" '203.0.113.10/32'
assert_contains "$CLIENT_DIR/hy-client-tun.yaml" 'timeout: 5m'
assert_contains "$CLIENT_DIR/hy-client-tun.yaml" 'macOS: change tun.name'
assert_not_contains "$CLIENT_DIR/url.txt" 'mport='
assert_not_contains "$CLIENT_DIR/url.txt" 'insecure='
assert_contains "$CLIENT_DIR/url.txt" '@203.0.113.10:24443/?'
(
    SERVER_ADDRESS="2001:db8::10"
    generate_client_configs
    assert_contains "$CLIENT_DIR/hy-client-tun.yaml" '203.0.113.10/32'
    assert_contains "$CLIENT_DIR/hy-client-tun.yaml" '2001:db8::10/128'
    client_tun_excludes_server || fail "diagnosis did not find both server exclusions"
    sed -i '/2001:db8::10\/128/d' "$CLIENT_DIR/hy-client-tun.yaml"
    if client_tun_excludes_server; then fail "diagnosis accepted a missing connection IP exclusion"; fi
)
generate_client_configs

CERT_MODE="selfsigned"
generate_self_signed_certificate "$PUBLIC_IP"
assert_eq "$TLS_INSECURE" "1"
[[ -n "$TLS_PIN_SHA256" ]] || fail "self-signed fingerprint is empty"
! certificate_is_system_trusted "$CERT_FILE" || fail "self-signed certificate was treated as publicly trusted"
generate_client_configs
assert_contains "$CLIENT_DIR/hy-client.yaml" 'insecure: true'
assert_contains "$CLIENT_DIR/hy-client.yaml" 'pinSHA256:'
assert_contains "$CLIENT_DIR/url.txt" 'insecure=1'
assert_contains "$CLIENT_DIR/url.txt" 'pinSHA256='
certificate_pin_matches || fail "fresh certificate pin mismatch"
(
    STATE_FILE="$CONFIG_DIR/compat-state.conf"
    save_installer_state
    sed -i '/^node_name=/d; s/^version=.*/version=2.0.12/' "$STATE_FILE"
    NODE_NAME="other"
    read_current_config
    assert_eq "$NODE_NAME" hy2
    check_export_source || fail "legacy state could not export"
    client_settings_match || fail "fresh client files rejected"
    (
        sed -i '/^obfs_type=/d' "$STATE_FILE"
        OBFS_TYPE=gecko
        read_current_config
        assert_eq "$OBFS_TYPE" salamander
        check_export_source
        require_root() { :; }
        hysteria_core_version() { printf '%s' "$core"; }
        core=2.9.1
        if gecko_compat sing-box 1.14.11 >/dev/null 2>&1; then fail 'accepted old server'; fi
        core=2.9.2
        gecko_compat sing-box 1.14.0 >/dev/null
        gecko_compat hysteria v2.9.2 >/dev/null
        gecko_compat mihomo 1.19.34 >/dev/null
        for bad in 'sing-box 1.13.99' 'mihomo 1.19.33' 'hysteria 2.9.1' 'v2rayN 8.0.6' 'sing-box invalid'; do
            read -r client ver <<<"$bad"
            if gecko_compat "$client" "$ver" >/dev/null 2>&1; then fail "bad client $bad"; fi
        done
        cp "$CONFIG_FILE" "$TEST_ROOT/config-orig"
        cp "$STATE_FILE" "$TEST_ROOT/state-orig"
        cp "$CLIENT_DIR/url.txt" "$TEST_ROOT/url-orig"
        if change_obfs gecko sing-box 1.13.2 >/dev/null 2>&1; then fail 'changed obfs for old client'; fi
        cmp "$CONFIG_FILE" "$TEST_ROOT/config-orig"
        service_fail=1
        systemctl() {
            case "$1" in
                show) echo 42 ;;
                restart) [[ "$service_fail" == 0 ]] ;;
                *) return 0 ;;
            esac
        }
        ss() { printf 'UNCONN *:24443 users:(("hysteria",pid=42,fd=1))\n'; }
        restorecon() { :; }
        check_service_health() { :; }
        install_management_command() { :; }
        if change_obfs gecko sing-box 1.14.11 >/dev/null 2>&1; then fail 'startup failure ignored'; fi
        cmp "$CONFIG_FILE" "$TEST_ROOT/config-orig"
        cmp "$STATE_FILE" "$TEST_ROOT/state-orig"
        cmp "$CLIENT_DIR/url.txt" "$TEST_ROOT/url-orig"
        client_settings_match
        service_fail=0
        change_obfs gecko sing-box 1.14.11 >/dev/null 2>&1
        read_current_config
        assert_eq "$OBFS_TYPE" gecko
        check_export_source
        client_settings_match
        assert_contains "$CLIENT_DIR/url.txt" '&obfs=gecko&obfs-password='
        assert_contains "$CLIENT_DIR/url.txt" '&insecure=1&pinSHA256='
        for yaml in "$CONFIG_FILE" "$CLIENT_DIR/hy-client.yaml" "$CLIENT_DIR/hy-client-tun.yaml"; do
            assert_contains "$yaml" '  gecko:'
            assert_not_contains "$yaml" '  salamander:'
        done
        sed -i 's/^  gecko:/  salamander:/' "$CONFIG_FILE"
        if check_export_source 2>/dev/null; then fail 'wrong nested obfs key accepted'; fi
        sed -i 's/^  salamander:/  gecko:/' "$CONFIG_FILE"
        change_obfs salamander >/dev/null 2>&1
        cmp "$CONFIG_FILE" "$TEST_ROOT/config-orig"
        cmp "$CLIENT_DIR/url.txt" "$TEST_ROOT/url-orig"
        read_current_config
        assert_eq "$OBFS_TYPE" salamander
        client_settings_match
    )
    TLS_PIN_SHA256="$(printf '%064d' 0)"
    save_installer_state
    if config_menu <<<'5' >"$TEST_ROOT/pin.log" 2>&1; then fail "stale pin exported"; fi
    assert_contains "$TEST_ROOT/pin.log" '指纹不匹配'
    assert_not_contains "$TEST_ROOT/pin.log" "$AUTH_PASSWORD"
    TLS_PIN_SHA256="$(certificate_pin "$CERT_FILE")"
    NODE_NAME="中文 #1&x"
    save_installer_state
    load_installer_state
    assert_eq "$NODE_NAME" "中文 #1&x"
    assert_eq "$(client_share_url)" "$(sed 's/#hy2$/#%E4%B8%AD%E6%96%87%20%231%26x/' "$CLIENT_DIR/url.txt")"
    CONFIG_FILE="$CONFIG_DIR/drift.yaml"
    for field in SERVER_PORT AUTH_PASSWORD OBFS_PASSWORD; do
        (printf -v "$field" '%s' 12345; render_server_config "$CONFIG_FILE")
        if show_config >"$TEST_ROOT/drift.log" 2>&1; then fail "$field drift was accepted"; fi
        assert_contains "$TEST_ROOT/drift.log" '与安装记录不一致'
        assert_not_contains "$TEST_ROOT/drift.log" "$AUTH_PASSWORD"
    done
    for extra in '  password: ignored' $'auth:\n  type: password\n  password: ignored'; do
        render_server_config "$CONFIG_FILE"
        printf '%s\n' "$extra" >>"$CONFIG_FILE"
        if show_links >"$TEST_ROOT/ambiguous.log" 2>&1; then fail "ambiguous YAML exported"; fi
        assert_not_contains "$TEST_ROOT/ambiguous.log" "$AUTH_PASSWORD"
    done
)
(
    CLIENT_DIR="$TEST_ROOT/republish"
    generate_client_configs
    cp -a "$CLIENT_DIR" "$TEST_ROOT/original-clients"
    AUTH_PASSWORD="new-value"
    mv() {
        if [[ "${!#}" == "$CLIENT_DIR/hy-client-tun.yaml" ]]; then return 1; fi
        command mv "$@"
    }
    if generate_client_configs; then fail "partial publish reported success"; fi
    diff -r "$TEST_ROOT/original-clients" "$CLIENT_DIR" || fail "old clients not restored"
    AUTH_PASSWORD="auth-only-value"
    for file in hy-client.yaml hy-client-tun.yaml url.txt; do
        printf 'stale\n' >"$CLIENT_DIR/$file"
        if client_settings_match; then fail "stale $file accepted"; fi
        cp "$TEST_ROOT/original-clients/$file" "$CLIENT_DIR/$file"
    done
)

# Both modes share identical connection settings, including escaped credentials.
(
    AUTH_PASSWORD='中文 "auth" \ pass'
    OBFS_PASSWORD='obfs "quoted" \ pass'
    for SERVER_ADDRESS in 203.0.113.10 2001:db8::10 proxy.example.com; do
        for TLS_INSECURE in 0 1; do
            if [[ "$TLS_INSECURE" == 1 ]]; then TLS_PIN_SHA256='AA:BB'; else TLS_PIN_SHA256=''; fi
            generate_client_configs
            assert_eq \
                "$(sed -n '/^server:/,/^socks5:/{ /^socks5:/d; p; }' "$CLIENT_DIR/hy-client.yaml")" \
                "$(sed -n '/^server:/,/^tun:/{ /^tun:/d; p; }' "$CLIENT_DIR/hy-client-tun.yaml")"
            assert_contains "$CLIENT_DIR/hy-client.yaml" "auth: $(yaml_quote "$AUTH_PASSWORD")"
            assert_contains "$CLIENT_DIR/hy-client-tun.yaml" "password: $(yaml_quote "$OBFS_PASSWORD")"
            assert_contains "$CLIENT_DIR/url.txt" "@$(client_server_value)/?"
        done
    done
)

# Detect the leaf public key, not the CA signature algorithm.
compat_log="$TEST_ROOT/certificate-compatibility.log"
warn_certificate_client_compatibility "$CERT_FILE" >"$compat_log" 2>&1
[[ ! -s "$compat_log" ]] || fail "RSA certificate triggered a compatibility warning"
ed_cert="$TEST_ROOT/ed25519.crt"
ed_key="$TEST_ROOT/ed25519.key"
openssl req -x509 -nodes -newkey ed25519 -days 2 \
    -keyout "$ed_key" -out "$ed_cert" -subj "/CN=$PUBLIC_IP" \
    -addext "subjectAltName=IP:$PUBLIC_IP" >/dev/null 2>&1
warn_certificate_client_compatibility "$ed_cert" >"$compat_log" 2>&1
assert_contains "$compat_log" 'Ed25519 公钥'
assert_contains "$compat_log" 'ECDSA 或 RSA'
ecdsa_cert="$TEST_ROOT/ecdsa.crt"
openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 2 \
    -keyout "$TEST_ROOT/ecdsa.key" -out "$ecdsa_cert" -subj "/CN=$PUBLIC_IP" >/dev/null 2>&1
warn_certificate_client_compatibility "$ecdsa_cert" >"$compat_log" 2>&1
[[ ! -s "$compat_log" ]] || fail "ECDSA certificate triggered a compatibility warning"
openssl req -new -key "$KEY_FILE" -out "$TEST_ROOT/rsa.csr" -subj "/CN=$PUBLIC_IP" >/dev/null 2>&1
openssl x509 -req -in "$TEST_ROOT/rsa.csr" -CA "$ed_cert" -CAkey "$ed_key" \
    -set_serial 1 -days 2 -out "$TEST_ROOT/rsa-ed25519-signed.crt" >/dev/null 2>&1
warn_certificate_client_compatibility "$TEST_ROOT/rsa-ed25519-signed.crt" >"$compat_log" 2>&1
[[ ! -s "$compat_log" ]] || fail "Ed25519 CA signature was mistaken for the leaf public key"

(
    CERT_FILE="$TEST_ROOT/imported.crt"; KEY_FILE="$TEST_ROOT/imported.key"
    if configure_existing_certificate "$ed_cert" "$ed_key" "$PUBLIC_IP" >"$compat_log" 2>&1; then
        fail "compatibility warning allowed an untrusted certificate to be imported"
    fi
    [[ ! -e "$CERT_FILE" ]] || fail "untrusted certificate was copied before rejection"
    # Trust is mocked only for the import/diagnosis integration checks below.
    certificate_is_system_trusted() { return 0; }
    configure_existing_certificate "$ed_cert" "$ed_key" "$PUBLIC_IP" >"$compat_log" 2>&1
    assert_contains "$compat_log" 'Ed25519 公钥'
    validate_certificate_pair "$CERT_FILE" "$KEY_FILE" "$PUBLIC_IP" || fail "imported certificate pair is invalid"
    assert_eq "$TLS_INSECURE" "0"
    assert_eq "$TLS_PIN_SHA256" ""
    if configure_existing_certificate "$ed_cert" "$TEST_ROOT/ecdsa.key" "$PUBLIC_IP" >"$compat_log" 2>&1; then
        fail "mismatched private key was accepted during import"
    fi
    HYSTERIA_BIN="$TEST_ROOT/diagnostic-hysteria"
    printf '#!/bin/sh\nprintf "Hysteria 2 version v2.12.3\\n"\n' >"$HYSTERIA_BIN"
    chmod 700 "$HYSTERIA_BIN"
    require_root() { return 0; }
    read_current_config() { return 0; }
    systemctl() { return 0; }
    check_udp_port_available() { return 0; }
    CERT_MODE="existing"
    generate_client_configs
    diagnose >"$compat_log" 2>&1 || fail "compatibility warning was treated as a diagnostic failure"
    assert_contains "$compat_log" 'Ed25519 公钥'
    assert_not_contains "$compat_log" '[FAIL]'
)

PUBLIC_IP="2001:db8::1"
SERVER_ADDRESS="$PUBLIC_IP"
generate_client_configs
assert_contains "$CLIENT_DIR/hy-client-tun.yaml" '- "2000::/3"'
assert_contains "$CLIENT_DIR/hy-client-tun.yaml" '- "2001:db8::1/128"'
assert_contains "$CLIENT_DIR/url.txt" '@[2001:db8::1]:24443/?'
PUBLIC_IP="203.0.113.10"
SERVER_ADDRESS="$PUBLIC_IP"

HYSTERIA_CORE_OWNED="1"
ACME_CERT_OWNED="1"
save_installer_state
has_valid_installer_state || fail "fresh installer state was not recognized"
AUTH_PASSWORD="changed"
OBFS_PASSWORD="changed"
read_current_config
assert_eq "$AUTH_PASSWORD" "auth-only-value"
assert_eq "$OBFS_PASSWORD" "obfs-only-value"
assert_eq "$HYSTERIA_CORE_OWNED" "1"
assert_eq "$ACME_CERT_OWNED" "1"
(
    STATE_FILE="$TEST_ROOT/ambiguous.conf"
    save_installer_state
    printf 'server_port=80\n' >>"$STATE_FILE"
    if load_installer_state; then fail "duplicate record fields accepted"; fi
    save_installer_state
    printf 'cert_source=/etc/unexpected.crt\nkey_source=/etc/unexpected.key\n' >>"$STATE_FILE"
    if load_installer_state; then fail "ACME state accepted foreign import paths"; fi
    STATE_FILE="$TEST_ROOT/incomplete-state.conf"
    printf 'version=%s\n' "$SCRIPT_VERSION" >"$STATE_FILE"
    if state_get missing; then fail "missing state key returned success"; fi
    if load_installer_state; then fail "incomplete installer state was accepted"; fi
    begin_transaction() { fail "incomplete state reached an installation transaction"; }
    if perform_install selfsigned 2>/dev/null; then fail "incomplete state was overwritten by reinstall"; fi
    load_resource_ownership
    assert_eq "$ACME_OWNED" 0
    assert_eq "$HYSTERIA_CORE_OWNED" 0
)
(
    CONFIG_DIR="$TEST_ROOT/../outside-test-root"
    if test_paths_are_safe; then fail "test path outside root was accepted"; fi
    if is_safe_tree_path "$CONFIG_DIR"; then fail "unsafe test tree was accepted"; fi
)

legacy_cert="$TEST_ROOT/legacy-cert.crt"
legacy_key="$TEST_ROOT/legacy-key.pem"
env cp "$CERT_FILE" "$legacy_cert"
env cp "$KEY_FILE" "$legacy_key"
rm -f "$STATE_FILE"
cat >"$CONFIG_FILE" <<EOF
listen: :35555
tls:
  cert: "$legacy_cert"
  key: "$legacy_key"
auth:
  type: password
  password: "legacy-auth"
obfs:
  type: salamander
  salamander:
    password: "legacy-obfs"
EOF
cat >"$CLIENT_DIR/hy-client.yaml" <<EOF
server: "$PUBLIC_IP:35555"
tls:
  sni: "$PUBLIC_IP"
  insecure: true
EOF
AUTH_PASSWORD=""; OBFS_PASSWORD=""; SERVER_PORT=""; TLS_PIN_SHA256=""
read_current_config || fail "legacy self-signed migration failed"
assert_eq "$CURRENT_CERT_FILE" "$legacy_cert"
assert_eq "$CURRENT_KEY_FILE" "$legacy_key"
assert_eq "$CERT_MODE" "selfsigned"
assert_eq "$TLS_INSECURE" "1"
[[ -n "$TLS_PIN_SHA256" ]] || fail "legacy certificate pin was not recovered"
assert_eq "$AUTH_PASSWORD" "legacy-auth"
assert_eq "$OBFS_PASSWORD" "legacy-obfs"
assert_eq "$SERVER_PORT" "35555"
! ensure_install_scope_safe >/dev/null 2>&1 || fail "unmanaged existing configuration was considered safe to overwrite"

! is_safe_tree_path / || fail "unsafe root path accepted"
! is_safe_tree_path /etc || fail "unsafe /etc path accepted"

mkdir -p "$ACME_HOME"
printf '#!/bin/sh\nexit 0\n' >"$ACME_HOME/acme.sh"
chmod 700 "$ACME_HOME/acme.sh"
ACME_OWNED="0"
install_acme_client || fail "existing acme.sh was incorrectly treated as an install failure"
assert_eq "$ACME_OWNED" "0"
(
    for version in 3.1.3 3.1.4; do
        printf '#!/bin/sh\nprintf "v%s\\n"\n' "$version" >"$ACME_HOME/acme.sh"
        if [[ "$version" == 3.1.3 ]]; then
            if check_acme_version 2>/dev/null; then fail "old acme.sh was accepted for short-lived certificates"; fi
            ensure_cron_available() { return 0; }
            acme_has_certificate() { fail "old acme.sh reached certificate reuse"; }
            if issue_acme_certificate "$PUBLIC_IP" ip-acme 2>/dev/null; then fail "old acme.sh reached issuance"; fi
        else
            check_acme_version || fail "supported acme.sh was rejected"
        fi
    done
)

ACME_TEST_LOG="$TEST_ROOT/acme.log"
export HY2_TEST_ACME_LOG="$ACME_TEST_LOG"
cat >"$ACME_HOME/acme.sh" <<'EOF'
#!/bin/sh
case "$1" in
    --list)
        printf 'Main_Domain KeyLength SAN_Domains CA Created Renew\n'
        printf 'example.com ec-256 no letsencrypt now later\n'
        ;;
    --remove) printf '%s\n' "$*" >>"$HY2_TEST_ACME_LOG" ;;
esac
EOF
chmod 700 "$ACME_HOME/acme.sh"
: >"$ACME_TEST_LOG"
acme_has_certificate example.com || fail "existing ACME order was not found"
! acme_has_certificate not-example.com || fail "partial ACME identifier match was accepted"
CERT_MODE="domain-acme"; TLS_SNI="example.com"; ACME_OWNED="0"; ACME_CERT_OWNED="0"
remove_acme_assets "$TLS_SNI"
[[ ! -s "$ACME_TEST_LOG" ]] || fail "unowned ACME order was removed"
ACME_CERT_OWNED="1"
remove_acme_assets "$TLS_SNI"
assert_contains "$ACME_TEST_LOG" '--remove -d example.com --ecc'
(
    ACME_OWNED=1
    CERT_MODE=selfsigned
    cat >"$ACME_HOME/acme.sh" <<'EOF'
#!/bin/sh
case "$1" in
    --list) exit 1 ;;
    --uninstall) printf 'unexpected-uninstall\n' >>"$HY2_TEST_ACME_LOG" ;;
esac
EOF
    if remove_acme_assets unused 2>/dev/null; then fail "failed ACME listing was treated as empty"; fi
    FAILED_ACME_IDENTIFIER=""; FAILED_ACME_CERT_OWNED=0
    if cleanup_failed_acme_attempt 2>/dev/null; then fail "failed-attempt cleanup ignored listing failure"; fi
    [[ -f "$ACME_HOME/acme.sh" ]] || fail "ACME home was deleted after a failed listing"
    assert_not_contains "$ACME_TEST_LOG" 'unexpected-uninstall'
    cat >"$ACME_HOME/acme.sh" <<'EOF'
#!/bin/sh
case "$1" in
    --list) printf 'Main_Domain KeyLength SAN_Domains CA Created Renew\n' ;;
    --uninstall) exit 1 ;;
esac
EOF
    if cleanup_owned_acme_client 2>/dev/null; then fail "failed ACME uninstall returned success"; fi
    [[ -f "$ACME_HOME/acme.sh" ]] || fail "ACME account was removed after uninstall failed"
)

# Existing webroot orders take precedence over stale installer state and busy ports.
(
    CONFIG_DIR="$TEST_ROOT/webroot-case/etc/hysteria"
    STATE_FILE="$CONFIG_DIR/installer-state.conf"
    CERT_FILE="$CONFIG_DIR/server.crt"; KEY_FILE="$CONFIG_DIR/server.key"
    ACME_HOME="$TEST_ROOT/webroot-case/acme"
    PUBLIC_IP=203.0.113.10; SERVER_ADDRESS="$PUBLIC_IP"; SERVER_PORT=24443
    TLS_SNI="$PUBLIC_IP"; TLS_INSECURE=0; TLS_PIN_SHA256=""; CERT_MODE=ip-acme
    AUTH_PASSWORD=webroot-auth; OBFS_PASSWORD=webroot-obfs
    ACME_CHALLENGE_PORT=443; ACME_CHALLENGE_METHOD=""; ACME_WEBROOT=""
    UNINSTALL_PENDING=0; ACME_OWNED=0; ACME_CERT_OWNED=0
    root="$TEST_ROOT/web root"
    mkdir -p "$CONFIG_DIR" "$ACME_HOME/$PUBLIC_IP"_ecc "$root"
    # Git Bash cannot apply Unix directory modes; Linux exercises directory creation.
    case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*) mkdir -p "$root/.well-known/acme-challenge" ;;
    esac
    order="$ACME_HOME/${PUBLIC_IP}_ecc/$PUBLIC_IP.conf"
    cat >"$order" <<EOF
Le_Webroot='$root'
Le_RealKeyPath='$KEY_FILE'
Le_RealFullChainPath='$CERT_FILE'
Le_Certificate_Profile='shortlived'
Le_ReloadCmd='external-deploy-hook'
touch '$TEST_ROOT/config-was-executed'
EOF
    cp "$order" "$TEST_ROOT/order-before.conf"
    save_installer_state
    sed -i '/^acme_challenge_method=/d; /^acme_webroot=/d' "$STATE_FILE"
    load_installer_state || fail "legacy state could not adopt webroot metadata"
    assert_eq "$ACME_CHALLENGE_METHOD" webroot
    assert_eq "$ACME_CHALLENGE_PORT" 80
    assert_eq "$ACME_WEBROOT" "$root"
    acme_deployment_matches "$PUBLIC_IP" || fail "valid renewal paths rejected"
    (KEY_FILE="$TEST_ROOT/wrong.key"; if acme_deployment_matches "$PUBLIC_IP"; then fail "wrong renewal key accepted"; fi)
    [[ ! -e "$TEST_ROOT/config-was-executed" ]] || fail "ACME config was executed"
    save_installer_state
    assert_eq "$(state_get acme_webroot)" "$root"
    assert_eq "$(state_get acme_challenge_method)" webroot

    export HY2_TEST_RENEWED="$TEST_ROOT/renewed-marker"
    export HY2_TEST_ACME_LOG="$TEST_ROOT/webroot-acme.log"
    cat >"$ACME_HOME/acme.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$HY2_TEST_ACME_LOG"
case "$1" in
    --version) printf 'v3.1.7\n' ;;
    --renew|--issue) : >"$HY2_TEST_RENEWED" ;;
    --install-cert) ;;
    *) exit 1 ;;
esac
EOF
    chmod 700 "$ACME_HOME/acme.sh"
    ensure_cron_available() { return 0; }
    ensure_acme_cron_job() { return 0; }
    acme_has_certificate() { return 0; }
    tcp_port_in_use() { return 0; }
    certificate_is_system_trusted() { return 0; }
    validate_certificate_pair() { [[ -f "$HY2_TEST_RENEWED" ]]; }
    curl() {
        local url="${!#}"
        [[ "$url" == "http://$PUBLIC_IP/.well-known/acme-challenge/"* ]] || fail "incorrect HTTP probe URL"
        cat "$ACME_WEBROOT/.well-known/acme-challenge/${url##*/}"
    }

    : >"$HY2_TEST_RENEWED"
    issue_acme_certificate "$PUBLIC_IP" ip-acme || fail "valid webroot certificate was not reused"
    assert_not_contains "$HY2_TEST_ACME_LOG" '--renew'
    diagnose_acme_challenge >"$TEST_ROOT/webroot-diagnose.log" || fail "busy TCP ports broke webroot diagnosis"
    assert_contains "$TEST_ROOT/webroot-diagnose.log" 'HTTP-01/webroot'
    assert_not_contains "$TEST_ROOT/webroot-diagnose.log" '无法绑定'

    rm -f "$HY2_TEST_RENEWED"
    issue_acme_certificate "$PUBLIC_IP" ip-acme || fail "webroot renewal failed with both ports occupied"
    assert_contains "$HY2_TEST_ACME_LOG" "--renew -d $PUBLIC_IP --ecc --force"
    assert_not_contains "$HY2_TEST_ACME_LOG" '--issue'
    assert_not_contains "$HY2_TEST_ACME_LOG" '--install-cert'
    assert_eq "$(cat "$order")" "$(cat "$TEST_ROOT/order-before.conf")"
    assert_eq "$SERVER_PORT" 24443
    [[ -z "$(find "$root" -name 'hy2-check.*' -print -quit)" ]] || fail "HTTP probe was left behind"
    acme_has_certificate() { return 1; }
    issue_acme_certificate "$PUBLIC_IP" ip-acme || fail "order metadata was ignored after a list failure"
    assert_eq "$ACME_CHALLENGE_METHOD" webroot
    acme_has_certificate() { return 0; }

    rm -f "$HY2_TEST_RENEWED"
    : >"$HY2_TEST_ACME_LOG"
    curl() { printf 'wrong-token\n'; }
    generate_self_signed_certificate() { fail "existing webroot order fell back to a self-signed certificate"; }
    if configure_quick_certificate 2>/dev/null; then fail "unreachable webroot was accepted"; fi
    assert_eq "$ACME_CHALLENGE_METHOD" webroot
    assert_eq "$CERT_MODE" ip-acme
    assert_not_contains "$HY2_TEST_ACME_LOG" '--renew'
    [[ -z "$(find "$root" -name 'hy2-check.*' -print -quit)" ]] || fail "failed HTTP probe was left behind"
    curl() { return 22; }
    if check_acme_webroot "$PUBLIC_IP" 2>/dev/null; then fail "HTTP error was accepted"; fi

    sed "s|^Le_RealKeyPath=.*|Le_RealKeyPath='/external/xui.key'|" "$order" >"$order.new"
    mv "$order.new" "$order"
    if issue_acme_certificate "$PUBLIC_IP" ip-acme 2>/dev/null; then fail "external deployment paths were overwritten"; fi
    assert_contains "$order" "Le_RealKeyPath='/external/xui.key'"
    assert_not_contains "$HY2_TEST_ACME_LOG" '--renew'

    printf "Le_Webroot='dns_cf'\n" >"$order"
    if read_acme_challenge "$PUBLIC_IP" 2>/dev/null; then fail "unknown validation mode was replaced silently"; fi
    rm -f "$order"
    sed -i '/^acme_challenge_method=/d; /^acme_webroot=/d; s/^acme_challenge_port=.*/acme_challenge_port=443/' "$STATE_FILE"
    load_installer_state || fail "old standalone state was rejected"
    assert_eq "$ACME_CHALLENGE_METHOD" alpn

    acme_has_certificate() { return 1; }
    tcp_port_in_use() { [[ "$1" == 443 ]]; }
    : >"$HY2_TEST_ACME_LOG"
    if configure_quick_certificate 2>/dev/null; then fail "missing managed order was silently recreated"; fi
    assert_not_contains "$HY2_TEST_ACME_LOG" '--issue'
    rm -f "$STATE_FILE"

    # With TCP 443 occupied, a minimal host must have a working HTTP-01 listener
    # before acme.sh is asked to create an order. Never invoke a real package manager.
    PACKAGE_FAMILY=apt
    socat_ready=0
    has_cmd() {
        case "$1" in
            socat) [[ "$socat_ready" == 1 ]] ;;
            python3) return 1 ;;
            *) command -v "$1" >/dev/null ;;
        esac
    }
    apt-get() {
        case "$*" in
            'update -y') return 0 ;;
            'install -y socat') socat_ready=1 ;;
            *) fail "unexpected apt-get $*" ;;
        esac
    }
    (
        apt-get() { return 1; }
        if issue_acme_certificate "$PUBLIC_IP" ip-acme 2>/dev/null; then fail "missing standalone server was ignored"; fi
        assert_not_contains "$HY2_TEST_ACME_LOG" '--issue'
    )
    issue_acme_certificate "$PUBLIC_IP" ip-acme || fail "fresh standalone issuance regressed"
    assert_eq "$socat_ready" 1
    assert_contains "$HY2_TEST_ACME_LOG" '--issue --standalone'
    assert_contains "$HY2_TEST_ACME_LOG" '--certificate-profile shortlived --days -3'
    assert_contains "$HY2_TEST_ACME_LOG" "--reloadcmd $ACME_HOT_HOOK"
    assert_not_contains "$HY2_TEST_ACME_LOG" "try-restart"
    (
        has_cmd() { [[ "$1" == python3 ]]; }
        install_acme_package() { fail "unnecessary socat installation"; }
        ensure_standalone_http || fail "Python fallback was refused"
    )
    (
        PACKAGE_FAMILY=rpm
        socat_ready=0
        has_cmd() { [[ "$1" == dnf || "$1" == python3 || ( "$1" == socat && "$socat_ready" == 1 ) ]]; }
        check_acme_version() { return 1; }
        dnf() { assert_eq "$*" 'install -y socat'; socat_ready=1; }
        ensure_standalone_http || fail "legacy domain client needs socat"
        assert_eq "$socat_ready" 1
    )
)

transaction_root="$TEST_ROOT/transaction"
CONFIG_DIR="$transaction_root/etc/hysteria"
CONFIG_FILE="$CONFIG_DIR/config.yaml"
STATE_FILE="$CONFIG_DIR/installer-state.conf"
CERT_FILE="$CONFIG_DIR/server.crt"
KEY_FILE="$CONFIG_DIR/server.key"
CLIENT_DIR="$transaction_root/root/hy"
BACKUP_DIR="$CONFIG_DIR/backups"
SERVICE_FILE="$transaction_root/systemd/hysteria-server.service"
SERVICE_TEMPLATE_FILE="$transaction_root/systemd/hysteria-server@.service"
MANAGEMENT_BIN="$transaction_root/usr/bin/hy2"
HYSTERIA_BIN="$transaction_root/usr/local/bin/hysteria"
ACME_HOME="$transaction_root/root/.acme.sh"
unmanaged_home="$TEST_ROOT/var/lib/hysteria"
mkdir -p "$unmanaged_home"
mkdir -p "$CONFIG_DIR" "$CLIENT_DIR" "$(dirname "$SERVICE_FILE")" "$(dirname "$MANAGEMENT_BIN")" "$(dirname "$HYSTERIA_BIN")"
printf 'before-config\n' >"$CONFIG_FILE"
printf 'before-client\n' >"$CLIENT_DIR/client.txt"
printf 'before-service\n' >"$SERVICE_FILE"
printf 'before-management\n' >"$MANAGEMENT_BIN"
printf 'before-binary\n' >"$HYSTERIA_BIN"
MOCK_LOG="$TEST_ROOT/mock.log"
: >"$MOCK_LOG"
systemctl() {
    if [[ "$1" == "is-active" && "${3:-}" == "$SERVICE_NAME" ]]; then return 0; fi
    if [[ "$1" == "is-enabled" && "${3:-}" == "$SERVICE_NAME" ]]; then return 0; fi
    if [[ "$1" == "is-active" || "$1" == "is-enabled" ]]; then return 1; fi
    printf 'systemctl %s\n' "$*" >>"$MOCK_LOG"
}
(
    chown() { printf '%s\n' "$*" >>"$MOCK_LOG"; }
    chmod() { printf '%s\n' "$*" >>"$MOCK_LOG"; }
    restorecon() { :; }
    touch "$CLIENT_DIR/url.txt" "$CLIENT_DIR/anytls.txt"
    secure_files
    assert_contains "$MOCK_LOG" "600 $CLIENT_DIR/url.txt"
    assert_not_contains "$MOCK_LOG" "$CLIENT_DIR/client.txt"
    assert_not_contains "$MOCK_LOG" "$CLIENT_DIR/anytls.txt"
    rm -f "$CLIENT_DIR/url.txt" "$CLIENT_DIR/anytls.txt"
)
(
    target="$TEST_ROOT/atomic"
    mkdir "$target"
    if atomic_install_file "$CONFIG_FILE" "$target"; then fail 'directory used as a file'; fi
    rmdir "$target"
    atomic_install_file "$CONFIG_FILE" "$target"
    cmp -s "$target" "$CONFIG_FILE"
    mv() { return 1; }
    if atomic_install_file "$SERVICE_FILE" "$target"; then fail 'failed rename accepted'; fi
    cmp -s "$target" "$CONFIG_FILE"
    if compgen -G "$target.new.*" >/dev/null; then fail 'temporary file left behind'; fi
)
begin_transaction || fail "transaction snapshot failed"
printf 'independent change\n' >"$unmanaged_home/owner.txt"
printf 'after-config\n' >"$CONFIG_FILE"
printf 'after-client\n' >"$CLIENT_DIR/client.txt"
printf 'after-service\n' >"$SERVICE_FILE"
rollback_transaction
assert_contains "$unmanaged_home/owner.txt" 'independent change'
assert_contains "$CONFIG_FILE" 'before-config'
assert_contains "$CLIENT_DIR/client.txt" 'before-client'
assert_contains "$SERVICE_FILE" 'before-service'
assert_contains "$MOCK_LOG" "systemctl enable $SERVICE_NAME"
assert_contains "$MOCK_LOG" "systemctl start $SERVICE_NAME"
[[ "$TRANSACTION_ACTIVE" == "0" ]] || fail "transaction remained active after rollback"

# Rollback restores only the selected order, preserving other renewals and webroots.
(
    mkdir -p "$ACME_HOME/203.0.113.10_ecc" "$ACME_HOME/xui.example.com_ecc"
    printf 'old-hy2\n' >"$ACME_HOME/203.0.113.10_ecc/cert"
    printf 'old-xui\n' >"$ACME_HOME/xui.example.com_ecc/cert"
    printf 'old-account\n' >"$ACME_HOME/account.conf"
    begin_transaction 203.0.113.10 || fail "order snapshot failed"
    [[ ! -d "$TRANSACTION_DIR/acme_home" ]] || fail "shared ACME home was snapshotted"
    printf 'changed-hy2\n' >"$ACME_HOME/203.0.113.10_ecc/cert"
    printf 'renewed-xui\n' >"$ACME_HOME/xui.example.com_ecc/cert"
    printf 'changed-account\n' >"$ACME_HOME/account.conf"
    rollback_transaction || fail "order rollback failed"
    assert_contains "$ACME_HOME/203.0.113.10_ecc/cert" old-hy2
    assert_contains "$ACME_HOME/xui.example.com_ecc/cert" renewed-xui
    assert_contains "$ACME_HOME/account.conf" changed-account

    begin_transaction new.example.com || fail "new order snapshot failed"
    mkdir -p "$ACME_HOME/new.example.com_ecc"
    printf 'new-cert\n' >"$ACME_HOME/new.example.com_ecc/cert"
    rollback_transaction || fail "new order cleanup failed"
    [[ ! -e "$ACME_HOME/new.example.com_ecc" ]] || fail "failed new order was retained"
    assert_contains "$ACME_HOME/xui.example.com_ecc/cert" renewed-xui

    begin_transaction replacement.example.com 203.0.113.10 || fail "certificate-switch snapshot failed"
    printf 'removed-old-order\n' >"$ACME_HOME/203.0.113.10_ecc/cert"
    mkdir -p "$ACME_HOME/replacement.example.com_ecc"
    printf 'replacement\n' >"$ACME_HOME/replacement.example.com_ecc/cert"
    rollback_transaction || fail "certificate-switch rollback failed"
    assert_contains "$ACME_HOME/203.0.113.10_ecc/cert" old-hy2
    [[ ! -e "$ACME_HOME/replacement.example.com_ecc" ]] || fail "replacement order survived rollback"
    assert_contains "$ACME_HOME/xui.example.com_ecc/cert" renewed-xui

    begin_transaction 203.0.113.10 || fail "invalid order path snapshot failed"
    sed -i "s|^acme_order_path=.*|acme_order_path=$ACME_HOME/../outside_ecc|" "$TRANSACTION_DIR/manifest"
    printf 'keep-live\n' >"$CONFIG_FILE"
    if rollback_transaction 2>/dev/null; then fail "tampered order path was accepted"; fi
    assert_contains "$CONFIG_FILE" keep-live
    safe_remove_tree "$TRANSACTION_DIR"
)

# A failed restore must keep the snapshot for manual recovery.
begin_transaction || fail "second transaction snapshot failed"
FAILED_SNAPSHOT="$TRANSACTION_DIR"
FAIL_RESTORE_COPY="1"
cp() {
    if [[ "$FAIL_RESTORE_COPY" == "1" && "${3:-}" == "$FAILED_SNAPSHOT/config_dir" ]]; then return 1; fi
    command cp "$@"
}
printf 'after-config\n' >"$CONFIG_FILE"
if rollback_transaction; then fail "incomplete rollback was reported as successful"; fi
assert_contains "$CONFIG_FILE" 'after-config'
[[ -d "$FAILED_SNAPSHOT" ]] || fail "failed rollback deleted its recovery snapshot"
[[ "$TRANSACTION_ACTIVE" == "0" ]] || fail "failed rollback remained active"
unset -f cp
safe_remove_tree "$FAILED_SNAPSHOT"
TRANSACTION_DIR=""

# Validate every record before changing any live path.
begin_transaction || fail "manifest-corruption snapshot failed"
FAILED_SNAPSHOT="$TRANSACTION_DIR"
sed -i '/^config_dir=/d' "$TRANSACTION_DIR/manifest"
printf 'keep-live-config\n' >"$CONFIG_FILE"
printf 'keep-live-client\n' >"$CLIENT_DIR/client.txt"
if rollback_transaction; then fail "missing snapshot record was accepted"; fi
assert_contains "$CONFIG_FILE" 'keep-live-config'
assert_contains "$CLIENT_DIR/client.txt" 'keep-live-client'
[[ -d "$FAILED_SNAPSHOT" ]] || fail "corrupt snapshot was discarded"
safe_remove_tree "$FAILED_SNAPSHOT"
TRANSACTION_DIR=""
(
    printf() {
        if [[ "$1" == '%s=1\n' || "$1" == '%s=0\n' ]]; then return 1; fi
        builtin printf "$@"
    }
    if begin_transaction; then fail "manifest write failure was ignored"; fi
    assert_contains "$CONFIG_FILE" 'keep-live-config'
    [[ -z "$TRANSACTION_DIR" && "$TRANSACTION_ACTIVE" == 0 ]] || fail "failed snapshot was not cleaned"
)
signal_snapshot="$(mktemp -d /tmp/hy2-transaction.XXXXXX)"
printf 'snapshot-secret\n' >"$signal_snapshot/partial"
if (
    TRANSACTION_DIR="$signal_snapshot"
    TRANSACTION_SNAPSHOTTING=1
    on_signal
) 2>/dev/null; then fail "signal handler returned success"; fi
[[ ! -d "$signal_snapshot" ]] || fail "interrupted snapshot was left behind"

(
    begin_transaction || fail "rename-failure snapshot failed"
    printf 'keep-on-rename-failure\n' >"$CONFIG_FILE"
    mv() {
        if [[ "${3:-}" == "${CONFIG_DIR}.restore.$$" ]]; then return 1; fi
        command mv "$@"
    }
    if rollback_transaction; then fail "failed replacement returned success"; fi
    assert_contains "$CONFIG_FILE" 'keep-on-rename-failure'
    [[ -d "$TRANSACTION_DIR" ]] || fail "failed replacement discarded its snapshot"
    safe_remove_tree "$TRANSACTION_DIR"
)

# A core-update rollback must not remove an ACME client installed by someone else.
(
    ACME_HOME="$TEST_ROOT/external-acme-after-snapshot"
    ACME_OWNED=1
    begin_transaction || fail "core-only transaction failed"
    mkdir -p "$ACME_HOME"
    printf '#!/bin/sh\nprintf "Main_Domain KeyLength\\n"\n' >"$ACME_HOME/acme.sh"
    chmod 700 "$ACME_HOME/acme.sh"
    rollback_transaction || fail "core-only rollback failed"
    [[ -x "$ACME_HOME/acme.sh" ]] || fail "external ACME client was removed"
)

# A crontab filtering error must not overwrite unrelated jobs.
(
    mkdir -p "$HY2_TEST_ROOT/etc"
    cron_file="$HY2_TEST_ROOT/etc/crontab"
    printf '%s\n' 'unrelated-cron-job' '0 0 * * * root bash /root/.acme.sh/acme.sh --cron -f >/dev/null 2>&1' >"$cron_file"
    grep() { if [[ "$1" == -Fvx ]]; then return 2; fi; command grep "$@"; }
    if remove_legacy_crontab_entry; then fail "crontab read error returned success"; fi
    assert_contains "$cron_file" 'unrelated-cron-job'
    unset -f grep
    remove_legacy_crontab_entry
    assert_contains "$cron_file" 'unrelated-cron-job'
    assert_not_contains "$cron_file" 'acme.sh --cron'
)
(
    empty_dir="$TEST_ROOT/empty-directory"
    mkdir -p "$empty_dir"
    rmdir() { return 1; }
    if remove_empty_directory "$empty_dir"; then fail "empty-directory deletion failure was ignored"; fi
    printf 'keep\n' >"$empty_dir/unowned.txt"
    remove_empty_directory "$empty_dir" || fail "non-owned file was treated as a deletion error"
    assert_contains "$empty_dir/unowned.txt" keep
)

# Restart loops fail health checks even when both samples report active.
(
    restart_marker="$TEST_ROOT/restart-sample"
    systemctl() {
        if [[ "$1" == show ]]; then
            if [[ -f "$restart_marker" ]]; then printf '1\n'; else touch "$restart_marker"; printf '0\n'; fi
        else return 0; fi
    }
    sleep() { return 0; }
    if check_service_health; then fail "health check accepted a restarted service"; fi
    systemctl() { if [[ "$1" == show ]]; then printf '0\n'; else return 0; fi; }
    check_service_health || fail "healthy service was rejected"
)

# ACME dispatch preserves ownership only when mode and identifier both match.
(
    STATE_FILE="$TEST_ROOT/dispatch-state.conf"
    HYSTERIA_BIN="$TEST_ROOT/dispatch-hysteria"
    : >"$STATE_FILE"
    PUBLIC_IP=203.0.113.10
    load_installer_state() { return 0; }
    load_resource_ownership() { return 0; }
    state_get() {
        case "$1" in
            cert_mode) printf '%s' "$previous_mode" ;;
            tls_sni) printf '%s' "$previous_identifier" ;;
            acme_cert_owned) printf '%s' "$previous_owned" ;;
            uninstall_pending) printf '0' ;;
            *) return 1 ;;
        esac
    }
    check_udp_port_available() { return 0; }
    cleanup_previous_acme_certificate() { return 0; }
    begin_transaction() { return 0; }
    install_core_and_unit() { return 0; }
    configure_quick_certificate() { certificate_call="quick $PUBLIC_IP"; }
    issue_acme_certificate() { certificate_call="$2 $1"; }
    save_installer_state() { return 0; }
    activate_server_config() { return 0; }
    generate_client_configs() { return 0; }
    install_management_command() { return 0; }
    secure_files() { return 0; }
    commit_transaction() { return 0; }
    cleanup_legacy_artifacts() { return 0; }
    cleanup_failed_acme_attempt() { return 0; }
    print_client_result() { return 0; }
    rollback_transaction() { fail "successful certificate dispatch rolled back"; }
    for strategy in quick ip-acme domain-acme; do
        previous_mode=ip-acme; identifier="$PUBLIC_IP"
        if [[ "$strategy" == domain-acme ]]; then previous_mode=domain-acme; identifier=example.com; fi
        for reuse in external owned changed; do
            previous_identifier="$identifier"; previous_owned=1; expected_owned=1
            case "$reuse" in
                external) previous_owned=0; expected_owned=0 ;;
                changed) previous_identifier=old.example.com; expected_owned=0 ;;
            esac
            TLS_SNI="$identifier"; ACME_CERT_OWNED=1; certificate_call=""
            perform_install "$strategy" || fail "certificate strategy $strategy failed"
            assert_eq "$certificate_call" "$strategy $identifier"
            assert_eq "$CERT_MODE" "$previous_mode"
            assert_eq "$ACME_CERT_OWNED" "$expected_owned"
        done
    done
)

# Retire the old writer before changing certificates, and restore it on later failure.
(
    CONFIG_DIR="$TEST_ROOT/certificate-switch/etc/hysteria"
    CONFIG_FILE="$CONFIG_DIR/config.yaml"; STATE_FILE="$CONFIG_DIR/installer-state.conf"
    CERT_FILE="$CONFIG_DIR/server.crt"; KEY_FILE="$CONFIG_DIR/server.key"; BACKUP_DIR="$CONFIG_DIR/backups"
    CLIENT_DIR="$TEST_ROOT/certificate-switch/client"
    SERVICE_FILE="$TEST_ROOT/certificate-switch/systemd/hysteria-server.service"
    SERVICE_TEMPLATE_FILE="$TEST_ROOT/certificate-switch/systemd/hysteria-server@.service"
    MANAGEMENT_BIN="$TEST_ROOT/certificate-switch/bin/hy2"; HYSTERIA_BIN="$TEST_ROOT/certificate-switch/bin/hysteria"
    ACME_HOME="$TEST_ROOT/certificate-switch/acme"
    PUBLIC_IP=203.0.113.10; SERVER_ADDRESS="$PUBLIC_IP"; SERVER_PORT=24443
    AUTH_PASSWORD=switch-auth; OBFS_PASSWORD=switch-obfs
    TLS_SNI="$PUBLIC_IP"; TLS_INSECURE=0; TLS_PIN_SHA256=""; CERT_MODE=ip-acme
    ACME_CHALLENGE_METHOD=standalone; ACME_CHALLENGE_PORT=80; ACME_WEBROOT=""
    ACME_OWNED=0; ACME_CERT_OWNED=0; HYSTERIA_USER_OWNED=0; HYSTERIA_CORE_OWNED=0; UNINSTALL_PENDING=0
    FAILED_ACME_IDENTIFIER=""; FAILED_ACME_CERT_OWNED=0
    export HY2_TEST_SWITCH_ORDER="$ACME_HOME/${PUBLIC_IP}_ecc/$PUBLIC_IP.conf"
    mkdir -p "$CONFIG_DIR" "$ACME_HOME/${PUBLIC_IP}_ecc" "$ACME_HOME/panel.example.com_ecc"
    printf "Le_Webroot='no'\nLe_RealKeyPath='%s'\nLe_RealFullChainPath='%s'\n" "$KEY_FILE" "$CERT_FILE" >"$HY2_TEST_SWITCH_ORDER"
    printf 'panel-order\n' >"$ACME_HOME/panel.example.com_ecc/cert"
    printf 'original-certificate\n' >"$CERT_FILE"
    printf 'original-key\n' >"$KEY_FILE"
    printf 'original-config\n' >"$CONFIG_FILE"
    save_installer_state
    cat >"$ACME_HOME/acme.sh" <<'EOF'
#!/bin/sh
test "$1" = --remove || exit 99
test "${HY2_TEST_REMOVE_FAIL:-0}" = 0 || exit 1
test -f "$HY2_TEST_SWITCH_ORDER" || exit 1
mv "$HY2_TEST_SWITCH_ORDER" "$HY2_TEST_SWITCH_ORDER.removed"
EOF
    chmod 700 "$ACME_HOME/acme.sh"
    check_udp_port_available() { return 0; }
    systemctl() { return 0; }
    install_core_and_unit() { return 0; }
    generate_self_signed_certificate() {
        [[ ! -f "$HY2_TEST_SWITCH_ORDER" ]] || fail "the old order was active during certificate replacement"
        printf 'new-certificate\n' >"$CERT_FILE"
        TLS_INSECURE=1; TLS_PIN_SHA256=new-pin
    }
    activation_fail=1
    activate_server_config() { printf 'new-config\n' >"$CONFIG_FILE"; return "$activation_fail"; }
    generate_client_configs() { return 0; }
    install_management_command() { return 0; }
    secure_files() { return 0; }
    cleanup_legacy_artifacts() { return 0; }
    print_client_result() { return 0; }

    (
        begin_transaction() { fail "an external writer reached the transaction"; }
        if perform_install selfsigned 2>/dev/null; then fail "external ACME writer was retained while switching certificates"; fi
    )
    assert_contains "$CERT_FILE" original-certificate
    ACME_CERT_OWNED=1
    save_installer_state
    export HY2_TEST_REMOVE_FAIL=1
    if perform_install selfsigned 2>/dev/null; then fail "failed order removal did not stop certificate switching"; fi
    assert_contains "$CERT_FILE" original-certificate
    [[ -f "$HY2_TEST_SWITCH_ORDER" ]] || fail "failed removal lost the old order"

    export HY2_TEST_REMOVE_FAIL=0
    load_installer_state
    if perform_install selfsigned 2>/dev/null; then fail "failed activation did not roll back certificate switching"; fi
    assert_contains "$CERT_FILE" original-certificate
    assert_contains "$CONFIG_FILE" original-config
    [[ -f "$HY2_TEST_SWITCH_ORDER" && ! -f "$HY2_TEST_SWITCH_ORDER.removed" ]] || fail "rollback did not reactivate the old order"
    assert_eq "$(state_get cert_mode)" ip-acme

    load_installer_state
    activation_fail=0
    perform_install selfsigned || fail "safe certificate switch failed"
    assert_eq "$(state_get cert_mode)" selfsigned
    [[ ! -f "$HY2_TEST_SWITCH_ORDER" && -f "$HY2_TEST_SWITCH_ORDER.removed" ]] || fail "successful switch left the old writer active"
    assert_contains "$ACME_HOME/panel.example.com_ecc/cert" panel-order
    # A crash before saving cleanup progress must still permit another removal attempt.
    remove_acme_order_if_owned "$PUBLIC_IP" 1 || fail "an already removed order blocked retry"
)

# A late uninstall failure retains state and permits retry without config.yaml.
(
    require_root() { return 0; }
    cleanup_legacy_artifacts() { return 0; }
    systemctl() { return 0; }
    PUBLIC_IP=203.0.113.10; SERVER_ADDRESS="$PUBLIC_IP"; SERVER_PORT=24443
    AUTH_PASSWORD=uninstall-auth; OBFS_PASSWORD=uninstall-obfs
    CERT_MODE=ip-acme; TLS_SNI="$PUBLIC_IP"; TLS_INSECURE=0; TLS_PIN_SHA256=""
    ACME_CHALLENGE_PORT=80; ACME_CHALLENGE_METHOD=standalone; ACME_WEBROOT=""; ACME_OWNED=0; ACME_CERT_OWNED=1
    HYSTERIA_CORE_OWNED=1; HYSTERIA_USER_OWNED=1; UNINSTALL_PENDING=0
    id() { [[ "$1" == hysteria && ! -e "$TEST_ROOT/user-removed" ]]; }
    userdel() { [[ "$*" == hysteria ]] && touch "$TEST_ROOT/user-removed"; }
    export HY2_TEST_UNINSTALL_ORDER="$ACME_HOME/${PUBLIC_IP}_ecc/$PUBLIC_IP.conf"
    mkdir -p "$ACME_HOME/${PUBLIC_IP}_ecc"
    printf "Le_Webroot='no'\n" >"$HY2_TEST_UNINSTALL_ORDER"
    cat >"$ACME_HOME/acme.sh" <<'EOF'
#!/bin/sh
test "$1" = --remove || exit 99
test -f "$HY2_TEST_UNINSTALL_ORDER" || exit 1
mv "$HY2_TEST_UNINSTALL_ORDER" "$HY2_TEST_UNINSTALL_ORDER.removed"
EOF
    chmod 700 "$ACME_HOME/acme.sh"
    save_installer_state
    rm() {
        if [[ "${2:-}" == "$MANAGEMENT_BIN" ]]; then return 1; fi
        command rm "$@"
    }
    if uninstall_hysteria <<<'UNINSTALL'; then fail "failed uninstall returned success"; fi
    [[ -f "$STATE_FILE" && -f "$MANAGEMENT_BIN" ]] || fail "retry state or management command was deleted"
    [[ ! -e "$CONFIG_FILE" ]] || fail "uninstall failure was not exercised after config removal"
    assert_eq "$(state_get uninstall_pending)" 1
    assert_eq "$(state_get acme_cert_owned)" 0
    if read_current_config 2>/dev/null; then fail "pending uninstall was treated as a usable install"; fi
    if quick_install 0 2>/dev/null; then fail "pending uninstall was overwritten by installation"; fi
    unset -f rm
    uninstall_hysteria <<<'UNINSTALL' || fail "partial uninstall could not be resumed"
    [[ ! -e "$STATE_FILE" && ! -e "$MANAGEMENT_BIN" ]] || fail "completed uninstall left retry files"
    [[ -f "$TEST_ROOT/user-removed" ]] || fail 'owned account not removed'
    assert_contains "$unmanaged_home/owner.txt" 'independent change'
)

# Installing an older local copy must not overwrite the management command.
mkdir -p "$CONFIG_DIR" "$(dirname "$MANAGEMENT_BIN")" "$(dirname "$HYSTERIA_BIN")"
printf 'readonly SCRIPT_VERSION="99.0.0"\n' >"$MANAGEMENT_BIN"
if install_management_command 2>/dev/null; then fail "management command downgrade was accepted"; fi
assert_contains "$MANAGEMENT_BIN" '99.0.0'
rm -f "$MANAGEMENT_BIN"

cat >"$HYSTERIA_BIN" <<'EOF'
#!/bin/sh
printf 'Hysteria 2 version v2.12.2\n'
EOF
chmod 700 "$HYSTERIA_BIN"
assert_eq "$(hysteria_core_version)" "2.12.2"

# --install is idempotent; only --reinstall may enter the installation path.
PREPARE_MARKER="$TEST_ROOT/prepare-called"
require_root() { return 0; }
install_management_command() { return 0; }
prepare_runtime() { : >"$PREPARE_MARKER"; return 1; }
mkdir -p "$CONFIG_DIR"
PUBLIC_IP=203.0.113.10; SERVER_ADDRESS="$PUBLIC_IP"; TLS_SNI="$PUBLIC_IP"; SERVER_PORT=31415
CURRENT_CERT_FILE="$CERT_FILE"; CURRENT_KEY_FILE="$KEY_FILE"
CERT_MODE=existing; TLS_INSECURE=0; TLS_PIN_SHA256=""; AUTH_PASSWORD='one=two'; OBFS_PASSWORD='three=four'
ACME_CERT_OWNED=0; UNINSTALL_PENDING=0; HY_CERT_SOURCE=""; HY_KEY_SOURCE=""
save_installer_state
render_server_config "$CONFIG_FILE"
quick_install 0 || fail "idempotent install returned failure"
(
    CONFIG_FILE="$CONFIG_DIR/missing.yaml"
    if quick_install 0 2>/dev/null; then fail "partial upgrade succeeded"; fi
    if main --reinstall --help 2>/dev/null; then fail "unexpected reinstall arguments accepted"; fi
)
[[ "$(state_get auth_password)" == 'one=two' ]] || fail "password changed on upgrade"
[[ ! -e "$PREPARE_MARKER" ]] || fail "idempotent install entered the installation path"
if quick_install 1; then fail "mock reinstall unexpectedly completed"; fi
[[ -e "$PREPARE_MARKER" ]] || fail "explicit reinstall did not enter the installation path"

# v2.4.6: reject octal-looking IPv4 octets, normalise Hy2 ports, accept only
# release versions, tolerate backup rotation failures and reject unknown
# options before asking for root.
for bad_ip in 01.2.3.4 010.1.1.1 1.02.3.4 1.2.3.256; do
    if valid_ipv4 "$bad_ip"; then fail "invalid IPv4 accepted: $bad_ip"; fi
    if valid_hostname "$bad_ip"; then fail "invalid IPv4 accepted as a hostname: $bad_ip"; fi
done
for good_ip in 0.0.0.0 10.0.0.1 255.255.255.255; do
    valid_ipv4 "$good_ip" || fail "valid IPv4 rejected: $good_ip"
done
(
    STATE_FILE="$TEST_ROOT/custom-state.conf"
    prepare_runtime() { PUBLIC_IP=203.0.113.10; }
    ensure_install_scope_safe() { :; }
    perform_install() { assert_eq "$SERVER_ADDRESS" 010.example.org; }
    if custom_install <<<$'node\n010.1.1.1\n443\nauth\nobfs\n1' >/dev/null 2>&1; then
        fail "custom install treated an ambiguous IP as a domain"
    fi
    custom_install <<<$'node\n010.example.org\n0443\nauth\nobfs\n1' >/dev/null || fail "numeric domain label rejected"
    assert_eq "$SERVER_PORT" 443
)
(
    SERVER_PORT=443
    prompt_port_settings <<<'0443' || fail "leading-zero port was rejected"
    assert_eq "$SERVER_PORT" 443
)
(
    HYSTERIA_BIN="$TEST_ROOT/release-core"
    cat >"$HYSTERIA_BIN" <<'EOF'
#!/bin/sh
printf 'Version:\t%s\nToolchain:\tgo1.25.4\nLibraries:\tquic-go=v0.54.1\n' "$HY2_TEST_VERSION"
EOF
    chmod 700 "$HYSTERIA_BIN"
    export HY2_TEST_VERSION
    for HY2_TEST_VERSION in app/v2.9.2-rc.1 v2.9.2-rc.2026.12.31 v2.9.2rc1 v2.10.1.0 Unknown $'v2.10.0\nVersion: v2.11.0'; do
        if hysteria_core_version >/dev/null; then fail "invalid core version accepted: $HY2_TEST_VERSION"; fi
    done
    HY2_TEST_VERSION=app/v2.10.0+build7
    assert_eq "$(hysteria_core_version)" "2.10.0"
    check_existing_core >/dev/null || fail "stable external core rejected"
    HY2_TEST_VERSION=v2.10.0-rc.1
    STATE_FILE="$TEST_ROOT/new-install.conf"
    check_udp_port_available() { :; }
    begin_transaction() { fail "unrecognized core reached the transaction"; }
    install_hysteria_core() { fail "overwrote an existing core"; }
    if perform_install selfsigned 2>"$TEST_ROOT/rejected-core"; then fail "prerelease core accepted"; fi
    assert_contains "$TEST_ROOT/rejected-core" "$HYSTERIA_BIN"
)
(
    CLIENT_DIR="$TEST_ROOT/missing-link"
    if print_client_result >"$TEST_ROOT/link.out" 2>"$TEST_ROOT/link.err"; then fail "missing link reported success"; fi
    [[ ! -s "$TEST_ROOT/link.out" ]] || fail "printed success without a share link"
    assert_contains "$TEST_ROOT/link.err" '重新生成客户端文件'
)
(
    CONFIG_DIR="$TEST_ROOT/act/etc"; CONFIG_FILE="$CONFIG_DIR/config.yaml"
    CERT_FILE="$TEST_ROOT/act/server.crt"; KEY_FILE="$TEST_ROOT/act/server.key"
    BACKUP_DIR="$TEST_ROOT/act/backups"; CLIENT_DIR="$TEST_ROOT/act/client"; SERVICE_NAME=act.service
    AUTH_PASSWORD=hy-auth; OBFS_PASSWORD=hy-obfs; OBFS_TYPE=salamander; SERVER_PORT=443; TLS_SNI=203.0.113.10
    mkdir -p "$CONFIG_DIR" "$BACKUP_DIR"
    chown() { :; }
    secure_files() { :; }
    systemctl() { return 0; }
    check_service_health() { return 0; }
    rotate_backups() { return 1; }
    activate_server_config || fail "backup rotation failure undid a healthy config"
    assert_contains "$CONFIG_FILE" 'listen: :443'
)
(
    require_root() { touch "$TEST_ROOT/root-called"; return 1; }
    if main --bogus >/dev/null 2>&1; then fail "unknown option was accepted"; fi
    [[ ! -e "$TEST_ROOT/root-called" ]] || fail "unknown option was checked after require_root"
)

printf 'All tests passed.\n'
