#!/bin/bash

# Global Variables
REALM_BIN="/usr/local/bin/realm"
REALM_CONF_DIR="/etc/realm"
REALM_CONF="${REALM_CONF_DIR}/config.toml"
SERVICE_FILE="/etc/systemd/system/realm.service"
REALM_REPO="zhboner/realm"

# Colors & Styling (非终端或设置了 NO_COLOR 时自动关闭颜色)
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[0;33m'
BLUE=$'\033[0;34m'
CYAN=$'\033[0;36m'
GRAY=$'\033[90m'
BOLD=$'\033[1m'
PLAIN=$'\033[0m'
if [ ! -t 1 ] || [ -n "${NO_COLOR+x}" ] || [ "${TERM:-}" = dumb ]; then
    RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; GRAY=""; BOLD=""; PLAIN=""
fi

# 统一的终端排版 (参考 debian_init.sh)
print_status()  { printf '  %s%-6s%s %s\n' "$1" "$2" "$PLAIN" "$3"; }
log_success()   { print_status "$GREEN" '[OK]' "$1"; }
log_info()      { print_status "$CYAN" '[INFO]' "$1"; }
log_warn()      { print_status "$YELLOW" '[WARN]' "$1"; }
log_err()       { print_status "$RED" '[FAIL]' "$1" >&2; }
print_header()  { printf '\n%s%s%s%s\n' "$BLUE" "$BOLD" "$1" "$PLAIN"; }
print_section() { printf '\n  %s%s%s\n' "$BOLD" "$1" "$PLAIN"; }
print_kv()      { printf '  %-18s %s\n' "$1" "$2"; }
print_item()    { printf '  %s%2s)%s %s\n' "$CYAN" "$1" "$PLAIN" "$2"; }

# 从 /dev/tty 读取输入 (兼容 curl | bash 管道执行)，EOF 时返回非零
read_input() {
    local __dest="$1" __prompt="$2" __val
    if [ -r /dev/tty ] && [ -w /dev/tty ]; then
        printf '  %s%s%s ' "$CYAN" "$__prompt" "$PLAIN" > /dev/tty
        IFS= read -r __val < /dev/tty || return 1
    else
        printf '  %s%s%s ' "$CYAN" "$__prompt" "$PLAIN"
        IFS= read -r __val || return 1
    fi
    printf -v "$__dest" '%s' "$__val"
}

pause() {
    local _dummy
    echo ""
    read_input _dummy "Press Enter to continue..." || true
}

# 临时目录: 下载与解压均在其中进行，退出时自动清理
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# Check Root
check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_err "This script must be run as root."
        exit 1
    fi
}

