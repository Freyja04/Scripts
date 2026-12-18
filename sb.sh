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
HY2_PORT_HOP_RANGE="20000-40000"
HY2_PORT_HOP_SERVICE="sing-box-hy2-hop"
HY2_PORT_HOP_SERVICE_FILE="/etc/systemd/system/${HY2_PORT_HOP_SERVICE}.service"
HY2_PORT_HOP_HELPER="/usr/local/lib/${APP_NAME}/hy2-port-hop.sh"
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
ROW_SEP=$'\x1f'

WORK_DIR=""
SB_TEMP_DIR=""
SB_PY_HELPER=""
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
NODE_STATE_BACKUP=""
NODE_STATE_BACKUP_ABSENT=0
NODE_EDIT_CONFIG_SNAPSHOT=""
NODE_EDIT_SERVICE_WAS_ACTIVE=0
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
SELECTED_NODE_KIND=""
SELECTED_NODE_PORT=""
SELECTED_NODE_NETWORK=""

cleanup_work_dir() {
    [[ -n "$WORK_DIR" ]] || return 0
    rm -rf -- "$WORK_DIR"
    WORK_DIR=""
}

clear_node_state_backup() {
    if [[ -n "$NODE_STATE_BACKUP" ]]; then
        rm -f -- "$NODE_STATE_BACKUP"
    fi
    NODE_STATE_BACKUP=""
    NODE_STATE_BACKUP_ABSENT=0
}

