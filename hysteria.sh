#!/usr/bin/env bash
# Hysteria 2 and AnyTLS for personal Linux VPS.

set -o pipefail
umask 077

readonly SCRIPT_VERSION="2.4.7"
readonly ANYTLS_CORE_VERSION="1.14.12"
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
else
    CONFIG_DIR="/etc/hysteria"; CONFIG_FILE="/etc/hysteria/config.yaml"
    STATE_FILE="/etc/hysteria/installer-state.conf"
    CERT_FILE="/etc/hysteria/server.crt"; KEY_FILE="/etc/hysteria/server.key"
    CLIENT_DIR="/root/hy"; BACKUP_DIR="/etc/hysteria/backups"
    HYSTERIA_BIN="/usr/local/bin/hysteria"; MANAGEMENT_BIN="/usr/bin/hy2"
    SERVICE_NAME="hysteria-server.service"; SERVICE_FILE="/etc/systemd/system/hysteria-server.service"
    SERVICE_TEMPLATE_FILE="/etc/systemd/system/hysteria-server@.service"
    ACME_HOME="/root/.acme.sh"
fi
CURRENT_CERT_FILE="$CERT_FILE"
CURRENT_KEY_FILE="$KEY_FILE"
ANY_DIR="${CONFIG_DIR%/*}/hy2-anytls"
ANY_STATE="$ANY_DIR/state.conf"
ANY_UNIT="${SERVICE_FILE%/*}/hy2-anytls.service"
ANY_SERVICE="hy2-anytls.service"
ANY_BIN="${HYSTERIA_BIN%/*}/hy2-sing-box"
ANY_LINK="$CLIENT_DIR/anytls.txt"
ANY_HOST=""; ANY_PORT=""; ANY_PASS=""; ANY_CERT=""; ANY_KEY=""
ANY_VERSION=""; ANY_DIGEST=""; ANY_PADDING=default
HY_CERT_SOURCE=""; HY_KEY_SOURCE=""
WATCH_SERVICE="hy2-cert-watch.service"
WATCH_TIMER="hy2-cert-watch.timer"
WATCH_UNIT="${SERVICE_FILE%/*}/$WATCH_SERVICE"
WATCH_SCHEDULE="${SERVICE_FILE%/*}/$WATCH_TIMER"
RENEW_STAMP="$CONFIG_DIR/cert-renew-attempt"
readonly UDP_TARGET=16777216
UDP_TRIAL=/run/hy2-udp-trial.conf
if [[ "${HY2_TEST_MODE:-0}" == 1 ]]; then UDP_TRIAL="${HY2_TEST_ROOT:-}/hy2-udp-trial.conf"; fi
# Hysteria reads the files on handshake. Let the existing timer service check
# both live certificates promptly, without reentering an installer-held lock.
readonly ACME_HOT_HOOK='if systemctl is-active --quiet hy2-cert-watch.timer && flock -n /run/hy2-installer.lock true; then systemctl --no-block start hy2-cert-watch.service; fi'

PUBLIC_IP=""
SERVER_ADDRESS=""
NODE_NAME="hy2"
SERVER_PORT="443"
AUTH_PASSWORD=""
OBFS_PASSWORD=""
OBFS_TYPE=salamander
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
    local output line version=""
    local prefix='^[[:blank:]]*(Version:|Hysteria 2 version)[[:blank:]]*(.*)$'
    local release='^(app/)?v?([0-9]+\.[0-9]+\.[0-9]+)(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?[[:space:]]*$'
    output="$("$HYSTERIA_BIN" version 2>/dev/null)" || return 1
    # 多行输出还含工具链和依赖版本。只接受唯一的版本字段，允许构建信息，拒绝预发布版。
    while IFS= read -r line; do
        [[ "$line" =~ $prefix ]] || continue
        line="${BASH_REMATCH[2]}"
        [[ -z "$version" && "$line" =~ $release ]] || return 1
        version="${BASH_REMATCH[2]}"
    done <<<"$output"
    [[ -n "$version" ]] || return 1
    printf '%s' "$version"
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

# A certificate may outlive either service. Never infer standalone mode from
# a missing Hy2 YAML: that could turn a damaged installation into a new one.
any_only() {
    [[ -f "$STATE_FILE" && ! -L "$STATE_FILE" && "$(state_get profile)" == anytls ]]
}

