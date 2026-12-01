#!/usr/bin/env bash

set -o pipefail

red='\e[91m'
green='\e[92m'
yellow='\e[93m'
cyan='\e[96m'
none='\e[0m'

LATEST_VERSIONS_CACHE_TTL=300
LATEST_VERSIONS_CACHE_TIME=0
LATEST_XRAY_VERSION_CACHE=""
LATEST_HYSTERIA_VERSION_CACHE=""
LATEST_MIERU_VERSION_CACHE=""

XRAY_INSTALL_SCRIPT="https://github.com/XTLS/Xray-install/raw/main/install-release.sh"
XRAY_RELEASE_API="https://api.github.com/repos/XTLS/Xray-core/releases/latest"
XRAY_CONFIG_FILE="/usr/local/etc/xray/config.json"
HYSTERIA_INSTALL_SCRIPT="https://get.hy2.sh/"
HYSTERIA_RELEASE_API="https://api.github.com/repos/apernet/hysteria/releases/latest"
HYSTERIA_CONFIG_FILE="/etc/hysteria/config.yaml"
MIERU_RELEASE_API="https://api.github.com/repos/enfein/mieru/releases/latest"
MIERU_SERVER_CONFIG_FILE="/etc/mita/server.conf.pb"
MIERU_TEMP_PATHS=()
DOMAIN_CERT_DIR="/etc/domain/certs"
LAST_CONFIG_BACKUP=""
LAST_HYSTERIA_CONFIG_BACKUP=""
SELECTED_CERT_FILE=""
SELECTED_KEY_FILE=""

error() {
    echo -e "\n${red}输入错误!${none}\n"
}

warn() {
    echo -e "\n${yellow}$1${none}\n"
}

ok() {
    echo -e "${green}$1${none}"
}

notice() {
    echo -e "${yellow}$1${none}"
}

run_as_root() {
    if [[ $EUID -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

run_as_xray() {
    if command -v sudo >/dev/null 2>&1; then
        sudo -u xray -- "$@"
    elif [[ $EUID -eq 0 ]] && command -v setpriv >/dev/null 2>&1; then
        setpriv --reuid=xray --regid=xray --init-groups -- "$@"
    else
        warn "未找到 sudo 或 setpriv，无法以 xray 用户执行命令。"
        return 1
    fi
}

track_mieru_temp() {
    [[ -n "${1:-}" ]] && MIERU_TEMP_PATHS+=("$1")
}

untrack_mieru_temp() {
    local target="${1:-}"
    local path
    local -a remaining=()

    [[ -z "$target" ]] && return
    for path in "${MIERU_TEMP_PATHS[@]}"; do
        [[ "$path" == "$target" ]] || remaining+=("$path")
    done
    MIERU_TEMP_PATHS=("${remaining[@]}")
}

remove_mieru_temp() {
    local path="${1:-}"

    [[ -z "$path" ]] && return
    if [[ -d "$path" ]]; then
        rm -rf -- "$path"
    else
        rm -f -- "$path"
    fi
    untrack_mieru_temp "$path"
}

cleanup_mieru_temps() {
    local path

    for path in "${MIERU_TEMP_PATHS[@]}"; do
        [[ -z "$path" ]] && continue
        if [[ -d "$path" ]]; then
            rm -rf -- "$path"
        else
            rm -f -- "$path"
        fi
    done
    MIERU_TEMP_PATHS=()
}

trap 'cleanup_mieru_temps' EXIT
trap 'cleanup_mieru_temps; exit 130' INT TERM HUP

run_xray_installer() {
    local script

    if ! script=$(curl -fsSL "$XRAY_INSTALL_SCRIPT"); then
        warn "下载 Xray 官方安装脚本失败，已停止当前操作。"
        return 1
    fi

    if ! bash -c "$script" @ "$@"; then
        warn "执行 Xray 官方安装脚本失败，已停止当前操作。"
        return 1
    fi
}

run_hysteria_installer() {
    local script

    if ! script=$(curl -fsSL "$HYSTERIA_INSTALL_SCRIPT"); then
        warn "下载 Hysteria 2 官方安装脚本失败，已停止当前操作。"
        return 1
    fi

    if ! bash -s -- "$@" <<< "$script"; then
        warn "执行 Hysteria 2 官方安装脚本失败，已停止当前操作。"
        return 1
    fi
}

pause() {
    read -rsp "$(echo -e "按 ${green}Enter 回车键${none} 继续....或按 ${red}Ctrl + C${none} 取消.")" -d $'\n'
    echo
}

print_logo() {
    clear
}

get_latest_xray_version() {
    curl -fsSL --connect-timeout 3 --max-time 5 "$XRAY_RELEASE_API" 2>/dev/null | grep -oP '"tag_name":\s*"\K[^"]+' | head -n 1
}

get_latest_hysteria_version() {
    curl -fsSL --connect-timeout 3 --max-time 5 "$HYSTERIA_RELEASE_API" 2>/dev/null | grep -oP '"tag_name":\s*"\K[^"]+' | head -n 1
}

get_installed_xray_version() {
    if ! command -v xray >/dev/null 2>&1; then
        return 0
    fi

    xray version 2>/dev/null | awk 'NR==1 {print $2}'
}

normalize_xray_version() {
    local version="$1"

    if [[ -z "$version" ]]; then
        return
    fi

    if [[ "$version" == v* ]]; then
        echo "$version"
    else
        echo "v$version"
    fi
}

get_installed_hysteria_version() {
    local output
    local version

    if ! command -v hysteria >/dev/null 2>&1; then
        return 0
    fi

    output=$(hysteria version 2>/dev/null || hysteria --version 2>/dev/null || hysteria -v 2>/dev/null) || return 0
    version=$(printf '%s\n' "$output" | grep -oE 'v?[0-9]+(\.[0-9]+){1,3}([+.-][0-9A-Za-z.-]+)?' | head -n 1)

    if [[ -n "$version" ]]; then
        echo "$version"
    else
        printf '%s\n' "$output" | head -n 1
    fi
}

normalize_hysteria_version() {
    local version="$1"

    [[ -z "$version" ]] && return
    version="${version#app/}"

    if [[ "$version" == v* ]]; then
        echo "$version"
    else
        echo "v$version"
    fi
}

is_hysteria_running() {
    if ! command -v hysteria >/dev/null 2>&1; then
        return 1
    fi

    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet hysteria-server
    else
        service hysteria-server status >/dev/null 2>&1
    fi
}

get_latest_mieru_version() {
    curl -fsSL --connect-timeout 3 --max-time 5 "$MIERU_RELEASE_API" 2>/dev/null | grep -oP '"tag_name":\s*"\K[^"]+' | head -n 1
}

get_installed_mieru_version() {
    if ! command -v mita >/dev/null 2>&1; then
        return 0
    fi
    mita version 2>/dev/null
}

normalize_mieru_version() {
    local version="$1"

    [[ -z "$version" ]] && return
    version="${version#v}"
    echo "v$version"
}

refresh_latest_versions() {
    local now

    now=$(date +%s)
    if ((LATEST_VERSIONS_CACHE_TIME > 0 && now - LATEST_VERSIONS_CACHE_TIME < LATEST_VERSIONS_CACHE_TTL)); then
        return 0
    fi

    LATEST_XRAY_VERSION_CACHE=$(get_latest_xray_version)
    LATEST_HYSTERIA_VERSION_CACHE=$(get_latest_hysteria_version)
    LATEST_MIERU_VERSION_CACHE=$(get_latest_mieru_version)
    LATEST_VERSIONS_CACHE_TIME=$now
}

is_mita_running() {
    local output

    if ! command -v mita >/dev/null 2>&1; then
        return 1
    fi
    if ! output=$(mita_cmd status 2>&1); then
        return 1
    fi
    [[ "$output" == *'server status is "RUNNING"'* ]]
}

is_mieru_installed() {
    command -v mita >/dev/null 2>&1
}

mita_cmd() {
    run_as_root mita "$@"
}

ensure_mita_daemon() {
    if ! command -v systemctl >/dev/null 2>&1; then
        return 0
    fi
    if run_as_root systemctl is-active --quiet mita; then
        return 0
    fi
    run_as_root systemctl enable --now mita >/dev/null 2>&1
}

generate_random_hex() {
    local bytes="$1"

    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex "$bytes"
    else
        od -An -N "$bytes" -tx1 /dev/urandom | tr -d ' \n'
    fi
}

generate_base64_key() {
    local bytes="$1"

    if command -v openssl >/dev/null 2>&1; then
        openssl rand -base64 "$bytes" | tr -d '\r\n'
    elif command -v base64 >/dev/null 2>&1; then
        head -c "$bytes" /dev/urandom | base64 | tr -d '\r\n'
    else
        return 1
    fi
}

get_public_ipv4() {
    curl -4 -fsS --max-time 5 https://api.ipify.org 2>/dev/null
}

is_ipv4_address() {
    local ip="$1"
    local octet
    local -a octets

    [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$ip"
    for octet in "${octets[@]}"; do
        ((10#$octet <= 255)) || return 1
    done
}

check_mieru_time_sync() {
    local synchronized
    local confirm_continue

    if ! command -v timedatectl >/dev/null 2>&1; then
        notice "无法通过 timedatectl 确认时间同步状态，请确保 VPS 系统时间准确。"
        return 0
    fi

    if ! synchronized=$(timedatectl show --property=NTPSynchronized --value 2>/dev/null); then
        notice "无法读取 NTP 同步状态，请确保 VPS 系统时间准确。"
        return 0
    fi
    if [[ "$synchronized" == "yes" ]]; then
        return 0
    fi
    if [[ -z "$synchronized" ]]; then
        notice "NTP 同步状态为空，请确保 VPS 系统时间准确。"
        return 0
    fi

    warn "系统时间未同步。Mieru 的密钥与系统时间相关，时间偏差可能导致客户端无法连接。"
    notice "建议先运行 'sudo timedatectl set-ntp true'，或启用 chrony / systemd-timesyncd。"
    read -rp "是否仍然继续创建节点? [y/N]: " confirm_continue
    [[ "$confirm_continue" =~ ^[Yy]$ ]]
}

is_bbr_enabled() {
    local congestion_control
    local default_qdisc

    congestion_control=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    default_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)

    [[ "$congestion_control" == "bbr" && "$default_qdisc" == "fq" ]]
}

refresh_status() {
    refresh_latest_versions

    latest_xray_version=$(normalize_xray_version "$LATEST_XRAY_VERSION_CACHE")
    installed_xray_version=$(normalize_xray_version "$(get_installed_xray_version)")
    installed_mieru_version=$(normalize_mieru_version "$(get_installed_mieru_version)")
    latest_mieru_version=$(normalize_mieru_version "$LATEST_MIERU_VERSION_CACHE")
    installed_hysteria_version=$(normalize_hysteria_version "$(get_installed_hysteria_version)")
    latest_hysteria_version=$(normalize_hysteria_version "$LATEST_HYSTERIA_VERSION_CACHE")

    if ! command -v xray >/dev/null 2>&1; then
        xray_running_status="not installed"
    elif is_xray_running; then
        xray_running_status="running"
    else
        xray_running_status="stopped"
    fi

    if ! command -v mita >/dev/null 2>&1; then
        mieru_status="not installed"
    elif is_mita_running; then
        mieru_status="running"
    else
        mieru_status="stopped"
    fi

    if ! command -v hysteria >/dev/null 2>&1; then
        hysteria_status="not installed"
    elif is_hysteria_running; then
        hysteria_status="running"
    else
        hysteria_status="stopped"
    fi
}

print_status() {
    echo "---------------- 当前状态 ----------------"
    echo -e "Xray Status：${cyan}${xray_running_status}${none} Installed：${cyan}${installed_xray_version:--}${none} Latest：${cyan}${latest_xray_version:--}${none}"
    echo -e "Mieru Status：${cyan}${mieru_status}${none} Installed：${cyan}${installed_mieru_version:--}${none} Latest：${cyan}${latest_mieru_version:--}${none}"
    echo -e "Hysteria2 Status：${cyan}${hysteria_status}${none} Installed：${cyan}${installed_hysteria_version:--}${none} Latest：${cyan}${latest_hysteria_version:--}${none}"
    echo "------------------------------------------"
    echo
}

install_xray_latest() {
    echo
    echo -e "${yellow}安装 Xray 最新稳定版${none}"
    echo "----------------------------------------------------------------"
    run_xray_installer install
}

install_xray_version() {
    local version

    read -rp "$(echo -e "请输入 Xray 版本号，例如 ${cyan}v26.3.27${none}: ")" version
    if [[ -z "$version" ]]; then
        error
        return 1
    fi

    echo
    echo -e "${yellow}安装 Xray ${version}${none}"
    echo "----------------------------------------------------------------"
    run_xray_installer install --version "$version"
}

install_xray_menu() {
    local choice

    echo
    echo "请选择安装方式:"
    echo -e "  1. 安装最新稳定版 ${green}(默认)${none}"
    echo "  2. 手动指定版本"
    read -rp "请输入选项 [1-2]: " choice

    case "$choice" in
    2)
        install_xray_version || return 1
        ;;
    1 | "")
        install_xray_latest || return 1
        ;;
    *)
        install_xray_latest || return 1
        ;;
    esac

    echo
    echo -e "${yellow}更新 Xray geodata${none}"
    echo "----------------------------------------------------------------"
    run_xray_installer install-geodata || return 1
}

update_and_restart_xray() {
    echo
    echo -e "${yellow}更新 Xray 到官方最新稳定版${none}"
    echo "----------------------------------------------------------------"
    install_xray_latest || return 1

    echo
    echo -e "${yellow}更新 Xray geodata${none}"
    echo "----------------------------------------------------------------"
    run_xray_installer install-geodata || return 1

    echo
    echo -e "${yellow}重启 Xray${none}"
    echo "----------------------------------------------------------------"
    if ! restart_xray; then
        warn "Xray 重启失败，已停止当前操作。"
        return 1
    fi

    if ! is_xray_running; then
        warn "Xray 重启后未正常运行，已停止当前操作。"
        return 1
    fi

    ok "Xray 已更新并正常运行。"
}

update_xray_geodata() {
    echo
    echo -e "${yellow}更新 Xray geodata${none}"
    echo "----------------------------------------------------------------"
    run_xray_installer install-geodata || return 1
    ok "Xray geodata 更新完成。"
}

uninstall_xray() {
    echo
    echo -e "${yellow}卸载 Xray${none}"
    echo "----------------------------------------------------------------"
    if ! command -v xray >/dev/null 2>&1; then
        warn "未检测到 xray，跳过卸载。"
        return 0
    fi

    run_xray_installer remove || return 1
    ok "Xray 已卸载。"
}

stop_xray() {
    echo
    echo -e "${yellow}停止 Xray${none}"
    echo "----------------------------------------------------------------"
    if ! command -v xray >/dev/null 2>&1; then
        warn "未安装 Xray。"
        return 1
    fi
    if ! is_xray_running; then
        notice "Xray 当前未运行。"
        return 0
    fi

    if command -v systemctl >/dev/null 2>&1; then
        if ! run_as_root systemctl stop xray; then
            warn "Xray 停止失败。"
            return 1
        fi
    else
        if ! run_as_root service xray stop; then
            warn "Xray 停止失败。"
            return 1
        fi
    fi

    sleep 1
    if is_xray_running; then
        warn "Xray 停止失败。"
        return 1
    fi
    ok "Xray 已停止。"
}

restart_xray_service() {
    echo
    echo -e "${yellow}重启 Xray${none}"
    echo "----------------------------------------------------------------"
    if ! command -v xray >/dev/null 2>&1; then
        warn "未安装 Xray。"
        return 1
    fi
    if ! restart_xray; then
        warn "Xray 重启失败。"
        return 1
    fi

    sleep 1
    if ! is_xray_running; then
        warn "Xray 重启后未正常运行。"
        return 1
    fi
    ok "Xray 已正常运行。"
}

manage_xray_menu() {
    local choice

    while :; do
        echo
        echo "请选择 Xray 管理功能:"
        echo "  1. 安装 Xray"
        echo "  2. 更新 Xray"
        echo "  3. 停止 Xray"
        echo "  4. 重启 Xray"
        echo "  5. 卸载 Xray"
        echo "  6. 更新 geodata"
        echo "  7. 返回上级菜单"
        read -rp "请输入选项 [1-7]: " choice

        case "$choice" in
        1)
            install_xray_menu
            ;;
        2)
            update_and_restart_xray
            ;;
        3)
            stop_xray
            ;;
        4)
            restart_xray_service
            ;;
        5)
            uninstall_xray
            ;;
        6)
            update_xray_geodata
            ;;
        7)
            return
            ;;
        *)
            error
            ;;
        esac

        echo
        pause
    done
}