cleanup() {
    cleanup_work_dir
    clear_node_state_backup
    if [[ -n "$NODE_EDIT_CONFIG_SNAPSHOT" ]]; then
        rm -f -- "$NODE_EDIT_CONFIG_SNAPSHOT"
    fi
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

confirm_service_restart() {
    local action="$1"
    local answer

    is_service_active || return 0
    read -rp "${action}需要重启 ${APP_NAME} 服务才能生效，是否继续? [Y/n]: " answer || answer="y"
    if ! answer_is_yes_or_empty "$answer"; then
        notice "已取消，未修改配置。"
        return 1
    fi
}

confirm_service_start() {
    local answer

    read -rp "是否立即启动 ${APP_NAME} 服务? [Y/n]: " answer || answer="y"
    if ! answer_is_yes_or_empty "$answer"; then
        notice "已跳过启动，服务保持停止状态。"
        return 1
    fi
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

backup_node_state() {
    local backup

    clear_node_state_backup
    backup=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.nodes.XXXXXX") || return 1
    NODE_STATE_BACKUP="$backup"
    NODE_STATE_BACKUP_ABSENT=0
    if [[ ! -f "$NODE_STATE_FILE" ]]; then
        NODE_STATE_BACKUP_ABSENT=1
        return 0
    fi
    if ! run_as_root cp -- "$NODE_STATE_FILE" "$backup"; then
        rm -f -- "$backup"
        NODE_STATE_BACKUP=""
        return 1
    fi
    if ! chmod 0600 "$backup"; then
        rm -f -- "$backup"
        NODE_STATE_BACKUP=""
        return 1
    fi
}

restore_node_state_backup() {
    [[ -n "$NODE_STATE_BACKUP" ]] || return 1
    if [[ "$NODE_STATE_BACKUP_ABSENT" -eq 1 ]]; then
        run_as_root rm -f -- "$NODE_STATE_FILE"
        return
    fi
    run_as_root install -m 0600 -o root -g root \
        -- "$NODE_STATE_BACKUP" "$NODE_STATE_FILE"
}

restore_failed_tls_state() {
    if [[ -n "${TLS_NODE_PREVIOUS_DOMAIN:-}" ]] ||
        node_state_tool has-domain "${TLS_NODE_TAG:-}" >/dev/null 2>&1; then
        restore_node_state_backup ||
            warn "恢复节点状态失败，请手动检查 ${NODE_STATE_FILE}。"
    fi
    clear_node_state_backup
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

wait_for_acme_certificate() {
    local certificate_group="$1"
    local domain="$2"
    local timeout="${3:-60}"
    local result
    local status
    local not_after

    notice "正在检查 ACME 证书签发状态（最多等待 ${timeout} 秒）..."
    result=$(config_tool wait-acme "$certificate_group" "$domain" "$timeout" 2>/dev/null)
    status=$?
    if [[ "$status" -eq 0 ]]; then
        IFS="$ROW_SEP" read -r _ _ not_after <<<"$result"
        ok "证书已签发：${not_after}"
        return 0
    fi
    if [[ "$status" -eq 2 ]]; then
        warn "无法读取证书组 ${certificate_group} 的缓存配置。"
        return 1
    fi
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

ensure_python_helper() {
    local helper_file

    if [[ -n "$SB_PY_HELPER" && -f "$SB_PY_HELPER" ]]; then
        return 0
    fi
    ensure_temp_dir || return 1
    helper_file="${SB_TEMP_DIR}/helper.py"
    if [[ ! -f "$helper_file" ]]; then
        rm -f -- "$helper_file"
        if ! cat >"$helper_file" <<'SB_HELPER_PY'
import json
import os
import ssl
import stat
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit
API = "https://api.cloudflare.com/client/v4"
SEP = "\x1f"
CONFIG_PATH = Path("/etc/sing-box/config.json")
STATE_PATH = Path("/var/lib/sing-box/nodes.json")


class ToolError(Exception):
    def __init__(self, message, code=1):
        super().__init__(message)
        self.message = message
        self.code = code


def fail(message, code=1):
    raise ToolError(message, code)


def emit(*values):
    print(*values, sep=SEP)


def read_fields():
    raw = sys.stdin.buffer.read()
    parts = raw.split(b"\0")
    if parts and parts[-1] == b"":
        parts.pop()
    return [part.decode("utf-8") for part in parts]


def atomic_write_json(path, value, mode, prefix, create_parent=False):
    if create_parent:
        path.parent.mkdir(parents=True, exist_ok=True)
    file_descriptor, temporary_name = tempfile.mkstemp(prefix=prefix, dir=str(path.parent))
    try:
        with os.fdopen(file_descriptor, "w", encoding="utf-8") as output:
            json.dump(value, output, ensure_ascii=False, indent=2)
            output.write("\n")
        os.chmod(temporary_name, mode)
        os.replace(temporary_name, path)
    except Exception:
        try:
            os.unlink(temporary_name)
        except FileNotFoundError:
            pass
        raise


def load_json(path, label):
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except Exception as exc:
        fail(f"读取{label}失败：{exc}")
    if not isinstance(value, dict):
        fail(f"{label}根节点必须是 JSON 对象")
    return value


def empty_config():
    return {
        "log": {"level": "info", "timestamp": True},
        "inbounds": [],
        "outbounds": [{"type": "direct", "tag": "direct"}],
    }


def load_config():
    if not CONFIG_PATH.exists() or CONFIG_PATH.stat().st_size == 0:
        fail(f"配置文件不存在：{CONFIG_PATH}")
    try:
        config = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
    except Exception as exc:
        fail(f"读取配置失败：{exc}")
    if not isinstance(config, dict):
        fail("配置文件根节点必须是 JSON 对象")
    return config


def write_config(config):
    mode = stat.S_IMODE(CONFIG_PATH.stat().st_mode) if CONFIG_PATH.exists() else 0o640
    try:
        atomic_write_json(CONFIG_PATH, config, mode, ".config.")
    except Exception as exc:
        fail(f"写入配置失败：{exc}")


def load_state():
    if not STATE_PATH.exists() or STATE_PATH.stat().st_size == 0:
        return {"version": 1, "nodes": {}}
    try:
        state = json.loads(STATE_PATH.read_text(encoding="utf-8"))
    except Exception as exc:
        fail(f"读取节点状态失败：{exc}")
    if not isinstance(state, dict):
        fail("节点状态文件根节点必须是 JSON 对象")
    if not isinstance(state.get("nodes"), dict):
        state["nodes"] = {}
    return state


def write_state(state):
    try:
        atomic_write_json(STATE_PATH, state, 0o600, ".nodes.", create_parent=True)
    except Exception as exc:
        fail(f"写入节点状态失败：{exc}")


def providers_of(config):
    providers = config.get("certificate_providers", [])
    if not isinstance(providers, list):
        fail("certificate_providers 必须是数组")
    return providers


def acme_providers(config):
    return [
        provider for provider in providers_of(config)
        if isinstance(provider, dict) and provider.get("type") == "acme"
    ]


def find_provider(config, tag):
    return next(
        (provider for provider in providers_of(config)
         if isinstance(provider, dict) and provider.get("tag") == tag),
        None,
    )


def provider_by_tag(config, tag):
    provider = find_provider(config, tag)
    if provider is None:
        fail(f"未找到证书组：{tag}")
    return provider


def inbounds_of(config):
    inbounds = config.get("inbounds", [])
    if not isinstance(inbounds, list):
        fail("inbounds 必须是数组")
    return inbounds


def find_inbound(config, tag):
    return next(
        (inbound for inbound in inbounds_of(config)
         if isinstance(inbound, dict) and inbound.get("tag") == tag),
        None,
    )


def inbound_by_tag(config, tag):
    inbound = find_inbound(config, tag)
    if inbound is None:
        fail(f"未找到节点：{tag}")
    return inbound


def provider_base(provider):
    domains = provider.get("domain", [])
    domain = str(domains[0]) if isinstance(domains, list) and domains else ""
    return domain[2:] if domain.startswith("*.") else domain


def inbound_provider(inbound):
    tls = inbound.get("tls")
    if isinstance(tls, dict):
        return tls.get("certificate_provider", "")
    return ""


def inbound_server_name(inbound):
    tls = inbound.get("tls")
    return str(tls.get("server_name", "")) if isinstance(tls, dict) else ""


def active_reality(inbound):
    tls = inbound.get("tls")
    reality = tls.get("reality") if isinstance(tls, dict) else None
    handshake = reality.get("handshake") if isinstance(reality, dict) else None
    if not isinstance(handshake, dict) or reality.get("enabled") is not True:
        return None, None
    return tls, handshake


def hysteria_obfs(inbound):
    obfs = inbound.get("obfs")
    if isinstance(obfs, dict) and obfs.get("type") and obfs.get("password"):
        return obfs
    return None


def inbound_network(inbound):
    inbound_type = str(inbound.get("type", "")).lower()
    if inbound_type in {"hysteria2", "tuic"}:
        return "udp"
    network = inbound.get("network")
    return str(network).lower() if network else "tcp"


def field_text(node, field):
    if not isinstance(node, dict) or field not in node:
        return ""
    value = node[field]
    if isinstance(value, bool):
        return "true" if value else "false"
    if value is None:
        return ""
    return str(value)


def utc_now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def cert_matches(cert, domain, base_domain):
    wildcard = f"*.{base_domain}"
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


def find_valid_certificate(data_directory, domain, base_domain):
    if not data_directory:
        return None
    directory = Path(data_directory)
    if not directory.is_dir():
        return None
    for certificate_path in directory.rglob("*.crt"):
        certificate = load_certificate(certificate_path)
        if not certificate or not cert_matches(certificate, domain, base_domain):
            continue
        try:
            expires = ssl.cert_time_to_seconds(certificate["notAfter"])
        except Exception:
            continue
        if expires <= time.time():
            continue
        return certificate_path, certificate["notAfter"]
    return None


def cert_references(config, tag):
    inbounds = config.get("inbounds", [])
    if not isinstance(inbounds, list):
        return []
    return [
        str(inbound.get("tag", "")) for inbound in inbounds
        if isinstance(inbound, dict) and inbound_provider(inbound) == tag
    ]


def provider_token(provider):
    challenge = provider.get("dns01_challenge")
    if not isinstance(challenge, dict):
        return ""
    return str(challenge.get("api_token", ""))


def merge_inbound_config(patch):
    try:
        if CONFIG_PATH.exists() and CONFIG_PATH.stat().st_size > 0:
            config = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
        else:
            config = empty_config()
        if not isinstance(config, dict):
            raise ValueError("配置文件根节点必须是 JSON 对象")
        inbounds = config.setdefault("inbounds", [])
        if not isinstance(inbounds, list):
            raise ValueError("inbounds 必须是数组")
        tag = patch.get("tag")
        port = int(patch["listen_port"])
        patch_network = inbound_network(patch)
        for inbound in inbounds:
            if not isinstance(inbound, dict):
                continue
            if (inbound.get("tag") != tag
                    and inbound.get("listen_port") == port
                    and inbound_network(inbound) == patch_network):
                occupied_by = inbound.get("tag", "未命名节点")
                raise ValueError(
                    f"{patch_network.upper()} 监听端口 {port} 已被节点 {occupied_by} 占用"
                )
        for index, inbound in enumerate(inbounds):
            if isinstance(inbound, dict) and inbound.get("tag") == tag:
                inbounds[index] = patch
                break
        else:
            inbounds.append(patch)
        outbounds = config.setdefault("outbounds", [])
        if not isinstance(outbounds, list):
            raise ValueError("outbounds 必须是数组")
        if not outbounds:
            config["outbounds"] = [{"type": "direct", "tag": "direct"}]
        mode = stat.S_IMODE(CONFIG_PATH.stat().st_mode) if CONFIG_PATH.exists() else 0o640
        atomic_write_json(CONFIG_PATH, config, mode, ".config.")
    except ToolError:
        raise
    except Exception as exc:
        fail(f"更新配置文件失败：{exc}")


def replace_query_value(params, name, value):
    result = []
    replaced = False
    for key, current_value in params:
        if key == name:
            if not replaced:
                result.append((key, value))
                replaced = True
            continue
        result.append((key, current_value))
    if not replaced:
        result.append((name, value))
    return result


def replace_netloc_port(netloc, port_spec):
    userinfo, separator, host_port = netloc.rpartition("@")
    if not separator:
        userinfo = ""
        host_port = netloc
    if host_port.startswith("["):
        closing_bracket = host_port.find("]")
        if closing_bracket < 0:
            fail("节点 URI 的 IPv6 地址格式无效")
        host = host_port[: closing_bracket + 1]
    else:
        host = host_port.rsplit(":", 1)[0] if ":" in host_port else host_port
    if separator:
        return f"{userinfo}@{host}:{port_spec}"
    return f"{host}:{port_spec}"


def handle_config(action, args):
    if action == "list-certs":
        config = load_config()
        for provider in acme_providers(config):
            tag = str(provider.get("tag", ""))
            emit(
                tag, provider_base(provider), str(provider.get("email", "")),
                str(provider.get("data_directory", "")),
                ",".join(cert_references(config, tag)),
            )
    elif action == "cert-token":
        provider = provider_by_tag(load_config(), args[0])
        challenge = provider.get("dns01_challenge", {})
        if not isinstance(challenge, dict):
            fail("证书组未配置 dns01_challenge")
        token = challenge.get("api_token", "")
        if not token:
            fail("证书组未保存 Cloudflare API Token")
        print(token)
    elif action == "cert-lookup":
        base = args[0]
        config = load_config()
        for provider in acme_providers(config):
            if provider_base(provider) != base:
                continue
            tag = str(provider.get("tag", ""))
            emit(
                "1", tag,
                str(provider.get("email", "")),
                provider_token(provider),
                ",".join(cert_references(config, tag)),
            )
            return
        emit("0", "", "", "")
    elif action == "cert-summary":
        provider = provider_by_tag(load_config(), args[0])
        domains = provider.get("domain", [])
        has_wildcard = isinstance(domains, list) and any(
            isinstance(domain, str) and domain.startswith("*.")
            for domain in domains
        )
        emit(
            "yes" if has_wildcard else "no",
            provider_base(provider), provider_token(provider),
        )
    elif action == "cert-statuses":
        config = load_config()
        for provider in acme_providers(config):
            tag = str(provider.get("tag", ""))
            base = provider_base(provider)
            found = find_valid_certificate(
                str(provider.get("data_directory", "")), f"health.{base}", base
            )
            emit(
                tag, base, str(provider.get("email", "")),
                "ok" if found else "none", found[1] if found else "",
                ",".join(cert_references(config, tag)),
            )
    elif action == "wait-acme":
        tag, domain, timeout_raw = args[:3]
        timeout = int(timeout_raw)
        try:
            provider = provider_by_tag(load_config(), tag)
        except ToolError:
            raise ToolError("", 2)
        data_directory = str(provider.get("data_directory", ""))
        base_domain = provider_base(provider)
        if not data_directory or not base_domain:
            raise ToolError("", 2)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            result = find_valid_certificate(data_directory, domain, base_domain)
            if result:
                emit("CERT_OK", str(result[0]), result[1])
                return
            time.sleep(min(2, max(0, deadline - time.monotonic())))
        raise ToolError("", 3)
    elif action == "list-inbounds":
        config = load_config()
        inbounds = config.get("inbounds", [])
        if isinstance(inbounds, list):
            for inbound in inbounds:
                if not isinstance(inbound, dict):
                    continue
                tls = inbound.get("tls", {})
                server_name = (
                    tls.get("server_name", "") if isinstance(tls, dict) else ""
                )
                emit(
                    str(inbound.get("tag", "")), str(inbound.get("type", "")),
                    str(inbound.get("listen_port", "")),
                    inbound_network(inbound),
                    str(server_name), inbound_provider(inbound),
                )
    elif action == "reality-info":
        inbound = inbound_by_tag(load_config(), args[0])
        if str(inbound.get("type", "")).lower() != "vless":
            fail("节点不是 VLESS 类型")
        _, handshake = active_reality(inbound)
        if handshake is None:
            fail("节点未启用 Reality")
        emit(
            str(handshake.get("server", "")),
            str(handshake.get("server_port", 443)),
        )
    elif action == "update-reality-domain":
        config = load_config()
        tag, domain = args[:2]
        inbound = inbound_by_tag(config, tag)
        if str(inbound.get("type", "")).lower() != "vless":
            fail("节点不是 VLESS 类型")
        tls, handshake = active_reality(inbound)
        if handshake is None:
            fail("节点未启用 Reality")
        if not domain:
            fail("握手域名不能为空")
        tls["server_name"] = domain
        handshake["server"] = domain
        write_config(config)
    elif action == "hysteria2-obfs-info":
        inbound = inbound_by_tag(load_config(), args[0])
        if str(inbound.get("type", "")).lower() != "hysteria2":
            fail("节点不是 Hysteria2 类型")
        obfs = hysteria_obfs(inbound)
        if obfs:
            emit("yes", str(obfs.get("type")), str(obfs.get("password")))
        else:
            emit("no", "", "")
    elif action == "update-hysteria2-obfs":
        config = load_config()
        tag, mode, requested_type, requested_password = args[:4]
        inbound = inbound_by_tag(config, tag)
        if str(inbound.get("type", "")).lower() != "hysteria2":
            fail("节点不是 Hysteria2 类型")
        if requested_type and requested_type not in {"salamander", "gecko"}:
            fail(f"不支持的 Hysteria2 混淆类型：{requested_type}")
        existing = hysteria_obfs(inbound) or (
            inbound.get("obfs") if isinstance(inbound.get("obfs"), dict) else {}
        )
        existing_type = str(existing.get("type", ""))
        existing_password = str(existing.get("password", ""))
        if mode == "enable":
            if existing_type and existing_password:
                fail("Hysteria2 混淆已经启用")
            if not requested_type or not requested_password:
                fail("启用混淆需要类型和密码")
            inbound["obfs"] = {"type": requested_type, "password": requested_password}
        elif mode == "type":
            if not existing_type or not existing_password:
                fail("Hysteria2 混淆尚未启用")
            if not requested_type:
                fail("混淆类型不能为空")
            inbound["obfs"] = {**existing, "type": requested_type}
        elif mode == "rotate":
            if not existing_type or not existing_password:
                fail("Hysteria2 混淆尚未启用")
            if not requested_password:
                fail("新的混淆密码不能为空")
            inbound["obfs"] = {**existing, "password": requested_password}
        elif mode == "disable":
            inbound.pop("obfs", None)
        else:
            fail(f"未知 Hysteria2 混淆操作：{mode}")
        write_config(config)
    elif action == "has-inbound":
        found = find_inbound(load_config(), args[0]) is not None
        print("yes" if found else "no")
    elif action == "port-in-use":
        config = load_config()
        tag, port_raw, network = args[:3]
        port = int(port_raw)
        network = network.lower()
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
    elif action == "upsert-cert-fields":
        tag, base_domain, data_directory, email, token = read_fields()[:5]
        config = load_config()
        provider = {
            "type": "acme", "tag": tag, "domain": [f"*.{base_domain}"],
            "data_directory": data_directory, "email": email,
            "provider": "letsencrypt",
            "dns01_challenge": {"provider": "cloudflare", "api_token": token},
        }
        providers = providers_of(config)
        for index, existing in enumerate(providers):
            if isinstance(existing, dict) and existing.get("tag") == tag:
                providers[index] = provider
                break
        else:
            providers.append(provider)
        config["certificate_providers"] = providers
        write_config(config)
    elif action == "delete-cert":
        config = load_config()
        tag = args[0]
        references = cert_references(config, tag)
        if references:
            fail(f"证书组仍被节点引用：{', '.join(references)}")
        providers = providers_of(config)
        remaining = [
            provider for provider in providers
            if not (isinstance(provider, dict) and provider.get("tag") == tag)
        ]
        if len(remaining) == len(providers):
            fail(f"未找到证书组：{tag}")
        config["certificate_providers"] = remaining
        write_config(config)
    elif action == "delete-inbound":
        config = load_config()
        tag = args[0]
        inbounds = inbounds_of(config)
        remaining = [
            inbound for inbound in inbounds
            if not (isinstance(inbound, dict) and inbound.get("tag") == tag)
        ]
        if len(remaining) == len(inbounds):
            fail(f"未找到节点：{tag}")
        config["inbounds"] = remaining
        write_config(config)
    elif action == "apply-anytls":
        port, password, domain, cert_tag = read_fields()[:4]
        merge_inbound_config({
            "type": "anytls", "tag": "anytls", "listen": "::",
            "listen_port": int(port),
            "users": [{"name": "default", "password": password}],
            "tls": {
                "enabled": True, "server_name": domain,
                "certificate_provider": cert_tag,
            },
        })
    elif action == "apply-vless-ws-tls":
        domain, cert_tag, uuid, path = read_fields()[:4]
        merge_inbound_config({
            "type": "vless", "tag": "vless-ws-tls", "listen": "::",
            "listen_port": 2053,
            "users": [{"name": "default", "uuid": uuid}],
            "tls": {
                "enabled": True, "server_name": domain,
                "certificate_provider": cert_tag, "alpn": ["http/1.1"],
            },
            "transport": {"type": "ws", "path": path},
        })
    elif action == "apply-vless-reality":
        tag, port, uuid, sni, target_port, private_key, short_id = (
            read_fields()[:7]
        )
        merge_inbound_config({
            "type": "vless", "tag": tag, "listen": "::",
            "listen_port": int(port),
            "users": [{
                "name": "default", "uuid": uuid,
                "flow": "xtls-rprx-vision",
            }],
            "tls": {
                "enabled": True, "server_name": sni,
                "reality": {
                    "enabled": True,
                    "handshake": {
                        "server": sni, "server_port": int(target_port),
                    },
                    "private_key": private_key, "short_id": [short_id],
                },
            },
        })
    elif action == "apply-hysteria2":
        port, password, domain, cert_tag, obfs_type, obfs_secret = (
            read_fields()[:6]
        )
        inbound = {
            "type": "hysteria2", "tag": "hysteria2", "listen": "::",
            "listen_port": int(port),
            "users": [{"name": "default", "password": password}],
            "tls": {
                "enabled": True, "server_name": domain,
                "certificate_provider": cert_tag, "alpn": ["h3"],
            },
            "masquerade": "https://www.python.org/",
        }
        if obfs_type:
            inbound["obfs"] = {"type": obfs_type, "password": obfs_secret}
        merge_inbound_config(inbound)
    else:
        fail(f"未知配置操作：{action}")


def handle_state(action, args):
    if action == "upsert-fields":
        (
            tag, node_type, domain, port, network, certificate_group,
            base_domain, record_id, proxied, origin_rule_ok, origin_rule_id,
            origin_rule_port, preferred_domain, uri, cleanup_pending,
        ) = read_fields()[:15]
        patch = {
            "type": node_type, "domain": domain, "port": int(port or 0),
            "network": network, "certificate_group": certificate_group,
            "base_domain": base_domain, "record_id": record_id,
            "proxied": proxied == "yes",
            "origin_rule_ok": origin_rule_ok == "1",
            "origin_rule_id": origin_rule_id,
            "origin_rule_port": int(origin_rule_port or 0),
            "preferred_domain": preferred_domain, "uri": uri,
            "cleanup_pending": cleanup_pending == "yes",
            "updated_at": utc_now(),
        }
        state = load_state()
        existing = state["nodes"].get(tag, {})
        if not isinstance(existing, dict):
            existing = {}
        existing.update(patch)
        state["nodes"][tag] = existing
        write_state(state)
    elif action == "has-domain":
        tag = args[0]
        state = load_state()
        node = state["nodes"].get(tag)
        if not isinstance(node, dict) or "domain" not in node:
            raise ToolError("", 1)
    elif action == "edit-info":
        tag = args[0]
        node = load_state()["nodes"].get(tag, {})
        emit(
            "yes" if isinstance(node, dict) and node.get("uri") else "no",
            field_text(node, "port_hopping_enabled"),
            field_text(node, "port_hopping_range"),
        )
    elif action == "get-uri":
        tag = args[0]
        node = load_state()["nodes"].get(tag, {})
        uri = node.get("uri", "") if isinstance(node, dict) else ""
        if not uri:
            fail(f"节点 {tag} 没有保存分享 URI")
        print(uri)
    elif action == "has-uri":
        tag = args[0]
        node = load_state()["nodes"].get(tag, {})
        print(
            "yes" if isinstance(node, dict) and node.get("uri") else "no"
        )
    elif action == "delete":
        tag = args[0]
        state = load_state()
        if tag not in state["nodes"]:
            fail(f"节点状态不存在：{tag}")
        del state["nodes"][tag]
        write_state(state)
    else:
        fail(f"未知节点状态操作：{action}")


def handle_node(action, args):
    if action == "pending-list":
        try:
            inbounds = inbounds_of(load_config())
        except ToolError:
            inbounds = []
        active_tags = {
            str(inbound.get("tag", ""))
            for inbound in inbounds
            if isinstance(inbound, dict)
        }
        try:
            nodes = load_state()["nodes"]
        except ToolError:
            return
        for tag, node in nodes.items():
            if (
                not isinstance(node, dict)
                or node.get("cleanup_pending") is not True
            ):
                continue
            emit(
                tag, str(node.get("type", "")), str(node.get("domain", "")),
                str(node.get("certificate_group", "")),
                str(node.get("base_domain", "")),
                str(node.get("record_id", "")),
                "true" if node.get("proxied") is True else "false",
                "yes" if tag in active_tags else "no",
            )
    elif action == "list-details":
        config = load_config()
        inbounds = config.get("inbounds", [])
        if not isinstance(inbounds, list):
            return
        valid_inbounds = [
            inbound for inbound in inbounds if isinstance(inbound, dict)
        ]
        if not valid_inbounds:
            return
        try:
            nodes = load_state()["nodes"]
        except ToolError:
            nodes = {}
        pending_count = sum(
            isinstance(node, dict) and node.get("cleanup_pending") is True
            for node in nodes.values()
        )
        emit("PENDING", pending_count)
        for inbound in valid_inbounds:
            tag = str(inbound.get("tag", ""))
            node_type = str(inbound.get("type", ""))
            node = nodes.get(tag, {})
            preferred = field_text(node, "preferred_domain")
            has_uri = "yes" if isinstance(node, dict) and node.get("uri") else "no"
            handshake = field_text(node, "reality_handshake_domain")
            obfs_enabled = obfs_type = ""
            if node_type == "hysteria2":
                obfs = hysteria_obfs(inbound)
                if obfs:
                    obfs_enabled = "yes"
                    obfs_type = str(obfs.get("type"))
                else:
                    obfs_enabled = "no"
            emit(
                "NODE", tag, node_type,
                str(inbound.get("listen_port", "")),
                inbound_network(inbound), inbound_server_name(inbound),
                inbound_provider(inbound), preferred, has_uri, handshake,
                obfs_enabled, obfs_type,
                field_text(node, "port_hopping_enabled"),
                field_text(node, "port_hopping_range"),
            )
    elif action == "delete-info":
        tag = args[0]
        config = load_config()
        inbound = find_inbound(config, tag)
        if inbound is None:
            return
        try:
            node = load_state()["nodes"].get(tag, {})
        except ToolError:
            node = {}
        node = node if isinstance(node, dict) else {}
        provider = str(inbound_provider(inbound))
        base_domain = field_text(node, "base_domain")
        if not base_domain and provider:
            certificate = find_provider(config, provider)
            if certificate:
                base_domain = provider_base(certificate)
        proxied = field_text(node, "proxied")
        if not proxied:
            proxied = "true" if tag == "vless-ws-tls" else "false"
        origin_rule_ok = (
            "1" if field_text(node, "origin_rule_ok") in {"true", "1"} else "0"
        )
        emit(
            tag, str(inbound.get("type", "")),
            str(inbound.get("listen_port", "")), inbound_network(inbound),
            inbound_server_name(inbound), provider, base_domain,
            field_text(node, "record_id"), proxied, origin_rule_ok,
            field_text(node, "origin_rule_id"),
            field_text(node, "origin_rule_port") or "0",
            field_text(node, "preferred_domain"), field_text(node, "uri"),
        )
    elif action == "tls-context":
        tag = args[0]
        try:
            config = load_config()
            inbound = find_inbound(config, tag)
        except ToolError:
            inbound = None
        existing_domain = inbound_server_name(inbound) if inbound else ""
        try:
            node = load_state()["nodes"].get(tag, {})
        except ToolError:
            node = {}
        emit(existing_domain, field_text(node, "cleanup_pending"))
    elif action == "modifiable-list":
        config = load_config()
        try:
            nodes = load_state()["nodes"]
        except ToolError:
            nodes = {}
        inbounds = config.get("inbounds", [])
        if not isinstance(inbounds, list):
            return
        for inbound in inbounds:
            if not isinstance(inbound, dict):
                continue
            inbound_type = str(inbound.get("type", "")).lower()
            kind = ""
            detail = ""
            if inbound_type == "hysteria2":
                kind = "hysteria2"
                obfs = inbound.get("obfs")
                detail = (
                    str(obfs.get("type"))
                    if isinstance(obfs, dict) and obfs.get("type")
                    else "关闭"
                )
            elif inbound_type == "vless":
                tls = inbound.get("tls")
                reality = tls.get("reality") if isinstance(tls, dict) else None
                if isinstance(reality, dict) and reality.get("enabled") is True:
                    kind = "reality"
                    handshake = reality.get("handshake")
                    if isinstance(handshake, dict):
                        detail = str(handshake.get("server", ""))
            if not kind:
                continue
            tag = str(inbound.get("tag", ""))
            node = nodes.get(tag, {})
            emit(
                tag, inbound_type,
                str(inbound.get("listen_port", "")),
                inbound_network(inbound), kind, detail,
                field_text(node, "port_hopping_enabled"),
                field_text(node, "port_hopping_range"),
            )
    elif action == "hysteria-history":
        tag = args[0]
        try:
            node = load_state()["nodes"].get(tag, {})
        except ToolError:
            node = {}
        node = node if isinstance(node, dict) else {}
        try:
            inbound = find_inbound(load_config(), tag)
        except ToolError:
            inbound = None
        existed = ("domain" in node) or inbound is not None
        previous_hop_enabled = field_text(node, "port_hopping_enabled")
        previous_hop_port = field_text(node, "port")
        if not previous_hop_port and inbound is not None:
            previous_hop_port = str(inbound.get("listen_port", ""))
        emit(
            "1" if existed else "0", previous_hop_enabled, previous_hop_port
        )
    elif action == "update-meta":
        tag, kind, hop_enabled_arg, hop_range_arg = args[:4]
        state = load_json(STATE_PATH, "节点状态")
        nodes = state.get("nodes", {})
        node = nodes.get(tag) if isinstance(nodes, dict) else None
        if not isinstance(node, dict):
            fail(f"节点状态不存在：{tag}")
        uri = str(node.get("uri", ""))
        if not uri:
            fail(f"节点 {tag} 没有保存分享 URI")
        config = load_json(CONFIG_PATH, "配置")
        inbound = inbound_by_tag(config, tag)
        parts = urlsplit(uri)
        params = parse_qsl(parts.query, keep_blank_values=True)
        netloc = parts.netloc
        patch = {}
        hop_enabled_arg = hop_enabled_arg.lower()
        if kind == "reality":
            if parts.scheme != "vless":
                fail(f"节点 {tag} 保存的 URI 不是 VLESS URI")
            tls = inbound.get("tls")
            reality = tls.get("reality") if isinstance(tls, dict) else None
            handshake = (
                reality.get("handshake")
                if isinstance(reality, dict)
                else None
            )
            if not isinstance(handshake, dict):
                fail("配置中没有 Reality 握手信息")
            domain = str(handshake.get("server", ""))
            if not domain:
                fail("Reality 握手域名为空")
            params = replace_query_value(params, "sni", domain)
            patch["reality_handshake_domain"] = domain
        elif kind == "hysteria2":
            if parts.scheme != "hysteria2":
                fail(f"节点 {tag} 保存的 URI 不是 Hysteria2 URI")
            obfs = hysteria_obfs(inbound)
            hop_enabled = node.get("port_hopping_enabled") is True
            hop_range = str(node.get("port_hopping_range", ""))
            if hop_enabled_arg in {"yes", "true", "1"}:
                hop_enabled = True
            elif hop_enabled_arg in {"no", "false", "0"}:
                hop_enabled = False
            if hop_enabled_arg in {"yes", "true", "1", "no", "false", "0"}:
                hop_range = hop_range_arg if hop_enabled else ""
            if hop_enabled and not hop_range:
                fail("端口跳跃范围为空")
            base_port = str(node.get("port", ""))
            if not hop_enabled and not base_port:
                fail(f"节点 {tag} 没有保存监听端口")
            netloc = replace_netloc_port(parts.netloc, hop_range if hop_enabled else base_port)
            if obfs:
                obfs_type = str(obfs.get("type"))
                obfs_password = str(obfs.get("password"))
                params = replace_query_value(params, "obfs", obfs_type)
                params = replace_query_value(params, "obfs-password", obfs_password)
                patch.update(
                    obfs_enabled=True, obfs_type=obfs_type,
                    obfs_password=obfs_password,
                )
            else:
                params = [
                    (key, value) for key, value in params
                    if key not in {"obfs", "obfs-password"}
                ]
                patch.update(
                    obfs_enabled=False, obfs_type="", obfs_password=""
                )
            patch.update(
                port_hopping_enabled=hop_enabled, port_hopping_range=hop_range
            )
        else:
            fail(f"未知节点修改类型：{kind}")
        patch["uri"] = urlunsplit(
            (parts.scheme, netloc, parts.path, urlencode(params), parts.fragment)
        )
        patch["updated_at"] = utc_now()
        node.update(patch)
        state["nodes"][tag] = node
        write_state(state)
        print(patch["uri"])
    else:
        fail(f"未知节点操作：{action}")


def api_request(token, method, path, body=None):
    data = json.dumps(body).encode("utf-8") if body is not None else None
    request = urllib.request.Request(
        API + path,
        data=data,
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "User-Agent": "sb.sh/1.0",
        },
        method=method,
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


def get_zone(token, base_domain):
    query = urllib.parse.urlencode({"name": base_domain})
    zones = api_request(token, "GET", f"/zones?{query}")
    if not isinstance(zones, list) or not zones:
        fail(f"Cloudflare 中未找到 Zone：{base_domain}")
    zone = zones[0]
    if zone.get("status") != "active":
        fail(f"Cloudflare Zone {base_domain} 尚未激活，状态：{zone.get('status')}")
    return zone


def get_records(token, zone_id, fqdn):
    query = urllib.parse.urlencode({"name": fqdn})
    records = api_request(token, "GET", f"/zones/{zone_id}/dns_records?{query}")
    return records if isinstance(records, list) else []


def dns_has_a(fqdn, expected_ip=None, exclude_ip=None):
    query = urllib.parse.urlencode({"name": fqdn, "type": "A", "sb": str(time.time_ns())})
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
            answer.get("data") for answer in payload.get("Answer", [])
            if answer.get("type") == 1
        ]
        if expected_ip is not None and expected_ip in answer_ips:
            return True
        if expected_ip is None and any(ip != exclude_ip for ip in answer_ips):
            return True
    return False


def ensure_origin_rule(token, zone, fqdn, origin_port):
    query = urllib.parse.urlencode({"phase": "http_request_origin"})
    rulesets = api_request(token, "GET", f"/zones/{zone['id']}/rulesets?{query}")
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
    phase_ruleset = next((
        ruleset for ruleset in rulesets
        if isinstance(ruleset, dict) and ruleset.get("phase") == "http_request_origin"
    ), None)
    if phase_ruleset is None:
        result = api_request(
            token,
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
        detail = api_request(token, "GET", f"/zones/{zone['id']}/rulesets/{ruleset_id}")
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
            token, "PUT", f"/zones/{zone['id']}/rulesets/{ruleset_id}", {"rules": rules}
        )
    rule_id = ""
    if isinstance(result, dict):
        for result_rule in result.get("rules", []):
            if isinstance(result_rule, dict) and result_rule.get("ref") == rule_ref:
                rule_id = result_rule.get("id", "")
                break
    return rule_id


def ensure_record(token, zone, base_domain, fqdn, expected_ip,
                  timeout_seconds, initial_delay, poll_interval, proxied):
    if not fqdn.endswith("." + base_domain):
        fail(f"域名 {fqdn} 不属于 {base_domain}")
    label = fqdn[: -(len(base_domain) + 1)]
    if not label or "." in label:
        fail("随机节点域名必须是单级子域名")
    records = get_records(token, zone["id"], fqdn)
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
        if (record.get("content") == expected_ip
                and record.get("proxied") == proxied
                and record.get("ttl") == 1):
            record_id = record["id"]
            record_state = "unchanged"
        else:
            result = api_request(token, "PUT", f"/zones/{zone['id']}/dns_records/{record['id']}", desired)
            record_id = result["id"]
            record_state = "updated"
    else:
        result = api_request(token, "POST", f"/zones/{zone['id']}/dns_records", desired)
        record_id = result["id"]
        record_state = "created"
    print(
        f"DNS 记录状态：{record_state}；A {fqdn} -> {expected_ip}；"
        f"TTL Auto；Cloudflare Proxy {'已开启' if proxied else '已关闭'}",
        file=sys.stderr,
    )
    print(
        f"等待 Cloudflare DNS 生效，首次查询前等待 {initial_delay} 秒，最长 {timeout_seconds} 秒...",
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
            return SEP.join(("DNS_OK", fqdn, expected_ip, record_id, record_state, str(elapsed)))
        elapsed = int(time.monotonic() - started)
        if elapsed >= timeout_seconds:
            print(
                f"A 记录已写入 Cloudflare，但 {fqdn} 在 "
                f"{timeout_seconds} 秒内"
                + (
                    "仍未通过 DoH 查询到 Cloudflare 边缘 A 记录；"
                    "将保留记录并继续。"
                    if proxied
                    else f"仍未通过 DoH 查询到目标 IPv4 {expected_ip}；"
                    "将保留记录并继续。"
                ),
                file=sys.stderr,
            )
            return SEP.join(("DNS_PENDING", fqdn, expected_ip, record_id, record_state, str(elapsed)))
        if elapsed - last_notice >= 15:
            print(f"DNS 尚未生效，已等待 {elapsed} 秒...", file=sys.stderr)
            last_notice = elapsed
        time.sleep(min(poll_interval, max(0, timeout_seconds - elapsed)))


def delete_origin_rule(token, zone, fqdn):
    query = urllib.parse.urlencode({"phase": "http_request_origin"})
    rulesets = api_request(token, "GET", f"/zones/{zone['id']}/rulesets?{query}")
    if not isinstance(rulesets, list):
        rulesets = []
    phase_ruleset = next((
        ruleset for ruleset in rulesets
        if isinstance(ruleset, dict) and ruleset.get("phase") == "http_request_origin"
    ), None)
    if phase_ruleset is None:
        return
    ruleset_id = phase_ruleset["id"]
    detail = api_request(token, "GET", f"/zones/{zone['id']}/rulesets/{ruleset_id}")
    rules = detail.get("rules", []) if isinstance(detail, dict) else []
    expression = f'(http.host eq "{fqdn}")'
    remaining = [
        rule for rule in rules
        if not (
            isinstance(rule, dict)
            and (
                rule.get("ref") == "sb_vless_ws_tls"
                or rule.get("expression") == expression
            )
        )
    ]
    if len(remaining) != len(rules):
        api_request(token, "PUT", f"/zones/{zone['id']}/rulesets/{ruleset_id}", {"rules": remaining})


def delete_record(token, zone, fqdn, requested_id):
    records = get_records(token, zone["id"], fqdn)
    matching = [
        record
        for record in records
        if isinstance(record, dict)
        and record.get("type") == "A"
        and (not requested_id or record.get("id") == requested_id)
    ]
    for record in matching:
        api_request(token, "DELETE", f"/zones/{zone['id']}/dns_records/{record['id']}")


def handle_cloudflare(action):
    fields = read_fields()
    token = fields[0].strip()
    args = fields[1:]
    if action == "check-zone":
        base_domain = args[0]
        zone = get_zone(token, base_domain)
        api_request(token, "GET", f"/zones/{zone['id']}/dns_records?per_page=1")
        emit("ZONE_OK", str(zone.get("name")), str(zone.get("id")))
    elif action == "record-exists":
        base_domain, fqdn = args[:2]
        zone = get_zone(token, base_domain)
        print("yes" if get_records(token, zone["id"], fqdn) else "no")
    elif action == "ensure-node-dns":
        (base_domain, fqdn, expected_ip, origin_port_raw, timeout_raw,
         initial_delay_raw, poll_interval_raw, proxied_raw) = args[:8]
        timeout_seconds = int(timeout_raw)
        initial_delay = int(initial_delay_raw)
        poll_interval = int(poll_interval_raw)
        proxied = proxied_raw.lower() in {"true", "yes", "1"}
        zone = get_zone(token, base_domain)
        if origin_port_raw:
            try:
                rule_id = ensure_origin_rule(token, zone, fqdn, int(origin_port_raw))
                emit("ORIGIN_OK", fqdn, origin_port_raw, rule_id)
            except Exception as exc:
                message = exc.message if isinstance(exc, ToolError) else str(exc)
                if message:
                    print(message, file=sys.stderr)
                emit("ORIGIN_FAIL", fqdn)
        else:
            emit("ORIGIN_SKIP")
        result = ensure_record(token, zone, base_domain, fqdn, expected_ip,
                               timeout_seconds, initial_delay, poll_interval, proxied)
        print(result)
    elif action == "cleanup-node-dns":
        base_domain, fqdn, record_id, proxied_raw = args[:4]
        zone = get_zone(token, base_domain)
        if proxied_raw.lower() in {"true", "yes", "1"}:
            try:
                delete_origin_rule(token, zone, fqdn)
                emit("ORIGIN_OK", fqdn)
            except Exception as exc:
                message = exc.message if isinstance(exc, ToolError) else str(exc)
                if message:
                    print(message, file=sys.stderr)
                emit("ORIGIN_FAIL", fqdn)
        try:
            delete_record(token, zone, fqdn, record_id)
            emit("RECORD_OK", fqdn)
        except Exception as exc:
            message = exc.message if isinstance(exc, ToolError) else str(exc)
            if message:
                print(message, file=sys.stderr)
            emit("RECORD_FAIL", fqdn)
    else:
        fail(f"未知 Cloudflare 操作：{action}")


def main():
    global CONFIG_PATH, STATE_PATH
    sys.stdout.reconfigure(line_buffering=True, newline="\n")
    sys.stderr.reconfigure(newline="\n")
    if len(sys.argv) < 5:
        fail("无效的 Python 辅助调用", 2)
    CONFIG_PATH = Path(sys.argv[1])
    STATE_PATH = Path(sys.argv[2])
    group = sys.argv[3]
    action = sys.argv[4]
    args = sys.argv[5:]
    try:
        if group == "config":
            handle_config(action, args)
        elif group == "state":
            handle_state(action, args)
        elif group == "node":
            handle_node(action, args)
        elif group == "cloudflare":
            handle_cloudflare(action)
        else:
            fail(f"未知辅助模块：{group}")
    except ToolError as exc:
        if exc.message:
            print(exc.message, file=sys.stderr)
        return exc.code
    return 0


if __name__ == "__main__":
    sys.exit(main())
SB_HELPER_PY
        then
            rm -f -- "$helper_file"
            return 1
        fi
        if ! chmod 0600 "$helper_file"; then
            rm -f -- "$helper_file"
            return 1
        fi
    fi
    SB_PY_HELPER="$helper_file"
}

run_helper_root() {
    ensure_python_helper || return 1
    run_as_root python3 "$SB_PY_HELPER" \
        "$CONFIG_FILE" "$NODE_STATE_FILE" "$@"
}

config_tool() {
    run_helper_root config "$@"
}

node_tool() {
    run_helper_root node "$@"
}

node_state_tool() {
    run_helper_root state "$@"
}

cloudflare_tool() {
    local action="$1"
    local token="$2"
    shift 2

    ensure_python_helper || return 1
    printf '%s\0' "$token" "$@" |
        python3 "$SB_PY_HELPER" \
            "$CONFIG_FILE" "$NODE_STATE_FILE" cloudflare "$action"
}

start_and_verify_service() {
    if ! run_as_root systemctl enable "$SERVICE_NAME" >/dev/null 2>&1; then
        warn "设置 ${SERVICE_NAME} 开机自启失败。"
        return 1
    fi
    if is_service_active; then
        confirm_service_restart "安装" || return 0
    else
        confirm_service_start || return 0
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

    if is_service_active; then
        ok "${APP_NAME} ${DOWNLOADED_VERSION} 安装完成，服务已启动。"
    else
        ok "${APP_NAME} ${DOWNLOADED_VERSION} 安装完成。"
        notice "服务当前处于停止状态，可稍后手动启动。"
    fi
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
    if is_service_active; then
        was_active=1
    fi
    if [[ "$was_active" -eq 1 ]]; then
        confirm_service_restart "更新程序" || return 0
    fi
    if ! install_service_unit; then
        return 1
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
    while IFS="$ROW_SEP" read -r tag base email data_directory references; do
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

    while IFS="$ROW_SEP" read -r tag base email data_directory references; do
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
    local found
    local existing_tag=""
    local existing_references=""
    local data_directory
    local restart_needed=0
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

    IFS="$ROW_SEP" read -r found existing_tag existing_email existing_token \
        existing_references \
        <<<"$(config_tool cert-lookup "$base_domain" 2>/dev/null || true)"
    if [[ "$found" == "1" && -n "$existing_tag" ]]; then
        tag="$existing_tag"
        [[ -n "$existing_references" ]] && restart_needed=1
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
    if [[ "$restart_needed" -eq 1 ]]; then
        confirm_service_restart "更新证书组" || return 1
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

    if ! backup_config_once; then
        warn "备份配置失败。"
        return 1
    fi
    if ! config_tool upsert-cert-fields < \
        <(printf '%s\0' "$tag" "$base_domain" "$data_directory" "$email" "$token"); then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        return 1
    fi

    if ! validate_config_change_or_restore "$CONFIG_BACKUP_FILE" \
        "证书组配置校验失败，已恢复原配置。"; then
        return 1
    fi

    if [[ "$restart_needed" -eq 1 ]] && is_service_active; then
        if ! restart_service_with_config_rollback "$CONFIG_BACKUP_FILE" \
            "服务重启失败，已恢复原证书组配置。" \
            "服务未正常运行，已恢复原证书组配置。"; then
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

    while IFS="$ROW_SEP" read -r tag base email data_directory references; do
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
    while IFS="$ROW_SEP" read -r -a pending_fields; do
        pending_tag="${pending_fields[0]:-}"
        pending_provider="${pending_fields[3]:-}"
        [[ -n "$pending_tag" ]] || continue
        if [[ "$pending_provider" == "$selected_tag" ]]; then
            warn "证书组 ${selected_tag} 仍被待清理节点 ${pending_tag} 使用。"
            warn "请先在节点管理中完成 Cloudflare 资源清理。"
            return 1
        fi
    done <<<"$(node_tool pending-list 2>/dev/null || true)"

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
    if ! validate_config_change_or_restore "$CONFIG_BACKUP_FILE" \
        "配置校验失败，已恢复原配置。"; then
        return 1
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
    local references
    local status
    local not_after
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
    rows=$(config_tool cert-statuses 2>/dev/null || true)
    if [[ -z "$rows" ]]; then
        notice "尚未配置 ACME 证书组。"
        return 1
    fi

    while IFS="$ROW_SEP" read -r tag base_domain email status not_after references; do
        [[ -n "$tag" ]] || continue
        found=1
        if [[ "$status" == "ok" ]]; then
            ok "${tag}：已签发，到期时间 ${not_after}"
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
    local marker
    local tag
    local node_type
    local port
    local network
    local domain
    local provider
    local preferred
    local has_uri
    local handshake_domain
    local obfs_enabled
    local obfs_type
    local hop_enabled
    local hop_range
    local count=0
    local pending_count=0

    if ! require_root; then
        return 1
    fi
    rows=$(node_tool list-details 2>/dev/null || true)
    if [[ -z "$rows" ]]; then
        notice "当前没有已创建的节点。"
        return 1
    fi

    echo "---------- 当前节点 ----------"
    while IFS="$ROW_SEP" read -r marker tag node_type port network domain provider preferred has_uri handshake_domain obfs_enabled obfs_type hop_enabled hop_range; do
        case "$marker" in
        PENDING)
            pending_count="$tag"
            continue
            ;;
        NODE) ;;
        *) continue ;;
        esac
        count=$((count + 1))
        echo "${count}. ${tag}"
        echo "   类型：${node_type}"
        echo "   端口：${port}/${network^^}"
        echo "   域名：${domain:--}"
        echo "   证书组：${provider:--}"
        echo "   优选域名：${preferred:-无}"
        if [[ -n "$handshake_domain" ]]; then
            echo "   Reality 握手域名：${handshake_domain}"
        fi
        if [[ "$node_type" == "hysteria2" ]]; then
            if [[ "$obfs_enabled" == "yes" ]]; then
                echo "   Hysteria2 混淆：${obfs_type}"
            else
                echo "   Hysteria2 混淆：关闭"
            fi
            if [[ "$hop_enabled" == "true" ]]; then
                echo "   端口跳跃：${hop_range:-$HY2_PORT_HOP_RANGE}/UDP"
            else
                echo "   端口跳跃：关闭"
            fi
        fi
        echo "   分享 URI：$([[ "$has_uri" == "yes" ]] && echo 已保存 || echo 未保存)"
    done <<<"$rows"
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
    while IFS="$ROW_SEP" read -r tag node_type port network domain provider; do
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

select_modifiable_node_tag() {
    local rows
    local tag
    local node_type
    local port
    local network
    local kind
    local detail
    local count=0
    local choice
    local index
    local label
    local hop_enabled
    local hop_range
    local -a tags=()
    local -a kinds=()
    local -a ports=()
    local -a networks=()

    rows=$(node_tool modifiable-list 2>/dev/null || true)
    if [[ -z "$rows" ]]; then
        notice "当前没有可修改的 VLESS Reality 或 Hysteria2 节点。"
        return 1
    fi
    while IFS="$ROW_SEP" read -r tag node_type port network kind detail hop_enabled hop_range; do
        [[ -n "$tag" ]] || continue
        count=$((count + 1))
        tags+=("$tag")
        kinds+=("$kind")
        ports+=("$port")
        networks+=("$network")
        case "$kind" in
        reality) label="VLESS Reality" ;;
        hysteria2) label="Hysteria2" ;;
        *) label="$node_type" ;;
        esac
        echo "${count}. ${tag}（${label}，${port}/${network^^}）"
        case "$kind" in
        reality) echo "   当前握手域名：${detail:--}" ;;
        hysteria2)
            echo "   当前混淆：${detail:--}"
            if [[ "$hop_enabled" == "true" ]]; then
                echo "   端口跳跃：${hop_range:-$HY2_PORT_HOP_RANGE}/UDP"
            else
                echo "   端口跳跃：关闭"
            fi
            ;;
        esac
    done <<<"$rows"
    read -rp "请选择节点 [1-${count}]: " choice || return 1
    if [[ ! "$choice" =~ ^[0-9]+$ ]] || ((choice < 1 || choice > count)); then
        warn "无效选择。"
        return 1
    fi
    index=$((choice - 1))
    SELECTED_NODE_TAG="${tags[$index]}"
    SELECTED_NODE_KIND="${kinds[$index]}"
    SELECTED_NODE_PORT="${ports[$index]}"
    SELECTED_NODE_NETWORK="${networks[$index]}"
}

