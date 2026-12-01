#!/usr/bin/env bash

set +x
set -o pipefail
umask 077

APP_NAME="sing-box"
GITHUB_REPO="SagerNet/sing-box"
RELEASE_API="https://api.github.com/repos/${GITHUB_REPO}/releases/latest"
RELEASES_URL="https://github.com/${GITHUB_REPO}/releases"
DOCS_URL="https://sing-box.sagernet.org"
SING_BOX_BIN="/usr/local/bin/${APP_NAME}"
SING_BOX_BACKUP="/usr/local/bin/${APP_NAME}.sb.bak"
CONFIG_DIR="/etc/sing-box"
CONFIG_FILE="${CONFIG_DIR}/config.json"
CONFIG_BACKUP_FILE="${CONFIG_FILE}.sb.bak"
NODE_STATE_FILE="${CONFIG_DIR}/nodes.json"
STATE_DIR="/var/lib/sing-box"
SERVICE_NAME="sing-box"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
SERVICE_BACKUP="${SERVICE_FILE}.sb.bak"
SERVICE_USER="sing-box"
SERVICE_GROUP="sing-box"
ACME_ROOT="${STATE_DIR}/acme"
LOG_FILE="/var/log/sing-box.log"
LOGROTATE_FILE="/etc/logrotate.d/sing-box"
DNS_PROPAGATION_TIMEOUT=120
DNS_INITIAL_DELAY=5
DNS_POLL_INTERVAL=3
ACME_CERT_WAIT_TIMEOUT=60
LATEST_CACHE_TTL=300
LATEST_FAILURE_CACHE_TTL=30

red=$'\e[91m'
green=$'\e[92m'
yellow=$'\e[93m'
cyan=$'\e[96m'
none=$'\e[0m'

WORK_DIR=""
SB_TEMP_DIR=""
DOWNLOADED_BIN=""
DOWNLOADED_VERSION=""
LATEST_CACHE=""
LATEST_CACHE_TIME=0
SING_BOX_STATUS="not installed"
SING_BOX_INSTALLED_VERSION=""
SING_BOX_LATEST_VERSION=""
SELECTED_CERT_TAG=""
SELECTED_CERT_BASE=""
LAST_CONFIG_BACKUP=""
LAST_PUBLIC_IPV4=""
TLS_NODE_DOMAIN=""
TLS_NODE_CERT_TAG=""
TLS_NODE_CERT_BASE=""
TLS_NODE_ORIGIN_RULE_OK=0
TLS_NODE_RECORD_ID=""
TLS_NODE_ORIGIN_RULE_ID=""
TLS_NODE_PREVIOUS_DOMAIN=""
TLS_NODE_PROXIED="no"
TLS_NODE_ORIGIN_PORT=""
TLS_NODE_TAG=""
SELECTED_NODE_TAG=""

cleanup_work_dir() {
    [[ -n "$WORK_DIR" ]] || return 0
    rm -rf -- "$WORK_DIR"
    WORK_DIR=""
}

cleanup() {
    cleanup_work_dir
    if [[ -n "$SB_TEMP_DIR" && -d "$SB_TEMP_DIR" ]]; then
        rm -rf -- "$SB_TEMP_DIR"
    fi
}

trap cleanup EXIT
trap 'exit 130' INT TERM HUP

error() {
    echo -e "${red}输入错误!${none}" >&2
}

warn() {
    echo -e "${yellow}${1:-操作失败。}${none}" >&2
}

ok() {
    echo -e "${green}$1${none}"
}

notice() {
    echo -e "${yellow}$1${none}"
}

clear_screen() {
    if [[ -t 1 ]]; then
        clear
    fi
}

pause() {
    read -rp "按 Enter 键继续..." _ || true
}

answer_is_yes() {
    case "${1:-}" in
    y | Y | yes | YES | Yes) return 0 ;;
    *) return 1 ;;
    esac
}

answer_is_yes_or_empty() {
    case "${1:-}" in
    "" | y | Y | yes | YES | Yes) return 0 ;;
    *) return 1 ;;
    esac
}

answer_is_no() {
    case "${1:-}" in
    n | N | no | NO | No) return 0 ;;
    *) return 1 ;;
    esac
}

ensure_temp_dir() {
    [[ -n "$SB_TEMP_DIR" && -d "$SB_TEMP_DIR" ]] && return 0
    SB_TEMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sb.sh.XXXXXX") || return 1
    TMPDIR="$SB_TEMP_DIR"
    export -n TMPDIR
}

run_as_root() {
    if [[ $EUID -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

require_root() {
    if [[ $EUID -eq 0 ]]; then
        return 0
    fi

    if command -v sudo >/dev/null 2>&1 && sudo -v; then
        return 0
    fi

    warn "此操作需要 root 权限，请使用 root 运行，或先安装并配置 sudo。"
    return 1
}

ensure_systemd() {
    if ! command -v systemctl >/dev/null 2>&1; then
        warn "未检测到 systemd，当前脚本仅支持使用 systemd 的 Debian 系统。"
        return 1
    fi

    if [[ ! -d /run/systemd/system ]]; then
        warn "systemd 当前未运行，无法管理 ${APP_NAME} 服务。"
        return 1
    fi
}

is_service_active() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet "$SERVICE_NAME"
        return
    fi

    if command -v service >/dev/null 2>&1; then
        service "$SERVICE_NAME" status >/dev/null 2>&1
        return
    fi

    pgrep -x "$APP_NAME" >/dev/null 2>&1
}

http_get() {
    local url="$1"

    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 8 --max-time 20 "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -qO- --timeout=20 "$url"
    else
        return 127
    fi
}

download_file() {
    local url="$1"
    local destination="$2"

    if command -v curl >/dev/null 2>&1; then
        curl -fL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 600 \
            --progress-bar -o "$destination" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -O "$destination" --timeout=30 --tries=3 "$url"
    else
        warn "未找到 curl 或 wget，无法下载文件。"
        return 1
    fi
}

ensure_network_tools() {
    local -a missing=()
    local answer

    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        missing+=("curl")
    fi
    if ! command -v tar >/dev/null 2>&1; then
        missing+=("tar")
    fi
    if ! command -v gzip >/dev/null 2>&1; then
        missing+=("gzip")
    fi

    if [[ ${#missing[@]} -eq 0 ]]; then
        return 0
    fi

    warn "缺少必要命令：${missing[*]}"
    if ! command -v apt-get >/dev/null 2>&1; then
        warn "未检测到 apt-get，请手动安装后重试。"
        return 1
    fi
    if ! require_root; then
        return 1
    fi

    read -rp "是否使用 apt-get 安装这些依赖? [Y/n]: " answer || return 1
    if ! answer_is_yes_or_empty "$answer"; then
        warn "已取消安装依赖。"
        return 1
    fi

    if ! run_as_root env DEBIAN_FRONTEND=noninteractive apt-get update; then
        warn "apt-get update 失败。"
        return 1
    fi
    if ! run_as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}" ca-certificates; then
        warn "安装依赖失败。"
        return 1
    fi

    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        warn "下载工具安装失败。"
        return 1
    fi
    if ! command -v tar >/dev/null 2>&1 || ! command -v gzip >/dev/null 2>&1; then
        warn "解压工具安装失败。"
        return 1
    fi
}

make_work_dir() {
    cleanup_work_dir
    WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/${APP_NAME}.XXXXXX") || return 1
}

get_architecture() {
    local machine
    machine=$(uname -m)

    case "$machine" in
    x86_64 | amd64)
        echo "amd64"
        ;;
    aarch64 | arm64)
        echo "arm64"
        ;;
    armv7l | armv7)
        echo "armv7"
        ;;
    i386 | i486 | i586 | i686)
        echo "386"
        ;;
    *)
        warn "暂不支持当前架构：${machine}"
        return 1
        ;;
    esac
}

extract_version() {
    printf '%s\n' "${1:-}" |
        grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?' |
        head -n 1
}

normalize_version() {
    local version="${1:-}"

    version="${version#v}"
    [[ -n "$version" ]] || return 1
    printf 'v%s\n' "$version"
}

is_valid_version() {
    [[ "${1:-}" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]
}

get_latest_version_uncached() {
    local response
    local tag
    local final_url

    if response=$(http_get "$RELEASE_API" 2>/dev/null); then
        tag=$(printf '%s\n' "$response" |
            sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' |
            head -n 1)
        if is_valid_version "$tag"; then
            normalize_version "$tag"
            return 0
        fi
    fi

    if command -v curl >/dev/null 2>&1; then
        final_url=$(curl -fsSL --connect-timeout 8 --max-time 20 -o /dev/null \
            -w '%{url_effective}' "${RELEASES_URL}/latest" 2>/dev/null) || return 1
        case "$final_url" in
        */tag/*)
            tag="${final_url##*/tag/}"
            if is_valid_version "$tag"; then
                normalize_version "$tag"
                return 0
            fi
            ;;
        esac
    fi

    return 1
}

get_latest_version() {
    local latest
    local now
    local ttl="$LATEST_CACHE_TTL"

    now=$(date +%s)
    if [[ -z "$LATEST_CACHE" ]]; then
        ttl="$LATEST_FAILURE_CACHE_TTL"
    fi
    if ((now - LATEST_CACHE_TIME < ttl)); then
        [[ -n "$LATEST_CACHE" ]] || return 1
        printf '%s\n' "$LATEST_CACHE"
        return 0
    fi

    if latest=$(get_latest_version_uncached); then
        LATEST_CACHE="$latest"
        LATEST_CACHE_TIME=$now
        printf '%s\n' "$latest"
        return 0
    fi

    LATEST_CACHE=""
    LATEST_CACHE_TIME=$now
    return 1
}

get_sing_box_bin() {
    if [[ -x "$SING_BOX_BIN" ]]; then
        printf '%s\n' "$SING_BOX_BIN"
        return 0
    fi

    command -v "$APP_NAME" 2>/dev/null || true
}

get_installed_version() {
    local binary
    local output
    local version

    binary=$(get_sing_box_bin)
    [[ -n "$binary" ]] || return 1

    output=$("$binary" version 2>/dev/null) || return 1
    version=$(extract_version "$output")
    [[ -n "$version" ]] || return 1
    normalize_version "$version"
}

refresh_status() {
    local binary
    local latest
    local installed

    latest=$(get_latest_version 2>/dev/null || true)
    binary=$(get_sing_box_bin)
    installed=$(get_installed_version 2>/dev/null || true)

    SING_BOX_LATEST_VERSION="$latest"
    SING_BOX_INSTALLED_VERSION="$installed"

    if [[ -z "$binary" ]]; then
        SING_BOX_STATUS="not installed"
    elif is_service_active; then
        SING_BOX_STATUS="running"
    else
        SING_BOX_STATUS="stopped"
    fi
}

print_status() {
    local status_color="$red"
    local installed_display="${SING_BOX_INSTALLED_VERSION:--}"
    local latest_display="${SING_BOX_LATEST_VERSION:--}"
    local latest_color="$cyan"

    case "$SING_BOX_STATUS" in
    running)
        status_color="$green"
        ;;
    stopped)
        status_color="$yellow"
        ;;
    esac

    if [[ -z "$SING_BOX_LATEST_VERSION" ]]; then
        latest_display="获取失败"
        latest_color="$yellow"
    fi

    echo "---------------- ${APP_NAME} 状态 ----------------"
    echo -e "Status：${status_color}${SING_BOX_STATUS}${none}"
    echo -e "Installed：${cyan}${installed_display}${none}"
    echo -e "Latest：${latest_color}${latest_display}${none}"
    echo "--------------------------------------------------"
    echo
}

validate_config_with() {
    local binary="$1"
    local output

    if [[ ! -f "$CONFIG_FILE" ]]; then
        warn "配置文件不存在：${CONFIG_FILE}"
        return 1
    fi

    if ! output=$(run_as_root "$binary" check -c "$CONFIG_FILE" 2>&1); then
        warn "配置文件校验失败：${CONFIG_FILE}"
        printf '%s\n' "$output" | sed -n '1,20p' >&2
        return 1
    fi
}

ensure_service_account() {
    if ! command -v useradd >/dev/null 2>&1 || ! command -v groupadd >/dev/null 2>&1 || ! command -v getent >/dev/null 2>&1; then
        warn "缺少 useradd、groupadd 或 getent，无法创建服务用户。"
        return 1
    fi

    if ! getent group "$SERVICE_GROUP" >/dev/null 2>&1; then
        if ! run_as_root groupadd --system "$SERVICE_GROUP"; then
            warn "创建用户组 ${SERVICE_GROUP} 失败。"
            return 1
        fi
    fi

    if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
        if ! run_as_root useradd --system --gid "$SERVICE_GROUP" \
            --home-dir "$STATE_DIR" --no-create-home \
            --shell /usr/sbin/nologin "$SERVICE_USER"; then
            warn "创建服务用户 ${SERVICE_USER} 失败。"
            return 1
        fi
    fi

    if ! run_as_root install -d -o root -g "$SERVICE_GROUP" -m 0750 "$CONFIG_DIR"; then
        warn "创建配置目录失败：${CONFIG_DIR}"
        return 1
    fi
    if ! run_as_root install -d -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0750 "$STATE_DIR"; then
        warn "创建状态目录失败：${STATE_DIR}"
        return 1
    fi
}

ensure_default_config() {
    local temp_config

    [[ -f "$CONFIG_FILE" ]] && return 0

    temp_config=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.config.XXXXXX") || return 1
    cat >"$temp_config" <<EOF
{
  "log": {
    "level": "info",
    "output": "${LOG_FILE}",
    "timestamp": true
  },
  "inbounds": [],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF

    if ! run_as_root install -m 0640 -o root -g "$SERVICE_GROUP" \
        -- "$temp_config" "$CONFIG_FILE"; then
        rm -f -- "$temp_config"
        warn "写入默认配置失败：${CONFIG_FILE}"
        return 1
    fi
    rm -f -- "$temp_config"
}

ensure_config_access() {
    local owner_group="root"
    local mode="0600"

    [[ -f "$CONFIG_FILE" ]] || return 0

    if getent group "$SERVICE_GROUP" >/dev/null 2>&1; then
        owner_group="root:${SERVICE_GROUP}"
        mode="0640"
    fi

    if ! run_as_root chown "$owner_group" "$CONFIG_FILE"; then
        warn "无法将配置文件所有者设置为 ${owner_group}。"
        return 1
    fi
    if ! run_as_root chmod "$mode" "$CONFIG_FILE"; then
        warn "无法将配置文件权限设置为 ${mode}。"
        return 1
    fi
}

ensure_log_setup() {
    local temp_rotate

    if [[ ! -e "$LOG_FILE" ]]; then
        if ! run_as_root install -m 0640 -o "$SERVICE_USER" -g "$SERVICE_GROUP" \
            /dev/null "$LOG_FILE"; then
            warn "创建日志文件失败：${LOG_FILE}"
            return 1
        fi
    fi
    if ! run_as_root chown "$SERVICE_USER:$SERVICE_GROUP" "$LOG_FILE"; then
        warn "无法设置日志文件所有者：${LOG_FILE}"
        return 1
    fi
    if ! run_as_root chmod 0640 "$LOG_FILE"; then
        warn "无法设置日志文件权限：${LOG_FILE}"
        return 1
    fi

    temp_rotate=$(mktemp "${TMPDIR:-/tmp}/${SERVICE_NAME}.logrotate.XXXXXX") || return 1
    cat >"$temp_rotate" <<EOF
${LOG_FILE} {
    daily
    rotate 7
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
    su ${SERVICE_USER} ${SERVICE_GROUP}
}
EOF
    if ! run_as_root install -m 0644 -o root -g root -- "$temp_rotate" "$LOGROTATE_FILE"; then
        rm -f -- "$temp_rotate"
        warn "写入 logrotate 配置失败：${LOGROTATE_FILE}"
        return 1
    fi
    rm -f -- "$temp_rotate"

    if ! command -v logrotate >/dev/null 2>&1; then
        warn "系统未安装 logrotate，${LOG_FILE} 暂时不会自动轮转。"
    fi
}

ensure_config_ready() {
    ensure_service_account || return 1
    ensure_default_config || return 1
    ensure_config_access || return 1
    ensure_log_setup || return 1
}

install_service_unit() {
    local temp_unit

    temp_unit=$(mktemp "${TMPDIR:-/tmp}/${SERVICE_NAME}.service.XXXXXX") || return 1
    cat >"$temp_unit" <<EOF
[Unit]
Description=${APP_NAME} service
Documentation=${DOCS_URL}
Wants=network-online.target
After=network-online.target nss-lookup.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_GROUP}
WorkingDirectory=${STATE_DIR}
StateDirectory=${SERVICE_NAME}
StateDirectoryMode=0750
ExecStart=${SING_BOX_BIN} run -c ${CONFIG_FILE}
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths=${STATE_DIR} ${LOG_FILE}

[Install]
WantedBy=multi-user.target
EOF

    if [[ -f "$SERVICE_FILE" ]] && ! run_as_root cmp -s "$temp_unit" "$SERVICE_FILE"; then
        if [[ ! -e "$SERVICE_BACKUP" ]]; then
            if ! run_as_root cp -p -- "$SERVICE_FILE" "$SERVICE_BACKUP"; then
                rm -f -- "$temp_unit"
                warn "备份原 systemd 服务文件失败。"
                return 1
            fi
        fi
    fi

    if ! run_as_root install -m 0644 -o root -g root -- "$temp_unit" "$SERVICE_FILE"; then
        rm -f -- "$temp_unit"
        warn "写入 systemd 服务文件失败。"
        return 1
    fi
    rm -f -- "$temp_unit"

    if ! run_as_root systemctl daemon-reload; then
        warn "systemctl daemon-reload 执行失败。"
        return 1
    fi
}

