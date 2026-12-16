#!/usr/bin/env bash
# Hysteria 2 one-key installer for personal Linux VPS.

set -o pipefail
umask 077

readonly SCRIPT_VERSION="2.0.13"
readonly CORE_INSTALLER_URL="https://get.hy2.sh/"
readonly REPO_RAW_URL="https://raw.githubusercontent.com/LIU-31415/hysteria2-onekey/master/hysteria.sh"
readonly MIN_SAFE_CORE_VERSION="2.9.2"
readonly MIN_ACME_VERSION="3.1.4"

if [[ "${HY2_TEST_MODE:-0}" == "1" ]]; then
    CONFIG_DIR="${HY2_CONFIG_DIR:-${HY2_TEST_ROOT:-}/etc/hysteria}"
    CONFIG_FILE="${HY2_CONFIG_FILE:-${CONFIG_DIR}/config.yaml}"
    STATE_FILE="${HY2_STATE_FILE:-${CONFIG_DIR}/installer-state.conf}"
    CERT_FILE="${HY2_CERT_FILE:-${CONFIG_DIR}/server.crt}"
    KEY_FILE="${HY2_KEY_FILE:-${CONFIG_DIR}/server.key}"
    CLIENT_DIR="${HY2_CLIENT_DIR:-${HY2_TEST_ROOT:-}/root/hy}"
    BACKUP_DIR="${HY2_BACKUP_DIR:-${CONFIG_DIR}/backups}"
    HYSTERIA_BIN="${HY2_BIN:-${HY2_TEST_ROOT:-}/usr/local/bin/hysteria}"
    MANAGEMENT_BIN="${HY2_MANAGEMENT_BIN:-${HY2_TEST_ROOT:-}/usr/bin/hy2}"
    SERVICE_NAME="${HY2_SERVICE_NAME:-hysteria-server.service}"
    SERVICE_FILE="${HY2_SERVICE_FILE:-${HY2_TEST_ROOT:-}/etc/systemd/system/hysteria-server.service}"
    SERVICE_TEMPLATE_FILE="${HY2_SERVICE_TEMPLATE_FILE:-${HY2_TEST_ROOT:-}/etc/systemd/system/hysteria-server@.service}"
    ACME_HOME="${HY2_ACME_HOME:-${HY2_TEST_ROOT:-}/root/.acme.sh}"
    HYSTERIA_HOME_DIR="${HY2_HYSTERIA_HOME_DIR:-${HY2_TEST_ROOT:-}/var/lib/hysteria}"
else
    CONFIG_DIR="/etc/hysteria"; CONFIG_FILE="/etc/hysteria/config.yaml"
    STATE_FILE="/etc/hysteria/installer-state.conf"
    CERT_FILE="/etc/hysteria/server.crt"; KEY_FILE="/etc/hysteria/server.key"
    CLIENT_DIR="/root/hy"; BACKUP_DIR="/etc/hysteria/backups"
    HYSTERIA_BIN="/usr/local/bin/hysteria"; MANAGEMENT_BIN="/usr/bin/hy2"
    SERVICE_NAME="hysteria-server.service"; SERVICE_FILE="/etc/systemd/system/hysteria-server.service"
    SERVICE_TEMPLATE_FILE="/etc/systemd/system/hysteria-server@.service"
    ACME_HOME="/root/.acme.sh"; HYSTERIA_HOME_DIR="/var/lib/hysteria"
fi
CURRENT_CERT_FILE="$CERT_FILE"
CURRENT_KEY_FILE="$KEY_FILE"

PUBLIC_IP=""
SERVER_ADDRESS=""
NODE_NAME="hy2"
SERVER_PORT="443"
AUTH_PASSWORD=""
OBFS_PASSWORD=""
CERT_MODE="ip-acme"
TLS_SNI=""
TLS_INSECURE="0"
TLS_PIN_SHA256=""
ACME_CHALLENGE_PORT=""
ACME_CHALLENGE_METHOD=""
ACME_WEBROOT=""
ACME_OWNED="0"
ACME_CERT_OWNED="0"
HYSTERIA_USER_OWNED="0"
HYSTERIA_CORE_OWNED="0"
UNINSTALL_PENDING="0"
FAILED_ACME_IDENTIFIER=""
FAILED_ACME_CERT_OWNED="0"
TRANSACTION_DIR=""
TRANSACTION_ACTIVE="0"
TRANSACTION_SNAPSHOTTING="0"
TRANSACTION_ACME_CLIENT_CREATED="0"
TEMP_FILES=()
TEMP_DIRS=()

if [[ -t 1 ]]; then
    C_RED='\033[31m'; C_GREEN='\033[32m'; C_YELLOW='\033[33m'; C_BLUE='\033[36m'; C_RESET='\033[0m'
else
    C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''; C_RESET=''
fi