is_hysteria_installed() {
    command -v hysteria >/dev/null 2>&1
}

install_hysteria2() {
    echo
    echo -e "${yellow}安装 Hysteria 2 最新版本${none}"
    echo "----------------------------------------------------------------"
    run_hysteria_installer || return 1

    if command -v systemctl >/dev/null 2>&1; then
        if ! run_as_root systemctl enable hysteria-server >/dev/null 2>&1; then
            warn "设置 Hysteria 2 开机启动失败，已停止当前操作。"
            return 1
        fi
    fi

    echo
    notice "Hysteria 2 安装完成，配置文件位于 ${HYSTERIA_CONFIG_FILE}"
    notice "请使用主菜单『生成 hysteria 2 节点』写入配置后再启动服务。"
}

update_and_restart_hysteria2() {
    echo
    echo -e "${yellow}更新 Hysteria 2 到最新版本${none}"
    echo "----------------------------------------------------------------"
    if ! is_hysteria_installed; then
        warn "未安装 Hysteria 2，请先选择安装。"
        return 1
    fi

    run_hysteria_installer || return 1

    echo
    echo -e "${yellow}重启 Hysteria 服务${none}"
    echo "----------------------------------------------------------------"
    if ! restart_hysteria2; then
        warn "Hysteria 2 重启失败，已停止当前操作。"
        return 1
    fi

    if ! is_hysteria_running; then
        warn "Hysteria 2 重启后未正常运行，已停止当前操作。"
        return 1
    fi

    ok "Hysteria 2 已更新并正常运行。"
}

restore_last_hysteria_config_backup() {
    if [[ -z "$LAST_HYSTERIA_CONFIG_BACKUP" || ! -f "$LAST_HYSTERIA_CONFIG_BACKUP" ]]; then
        warn "没有可恢复的 Hysteria 2 旧配置。"
        return 1
    fi

    if ! sudo cp "$LAST_HYSTERIA_CONFIG_BACKUP" "$HYSTERIA_CONFIG_FILE"; then
        warn "恢复 Hysteria 2 旧配置失败。"
        return 1
    fi

    warn "已恢复上一次备份配置: $LAST_HYSTERIA_CONFIG_BACKUP"

    if ! restart_hysteria2; then
        warn "旧配置已恢复，但 Hysteria 2 重启失败。"
        return 1
    fi

    sleep 1
    if ! is_hysteria_running; then
        warn "旧配置已恢复，但 Hysteria 2 仍未正常运行。"
        return 1
    fi

    ok "Hysteria 2 已使用旧配置重新启动。"
}

uninstall_hysteria2() {
    local remove_config

    echo
    echo -e "${yellow}卸载 Hysteria 2${none}"
    echo "----------------------------------------------------------------"
    if ! is_hysteria_installed; then
        warn "未检测到 hysteria，跳过二进制卸载。"
    else
        run_hysteria_installer --remove || return 1
    fi

    read -rp "$(echo -e "是否同时删除配置目录 ${cyan}/etc/hysteria${none} 和 hysteria 用户? [y/N]: ")" remove_config
    if [[ "$remove_config" == "y" || "$remove_config" == "Y" ]]; then
        if ! sudo rm -rf /etc/hysteria; then
            warn "删除 /etc/hysteria 失败，已停止当前操作。"
            return 1
        fi
        if id hysteria >/dev/null 2>&1; then
            if ! sudo userdel -r hysteria; then
                warn "删除 hysteria 用户失败，已停止当前操作。"
                return 1
            fi
        fi
        ok "已删除 /etc/hysteria 配置目录和 hysteria 用户。"
    else
        notice "已保留 /etc/hysteria 配置目录。"
    fi
}

stop_hysteria2() {
    echo
    echo -e "${yellow}停止 Hysteria2${none}"
    echo "----------------------------------------------------------------"
    if ! is_hysteria_installed; then
        warn "未安装 Hysteria2。"
        return 1
    fi
    if ! is_hysteria_running; then
        notice "Hysteria2 当前未运行。"
        return 0
    fi

    if command -v systemctl >/dev/null 2>&1; then
        if ! run_as_root systemctl stop hysteria-server; then
            warn "Hysteria2 停止失败。"
            return 1
        fi
    else
        if ! run_as_root service hysteria-server stop; then
            warn "Hysteria2 停止失败。"
            return 1
        fi
    fi

    sleep 1
    if is_hysteria_running; then
        warn "Hysteria2 停止失败。"
        return 1
    fi
    ok "Hysteria2 已停止。"
}

restart_hysteria2_service() {
    echo
    echo -e "${yellow}重启 Hysteria2${none}"
    echo "----------------------------------------------------------------"
    if ! is_hysteria_installed; then
        warn "未安装 Hysteria2。"
        return 1
    fi
    if ! restart_hysteria2; then
        warn "Hysteria2 重启失败。"
        return 1
    fi

    sleep 1
    if ! is_hysteria_running; then
        warn "Hysteria2 重启后未正常运行。"
        return 1
    fi
    ok "Hysteria2 已正常运行。"
}

manage_hysteria2_menu() {
    local choice

    while :; do
        echo
        echo "请选择 Hysteria2 管理功能:"
        echo "  1. 安装 Hysteria2"
        echo "  2. 更新 Hysteria2"
        echo "  3. 停止 Hysteria2"
        echo "  4. 重启 Hysteria2"
        echo "  5. 卸载 Hysteria2"
        echo "  6. 返回上级菜单"
        read -rp "请输入选项 [1-6]: " choice

        case "$choice" in
        1)
            install_hysteria2
            ;;
        2)
            update_and_restart_hysteria2
            ;;
        3)
            stop_hysteria2
            ;;
        4)
            restart_hysteria2_service
            ;;
        5)
            uninstall_hysteria2
            ;;
        6)
            return
            ;;
        *)
            error
            ;;
        esac

        echo
        pause
    done
}