install_binary() {
    local source_bin="$1"
    local staging="${SING_BOX_BIN}.new.$$"

    if ! run_as_root install -d -o root -g root -m 0755 /usr/local/bin; then
        warn "无法创建 /usr/local/bin。"
        return 1
    fi
    if ! run_as_root install -m 0755 -o root -g root -- "$source_bin" "$staging"; then
        warn "写入新版 ${APP_NAME} 二进制失败。"
        return 1
    fi
    if ! run_as_root mv -f -- "$staging" "$SING_BOX_BIN"; then
        run_as_root rm -f -- "$staging" || true
        warn "替换 ${APP_NAME} 二进制失败。"
        return 1
    fi
}

prepare_release() {
    local version="${1:-}"
    local version_plain="${version#v}"
    local architecture
    local asset_name
    local archive
    local extract_dir
    local extracted_bin
    local output
    local actual_version

    DOWNLOADED_BIN=""
    DOWNLOADED_VERSION=""

    if [[ -z "$version_plain" ]]; then
        warn "未获取到可安装的稳定版本。"
        return 1
    fi
    if ! architecture=$(get_architecture); then
        return 1
    fi
    if ! ensure_network_tools; then
        return 1
    fi
    if ! make_work_dir; then
        warn "创建临时目录失败。"
        return 1
    fi

    asset_name="${APP_NAME}-${version_plain}-linux-${architecture}.tar.gz"
    archive="${WORK_DIR}/${asset_name}"
    extract_dir="${WORK_DIR}/extract"

    echo "下载 ${APP_NAME} ${version} (${architecture})..."
    if ! download_file "${RELEASES_URL}/download/${version}/${asset_name}" "$archive"; then
        warn "下载 ${asset_name} 失败。"
        return 1
    fi

    if ! mkdir -p "$extract_dir"; then
        warn "创建解压目录失败。"
        return 1
    fi
    if ! tar --no-same-owner -xzf "$archive" -C "$extract_dir"; then
        warn "解压 ${asset_name} 失败。"
        return 1
    fi

    extracted_bin=$(find "$extract_dir" -type f -name "$APP_NAME" -print -quit)
    if [[ -z "$extracted_bin" || ! -f "$extracted_bin" ]]; then
        warn "安装包中未找到 ${APP_NAME} 二进制。"
        return 1
    fi
    chmod u+x -- "$extracted_bin" || {
        warn "无法赋予下载的 ${APP_NAME} 可执行权限。"
        return 1
    }

    if ! output=$("$extracted_bin" version 2>&1); then
        warn "下载的 ${APP_NAME} 二进制无法运行。"
        printf '%s\n' "$output" | sed -n '1,20p' >&2
        return 1
    fi
    actual_version=$(normalize_version "$(extract_version "$output")") || {
        warn "无法识别下载的 ${APP_NAME} 版本。"
        return 1
    }
    if [[ "${actual_version#v}" != "$version_plain" ]]; then
        warn "版本校验失败：期望 ${version}，实际 ${actual_version}。"
        return 1
    fi

    DOWNLOADED_BIN="$extracted_bin"
    DOWNLOADED_VERSION="$actual_version"
}

show_service_failure() {
    warn "服务未正常运行，以下为最近的服务状态："
    {
        run_as_root systemctl status "$SERVICE_NAME" --no-pager -l -n 20
    } >&2 2>&1 || true
}