info() { printf '%b[信息]%b %s\n' "$C_BLUE" "$C_RESET" "$*"; }
success() { printf '%b[完成]%b %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%b[注意]%b %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
error() { printf '%b[错误]%b %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
die() { error "$*"; return 1; }
has_cmd() { command -v "$1" >/dev/null 2>&1; }

hysteria_core_version() {
    local output
    output="$("$HYSTERIA_BIN" version 2>/dev/null)" || return 1
    if [[ "$output" =~ v?([0-9]+\.[0-9]+\.[0-9]+) ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    else
        return 1
    fi
}

version_at_least() {
    local current="$1" minimum="$2"
    [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$minimum" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    [[ "$(printf '%s\n%s\n' "$minimum" "$current" | sort -V | head -n 1)" == "$minimum" ]]
}

is_root() { [[ "${EUID:-$(id -u)}" -eq 0 ]]; }
has_valid_installer_state() {
    local version
    version="$(state_get version 2>/dev/null)" || return 1
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}
test_paths_are_safe() {
    local root="${HY2_TEST_ROOT:-}" path resolved
    [[ "$root" == /tmp/hy2-tests.* && -d "$root" && ! -L "$root" ]] || return 1
    [[ "$(readlink -m -- "$root")" == "$root" ]] || return 1
    for path in "$CONFIG_DIR" "$CONFIG_FILE" "$STATE_FILE" "$CERT_FILE" "$KEY_FILE" \
        "$CLIENT_DIR" "$BACKUP_DIR" "$HYSTERIA_BIN" "$MANAGEMENT_BIN" "$SERVICE_FILE" \
        "$SERVICE_TEMPLATE_FILE" "$ACME_HOME" "$HYSTERIA_HOME_DIR"; do
        resolved="$(readlink -m -- "$path")" || return 1
        [[ "$resolved" == "$root"/* && "$resolved" == "$path" && ! -L "$path" ]] || return 1
    done
}
managed_paths_are_safe() {
    local path resolved
    if [[ "${HY2_TEST_MODE:-0}" == "1" ]]; then test_paths_are_safe || return 1; fi
    for path in "$CONFIG_DIR" "$CLIENT_DIR" "$BACKUP_DIR"; do
        [[ ! -L "$path" ]] || return 1
        resolved="$(readlink -m -- "$path" 2>/dev/null)" || return 1
        [[ "$resolved" == "$path" ]] || return 1
    done
    for path in "$CONFIG_FILE" "$STATE_FILE" "$CERT_FILE" "$KEY_FILE" \
        "$CLIENT_DIR/url.txt" "$CLIENT_DIR/hy-client.yaml" "$CLIENT_DIR/hy-client-tun.yaml"; do
        [[ ! -L "$path" ]] || return 1
    done
}
is_safe_tree_path() {
    local target="$1" resolved
    case "$target" in
        "$CONFIG_DIR"|"$CLIENT_DIR"|"$BACKUP_DIR"|"$ACME_HOME"|"$HYSTERIA_HOME_DIR"|/tmp/hy2-transaction.*|/tmp/hy2-certcheck.*) ;;
        "$ACME_HOME"/*_ecc)
            local identifier="${target#"$ACME_HOME"/}"
            [[ "$(acme_order_path "${identifier%_ecc}")" == "$target" ]] || return 1
            ;;
        *) return 1 ;;
    esac
    if [[ "${HY2_TEST_MODE:-0}" == "1" ]]; then
        case "$target" in
            /tmp/hy2-transaction.*|/tmp/hy2-certcheck.*) ;;
            *) test_paths_are_safe || return 1 ;;
        esac
    fi
    resolved="$(readlink -m -- "$target" 2>/dev/null)" || return 1
    [[ "$resolved" == "$target" && ! -L "$target" ]] || return 1
    [[ -n "$resolved" && ${#resolved} -ge 6 ]] || return 1
    case "$resolved" in /|/root|/etc|/usr|/var|/tmp) return 1 ;; esac
}
safe_remove_tree() {
    is_safe_tree_path "$1" || { error "拒绝删除不安全路径：$1"; return 1; }
    rm -rf -- "$1"
}

trim() {
    local value="$*"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

random_secret() {
    local length="${1:-24}"
    local value
    if has_cmd openssl; then
        value="$(openssl rand -hex $(((length + 1) / 2)))" || return 1
    else
        value="$(od -An -N "$length" -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')" || return 1
    fi
    printf '%s' "${value:0:length}"
}

valid_ipv4() {
    local ip="$1" part
    local -a parts=()
    local IFS='.'
    [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    read -r -a parts <<<"$ip"
    [[ ${#parts[@]} -eq 4 ]] || return 1
    for part in "${parts[@]}"; do
        [[ "$part" =~ ^[0-9]{1,3}$ ]] || return 1
        ((10#$part <= 255)) || return 1
    done
}

valid_ipv6() {
    local ip="$1" left right group ipv4_tail
    local -a left_groups=() right_groups=() groups=()
    [[ "$ip" == *:* && "$ip" =~ ^[0-9A-Fa-f:.]+$ ]] || return 1

    if [[ "$ip" == *.* ]]; then
        ipv4_tail="${ip##*:}"
        valid_ipv4 "$ipv4_tail" || return 1
        ip="${ip%:*}:0:0"
    fi

    [[ "$ip" != *:::* ]] || return 1
    if [[ "$ip" == *::* ]]; then
        left="${ip%%::*}"
        right="${ip#*::}"
        [[ "$right" != *::* ]] || return 1
        [[ -z "$left" ]] || IFS=: read -r -a left_groups <<<"$left"
        [[ -z "$right" ]] || IFS=: read -r -a right_groups <<<"$right"
        ((${#left_groups[@]} + ${#right_groups[@]} < 8)) || return 1
        groups=("${left_groups[@]}" "${right_groups[@]}")
    else
        [[ "$ip" != :* && "$ip" != *: ]] || return 1
        IFS=: read -r -a groups <<<"$ip"
        ((${#groups[@]} == 8)) || return 1
    fi
    for group in "${groups[@]}"; do
        [[ "$group" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
    done
}

valid_ip() { valid_ipv4 "$1" || valid_ipv6 "$1"; }
valid_hostname() {
    local name="$1"
    [[ ${#name} -le 253 && "$name" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]
}
valid_port() { [[ "$1" =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }
valid_secret() {
    [[ -n "$1" && ${#1} -le 256 ]] || return 1
    ! printf '%s' "$1" | LC_ALL=C grep -q '[[:cntrl:]]'
}

yaml_quote() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    value="${value//$'\n'/\\n}"
    printf '"%s"' "$value"
}

yaml_unquote() {
    local value out="" char next i
    value="$(trim "$1")"
    if [[ ${#value} -ge 2 && "${value:0:1}" == '"' && "${value: -1}" == '"' ]]; then
        value="${value:1:${#value}-2}"
        for ((i=0; i<${#value}; i++)); do
            char="${value:i:1}"
            if [[ "$char" == '\' && $((i + 1)) -lt ${#value} ]]; then
                next="${value:i+1:1}"
                case "$next" in
                    n) out+=$'\n' ;;
                    '"') out+='"' ;;
                    '\') out+='\' ;;
                    *) out+="\\${next}" ;;
                esac
                i=$((i + 1))
            else
                out+="$char"
            fi
        done
        printf '%s' "$out"
    elif [[ ${#value} -ge 2 && "${value:0:1}" == "'" && "${value: -1}" == "'" ]]; then
        value="${value:1:${#value}-2}"
        printf '%s' "${value//\'\'/\'}"
    else
        printf '%s' "$value"
    fi
}

uri_encode() {
    local input="$1" out="" byte char hex
    local -a bytes=()
    hex="$(printf '%s' "$input" | od -An -v -tx1)" || return 1
    while read -r -a bytes; do
        for byte in "${bytes[@]}"; do
            case "$byte" in
                2d|2e|3[0-9]|4[1-9a-f]|5[0-9a]|5f|6[1-9a-f]|7[0-9a]|7e)
                    printf -v char '%b' "\\x${byte}"
                    out+="$char"
                    ;;
                *) out+="%${byte^^}" ;;
            esac
        done
    done <<<"$hex"
    [[ -z "$input" || -n "$out" ]] || return 1
    printf '%s' "$out"
}

host_for_uri() {
    if valid_ipv6 "$1"; then printf '[%s]' "$1"; else printf '%s' "$1"; fi
}

state_get_from() {
    local file="$1" key="$2"
    [[ -f "$file" ]] || return 1
    awk -F= -v key="$key" '$1 == key {sub(/^[^=]*=/, ""); print; found=1; exit} END {if (!found) exit 1}' "$file"
}
state_get() { state_get_from "$STATE_FILE" "$1"; }
atomic_install_file() {
    local source="$1" target="$2" mode="${3:-600}" owner="${4:-root}" group="${5:-root}" temp
    mkdir -p "$(dirname "$target")" || return 1
    temp="${target}.new.$$"
    install -m "$mode" -o "$owner" -g "$group" "$source" "$temp" || { rm -f "$temp"; return 1; }
    mv -f "$temp" "$target" || { rm -f "$temp"; return 1; }
}

require_root() {
    is_root || die "请使用 root 运行：sudo bash hysteria.sh"
}

acquire_operation_lock() {
    local lock_file="/run/hy2-installer.lock"
    if [[ "${HY2_TEST_MODE:-0}" == 1 ]]; then lock_file="$HY2_TEST_ROOT/hy2-installer.lock"; fi
    has_cmd flock || { error "缺少系统命令 flock，请安装 util-linux 后重试。"; return 1; }
    [[ ! -L "$lock_file" ]] || return 1
    exec 9>"$lock_file" || return 1
    if ! flock -n 9; then
        exec 9>&-
        error "另一个 hy2 正在运行，请退出该操作后重试。"
        return 1
    fi
}

detect_os() {
    [[ -r /etc/os-release ]] || { die "无法识别系统，仅支持使用 systemd 的主流 Linux 发行版。"; return 1; }
    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID:-}" in
        debian|ubuntu|kali|linuxmint) PACKAGE_FAMILY="apt" ;;
        centos|rhel|almalinux|rocky|fedora|ol) PACKAGE_FAMILY="rpm" ;;
        *)
            case "${ID_LIKE:-}" in
                *debian*) PACKAGE_FAMILY="apt" ;;
                *rhel*|*fedora*) PACKAGE_FAMILY="rpm" ;;
                *) die "暂不支持此系统：${PRETTY_NAME:-unknown}"; return 1 ;;
            esac
            ;;
    esac
    has_cmd systemctl || die "此脚本需要 systemd。"
}

install_dependencies() {
    local missing=() cmd
    for cmd in curl openssl awk sed grep ss socat od tr head sort readlink; do
        has_cmd "$cmd" || missing+=("$cmd")
    done
    ((${#missing[@]} == 0)) && return 0
    info "安装基础依赖：${missing[*]}"
    if [[ "$PACKAGE_FAMILY" == "apt" ]]; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -y || return 1
        apt-get install -y curl ca-certificates openssl iproute2 gawk sed grep socat coreutils || return 1
    else
        local manager="dnf"; has_cmd dnf || manager="yum"
        "$manager" install -y curl ca-certificates openssl iproute gawk sed grep socat coreutils || return 1
    fi
}

check_crypto_capabilities() {
    local req_help x509_help
    req_help="$(openssl req -help 2>&1)" || true
    x509_help="$(openssl x509 -help 2>&1)" || true
    if [[ "$req_help" != *"-addext"* || "$x509_help" != *"-checkip"* ]]; then
        error "OpenSSL 版本过旧；请使用带 OpenSSL 1.1.1+ 的受支持系统。"
        return 1
    fi
}

fetch_public_ip() {
    local candidate family url
    for family in 4 6; do
        for url in https://api64.ipify.org https://ifconfig.co/ip https://icanhazip.com; do
            candidate="$(curl --noproxy '*' -"$family"fsS --connect-timeout 4 --max-time 8 "$url" 2>/dev/null | tr -d '[:space:]')" || true
            if valid_ip "$candidate"; then
                PUBLIC_IP="$candidate"
                return 0
            fi
        done
    done
    return 1
}

ensure_hysteria_user() {
    if ! id hysteria >/dev/null 2>&1; then
        useradd --system --no-create-home --shell /usr/sbin/nologin hysteria || return 1
    fi
}

download_checked_script() {
    local url="$1" output="$2"
    curl -fL --proto '=https' --proto-redir '=https' --retry 3 --connect-timeout 10 --max-time 120 "$url" -o "$output" || return 1
    [[ "$(head -n 1 "$output")" == '#!'* ]] || { error "下载内容不是脚本：$url"; return 1; }
    bash -n "$output" || { error "下载脚本语法检查失败：$url"; return 1; }
    chmod 700 "$output"
}

install_hysteria_core() {
    local installer installed_version
    installer="$(mktemp /tmp/hy2-core-installer.XXXXXX)" || return 1
    TEMP_FILES+=("$installer")
    if ! download_checked_script "$CORE_INSTALLER_URL" "$installer"; then
        rm -f "$installer"
        return 1
    fi
    info "安装 Hysteria 2 官方内核"
    bash "$installer" || { rm -f "$installer"; return 1; }
    rm -f "$installer"
    [[ -x "$HYSTERIA_BIN" ]] || { die "官方安装完成，但未找到内核：$HYSTERIA_BIN"; return 1; }
    installed_version="$(hysteria_core_version)" || { die "无法识别新安装的 Hysteria 内核版本。"; return 1; }
    version_at_least "$installed_version" "$MIN_SAFE_CORE_VERSION" || die "新安装的 Hysteria 内核低于安全下限 v${MIN_SAFE_CORE_VERSION}。"
}

ensure_service_unit() {
    ensure_hysteria_user || return 1
    mkdir -p "$CONFIG_DIR" || return 1
    cat >"${SERVICE_FILE}.new" <<EOF || return 1
[Unit]
Description=Hysteria 2 Server
Documentation=https://v2.hysteria.network/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=hysteria
Group=hysteria
ExecStart=${HYSTERIA_BIN} server -c ${CONFIG_FILE}
WorkingDirectory=${CONFIG_DIR}
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadOnlyPaths=${CONFIG_DIR}

[Install]
WantedBy=multi-user.target
EOF
    [[ -s "${SERVICE_FILE}.new" ]] || return 1
    chmod 644 "${SERVICE_FILE}.new" || return 1
    mv -f "${SERVICE_FILE}.new" "$SERVICE_FILE" || return 1
    if has_cmd restorecon; then restorecon -F "$SERVICE_FILE" >/dev/null 2>&1 || true; fi
    systemctl daemon-reload || return 1
    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
}

secure_files() {
    mkdir -p "$CONFIG_DIR" "$CLIENT_DIR" "$BACKUP_DIR" || return 1
    chown root:hysteria "$CONFIG_DIR" "$BACKUP_DIR" || return 1
    chown root:root "$CLIENT_DIR" || return 1
    chmod 750 "$CONFIG_DIR" "$BACKUP_DIR" || return 1
    chmod 700 "$CLIENT_DIR" || return 1
    if [[ -f "$CONFIG_FILE" ]]; then chown root:hysteria "$CONFIG_FILE" && chmod 640 "$CONFIG_FILE" || return 1; fi
    if [[ -f "$CERT_FILE" ]]; then chown root:hysteria "$CERT_FILE" && chmod 640 "$CERT_FILE" || return 1; fi
    if [[ -f "$KEY_FILE" ]]; then chown root:hysteria "$KEY_FILE" && chmod 640 "$KEY_FILE" || return 1; fi
    if [[ -f "$STATE_FILE" ]]; then chmod 600 "$STATE_FILE" || return 1; fi
    find "$CLIENT_DIR" -maxdepth 1 -type f -exec chown root:root {} + -exec chmod 600 {} + || return 1
    if has_cmd restorecon; then restorecon -RF "$CONFIG_DIR" >/dev/null 2>&1 || true; fi
    return 0
}

remove_legacy_crontab_entry() {
    local crontab_file="/etc/crontab" temp exact mode owner group status=0
    if [[ "${HY2_TEST_MODE:-0}" == "1" ]]; then crontab_file="$HY2_TEST_ROOT/etc/crontab"; fi
    [[ -f "$crontab_file" ]] || return 0
    exact="0 0 * * * root bash /root/.acme.sh/acme.sh --cron -f >/dev/null 2>&1"
    grep -Fqx "$exact" "$crontab_file" || return 0
    temp="$(mktemp /tmp/hy2-crontab.XXXXXX)" || return 1
    TEMP_FILES+=("$temp")
    grep -Fvx "$exact" "$crontab_file" >"$temp" || status=$?
    ((status <= 1)) || { rm -f "$temp"; error "读取系统 crontab 失败，已保留原文件。"; return 1; }
    mode="$(stat -c %a "$crontab_file")" || { rm -f "$temp"; return 1; }
    owner="$(stat -c %u "$crontab_file")" || { rm -f "$temp"; return 1; }
    group="$(stat -c %g "$crontab_file")" || { rm -f "$temp"; return 1; }
    atomic_install_file "$temp" "$crontab_file" "$mode" "$owner" "$group" || { rm -f "$temp"; return 1; }
    rm -f "$temp"
    if has_cmd restorecon; then restorecon -F "$crontab_file" >/dev/null 2>&1 || true; fi
}

cleanup_legacy_artifacts() {
    local prefix=""
    if [[ "${HY2_TEST_MODE:-0}" == "1" ]]; then prefix="$HY2_TEST_ROOT"; fi
    remove_legacy_crontab_entry || return 1
    rm -f "$prefix/usr/local/bin/hy2-fix-cert-perms" \
        "$prefix/etc/letsencrypt/renewal-hooks/deploy/hy2-fix-cert-perms"
}

snapshot_path() {
    local label="$1" path="$2"
    if [[ -e "$path" || -L "$path" ]]; then
        cp -a -- "$path" "$TRANSACTION_DIR/$label" || return 1
        printf '%s=1\n' "$label" >>"$TRANSACTION_DIR/manifest" || return 1
    else
        printf '%s=0\n' "$label" >>"$TRANSACTION_DIR/manifest" || return 1
    fi
}

abort_transaction_snapshot() {
    if [[ "$TRANSACTION_DIR" == /tmp/hy2-transaction.* ]]; then safe_remove_tree "$TRANSACTION_DIR" || true; fi
    TRANSACTION_DIR=""; TRANSACTION_ACTIVE="0"; TRANSACTION_SNAPSHOTTING="0"
}

begin_transaction() {
    local identifier="${1:-}" previous_identifier="${2:-}" order_path="" previous_order_path=""
    [[ "$TRANSACTION_ACTIVE" == "0" ]] || return 1
    managed_paths_are_safe || return 1
    # A retained failed-rollback snapshot must not be overwritten by a new operation.
    [[ -z "$TRANSACTION_DIR" ]] || { error "请先处理保留的快照：$TRANSACTION_DIR"; return 1; }
    TRANSACTION_ACME_CLIENT_CREATED="0"
    TRANSACTION_SNAPSHOTTING="1"
    TRANSACTION_DIR="$(mktemp -d /tmp/hy2-transaction.XXXXXX)" || { TRANSACTION_SNAPSHOTTING="0"; return 1; }
    : >"$TRANSACTION_DIR/manifest" || { abort_transaction_snapshot; return 1; }
    snapshot_path config_dir "$CONFIG_DIR" || { abort_transaction_snapshot; return 1; }
    snapshot_path client_dir "$CLIENT_DIR" || { abort_transaction_snapshot; return 1; }
    snapshot_path service_file "$SERVICE_FILE" || { abort_transaction_snapshot; return 1; }
    snapshot_path service_template_file "$SERVICE_TEMPLATE_FILE" || { abort_transaction_snapshot; return 1; }
    snapshot_path management_bin "$MANAGEMENT_BIN" || { abort_transaction_snapshot; return 1; }
    snapshot_path hysteria_bin "$HYSTERIA_BIN" || { abort_transaction_snapshot; return 1; }
    if [[ -n "$identifier" ]]; then
        order_path="$(acme_order_path "$identifier")" || { abort_transaction_snapshot; return 1; }
        snapshot_path acme_order "$order_path" || { abort_transaction_snapshot; return 1; }
    else
        printf 'acme_order=0\n' >>"$TRANSACTION_DIR/manifest" || { abort_transaction_snapshot; return 1; }
    fi
    printf 'acme_order_path=%s\n' "$order_path" >>"$TRANSACTION_DIR/manifest" || { abort_transaction_snapshot; return 1; }
    if [[ -n "$previous_identifier" && "$previous_identifier" != "$identifier" ]]; then
        previous_order_path="$(acme_order_path "$previous_identifier")" || { abort_transaction_snapshot; return 1; }
        snapshot_path previous_acme_order "$previous_order_path" || { abort_transaction_snapshot; return 1; }
    else
        printf 'previous_acme_order=0\n' >>"$TRANSACTION_DIR/manifest" || { abort_transaction_snapshot; return 1; }
    fi
    printf 'previous_acme_order_path=%s\n' "$previous_order_path" >>"$TRANSACTION_DIR/manifest" || { abort_transaction_snapshot; return 1; }
    snapshot_path hysteria_home_dir "$HYSTERIA_HOME_DIR" || { abort_transaction_snapshot; return 1; }
    local user=0 active=0 enabled=0
    id hysteria >/dev/null 2>&1 && user=1
    systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && active=1
    systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null && enabled=1
    printf 'hysteria_user=%s\nservice_active=%s\nservice_enabled=%s\n' "$user" "$active" "$enabled" \
        >>"$TRANSACTION_DIR/manifest" || { abort_transaction_snapshot; return 1; }
    TRANSACTION_ACTIVE="1"
    TRANSACTION_SNAPSHOTTING="0"
}

snapshot_record_is_valid() {
    local label="$1" existed
    existed="$(state_get_from "$TRANSACTION_DIR/manifest" "$label")" || return 1
    case "$existed" in
        1) [[ -e "$TRANSACTION_DIR/$label" || -L "$TRANSACTION_DIR/$label" ]] ;;
        0) [[ ! -e "$TRANSACTION_DIR/$label" && ! -L "$TRANSACTION_DIR/$label" ]] ;;
        *) return 1 ;;
    esac
}

transaction_snapshot_is_valid() {
    local label value order_path identifier
    for label in config_dir client_dir service_file service_template_file management_bin hysteria_bin acme_order previous_acme_order hysteria_home_dir; do
        snapshot_record_is_valid "$label" || return 1
    done
    for label in hysteria_user service_active service_enabled; do
        value="$(state_get_from "$TRANSACTION_DIR/manifest" "$label")" || return 1
        [[ "$value" == 0 || "$value" == 1 ]] || return 1
    done
    for label in acme_order previous_acme_order; do
        order_path="$(state_get_from "$TRANSACTION_DIR/manifest" "${label}_path")" || return 1
        if [[ -n "$order_path" ]]; then
            identifier="${order_path#"$ACME_HOME"/}"
            [[ "$(acme_order_path "${identifier%_ecc}")" == "$order_path" ]] || return 1
        else
            [[ "$(state_get_from "$TRANSACTION_DIR/manifest" "$label")" == 0 ]] || return 1
        fi
    done
}

restore_snapshot_path() {
    local label="$1" path="$2" existed staged="${2}.restore.$$" old="${2}.previous.$$"
    snapshot_record_is_valid "$label" || { error "快照记录不完整，已保留现有路径：$path"; return 1; }
    existed="$(state_get_from "$TRANSACTION_DIR/manifest" "$label")" || return 1
    if [[ "$existed" == "1" ]]; then
        [[ ! -e "$staged" && ! -L "$staged" && ! -e "$old" && ! -L "$old" ]] || return 1
        mkdir -p "$(dirname "$path")" || return 1
        if ! cp -a -- "$TRANSACTION_DIR/$label" "$staged"; then
            rm -rf -- "$staged"
            return 1
        fi
        if [[ -e "$path" || -L "$path" ]]; then
            mv -T -- "$path" "$old" || { rm -rf -- "$staged"; return 1; }
        fi
        if ! mv -T -- "$staged" "$path"; then
            if [[ -e "$old" || -L "$old" ]]; then
                mv -T -- "$old" "$path" || error "旧文件保留在：$old"
            fi
            rm -rf -- "$staged"
            return 1
        fi
        # Only these two exact sibling paths were created by this restore.
        rm -rf -- "$old" || return 1
    elif [[ -d "$path" && ! -L "$path" ]]; then
        safe_remove_tree "$path" || return 1
    else
        rm -f -- "$path" || return 1
    fi
}

rollback_transaction() {
    local rollback_failed=0 snapshot_dir="$TRANSACTION_DIR" order_path label
    [[ "$TRANSACTION_ACTIVE" == "1" ]] || return 0
    if ! transaction_snapshot_is_valid; then
        TRANSACTION_ACTIVE="0"
        error "快照不完整，已停止自动回滚并保留现有文件。请检查：$snapshot_dir"
        return 1
    fi
    warn "操作失败，正在恢复修改前状态。"
    systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
    restore_snapshot_path config_dir "$CONFIG_DIR" || rollback_failed=1
    restore_snapshot_path client_dir "$CLIENT_DIR" || rollback_failed=1
    restore_snapshot_path service_file "$SERVICE_FILE" || rollback_failed=1
    restore_snapshot_path service_template_file "$SERVICE_TEMPLATE_FILE" || rollback_failed=1
    restore_snapshot_path management_bin "$MANAGEMENT_BIN" || rollback_failed=1
    restore_snapshot_path hysteria_bin "$HYSTERIA_BIN" || rollback_failed=1
    # Shared ACME accounts and other certificate orders may have changed independently.
    for label in acme_order previous_acme_order; do
        order_path="$(state_get_from "$TRANSACTION_DIR/manifest" "${label}_path")"
        if [[ -n "$order_path" ]]; then
            restore_snapshot_path "$label" "$order_path" || rollback_failed=1
        fi
    done
    if [[ "$TRANSACTION_ACME_CLIENT_CREATED" == 1 ]]; then
        cleanup_owned_acme_client || rollback_failed=1
    fi
    restore_snapshot_path hysteria_home_dir "$HYSTERIA_HOME_DIR" || rollback_failed=1
    if [[ "$(state_get_from "$TRANSACTION_DIR/manifest" hysteria_user 2>/dev/null || printf '0')" == "0" ]] && id hysteria >/dev/null 2>&1; then
        userdel hysteria >/dev/null 2>&1 || rollback_failed=1
    fi
    systemctl daemon-reload >/dev/null 2>&1 || rollback_failed=1
    if [[ -f "$SERVICE_FILE" ]]; then
        if [[ "$(state_get_from "$TRANSACTION_DIR/manifest" service_enabled 2>/dev/null || printf '0')" == "1" ]]; then
            systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || rollback_failed=1
        else
            systemctl disable "$SERVICE_NAME" >/dev/null 2>&1 || rollback_failed=1
        fi
        if [[ "$(state_get_from "$TRANSACTION_DIR/manifest" service_active 2>/dev/null || printf '0')" == "1" ]]; then
            systemctl start "$SERVICE_NAME" >/dev/null 2>&1 || rollback_failed=1
        else
            systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || rollback_failed=1
        fi
    fi
    TRANSACTION_ACTIVE="0"
    if ((rollback_failed != 0)); then
        error "回滚未完整完成；恢复快照已保留：$snapshot_dir"
        return 1
    fi
    if [[ "$snapshot_dir" == /tmp/hy2-transaction.* ]]; then
        safe_remove_tree "$snapshot_dir" || { error "回滚已完成，但无法删除快照：$snapshot_dir"; return 1; }
    fi
    TRANSACTION_DIR=""
}

commit_transaction() {
    local snapshot_dir="$TRANSACTION_DIR"
    [[ "$TRANSACTION_ACTIVE" == "1" ]] || return 0
    TRANSACTION_ACTIVE="0"
    if [[ "$snapshot_dir" == /tmp/hy2-transaction.* ]] && ! safe_remove_tree "$snapshot_dir"; then
        error "操作已完成，但无法删除包含旧配置的快照：$snapshot_dir"
        return 1
    fi
    TRANSACTION_DIR=""
}

cleanup_temp_files() {
    local path
    for path in "${TEMP_FILES[@]}"; do rm -f -- "$path" || true; done
    for path in "${TEMP_DIRS[@]}"; do safe_remove_tree "$path" || true; done
}

on_signal() {
    trap '' INT TERM
    printf '\n' >&2
    if [[ "$TRANSACTION_ACTIVE" == "1" ]]; then
        rollback_transaction
    elif [[ "$TRANSACTION_SNAPSHOTTING" == "1" ]]; then
        abort_transaction_snapshot
    fi
    cleanup_temp_files
    error "操作已中止。"
    exit 130
}
trap on_signal INT TERM

tcp_port_in_use() {
    local port="$1"
    ss -H -ltn "sport = :$port" 2>/dev/null | grep -q .
}

check_udp_port_available() {
    local listeners listener pids main_pid="" owned=0
    listeners="$(ss -H -lunp "sport = :$SERVER_PORT" 2>/dev/null)" || {
        error "无法检查 UDP $SERVER_PORT 的占用情况，已停止修改。"; return 1
    }
    [[ -n "$listeners" ]] || return 0
    if has_valid_installer_state; then
        main_pid="$(systemctl show "$SERVICE_NAME" -p MainPID --value 2>/dev/null)" || main_pid=""
    fi
    if [[ "$main_pid" =~ ^[1-9][0-9]*$ ]]; then
        owned=1
        while IFS= read -r listener; do
            pids="$(grep -oE 'pid=[0-9]+' <<<"$listener" | sort -u)" || pids=""
            if [[ "$pids" != "pid=$main_pid" ]]; then owned=0; break; fi
        done <<<"$listeners"
    fi
    [[ "$owned" == 1 ]] && return 0
    error "UDP $SERVER_PORT 已被其他进程占用，请在自定义安装中选择空闲端口。"
    return 1
}

select_acme_challenge_port() {
    ACME_WEBROOT=""
    if ! tcp_port_in_use 443; then
        ACME_CHALLENGE_PORT="443"
        ACME_CHALLENGE_METHOD="alpn"
    elif ! tcp_port_in_use 80; then
        ACME_CHALLENGE_PORT="80"
        ACME_CHALLENGE_METHOD="standalone"
    else
        error "TCP 443 和 TCP 80 都被占用，无法自动完成 ACME 验证。"
        return 1
    fi
}

acme_order_path() {
    local identifier="$1" path="$ACME_HOME/${1}_ecc"
    valid_ip "$identifier" || valid_hostname "$identifier" || return 1
    [[ ! -L "$path" && "$(readlink -m -- "$path")" == "$path" ]] || return 1
    printf '%s' "$path"
}

acme_config_value() {
    local identifier="$1" key="$2" path value
    path="$(acme_order_path "$identifier")" || return 1
    value="$(state_get_from "$path/$identifier.conf" "$key")" || return 1
    # Read acme.sh's quoted values as data; never source a certificate config.
    [[ "$value" == \'*\' && ${#value} -ge 2 ]] || return 1
    printf '%s' "${value:1:${#value}-2}"
}

read_acme_challenge() {
    local value
    value="$(acme_config_value "$1" Le_Webroot)" || { error "无法读取当前证书的 ACME 验证方式，已保留原配置。"; return 1; }
    ACME_WEBROOT=""
    case "$value" in
        alpn) ACME_CHALLENGE_METHOD=alpn; ACME_CHALLENGE_PORT=443 ;;
        no) ACME_CHALLENGE_METHOD=standalone; ACME_CHALLENGE_PORT=80 ;;
        /*)
            [[ "$value" != / && ! "$value" =~ [[:cntrl:],] ]] || { error "ACME webroot 路径无效。"; return 1; }
            ACME_CHALLENGE_METHOD=webroot; ACME_CHALLENGE_PORT=80; ACME_WEBROOT="$value"
            ;;
        *) error "当前 ACME 验证方式暂不支持自动修改，已保留原配置。"; return 1 ;;
    esac
}

check_acme_webroot() {
    local identifier="$1" directory probe token response status=0
    [[ -d "$ACME_WEBROOT" && -w "$ACME_WEBROOT" ]] || { error "ACME 验证目录不存在或不可写：$ACME_WEBROOT"; return 1; }
    directory="$ACME_WEBROOT/.well-known"
    [[ -d "$directory" ]] || mkdir -m 755 -- "$directory" || return 1
    directory+="/acme-challenge"
    [[ -d "$directory" ]] || mkdir -m 755 -- "$directory" || return 1
    probe="$(mktemp "$directory/hy2-check.XXXXXXXX")" || return 1
    TEMP_FILES+=("$probe")
    token="$(random_secret 32)" || { rm -f -- "$probe"; return 1; }
    if ! printf '%s\n' "$token" >"$probe" || ! chmod 644 "$probe"; then rm -f -- "$probe"; return 1; fi
    response="$(curl --noproxy '*' --proto '=http' --connect-timeout 5 --max-time 10 -fsS \
        "http://$(host_for_uri "$identifier")/.well-known/acme-challenge/${probe##*/}")" || status=1
    [[ "$response" == "$token" ]] || status=1
    rm -f -- "$probe" || return 1
    if ((status != 0)); then
        error "HTTP 验证文件无法通过 TCP 80 访问，请检查网站目录、域名解析和端口放行。"
        return 1
    fi
}

diagnose_acme_challenge() {
    case "$ACME_CHALLENGE_METHOD" in
        webroot)
            printf '[INFO] HTTP-01/webroot：%s（TCP 80，复用网站服务）\n' "$ACME_WEBROOT"
            check_acme_webroot "$TLS_SNI" || return 1
            printf '[OK] HTTP 验证文件可访问；公网验证以证书机构实际检查为准\n'
            ;;
        alpn|standalone)
            printf '[INFO] ACME 独立验证：%s，TCP %s\n' "$ACME_CHALLENGE_METHOD" "$ACME_CHALLENGE_PORT"
            if tcp_port_in_use "$ACME_CHALLENGE_PORT"; then
                printf '[WARN] TCP %s 当前被占用，下一次独立 ACME 验证可能无法绑定该端口\n' "$ACME_CHALLENGE_PORT"
            fi
            ;;
        *) error "无法确定 ACME 验证方式，请检查证书订单配置。"; return 1 ;;
    esac
}

ensure_cron_available() {
    if ! has_cmd crontab; then
        info "安装证书自动续期所需的 cron。"
        if [[ "$PACKAGE_FAMILY" == "apt" ]]; then
            apt-get update -y || return 1
            apt-get install -y cron || return 1
        else
            local manager="dnf"; has_cmd dnf || manager="yum"
            "$manager" install -y cronie || return 1
        fi
    fi
    has_cmd crontab || { error "未找到 crontab，无法保证证书自动续期。"; return 1; }
    if systemctl cat cron.service >/dev/null 2>&1; then
        systemctl enable --now cron.service >/dev/null 2>&1 || return 1
    elif systemctl cat crond.service >/dev/null 2>&1; then
        systemctl enable --now crond.service >/dev/null 2>&1 || return 1
    else
        error "未找到 cron/crond 服务，无法保证证书自动续期。"
        return 1
    fi
}

acme_cron_present() {
    has_cmd crontab && crontab -l 2>/dev/null | awk -v executable="$ACME_HOME/acme.sh" -v home="$ACME_HOME" '
        /^[[:space:]]*#/ {next}
        {
            line=$0; sub(/^[[:space:]]+/, "", line)
            sub(/[[:space:]]+#.*/, "", line)
            if (line ~ /^@/) sub(/^[^[:space:]]+[[:space:]]+/, "", line)
            else for (i=0; i<5; i++) sub(/^[^[:space:]]+[[:space:]]+/, "", line)
            gsub(/["\047]/, "", line)
            n=split(line, args, /[[:space:]]+/); start=1; wrong_home=0
            if (args[1] ~ /^(\/bin\/)?(ba)?sh$/) start=2
            if (args[start] != executable || args[start+1] != "--cron") next
            for (i=start+2; i<=n; i++) {
                if (args[i] ~ /^--(home|config-home|cert-home)$/ && args[i+1] != home) wrong_home=1
            }
            if (!wrong_home) found=1
        }
        END {exit !found}
    '
}

ensure_acme_cron_job() {
    acme_cron_present && return 0
    "$ACME_HOME/acme.sh" --install-cronjob >/dev/null 2>&1 || return 1
    acme_cron_present
}

acme_has_certificate() {
    local identifier="$1"
    [[ -x "$ACME_HOME/acme.sh" ]] || return 1
    "$ACME_HOME/acme.sh" --list 2>/dev/null |
        awk -v identifier="$identifier" 'NR > 1 && $1 == identifier { found=1 } END { exit !found }'
}

install_acme_client() {
    local installer existed=0
    [[ -x "$ACME_HOME/acme.sh" ]] && return 0
    [[ -d "$ACME_HOME" ]] && existed=1
    installer="$(mktemp /tmp/hy2-acme-installer.XXXXXX)" || return 1
    TEMP_FILES+=("$installer")
    curl -fL --proto '=https' --proto-redir '=https' --retry 3 --connect-timeout 10 --max-time 120 https://get.acme.sh -o "$installer" || { rm -f "$installer"; return 1; }
    if [[ "$(head -n 1 "$installer")" != '#!'* ]] || ! sh -n "$installer" || ! grep -q 'acme.sh' "$installer"; then
        rm -f "$installer"; error "ACME 安装器内容或语法异常。"; return 1
    fi
    sh "$installer" --no-profile || { rm -f "$installer"; return 1; }
    rm -f "$installer"
    [[ -x "$ACME_HOME/acme.sh" ]] || return 1
    if [[ "$existed" == 0 ]]; then
        ACME_OWNED="1"
        [[ "$TRANSACTION_ACTIVE" != 1 ]] || TRANSACTION_ACME_CLIENT_CREATED="1"
    fi
    return 0
}

check_acme_version() {
    local output version
    output="$("$ACME_HOME/acme.sh" --version 2>/dev/null)" || output=""
    if [[ "$output" =~ v?([0-9]+\.[0-9]+\.[0-9]+) ]]; then
        version="${BASH_REMATCH[1]}"
        version_at_least "$version" "$MIN_ACME_VERSION" && return 0
    fi
    error "可信 IP 证书需要 acme.sh v${MIN_ACME_VERSION}+。请自行更新已有客户端后重试；脚本不会自动升级它。"
    return 1
}

certificate_pin() {
    openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | sed 's/^.*=//'
}

certificate_matches_key() {
    local cert_pub key_pub
    cert_pub="$(openssl x509 -in "$1" -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | openssl sha256 2>/dev/null)" || return 1
    key_pub="$(openssl pkey -in "$2" -pubout -outform DER 2>/dev/null | openssl sha256 2>/dev/null)" || return 1
    [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" ]]
}

certificate_has_dns_san() {
    local offset
    # Inspect ASN.1 tags so text inside URI SANs cannot be mistaken for DNS entries.
    offset="$(LC_ALL=C openssl asn1parse -in "$1" 2>/dev/null | awk -F: '
        /:d=2[[:space:]].*cons: cont \[[[:space:]]*3[[:space:]]*\]/ {extensions=1}
        extensions && /:d=[01][[:space:]]/ {extensions=0}
        extensions && /:d=5[[:space:]].*prim: OBJECT[[:space:]]*:X509v3 Subject Alternative Name$/ {
            count++; pending=1; next
        }
        pending && /prim: BOOLEAN/ {next}
        pending {
            if ($0 ~ /:d=5[[:space:]].*prim: OCTET STRING/) offset=$1
            pending=0
        }
        END {
            gsub(/[[:space:]]/, "", offset)
            if (count != 1 || offset !~ /^[0-9]+$/) exit 1
            print offset
        }
    ')" || return 1
    LC_ALL=C openssl asn1parse -in "$1" -strparse "$offset" 2>/dev/null | awk '
        /:d=1[[:space:]].*prim: cont \[[[:space:]]*2[[:space:]]*\]/ {found=1}
        END {exit !found}
    '
}

certificate_matches_name() {
    local cert="$1" name="$2" output option=-checkhost kind=Hostname
    if valid_ip "$name"; then
        option=-checkip; kind=IP
    else
        valid_hostname "$name" || return 1
        certificate_has_dns_san "$cert" || return 1
    fi
    # OpenSSL 1.1.1 can return zero even when the certificate name does not match.
    output="$(LC_ALL=C openssl x509 -in "$cert" -noout "$option" "$name" 2>/dev/null)" || return 1
    [[ "$output" == "$kind $name does match certificate" ]]
}

validate_certificate_pair() {
    local cert="$1" key="$2" name="${3:-}"
    openssl x509 -in "$cert" -noout >/dev/null 2>&1 || { error "证书无法解析：$cert"; return 1; }
    openssl pkey -in "$key" -noout >/dev/null 2>&1 || { error "私钥无法解析：$key"; return 1; }
    certificate_matches_key "$cert" "$key" || { error "证书与私钥不匹配。"; return 1; }
    openssl x509 -in "$cert" -checkend 3600 -noout >/dev/null 2>&1 || { error "证书已过期或将在一小时内过期。"; return 1; }
    if [[ -n "$name" ]] && ! certificate_matches_name "$cert" "$name"; then
        error "证书的 SAN 不包含：$name"
        return 1
    fi
}

warn_certificate_client_compatibility() {
    local details
    if ! details="$(LC_ALL=C openssl x509 -in "$1" -noout -text 2>/dev/null)"; then
        warn "无法读取证书公钥算法，客户端兼容性尚未确认。"
        return 0
    fi
    if grep -Eiq '^[[:space:]]*Public Key Algorithm:[[:space:]]*ED25519[[:space:]]*$' <<<"$details"; then
        warn "证书使用 Ed25519 公钥，与官方 Hysteria 客户端默认的 Chrome QUIC 指纹模拟不兼容；保持该默认设置时握手会失败。"
        warn "建议改用 ECDSA 或 RSA 证书，并保持原有证书验证设置；第三方客户端请核对其实际内核的兼容性。"
    fi
    return 0
}

acme_deployment_matches() {
    [[ "$(acme_config_value "$1" Le_RealKeyPath)" == "$KEY_FILE" &&
       "$(acme_config_value "$1" Le_RealFullChainPath)" == "$CERT_FILE" ]]
}

issue_acme_certificate() {
    local identifier="$1" mode="$2" order_preexisting=0 order_path acme=("$ACME_HOME/acme.sh") challenge_args=()
    FAILED_ACME_CERT_OWNED="0"
    ensure_cron_available || return 1
    install_acme_client || return 1
    if [[ "$mode" == "ip-acme" ]]; then check_acme_version || return 1; fi
    order_path="$(acme_order_path "$identifier")" || return 1
    [[ ! -f "$order_path/$identifier.conf" ]] || order_preexisting=1
    acme_has_certificate "$identifier" && order_preexisting=1
    if [[ "$order_preexisting" == 0 && "$(state_get cert_mode 2>/dev/null || true)" == "$mode" &&
          "$(state_get tls_sni 2>/dev/null || true)" == "$identifier" ]]; then
        error "安装状态记录了现有 ACME 证书，但续期订单缺失，已停止修改；请先恢复订单配置。"
        return 1
    fi
    if [[ "$order_preexisting" == 1 ]]; then
        read_acme_challenge "$identifier" || return 1
        if ! acme_deployment_matches "$identifier"; then
            error "已有证书订单部署到其他路径，已停止修改，避免覆盖其他服务的续期配置。"
            return 1
        fi
    else
        select_acme_challenge_port || return 1
    fi
    if [[ -f "$STATE_FILE" && -x "$ACME_HOME/acme.sh" ]] &&
        [[ "$(state_get cert_mode 2>/dev/null || true)" == "$mode" ]] &&
        [[ "$(state_get tls_sni 2>/dev/null || true)" == "$identifier" ]] &&
        [[ "$order_preexisting" == 1 ]] &&
        validate_certificate_pair "$CERT_FILE" "$KEY_FILE" "$identifier" &&
        certificate_is_system_trusted "$CERT_FILE" &&
        ensure_acme_cron_job; then
        TLS_SNI="$identifier"; TLS_INSECURE="0"; TLS_PIN_SHA256=""
        info "现有可信证书仍有效，继续使用并保留自动续期。"
        return 0
    fi
    if [[ "$order_preexisting" != "1" ]]; then
        ACME_CERT_OWNED="1"
    fi
    if [[ "$ACME_CHALLENGE_METHOD" == webroot ]]; then
        check_acme_webroot "$identifier" || return 1
    fi

    if [[ "$mode" == "ip-acme" ]]; then
        info "申请 Let's Encrypt 短期公网 IP 证书（标识：$identifier）"
    else
        info "申请 Let's Encrypt 域名证书（标识：$identifier）"
    fi
    [[ "$order_preexisting" == "1" ]] || FAILED_ACME_CERT_OWNED="1"
    if [[ "$order_preexisting" == 1 ]]; then
        "${acme[@]}" --renew -d "$identifier" --ecc --force || return 1
    else
        if [[ "$ACME_CHALLENGE_METHOD" == alpn ]]; then challenge_args=(--alpn); else challenge_args=(--standalone); fi
        local issue_args=(--issue "${challenge_args[@]}" -d "$identifier" --server letsencrypt --keylength ec-256)
        [[ "$mode" == "ip-acme" ]] && issue_args+=(--certificate-profile shortlived --days -3)
        "${acme[@]}" "${issue_args[@]}" || return 1
        "${acme[@]}" --install-cert -d "$identifier" --ecc --key-file "$KEY_FILE" --fullchain-file "$CERT_FILE" \
            --reloadcmd "systemctl try-restart $SERVICE_NAME" || return 1
    fi
    validate_certificate_pair "$CERT_FILE" "$KEY_FILE" "$identifier" || return 1
    certificate_is_system_trusted "$CERT_FILE" || { error "ACME 返回的证书链未通过系统信任校验。"; return 1; }
    ensure_acme_cron_job || { error "无法建立 acme.sh 自动续期任务。"; return 1; }
    CURRENT_CERT_FILE="$CERT_FILE"; CURRENT_KEY_FILE="$KEY_FILE"
    TLS_SNI="$identifier"; TLS_INSECURE="0"; TLS_PIN_SHA256=""
    FAILED_ACME_CERT_OWNED="0"
}

generate_self_signed_certificate() {
    local name="$1" san
    mkdir -p "$CONFIG_DIR" || return 1
    if valid_ip "$name"; then san="IP:$name"; else san="DNS:$name"; fi
    info "生成自签名证书（客户端将使用 SHA-256 指纹校验）"
    openssl req -x509 -nodes -newkey rsa:2048 -sha256 -days 3650 \
        -keyout "${KEY_FILE}.new" -out "${CERT_FILE}.new" \
        -subj "/CN=$name" -addext "subjectAltName=$san" >/dev/null 2>&1 || return 1
    validate_certificate_pair "${CERT_FILE}.new" "${KEY_FILE}.new" "$name" || return 1
    mv -f "${KEY_FILE}.new" "$KEY_FILE" || return 1
    mv -f "${CERT_FILE}.new" "$CERT_FILE" || return 1
    CURRENT_CERT_FILE="$CERT_FILE"; CURRENT_KEY_FILE="$KEY_FILE"
    TLS_SNI="$name"; TLS_INSECURE="1"; TLS_PIN_SHA256="$(certificate_pin "$CERT_FILE")"
    [[ -n "$TLS_PIN_SHA256" ]] || return 1
}

configure_existing_certificate() {
    local source_cert="$1" source_key="$2" name="$3"
    [[ -r "$source_cert" && -r "$source_key" ]] || { error "证书或私钥不可读。"; return 1; }
    validate_certificate_pair "$source_cert" "$source_key" "$name" || return 1
    certificate_is_system_trusted "$source_cert" || { error "现有证书不受系统信任；请改选【自签名 + 指纹校验】。"; return 1; }
    warn_certificate_client_compatibility "$source_cert"
    mkdir -p "$CONFIG_DIR" || return 1
    install -m 640 "$source_cert" "${CERT_FILE}.new" || return 1
    install -m 640 "$source_key" "${KEY_FILE}.new" || { rm -f "${CERT_FILE}.new"; return 1; }
    mv -f "${CERT_FILE}.new" "$CERT_FILE" || return 1
    mv -f "${KEY_FILE}.new" "$KEY_FILE" || return 1
    CURRENT_CERT_FILE="$CERT_FILE"; CURRENT_KEY_FILE="$KEY_FILE"
    TLS_SNI="$name"; TLS_INSECURE="0"; TLS_PIN_SHA256=""
    warn "现有证书已复制到脚本目录；源证书续期后不会自动同步，请重新导入。"
}

configure_quick_certificate() {
    local existing_order=0 order_path
    order_path="$(acme_order_path "$PUBLIC_IP")" || return 1
    [[ ! -f "$order_path/$PUBLIC_IP.conf" ]] || existing_order=1
    if [[ "$(state_get cert_mode 2>/dev/null || true)" == ip-acme &&
          "$(state_get tls_sni 2>/dev/null || true)" == "$PUBLIC_IP" ]]; then existing_order=1; fi
    CERT_MODE="ip-acme"
    TLS_SNI="$PUBLIC_IP"
    if issue_acme_certificate "$PUBLIC_IP" ip-acme; then
        success "已启用可信 IP 证书，无需域名或跳过证书验证。"
        return 0
    fi
    if [[ "$existing_order" == 1 ]]; then
        error "现有 ACME 证书处理失败，已停止修改；不会自动切换验证方式或改用自签名证书。"
        return 1
    fi
    warn "可信 IP 证书申请失败，自动改用带指纹校验的自签名证书。"
    FAILED_ACME_IDENTIFIER="$PUBLIC_IP"
    ACME_CERT_OWNED="0"
    CERT_MODE="selfsigned"; ACME_CHALLENGE_PORT=""; ACME_CHALLENGE_METHOD=""; ACME_WEBROOT=""
    generate_self_signed_certificate "$PUBLIC_IP"
}

remove_acme_order_if_owned() {
    local identifier="$1" owned="$2" order_path
    [[ "$owned" == "1" && -n "$identifier" ]] || return 0
    order_path="$(acme_order_path "$identifier")" || return 1
    # acme.sh --remove renames the config; a retry must accept that completed step.
    if [[ ! -e "$order_path/$identifier.conf" && -f "$order_path/$identifier.conf.removed" ]]; then return 0; fi
    [[ -x "$ACME_HOME/acme.sh" ]] || { error "ACME 客户端缺失，无法停用旧证书订单。"; return 1; }
    "$ACME_HOME/acme.sh" --remove -d "$identifier" --ecc >/dev/null 2>&1 || {
        warn "无法删除脚本创建的 ACME 证书订单：$identifier"
        return 1
    }
}

cleanup_owned_acme_client() {
    local listing remaining
    [[ "$ACME_OWNED" == "1" && -x "$ACME_HOME/acme.sh" ]] || return 0
    listing="$("$ACME_HOME/acme.sh" --list 2>/dev/null)" || {
        warn "无法查询 ACME 证书列表，已保留客户端、账号和续期任务。"; return 1
    }
    # A successful but empty/invalid response also cannot prove there are no certificates.
    [[ "$listing" == Main_Domain* ]] || { warn "ACME 证书列表格式异常，已保留客户端。"; return 1; }
    remaining="$(awk 'NR > 1 && NF {count++} END {print count+0}' <<<"$listing")" || return 1
    if [[ "$remaining" != "0" ]]; then
        warn "acme.sh 中仍有其他证书，已保留 ACME 客户端与续期任务。"
        return 0
    fi
    "$ACME_HOME/acme.sh" --uninstall >/dev/null 2>&1 || { warn "ACME 客户端卸载失败，已保留账号文件。"; return 1; }
    safe_remove_tree "$ACME_HOME" || return 1
    ACME_OWNED="0"
}

cleanup_previous_acme_certificate() {
    local previous_mode="$1" previous_identifier="$2" previous_owned="$3" next_mode="$4" next_identifier="$5"
    local order_path key target
    [[ "$previous_mode" == "ip-acme" || "$previous_mode" == "domain-acme" ]] || return 0
    [[ -n "$previous_identifier" ]] || return 0
    if [[ ( "$next_mode" == ip-acme || "$next_mode" == domain-acme ) && "$previous_identifier" == "$next_identifier" ]]; then return 0; fi
    if [[ "$previous_owned" == 1 ]]; then
        remove_acme_order_if_owned "$previous_identifier" 1 || return 1
    else
        order_path="$(acme_order_path "$previous_identifier")" || return 1
        [[ -f "$order_path/$previous_identifier.conf" ]] || return 0
        for key in Le_RealKeyPath Le_RealFullChainPath Le_RealCertPath Le_RealCACertPath; do
            target="$(acme_config_value "$previous_identifier" "$key" 2>/dev/null || true)"
            if [[ "$target" == "$CERT_FILE" || "$target" == "$KEY_FILE" ]]; then
                error "旧证书由外部 ACME 订单续期，仍会写入当前证书路径；请先调整该订单，再切换证书。"
                return 1
            fi
        done
    fi
}

cleanup_failed_acme_attempt() {
    remove_acme_order_if_owned "$FAILED_ACME_IDENTIFIER" "$FAILED_ACME_CERT_OWNED" || return 1
    if [[ "$CERT_MODE" != "ip-acme" && "$CERT_MODE" != "domain-acme" ]]; then
        cleanup_owned_acme_client || return 1
    fi
    FAILED_ACME_IDENTIFIER=""
    FAILED_ACME_CERT_OWNED="0"
}

save_installer_state() {
    local temp="${STATE_FILE}.new.$$"
    {
        printf 'version=%s\n' "$SCRIPT_VERSION"
        printf 'server_address=%s\n' "$SERVER_ADDRESS"
        printf 'node_name=%s\n' "$NODE_NAME"
        printf 'public_ip=%s\n' "$PUBLIC_IP"
        printf 'server_port=%s\n' "$SERVER_PORT"
        printf 'auth_password=%s\n' "$AUTH_PASSWORD"
        printf 'obfs_password=%s\n' "$OBFS_PASSWORD"
        printf 'cert_mode=%s\n' "$CERT_MODE"
        printf 'tls_sni=%s\n' "$TLS_SNI"
        printf 'tls_insecure=%s\n' "$TLS_INSECURE"
        printf 'tls_pin_sha256=%s\n' "$TLS_PIN_SHA256"
        printf 'acme_challenge_port=%s\n' "$ACME_CHALLENGE_PORT"
        printf 'acme_challenge_method=%s\n' "$ACME_CHALLENGE_METHOD"
        printf 'acme_webroot=%s\n' "$ACME_WEBROOT"
        printf 'acme_owned=%s\n' "$ACME_OWNED"
        printf 'acme_cert_owned=%s\n' "$ACME_CERT_OWNED"
        printf 'hysteria_user_owned=%s\n' "$HYSTERIA_USER_OWNED"
        printf 'hysteria_core_owned=%s\n' "$HYSTERIA_CORE_OWNED"
        printf 'uninstall_pending=%s\n' "$UNINSTALL_PENDING"
    } >"$temp" || return 1
    chmod 600 "$temp" || return 1
    mv -f "$temp" "$STATE_FILE"
}

render_server_config() {
    local output="$1"
    cat >"$output" <<EOF
# Managed by hy2 installer v${SCRIPT_VERSION}
listen: :${SERVER_PORT}

tls:
  cert: ${CERT_FILE}
  key: ${KEY_FILE}

auth:
  type: password
  password: $(yaml_quote "$AUTH_PASSWORD")

obfs:
  type: salamander
  salamander:
    password: $(yaml_quote "$OBFS_PASSWORD")
EOF
}

rotate_backups() {
    local expired old
    [[ -d "$BACKUP_DIR" ]] || return 0
    expired="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'config-*.yaml' -printf '%T@ %p\n' |
        sort -rn | tail -n +4 | cut -d' ' -f2-)" || return 1
    [[ -n "$expired" ]] || return 0
    while IFS= read -r old; do
        [[ "$old" == "$BACKUP_DIR"/* ]] || return 1
        rm -f -- "$old" || return 1
    done <<<"$expired"
}

activate_server_config() {
    local new_config="${CONFIG_FILE}.new.$$" backup
    render_server_config "$new_config" || return 1
    if [[ -f "$CONFIG_FILE" ]]; then
        mkdir -p "$BACKUP_DIR"
        backup="$BACKUP_DIR/config-$(date +%Y%m%d-%H%M%S).yaml"
        cp -a "$CONFIG_FILE" "$backup" || return 1
    fi
    chown root:hysteria "$new_config" || return 1
    chmod 640 "$new_config" || return 1
    mv -f "$new_config" "$CONFIG_FILE" || return 1
    secure_files || return 1
    systemctl restart "$SERVICE_NAME" || return 1
    if ! check_service_health; then
        error "Hysteria 服务启动失败，最近日志如下："
        journalctl -u "$SERVICE_NAME" -n 20 --no-pager >&2 || true
        return 1
    fi
    rotate_backups
}

check_service_health() {
    local before after
    before="$(systemctl show "$SERVICE_NAME" -p NRestarts --value)" || return 1
    [[ "$before" =~ ^[0-9]+$ ]] || return 1
    sleep 2
    systemctl is-active --quiet "$SERVICE_NAME" || return 1
    sleep 5
    systemctl is-active --quiet "$SERVICE_NAME" || return 1
    after="$(systemctl show "$SERVICE_NAME" -p NRestarts --value)" || return 1
    [[ "$before" == "$after" ]]
}

server_ip_candidates() {
    local resolved=""
    if ! valid_ip "$SERVER_ADDRESS" && has_cmd getent; then
        resolved="$(getent ahosts "$SERVER_ADDRESS" 2>/dev/null | awk '{print $1}' || true)"
    fi
    printf '%s\n' "$SERVER_ADDRESS" "$PUBLIC_IP" "$resolved"
}

client_tun_excludes_server() {
    local file="$CLIENT_DIR/hy-client-tun.yaml" candidate key cidr found=0
    [[ -f "$file" ]] || return 1
    while IFS= read -r candidate; do
        if valid_ipv4 "$candidate"; then key=ipv4Exclude; cidr="$candidate/32"
        elif valid_ipv6 "$candidate"; then key=ipv6Exclude; cidr="$candidate/128"
        else continue; fi
        found=1
        awk -v key="$key" -v cidr="$cidr" '
            /^    [[:alnum:]]+:/ {inside=($0 ~ "^    " key ":")}
            inside && /^      - / {value=$0; sub(/^      - /, "", value); gsub(/"/, "", value); if (value == cidr) found=1}
            END {exit !found}
        ' "$file" || return 1
    done < <(server_ip_candidates)
    ((found == 1))
}

client_server_value() {
    printf '%s:%s' "$(host_for_uri "$SERVER_ADDRESS")" "$SERVER_PORT"
}

write_client_connection_block() {
    printf 'server: %s\n' "$(yaml_quote "$1")"
    printf 'auth: %s\n' "$(yaml_quote "$AUTH_PASSWORD")"
    printf 'obfs:\n  type: salamander\n  salamander:\n    password: %s\n' "$(yaml_quote "$OBFS_PASSWORD")"
    printf 'tls:\n'
    printf '  sni: %s\n' "$(yaml_quote "$TLS_SNI")"
    if [[ "$TLS_INSECURE" == "1" ]]; then
        printf '  insecure: true\n'
        printf '  pinSHA256: %s\n' "$(yaml_quote "$TLS_PIN_SHA256")"
    else
        printf '  insecure: false\n'
    fi
}

client_share_url() {
    local encoded_auth encoded_sni encoded_obfs encoded_pin encoded_name query
    encoded_auth="$(uri_encode "$AUTH_PASSWORD")" || return 1
    encoded_sni="$(uri_encode "$TLS_SNI")" || return 1
    encoded_obfs="$(uri_encode "$OBFS_PASSWORD")" || return 1
    encoded_pin="$(uri_encode "$TLS_PIN_SHA256")" || return 1
    encoded_name="$(uri_encode "$NODE_NAME")" || return 1
    query="sni=${encoded_sni}&obfs=salamander&obfs-password=${encoded_obfs}"
    if [[ "$TLS_INSECURE" == 1 ]]; then
        [[ -n "$TLS_PIN_SHA256" ]] || return 1
        query+="&insecure=1&pinSHA256=${encoded_pin}"
    fi
    printf 'hysteria2://%s@%s/?%s#%s\n' "$encoded_auth" "$(client_server_value)" "$query" "$encoded_name"
}

render_client_configs() {
    local server_value connection_block socks_file tun_file candidate seen="|" ipv4_yaml="" ipv6_yaml=""
    server_value="$(client_server_value)"
    connection_block="$(write_client_connection_block "$server_value")" || return 1
    socks_file="$1/hy-client.yaml"
    tun_file="$1/hy-client-tun.yaml"

    {
        printf '# Hysteria 2 client - SOCKS5 mode\n'
        printf '%s\n' "$connection_block"
    } >"$socks_file" || return 1
    cat >>"$socks_file" <<'EOF' || return 1
socks5:
  listen: 127.0.0.1:1080
EOF
    [[ -s "$socks_file" ]] || return 1

    {
        printf '# Hysteria 2 client - native TUN mode (run as administrator/root)\n'
        printf '# macOS: change tun.name below to utun followed by a number, for example utun123.\n'
        printf '%s\n' "$connection_block"
    } >"$tun_file" || return 1
    while IFS= read -r candidate; do
        [[ -n "$candidate" && "$seen" != *"|${candidate}|"* ]] || continue
        if valid_ipv4 "$candidate"; then
            ipv4_yaml+="      - ${candidate}/32"$'\n'; seen+="${candidate}|"
        elif valid_ipv6 "$candidate"; then
            ipv6_yaml+="      - \"${candidate}/128\""$'\n'; seen+="${candidate}|"
        fi
    done < <(server_ip_candidates)
    cat >>"$tun_file" <<EOF || return 1
tun:
  name: hy2
  mtu: 1400
  timeout: 5m
  address:
    ipv4: 100.100.100.101/30
    ipv6: 2001:db8::101/126
  route:
    ipv4:
      - 0.0.0.0/0
    ipv6:
      - "2000::/3"
EOF
    [[ -s "$tun_file" ]] || return 1
    if [[ -n "$ipv4_yaml" ]]; then printf '    ipv4Exclude:\n%s' "$ipv4_yaml" >>"$tun_file" || return 1; fi
    if [[ -n "$ipv6_yaml" ]]; then printf '    ipv6Exclude:\n%s' "$ipv6_yaml" >>"$tun_file" || return 1; fi

    client_share_url >"$1/url.txt" || return 1
    chmod 600 "$socks_file" "$tun_file" "$1/url.txt"
}

generate_client_configs() (
    local stage file prior failed=0
    local -a files=(hy-client.yaml hy-client-tun.yaml url.txt) replaced=()
    managed_paths_are_safe || return 1
    mkdir -p "$CLIENT_DIR" || return 1
    stage="$(mktemp -d "$CLIENT_DIR/.generate.XXXXXX")" || return 1
    trap 'rm -rf -- "$stage"' EXIT
    render_client_configs "$stage" || return 1
    for file in "${files[@]}"; do
        if [[ -e "$CLIENT_DIR/$file" ]]; then
            [[ -f "$CLIENT_DIR/$file" ]] && cp -p "$CLIENT_DIR/$file" "$stage/$file.old" || return 1
        fi
    done
    for file in "${files[@]}"; do
        if ! mv -f "$stage/$file" "$CLIENT_DIR/$file"; then
            for prior in "${replaced[@]}"; do
                if [[ -f "$stage/$prior.old" ]]; then
                    mv -f "$stage/$prior.old" "$CLIENT_DIR/$prior" || failed=1
                else
                    rm -f "$CLIENT_DIR/$prior" || failed=1
                fi
            done
            if ((failed)); then trap - EXIT; error "客户端恢复失败，备份保留在 $stage"; fi
            return 1
        fi
        replaced+=("$file")
    done
    rm -f "$CLIENT_DIR/hy-client.json" || warn "旧版 JSON 文件未能清理。"
)

client_settings_match() {
    local expected actual file
    expected="$(client_share_url)" || return 1
    [[ -f "$CLIENT_DIR/url.txt" && "$(<"$CLIENT_DIR/url.txt")" == "$expected" ]] || return 1
    expected="$(write_client_connection_block "$(client_server_value)")" || return 1
    for file in "$CLIENT_DIR/hy-client.yaml" "$CLIENT_DIR/hy-client-tun.yaml"; do
        [[ -f "$file" ]] || return 1
        actual="$(awk '/^(socks5|tun):/ {found=1; exit} !/^#/ {print} END {exit !found}' "$file")" || return 1
        [[ "$actual" == "$expected" ]] || return 1
    done
}

yaml_value_in_section() {
    local section="$1" key="$2" file="$3"
    awk -v wanted="$section" -v wanted_key="$key" '
        /^[[:alnum:]_-]+:[[:space:]]*$/ {
            top=$0; sub(/:.*/, "", top); in_section=(top == wanted); next
        }
        in_section && $0 ~ "^[[:space:]]+" wanted_key ":[[:space:]]*" {
            sub("^[[:space:]]+" wanted_key ":[[:space:]]*", ""); print; exit
        }
    ' "$file"
}

certificate_is_self_signed() {
    local cert="$1" subject issuer
    [[ -r "$cert" ]] || return 1
    subject="$(openssl x509 -in "$cert" -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject=//')" || return 1
    issuer="$(openssl x509 -in "$cert" -noout -issuer -nameopt RFC2253 2>/dev/null | sed 's/^issuer=//')" || return 1
    [[ -n "$subject" && "$subject" == "$issuer" ]]
}

certificate_is_system_trusted() {
    local cert="$1" temp count i result=1
    temp="$(mktemp -d /tmp/hy2-certcheck.XXXXXX)" || return 1
    TEMP_DIRS+=("$temp")
    if ! awk -v prefix="$temp/part-" '
        /-----BEGIN CERTIFICATE-----/ {part++}
        part > 0 {print > (prefix part ".pem")}
    ' "$cert"; then
        safe_remove_tree "$temp" || true
        return 1
    fi
    count="$(find "$temp" -maxdepth 1 -type f -name 'part-*.pem' | wc -l)"
    if [[ "$count" =~ ^[0-9]+$ ]] && ((count >= 1)); then
        if ((count == 1)); then
            openssl verify -purpose sslserver "$temp/part-1.pem" >/dev/null 2>&1 && result=0
        else
            : >"$temp/chain.pem"
            for ((i=2; i<=count; i++)); do cat "$temp/part-${i}.pem" >>"$temp/chain.pem" || break; done
            openssl verify -purpose sslserver -untrusted "$temp/chain.pem" "$temp/part-1.pem" >/dev/null 2>&1 && result=0
        fi
    fi
    safe_remove_tree "$temp" || true
    return "$result"
}

check_server_field() {
    local value
    value="$(yaml_value_in_section "$1" "$2" "$CONFIG_FILE")" || return 1
    [[ "$(yaml_unquote "$value")" == "$3" ]] || { error "$1.$2 与安装记录不一致。"; return 1; }
}

server_settings_match() {
    local listen
    listen="$(awk '/^listen:/ {sub(/^listen:[[:space:]]*/, ""); print}' "$CONFIG_FILE")" || return 1
    [[ "$(yaml_unquote "$listen")" == ":$SERVER_PORT" ]] || { error "监听端口与安装记录不一致。"; return 1; }
    check_server_field auth type password &&
        check_server_field auth password "$AUTH_PASSWORD" &&
        check_server_field obfs type salamander &&
        check_server_field obfs password "$OBFS_PASSWORD" &&
        check_server_field tls cert "$CURRENT_CERT_FILE" &&
        check_server_field tls key "$CURRENT_KEY_FILE"
}

certificate_pin_matches() {
    local actual saved="${TLS_PIN_SHA256//:/}"
    actual="$(certificate_pin "$CURRENT_CERT_FILE")" || return 1
    actual="${actual//:/}"
    [[ "$actual" =~ ^[[:xdigit:]]{64}$ && "${actual^^}" == "${saved^^}" ]]
}

check_export_source() {
    if [[ -f "$STATE_FILE" ]]; then server_settings_match || return 1; fi
    if [[ "$TLS_INSECURE" == 1 ]] && ! certificate_pin_matches; then
        error "当前证书与保存的指纹不匹配或无法读取，请先核实证书来源。"
        return 1
    fi
}

read_current_config() {
    local value listen has_state=0 legacy_cert legacy_key legacy_client legacy_insecure="" legacy_sni=""
    managed_paths_are_safe || return 1
    CURRENT_CERT_FILE="$CERT_FILE"; CURRENT_KEY_FILE="$KEY_FILE"
    ACME_CERT_OWNED="0"
    if [[ -f "$STATE_FILE" ]]; then
        has_state=1
        load_installer_state || return 1
        [[ "$UNINSTALL_PENDING" == "0" ]] || { error "上次卸载未完成，请运行 hy2 --uninstall 继续。"; return 1; }
    fi
    [[ -f "$CONFIG_FILE" ]] || return 1
    if [[ "$has_state" == "0" ]]; then
        NODE_NAME="hy2"
        SERVER_PORT=""
        AUTH_PASSWORD=""; OBFS_PASSWORD=""
        TLS_SNI=""; TLS_INSECURE="0"; TLS_PIN_SHA256=""
        legacy_cert="$(yaml_value_in_section tls cert "$CONFIG_FILE" 2>/dev/null || true)"
        legacy_key="$(yaml_value_in_section tls key "$CONFIG_FILE" 2>/dev/null || true)"
        legacy_cert="$(yaml_unquote "$legacy_cert")"; legacy_key="$(yaml_unquote "$legacy_key")"
        [[ -n "$legacy_cert" ]] && CURRENT_CERT_FILE="$legacy_cert"
        [[ -n "$legacy_key" ]] && CURRENT_KEY_FILE="$legacy_key"
        legacy_client="$CLIENT_DIR/hy-client.yaml"
        if [[ -f "$legacy_client" ]]; then
            legacy_insecure="$(awk '/^[[:space:]]+insecure:[[:space:]]*/ {print $2; exit}' "$legacy_client")"
            legacy_sni="$(awk '/^[[:space:]]+sni:[[:space:]]*/ {sub(/^[[:space:]]+sni:[[:space:]]*/, ""); print; exit}' "$legacy_client")"
            legacy_sni="$(yaml_unquote "$legacy_sni")"
            [[ -n "$legacy_sni" ]] && TLS_SNI="$legacy_sni"
        fi
        if [[ "$legacy_insecure" == "true" ]] || certificate_is_self_signed "$CURRENT_CERT_FILE"; then
            TLS_INSECURE="1"; CERT_MODE="selfsigned"
            TLS_PIN_SHA256="$(certificate_pin "$CURRENT_CERT_FILE")"
        else
            TLS_INSECURE="0"; TLS_PIN_SHA256=""; CERT_MODE="existing"
        fi
    fi
    if [[ -z "$AUTH_PASSWORD" ]]; then
        value="$(yaml_value_in_section auth password "$CONFIG_FILE")"; AUTH_PASSWORD="$(yaml_unquote "$value")"
    fi
    if [[ -z "$OBFS_PASSWORD" ]]; then
        value="$(yaml_value_in_section obfs password "$CONFIG_FILE")"; OBFS_PASSWORD="$(yaml_unquote "$value")"
    fi
    if [[ -z "$SERVER_PORT" ]]; then
        listen="$(awk '/^listen:[[:space:]]*/ {sub(/^listen:[[:space:]]*:*/, ""); print; exit}' "$CONFIG_FILE")"
        listen="${listen##*:}"
        SERVER_PORT="${listen%%-*}"
    fi
    if [[ -z "$PUBLIC_IP" ]]; then fetch_public_ip || return 1; fi
    [[ -n "$SERVER_ADDRESS" ]] || SERVER_ADDRESS="$PUBLIC_IP"
    [[ -n "$TLS_SNI" ]] || TLS_SNI="$SERVER_ADDRESS"
    if [[ "$TLS_INSECURE" == "1" && -z "$TLS_PIN_SHA256" && -f "$CURRENT_CERT_FILE" ]]; then
        TLS_PIN_SHA256="$(certificate_pin "$CURRENT_CERT_FILE")"
    fi
    valid_secret "$AUTH_PASSWORD" && valid_secret "$OBFS_PASSWORD" || return 1
    [[ "$TLS_INSECURE" != "1" || -n "$TLS_PIN_SHA256" ]]
}

load_resource_ownership() {
    local value
    ACME_OWNED="$(state_get acme_owned 2>/dev/null || printf '0')"
    ACME_CERT_OWNED="$(state_get acme_cert_owned 2>/dev/null || printf '0')"
    HYSTERIA_USER_OWNED="$(state_get hysteria_user_owned 2>/dev/null || printf '0')"
    HYSTERIA_CORE_OWNED="$(state_get hysteria_core_owned 2>/dev/null || printf '0')"
    UNINSTALL_PENDING="$(state_get uninstall_pending 2>/dev/null || printf '0')"
    for value in "$ACME_OWNED" "$ACME_CERT_OWNED" "$HYSTERIA_USER_OWNED" "$HYSTERIA_CORE_OWNED" "$UNINSTALL_PENDING"; do
        [[ "$value" == "0" || "$value" == "1" ]] || { error "安装状态中的所有权记录无效，已停止操作。"; return 1; }
    done
}

load_installer_state() {
    local order_path
    has_valid_installer_state || return 1
    SERVER_ADDRESS="$(state_get server_address)" || return 1
    NODE_NAME="$(state_get node_name || printf 'hy2')"
    valid_secret "$NODE_NAME" || return 1
    PUBLIC_IP="$(state_get public_ip)" || return 1
    SERVER_PORT="$(state_get server_port)" || return 1
    AUTH_PASSWORD="$(state_get auth_password)" || return 1
    OBFS_PASSWORD="$(state_get obfs_password)" || return 1
    CERT_MODE="$(state_get cert_mode)" || return 1
    TLS_SNI="$(state_get tls_sni)" || return 1
    TLS_INSECURE="$(state_get tls_insecure)" || return 1
    TLS_PIN_SHA256="$(state_get tls_pin_sha256 2>/dev/null || true)"
    ACME_CHALLENGE_PORT="$(state_get acme_challenge_port 2>/dev/null || true)"
    ACME_CHALLENGE_METHOD="$(state_get acme_challenge_method 2>/dev/null || true)"
    ACME_WEBROOT="$(state_get acme_webroot 2>/dev/null || true)"
    load_resource_ownership || return 1
    valid_ip "$PUBLIC_IP" && valid_port "$SERVER_PORT" || return 1
    valid_ip "$SERVER_ADDRESS" || valid_hostname "$SERVER_ADDRESS" || return 1
    valid_ip "$TLS_SNI" || valid_hostname "$TLS_SNI" || return 1
    valid_secret "$AUTH_PASSWORD" && valid_secret "$OBFS_PASSWORD" || return 1
    [[ -z "$ACME_CHALLENGE_PORT" || "$ACME_CHALLENGE_PORT" == "80" || "$ACME_CHALLENGE_PORT" == "443" ]] || return 1
    case "$ACME_CHALLENGE_METHOD" in ''|alpn|standalone|webroot) ;; *) return 1 ;; esac
    if [[ "$CERT_MODE" == ip-acme || "$CERT_MODE" == domain-acme ]]; then
        order_path="$(acme_order_path "$TLS_SNI")" || return 1
        if [[ -f "$order_path/$TLS_SNI.conf" ]]; then
            read_acme_challenge "$TLS_SNI" || return 1
        elif [[ -z "$ACME_CHALLENGE_METHOD" ]]; then
            case "$ACME_CHALLENGE_PORT" in
                443) ACME_CHALLENGE_METHOD=alpn ;;
                80) ACME_CHALLENGE_METHOD=standalone ;;
            esac
        fi
    else
        ACME_CHALLENGE_PORT=""; ACME_CHALLENGE_METHOD=""; ACME_WEBROOT=""
    fi
    case "$CERT_MODE:$TLS_INSECURE" in
        selfsigned:1) [[ -n "$TLS_PIN_SHA256" ]] ;;
        ip-acme:0|domain-acme:0|existing:0) [[ -z "$TLS_PIN_SHA256" ]] ;;
        *) return 1 ;;
    esac
}