restart_hysteria2() {
    if command -v systemctl >/dev/null 2>&1; then
        run_as_root systemctl restart hysteria-server
    else
        run_as_root service hysteria-server restart
    fi
}

write_hysteria2_config() {
    local listen_port_spec="$1"
    local cert_file="$2"
    local key_file="$3"
    local auth_pass="$4"
    local obfs_type="$5"
    local obfs_pass="$6"
    local enable_masq="$7"
    local masq_url="$8"

    if [[ -f "$HYSTERIA_CONFIG_FILE" ]]; then
        LAST_HYSTERIA_CONFIG_BACKUP="${HYSTERIA_CONFIG_FILE}.bak.$(date +%Y%m%d%H%M%S)"
        if ! sudo cp "$HYSTERIA_CONFIG_FILE" "$LAST_HYSTERIA_CONFIG_BACKUP"; then
            warn "备份 Hysteria 2 配置失败，已停止当前操作。"
            return 1
        fi
    else
        LAST_HYSTERIA_CONFIG_BACKUP=""
    fi

    if ! sudo mkdir -p "$(dirname "$HYSTERIA_CONFIG_FILE")"; then
        warn "创建 Hysteria 2 配置目录失败，已停止当前操作。"
        return 1
    fi

    if ! {
        printf '%s\n' "listen: :${listen_port_spec}"
        printf '%s\n' "tls:"
        printf '%s\n' "  cert: ${cert_file}"
        printf '%s\n' "  key: ${key_file}"
        printf '%s\n' "auth:"
        printf '%s\n' "  type: password"
        printf '%s\n' "  password: ${auth_pass}"
        if [[ "$obfs_type" == "salamander" ]]; then
            printf '%s\n' "obfs:"
            printf '%s\n' "  type: salamander"
            printf '%s\n' "  salamander:"
            printf '%s\n' "    password: ${obfs_pass}"
        elif [[ "$obfs_type" == "gecko" ]]; then
            printf '%s\n' "obfs:"
            printf '%s\n' "  type: gecko"
            printf '%s\n' "  gecko:"
            printf '%s\n' "    password: ${obfs_pass}"
            printf '%s\n' "    minPacketSize: 512"
            printf '%s\n' "    maxPacketSize: 1200"
        fi
        printf '%s\n' "quic:"
        printf '%s\n' "  initStreamReceiveWindow: 8388608"
        printf '%s\n' "  maxStreamReceiveWindow: 8388608"
        printf '%s\n' "  initConnReceiveWindow: 20971520"
        printf '%s\n' "  maxConnReceiveWindow: 20971520"
        printf '%s\n' "  maxIdleTimeout: 30s"
        printf '%s\n' "  disablePathMTUDiscovery: false"
        if [[ "$enable_masq" == "y" || "$enable_masq" == "Y" ]]; then
            printf '%s\n' "masquerade:"
            printf '%s\n' "  type: proxy"
            printf '%s\n' "  proxy:"
            printf '%s\n' "    url: ${masq_url}"
            printf '%s\n' "    rewriteHost: true"
        fi
    } | sudo tee "$HYSTERIA_CONFIG_FILE" >/dev/null; then
        warn "写入 Hysteria 2 配置失败，已停止当前操作。"
        return 1
    fi
}

generate_hysteria2_node() {
    local port
    local port_range
    local listen_port_spec
    local node_port_spec
    local domain
    local cert_file
    local key_file
    local auth_pass
    local custom_auth
    local enable_port_hopping
    local obfs_choice
    local obfs_type=""
    local obfs_label=""
    local obfs_pass
    local obfs_custom
    local enable_masq="n"
    local masq_url="https://www.python.org/"
    local node_name
    local uri_query
    local hy2_url

    if ! is_hysteria_installed; then
        warn "未找到 hysteria 命令，请先进入『管理 hysteria 2』安装。"
        return 1
    fi

    echo
    echo -e "${yellow}生成 hysteria 2 节点${none}"
    echo "----------------------------------------------------------------"

    domain=$(read_required "请输入连接域名（同时作为 SNI，需与证书中的域名一致）: ")
    domain="${domain,,}"
    if [[ ! "$domain" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; then
        warn "请输入有效域名，例如 example.com；不要填写 IP、协议、端口或路径。"
        return 1
    fi

    read -rp "是否启用端口跳跃? [y/N]: " enable_port_hopping
    if [[ "$enable_port_hopping" =~ ^[Yy]$ ]]; then
        port_range=$(read_port_range "请输入端口范围 [默认 30000-40000]: " "30000-40000")
        listen_port_spec="$port_range"
        node_port_spec="$port_range"
        if ! command -v nft >/dev/null 2>&1 && ! command -v iptables >/dev/null 2>&1; then
            warn "未检测到 nft 或 iptables，端口跳跃可能无法创建本地重定向规则。"
        fi
        notice "端口跳跃由 Hysteria 自动创建并清理本地重定向规则，需要 nftables 或 iptables。"
    else
        port=$(read_port "请输入监听端口 [默认 443]: " "443")
        listen_port_spec="$port"
        node_port_spec="$port"
    fi
    echo -e "${yellow}提示: Hysteria 服务以 hysteria 用户运行，证书和私钥文件需要允许该用户读取。${none}"
    cert_file=$(read_existing_file "请输入 TLS 证书 fullchain 文件路径: ")
    key_file=$(read_existing_file "请输入 TLS 私钥文件路径: ")

    echo
    notice "启用 Salamander 或 Gecko 后服务端不再是标准 HTTP/3，masquerade 不可用；混淆与 masquerade 必须互斥。"
    notice "伪装字段: masquerade.type、masquerade.proxy.url、rewriteHost；启用时固定使用 https://www.python.org/。"
    echo

    if command -v openssl >/dev/null 2>&1; then
        auth_pass=$(openssl rand -base64 16 | tr -d '\r\n')
    else
        auth_pass=$(dd if=/dev/urandom bs=18 count=1 status=none | base64 | tr -d '\n')
    fi
    if [[ -z "$auth_pass" ]]; then
        warn "生成 Hysteria 2 认证密码失败，已停止当前操作。"
        return 1
    fi

    read -rp "$(echo -e "已生成认证密码: ${cyan}${auth_pass}${none}，直接回车使用，或输入自定义密码: ")" custom_auth
    if [[ -n "$custom_auth" ]]; then
        auth_pass="$custom_auth"
    fi

    read -rp "$(echo -e "请选择混淆方式 [1-关闭 (默认) / 2-Salamander / 3-Gecko]: ")" obfs_choice
    case "$obfs_choice" in
    "" | 1)
        obfs_type=""
        obfs_label=""
        ;;
    2)
        obfs_type="salamander"
        obfs_label="Salamander"
        ;;
    3)
        obfs_type="gecko"
        obfs_label="Gecko"
        ;;
    *)
        warn "混淆方式输入错误，已停止当前操作。"
        return 1
        ;;
    esac

    if [[ -n "$obfs_type" ]]; then
        if command -v openssl >/dev/null 2>&1; then
            obfs_pass=$(openssl rand -base64 12 | tr -d '\r\n')
        else
            obfs_pass=$(dd if=/dev/urandom bs=12 count=1 status=none | base64 | tr -d '\r\n')
        fi
        if [[ -z "$obfs_pass" ]]; then
            warn "生成 ${obfs_label} 混淆密码失败，已停止当前操作。"
            return 1
        fi
        read -rp "$(echo -e "已生成 ${obfs_label} 混淆密码: ${cyan}${obfs_pass}${none}，直接回车使用，或输入自定义密码: ")" obfs_custom
        if [[ -n "$obfs_custom" ]]; then
            obfs_pass="$obfs_custom"
        fi
        warn "已启用 ${obfs_label} 混淆，masquerade 伪装失效；如需启用 masquerade，请关闭混淆后重新生成。"
        enable_masq="n"
    else
        read -rp "是否启用 masquerade 伪装（固定使用 https://www.python.org/）? [y/N]: " enable_masq
    fi

    if ! write_hysteria2_config "$listen_port_spec" "$cert_file" "$key_file" "$auth_pass" "$obfs_type" "$obfs_pass" "$enable_masq" "$masq_url"; then
        if [[ -n "$LAST_HYSTERIA_CONFIG_BACKUP" ]]; then
            restore_last_hysteria_config_backup
        fi
        return 1
    fi

    echo
    echo -e "${yellow}重启 Hysteria 服务${none}"
    echo "----------------------------------------------------------------"
    if ! restart_hysteria2; then
        warn "Hysteria 服务重启失败，正在恢复旧配置。"
        restore_last_hysteria_config_backup
        return 1
    fi

    sleep 1
    if ! is_hysteria_running; then
        warn "Hysteria 服务未正常运行，正在恢复旧配置。"
        restore_last_hysteria_config_backup
        return 1
    fi
    ok "Hysteria 2 已正常运行。"

    uri_query="insecure=0&sni=${domain}"
    if [[ -n "$obfs_type" ]]; then
        uri_query+="&obfs=${obfs_type}&obfs-password=$(url_encode "$obfs_pass")"
    fi
    node_name="HYSTERIA2"
    hy2_url="hysteria2://$(url_encode "$auth_pass")@${domain}:${node_port_spec}/?${uri_query}#${node_name}"

    echo
    echo "---------- Hysteria 2 节点信息 ----------"
    echo -e "域名/SNI: ${cyan}${domain}${none}"
    if [[ "$enable_port_hopping" =~ ^[Yy]$ ]]; then
        echo -e "端口范围: ${cyan}${node_port_spec}${none}"
        echo -e "端口跳跃间隔: ${cyan}客户端默认 30s${none}"
    else
        echo -e "端口: ${cyan}${node_port_spec}${none}"
    fi
    if [[ -n "$obfs_type" ]]; then
        echo -e "混淆: ${cyan}${obfs_label}${none}"
    else
        echo -e "混淆: ${cyan}关闭${none}"
    fi
    if [[ "$enable_masq" =~ ^[Yy]$ ]]; then
        echo -e "伪装: ${cyan}${masq_url}${none}"
    else
        echo -e "伪装: ${cyan}关闭${none}"
    fi
    echo -e "${green}${hy2_url}${none}"
    echo "------------------------------------------"
}

get_mieru_package_type() {
    if [[ -f /etc/debian_version ]] && command -v dpkg >/dev/null 2>&1; then
        echo "deb"
    elif command -v rpm >/dev/null 2>&1; then
        echo "rpm"
    elif command -v dpkg >/dev/null 2>&1; then
        echo "deb"
    fi
}