# Check OS (仅安装依赖时需要 apt)
check_os() {
    if [[ -f /etc/os-release ]]; then
        source /etc/os-release
        if [[ "$ID" != "debian" && "$ID" != "ubuntu" && "$ID_LIKE" != *"debian"* ]]; then
            log_err "This script only supports Debian and Ubuntu."
            exit 1
        fi
    else
        log_err "OS detection failed. This script only supports Debian and Ubuntu."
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

# Install Dependencies (systemctl 单独检查，避免作为 apt 包名安装)
install_deps() {
    if ! command -v systemctl >/dev/null 2>&1; then
        log_err "systemd (systemctl) is required."
        return 1
    fi

    local missing=()
    local cmd
    for cmd in wget tar jq; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    command -v ss >/dev/null 2>&1 || missing+=(iproute2)
    [[ -f /etc/ssl/certs/ca-certificates.crt ]] || missing+=(ca-certificates)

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
        log_err "Failed to get latest version from GitHub."
        return 1
    fi
    echo "$version"
}

# 已安装版本 (不含 v 前缀)；未安装则输出空
get_installed_version() {
    [[ -x "$REALM_BIN" ]] || return 0
    "$REALM_BIN" --version 2>/dev/null | awk '{print $2}' | sed 's/^v//'
}

is_realm_installed() {
    [[ -x "$REALM_BIN" && -f "$SERVICE_FILE" ]]
}

# Download and Install Realm Binary (静态 musl 版，兼容不同 glibc 版本)
download_and_install_realm() {
    local version="$1"
    local arch
    arch=$(detect_arch) || { log_err "Unsupported architecture $(uname -m)."; return 1; }

    local archive="${TMP_DIR}/realm.tar.gz"
    local url="https://github.com/${REALM_REPO}/releases/download/${version}/realm-${arch}-unknown-linux-musl.tar.gz"

    log_info "Downloading Realm ${version} (${arch})..."
    if ! wget -q --show-progress -O "$archive" "$url"; then
        log_err "Download failed."
        return 1
    fi

    log_info "Extracting Realm..."
    if ! tar -zxf "$archive" -C "$TMP_DIR" realm; then
        log_err "Failed to extract the archive."
        return 1
    fi

    # install 会先删除再创建目标文件，更新正在运行的二进制也不会报 "Text file busy"
    if ! install -m 755 "${TMP_DIR}/realm" "$REALM_BIN"; then
        log_err "Failed to install binary to ${REALM_BIN}."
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
        log_success "Realm is running."
    else
        log_err "Realm failed to start. Recent logs:"
        journalctl -u realm -n 15 --no-pager 2>/dev/null
        return 1
    fi
}

# Install Realm (按需自动安装，或在已有规则时手动安装)
install_realm() {
    install_deps || return 1

    local version="${LATEST_VERSION:-}"
    if [[ -z "$version" ]]; then
        version=$(get_latest_version) || return 1
    fi
    log_info "Installing Realm ${version}..."

    download_and_install_realm "$version" || return 1
    log_success "Realm binary installed to ${REALM_BIN}"

    init_config
    configure_service
}

# Update Realm
update_realm() {
    local current_version
    current_version=$(get_installed_version)
    if [[ -z "$current_version" ]]; then
        log_err "Realm is not installed."
        return 1
    fi

    install_deps || return 1

    local latest_version
    latest_version=$(get_latest_version) || return 1
    LATEST_VERSION="$latest_version"

    print_kv "Current version" "v${current_version}"
    print_kv "Latest version" "${latest_version}"

    if version_gt "${latest_version#v}" "$current_version"; then
        log_info "New version available. Updating..."
        download_and_install_realm "$latest_version" || return 1
        log_success "Realm updated to ${latest_version}."
        if systemctl is-active --quiet realm; then
            restart_service
        fi
    else
        log_success "Realm is already up to date."
    fi
}

# Install or Update Realm (无规则时不空装，引导直接添加规则)
install_or_update_realm() {
    if is_realm_installed; then
        update_realm
    elif [[ "$(count_rules)" -gt 0 ]]; then
        install_realm
    else
        log_info "No forwarding rules yet; Realm installs automatically when you add a rule."
        local ans
        if read_input ans "Add a forwarding rule now? [Y/n]:" && [[ "${ans:-Y}" =~ ^[Yy]$ ]]; then
            add_rule
        fi
    fi
}

# Uninstall Realm ($1 = "auto" 时跳过询问并直接清理空配置)
uninstall_realm() {
    local mode="${1:-manual}"
    if [[ ! -x "$REALM_BIN" && ! -f "$SERVICE_FILE" ]]; then
        log_warn "Realm is not installed."
        return 0
    fi

    log_info "Uninstalling Realm..."
    systemctl disable --now realm 2>/dev/null
    rm -f "$SERVICE_FILE" "$REALM_BIN"
    systemctl daemon-reload

    if [[ "$mode" == "auto" ]]; then
        rm -rf "$REALM_CONF_DIR"
        log_success "Realm and empty configuration removed."
        return 0
    fi

    local remove_conf
    if read_input remove_conf "Remove configuration files (${REALM_CONF_DIR})? [y/N]:" && [[ "$remove_conf" =~ ^[Yy]$ ]]; then
        rm -rf "$REALM_CONF_DIR"
        log_success "Configuration removed."
    fi

    log_success "Realm uninstalled."
}

# Service Management Wrappers
start_service() {
    if ! is_realm_installed; then
        log_warn "Realm is not installed. Add a forwarding rule to install and start it."
        return 1
    fi
    if [[ "$(count_rules)" -eq 0 ]]; then
        log_warn "No forwarding rules configured. Add a rule first."
        return 1
    fi
    systemctl start realm && verify_service
}

stop_service() {
    if ! is_realm_installed; then
        log_warn "Realm is not installed."
        return 1
    fi
    systemctl stop realm && log_success "Realm stopped."
}

restart_service() {
    if ! is_realm_installed; then
        log_warn "Realm is not installed."
        return 1
    fi
    if [[ "$(count_rules)" -eq 0 ]]; then
        systemctl stop realm 2>/dev/null
        log_warn "No forwarding rules left; service stopped."
        return 0
    fi
    systemctl restart realm && verify_service
}

show_status() {
    if ! is_realm_installed; then
        log_warn "Realm is not installed."
        return 1
    fi
    systemctl status realm --no-pager
}

# --- Rule & Network Helpers ---
is_valid_port() {
    [[ "$1" =~ ^[1-9][0-9]*$ ]] && (( $1 >= 1 && $1 <= 65535 ))
}

is_ipv4() {
    [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
}

is_ipv6() {
    [[ "$1" =~ ^[0-9a-fA-F:]+$ && "$1" == *:* ]]
}

is_ip_addr() {
    is_ipv4 "$1" || is_ipv6 "$1"
}

# IPv6 未禁用时监听 [::] (双栈同时接 IPv4 + IPv6)，否则回退 0.0.0.0
get_listen_bind() {
    local ipv6_disabled
    ipv6_disabled=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo 1)
    if [[ "$ipv6_disabled" == "0" ]]; then
        echo "[::]"
    else
        echo "0.0.0.0"
    fi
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

# 校验并规范化远端地址 (裸 IPv6 自动补全 [...])，结果写入 NORM_REMOTE_ADDR
validate_rule() {
    local local_port=$1 remote_addr=$2 remote_port=$3

    if ! is_valid_port "$local_port"; then
        log_err "Invalid local port: ${local_port}"; return 1
    fi
    if ! is_valid_port "$remote_port"; then
        log_err "Invalid remote port: ${remote_port}"; return 1
    fi

    local stripped="${remote_addr#[}"
    stripped="${stripped%]}"
    if [[ "$stripped" == *:* ]]; then
        if ! is_ipv6 "$stripped"; then
            log_err "Invalid IPv6 remote address: ${remote_addr}"; return 1
        fi
        NORM_REMOTE_ADDR="[${stripped}]"
    elif [[ "$remote_addr" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then
        NORM_REMOTE_ADDR="$remote_addr"
    else
        log_err "Invalid remote address: ${remote_addr}"; return 1
    fi

    if local_port_taken "$local_port"; then
        log_err "Local port ${local_port} is already in use."; return 1
    fi
}

# Configuration Management
add_rule() {
    print_header "Add Forwarding Rules"
    init_config

    log_info "Format: LocalPort:RemoteIP:RemotePort (e.g. 5000:1.2.3.4:443)"
    log_info "Or enter only a local port to input the rest step by step. Empty line to finish."
    echo ""

    local listen_bind added=false input local_port remote_addr remote_port
    listen_bind=$(get_listen_bind)

    while true; do
        read_input input "Rule or Local Port:" || break
        [[ -z "$input" ]] && break

        if [[ "$input" =~ ^([0-9]+):(.+):([0-9]+)$ ]]; then
            local_port="${BASH_REMATCH[1]}"
            remote_addr="${BASH_REMATCH[2]}"
            remote_port="${BASH_REMATCH[3]}"
        elif [[ "$input" =~ ^[0-9]+$ ]]; then
            local_port="$input"
            read_input remote_addr "Remote IP/Domain (e.g. 1.2.3.4 or example.com):" || break
            read_input remote_port "Remote Port (e.g. 443):" || break
        else
            log_err "Invalid input."
            continue
        fi

        validate_rule "$local_port" "$remote_addr" "$remote_port" || continue

        cat >> "$REALM_CONF" <<EOF

[[endpoints]]
listen = "${listen_bind}:${local_port}"
remote = "${NORM_REMOTE_ADDR}:${remote_port}"
EOF
        log_success "Rule added: ${listen_bind}:${local_port} -> ${NORM_REMOTE_ADDR}:${remote_port}"
        added=true
    done

    if ! $added; then
        # 如果原本没有规则且本次未成功添加，顺手清理刚生成的空配置
        if ! is_realm_installed && [[ "$(count_rules)" -eq 0 ]]; then
            rm -rf "$REALM_CONF_DIR"
        fi
        return 0
    fi

    # 智能按需安装: 只要有规则且尚未安装，自动安装并启动；已安装则重启生效
    if ! is_realm_installed; then
        echo ""
        log_info "Realm is not installed yet. Installing automatically..."
        install_realm
    else
        restart_service
    fi
}

show_config() {
    print_header "Raw Configuration (${REALM_CONF})"
    if [[ ! -f "$REALM_CONF" ]]; then
        log_warn "Config file not found."
        return 1
    fi
    echo ""
    sed 's/^/  /' "$REALM_CONF"
}

# 按 IP 查询国家 (带缓存与超时)；域名与查询失败分别显示 Domain / Unknown
declare -A COUNTRY_CACHE
lookup_country() {
    local ip=$1
    if ! is_ip_addr "$ip"; then
        LOOKUP_RESULT="Domain"
        return
    fi

    if [[ -z "${COUNTRY_CACHE[$ip]}" ]]; then
        local country
        country=$(wget -qO- -t1 -T3 "http://ip-api.com/json/${ip}?fields=country" 2>/dev/null | jq -r '.country // empty' 2>/dev/null)
        COUNTRY_CACHE[$ip]=${country:-Unknown}
    fi
    LOOKUP_RESULT="${COUNTRY_CACHE[$ip]}"
}

# 多源回退获取本机公网 IPv4 / IPv6 并校验格式
fetch_ip_info() {
    local family=$1 ip="" url
    local urls=()
    if [[ "$family" == "4" ]]; then
        urls=("https://ip.sb" "https://api.ipify.org" "https://ipv4.icanhazip.com")
    else
        urls=("https://ip.sb" "https://ipv6.icanhazip.com" "https://ifconfig.co/ip")
    fi

    for url in "${urls[@]}"; do
        ip=$(wget -qO- -t1 -T2 "-${family}" "$url" 2>/dev/null | tr -d '[:space:]')
        if [[ "$family" == "4" ]] && is_ipv4 "$ip"; then
            lookup_country "$ip"; echo "${ip}|${LOOKUP_RESULT}"; return 0
        elif [[ "$family" == "6" ]] && is_ipv6 "$ip"; then
            lookup_country "$ip"; echo "${ip}|${LOOKUP_RESULT}"; return 0
        fi
    done
    echo "Not assigned|-"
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
    print_header "Forwarding Rules"
    if [[ ! -f "$REALM_CONF" ]]; then
        log_info "No rules configured."
        return 0
    fi

    local i=1 listening remote_val remote_addr country
    while read -r listening remote_val; do
        [[ -z "$remote_val" ]] && continue
        listening="${listening#0.0.0.0:}"
        listening="${listening#\[::\]:}"
        remote_addr="${remote_val%:*}"
        lookup_country "${remote_addr//[][]/}"; country=$LOOKUP_RESULT
        printf '  %s%2d)%s %-8s -> %-28s %s[%s]%s\n' "$CYAN" "$i" "$PLAIN" "$listening" "$remote_val" "$YELLOW" "$country" "$PLAIN"
        ((i++))
    done < <(parse_rules)

    if [[ $i -eq 1 ]]; then
        log_info "No rules configured."
    fi
}

delete_rule() {
    list_rules

    local total_rules
    total_rules=$(count_rules)
    [[ "$total_rules" -eq 0 ]] && return 0

    echo ""
    local rule_num
    read_input rule_num "Rule number to delete (0 to cancel):" || return 0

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

    log_success "Rule ${rule_num} deleted (backup: ${REALM_CONF}.bak)."

    if [[ "$(count_rules)" -eq 0 ]]; then
        if is_realm_installed; then
            systemctl stop realm 2>/dev/null
            log_warn "No forwarding rules left."
            local ans
            if read_input ans "Uninstall Realm now? [Y/n]:" && [[ "${ans:-Y}" =~ ^[Yy]$ ]]; then
                uninstall_realm auto
            else
                log_info "Realm stopped and kept installed."
            fi
        fi
    elif is_realm_installed; then
        restart_service
    fi
}

# Main Menu
show_menu() {
    clear
    local current_version latest_version status version_line rules_count
    current_version=$(get_installed_version)
    latest_version="${LATEST_VERSION:-Unknown}"
    rules_count=$(count_rules)

    if is_realm_installed; then
        if systemctl is-active --quiet realm; then
            status="${GREEN}Running${PLAIN}"
        else
            status="${RED}Stopped${PLAIN}"
        fi
        if [[ -n "$current_version" && "$latest_version" != "Unknown" ]] && version_gt "${latest_version#v}" "$current_version"; then
            version_line="${GREEN}v${current_version}${PLAIN} -> ${YELLOW}${latest_version} update available${PLAIN}"
        else
            version_line="${GREEN}v${current_version:-unknown}${PLAIN} (latest: ${latest_version})"
        fi
    else
        status="${GRAY}Not installed${PLAIN}"
        version_line="${GRAY}Not installed${PLAIN} (latest: ${GREEN}${latest_version}${PLAIN})"
    fi

    print_header "Realm Manager"
    print_kv "Status" "$status"
    print_kv "Version" "$version_line"
    print_kv "Rules" "${GREEN}${rules_count}${PLAIN}"
    if [[ "$LOCAL_IPV4_COUNTRY" != "-" ]]; then
        print_kv "IPv4" "${GREEN}${LOCAL_IPV4}${PLAIN} [${YELLOW}${LOCAL_IPV4_COUNTRY}${PLAIN}]"
    else
        print_kv "IPv4" "${GRAY}${LOCAL_IPV4}${PLAIN}"
    fi
    if [[ "$LOCAL_IPV6_COUNTRY" != "-" ]]; then
        print_kv "IPv6" "${GREEN}${LOCAL_IPV6}${PLAIN} [${YELLOW}${LOCAL_IPV6_COUNTRY}${PLAIN}]"
    else
        print_kv "IPv6" "${GRAY}${LOCAL_IPV6}${PLAIN}"
    fi

    print_section "Rules"
    print_item "1" "Add Forwarding Rule (auto-installs Realm if needed)"
    print_item "2" "Delete Forwarding Rule"
    print_item "3" "Show Forwarding Rules"
    print_item "4" "Show Raw Config File"

    print_section "Service"
    print_item "5" "Start / Restart Service"
    print_item "6" "Stop Service"
    if is_realm_installed; then
        print_item "7" "Update Realm"
        print_item "8" "Uninstall Realm"
    else
        print_item "7" "Install Realm"
    fi
    print_item "0" "Exit"
    echo ""
}

main_menu() {
    local choice
    while true; do
        show_menu
        read_input choice "Select [0-8]:" || exit 0
        echo ""

        case "$choice" in
            1) add_rule ;;
            2) delete_rule ;;
            3) list_rules ;;
            4) show_config ;;
            5)
                if is_realm_installed && systemctl is-active --quiet realm; then
                    restart_service
                else
                    start_service
                fi
                ;;
            6) stop_service ;;
            7) install_or_update_realm ;;
            8)
                if is_realm_installed; then
                    uninstall_realm
                else
                    log_err "Invalid choice."
                fi
                ;;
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
        install)     install_or_update_realm ;;
        update)      update_realm ;;
        uninstall)   uninstall_realm ;;
        start)       start_service ;;
        stop)        stop_service ;;
        restart)     restart_service ;;
        status)      show_status ;;
        add_rule)    install_deps && add_rule ;;
        delete_rule) install_deps && delete_rule ;;
        list_rules)  install_deps && list_rules ;;
        *) echo "Usage: $0 [install|update|uninstall|start|stop|restart|status|add_rule|delete_rule|list_rules]"; exit 1 ;;
    esac
else
    install_deps || exit 1
    log_info "Fetching version and network info..."
    LATEST_VERSION=$(get_latest_version 2>/dev/null)

    IFS='|' read -r LOCAL_IPV4 LOCAL_IPV4_COUNTRY <<< "$(fetch_ip_info 4)"
    IFS='|' read -r LOCAL_IPV6 LOCAL_IPV6_COUNTRY <<< "$(fetch_ip_info 6)"

    main_menu
fi