validate_port() {
    local port="${1:-}"

    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    ((10#$port >= 1 && 10#$port <= 65535))
}

read_required_input() {
    local prompt="$1"
    local value

    while :; do
        read -rp "$prompt" value || return 1
        if [[ -n "$value" ]]; then
            printf '%s\n' "$value"
            return 0
        fi
        error
    done
}

read_port_input() {
    local prompt="$1"
    local default_port="$2"
    local port

    while :; do
        read -rp "$prompt" port || return 1
        [[ -n "$port" ]] || port="$default_port"
        if validate_port "$port"; then
            printf '%s\n' "$port"
            return 0
        fi
        error
    done
}

is_valid_server_address() {
    local value="${1:-}"

    [[ "$value" =~ ^[A-Za-z0-9._:-]+$ ]] || [[ "$value" =~ ^\[[A-Za-z0-9:.]+\]$ ]]
}

is_valid_domain_name() {
    [[ "${1:-}" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]
}

format_server_for_url() {
    local server="$1"

    if [[ "$server" == *:* && "$server" != \[*\] ]]; then
        printf '[%s]\n' "$server"
    else
        printf '%s\n' "$server"
    fi
}

url_encode() {
    local string="$1"
    local length=${#string}
    local i
    local char

    for ((i = 0; i < length; i++)); do
        char="${string:i:1}"
        case "$char" in
        [a-zA-Z0-9.~_-])
            printf '%s' "$char"
            ;;
        *)
            printf '%%%02X' "'$char"
            ;;
        esac
    done
}

ensure_python3() {
    if command -v python3 >/dev/null 2>&1; then
        return 0
    fi

    warn "节点配置合并需要 python3，正在安装。"
    if ! command -v apt-get >/dev/null 2>&1; then
        warn "未检测到 apt-get，请手动安装 python3 后重试。"
        return 1
    fi
    if ! run_as_root env DEBIAN_FRONTEND=noninteractive apt-get update; then
        warn "apt-get update 失败，无法安装 python3。"
        return 1
    fi
    if ! run_as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y python3; then
        warn "安装 python3 失败。"
        return 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        warn "python3 安装后仍不可用。"
        return 1
    fi
}

certificate_cache_check() {
    local data_directory="$1"
    local domain="$2"
    local base_domain="$3"

    [[ -d "$data_directory" ]] || return 1

    run_as_root python3 - "$data_directory" "$domain" "$base_domain" <<'PY'
import os
import ssl
import sys
import tempfile
import time
from pathlib import Path

data_directory = Path(sys.argv[1])
domain = sys.argv[2]
base_domain = sys.argv[3]
wildcard = f"*.{base_domain}"


def cert_matches(cert):
    sans = [value for kind, value in cert.get("subjectAltName", ()) if kind == "DNS"]
    for san in sans:
        if san == domain:
            return True
        if san == wildcard:
            prefix = domain[: -(len(base_domain) + 1)]
            if prefix and "." not in prefix and domain.endswith("." + base_domain):
                return True
    return False


def load_certificate(path):
    try:
        return ssl._ssl._test_decode_cert(str(path))
    except Exception:
        pass

    try:
        pem = path.read_text(encoding="ascii", errors="ignore")
    except Exception:
        return None
    begin = "-----BEGIN CERTIFICATE-----"
    end = "-----END CERTIFICATE-----"
    start = pem.find(begin)
    finish = pem.find(end, start + len(begin))
    if start < 0 or finish < 0:
        return None
    first_cert = pem[start : finish + len(end)] + "\n"
    temporary_path = None
    try:
        with tempfile.NamedTemporaryFile("w", encoding="ascii", delete=False) as temp:
            temp.write(first_cert)
            temporary_path = temp.name
        return ssl._ssl._test_decode_cert(temporary_path)
    except Exception:
        return None
    finally:
        if temporary_path:
            try:
                os.unlink(temporary_path)
            except FileNotFoundError:
                pass


for certificate_path in data_directory.rglob("*.crt"):
    certificate = load_certificate(certificate_path)
    if not certificate or not cert_matches(certificate):
        continue
    try:
        expires = ssl.cert_time_to_seconds(certificate["notAfter"])
    except Exception:
        continue
    if expires <= time.time():
        continue
    print(f"CERT_OK\t{certificate_path}\t{certificate['notAfter']}")
    sys.exit(0)

sys.exit(1)
PY
}

wait_for_acme_certificate() {
    local certificate_group="$1"
    local domain="$2"
    local timeout="${3:-60}"
    local data_directory
    local base_domain
    local deadline
    local result

    data_directory=$(config_tool cert-data-dir "$certificate_group" 2>/dev/null || true)
    base_domain=$(config_tool cert-base "$certificate_group" 2>/dev/null || true)
    if [[ -z "$data_directory" || -z "$base_domain" ]]; then
        warn "无法读取证书组 ${certificate_group} 的缓存配置。"
        return 1
    fi

    notice "正在检查 ACME 证书签发状态（最多等待 ${timeout} 秒）..."
    deadline=$((SECONDS + timeout))
    while ((SECONDS < deadline)); do
        if result=$(certificate_cache_check "$data_directory" "$domain" "$base_domain"); then
            ok "证书已签发：$(printf '%s' "$result" | cut -f3)"
            return 0
        fi
        sleep 2
    done
    warn "未在 ${timeout} 秒内确认 ${domain} 的证书签发，请检查证书管理中的 ACME 日志。"
    return 1
}

generate_random_hex() {
    local bytes="${1:-8}"

    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex "$bytes"
    elif command -v od >/dev/null 2>&1; then
        od -An -N "$bytes" -tx1 /dev/urandom | tr -d ' \n'
    else
        return 1
    fi
}

is_ipv4_address() {
    local ip="${1:-}"
    local octet
    local -a octets

    [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r -a octets <<<"$ip"
    for octet in "${octets[@]}"; do
        ((10#$octet <= 255)) || return 1
    done
}

is_public_ipv4() {
    local ip="${1:-}"
    local first
    local second
    local -a octets

    is_ipv4_address "$ip" || return 1
    IFS=. read -r -a octets <<<"$ip"
    first=$((10#${octets[0]}))
    second=$((10#${octets[1]}))

    ((first != 0 && first != 10 && first != 127)) || return 1
    ((first != 169 || second != 254)) || return 1
    ((first != 172 || second < 16 || second > 31)) || return 1
    ((first != 192 || second != 168)) || return 1
    ((first != 100 || second < 64 || second > 127)) || return 1
    ((first < 224)) || return 1
}

get_public_ipv4() {
    local url
    local ip
    local -a urls=(
        "https://api.ipify.org"
        "https://ipv4.icanhazip.com"
        "https://ifconfig.me/ip"
    )

    for url in "${urls[@]}"; do
        if command -v curl >/dev/null 2>&1; then
            ip=$(curl -4 -fsS --connect-timeout 5 --max-time 10 "$url" 2>/dev/null) || continue
        elif command -v wget >/dev/null 2>&1; then
            ip=$(wget -4 -qO- --timeout=10 "$url" 2>/dev/null) || continue
        else
            return 1
        fi

        ip="${ip//$'\r'/}"
        ip="${ip//$'\n'/}"
        if is_public_ipv4 "$ip"; then
            printf '%s\n' "$ip"
            return 0
        fi
    done
    return 1
}

get_default_public_ipv4() {
    local detected_ip

    detected_ip=$(get_public_ipv4 2>/dev/null || true)
    [[ -n "$detected_ip" ]] || detected_ip="$LAST_PUBLIC_IPV4"
    [[ -n "$detected_ip" ]] || return 1
    printf '%s\n' "$detected_ip"
}

read_server_endpoint() {
    local detected_ip
    local server

    detected_ip=$(get_default_public_ipv4 2>/dev/null || true)
    while :; do
        if [[ -n "$detected_ip" ]]; then
            read -rp "请输入 server 节点地址（域名或公网 IP） [${detected_ip}]: " server || return 1
            server="${server:-$detected_ip}"
        else
            read -rp "请输入 server 节点地址（域名或公网 IP）: " server || return 1
        fi
        if is_valid_server_address "$server"; then
            if is_public_ipv4 "$server"; then
                LAST_PUBLIC_IPV4="$server"
            fi
            printf '%s\n' "$server"
            return 0
        fi
        error
        warn "server 必须是有效的域名或公网 IP，不能包含协议、路径或空格。"
    done
}

generate_random_email() {
    local domain="$1"
    local local_part

    local_part="acme-$(generate_random_hex 6)" || return 1
    printf '%s@%s\n' "$local_part" "$domain"
}

is_valid_email() {
    [[ "${1:-}" =~ ^[A-Za-z0-9._%+-]+@([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]
}

config_tool() {
    local action="$1"
    shift

    run_as_root python3 - "$CONFIG_FILE" "$action" "$@" <<'PY'
import json
import os
import stat
import sys
import tempfile
from pathlib import Path

config_path = Path(sys.argv[1])
action = sys.argv[2]
args = sys.argv[3:]


def fail(message):
    print(message, file=sys.stderr)
    sys.exit(1)


def load_config():
    if not config_path.exists() or config_path.stat().st_size == 0:
        fail(f"配置文件不存在：{config_path}")
    try:
        config = json.loads(config_path.read_text(encoding="utf-8"))
    except Exception as exc:
        fail(f"读取配置失败：{exc}")
    if not isinstance(config, dict):
        fail("配置文件根节点必须是 JSON 对象")
    return config


def providers_of(config):
    providers = config.get("certificate_providers", [])
    if not isinstance(providers, list):
        fail("certificate_providers 必须是数组")
    return providers


def provider_by_tag(config, tag):
    for provider in providers_of(config):
        if isinstance(provider, dict) and provider.get("tag") == tag:
            return provider
    fail(f"未找到证书组：{tag}")


def provider_base(provider):
    domains = provider.get("domain", [])
    if not isinstance(domains, list) or not domains:
        return ""
    domain = str(domains[0])
    return domain[2:] if domain.startswith("*.") else domain


def inbound_provider(inbound):
    tls = inbound.get("tls")
    if isinstance(tls, dict):
        return tls.get("certificate_provider", "")
    return ""


def inbound_network(inbound):
    inbound_type = str(inbound.get("type", "")).lower()
    if inbound_type in {"hysteria2", "tuic"}:
        return "udp"
    network = inbound.get("network")
    return str(network).lower() if network else "tcp"


def write_config(config):
    mode = stat.S_IMODE(config_path.stat().st_mode)
    file_descriptor, temporary_name = tempfile.mkstemp(
        prefix=".config.", dir=str(config_path.parent)
    )
    try:
        with os.fdopen(file_descriptor, "w", encoding="utf-8") as config_file:
            json.dump(config, config_file, ensure_ascii=False, indent=2)
            config_file.write("\n")
        os.chmod(temporary_name, mode)
        os.replace(temporary_name, config_path)
    except Exception:
        try:
            os.unlink(temporary_name)
        except FileNotFoundError:
            pass
        raise


if action == "list-certs":
    config = load_config()
    inbounds = config.get("inbounds", [])
    for provider in providers_of(config):
        if not isinstance(provider, dict) or provider.get("type") != "acme":
            continue
        tag = str(provider.get("tag", ""))
        base = provider_base(provider)
        email = str(provider.get("email", ""))
        data_directory = str(provider.get("data_directory", ""))
        references = []
        if isinstance(inbounds, list):
            references = [
                str(inbound.get("tag", ""))
                for inbound in inbounds
                if isinstance(inbound, dict) and inbound_provider(inbound) == tag
            ]
        print(tag, base, email, data_directory, ",".join(references), sep="\t")
elif action == "cert-token":
    config = load_config()
    provider = provider_by_tag(config, args[0])
    challenge = provider.get("dns01_challenge", {})
    if not isinstance(challenge, dict):
        fail("证书组未配置 dns01_challenge")
    token = challenge.get("api_token", "")
    if not token:
        fail("证书组未保存 Cloudflare API Token")
    print(token)
elif action == "cert-base":
    config = load_config()
    print(provider_base(provider_by_tag(config, args[0])))
elif action == "cert-wildcard":
    config = load_config()
    provider = provider_by_tag(config, args[0])
    domains = provider.get("domain", [])
    print(
        "yes"
        if isinstance(domains, list)
        and any(isinstance(domain, str) and domain.startswith("*.") for domain in domains)
        else "no"
    )
elif action == "cert-email":
    config = load_config()
    print(provider_by_tag(config, args[0]).get("email", ""))
elif action == "cert-data-dir":
    config = load_config()
    print(provider_by_tag(config, args[0]).get("data_directory", ""))
elif action == "cert-tag-by-base":
    config = load_config()
    base = args[0]
    for provider in providers_of(config):
        if isinstance(provider, dict) and provider.get("type") == "acme" and provider_base(provider) == base:
            print(provider.get("tag", ""))
            break
elif action == "node-domain":
    config = load_config()
    inbounds = config.get("inbounds", [])
    if isinstance(inbounds, list):
        for inbound in inbounds:
            if isinstance(inbound, dict) and inbound.get("tag") == args[0]:
                tls = inbound.get("tls", {})
                if isinstance(tls, dict):
                    print(tls.get("server_name", ""))
                break
elif action == "list-inbounds":
    config = load_config()
    inbounds = config.get("inbounds", [])
    if isinstance(inbounds, list):
        for inbound in inbounds:
            if not isinstance(inbound, dict):
                continue
            tls = inbound.get("tls", {})
            server_name = tls.get("server_name", "") if isinstance(tls, dict) else ""
            print(
                str(inbound.get("tag", "")),
                str(inbound.get("type", "")),
                str(inbound.get("listen_port", "")),
                inbound_network(inbound),
                str(server_name),
                inbound_provider(inbound),
                sep="\t",
            )
elif action == "inbound-info":
    config = load_config()
    tag = args[0]
    inbounds = config.get("inbounds", [])
    if isinstance(inbounds, list):
        for inbound in inbounds:
            if not isinstance(inbound, dict) or inbound.get("tag") != tag:
                continue
            tls = inbound.get("tls", {})
            server_name = tls.get("server_name", "") if isinstance(tls, dict) else ""
            print(
                str(inbound.get("tag", "")),
                str(inbound.get("type", "")),
                str(inbound.get("listen_port", "")),
                inbound_network(inbound),
                str(server_name),
                inbound_provider(inbound),
                sep="\t",
            )
            break
elif action == "has-inbound":
    config = load_config()
    tag = args[0]
    inbounds = config.get("inbounds", [])
    found = any(
        isinstance(inbound, dict) and inbound.get("tag") == tag
        for inbound in inbounds
    ) if isinstance(inbounds, list) else False
    print("yes" if found else "no")
elif action == "port-in-use":
    config = load_config()
    tag = args[0]
    port = int(args[1])
    network = args[2].lower()
    inbounds = config.get("inbounds", [])
    found = False
    if isinstance(inbounds, list):
        for inbound in inbounds:
            if not isinstance(inbound, dict) or inbound.get("tag") == tag:
                continue
            try:
                occupied_port = int(inbound.get("listen_port", 0))
            except (TypeError, ValueError):
                continue
            if occupied_port == port and inbound_network(inbound) == network:
                found = True
                break
    print("yes" if found else "no")
elif action == "domain-in-use":
    config = load_config()
    inbounds = config.get("inbounds", [])
    found = False
    if isinstance(inbounds, list):
        for inbound in inbounds:
            if not isinstance(inbound, dict):
                continue
            tls = inbound.get("tls", {})
            if isinstance(tls, dict) and tls.get("server_name") == args[0]:
                found = True
                break
    print("yes" if found else "no")
elif action == "upsert-cert":
    config = load_config()
    patch_file = Path(args[0])
    try:
        patch = json.loads(patch_file.read_text(encoding="utf-8"))
    except Exception as exc:
        fail(f"读取证书组配置失败：{exc}")
    if not isinstance(patch, dict) or not patch.get("tag"):
        fail("证书组配置必须包含 tag")
    providers = providers_of(config)
    for index, provider in enumerate(providers):
        if isinstance(provider, dict) and provider.get("tag") == patch["tag"]:
            providers[index] = patch
            break
    else:
        providers.append(patch)
    config["certificate_providers"] = providers
    try:
        write_config(config)
    except Exception as exc:
        fail(f"写入配置失败：{exc}")
elif action == "delete-cert":
    config = load_config()
    tag = args[0]
    inbounds = config.get("inbounds", [])
    references = []
    if isinstance(inbounds, list):
        references = [
            str(inbound.get("tag", ""))
            for inbound in inbounds
            if isinstance(inbound, dict) and inbound_provider(inbound) == tag
        ]
    if references:
        fail(f"证书组仍被节点引用：{', '.join(references)}")
    providers = providers_of(config)
    remaining = [
        provider
        for provider in providers
        if not (isinstance(provider, dict) and provider.get("tag") == tag)
    ]
    if len(remaining) == len(providers):
        fail(f"未找到证书组：{tag}")
    config["certificate_providers"] = remaining
    try:
        write_config(config)
    except Exception as exc:
        fail(f"写入配置失败：{exc}")
elif action == "delete-inbound":
    config = load_config()
    tag = args[0]
    inbounds = config.get("inbounds", [])
    if not isinstance(inbounds, list):
        fail("inbounds 必须是数组")
    remaining = [
        inbound
        for inbound in inbounds
        if not (isinstance(inbound, dict) and inbound.get("tag") == tag)
    ]
    if len(remaining) == len(inbounds):
        fail(f"未找到节点：{tag}")
    config["inbounds"] = remaining
    try:
        write_config(config)
    except Exception as exc:
        fail(f"写入配置失败：{exc}")
else:
    fail(f"未知配置操作：{action}")
PY
}

node_state_tool() {
    local action="$1"
    shift

    run_as_root python3 - "$NODE_STATE_FILE" "$action" "$@" <<'PY'
import json
import os
import sys
import tempfile
from pathlib import Path

state_path = Path(sys.argv[1])
action = sys.argv[2]
args = sys.argv[3:]


def fail(message):
    print(message, file=sys.stderr)
    sys.exit(1)


def load_state():
    if not state_path.exists() or state_path.stat().st_size == 0:
        return {"version": 1, "nodes": {}}
    try:
        state = json.loads(state_path.read_text(encoding="utf-8"))
    except Exception as exc:
        fail(f"读取节点状态失败：{exc}")
    if not isinstance(state, dict):
        fail("节点状态文件根节点必须是 JSON 对象")
    if not isinstance(state.get("nodes"), dict):
        state["nodes"] = {}
    return state


def write_state(state):
    state_path.parent.mkdir(parents=True, exist_ok=True)
    file_descriptor, temporary_name = tempfile.mkstemp(
        prefix=".nodes.", dir=str(state_path.parent)
    )
    try:
        with os.fdopen(file_descriptor, "w", encoding="utf-8") as state_file:
            json.dump(state, state_file, ensure_ascii=False, indent=2)
            state_file.write("\n")
        os.chmod(temporary_name, 0o600)
        os.replace(temporary_name, state_path)
    except Exception:
        try:
            os.unlink(temporary_name)
        except FileNotFoundError:
            pass
        raise


if action == "upsert":
    tag, patch_file = args[:2]
    state = load_state()
    try:
        patch = json.loads(Path(patch_file).read_text(encoding="utf-8"))
    except Exception as exc:
        fail(f"读取节点状态补丁失败：{exc}")
    if not isinstance(patch, dict):
        fail("节点状态补丁必须是 JSON 对象")
    existing = state["nodes"].get(tag, {})
    if not isinstance(existing, dict):
        existing = {}
    existing.update(patch)
    state["nodes"][tag] = existing
    write_state(state)
elif action == "get-field":
    tag, field = args[:2]
    state = load_state()
    node = state["nodes"].get(tag, {})
    if not isinstance(node, dict) or field not in node:
        sys.exit(1)
    value = node[field]
    if isinstance(value, bool):
        print("true" if value else "false")
    elif value is None:
        print("")
    else:
        print(value)
elif action == "get-uri":
    tag = args[0]
    state = load_state()
    node = state["nodes"].get(tag, {})
    uri = node.get("uri", "") if isinstance(node, dict) else ""
    if not uri:
        fail(f"节点 {tag} 没有保存分享 URI")
    print(uri)
elif action == "has-uri":
    tag = args[0]
    state = load_state()
    node = state["nodes"].get(tag, {})
    print("yes" if isinstance(node, dict) and node.get("uri") else "no")
elif action == "delete":
    tag = args[0]
    state = load_state()
    if tag not in state["nodes"]:
        fail(f"节点状态不存在：{tag}")
    del state["nodes"][tag]
    write_state(state)
elif action == "list":
    state = load_state()
    for tag, node in state["nodes"].items():
        if not isinstance(node, dict):
            continue
        print(
            tag,
            str(node.get("type", "")),
            str(node.get("domain", "")),
            str(node.get("port", "")),
            str(node.get("certificate_group", "")),
            str(node.get("preferred_domain", "")),
            sep="\t",
        )
elif action == "list-pending":
    state = load_state()
    for tag, node in state["nodes"].items():
        if not isinstance(node, dict) or node.get("cleanup_pending") is not True:
            continue
        print(
            tag,
            str(node.get("type", "")),
            str(node.get("domain", "")),
            str(node.get("certificate_group", "")),
            str(node.get("base_domain", "")),
            str(node.get("record_id", "")),
            "true" if node.get("proxied") is True else "false",
            sep="\t",
        )
else:
    fail(f"未知节点状态操作：{action}")
PY
}

cloudflare_tool() {
    local action="$1"
    local token="$2"
    local token_file
    local status
    shift 2

    token_file=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.cloudflare.XXXXXX") || return 1
    if ! chmod 600 "$token_file" || ! printf '%s' "$token" >"$token_file"; then
        rm -f -- "$token_file"
        return 1
    fi

    python3 - "$action" "$token_file" "$@" <<'PY'
import json
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

API = "https://api.cloudflare.com/client/v4"
action = sys.argv[1]
token = Path(sys.argv[2]).read_text(encoding="utf-8").strip()
args = sys.argv[3:]
headers = {
    "Authorization": f"Bearer {token}",
    "Content-Type": "application/json",
    "User-Agent": "sb.sh/1.0",
}


def fail(message):
    print(message, file=sys.stderr)
    sys.exit(1)


def api_request(method, path, body=None):
    data = json.dumps(body).encode("utf-8") if body is not None else None
    request = urllib.request.Request(
        API + path, data=data, headers=headers, method=method
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            raw = response.read()
    except urllib.error.HTTPError as exc:
        raw = exc.read()
    except Exception as exc:
        fail(f"Cloudflare API 请求失败：{exc}")

    try:
        payload = json.loads(raw.decode("utf-8"))
    except Exception:
        fail("Cloudflare API 返回了无法解析的响应")

    if not payload.get("success"):
        messages = [
            str(item.get("message", "未知错误"))
            for item in payload.get("errors", [])
            if isinstance(item, dict)
        ]
        fail("Cloudflare API 错误：" + "；".join(messages or ["未知错误"]))
    return payload.get("result")


def get_zone(base_domain):
    query = urllib.parse.urlencode({"name": base_domain})
    zones = api_request("GET", f"/zones?{query}")
    if not isinstance(zones, list) or not zones:
        fail(f"Cloudflare 中未找到 Zone：{base_domain}")
    zone = zones[0]
    if zone.get("status") != "active":
        fail(f"Cloudflare Zone {base_domain} 尚未激活，状态：{zone.get('status')}")
    return zone


def get_records(zone_id, fqdn):
    query = urllib.parse.urlencode({"name": fqdn})
    records = api_request("GET", f"/zones/{zone_id}/dns_records?{query}")
    return records if isinstance(records, list) else []


def dns_has_a(fqdn, expected_ip=None, exclude_ip=None):
    query = urllib.parse.urlencode(
        {"name": fqdn, "type": "A", "sb": str(time.time_ns())}
    )
    endpoints = [
        f"https://cloudflare-dns.com/dns-query?{query}",
        f"https://dns.google/resolve?{query}",
    ]
    for endpoint in endpoints:
        request = urllib.request.Request(
            endpoint,
            headers={
                "Accept": "application/dns-json",
                "Cache-Control": "no-cache",
                "User-Agent": "sb.sh/1.0",
            },
            method="GET",
        )
        try:
            with urllib.request.urlopen(request, timeout=15) as response:
                payload = json.loads(response.read().decode("utf-8"))
        except Exception:
            continue

        answer_ips = [
            answer.get("data")
            for answer in payload.get("Answer", [])
            if answer.get("type") == 1
        ]
        if expected_ip is not None and expected_ip in answer_ips:
            return True
        if expected_ip is None and any(ip != exclude_ip for ip in answer_ips):
            return True
    return False


if action == "check-zone":
    base_domain = args[0]
    zone = get_zone(base_domain)
    api_request("GET", f"/zones/{zone['id']}/dns_records?per_page=1")
    print(f"ZONE_OK\t{zone.get('name')}\t{zone.get('id')}")
elif action == "record-exists":
    base_domain, fqdn = args[:2]
    zone = get_zone(base_domain)
    records = get_records(zone["id"], fqdn)
    print("yes" if records else "no")
elif action == "ensure-record":
    base_domain, fqdn, expected_ip = args[:3]
    timeout_seconds = int(args[3])
    initial_delay = int(args[4])
    poll_interval = int(args[5])
    proxied = len(args) > 6 and args[6].lower() in {"true", "yes", "1"}

    if not fqdn.endswith("." + base_domain):
        fail(f"域名 {fqdn} 不属于 {base_domain}")
    label = fqdn[: -(len(base_domain) + 1)]
    if not label or "." in label:
        fail("随机节点域名必须是单级子域名")

    zone = get_zone(base_domain)
    records = get_records(zone["id"], fqdn)
    desired = {
        "type": "A",
        "name": fqdn,
        "content": expected_ip,
        "ttl": 1,
        "proxied": proxied,
        "comment": "managed by sb.sh",
    }

    if len(records) > 1:
        fail(f"{fqdn} 已存在多条 DNS 记录，请先在 Cloudflare 中清理")

    if records:
        record = records[0]
        if record.get("type") != "A":
            fail(f"{fqdn} 已存在非 A 记录，请先手动处理")
        if (
            record.get("content") == expected_ip
            and record.get("proxied") == proxied
            and record.get("ttl") == 1
        ):
            record_id = record["id"]
            record_state = "unchanged"
        else:
            result = api_request(
                "PUT",
                f"/zones/{zone['id']}/dns_records/{record['id']}",
                desired,
            )
            record_id = result["id"]
            record_state = "updated"
    else:
        result = api_request("POST", f"/zones/{zone['id']}/dns_records", desired)
        record_id = result["id"]
        record_state = "created"

    print(
        f"DNS 记录状态：{record_state}；A {fqdn} -> {expected_ip}；"
        f"TTL Auto；Cloudflare Proxy {'已开启' if proxied else '已关闭'}",
        file=sys.stderr,
    )
    print(
        f"等待 Cloudflare DNS 生效，首次查询前等待 {initial_delay} 秒，"
        f"最长 {timeout_seconds} 秒...",
        file=sys.stderr,
    )
    started = time.monotonic()
    time.sleep(initial_delay)
    last_notice = -15

    while True:
        if dns_has_a(
            fqdn,
            expected_ip=None if proxied else expected_ip,
            exclude_ip=expected_ip if proxied else None,
        ):
            elapsed = int(time.monotonic() - started)
            print("解析已生效。", file=sys.stderr)
            print(f"DNS_OK\t{fqdn}\t{expected_ip}\t{record_id}\t{record_state}\t{elapsed}")
            break

        elapsed = int(time.monotonic() - started)
        if elapsed >= timeout_seconds:
            print(
                f"A 记录已写入 Cloudflare，但 {fqdn} 在 {timeout_seconds} 秒内"
                + (
                    "仍未通过 DoH 查询到 Cloudflare 边缘 A 记录；将保留记录并继续。"
                    if proxied
                    else f"仍未通过 DoH 查询到目标 IPv4 {expected_ip}；将保留记录并继续。"
                ),
                file=sys.stderr,
            )
            print(
                f"DNS_PENDING\t{fqdn}\t{expected_ip}\t{record_id}\t"
                f"{record_state}\t{elapsed}"
            )
            break
        if elapsed - last_notice >= 15:
            print(f"DNS 尚未生效，已等待 {elapsed} 秒...", file=sys.stderr)
            last_notice = elapsed
        time.sleep(min(poll_interval, max(0, timeout_seconds - elapsed)))
elif action == "check-origin-rules":
    base_domain = args[0]
    zone = get_zone(base_domain)
    query = urllib.parse.urlencode({"phase": "http_request_origin"})
    api_request("GET", f"/zones/{zone['id']}/rulesets?{query}")
    print(f"ORIGIN_RULES_OK\t{zone.get('name')}")
elif action == "ensure-origin-rule":
    base_domain, fqdn, origin_port = args[:3]
    origin_port = int(origin_port)
    zone = get_zone(base_domain)
    query = urllib.parse.urlencode({"phase": "http_request_origin"})
    rulesets = api_request("GET", f"/zones/{zone['id']}/rulesets?{query}")
    if not isinstance(rulesets, list):
        rulesets = []

    rule_ref = "sb_vless_ws_tls"
    rule = {
        "ref": rule_ref,
        "expression": f'(http.host eq "{fqdn}")',
        "description": "sb.sh VLESS WS TLS origin port",
        "action": "route",
        "action_parameters": {"origin": {"port": origin_port}},
        "enabled": True,
    }

    phase_ruleset = next(
        (
            ruleset
            for ruleset in rulesets
            if isinstance(ruleset, dict)
            and ruleset.get("phase") == "http_request_origin"
        ),
        None,
    )

    if phase_ruleset is None:
        result = api_request(
            "POST",
            f"/zones/{zone['id']}/rulesets",
            {
                "name": "Origin Rules ruleset",
                "description": "Zone-level ruleset that will execute origin rules.",
                "kind": "zone",
                "phase": "http_request_origin",
                "rules": [rule],
            },
        )
    else:
        ruleset_id = phase_ruleset["id"]
        detail = api_request("GET", f"/zones/{zone['id']}/rulesets/{ruleset_id}")
        rules = detail.get("rules", []) if isinstance(detail, dict) else []
        if not isinstance(rules, list):
            fail("Cloudflare Origin Rules 返回了无效规则列表")
        for index, existing in enumerate(rules):
            if isinstance(existing, dict) and existing.get("ref") == rule_ref:
                rules[index] = rule
                break
        else:
            rules.append(rule)
        result = api_request(
            "PUT",
            f"/zones/{zone['id']}/rulesets/{ruleset_id}",
            {"rules": rules},
        )

    rule_id = ""
    if isinstance(result, dict):
        for result_rule in result.get("rules", []):
            if isinstance(result_rule, dict) and result_rule.get("ref") == rule_ref:
                rule_id = result_rule.get("id", "")
                break
    print(f"ORIGIN_RULE_OK\t{fqdn}\t{origin_port}\t{rule_id}")
elif action == "delete-record":
    base_domain, fqdn = args[:2]
    requested_id = args[2] if len(args) > 2 else ""
    zone = get_zone(base_domain)
    records = get_records(zone["id"], fqdn)
    matching = [
        record
        for record in records
        if isinstance(record, dict)
        and record.get("type") == "A"
        and (not requested_id or record.get("id") == requested_id)
    ]
    if not matching:
        print(f"DNS_RECORD_ABSENT\t{fqdn}")
    else:
        for record in matching:
            api_request(
                "DELETE",
                f"/zones/{zone['id']}/dns_records/{record['id']}",
            )
        print(f"DNS_RECORD_DELETED\t{fqdn}")
elif action == "delete-origin-rule":
    base_domain, fqdn = args[:2]
    zone = get_zone(base_domain)
    query = urllib.parse.urlencode({"phase": "http_request_origin"})
    rulesets = api_request("GET", f"/zones/{zone['id']}/rulesets?{query}")
    if not isinstance(rulesets, list):
        rulesets = []
    phase_ruleset = next(
        (
            ruleset
            for ruleset in rulesets
            if isinstance(ruleset, dict)
            and ruleset.get("phase") == "http_request_origin"
        ),
        None,
    )
    if phase_ruleset is None:
        print(f"ORIGIN_RULE_ABSENT\t{fqdn}")
    else:
        ruleset_id = phase_ruleset["id"]
        detail = api_request("GET", f"/zones/{zone['id']}/rulesets/{ruleset_id}")
        rules = detail.get("rules", []) if isinstance(detail, dict) else []
        expression = f'(http.host eq "{fqdn}")'
        remaining = [
            rule
            for rule in rules
            if not (
                isinstance(rule, dict)
                and (
                    rule.get("ref") == "sb_vless_ws_tls"
                    or rule.get("expression") == expression
                )
            )
        ]
        if len(remaining) == len(rules):
            print(f"ORIGIN_RULE_ABSENT\t{fqdn}")
        else:
            api_request(
                "PUT",
                f"/zones/{zone['id']}/rulesets/{ruleset_id}",
                {"rules": remaining},
            )
            print(f"ORIGIN_RULE_DELETED\t{fqdn}")
else:
    fail(f"未知 Cloudflare 操作：{action}")
PY
    status=$?
    rm -f -- "$token_file"
    return "$status"
}

start_and_verify_service() {
    if ! run_as_root systemctl enable "$SERVICE_NAME" >/dev/null 2>&1; then
        warn "设置 ${SERVICE_NAME} 开机自启失败。"
        return 1
    fi
    if ! run_as_root systemctl restart "$SERVICE_NAME"; then
        warn "${SERVICE_NAME} 启动失败。"
        show_service_failure
        return 1
    fi

    sleep 1
    if ! is_service_active; then
        warn "${SERVICE_NAME} 启动后未保持运行。"
        show_service_failure
        return 1
    fi
}

install_sing_box() {
    local latest
    local existing_bin

    echo
    echo -e "${yellow}安装 ${APP_NAME} 最新稳定版${none}"
    echo "----------------------------------------------------------------"

    if ! require_root || ! ensure_systemd; then
        return 1
    fi

    existing_bin=$(get_sing_box_bin)
    if [[ -n "$existing_bin" ]]; then
        if [[ "$existing_bin" == "$SING_BOX_BIN" ]]; then
            warn "${APP_NAME} 已安装，请使用「更新」功能。"
        else
            warn "检测到系统安装的 ${APP_NAME}：${existing_bin}"
            warn "为避免破坏系统包，本脚本只管理 ${SING_BOX_BIN}，未执行安装。"
        fi
        return 1
    fi

    if ! latest=$(get_latest_version); then
        warn "无法获取 ${APP_NAME} 官方最新稳定版本，请检查网络后重试。"
        return 1
    fi
    if ! prepare_release "$latest"; then
        return 1
    fi

    if [[ -f "$CONFIG_FILE" ]] && ! validate_config_with "$DOWNLOADED_BIN"; then
        warn "现有配置无法通过新版本校验，已取消安装。"
        return 1
    fi

    if ! ensure_config_ready; then
        return 1
    fi
    if ! validate_config_with "$DOWNLOADED_BIN"; then
        warn "默认配置未通过版本校验，已取消安装。"
        return 1
    fi
    if ! install_binary "$DOWNLOADED_BIN"; then
        return 1
    fi
    if ! install_service_unit; then
        return 1
    fi
    if ! start_and_verify_service; then
        return 1
    fi

    ok "${APP_NAME} ${DOWNLOADED_VERSION} 安装完成，服务已启动。"
}

restore_backup_binary() {
    if ! run_as_root install -m 0755 -o root -g root -- "$SING_BOX_BACKUP" "$SING_BOX_BIN"; then
        return 1
    fi

    run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
}

update_sing_box() {
    local latest
    local installed
    local was_active=0

    echo
    echo -e "${yellow}更新 ${APP_NAME} 到官方最新稳定版${none}"
    echo "----------------------------------------------------------------"

    if ! require_root || ! ensure_systemd; then
        return 1
    fi
    if [[ ! -x "$SING_BOX_BIN" ]]; then
        if [[ -n "$(get_sing_box_bin)" ]]; then
            warn "检测到非本脚本安装的 ${APP_NAME}，未执行更新。"
        else
            warn "${APP_NAME} 尚未安装，请先使用「安装」功能。"
        fi
        return 1
    fi

    if ! latest=$(get_latest_version); then
        warn "无法获取 ${APP_NAME} 官方最新稳定版本，请检查网络后重试。"
        return 1
    fi
    installed=$(get_installed_version 2>/dev/null || true)
    if [[ "${installed#v}" == "${latest#v}" ]]; then
        notice "当前已是最新稳定版 ${latest}，无需更新。"
        return 0
    fi

    if ! prepare_release "$latest"; then
        return 1
    fi

    if [[ -f "$CONFIG_FILE" ]] && ! validate_config_with "$DOWNLOADED_BIN"; then
        warn "现有配置无法通过新版本校验，已取消更新。"
        return 1
    fi

    if ! ensure_config_ready; then
        return 1
    fi
    if ! validate_config_with "$DOWNLOADED_BIN"; then
        warn "配置文件校验失败，已取消更新。"
        return 1
    fi
    if ! install_service_unit; then
        return 1
    fi

    if is_service_active; then
        was_active=1
    fi

    if ! run_as_root cp -p -- "$SING_BOX_BIN" "$SING_BOX_BACKUP"; then
        warn "备份当前版本失败，已取消更新。"
        return 1
    fi
    if ! install_binary "$DOWNLOADED_BIN"; then
        return 1
    fi

    if [[ "$was_active" -eq 1 ]]; then
        if ! run_as_root systemctl restart "$SERVICE_NAME"; then
            if restore_backup_binary; then
                warn "新版本启动失败，已恢复旧版本 ${installed}。"
            else
                warn "新版本启动失败，旧版本恢复失败，请手动处理。"
            fi
            show_service_failure
            return 1
        fi

        sleep 1
        if ! is_service_active; then
            if restore_backup_binary; then
                warn "新版本未正常运行，已恢复旧版本 ${installed}。"
            else
                warn "新版本未正常运行，旧版本恢复失败，请手动处理。"
            fi
            show_service_failure
            return 1
        fi

        ok "${APP_NAME} 已更新到 ${DOWNLOADED_VERSION} 并完成重启。"
    else
        notice "服务当前处于停止状态，${APP_NAME} 已更新到 ${DOWNLOADED_VERSION}，未自动启动。"
    fi

    notice "旧版本备份位于 ${SING_BOX_BACKUP}"
}

stop_sing_box() {
    echo
    echo -e "${yellow}停止 ${APP_NAME}${none}"
    echo "----------------------------------------------------------------"

    if ! require_root; then
        return 1
    fi
    if [[ -z "$(get_sing_box_bin)" ]]; then
        warn "${APP_NAME} 尚未安装。"
        return 1
    fi
    if ! is_service_active; then
        notice "${APP_NAME} 当前未运行。"
        return 0
    fi

    if ! run_as_root systemctl stop "$SERVICE_NAME"; then
        warn "停止 ${SERVICE_NAME} 失败。"
        return 1
    fi

    sleep 1
    if is_service_active; then
        warn "${APP_NAME} 停止后仍在运行。"
        return 1
    fi

    ok "${APP_NAME} 已停止。"
}

restart_sing_box() {
    local binary

    echo
    echo -e "${yellow}重启 ${APP_NAME}${none}"
    echo "----------------------------------------------------------------"

    if ! require_root || ! ensure_systemd; then
        return 1
    fi

    binary=$(get_sing_box_bin)
    if [[ -z "$binary" ]]; then
        warn "${APP_NAME} 尚未安装。"
        return 1
    fi
    if ! systemctl cat "$SERVICE_NAME" >/dev/null 2>&1; then
        warn "未找到 ${SERVICE_NAME} systemd 服务。"
        return 1
    fi
    if ! validate_config_with "$binary"; then
        warn "配置校验失败，未重启服务。"
        return 1
    fi

    if ! run_as_root systemctl restart "$SERVICE_NAME"; then
        warn "${APP_NAME} 重启失败。"
        show_service_failure
        return 1
    fi

    sleep 1
    if ! is_service_active; then
        warn "${APP_NAME} 重启后未正常运行。"
        show_service_failure
        return 1
    fi

    ok "${APP_NAME} 已重启并正常运行。"
}

uninstall_sing_box() {
    local answer
    local remove_config
    local managed=0

    echo
    echo -e "${yellow}卸载 ${APP_NAME}${none}"
    echo "----------------------------------------------------------------"

    if ! require_root; then
        return 1
    fi

    if [[ -x "$SING_BOX_BIN" || -f "$SERVICE_FILE" ]]; then
        managed=1
    fi

    if [[ "$managed" -eq 0 ]]; then
        if [[ -n "$(get_sing_box_bin)" ]]; then
            warn "检测到非本脚本安装的 ${APP_NAME}，为避免破坏系统包，未执行卸载。"
        else
            notice "未检测到由本脚本安装的 ${APP_NAME}。"
        fi
        return 1
    fi

    read -rp "确认卸载 ${APP_NAME}? [y/N]: " answer || return 1
    if ! answer_is_yes "$answer"; then
        echo "已取消卸载。"
        return 0
    fi

    echo
    notice "卸载默认会同时永久删除配置 ${CONFIG_DIR} 和运行数据 ${STATE_DIR}。"
    while :; do
        read -rp "二次确认：继续卸载并删除配置和运行数据? [Y/n]: " remove_config || return 1
        if answer_is_yes_or_empty "$remove_config"; then
            remove_config=1
            break
        fi
        if answer_is_no "$remove_config"; then
            remove_config=0
            break
        fi
        error
    done

    if is_service_active; then
        if ! run_as_root systemctl stop "$SERVICE_NAME"; then
            warn "停止 ${SERVICE_NAME} 失败，已取消卸载。"
            return 1
        fi
    fi
    run_as_root systemctl disable "$SERVICE_NAME" >/dev/null 2>&1 || true

    if [[ -e "$SERVICE_BACKUP" ]]; then
        if ! run_as_root mv -f -- "$SERVICE_BACKUP" "$SERVICE_FILE"; then
            warn "恢复原 systemd 服务文件失败。"
            return 1
        fi
    else
        run_as_root rm -f -- "$SERVICE_FILE" || {
            warn "删除 systemd 服务文件失败。"
            return 1
        }
    fi

    run_as_root rm -f -- "$SING_BOX_BIN" "$SING_BOX_BACKUP" || {
        warn "删除 ${APP_NAME} 二进制失败。"
        return 1
    }

    if [[ "$remove_config" -eq 1 ]]; then
        run_as_root rm -rf -- "$CONFIG_DIR" "$STATE_DIR" || {
            warn "删除配置或运行数据失败。"
            return 1
        }
        if id -u "$SERVICE_USER" >/dev/null 2>&1; then
            run_as_root userdel "$SERVICE_USER" >/dev/null 2>&1 || warn "删除服务用户失败。"
        fi
        if getent group "$SERVICE_GROUP" >/dev/null 2>&1; then
            run_as_root groupdel "$SERVICE_GROUP" >/dev/null 2>&1 || warn "删除服务用户组失败。"
        fi
    fi

    run_as_root systemctl daemon-reload || true
    run_as_root systemctl reset-failed "$SERVICE_NAME" >/dev/null 2>&1 || true

    ok "${APP_NAME} 已卸载。"
    if [[ "$remove_config" -eq 0 ]]; then
        notice "已保留配置目录 ${CONFIG_DIR} 和运行数据 ${STATE_DIR}。"
    else
        notice "Cloudflare 中的节点 A 记录和 Origin Rules 不会自动删除，请按需清理。"
    fi

    if [[ -n "$(get_sing_box_bin)" ]]; then
        notice "系统中仍检测到其他 ${APP_NAME} 安装，请按需手动处理。"
    fi
}

manage_sing_box_menu() {
    local choice

    while :; do
        clear_screen
        echo "请选择 ${APP_NAME} 管理功能:"
        echo "  1. 安装"
        echo "  2. 更新"
        echo "  3. 停止"
        echo "  4. 重启"
        echo "  5. 卸载"
        echo "  6. 返回上级菜单"
        read -rp "请输入选项 [1-6]: " choice || return 0

        case "$choice" in
        1)
            install_sing_box
            ;;
        2)
            update_sing_box
            ;;
        3)
            stop_sing_box
            ;;
        4)
            restart_sing_box
            ;;
        5)
            uninstall_sing_box
            ;;
        6)
            return 0
            ;;
        *)
            error
            ;;
        esac

        echo
        pause
    done
}

print_certificate_groups() {
    local rows
    local tag
    local base
    local email
    local data_directory
    local references
    local count=0

    rows=$(config_tool list-certs 2>/dev/null || true)
    if [[ -z "$rows" ]]; then
        notice "尚未配置 ACME 证书组。"
        return 1
    fi

    echo "---------- ACME 证书组 ----------"
    while IFS=$'\t' read -r tag base email data_directory references; do
        [[ -n "$tag" ]] || continue
        count=$((count + 1))
        echo "${count}. ${tag}"
        echo "   域名：*.${base}"
        echo "   邮箱：${email:--}"
        echo "   数据目录：${data_directory:--}"
        echo "   引用节点：${references:-无}"
    done <<<"$rows"
    echo "----------------------------------"
}

choose_certificate_group() {
    local rows
    local tag
    local base
    local email
    local data_directory
    local references
    local count=0
    local choice
    local index
    local -a tags=()
    local -a bases=()

    rows=$(config_tool list-certs 2>/dev/null || true)
    if [[ -z "$rows" ]]; then
        notice "尚未配置证书组，先创建一个泛域名证书组。"
        add_certificate_group || return 1
        [[ -n "$SELECTED_CERT_TAG" && -n "$SELECTED_CERT_BASE" ]]
        return
    fi

    while IFS=$'\t' read -r tag base email data_directory references; do
        [[ -n "$tag" ]] || continue
        count=$((count + 1))
        tags+=("$tag")
        bases+=("$base")
    done <<<"$rows"

    if [[ "$count" -eq 1 ]]; then
        SELECTED_CERT_TAG="${tags[0]}"
        SELECTED_CERT_BASE="${bases[0]}"
        notice "使用证书组 ${SELECTED_CERT_TAG}（*.${SELECTED_CERT_BASE}）"
        return 0
    fi

    print_certificate_groups
    read -rp "请选择证书组 [1-${count}]: " choice || return 1
    if [[ ! "$choice" =~ ^[0-9]+$ ]] || ((choice < 1 || choice > count)); then
        warn "无效的证书组选择。"
        return 1
    fi
    index=$((choice - 1))
    SELECTED_CERT_TAG="${tags[$index]}"
    SELECTED_CERT_BASE="${bases[$index]}"
}

add_certificate_group() {
    local base_domain
    local token
    local token_hint=""
    local email
    local default_email
    local existing_email=""
    local existing_token=""
    local tag
    local existing_tag=""
    local data_directory
    local patch_file
    echo
    echo -e "${yellow}添加或更新泛域名证书组${none}"
    echo "----------------------------------------------------------------"

    if ! require_root || ! ensure_systemd; then
        return 1
    fi
    if [[ ! -x "$SING_BOX_BIN" ]]; then
        warn "${APP_NAME} 尚未安装，请先安装。"
        return 1
    fi
    if ! "$SING_BOX_BIN" version 2>/dev/null | grep -q 'with_acme'; then
        warn "当前 ${APP_NAME} 二进制未启用 with_acme，无法使用内置证书申请。"
        return 1
    fi
    if ! systemctl cat "$SERVICE_NAME" >/dev/null 2>&1; then
        warn "未找到 ${SERVICE_NAME} systemd 服务，请重新安装。"
        return 1
    fi
    if ! ensure_config_ready; then
        return 1
    fi
    if ! ensure_python3; then
        return 1
    fi

    base_domain=$(read_required_input "请输入 Cloudflare 根域名（例如 example.com）: ") || return 1
    if ! is_valid_domain_name "$base_domain"; then
        warn "根域名格式无效。"
        return 1
    fi
    base_domain="${base_domain,,}"

    existing_tag=$(config_tool cert-tag-by-base "$base_domain" 2>/dev/null || true)
    if [[ -n "$existing_tag" ]]; then
        tag="$existing_tag"
        existing_email=$(config_tool cert-email "$tag" 2>/dev/null || true)
        existing_token=$(config_tool cert-token "$tag" 2>/dev/null || true)
        token_hint="（留空保留现有 Token）"
        notice "检测到现有证书组 ${tag}，将更新该证书组。"
    else
        tag="acme-$(printf '%s' "$base_domain" | tr '.' '-')"
    fi

    notice "Cloudflare API Token 需要 Zone:Read、DNS:Edit；VLESS WS TLS 还需 Origin Write（Origin Rules）。"
    read -rsp "请输入 Cloudflare API Token${token_hint}: " token || return 1
    echo
    [[ -n "$token" ]] || token="$existing_token"
    if [[ ! "$token" =~ ^[A-Za-z0-9_-]{20,}$ ]]; then
        warn "Cloudflare API Token 格式无效或为空。"
        return 1
    fi

    if [[ -n "$existing_email" ]]; then
        default_email="$existing_email"
    else
        default_email=$(generate_random_email "$base_domain") || {
            warn "生成随机 ACME 邮箱失败。"
            return 1
        }
    fi
    read -rp "ACME 邮箱 [${default_email}]: " email || return 1
    email="${email:-$default_email}"
    if ! is_valid_email "$email"; then
        warn "ACME 邮箱格式无效。"
        return 1
    fi

    notice "正在验证 Cloudflare Zone 和 API Token..."
    if ! cloudflare_tool check-zone "$token" "$base_domain" >/dev/null; then
        warn "Cloudflare Zone 或 API Token 校验失败。"
        return 1
    fi
    ok "Cloudflare Zone 校验通过。"

    data_directory="${ACME_ROOT}/${tag}"
    if ! run_as_root install -d -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0750 \
        "$ACME_ROOT" "$data_directory"; then
        warn "创建 ACME 数据目录失败。"
        return 1
    fi

    patch_file=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.cert.XXXXXX") || return 1
    cat >"$patch_file" <<EOF
{
  "type": "acme",
  "tag": "${tag}",
  "domain": [
    "*.${base_domain}"
  ],
  "data_directory": "${data_directory}",
  "email": "${email}",
  "provider": "letsencrypt",
  "dns01_challenge": {
    "provider": "cloudflare",
    "api_token": "${token}"
  }
}
EOF

    if ! backup_config_once; then
        rm -f -- "$patch_file"
        warn "备份配置失败。"
        return 1
    fi
    if ! config_tool upsert-cert "$patch_file"; then
        rm -f -- "$patch_file"
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        return 1
    fi
    rm -f -- "$patch_file"

    if ! ensure_config_access; then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        return 1
    fi
    if ! validate_config_with "$SING_BOX_BIN"; then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        warn "证书组配置校验失败，已恢复原配置。"
        return 1
    fi

    if is_service_active; then
        if ! run_as_root systemctl restart "$SERVICE_NAME"; then
            restore_config_backup "$CONFIG_BACKUP_FILE" || true
            run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
            warn "服务重启失败，已恢复原证书组配置。"
            return 1
        fi
        sleep 1
        if ! is_service_active; then
            restore_config_backup "$CONFIG_BACKUP_FILE" || true
            run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
            warn "服务未正常运行，已恢复原证书组配置。"
            show_service_failure
            return 1
        fi
    fi

    SELECTED_CERT_TAG="$tag"
    SELECTED_CERT_BASE="$base_domain"
    ok "证书组 ${tag} 已保存：*.${base_domain}"
    notice "ACME 邮箱：${email}"
    notice "该证书会在首个引用它的 TLS 节点启动时自动申请，并由核心自动续期。"
}

delete_certificate_group() {
    local rows
    local tag
    local base
    local email
    local data_directory
    local references
    local count=0
    local choice
    local index
    local selected_tag=""
    local answer
    local -a pending_fields=()
    local pending_tag=""
    local pending_provider=""
    local -a tags=()
    local -a bases=()

    echo
    echo -e "${yellow}删除证书组${none}"
    echo "----------------------------------------------------------------"

    if ! require_root || ! ensure_systemd; then
        return 1
    fi
    rows=$(config_tool list-certs 2>/dev/null || true)
    if [[ -z "$rows" ]]; then
        notice "没有可删除的证书组。"
        return 1
    fi

    while IFS=$'\t' read -r tag base email data_directory references; do
        [[ -n "$tag" ]] || continue
        count=$((count + 1))
        tags+=("$tag")
        bases+=("$base")
        echo "${count}. ${tag}（*.${base}，引用：${references:-无}）"
    done <<<"$rows"

    read -rp "请选择要删除的证书组 [1-${count}]: " choice || return 1
    if [[ ! "$choice" =~ ^[0-9]+$ ]] || ((choice < 1 || choice > count)); then
        warn "无效选择。"
        return 1
    fi
    index=$((choice - 1))
    selected_tag="${tags[$index]}"
    while IFS=$'\t' read -r -a pending_fields; do
        pending_tag="${pending_fields[0]:-}"
        pending_provider="${pending_fields[3]:-}"
        [[ -n "$pending_tag" ]] || continue
        if [[ "$pending_provider" == "$selected_tag" ]]; then
            warn "证书组 ${selected_tag} 仍被待清理节点 ${pending_tag} 使用。"
            warn "请先在节点管理中完成 Cloudflare 资源清理。"
            return 1
        fi
    done <<<"$(node_state_tool list-pending 2>/dev/null || true)"

    read -rp "确认删除证书组 ${selected_tag}? [y/N]: " answer || return 1
    if ! answer_is_yes "$answer"; then
        echo "已取消。"
        return 0
    fi

    if ! backup_config_once; then
        warn "备份配置失败。"
        return 1
    fi
    if ! config_tool delete-cert "$selected_tag"; then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        return 1
    fi
    if ! ensure_config_access; then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        return 1
    fi
    if ! validate_config_with "$SING_BOX_BIN"; then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        warn "配置校验失败，已恢复原配置。"
        return 1
    fi

    if is_service_active; then
        if ! run_as_root systemctl restart "$SERVICE_NAME"; then
            restore_config_backup "$CONFIG_BACKUP_FILE" || true
            run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
            warn "服务重启失败，已恢复证书组配置。"
            return 1
        fi
        sleep 1
        if ! is_service_active; then
            restore_config_backup "$CONFIG_BACKUP_FILE" || true
            run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
            warn "服务未正常运行，已恢复证书组配置。"
            show_service_failure
            return 1
        fi
    fi

    ok "证书组 ${selected_tag} 已删除。"
    notice "ACME 缓存目录未删除，可在 ${ACME_ROOT} 中手动清理。"
    notice "Cloudflare 中已有的节点 A 记录和 Origin Rules 不会自动删除。"
}

show_acme_logs() {
    local logs

    echo
    echo -e "${yellow}ACME 状态与日志${none}"
    echo "----------------------------------------------------------------"

    if ! require_root; then
        return 1
    fi
    if ! command -v journalctl >/dev/null 2>&1; then
        warn "系统没有 journalctl，无法读取 ACME 日志。"
        return 1
    fi

    logs=$(run_as_root journalctl -u "$SERVICE_NAME" -n 200 --no-pager 2>/dev/null |
        grep -Ei 'acme|certificate|certmagic|tls|error|warn' |
        tail -n 80 || true)
    if [[ -n "$logs" ]]; then
        printf '%s\n' "$logs"
    else
        notice "日志中没有找到 ACME 或证书相关记录。"
    fi
    notice "证书续期由 ${APP_NAME} 自动完成，不需要单独配置 cron 或外部程序。"
}

check_certificate_status() {
    local rows
    local tag
    local base_domain
    local email
    local data_directory
    local references
    local result
    local found=0

    echo
    echo -e "${yellow}证书签发状态${none}"
    echo "----------------------------------------------------------------"

    if ! require_root; then
        return 1
    fi
    if ! ensure_python3; then
        return 1
    fi
    rows=$(config_tool list-certs 2>/dev/null || true)
    if [[ -z "$rows" ]]; then
        notice "尚未配置 ACME 证书组。"
        return 1
    fi

    while IFS=$'\t' read -r tag base_domain email data_directory references; do
        [[ -n "$tag" ]] || continue
        found=1
        if result=$(certificate_cache_check "$data_directory" "health.${base_domain}" "$base_domain"); then
            ok "${tag}：已签发，到期时间 $(printf '%s' "$result" | cut -f3)"
        else
            warn "${tag}：未在缓存中找到有效证书（可能尚未签发、正在续期或缓存路径不同）。"
        fi
        echo "  域名：*.${base_domain}"
        echo "  引用节点：${references:-无}"
    done <<<"$rows"

    [[ "$found" -eq 1 ]] || notice "没有可检查的证书组。"
}

certificate_management_menu() {
    local choice

    while :; do
        clear_screen
        echo "请选择证书管理功能:"
        echo "证书申请和续期由 ${APP_NAME} 内置 ACME 自动处理。"
        echo
        echo "  1. 添加或更新泛域名证书组"
        echo "  2. 查看证书组"
        echo "  3. 删除证书组"
        echo "  4. 查看 ACME 状态与日志"
        echo "  5. 检查证书签发状态"
        echo "  6. 返回上级菜单"
        read -rp "请输入选项 [1-6]: " choice || return 0

        case "$choice" in
        1)
            add_certificate_group
            ;;
        2)
            print_certificate_groups
            ;;
        3)
            delete_certificate_group
            ;;
        4)
            show_acme_logs
            ;;
        5)
            check_certificate_status
            ;;
        6)
            return 0
            ;;
        *)
            error
            ;;
        esac

        echo
        pause
    done
}