wait_for_node_listener() {
    local port="$1"
    local network="$2"
    local attempt
    local listeners

    if ! command -v ss >/dev/null 2>&1; then
        warn "未找到 ss，无法检查节点监听状态。"
        return 0
    fi
    for attempt in 1 2 3 4 5; do
        if [[ "$network" == "udp" ]]; then
            listeners=$(run_as_root ss -H -lun 2>/dev/null || true)
        else
            listeners=$(run_as_root ss -H -ltn 2>/dev/null || true)
        fi
        if awk -v port="$port" '
            {
                fields = split($4, parts, ":")
                if (parts[fields] == port) found = 1
            }
            END { exit !found }
        ' <<<"$listeners"; then
            return 0
        fi
        sleep 1
    done
    warn "未检测到 ${network^^} 端口 ${port} 的监听项。"
    return 1
}

reload_sing_box_for_node_edit() {
    local can_reload

    can_reload=$(run_as_root systemctl show -p CanReload --value "$SERVICE_NAME" 2>/dev/null || true)
    if [[ "$can_reload" == "yes" ]]; then
        notice "正在重载 ${APP_NAME} 配置..."
        run_as_root systemctl reload "$SERVICE_NAME"
        return
    fi
    notice "${APP_NAME} 服务不支持重载，正在重启服务..."
    run_as_root systemctl restart "$SERVICE_NAME"
}