installation_is_not_pending_uninstall() {
    [[ "$(state_get uninstall_pending 2>/dev/null || printf '0')" == "0" ]] || {
        error "上次卸载未完成，请运行 hy2 --uninstall 继续。"; return 1
    }
}

script_version_from() {
    sed -nE 's/^readonly SCRIPT_VERSION="([0-9]+\.[0-9]+\.[0-9]+)"$/\1/p' "$1"
}

install_management_command() {
    local source_path target_path installed_version
    source_path="$(readlink -f "${BASH_SOURCE[0]:-}")" || return 1
    [[ -f "$source_path" ]] || { error "请先将安装脚本保存为文件，再运行。"; return 1; }
    target_path="$(readlink -f "$MANAGEMENT_BIN" 2>/dev/null || printf '%s' "$MANAGEMENT_BIN")"
    [[ "$source_path" == "$target_path" ]] && return 0
    if [[ -f "$MANAGEMENT_BIN" ]]; then
        installed_version="$(script_version_from "$MANAGEMENT_BIN")"
        if [[ -n "$installed_version" ]] && ! version_at_least "$SCRIPT_VERSION" "$installed_version"; then
            error "当前脚本 v${SCRIPT_VERSION} 旧于管理命令 v${installed_version}，已拒绝降级。"; return 1
        fi
    fi
    atomic_install_file "$source_path" "$MANAGEMENT_BIN" 755 root root
}