print_node_list() {
    local rows
    local tag
    local node_type
    local port
    local network
    local domain
    local provider
    local preferred
    local has_uri
    local count=0

    if ! require_root; then
        return 1
    fi
    rows=$(config_tool list-inbounds 2>/dev/null || true)
    if [[ -z "$rows" ]]; then
        notice "当前没有已创建的节点。"
        return 1
    fi

    echo "---------- 当前节点 ----------"
    while IFS=$'\t' read -r tag node_type port network domain provider; do
        [[ -n "$tag" ]] || continue
        count=$((count + 1))
        preferred=$(node_state_tool get-field "$tag" "preferred_domain" 2>/dev/null || true)
        has_uri=$(node_state_tool has-uri "$tag" 2>/dev/null || true)
        echo "${count}. ${tag}"
        echo "   类型：${node_type}"
        echo "   端口：${port}/${network^^}"
        echo "   域名：${domain:--}"
        echo "   证书组：${provider:--}"
        echo "   优选域名：${preferred:-无}"
        echo "   分享 URI：$([[ "$has_uri" == "yes" ]] && echo 已保存 || echo 未保存)"
    done <<<"$rows"
    local pending_count
    pending_count=$(node_state_tool list-pending 2>/dev/null | wc -l)
    if [[ "$pending_count" -gt 0 ]]; then
        notice "另有 ${pending_count} 条待清理的 Cloudflare 资源，请使用「重试待清理资源」。"
    fi
    echo "------------------------------"
}