install_mieru_package() {
    local action="$1"
    local version
    local arch
    local deb_arch
    local rpm_arch
    local package_type
    local package_name
    local package_url
    local checksum_name
    local workdir
    local target_user

    version=$(get_latest_mieru_version)
    if [[ -z "$version" ]]; then
        warn "获取 Mieru 最新版本失败，已停止当前操作。"
        return 1
    fi
    version="${version#v}"

    arch=$(uname -m)
    case "$arch" in
    x86_64)
        deb_arch="amd64"
        rpm_arch="x86_64"
        ;;
    aarch64 | arm64)
        deb_arch="arm64"
        rpm_arch="aarch64"
        ;;
    *)
        warn "不支持的 CPU 架构: $arch，已停止当前操作。"
        return 1
        ;;
    esac

    package_type=$(get_mieru_package_type)
    if [[ -z "$package_type" ]]; then
        warn "未找到 dpkg 或 rpm，无法安装 Mieru 服务端。"
        return 1
    fi

    if [[ "$package_type" == "deb" ]]; then
        package_name="mita_${version}_${deb_arch}.deb"
    else
        package_name="mita-${version}-1.${rpm_arch}.rpm"
    fi
    package_url="https://github.com/enfein/mieru/releases/download/v${version}/${package_name}"
    checksum_name="${package_name}.sha256.txt"

    if ! workdir=$(mktemp -d); then
        warn "创建 Mieru 临时目录失败，已停止当前操作。"
        return 1
    fi
    track_mieru_temp "$workdir"

    echo "下载地址: ${package_url}"
    if ! curl -fSsL -o "$workdir/$package_name" "$package_url"; then
        warn "下载 Mieru 安装包失败，已停止当前操作。"
        remove_mieru_temp "$workdir"
        return 1
    fi
    if ! curl -fSsL -o "$workdir/$checksum_name" "${package_url}.sha256.txt"; then
        warn "下载 Mieru 校验文件失败，已停止当前操作。"
        remove_mieru_temp "$workdir"
        return 1
    fi
    if ! command -v sha256sum >/dev/null 2>&1; then
        warn "未找到 sha256sum，无法校验 Mieru 安装包。"
        remove_mieru_temp "$workdir"
        return 1
    fi

    echo -e "${yellow}校验 Mieru 安装包${none}"
    if ! (cd "$workdir" && sha256sum -c "$checksum_name"); then
        warn "Mieru 安装包 SHA256 校验失败，已停止当前操作。"
        remove_mieru_temp "$workdir"
        return 1
    fi
    ok "Mieru 安装包 SHA256 校验通过。"

    echo -e "${yellow}${action} Mieru 服务端 (mita)${none}"
    if [[ "$package_type" == "deb" ]]; then
        if ! run_as_root dpkg -i "$workdir/$package_name"; then
            warn "${action} Mieru 服务端失败，已停止当前操作。"
            remove_mieru_temp "$workdir"
            return 1
        fi
    else
        if ! run_as_root rpm -Uvh --force "$workdir/$package_name"; then
            warn "${action} Mieru 服务端失败，已停止当前操作。"
            remove_mieru_temp "$workdir"
            return 1
        fi
    fi
    remove_mieru_temp "$workdir"

    if ! ensure_mita_daemon; then
        warn "Mieru 服务端守护进程启动失败，请检查 systemctl status mita。"
        return 1
    fi
    if [[ "$action" == "更新" ]] && command -v systemctl >/dev/null 2>&1; then
        if ! run_as_root systemctl restart mita; then
            warn "Mieru 服务端重启失败，请检查 systemctl status mita。"
            return 1
        fi
        sleep 1
        if ! run_as_root systemctl is-active --quiet mita; then
            warn "Mieru 服务端更新后未正常运行。"
            return 1
        fi
    fi

    target_user="${SUDO_USER:-}"
    if [[ -z "$target_user" && $EUID -ne 0 ]]; then
        target_user="$USER"
    fi
    if [[ -n "$target_user" && "$target_user" != "root" ]]; then
        if run_as_root usermod -aG mita "$target_user" >/dev/null 2>&1; then
            notice "已将用户 ${target_user} 加入 mita 组；重新登录后可直接运行 mita 命令。"
        fi
    fi

    ok "Mieru 服务端 (mita) ${action}完成。"
}

install_mieru() {
    echo
    echo -e "${yellow}安装 Mieru 服务端 (mita) 最新版本${none}"
    echo "----------------------------------------------------------------"
    install_mieru_package "安装"
}

update_mieru() {
    echo
    echo -e "${yellow}更新 Mieru 服务端 (mita)${none}"
    echo "----------------------------------------------------------------"
    if ! is_mieru_installed; then
        warn "未安装 Mieru 服务端，请先选择安装。"
        return 1
    fi
    install_mieru_package "更新"
}

uninstall_mieru() {
    echo
    echo -e "${yellow}卸载 Mieru 服务端 (mita)${none}"
    echo "----------------------------------------------------------------"

    if command -v dpkg >/dev/null 2>&1 && dpkg -s mita >/dev/null 2>&1; then
        if ! run_as_root dpkg -P mita; then
            warn "卸载 Mieru 服务端失败，已停止当前操作。"
            return 1
        fi
    elif command -v rpm >/dev/null 2>&1 && rpm -q mita >/dev/null 2>&1; then
        if ! run_as_root rpm -e mita; then
            warn "卸载 Mieru 服务端失败，已停止当前操作。"
            return 1
        fi
    else
        warn "未找到通过 dpkg 或 rpm 安装的 Mieru 服务端。"
        return 1
    fi

    ok "Mieru 服务端 (mita) 已卸载。"
}

stop_mieru() {
    echo
    echo -e "${yellow}停止 Mieru${none}"
    echo "----------------------------------------------------------------"
    if ! is_mieru_installed; then
        warn "未安装 Mieru。"
        return 1
    fi
    if ! is_mita_running; then
        notice "Mieru 当前未运行。"
        return 0
    fi
    if ! mita_cmd stop; then
        warn "Mieru 停止失败。"
        return 1
    fi

    sleep 1
    if is_mita_running; then
        warn "Mieru 停止失败。"
        return 1
    fi
    ok "Mieru 已停止。"
}

restart_mieru() {
    echo
    echo -e "${yellow}重启 Mieru${none}"
    echo "----------------------------------------------------------------"
    if ! is_mieru_installed; then
        warn "未安装 Mieru。"
        return 1
    fi
    if ! ensure_mita_daemon; then
        warn "Mieru 服务端守护进程未运行，请检查 systemctl status mita。"
        return 1
    fi

    mita_cmd stop >/dev/null 2>&1 || true
    if ! mita_cmd start; then
        warn "Mieru 重启失败。"
        return 1
    fi

    sleep 1
    if ! is_mita_running; then
        warn "Mieru 重启后未正常运行。"
        return 1
    fi
    ok "Mieru 已正常运行。"
}

generate_mieru_node() {
    echo
    echo -e "${yellow}创建 Mieru 节点${none}"
    echo "----------------------------------------------------------------"

    if ! is_mieru_installed; then
        warn "未找到 mita 命令，请先进入『管理 Mieru』安装。"
        return 1
    fi
    if ! ensure_mita_daemon; then
        warn "Mieru 服务端守护进程未运行，请检查 systemctl status mita。"
        return 1
    fi
    if ! check_mieru_time_sync; then
        return 1
    fi

    local server
    local detected_server
    local input_server
    local port
    local transport="TCP"
    local username
    local mieru_pass
    local config_file
    local backup=""
    local confirm_replace
    local start_failed=0

    detected_server=$(get_public_ipv4)
    if [[ -n "$detected_server" ]] && is_ipv4_address "$detected_server"; then
        read -rp "$(echo -e "检测到公网 IPv4: ${cyan}${detected_server}${none}，直接回车使用，或输入其他 IP: ")" input_server
        server="${input_server:-$detected_server}"
    else
        server=$(read_required "未检测到公网 IPv4，请输入 VPS 公网 IP: ")
    fi

    if ! is_ipv4_address "$server" && [[ "$server" != *:* ]]; then
        warn "请输入有效的 IPv4 或 IPv6 地址，不要填写域名、协议、端口或路径。"
        return 1
    fi
    if [[ "$server" == *[[:space:]]* || "$server" == *"/"* || "$server" == *"?"* || "$server" == *"#"* || "$server" == *"@"* ]]; then
        warn "节点地址格式不正确。"
        return 1
    fi
    if [[ "$server" == *:* && ! "$server" =~ ^[0-9A-Fa-f:]+$ ]]; then
        warn "节点地址格式不正确。"
        return 1
    fi

    port=$(read_port "请输入 Mieru 监听端口 [默认 8443]: " "8443")
    if ((10#$port < 1025)); then
        warn "Mieru 端口必须在 1025-65535 之间。"
        return 1
    fi

    if [[ -s "$MIERU_SERVER_CONFIG_FILE" ]]; then
        warn "检测到现有 Mieru 服务端配置，继续将覆盖当前用户和端口。"
        read -rp "是否继续创建/重建节点? [y/N]: " confirm_replace
        [[ "$confirm_replace" =~ ^[Yy]$ ]] || return 0
    fi

    username="u$(generate_random_hex 8)"
    mieru_pass=$(generate_random_hex 24)
    if [[ ! "$username" =~ ^[A-Za-z0-9._-]{1,64}$ ]]; then
        warn "生成 Mieru 用户名失败，已停止当前操作。"
        return 1
    fi
    if [[ ! "$mieru_pass" =~ ^[A-Za-z0-9._~-]{12,64}$ ]]; then
        warn "生成 Mieru 密码失败，已停止当前操作。"
        return 1
    fi

    if ! config_file=$(mktemp); then
        warn "创建 Mieru 临时配置文件失败，已停止当前操作。"
        return 1
    fi
    track_mieru_temp "$config_file"
    {
        printf '%s\n' '{'
        printf '%s\n' '    "portBindings": ['
        printf '%s\n' '        {'
        printf '%s\n' "            \"port\": ${port},"
        printf '%s\n' "            \"protocol\": \"${transport}\""
        printf '%s\n' '        }'
        printf '%s\n' '    ],'
        printf '%s\n' '    "users": ['
        printf '%s\n' '        {'
        printf '%s\n' "            \"name\": \"${username}\","
        printf '%s\n' "            \"password\": \"${mieru_pass}\""
        printf '%s\n' '        }'
        printf '%s\n' '    ],'
        printf '%s\n' '    "loggingLevel": "INFO",'
        printf '%s\n' '    "mtu": 1400,'
        printf '%s\n' '    "dns": {'
        printf '%s\n' '        "dualStack": "PREFER_IPv4"'
        printf '%s\n' '    }'
        printf '%s\n' '}'
    } > "$config_file"

    if [[ -s "$MIERU_SERVER_CONFIG_FILE" ]]; then
        if ! backup=$(mktemp); then
            remove_mieru_temp "$config_file"
            warn "创建 Mieru 配置备份文件失败，已停止当前操作。"
            return 1
        fi
        track_mieru_temp "$backup"
        if ! run_as_root cp "$MIERU_SERVER_CONFIG_FILE" "$backup"; then
            remove_mieru_temp "$config_file"
            remove_mieru_temp "$backup"
            warn "备份现有 Mieru 配置失败，已停止当前操作。"
            return 1
        fi
        chmod 600 "$backup"
    fi

    echo
    echo -e "${yellow}写入 Mieru 服务端配置${none}"
    echo "----------------------------------------------------------------"
    if ! mita_cmd replace config "$config_file"; then
        warn "写入 Mieru 服务端配置失败，已停止当前操作。"
        remove_mieru_temp "$config_file"
        [[ -n "$backup" ]] && remove_mieru_temp "$backup"
        return 1
    fi
    remove_mieru_temp "$config_file"

    echo
    echo -e "${yellow}重启 Mieru 服务端${none}"
    echo "----------------------------------------------------------------"
    mita_cmd stop >/dev/null 2>&1 || true
    if is_mita_running; then
        warn "无法停止现有 Mieru 服务端代理。"
        start_failed=1
    fi
    if [[ "$start_failed" -eq 0 ]] && ! mita_cmd start; then
        start_failed=1
    fi
    sleep 1
    if [[ "$start_failed" -eq 0 ]] && ! is_mita_running; then
        start_failed=1
    fi

    if [[ "$start_failed" -eq 1 ]]; then
        if [[ -n "$backup" ]]; then
            untrack_mieru_temp "$backup"
            warn "新配置启动失败，正在恢复旧配置。"
            if run_as_root cp "$backup" "$MIERU_SERVER_CONFIG_FILE" &&
                run_as_root chown mita:mita "$MIERU_SERVER_CONFIG_FILE" &&
                run_as_root chmod 660 "$MIERU_SERVER_CONFIG_FILE" &&
                run_as_root systemctl restart mita; then
                sleep 1
                if is_mita_running; then
                    ok "已恢复旧配置，Mieru 服务端正常运行。"
                    remove_mieru_temp "$backup"
                else
                    warn "已恢复旧配置，但 Mieru 服务端仍未运行。备份保留在 ${backup}"
                fi
            else
                warn "恢复旧配置失败，备份保留在 ${backup}"
            fi
        else
            warn "新配置启动失败，且没有可恢复的旧配置。"
        fi
        return 1
    fi
    [[ -n "$backup" ]] && remove_mieru_temp "$backup"
    ok "Mieru 服务端已正常运行。"

    echo
    echo "---------- Mieru 节点信息 ----------"
    echo -e "地址: ${cyan}${server}${none}"
    echo -e "端口: ${cyan}${port}${none}"
    echo -e "协议: ${cyan}${transport}${none}"
    echo -e "用户名: ${cyan}${username}${none}"
    echo -e "密码: ${cyan}${mieru_pass}${none}"
    echo -e "分享链接: ${green}mierus://$(url_encode "$username"):$(url_encode "$mieru_pass")@$(format_server_for_url "$server")?port=${port}&protocol=${transport}&profile=default${none}"
    echo "-------------------------------------"
}

manage_mieru_menu() {
    local choice

    while :; do
        echo
        echo "请选择 Mieru 管理功能:"
        echo "  1. 安装 Mieru"
        echo "  2. 更新 Mieru"
        echo "  3. 停止 Mieru"
        echo "  4. 重启 Mieru"
        echo "  5. 卸载 Mieru"
        echo "  6. 返回上级菜单"
        read -rp "请输入选项 [1-6]: " choice

        case "$choice" in
        1)
            install_mieru
            ;;
        2)
            update_mieru
            ;;
        3)
            stop_mieru
            ;;
        4)
            restart_mieru
            ;;
        5)
            uninstall_mieru
            ;;
        6)
            return
            ;;
        *)
            error
            ;;
        esac

        echo
        pause
    done
}