update_script() (
    local candidate remote_version installed_version current_version="$SCRIPT_VERSION"
    require_root || return 1
    installation_is_not_pending_uninstall || return 1
    managed_paths_are_safe || { error "托管路径检查失败，已拒绝更新管理脚本。"; return 1; }
    if ! has_valid_installer_state || [[ ! -f "$CONFIG_FILE" || ! -f "$MANAGEMENT_BIN" || -L "$MANAGEMENT_BIN" ]]; then
        error "未找到本脚本的有效安装或管理命令路径异常，请先使用下载的脚本安装。"
        return 1
    fi
    installed_version="$(script_version_from "$MANAGEMENT_BIN")" || return 1
    if version_at_least "$installed_version" "$current_version"; then current_version="$installed_version"; fi
    candidate="$(mktemp /tmp/hy2-script-update.XXXXXX)" || return 1
    trap 'rm -f -- "$candidate"' EXIT
    info "从 GitHub 检查管理脚本更新（当前 v${current_version}）"
    if ! download_checked_script "$REPO_RAW_URL" "$candidate"; then
        error "下载或语法检查失败，现有管理脚本保持不变。"
        return 1
    fi
    remote_version="$(script_version_from "$candidate")"
    if [[ "$(head -n 1 "$candidate")" != '#!/usr/bin/env bash' || ! "$remote_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        error "下载内容的脚本标识或版本无效，现有管理脚本保持不变。"
        return 1
    fi
    if version_at_least "$current_version" "$remote_version"; then
        info "当前 v${current_version} 不低于 GitHub 版本 v${remote_version}，无需更新。"
        return 0
    fi
    if ! atomic_install_file "$candidate" "$MANAGEMENT_BIN" 755 root root; then
        error "管理脚本替换失败，旧脚本已保留。"
        return 1
    fi
    success "管理脚本已更新到 v${remote_version}；请重新运行 hy2 使用新版。"
)

warn_selfsigned_client() {
    warn "自签名证书：v2rayN 8.0.5 请选 Xray 并核对固定证书 SHA-256，或用官方 Hysteria 客户端加载 YAML。sing-box 不能仅靠此链接固定证书，建议使用可信证书。"
}

print_client_result() {
    local url
    url="$(cat "$CLIENT_DIR/url.txt")"
    printf '\n%bHysteria 2 本机服务已启动%b\n' "$C_GREEN" "$C_RESET"
    printf '服务器：%s\n' "$(client_server_value)"
    printf '分享链接：\n%s\n' "$url"
    printf 'SOCKS5 配置：%s\n' "$CLIENT_DIR/hy-client.yaml"
    printf '原生 TUN 配置：%s\n' "$CLIENT_DIR/hy-client-tun.yaml"
    if [[ "$TLS_INSECURE" == "1" ]]; then
        warn_selfsigned_client
    fi
    warn "脚本不会修改防火墙；请自行放行 UDP ${SERVER_PORT}${ACME_CHALLENGE_PORT:+ 和 TCP ${ACME_CHALLENGE_PORT}}。"
}

prepare_runtime() {
    require_root || return 1
    detect_os || return 1
    install_dependencies || return 1
    check_crypto_capabilities || return 1
    if ! fetch_public_ip; then
        error "无法取得有效公网 IP。请检查 VPS 网络后重试。"
        return 1
    fi
}

ensure_install_scope_safe() {
    local -a conflicts=()
    managed_paths_are_safe || { error "检测到托管路径为符号链接或指向预期目录之外，已拒绝继续。"; return 1; }
    installation_is_not_pending_uninstall || return 1
    has_valid_installer_state && return 0
    if [[ -d "$CONFIG_DIR" ]] && find "$CONFIG_DIR" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null | grep -q .; then conflicts+=("$CONFIG_DIR"); fi
    if [[ -d "$CLIENT_DIR" ]] && find "$CLIENT_DIR" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null | grep -q .; then conflicts+=("$CLIENT_DIR"); fi
    [[ -e "$SERVICE_FILE" || -L "$SERVICE_FILE" ]] && conflicts+=("$SERVICE_FILE")
    [[ -e "$MANAGEMENT_BIN" || -L "$MANAGEMENT_BIN" ]] && conflicts+=("$MANAGEMENT_BIN")
    if ((${#conflicts[@]} > 0)); then
        error "检测到没有本脚本有效状态记录的现有文件，已拒绝覆盖：${conflicts[*]}"
        error "请先备份并移走这些文件，再重新安装。现有 Hysteria 内核本身可以直接保留。"
        return 1
    fi
}

install_core_and_unit() {
    local user_preexisting=0 current_version
    id hysteria >/dev/null 2>&1 && user_preexisting=1
    if [[ -x "$HYSTERIA_BIN" ]] && current_version="$(hysteria_core_version)"; then
        if ! version_at_least "$current_version" "$MIN_SAFE_CORE_VERSION"; then
            error "现有 Hysteria 内核 v${current_version} 低于安全下限 v${MIN_SAFE_CORE_VERSION}，已拒绝继续。"
            error "已由本脚本管理的节点可用菜单 6 更新；外部内核请先自行更新或移走。"
            return 1
        fi
        info "保留当前 Hysteria 内核 v${current_version}；如需升级请使用菜单 6。"
    else
        install_hysteria_core || return 1
        HYSTERIA_CORE_OWNED="1"
    fi
    ensure_service_unit || return 1
    if [[ "$user_preexisting" == "0" ]] && id hysteria >/dev/null 2>&1; then HYSTERIA_USER_OWNED="1"; fi
}

perform_install() {
    local cert_strategy="$1" source_cert="${2:-}" source_key="${3:-}" previous_cert_mode="" previous_sni="" previous_acme_cert_owned="0" acme_identifier=""
    local next_mode="$cert_strategy" previous_order_identifier=""
    if [[ -f "$STATE_FILE" ]]; then
        # Validate in a subshell so the user's new settings are not overwritten.
        (load_installer_state) || { error "安装状态不完整或字段无效，已停止修改。"; return 1; }
        previous_cert_mode="$(state_get cert_mode 2>/dev/null || true)"
        previous_sni="$(state_get tls_sni 2>/dev/null || true)"
        load_resource_ownership || return 1
        installation_is_not_pending_uninstall || return 1
        previous_acme_cert_owned="$(state_get acme_cert_owned 2>/dev/null || printf '0')"
    fi
    case "$cert_strategy" in
        quick|ip-acme) acme_identifier="$PUBLIC_IP"; next_mode="ip-acme" ;;
        domain-acme) acme_identifier="$TLS_SNI" ;;
    esac
    check_udp_port_available || return 1
    if [[ "$previous_acme_cert_owned" == 1 && ( "$previous_cert_mode" == ip-acme || "$previous_cert_mode" == domain-acme ) ]]; then
        previous_order_identifier="$previous_sni"
    fi
    if [[ "$previous_acme_cert_owned" != 1 ]]; then
        cleanup_previous_acme_certificate "$previous_cert_mode" "$previous_sni" "$previous_acme_cert_owned" "$next_mode" "$acme_identifier" || return 1
    fi
    begin_transaction "$acme_identifier" "$previous_order_identifier" || return 1
    if [[ "$previous_acme_cert_owned" == 1 ]] && ! cleanup_previous_acme_certificate "$previous_cert_mode" "$previous_sni" "$previous_acme_cert_owned" "$next_mode" "$acme_identifier"; then
        rollback_transaction; return 1
    fi
    if ! install_core_and_unit; then rollback_transaction; return 1; fi

    CERT_MODE="$next_mode"; ACME_CERT_OWNED="0"
    ACME_CHALLENGE_PORT=""; ACME_CHALLENGE_METHOD=""; ACME_WEBROOT=""
    if [[ -n "$acme_identifier" && "$previous_cert_mode" == "$next_mode" && "$previous_sni" == "$acme_identifier" ]]; then
        ACME_CERT_OWNED="$previous_acme_cert_owned"
    fi
    case "$cert_strategy" in
        quick) configure_quick_certificate ;;
        ip-acme|domain-acme) issue_acme_certificate "$acme_identifier" "$CERT_MODE" ;;
        existing) configure_existing_certificate "$source_cert" "$source_key" "$TLS_SNI" ;;
        selfsigned) generate_self_signed_certificate "$TLS_SNI" ;;
        *) false ;;
    esac || { rollback_transaction; return 1; }

    if ! save_installer_state || ! activate_server_config || ! generate_client_configs ||
        ! install_management_command || ! secure_files; then
        rollback_transaction; return 1
    fi
    commit_transaction || warn "请按上方路径人工删除旧配置快照。"
    cleanup_legacy_artifacts || warn "旧版辅助文件未能完整清理。"
    cleanup_failed_acme_attempt || warn "未能完整清理失败的 ACME 申请，相关资源已保留。"
    save_installer_state || warn "配置已生效，但安装器状态文件未能更新。"
    print_client_result
}