restore_node_edit_runtime() {
    local snapshot="$1"
    local ensure_running="${2:-0}"

    restore_config_backup "$snapshot" ||
        warn "恢复原配置失败，请手动检查 ${CONFIG_FILE}。"
    if [[ "$ensure_running" -eq 1 ]]; then
        if ! reload_sing_box_for_node_edit >/dev/null 2>&1; then
            run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
        fi
        if ! is_service_active; then
            run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
        fi
        if ! is_service_active; then
            warn "恢复修改前配置后 ${APP_NAME} 未正常运行。"
            show_service_failure
        fi
    fi
    rm -f -- "$snapshot"
}

apply_node_config_change() {
    local action="$1"
    local snapshot
    local binary
    local was_active=0
    shift

    NODE_EDIT_CONFIG_SNAPSHOT=""
    NODE_EDIT_SERVICE_WAS_ACTIVE=0
    binary=$(get_sing_box_bin)
    if [[ -z "$binary" || ! -x "$binary" ]]; then
        warn "未找到可用的 ${APP_NAME} 可执行文件。"
        return 1
    fi
    snapshot=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.node-edit.XXXXXX") || return 1
    if ! run_as_root cp -- "$CONFIG_FILE" "$snapshot" || ! chmod 0600 "$snapshot"; then
        rm -f -- "$snapshot"
        warn "无法保存本次修改的临时回滚快照。"
        return 1
    fi

    if ! config_tool "$action" "$@"; then
        rm -f -- "$snapshot"
        return 1
    fi
    if ! validate_config_change_or_restore "$snapshot" \
        "新配置校验失败，未重载服务。" \
        "恢复原配置失败，请手动检查 ${CONFIG_FILE}。" "$binary"; then
        rm -f -- "$snapshot"
        return 1
    fi

    if is_service_active; then
        was_active=1
    fi
    if [[ "$was_active" -eq 1 ]]; then
        if ! reload_sing_box_for_node_edit; then
            restore_node_edit_runtime "$snapshot" 1
            warn "${APP_NAME} 重载或重启失败，已尝试恢复原配置。"
            show_service_failure
            return 1
        fi
        sleep 1
        if ! is_service_active; then
            restore_node_edit_runtime "$snapshot" 1
            warn "${APP_NAME} 应用新配置后未正常运行，已尝试恢复原配置。"
            show_service_failure
            return 1
        fi
        if ! wait_for_node_listener "$SELECTED_NODE_PORT" "$SELECTED_NODE_NETWORK"; then
            restore_node_edit_runtime "$snapshot" 1
            warn "节点监听检查失败，已尝试恢复原配置。"
            return 1
        fi
    else
        notice "服务当前未运行，配置已写入，将在下次启动时生效。"
    fi

    NODE_EDIT_CONFIG_SNAPSHOT="$snapshot"
    NODE_EDIT_SERVICE_WAS_ACTIVE="$was_active"
}

