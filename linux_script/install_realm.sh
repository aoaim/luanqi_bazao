#!/bin/bash

# Global Variables
REALM_BIN="/usr/local/bin/realm"
REALM_CONF_DIR="/etc/realm"
REALM_CONF="${REALM_CONF_DIR}/config.toml"
SERVICE_FILE="/etc/systemd/system/realm.service"
REALM_REPO="zhboner/realm"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
PLAIN='\033[0m'

log_info() { echo -e "${GREEN}$1${PLAIN}"; }
log_warn() { echo -e "${YELLOW}$1${PLAIN}"; }
log_err()  { echo -e "${RED}$1${PLAIN}" >&2; }

pause() {
    echo ""
    read -r -p "Press Enter to continue..."
}

# 临时目录: 下载与解压均在其中进行，退出时自动清理
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# Check Root
check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_err "Error: This script must be run as root!"
        exit 1
    fi
}

# Check OS (仅安装依赖时需要 apt)
check_os() {
    if [[ -f /etc/os-release ]]; then
        source /etc/os-release
        if [[ "$ID" != "debian" && "$ID" != "ubuntu" && "$ID_LIKE" != *"debian"* ]]; then
            log_err "Error: This script only supports Debian and Ubuntu!"
            exit 1
        fi
    else
        log_err "Error: OS detection failed. This script only supports Debian and Ubuntu!"
        exit 1
    fi
}

# Detect CPU architecture -> release asset suffix
detect_arch() {
    case "$(uname -m)" in
        x86_64)        echo "x86_64" ;;
        aarch64|arm64) echo "aarch64" ;;
        *)             return 1 ;;
    esac
}