quick_install() {
    local allow_reinstall="${1:-0}"
    require_root || return 1
    managed_paths_are_safe || return 1
    installation_is_not_pending_uninstall || return 1
    if has_valid_installer_state && [[ -f "$CONFIG_FILE" && "$allow_reinstall" != "1" ]]; then
        install_management_command || return 1
        info "已有安装：配置保持不变，管理命令使用当前脚本 v${SCRIPT_VERSION}。从 GitHub 更新请运行 hy2 --update-script。"
        return 0
    fi
    prepare_runtime || return 1
    ensure_install_scope_safe || return 1
    FAILED_ACME_IDENTIFIER=""
    FAILED_ACME_CERT_OWNED="0"
    SERVER_ADDRESS="$PUBLIC_IP"; SERVER_PORT="443"; NODE_NAME="hy2"
    AUTH_PASSWORD="$(random_secret 32)" || return 1
    OBFS_PASSWORD="$(random_secret 32)" || return 1
    [[ -n "$AUTH_PASSWORD" && -n "$OBFS_PASSWORD" ]] || { error "无法生成安全随机密码。"; return 1; }
    TLS_SNI="$PUBLIC_IP"; TLS_INSECURE="0"; TLS_PIN_SHA256=""; ACME_CHALLENGE_PORT=""
    info "使用小白默认配置：UDP 443、随机双密码、可信 IP 证书优先、自动续期。"
    perform_install quick
}