save_modified_node_info() {
    local tag="$1"
    local kind="$2"
    local hop_enabled="${3:-}"
    local hop_range="${4:-}"
    local uri

    if ! uri=$(node_tool update-meta "$tag" "$kind" "$hop_enabled" "$hop_range"); then
        warn "写入节点信息失败，请手动检查 ${NODE_STATE_FILE}。"
        return 1
    fi
    if [[ -z "$uri" ]]; then
        warn "读取更新后的节点 URI 失败。"
        return 1
    fi
    printf '%s\n' "$uri"
}

apply_node_config_change_and_state() {
    local tag="$1"
    local kind="$2"
    local hop_enabled="$3"
    local hop_range="$4"
    local action="$5"
    local snapshot
    local service_was_active
    local uri
    shift 5

    if ! backup_node_state; then
        warn "备份节点状态失败，已取消修改。"
        return 1
    fi
    if ! apply_node_config_change "$action" "$@"; then
        clear_node_state_backup
        return 1
    fi
    snapshot="$NODE_EDIT_CONFIG_SNAPSHOT"
    service_was_active="$NODE_EDIT_SERVICE_WAS_ACTIVE"
    NODE_EDIT_CONFIG_SNAPSHOT=""
    NODE_EDIT_SERVICE_WAS_ACTIVE=0

    if ! uri=$(save_modified_node_info "$tag" "$kind" "$hop_enabled" "$hop_range"); then
        if [[ "$service_was_active" -eq 1 ]]; then
            restore_node_edit_runtime "$snapshot" 1
        else
            restore_node_edit_runtime "$snapshot"
        fi
        restore_node_state_backup ||
            warn "恢复节点状态失败，请手动检查 ${NODE_STATE_FILE}。"
        clear_node_state_backup
        warn "写入节点信息失败，已恢复原配置和节点状态。"
        return 1
    fi

    clear_node_state_backup
    rm -f -- "$snapshot"
    printf '%s\n' "$uri"
}

install_hy2_port_hopping_helper() {
    local helper_file

    helper_file=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.hy2-hop.XXXXXX") || return 1
    cat >"$helper_file" <<'SH'
#!/bin/sh
set -eu

table="sing_box_hy2_hop"

usage() {
    echo "用法：hy2-port-hop.sh start|stop 目标端口 起始端口 结束端口" >&2
    exit 2
}

[ "$#" -eq 4 ] || usage
action=$1
target=$2
start=$3
end=$4

for value in "$target" "$start" "$end"; do
    case "$value" in
    "" | *[!0-9]*) usage ;;
    esac
done
[ "$target" -ge 1 ] && [ "$target" -le 65535 ] || usage
[ "$start" -ge 1 ] && [ "$end" -le 65535 ] && [ "$start" -le "$end" ] || usage

iface=""
if command -v ip >/dev/null 2>&1; then
    iface=$(ip route show default 2>/dev/null | awk '/^default/ { print $5; exit }')
fi
[ -n "$iface" ] || iface="eth0"
case "$iface" in
*[!A-Za-z0-9_.:-]*)
    echo "无法识别默认网络接口。" >&2
    exit 1
    ;;
esac

start_nft() {
    command -v nft >/dev/null 2>&1 || return 1
    nft delete table inet "$table" >/dev/null 2>&1 || true
    nft add table inet "$table" || return 1
    if ! nft "add chain inet $table prerouting { type nat hook prerouting priority dstnat; policy accept; }"; then
        nft delete table inet "$table" >/dev/null 2>&1 || true
        return 1
    fi
    if ! nft add rule inet "$table" prerouting \
        iifname "$iface" udp dport "${start}-${end}" redirect to ":$target"; then
        nft delete table inet "$table" >/dev/null 2>&1 || true
        return 1
    fi
    if ! nft "add chain inet $table input_hy2_guard { type filter hook input priority -5; policy accept; }"; then
        nft delete table inet "$table" >/dev/null 2>&1 || true
        return 1
    fi
    if ! nft add rule inet "$table" input_hy2_guard \
        iifname "$iface" udp dport "$target" \
        ct original proto-dst "${start}-${end}" accept; then
        nft delete table inet "$table" >/dev/null 2>&1 || true
        return 1
    fi
    if ! nft add rule inet "$table" input_hy2_guard \
        iifname "$iface" udp dport "$target" drop; then
        nft delete table inet "$table" >/dev/null 2>&1 || true
        return 1
    fi
}

stop_rules() {
    nft delete table inet "$table" >/dev/null 2>&1 || true
}

case "$action" in
start)
    if start_nft; then
        exit 0
    fi
    echo "创建 nftables 端口跳跃规则失败。" >&2
    exit 1
    ;;
stop)
    stop_rules
    ;;
*)
    usage
    ;;
esac
SH
    if ! run_as_root install -d -m 0755 -o root -g root \
        "$(dirname "$HY2_PORT_HOP_HELPER")"; then
        rm -f -- "$helper_file"
        return 1
    fi
    if ! run_as_root install -m 0755 -o root -g root \
        -- "$helper_file" "$HY2_PORT_HOP_HELPER"; then
        rm -f -- "$helper_file"
        return 1
    fi
    rm -f -- "$helper_file"
}

hy2_port_hopping_service_active() {
    run_as_root systemctl is-active --quiet "$HY2_PORT_HOP_SERVICE"
}