select_node_tag() {
    local rows
    local tag
    local node_type
    local port
    local network
    local domain
    local provider
    local count=0
    local choice
    local index
    local -a tags=()

    rows=$(config_tool list-inbounds 2>/dev/null || true)
    if [[ -z "$rows" ]]; then
        notice "当前没有已创建的节点。"
        return 1
    fi
    while IFS=$'\t' read -r tag node_type port network domain provider; do
        [[ -n "$tag" ]] || continue
        count=$((count + 1))
        tags+=("$tag")
        echo "${count}. ${tag}（${node_type}，${port}/${network^^}）"
    done <<<"$rows"
    read -rp "请选择节点 [1-${count}]: " choice || return 1
    if [[ ! "$choice" =~ ^[0-9]+$ ]] || ((choice < 1 || choice > count)); then
        warn "无效选择。"
        return 1
    fi
    index=$((choice - 1))
    SELECTED_NODE_TAG="${tags[$index]}"
}

show_node_uri() {
    local uri

    echo
    echo -e "${yellow}查看节点分享 URI${none}"
    echo "----------------------------------------------------------------"

    if ! require_root; then
        return 1
    fi
    select_node_tag || return 1
    uri=$(node_state_tool get-uri "$SELECTED_NODE_TAG" 2>/dev/null || true)
    if [[ -z "$uri" ]]; then
        warn "节点 ${SELECTED_NODE_TAG} 没有保存分享 URI。"
        warn "旧版本创建的节点可能没有状态记录；重新生成节点会更换凭据。"
        return 1
    fi
    echo
    echo -e "${green}${uri}${none}"
}