prompt_value() {
    local prompt="$1" default="$2" answer
    read -r -p "$prompt [$default]: " answer || { error "输入已结束，操作已取消。"; return 1; }
    printf '%s' "${answer:-$default}"
}

prompt_port_settings() {
    while true; do
        SERVER_PORT="$(prompt_value "UDP 端口" "${SERVER_PORT:-443}")" || return 1
        valid_port "$SERVER_PORT" && return 0
        warn "端口必须是 1-65535。"
    done
}

prompt_certificate_strategy() {
    local choice domain cert key
    CERT_STRATEGY=""; CERT_SOURCE_FILE=""; KEY_SOURCE_FILE=""
    while true; do
        printf '\n证书方式：\n  1) 可信公网 IP 证书（推荐，无需域名）\n  2) 域名 ACME 证书\n  3) 使用现有系统可信证书\n  4) 自签名 + 指纹校验\n'
        read -r -p "请选择 [1]: " choice || return 1
        choice="${choice:-1}"
        case "$choice" in
            1) TLS_SNI="$PUBLIC_IP"; CERT_STRATEGY="ip-acme"; return 0 ;;
            2)
                read -r -p "已解析到本机公网 IP 的域名: " domain || return 1
                if valid_hostname "$domain"; then
                    SERVER_ADDRESS="$domain"; TLS_SNI="$domain"; CERT_STRATEGY="domain-acme"; return 0
                fi
                warn "域名格式无效。"
                ;;
            3)
                read -r -p "完整证书链路径: " cert || return 1
                read -r -p "私钥路径: " key || return 1
                read -r -p "证书中的域名或 IP [$SERVER_ADDRESS]: " domain || return 1
                TLS_SNI="${domain:-$SERVER_ADDRESS}"
                CERT_STRATEGY="existing"; CERT_SOURCE_FILE="$cert"; KEY_SOURCE_FILE="$key"; return 0
                ;;
            4) TLS_SNI="$SERVER_ADDRESS"; CERT_STRATEGY="selfsigned"; return 0 ;;
            *) warn "请输入 1-4。" ;;
        esac
    done
}