enable_hy2_port_hopping() {
    local port="$1"
    local range="$HY2_PORT_HOP_RANGE"
    local start="${range%-*}"
    local end="${range#*-}"
    local unit_file

    if ! validate_port "$port"; then
        warn "Hysteria2 监听端口无效，无法启用端口跳跃。"
        return 1
    fi
    if [[ "$port" != "443" ]]; then
        warn "端口跳跃策略要求 Hysteria2 监听 UDP 443，当前端口为 ${port}。"
        return 1
    fi
    if ! command -v nft >/dev/null 2>&1; then
        warn "未检测到 nftables，无法启用端口跳跃。"
        return 1
    fi
    if ! install_hy2_port_hopping_helper; then
        warn "安装端口跳跃辅助脚本失败。"
        return 1
    fi

    unit_file=$(mktemp "${TMPDIR:-/tmp}/${APP_NAME}.hy2-hop-unit.XXXXXX") || return 1
    cat >"$unit_file" <<EOF
[Unit]
Description=sing-box Hysteria2 UDP port hopping
After=network-online.target ${SERVICE_NAME}.service nftables.service
PartOf=nftables.service
ReloadPropagatedFrom=nftables.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=${HY2_PORT_HOP_HELPER} start ${port} ${start} ${end}
ExecReload=${HY2_PORT_HOP_HELPER} start ${port} ${start} ${end}
ExecStop=${HY2_PORT_HOP_HELPER} stop ${port} ${start} ${end}

[Install]
WantedBy=multi-user.target
EOF
    if ! run_as_root install -m 0644 -o root -g root \
        -- "$unit_file" "$HY2_PORT_HOP_SERVICE_FILE"; then
        rm -f -- "$unit_file"
        warn "写入端口跳跃 systemd 服务失败。"
        return 1
    fi
    rm -f -- "$unit_file"

    if ! run_as_root systemctl daemon-reload ||
        ! run_as_root systemctl enable "$HY2_PORT_HOP_SERVICE" >/dev/null 2>&1 ||
        ! run_as_root systemctl restart "$HY2_PORT_HOP_SERVICE"; then
        warn "启动端口跳跃服务失败。"
        run_as_root journalctl -u "$HY2_PORT_HOP_SERVICE" -n 20 --no-pager >&2 || true
        run_as_root systemctl disable --now "$HY2_PORT_HOP_SERVICE" >/dev/null 2>&1 || true
        return 1
    fi
    sleep 1
    if ! run_as_root systemctl is-active --quiet "$HY2_PORT_HOP_SERVICE"; then
        warn "端口跳跃服务未保持运行。"
        run_as_root journalctl -u "$HY2_PORT_HOP_SERVICE" -n 20 --no-pager >&2 || true
        run_as_root systemctl disable --now "$HY2_PORT_HOP_SERVICE" >/dev/null 2>&1 || true
        return 1
    fi
}

disable_hy2_port_hopping() {
    local port="$1"
    local range="$HY2_PORT_HOP_RANGE"
    local start="${range%-*}"
    local end="${range#*-}"

    if [[ -f "$HY2_PORT_HOP_SERVICE_FILE" ]]; then
        if ! run_as_root systemctl disable --now "$HY2_PORT_HOP_SERVICE" >/dev/null 2>&1; then
            warn "停止端口跳跃 systemd 服务失败。"
            return 1
        fi
        run_as_root systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    if [[ -x "$HY2_PORT_HOP_HELPER" ]]; then
        if ! run_as_root "$HY2_PORT_HOP_HELPER" stop "$port" "$start" "$end"; then
            warn "清理端口跳跃规则失败。"
            return 1
        fi
    fi
}

print_hysteria2_hop_notice() {
    local port="$1"
    local enabled="$2"

    if [[ "$enabled" -eq 1 ]]; then
        notice "外部直连 UDP ${port} 已关闭（仅影响 UDP，TCP ${port} 不受影响）。"
        notice "只允许经 ${HY2_PORT_HOP_RANGE} NAT 重定向后的 Hysteria2 流量。"
        notice "请确认 VPS 防火墙和云安全组已放行 UDP ${HY2_PORT_HOP_RANGE}。"
    else
        notice "外部直连 UDP ${port} 已放行；请确认云安全组同样放行。"
    fi
}

set_hysteria2_port_hopping() {
    local tag="$1"
    local port="$2"
    local state_has_uri
    local state_enabled
    local service_active=0
    local target_enabled
    local answer
    local uri

    IFS="$ROW_SEP" read -r state_has_uri state_enabled _ \
        <<<"$(node_state_tool edit-info "$tag" 2>/dev/null || true)"
    if [[ "$state_has_uri" != "yes" ]]; then
        warn "节点 ${tag} 没有保存分享 URI，无法更新端口跳跃节点信息。"
        return 1
    fi
    if hy2_port_hopping_service_active; then
        service_active=1
    fi

    if [[ "$state_enabled" == "true" && "$service_active" -eq 1 ]]; then
        target_enabled=0
        read -rp "关闭端口跳跃后所有客户端都需更新，确认继续? [y/N]: " answer || return 1
        if ! answer_is_yes "$answer"; then
            echo "已取消。"
            return 0
        fi
    elif [[ "$state_enabled" == "true" ]]; then
        target_enabled=1
        notice "节点状态为开启，但守卫服务未运行，将修复端口跳跃。"
    elif [[ "$service_active" -eq 1 ]]; then
        target_enabled=0
        notice "节点状态为关闭，但守卫规则仍在运行，将清理异常规则。"
    else
        target_enabled=1
    fi

    if [[ "$target_enabled" -eq 0 ]]; then
        if ! disable_hy2_port_hopping "$port"; then
            return 1
        fi
        if ! uri=$(save_modified_node_info "$tag" "hysteria2" "no" ""); then
            warn "更新节点信息失败，正在恢复端口跳跃规则。"
            enable_hy2_port_hopping "$port" || true
            return 1
        fi
        echo
        if [[ "$state_enabled" != "true" && "$service_active" -eq 1 ]]; then
            ok "Hysteria2 异常端口跳跃规则已清理。"
        else
            ok "Hysteria2 端口跳跃已关闭。"
        fi
        echo "客户端端口：${port}/UDP"
        echo "新的分享 URI："
        echo -e "${green}${uri}${none}"
        print_hysteria2_hop_notice "$port" 0
        return
    fi

    if ! enable_hy2_port_hopping "$port"; then
        return 1
    fi
    if ! uri=$(save_modified_node_info "$tag" "hysteria2" "yes" "$HY2_PORT_HOP_RANGE"); then
        warn "更新节点信息失败，正在关闭端口跳跃规则。"
        disable_hy2_port_hopping "$port" || true
        return 1
    fi
    echo
    if [[ "$state_enabled" == "true" ]]; then
        ok "Hysteria2 端口跳跃守卫已修复。"
    else
        ok "Hysteria2 端口跳跃已开启。"
    fi
    echo "服务端监听端口：${port}/UDP"
    echo "客户端跳跃范围：${HY2_PORT_HOP_RANGE}/UDP"
    echo "新的分享 URI："
    echo -e "${green}${uri}${none}"
    print_hysteria2_hop_notice "$port" 1
}

rollback_hysteria2_creation() {
    local port="$1"
    local service_was_active="$2"
    local node_existed="$3"
    local previous_hop_enabled="$4"
    local previous_hop_port="$5"
    local cleanup_tls="$6"

    disable_hy2_port_hopping "$port" ||
        warn "回滚端口跳跃规则失败，请手动检查 nftables。"
    restore_config_backup "$CONFIG_BACKUP_FILE" ||
        warn "恢复创建前的 sing-box 配置失败，请手动检查 ${CONFIG_FILE}。"
    if [[ "$service_was_active" -eq 1 ]]; then
        if ! reload_sing_box_for_node_edit >/dev/null 2>&1; then
            run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
        fi
        if ! is_service_active; then
            run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
        fi
        if ! is_service_active; then
            warn "回滚后 ${APP_NAME} 未正常运行。"
            show_service_failure
        fi
    fi
    restore_node_state_backup ||
        warn "恢复节点状态失败，请手动检查 ${NODE_STATE_FILE}。"
    clear_node_state_backup
    if [[ "$node_existed" -eq 0 ]]; then
        node_state_tool delete "hysteria2" >/dev/null 2>&1 || true
    fi
    if [[ "$previous_hop_enabled" == "true" ]]; then
        enable_hy2_port_hopping "$previous_hop_port" ||
            warn "恢复原端口跳跃规则失败，请手动检查 nftables。"
    fi
    if [[ "$cleanup_tls" -eq 1 ]]; then
        cleanup_new_hysteria2_tls_resources || true
    fi
}

cleanup_new_hysteria2_tls_resources() {
    [[ -z "${TLS_NODE_PREVIOUS_DOMAIN:-}" ]] || return 0
    [[ -n "${TLS_NODE_DOMAIN:-}" && -n "${TLS_NODE_CERT_TAG:-}" ]] || return 0
    if ! cleanup_cloudflare_node_resources \
        "$TLS_NODE_CERT_TAG" "$TLS_NODE_CERT_BASE" "$TLS_NODE_DOMAIN" \
        "$TLS_NODE_RECORD_ID" "$TLS_NODE_PROXIED"; then
        warn "回滚 Cloudflare A 记录或 Origin Rule 未完全成功，请手动检查。"
        return 1
    fi
}

select_hysteria2_obfs_type() {
    local choice

    while :; do
        echo "请选择混淆类型:" >&2
        echo "  1. Salamander" >&2
        echo "  2. Gecko" >&2
        read -rp "请输入选项 [1-2]: " choice || return 1
        case "$choice" in
        1)
            printf '%s\n' "salamander"
            return 0
            ;;
        2)
            printf '%s\n' "gecko"
            return 0
            ;;
        *)
            error
            ;;
        esac
    done
}

modify_reality_node() {
    local tag="$SELECTED_NODE_TAG"
    local current_domain
    local target_port
    local new_domain
    local uri

    echo
    echo -e "${yellow}修改 VLESS Reality 节点${none}"
    echo "----------------------------------------------------------------"
    IFS="$ROW_SEP" read -r current_domain target_port \
        <<<"$(config_tool reality-info "$tag" 2>/dev/null || true)"
    if [[ -z "$current_domain" ]]; then
        warn "读取 Reality 节点配置失败。"
        return 1
    fi
    if [[ "$(node_state_tool has-uri "$tag" 2>/dev/null || true)" != "yes" ]]; then
        warn "节点 ${tag} 没有保存分享 URI，无法安全生成修改后的节点信息。"
        return 1
    fi
    echo "节点标识：${tag}"
    echo "当前握手域名：${current_domain}"
    echo "握手目标端口：${target_port}"
    echo
    read -rp "请输入新的 TLS 握手域名: " new_domain || return 1
    new_domain="${new_domain,,}"
    if ! is_valid_domain_name "$new_domain"; then
        warn "握手域名格式无效，不能包含端口、路径或 IP 地址。"
        return 1
    fi
    if [[ "$new_domain" == "$current_domain" ]]; then
        notice "握手域名未发生变化。"
        return 0
    fi

    if ! uri=$(apply_node_config_change_and_state \
        "$tag" "reality" "" "" "update-reality-domain" "$tag" "$new_domain"); then
        return 1
    fi

    echo
    ok "VLESS Reality 节点配置已更新。"
    echo "握手域名：${new_domain}"
    echo "新的分享 URI："
    echo -e "${green}${uri}${none}"
}