managed_config() {
    if any_only; then
        managed_paths_are_safe && installation_is_not_pending_uninstall &&
            load_installer_state && any_load || { error "请核对 AnyTLS 安装记录和证书来源。"; return 1; }
    else
        checked_config
    fi
}
test_paths_are_safe() {
    local root="${HY2_TEST_ROOT:-}" path resolved
    [[ "$root" == /tmp/hy2-tests.* && -d "$root" && ! -L "$root" ]] || return 1
    [[ "$(readlink -m -- "$root")" == "$root" ]] || return 1
    for path in "$CONFIG_DIR" "$CONFIG_FILE" "$STATE_FILE" "$CERT_FILE" "$KEY_FILE" \
        "$CLIENT_DIR" "$BACKUP_DIR" "$HYSTERIA_BIN" "$MANAGEMENT_BIN" "$SERVICE_FILE" \
        "$SERVICE_TEMPLATE_FILE" "$ACME_HOME" \
        "$ANY_DIR" "$ANY_UNIT" "$ANY_BIN" "$ANY_LINK" "$WATCH_UNIT" "$WATCH_SCHEDULE"; do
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
        "$CLIENT_DIR/url.txt" "$CLIENT_DIR/hy-client.yaml" "$CLIENT_DIR/hy-client-tun.yaml" "$RENEW_STAMP"; do
        [[ ! -L "$path" ]] || return 1
    done
}
is_safe_tree_path() {
    local target="$1" resolved
    case "$target" in
        "$CONFIG_DIR"|"$CLIENT_DIR"|"$BACKUP_DIR"|"$ACME_HOME"|/tmp/hy2-transaction.*|/tmp/hy2-certcheck.*) ;;
        "$HYSTERIA_BIN".txn.??????|"$ANY_BIN".txn.??????) [[ "$target" == "$TRANSACTION_DIR" ]] || return 1 ;;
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
        # 拒绝 010 这类带前导零的八位组：部分工具会按八进制解释。
        [[ "$part" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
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

    [[ "$ip" != *:::* && "$ip" != *[^:]: ]] || return 1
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
    # 避免格式错误的 IPv4 在 IP 检查失败后被当作域名接受。
    [[ ! "$name" =~ ^[0-9.]+$ ]] || return 1
    [[ ${#name} -le 253 && "$name" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]
}
valid_port() { [[ "$1" =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }
valid_secret() {
    [[ -n "$1" && ${#1} -le 256 && "$1" != *[[:cntrl:]]* ]]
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
    [[ ! -L "$target" && ( ! -e "$target" || -f "$target" ) ]] || return 1
    mkdir -p -- "${target%/*}" || return 1
    temp="$(mktemp -- "$target.new.XXXXXX")" || return 1
    install -m "$mode" -o "$owner" -g "$group" -- "$source" "$temp" &&
        mv -fT -- "$temp" "$target" || { rm -f -- "$temp"; return 1; }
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
    for cmd in curl openssl awk sed grep ss od tr head sort readlink; do
        has_cmd "$cmd" || missing+=("$cmd")
    done
    ((${#missing[@]} == 0)) && return 0
    info "安装基础依赖：${missing[*]}"
    if [[ "$PACKAGE_FAMILY" == "apt" ]]; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -y || return 1
        apt-get install -y curl ca-certificates openssl iproute2 gawk sed grep coreutils || return 1
    else
        local manager="dnf"; has_cmd dnf || manager="yum"
        "$manager" install -y curl ca-certificates openssl iproute gawk sed grep coreutils || return 1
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

# Preserve the exact unit contents so existing AnyTLS installations keep
# passing the on-disk configuration comparison after a script-only update.
render_service_unit() {
    local description command protection
    if [[ "$1" == "$ANY_SERVICE" ]]; then
        printf '%s\n' '# Managed by hy2-anytls-v1'
        description='AnyTLS for hy2 (sing-box)'
        command="WorkingDirectory=$ANY_DIR
ExecStart=$ANY_BIN run -c $ANY_DIR/config.json"
        protection="InaccessiblePaths=-$CONFIG_DIR
UMask=0077"
    else
        description="Hysteria 2 Server
Documentation=https://v2.hysteria.network/"
        command="ExecStart=$HYSTERIA_BIN server -c $CONFIG_FILE
WorkingDirectory=$CONFIG_DIR"
        protection="ReadOnlyPaths=$CONFIG_DIR"
    fi
    cat <<EOF
[Unit]
Description=$description
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=hysteria
Group=hysteria
$command
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
$protection

[Install]
WantedBy=multi-user.target
EOF
}

ensure_service_unit() {
    ensure_hysteria_user || return 1
    mkdir -p "$CONFIG_DIR" || return 1
    render_service_unit "$SERVICE_NAME" >"${SERVICE_FILE}.new" || return 1
    [[ -s "${SERVICE_FILE}.new" ]] || return 1
    chmod 644 "${SERVICE_FILE}.new" || return 1
    mv -f "${SERVICE_FILE}.new" "$SERVICE_FILE" || return 1
    if has_cmd restorecon; then restorecon -F "$SERVICE_FILE" >/dev/null 2>&1 || true; fi
    systemctl daemon-reload || return 1
    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
}

secure_files() {
    local file
    mkdir -p "$CONFIG_DIR" "$CLIENT_DIR" "$BACKUP_DIR" || return 1
    chown root:hysteria "$CONFIG_DIR" "$BACKUP_DIR" || return 1
    chown root:root "$CLIENT_DIR" || return 1
    chmod 750 "$CONFIG_DIR" "$BACKUP_DIR" || return 1
    chmod 700 "$CLIENT_DIR" || return 1
    for file in "$CONFIG_FILE" "$CERT_FILE" "$KEY_FILE"; do
        [[ ! -f "$file" ]] || { chown root:hysteria "$file" && chmod 640 "$file"; } || return 1
    done
    if [[ -f "$STATE_FILE" ]]; then chmod 600 "$STATE_FILE" || return 1; fi
    for file in "$CLIENT_DIR/url.txt" "$CLIENT_DIR/hy-client.yaml" "$CLIENT_DIR/hy-client-tun.yaml"; do
        [[ ! -f "$file" ]] || { chown root:root "$file" && chmod 600 "$file"; } || return 1
    done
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

snapshot_order() {
    local label="$1" identifier="$2" path=""
    if [[ -n "$identifier" ]]; then path="$(acme_order_path "$identifier")" || return 1; fi
    snapshot_path "$label" "$path" &&
        printf '%s_path=%s\n' "$label" "$path" >>"$TRANSACTION_DIR/manifest"
}

begin_transaction() {
    local identifier="${1:-}" previous_identifier="${2:-}"
    [[ "$TRANSACTION_ACTIVE" == "0" ]] || return 1
    managed_paths_are_safe || return 1
    # A retained failed-rollback snapshot must not be overwritten by a new operation.
    [[ -z "$TRANSACTION_DIR" ]] || { error "请先处理保留的快照：$TRANSACTION_DIR"; return 1; }
    TRANSACTION_ACME_CLIENT_CREATED="0"
    TRANSACTION_SNAPSHOTTING="1"
    TRANSACTION_DIR="$(mktemp -d /tmp/hy2-transaction.XXXXXX)" || { TRANSACTION_SNAPSHOTTING="0"; return 1; }
    if [[ "$previous_identifier" == "$identifier" ]]; then previous_identifier=""; fi
    snapshot_path config_dir "$CONFIG_DIR" &&
        snapshot_path client_dir "$CLIENT_DIR" &&
        snapshot_path service_file "$SERVICE_FILE" &&
        snapshot_path service_template_file "$SERVICE_TEMPLATE_FILE" &&
        snapshot_path management_bin "$MANAGEMENT_BIN" &&
        snapshot_path hysteria_bin "$HYSTERIA_BIN" &&
        snapshot_order acme_order "$identifier" &&
        snapshot_order previous_acme_order "$previous_identifier" || { abort_transaction_snapshot; return 1; }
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
    for label in config_dir client_dir service_file service_template_file management_bin hysteria_bin acme_order previous_acme_order; do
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
    if [[ "${TRANSACTION_ANY_ONLY:-0}" == 0 ]]; then systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true; fi
    restore_snapshot_path config_dir "$CONFIG_DIR" || rollback_failed=1
    restore_snapshot_path client_dir "$CLIENT_DIR" || rollback_failed=1
    restore_snapshot_path management_bin "$MANAGEMENT_BIN" || rollback_failed=1
    if [[ "${TRANSACTION_ANY_ONLY:-0}" == 0 ]]; then
        restore_snapshot_path service_file "$SERVICE_FILE" || rollback_failed=1
        restore_snapshot_path service_template_file "$SERVICE_TEMPLATE_FILE" || rollback_failed=1
        restore_snapshot_path hysteria_bin "$HYSTERIA_BIN" || rollback_failed=1
    fi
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
    if [[ "$(state_get_from "$TRANSACTION_DIR/manifest" hysteria_user 2>/dev/null || printf '0')" == "0" ]] && id hysteria >/dev/null 2>&1; then
        userdel hysteria >/dev/null 2>&1 || rollback_failed=1
    fi
    systemctl daemon-reload >/dev/null 2>&1 || rollback_failed=1
    if [[ "${TRANSACTION_ANY_ONLY:-0}" == 0 && -f "$SERVICE_FILE" ]]; then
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

# Both protocols accept an unused port during installation. A live check
# additionally requires every listener to belong to the managed MainPID.
check_listener() {
    local proto="$1" port="$2" unit="$3" required="$4" flags="-lunp" listeners pid line pids
    [[ "$proto" == TCP ]] && flags="-ltnp"
    listeners="$(ss -H "$flags" "sport = :$port" 2>/dev/null)" ||
        { error "无法检查 $proto $port 的占用情况。"; return 1; }
    if [[ -z "$listeners" ]]; then
        [[ "$required" == 0 ]] || { error "未检测到 $proto $port 监听。"; return 1; }
        return 0
    fi
    if [[ "$proto" == UDP ]]; then has_valid_installer_state || unit=""
    else any_installed || unit=""; fi
    pid=""
    if [[ -n "$unit" ]]; then pid="$(systemctl show "$unit" -p MainPID --value 2>/dev/null)" || pid=""; fi
    while IFS= read -r line; do
        pids="$(grep -oE 'pid=[0-9]+' <<<"$line" | sort -u)" || pids=""
        if [[ ! "$pid" =~ ^[1-9][0-9]*$ || "$pids" != "pid=$pid" ]]; then
            error "$proto $port 已被其他进程占用或无法确认归属。"; return 1
        fi
    done <<<"$listeners"
}

check_udp_port_available() { check_listener UDP "$SERVER_PORT" "$SERVICE_NAME" "${1:-0}"; }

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

install_acme_package() {
    local manager=dnf
    if [[ "$PACKAGE_FAMILY" == apt ]]; then
        apt-get update -y && apt-get install -y "$1"
    else
        has_cmd dnf || manager=yum
        "$manager" install -y "${2:-$1}"
    fi
}

ensure_cron_available() {
    if ! has_cmd crontab; then
        info "安装证书自动续期所需的 cron。"
        install_acme_package cron cronie || return 1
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

ensure_standalone_http() {
    has_cmd socat && return 0
    # 新版 acme.sh 也能用 Python 提供 HTTP-01 验证，旧版域名订单仍可能依赖 socat。
    if has_cmd python3 && check_acme_version 2>/dev/null; then return 0; fi
    info "安装 TCP 80 独立验证所需的 socat。"
    install_acme_package socat && has_cmd socat || die "未能安装 socat，无法进行 TCP 80 独立验证。"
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
    openssl pkey -in "$key" -passin pass: -noout >/dev/null 2>&1 || { error "无法读取私钥，请使用未加密的 PEM 文件：$key"; return 1; }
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

acme_busy() {
    grep -Fzxq -- "$ACME_HOME/acme.sh" /proc/[0-9]*/cmdline 2>/dev/null
}

# Compare only our two literal commands. Never decode or evaluate a hook.
acme_encoded_hook() {
    local encoded
    encoded="$(printf '%s' "$1" | openssl base64 -A)" && [[ -n "$encoded" ]] || return 1
    printf '__ACME_BASE64__START_%s__ACME_BASE64__END_' "$encoded"
}

acme_hook_kind() {
    local value="$1" legacy="systemctl try-restart $SERVICE_NAME"
    if [[ -z "$value" ]]; then printf missing
    elif [[ "$value" == "$legacy" || "$value" == "$(acme_encoded_hook "$legacy")" ]]; then printf legacy
    elif [[ "$value" == "$ACME_HOT_HOOK" || "$value" == "$(acme_encoded_hook "$ACME_HOT_HOOK")" ]]; then printf hot
    else printf custom; fi
}

describe_acme_hook() {
    case "$(acme_hook_kind "$(acme_config_value "$TLS_SNI" Le_ReloadCmd 2>/dev/null || true)")" in
        hot) info "新连接会加载更新后的证书。定时维护开启时，续期后还会触发一次检查。" ;;
        legacy) warn "续期指令仍会重启 Hy2。本脚本创建的订单可执行 hy2 --cert-watch enable 迁移。" ;;
        missing) warn "未确认续期后指令，请核实原签发工具。" ;;
        *) info "保留自定义的续期指令，是否重启由原指令决定。" ;;
    esac
}

# Using --install-cert to change one setting would rewrite the live key and
# chain. Replace precisely one known setting, only on a matching owned order.
update_owned_hook() (
    local desired="$1" dir conf tmp value current replacement field
    if [[ "$ACME_CERT_OWNED" != 1 || ( "$CERT_MODE" != ip-acme && "$CERT_MODE" != domain-acme ) ]]; then
        if [[ "$desired" == legacy ]]; then error "没有本脚本管理的 ACME 订单。"; return 1; fi
        if [[ "$CERT_MODE" == *-acme ]]; then info "外部 ACME 订单的续期指令保持不变。"; fi
        return 0
    fi
    dir="$(acme_order_path "$TLS_SNI")" || return 1
    conf="$dir/$TLS_SNI.conf"
    [[ -f "$conf" && ! -L "$conf" && -O "$conf" && "$(stat -c %h "$conf")" == 1 ]] || return 1
    tmp="$(mktemp -d "$dir/.hy2-hook.XXXXXX")" || return 1
    trap 'rm -f -- "$tmp/original" "$tmp/updated"; rmdir -- "$tmp"' EXIT
    trap 'exit 130' INT TERM
    cp -p -- "$conf" "$tmp/original" || return 1
    for field in Le_Domain Le_RealKeyPath Le_RealFullChainPath Le_ReloadCmd; do
        [[ "$(grep -c "^$field=" "$tmp/original")" == 1 ]] || return 1
    done
    [[ "$(acme_config_value "$TLS_SNI" Le_Domain)" == "$TLS_SNI" ]] && acme_deployment_matches "$TLS_SNI" || return 1
    for field in Le_RealCertPath Le_RealCACertPath; do
        if ! awk -v field="$field" -v empty="$field=''" 'index($0,field "=")==1 && $0!=empty {exit 1}' "$tmp/original"; then
            warn "订单还部署到其他路径，已保留原指令。"; return 1
        fi
    done
    value="$(acme_config_value "$TLS_SNI" Le_ReloadCmd)" || return 1
    current="$(acme_hook_kind "$value")"
    if [[ "$current" == "$desired" ]]; then describe_acme_hook; return 0; fi
    if [[ "$current" != legacy && "$current" != hot ]]; then
        describe_acme_hook
        [[ "$desired" == hot ]]; return
    fi
    if [[ "$desired" == hot ]]; then replacement="$ACME_HOT_HOOK"
    else replacement="systemctl try-restart $SERVICE_NAME"; fi
    replacement="$(acme_encoded_hook "$replacement")" || return 1
    if acme_busy; then warn "acme.sh 正在运行，暂缓更新续期指令。"; return 1; fi
    cp -p -- "$tmp/original" "$tmp/updated" &&
        awk -v old="Le_ReloadCmd='$value'" -v new="Le_ReloadCmd='$replacement'" '
            $0 == old { $0=new; n++ } { print } END { if (n!=1) exit 1 }
        ' "$tmp/original" >"$tmp/updated" || return 1
    ! acme_busy && [[ ! -L "$conf" ]] && cmp -s "$conf" "$tmp/original" &&
        mv -fT -- "$tmp/updated" "$conf" || return 1
    describe_acme_hook
)

recorded_order() {
    [[ "$(state_get cert_mode 2>/dev/null)" == "$1" && "$(state_get tls_sni 2>/dev/null)" == "$2" ]]
}

issue_acme_certificate() {
    local identifier="$1" mode="$2" order_preexisting=0 recorded=0 order_path acme=("$ACME_HOME/acme.sh") challenge_args=()
    FAILED_ACME_CERT_OWNED="0"
    ensure_cron_available || return 1
    install_acme_client || return 1
    if [[ "$mode" == "ip-acme" ]]; then check_acme_version || return 1; fi
    order_path="$(acme_order_path "$identifier")" || return 1
    [[ ! -f "$order_path/$identifier.conf" ]] || order_preexisting=1
    acme_has_certificate "$identifier" && order_preexisting=1
    recorded_order "$mode" "$identifier" && recorded=1
    if [[ "$order_preexisting" == 0 && "$recorded" == 1 ]]; then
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
    if [[ "$ACME_CHALLENGE_METHOD" == standalone ]]; then ensure_standalone_http || return 1; fi
    if [[ "$recorded" == 1 && -x "$ACME_HOME/acme.sh" ]] &&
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
            --reloadcmd "$ACME_HOT_HOOK" || return 1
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
    if [[ -n "$HY_CERT_SOURCE" ]]; then
        info "已导入证书，源文件续期后执行 hy2 --refresh-certs 同步。"
    else
        warn "使用相对路径导入的证书需在续期后重新导入。"
    fi
}

configure_quick_certificate() {
    local existing_order=0 order_path
    order_path="$(acme_order_path "$PUBLIC_IP")" || return 1
    [[ ! -f "$order_path/$PUBLIC_IP.conf" ]] || existing_order=1
    recorded_order ip-acme "$PUBLIC_IP" && existing_order=1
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
    local temp="${STATE_FILE}.new.$$" profile="${1:-hy2}"
    [[ "$profile" == anytls ]] || valid_obfs "$OBFS_TYPE" || return 1
    {
        printf 'version=%s\n' "$SCRIPT_VERSION"
        printf 'public_ip=%s\n' "$PUBLIC_IP"
        if [[ "$profile" == anytls ]]; then
            printf 'profile=anytls\n'
        else
            printf 'server_address=%s\n' "$SERVER_ADDRESS"
            printf 'node_name=%s\n' "$NODE_NAME"
            printf 'server_port=%s\n' "$SERVER_PORT"
            printf 'auth_password=%s\n' "$AUTH_PASSWORD"
            printf 'obfs_password=%s\n' "$OBFS_PASSWORD"
            printf 'obfs_type=%s\n' "$OBFS_TYPE"
        fi
        printf 'cert_mode=%s\n' "$CERT_MODE"
        if [[ "$CERT_MODE" == existing && -n "$HY_CERT_SOURCE" ]]; then
            printf 'cert_source=%s\nkey_source=%s\n' "$HY_CERT_SOURCE" "$HY_KEY_SOURCE"
        fi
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

valid_obfs() { [[ "$1" == salamander || "$1" == gecko ]]; }

render_server_config() {
    local output="$1"
    valid_obfs "$OBFS_TYPE" || return 1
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
  type: ${OBFS_TYPE}
  ${OBFS_TYPE}:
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
        error "Hysteria 服务启动失败。请在菜单 1 → 1 查看服务日志，分享前请隐藏地址和凭据。"
        return 1
    fi
    # 旧备份清理只是收尾工作，失败时保留备份即可，不应据此回滚已经生效的新配置。
    rotate_backups || warn "旧配置备份轮换失败，已保留现有备份，可稍后手动清理 $BACKUP_DIR。"
}

check_service_health() {
    local before after SERVICE_NAME="${1:-$SERVICE_NAME}"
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
    valid_obfs "$OBFS_TYPE" || return 1
    printf 'server: %s\n' "$(yaml_quote "$1")"
    printf 'auth: %s\n' "$(yaml_quote "$AUTH_PASSWORD")"
    printf 'obfs:\n  type: %s\n  %s:\n    password: %s\n' "$OBFS_TYPE" "$OBFS_TYPE" "$(yaml_quote "$OBFS_PASSWORD")"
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
    valid_obfs "$OBFS_TYPE" || return 1
    encoded_auth="$(uri_encode "$AUTH_PASSWORD")" || return 1
    encoded_sni="$(uri_encode "$TLS_SNI")" || return 1
    encoded_obfs="$(uri_encode "$OBFS_PASSWORD")" || return 1
    encoded_pin="$(uri_encode "$TLS_PIN_SHA256")" || return 1
    encoded_name="$(uri_encode "$NODE_NAME")" || return 1
    query="sni=${encoded_sni}&obfs=${OBFS_TYPE}&obfs-password=${encoded_obfs}"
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
        /^[[:alnum:]_-]+:/ {
            top=$0; sub(/:.*/, "", top); in_section=(top == wanted)
            if (in_section && ++sections > 1) exit 1
            next
        }
        in_section && $0 ~ "^[[:space:]]+" wanted_key ":[[:space:]]*" {
            if (++matches > 1) exit 1
            sub("^[[:space:]]+" wanted_key ":[[:space:]]*", ""); value=$0
        }
        END { if (sections == 1 && matches == 1) print value; else exit 1 }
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
    value="$(yaml_value_in_section "$1" "$2" "$CONFIG_FILE")" ||
        { error "无法唯一确定 $1.$2，请核对配置。"; return 1; }
    [[ "$(yaml_unquote "$value")" == "$3" ]] || { error "$1.$2 与安装记录不一致。"; return 1; }
}

# Only the managed type and its subkey may change. Preserve each file's other
# sections (including custom TUN exclusions), and refuse an ambiguous block.
obfs_yaml() {
    local input="$1" from="$2" to="$3"
    valid_obfs "$from" && valid_obfs "$to" || return 1
    awk -v old="$from" -v new="$to" '
        /^obfs:[[:space:]]*$/ {section=1; blocks++; print; next}
        /^[^[:space:]#]/ {section=0}
        section && /^[[:space:]]*($|#)/ {print; next}
        section && $0 == "  type: " old {types++; print "  type: " new; next}
        section && $0 == "  " old ":" {keys++; print "  " new ":"; next}
        section && /^    password: / && keys == 1 {passwords++; print; next}
        section {bad=1}
        {print}
        END {if (bad || blocks != 1 || types != 1 || keys != 1 || passwords != 1) exit 1}
    ' "$input"
}

check_obfs_section() {
    obfs_yaml "$1" "$OBFS_TYPE" "$OBFS_TYPE" >/dev/null ||
        { error "混淆配置与受管结构不一致，请核对 $1。"; return 1; }
}

server_settings_match() {
    local listen
    listen="$(awk '/^listen:/ {sub(/^listen:[[:space:]]*/, ""); print}' "$CONFIG_FILE")" || return 1
    [[ "$(yaml_unquote "$listen")" == ":$SERVER_PORT" ]] || { error "监听端口与安装记录不一致。"; return 1; }
    check_server_field auth type password &&
        check_server_field auth password "$AUTH_PASSWORD" &&
        check_server_field obfs type "$OBFS_TYPE" &&
        check_obfs_section "$CONFIG_FILE" &&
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

checked_config() {
    read_current_config && check_export_source || { error "请先核对 Hy2 安装记录和服务端配置。"; return 1; }
}

read_current_config() {
    local value legacy_client="$CLIENT_DIR/hy-client.yaml" insecure="" listen
    managed_paths_are_safe && [[ -f "$CONFIG_FILE" ]] || return 1
    CURRENT_CERT_FILE="$CERT_FILE"; CURRENT_KEY_FILE="$KEY_FILE"
    if [[ -f "$STATE_FILE" ]]; then
        load_installer_state || return 1
        [[ "$UNINSTALL_PENDING" == 0 ]] || { error "上次卸载未完成，请运行 hy2 --uninstall 继续。"; return 1; }
        return 0
    fi

    # Legacy YAML is only used without an installer record. Never fill gaps
    # in a damaged managed record from a previous menu operation.
    ACME_CERT_OWNED=0; NODE_NAME=hy2; HY_CERT_SOURCE=""; HY_KEY_SOURCE=""
    ACME_CHALLENGE_METHOD=""; ACME_CHALLENGE_PORT=""; ACME_WEBROOT=""
    OBFS_TYPE="$(yaml_unquote "$(yaml_value_in_section obfs type "$CONFIG_FILE")")" || return 1
    valid_obfs "$OBFS_TYPE" || { error "无法识别原有 Hy2 混淆类型。"; return 1; }
    if value="$(yaml_value_in_section tls cert "$CONFIG_FILE")" && [[ -n "$value" ]]; then CURRENT_CERT_FILE="$(yaml_unquote "$value")"; fi
    if value="$(yaml_value_in_section tls key "$CONFIG_FILE")" && [[ -n "$value" ]]; then CURRENT_KEY_FILE="$(yaml_unquote "$value")"; fi
    AUTH_PASSWORD="$(yaml_unquote "$(yaml_value_in_section auth password "$CONFIG_FILE")")" || return 1
    OBFS_PASSWORD="$(yaml_unquote "$(yaml_value_in_section obfs password "$CONFIG_FILE")")" || return 1
    valid_secret "$AUTH_PASSWORD" && valid_secret "$OBFS_PASSWORD" || return 1
    listen="$(awk '/^listen:/ {print $2; exit}' "$CONFIG_FILE")" || return 1
    listen="$(yaml_unquote "$listen")"; listen="${listen##*:}"; SERVER_PORT="${listen%%-*}"
    valid_port "$SERVER_PORT" || return 1
    if [[ -z "$PUBLIC_IP" ]]; then fetch_public_ip || return 1; fi
    [[ -n "$SERVER_ADDRESS" ]] || SERVER_ADDRESS="$PUBLIC_IP"
    TLS_SNI="$SERVER_ADDRESS"
    if [[ -f "$legacy_client" ]]; then
        insecure="$(awk '$1=="insecure:" {print $2; exit}' "$legacy_client")"
        value="$(awk '$1=="sni:" {print $2; exit}' "$legacy_client")"
        if [[ -n "$value" ]]; then TLS_SNI="$(yaml_unquote "$value")"; fi
    fi
    if [[ "$insecure" == true ]] || certificate_is_self_signed "$CURRENT_CERT_FILE"; then
        TLS_INSECURE=1; CERT_MODE=selfsigned
        TLS_PIN_SHA256="$(certificate_pin "$CURRENT_CERT_FILE")" && [[ -n "$TLS_PIN_SHA256" ]]
    else
        TLS_INSECURE=0; CERT_MODE=existing; TLS_PIN_SHA256=""
    fi
}

# Callers provide a local associative array named fields. Values are data:
# keep '=' and spaces verbatim and reject duplicate keys before using them.
read_record() {
    local line key
    [[ -f "$1" && ! -L "$1" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -n "$line" && "$line" != '#'* ]] || continue
        key="${line%%=*}"
        [[ "$line" == *=* && "$key" =~ ^[a-z][a-z0-9_]*$ ]] || return 1
        [[ ! ${fields[$key]+present} ]] || return 1
        fields[$key]="${line#*=}"
    done <"$1"
}

load_resource_ownership() {
    local value
    if [[ $# == 0 ]]; then
        local -A fields=()
        read_record "$STATE_FILE" || return 1
    fi
    ACME_OWNED="${fields[acme_owned]-0}"
    ACME_CERT_OWNED="${fields[acme_cert_owned]-0}"
    HYSTERIA_USER_OWNED="${fields[hysteria_user_owned]-0}"
    HYSTERIA_CORE_OWNED="${fields[hysteria_core_owned]-0}"
    UNINSTALL_PENDING="${fields[uninstall_pending]-0}"
    for value in "$ACME_OWNED" "$ACME_CERT_OWNED" "$HYSTERIA_USER_OWNED" "$HYSTERIA_CORE_OWNED" "$UNINSTALL_PENDING"; do
        [[ "$value" == 0 || "$value" == 1 ]] || { error "安装状态中的所有权记录无效，已停止操作。"; return 1; }
    done
}

load_installer_state() {
    local order_path
    local -A fields=()
    read_record "$STATE_FILE" && [[ "${fields[version]-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    SERVER_ADDRESS="${fields[server_address]-}"
    NODE_NAME="${fields[node_name]-hy2}"
    PUBLIC_IP="${fields[public_ip]-}"
    SERVER_PORT="${fields[server_port]-}"
    AUTH_PASSWORD="${fields[auth_password]-}"
    OBFS_PASSWORD="${fields[obfs_password]-}"
    OBFS_TYPE="${fields[obfs_type]-salamander}"
    CERT_MODE="${fields[cert_mode]-}"
    HY_CERT_SOURCE="${fields[cert_source]-}"
    HY_KEY_SOURCE="${fields[key_source]-}"
    TLS_SNI="${fields[tls_sni]-}"
    TLS_INSECURE="${fields[tls_insecure]-}"
    TLS_PIN_SHA256="${fields[tls_pin_sha256]-}"
    ACME_CHALLENGE_PORT="${fields[acme_challenge_port]-}"
    ACME_CHALLENGE_METHOD="${fields[acme_challenge_method]-}"
    ACME_WEBROOT="${fields[acme_webroot]-}"
    load_resource_ownership from_record && valid_secret "$NODE_NAME" && valid_obfs "$OBFS_TYPE" || return 1
    if [[ -n "$HY_CERT_SOURCE$HY_KEY_SOURCE" ]]; then
        [[ "$CERT_MODE" == existing && "$HY_CERT_SOURCE" == /* && "$HY_KEY_SOURCE" == /* ]] &&
            valid_secret "$HY_CERT_SOURCE" && valid_secret "$HY_KEY_SOURCE" || return 1
    fi
    valid_ip "$PUBLIC_IP" || return 1
    case "${fields[profile]-hy2}" in
        anytls)
            [[ "$HYSTERIA_CORE_OWNED" == 0 && "$TLS_INSECURE" == 0 && -z "$TLS_PIN_SHA256" &&
               -z "$SERVER_PORT$OBFS_PASSWORD$AUTH_PASSWORD" && ! -e "$CONFIG_FILE" && ! -L "$CONFIG_FILE" &&
               ! -e "$SERVICE_FILE" && ! -L "$SERVICE_FILE" ]] || return 1
            if [[ "$CERT_MODE" == none ]]; then
                [[ -z "$TLS_SNI" && "$ACME_CERT_OWNED" == 0 ]]; return
            fi
            [[ "$CERT_MODE" == ip-acme || "$CERT_MODE" == existing || "$CERT_MODE" == domain-acme ]] || return 1 ;;
        hy2)
            valid_port "$SERVER_PORT" && valid_secret "$AUTH_PASSWORD" && valid_secret "$OBFS_PASSWORD" || return 1
            valid_ip "$SERVER_ADDRESS" || valid_hostname "$SERVER_ADDRESS" || return 1 ;;
        *) return 1 ;;
    esac
    valid_ip "$TLS_SNI" || valid_hostname "$TLS_SNI" || return 1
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
    if ! has_valid_installer_state || [[ ! -f "$MANAGEMENT_BIN" || -L "$MANAGEMENT_BIN" ]] ||
        { [[ ! -f "$CONFIG_FILE" ]] && ! any_only; }; then
        error "未找到本脚本的有效安装或管理命令路径异常，请先使用下载的脚本安装。"
        return 1
    fi
    if any_only; then managed_config || return 1; fi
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
    url="$(cat "$CLIENT_DIR/url.txt")" ||
        { error "无法读取分享链接：$CLIENT_DIR/url.txt，请在菜单 1 → 5 重新生成客户端文件。"; return 1; }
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
    if any_only; then
        (managed_config && any_guard) || { error "请先核对单独安装的 AnyTLS，原节点未修改。"; return 1; }
        return 0
    fi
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

check_existing_core() {
    local current_version
    [[ -e "$HYSTERIA_BIN" || -L "$HYSTERIA_BIN" ]] || return 0
    [[ -f "$HYSTERIA_BIN" && -x "$HYSTERIA_BIN" ]] && current_version="$(hysteria_core_version)" ||
        { error "无法确认已有内核为 Hysteria 正式版，已保留 $HYSTERIA_BIN。请先检查或手动更新内核。"; return 1; }
    if ! version_at_least "$current_version" "$MIN_SAFE_CORE_VERSION"; then
        error "现有 Hysteria 内核 v${current_version} 低于安全下限 v${MIN_SAFE_CORE_VERSION}，已拒绝继续。"
        error "已由本脚本管理的节点可用菜单 6 → 2 更新内核；外部内核请先自行更新或移走。"
        return 1
    fi
    info "保留当前 Hysteria 内核 v${current_version}；如需升级请使用菜单 6 → 2。"
}

install_core_and_unit() {
    local user_preexisting=0
    id hysteria >/dev/null 2>&1 && user_preexisting=1
    if [[ ! -e "$HYSTERIA_BIN" && ! -L "$HYSTERIA_BIN" ]]; then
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
    local shared_host=""
    if any_installed; then
        any_paths_safe && shared_host="$(any_get host)" || { error "请核对 AnyTLS 安装记录。"; return 1; }
    fi
    if valid_ip "$shared_host"; then
        if [[ "$next_mode" == ip-acme && "$acme_identifier" == "$shared_host" ]]; then
            # An IP shared by AnyTLS must not silently fall back to a self-signed cert.
            if [[ "$previous_cert_mode" == existing && "$previous_sni" == "$shared_host" &&
                  ( "$cert_strategy" == quick || "${4:-}" == dual ) ]] && any_only; then
                # The IP certificate was imported before removing Hy2. Reuse
                # the validated copy, without replacing its external issuer.
                cert_strategy=reuse; next_mode=existing; acme_identifier=""
            else
                cert_strategy="ip-acme"
            fi
        elif [[ "$next_mode" != existing || "$TLS_SNI" != "$shared_host" ]]; then
            error "AnyTLS 正在使用原 IP 证书。请先为 AnyTLS 配置单独的域名证书或移除 AnyTLS，再更换 Hy2 的证书标识。"
            return 1
        fi
    fi
    # 在修改证书订单和建立快照前拒绝无法识别的内核，避免回滚时重启原服务。
    check_udp_port_available && check_existing_core || return 1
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
    HY_CERT_SOURCE=""; HY_KEY_SOURCE=""
    ACME_CHALLENGE_PORT=""; ACME_CHALLENGE_METHOD=""; ACME_WEBROOT=""
    if [[ -n "$acme_identifier" && "$previous_cert_mode" == "$next_mode" && "$previous_sni" == "$acme_identifier" ]]; then
        ACME_CERT_OWNED="$previous_acme_cert_owned"
    fi
    case "$cert_strategy" in
        quick) configure_quick_certificate ;;
        ip-acme|domain-acme) issue_acme_certificate "$acme_identifier" "$CERT_MODE" ;;
        reuse)
            HY_CERT_SOURCE="$(state_get cert_source 2>/dev/null || true)"
            HY_KEY_SOURCE="$(state_get key_source 2>/dev/null || true)"
            any_check_cert "$CERT_FILE" "$KEY_FILE" "$TLS_SNI"
            ;;
        existing)
            if [[ "$source_cert" == /* && "$source_key" == /* ]] &&
                valid_secret "$source_cert" && valid_secret "$source_key"; then
                HY_CERT_SOURCE="$source_cert"; HY_KEY_SOURCE="$source_key"
            fi
            configure_existing_certificate "$source_cert" "$source_key" "$TLS_SNI"
            ;;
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
    if [[ "${4:-}" != dual ]]; then print_client_result; fi
}

quick_install() {
    local allow_reinstall="${1:-0}"
    require_root || return 1
    managed_paths_are_safe || return 1
    installation_is_not_pending_uninstall || return 1
    if [[ "$allow_reinstall" != 1 && -e "$STATE_FILE" ]] && ! any_only; then
        # A missing server file must never turn an update into a password reset.
        [[ -s "$CONFIG_FILE" ]] && (load_installer_state && check_export_source) ||
            { error "原节点配置缺失或与安装记录不一致。请先恢复 $CONFIG_FILE 和 $STATE_FILE，未重装或更改密码。"; return 1; }
        install_management_command || return 1
        info "已有安装：配置保持不变，管理命令使用当前脚本 v${SCRIPT_VERSION}。从 GitHub 更新请运行 hy2 --update-script。"
        return 0
    fi
    prepare_runtime || return 1
    ensure_install_scope_safe || return 1
    FAILED_ACME_IDENTIFIER=""
    FAILED_ACME_CERT_OWNED="0"
    SERVER_ADDRESS="$PUBLIC_IP"; SERVER_PORT="443"; NODE_NAME="hy2"
    OBFS_TYPE=salamander
    if has_valid_installer_state; then
        OBFS_TYPE="$(state_get obfs_type 2>/dev/null || printf 'salamander')"
        valid_obfs "$OBFS_TYPE" || return 1
    fi
    AUTH_PASSWORD="$(random_secret 32)" || return 1
    OBFS_PASSWORD="$(random_secret 32)" || return 1
    [[ -n "$AUTH_PASSWORD" && -n "$OBFS_PASSWORD" ]] || { error "无法生成安全随机密码。"; return 1; }
    TLS_SNI="$PUBLIC_IP"; TLS_INSECURE="0"; TLS_PIN_SHA256=""; ACME_CHALLENGE_PORT=""
    info "快速安装 Hy2，使用 UDP 443、随机密码和混淆密码，优先使用可信 IP 证书。"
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
        if valid_port "$SERVER_PORT"; then
            # 与 AnyTLS 一致按十进制保存，避免 "0443" 写进配置、安装记录和分享链接。
            SERVER_PORT=$((10#$SERVER_PORT))
            return 0
        fi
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
    if [[ -f "$STATE_FILE" ]] && ! any_only; then
        read_current_config && server_settings_match || { error "请先核对安装记录和服务端配置，已停止覆盖。"; return 1; }
    else
        NODE_NAME="hy2"; SERVER_ADDRESS=""; SERVER_PORT="443"; AUTH_PASSWORD=""; OBFS_PASSWORD=""; OBFS_TYPE=salamander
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
    local status
    checked_config || return 1
    client_settings_match || { error "分享链接或客户端配置缺失或已过期，请在菜单 1 → 5 重新生成。"; return 1; }
    printf '\nHysteria 2 配置\n'
    status="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null)" || true
    printf '  状态：%s\n' "${status:-unknown}"
    printf '  地址：%s\n' "$(client_server_value)"
    printf '  证书：%s\n' "$CERT_MODE"
    printf '  SNI：%s\n' "$TLS_SNI"
    if [[ "$CERT_MODE" == ip-acme || "$CERT_MODE" == domain-acme ]]; then
        printf '  证书验证：%s%s\n' "$ACME_CHALLENGE_METHOD" "${ACME_WEBROOT:+（$ACME_WEBROOT）}"
    fi
    printf '  认证密码：%s\n' "$AUTH_PASSWORD"
    printf '  混淆类型：%s\n' "$OBFS_TYPE"
    printf '  混淆密码：%s\n' "$OBFS_PASSWORD"
    printf '  节点名称：%s\n' "$NODE_NAME"
    printf '  分享链接：%s\n' "$(client_share_url)"
    printf '  SOCKS5：%s\n' "$CLIENT_DIR/hy-client.yaml"
    printf '  原生 TUN：%s\n' "$CLIENT_DIR/hy-client-tun.yaml"
    [[ "$TLS_INSECURE" == "1" ]] && warn_selfsigned_client
    return 0
}

gecko_compat() {
    local server client="${1:-}" version="${2:-}" required
    server="$(hysteria_core_version)" && version_at_least "$server" "$MIN_SAFE_CORE_VERSION" ||
        { error "Gecko 需要官方 Hysteria $MIN_SAFE_CORE_VERSION 或更高版本，请先检查服务器内核。"; return 1; }
    case "$client" in
        sing-box) required=1.14.0 ;;
        hysteria) required=2.9.2 ;;
        mihomo) required=1.19.34 ;;
        *) error "请填写实际使用的客户端内核 sing-box、hysteria 或 mihomo，不能用外壳版本代替。"; return 1 ;;
    esac
    version="${version#v}"
    [[ "$#" == 2 ]] && version_at_least "$version" "$required" ||
        { error "请核对 $client 版本，需 $required 或更高版本（主.次.修订）。"; return 1; }
    success "服务端 Hysteria $server 和填写的 $client $version 通过 Gecko 版本检查。"
    info "还需确认客户端导入后混淆类型为 gecko，混淆密码已保留。"
}

change_obfs() (
    local target="${1:-}" unit="$SERVICE_NAME" previous i file
    local -a files=("$CONFIG_FILE" "$CLIENT_DIR/hy-client.yaml" "$CLIENT_DIR/hy-client-tun.yaml"
        "$CLIENT_DIR/url.txt" "$STATE_FILE" "$MANAGEMENT_BIN")
    require_root && has_valid_installer_state && checked_config || return 1
    case "$target" in
        gecko) shift; gecko_compat "$@" || return 1 ;;
        salamander) [[ "$#" == 1 ]] || { error "用法：hy2 --obfs salamander"; return 1; } ;;
        *) error "请选择 gecko 或 salamander。"; return 1 ;;
    esac
    if [[ "$target" == "$OBFS_TYPE" ]]; then
        info "当前已是 $target，服务保持原状。"
        client_share_url; return
    fi
    [[ ! -L "$MANAGEMENT_BIN" ]] && client_settings_match ||
        { error "请检查管理命令和客户端配置。可在菜单 1 → 5 重新生成客户端文件。"; return 1; }
    check_udp_port_available || return 1
    previous="$OBFS_TYPE"
    stage_begin || return 1
    for i in 0 1 2; do
        file="${files[i]}"
        obfs_yaml "$file" "$previous" "$target" >"$TRANSACTION_DIR/new$i" ||
            { error "无法安全修改 $file，原配置保留。"; return 1; }
    done
    OBFS_TYPE="$target"
    client_share_url >"$TRANSACTION_DIR/new3" || return 1
    changed=1
    atomic_install_file "$TRANSACTION_DIR/new0" "$CONFIG_FILE" 640 root hysteria || return 1
    for i in 1 2 3; do
        atomic_install_file "$TRANSACTION_DIR/new$i" "${files[i]}" || return 1
    done
    save_installer_state && install_management_command && server_settings_match && client_settings_match || return 1
    if has_cmd restorecon; then restorecon -F "$CONFIG_FILE" "$STATE_FILE" "$MANAGEMENT_BIN" || return 1; fi
    if [[ "$active" == 1 ]]; then
        restarted=1
        systemctl restart "$unit" && check_service_health && check_udp_port_available 1 ||
            { error "切换后 Hy2 未稳定监听 UDP $SERVER_PORT。"; return 1; }
    else
        warn "Hy2 原先已停止，配置已更新，启动后才能检查监听。"
    fi
    changed=0
    success "Hy2 从 $previous 切换为 $target，端口和密码未变。请重新导入下方 Hy2 链接。"
    if [[ "$target" == gecko ]]; then info "客户端不支持时，运行 hy2 --obfs salamander 切回。"; fi
    if [[ "$TLS_INSECURE" == 1 ]]; then warn_selfsigned_client; fi
    client_share_url
)

obfs_menu() {
    local choice engine version confirm
    menu_choices 'Hy2 · 混淆设置' '检查客户端是否支持 Gecko' '切换到 Gecko' '切回 Salamander' || return 0
    case "$choice" in
        1|2)
            engine="$(prompt_value '客户端内核（sing-box / hysteria / mihomo）' sing-box)" || return 1
            read -r -p "该内核版本（例如 1.14.11）: " version || return 1
            if [[ "$choice" != 2 ]]; then gecko_compat "$engine" "$version"; return; fi ;;
        3) ;;
        0) return 0 ;;
        *) warn "无效选项。"; return 1 ;;
    esac
    read -r -p "切换会重启运行中的 Hy2，旧链接将暂时失效。确认切换？[y/N] " confirm || return 0
    [[ "$confirm" == [yY] ]] || return 0
    if [[ "$choice" == 2 ]]; then change_obfs gecko "$engine" "$version"; else change_obfs salamander; fi
}

config_menu() {
    local choice
    while true; do
        menu_choices '管理 Hy2' '服务启停与日志' '查看配置（含密码）' \
            '修改名称、端口、密码或证书' '混淆设置与 Gecko 兼容性检查' '重新生成客户端文件' || return 0
        case "$choice" in
            1) service_menu "$SERVICE_NAME" ;;
            2) show_config ;;
            3) custom_install ;;
            4) obfs_menu ;;
            5)
                checked_config || return 1
                generate_client_configs || { error "客户端配置生成失败。"; return 1; }
                success "Hy2 客户端文件已重新生成。" ;;
            0) return 0 ;;
            *) warn "请输入 0 到 5。" ;;
        esac
    done
}

diagnose() {
    local failures=0 current_version
    require_root || return 1
    if any_only; then
        managed_config && any_diagnose || return 1
        if [[ "$CERT_MODE" == *-acme ]]; then inspect_acme check || failures=1; fi
        if [[ -e "$WATCH_UNIT" || -e "$WATCH_SCHEDULE" ]]; then watch_status || failures=1
        elif valid_ip "$ANY_HOST"; then warn "定时同步已关闭。可运行 hy2 --cert-watch enable。"; fi
        info "本机检查无法判断外部网络是否允许 TCP $ANY_PORT。"
        return "$failures"
    fi
    printf 'Hysteria 2 诊断（脚本 %s）\n' "$SCRIPT_VERSION"
    if current_version="$(hysteria_core_version)" && version_at_least "$current_version" "$MIN_SAFE_CORE_VERSION"; then
        printf '[OK] 内核 v%s，安全下限 v%s\n' "$current_version" "$MIN_SAFE_CORE_VERSION"
    else
        error "[FAIL] 请核对 $HYSTERIA_BIN，应为 v$MIN_SAFE_CORE_VERSION 或更高版本。"; ((++failures))
    fi
    read_current_config || { error "[FAIL] 无法读取配置或安装记录。"; return 1; }
    if [[ ! -f "$STATE_FILE" ]]; then
        warn "旧版配置缺少安装记录，无法独立比对服务端参数和历史指纹。"
    elif server_settings_match; then
        success "服务端端口、认证、混淆和证书路径与记录一致。"
    else
        error "[FAIL] 服务端配置与安装记录不一致，请核对后再导出。"; ((++failures))
    fi
    if client_settings_match; then
        success "Hy2 混淆为 $OBFS_TYPE，分享链接和两份 YAML 一致。"
        if [[ "$OBFS_TYPE" == gecko ]]; then info "可用 hy2 --check-gecko 内核 版本 检查客户端兼容性。"; fi
    else
        error "[FAIL] 客户端文件缺失或不一致，核对服务端参数后请重新生成。"; ((++failures))
    fi
    if ! systemctl is-active --quiet "$SERVICE_NAME"; then
        error "[FAIL] Hy2 服务未运行。"; ((++failures))
        info "菜单 1 → 1 可查看原始日志，可能含连接来源地址。"
    elif check_udp_port_available 1; then
        success "Hy2 已监听 UDP $SERVER_PORT。"
    else
        ((++failures))
    fi
    inspect_pair disk "$SERVICE_NAME" "$CONFIG_DIR" "$TLS_SNI" "$HY_CERT_SOURCE" "$HY_KEY_SOURCE" || ((++failures))
    warn_certificate_client_compatibility "$CURRENT_CERT_FILE"
    case "$CERT_MODE" in
        ip-acme|domain-acme)
            inspect_acme check || ((++failures))
            diagnose_acme_challenge || ((++failures)) ;;
        existing) [[ -n "$HY_CERT_SOURCE" ]] || warn "旧版 Hy2 未记录证书来源，续期后需重新导入。" ;;
        selfsigned) warn_selfsigned_client ;;
    esac
    if client_tun_excludes_server; then
        printf '[OK] TUN 配置已排除服务器连接 IP，避免代理回环\n'
    else
        printf '[WARN] TUN 配置未发现服务器 IP 排除项，请重新生成客户端配置\n'
    fi
    printf '[INFO] 脚本不修改本机防火墙；请自行放行 UDP %s%s\n' "$SERVER_PORT" "${ACME_CHALLENGE_PORT:+，TCP $ACME_CHALLENGE_PORT}"
    if any_installed; then any_diagnose || failures=$((failures + 1)); fi
    if [[ -e "$WATCH_UNIT" || -e "$WATCH_SCHEDULE" ]]; then
        watch_status || failures=$((failures + 1))
    elif any_installed && valid_ip "$ANY_HOST"; then
        warn "AnyTLS 复用 IP 证书，定时同步已关闭。可运行 hy2 --cert-watch enable。"
    fi
    if ((failures == 0)); then success "本机检查未发现阻断项。外部 TCP / UDP 连通性还需从客户端验证。"; else error "发现 $failures 个本机问题。"; return 1; fi
}

service_menu() {
    local choice unit="$1" name=Hy2
    [[ "$unit" == "$ANY_SERVICE" ]] && name=AnyTLS
    menu_choices "$name · 服务与日志" '查看运行状态' '查看实时日志' '启动服务' '重启服务' '停止服务' || return 0
    case "$choice" in
        1) systemctl status "$unit" --no-pager --lines=0 ;;
        2) warn "原始日志可能包含连接来源和访问目标，请勿直接转发。"
           journalctl -u "$unit" -f ;;
        3) systemctl start "$unit" && success "$name 已启动。" ;;
        4) systemctl restart "$unit" && success "$name 已重启。" ;;
        5) systemctl stop "$unit" && success "$name 已停止。" ;;
        0) return 0 ;;
        *) warn "请输入 0 到 5。" ;;
    esac
}

# Use only the official full release for the selected architecture. Never
# interpret release text as shell or follow a URL supplied in its description.
core_arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo amd64 ;;
        aarch64|arm64) echo arm64 ;;
        i?86) echo 386 ;;
        armv7*) echo armv7 ;;
        riscv64|loong64|s390x) uname -m ;;
        *) error "不支持的内核架构 $(uname -m)。"; return 1 ;;
    esac
}

core_release() {
    local kind="$1" arch="$2" repo=HyNetworks/hysteria
    [[ "$kind" != anytls ]] || repo=SagerNet/sing-box
    has_cmd python3 || { error "查询官方发布信息需要 python3，请先安装 python3。"; return 1; }
    curl -fsSL --proto '=https' --proto-redir '=https' --retry 1 --connect-timeout 8 --max-time 25 \
        "https://api.github.com/repos/$repo/releases/latest" |
        python3 -I -c '
import json, re, sys
kind, arch = sys.argv[1:]
try:
    data = json.load(sys.stdin)
    if data["draft"] is not False or data["prerelease"] is not False:
        sys.exit(1)
    tag = data["tag_name"]
    if kind == "hy2":
        version = re.fullmatch(r"app/v(2\.[0-9]+\.[0-9]+)", tag).group(1)
        name = "hysteria-linux-" + arch
    else:
        version = re.fullmatch(r"v([0-9]+\.[0-9]+\.[0-9]+)", tag).group(1)
        name = "sing-box-" + version + "-linux-" + arch + "-musl.tar.gz"
    digest, = [a["digest"] for a in data["assets"] if a["name"] == name]
    print(version, re.fullmatch(r"sha256:([a-f0-9]{64})", digest).group(1))
except (KeyError, ValueError, TypeError, AttributeError):
    sys.exit(1)
' "$kind" "$arch"
}

core_download() {
    local kind="$1" dir="$2" version="$3" arch="$4" digest="$5" url pkg
    [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$digest" =~ ^[a-f0-9]{64}$ ]] || return 1
    if [[ "$kind" == hy2 ]]; then
        url="HyNetworks/hysteria/releases/download/app/v$version/hysteria-linux-$arch"
    else
        pkg="sing-box-$version-linux-$arch-musl"
        url="SagerNet/sing-box/releases/download/v$version/$pkg.tar.gz"
    fi
    info "下载 $kind v$version（$arch），校验 SHA-256。"
    curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 --connect-timeout 10 --max-time 240 \
        "https://github.com/$url" -o "$dir/package" || return 1
    [[ "$(file_digest "$dir/package")" == "$digest" ]] || { error "下载包校验失败，已取消更新。"; return 1; }
    if [[ "$kind" == hy2 ]]; then
        mv -- "$dir/package" "$dir/core" || return 1
    else
        tar -xzOf "$dir/package" "$pkg/sing-box" >"$dir/core" || return 1
    fi
    [[ -s "$dir/core" ]]
}

# One private backup per binary. Bind it to the deployed binary to avoid
# overwriting a manual replacement or trusting a stale, unowned file.
core_backup_read() {
    local path="$1" kind="$2"
    local -A fields=()
    [[ -f "$path" && ! -L "$path" ]] && read_record "$path.meta" &&
        [[ "${fields[owner]-}" == "hy2-core-$kind-v1" &&
           "${fields[version]-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ &&
           "${fields[installed]-}" =~ ^[a-f0-9]{64}$ &&
           "${fields[sha256]-}" =~ ^[a-f0-9]{64}$ &&
           "$(file_digest "$path")" == "${fields[sha256]}" ]] || return 1
    prior_version="${fields[version]}"; prior_hash="${fields[sha256]}"; expected_hash="${fields[installed]}"
}

core_backup_remove() {
    local path="$1.hy2-previous" kind="$2" prior_version prior_hash expected_hash
    [[ -e "$path" || -L "$path" || -e "$path.meta" || -L "$path.meta" ]] || return 0
    if core_backup_read "$path" "$kind"; then
        rm -f -- "$path" "$path.meta" || warn "请手动清理旧内核备份 $path。"
    else
        warn "内核备份来源不明或已变化，已保留 $path。"
    fi
}

core_verify_running() {
    local unit="$1"
    check_service_health "$unit" || return 1
    if [[ "$unit" == "$ANY_SERVICE" ]]; then
        live_certificate "$unit" "$ANY_DIR/server.crt" "$ANY_HOST"
    else
        live_certificate "$unit" "$CURRENT_CERT_FILE" "$TLS_SNI"
    fi
}

core_apply() (
    local kind="$1" action="$2" version="$3" digest="$4" arch="$5" binary="$6" unit="$7" current="$8"
    local prior_version="" prior_hash="" expected_hash="" path="$binary.hy2-previous" state old_hash next_hash dir reported
    local -a files=("$binary" "$path" "$path.meta")
    if [[ "$kind" == anytls ]]; then files+=("$ANY_STATE"); fi
    old_hash="$(file_digest "$binary")" && [[ "$old_hash" =~ ^[a-f0-9]{64}$ ]] || return 1
    if [[ "$action" == rollback || -e "$path" || -L "$path" || -e "$path.meta" || -L "$path.meta" ]]; then
        core_backup_read "$path" "$kind" || { error "未找到可验证的 $kind 上一版，已保留当前内核。"; return 1; }
    fi
    if [[ "$action" == rollback ]]; then
        [[ "$expected_hash" == "$old_hash" ]] || { error "当前内核已被外部替换，不能使用旧备份。"; return 1; }
        version="$prior_version"
        info "$kind 将从 v$current 回退到 v$version。"
    fi
    if [[ "$kind" == hy2 ]]; then
        version_at_least "$version" "$MIN_SAFE_CORE_VERSION" || { error "版本低于 Hy2 安全下限。"; return 1; }
    fi
    stage_begin core || return 1
    dir="$TRANSACTION_DIR"
    if [[ "$action" == rollback ]]; then
        cp -- "$dir/file1" "$dir/core" && [[ "$(file_digest "$dir/core")" == "$prior_hash" ]] || return 1
    else
        core_download "$kind" "$dir" "$version" "$arch" "$digest" || return 1
    fi
    chmod 700 "$dir/core" || return 1
    if [[ "$kind" == hy2 ]]; then
        reported="$(HYSTERIA_BIN="$dir/core" hysteria_core_version)" || return 1
    else
        reported="$("$dir/core" version | awk '/^sing-box version / { print $3 }')" || return 1
        "$dir/core" check -c "$ANY_DIR/config.json" || { error "新内核无法读取当前 AnyTLS 配置。"; return 1; }
    fi
    [[ "$reported" == "$version" ]] || { error "实际内核版本与目标不一致。"; return 1; }
    next_hash="$(file_digest "$dir/core")" && [[ "$next_hash" =~ ^[a-f0-9]{64}$ ]] || return 1
    printf 'owner=hy2-core-%s-v1\nversion=%s\nsha256=%s\ninstalled=%s\n' \
        "$kind" "$current" "$old_hash" "$next_hash" >"$dir/meta" || return 1
    if [[ "$kind" == anytls ]]; then
        ANY_VERSION="$version"; ANY_DIGEST="$next_hash"
        any_write_state >"$dir/state" && cmp -s "$ANY_STATE" "$dir/file3" || return 1
    fi
    state="$(systemctl is-active "$unit" 2>/dev/null)" || true
    case "$state:$active" in
        active:1|inactive:0) ;;
        failed:0) [[ "$action" == rollback ]] || { error "$unit 运行失败，请先查看日志或回退。"; return 1; } ;;
        *) error "$unit 状态异常或已变化，请先检查服务。"; return 1 ;;
    esac
    cmp -s "$dir/file0" "$binary" && [[ "$(file_digest "$binary")" == "$old_hash" ]] ||
        { error "下载期间内核有变化，已取消。"; return 1; }
    if [[ "$kind" == anytls && "$old_hash" != "$(state_get_from "$ANY_STATE" sha256)" ]]; then
        error "sing-box 与安装记录不一致，已取消。"; return 1
    fi
    changed=1
    atomic_install_file "$dir/file0" "$path" && atomic_install_file "$dir/meta" "$path.meta" &&
        atomic_install_file "$dir/core" "$binary" 755 || return 1
    if has_cmd restorecon; then restorecon -F "$binary" || return 1; fi
    if [[ "$kind" == anytls ]]; then atomic_install_file "$dir/state" "$ANY_STATE" || return 1; fi
    if ((active)); then
        restarted=1
        systemctl restart "$unit" && core_verify_running "$unit" ||
            { error "$unit 启动或握手失败。"; return 1; }
    else
        info "$unit 未启动。手动启动后可用 --cert-check 核对握手。"
    fi
    changed=0
    success "$kind 已由 v$current 切换至 v$version。"
)

hy_unit_owned() {
    [[ -f "$SERVICE_FILE" && ! -L "$SERVICE_FILE" ]] &&
        grep -Fxq "ExecStart=$HYSTERIA_BIN server -c $CONFIG_FILE" "$SERVICE_FILE"
}

core_one() (
    local kind="$1" action="$2" binary unit name current result arch version digest prior_version prior_hash expected_hash
    if [[ "$kind" == hy2 ]]; then
        name=Hysteria; binary="$HYSTERIA_BIN"; unit="$SERVICE_NAME"
        if any_only || [[ ! -f "$CONFIG_FILE" ]]; then error "尚未安装 Hy2。"; return 1; fi
        [[ -f "$binary" && ! -L "$binary" && -x "$binary" && "$(readlink -m -- "$binary")" == "$binary" ]] &&
            current="$(hysteria_core_version)" || { error "请检查 Hysteria 内核。"; return 1; }
    else
        name='sing-box (AnyTLS)'; binary="$ANY_BIN"; unit="$ANY_SERVICE"
        any_installed && any_check_files || { error "请检查 AnyTLS 内核、配置和安装记录。"; return 1; }
        current="$ANY_VERSION"
    fi
    if [[ "$action" == status ]]; then
        printf '  %-18s 当前 v%s' "$name" "$current"
        if core_backup_read "$binary.hy2-previous" "$kind" && [[ "$expected_hash" == "$(file_digest "$binary")" ]]; then
            printf '    备份 v%s' "$prior_version"
        fi
        printf '\n'
        return 0
    fi
    if [[ "$action" == rollback ]]; then
        arch=""; version=""; digest=""
    else
        arch="$(core_arch)" || return 1
        result="$(core_release "$kind" "$arch")" &&
            read -r version digest <<<"$result" &&
            [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$digest" =~ ^[0-9a-f]{64}$ ]] ||
            { error "$name 当前 v$current，无法确认官方稳定版或校验值，请检查网络、GitHub 限流和架构。"; return 1; }
        printf '  %-18s 当前 v%s    最新稳定版 v%s\n' "$name" "$current" "$version"
        if version_at_least "$current" "$version"; then info "$name 无需更新。"; return 0; fi
        if [[ "$action" == check ]]; then info "$name 有可用更新。"; return 0; fi
    fi
    if [[ "$kind" == hy2 ]]; then
        checked_config && hy_unit_owned ||
            { error "请核对 Hy2 的配置及服务文件。"; return 1; }
    fi
    core_apply "$kind" "$action" "$version" "$digest" "$arch" "$binary" "$unit" "$current"
)

core_command() {
    local action="${1:-status}" target="${2-all}" failed=0 kind
    local -a targets=()
    case "$action:$target" in
        status:all|check:all|update:all|update:hy2|update:anytls|rollback:hy2|rollback:anytls) ;;
        *) error "用法见 hy2 --help 中的 --core。"; return 2 ;;
    esac
    if (($# > 2)) || [[ "$action" == update && $# != 2 ]]; then
        error "请明确选择一个内核或 all，详见 hy2 --help。"; return 2
    fi
    require_root && managed_paths_are_safe && has_valid_installer_state && installation_is_not_pending_uninstall ||
        { error "没有可管理的安装记录，请先核对节点。"; return 1; }
    if [[ "$target" == all ]]; then
        if ! any_only; then targets+=(hy2); fi
        if any_installed; then targets+=(anytls); fi
    else
        targets+=("$target")
    fi
    ((${#targets[@]} > 0)) || { error "没有已安装的内核。"; return 1; }
    for kind in "${targets[@]}"; do
        if ! core_one "$kind" "$action"; then failed=1; fi
    done
    return "$failed"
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
    if [[ "${1:-}" != keep-cert ]]; then
        rm -f -- "$RENEW_STAMP" "$CERT_FILE" "$KEY_FILE" || return 1
    fi
    rm -f "$CONFIG_FILE" || return 1
    if [[ -d "$BACKUP_DIR" ]]; then
        find "$BACKUP_DIR" -maxdepth 1 -type f -name 'config-*.yaml' -delete || return 1
        remove_empty_directory "$BACKUP_DIR" || return 1
    fi
    rm -f "$CLIENT_DIR/url.txt" "$CLIENT_DIR/hy-client.yaml" "$CLIENT_DIR/hy-client-tun.yaml" "$CLIENT_DIR/hy-client.json" || return 1
    if ! any_installed; then remove_empty_directory "$CLIENT_DIR"; fi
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

stop_hy_unit() {
    if [[ -f "$SERVICE_FILE" ]]; then
        systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1 || { error "无法停止并禁用服务，已停止卸载。"; return 1; }
    elif systemctl is-active --quiet "$SERVICE_NAME"; then
        systemctl stop "$SERVICE_NAME" || return 1
    fi
}

remove_hy_unit() {
    rm -f "$SERVICE_FILE" || return 1
    if [[ "$HYSTERIA_CORE_OWNED" == "1" ]]; then
        rm -f "$SERVICE_TEMPLATE_FILE" "$HYSTERIA_BIN" || return 1
    else
        warn "Hysteria 内核在首次安装前已存在，已保留内核与官方模板服务。"
    fi
    systemctl daemon-reload >/dev/null 2>&1 || return 1
}

# Keep the order and its deployment paths when AnyTLS still uses them.
remove_hy2() (
    local confirmation keep="" order=""
    require_root && managed_paths_are_safe && installation_is_not_pending_uninstall || return 1
    if any_only; then error "当前没有安装 Hy2。"; return 1; fi
    if ! any_installed; then uninstall_hysteria; return; fi
    has_valid_installer_state && checked_config && any_guard && any_cert_ready 1 || return 1
    if [[ "$(readlink -m -- "$ANY_CERT")" == "$CERT_FILE" || "$(readlink -m -- "$ANY_KEY")" == "$KEY_FILE" ]]; then
        [[ "$(readlink -m -- "$ANY_CERT")" == "$CERT_FILE" && "$(readlink -m -- "$ANY_KEY")" == "$KEY_FILE" &&
           "$TLS_SNI" == "$ANY_HOST" && "$TLS_INSECURE" == 0 ]] || { error "请先核对共享证书来源。"; return 1; }
        keep="keep-cert"
    elif [[ "$ACME_CERT_OWNED" == 1 ]]; then order="$TLS_SNI"
    fi
    read -r -p "仅卸载 Hy2，保留 AnyTLS 和它的证书。输入 REMOVE 确认: " confirmation || return 1
    [[ "$confirmation" == REMOVE ]] || { info "已取消。"; return 0; }
    trap on_signal INT TERM
    begin_transaction "$order" || return 1
    trap 'if [[ "$TRANSACTION_ACTIVE" == 1 ]]; then rollback_transaction; fi' EXIT
    stop_hy_unit && remove_hy_unit || return 1
    if [[ -z "$keep" ]]; then
        cleanup_previous_acme_certificate "$CERT_MODE" "$TLS_SNI" "$ACME_CERT_OWNED" none "" || return 1
        CERT_MODE=none; TLS_SNI=""; TLS_INSECURE=0; TLS_PIN_SHA256=""
        ACME_CERT_OWNED=0; ACME_CHALLENGE_PORT=""; ACME_CHALLENGE_METHOD=""; ACME_WEBROOT=""
        HY_CERT_SOURCE=""; HY_KEY_SOURCE=""
    fi
    HYSTERIA_CORE_OWNED=0
    remove_managed_data_files "$keep" && save_installer_state anytls &&
        install_management_command && managed_config || return 1
    commit_transaction || warn "请按上方路径清理快照。"
    privacy_cleanup "$SERVICE_FILE"
    udp_restore || warn "缓冲区记录已保留，系统重启后临时值失效。"
    core_backup_remove "$HYSTERIA_BIN" hy2
    cleanup_legacy_artifacts || warn "旧版辅助文件未能完整清理。"
    success "已卸载 Hy2，AnyTLS 的服务状态和链接保持不变。"
)

uninstall_hysteria() {
    local confirmation profile=hy2
    require_root || return 1
    managed_paths_are_safe || { error "检测到托管路径为符号链接或指向预期目录之外，已拒绝卸载。"; return 1; }
    has_valid_installer_state || { error "未找到本脚本的有效安装状态，拒绝删除可能由其他方式创建的 Hysteria。"; return 1; }
    load_installer_state || { error "安装状态不完整或字段无效，已停止卸载。"; return 1; }
    if any_only; then profile=anytls; fi
    if any_installed; then
        any_guard || return 1
        if [[ "$profile" == hy2 ]]; then warn "此次将移除两个节点。只移除一个请用 --remove-hy2 或 --remove-anytls。"; fi
    elif [[ -e "$ANY_UNIT" || -L "$ANY_UNIT" ]]; then
        error "AnyTLS 服务存在但没有管理记录，已停止卸载。"; return 1
    fi
    printf '将删除本脚本管理的服务、配置、客户端文件和内核，不修改防火墙规则。\n'
    if [[ "${1:-}" == anytls && "$profile" == anytls ]]; then
        read -r -p "仅剩 AnyTLS，将同时清理管理命令。输入 REMOVE 确认: " confirmation || return 1
        [[ "$confirmation" == REMOVE ]] || { info "已取消。"; return 0; }
    else
        read -r -p "请输入 UNINSTALL 确认: " confirmation || { warn "输入已结束，已取消。"; return 0; }
        [[ "$confirmation" == "UNINSTALL" ]] || { warn "已取消。"; return 0; }
    fi

    UNINSTALL_PENDING=1
    save_installer_state "$profile" || { error "无法保存卸载状态，已停止操作。"; return 1; }
    watch_change disable || { error "无法安全移除证书定时任务，已停止卸载。"; return 1; }
    if any_installed; then any_remove all || return 1; fi
    if [[ "$profile" == hy2 ]]; then
        stop_hy_unit && cleanup_legacy_artifacts || { error "清理 Hy2 失败，可重新运行 --uninstall。"; return 1; }
    fi
    remove_acme_assets "$TLS_SNI" || { error "ACME 清理失败，相关文件与安装状态已保留；可重新运行 --uninstall。"; return 1; }
    save_installer_state "$profile" || { error "无法保存 ACME 清理进度，请重新运行 --uninstall。"; return 1; }
    if [[ "$profile" == hy2 ]]; then
        remove_hy_unit && remove_managed_data_files || return 1
        privacy_cleanup "$SERVICE_FILE"
        udp_restore || warn "缓冲区记录已保留，系统重启后临时值失效。"
        core_backup_remove "$HYSTERIA_BIN" hy2
    else
        rm -f -- "$RENEW_STAMP" || return 1
        if [[ "$CERT_MODE" != none ]]; then rm -f -- "$CERT_FILE" "$KEY_FILE" || return 1; fi
        remove_empty_directory "$CLIENT_DIR" || return 1
    fi
    # Creating the account with --no-create-home grants no ownership over its home.
    if [[ "$HYSTERIA_USER_OWNED" == 1 ]] && id hysteria >/dev/null 2>&1 && ! userdel hysteria >/dev/null 2>&1; then
        error "hysteria 用户仍被占用，请处理后重新运行 --uninstall。"; return 1
    fi
    rm -f "$MANAGEMENT_BIN" || { error "管理命令删除失败，安装状态已保留。"; return 1; }
    rm -f "$STATE_FILE" || { error "状态文件删除失败，请重新下载脚本运行 --uninstall 完成清理。"; return 1; }
    if ! remove_empty_directory "$CONFIG_DIR"; then
        # Keep ownership records available if final directory removal failed.
        save_installer_state "$profile" || error "无法恢复安装状态，请人工检查：$CONFIG_DIR"
        return 1
    fi
    success "卸载完成。未修改任何防火墙规则，也不会删除其他 ACME 证书。"
}

# AnyTLS uses a separate core, unit and state. Adding it must never restart Hy2.
any_paths_safe() {
    local file
    managed_paths_are_safe || return 1
    for file in "$ANY_DIR" "$ANY_BIN" "$ANY_UNIT" "$ANY_LINK" "$MANAGEMENT_BIN" \
        "$ANY_STATE" "$ANY_DIR/config.json" "$ANY_DIR/server.crt" "$ANY_DIR/server.key"; do
        [[ ! -L "$file" && "$(readlink -m -- "$file")" == "$file" ]] || return 1
        if [[ "$file" != "$ANY_DIR" && -e "$file" && ! -f "$file" ]]; then return 1; fi
    done
    [[ ! -e "$ANY_DIR" || -d "$ANY_DIR" ]]
}

any_installed() { [[ -e "$ANY_STATE" || -L "$ANY_STATE" ]]; }

any_get() { state_get_from "$ANY_STATE" "$1"; }

# Store one scheme per deployment. Packet 0 must be a single interval. On
# packet 2, "c" lets the client stop as soon as it has sent the remaining data.
new_padding() {
    LC_ALL=C od -An -v -N 128 -tu2 /dev/urandom | LC_ALL=C awk '
        function pick(lo, hi) {return lo + (pool[++k] % (hi - lo + 1))}
        function span(lo, hi, w,    a,b) {
            a=pick(lo,hi); b=a+pick(16,w)
            return a "-" b
        }
        {for (i=1; i<=NF; i++) pool[++n]=$i}
        END {
            if (n!=64) exit 1
            stop=pick(6,10)
            printf "stop=%d|0=%s",stop,span(24,72,80)
            printf "|1=%s",span(100,260,240)
            printf "|2=%s",span(320,560,220)
            extra=pick(2,4)
            for (i=0; i<extra; i++) printf ",c,%s",span(440,840,340)
            for (i=3; i<stop; i++) printf "|%d=%s",i,span(260,780,420)
            print ""
        }
    '
}

# Parse state as data, never as a JSON fragment or shell input.
padding_json() {
    [[ ${#1} -le 512 && "$1" != *$'\n'* ]] || return 1
    LC_ALL=C awk -F '[|]' '
        $1 !~ /^stop=([6-9]|10)$/ || NF!=substr($1,6)+1 {exit 1}
        {
            for (i=2; i<=NF; i++) {
                if (index($i,(i-2) "=")!=1) exit 1
                count=split(substr($i,3),segs,/,c,/)
                if ((i==4 && (count<3 || count>5)) || (i!=4 && count!=1)) exit 1
                for (j=1; j<=count; j++) {
                    if (segs[j] !~ /^[1-9][0-9]*-[1-9][0-9]*$/) exit 1
                    split(segs[j],bounds,/-/)
                    if (bounds[1]+0>=bounds[2]+0 || bounds[2]+0>(i==2 ? 160 : 1400)) exit 1
                }
            }
            printf "[\"%s\"",$1
            for (i=2; i<=NF; i++) printf ", \"%s\"",$i
            printf "]"
        }
    ' <<<"$1"
}

padding_label() {
    if [[ "$ANY_PADDING" == default ]]; then printf '内核默认'; else printf '随机方案（已保存）'; fi
}

any_load() {
    local -A fields=()
    any_paths_safe && read_record "$ANY_STATE" && [[ "${fields[owner]-}" == hy2-anytls-v1 ]] || return 1
    ANY_PADDING="${fields[padding]-default}"
    if [[ "$ANY_PADDING" != default ]]; then padding_json "$ANY_PADDING" >/dev/null || return 1; fi
    ANY_HOST="${fields[host]-}"; ANY_PORT="${fields[port]-}"; ANY_PASS="${fields[password]-}"
    ANY_CERT="${fields[cert]-}"; ANY_KEY="${fields[key]-}"
    ANY_VERSION="${fields[version]-}"; ANY_DIGEST="${fields[sha256]-}"
    if valid_ip "$ANY_HOST"; then
        [[ "$ANY_CERT" == "$CERT_FILE" && "$ANY_KEY" == "$KEY_FILE" ]] || return 1
    else
        valid_hostname "$ANY_HOST" || return 1
    fi
    valid_port "$ANY_PORT" &&
        [[ "$ANY_PORT" != 0* && "$ANY_PASS" =~ ^[a-f0-9]{48}$ && "$ANY_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ &&
           "$ANY_DIGEST" =~ ^[a-f0-9]{64}$ && "$ANY_CERT" == /* && "$ANY_KEY" == /* ]] &&
        valid_secret "$ANY_CERT" && valid_secret "$ANY_KEY"
}

any_guard() {
    local path
    any_paths_safe || { error "AnyTLS 管理路径异常，拒绝修改。"; return 1; }
    if any_installed; then
        any_load || { error "AnyTLS 安装记录不完整，请核对 $ANY_STATE。"; return 1; }
        if [[ -e "$ANY_UNIT" ]] && ! grep -Fxq '# Managed by hy2-anytls-v1' "$ANY_UNIT"; then
            error "检测到非本脚本的服务文件，已保留 $ANY_UNIT。"; return 1
        fi
        if [[ -f "$ANY_BIN" && "$(file_digest "$ANY_BIN")" != "$ANY_DIGEST" ]]; then
            error "专用 sing-box 与记录不一致，已保留 $ANY_BIN。"; return 1
        fi
    else
        for path in "$ANY_DIR" "$ANY_BIN" "$ANY_UNIT" "$ANY_LINK"; do
            [[ ! -e "$path" ]] || { error "已有未受管的路径，拒绝覆盖 $path"; return 1; }
        done
        if systemctl cat "$ANY_SERVICE" >/dev/null 2>&1; then
            error "已存在同名服务 $ANY_SERVICE，请先核实来源。"; return 1
        fi
    fi
}

file_digest() { sha256sum -- "$1" | awk '{print $1}'; }

# Pin the exact official release asset for each supported architecture.
any_asset() {
    case "$(uname -m)" in
        x86_64|amd64)
            ANY_ARCH=amd64
            ANY_SHA=af599c3122826740e6bf7fd17f5bda17727d997a7c84e915715ca2c3602568ba ;;
        aarch64|arm64)
            ANY_ARCH=arm64
            ANY_SHA=2b082a0057182ef7aa8fce812739c5f82d9d4474365bf9a9b1747971705beec1 ;;
        *) error "AnyTLS 目前只支持 Linux amd64 和 arm64。"; return 1 ;;
    esac
}

any_download() {
    core_download anytls "$1" "$ANYTLS_CORE_VERSION" "$ANY_ARCH" "$ANY_SHA"
}

any_url() {
    local host sni
    host="$(host_for_uri "$ANY_HOST")" && sni="$(uri_encode "$ANY_HOST")" || return 1
    printf 'anytls://%s@%s:%s/?sni=%s#AnyTLS-%s\n' "$ANY_PASS" "$host" "$ANY_PORT" "$sni" "$sni"
}

any_config() {
    local listen="::" padding="" array
    if [[ "$ANY_PADDING" != default ]]; then
        array="$(padding_json "$ANY_PADDING")" || return 1
        padding=$'\n    "padding_scheme": '"$array,"
    fi
    [[ -r /proc/net/if_inet6 ]] || listen=0.0.0.0
    # All JSON fields are fixed paths, validated DNS names, decimal ports or hex.
    cat <<EOF
{
  "log": {"level": "warn"},
  "inbounds": [{
    "type": "anytls", "tag": "anytls-in",
    "listen": "$listen", "listen_port": $ANY_PORT,
    "users": [{"name": "hy2-anytls", "password": "$ANY_PASS"}],$padding
    "tls": {
      "enabled": true, "server_name": "$ANY_HOST",
      "alpn": ["h2", "http/1.1"],
      "certificate_path": "$ANY_DIR/server.crt", "key_path": "$ANY_DIR/server.key"
    }
  }],
  "outbounds": [{"type": "direct", "tag": "direct"}],
  "route": {"rules": [{"ip_is_private": true, "action": "reject"}], "final": "direct"}
}
EOF
}

any_unit() { render_service_unit "$ANY_SERVICE"; }

any_write_state() {
    printf 'owner=hy2-anytls-v1\nhost=%s\nport=%s\npassword=%s\ncert=%s\nkey=%s\nversion=%s\nsha256=%s\n' \
        "$ANY_HOST" "$ANY_PORT" "$ANY_PASS" "$ANY_CERT" "$ANY_KEY" "$ANY_VERSION" "$ANY_DIGEST" || return 1
    if [[ "$ANY_PADDING" != default ]]; then printf 'padding=%s\n' "$ANY_PADDING"; fi
}

any_port_check() {
    if [[ "$ANY_PORT" == "$ACME_CHALLENGE_PORT" ]]; then
        error "TCP $ANY_PORT 需要留给证书续期，请换用其他端口。"; return 1
    fi
    check_listener TCP "$ANY_PORT" "$ANY_SERVICE" "${1:-0}"
}

any_check_cert() {
    local cert="$1" key="$2" host="$3"
    [[ -f "$cert" && -f "$key" && -r "$cert" && -r "$key" ]] || { error "请检查完整证书链和私钥路径。"; return 1; }
    validate_certificate_pair "$cert" "$key" "$host" || return 1
    certificate_is_system_trusted "$cert" || { error "请提供系统信任的完整证书链（含中间证书）。"; return 1; }
}

any_check_files() {
    any_load && [[ -x "$ANY_BIN" && "$(file_digest "$ANY_BIN")" == "$ANY_DIGEST" ]] &&
        cmp -s "$ANY_DIR/config.json" <(any_config) && cmp -s "$ANY_UNIT" <(any_unit) &&
        cmp -s "$ANY_LINK" <(any_url)
}

show_links() {
    managed_config || return 1
    if any_installed && ! any_check_files; then
        error "AnyTLS 文件与记录不一致，请运行 hy2 --diagnose。"; return 1
    fi
    if ! any_only; then client_share_url || return 1; fi
    if any_installed; then any_url; fi
}

# Only files in this operation are rolled back. In particular, adding AnyTLS
# to an old node never snapshots, restarts or restores the Hysteria service.
stage_finish() {
    local result="$1" bad=0 i
    trap - EXIT
    trap '' INT TERM
    if [[ "$changed" == 1 ]]; then
        warn "操作失败，正在恢复 $unit。"
        if [[ "$restarted" == 1 ]]; then
            systemctl stop "$unit" >/dev/null 2>&1 || bad=1
            if [[ "$stage_mode" != core && "$enabled" == 0 ]]; then systemctl disable "$unit" >/dev/null 2>&1 || bad=1; fi
        fi
        for i in "${!files[@]}"; do
            restore_snapshot_path "file$i" "${files[i]}" || bad=1
        done
        if [[ "$new_dir" == 1 ]]; then rmdir "$ANY_DIR" 2>/dev/null || true; fi
        if [[ "$stage_mode" == core ]]; then
            if ((restarted && active)); then
                systemctl start "$unit" && core_verify_running "$unit" || bad=1
            fi
        else
            systemctl daemon-reload || bad=1
        fi
        if [[ "$stage_mode" != core && "$restarted" == 1 ]]; then
            if [[ "$enabled" == 1 ]]; then systemctl enable "$unit" >/dev/null 2>&1 || bad=1; fi
            if [[ "$active" == 1 ]]; then systemctl start "$unit" || bad=1; fi
        fi
    fi
    if ((bad)); then
        error "未能完整恢复。请保留快照并检查 $TRANSACTION_DIR"; exit 1
    fi
    safe_remove_tree "$TRANSACTION_DIR" || warn "请清理包含私钥的临时目录 $TRANSACTION_DIR"
    exit "$result"
}

# The caller supplies the unit and exact list of files; this runs in a subshell.
stage_begin() {
    local i template=/tmp/hy2-transaction.XXXXXX
    stage_mode="${1:-files}"
    # Keep core checks on the binary's filesystem, including when /tmp is noexec.
    if [[ "$stage_mode" == core ]]; then template="${files[0]}.txn.XXXXXX"; fi
    TRANSACTION_DIR="$(mktemp -d "$template")" || return 1
    changed=0; restarted=0; active=0; enabled=0; new_dir=0
    trap 'stage_finish "$?"' EXIT
    trap 'exit 130' INT TERM
    if [[ "$unit" != "$SERVICE_NAME" ]] || ! any_only; then
        if systemctl is-active --quiet "$unit"; then active=1; fi
        if systemctl is-enabled --quiet "$unit" 2>/dev/null; then enabled=1; fi
    fi
    for i in "${!files[@]}"; do snapshot_path "file$i" "${files[i]}" || return 1; done
}

any_apply() (
    local unit="$ANY_SERVICE" source="$1" dir share_ip="${2:-0}" fresh=0
    local -a files=("$ANY_STATE" "$ANY_DIR/config.json" "$ANY_DIR/server.crt" "$ANY_DIR/server.key"
        "$ANY_LINK" "$ANY_UNIT" "$MANAGEMENT_BIN")
    if [[ -n "$source" ]]; then files+=("$ANY_BIN"); fi
    any_installed || fresh=1
    stage_begin || return 1
    dir="$TRANSACTION_DIR"
    # Revalidate the exact bytes being deployed in case a renewal switched symlinks.
    cp -- "$ANY_CERT" "$dir/cert" && cp -- "$ANY_KEY" "$dir/key" &&
        any_check_cert "$dir/cert" "$dir/key" "$ANY_HOST" || return 1
    any_config >"$dir/config.json" && any_url >"$dir/url" && any_unit >"$dir/unit" || return 1
    if [[ -n "$source" ]]; then
        ANY_DIGEST="$(file_digest "$source")" || return 1
        ANY_VERSION="$ANYTLS_CORE_VERSION"
    fi
    any_write_state >"$dir/state" || return 1
    if [[ -z "$source" && "$fresh" == 0 ]] &&
        cmp -s "$dir/state" "$ANY_STATE" && cmp -s "$dir/config.json" "$ANY_DIR/config.json" &&
        cmp -s "$dir/unit" "$ANY_UNIT" && cmp -s "$dir/url" "$ANY_LINK"; then
        install_management_command || return 1
        if cmp -s "$dir/cert" "$ANY_DIR/server.crt" && cmp -s "$dir/key" "$ANY_DIR/server.key"; then
            if ((active)); then live_certificate "$unit" "$ANY_DIR/server.crt" "$ANY_HOST" || return 1; fi
            info "AnyTLS 参数和证书未变化。"
        else
            refresh_pair "$unit" "$ANY_DIR" "$ANY_HOST" "$dir/cert" "$dir/key" auto || return 1
        fi
        if ((share_ip)); then watch_change enable || return 1; fi
        return 0
    fi

    changed=1
    if [[ ! -d "$ANY_DIR" ]]; then new_dir=1; fi
    install -d -m 750 -o root -g hysteria "$ANY_DIR" || return 1
    if [[ -n "$source" ]]; then atomic_install_file "$source" "$ANY_BIN" 755 || return 1; fi
    atomic_install_file "$dir/cert" "$ANY_DIR/server.crt" 640 root hysteria &&
        atomic_install_file "$dir/key" "$ANY_DIR/server.key" 640 root hysteria &&
        atomic_install_file "$dir/config.json" "$ANY_DIR/config.json" 640 root hysteria &&
        atomic_install_file "$dir/unit" "$ANY_UNIT" 644 || return 1
    if has_cmd restorecon; then restorecon -RF "$ANY_DIR" "$ANY_BIN" "$ANY_UNIT" || return 1; fi
    "$ANY_BIN" check -c "$ANY_DIR/config.json" || { error "sing-box 配置检查失败。"; return 1; }
    atomic_install_file "$dir/url" "$ANY_LINK" && atomic_install_file "$dir/state" "$ANY_STATE" &&
        install_management_command && systemctl daemon-reload || return 1
    # Only the first installation sets boot policy. Editing a stopped node must not start it.
    if ((fresh || active)); then
        restarted=1
        if ((fresh)); then systemctl enable "$unit" >/dev/null || return 1; fi
        systemctl restart "$unit" && check_service_health "$unit" && any_port_check 1 ||
            { error "AnyTLS 未稳定监听 TCP $ANY_PORT，请检查 journalctl -u $unit。"; return 1; }
        live_certificate "$unit" "$ANY_DIR/server.crt" "$ANY_HOST" || return 1
    fi
    if ((share_ip)); then watch_change enable || return 1; fi
    changed=0
)

any_arguments() {
    if (($# == 0)); then
        if valid_ip "$ANY_HOST"; then
            info "AnyTLS 正在复用 IP 证书。这里可改用域名证书，仅改端口请到菜单 2 → 2。"
            ANY_HOST=""; ANY_CERT=""; ANY_KEY=""
        fi
        ANY_HOST="$(prompt_value 'AnyTLS 直连域名' "$ANY_HOST")" || return 1
        ANY_CERT="$(prompt_value '完整证书链 PEM 绝对路径' "$ANY_CERT")" || return 1
        ANY_KEY="$(prompt_value '私钥 PEM 绝对路径' "$ANY_KEY")" || return 1
        ANY_PORT="$(prompt_value 'AnyTLS TCP 端口' "${ANY_PORT:-8443}")" || return 1
    elif (($# == 3 || $# == 4)); then
        ANY_HOST="$1"; ANY_CERT="$2"; ANY_KEY="$3"; ANY_PORT="${4-${ANY_PORT:-8443}}"
    else
        error "用法：hy2 --dual [域名 证书链路径 私钥路径 [TCP端口]]"; return 1
    fi
    valid_hostname "$ANY_HOST" && [[ "$ANY_HOST" == *.* ]] ||
        { error "请填写已解析到本机的域名，不含协议或端口。"; return 1; }
    valid_port "$ANY_PORT" || { error "请填写 1 到 65535 的 TCP 端口。"; return 1; }
    ANY_PORT=$((10#$ANY_PORT))
    [[ "$ANY_CERT" == /* && "$ANY_KEY" == /* ]] && valid_secret "$ANY_CERT" && valid_secret "$ANY_KEY" ||
        { error "请填写证书和密钥的绝对路径。"; return 1; }
    any_check_cert "$ANY_CERT" "$ANY_KEY" "$ANY_HOST"
}

shared_ip_source() {
    if [[ "$TLS_INSECURE" != 0 || "$CERT_MODE" == selfsigned ]] || ! valid_ip "$TLS_SNI"; then
        error "复用需要 Hy2 正在使用可信公网 IP 证书。原节点保留，也可以使用 --dual 导入域名证书。"; return 1
    fi
    any_check_cert "$CERT_FILE" "$KEY_FILE" "$TLS_SNI" || return 1
    ANY_HOST="$TLS_SNI"; ANY_CERT="$CERT_FILE"; ANY_KEY="$KEY_FILE"
}

# Create the shared certificate source and account without a Hy2 service,
# config, kernel or credentials. any_apply handles the sing-box transaction.
prepare_any_only() {
    local ip_mode="$1" identifier=""
    if any_only; then
        if [[ "$ip_mode" == 0 ]]; then return 0; fi
        if [[ "$CERT_MODE" != none ]]; then shared_ip_source; return; fi
    else
        fetch_public_ip || { error "无法取得 VPS 公网 IP。"; return 1; }
        CERT_MODE=none; TLS_SNI=""; TLS_INSECURE=0; TLS_PIN_SHA256=""
        HY_CERT_SOURCE=""; HY_KEY_SOURCE=""; HYSTERIA_CORE_OWNED=0; HYSTERIA_USER_OWNED=0
        ACME_OWNED=0; ACME_CERT_OWNED=0; UNINSTALL_PENDING=0
    fi
    if ((ip_mode)); then identifier="$PUBLIC_IP"; fi
    TRANSACTION_ANY_ONLY=1
    begin_transaction "$identifier" || return 1
    if ! id hysteria >/dev/null 2>&1; then
        ensure_hysteria_user || return 1
        HYSTERIA_USER_OWNED=1
    fi
    install -d -m 750 -o root -g hysteria "$CONFIG_DIR" &&
        install -d -m 700 -o root -g root "$CLIENT_DIR" || return 1
    if ((ip_mode)); then
        CERT_MODE="ip-acme"
        issue_acme_certificate "$identifier" ip-acme && shared_ip_source && any_port_check || return 1
    fi
    save_installer_state anytls
}

dual_install() (
    local new_hy=0 source="" dir="" share_ip=0 standalone=0 TRANSACTION_ANY_ONLY=0
    case "${1:-}" in
        --dual) shift ;;
        --anytls) standalone=1; share_ip=1; shift ;;
        --anytls-domain) standalone=1; shift ;;
        --dual-ip) share_ip=1; shift ;;
    esac
    trap on_signal INT TERM
    trap 'if [[ "$TRANSACTION_ANY_ONLY" == 1 && "$TRANSACTION_ACTIVE" == 1 ]]; then rollback_transaction; fi
          if [[ -n "$dir" ]]; then safe_remove_tree "$dir" || warn "请清理 $dir"; fi' EXIT
    require_root && detect_os && ensure_install_scope_safe && any_asset || return 1
    ANY_HOST=""; ANY_CERT=""; ANY_KEY=""; ANY_PORT=""; ANY_PASS=""; ANY_VERSION=""
    ACME_CHALLENGE_PORT=""; ACME_CHALLENGE_METHOD=""; ACME_WEBROOT=""
    any_guard || return 1
    if any_only; then
        managed_config || return 1
        if ((!standalone)); then new_hy=1; fi
    elif has_valid_installer_state; then
        checked_config || return 1
        standalone=0
    else
        if any_installed; then error "缺少管理记录，请先核对。"; return 1; fi
        if ((!standalone)); then new_hy=1; fi
    fi
    install_dependencies && check_crypto_capabilities || return 1
    if ((share_ip)); then
        [[ $# -le 1 ]] || { error "只需指定一个 AnyTLS TCP 端口。"; return 1; }
        ANY_PORT="${1-${ANY_PORT:-8443}}"
        valid_port "$ANY_PORT" || { error "TCP 端口必须是 1 到 65535。"; return 1; }
        ANY_PORT=$((10#$ANY_PORT))
        if ((standalone || new_hy)); then
            if ! any_only || [[ "$CERT_MODE" == none ]]; then select_acme_challenge_port || return 1; fi
        else shared_ip_source || return 1; fi
        watch_paths_safe && has_cmd timeout || { error "请检查证书定时任务路径及 timeout 命令。"; return 1; }
    else
        any_arguments "$@" || return 1
    fi
    any_port_check || return 1
    if [[ -z "$ANY_PASS" ]]; then
        ANY_PASS="$(random_secret 48)" && ANY_PADDING="$(new_padding)" &&
            padding_json "$ANY_PADDING" >/dev/null || { error "生成 AnyTLS 凭据或填充方案失败。"; return 1; }
    fi
    [[ "$ANY_PASS" =~ ^[a-f0-9]{48}$ ]] || return 1
    # Changing a node must not implicitly replace an independently updated core.
    if [[ ! -x "$ANY_BIN" ]]; then
        if [[ -n "$ANY_VERSION" && "$ANY_VERSION" != "$ANYTLS_CORE_VERSION" ]]; then
            error "专用内核缺失，请先恢复 sing-box v$ANY_VERSION，未改动节点。"; return 1
        fi
        has_cmd tar && has_cmd gzip && has_cmd sha256sum || { error "请先安装 tar、gzip 和 coreutils。"; return 1; }
        dir="$(mktemp -d /tmp/hy2-transaction.XXXXXX)" || return 1
        any_download "$dir" || return 1
        source="$dir/core"
    fi
    if ((standalone)); then
        prepare_any_only "$share_ip" || return 1
    elif ((new_hy)); then
        fetch_public_ip || { error "无法取得 VPS 公网 IP。"; return 1; }
        if ((share_ip)); then ANY_HOST="$PUBLIC_IP"; fi
        SERVER_ADDRESS="$ANY_HOST"; TLS_SNI="$ANY_HOST"; SERVER_PORT=443; NODE_NAME=hy2; OBFS_TYPE=salamander
        AUTH_PASSWORD="$(random_secret 32)" && OBFS_PASSWORD="$(random_secret 32)" || return 1
        if ((share_ip)); then
            perform_install ip-acme "" "" dual && shared_ip_source && any_port_check || return 1
        else
            perform_install existing "$ANY_CERT" "$ANY_KEY" dual || return 1
        fi
        success "Hy2 已在 UDP 443 运行，请确保安全组和防火墙允许该端口。"
    else
        info "原 Hy2 服务、密码、证书和 UDP 端口保持不变。"
    fi
    if ((share_ip && !standalone)); then
        check_served_certificate "$SERVICE_NAME" "$CERT_FILE" "$TLS_SNI" check ||
            { error "Hy2 的实际握手未通过。请先运行 --cert-check。"; return 1; }
    fi
    if ! any_apply "$source" "$share_ip"; then
        error "未能应用 AnyTLS，请查看上方错误。"; return 1
    fi
    if ((TRANSACTION_ANY_ONLY)); then commit_transaction || warn "请按上方路径清理快照。"; fi
    if systemctl is-active --quiet "$ANY_SERVICE"; then
        success "AnyTLS 已在 TCP $ANY_PORT 运行。请在安全组和防火墙放行该端口。"
    elif systemctl is-failed --quiet "$ANY_SERVICE"; then
        error "AnyTLS 配置已保存，但服务运行失败。请在菜单 2 → 1 查看日志。"; return 1
    else
        info "AnyTLS 配置已保存（TCP $ANY_PORT），服务未启动。可在菜单 2 → 1 启动。"
    fi
    info "AnyTLS 填充策略为$(padding_label)。"
    if ((share_ip)); then
        info "已启用 IP 证书，每 4 小时检查与同步。换证无需重新导入。"
        if [[ "$CERT_MODE" == existing && -z "$HY_CERT_SOURCE" ]]; then
            warn "这份旧版证书没有记录源路径，续期后需先重新导入证书。"
        fi
    else
        info "源证书续期后执行 hy2 --refresh-certs 同步，也可运行 hy2 --cert-watch enable 开启定时同步。"
    fi
    info "分享链接含密码，请妥善保管。"
    show_links
)

# Only connect to the local service. Logs and the short-lived client credentials
# stay in a private directory. A stale leaf is distinct from a network failure.
live_certificate() (
    local unit="$1" file="$2" host="$3" dir expected given password rc=0
    local -a verify
    expected="$(certificate_pin "$file")" && [[ "${expected//:/}" =~ ^[a-fA-F0-9]{64}$ ]] || return 1
    dir="$(mktemp -d /tmp/hy2-certcheck.XXXXXX)" || return 1
    trap 'safe_remove_tree "$dir"' EXIT
    trap 'exit 130' INT TERM
    if [[ "$unit" == "$ANY_SERVICE" ]]; then
        any_port_check 1 || return 1
        if valid_ip "$host"; then verify=(-noservername -verify_ip "$host")
        else verify=(-servername "$host" -verify_hostname "$host"); fi
        timeout -k 2 8 openssl s_client -connect "127.0.0.1:$ANY_PORT" "${verify[@]}" \
            -verify_return_error -showcerts </dev/null >"$dir/peer" 2>"$dir/log" || rc=$?
        if given="$(certificate_pin "$dir/peer")" && [[ -n "$given" && "$given" != "$expected" ]]; then
            error "AnyTLS 实际出示的证书与磁盘证书不同。"; return 2
        fi
        if ((rc != 0)) || [[ "$given" != "$expected" ]]; then
            error "AnyTLS 本机 TLS 握手未通过，请核对证书链和 TCP 监听。"; return 1
        fi
    else
        check_udp_port_available 1 || return 1
        password="$(random_secret 32)" || return 1
        write_client_connection_block "127.0.0.1:$SERVER_PORT" >"$dir/probe.yaml" || return 1
        if [[ "$TLS_INSECURE" == 0 ]]; then
            printf '  pinSHA256: "%s"\n' "$expected" >>"$dir/probe.yaml" || return 1
        elif ! certificate_pin_matches; then
            error "自签名证书与原指纹不同。"; return 1
        fi
        printf 'socks5:\n  listen: "127.0.0.1:0"\n  username: check\n  password: "%s"\n' "$password" >>"$dir/probe.yaml" || return 1
        # The official client stays running once authenticated. Bound its lifetime.
        timeout -k 2 5 "$HYSTERIA_BIN" client --disable-update-check -c "$dir/probe.yaml" \
            </dev/null >"$dir/log" 2>&1 || rc=$?
        if grep -Fq 'no certificate matches the pinned hash' "$dir/log"; then
            error "Hy2 实际出示的证书与磁盘证书不同。"; return 2
        fi
        if [[ "$rc" != 124 && "$rc" != 0 ]] || ! grep -Fq 'connected to server' "$dir/log"; then
            error "Hy2 本机握手未通过，请核对证书、认证、混淆和 UDP 监听。"; return 1
        fi
    fi
    success "$unit 本机握手通过，实际证书与磁盘一致。"
)

cert_expiry() {
    local line
    line="$(LC_ALL=C openssl x509 -in "$1" -enddate -noout 2>/dev/null)" || return 1
    [[ "$line" == notAfter=?* ]] || return 1
    LC_ALL=C date -u -d "${line#notAfter=}" +%s
}

cert_lifetime() {
    local unit="$1" file="$2" host="$3" expiry remaining limit=1209600 issuer
    expiry="$(cert_expiry "$file")" || { error "$unit 无法读取证书有效期。"; return 1; }
    remaining=$((expiry - $(date +%s)))
    if valid_ip "$host"; then limit=259200; fi
    issuer="$(openssl x509 -noout -issuer -in "$file" -nameopt RFC2253 2>/dev/null)" || return 1
    printf '%s  %s\n  到期时间 %s，剩余 %d 小时\n' "$unit" "$issuer" \
        "$(date -u -d "@$expiry" '+%F %T UTC')" "$((remaining / 3600))"
    if ((remaining < 86400)); then
        error "$unit 证书已过期或剩余不足 24 小时，请立即检查续期和部署。"; return 1
    elif ((remaining < limit)); then
        warn "$unit 证书剩余不足 $((limit / 86400)) 天，请关注续期进度。"
    fi
}

# The timer is local to this installer. Never replace an unrelated unit or
# import cron settings from an external certificate provider.
watch_unit() {
    printf '%s\n' '# Managed by hy2-cert-watch-v1'
    if [[ "$1" == "$WATCH_SERVICE" ]]; then
        cat <<EOF
[Unit]
Description=Check and synchronize Hy2 and AnyTLS certificates
After=network-online.target
ConditionPathExists=$STATE_FILE

[Service]
Type=oneshot
UMask=0077
TimeoutStartSec=12min
ExecStart=$MANAGEMENT_BIN --cert-watch run
EOF
    else
        cat <<EOF
[Unit]
Description=Check Hy2 certificates every four hours

[Timer]
OnCalendar=*-*-* 00/4:17:00
RandomizedDelaySec=10min
Persistent=true
Unit=$WATCH_SERVICE

[Install]
WantedBy=timers.target
EOF
    fi
}

watch_paths_safe() {
    local path
    for path in "$WATCH_UNIT" "$WATCH_SCHEDULE"; do
        [[ ! -L "$path" && "$(readlink -m -- "$path")" == "$path" ]] || return 1
        if [[ -e "$path" ]]; then
            [[ -f "$path" && "$(head -n 1 "$path")" == '# Managed by hy2-cert-watch-v1' ]] || return 1
        elif systemctl cat "${path##*/}" >/dev/null 2>&1; then
            return 1
        fi
    done
}

watch_active() {
    cmp -s "$WATCH_UNIT" <(watch_unit "$WATCH_SERVICE") &&
        cmp -s "$WATCH_SCHEDULE" <(watch_unit "$WATCH_TIMER") &&
        systemctl is-enabled --quiet "$WATCH_TIMER" && systemctl is-active --quiet "$WATCH_TIMER"
}

watch_status() {
    local next result
    if ! watch_active; then
        warn "证书定时检查未启用或配置异常，可运行 hy2 --cert-watch enable。"; return 1
    fi
    next="$(systemctl show -p NextElapseUSecRealtime --value "$WATCH_TIMER")" || return 1
    result="$(systemctl show -p Result --value "$WATCH_SERVICE")" || return 1
    info "每 4 小时检查一次。下次检查时间 $next"
    if [[ "$result" != success ]]; then
        error "上一次定时检查异常。请查看 journalctl -u $WATCH_SERVICE -n 40。"; return 1
    fi
}

watch_change() (
    local action="$1" unit="$WATCH_TIMER"
    local -a files=("$WATCH_UNIT" "$WATCH_SCHEDULE")
    require_root && managed_paths_are_safe && has_valid_installer_state || return 1
    if [[ "$action" == disable && ! -e "$WATCH_UNIT" && ! -L "$WATCH_UNIT" &&
          ! -e "$WATCH_SCHEDULE" && ! -L "$WATCH_SCHEDULE" ]]; then return 0; fi
    watch_paths_safe || { error "同名证书任务不受本脚本管理，已保留。"; return 1; }
    if [[ "$action" == enable ]]; then
        installation_is_not_pending_uninstall && has_cmd timeout && [[ ! -L "$MANAGEMENT_BIN" ]] || return 1
        files+=("$MANAGEMENT_BIN")
    fi
    stage_begin || return 1
    if [[ "$action" == enable ]]; then
        changed=1
        install_management_command || return 1
        if ! watch_active; then
            watch_unit "$WATCH_SERVICE" >"$TRANSACTION_DIR/service" &&
                watch_unit "$WATCH_TIMER" >"$TRANSACTION_DIR/timer" &&
                atomic_install_file "$TRANSACTION_DIR/service" "$WATCH_UNIT" 644 &&
                atomic_install_file "$TRANSACTION_DIR/timer" "$WATCH_SCHEDULE" 644 || return 1
            if has_cmd restorecon; then restorecon -F "$WATCH_UNIT" "$WATCH_SCHEDULE" || return 1; fi
            systemctl daemon-reload || return 1
            restarted=1
            systemctl enable "$unit" >/dev/null && systemctl restart "$unit" && watch_active || return 1
        fi
        changed=0
        success "证书定时检查已开启，原签发工具仍负责续期。"
        update_owned_hook hot || warn "已保留旧续期指令，Hy2 续期时仍可能重启。可在签发任务结束后重试 --cert-watch enable。"
    else
        changed=1
        if [[ -f "$WATCH_SCHEDULE" ]]; then
            restarted=1
            systemctl disable --now "$unit" >/dev/null || return 1
        fi
        rm -f -- "$WATCH_UNIT" "$WATCH_SCHEDULE" && systemctl daemon-reload || return 1
        changed=0
        success "证书定时检查已移除。原有签发和续期任务保留。"
    fi
)

refresh_pair() (
    local unit="$1" target="$2" host="$3" chain="$4" key="$5" old_expiry new_expiry
    local -a files=("$target/server.crt" "$target/server.key")
    [[ "$chain" == /* && "$key" == /* && -f "$chain" && -f "$key" ]] ||
        { error "无法读取 $unit 的源证书或私钥。"; return 1; }
    stage_begin || return 1
    cp -- "$chain" "$TRANSACTION_DIR/cert" && cp -- "$key" "$TRANSACTION_DIR/key" &&
        any_check_cert "$TRANSACTION_DIR/cert" "$TRANSACTION_DIR/key" "$host" || return 1
    if cmp -s "$TRANSACTION_DIR/cert" "${files[0]}" && cmp -s "$TRANSACTION_DIR/key" "${files[1]}"; then
        info "$unit 证书无变化。"; return 0
    fi
    if [[ "${6:-}" == auto ]] && old_expiry="$(cert_expiry "${files[0]}")"; then
        new_expiry="$(cert_expiry "$TRANSACTION_DIR/cert")" || return 1
        if ((new_expiry < old_expiry)); then
            error "$unit 源证书到期更早，已保留原证书。确认换证后可手动执行 --refresh-certs。"; return 1
        fi
    fi
    changed=1
    atomic_install_file "$TRANSACTION_DIR/key" "${files[1]}" 640 root hysteria &&
        atomic_install_file "$TRANSACTION_DIR/cert" "${files[0]}" 640 root hysteria || return 1
    if has_cmd restorecon; then restorecon -F "${files[@]}" || return 1; fi
    if [[ "$active" == 1 ]]; then
        confirm_hot_certificate "$unit" "${files[0]}" "$host" changed ||
            { error "$unit 换证后未通过握手检查。"; return 1; }
    fi
    changed=0
    success "$unit 证书已同步。"
)

refresh_imports() {
    local count=0 failed=0
    require_root && managed_config || return 1
    if [[ "$CERT_MODE" == existing && -n "$HY_CERT_SOURCE" ]]; then
        count=1
        refresh_pair "$SERVICE_NAME" "$CONFIG_DIR" "$TLS_SNI" "$HY_CERT_SOURCE" "$HY_KEY_SOURCE" || failed=1
    fi
    if any_installed; then
        count=1
        any_cert_ready 1 && refresh_pair "$ANY_SERVICE" "$ANY_DIR" "$ANY_HOST" "$ANY_CERT" "$ANY_KEY" || failed=1
    fi
    ((count)) || { error "没有记录源路径的导入证书。"; return 1; }
    return "$failed"
}

# Do not compete with the normal acme.sh cron job. A late order gets a
# bounded, non-forced retry for this identifier only. Never recreate orders.
retry_owned_order() (
    local now="$1" unit="$SERVICE_NAME" last=0 result=0 field
    local -a files=("$CERT_FILE" "$KEY_FILE")
    [[ "$ACME_CERT_OWNED" == 1 && -x "$ACME_HOME/acme.sh" ]] && acme_deployment_matches "$TLS_SNI" || return 1
    for field in Le_RealCertPath Le_RealCACertPath; do
        if [[ -n "$(acme_config_value "$TLS_SNI" "$field" 2>/dev/null)" ]]; then
            error "订单还部署到其他路径，本轮不补续，请检查原续期任务。"; return 1
        fi
    done
    if [[ -e "$RENEW_STAMP" ]]; then
        [[ -f "$RENEW_STAMP" && ! -L "$RENEW_STAMP" ]] || return 1
        last="$(<"$RENEW_STAMP")"
        [[ "$last" =~ ^[0-9]{1,11}$ ]] || return 1
        if ((now >= 10#$last && now - 10#$last < 10800)); then
            warn "最近 3 小时已尝试补续，保留下次定时检查。"; return 1
        fi
    fi
    if acme_busy; then
        warn "acme.sh 正在运行，本轮不并发续期。"; return 1
    fi
    stage_begin || return 1
    printf '%s\n' "$now" >"$TRANSACTION_DIR/attempt" &&
        atomic_install_file "$TRANSACTION_DIR/attempt" "$RENEW_STAMP" || return 1
    info "原订单已超过计划续期时间，尝试补续一次。"
    changed=1
    timeout -k 15 480 "$ACME_HOME/acme.sh" --renew -d "$TLS_SNI" --ecc \
        >"$TRANSACTION_DIR/renew.log" 2>&1 || result=$?
    # An older or custom hook might have restarted Hy2 itself. Restore the
    # prior running state on rollback only if the service actually failed.
    if [[ "$active" == 1 ]] && systemctl is-failed --quiet "$unit"; then restarted=1; fi
    if cmp -s "$TRANSACTION_DIR/file0" "$CERT_FILE" && cmp -s "$TRANSACTION_DIR/file1" "$KEY_FILE"; then
        changed=0
        error "补续未更新证书（acme.sh 返回 $result），请检查订单和验证端口。"; return 1
    fi
    any_check_cert "$CERT_FILE" "$KEY_FILE" "$TLS_SNI" ||
        { error "补续后的证书校验失败。"; return 1; }
    if [[ "$active" == 1 ]]; then
        confirm_hot_certificate "$unit" "$CERT_FILE" "$TLS_SNI" changed || return 1
    fi
    changed=0
    if ((result != 0)); then
        error "证书已更新，但 acme.sh 返回 $result，请核对部署钩子。"; return 1
    fi
    success "补续成功。"
)

inspect_acme() {
    local action="$1" next now expiry failed=0 window=172800
    [[ -x "$ACME_HOME/acme.sh" ]] && acme_deployment_matches "$TLS_SNI" &&
        [[ "$(acme_config_value "$TLS_SNI" Le_Domain)" == "$TLS_SNI" ]] ||
        { error "缺少 acme.sh 或订单部署路径、标识与当前节点不符，未发起续期。"; return 1; }
    if ! acme_cron_present || ! { systemctl is-active --quiet cron.service || systemctl is-active --quiet crond.service; }; then
        error "未确认 acme.sh 的 cron 任务和运行状态，请检查原续期任务。"; failed=1
    fi
    describe_acme_hook
    next="$(acme_config_value "$TLS_SNI" Le_NextRenewTime)" && [[ "$next" =~ ^[1-9][0-9]{8,10}$ ]] ||
        { error "无法确认订单的下次续期时间，未发起补续。"; return 1; }
    expiry="$(cert_expiry "$CERT_FILE")" && now="$(date +%s)" || return 1
    info "acme.sh 计划续期时间 $(date -u -d "@$next" '+%F %T UTC')"
    if [[ "$ACME_CERT_OWNED" != 1 ]]; then info "此订单由外部管理。脚本检查结果并同步证书，不接管签发。"; fi
    if ((next >= expiry)); then
        error "续期计划不早于证书到期时间，请检查 acme.sh 订单。"; return 1
    fi
    if [[ "$CERT_MODE" == domain-acme ]]; then window=604800; fi
    if ((now >= next + 14400 && expiry - now <= window)); then
        if [[ "$action" == run && "$ACME_CERT_OWNED" == 1 ]]; then
            retry_owned_order "$now" || failed=1
        else
            error "订单已过计划续期时间，需检查原签发任务。外部订单不会被接管。"; failed=1
        fi
    fi
    return "$failed"
}

# Both servers support live updates. Give file watchers a chance to observe
# both renames. A timeout or a failed authentication is never a stale leaf.
confirm_hot_certificate() {
    local unit="$1" file="$2" host="$3" mode="$4" first=0 second=0 result digest
    digest="$(file_digest "$file")" || return 1
    if [[ "$mode" == changed && "$unit" == "$ANY_SERVICE" ]]; then sleep 1; fi
    result="$(live_certificate "$unit" "$file" "$host" 2>&1)" || first=$?
    if ((first == 0)); then printf '%s\n' "$result"; return 0; fi
    if [[ "$mode" == check || ( "$mode" != changed && "$first" != 2 ) ]]; then
        printf '%s\n' "$result" >&2; return "$first"
    fi
    sleep 2
    result="$(live_certificate "$unit" "$file" "$host" 2>&1)" || second=$?
    if ((second == 0)); then printf '%s\n' "$result"; return 0; fi
    if ((first != 2 || second != 2)); then printf '%s\n' "$result" >&2; return 1; fi
    # Do not act on a concurrent rotation or a manual stop.
    [[ "$(file_digest "$file")" == "$digest" ]] && systemctl is-active --quiet "$unit" ||
        { warn "$unit 文件或运行状态在检查期间变化，取消重启。"; return 1; }
    warn "$unit 两次握手仍出示旧证书，仅重启该服务一次，现有连接会中断。"
    if [[ "$mode" == changed ]]; then restarted=1; fi
    systemctl try-restart "$unit" && check_service_health "$unit" &&
        live_certificate "$unit" "$file" "$host"
}

check_served_certificate() {
    local unit="$1" file="$2" host="$3" action="$4" state
    state="$(systemctl is-active "$unit" 2>/dev/null)" || true
    if [[ "$state" == inactive ]]; then
        warn "$unit 已停止，仅检查磁盘证书，不会启动服务。"; return 0
    fi
    [[ "$state" == active ]] || { error "$unit 状态异常，请检查服务日志。"; return 1; }
    confirm_hot_certificate "$unit" "$file" "$host" "$action"
}

inspect_pair() {
    local action="$1" unit="$2" target="$3" host="$4" chain="$5" key="$6" failed=0 synced=0
    local crt="$target/server.crt" priv="$target/server.key"
    if [[ "$unit" == "$SERVICE_NAME" ]]; then crt="$CURRENT_CERT_FILE"; priv="$CURRENT_KEY_FILE"; fi
    if [[ -n "$chain" ]] && { ! cmp -s "$chain" "$crt" || ! cmp -s "$key" "$priv"; }; then
        if [[ "$action" == run ]]; then
            if refresh_pair "$unit" "$target" "$host" "$chain" "$key" auto; then synced=1; else failed=1; action=check; fi
        else
            error "$unit 源文件不可读或尚未同步，请核对后执行 hy2 --refresh-certs。"; failed=1
        fi
    fi
    # After removing Hy2 the imported pair is a source for AnyTLS, with no Hy2 listener.
    if [[ "$unit" == "$SERVICE_NAME" ]] && any_only; then
        unit="受管证书源"; action=disk
    fi
    cert_lifetime "$unit" "$crt" "$host" || failed=1
    if [[ "$unit" == "$SERVICE_NAME" && "$CERT_MODE" == selfsigned ]]; then
        validate_certificate_pair "$crt" "$priv" "$host" && certificate_pin_matches || return 1
        warn "当前为自签名证书，不自动换证。请保留客户端指纹。"
    else
        any_check_cert "$crt" "$priv" "$host" || return 1
    fi
    if [[ "$action" != disk && "$synced" == 0 ]]; then check_served_certificate "$unit" "$crt" "$host" "$action" || failed=1; fi
    return "$failed"
}

any_cert_ready() {
    any_check_files || { error "AnyTLS 配置、链接或内核与记录不符，请核对 $ANY_DIR。"; return 1; }
    if valid_ip "$ANY_HOST" && [[ "$1" != 1 || "$TLS_SNI" != "$ANY_HOST" || "$TLS_INSECURE" != 0 ]]; then
        error "安装记录与 AnyTLS 的 IP 证书来源不一致，已保留原副本。"; return 1
    fi
}

certificate_cycle() (
    local action="$1" failed=0 source_ok=0 only=0
    require_root && managed_paths_are_safe && has_valid_installer_state && installation_is_not_pending_uninstall &&
        has_cmd timeout || { error "请先确认安装记录、受管路径和 timeout 命令。"; return 1; }
    if any_only; then only=1; fi
    if managed_config; then
        source_ok=1
        if ((!only)); then info "Hy2 证书模式 $CERT_MODE"; fi
        if [[ "$CERT_MODE" == *-acme ]]; then inspect_acme "$action" || failed=1; fi
        if [[ "$CERT_MODE" == existing && -z "$HY_CERT_SOURCE" ]]; then
            warn "旧版未记录证书来源，续期后需手动导入。"
        fi
        if ((!only)) || [[ -n "$HY_CERT_SOURCE" ]]; then
            inspect_pair "$action" "$SERVICE_NAME" "$CONFIG_DIR" "$TLS_SNI" "$HY_CERT_SOURCE" "$HY_KEY_SOURCE" || failed=1
        fi
    elif ((only)); then
        return 1
    else
        error "无法核对 Hy2 安装记录或配置，已跳过 Hy2。"; failed=1
    fi
    if any_installed; then
        if any_cert_ready "$source_ok"; then
            if valid_ip "$ANY_HOST"; then
                info "AnyTLS 使用受管 IP 证书副本。"
                if [[ "$action" == check ]] && ! watch_active; then
                    warn "定时同步已关闭或配置异常，可执行 hy2 --cert-watch enable。"
                fi
            else info "AnyTLS 使用外部域名证书。"; fi
            inspect_pair "$action" "$ANY_SERVICE" "$ANY_DIR" "$ANY_HOST" "$ANY_CERT" "$ANY_KEY" || failed=1
        else failed=1; fi
    fi
    if ((failed)); then error "证书检查发现问题，请查看上方信息。"; return 1; fi
    success "证书检查完成。"
)

watch_command() {
    [[ $# == 1 ]] || { error "用法：hy2 --cert-watch enable|status|run|disable|restore-hook"; return 1; }
    case "$1" in
        enable) managed_config && watch_change enable ;;
        disable) watch_change disable ;;
        restore-hook)
            if any_only; then error "仅运行 AnyTLS 时没有 Hy2 重启指令可恢复。"; return 1; fi
            checked_config && update_owned_hook legacy ;;
        run) certificate_cycle run ;;
        status) watch_status ;;
        *) error "用法：hy2 --cert-watch enable|status|run|disable|restore-hook"; return 1 ;;
    esac
}

any_diagnose() {
    printf '\nAnyTLS 诊断\n'
    any_cert_ready 1 || return 1
    inspect_pair disk "$ANY_SERVICE" "$ANY_DIR" "$ANY_HOST" "$ANY_CERT" "$ANY_KEY" &&
        "$ANY_BIN" check -c "$ANY_DIR/config.json" &&
        systemctl is-active --quiet "$ANY_SERVICE" && any_port_check 1 ||
        { error "[FAIL] 请检查 AnyTLS 证书、配置及 TCP $ANY_PORT 监听。"; return 1; }
    printf '[OK] AnyTLS TCP %s，sing-box v%s，服务、证书与分享链接正常。\n' "$ANY_PORT" "$ANY_VERSION"
    printf '[OK] AnyTLS 填充策略为%s。\n' "$(padding_label)"
    if valid_ip "$ANY_HOST"; then info "AnyTLS 使用受管 IP 证书副本。"; fi
}

any_remove() {
    if [[ "${1:-}" != all ]] && any_only; then uninstall_hysteria anytls; return; fi
    any_installed && any_guard || { error "没有可安全移除的 AnyTLS 记录。"; return 1; }
    if [[ "${1:-}" != all ]]; then
        local confirm
        read -r -p "仅移除 AnyTLS，保留 Hy2 和源证书。输入 REMOVE 确认: " confirm || return 1
        [[ "$confirm" == REMOVE ]] || { info "已取消。"; return 0; }
    fi
    if [[ -f "$ANY_UNIT" ]]; then
        systemctl disable --now "$ANY_SERVICE" || return 1
    elif systemctl is-active --quiet "$ANY_SERVICE"; then
        error "服务仍在运行但管理文件已缺失，已停止删除。"; return 1
    fi
    rm -f -- "$ANY_UNIT" "$ANY_BIN" "$ANY_DIR/config.json" "$ANY_DIR/server.crt" "$ANY_DIR/server.key" "$ANY_LINK" || return 1
    privacy_cleanup "$ANY_UNIT"
    core_backup_remove "$ANY_BIN" anytls
    systemctl daemon-reload && rm -f -- "$ANY_STATE" && remove_empty_directory "$ANY_DIR" || return 1
    success "AnyTLS 已移除，外部证书和私钥保留。"
}

change_padding() (
    local unit="$ANY_SERVICE" mode="${1:-}" scheme
    local -a files=("$ANY_DIR/config.json" "$ANY_STATE" "$MANAGEMENT_BIN")
    require_root && installation_is_not_pending_uninstall && any_installed && any_check_files ||
        { error "请先安装 AnyTLS 或核对现有配置、内核和链接。"; return 1; }
    [[ "$#" == 1 ]] || { error "用法：hy2 --anytls-padding random|rotate|default"; return 1; }
    case "$mode" in
        random|rotate)
            if [[ "$mode" == random && "$ANY_PADDING" != default ]]; then
                info "已启用随机填充，沿用原方案。"; return 0
            fi
            scheme="$(new_padding)" && padding_json "$scheme" >/dev/null && [[ "$scheme" != "$ANY_PADDING" ]] ||
                { error "未能生成新的有效填充方案。"; return 1; }
            ANY_PADDING="$scheme" ;;
        default)
            if [[ "$ANY_PADDING" == default ]]; then info "已在使用默认填充。"; return 0; fi
            ANY_PADDING=default ;;
        *) error "请选择 random、rotate 或 default。"; return 1 ;;
    esac
    stage_begin || return 1
    any_config >"$TRANSACTION_DIR/next.json" && any_write_state >"$TRANSACTION_DIR/state" &&
        "$ANY_BIN" check -c "$TRANSACTION_DIR/next.json" || { error "填充配置预检失败。"; return 1; }
    changed=1
    atomic_install_file "$TRANSACTION_DIR/next.json" "$ANY_DIR/config.json" 640 root hysteria &&
        atomic_install_file "$TRANSACTION_DIR/state" "$ANY_STATE" && install_management_command || return 1
    if has_cmd restorecon; then restorecon -F "${files[@]}" || return 1; fi
    if [[ "$active" == 1 ]]; then
        restarted=1
        systemctl restart "$unit" && check_service_health "$unit" && any_port_check 1 ||
            { error "更换填充方案后 AnyTLS 服务未正常启动。"; return 1; }
    else
        warn "AnyTLS 保持停止，下次启动时应用。"
    fi
    changed=0
    success "AnyTLS 已改用$(padding_label)，不需要重新导入节点。"
)

padding_menu() {
    local choice
    any_installed && any_load || { error "请先安装 AnyTLS 或核对安装记录。"; return 1; }
    menu_choices "AnyTLS · 填充设置（当前为$(padding_label)）"$'\n更改会重启运行中的 AnyTLS，原链接仍可用。' \
        '启用随机填充' '重新生成随机方案' '恢复默认填充' || return 0
    case "$choice" in
        1) change_padding random ;;
        2) change_padding rotate ;;
        3) change_padding default ;;
        0|"") return 0 ;;
        *) warn "无效选项。" ;;
    esac
}

# Bash read writes to the calling menu's local choice.
menu_read() {
    printf '\n  0) %s（回车）\n' "${1:-返回}"
    read -r -p '请选择 > ' choice || return 1
    choice="${choice:-0}"
}

menu_choices() {
    local index=1 option
    printf '\n%s\n' "$1"
    shift
    for option; do
        printf '  %d) %s\n' "$index" "$option"
        ((++index))
    done
    menu_read
}

hy_install_menu() {
    local choice
    menu_choices '安装 Hy2 · UDP' '快速安装（UDP 443，自动配置证书）' '自定义端口、密码和证书' || return 0
    case "$choice" in
        1) quick_install 0 ;;
        2) custom_install ;;
        0) return 0 ;;
        *) warn "请输入 0 到 2。" ;;
    esac
}

any_install_menu() {
    local choice port=8443 ip=--anytls title='安装 AnyTLS · TCP' method='自动申请或复用 IP 证书（无需域名）'
    if [[ "${1:-}" == both ]]; then
        ip=--dual-ip; title='同时安装 Hy2 和 AnyTLS'
    elif any_installed; then
        any_load || { error "请核对 AnyTLS 记录。"; return 1; }
        port="$ANY_PORT"; title=$'AnyTLS · 更换证书来源\n地址变化后需重新导入 AnyTLS。'
    fi
    if [[ -f "$CONFIG_FILE" ]]; then method='复用现有的可信 IP 证书（无需域名）'; fi
    menu_choices "$title" "$method" '使用已有域名证书（填写文件路径）' || return 0
    case "$choice" in
        1)
            port="$(prompt_value 'AnyTLS TCP 端口（输入 0 取消）' "$port")" || return 1
            [[ "$port" == 0 ]] || dual_install "$ip" "$port" ;;
        2) if [[ "$ip" == --dual-ip ]]; then dual_install; else dual_install --anytls-domain; fi ;;
        0) return 0 ;;
        *) warn "请输入 0 到 2。" ;;
    esac
}

any_port_menu() {
    local port
    any_load || { error "请核对 AnyTLS 安装记录。"; return 1; }
    port="$(prompt_value '新的 TCP 端口（输入 0 取消）' "$ANY_PORT")" || return 1
    [[ "$port" != 0 && "$port" != "$ANY_PORT" ]] || return 0
    info "修改端口只会重启运行中的 AnyTLS，完成后请重新导入链接。"
    if valid_ip "$ANY_HOST"; then dual_install --anytls "$port"
    else dual_install --anytls-domain "$ANY_HOST" "$ANY_CERT" "$ANY_KEY" "$port"; fi
}

any_menu() {
    local choice
    while true; do
        menu_choices '管理 AnyTLS' '服务启停与日志' '修改 TCP 端口' '填充设置' '更换证书来源' || return 0
        case "$choice" in
            1) any_installed && any_guard && service_menu "$ANY_SERVICE" ;;
            2) any_port_menu ;;
            3) padding_menu ;;
            4) any_install_menu ;;
            0) return 0 ;;
            *) warn "请输入 0 到 4。" ;;
        esac
    done
}

certificate_menu() {
    local choice
    menu_choices '证书与续期' '检查证书和握手' '查看下次自动维护时间' '同步已续期的证书' \
        '立即执行一次维护' '开启自动维护（每 4 小时）' '关闭自动维护' || return 0
    case "$choice" in
        1) certificate_cycle check ;;
        2) watch_command status ;;
        3) refresh_imports ;;
        4) watch_command run ;;
        5) watch_command enable ;;
        6) watch_command disable ;;
        0) return 0 ;;
        *) warn "请输入 0 到 6。" ;;
    esac
}

# Read only local status. The home screen must not print credentials, query
# the network, open a TLS connection or refresh a certificate.
menu_node() {
    local name="$1" proto="$2" unit="$3" record="$4" key="$5" port state label
    local -A fields=()
    if [[ -L "${record%/*}" || ( "$unit" == "$SERVICE_NAME" && ! -f "$CONFIG_FILE" ) ]] || ! read_record "$record" || ! valid_port "${fields[$key]-}"; then
        printf '  %-8s 请检查安装记录\n' "$name"; return
    fi
    port="${fields[$key]}"
    state="$(systemctl is-active "$unit" 2>/dev/null)" || true
    case "$state" in
        active) label=运行中 ;;
        inactive) label=已停止 ;;
        activating) label=启动中 ;;
        deactivating) label=停止中 ;;
        failed) label=有故障 ;;
        *) label=状态未知 ;;
    esac
    printf '  %-8s %s   %s %s\n' "$name" "$label" "$proto" "$port"
}

print_header() {
    local hy="$1" any="$2"
    printf '\n%b节点管理%b  v%s\n' "$C_BLUE" "$C_RESET" "$SCRIPT_VERSION"
    if ((hy)); then menu_node Hy2 UDP "$SERVICE_NAME" "$STATE_FILE" server_port; fi
    if ((any)); then menu_node AnyTLS TCP "$ANY_SERVICE" "$ANY_STATE" port; fi
    printf '\n'
    if ((hy)); then printf '  1) 管理 Hy2\n'; else printf '  1) 安装 Hy2（UDP）\n'; fi
    if ((any)); then printf '  2) 管理 AnyTLS\n'; else printf '  2) 安装 AnyTLS（TCP）\n'; fi
    if ((!hy && !any)); then
        printf '  3) 同时安装两个节点\n'
    else
        printf '\n  3) 查看分享链接\n  4) 本机诊断（服务、端口、证书）\n'
        printf '\n  5) 证书与续期\n  6) 更新与维护\n  7) 网络优化与隐私\n'
    fi
}

core_menu() {
    local hy="$1" any="$2" choice target action confirm prompt
    printf '\n内核管理\n'
    core_command status || true
    while true; do
        printf '\n  1) 检查最新稳定版\n'
        if ((hy)); then printf '  2) 更新 Hysteria（Hy2）\n'; fi
        if ((any)); then printf '  3) 更新 sing-box（AnyTLS）\n'; fi
        if ((hy && any)); then printf '  4) 更新全部内核\n'; fi
        printf '  5) 回退内核版本\n'
        menu_read || return 0
        action=update
        case "$choice" in
            0) return 0 ;;
            1) core_command check || true; continue ;;
            2) ((hy)) || { warn "尚未安装 Hy2。"; continue; }; target=hy2 ;;
            3) ((any)) || { warn "尚未安装 AnyTLS。"; continue; }; target=anytls ;;
            4) ((hy && any)) || { warn "请按显示的编号选择。"; continue; }; target=all ;;
            5)
                action=rollback
                if ((hy && any)); then
                    menu_choices '选择要回退的内核' 'Hysteria（Hy2）' 'sing-box（AnyTLS）' || return 0
                    case "$choice" in
                        1) target=hy2 ;;
                        2) target=anytls ;;
                        0) continue ;;
                        *) warn "请输入 0 到 2。"; continue ;;
                    esac
                elif ((hy)); then target=hy2
                else target=anytls; fi ;;
            *) warn "请按显示的编号选择。"; continue ;;
        esac
        case "$target" in
            hy2) prompt='Hy2' ;;
            anytls) prompt='AnyTLS' ;;
            all) prompt='Hy2 和 AnyTLS（逐个更新，分别回滚）' ;;
        esac
        if [[ "$action" == rollback ]]; then prompt="回退 $prompt 到上一次备份"
        else prompt="更新 $prompt 到官方稳定版"; fi
        read -r -p "$prompt，切换会中断对应节点的连接。继续？[y/N] " confirm || return 0
        if [[ "$confirm" == [yY] ]]; then
            core_command "$action" "$target" || warn "操作未全部完成，请查看上方信息。"
            core_command status || true
        fi
    done
}

uninstall_menu() {
    local hy="$1" any="$2" choice
    printf '\n卸载节点\n'
    if ((hy && any)); then printf '  1) 只卸载 Hy2\n  2) 只卸载 AnyTLS\n'; fi
    printf '  9) 卸载全部（含管理命令）\n'
    menu_read || return 0
    case "$hy$any:$choice" in
        11:1) remove_hy2 ;;
        11:2) any_remove ;;
        *:9) uninstall_hysteria ;;
        *:0) return 0 ;;
        *) warn "请按显示的编号选择。" ;;
    esac
}

maintenance_menu() {
    local choice
    menu_choices '更新与维护' '更新管理脚本（不重启服务）' '内核管理' '卸载节点' || return 0
    case "$choice" in
        1) if update_script; then menu_done=1; fi ;;
        2) core_menu "$1" "$2" ;;
        3) uninstall_menu "$1" "$2" ;;
        0) return 0 ;;
        *) warn "请输入 0 到 3。" ;;
    esac
}

# A trial changes kernel ceilings for this boot only. Keep the original
# values in /run and never overwrite a later change made by an administrator.
udp_limit() {
    local key="$1" value path="/proc/sys/net/core/${1}mem_max"
    if [[ "${HY2_TEST_MODE:-0}" == 1 ]]; then
        test_paths_are_safe || return 1
        path="$HY2_TEST_ROOT/$key.limit"
    fi
    [[ "$key" == r || "$key" == w ]] && [[ -f "$path" && ! -L "$path" ]] || return 1
    if [[ $# == 2 ]]; then
        [[ "$2" =~ ^[0-9]{1,10}$ ]] && printf '%s\n' "$2" >"$path" || return 1
    fi
    read -r value <"$path" && [[ "$value" =~ ^(0|[1-9][0-9]{0,9})$ ]] || return 1
    if [[ $# == 2 ]]; then [[ "$value" == "$2" ]]; else printf '%s\n' "$value"; fi
}

udp_restore() {
    local key current original failed=0
    local -A fields=()
    [[ -e "$UDP_TRIAL" || -L "$UDP_TRIAL" ]] || return 0
    read_record "$UDP_TRIAL" && [[ "${fields[owner]-}" == hy2-buffers-v1 ]] ||
        { error "缓冲区记录无效，未覆盖系统参数。"; return 1; }
    for key in r w; do
        [[ "${fields[$key]-}" =~ ^(0|[1-9][0-9]{0,9})$ ]] || return 1
    done
    for key in r w; do
        original="${fields[$key]}"
        ((original < UDP_TARGET)) || continue
        current="$(udp_limit "$key")" || { failed=1; continue; }
        if [[ "$current" == "$UDP_TARGET" ]]; then
            udp_limit "$key" "$original" || failed=1
        elif [[ "$current" != "$original" ]]; then
            warn "${key}mem_max 已由其他程序修改，保留当前值。"
        fi
    done
    if ((failed)); then error "未能完整恢复，保留原值记录，请检查系统写入权限。"; return 1; fi
    rm -f -- "$UDP_TRIAL" || return 1
    success "缓冲区试用已结束。"
}

udp_trial() (
    local r w temp
    [[ ! -e "$UDP_TRIAL" && ! -L "$UDP_TRIAL" ]] ||
        { error "已有试用记录，请先恢复再试。"; return 1; }
    r="$(udp_limit r)" && w="$(udp_limit w)" || { error "无法读取 UDP 缓冲区上限。"; return 1; }
    if ((r >= UDP_TARGET && w >= UDP_TARGET)); then info "现有上限已足够，不做调整。"; return 0; fi
    temp="$(mktemp "${UDP_TRIAL}.XXXXXX")" || return 1
    trap 'rm -f -- "$temp"' EXIT
    printf 'owner=hy2-buffers-v1\nr=%s\nw=%s\n' "$r" "$w" >"$temp" &&
        ln -- "$temp" "$UDP_TRIAL" || return 1
    trap 'udp_restore; exit 130' INT TERM
    if { ((r < UDP_TARGET)) && ! udp_limit r "$UDP_TARGET"; } ||
       { ((w < UDP_TARGET)) && ! udp_limit w "$UDP_TARGET"; }; then
        error "内核拒绝写入或校验失败，尝试恢复原值。"
        udp_restore
        return 1
    fi
    success "临时提高全机套接字缓冲区上限至至少 16 MiB，重启系统后失效。"
    info "现有套接字不会自动扩容。未重启节点，待下次正常重启服务后再采样。"
)

# Only emit numeric counters. Never copy socket addresses, domains or raw logs.
udp_snapshot() {
    local stats inode drops
    local -a sources=(/proc/net/snmp)
    [[ ! -r /proc/net/snmp6 ]] || sources+=(/proc/net/snmp6)
    check_udp_port_available 1 >/dev/null 2>&1 || return 1
    stats="$(ss -H -ulnme "sport = :$SERVER_PORT" 2>/dev/null)" || return 1
    [[ "$stats" =~ ino:([0-9]+) && "$stats" != *ino:*ino:* ]] || return 1
    inode="${BASH_REMATCH[1]}"
    [[ "$stats" =~ ,d([0-9]+)\) ]] || return 1
    drops="${BASH_REMATCH[1]}"
    awk -v ino="$inode" -v drops="$drops" '
        $1=="Udp:" && $2=="InDatagrams" { for(i=2;i<=NF;i++) col[$i]=i; next }
        $1=="Udp:" && $2~/^[0-9]+$/ {
            for(k in col) n[k]=$(col[k]); found=1
        }
        /^Udp6/ {n[substr($1,5)]+=$2}
        END {
            if(!found || !("RcvbufErrors" in col) || !("SndbufErrors" in col)) exit 1
            printf "%s %s %.0f %.0f %.0f %.0f\n", ino, drops, n["RcvbufErrors"], n["SndbufErrors"], n["InDatagrams"], n["OutDatagrams"]
        }
    ' "${sources[@]}"
}

udp_sample() {
    local seconds="$1" first last i
    local -a before after delta
    [[ "$seconds" =~ ^[1-9][0-9]{0,2}$ ]] && ((seconds <= 120)) ||
        { error "采样时长请填 1 至 120 秒。"; return 1; }
    first="$(udp_snapshot)" || { error "无法取得唯一的 Hy2 UDP 监听统计，请先检查服务和 ss。"; return 1; }
    info "开始采样 $seconds 秒，请在此期间播放视频。只读取计数，不抓包。"
    sleep "$seconds" && last="$(udp_snapshot)" || { error "采样中断，未生成结论。"; return 1; }
    read -ra before <<<"$first"; read -ra after <<<"$last"
    [[ "${before[0]}" == "${after[0]}" ]] || { warn "监听已变化，请重新采样。"; return 1; }
    for i in 1 2 3 4 5; do
        delta[i]=$((after[i] - before[i]))
        ((delta[i] >= 0)) || { warn "计数已重置，请重新采样。"; return 1; }
    done
    printf 'Hy2 UDP %s 套接字丢弃增加 %s 个包。\n' "$SERVER_PORT" "${delta[1]}"
    printf '全机 UDP 收到 %s、发出 %s，收缓冲错误 %s、发缓冲错误 %s。\n' \
        "${delta[4]}" "${delta[5]}" "${delta[2]}" "${delta[3]}"
    if ((delta[1] || delta[2] || delta[3])); then
        warn "本机出现丢弃或缓冲错误。请在相同时长复测，其他 UDP 应用也会影响全机计数。"
    elif ((!delta[4] && !delta[5])); then
        warn "未观察到 UDP 流量，无法判断。"
    else
        info "本次未观察到本机丢弃或缓冲错误，无法据此判断公网丢包、线路拥塞或视频源。"
    fi
}

# An exact prefix lets us remove only our own settings, byte for byte.
quic_prefix() {
    printf '%s\n' '# hy2-network-quic-v1' 'quic:' \
        '  maxStreamReceiveWindow: 16777216' '  maxConnReceiveWindow: 41943040'
}

quic_status() {
    local count
    count="$(grep -Ec "^[[:space:]]*['\"]?quic['\"]?[[:space:]]*:" "$CONFIG_FILE")" || [[ "$count" == 0 ]] || return 1
    if [[ "$count" == 1 ]] && cmp -s <(head -n 4 "$CONFIG_FILE") <(quic_prefix) &&
       awk 'NR>4 && !/^[[:space:]]*(#|$)/ {exit ($0 ~ /^[[:space:]]/)}' "$CONFIG_FILE"; then
        echo expanded
    elif [[ "$count" == 0 ]] && ! grep -q '^# hy2-network-quic-v1' "$CONFIG_FILE"; then
        echo default
    else
        echo custom
    fi
}

quic_change() (
    local desired="$1" unit="$SERVICE_NAME" previous
    local -a files=("$CONFIG_FILE")
    hy_unit_owned || { error "请核对 Hy2 服务文件。"; return 1; }
    previous="$(quic_status)" || return 1
    [[ "$previous" != "$desired" ]] || { info "QUIC 设置未变化。"; return 0; }
    [[ "$previous" != custom ]] || { error "检测到手动 QUIC 配置，已保留。"; return 1; }
    stage_begin || return 1
    if [[ "$desired" == expanded ]]; then
        { quic_prefix && cat "$TRANSACTION_DIR/file0"; } >"$TRANSACTION_DIR/next" || return 1
    else
        tail -n +5 "$TRANSACTION_DIR/file0" >"$TRANSACTION_DIR/next" || return 1
    fi
    cmp -s "$CONFIG_FILE" "$TRANSACTION_DIR/file0" || return 1
    changed=1
    atomic_install_file "$TRANSACTION_DIR/next" "$CONFIG_FILE" 640 root hysteria || return 1
    if has_cmd restorecon; then restorecon -F "$CONFIG_FILE" || return 1; fi
    server_settings_match && [[ "$(quic_status)" == "$desired" ]] || return 1
    if ((active)); then
        restarted=1
        systemctl restart "$unit" && core_verify_running "$unit" || return 1
    fi
    changed=0
    success "Hy2 服务端接收窗口已修改，客户端和分享链接不变。"
)

privacy_unit() {
    printf '%s\n' '# Managed by hy2 log privacy v1' '[Service]' 'StandardOutput=null' 'StandardError=null'
}

privacy_path_safe() {
    local path="$1"
    [[ ! -L "$path" && "$(readlink -m -- "$path")" == "$path" ]] &&
        { [[ ! -e "$path" ]] || { [[ -f "$path" ]] && cmp -s "$path" <(privacy_unit); }; }
}

privacy_cleanup() {
    local path="$1.d/90-hy2-privacy.conf"
    [[ -e "$path" || -L "$path" ]] || return 0
    if privacy_path_safe "$path"; then
        rm -f -- "$path" && systemctl daemon-reload || warn "请检查服务日志设置 $path。"
    else
        warn "已保留非受管日志设置 $path。"
    fi
}

privacy_active() {
    local stream
    for stream in StandardOutput StandardError; do
        [[ "$(systemctl show "$1" -p "$stream" --value 2>/dev/null)" == null ]] || return 1
    done
}

privacy_change() (
    local unit="$1" file="$2" mode="$3" path="$2.d/90-hy2-privacy.conf"
    local -a files=("$path")
    [[ -f "$file" && ! -L "$file" ]] && privacy_path_safe "$path" ||
        { error "服务或日志设置路径异常，未修改。"; return 1; }
    if [[ "$mode" == quiet && -f "$path" || "$mode" == normal && ! -e "$path" ]]; then
        if [[ "$mode" == quiet ]] && ! privacy_active "$unit"; then
            error "systemd 未采用日志设置，请检查其他覆盖文件。"; return 1
        fi
        info "日志设置未变化。"; return 0
    fi
    stage_begin || return 1
    changed=1
    if [[ "$mode" == quiet ]]; then
        privacy_unit >"$TRANSACTION_DIR/dropin" &&
            atomic_install_file "$TRANSACTION_DIR/dropin" "$path" 644 || return 1
        if has_cmd restorecon; then restorecon -F "${path%/*}" "$path" || return 1; fi
    else
        rm -f -- "$path" || return 1
    fi
    systemctl daemon-reload || return 1
    if [[ "$mode" == quiet ]] && ! privacy_active "$unit"; then
        error "systemd 未采用日志设置，请检查其他覆盖文件。"; return 1
    fi
    if ((active)); then
        restarted=1
        systemctl restart "$unit" && core_verify_running "$unit" || return 1
    fi
    changed=0
    if [[ "$mode" == quiet ]]; then
        success "$unit 已关闭应用标准输出和错误输出。历史日志及系统记录保留。"
    else
        success "$unit 已移除脚本的日志覆盖设置。"
    fi
)

network_history() {
    local unit="$1" restarts warnings
    restarts="$(systemctl show "$unit" -p NRestarts --value 2>/dev/null)" || restarts=""
    [[ "$restarts" =~ ^[0-9]+$ ]] || restarts=未知
    warnings="$(journalctl -q --no-pager -u "$unit" --since '24 hours ago' -p warning -o json 2>/dev/null |
        awk 'END {print NR+0}')" || warnings=未知
    printf '%s  systemd 自动重启计数 %s，近 24 小时可读的警告及以上日志 %s 条。\n' "$unit" "$restarts" "$warnings"
}

network_permissions() {
    local file mode group actor allowed
    allowed="$1"; shift
    for file; do
        [[ -f "$file" && ! -L "$file" ]] || return 1
        read -r mode actor group < <(stat -c '%a %u %G' -- "$file") || return 1
        [[ "$actor" == 0 && "$mode" =~ ^[0-7]{3}$ ]] && (( (8#$mode & ~allowed) == 0 )) || return 1
        if ((8#$mode & 0040)); then [[ "$group" == hysteria ]] || return 1; fi
    done
}

network_unit_report() {
    local unit="$1"
    if privacy_active "$unit"; then
        info "$unit 标准日志输出已关闭，排障信息有限。"
    else
        info "$unit 未确认关闭标准日志输出，日志可能含来源地址。"
    fi
}

network_status() {
    local failed=0 r w
    if ! network_permissions 0600 "$STATE_FILE"; then warn "请核对安装记录的权限。"; failed=1; fi
    if ! any_only; then
        if r="$(udp_limit r)" && w="$(udp_limit w)"; then
            printf '全机套接字缓冲区上限（字节）  接收 %s    发送 %s\n' "$r" "$w"
            if [[ -e "$UDP_TRIAL" ]]; then info "当前有缓冲区试用记录。"; fi
        else warn "系统未提供可读的缓冲区上限。"; fi
        case "$(quic_status)" in
            default) info "Hy2 接收窗口使用内核默认值。" ;;
            expanded) info "Hy2 接收窗口上限为 16 / 40 MiB（流 / 连接）。" ;;
            *) warn "Hy2 接收窗口由外部配置管理。" ;;
        esac
        if ! network_permissions 0640 "$CONFIG_FILE" "$CURRENT_KEY_FILE" ||
           ! network_permissions 0600 "$CLIENT_DIR/url.txt" "$CLIENT_DIR/hy-client.yaml" "$CLIENT_DIR/hy-client-tun.yaml"; then
            warn "请检查 Hy2 私钥、配置及分享文件的属主和权限。"; failed=1
        fi
        network_unit_report "$SERVICE_NAME"
    elif [[ "$CERT_MODE" != none ]] && ! network_permissions 0640 "$KEY_FILE"; then
        warn "请检查证书源私钥的属主和权限。"; failed=1
    fi
    if any_installed; then
        if ! any_paths_safe || ! network_permissions 0640 "$ANY_DIR/config.json" "$ANY_DIR/server.key" ||
           ! network_permissions 0600 "$ANY_STATE" "$ANY_LINK"; then
            warn "请检查 AnyTLS 私钥、配置及分享文件的属主和权限。"; failed=1
        fi
        network_unit_report "$ANY_SERVICE"
    fi
    if ((!failed)); then success "受检文件权限未发现异常。"; fi
    info "VPS 能看到连接来源。此检查无法判断客户端是否直连或第三方是否留有记录。"
    return "$failed"
}

network_health() {
    local unit failed=0
    for unit in "$SERVICE_NAME" "$ANY_SERVICE"; do
        if [[ "$unit" == "$SERVICE_NAME" ]]; then
            if any_only; then continue; fi
        elif ! any_installed; then continue; fi
        if systemctl is-active --quiet "$unit" && {
            if [[ "$unit" == "$SERVICE_NAME" ]]; then
                live_certificate "$unit" "$CURRENT_CERT_FILE" "$TLS_SNI"
            else
                any_check_files && live_certificate "$unit" "$ANY_DIR/server.crt" "$ANY_HOST"
            fi
        } >/dev/null 2>&1; then
            success "$unit 本机监听与握手正常。"
        else
            error "$unit 未运行或握手异常，请用菜单 4 诊断。"; failed=1
        fi
    done
    info "仅检查本机，不代表外部网络或视频线路正常。"
    return "$failed"
}

network_command() (
    local action="${1:-status}" seconds="${2-30}"
    require_root && has_valid_installer_state && managed_config >/dev/null 2>&1 ||
        { error "请先核对服务端配置及安装记录。"; return 1; }
    case "$action:$#" in
        status:0|status:1) network_status ;;
        health:1) network_health ;;
        history:1|sample:1|sample:2)
            if ! any_only; then network_history "$SERVICE_NAME"; fi
            if any_installed; then network_history "$ANY_SERVICE"; fi
            if [[ "$action" == sample ]]; then
                if any_only; then error "UDP 采样仅适用于 Hy2。"; return 1; fi
                udp_sample "$seconds"
            fi ;;
        logs:3)
            [[ "$3" == quiet || "$3" == normal ]] || return 2
            case "$2" in
                hy2) if any_only; then error "尚未安装 Hy2。"; return 1; fi
                     hy_unit_owned || { error "请核对 Hy2 服务文件。"; return 1; }
                     privacy_change "$SERVICE_NAME" "$SERVICE_FILE" "$3" ;;
                anytls) any_installed && any_check_files || { error "请检查 AnyTLS 安装记录。"; return 1; }
                        privacy_change "$ANY_SERVICE" "$ANY_UNIT" "$3" ;;
                *) return 2 ;;
            esac ;;
        buffers:2|quic:2)
            if any_only; then error "此项仅适用于 Hy2。"; return 1; fi
            case "$action:$2" in
                buffers:trial) udp_trial ;;
                buffers:restore) udp_restore ;;
                quic:expanded|quic:default) quic_change "$2" ;;
                *) error "无效的网络选项，请查看 --help。"; return 2 ;;
            esac ;;
        *) error "无效的网络选项，请查看 --help。"; return 2 ;;
    esac
)

network_menu() {
    local hy="$1" any="$2" choice confirm prompt target
    local -a command
    while true; do
        printf '\n网络优化与隐私\n  1) 查看网络参数和文件权限\n'
        if ((hy)); then
            printf '  2) 临时提高系统缓冲区上限\n  3) 试用较大的 Hy2 接收窗口\n'
        fi
        printf '  4) 检查本机握手\n'
        if ((hy)); then
            printf '  5) 卡顿采样（30 秒）与异常统计\n  6) 恢复缓冲区或接收窗口\n'
        else
            printf '  5) 查看异常统计\n'
        fi
        printf '  7) 服务日志隐私\n'
        menu_read || return 0
        if ((!hy)) && [[ "$choice" == [236] ]]; then warn "此项仅适用于 Hy2。"; continue; fi
        case "$choice" in
            0) return 0 ;;
            1) network_command status || true; continue ;;
            2) command=(buffers trial)
               prompt='本次开机将全机收发缓冲区上限提高至至少 16 MiB，不重启节点。建议仅在观察到缓冲错误后试用。' ;;
            3) command=(quic expanded)
               prompt='将服务端 QUIC 接收上限提高到 16 / 40 MiB，可能增加内存占用，主要影响上传。会重启运行中的 Hy2。' ;;
            4) network_command health || true; continue ;;
            5) if ((hy)); then network_command sample || true; else network_command history || true; fi
               continue ;;
            6)
                menu_choices '恢复网络参数' '结束缓冲区试用' '恢复 Hy2 默认接收窗口' || return 0
                case "$choice" in
                    1) command=(buffers restore); prompt='恢复本次试用前的系统上限，保留其他程序的后续调整。' ;;
                    2) command=(quic default); prompt='移除脚本设置的 QUIC 上限，变更时重启运行中的 Hy2。' ;;
                    *) continue ;;
                esac ;;
            7)
                if ((hy && any)); then
                    menu_choices '选择服务' 'Hy2' 'AnyTLS' || return 0
                    case "$choice" in 1) target=hy2 ;; 2) target=anytls ;; *) continue ;; esac
                elif ((hy)); then target=hy2
                else target=anytls; fi
                menu_choices "$target · 日志隐私" '关闭应用标准输出和错误输出' '恢复原有日志设置' || return 0
                case "$choice" in
                    1) command=(logs "$target" quiet); prompt='将减少新日志中的来源地址，也会失去应用错误详情。' ;;
                    2) command=(logs "$target" normal); prompt='移除本脚本的日志覆盖，后续日志可能含来源地址。' ;;
                    *) continue ;;
                esac
                prompt+="保留历史记录。变更时只重启运行中的 $target。" ;;
            *) warn "请按显示的编号选择。"; continue ;;
        esac
        read -r -p "$prompt 继续？[y/N] " confirm || return 0
        if [[ "$confirm" == [yY] ]]; then network_command "${command[@]}" || warn "未完成，请检查上方信息。"; fi
    done
}

main_menu() {
    local choice hy any menu_done=0
    require_root || return 1
    while (( !menu_done )); do
        if [[ -f "$STATE_FILE" && ! -L "$STATE_FILE" && "$(state_get uninstall_pending)" == 1 ]]; then
            warn "上次卸载未完成。请修复失败项后，运行 sudo hy2 --uninstall 继续清理。"
            return 1
        fi
        hy=0; any=0
        if [[ -e "$CONFIG_FILE" || -L "$CONFIG_FILE" ]] || { [[ -e "$STATE_FILE" ]] && ! any_only; }; then hy=1; fi
        if any_installed; then any=1; fi
        print_header "$hy" "$any"
        menu_read 退出 || return 0
        if ((!hy && !any)) && [[ "$choice" != [0123] ]]; then warn "请输入 0 到 3。"; continue; fi
        case "$choice" in
            1) if ((hy)); then config_menu; else hy_install_menu; fi ;;
            2) if ((any)); then any_menu; else any_install_menu; fi ;;
            3) if ((hy || any)); then
                   info "链接含密码，请勿公开。"
                   show_links
               else any_install_menu both; fi ;;
            4) diagnose ;;
            5) certificate_menu ;;
            6) maintenance_menu "$hy" "$any" ;;
            7) network_menu "$hy" "$any" ;;
            0) return 0 ;;
            *) warn "请输入 0 到 7。" ;;
        esac || true
    done
}

print_help() {
    cat <<EOF
用法：bash hysteria.sh [选项]
  --install       安装 Hy2。已装 Hy2 时只刷新管理命令，只有 AnyTLS 时会安装 Hy2
  --anytls [TCP端口]  安装 AnyTLS，申请或复用可信 IP 证书，保留其他节点
  --anytls-domain [域名 完整证书链路径 私钥路径 [TCP端口]]  仅配置 AnyTLS
  --dual-ip [TCP端口]  同时部署两个节点，共用可信 IP 证书，开启定时检查和同步
  --cert-check    检查证书、续期和本机握手，不修改证书
  --cert-watch enable|status|run|disable  开启、查看、立即执行或关闭证书维护
  --cert-watch restore-hook  仅将本脚本的自动换证指令恢复为旧版的 Hy2 重启方式
  --dual [域名 完整证书链路径 私钥路径 [TCP端口]]
                  安装 Hy2 和 AnyTLS，已有 Hy2 保持不变，省略参数则交互填写
  --links         查看可复制导入的节点链接
  --check-gecko <sing-box|hysteria|mihomo> <版本>
                  检查服务端和指定的客户端内核版本，不修改配置
  --obfs gecko <内核> <版本>  检查后切到 Gecko，例如 hy2 --obfs gecko sing-box 1.14.11
  --obfs salamander           切回 Salamander
  --anytls-padding random|rotate|default  启用随机填充、重新随机或恢复默认
  --refresh-certs 同步已记录的外部证书和 AnyTLS 复用的 IP 证书
  --remove-hy2    仅移除 Hy2，保留已安装的 AnyTLS
  --remove-anytls 仅移除 AnyTLS（输入 REMOVE 确认）
  --update-script 从 GitHub 更新管理脚本，保留节点配置
  --network status|health|history  查看参数和权限、本机握手或异常统计
  --network sample [秒]        采样服务器 UDP 计数，默认 30 秒
  --network buffers trial|restore  临时提高或恢复全机套接字缓冲区上限
  --network quic expanded|default  调整 Hy2 接收窗口，变更会重启运行中的 Hy2
  --network logs hy2|anytls quiet|normal  关闭或恢复应用标准日志输出，变更会重启对应运行中服务
  --core status|check         查看本机版本或检查官方稳定版
  --core update hy2|anytls|all 直接更新所选内核，逐个切换并检查
  --core rollback hy2|anytls   从本机备份恢复上一版内核
  --reinstall     明确重装 Hy2 并轮换认证与混淆密码
  --diagnose      本机诊断
  --uninstall     卸载全部（输入 UNINSTALL 确认）
  --version       显示版本
  --help          显示帮助
EOF
}

main() {
    case "${1:-}" in
        --version) printf '%s\n' "$SCRIPT_VERSION"; return ;;
        --help|-h) print_help; return ;;
        --check-gecko) shift; gecko_compat "$@"; return ;;
        --dual|--dual-ip|--anytls|--anytls-domain|--cert-watch|--obfs|--anytls-padding|--core|--network) ;;
        --install|--cert-check|--links|--refresh-certs|--remove-anytls|--remove-hy2|--update-script|--reinstall|--diagnose|--uninstall|"")
            (($# <= 1)) || { error "命令或参数无效，请查看 hy2 --help。"; return 2; } ;;
        # 未知选项在检查 root 和获取锁之前就报错，避免给出误导性的权限提示。
        *) error "未知选项：$1"; print_help; return 2 ;;
    esac
    require_root && acquire_operation_lock || return 1
    case "${1:-}" in
        --install) quick_install 0 ;;
        --dual|--dual-ip|--anytls|--anytls-domain) dual_install "$@" ;;
        --cert-check) certificate_cycle check ;;
        --cert-watch) shift; watch_command "$@" ;;
        --links) show_links ;;
        --obfs) shift; change_obfs "$@" ;;
        --anytls-padding) shift; change_padding "$@" ;;
        --refresh-certs) refresh_imports ;;
        --remove-anytls) any_remove ;;
        --remove-hy2) remove_hy2 ;;
        --update-script) update_script ;;
        --core) shift; core_command "$@" ;;
        --network) shift; network_command "$@" ;;
        --reinstall) quick_install 1 ;;
        --diagnose) diagnose ;;
        --uninstall) uninstall_hysteria ;;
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