custom_install() {
    prepare_runtime || return 1
    ensure_install_scope_safe || return 1
    if [[ -f "$STATE_FILE" ]]; then
        read_current_config && server_settings_match || { error "请先核对安装记录和服务端配置，已停止覆盖。"; return 1; }
    else
        NODE_NAME="hy2"; SERVER_ADDRESS=""; SERVER_PORT="443"; AUTH_PASSWORD=""; OBFS_PASSWORD=""
    fi
    NODE_NAME="$(prompt_value "节点名称" "$NODE_NAME")" || return 1
    valid_secret "$NODE_NAME" || { error "名称须为 1-256 个字符且不含控制字符。"; return 1; }
    SERVER_ADDRESS="$(prompt_value "客户端连接地址" "${SERVER_ADDRESS:-$PUBLIC_IP}")" || return 1
    if ! valid_ip "$SERVER_ADDRESS" && ! valid_hostname "$SERVER_ADDRESS"; then
        error "连接地址既不是有效 IP，也不是有效域名。"; return 1
    fi
    prompt_port_settings || return 1
    AUTH_PASSWORD="$(prompt_value "认证密码（Enter 自动生成）" "${AUTH_PASSWORD:-$(random_secret 32)}")" || return 1
    OBFS_PASSWORD="$(prompt_value "混淆密码（Enter 自动生成）" "${OBFS_PASSWORD:-$(random_secret 32)}")" || return 1
    valid_secret "$AUTH_PASSWORD" && valid_secret "$OBFS_PASSWORD" || { error "密码必须为 1-256 个字符，且不能包含控制字符。"; return 1; }
    prompt_certificate_strategy || return 1
    perform_install "$CERT_STRATEGY" "$CERT_SOURCE_FILE" "$KEY_SOURCE_FILE"
}

show_config() {
    if ! read_current_config; then error "尚未安装或配置不完整。"; return 1; fi
    check_export_source || return 1
    client_settings_match || { error "分享链接或客户端配置缺失或已过期，请在配置与分享中选择 2 重新生成。"; return 1; }
    printf '\nHysteria 2 配置\n'
    printf '  状态：%s\n' "$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || printf 'unknown')"
    printf '  地址：%s\n' "$(client_server_value)"
    printf '  证书：%s\n' "$CERT_MODE"
    printf '  SNI：%s\n' "$TLS_SNI"
    if [[ "$CERT_MODE" == ip-acme || "$CERT_MODE" == domain-acme ]]; then
        printf '  证书验证：%s%s\n' "$ACME_CHALLENGE_METHOD" "${ACME_WEBROOT:+（$ACME_WEBROOT）}"
    fi
    printf '  认证密码：%s\n' "$AUTH_PASSWORD"
    printf '  混淆密码：%s\n' "$OBFS_PASSWORD"
    printf '  节点名称：%s\n' "$NODE_NAME"
    printf '  分享链接：%s\n' "$(client_share_url)"
    printf '  SOCKS5：%s\n' "$CLIENT_DIR/hy-client.yaml"
    printf '  原生 TUN：%s\n' "$CLIENT_DIR/hy-client-tun.yaml"
    [[ "$TLS_INSECURE" == "1" ]] && warn_selfsigned_client
    return 0
}

config_menu() {
    local choice
    printf '\n1) 查看配置与分享链接  2) 重新生成客户端配置  0) 返回\n'
    read -r -p "请选择 [1]: " choice || return 0
    case "${choice:-1}" in
        1) show_config ;;
        2)
            read_current_config || { error "尚未安装或配置不完整。"; return 1; }
            check_export_source || return 1
            generate_client_configs || { error "客户端配置生成失败。"; return 1; }
            success "客户端配置已重新生成。"
            ;;
        0) return 0 ;;
        *) warn "无效选项，请输入 0-2。" ;;
    esac
}