modify_hysteria2_node() {
    local tag="$SELECTED_NODE_TAG"
    local state_has_uri
    local enabled
    local current_type
    local hop_enabled
    local hop_range
    local hop_service_active=0
    local hop_label
    local obfs_type
    local obfs_password
    local choice
    local answer
    local uri
    local config_mode=""
    local config_type=""
    local config_password=""

    IFS="$ROW_SEP" read -r enabled current_type _ \
        <<<"$(config_tool hysteria2-obfs-info "$tag" 2>/dev/null || true)"
    if [[ "$enabled" != "yes" && "$enabled" != "no" ]]; then
        warn "读取 Hysteria2 混淆配置失败。"
        return 1
    fi
    IFS="$ROW_SEP" read -r state_has_uri hop_enabled hop_range \
        <<<"$(node_state_tool edit-info "$tag" 2>/dev/null || true)"
    if [[ "$state_has_uri" != "yes" ]]; then
        warn "节点 ${tag} 没有保存分享 URI，无法安全生成修改后的节点信息。"
        return 1
    fi
    if hy2_port_hopping_service_active; then
        hop_service_active=1
    fi

    echo
    echo -e "${yellow}修改 Hysteria2 节点${none}"
    echo "----------------------------------------------------------------"
    echo "节点标识：${tag}"
    if [[ "$enabled" == "yes" ]]; then
        echo "当前混淆：${current_type}"
    else
        echo "当前混淆：关闭"
    fi
    if [[ "$hop_enabled" == "true" && "$hop_service_active" -eq 1 ]]; then
        hop_label="开启（${hop_range:-$HY2_PORT_HOP_RANGE}，外部 UDP ${SELECTED_NODE_PORT} 关闭）"
    elif [[ "$hop_enabled" == "true" ]]; then
        hop_label="开启，但守卫服务未运行"
    elif [[ "$hop_service_active" -eq 1 ]]; then
        hop_label="关闭，但守卫规则仍在运行"
    else
        hop_label="关闭"
    fi
    echo "端口跳跃：${hop_label}"
    echo "  1. 启用混淆"
    echo "  2. 更换混淆类型"
    echo "  3. 轮换混淆密码"
    echo "  4. 关闭混淆"
    if [[ "$hop_enabled" == "true" && "$hop_service_active" -eq 1 ]]; then
        echo "  5. 关闭端口跳跃"
    elif [[ "$hop_enabled" == "true" ]]; then
        echo "  5. 修复端口跳跃"
    elif [[ "$hop_service_active" -eq 1 ]]; then
        echo "  5. 清理异常端口跳跃规则"
    else
        echo "  5. 开启端口跳跃（${HY2_PORT_HOP_RANGE}）"
    fi
    echo "  6. 返回"
    read -rp "请输入选项 [1-6]: " choice || return 1

    case "$choice" in
    1)
        if [[ "$enabled" == "yes" ]]; then
            notice "Hysteria2 混淆已经启用。"
            return 0
        fi
        obfs_type=$(select_hysteria2_obfs_type) || return 1
        obfs_password=$(generate_random_hex 16) || {
            warn "生成 Hysteria2 混淆密码失败。"
            return 1
        }
        config_mode="enable"
        config_type="$obfs_type"
        config_password="$obfs_password"
        ;;
    2)
        if [[ "$enabled" != "yes" ]]; then
            warn "Hysteria2 混淆当前未启用。"
            return 1
        fi
        obfs_type=$(select_hysteria2_obfs_type) || return 1
        if [[ "$obfs_type" == "$current_type" ]]; then
            notice "混淆类型未发生变化。"
            return 0
        fi
        config_mode="type"
        config_type="$obfs_type"
        ;;
    3)
        if [[ "$enabled" != "yes" ]]; then
            warn "Hysteria2 混淆当前未启用。"
            return 1
        fi
        obfs_password=$(generate_random_hex 16) || {
            warn "生成 Hysteria2 混淆密码失败。"
            return 1
        }
        config_mode="rotate"
        config_password="$obfs_password"
        ;;
    4)
        if [[ "$enabled" != "yes" ]]; then
            notice "Hysteria2 混淆已经关闭。"
            return 0
        fi
        read -rp "关闭混淆后所有客户端都需更新，确认继续? [y/N]: " answer || return 1
        if ! answer_is_yes "$answer"; then
            echo "已取消。"
            return 0
        fi
        config_mode="disable"
        ;;
    5)
        set_hysteria2_port_hopping "$tag" "$SELECTED_NODE_PORT"
        return
        ;;
    6)
        return 0
        ;;
    *)
        error
        return 1
        ;;
    esac

    if [[ -n "$config_mode" ]]; then
        if ! uri=$(apply_node_config_change_and_state \
            "$tag" "hysteria2" "" "" "update-hysteria2-obfs" \
            "$tag" "$config_mode" "$config_type" "$config_password"); then
            return 1
        fi
        IFS="$ROW_SEP" read -r enabled current_type _ \
            <<<"$(config_tool hysteria2-obfs-info "$tag" 2>/dev/null || true)"
        echo
        ok "Hysteria2 节点混淆配置已更新。"
        if [[ "$enabled" == "yes" ]]; then
            echo "混淆类型：${current_type}"
        else
            echo "混淆类型：关闭"
        fi
        echo "新的分享 URI："
        echo -e "${green}${uri}${none}"
    fi
}

modify_node() {
    echo
    echo -e "${yellow}修改节点${none}"
    echo "----------------------------------------------------------------"

    if ! require_root || ! ensure_systemd; then
        return 1
    fi
    select_modifiable_node_tag || return 1
    case "$SELECTED_NODE_KIND" in
    reality) modify_reality_node ;;
    hysteria2) modify_hysteria2_node ;;
    *)
        warn "不支持的节点修改类型。"
        return 1
        ;;
    esac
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
    if ! validate_config_change_or_restore "$CONFIG_BACKUP_FILE" \
        "删除节点后的配置校验失败，已恢复原配置。"; then
        return 1
    fi

    if is_service_active; then
        if ! restart_service_with_config_rollback "$CONFIG_BACKUP_FILE" \
            "删除节点后重启服务失败，已恢复原配置。" \
            "删除节点后服务未正常运行，已恢复原配置。"; then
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
    IFS="$ROW_SEP" read -r tag node_type port network domain provider \
        base_domain record_id proxied origin_rule_ok origin_rule_id \
        origin_rule_port preferred_domain uri \
        <<<"$(node_tool delete-info "$tag" 2>/dev/null || true)"
    if [[ -z "$node_type" ]]; then
        warn "读取节点信息失败。"
        return 1
    fi

    read -rp "确认删除节点 ${tag}? [y/N]: " answer || return 1
    if ! answer_is_yes "$answer"; then
        echo "已取消。"
        return 0
    fi
    confirm_service_restart "删除节点" || return 0

    if [[ -n "$provider" && -n "$base_domain" && -n "$domain" ]]; then
        cleanup_needed=1
        if ! backup_node_state; then
            warn "备份节点状态失败，已取消删除。"
            return 1
        fi
        if ! save_node_state "$tag" "$node_type" "$domain" "$port" "$network" \
            "$provider" "$base_domain" "$record_id" \
            "$([[ "$proxied" == "true" ]] && echo yes || echo no)" \
            "$origin_rule_ok" "$origin_rule_id" "$origin_rule_port" \
            "$preferred_domain" "$uri" "yes"; then
            restore_node_state_backup || true
            clear_node_state_backup
            warn "保存待清理状态失败，已取消删除。"
            return 1
        fi
    fi

    if ! remove_inbound_with_restart "$tag"; then
        if [[ "$cleanup_needed" -eq 1 ]]; then
            restore_node_state_backup || warn "恢复节点状态失败，请手动检查 ${NODE_STATE_FILE}。"
            clear_node_state_backup
        fi
        return 1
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
        clear_node_state_backup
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
    rows=$(node_tool pending-list 2>/dev/null || true)
    if [[ -z "$rows" ]]; then
        notice "没有待清理的节点资源。"
        return 0
    fi
    while IFS="$ROW_SEP" read -r tag node_type domain provider base_domain record_id proxied active; do
        [[ -n "$tag" ]] || continue
        count=$((count + 1))
        echo "${count}. ${tag}：${domain}（证书组：${provider:--}）"
    done <<<"$rows"
    read -rp "是否重试清理以上全部资源? [y/N]: " answer || return 1
    if ! answer_is_yes "$answer"; then
        echo "已取消。"
        return 0
    fi

    while IFS="$ROW_SEP" read -r tag node_type domain provider base_domain record_id proxied active; do
        [[ -n "$tag" ]] || continue
        if [[ "$active" == "yes" ]]; then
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
        echo "  3. 修改节点"
        echo "  4. 删除节点"
        echo "  5. 重试待清理资源"
        echo "  6. 返回上级菜单"
        read -rp "请输入选项 [1-6]: " choice || return 0

        case "$choice" in
        1) print_node_list ;;
        2) show_node_uri ;;
        3) modify_node ;;
        4) delete_node ;;
        5) retry_pending_cleanup ;;
        6) return 0 ;;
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

validate_config_change_or_restore() {
    local backup_file="$1"
    local invalid_message="$2"
    local restore_failure_message="${3:-}"
    local validator_binary="${4:-$SING_BOX_BIN}"

    if ! ensure_config_access; then
        if ! restore_config_backup "$backup_file" &&
            [[ -n "$restore_failure_message" ]]; then
            warn "$restore_failure_message"
        fi
        return 1
    fi
    if ! validate_config_with "$validator_binary"; then
        if ! restore_config_backup "$backup_file" &&
            [[ -n "$restore_failure_message" ]]; then
            warn "$restore_failure_message"
        fi
        [[ -n "$invalid_message" ]] && warn "$invalid_message"
        return 1
    fi
}

restart_service_with_config_rollback() {
    local backup_file="$1"
    local restart_failure_message="$2"
    local inactive_message="$3"
    local show_restart_failure="${4:-0}"

    if ! run_as_root systemctl restart "$SERVICE_NAME"; then
        restore_config_backup "$backup_file" || true
        run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
        warn "$restart_failure_message"
        if [[ "$show_restart_failure" -eq 1 ]]; then
            show_service_failure
        fi
        return 1
    fi
    sleep 1
    if ! is_service_active; then
        restore_config_backup "$backup_file" || true
        run_as_root systemctl restart "$SERVICE_NAME" >/dev/null 2>&1 || true
        warn "$inactive_message"
        show_service_failure
        return 1
    fi
}

apply_inbound_action() {
    local action="$1"
    local was_active=0

    if ! backup_config_once; then
        warn "备份当前配置失败，已取消节点生成。"
        return 1
    fi

    if ! config_tool "$action"; then
        restore_config_backup "$CONFIG_BACKUP_FILE" || true
        return 1
    fi
    if ! validate_config_change_or_restore "$CONFIG_BACKUP_FILE" \
        "新配置校验失败，已恢复原配置。"; then
        return 1
    fi

    if is_service_active; then
        was_active=1
    fi
    if [[ "$was_active" -eq 0 ]]; then
        notice "服务当前未运行，配置已写入；将在下次启动时生效。"
        LAST_CONFIG_BACKUP="$CONFIG_BACKUP_FILE"
        return 0
    fi

    if ! restart_service_with_config_rollback "$CONFIG_BACKUP_FILE" \
        "重启 ${APP_NAME} 失败，已恢复原配置。" \
        "${APP_NAME} 未正常运行，已恢复原配置。" 1; then
        return 1
    fi

    LAST_CONFIG_BACKUP="$CONFIG_BACKUP_FILE"
}

prepare_tls_node_context() {
    local node_tag="$1"
    local proxied="${2:-no}"
    local origin_port="${3:-}"
    local token
    local wildcard
    local existing_domain
    local cleanup_pending
    local candidate
    local label
    local detected_ip
    local public_ip
    local in_use
    local record_exists
    local dns_status
    local marker
    local field4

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
    IFS="$ROW_SEP" read -r wildcard _ token \
        <<<"$(config_tool cert-summary "$SELECTED_CERT_TAG" 2>/dev/null || true)"
    if [[ "$wildcard" != "yes" ]]; then
        warn "证书组 ${SELECTED_CERT_TAG} 不是泛域名证书，无法用于随机子域名。"
        return 1
    fi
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

    IFS="$ROW_SEP" read -r existing_domain cleanup_pending \
        <<<"$(node_tool tls-context "$node_tag" 2>/dev/null || true)"
    if [[ -z "$existing_domain" && "$cleanup_pending" == "true" ]]; then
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
    dns_status=""
    if [[ "$proxied" == "yes" ]]; then
        notice "正在通过 Cloudflare API 写入已开启小黄云的 A 记录..."
    else
        notice "正在通过 Cloudflare API 写入 DNS-only A 记录..."
    fi
    while IFS="$ROW_SEP" read -r marker _ _ field4 _; do
        case "$marker" in
        ORIGIN_OK)
            TLS_NODE_ORIGIN_RULE_OK=1
            TLS_NODE_ORIGIN_RULE_ID="$field4"
            notice "Cloudflare Origin Rule 已确保：${TLS_NODE_DOMAIN}:443 -> ${origin_port}"
            ;;
        ORIGIN_FAIL)
            warn "Cloudflare Origin Rule 创建或更新失败；将继续创建节点。"
            warn "请稍后手动检查 Origin Write 权限，并为 ${TLS_NODE_DOMAIN} 配置 443 -> ${origin_port}。"
            ;;
        DNS_OK | DNS_PENDING)
            dns_status="$marker"
            TLS_NODE_RECORD_ID="$field4"
            ;;
        esac
    done < <(cloudflare_tool ensure-node-dns "$token" \
        "$SELECTED_CERT_BASE" "$TLS_NODE_DOMAIN" "$public_ip" \
        "$([[ "$proxied" == "yes" ]] && printf '%s' "$origin_port")" \
        "$DNS_PROPAGATION_TIMEOUT" "$DNS_INITIAL_DELAY" "$DNS_POLL_INTERVAL" \
        "$proxied")
    if [[ -z "$dns_status" ]]; then
        warn "Cloudflare A 记录创建或 DNS 生效等待失败。"
        return 1
    fi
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

    if ! node_state_tool upsert-fields < \
        <(printf '%s\0' "$tag" "$node_type" "$domain" "$port" "$network" \
            "$certificate_group" "$base_domain" "$record_id" "$proxied" \
            "$origin_rule_ok" "$origin_rule_id" "$origin_rule_port" \
            "$preferred_domain" "$uri" "$cleanup_pending"); then
        warn "节点 ${tag} 已生成，但保存节点状态失败。"
        return 1
    fi
}