remove_inbound_with_restart() {
    local tag="$1"

    if ! backup_config_once; then
        warn "备份当前配置失败。"
        return 1
    fi
    if ! config_tool delete-inbound "$tag"; then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        return 1
    fi
    if ! ensure_config_access; then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        return 1
    fi
    if ! validate_config_with "$SING_BOX_BIN"; then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        warn "删除节点后的配置校验失败，已恢复原配置。"
        return 1
    fi

    if is_service_active; then
        if ! run_as_root systemctl restart "$SERVICE_NAME"; then
            restore_config_backup "$CONFIG_BACKUP_FILE" || true
            run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
            warn "删除节点后重启服务失败，已恢复原配置。"
            return 1
        fi
        sleep 1
        if ! is_service_active; then
            restore_config_backup "$CONFIG_BACKUP_FILE" || true
            run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
            warn "删除节点后服务未正常运行，已恢复原配置。"
            show_service_failure
            return 1
        fi
    fi
    LAST_CONFIG_BACKUP="$CONFIG_BACKUP_FILE"
}

delete_node() {
    local tag
    local node_type
    local port
    local network
    local domain
    local provider
    local base_domain=""
    local state_base_domain=""
    local record_id=""
    local proxied="false"
    local origin_rule_ok="0"
    local origin_rule_id=""
    local origin_rule_port="0"
    local preferred_domain=""
    local uri=""
    local answer
    local cleanup_needed=0

    echo
    echo -e "${yellow}删除节点${none}"
    echo "----------------------------------------------------------------"

    if ! require_root || ! ensure_systemd; then
        return 1
    fi
    select_node_tag || return 1
    tag="$SELECTED_NODE_TAG"
    IFS=$'\t' read -r tag node_type port network domain provider \
        <<<"$(config_tool inbound-info "$tag" 2>/dev/null || true)"
    if [[ -z "$node_type" ]]; then
        warn "读取节点信息失败。"
        return 1
    fi

    if [[ -n "$provider" ]]; then
        base_domain=$(config_tool cert-base "$provider" 2>/dev/null || true)
    fi
    state_base_domain=$(node_state_tool get-field "$tag" "base_domain" 2>/dev/null || true)
    [[ -n "$state_base_domain" ]] && base_domain="$state_base_domain"
    record_id=$(node_state_tool get-field "$tag" "record_id" 2>/dev/null || true)
    proxied=$(node_state_tool get-field "$tag" "proxied" 2>/dev/null || true)
    origin_rule_ok=$(node_state_tool get-field "$tag" "origin_rule_ok" 2>/dev/null || true)
    origin_rule_id=$(node_state_tool get-field "$tag" "origin_rule_id" 2>/dev/null || true)
    origin_rule_port=$(node_state_tool get-field "$tag" "origin_rule_port" 2>/dev/null || true)
    preferred_domain=$(node_state_tool get-field "$tag" "preferred_domain" 2>/dev/null || true)
    uri=$(node_state_tool get-uri "$tag" 2>/dev/null || true)
    if [[ -z "$proxied" ]]; then
        if [[ "$tag" == "vless-ws-tls" ]]; then
            proxied="true"
        else
            proxied="false"
        fi
    fi
    case "$origin_rule_ok" in
    true | 1) origin_rule_ok="1" ;;
    *) origin_rule_ok="0" ;;
    esac
    [[ -n "$origin_rule_port" ]] || origin_rule_port="0"

    read -rp "确认删除节点 ${tag}? 删除会重启服务并中断其他节点连接 [y/N]: " answer || return 1
    if ! answer_is_yes "$answer"; then
        echo "已取消。"
        return 0
    fi

    if ! remove_inbound_with_restart "$tag"; then
        return 1
    fi

    if [[ -n "$provider" && -n "$base_domain" && -n "$domain" ]]; then
        cleanup_needed=1
        save_node_state "$tag" "$node_type" "$domain" "$port" "$network" \
            "$provider" "$base_domain" "$record_id" \
            "$([[ "$proxied" == "true" ]] && echo yes || echo no)" \
            "$origin_rule_ok" "$origin_rule_id" "$origin_rule_port" \
            "$preferred_domain" "$uri" "yes" || true
    fi

    if [[ "$cleanup_needed" -eq 1 ]]; then
        if cleanup_cloudflare_node_resources \
            "$provider" "$base_domain" "$domain" "$record_id" \
            "$([[ "$proxied" == "true" ]] && echo yes || echo no)"; then
            node_state_tool delete "$tag" >/dev/null 2>&1 || true
            ok "节点 ${tag} 及其 Cloudflare A 记录/Origin Rule 已删除。"
        else
            warn "节点 ${tag} 已从本地配置删除，但 Cloudflare 资源清理未完成。"
            warn "可在节点管理中执行「重试待清理资源」。"
        fi
    else
        node_state_tool delete "$tag" >/dev/null 2>&1 || true
        ok "节点 ${tag} 已删除。"
    fi
}

retry_pending_cleanup() {
    local rows
    local tag
    local node_type
    local domain
    local provider
    local base_domain
    local record_id
    local proxied
    local answer
    local count=0
    local failed=0

    echo
    echo -e "${yellow}重试待清理的 Cloudflare 资源${none}"
    echo "----------------------------------------------------------------"

    if ! require_root; then
        return 1
    fi
    rows=$(node_state_tool list-pending 2>/dev/null || true)
    if [[ -z "$rows" ]]; then
        notice "没有待清理的节点资源。"
        return 0
    fi
    while IFS=$'\t' read -r tag node_type domain provider base_domain record_id proxied; do
        [[ -n "$tag" ]] || continue
        count=$((count + 1))
        echo "${count}. ${tag}：${domain}（证书组：${provider:--}）"
    done <<<"$rows"
    read -rp "是否重试清理以上全部资源? [y/N]: " answer || return 1
    if ! answer_is_yes "$answer"; then
        echo "已取消。"
        return 0
    fi

    while IFS=$'\t' read -r tag node_type domain provider base_domain record_id proxied; do
        [[ -n "$tag" ]] || continue
        if [[ "$(config_tool has-inbound "$tag" 2>/dev/null || true)" == "yes" ]]; then
            warn "${tag}：本地节点仍然存在，跳过资源清理。"
            failed=1
            continue
        fi
        if [[ -z "$provider" || -z "$base_domain" || -z "$domain" ]]; then
            node_state_tool delete "$tag" >/dev/null 2>&1 || true
            ok "${tag}：没有可清理的 Cloudflare 信息，已移除状态。"
            continue
        fi
        if cleanup_cloudflare_node_resources \
            "$provider" "$base_domain" "$domain" "$record_id" \
            "$([[ "$proxied" == "true" ]] && echo yes || echo no)"; then
            node_state_tool delete "$tag" >/dev/null 2>&1 || true
            ok "${tag}：Cloudflare 资源已清理。"
        else
            warn "${tag}：清理仍未完成。"
            failed=1
        fi
    done <<<"$rows"
    return "$failed"
}

node_management_menu() {
    local choice

    while :; do
        clear_screen
        echo "请选择节点管理功能:"
        echo "  1. 查看节点"
        echo "  2. 查看分享 URI"
        echo "  3. 删除节点"
        echo "  4. 重试待清理资源"
        echo "  5. 返回上级菜单"
        read -rp "请输入选项 [1-5]: " choice || return 0

        case "$choice" in
        1) print_node_list ;;
        2) show_node_uri ;;
        3) delete_node ;;
        4) retry_pending_cleanup ;;
        5) return 0 ;;
        *) error ;;
        esac

        echo
        pause
    done
}

backup_config_once() {
    local config_name

    if ! run_as_root install -m 0600 -o root -g root -- "$CONFIG_FILE" "$CONFIG_BACKUP_FILE"; then
        return 1
    fi
    config_name=$(basename "$CONFIG_FILE")
    run_as_root find "$CONFIG_DIR" -maxdepth 1 -type f \
        -name "${config_name}.sb.bak.*" -delete >/dev/null 2>&1 || true
}

restore_config_backup() {
    local backup_file="$1"

    if [[ -z "$backup_file" || ! -f "$backup_file" ]]; then
        return 1
    fi
    if ! run_as_root install -m 0640 -o root -g "$SERVICE_GROUP" \
        -- "$backup_file" "$CONFIG_FILE"; then
        return 1
    fi
    ensure_config_access
}

apply_inbound_patch() {
    local patch_file="$1"
    local was_active=0

    if ! backup_config_once; then
        warn "备份当前配置失败，已取消节点生成。"
        return 1
    fi

    if ! merge_inbound_config "$patch_file"; then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        return 1
    fi
    if ! ensure_config_access; then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        return 1
    fi
    if ! validate_config_with "$SING_BOX_BIN"; then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        warn "新配置校验失败，已恢复原配置。"
        return 1
    fi

    if is_service_active; then
        was_active=1
    fi
    run_as_root systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true

    if ! run_as_root systemctl restart "$SERVICE_NAME"; then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        if [[ "$was_active" -eq 1 ]]; then
            run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
        else
            run_as_root systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
        fi
        warn "重启 ${APP_NAME} 失败，已恢复原配置。"
        show_service_failure
        return 1
    fi

    sleep 1
    if ! is_service_active; then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        if [[ "$was_active" -eq 1 ]]; then
            run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
        else
            run_as_root systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
        fi
        warn "${APP_NAME} 未正常运行，已恢复原配置。"
        show_service_failure
        return 1
    fi

    LAST_CONFIG_BACKUP="$CONFIG_BACKUP_FILE"
}

prepare_tls_node_context() {
    local node_tag="$1"
    local proxied="${2:-no}"
    local origin_port="${3:-}"
    local token
    local existing_domain
    local candidate
    local label
    local detected_ip
    local public_ip
    local in_use
    local record_exists
    local dns_result
    local dns_status
    local -a dns_fields=()
    local origin_rule_result
    local origin_rule_id

    TLS_NODE_RECORD_ID=""
    TLS_NODE_ORIGIN_RULE_ID=""
    TLS_NODE_PREVIOUS_DOMAIN=""
    TLS_NODE_PROXIED="$proxied"
    TLS_NODE_ORIGIN_PORT="$origin_port"
    TLS_NODE_TAG="$node_tag"

    if ! require_root || ! ensure_systemd; then
        return 1
    fi
    if [[ ! -x "$SING_BOX_BIN" ]]; then
        warn "${APP_NAME} 尚未由本脚本安装，请先使用「管理 ${APP_NAME}」→「安装」。"
        return 1
    fi
    if ! systemctl cat "$SERVICE_NAME" >/dev/null 2>&1; then
        warn "未找到 ${SERVICE_NAME} systemd 服务，请重新安装。"
        return 1
    fi
    if ! ensure_config_ready; then
        return 1
    fi
    if ! ensure_python3; then
        return 1
    fi

    choose_certificate_group || return 1
    if [[ -z "$SELECTED_CERT_TAG" || -z "$SELECTED_CERT_BASE" ]]; then
        warn "没有可用的证书组。"
        return 1
    fi
    if ! is_valid_domain_name "$SELECTED_CERT_BASE"; then
        warn "证书组根域名格式无效。"
        return 1
    fi
    if [[ ! "$SELECTED_CERT_TAG" =~ ^[A-Za-z0-9._-]+$ ]]; then
        warn "证书组标签包含不支持的字符。"
        return 1
    fi
    if [[ "$(config_tool cert-wildcard "$SELECTED_CERT_TAG" 2>/dev/null || true)" != "yes" ]]; then
        warn "证书组 ${SELECTED_CERT_TAG} 不是泛域名证书，无法用于随机子域名。"
        return 1
    fi

    token=$(config_tool cert-token "$SELECTED_CERT_TAG" 2>/dev/null || true)
    if [[ -z "$token" ]]; then
        warn "证书组 ${SELECTED_CERT_TAG} 缺少 Cloudflare API Token。"
        return 1
    fi
    if [[ "$proxied" == "yes" ]]; then
        if [[ -z "$origin_port" ]] || ! validate_port "$origin_port"; then
            warn "启用 Cloudflare Proxy 时必须提供有效的回源端口。"
            return 1
        fi
    fi

    existing_domain=$(config_tool node-domain "$node_tag" 2>/dev/null || true)
    if [[ -z "$existing_domain" &&
        "$(node_state_tool get-field "$node_tag" "cleanup_pending" 2>/dev/null || true)" == "true" ]]; then
        warn "节点 ${node_tag} 存在待清理的 Cloudflare 资源。"
        warn "请先在节点管理中执行「重试待清理资源」，再重新创建节点。"
        return 1
    fi
    TLS_NODE_PREVIOUS_DOMAIN="$existing_domain"
    if [[ -n "$existing_domain" && "$existing_domain" == *."$SELECTED_CERT_BASE" ]] &&
        is_valid_domain_name "$existing_domain"; then
        TLS_NODE_DOMAIN="$existing_domain"
        notice "沿用节点 ${node_tag} 的现有域名 ${TLS_NODE_DOMAIN}"
    else
        if [[ -n "$existing_domain" ]]; then
            warn "节点 ${node_tag} 的现有域名 ${existing_domain} 不属于当前证书组。"
            warn "请先在节点管理中删除该节点，再使用新的证书组重新创建。"
            return 1
        fi
        TLS_NODE_DOMAIN=""
        for _ in 1 2 3 4 5 6; do
            label="x$(generate_random_hex 5)" || {
                warn "生成随机子域名失败。"
                return 1
            }
            candidate="${label}.${SELECTED_CERT_BASE}"
            in_use=$(config_tool domain-in-use "$candidate" 2>/dev/null || true)
            [[ "$in_use" == "yes" ]] && continue
            record_exists=$(cloudflare_tool record-exists "$token" "$SELECTED_CERT_BASE" "$candidate") || {
                warn "检查 Cloudflare DNS 记录失败。"
                return 1
            }
            if [[ "$record_exists" == "no" ]]; then
                TLS_NODE_DOMAIN="$candidate"
                break
            fi
        done
        if [[ -z "$TLS_NODE_DOMAIN" ]]; then
            warn "连续生成的随机子域名均已存在，请稍后重试。"
            return 1
        fi
        notice "节点 ${node_tag} 使用随机域名 ${TLS_NODE_DOMAIN}"
    fi

    if [[ -z "$TLS_NODE_PREVIOUS_DOMAIN" ]]; then
        save_node_state "$node_tag" "$node_tag" "$TLS_NODE_DOMAIN" "0" "tcp" \
            "$SELECTED_CERT_TAG" "$SELECTED_CERT_BASE" "" "$proxied" "0" "" \
            "$origin_port" "" "" "yes" || true
    fi

    detected_ip=$(get_default_public_ipv4 2>/dev/null || true)
    while :; do
        if [[ -n "$detected_ip" ]]; then
            read -rp "请输入解析到节点的公网 IPv4 [${detected_ip}]: " public_ip || return 1
            public_ip="${public_ip:-$detected_ip}"
        else
            read -rp "请输入解析到节点的公网 IPv4: " public_ip || return 1
        fi
        if is_public_ipv4 "$public_ip"; then
            break
        fi
        error
        warn "必须是有效的公网 IPv4 地址。"
    done
    LAST_PUBLIC_IPV4="$public_ip"

    TLS_NODE_ORIGIN_RULE_OK=0
    if [[ "$proxied" == "yes" ]]; then
        if origin_rule_result=$(cloudflare_tool ensure-origin-rule "$token" \
            "$SELECTED_CERT_BASE" "$TLS_NODE_DOMAIN" "$origin_port"); then
            TLS_NODE_ORIGIN_RULE_OK=1
            origin_rule_id=$(printf '%s\n' "$origin_rule_result" | cut -f4)
            TLS_NODE_ORIGIN_RULE_ID="$origin_rule_id"
            notice "Cloudflare Origin Rule 已确保：${TLS_NODE_DOMAIN}:443 -> ${origin_port}"
        else
            warn "Cloudflare Origin Rule 创建或更新失败；将继续创建节点。"
            warn "请稍后手动检查 Origin Write 权限，并为 ${TLS_NODE_DOMAIN} 配置 443 -> ${origin_port}。"
        fi
    fi

    if [[ "$proxied" == "yes" ]]; then
        notice "正在通过 Cloudflare API 写入已开启小黄云的 A 记录..."
    else
        notice "正在通过 Cloudflare API 写入 DNS-only A 记录..."
    fi
    dns_result=$(cloudflare_tool ensure-record "$token" \
        "$SELECTED_CERT_BASE" "$TLS_NODE_DOMAIN" "$public_ip" \
        "$DNS_PROPAGATION_TIMEOUT" "$DNS_INITIAL_DELAY" "$DNS_POLL_INTERVAL" \
        "$proxied") || {
        warn "Cloudflare A 记录创建或 DNS 生效等待失败。"
        return 1
    }
    IFS=$'\t' read -r -a dns_fields <<<"$dns_result"
    dns_status="${dns_fields[0]:-}"
    TLS_NODE_RECORD_ID="${dns_fields[3]:-}"
    if [[ "$dns_status" == "DNS_OK" ]]; then
        if [[ "$proxied" == "yes" ]]; then
            notice "Cloudflare 代理记录已验证：${TLS_NODE_DOMAIN}"
        else
            notice "DNS 解析已验证：${TLS_NODE_DOMAIN} -> ${public_ip}"
        fi
    else
        warn "A 记录已创建，但 ${DNS_PROPAGATION_TIMEOUT} 秒内 DNS 公共解析尚未确认。"
        warn "节点仍会继续生成；请在客户端连接前再次检查 ${TLS_NODE_DOMAIN} 的 A 记录。"
    fi
    TLS_NODE_CERT_TAG="$SELECTED_CERT_TAG"
    TLS_NODE_CERT_BASE="$SELECTED_CERT_BASE"
    if [[ -z "$TLS_NODE_PREVIOUS_DOMAIN" ]]; then
        save_node_state "$node_tag" "$node_tag" "$TLS_NODE_DOMAIN" "0" "tcp" \
            "$SELECTED_CERT_TAG" "$SELECTED_CERT_BASE" "$TLS_NODE_RECORD_ID" \
            "$TLS_NODE_PROXIED" "$TLS_NODE_ORIGIN_RULE_OK" "$TLS_NODE_ORIGIN_RULE_ID" \
            "$TLS_NODE_ORIGIN_PORT" "" "" "yes" || true
    fi
}