diagnose() {
    local failures=0 cert_end current_version
    require_root || return 1
    printf 'Hysteria 2 诊断（脚本 %s）\n' "$SCRIPT_VERSION"
    if [[ -x "$HYSTERIA_BIN" ]]; then
        if current_version="$(hysteria_core_version)"; then
            if version_at_least "$current_version" "$MIN_SAFE_CORE_VERSION"; then
                printf '[OK] 内核：v%s（安全下限 v%s）\n' "$current_version" "$MIN_SAFE_CORE_VERSION"
            else
                printf '[FAIL] 内核 v%s 低于安全下限 v%s，请立即更新\n' "$current_version" "$MIN_SAFE_CORE_VERSION"
                failures=$((failures + 1))
            fi
        else
            printf '[FAIL] 无法识别 Hysteria 内核版本\n'; failures=$((failures + 1))
        fi
    else
        printf '[FAIL] 未找到 Hysteria 内核：%s\n' "$HYSTERIA_BIN"; failures=$((failures + 1))
    fi
    if read_current_config; then
        if [[ ! -f "$STATE_FILE" ]]; then
            printf '[WARN] 旧版配置缺少安装记录，无法独立比对服务端参数和历史指纹\n'
        elif server_settings_match; then
            printf '[OK] 端口、认证、混淆和证书路径与安装记录一致\n'
        else
            printf '[FAIL] 服务端配置与安装记录不一致，请核对后再导出\n'; failures=$((failures + 1))
        fi
        if client_settings_match; then
            printf '[OK] 分享链接和两份 YAML 的连接参数与读取的配置一致\n'
        else
            printf '[FAIL] 客户端文件缺失或连接参数不一致，确认服务端配置后请重新生成\n'; failures=$((failures + 1))
        fi
    else
        printf '[FAIL] 配置或安装记录读取失败，已停止依赖这些参数的检查\n'; return 1
    fi
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        printf '[OK] 服务正在运行\n'
    else
        printf '[FAIL] 服务未运行\n'; failures=$((failures + 1))
        journalctl -u "$SERVICE_NAME" -n 15 --no-pager 2>/dev/null || true
    fi
    if ss -H -lun 2>/dev/null | grep -Eq ":${SERVER_PORT}([[:space:]]|$)"; then
        printf '[OK] 检测到 UDP 监听\n'
    else
        printf '[WARN] 未检测到 UDP %s 监听，请结合服务日志确认\n' "$SERVER_PORT"
    fi
    if [[ -f "$CURRENT_CERT_FILE" && -f "$CURRENT_KEY_FILE" ]] && validate_certificate_pair "$CURRENT_CERT_FILE" "$CURRENT_KEY_FILE" "$TLS_SNI"; then
        cert_end="$(openssl x509 -in "$CURRENT_CERT_FILE" -noout -enddate 2>/dev/null | cut -d= -f2-)"
        printf '[OK] 证书、私钥及 SAN 匹配；到期：%s\n' "$cert_end"
        warn_certificate_client_compatibility "$CURRENT_CERT_FILE"
    else
        printf '[FAIL] 证书检查失败\n'; failures=$((failures + 1))
    fi
    if [[ "$TLS_INSECURE" == "1" ]]; then
        if ! certificate_pin_matches; then
            printf '[FAIL] 自签名证书指纹不匹配或无法读取，请核实证书来源\n'; failures=$((failures + 1))
        elif [[ -f "$STATE_FILE" ]]; then
            printf '[OK] 当前证书 SHA-256 指纹与安装记录一致\n'
        fi
        warn_selfsigned_client
    else
        if certificate_is_system_trusted "$CURRENT_CERT_FILE"; then
            printf '[OK] 客户端使用系统信任链验证证书\n'
        else
            printf '[FAIL] 证书链未通过系统信任校验\n'; failures=$((failures + 1))
        fi
    fi
    if [[ "$CERT_MODE" == "ip-acme" || "$CERT_MODE" == "domain-acme" ]]; then
        if acme_has_certificate "$TLS_SNI"; then
            if acme_deployment_matches "$TLS_SNI"; then
                printf '[OK] ACME 续期订单的证书与私钥部署路径正确\n'
            else
                printf '[FAIL] ACME 续期部署路径缺失或指向其他位置，请核对订单\n'; failures=$((failures + 1))
            fi
            if [[ -z "$(acme_config_value "$TLS_SNI" Le_ReloadCmd)" ]]; then
                printf '[WARN] 订单未记录续期重载命令，请确认服务如何加载新证书\n'
            fi
            if ! openssl x509 -in "$CURRENT_CERT_FILE" -checkend 86400 -noout >/dev/null 2>&1; then
                printf '[WARN] 证书剩余不足 24 小时或无法检查，请立即核对续期日志\n'
            fi
        else
            printf '[FAIL] 未找到当前证书的 ACME 续期配置\n'; failures=$((failures + 1))
        fi
        if acme_cron_present; then
            printf '[OK] ACME 定时续期任务存在\n'
        else
            printf '[FAIL] 未找到 ACME 定时续期任务\n'; failures=$((failures + 1))
        fi
        if systemctl is-active --quiet cron.service 2>/dev/null || systemctl is-active --quiet crond.service 2>/dev/null; then
            printf '[OK] cron 服务运行中\n'
        else
            printf '[FAIL] cron 服务未运行，续期任务不会执行\n'; failures=$((failures + 1))
        fi
        diagnose_acme_challenge || failures=$((failures + 1))
    fi
    if [[ "$CERT_MODE" == "existing" ]]; then
        printf '[WARN] 当前证书是一次性导入副本；源证书续期后需重新导入\n'
        if ! openssl x509 -in "$CURRENT_CERT_FILE" -checkend 2592000 -noout >/dev/null 2>&1; then
            printf '[WARN] 导入证书将在 30 天内到期\n'
        fi
    fi
    if client_tun_excludes_server; then
        printf '[OK] TUN 配置已排除服务器连接 IP，避免代理回环\n'
    else
        printf '[WARN] TUN 配置未发现服务器 IP 排除项，请重新生成客户端配置\n'
    fi
    printf '[INFO] 脚本不修改本机防火墙；请自行放行 UDP %s%s\n' "$SERVER_PORT" "${ACME_CHALLENGE_PORT:+，TCP $ACME_CHALLENGE_PORT}"
    if ((failures == 0)); then success "本机检查未发现阻断项。云安全组、运营商 UDP 和客户端行为需在实机验证。"; else error "发现 $failures 个本机问题。"; return 1; fi
}

service_menu() {
    local choice
    printf '\n1) 启动  2) 停止  3) 重启  4) 状态  5) 实时日志  0) 返回\n'
    read -r -p "请选择: " choice || return 0
    case "$choice" in
        1) systemctl start "$SERVICE_NAME" && success "服务已启动。" ;;
        2) systemctl stop "$SERVICE_NAME" && success "服务已停止。" ;;
        3) systemctl restart "$SERVICE_NAME" && success "服务已重启。" ;;
        4) systemctl status "$SERVICE_NAME" --no-pager ;;
        5) journalctl -u "$SERVICE_NAME" -f ;;
        0|"") return 0 ;;
        *) warn "无效选项。" ;;
    esac
}

update_core() {
    require_root || return 1
    detect_os || return 1
    install_dependencies || return 1
    read_current_config || { error "尚未安装。"; return 1; }
    check_udp_port_available || return 1
    begin_transaction || return 1
    if ! install_hysteria_core || ! ensure_service_unit || ! systemctl restart "$SERVICE_NAME" || ! check_service_health; then
        rollback_transaction; return 1
    fi
    commit_transaction || warn "请按上方路径人工删除旧内核快照。"
    success "内核已更新，服务运行正常。"
}

remove_acme_assets() {
    local identifier="$1"
    if [[ "$CERT_MODE" == "ip-acme" || "$CERT_MODE" == "domain-acme" ]]; then
        if [[ "$ACME_CERT_OWNED" == "1" ]]; then
            remove_acme_order_if_owned "$identifier" "$ACME_CERT_OWNED" || return 1
            ACME_CERT_OWNED=0
        else
            warn "当前 ACME 证书订单不是本脚本创建的，已保留：$identifier"
        fi
    fi
    cleanup_owned_acme_client
}

remove_managed_data_files() {
    rm -f "$CONFIG_FILE" "$CERT_FILE" "$KEY_FILE" || return 1
    if [[ -d "$BACKUP_DIR" ]]; then
        find "$BACKUP_DIR" -maxdepth 1 -type f -name 'config-*.yaml' -delete || return 1
        remove_empty_directory "$BACKUP_DIR" || return 1
    fi
    rm -f "$CLIENT_DIR/url.txt" "$CLIENT_DIR/hy-client.yaml" "$CLIENT_DIR/hy-client-tun.yaml" "$CLIENT_DIR/hy-client.json" || return 1
    remove_empty_directory "$CLIENT_DIR"
}

remove_empty_directory() {
    local path="$1" remaining
    [[ -d "$path" ]] || return 0
    rmdir "$path" 2>/dev/null && return 0
    remaining="$(find "$path" -mindepth 1 -maxdepth 1 -print -quit)" || return 1
    if [[ -n "$remaining" ]]; then
        warn "目录中仍有其他文件，已保留：$path"
        return 0
    fi
    error "无法删除空目录：$path"
    return 1
}

uninstall_hysteria() {
    local confirmation
    require_root || return 1
    managed_paths_are_safe || { error "检测到托管路径为符号链接或指向预期目录之外，已拒绝卸载。"; return 1; }
    has_valid_installer_state || { error "未找到本脚本的有效安装状态，拒绝删除可能由其他方式创建的 Hysteria。"; return 1; }
    load_installer_state || { error "安装状态不完整或字段无效，已停止卸载。"; return 1; }
    printf '将删除本脚本管理的服务、配置、客户端文件和内核；不会修改任何防火墙规则。\n'
    read -r -p "请输入 UNINSTALL 确认: " confirmation || { warn "输入已结束，已取消。"; return 0; }
    [[ "$confirmation" == "UNINSTALL" ]] || { warn "已取消。"; return 0; }

    UNINSTALL_PENDING="1"
    save_installer_state || { error "无法保存卸载状态，已停止操作。"; return 1; }
    if [[ -f "$SERVICE_FILE" ]]; then
        systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1 || { error "无法停止并禁用服务，已停止卸载。"; return 1; }
    elif systemctl is-active --quiet "$SERVICE_NAME"; then
        systemctl stop "$SERVICE_NAME" || return 1
    fi
    cleanup_legacy_artifacts || { error "旧版辅助文件清理失败；可重新运行 --uninstall。"; return 1; }
    remove_acme_assets "$TLS_SNI" || { error "ACME 清理失败，相关文件与安装状态已保留；可重新运行 --uninstall。"; return 1; }
    save_installer_state || { error "无法保存 ACME 清理进度，请重新运行 --uninstall。"; return 1; }
    rm -f "$SERVICE_FILE" || return 1
    if [[ "$HYSTERIA_CORE_OWNED" == "1" ]]; then
        rm -f "$SERVICE_TEMPLATE_FILE" "$HYSTERIA_BIN" || return 1
    else
        warn "Hysteria 内核在首次安装前已存在，已保留内核与官方模板服务。"
    fi
    systemctl daemon-reload >/dev/null 2>&1 || return 1
    remove_managed_data_files || return 1
    if [[ "$HYSTERIA_USER_OWNED" == "1" ]]; then
        if id hysteria >/dev/null 2>&1 && ! userdel hysteria >/dev/null 2>&1; then
            error "hysteria 用户仍被占用，未删除其主目录；请处理后重新运行 --uninstall。"
            return 1
        elif [[ -d "$HYSTERIA_HOME_DIR" ]]; then
            safe_remove_tree "$HYSTERIA_HOME_DIR" || return 1
        fi
    fi
    rm -f "$MANAGEMENT_BIN" || { error "管理命令删除失败，安装状态已保留。"; return 1; }
    rm -f "$STATE_FILE" || { error "状态文件删除失败，请重新下载脚本运行 --uninstall 完成清理。"; return 1; }
    if ! remove_empty_directory "$CONFIG_DIR"; then
        # Keep ownership records available if final directory removal failed.
        save_installer_state || error "无法恢复安装状态，请人工检查：$CONFIG_DIR"
        return 1
    fi
    success "卸载完成。未修改任何防火墙规则，也不会删除其他 ACME 证书。"
}

print_header() {
    printf '%bHysteria 2 小白一键脚本%b  v%s\n' "$C_BLUE" "$C_RESET" "$SCRIPT_VERSION"
}

main_menu() {
    local choice default_choice
    require_root || return 1
    while true; do
        print_header
        if [[ -f "$CONFIG_FILE" ]]; then default_choice=3; else default_choice=2; fi
        cat <<'EOF'
  1) 更新脚本
  2) 自定义安装 / 修改
  3) 配置与分享
  4) 服务管理
  5) 本机诊断
  6) 更新 Hysteria 内核
  7) 安全卸载
  0) 退出
EOF
        read -r -p "请选择 [${default_choice}]: " choice || return 0
        choice="${choice:-$default_choice}"
        case "$choice" in
            1) if update_script; then return 0; fi ;;
            2) custom_install || true ;;
            3) config_menu || true ;;
            4) service_menu || true ;;
            5) diagnose || true ;;
            6) update_core || true ;;
            7) uninstall_hysteria || true ;;
            0) return 0 ;;
            *) warn "无效选项，请输入 0-7。" ;;
        esac
        printf '\n'
    done
}

print_help() {
    cat <<EOF
用法：bash hysteria.sh [选项]
  --install       全自动安装；已有安装仅将当前脚本安装为管理命令
  --update-script 从 GitHub 更新管理脚本，保留节点配置
  --reinstall     明确重装并轮换认证与混淆密码
  --diagnose      本机诊断
  --uninstall     安全卸载（仍需输入 UNINSTALL）
  --version       显示版本
  --help          显示帮助
EOF
}

main() {
    case "${1:-}" in
        --install|--update-script|--reinstall|--diagnose|--uninstall|"")
            require_root || return 1
            acquire_operation_lock || return 1
            ;;
    esac
    case "${1:-}" in
        --install) quick_install 0 ;;
        --update-script) update_script ;;
        --reinstall) quick_install 1 ;;
        --diagnose) diagnose ;;
        --uninstall) uninstall_hysteria ;;
        --version) printf '%s\n' "$SCRIPT_VERSION" ;;
        --help|-h) print_help ;;
        "") main_menu ;;
        *) error "未知选项：$1"; print_help; return 2 ;;
    esac
}

if [[ "${HY2_TEST_MODE:-0}" == "1" ]] && ! test_paths_are_safe; then
    error "测试模式需要 HY2_TEST_ROOT 指向 /tmp/hy2-tests.* 临时目录，所有托管路径必须位于该目录内。"
    return 1 2>/dev/null || exit 1
fi

if [[ -z "${BASH_SOURCE[0]:-}" ]]; then
    error "不支持通过管道或标准输入运行安装脚本。请先下载为 hysteria.sh，再运行 sudo bash hysteria.sh --install。"
    exit 2
elif [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