cleanup_cloudflare_node_resources() {
    local certificate_group="$1"
    local base_domain="$2"
    local domain="$3"
    local record_id="$4"
    local proxied="$5"
    local token
    local marker
    local origin_ok=0
    local record_ok=0
    local failed=0

    [[ -n "$certificate_group" && -n "$base_domain" && -n "$domain" ]] || return 0
    token=$(config_tool cert-token "$certificate_group" 2>/dev/null || true)
    if [[ -z "$token" ]]; then
        warn "无法读取证书组 ${certificate_group} 的 Cloudflare Token，跳过资源清理。"
        return 1
    fi

    while IFS="$ROW_SEP" read -r marker _; do
        case "$marker" in
        ORIGIN_OK) origin_ok=1 ;;
        RECORD_OK) record_ok=1 ;;
        esac
    done < <(cloudflare_tool cleanup-node-dns "$token" \
        "$base_domain" "$domain" "$record_id" "$proxied")
    if [[ "$proxied" == "yes" && "$origin_ok" -eq 0 ]]; then
        warn "删除 ${domain} 的 Cloudflare Origin Rule 失败。"
        failed=1
    fi
    if [[ "$record_ok" -eq 0 ]]; then
        warn "删除 ${domain} 的 Cloudflare A 记录失败。"
        failed=1
    fi
    return "$failed"
}

apply_tls_inbound_action() {
    local action="$1"

    if apply_inbound_action "$action"; then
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

commit_tls_node() {
    local cleanup_on_state_failure="$1"
    local keep_state_backup="$2"
    local inbound_action="$3"
    local tag="$4"
    local port="$5"
    local network="$6"
    local preferred="$7"
    local uri="$8"

    if ! save_node_state "$tag" "$tag" "$TLS_NODE_DOMAIN" "$port" "$network" \
        "$TLS_NODE_CERT_TAG" "$TLS_NODE_CERT_BASE" "$TLS_NODE_RECORD_ID" \
        "$TLS_NODE_PROXIED" "$TLS_NODE_ORIGIN_RULE_OK" "$TLS_NODE_ORIGIN_RULE_ID" \
        "$TLS_NODE_ORIGIN_PORT" "$preferred" "$uri"; then
        restore_node_state_backup ||
            warn "恢复节点状态失败，请手动检查 ${NODE_STATE_FILE}。"
        clear_node_state_backup
        if [[ "$cleanup_on_state_failure" -eq 1 ]]; then
            cleanup_new_hysteria2_tls_resources || true
        fi
        return 1
    fi
    if ! apply_tls_inbound_action "$inbound_action"; then
        restore_failed_tls_state
        return 1
    fi
    if [[ "$keep_state_backup" -eq 0 ]]; then
        clear_node_state_backup
    fi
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

    if ! backup_node_state; then
        warn "备份节点状态失败，已取消创建 VLESS Reality 节点。"
        return 1
    fi
    server_for_url=$(format_server_for_url "$server")
    vless_url="vless://${uuid}@${server_for_url}:${port}?encryption=none&flow=xtls-rprx-vision&fp=chrome&pbk=${public_key}&security=reality&sid=${short_id}&sni=${sni}&spx=%2F&type=tcp#${node_name}"
    if ! save_node_state "$node_tag" "$node_tag" "$server" "$port" "tcp" \
        "" "" "" "no" "0" "" "0" "" "$vless_url"; then
        restore_node_state_backup || warn "恢复节点状态失败，请手动检查 ${NODE_STATE_FILE}。"
        clear_node_state_backup
        return 1
    fi
    if ! apply_inbound_action apply-vless-reality < \
        <(printf '%s\0' "$node_tag" "$port" "$uuid" "$sni" "$target_port" \
            "$private_key" "$short_id"); then
        restore_node_state_backup || warn "恢复节点状态失败，请手动检查 ${NODE_STATE_FILE}。"
        clear_node_state_backup
        return 1
    fi
    clear_node_state_backup

    echo
    if is_service_active; then
        ok "VLESS Reality 节点已写入 ${CONFIG_FILE}，服务已重启。"
    else
        ok "VLESS Reality 节点已写入 ${CONFIG_FILE}。"
        notice "服务当前未运行，节点将在下次启动时生效。"
    fi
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

    if [[ "$(config_tool has-inbound "$node_tag" 2>/dev/null || true)" == "yes" ]]; then
        warn "节点 ${node_tag} 已存在。继续生成会替换配置、更换凭据并使旧分享 URI 失效。"
        read -rp "确认覆盖 ${node_label} 节点? [y/N]: " answer || return 1
        if ! answer_is_yes "$answer"; then
            echo "已取消。"
            return 1
        fi
    fi
    confirm_service_restart "创建或更新节点" || return 1
}

generate_anytls_node() {
    local port
    local password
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

    if ! backup_node_state; then
        warn "备份节点状态失败，已取消创建 AnyTLS 节点。"
        return 1
    fi

    uri="anytls://${password}@${TLS_NODE_DOMAIN}:${port}/?sni=${TLS_NODE_DOMAIN}&insecure=0#AnyTLS"
    commit_tls_node 0 0 apply-anytls "anytls" \
        "$port" "tcp" "" "$uri" < \
        <(printf '%s\0' "$port" "$password" "$TLS_NODE_DOMAIN" \
            "$TLS_NODE_CERT_TAG") || return 1
    if is_service_active; then
        wait_for_acme_certificate "$TLS_NODE_CERT_TAG" "$TLS_NODE_DOMAIN" \
            "$ACME_CERT_WAIT_TIMEOUT" || true
    else
        notice "服务当前未运行，已跳过证书签发等待。"
    fi
    echo
    if is_service_active; then
        ok "AnyTLS 节点已写入 ${CONFIG_FILE}，服务已重启。"
    else
        ok "AnyTLS 节点已写入 ${CONFIG_FILE}。"
        notice "服务当前未运行，节点将在下次启动时生效。"
    fi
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
    local uri
    local enable_obfs
    local obfs_type=""
    local obfs_secret=""
    local obfs_query=""
    local enable_port_hopping
    local hop_requested=0
    local service_was_active=0
    local node_existed=0
    local previous_hop_enabled=""
    local previous_hop_port=""
    local cleanup_tls=0

    echo
    echo -e "${yellow}生成 Hysteria2 节点${none}"
    echo "----------------------------------------------------------------"

    if ! require_root || ! ensure_systemd; then
        return 1
    fi
    confirm_node_overwrite "hysteria2" "Hysteria2" || return 0

    port=$(select_node_port "hysteria2" "443" "udp" "请输入 Hysteria2 监听端口 [默认 443]: ") || return 1
    read -rp "是否开启端口跳跃（UDP ${HY2_PORT_HOP_RANGE}）? [y/N]: " enable_port_hopping || return 1
    case "${enable_port_hopping,,}" in
    y | yes)
        hop_requested=1
        if [[ "$port" != "443" ]]; then
            warn "端口跳跃策略要求 Hysteria2 监听 UDP 443，当前端口为 ${port}。"
            return 1
        fi
        ;;
    "" | n | no)
        ;;
    *)
        warn "无效输入，已取消创建 Hysteria2 节点。"
        return 1
        ;;
    esac
    IFS="$ROW_SEP" read -r node_existed previous_hop_enabled previous_hop_port \
        <<<"$(node_tool hysteria-history "hysteria2" 2>/dev/null || true)"
    node_existed="${node_existed:-0}"
    if [[ "$previous_hop_enabled" != "true" ]] &&
        hy2_port_hopping_service_active; then
        previous_hop_enabled="true"
    fi
    if is_service_active; then
        service_was_active=1
    fi
    password=$(generate_random_hex 16) || {
        warn "生成 Hysteria2 密码失败。"
        return 1
    }
    read -rp "是否开启 Hysteria2 流量混淆? [y/N]: " enable_obfs || return 1
    case "${enable_obfs,,}" in
    y | yes)
        obfs_type=$(select_hysteria2_obfs_type) || return 1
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
        obfs_query="&obfs=${obfs_type}&obfs-password=${obfs_secret}"
    fi
    if ! backup_node_state; then
        warn "备份节点状态失败，已取消创建 Hysteria2 节点。"
        return 1
    fi
    if ! prepare_tls_node_context "hysteria2"; then
        restore_node_state_backup ||
            warn "恢复节点状态失败，请手动检查 ${NODE_STATE_FILE}。"
        clear_node_state_backup
        cleanup_new_hysteria2_tls_resources || true
        return 1
    fi
    if [[ -z "$TLS_NODE_PREVIOUS_DOMAIN" ]]; then
        cleanup_tls=1
    fi
    uri="hysteria2://${password}@${TLS_NODE_DOMAIN}:${port}/?sni=${TLS_NODE_DOMAIN}&insecure=0${obfs_query}#Hysteria2"
    commit_tls_node 1 1 apply-hysteria2 "hysteria2" \
        "$port" "udp" "" "$uri" < \
        <(printf '%s\0' "$port" "$password" "$TLS_NODE_DOMAIN" \
            "$TLS_NODE_CERT_TAG" "$obfs_type" "$obfs_secret") || return 1
    if [[ "$hop_requested" -eq 1 ]]; then
        if ! enable_hy2_port_hopping "$port"; then
            warn "创建 Hysteria2 节点后启用端口跳跃失败，正在回滚。"
            rollback_hysteria2_creation "$port" "$service_was_active" "$node_existed" \
                "$previous_hop_enabled" "$previous_hop_port" "$cleanup_tls"
            return 1
        fi
        if ! uri=$(save_modified_node_info "hysteria2" "hysteria2" \
            "yes" "$HY2_PORT_HOP_RANGE"); then
            warn "写入端口跳跃节点信息失败，正在回滚。"
            rollback_hysteria2_creation "$port" "$service_was_active" "$node_existed" \
                "$previous_hop_enabled" "$previous_hop_port" "$cleanup_tls"
            return 1
        fi
    elif [[ "$previous_hop_enabled" == "true" ]]; then
        if ! disable_hy2_port_hopping "${previous_hop_port:-$port}"; then
            warn "关闭原有端口跳跃规则失败，正在回滚。"
            rollback_hysteria2_creation "$port" "$service_was_active" "$node_existed" \
                "$previous_hop_enabled" "$previous_hop_port" "$cleanup_tls"
            return 1
        fi
        if ! uri=$(save_modified_node_info "hysteria2" "hysteria2" "no" ""); then
            warn "写入端口跳跃关闭状态失败，正在回滚。"
            rollback_hysteria2_creation "$port" "$service_was_active" "$node_existed" \
                "$previous_hop_enabled" "$previous_hop_port" "$cleanup_tls"
            return 1
        fi
    fi
    clear_node_state_backup
    if is_service_active; then
        wait_for_acme_certificate "$TLS_NODE_CERT_TAG" "$TLS_NODE_DOMAIN" \
            "$ACME_CERT_WAIT_TIMEOUT" || true
    else
        notice "服务当前未运行，已跳过证书签发等待。"
    fi
    echo
    if is_service_active; then
        ok "Hysteria2 节点已写入 ${CONFIG_FILE}，服务已重启。"
    else
        ok "Hysteria2 节点已写入 ${CONFIG_FILE}。"
        notice "服务当前未运行，节点将在下次启动时生效。"
    fi
    echo "---------- Hysteria2 节点信息 ----------"
    echo -e "${green}${uri}${none}"
    echo "---------------------------------------"
    echo "Server：${TLS_NODE_DOMAIN}"
    echo "Port：${port}/UDP"
    if [[ "$hop_requested" -eq 1 ]]; then
        echo "Port hopping：${HY2_PORT_HOP_RANGE}/UDP"
    else
        echo "Port hopping：关闭"
    fi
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
    print_hysteria2_hop_notice "$port" "$hop_requested"
    notice "节点配置备份位于 ${LAST_CONFIG_BACKUP}"
}

generate_vless_ws_tls() {
    local uuid
    local preferred_domain
    local ws_path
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

    if ! backup_node_state; then
        warn "备份节点状态失败，已取消创建 VLESS WS TLS 节点。"
        return 1
    fi

    client_endpoint="${preferred_domain:-$TLS_NODE_DOMAIN}"
    encoded_path=$(url_encode "$ws_path")
    uri="vless://${uuid}@${client_endpoint}:443?encryption=none&security=tls&sni=${TLS_NODE_DOMAIN}&fp=chrome&type=ws&host=${TLS_NODE_DOMAIN}&path=${encoded_path}#VLESS_WS"
    commit_tls_node 0 0 apply-vless-ws-tls "vless-ws-tls" \
        "2053" "tcp" "$preferred_domain" "$uri" < \
        <(printf '%s\0' "$TLS_NODE_DOMAIN" "$TLS_NODE_CERT_TAG" \
            "$uuid" "$ws_path") || return 1
    if is_service_active; then
        wait_for_acme_certificate "$TLS_NODE_CERT_TAG" "$TLS_NODE_DOMAIN" \
            "$ACME_CERT_WAIT_TIMEOUT" || true
    else
        notice "服务当前未运行，已跳过证书签发等待。"
    fi

    echo
    if is_service_active; then
        ok "VLESS WS TLS 节点已写入 ${CONFIG_FILE}，服务已重启。"
    else
        ok "VLESS WS TLS 节点已写入 ${CONFIG_FILE}。"
        notice "服务当前未运行，节点将在下次启动时生效。"
    fi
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