validate_port() {
    local port="$1"

    [[ "$port" =~ ^[0-9]+$ ]] && ((port >= 1 && port <= 65535))
}

read_required() {
    local prompt="$1"
    local value

    while :; do
        read -rp "$prompt" value
        if [[ -n "$value" ]]; then
            echo "$value"
            return
        fi
        error >&2
    done
}

read_port() {
    local prompt="$1"
    local default_port="$2"
    local port

    while :; do
        read -rp "$prompt" port
        [[ -z "$port" ]] && port="$default_port"

        if validate_port "$port"; then
            echo "$port"
            return
        fi

        error >&2
    done
}

validate_port_range() {
    local range="$1"
    local start
    local end

    [[ "$range" =~ ^([0-9]+)-([0-9]+)$ ]] || return 1
    start=$((10#${BASH_REMATCH[1]}))
    end=$((10#${BASH_REMATCH[2]}))
    ((start >= 1025 && end <= 65535 && start <= end))
}

read_port_range() {
    local prompt="$1"
    local default_range="$2"
    local range

    while :; do
        read -rp "$prompt" range
        [[ -z "$range" ]] && range="$default_range"
        range="${range// /}"

        if validate_port_range "$range"; then
            echo "$range"
            return
        fi

        error >&2
    done
}

generate_short_id() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 8
    else
        hexdump -n 8 -e '8/1 "%02x"' /dev/urandom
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

format_server_for_url() {
    local server="$1"

    if [[ "$server" == *:* && "$server" != \[*\] ]]; then
        echo "[$server]"
    else
        echo "$server"
    fi
}

read_existing_file() {
    local prompt="$1"
    local value

    while :; do
        read -rp "$prompt" value
        if [[ -f "$value" ]]; then
            echo "$value"
            return
        fi

        warn "文件不存在: $value" >&2
    done
}

confirm_use_wildcard_cert() {
    local answer

    while :; do
        read -rp "$(echo -e "是否使用泛域名证书路径? [${green}Y${none}/n]: ")" answer
        case "${answer,,}" in
        "" | y | yes)
            return 0
            ;;
        n | no)
            return 1
            ;;
        *)
            error >&2
            ;;
        esac
    done
}

list_wildcard_certs() {
    local cert
    local key

    [[ -d "$DOMAIN_CERT_DIR" ]] || return 0

    for cert in "$DOMAIN_CERT_DIR"/*.fullchain.cer; do
        [[ -f "$cert" ]] || continue
        [[ "$(basename "$cert")" =~ ^\*\.(.+)\.fullchain\.cer$ ]] || continue
        key="${cert%.fullchain.cer}.key"
        [[ -f "$key" ]] || continue
        printf '%s\n' "$cert"
    done
}

select_wildcard_cert() {
    local certs
    local cert
    local count=0
    local choice
    local index

    certs=$(list_wildcard_certs)
    if [[ -z "$certs" ]]; then
        warn "未在 ${DOMAIN_CERT_DIR} 找到可用的泛域名证书（*.xxx.com）。"
        notice "请先通过『申请域名证书』→『Cloudflare DNS API』申请泛域名证书。"
        return 1
    fi

    echo
    echo "---------- 已存在的泛域名证书 ----------"
    while IFS= read -r cert; do
        count=$((count + 1))
        echo "  ${count}. ${cert}"
    done <<< "$certs"
    echo "---------------------------------------"

    read -rp "请选择要使用的证书 [1-${count}]: " choice
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || ((choice < 1 || choice > count)); then
        warn "无效的选择，已取消。"
        return 1
    fi

    index=0
    while IFS= read -r cert; do
        index=$((index + 1))
        if [[ "$index" -eq "$choice" ]]; then
            SELECTED_CERT_FILE="$cert"
            SELECTED_KEY_FILE="${cert%.fullchain.cer}.key"
            return 0
        fi
    done <<< "$certs"

    warn "无效的选择，已取消。"
    return 1
}

restart_xray() {
    if command -v systemctl >/dev/null 2>&1; then
        run_as_root systemctl restart xray
    else
        run_as_root service xray restart
    fi
}

is_xray_running() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet xray
    else
        service xray status >/dev/null 2>&1
    fi
}

prepare_xray_runtime_files() {
    local log_dir="/var/log/xray"
    local log_file

    if ! id -u xray >/dev/null 2>&1; then
        warn "未找到 xray 用户，请先重新安装 Xray。"
        return 1
    fi

    if ! run_as_root chown root:xray "$XRAY_CONFIG_FILE" ||
        ! run_as_root chmod 640 "$XRAY_CONFIG_FILE"; then
        warn "修正 Xray 配置文件权限失败: ${XRAY_CONFIG_FILE}"
        return 1
    fi

    if ! run_as_root mkdir -p "$log_dir" ||
        ! run_as_root chown xray:xray "$log_dir" ||
        ! run_as_root chmod 700 "$log_dir"; then
        warn "准备 Xray 日志目录失败: ${log_dir}"
        return 1
    fi

    for log_file in access.log error.log; do
        if ! run_as_root touch "${log_dir}/${log_file}" ||
            ! run_as_root chown xray:xray "${log_dir}/${log_file}" ||
            ! run_as_root chmod 600 "${log_dir}/${log_file}"; then
            warn "修正 Xray 日志文件权限失败: ${log_dir}/${log_file}"
            return 1
        fi
    done
}

test_xray_config() {
    if ! command -v xray >/dev/null 2>&1; then
        warn "未找到 xray 命令，请先安装 xray。"
        return 1
    fi

    run_as_xray xray run -test -config "$XRAY_CONFIG_FILE" >/tmp/xray_config_test.log 2>&1
}

restore_last_config_backup() {
    if [[ -z "$LAST_CONFIG_BACKUP" || ! -f "$LAST_CONFIG_BACKUP" ]]; then
        warn "没有可恢复的 Xray 旧配置。"
        return 1
    fi

    if ! cp "$LAST_CONFIG_BACKUP" "$XRAY_CONFIG_FILE"; then
        warn "恢复 Xray 旧配置失败。"
        return 1
    fi

    warn "已恢复上一次备份配置: $LAST_CONFIG_BACKUP"

    if ! restart_xray; then
        warn "旧配置已恢复，但 Xray 重启失败。"
        return 1
    fi

    sleep 1
    if ! is_xray_running; then
        warn "旧配置已恢复，但 Xray 仍未正常运行。"
        return 1
    fi

    ok "Xray 已使用旧配置重新启动。"
}

restart_and_check_xray() {
    local test_log="/tmp/xray_config_test.log"

    echo
    echo -e "${yellow}测试 Xray 配置${none}"
    echo "----------------------------------------------------------------"
    rm -f "$test_log"
    if ! prepare_xray_runtime_files; then
        warn "准备 Xray 运行权限失败，正在恢复旧配置。"
        restore_last_config_backup
        return 1
    fi
    if ! test_xray_config; then
        warn "Xray 配置测试失败，错误信息如下:"
        [[ -f "$test_log" ]] && cat "$test_log"
        rm -f "$test_log"
        restore_last_config_backup
        return 1
    fi
    rm -f "$test_log"

    echo
    echo -e "${yellow}重启 Xray${none}"
    echo "----------------------------------------------------------------"
    if ! restart_xray; then
        warn "Xray 重启失败，正在恢复旧配置。"
        restore_last_config_backup
        return 1
    fi

    sleep 1
    if ! is_xray_running; then
        warn "Xray 未正常运行，正在恢复旧配置。"
        restore_last_config_backup
        return 1
    fi

    ok "Xray 已正常运行。"
}

write_vless_reality_config() {
    local port="$1"
    local uuid="$2"
    local private_key="$3"
    local short_id="$4"
    local sni="$5"
    local target_port="$6"

    if ! command -v python3 >/dev/null 2>&1; then
        warn "未找到 python3，正在安装 python3。"
        if ! sudo apt update; then
            warn "更新软件包索引失败，已停止当前操作。"
            return 1
        fi
        if ! sudo apt install -y python3; then
            warn "安装 python3 失败，已停止当前操作。"
            return 1
        fi
    fi

    if [[ -f "$XRAY_CONFIG_FILE" ]]; then
        LAST_CONFIG_BACKUP="${XRAY_CONFIG_FILE}.bak.$(date +%Y%m%d%H%M%S)"
        if ! cp "$XRAY_CONFIG_FILE" "$LAST_CONFIG_BACKUP"; then
            warn "备份 Xray 配置失败，已停止当前操作。"
            return 1
        fi
    else
        LAST_CONFIG_BACKUP=""
    fi

    if ! mkdir -p "$(dirname "$XRAY_CONFIG_FILE")"; then
        warn "创建 Xray 配置目录失败，已停止当前操作。"
        return 1
    fi

    XRAY_CONFIG_FILE="$XRAY_CONFIG_FILE" \
    XRAY_PORT="$port" \
    XRAY_UUID="$uuid" \
    XRAY_PRIVATE_KEY="$private_key" \
    XRAY_SHORT_ID="$short_id" \
    XRAY_SNI="$sni" \
    XRAY_TARGET_PORT="$target_port" \
    python3 <<'PY'
import json
import os
from pathlib import Path

config_file = Path(os.environ["XRAY_CONFIG_FILE"])
node_tag = "vless-reality-vision"

default_config = {
    "log": {
        "access": "/var/log/xray/access.log",
        "error": "/var/log/xray/error.log",
        "loglevel": "warning",
    },
    "inbounds": [],
    "outbounds": [
        {"tag": "direct", "protocol": "freedom"},
        {"tag": "block", "protocol": "blackhole"},
    ],
    "routing": {
        "domainStrategy": "IPIfNonMatch",
        "rules": [
            {
                "type": "field",
                "ip": ["geoip:private"],
                "outboundTag": "block",
            }
        ],
    },
}

if config_file.exists() and config_file.stat().st_size > 0:
    with config_file.open("r", encoding="utf-8") as f:
        config = json.load(f)
else:
    config = default_config

if not isinstance(config, dict):
    config = default_config

config.setdefault("log", default_config["log"])
config.setdefault("inbounds", [])
config.setdefault("outbounds", default_config["outbounds"])
config.setdefault("routing", default_config["routing"])

inbound = {
    "tag": node_tag,
    "listen": "0.0.0.0",
    "port": int(os.environ["XRAY_PORT"]),
    "protocol": "vless",
    "settings": {
        "clients": [
            {
                "id": os.environ["XRAY_UUID"],
                "flow": "xtls-rprx-vision",
            }
        ],
        "decryption": "none",
    },
    "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
            "show": False,
            "dest": f'{os.environ["XRAY_SNI"]}:{os.environ["XRAY_TARGET_PORT"]}',
            "xver": 0,
            "serverNames": [os.environ["XRAY_SNI"]],
            "privateKey": os.environ["XRAY_PRIVATE_KEY"],
            "shortIds": [os.environ["XRAY_SHORT_ID"]],
        },
    },
    "sniffing": {
        "enabled": True,
        "destOverride": ["http", "tls"],
    },
}

inbounds = config.get("inbounds")
if not isinstance(inbounds, list):
    inbounds = []

replaced = False
for index, item in enumerate(inbounds):
    if isinstance(item, dict) and item.get("tag") == node_tag:
        inbounds[index] = inbound
        replaced = True
        break

if not replaced:
    inbounds.append(inbound)

config["inbounds"] = inbounds

with config_file.open("w", encoding="utf-8") as f:
    json.dump(config, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
}

write_vless_xhttp_config() {
    local port="$1" uuid="$2" path="$3" cert_file="$4" key_file="$5"
    if ! command -v python3 >/dev/null 2>&1; then
        warn "未找到 python3，正在安装 python3。"
        sudo apt update && sudo apt install -y python3 || return 1
    fi
    if [[ -f "$XRAY_CONFIG_FILE" ]]; then
        LAST_CONFIG_BACKUP="${XRAY_CONFIG_FILE}.bak.$(date +%Y%m%d%H%M%S)"
        cp "$XRAY_CONFIG_FILE" "$LAST_CONFIG_BACKUP" || return 1
    else LAST_CONFIG_BACKUP=""; fi
    mkdir -p "$(dirname "$XRAY_CONFIG_FILE")" || return 1
    XRAY_CONFIG_FILE="$XRAY_CONFIG_FILE" XRAY_LISTEN_PORT="$port" XRAY_UUID="$uuid" XRAY_XHTTP_PATH="$path" XRAY_CERT_FILE="$cert_file" XRAY_KEY_FILE="$key_file" python3 <<'PY'
import json, os
from pathlib import Path
f=Path(os.environ['XRAY_CONFIG_FILE'])
c=json.loads(f.read_text()) if f.exists() and f.stat().st_size else {'log':{'loglevel':'warning'},'inbounds':[],'outbounds':[{'tag':'direct','protocol':'freedom'}]}
if not isinstance(c, dict): raise ValueError('Xray 配置根节点必须是 JSON 对象')
ins=c.setdefault('inbounds',[])
if not isinstance(ins, list): raise ValueError('inbounds 必须是数组')
port=int(os.environ['XRAY_LISTEN_PORT'])
for x in ins:
    if isinstance(x,dict) and x.get('port')==port and x.get('tag')!='vless-xhttp': raise ValueError(f'端口 {port} 已被占用')
i={'tag':'vless-xhttp','listen':'0.0.0.0','port':port,'protocol':'vless','settings':{'clients':[{'id':os.environ['XRAY_UUID']}],'decryption':'none'},'streamSettings':{'network':'xhttp','security':'tls','tlsSettings':{'certificates':[{'certificateFile':os.environ['XRAY_CERT_FILE'],'keyFile':os.environ['XRAY_KEY_FILE']}]},'xhttpSettings':{'path':os.environ['XRAY_XHTTP_PATH'],'mode':'auto'}},'sniffing':{'enabled':True,'destOverride':['http','tls']}}
for n,x in enumerate(ins):
    if isinstance(x,dict) and x.get('tag')=='vless-xhttp': ins[n]=i; break
else: ins.append(i)
f.write_text(json.dumps(c,ensure_ascii=False,indent=2)+'\n')
PY
}

generate_vless_xhttp() {
    local domain port cert_file key_file uuid path vless_url
    command -v xray >/dev/null 2>&1 || { warn "未找到 xray 命令，请先安装 xray。"; return 1; }
    echo -e "${yellow}生成 vless+xhttp+tls 节点${none}"
    domain=$(read_required "请输入连接域名（证书须包含此域名）: ")
    [[ "$domain" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]] || { warn "域名格式无效。"; return 1; }
    port=$(read_port "请输入端口 [默认 2096]: " "2096")
    if confirm_use_wildcard_cert; then
        if ! select_wildcard_cert; then
            return 1
        fi
        cert_file="$SELECTED_CERT_FILE"
        key_file="$SELECTED_KEY_FILE"
        ok "已使用泛域名证书: ${SELECTED_CERT_FILE}"
        ok "已使用泛域名私钥: ${SELECTED_KEY_FILE}"
    else
        cert_file=$(read_existing_file "请输入 TLS 证书 fullchain 路径: ")
        key_file=$(read_existing_file "请输入 TLS 私钥路径: ")
    fi
    uuid=$(xray uuid); path="/xhttp"
    [[ -n "$uuid" ]] || { warn "生成 UUID 失败。"; return 1; }
    write_vless_xhttp_config "$port" "$uuid" "$path" "$cert_file" "$key_file" || { warn "写入 Xray 配置失败。"; [[ -n "$LAST_CONFIG_BACKUP" ]] && restore_last_config_backup; return 1; }
    restart_and_check_xray || return 1
    vless_url="vless://${uuid}@${domain}:${port}?encryption=none&security=tls&sni=${domain}&type=xhttp&path=$(url_encode "$path")&mode=auto#VLESS_XHTTP"
    echo; echo "---------- VLESS XHTTP 节点信息 ----------"; echo -e "${green}${vless_url}${none}"; echo "-------------------------------------------"
}

write_ss2022_config() {
    local port="$1"
    local ss_key="$2"

    if ! command -v python3 >/dev/null 2>&1; then
        warn "未找到 python3，正在安装 python3。"
        if ! sudo apt update; then
            warn "更新软件包索引失败，已停止当前操作。"
            return 1
        fi
        if ! sudo apt install -y python3; then
            warn "安装 python3 失败，已停止当前操作。"
            return 1
        fi
    fi

    if [[ -f "$XRAY_CONFIG_FILE" ]]; then
        LAST_CONFIG_BACKUP="${XRAY_CONFIG_FILE}.bak.$(date +%Y%m%d%H%M%S)"
        if ! cp "$XRAY_CONFIG_FILE" "$LAST_CONFIG_BACKUP"; then
            warn "备份 Xray 配置失败，已停止当前操作。"
            return 1
        fi
    else
        LAST_CONFIG_BACKUP=""
    fi

    if ! mkdir -p "$(dirname "$XRAY_CONFIG_FILE")"; then
        warn "创建 Xray 配置目录失败，已停止当前操作。"
        return 1
    fi

    XRAY_CONFIG_FILE="$XRAY_CONFIG_FILE" \
    XRAY_SS2022_PORT="$port" \
    XRAY_SS2022_KEY="$ss_key" \
    python3 <<'PY'
import json
import os
from pathlib import Path

config_file = Path(os.environ["XRAY_CONFIG_FILE"])
node_tag = "ss2022"
legacy_tag = "socks5"
port = int(os.environ["XRAY_SS2022_PORT"])

default_config = {
    "log": {
        "access": "/var/log/xray/access.log",
        "error": "/var/log/xray/error.log",
        "loglevel": "warning",
    },
    "inbounds": [],
    "outbounds": [
        {"tag": "direct", "protocol": "freedom"},
        {"tag": "block", "protocol": "blackhole"},
    ],
    "routing": {
        "domainStrategy": "IPIfNonMatch",
        "rules": [
            {
                "type": "field",
                "ip": ["geoip:private"],
                "outboundTag": "block",
            }
        ],
    },
}

if config_file.exists() and config_file.stat().st_size > 0:
    with config_file.open("r", encoding="utf-8") as f:
        config = json.load(f)
else:
    config = default_config

if not isinstance(config, dict):
    raise ValueError("Xray 配置根节点必须是 JSON 对象")

config.setdefault("log", default_config["log"])
config.setdefault("outbounds", default_config["outbounds"])
config.setdefault("routing", default_config["routing"])

inbounds = config.setdefault("inbounds", [])
if not isinstance(inbounds, list):
    raise ValueError("inbounds 必须是数组")

clean_inbounds = []
for existing in inbounds:
    if not isinstance(existing, dict):
        clean_inbounds.append(existing)
        continue
    if existing.get("tag") == node_tag:
        continue
    if existing.get("tag") == legacy_tag and existing.get("port") == port:
        continue
    if existing.get("port") == port:
        raise ValueError(f"端口 {port} 已被其他 Xray 入站占用")
    clean_inbounds.append(existing)
inbounds = clean_inbounds

inbound = {
    "tag": node_tag,
    "listen": "0.0.0.0",
    "port": port,
    "protocol": "shadowsocks",
    "settings": {
        "method": "2022-blake3-aes-256-gcm",
        "password": os.environ["XRAY_SS2022_KEY"],
        "network": "tcp,udp",
    },
}

for index, existing in enumerate(inbounds):
    if isinstance(existing, dict) and existing.get("tag") == node_tag:
        inbounds[index] = inbound
        break
else:
    inbounds.append(inbound)

config["inbounds"] = inbounds

with config_file.open("w", encoding="utf-8") as f:
    json.dump(config, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
}

generate_ss2022_node() {
    local server
    local server_for_url
    local port=8443
    local method="2022-blake3-aes-256-gcm"
    local ss_key
    local ss_url

    if ! command -v xray >/dev/null 2>&1; then
        warn "未找到 xray 命令，请先选择 1 安装 xray。"
        return 1
    fi

    echo
    echo -e "${yellow}创建 Shadowsocks 2022 节点${none}"
    echo "----------------------------------------------------------------"

    server=$(read_required "请输入 server 节点地址（域名或 IP）: ")
    if [[ "$server" == *[[:space:]]* || "$server" == *"/"* || "$server" == *"?"* || "$server" == *"#"* || "$server" == *"@"* ]]; then
        warn "节点地址格式不正确。"
        return 1
    fi
    if [[ "$server" == *:* && ! "$server" =~ ^[0-9A-Fa-f:]+$ ]]; then
        warn "节点地址格式不正确。"
        return 1
    fi

    ss_key=$(generate_base64_key 32)
    if [[ ! "$ss_key" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
        warn "生成 Shadowsocks 2022 密钥失败，已停止当前操作。"
        return 1
    fi

    if ! write_ss2022_config "$port" "$ss_key"; then
        warn "写入 Xray 配置失败。请确认现有配置文件是标准 JSON 格式。"
        [[ -n "$LAST_CONFIG_BACKUP" ]] && restore_last_config_backup
        return 1
    fi

    if ! restart_and_check_xray; then
        return 1
    fi

    server_for_url=$(format_server_for_url "$server")
    ss_url="ss://$(url_encode "$method"):$(url_encode "$ss_key")@${server_for_url}:${port}#SS2022"

    echo
    echo "---------- Shadowsocks 2022 节点信息 ----------"
    echo -e "${green}${ss_url}${none}"
    echo "加密方式: ${method}"
    echo "UDP: 开启"
    echo "-----------------------------------------------"
}

generate_vless_reality_vision() {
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
    local node_name
    local vless_url

    if ! command -v xray >/dev/null 2>&1; then
        warn "未找到 xray 命令，请先选择 1 安装 xray。"
        return 1
    fi

    echo
    echo -e "${yellow}生成 vless+xtls-rprx-vision+reality 节点${none}"
    echo "----------------------------------------------------------------"

    server=$(read_required "请输入 server 节点地址（域名或 IP）: ")
    port=$(read_port "请输入监听端口 [默认 443]: " "443")
    sni=$(read_required "请输入 SNI 域名: ")
    target_port=$(read_port "请输入 REALITY 目标端口 [默认 443]: " "443")

    if [[ "$sni" == *:* || "$sni" == */* ]]; then
        warn "SNI 必须是域名，不能包含端口或路径。"
        return 1
    fi

    uuid=$(xray uuid)
    keys=$(xray x25519)
    private_key=$(echo "$keys" | awk -F': ' '/PrivateKey|Private key/ {print $2; exit}')
    public_key=$(echo "$keys" | awk -F': ' '/PublicKey|Public key|Password/ {print $2; exit}')
    short_id=$(generate_short_id)
    node_name="VLESS_REALITY"
    server_for_url=$(format_server_for_url "$server")

    if [[ -z "$uuid" || -z "$private_key" || -z "$public_key" || -z "$short_id" ]]; then
        warn "参数生成失败，请确认 xray 命令可正常执行。"
        return 1
    fi

    if ! write_vless_reality_config "$port" "$uuid" "$private_key" "$short_id" "$sni" "$target_port"; then
        warn "写入 Xray 配置失败。请确认现有配置文件是标准 JSON 格式。"
        restore_last_config_backup
        return 1
    fi

    if ! restart_and_check_xray; then
        return 1
    fi

    vless_url="vless://${uuid}@${server_for_url}:${port}?encryption=none&flow=xtls-rprx-vision&fp=chrome&pbk=${public_key}&security=reality&sid=${short_id}&sni=${sni}&spx=%2F&type=tcp#${node_name}"

    echo
    echo "---------- VLESS Reality 节点信息 ----------"
    echo -e "${green}${vless_url}${none}"
    echo "--------------------------------------------"
}