save_node_state() {
    local tag="$1"
    local node_type="$2"
    local domain="$3"
    local port="$4"
    local network="$5"
    local certificate_group="$6"
    local base_domain="$7"
    local record_id="$8"
    local proxied="$9"
    local origin_rule_ok="${10}"
    local origin_rule_id="${11}"
    local origin_rule_port="${12}"
    local preferred_domain="${13}"
    local uri="${14}"
    local cleanup_pending="${15:-no}"
    local patch_file
    local proxied_bool="false"
    local origin_rule_bool="false"
    local cleanup_bool="false"

    [[ "$proxied" == "yes" ]] && proxied_bool="true"
    [[ "$origin_rule_ok" -eq 1 ]] && origin_rule_bool="true"
    [[ "$cleanup_pending" == "yes" ]] && cleanup_bool="true"
    patch_file=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.state.XXXXXX") || return 1
    cat >"$patch_file" <<EOF
{
  "type": "${node_type}",
  "domain": "${domain}",
  "port": ${port:-0},
  "network": "${network}",
  "certificate_group": "${certificate_group}",
  "base_domain": "${base_domain}",
  "record_id": "${record_id}",
  "proxied": ${proxied_bool},
  "origin_rule_ok": ${origin_rule_bool},
  "origin_rule_id": "${origin_rule_id}",
  "origin_rule_port": ${origin_rule_port:-0},
  "preferred_domain": "${preferred_domain}",
  "uri": "${uri}",
  "cleanup_pending": ${cleanup_bool},
  "updated_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOF
    if ! node_state_tool upsert "$tag" "$patch_file"; then
        rm -f -- "$patch_file"
        warn "节点 ${tag} 已生成，但保存节点状态失败。"
        return 1
    fi
    rm -f -- "$patch_file"
}

cleanup_cloudflare_node_resources() {
    local certificate_group="$1"
    local base_domain="$2"
    local domain="$3"
    local record_id="$4"
    local proxied="$5"
    local token
    local failed=0

    [[ -n "$certificate_group" && -n "$base_domain" && -n "$domain" ]] || return 0
    token=$(config_tool cert-token "$certificate_group" 2>/dev/null || true)
    if [[ -z "$token" ]]; then
        warn "无法读取证书组 ${certificate_group} 的 Cloudflare Token，跳过资源清理。"
        return 1
    fi

    if [[ "$proxied" == "yes" ]]; then
        if ! cloudflare_tool delete-origin-rule "$token" "$base_domain" "$domain" >/dev/null; then
            warn "删除 ${domain} 的 Cloudflare Origin Rule 失败。"
            failed=1
        fi
    fi
    if ! cloudflare_tool delete-record "$token" "$base_domain" "$domain" "$record_id" >/dev/null; then
        warn "删除 ${domain} 的 Cloudflare A 记录失败。"
        failed=1
    fi
    return "$failed"
}

apply_tls_inbound_patch() {
    local patch_file="$1"

    if apply_inbound_patch "$patch_file"; then
        return 0
    fi
    if [[ -z "$TLS_NODE_PREVIOUS_DOMAIN" ]]; then
        if ! cleanup_cloudflare_node_resources \
            "$TLS_NODE_CERT_TAG" "$TLS_NODE_CERT_BASE" "$TLS_NODE_DOMAIN" \
            "$TLS_NODE_RECORD_ID" "$TLS_NODE_PROXIED"; then
            warn "新节点配置失败，Cloudflare 资源回滚未完全成功，请手动检查 ${TLS_NODE_DOMAIN}。"
        else
            if [[ -n "$TLS_NODE_TAG" ]]; then
                node_state_tool delete "$TLS_NODE_TAG" >/dev/null 2>&1 || true
            fi
        fi
    fi
    return 1
}

generate_reality_short_id() {
    local binary="$1"
    local value=""

    value=$("$binary" generate rand 8 --hex 2>/dev/null | head -n 1)
    if [[ "$value" =~ ^[0-9a-fA-F]{16}$ ]]; then
        printf '%s\n' "$value"
        return 0
    fi

    if command -v openssl >/dev/null 2>&1; then
        value=$(openssl rand -hex 8 2>/dev/null)
    elif command -v od >/dev/null 2>&1; then
        value=$(od -An -N 8 -tx1 /dev/urandom | tr -d ' \n')
    fi

    if [[ "$value" =~ ^[0-9a-fA-F]{16}$ ]]; then
        printf '%s\n' "$value"
        return 0
    fi
    return 1
}

merge_inbound_config() {
    local patch_file="$1"

    run_as_root python3 - "$CONFIG_FILE" "$patch_file" <<'PY'
import json
import os
import stat
import sys
import tempfile
from pathlib import Path

config_path = Path(sys.argv[1])
patch_path = Path(sys.argv[2])

try:
    patch = json.loads(patch_path.read_text(encoding="utf-8"))
    if not isinstance(patch, dict):
        raise ValueError("节点配置必须是 JSON 对象")

    if config_path.exists() and config_path.stat().st_size > 0:
        config = json.loads(config_path.read_text(encoding="utf-8"))
    else:
        config = {
            "log": {"level": "info", "timestamp": True},
            "inbounds": [],
            "outbounds": [{"type": "direct", "tag": "direct"}],
        }

    if not isinstance(config, dict):
        raise ValueError("配置文件根节点必须是 JSON 对象")

    inbounds = config.setdefault("inbounds", [])
    if not isinstance(inbounds, list):
        raise ValueError("inbounds 必须是数组")

    tag = patch.get("tag")
    port = int(patch["listen_port"])

    def inbound_network(inbound):
        inbound_type = str(inbound.get("type", "")).lower()
        if inbound_type in {"hysteria2", "tuic"}:
            return "udp"
        network = inbound.get("network")
        return str(network).lower() if network else "tcp"

    patch_network = inbound_network(patch)
    for inbound in inbounds:
        if not isinstance(inbound, dict):
            continue
        if (
            inbound.get("tag") != tag
            and inbound.get("listen_port") == port
            and inbound_network(inbound) == patch_network
        ):
            occupied_by = inbound.get("tag", "未命名节点")
            raise ValueError(
                f"{patch_network.upper()} 监听端口 {port} 已被节点 {occupied_by} 占用"
            )

    replaced = False
    for index, inbound in enumerate(inbounds):
        if isinstance(inbound, dict) and inbound.get("tag") == tag:
            inbounds[index] = patch
            replaced = True
            break
    if not replaced:
        inbounds.append(patch)

    outbounds = config.setdefault("outbounds", [])
    if not isinstance(outbounds, list):
        raise ValueError("outbounds 必须是数组")
    if not outbounds:
        config["outbounds"] = [{"type": "direct", "tag": "direct"}]

    mode = stat.S_IMODE(config_path.stat().st_mode) if config_path.exists() else 0o640
    file_descriptor, temporary_name = tempfile.mkstemp(
        prefix=".config.", dir=str(config_path.parent)
    )
    try:
        with os.fdopen(file_descriptor, "w", encoding="utf-8") as config_file:
            json.dump(config, config_file, ensure_ascii=False, indent=2)
            config_file.write("\n")
        os.chmod(temporary_name, mode)
        os.replace(temporary_name, config_path)
    except Exception:
        try:
            os.unlink(temporary_name)
        except FileNotFoundError:
            pass
        raise
except Exception as exc:
    print(f"更新配置文件失败：{exc}", file=sys.stderr)
    sys.exit(1)
PY
}

generate_vless_reality_vision() {
    local binary
    local server
    local server_for_url
    local port
    local sni
    local target_port
    local uuid
    local keys
    local private_key
    local public_key
    local short_id
    local node_name="VLESS_REALITY"
    local node_tag="vless-reality-vision"
    local patch_file
    local vless_url

    echo
    echo -e "${yellow}生成 vless+xtls-rprx-vision+reality 节点${none}"
    echo "----------------------------------------------------------------"

    if ! require_root || ! ensure_systemd; then
        return 1
    fi
    if [[ ! -x "$SING_BOX_BIN" ]]; then
        warn "${APP_NAME} 尚未由本脚本安装，请先使用「管理 ${APP_NAME}」→「安装」。"
        return 1
    fi
    if ! systemctl cat "$SERVICE_NAME" >/dev/null 2>&1; then
        warn "未找到 ${SERVICE_NAME} systemd 服务，请重新安装。"
        return 1
    fi
    if ! ensure_config_ready; then
        return 1
    fi
    confirm_node_overwrite "$node_tag" "VLESS Reality" || return 0

    binary="$SING_BOX_BIN"
    server=$(read_server_endpoint) || return 1

    port=$(select_node_port "$node_tag" "443" "tcp" "请输入监听端口 [默认 443]: ") || return 1
    sni=$(read_required_input "请输入 SNI 握手域名: ") || return 1
    if ! is_valid_domain_name "$sni"; then
        warn "SNI 必须是有效域名，不能包含端口、路径或 IP 地址。"
        return 1
    fi
    target_port=$(read_port_input "请输入 REALITY 目标端口 [默认 443]: " "443") || return 1

    if ! ensure_python3; then
        return 1
    fi

    uuid=$("$binary" generate uuid 2>/dev/null | head -n 1)
    if [[ ! "$uuid" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
        warn "生成 UUID 失败。"
        return 1
    fi

    keys=$("$binary" generate reality-keypair 2>/dev/null) || {
        warn "生成 Reality 密钥对失败。"
        return 1
    }
    private_key=$(printf '%s\n' "$keys" |
        awk -F': *' '/^(PrivateKey|Private key)[[:space:]]*:/ {print $2; exit}')
    public_key=$(printf '%s\n' "$keys" |
        awk -F': *' '/^(PublicKey|Public key)[[:space:]]*:/ {print $2; exit}')
    if [[ ! "$private_key" =~ ^[A-Za-z0-9_-]+$ || ! "$public_key" =~ ^[A-Za-z0-9_-]+$ ]]; then
        warn "Reality 密钥对格式无效。"
        return 1
    fi

    short_id=$(generate_reality_short_id "$binary") || {
        warn "生成 Reality short_id 失败。"
        return 1
    }

    if ! make_work_dir; then
        warn "创建临时目录失败。"
        return 1
    fi
    patch_file="${WORK_DIR}/vless-reality.json"
    cat >"$patch_file" <<EOF
{
  "type": "vless",
  "tag": "${node_tag}",
  "listen": "::",
  "listen_port": ${port},
  "users": [
    {
      "name": "default",
      "uuid": "${uuid}",
      "flow": "xtls-rprx-vision"
    }
  ],
  "tls": {
    "enabled": true,
    "server_name": "${sni}",
    "reality": {
      "enabled": true,
      "handshake": {
        "server": "${sni}",
        "server_port": ${target_port}
      },
      "private_key": "${private_key}",
      "short_id": [
        "${short_id}"
      ]
    }
  }
}
EOF

    if ! apply_inbound_patch "$patch_file"; then
        return 1
    fi

    server_for_url=$(format_server_for_url "$server")
    vless_url="vless://${uuid}@${server_for_url}:${port}?encryption=none&flow=xtls-rprx-vision&fp=chrome&pbk=${public_key}&security=reality&sid=${short_id}&sni=${sni}&spx=%2F&type=tcp#${node_name}"
    save_node_state "$node_tag" "$node_tag" "$server" "$port" "tcp" \
        "" "" "" "no" "0" "" "0" "" "$vless_url" || true

    echo
    ok "VLESS Reality 节点已写入 ${CONFIG_FILE}，服务已重启。"
    echo "---------- VLESS Reality 节点信息 ----------"
    echo -e "${green}${vless_url}${none}"
    echo "--------------------------------------------"
    echo "Server：${server}"
    echo "Port：${port}"
    echo "SNI：${sni}"
    echo "UUID：${uuid}"
    echo "PublicKey：${public_key}"
    echo "ShortID：${short_id}"
    echo
    notice "请确认 VPS 防火墙和云安全组已放行 TCP ${port}。"
    notice "节点配置备份位于 ${LAST_CONFIG_BACKUP}"
}

select_node_port() {
    local node_tag="$1"
    local default_port="$2"
    local network="$3"
    local prompt="$4"
    local port
    local in_use

    while :; do
        port=$(read_port_input "$prompt" "$default_port") || return 1
        in_use=$(config_tool port-in-use "$node_tag" "$port" "$network" 2>/dev/null || true)
        if [[ "$in_use" != "yes" ]]; then
            printf '%s\n' "$port"
            return 0
        fi
        warn "${network^^} 端口 ${port} 已被其他节点占用，请重新输入。"
    done
}

confirm_node_overwrite() {
    local node_tag="$1"
    local node_label="$2"
    local answer

    if [[ "$(config_tool has-inbound "$node_tag" 2>/dev/null || true)" != "yes" ]]; then
        return 0
    fi
    warn "节点 ${node_tag} 已存在。继续生成会重启服务、替换配置、更换凭据并使旧分享 URI 失效。"
    read -rp "确认覆盖 ${node_label} 节点? [y/N]: " answer || return 1
    if answer_is_yes "$answer"; then
        return 0
    fi
    echo "已取消。"
    return 1
}

generate_anytls_node() {
    local port
    local password
    local patch_file
    local uri

    echo
    echo -e "${yellow}生成 AnyTLS 节点${none}"
    echo "----------------------------------------------------------------"

    if ! require_root || ! ensure_systemd; then
        return 1
    fi
    confirm_node_overwrite "anytls" "AnyTLS" || return 0

    port=$(select_node_port "anytls" "8443" "tcp" "请输入 AnyTLS 监听端口 [默认 8443]: ") || return 1
    password=$(generate_random_hex 16) || {
        warn "生成 AnyTLS 密码失败。"
        return 1
    }
    prepare_tls_node_context "anytls" || return 1

    patch_file=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.anytls.XXXXXX") || return 1
    cat >"$patch_file" <<EOF
{
  "type": "anytls",
  "tag": "anytls",
  "listen": "::",
  "listen_port": ${port},
  "users": [
    {
      "name": "default",
      "password": "${password}"
    }
  ],
  "tls": {
    "enabled": true,
    "server_name": "${TLS_NODE_DOMAIN}",
    "certificate_provider": "${TLS_NODE_CERT_TAG}"
  }
}
EOF

    if ! apply_tls_inbound_patch "$patch_file"; then
        rm -f -- "$patch_file"
        return 1
    fi
    rm -f -- "$patch_file"

    uri="anytls://${password}@${TLS_NODE_DOMAIN}:${port}/?sni=${TLS_NODE_DOMAIN}&insecure=0#AnyTLS"
    save_node_state "anytls" "anytls" "$TLS_NODE_DOMAIN" "$port" "tcp" \
        "$TLS_NODE_CERT_TAG" "$TLS_NODE_CERT_BASE" "$TLS_NODE_RECORD_ID" \
        "$TLS_NODE_PROXIED" "$TLS_NODE_ORIGIN_RULE_OK" "$TLS_NODE_ORIGIN_RULE_ID" \
        "$TLS_NODE_ORIGIN_PORT" "" "$uri" || true
    wait_for_acme_certificate "$TLS_NODE_CERT_TAG" "$TLS_NODE_DOMAIN" \
        "$ACME_CERT_WAIT_TIMEOUT" || true
    echo
    ok "AnyTLS 节点已写入 ${CONFIG_FILE}，服务已重启。"
    echo "---------- AnyTLS 节点信息 ----------"
    echo -e "${green}${uri}${none}"
    echo "-------------------------------------"
    echo "Server：${TLS_NODE_DOMAIN}"
    echo "Port：${port}"
    echo "SNI：${TLS_NODE_DOMAIN}"
    echo "Password：${password}"
    echo
    notice "证书由 ${TLS_NODE_CERT_TAG} 自动申请和续期；首次启动后请查看 ACME 日志确认签发完成。"
    notice "证书组：${TLS_NODE_CERT_TAG}（*.${TLS_NODE_CERT_BASE}）"
    notice "请确认 VPS 防火墙和云安全组已放行 TCP ${port}。"
    notice "节点配置备份位于 ${LAST_CONFIG_BACKUP}"
}

generate_hysteria2_node() {
    local port
    local password
    local patch_file
    local uri
    local enable_obfs
    local obfs_choice
    local obfs_type=""
    local obfs_secret=""
    local obfs_block=""
    local obfs_query=""

    echo
    echo -e "${yellow}生成 Hysteria2 节点${none}"
    echo "----------------------------------------------------------------"

    if ! require_root || ! ensure_systemd; then
        return 1
    fi
    confirm_node_overwrite "hysteria2" "Hysteria2" || return 0

    port=$(select_node_port "hysteria2" "443" "udp" "请输入 Hysteria2 监听端口 [默认 443]: ") || return 1
    password=$(generate_random_hex 16) || {
        warn "生成 Hysteria2 密码失败。"
        return 1
    }
    read -rp "是否开启 Hysteria2 流量混淆? [y/N]: " enable_obfs || return 1
    case "${enable_obfs,,}" in
    y | yes)
        while :; do
            echo "请选择混淆方案:"
            echo "  1. Salamander"
            echo "  2. Gecko"
            read -rp "请输入选项 [1-2]: " obfs_choice || return 1
            case "$obfs_choice" in
            1)
                obfs_type="salamander"
                break
                ;;
            2)
                obfs_type="gecko"
                break
                ;;
            *)
                error
                ;;
            esac
        done
        obfs_secret=$(generate_random_hex 16) || {
            warn "生成 Hysteria2 混淆密码失败。"
            return 1
        }
        ;;
    "")
        ;;
    n | no)
        ;;
    *)
        warn "无效输入，按默认设置关闭混淆。"
        ;;
    esac

    if [[ -n "$obfs_type" ]]; then
        obfs_block=$(cat <<EOF
,
  "obfs": {
    "type": "${obfs_type}",
    "password": "${obfs_secret}"
  }
EOF
)
        obfs_query="&obfs=${obfs_type}&obfs-password=${obfs_secret}"
    fi
    prepare_tls_node_context "hysteria2" || return 1

    patch_file=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.hysteria2.XXXXXX") || return 1
    cat >"$patch_file" <<EOF
{
  "type": "hysteria2",
  "tag": "hysteria2",
  "listen": "::",
  "listen_port": ${port},
  "users": [
    {
      "name": "default",
      "password": "${password}"
    }
  ],
  "tls": {
    "enabled": true,
    "server_name": "${TLS_NODE_DOMAIN}",
    "certificate_provider": "${TLS_NODE_CERT_TAG}",
    "alpn": [
      "h3"
    ]
  },
  "masquerade": "https://www.python.org/"${obfs_block}
}
EOF

    if ! apply_tls_inbound_patch "$patch_file"; then
        rm -f -- "$patch_file"
        return 1
    fi
    rm -f -- "$patch_file"

    uri="hysteria2://${password}@${TLS_NODE_DOMAIN}:${port}/?sni=${TLS_NODE_DOMAIN}&insecure=0${obfs_query}#Hysteria2"
    save_node_state "hysteria2" "hysteria2" "$TLS_NODE_DOMAIN" "$port" "udp" \
        "$TLS_NODE_CERT_TAG" "$TLS_NODE_CERT_BASE" "$TLS_NODE_RECORD_ID" \
        "$TLS_NODE_PROXIED" "$TLS_NODE_ORIGIN_RULE_OK" "$TLS_NODE_ORIGIN_RULE_ID" \
        "$TLS_NODE_ORIGIN_PORT" "" "$uri" || true
    wait_for_acme_certificate "$TLS_NODE_CERT_TAG" "$TLS_NODE_DOMAIN" \
        "$ACME_CERT_WAIT_TIMEOUT" || true
    echo
    ok "Hysteria2 节点已写入 ${CONFIG_FILE}，服务已重启。"
    echo "---------- Hysteria2 节点信息 ----------"
    echo -e "${green}${uri}${none}"
    echo "---------------------------------------"
    echo "Server：${TLS_NODE_DOMAIN}"
    echo "Port：${port}/UDP"
    echo "SNI：${TLS_NODE_DOMAIN}"
    echo "Password：${password}"
    echo "Masquerade：https://www.python.org/"
    if [[ -n "$obfs_type" ]]; then
        echo "Obfs：${obfs_type}"
        echo "ObfsPassword：${obfs_secret}"
    else
        echo "Obfs：关闭"
    fi
    echo
    notice "证书由 ${TLS_NODE_CERT_TAG} 自动申请和续期；首次启动后请查看 ACME 日志确认签发完成。"
    notice "证书组：${TLS_NODE_CERT_TAG}（*.${TLS_NODE_CERT_BASE}）"
    notice "请确认 VPS 防火墙和云安全组已放行 UDP ${port}。"
    notice "节点配置备份位于 ${LAST_CONFIG_BACKUP}"
}