# Install Dependencies
install_deps() {
    local missing=()
    local cmd
    for cmd in wget tar jq systemctl; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done

    if [[ ${#missing[@]} -eq 0 ]]; then
        return 0
    fi

    check_os
    log_info "Installing dependencies: ${missing[*]}"
    apt-get update && apt-get install -y "${missing[@]}"
}

# version_gt A B: A 严格大于 B 时返回 0
version_gt() {
    [[ "$1" != "$2" && "$(printf '%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]
}

# Get Latest Version (输出形如 v2.x.x；失败时返回 1，错误信息只写 stderr)
get_latest_version() {
    local version
    version=$(wget -qO- -T10 -t2 "https://api.github.com/repos/${REALM_REPO}/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null)

    if [[ ! "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        # API 被限流时回退到解析发布页
        version=$(wget -qO- -T10 -t2 "https://github.com/${REALM_REPO}/releases" 2>/dev/null \
            | grep -oP 'releases/tag/\Kv[0-9]+\.[0-9]+\.[0-9]+' | sort -V -r | head -n 1)
    fi

    if [[ -z "$version" ]]; then
        log_err "Error: Failed to get latest version from GitHub."
        return 1
    fi
    echo "$version"
}

# 已安装版本 (不含 v 前缀)；未安装则输出空
get_installed_version() {
    [[ -x "$REALM_BIN" ]] || return 0
    "$REALM_BIN" --version 2>/dev/null | awk '{print $2}' | sed 's/^v//'
}

# Download and Install Realm Binary
download_and_install_realm() {
    local version="$1"
    local arch
    arch=$(detect_arch) || { log_err "Error: Unsupported architecture $(uname -m)."; return 1; }

    local archive="${TMP_DIR}/realm.tar.gz"
    local url="https://github.com/${REALM_REPO}/releases/download/${version}/realm-${arch}-unknown-linux-gnu.tar.gz"

    log_info "Downloading Realm ${version} (${arch})..."
    if ! wget -q --show-progress -O "$archive" "$url"; then
        log_err "Error: Download failed."
        return 1
    fi

    log_info "Extracting Realm..."
    if ! tar -zxf "$archive" -C "$TMP_DIR" realm; then
        log_err "Error: Failed to extract the archive."
        return 1
    fi

    # install 会先删除再创建目标文件，更新正在运行的二进制也不会报 "Text file busy"
    if ! install -m 755 "${TMP_DIR}/realm" "$REALM_BIN"; then
        log_err "Error: Failed to install binary to ${REALM_BIN}."
        return 1
    fi
    rm -f "$archive" "${TMP_DIR}/realm"
}

count_rules() {
    [[ -f "$REALM_CONF" ]] || { echo 0; return; }
    grep -c '^\[\[endpoints\]\]' "$REALM_CONF"
}

# Initial Config
init_config() {
    mkdir -p "$REALM_CONF_DIR"

    if [[ ! -f "$REALM_CONF" ]]; then
        cat > "$REALM_CONF" <<EOF
[log]
level = "warn"

[network]
no_tcp = false
use_udp = true
zero_copy = true
EOF
        log_info "Config created at ${REALM_CONF}"
    fi
}

# Configure Service
configure_service() {
    log_info "Configuring systemd service..."
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=realm
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576
WorkingDirectory=${REALM_CONF_DIR}
ExecStart=${REALM_BIN} -c ${REALM_CONF}

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable realm >/dev/null 2>&1

    # 没有任何转发规则时 realm 无事可做，等添加规则后再启动
    if [[ "$(count_rules)" -eq 0 ]]; then
        log_warn "No forwarding rules yet. The service will start after you add one."
        return 0
    fi

    systemctl restart realm
    verify_service
}

verify_service() {
    sleep 1
    if systemctl is-active --quiet realm; then
        log_info "Realm is running."
    else
        log_err "Realm failed to start. Recent logs:"
        journalctl -u realm -n 15 --no-pager 2>/dev/null
        return 1
    fi
}

# Install Realm
install_realm() {
    install_deps || return 1

    local version
    version=$(get_latest_version) || return 1
    log_info "Latest version: ${version}"

    download_and_install_realm "$version" || return 1
    log_info "Realm installed successfully to ${REALM_BIN}"

    init_config
    configure_service
}

# Update Realm
update_realm() {
    local current_version
    current_version=$(get_installed_version)
    if [[ -z "$current_version" ]]; then
        log_err "Realm is not installed. Run the install option first."
        return 1
    fi

    install_deps || return 1

    local latest_version
    latest_version=$(get_latest_version) || return 1

    log_info "Current version: v${current_version}"
    log_info "Latest version: ${latest_version}"

    if version_gt "${latest_version#v}" "$current_version"; then
        log_warn "New version available. Updating..."
        download_and_install_realm "$latest_version" || return 1
        log_info "Realm updated successfully."
        if systemctl is-active --quiet realm; then
            restart_service
        fi
    else
        log_info "Realm is already up to date."
    fi
}

# Install or Update Realm
install_or_update_realm() {
    if [[ -x "$REALM_BIN" ]]; then
        update_realm
    else
        install_realm
    fi
}

# Uninstall Realm
uninstall_realm() {
    if [[ ! -x "$REALM_BIN" && ! -f "$SERVICE_FILE" ]]; then
        log_warn "Realm is not installed."
        return 0
    fi

    log_warn "Uninstalling Realm..."
    systemctl disable --now realm 2>/dev/null
    rm -f "$SERVICE_FILE" "$REALM_BIN"
    systemctl daemon-reload

    local remove_conf
    read -r -p "Do you want to remove configuration files? [y/N] " remove_conf
    if [[ "$remove_conf" =~ ^[Yy]$ ]]; then
        rm -rf "$REALM_CONF_DIR"
        log_info "Configuration removed."
    fi

    log_info "Realm uninstalled."
}

# Service Management Wrappers
start_service() {
    if [[ "$(count_rules)" -eq 0 ]]; then
        log_warn "No forwarding rules configured. Add a rule first."
        return 1
    fi
    systemctl start realm && verify_service
}
stop_service() { systemctl stop realm; log_info "Realm stopped."; }
restart_service() {
    if [[ "$(count_rules)" -eq 0 ]]; then
        # 规则被全部删除时停止服务，避免空配置反复重启
        systemctl stop realm 2>/dev/null
        log_warn "No forwarding rules left; service stopped."
        return 0
    fi
    systemctl restart realm && verify_service
}
show_status() { systemctl status realm --no-pager; }

# --- Rule helpers ---
is_valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

# 本地端口是否已被配置文件或系统其他进程占用
local_port_taken() {
    local port=$1
    if [[ -f "$REALM_CONF" ]] && grep -qE "^[[:space:]]*listen[[:space:]]*=[[:space:]]*\"[^\"]*:${port}\"" "$REALM_CONF"; then
        return 0
    fi
    if command -v ss >/dev/null 2>&1 && ss -ltnuH 2>/dev/null | awk '{n=split($5,a,":"); print a[n]}' | grep -qx "$port"; then
        return 0
    fi
    return 1
}

validate_rule() {
    local local_port=$1 remote_addr=$2 remote_port=$3

    if ! is_valid_port "$local_port"; then
        log_err "Invalid local port: ${local_port}"; return 1
    fi
    if ! is_valid_port "$remote_port"; then
        log_err "Invalid remote port: ${remote_port}"; return 1
    fi
    if [[ ! "$remote_addr" =~ ^[][A-Za-z0-9._:-]+$ ]]; then
        log_err "Invalid remote address: ${remote_addr}"; return 1
    fi
    if local_port_taken "$local_port"; then
        log_err "Local port ${local_port} is already in use."; return 1
    fi
}

# Configuration Management
add_rule() {
    init_config

    log_info "Adding forwarding rules..."
    echo -e "Format: ${YELLOW}LocalPort:RemoteIP:RemotePort${PLAIN} (e.g., 5000:1.2.3.4:443)"
    echo -e "Or enter only a local port to input the rest step by step."
    echo -e "Press Enter on an empty line to finish."

    local added=false input local_port remote_addr remote_port
    while true; do
        read -r -p "Enter Rule or Local Port: " input
        [[ -z "$input" ]] && break

        if [[ "$input" =~ ^([0-9]+):(.+):([0-9]+)$ ]]; then
            local_port="${BASH_REMATCH[1]}"
            remote_addr="${BASH_REMATCH[2]}"
            remote_port="${BASH_REMATCH[3]}"
        elif [[ "$input" =~ ^[0-9]+$ ]]; then
            local_port="$input"
            read -r -p "Enter Remote IP/Domain (e.g., 1.2.3.4 or example.com): " remote_addr
            read -r -p "Enter Remote Port (e.g., 443): " remote_port
        else
            log_err "Invalid input."
            continue
        fi

        validate_rule "$local_port" "$remote_addr" "$remote_port" || continue

        cat >> "$REALM_CONF" <<EOF

[[endpoints]]
listen = "0.0.0.0:${local_port}"
remote = "${remote_addr}:${remote_port}"
EOF
        log_info "Rule added: 0.0.0.0:${local_port} -> ${remote_addr}:${remote_port}"
        added=true
    done

    # 所有规则录入完成后只重启一次
    if $added && [[ -f "$SERVICE_FILE" ]]; then
        restart_service
    fi
}

show_config() {
    if [[ ! -f "$REALM_CONF" ]]; then
        log_err "Config file not found!"
        return 1
    fi
    log_info "Current Configuration File Content:"
    log_warn "------------------------------------------------"
    cat "$REALM_CONF"
    log_warn "------------------------------------------------"
}

# 按 IP 查询国家 (带缓存与超时)；域名与查询失败分别显示 Domain / Unknown
declare -A COUNTRY_CACHE
lookup_country() {
    local ip=$1
    [[ "$ip" =~ ^[0-9a-fA-F:.]+$ ]] || { LOOKUP_RESULT="Domain"; return; }

    if [[ -z "${COUNTRY_CACHE[$ip]}" ]]; then
        local country
        country=$(wget -qO- -t1 -T3 "http://ip-api.com/json/${ip}?fields=country" 2>/dev/null | jq -r '.country // empty' 2>/dev/null)
        COUNTRY_CACHE[$ip]=${country:-Unknown}
    fi
    LOOKUP_RESULT="${COUNTRY_CACHE[$ip]}"
}

fetch_ip_info() {
    local ip
    ip=$(wget -qO- -t1 -T2 "$1" 2>/dev/null | tr -d '[:space:]')

    if [[ -n "$ip" ]]; then
        lookup_country "$ip"; echo "$ip|$LOOKUP_RESULT"
    else
        echo "Not Assigned|-"
    fi
}

# 输出每条规则: "<listen> <remote>"
parse_rules() {
    awk '
        function flush() { if (l != "" || r != "") print l, r; l = ""; r = "" }
        /^\[\[endpoints\]\]/ { flush(); next }
        /^[[:space:]]*listen[[:space:]]*=/ { v = $0; sub(/^[^=]*=/, "", v); gsub(/[ "]/, "", v); l = v }
        /^[[:space:]]*remote[[:space:]]*=/ { v = $0; sub(/^[^=]*=/, "", v); gsub(/[ "]/, "", v); r = v }
        END { flush() }
    ' "$REALM_CONF"
}

list_rules() {
    log_info "Current Forwarding Rules:"
    if [[ ! -f "$REALM_CONF" ]]; then
        log_err "Config file not found!"
        return 1
    fi

    local i=1 listening remote_val remote_addr country
    while read -r listening remote_val; do
        [[ -z "$remote_val" ]] && continue
        listening="${listening#0.0.0.0:}"
        remote_addr="${remote_val%:*}"
        lookup_country "${remote_addr//[][]/}"; country=$LOOKUP_RESULT
        echo -e "${GREEN}${i}.${PLAIN} ${listening} -> ${remote_val} ${YELLOW}[${country}]${PLAIN}"
        ((i++))
    done < <(parse_rules)

    if [[ $i -eq 1 ]]; then
        echo "(no rules)"
    fi
}

delete_rule() {
    list_rules || return 1

    local total_rules
    total_rules=$(count_rules)
    [[ "$total_rules" -eq 0 ]] && return 0

    echo ""
    local rule_num
    read -r -p "Enter the number of the rule to delete (0 to cancel): " rule_num

    if [[ ! "$rule_num" =~ ^[0-9]+$ ]]; then
        log_err "Invalid input."
        return 1
    fi

    if [[ "$rule_num" -eq 0 ]]; then
        log_info "Cancelled."
        return 0
    fi

    if [[ "$rule_num" -lt 1 || "$rule_num" -gt "$total_rules" ]]; then
        log_err "Rule number out of range."
        return 1
    fi

    # 修改前先备份
    cp -f "$REALM_CONF" "${REALM_CONF}.bak"

    # 只删除选中的 [[endpoints]] 及其子表，遇到其他顶层表（如 [log]）即停止跳过
    local tmp_conf="${TMP_DIR}/config.toml"
    awk -v target="$rule_num" '
        BEGIN { count = 0; inside = 0 }
        /^\[\[endpoints\]\]/ {
            count++
            inside = (count == target)
            if (!inside) print
            next
        }
        /^\[/ && !/^\[\[?endpoints\./ { inside = 0 }
        { if (!inside) print }
    ' "$REALM_CONF" > "$tmp_conf" && cat "$tmp_conf" > "$REALM_CONF"

    log_info "Rule ${rule_num} deleted (backup: ${REALM_CONF}.bak)."
    restart_service
}

# Main Menu
show_menu() {
    clear
    local current_version latest_version status
    current_version=$(get_installed_version)
    if [[ -n "$current_version" ]]; then
        current_version="v${current_version}"
    else
        current_version="${RED}Not Installed${PLAIN}"
    fi

    latest_version="${LATEST_VERSION:-Unknown}"

    if systemctl is-active --quiet realm; then
        status="${GREEN}Running${PLAIN}"
    else
        status="${RED}Stopped${PLAIN}"
    fi

    echo -e ""
    echo -e "${GREEN} ,ggggggggggg,                                                  ${PLAIN}"
    echo -e "${GREEN}dP\"\"\"88\"\"\"\"\"\"Y8,                       ,dPYb,                   ${PLAIN}"
    echo -e "${GREEN}Yb,  88      \`8b                       IP'\`Yb                   ${PLAIN}"
    echo -e "${GREEN} \`\"  88      ,8P                       I8  8I                   ${PLAIN}"
    echo -e "${GREEN}     88aaaad8P\"                        I8  8'                   ${PLAIN}"
    echo -e "${GREEN}     88\"\"\"\"Yb,     ,ggg,     ,gggg,gg  I8 dP   ,ggg,,ggg,,ggg,  ${PLAIN}"
    echo -e "${GREEN}     88     \"8b   i8\" \"8i   dP\"  \"Y8I  I8dP   ,8\" \"8P\" \"8P\" \"8, ${PLAIN}"
    echo -e "${GREEN}     88      \`8i  I8, ,8I  i8'    ,8I  I8P    I8   8I   8I   8I ${PLAIN}"
    echo -e "${GREEN}     88       Yb, \`YbadP' ,d8,   ,d8b,,d8b,_ ,dP   8I   8I   Yb,${PLAIN}"
    echo -e "${GREEN}     88        Y8888P\"Y888P\"Y8888P\"\`Y88P'\"Y888P'   8I   8I   \`Y8${PLAIN}"
    echo -e "                                                                "
    echo -e "${GREEN}Realm Manager Script${PLAIN}"
    echo -e "--------------------------------"
    echo -e "Realm Status: $status"
    echo -e "Version: $current_version (Latest: ${GREEN}$latest_version${PLAIN})"
    echo -e "Rules: ${GREEN}$(count_rules)${PLAIN}"
    echo -e "IPv4: ${GREEN}${LOCAL_IPV4}${PLAIN} [${YELLOW}${LOCAL_IPV4_COUNTRY}${PLAIN}]"
    echo -e "IPv6: ${GREEN}${LOCAL_IPV6}${PLAIN} [${YELLOW}${LOCAL_IPV6_COUNTRY}${PLAIN}]"
    echo -e "--------------------------------"
    echo -e "${GREEN}1.${PLAIN} Install/Update Realm"
    echo -e "${GREEN}2.${PLAIN} Uninstall Realm"
    echo -e "${GREEN}3.${PLAIN} Start/Restart Service"
    echo -e "${GREEN}4.${PLAIN} Stop Service"
    echo -e "${GREEN}5.${PLAIN} Add Forwarding Rule"
    echo -e "${GREEN}6.${PLAIN} Delete Forwarding Rule"
    echo -e "${GREEN}7.${PLAIN} Show Forwarding Rules"
    echo -e "${GREEN}8.${PLAIN} Show Raw Config File"
    echo -e "--------------------------------"
    echo -e "${GREEN}0.${PLAIN} Exit"
    echo -e ""
}

main_menu() {
    local choice
    while true; do
        show_menu
        read -r -p "Please enter your choice [0-8]: " choice

        case "$choice" in
            1) install_or_update_realm ;;
            2) uninstall_realm ;;
            3)
                if systemctl is-active --quiet realm; then
                    restart_service
                else
                    start_service
                fi
                ;;
            4) stop_service ;;
            5) add_rule ;;
            6) delete_rule ;;
            7) list_rules ;;
            8) show_config ;;
            0) exit 0 ;;
            *) log_err "Invalid choice." ;;
        esac

        pause
    done
}

# Entry point
check_root

if [[ $# -gt 0 ]]; then
    case "$1" in
        install) install_or_update_realm ;;
        update) update_realm ;;
        uninstall) uninstall_realm ;;
        start) start_service ;;
        stop) stop_service ;;
        restart) restart_service ;;
        status) show_status ;;
        add_rule) add_rule ;;
        delete_rule) delete_rule ;;
        list_rules) list_rules ;;
        *) echo "Usage: $0 [install|update|uninstall|start|stop|restart|status|add_rule|delete_rule|list_rules]"; exit 1 ;;
    esac
else
    install_deps
    echo "Fetching version and network info..."
    LATEST_VERSION=$(get_latest_version 2>/dev/null)

    # Fetch IP/Location info
    IFS='|' read -r LOCAL_IPV4 LOCAL_IPV4_COUNTRY <<< "$(fetch_ip_info ipv4.icanhazip.com)"
    IFS='|' read -r LOCAL_IPV6 LOCAL_IPV6_COUNTRY <<< "$(fetch_ip_info ipv6.icanhazip.com)"

    main_menu
fi