enable_bbr() {
    echo
    echo -e "${yellow}开启 BBR${none}"
    echo "----------------------------------------------------------------"

    if ! sudo touch /etc/sysctl.d/99-bbr.conf; then
        warn "创建 BBR 配置文件失败，已停止当前操作。"
        return 1
    fi
    if ! sudo sed -i '/^net\.core\.default_qdisc/d' /etc/sysctl.d/99-bbr.conf; then
        warn "修改 BBR 队列配置失败，已停止当前操作。"
        return 1
    fi
    if ! sudo sed -i '/^net\.ipv4\.tcp_congestion_control/d' /etc/sysctl.d/99-bbr.conf; then
        warn "修改 BBR 拥塞控制配置失败，已停止当前操作。"
        return 1
    fi
    if ! echo 'net.core.default_qdisc=fq' | sudo tee -a /etc/sysctl.d/99-bbr.conf >/dev/null; then
        warn "写入 BBR 队列配置失败，已停止当前操作。"
        return 1
    fi
    if ! echo 'net.ipv4.tcp_congestion_control=bbr' | sudo tee -a /etc/sysctl.d/99-bbr.conf >/dev/null; then
        warn "写入 BBR 拥塞控制配置失败，已停止当前操作。"
        return 1
    fi
    if ! echo 'tcp_bbr' | sudo tee /etc/modules-load.d/bbr.conf >/dev/null; then
        warn "写入 BBR 模块配置失败，已停止当前操作。"
        return 1
    fi
    if ! sudo sysctl --system; then
        warn "应用 BBR 配置失败，已停止当前操作。"
        return 1
    fi

    if ! is_bbr_enabled; then
        warn "BBR 配置已写入，但当前未成功启用。"
        return 1
    fi

    ok "BBR 已成功启用。"
}