generate_vless_ws_tls() {
    local uuid
    local preferred_domain
    local ws_path
    local patch_file
    local uri
    local client_endpoint
    local encoded_path
    local in_use

    echo
    echo -e "${yellow}生成 VLESS + WebSocket + TLS 节点${none}"
    echo "----------------------------------------------------------------"

    if ! require_root || ! ensure_systemd; then
        return 1
    fi
    if [[ ! -x "$SING_BOX_BIN" ]]; then
        warn "${APP_NAME} 尚未安装，请先安装。"
        return 1
    fi
    confirm_node_overwrite "vless-ws-tls" "VLESS WS TLS" || return 0

    in_use=$(config_tool port-in-use "vless-ws-tls" "2053" "tcp" 2>/dev/null || true)
    if [[ "$in_use" == "yes" ]]; then
        warn "TCP 端口 2053 已被其他节点占用，无法创建 VLESS WS TLS。"
        return 1
    fi

    read -rp "请输入 Cloudflare 优选域名，留空则使用节点域名: " preferred_domain || return 1
    if [[ -n "$preferred_domain" ]]; then
        preferred_domain="${preferred_domain,,}"
        if ! is_valid_domain_name "$preferred_domain"; then
            warn "优选域名格式无效。"
            return 1
        fi
    fi

    uuid=$("$SING_BOX_BIN" generate uuid 2>/dev/null | head -n 1)
    if [[ ! "$uuid" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
        warn "生成 VLESS UUID 失败。"
        return 1
    fi
    ws_path="/ws-$(generate_random_hex 6)" || {
        warn "生成 WebSocket 路径失败。"
        return 1
    }

    prepare_tls_node_context "vless-ws-tls" "yes" "2053" || return 1

    patch_file=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.vless-ws-tls.XXXXXX") || return 1
    cat >"$patch_file" <<EOF
{
  "type": "vless",
  "tag": "vless-ws-tls",
  "listen": "::",
  "listen_port": 2053,
  "users": [
    {
      "name": "default",
      "uuid": "${uuid}"
    }
  ],
  "tls": {
    "enabled": true,
    "server_name": "${TLS_NODE_DOMAIN}",
    "certificate_provider": "${TLS_NODE_CERT_TAG}",
    "alpn": [
      "http/1.1"
    ]
  },
  "transport": {
    "type": "ws",
    "path": "${ws_path}"
  }
}
EOF

    if ! apply_tls_inbound_patch "$patch_file"; then
        rm -f -- "$patch_file"
        return 1
    fi
    rm -f -- "$patch_file"

    client_endpoint="${preferred_domain:-$TLS_NODE_DOMAIN}"
    encoded_path=$(url_encode "$ws_path")
    uri="vless://${uuid}@${client_endpoint}:443?encryption=none&security=tls&sni=${TLS_NODE_DOMAIN}&fp=chrome&type=ws&host=${TLS_NODE_DOMAIN}&path=${encoded_path}#VLESS_WS"
    save_node_state "vless-ws-tls" "vless-ws-tls" "$TLS_NODE_DOMAIN" "2053" "tcp" \
        "$TLS_NODE_CERT_TAG" "$TLS_NODE_CERT_BASE" "$TLS_NODE_RECORD_ID" \
        "$TLS_NODE_PROXIED" "$TLS_NODE_ORIGIN_RULE_OK" "$TLS_NODE_ORIGIN_RULE_ID" \
        "$TLS_NODE_ORIGIN_PORT" "$preferred_domain" "$uri" || true
    wait_for_acme_certificate "$TLS_NODE_CERT_TAG" "$TLS_NODE_DOMAIN" \
        "$ACME_CERT_WAIT_TIMEOUT" || true

    echo
    ok "VLESS WS TLS 节点已写入 ${CONFIG_FILE}，服务已重启。"
    echo "---------- VLESS WS TLS 节点信息 ----------"
    echo -e "${green}${uri}${none}"
    echo "-------------------------------------------"
    echo "Client：${client_endpoint}:443"
    echo "Origin：${TLS_NODE_DOMAIN}:2053"
    echo "Host / SNI：${TLS_NODE_DOMAIN}"
    echo "WebSocket Path：${ws_path}"
    echo "Preferred Domain：${preferred_domain:-未设置}"
    echo "Cloudflare Proxy：已开启"
    if [[ "$TLS_NODE_ORIGIN_RULE_OK" -eq 1 ]]; then
        echo "Origin Rule：443 -> 2053"
    else
        echo "Origin Rule：未成功配置，请手动设置 443 -> 2053"
    fi
    echo
    notice "证书由 ${TLS_NODE_CERT_TAG} 自动申请和续期；证书组：*.${TLS_NODE_CERT_BASE}"
    notice "Cloudflare SSL/TLS 模式应使用 Full 或 Full (Strict)，且源站必须允许 Cloudflare 访问 TCP 2053。"
    if [[ "$TLS_NODE_ORIGIN_RULE_OK" -ne 1 ]]; then
        notice "警告：Origin Rule 未确认成功，节点在回源规则修复前可能无法连接。"
    fi
    notice "节点配置备份位于 ${LAST_CONFIG_BACKUP}"
}

create_node_menu() {
    local choice

    while :; do
        clear_screen
        echo "请选择节点类型:"
        echo "  1. anytls"
        echo "  2. hysteria2"
        echo "  3. vless xtls-rprx-vision reality"
        echo "  4. vless ws tls"
        echo "  5. 返回上级菜单"
        read -rp "请输入选项 [1-5]: " choice || return 0

        case "$choice" in
        1)
            generate_anytls_node
            ;;
        2)
            generate_hysteria2_node
            ;;
        3)
            generate_vless_reality_vision
            ;;
        4)
            generate_vless_ws_tls
            ;;
        5)
            return 0
            ;;
        *)
            error
            ;;
        esac

        echo
        pause
    done
}

print_main_menu() {
    echo "请选择功能:"
    echo "  1. 管理 ${APP_NAME}"
    echo "  2. 证书管理"
    echo "  3. 节点管理"
    echo "  4. 创建节点"
    echo "  0. 退出"
    echo
}

main() {
    local choice

    if ! ensure_temp_dir; then
        warn "无法创建脚本临时目录。"
        exit 1
    fi
    if [[ $EUID -eq 0 && -f "$CONFIG_FILE" ]] && ! ensure_config_access; then
        warn "无法收紧配置文件权限，已停止运行以避免暴露凭据。"
        exit 1
    fi

    while :; do
        clear_screen
        refresh_status
        print_status
        print_main_menu
        read -rp "请输入选项 [0-4]: " choice || exit 0

        case "$choice" in
        1)
            manage_sing_box_menu
            ;;
        2)
            certificate_management_menu
            ;;
        3)
            node_management_menu
            ;;
        4)
            create_node_menu
            ;;
        0)
            echo "已退出。"
            exit 0
            ;;
        *)
            error
            echo
            pause
            ;;
        esac
    done
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main
fi