update_vps_system() {
    echo
    echo -e "${yellow}更新 VPS 系统${none}"
    echo "----------------------------------------------------------------"
    if ! sudo apt update; then
        warn "更新软件包索引失败，已停止当前操作。"
        return 1
    fi
    if ! sudo apt -y upgrade; then
        warn "升级 VPS 系统失败，已停止当前操作。"
        return 1
    fi
    ok "VPS 系统更新完成。"
}

get_acme_cmd() {
    if command -v acme.sh >/dev/null 2>&1; then
        echo "acme.sh"
    elif [[ -x "$HOME/.acme.sh/acme.sh" ]]; then
        echo "$HOME/.acme.sh/acme.sh"
    elif [[ -x "/root/.acme.sh/acme.sh" ]]; then
        echo "/root/.acme.sh/acme.sh"
    fi
}

ensure_acme_sh() {
    local acme_cmd
    local script

    acme_cmd=$(get_acme_cmd)
    if [[ -n "$acme_cmd" ]]; then
        return 0
    fi

    echo
    echo -e "${yellow}未找到 acme.sh，正在安装${none}"
    echo "----------------------------------------------------------------"
    if ! sudo apt update; then
        warn "更新软件包索引失败，已停止当前操作。"
        return 1
    fi
    if ! sudo apt install -y curl socat cron; then
        warn "安装 acme.sh 依赖失败，已停止当前操作。"
        return 1
    fi
    if ! script=$(curl -fsSL https://get.acme.sh); then
        warn "下载 acme.sh 安装脚本失败，已停止当前操作。"
        return 1
    fi
    if ! sh -s -- <<< "$script"; then
        warn "安装 acme.sh 失败，已停止当前操作。"
        return 1
    fi

    acme_cmd=$(get_acme_cmd)
    if [[ -z "$acme_cmd" ]]; then
        warn "acme.sh 安装完成后仍无法找到命令。"
        return 1
    fi
}

ensure_acme_cron() {
    local acme_cmd
    local cron_service

    acme_cmd="${1:-$(get_acme_cmd)}"
    if [[ -z "$acme_cmd" ]]; then
        warn "未找到 acme.sh，无法设置自动续签。"
        return 1
    fi

    if ! "$acme_cmd" --install-cronjob >/dev/null 2>&1; then
        warn "安装 acme.sh 自动续签任务失败。"
        return 1
    fi

    if command -v systemctl >/dev/null 2>&1; then
        if systemctl list-unit-files cron.service >/dev/null 2>&1; then
            cron_service="cron"
        elif systemctl list-unit-files crond.service >/dev/null 2>&1; then
            cron_service="crond"
        else
            warn "未找到 cron 或 crond 服务，无法启用自动续签。"
            return 1
        fi

        if ! systemctl enable --now "$cron_service" >/dev/null 2>&1; then
            warn "启用 $cron_service 服务失败。"
            return 1
        fi
    fi
}

issue_http_cert() {
    local domain
    local acme_cmd
    local cert_dir="$DOMAIN_CERT_DIR"
    local fullchain_file
    local key_file
    local install_args=()

    if ! ensure_acme_sh; then
        return 1
    fi

    acme_cmd=$(get_acme_cmd)
    domain=$(read_required "请输入要申请证书的域名: ")

    if [[ "$domain" == *:* || "$domain" == */* ]]; then
        warn "域名不能包含端口或路径。"
        return 1
    fi

    fullchain_file="${cert_dir}/${domain}.fullchain.cer"
    key_file="${cert_dir}/${domain}.key"
    echo
    echo -e "${yellow}使用 HTTP 验证申请证书: ${domain}${none}"
    echo "请确保该域名已解析到本 VPS，且 80 端口已放行、未被其他服务占用。"
    echo "----------------------------------------------------------------"
    if ! "$acme_cmd" --set-default-ca --server letsencrypt; then
        warn "设置 Let's Encrypt 为默认证书颁发机构失败，已停止当前操作。"
        return 1
    fi
    if ! "$acme_cmd" --issue --standalone -d "$domain" --keylength ec-256; then
        warn "证书申请失败，已停止当前操作。"
        return 1
    fi

    if ! sudo mkdir -p "$cert_dir"; then
        warn "创建证书目录失败，已停止当前操作。"
        return 1
    fi

    echo
    echo -e "${yellow}安装证书到 ${cert_dir}${none}"
    echo "----------------------------------------------------------------"
    install_args=(--install-cert -d "$domain" --ecc \
        --fullchain-file "$fullchain_file" \
        --key-file "$key_file")
    if ! "$acme_cmd" "${install_args[@]}"; then
        warn "证书安装失败，已停止当前操作。"
        return 1
    fi

    if ! sudo chmod 755 /etc/domain "$cert_dir"; then
        warn "设置证书目录权限失败，已停止当前操作。"
        return 1
    fi
    if ! sudo chmod 644 "$fullchain_file" "$key_file"; then
        warn "设置证书文件权限失败，已停止当前操作。"
        return 1
    fi
    if ! ensure_acme_cron; then
        return 1
    fi

    echo
    ok "证书申请并安装成功。"
    echo -e "证书路径: ${cyan}${fullchain_file}${none}"
    echo -e "私钥路径: ${cyan}${key_file}${none}"
    echo "acme.sh 已设置自动续签；续签时仅更新证书文件，不会自动重启服务。"
}

issue_cloudflare_cert() {
    local domain base_domain zone_id token zone_name response acme_cmd
    local cert_dir="$DOMAIN_CERT_DIR" fullchain_file key_file
    local install_args=()

    if [[ "$EUID" -ne 0 ]]; then
        warn "Cloudflare DNS 申请请以 root 运行，以保证 acme.sh 与 cron 使用同一用户。"
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        warn "需要 jq 验证 Cloudflare Zone ID，请先安装 jq。"
        return 1
    fi
    if [[ ! -x /root/.acme.sh/acme.sh ]] && ! HOME=/root ensure_acme_sh; then
        return 1
    fi
    acme_cmd=/root/.acme.sh/acme.sh
    if [[ ! -x "$acme_cmd" ]]; then
        warn "未找到 root 用户的 acme.sh，无法确保自动续签。"
        return 1
    fi

    read -rp "请输入要申请证书的域名: " domain
    domain="${domain,,}"
    base_domain="${domain#\*.}"
    if [[ ! "$base_domain" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]] ||
        [[ "$domain" != "$base_domain" && "$domain" != "*.${base_domain}" ]]; then
        warn "域名格式无效。"
        return 1
    fi
    read -rp "请输入 Cloudflare Zone ID: " zone_id
    if [[ ! "$zone_id" =~ ^[a-fA-F0-9]{32}$ ]]; then
        warn "Zone ID 必须是 32 位十六进制字符串。"
        return 1
    fi
    read -rsp "请输入 Cloudflare API Token (输入隐藏): " token
    echo
    if [[ -z "$token" || "$token" == *$'\n'* || "$token" == *$'\r'* || "$token" == *'"'* || "$token" == *'\'* ]]; then
        warn "API Token 格式无效。"
        return 1
    fi

    # 从标准输入传给 curl，避免凭据进入进程参数和输出。
    if ! response=$(printf 'header = "Authorization: Bearer %s"\n' "$token" |
        curl -fsS --config - "https://api.cloudflare.com/client/v4/zones/$zone_id" 2>/dev/null); then
        unset token
        warn "查询 Cloudflare Zone 失败，请检查 Zone Read 权限和 Zone ID。"
        return 1
    fi
    if [[ "$(jq -r '.success // false' <<< "$response" 2>/dev/null)" != true ]]; then
        unset token
        warn "Cloudflare 拒绝查询 Zone，请检查 Zone Read 权限和 Zone ID。"
        return 1
    fi
    zone_name=$(jq -r '.result.name // empty' <<< "$response" 2>/dev/null) || { unset token; return 1; }
    zone_name="${zone_name,,}"
    if [[ -z "$zone_name" || ( "$base_domain" != "$zone_name" && "$base_domain" != *."$zone_name" ) ]]; then
        unset token
        warn "Zone ID 对应的 Zone 与申请域名不匹配。"
        return 1
    fi

    fullchain_file="${cert_dir}/${domain}.fullchain.cer"
    key_file="${cert_dir}/${domain}.key"
    echo "使用 Cloudflare DNS API 申请证书: $domain (Zone: $zone_name)"
    if ! HOME=/root "$acme_cmd" --set-default-ca --server letsencrypt >/dev/null; then
        unset token
        warn "设置 Let's Encrypt 为默认颁发机构失败。"
        return 1
    fi
    # dns_cf 将凭据写入域名配置，root cron 续签无需交互环境变量。
    if ! (umask 077; HOME=/root CF_Token="$token" CF_Zone_ID="$zone_id" \
        "$acme_cmd" --issue --dns dns_cf -d "$domain" --keylength ec-256 >/dev/null 2>&1); then
        unset token
        warn "DNS 证书申请失败，请检查 DNS Edit 权限、DNS 传播和 root 的 acme.sh 日志。"
        return 1
    fi
    unset token
    if [[ ! -f "/root/.acme.sh/${domain}_ecc/${domain}.conf" ]] ||
        ! chmod 600 "/root/.acme.sh/${domain}_ecc/${domain}.conf"; then
        warn "无法确认或保护续签凭据配置，已停止证书安装。"
        return 1
    fi
    if ! mkdir -p "$cert_dir"; then
        warn "创建证书目录失败；证书已申请，可稍后重试安装。"
        return 1
    fi
    install_args=(--install-cert -d "$domain" --ecc
        --fullchain-file "$fullchain_file" --key-file "$key_file")
    if ! HOME=/root "$acme_cmd" "${install_args[@]}"; then
        warn "证书安装失败；证书已申请，但自动部署尚未设置。"
        return 1
    fi
    if ! chmod 755 /etc/domain "$cert_dir" || ! chmod 644 "$fullchain_file" "$key_file"; then
        warn "设置证书文件权限失败。"
        return 1
    fi
    if ! HOME=/root ensure_acme_cron "$acme_cmd"; then
        warn "证书已安装，但自动续签任务设置失败。"
        return 1
    fi
    ok "证书已安装，root 用户的 acme.sh 已设置自动续签。"
    echo "证书路径: $fullchain_file"
    echo "私钥路径: $key_file"
    notice "续签时仅更新证书文件，不会自动重启服务。"
}

issue_cert_menu() {
    local choice
    while :; do
        echo "请选择申请方式:"
        echo "  1. HTTP Standalone (需开放80端口)"
        echo "  2. Cloudflare DNS API (申请泛域名证书,格式 *.xxx.com)"
        echo "  3. 返回上级菜单"
        read -rp "请输入选项 [1-3]: " choice
        case "$choice" in
        1) issue_http_cert; return $? ;;
        2) issue_cloudflare_cert; return $? ;;
        3) return 0 ;;
        *) error ;;
        esac
    done
}

list_acme_domains() {
    local acme_cmd

    acme_cmd=$(get_acme_cmd)
    "$acme_cmd" --list 2>/dev/null | awk 'NR > 1 && $1 != "" {print $1}'
}

manage_certs() {
    local choice
    local acme_cmd

    if ! ensure_acme_sh; then
        return 1
    fi

    acme_cmd=$(get_acme_cmd)

    while :; do
        echo
        echo "---------- 当前 acme.sh 证书列表 ----------"
        if ! "$acme_cmd" --list; then
            warn "读取 acme.sh 证书列表失败，已停止当前操作。"
            return 1
        fi
        echo "-------------------------------------------"
        echo
        echo "请选择证书管理功能:"
        echo "  1. 删除证书"
        echo "  2. 返回上级菜单"
        read -rp "请输入选项 [1-2]: " choice

        case "$choice" in
        1)
            delete_acme_cert
            ;;
        2)
            return
            ;;
        *)
            error
            ;;
        esac

        echo
        pause
    done
}

delete_acme_cert() {
    local acme_cmd
    local domains
    local domain
    local matched=0
    local confirm
    local removed=0
    local acme_home
    local directory
    local candidate
    local directory_found=0
    local directory_removed=0

    if ! ensure_acme_sh; then
        return 1
    fi

    acme_cmd=$(get_acme_cmd)

    echo
    echo "---------- 当前 acme.sh 证书列表 ----------"
    if ! "$acme_cmd" --list; then
        warn "读取 acme.sh 证书列表失败，已停止当前操作。"
        return 1
    fi
    echo "-------------------------------------------"
    echo

    domains=$(list_acme_domains)
    if [[ -z "$domains" ]]; then
        warn "当前没有 acme.sh 证书。"
        return 0
    fi

    read -rp "请输入要删除的 ECC/非 ECC 证书域名，直接回车则不删除: " domain
    if [[ -z "$domain" ]]; then
        echo "未删除任何证书。"
        return 0
    fi

    while IFS= read -r item; do
        if [[ "$item" == "$domain" ]]; then
            matched=1
            break
        fi
    done <<< "$domains"

    if [[ "$matched" -ne 1 ]]; then
        warn "输入的域名不在证书列表中，未删除。"
        return 1
    fi

    read -rp "确认停止 ${domain} 的自动续签并删除证书文件? [y/N]: " confirm
    if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
        echo "已取消删除。"
        return 0
    fi

    echo
    echo -e "${yellow}删除证书: ${domain}${none}"
    echo "----------------------------------------------------------------"
    if "$acme_cmd" --remove -d "$domain" --ecc >/dev/null 2>&1; then
        removed=1
    elif "$acme_cmd" --remove -d "$domain" >/dev/null 2>&1; then
        removed=1
    fi
    if [[ "$removed" -ne 1 ]]; then
        warn "从 acme.sh 删除证书记录失败，已停止当前操作。"
        return 1
    fi

    for acme_home in "$HOME/.acme.sh" "/root/.acme.sh"; do
        for directory in "_ecc" ""; do
            candidate="$acme_home/${domain}${directory}"
            if [[ ! -d "$candidate" ]]; then
                continue
            fi

            directory_found=1
            if rm -rf "$candidate"; then
                directory_removed=1
                break 2
            fi
        done
    done

    if [[ "$directory_found" -eq 1 && "$directory_removed" -ne 1 ]]; then
        warn "删除 acme.sh 证书目录失败，已停止当前操作。"
        return 1
    fi
    if ! rm -f "$DOMAIN_CERT_DIR/${domain}.fullchain.cer" "$DOMAIN_CERT_DIR/${domain}.key"; then
        warn "删除已安装证书文件失败，已停止当前操作。"
        return 1
    fi

    ok "已删除 ${domain} 的 ECC/非 ECC 自动续签记录、证书目录和 ${DOMAIN_CERT_DIR} 中的安装文件。"
    notice "未停止或重启任何服务，请按实际配置手动处理。"
}

vless_node_menu() {
    local choice

    while :; do
        echo
        echo "请选择 vless 节点类型:"
        echo "  1. vless+xtls-rprx-vision+reality"
        echo "  2. vless+xhttp+tls"
        echo "  3. 返回上级菜单"
        read -rp "请输入选项 [1-3]: " choice

        case "$choice" in
        1)
            generate_vless_reality_vision
            ;;
        2)
            generate_vless_xhttp
            ;;
        3)
            return
            ;;
        *)
            error
            ;;
        esac

        echo
        pause
    done
}

print_menu() {
    echo "请选择功能:"
    echo "  1. 管理 xray"
    echo "  2. 管理 mieru"
    echo "  3. 管理 hysteria 2"
    echo "  4. 创建 vless 节点"
    echo "  5. 创建 Shadowsocks 2022 节点"
    echo "  6. 创建 mieru 节点"
    echo "  7. 创建 hysteria 2 节点"
    echo "  8. 开启 bbr"
    echo "  9. 更新 vps 系统"
    echo "  10. 申请域名证书"
    echo "  11. 管理证书"
    echo "  0. 退出"
    echo
}

main() {
    local choice

    if [[ $EUID -ne 0 ]]; then
        if [[ ! -f "$0" ]]; then
            echo "请以 root 用户运行此脚本。"
            exit 1
        fi
        exec sudo -- "$0" "$@"
    fi

    while :; do
        print_logo
        refresh_status
        print_status
        print_menu
        read -rp "请输入选项 [0-11]: " choice

        case "$choice" in
        1)
            manage_xray_menu
            ;;
        2)
            manage_mieru_menu
            ;;
        3)
            manage_hysteria2_menu
            ;;
        4)
            vless_node_menu
            ;;
        5)
            generate_ss2022_node
            ;;
        6)
            generate_mieru_node
            ;;
        7)
            generate_hysteria2_node
            ;;
        8)
            enable_bbr
            ;;
        9)
            update_vps_system
            ;;
        10)
            issue_cert_menu
            ;;
        11)
            manage_certs
            ;;
        0)
            echo "已退出。"
            exit 0
            ;;
        *)
            error
            ;;
        esac

        echo
        pause
    done
}

main
