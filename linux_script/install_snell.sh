#!/bin/bash
# 不使用 set -e，以便在交互式菜单中优雅处理错误
if [ "$EUID" -ne 0 ]; then
    echo "Please run this script with root privileges (sudo ./install_snell.sh)" >&2
    exit 1
fi

# --- 检查系统是否为 Debian 或 Ubuntu ---
check_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        if [[ "$ID" != "debian" && "$ID" != "ubuntu" ]]; then
            log_error "This script only supports Debian and Ubuntu."
            exit 1
        fi
    else
        log_error "Cannot detect OS. This script only supports Debian and Ubuntu."
        exit 1
    fi
}

# --- 工具函数：转义 sed 替换字符串 (替换部分: 反斜杠、竖线(分隔符)、&) ---
escape_sed_replacement() {
    printf '%s' "$1" | sed -e 's/[\\|&]/\\&/g'
}

# --- 工具函数：转义 sed 匹配模式 (BRE 特殊字符与分隔符 |) ---
escape_sed_pattern() {
    printf '%s' "$1" | sed -e 's/[][\.*^$|/]/\\&/g'
}

# --- Colors & Styling (非终端或设置了 NO_COLOR 时自动关闭颜色) ---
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

# --- 统一的终端排版 (参考 debian_init.sh): 状态标签 / 标题 / 键值 / 菜单项 ---
print_status() { printf '  %s%-6s%s %s\n' "$1" "$2" "$PLAIN" "$3"; }
log_success() { print_status "$GREEN" '[OK]' "$1"; }
log_error()   { print_status "$RED" '[FAIL]' "$1" >&2; }
log_info()    { print_status "$CYAN" '[INFO]' "$1"; }
log_warn()    { print_status "$YELLOW" '[WARN]' "$1"; }
log_action()  { printf '  %s%s%s\n' "$BOLD" "$1" "$PLAIN"; }
print_header()  { printf '\n%s%s%s%s\n' "$BLUE" "$BOLD" "$1" "$PLAIN"; }
print_section() { printf '\n  %s%s%s\n' "$BOLD" "$1" "$PLAIN"; }
print_kv()      { printf '  %-18s %s\n' "$1" "$2"; }
print_item()    { printf '  %s%3s)%s %s\n' "$CYAN" "$1" "$PLAIN" "$2"; }
# 日志函数定义完成后再检查系统
check_os

pause() {
    echo ""
    read -r -p "  Press Enter to continue..."
}

generate_password() {
    tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24
}

# --- 创建临时目录并在脚本退出时清理 ---
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# --- 获取服务器公网 IP (优先 IPv4，失败后回退 IPv6，并校验返回内容) ---
get_server_ip() {
    local tmp_ip flag api
    for flag in -4 -6; do
        for api in "ip.sb" "api.ipify.org" "ifconfig.me" "ipinfo.io/ip"; do
            tmp_ip=$(curl -fsSL --max-time 5 "$flag" "$api" 2>/dev/null | tr -d '[:space:]' || true)
            if [[ "$tmp_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$tmp_ip" =~ ^[0-9a-fA-F:]+$ && "$tmp_ip" == *:* ]]; then
                echo "$tmp_ip"
                return 0
            fi
        done
    done
    return 1
}

# --- 读取 Snell 当前监听端口 (兼容 [::]:port 与 127.0.0.1:port) ---
get_snell_port() {
    grep -oP '^listen\s*=\s*.*:\K[0-9]+' /etc/snell/snell-server.conf 2>/dev/null | head -n 1
}

# --- 修改 Snell 监听地址 (保持端口不变) ---
set_snell_bind() {
    local bind=$1
    local port
    port=$(get_snell_port)
    [ -z "$port" ] && return 1
    sed -i -E "s|^listen\s*=.*|listen = ${bind}:${port}|" /etc/snell/snell-server.conf
}

# --- 校验端口范围 ---
is_valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

# --- 获取已使用的端口列表 (配置文件中的端口 + 系统实际监听的端口) ---
get_used_ports() {
    local ports=()
    local p

    # Snell 端口
    if [ -f /etc/snell/snell-server.conf ]; then
        p=$(get_snell_port)
        [ -n "$p" ] && ports+=("$p")
    fi

    # SS 端口
    if [ -f /etc/shadowsocks-rust/config.json ]; then
        p=$(grep -oP '"server_port"\s*:\s*\K[0-9]+' /etc/shadowsocks-rust/config.json 2>/dev/null)
        [ -n "$p" ] && ports+=("$p")
    fi

    # Shadow-TLS 端口 (Snell / SS)
    local svc
    for svc in snell ss; do
        if [ -f "/etc/systemd/system/shadow-tls-${svc}.service" ]; then
            p=$(grep -oP '\-\-listen 0\.0\.0\.0:\K[0-9]+' "/etc/systemd/system/shadow-tls-${svc}.service" 2>/dev/null)
            [ -n "$p" ] && ports+=("$p")
        fi
    done

    # 系统实际监听的端口 (TCP/UDP)
    if command -v ss &> /dev/null; then
        while read -r p; do
            [ -n "$p" ] && ports+=("$p")
        done < <(ss -ltnuH 2>/dev/null | awk '{n=split($5,a,":"); print a[n]}' | sort -u)
    fi

    echo "${ports[*]}"
}

# --- 检查端口是否与已使用端口冲突 ---
is_port_used() {
    local port=$1
    local used_port

    for used_port in $(get_used_ports); do
        if [ "$port" = "$used_port" ]; then
            return 0
        fi
    done
    return 1
}

# --- 生成不冲突的随机端口 (额外排除的端口作为参数传入) ---
generate_safe_port() {
    local attempts=0
    local max_attempts=100
    local port extra skip

    while [ $attempts -lt $max_attempts ]; do
        port=$((20000 + RANDOM % 45536))
        skip=false
        for extra in "$@"; do
            [ "$port" = "$extra" ] && skip=true
        done
        if ! $skip && ! is_port_used "$port"; then
            echo "$port"
            return 0
        fi
        ((attempts++))
    done

    # 如果找不到，返回随机端口让用户自己决定
    echo "$((20000 + RANDOM % 45536))"
}

# --- 交互式输入端口 (校验范围与冲突) ---
# 用法: prompt_port "提示文字" "默认端口" [额外排除的端口]
prompt_port() {
    local label=$1
    local default_port=$2
    local exclude=$3
    local input

    while true; do
        read -r -p "  ${label} [default: ${default_port}]: " input
        input=${input:-$default_port}
        if ! is_valid_port "$input"; then
            echo "Invalid port number (1-65535)." >&2
            continue
        fi
        if [ -n "$exclude" ] && [ "$input" = "$exclude" ]; then
            echo "Port ${input} conflicts with another service of this installation." >&2
            continue
        fi
        if is_port_used "$input"; then
            echo "Port ${input} is already in use. Please choose another one." >&2
            continue
        fi
        echo "$input"
        return 0
    done
}

# --- 校验服务是否启动成功 ---
verify_service() {
    local service=$1
    sleep 1
    if systemctl is-active --quiet "$service"; then
        log_success "${service} is running."
        return 0
    fi
    log_error "${service} failed to start. Recent logs:"
    journalctl -u "$service" -n 15 --no-pager 2>/dev/null
    return 1
}


# --- 卸载 Snell 函数 ---
uninstall_snell() {
    print_header "Uninstalling Snell server..."
    
    # 如果 Shadow-TLS 已安装，先卸载它
    if is_shadowtls_installed; then
        echo ""
        read -r -p "  Shadow-TLS is installed. Uninstall it as well? [Y/n] (default: Y): " uninstall_stls
        uninstall_stls=${uninstall_stls:-Y}
        
        if [[ "$uninstall_stls" =~ ^[Yy]$ ]]; then
            uninstall_shadowtls
        else
            log_warn "Shadow-TLS service is kept, but its backend (Snell) is being removed."
        fi
    fi
    
    # 停止并禁用服务
    if systemctl is-active --quiet snell.service; then
        echo "Stopping Snell service..."
        systemctl stop snell.service
    fi
    
    if systemctl is-enabled --quiet snell.service 2>/dev/null; then
        echo "Disabling Snell service..."
        systemctl disable snell.service
    fi
    
    echo "Removing Snell files..."
    rm -f /usr/local/bin/snell-server
    rm -f /etc/systemd/system/snell.service
    rm -rf /etc/snell
    
    systemctl daemon-reload
    
    log_success "Snell server has been completely removed."
}

# --- 获取当前安装的版本 ---
get_installed_version() {
    if [ -f /usr/local/bin/snell-server ]; then
        local version=$(/usr/local/bin/snell-server --version 2>&1 | grep -oP 'snell-server v\K[0-9]+\.[0-9]+\.[0-9]+' || echo "unknown")
        echo "$version"
    else
        echo ""
    fi
}

# --- 获取最新版本号 ---
get_latest_version() {
    local version=$(curl -fsSL --max-time 15 https://kb.nssurge.com/surge-knowledge-base/release-notes/snell 2>/dev/null | \
        grep -oP 'snell-server-v\K[0-9]+\.[0-9]+\.[0-9]+(?=-linux-amd64\.zip)' | \
        sort -V -r | \
        head -n 1)
    
    if [ -z "$version" ]; then
        echo "5.0.1"
    else
        echo "$version"
    fi
}

# --- 比较版本号 ---
version_gt() {
    test "$(printf '%s\n' "$@" | sort -V | head -n 1)" != "$1"
}

# --- 1. 安装依赖 ---
install_dependencies() {
    log_info "Checking and installing dependencies..."
    
    local packages_to_install=()
    
    for pkg in wget unzip curl openssl; do
        if ! command -v "$pkg" &> /dev/null; then
            packages_to_install+=("$pkg")
        fi
    done

    # ss 命令由 iproute2 提供 (用于检测系统实际监听端口)
    if ! command -v ss &> /dev/null; then
        packages_to_install+=(iproute2)
    fi

    # CA 证书 (HTTPS 下载依赖)
    if [ ! -f /etc/ssl/certs/ca-certificates.crt ]; then
        packages_to_install+=(ca-certificates)
    fi

    # xz-utils is the package name, but the command is 'xz'
    if ! command -v xz &> /dev/null; then
        packages_to_install+=(xz-utils)
    fi
    
    if [ ${#packages_to_install[@]} -gt 0 ]; then
        log_info "Installing: ${packages_to_install[*]}"
        apt-get update
        apt-get install -y "${packages_to_install[@]}"
    else
        log_success "All dependencies are already installed."
    fi
}

# --- 2. 检测 CPU 架构 ---
detect_architecture() {
    local arch=$(uname -m)
    case "$arch" in
        x86_64)
            echo "amd64"
            ;;
        aarch64|arm64)
            echo "aarch64"
            ;;
        *)
            echo "unsupported"
            ;;
    esac
}

# --- 3. 下载并安装 Snell 服务器 ---
download_and_install_snell() {
    local version=$1
    local arch=$2
    
    log_info "Downloading Snell server v${version} for ${arch}..."
    
    local download_url="https://dl.nssurge.com/snell/snell-server-v${version}-linux-${arch}.zip"
    local zip_file="${TMP_DIR}/snell-server.zip"
    
    if ! wget -q --show-progress "${download_url}" -O "$zip_file"; then
        log_error "Download failed. Please check your network connection or the URL."
        return 1
    fi
    
    # 先解压到临时目录，确认成功后再停服务并替换二进制
    if ! unzip -o "$zip_file" -d "${TMP_DIR}/snell" > /dev/null; then
        log_error "Failed to extract snell-server.zip"
        return 1
    fi

    if [ ! -f "${TMP_DIR}/snell/snell-server" ]; then
        log_error "snell-server binary not found in the archive."
        return 1
    fi
    
    if systemctl is-active --quiet snell.service 2>/dev/null; then
        echo "Stopping Snell service..."
        systemctl stop snell.service
    fi

    install -m 755 "${TMP_DIR}/snell/snell-server" /usr/local/bin/snell-server
    rm -rf "$zip_file" "${TMP_DIR}/snell"

    echo "Snell server v${version} (${arch}) installed successfully."
    return 0
}

# --- 4. 交互式配置 ---
configure_snell() {
    print_header "Please configure your Snell server:"
    
    # 显示已使用的端口
    local used_ports=$(get_used_ports)
    if [ -n "$used_ports" ]; then
        log_warn "Ports in use: ${used_ports}"
        echo ""
    fi
    
    # 生成不冲突的随机端口
    default_port=$(generate_safe_port)
    port=$(prompt_port "Enter the listening port" "$default_port")
    
    default_psk=$(generate_password)
    
    read -r -p "  Enter the password (psk) [default: ${default_psk}]: " psk
    psk=${psk:-${default_psk}}
    
    # DNS 选择（先于混淆选择）
    echo ""
    local dns_result=$(select_dns false 1)
    dns_servers=$(echo "$dns_result" | cut -d'|' -f1)
    dns_label=$(echo "$dns_result" | cut -d'|' -f2)
    
    # 混淆方式选择
    echo ""
    printf '\n  %s%s%s\n' "$BOLD" "Select obfuscation method:" "$PLAIN"
    print_item "1" "No obfuscation"
    print_item "2" "obfs http"
    print_item "3" "Shadow-TLS v3"
    
    while true; do
        read -r -p "  Enter your choice [1]: " obfs_choice
        obfs_choice=${obfs_choice:-1}
        case "$obfs_choice" in
            1)
                obfs_mode="none"
                break
                ;;
            2)
                obfs_mode="http"
                echo ""
                echo "obfs enabled. obfs mode is set to 'http'."
                host=$(select_obfs_host)
                break
                ;;
            3)
                obfs_mode="shadowtls"
                echo ""
                echo "Shadow-TLS v3 selected."
                
                # 生成 Shadow-TLS 端口（不与其他端口冲突）
                default_stls_port=$(generate_safe_port "$port")
                stls_port=$(prompt_port "Enter Shadow-TLS listening port" "$default_stls_port" "$port")
                
                # 生成 Shadow-TLS 密码
                default_stls_password=$(generate_password)
                read -r -p "  Enter Shadow-TLS password [default: ${default_stls_password}]: " stls_password
                stls_password=${stls_password:-${default_stls_password}}
                
                # 选择 TLS host
                echo ""
                stls_host=$(select_shadowtls_host)
                break
                ;;
            *)
                echo "Invalid choice. Please enter 1, 2, or 3."
                ;;
    esac
    done
    
    mkdir -p /etc/snell
    
    # Shadow-TLS 模式下 Snell 直接只监听本地，避免短暂暴露到公网
    local snell_bind="[::]"
    if [[ "$obfs_mode" == "shadowtls" ]]; then
        snell_bind="127.0.0.1"
    fi
    
    if [[ "$obfs_mode" == "http" ]]; then
        cat >/etc/snell/snell-server.conf <<EOF
[snell-server]
listen = ${snell_bind}:${port}
psk = ${psk}
ipv6 = true
dns = ${dns_servers}
obfs = http
host = ${host}
EOF
        echo "Configuration file with obfs created."
    else
        cat >/etc/snell/snell-server.conf <<EOF
[snell-server]
listen = ${snell_bind}:${port}
psk = ${psk}
ipv6 = true
dns = ${dns_servers}
EOF
        if [[ "$obfs_mode" == "shadowtls" ]]; then
            echo "Configuration file created for Shadow-TLS mode."
        else
            echo "Configuration file created (no obfuscation)."
        fi
    fi
    
    echo ""
    echo "Configuration Summary:"
    echo "Port: ${port}"
    echo "PSK: ${psk}"
    echo "DNS: ${dns_servers} (${dns_label})"
    if [[ "$obfs_mode" == "http" ]]; then
        echo "Obfs: http"
        echo "Host: ${host}"
    elif [[ "$obfs_mode" == "shadowtls" ]]; then
        echo "Obfuscation: Shadow-TLS v3"
        echo "Shadow-TLS Port: ${stls_port}"
        echo "Shadow-TLS Password: ${stls_password}"
        echo "Shadow-TLS TLS Host: ${stls_host}"
    else
        echo "Obfuscation: None"
    fi
}

# --- 5. 创建 systemd 服务 ---
create_systemd_service() {
    log_action "Creating systemd service for Snell..."
    cat >/etc/systemd/system/snell.service <<EOF
[Unit]
Description=Snell Proxy Service
Documentation=https://kb.nssurge.com/surge-knowledge-base/release-notes/snell
After=network.target

[Service]
Type=simple
User=nobody
Group=nogroup
LimitNOFILE=32768
ExecStart=/usr/local/bin/snell-server -c /etc/snell/snell-server.conf
AmbientCapabilities=CAP_NET_BIND_SERVICE
Restart=on-failure
RestartSec=5s
StandardOutput=journal
StandardError=journal
SyslogIdentifier=snell-server

[Install]
WantedBy=multi-user.target
EOF

    log_info "Enabling and starting Snell service..."
    systemctl daemon-reload
    systemctl enable --now snell.service
    
    echo "Verifying service status..."
    verify_service snell.service
    systemctl status snell.service --no-pager
}

# --- 6. 选择 Obfs Host ---
select_obfs_host() {
    local selected_host=""
    
    printf '\n  %s%s%s\n' "$BOLD" "Select an obfs host:" "$PLAIN" >&2
    print_item "1" "Bilibili" >&2
    echo -e "       ${GRAY}d1--ov-gotcha07.bilivideo.com${PLAIN}" >&2
    print_item "2" "Contentstack" >&2
    echo -e "       ${GRAY}images.contentstack.io${PLAIN}" >&2
    print_item "3" "NCBI CDN" >&2
    echo -e "       ${GRAY}cdn.ncbi.nlm.nih.gov${PLAIN}" >&2
    print_item "4" "ScienceDirect CDN (US East)" >&2
    echo -e "       ${GRAY}sdfestaticassets-us-east-1.sciencedirectassets.com${PLAIN}" >&2
    print_item "5" "ScienceDirect CDN (EU West)" >&2
    echo -e "       ${GRAY}sdfestaticassets-eu-west-1.sciencedirectassets.com${PLAIN}" >&2
    print_item "6" "Xiaohongshu CDN" >&2
    echo -e "       ${GRAY}sns-video-qc.xhscdn.com${PLAIN}" >&2
    print_item "7" "Douyin/TikTok CDN" >&2
    echo -e "       ${GRAY}sf1-cdn-tos.huoshanstatic.com${PLAIN}" >&2
    print_item "8" "Microsoft CDN" >&2
    echo -e "       ${GRAY}software-static.download.prss.microsoft.com${PLAIN}" >&2
    print_item "9" "UCSC Genome Browser (Asia)" >&2
    echo -e "       ${GRAY}genome-asia.ucsc.edu${PLAIN}" >&2
    print_item "10" "UCSC Genome Browser (US)" >&2
    echo -e "       ${GRAY}genome.ucsc.edu${PLAIN}" >&2
    print_item "11" "Custom host" >&2
    
    while true; do
        read -r -p "  Enter the host option number [1]: " host_choice
        host_choice=${host_choice:-1}
        case "$host_choice" in
            1)
                selected_host="d1--ov-gotcha07.bilivideo.com"
                break
                ;;
            2)
                selected_host="images.contentstack.io"
                break
                ;;
            3)
                selected_host="cdn.ncbi.nlm.nih.gov"
                break
                ;;
            4)
                selected_host="sdfestaticassets-us-east-1.sciencedirectassets.com"
                break
                ;;
            5)
                selected_host="sdfestaticassets-eu-west-1.sciencedirectassets.com"
                break
                ;;
            6)
                selected_host="sns-video-qc.xhscdn.com"
                break
                ;;
            7)
                selected_host="sf1-cdn-tos.huoshanstatic.com"
                break
                ;;
            8)
                selected_host="software-static.download.prss.microsoft.com"
                break
                ;;
            9)
                selected_host="genome-asia.ucsc.edu"
                break
                ;;
            10)
                selected_host="genome.ucsc.edu"
                break
                ;;
            11)
                read -r -p "  Enter custom host: " custom_host
                if [[ -z "$custom_host" ]]; then
                    echo "Custom host cannot be empty. Please try again." >&2
                    continue
                fi
                selected_host="$custom_host"
                break
                ;;
            *)
                echo "Invalid choice. Please enter a number between 1 and 11." >&2
                ;;
        esac
    done
    
    echo "$selected_host"
}

# --- 选择 Shadow-TLS Host ---
select_shadowtls_host() {
    local default_host="gateway.icloud.com"
    
    echo "Shadow-TLS TLS Host:" >&2
    read -r -p "  Enter TLS host [default: ${default_host}]: " input_host
    
    if [[ -z "$input_host" ]]; then
        echo "$default_host"
    else
        echo "$input_host"
    fi
}

# --- 7. 选择 DNS ---
select_dns() {
    local allow_cancel=${1:-false}
    local default_choice=${2:-1}
    local selected_dns=""
    local selected_label=""
    local provider_name=""
    local ipv4_servers=""
    local ipv6_servers=""
    
    printf '\n  %s%s%s\n' "$BOLD" "Select a DNS provider:" "$PLAIN" >&2
    print_item "1" "Google" >&2
    print_item "2" "Cloudflare" >&2
    print_item "3" "Cloudflare Malware Protection" >&2
    print_item "4" "Cloudflare Family" >&2
    print_item "5" "Quad9" >&2
    print_item "6" "Quad9 Secured" >&2
    print_item "7" "Custom DNS" >&2
    if [[ "$allow_cancel" == "true" ]]; then
        print_item "0" "Cancel" >&2
    fi
    
    while true; do
        read -r -p "  Enter the DNS provider number [${default_choice}]: " dns_choice
        dns_choice=${dns_choice:-$default_choice}
        case "$dns_choice" in
            1)
                provider_name="Google"
                ipv4_servers="8.8.8.8,8.8.4.4"
                ipv6_servers="2001:4860:4860::8888,2001:4860:4860::8844"
                break
                ;;
            2)
                provider_name="Cloudflare"
                ipv4_servers="1.1.1.1,1.0.0.1"
                ipv6_servers="2606:4700:4700::1111,2606:4700:4700::1001"
                break
                ;;
            3)
                provider_name="Cloudflare Malware Protection"
                ipv4_servers="1.1.1.2,1.0.0.2"
                ipv6_servers="2606:4700:4700::1112,2606:4700:4700::1002"
                break
                ;;
            4)
                provider_name="Cloudflare Family"
                ipv4_servers="1.1.1.3,1.0.0.3"
                ipv6_servers="2606:4700:4700::1113,2606:4700:4700::1003"
                break
                ;;
            5)
                provider_name="Quad9"
                ipv4_servers="9.9.9.9,149.112.112.112"
                ipv6_servers="2620:fe::fe,2620:fe::9"
                break
                ;;
            6)
                provider_name="Quad9 Secured"
                ipv4_servers="9.9.9.11,149.112.112.11"
                ipv6_servers="2620:fe::11,2620:fe::fe:11"
                break
                ;;
            7)
                read -r -p "  Enter custom DNS addresses (comma separated): " custom_dns
                if [[ -z "$custom_dns" ]]; then
                    echo "Custom DNS cannot be empty. Please try again." >&2
                    continue
                fi
                selected_label="Custom DNS"
                selected_dns="$custom_dns"
                echo "${selected_dns}|${selected_label}"
                return 0
                ;;
            0)
                if [[ "$allow_cancel" == "true" ]]; then
                    echo "CANCELLED" >&2
                    return 1
                else
                    echo "Invalid choice. Please enter a number between 1 and 7." >&2
                fi
                ;;
            *)
                if [[ "$allow_cancel" == "true" ]]; then
                    echo "Invalid choice. Please enter a number between 0 and 7." >&2
                else
                    echo "Invalid choice. Please enter a number between 1 and 7." >&2
                fi
                ;;
        esac
    done
    
    echo "" >&2
    read -r -p "  Include IPv6 DNS servers? [Y/n] (default: Y): " include_ipv6
    include_ipv6=${include_ipv6:-Y}
    
    if [[ "$include_ipv6" =~ ^[Yy]$ ]]; then
        selected_dns="${ipv4_servers},${ipv6_servers}"
        selected_label="${provider_name} (IPv4 + IPv6)"
    else
        selected_dns="${ipv4_servers}"
        selected_label="${provider_name} (IPv4 only)"
    fi
    
    echo "${selected_dns}|${selected_label}"
}

# --- 统一 Shadow-TLS 逻辑 ---

get_stls_service_name() {
    echo "shadow-tls-${1}.service"
}

is_stls_installed() {
    local app=$1
    if [ -f "/usr/local/bin/shadow-tls" ] && [ -f "/etc/systemd/system/$(get_stls_service_name $app)" ]; then
        return 0
    fi
    return 1
}

# Return: listen_port|password|server_port|tls_host
get_stls_config() {
    local app=$1
    local service_file="/etc/systemd/system/$(get_stls_service_name $app)"
    if [ ! -f "$service_file" ]; then
        return 1
    fi
    local exec_line=$(grep "^ExecStart=" "$service_file")
    local listen_port=$(echo "$exec_line" | grep -oP '\-\-listen 0\.0\.0\.0:\K[0-9]+')
    local password=$(echo "$exec_line" | grep -oP '\-\-password \K[^ ]+')
    local server_port=$(echo "$exec_line" | grep -oP '\-\-server 127\.0\.0\.1:\K[0-9]+')
    local tls_host=$(echo "$exec_line" | grep -oP '\-\-tls \K[^:]+')
    echo "${listen_port}|${password}|${server_port}|${tls_host}"
}

download_and_install_shadowtls() {
    log_info "Downloading Shadow-TLS..."
    local arch=$(uname -m)
    local download_url=""
    case "$arch" in
        x86_64) download_url="https://github.com/ihciah/shadow-tls/releases/latest/download/shadow-tls-x86_64-unknown-linux-musl" ;;
        aarch64|arm64) download_url="https://github.com/ihciah/shadow-tls/releases/latest/download/shadow-tls-aarch64-unknown-linux-musl" ;;
        *) log_error "Unsupported architecture ${arch}"; return 1 ;;
    esac
    
    local tmp_bin="${TMP_DIR}/shadow-tls"
    if ! wget -q --show-progress -O "$tmp_bin" "${download_url}"; then
        log_error "Download failed."
        return 1
    fi
    
    install -m 755 "$tmp_bin" /usr/local/bin/shadow-tls
    rm -f "$tmp_bin"
    mkdir -p /etc/shadow-tls
    log_success "Shadow-TLS installed successfully."
    return 0
}

create_stls_service() {
    local app=$1
    local listen_port=$2
    local password=$3
    local server_port=$4
    local tls_host=$5
    local service_name=$(get_stls_service_name $app)
    local desc_name="Snell" && [ "$app" == "ss" ] && desc_name="ShadowSocks"

    log_info "Creating systemd service for Shadow-TLS ($desc_name)..."
    cat >/etc/systemd/system/${service_name} <<EOF
[Unit]
Description=Shadow-TLS Server Service for ${desc_name}
Documentation=https://github.com/ihciah/shadow-tls
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=nobody
Group=nogroup
AmbientCapabilities=CAP_NET_BIND_SERVICE
Restart=on-failure
RestartSec=5s
WorkingDirectory=/etc/shadow-tls/
ExecStart=/usr/local/bin/shadow-tls --v3 server --listen 0.0.0.0:${listen_port} --password ${password} --server 127.0.0.1:${server_port} --tls ${tls_host}:443

[Install]
WantedBy=multi-user.target
EOF

    # 单元文件中包含密码，限制为仅 root 可读
    chmod 600 /etc/systemd/system/${service_name}

    systemctl daemon-reload
    systemctl enable --now ${service_name}
    verify_service ${service_name} && log_success "Shadow-TLS service for ${desc_name} started."
}

uninstall_stls_service() {
    local app=$1
    local service_name=$(get_stls_service_name $app)
    
    log_info "Uninstalling Shadow-TLS for $app..."
    
    systemctl disable --now $service_name 2>/dev/null
    rm -f /etc/systemd/system/$service_name
    
    local other_app="ss" && [ "$app" == "ss" ] && other_app="snell"
    if ! is_stls_installed $other_app; then
        echo "Removing Shadow-TLS binary..."
        rm -f /usr/local/bin/shadow-tls
        rm -rf /etc/shadow-tls
    fi
    
    systemctl daemon-reload
    log_success "Shadow-TLS for $app removed."
}

modify_stls_setting() {
    local app=$1
    local setting=$2 # port, password, host
    
    if ! is_stls_installed $app; then
        log_error "Shadow-TLS for $app is not installed!"
        return 1
    fi

    local config=$(get_stls_config $app)
    local current_port=$(echo "$config" | cut -d'|' -f1)
    local current_pwd=$(echo "$config" | cut -d'|' -f2)
    local current_host=$(echo "$config" | cut -d'|' -f4)
    local service_file="/etc/systemd/system/$(get_stls_service_name $app)"

    case "$setting" in
        "port")
            echo "Modify Shadow-TLS Port ($app)"
            echo "Current: $current_port"
            local new_port=$(generate_safe_port)
            new_port=$(prompt_port "Enter new port" "$new_port")
            sed -i "s/--listen 0.0.0.0:${current_port}/--listen 0.0.0.0:${new_port}/" $service_file
            log_success "Port changed to $new_port"
            ;;
        "password")
            echo "Modify Shadow-TLS Password ($app)"
            echo "Current: $current_pwd"
            local new_pwd=$(generate_password)
            read -r -p "  Enter new password [default: $new_pwd]: " input
            new_pwd=${input:-$new_pwd}
            local esc_old=$(escape_sed_pattern "$current_pwd")
            local esc_new=$(escape_sed_replacement "$new_pwd")
            sed -i "s|--password ${esc_old}|--password ${esc_new}|" $service_file
            log_success "Password changed."
            ;;
        "host")
            echo "Modify Shadow-TLS Host ($app)"
            echo "Current: $current_host"
            local new_host=$(select_shadowtls_host)
            local esc_old_host=$(escape_sed_pattern "$current_host")
            local esc_new_host=$(escape_sed_replacement "$new_host")
            sed -i "s|--tls ${esc_old_host}:443|--tls ${esc_new_host}:443|" $service_file
            log_success "Host changed to $new_host"
            ;;
    esac
    systemctl daemon-reload
    systemctl restart $(get_stls_service_name $app)
}

# --- Snell Shadow-TLS Wrappers ---
is_shadowtls_installed() { is_stls_installed "snell"; }
get_shadowtls_config() { get_stls_config "snell"; }
create_shadowtls_service() { create_stls_service "snell" "$@"; }
uninstall_shadowtls() { uninstall_stls_service "snell"; }
change_shadowtls_port() { modify_stls_setting "snell" "port"; }
change_shadowtls_password() { modify_stls_setting "snell" "password"; }
change_shadowtls_host() { modify_stls_setting "snell" "host"; }


# ==========================================
# ShadowSocks + Shadow-TLS 相关函数
# ==========================================

# --- 获取 Shadowsocks-Rust 最新版本 ---
get_ss_latest_version() {
    local version=$(curl -fsSL --max-time 15 https://api.github.com/repos/shadowsocks/shadowsocks-rust/releases/latest 2>/dev/null | \
        grep -oP '"tag_name": "v\K[0-9]+\.[0-9]+\.[0-9]+' || echo "1.23.5")
    echo "$version"
}

# --- 检查 SS 是否已安装 ---
is_ss_installed() {
    if [ -f /usr/local/bin/ssserver ] && [ -f /etc/shadowsocks-rust/config.json ]; then
        return 0
    else
        return 1
    fi
}

# --- 获取 SS 安装版本 ---
get_ss_installed_version() {
    if [ -f /usr/local/bin/ssserver ]; then
        # ssserver -V 输出格式: "shadowsocks 1.24.0"
        local version=$(/usr/local/bin/ssserver -V 2>&1 | grep -oP 'shadowsocks\s+\K[0-9]+\.[0-9]+\.[0-9]+' || echo "")
        echo "$version"
    else
        echo ""
    fi
}

# --- SS Shadow-TLS Wrappers ---
is_ss_shadowtls_installed() { is_stls_installed "ss"; }
get_ss_shadowtls_config() { get_stls_config "ss"; }

# --- 获取 SS 配置 ---
get_ss_config() {
    if [ ! -f /etc/shadowsocks-rust/config.json ]; then
        return 1
    fi
    
    local port=$(grep -oP '"server_port"\s*:\s*\K[0-9]+' /etc/shadowsocks-rust/config.json)
    local password=$(grep -oP '"password"\s*:\s*"\K[^"]+' /etc/shadowsocks-rust/config.json)
    local method=$(grep -oP '"method"\s*:\s*"\K[^"]+' /etc/shadowsocks-rust/config.json)
    
    echo "${port}|${password}|${method}"
}

# --- 选择 SS 加密方法 ---
select_ss_method() {
    local selected_method=""
    
    printf '\n  %s%s%s\n' "$BOLD" "Select encryption method:" "$PLAIN" >&2
    print_item "1" "2022-blake3-aes-128-gcm (recommended, 16-byte key)" >&2
    print_item "2" "2022-blake3-aes-256-gcm (32-byte key)" >&2
    print_item "3" "2022-blake3-chacha20-poly1305 (32-byte key)" >&2
    
    while true; do
        read -r -p "  Enter your choice [1]: " method_choice
        method_choice=${method_choice:-1}
        case "$method_choice" in
            1)
                selected_method="2022-blake3-aes-128-gcm"
                break
                ;;
            2)
                selected_method="2022-blake3-aes-256-gcm"
                break
                ;;
            3)
                selected_method="2022-blake3-chacha20-poly1305"
                break
                ;;
            *)
                echo "Invalid choice. Please enter 1, 2, or 3." >&2
                ;;
        esac
    done
    
    echo "$selected_method"
}

# --- 生成 SS 密码 ---
generate_ss_password() {
    local method=$1
    local key_length=16
    
    case "$method" in
        "2022-blake3-aes-128-gcm")
            key_length=16
            ;;
        "2022-blake3-aes-256-gcm"|"2022-blake3-chacha20-poly1305")
            key_length=32
            ;;
    esac
    
    openssl rand -base64 $key_length
}

# --- 校验 SS 2022 密码 (必须是 base64 且解码后长度与加密方法匹配) ---
validate_ss_password() {
    local method=$1
    local password=$2
    local key_length=16

    case "$method" in
        "2022-blake3-aes-256-gcm"|"2022-blake3-chacha20-poly1305")
            key_length=32
            ;;
    esac

    [[ "$password" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || return 1
    local decoded_len
    decoded_len=$(printf '%s' "$password" | base64 -d 2>/dev/null | wc -c)
    [ "$decoded_len" -eq "$key_length" ]
}

# --- 交互式输入 SS 密码 (校验格式与长度) ---
prompt_ss_password() {
    local method=$1
    local input
    while true; do
        read -r -p "  Enter custom password (base64, matching ${method} key length): " input
        if validate_ss_password "$method" "$input"; then
            echo "$input"
            return 0
        fi
        echo "Invalid password for ${method}. Please try again." >&2
    done
}

# --- 下载并安装 SS ---
download_and_install_ss() {
    local version=$1
    log_info "Downloading Shadowsocks-Rust v${version}..."
    
    local arch=$(uname -m)
    local download_url=""
    
    case "$arch" in
        x86_64)
            download_url="https://github.com/shadowsocks/shadowsocks-rust/releases/download/v${version}/shadowsocks-v${version}.x86_64-unknown-linux-gnu.tar.xz"
            ;;
        aarch64|arm64)
            download_url="https://github.com/shadowsocks/shadowsocks-rust/releases/download/v${version}/shadowsocks-v${version}.aarch64-unknown-linux-gnu.tar.xz"
            ;;
        *)
            log_error "Unsupported architecture ${arch}"
            return 1
            ;;
    esac
    
    local tmp_archive="${TMP_DIR}/shadowsocks.tar.xz"
    local extract_dir="${TMP_DIR}/ss"
    if ! wget -q --show-progress -O "$tmp_archive" "${download_url}"; then
        log_error "Download failed. Please check your network connection."
        return 1
    fi
    
    # 解压到临时目录 (不再修改脚本的工作目录)
    mkdir -p "$extract_dir"
    if ! tar -xf "$tmp_archive" -C "$extract_dir" ssserver; then
        log_error "Failed to extract the downloaded archive. Is xz-utils installed?"
        rm -rf "$tmp_archive" "$extract_dir"
        return 1
    fi

    if ! install -m 755 "${extract_dir}/ssserver" /usr/local/bin/ssserver; then
        log_error "Failed to install ssserver binary to /usr/local/bin/"
        rm -rf "$tmp_archive" "$extract_dir"
        return 1
    fi

    # 清理
    rm -rf "$tmp_archive" "$extract_dir"

    echo "Shadowsocks-Rust v${version} installed successfully."
    return 0
}

# --- 配置 SS ---
configure_ss() {
    print_header "Please configure your ShadowSocks server:"
    
    # 显示已使用的端口
    local used_ports=$(get_used_ports)
    if [ -n "$used_ports" ]; then
        log_warn "Ports in use: ${used_ports}"
        echo ""
    fi
    
    # 选择加密方法
    echo ""
    ss_method=$(select_ss_method)
    echo "Selected method: ${ss_method}"
    
    # 生成不冲突的端口
    default_ss_port=$(generate_safe_port)
    ss_port=$(prompt_port "Enter the ShadowSocks listening port" "$default_ss_port")
    
    # 生成密码
    default_ss_password=$(generate_ss_password "$ss_method")
    echo ""
    echo "Generated password for ${ss_method}: ${default_ss_password}"
    read -r -p "  Use this password? [Y/n] (default: Y): " use_default_pwd
    use_default_pwd=${use_default_pwd:-Y}
    
    if [[ "$use_default_pwd" =~ ^[Yy]$ ]]; then
        ss_password="$default_ss_password"
    else
        ss_password=$(prompt_ss_password "$ss_method")
    fi
    
    # 询问是否使用 Shadow-TLS 混淆（默认开启）
    echo ""
    echo "Shadow-TLS v3 provides additional obfuscation for ShadowSocks."
    read -r -p "  Enable Shadow-TLS? [Y/n] (default: Y): " enable_stls
    enable_stls=${enable_stls:-Y}
    
    # 标记是否使用 Shadow-TLS
    ss_use_shadowtls=false
    
    if [[ "$enable_stls" =~ ^[Yy]$ ]]; then
        ss_use_shadowtls=true
        
        echo ""
        print_header "Configure Shadow-TLS for ShadowSocks:"
        
        # Shadow-TLS 端口（不与其他端口冲突）
        default_ss_stls_port=$(generate_safe_port "$ss_port")
        ss_stls_port=$(prompt_port "Enter Shadow-TLS listening port" "$default_ss_stls_port" "$ss_port")
        
        # Shadow-TLS 密码
        default_ss_stls_password=$(generate_password)
        read -r -p "  Enter Shadow-TLS password [default: ${default_ss_stls_password}]: " ss_stls_password
        ss_stls_password=${ss_stls_password:-${default_ss_stls_password}}
        
        # 选择 TLS host
        echo ""
        ss_stls_host=$(select_shadowtls_host)
    fi
    
    # 创建配置目录
    mkdir -p /etc/shadowsocks-rust
    
    # 创建配置文件 - Shadow-TLS 开启时绑定 127.0.0.1，否则 [::] (IPv4 + IPv6)
    local ss_bind_addr="::"
    if $ss_use_shadowtls; then
        ss_bind_addr="127.0.0.1"
    fi
    
    cat >/etc/shadowsocks-rust/config.json <<EOF
{
    "server": "${ss_bind_addr}",
    "server_port": ${ss_port},
    "password": "${ss_password}",
    "timeout": 300,
    "method": "${ss_method}",
    "fast_open": false,
    "mode": "tcp_and_udp"
}
EOF
    
    echo ""
    echo "Configuration Summary:"
    echo "ShadowSocks Port: ${ss_port}"
    echo "ShadowSocks Method: ${ss_method}"
    echo "ShadowSocks Password: ${ss_password}"
    if $ss_use_shadowtls; then
        echo "ShadowSocks Bind: ${ss_bind_addr} (via Shadow-TLS only)"
        echo "Shadow-TLS Port: ${ss_stls_port}"
        echo "Shadow-TLS Password: ${ss_stls_password}"
        echo "Shadow-TLS Host: ${ss_stls_host}"
    else
        echo "ShadowSocks Bind: ${ss_bind_addr} (public)"
    fi
}

# --- 创建 SS systemd 服务 ---
create_ss_service() {
    log_action "Creating systemd service for ShadowSocks..."
    cat >/usr/lib/systemd/system/shadowsocks-rust.service <<EOF
[Unit]
Description=Shadowsocks-Rust Proxy Service
After=network.target

[Service]
ExecStart=/usr/local/bin/ssserver -c /etc/shadowsocks-rust/config.json
Restart=always
RestartSec=10
StandardOutput=journal
StandardError=journal
SyslogIdentifier=ssserver
User=nobody
Group=nogroup

[Install]
WantedBy=multi-user.target
EOF

    log_info "Enabling and starting ShadowSocks service..."
    systemctl daemon-reload
    systemctl enable --now shadowsocks-rust.service
    
    echo "Verifying service status..."
    verify_service shadowsocks-rust.service
    systemctl status shadowsocks-rust.service --no-pager
}

# --- 创建 SS Shadow-TLS systemd 服务 ---
create_ss_shadowtls_service() { create_stls_service "ss" "$@"; }

# --- 卸载 SS ---
uninstall_ss() {
    print_header "Uninstalling ShadowSocks server..."
    
    # 先卸载 Shadow-TLS
    if is_ss_shadowtls_installed; then
        uninstall_stls_service "ss"
    fi
    
    # 停止并禁用 SS 服务
    if systemctl is-active --quiet shadowsocks-rust.service; then
        echo "Stopping ShadowSocks service..."
        systemctl stop shadowsocks-rust.service
    fi
    
    if systemctl is-enabled --quiet shadowsocks-rust.service 2>/dev/null; then
        echo "Disabling ShadowSocks service..."
        systemctl disable shadowsocks-rust.service
    fi
    
    echo "Removing ShadowSocks files..."
    rm -f /usr/local/bin/ssserver
    rm -f /usr/lib/systemd/system/shadowsocks-rust.service
    rm -rf /etc/shadowsocks-rust
    
    systemctl daemon-reload
    
    log_success "ShadowSocks server has been completely removed."
}

# --- 显示 SS Surge 节点配置 ---
show_ss_surge_config() {
    print_header "ShadowSocks Surge Node Configuration"
    
    if ! is_ss_installed; then
        log_error "ShadowSocks is not installed!"
        return 1
    fi
    
    local ss_config=$(get_ss_config)
    local ss_port=$(echo "$ss_config" | cut -d'|' -f1)
    local ss_password=$(echo "$ss_config" | cut -d'|' -f2)
    local ss_method=$(echo "$ss_config" | cut -d'|' -f3)
    
    echo "Getting server IP address..."
    local ip=$(get_server_ip)
    
    if [ -z "$ip" ]; then
        log_error "Failed to get server IP address!"
        return 1
    fi
    
    echo ""
    echo "Copy the following node configuration to Surge:"
    
    if is_ss_shadowtls_installed; then
        local stls_config=$(get_ss_shadowtls_config)
        local stls_port=$(echo "$stls_config" | cut -d'|' -f1)
        local stls_password=$(echo "$stls_config" | cut -d'|' -f2)
        local stls_host=$(echo "$stls_config" | cut -d'|' -f4)
        echo "node_name = ss, ${ip}, ${stls_port}, encrypt-method=${ss_method}, password=${ss_password}, shadow-tls-password=${stls_password}, shadow-tls-sni=${stls_host}, shadow-tls-version=3"
    else
        echo "node_name = ss, ${ip}, ${ss_port}, encrypt-method=${ss_method}, password=${ss_password}"
    fi
    
}

# --- 修改 SS 端口 ---
change_ss_port() {
    print_header "Modify ShadowSocks Port"
    
    if ! is_ss_installed; then
        log_error "ShadowSocks is not installed!"
        return 1
    fi
    
    local ss_config=$(get_ss_config)
    local current_port=$(echo "$ss_config" | cut -d'|' -f1)
    echo "Current ShadowSocks port: ${current_port}"
    
    local default_new_port=$(generate_safe_port)
    
    local new_port
    new_port=$(prompt_port "Enter new port number" "$default_new_port")
    
    # 更新配置文件
    sed -i "s/\"server_port\": ${current_port}/\"server_port\": ${new_port}/" /etc/shadowsocks-rust/config.json
    
    # 更新 Shadow-TLS 服务中的后端端口
    if is_ss_shadowtls_installed; then
        sed -i "s/--server 127.0.0.1:${current_port}/--server 127.0.0.1:${new_port}/" /etc/systemd/system/shadow-tls-ss.service
        systemctl daemon-reload
        systemctl restart shadow-tls-ss.service
    fi
    
    systemctl restart shadowsocks-rust.service
    
    echo "Port changed from ${current_port} to ${new_port}"
    log_success "ShadowSocks port modification completed!"
}

# --- 修改 SS 密码 ---
change_ss_password() {
    print_header "Modify ShadowSocks Password"
    
    if ! is_ss_installed; then
        log_error "ShadowSocks is not installed!"
        return 1
    fi
    
    local ss_config=$(get_ss_config)
    local current_password=$(echo "$ss_config" | cut -d'|' -f2)
    local current_method=$(echo "$ss_config" | cut -d'|' -f3)
    echo "Current ShadowSocks password: ${current_password}"
    echo "Current encryption method: ${current_method}"
    
    local default_new_password=$(generate_ss_password "$current_method")
    
    echo ""
    echo "Generated new password: ${default_new_password}"
    read -r -p "  Use this password? [Y/n] (default: Y): " use_default
    use_default=${use_default:-Y}
    
    if [[ "$use_default" =~ ^[Yy]$ ]]; then
        new_password="$default_new_password"
    else
        new_password=$(prompt_ss_password "$current_method")
    fi
    
    local escaped_current=$(escape_sed_pattern "$current_password")
    local escaped_new=$(escape_sed_replacement "$new_password")
    sed -i "s|\"password\": \"${escaped_current}\"|\"password\": \"${escaped_new}\"|" /etc/shadowsocks-rust/config.json
    
    systemctl restart shadowsocks-rust.service
    
    echo "Password changed successfully!"
    echo "New password: ${new_password}"
    log_success "ShadowSocks password modification completed!"
}

# --- 修改 SS 加密方法 ---
change_ss_method() {
    print_header "Modify ShadowSocks Encryption Method"
    
    if ! is_ss_installed; then
        log_error "ShadowSocks is not installed!"
        return 1
    fi
    
    local ss_config=$(get_ss_config)
    local current_method=$(echo "$ss_config" | cut -d'|' -f3)
    echo "Current encryption method: ${current_method}"
    echo ""
    
    new_method=$(select_ss_method)
    
    if [ "$new_method" = "$current_method" ]; then
        echo "Method unchanged."
        return 0
    fi
    
    # 生成新密码
    echo ""
    log_warn "Changing encryption method requires a new password."
    new_password=$(generate_ss_password "$new_method")
    echo "Generated new password for ${new_method}: ${new_password}"
    
    local old_password=$(echo "$ss_config" | cut -d'|' -f2)
    local escaped_old=$(escape_sed_pattern "$old_password")
    local escaped_new=$(escape_sed_replacement "$new_password")
    
    sed -i "s|\"method\": \"${current_method}\"|\"method\": \"${new_method}\"|" /etc/shadowsocks-rust/config.json
    sed -i "s|\"password\": \"${escaped_old}\"|\"password\": \"${escaped_new}\"|" /etc/shadowsocks-rust/config.json
    
    systemctl restart shadowsocks-rust.service
    
    echo ""
    echo "Method changed to: ${new_method}"
    echo "New password: ${new_password}"
    log_success "ShadowSocks encryption method modification completed!"
}

# --- 修改 SS Shadow-TLS 端口 / 密码 / Host (复用通用逻辑) ---
change_ss_shadowtls_port() { modify_stls_setting "ss" "port"; }
change_ss_shadowtls_password() { modify_stls_setting "ss" "password"; }
change_ss_shadowtls_host() { modify_stls_setting "ss" "host"; }

# --- SS 混淆管理菜单 ---
manage_ss_obfuscation() {
    while true; do
        clear
        print_header "Manage ShadowSocks Obfuscation"
        
        local stls_installed=false
        if is_ss_shadowtls_installed; then
            stls_installed=true
            echo -e "Current status: ${GREEN}Shadow-TLS Enabled${PLAIN}"
        else
            echo -e "Current status: ${GRAY}None (Plain ShadowSocks)${PLAIN}"
        fi
        
        echo ""
        echo "Options:"
        
        if $stls_installed; then
            print_item "1" "Disable Shadow-TLS"
            print_item "2" "Modify Shadow-TLS Port"
            print_item "3" "Modify Shadow-TLS Password"
            print_item "4" "Modify Shadow-TLS Host"
        else
            print_item "1" "Enable Shadow-TLS"
        fi
        
        print_item "0" "Back"
        print_item "00" "Exit Script"
        
        read -r -p "  Enter your choice: " obfs_choice
        echo ""
        
        case "$obfs_choice" in
            1)
                if $stls_installed; then
                    # Disable Shadow-TLS
                    uninstall_stls_service "ss"
                    
                    # 修改 SS 监听地址为 [::] (公网)
                    sed -i -E 's/"server"\s*:\s*"[^"]*"/"server": "::"/' /etc/shadowsocks-rust/config.json
                    
                    systemctl restart shadowsocks-rust.service
                    log_success "Shadow-TLS disabled. ShadowSocks is now accessible from public network."
                    pause
                else
                    # Enable Shadow-TLS
                    local ss_port=$(grep -oP '"server_port":\s*\K[0-9]+' /etc/shadowsocks-rust/config.json)
                    
                    # 生成默认参数
                    local default_stls_port=$(generate_safe_port "$ss_port")
                    local default_stls_password=$(generate_password)
                    
                    stls_port=$(prompt_port "Shadow-TLS port" "$default_stls_port" "$ss_port")
                    
                    read -r -p "  Shadow-TLS password [default: ${default_stls_password}]: " stls_password
                    stls_password=${stls_password:-$default_stls_password}
                    
                    echo ""
                    local stls_host=$(select_shadowtls_host)
                    
                    echo ""
                    echo "Installing/Enabling Shadow-TLS..."
                    if download_and_install_shadowtls; then
                        create_ss_shadowtls_service "$stls_port" "$stls_password" "$ss_port" "$stls_host"
                        
                        # 修改 SS 监听地址为 127.0.0.1
                        sed -i -E 's/"server"\s*:\s*"[^"]*"/"server": "127.0.0.1"/' /etc/shadowsocks-rust/config.json
                        
                        systemctl restart shadowsocks-rust.service
                        log_success "Shadow-TLS enabled. ShadowSocks is now restricted to localhost."
                    fi
                    pause
                fi
                ;;
            2)
                if $stls_installed; then change_ss_shadowtls_port; pause; fi
                ;;
            3)
                if $stls_installed; then change_ss_shadowtls_password; pause; fi
                ;;
            4)
                if $stls_installed; then change_ss_shadowtls_host; pause; fi
                ;;
            0)
                return 0
                ;;
            00)
                exit 0
                ;;
            *)
                echo "Invalid choice."
                ;;
        esac
    done
}

# --- 显示 SS 管理菜单 ---
show_ss_menu() {
    local installed_version=$1
    local latest_version=$2
    
    clear
    print_header "ShadowSocks Server Management"
    print_kv "Current version" "v${installed_version}"
    print_kv "Latest version" "v${latest_version}"
    
    # 检查服务状态
    local ss_running=false
    local stls_installed=false
    local stls_running=false
    
    systemctl is-active --quiet shadowsocks-rust.service && ss_running=true
    is_ss_shadowtls_installed && stls_installed=true
    $stls_installed && systemctl is-active --quiet shadow-tls-ss.service && stls_running=true
    
    # 显示 SS 服务状态
    if $ss_running; then
        print_kv "Service status" "${GREEN}Running${PLAIN}"
    else
        print_kv "Service status" "${RED}Stopped${PLAIN}"
    fi
    
    # 显示混淆状态
    if $stls_installed; then
        if $stls_running; then
            print_kv "Obfuscation" "${GREEN}Shadow-TLS v3${PLAIN}"
        else
            print_kv "Obfuscation" "${RED}Shadow-TLS (Stopped)${PLAIN}"
        fi
    else
        print_kv "Obfuscation" "${GRAY}None${PLAIN}"
    fi
    
    # 显示 Snell 状态（如果已安装）
    local snell_ver=$(get_installed_version)
    if [ -n "$snell_ver" ]; then
        if systemctl is-active --quiet snell.service; then
            print_kv "Snell" "${GREEN}Running${PLAIN}"
        else
            print_kv "Snell" "${RED}Stopped${PLAIN}"
        fi
    fi

    print_section "Options"
    print_item "1" "Uninstall ShadowSocks"
    print_item "2" "Modify Port"
    print_item "3" "Modify Password"
    print_item "4" "Modify Encryption Method"
    print_item "5" "Manage Obfuscation →"
    print_item "6" "Restart Service"
    print_item "7" "Show Current Configuration"
    print_item "8" "Show Surge Node Configuration"
    
    # Snell 共存选项
    echo ""
    if [ -n "$snell_ver" ]; then
        print_item "20" "Manage Snell →"
    else
        print_item "20" "Install Snell"
    fi
    
    print_item "0" "Back"
    print_item "00" "Exit Script"
}

# --- 显示 SS 当前配置 ---
show_ss_config() {
    print_header "Current ShadowSocks Configuration"
    
    if [ ! -f /etc/shadowsocks-rust/config.json ]; then
        log_error "Configuration file not found!"
        return 1
    fi
    
    local ss_port=$(grep -oP '"server_port"\s*:\s*\K[0-9]+' /etc/shadowsocks-rust/config.json)
    local ss_password=$(grep -oP '"password"\s*:\s*"\K[^"]+' /etc/shadowsocks-rust/config.json)
    local ss_method=$(grep -oP '"method"\s*:\s*"\K[^"]+' /etc/shadowsocks-rust/config.json)
    local ip=$(get_server_ip)
    
    print_kv "IP" "${ip}"
    print_kv "Port" "$ss_port"
    print_kv "Method" "$ss_method"
    print_kv "Password" "$ss_password"
    
    if is_ss_shadowtls_installed; then
        local config=$(get_ss_shadowtls_config)
        local stls_port=$(echo "$config" | cut -d'|' -f1)
        local stls_password=$(echo "$config" | cut -d'|' -f2)
        local stls_host=$(echo "$config" | cut -d'|' -f4)
        
        print_kv "Obfs" "Shadow-TLS v3"
        print_kv "  Port" "$stls_port"
        print_kv "  Password" "$stls_password"
        print_kv "  Host" "$stls_host"
    else
        print_kv "Obfs" "None"
    fi
    
}

# --- 8. 修改端口 ---
change_port() {
    print_header "Modify Snell Server Port"
    
    if [ ! -f /etc/snell/snell-server.conf ]; then
        log_error "Configuration file not found!"
        return 1
    fi
    
    # 获取当前监听地址和端口（支持 [::] 和 127.0.0.1）
    local listen_line=$(grep -oP '^listen\s*=\s*\K.+' /etc/snell/snell-server.conf)
    local current_port=$(get_snell_port)
    local current_bind=${listen_line%:*}
    
    echo "Current: ${listen_line}"
    
    # 生成 20000-65535 之间的随机端口
    local default_new_port=$(generate_safe_port)
    local new_port
    new_port=$(prompt_port "Enter new port number" "$default_new_port")
    
    sed -i -E "s|^listen\s*=.*|listen = ${current_bind}:${new_port}|" /etc/snell/snell-server.conf
    
    # 若启用了 Shadow-TLS，需同步其后端端口，否则连接会断开
    if is_shadowtls_installed; then
        sed -i "s/--server 127.0.0.1:${current_port}/--server 127.0.0.1:${new_port}/" /etc/systemd/system/shadow-tls-snell.service
        systemctl daemon-reload
        systemctl restart shadow-tls-snell.service
    fi
    
    echo "Port changed from ${current_port} to ${new_port}"
    echo "Restarting Snell service..."
    systemctl restart snell.service
    
    log_success "Port modification completed!"
}

# --- 9. 修改密码 ---
change_password() {
    print_header "Modify Snell Server Password (PSK)"
    
    if [ ! -f /etc/snell/snell-server.conf ]; then
        log_error "Configuration file not found!"
        return 1
    fi
    
    local current_psk=$(grep -oP 'psk = \K.+' /etc/snell/snell-server.conf)
    echo "Current PSK: ${current_psk}"
    
    local default_new_psk=$(generate_password)
    
    read -r -p "  Enter new password [default: ${default_new_psk}]: " new_psk
    new_psk=${new_psk:-${default_new_psk}}
    
    local escaped_new_psk=$(escape_sed_replacement "$new_psk")
    sed -i "s|^psk = .*|psk = ${escaped_new_psk}|" /etc/snell/snell-server.conf
    
    echo "Password changed successfully!"
    echo "New PSK: ${new_psk}"
    echo "Restarting Snell service..."
    systemctl restart snell.service
    
    log_success "Password modification completed!"
}

# --- 10. 管理混淆子菜单 ---
manage_obfuscation() {
    while true; do
        clear
        print_header "Manage Snell Obfuscation"
        
        if [ ! -f /etc/snell/snell-server.conf ]; then
            log_error "Configuration file not found!"
            return 1
        fi
        
        # 检测当前模式
        local current_obfs=$(grep -oP '^obfs\s*=\s*\K.+' /etc/snell/snell-server.conf 2>/dev/null || echo "")
        local current_mode="none"
        
        if is_shadowtls_installed; then
            current_mode="shadowtls"
            local stls_config=$(get_shadowtls_config)
            local stls_port=$(echo "$stls_config" | cut -d'|' -f1)
            local stls_host=$(echo "$stls_config" | cut -d'|' -f4)
            echo -e "Current mode: ${GREEN}Shadow-TLS v3${PLAIN}"
            echo "  Port: ${stls_port}"
            echo "  Host: ${stls_host}"
        elif [ "$current_obfs" = "http" ]; then
            current_mode="http"
            local current_host=$(grep -oP '^host\s*=\s*\K.+' /etc/snell/snell-server.conf 2>/dev/null || echo "")
            echo -e "Current mode: ${CYAN}obfs http${PLAIN}"
            echo "  Host: ${current_host}"
        else
            echo -e "Current mode: ${GRAY}None${PLAIN}"
        fi
        
        echo ""
        echo "Options:"
        print_item "1" "Switch Obfuscation Mode"
        
        if [ "$current_mode" = "shadowtls" ]; then
            print_item "2" "Modify Shadow-TLS Port"
            print_item "3" "Modify Shadow-TLS Password"
            print_item "4" "Modify Shadow-TLS Host"
        elif [ "$current_mode" = "http" ]; then
            print_item "2" "Modify obfs Host"
        fi
        
        print_item "0" "Back"
        print_item "00" "Exit Script"
        
        read -r -p "  Enter your choice: " obfs_choice
        echo ""
        
        case "$obfs_choice" in
            1)
                switch_obfuscation_mode
                ;;
            2)
                if [ "$current_mode" = "shadowtls" ]; then
                    change_shadowtls_port
                elif [ "$current_mode" = "http" ]; then
                    change_obfs_host
                fi
                ;;
            3)
                [ "$current_mode" = "shadowtls" ] && change_shadowtls_password
                ;;
            4)
                [ "$current_mode" = "shadowtls" ] && change_shadowtls_host
                ;;
            0)
                return 0
                ;;
            00)
                exit 0
                ;;
            *)
                echo "Invalid choice."
                ;;
        esac
        echo ""
        pause
    done
}

# --- 切换混淆模式 ---
switch_obfuscation_mode() {
    print_header "Switch Obfuscation Mode"
    
    # 检测当前模式
    local current_obfs=$(grep -oP '^obfs\s*=\s*\K.+' /etc/snell/snell-server.conf 2>/dev/null || echo "")
    local current_mode="none"
    
    if is_shadowtls_installed; then
        current_mode="shadowtls"
        echo "Current: Shadow-TLS v3"
    elif [ "$current_obfs" = "http" ]; then
        current_mode="http"
        echo "Current: obfs http"
    else
        echo "Current: None"
    fi
    
    echo ""
    printf '\n  %s%s%s\n' "$BOLD" "Select new mode:" "$PLAIN"
    print_item "1" "No obfuscation"
    print_item "2" "obfs http"
    print_item "3" "Shadow-TLS v3"
    print_item "0" "Cancel"
    
    read -r -p "  Enter your choice [0-3]: " mode_choice
    
    case "$mode_choice" in
        1)
            if [ "$current_mode" = "shadowtls" ]; then
                echo "Uninstalling Shadow-TLS..."
                uninstall_shadowtls
                set_snell_bind "[::]"
            elif [ "$current_mode" = "http" ]; then
                sed -i '/^obfs\s*=/d' /etc/snell/snell-server.conf
                sed -i '/^host\s*=/d' /etc/snell/snell-server.conf
            fi
            systemctl restart snell.service
            log_success "Obfuscation disabled!"
            ;;
        2)
            if [ "$current_mode" = "shadowtls" ]; then
                echo "Uninstalling Shadow-TLS first..."
                uninstall_shadowtls
                set_snell_bind "[::]"
            fi
            sed -i '/^obfs\s*=/d' /etc/snell/snell-server.conf
            sed -i '/^host\s*=/d' /etc/snell/snell-server.conf
            
            echo ""
            new_host=$(select_obfs_host)
            # 追加到配置末尾，不依赖 dns 行是否存在
            printf 'obfs = http\nhost = %s\n' "$new_host" >> /etc/snell/snell-server.conf
            
            systemctl restart snell.service
            log_success "Switched to obfs http!"
            ;;
        3)
            if [ "$current_mode" = "http" ]; then
                sed -i '/^obfs\s*=/d' /etc/snell/snell-server.conf
                sed -i '/^host\s*=/d' /etc/snell/snell-server.conf
            fi
            
            if [ "$current_mode" = "shadowtls" ]; then
                echo "Already using Shadow-TLS."
                return 0
            fi
            
            local snell_port=$(get_snell_port)
            local stls_port=$(generate_safe_port "$snell_port")
            local stls_password=$(generate_password)
            
            echo ""
            stls_port=$(prompt_port "Shadow-TLS port" "$stls_port" "$snell_port")
            
            read -r -p "  Shadow-TLS password [default: ${stls_password}]: " input_pwd
            stls_password=${input_pwd:-$stls_password}
            
            echo ""
            stls_host=$(select_shadowtls_host)
            
            echo ""
            echo "Installing Shadow-TLS..."
            if download_and_install_shadowtls; then
                create_shadowtls_service "$stls_port" "$stls_password" "$snell_port" "$stls_host"
                set_snell_bind "127.0.0.1"
                systemctl restart snell.service
                log_success "Switched to Shadow-TLS v3!"
            else
                echo "Shadow-TLS installation failed!"
            fi
            ;;
        0)
            echo "Cancelled."
            ;;
        *)
            echo "Invalid choice."
            ;;
    esac
}

# --- 修改 obfs http host ---
change_obfs_host() {
    print_header "Modify obfs HTTP Host"
    
    local current_host=$(grep -oP '^host\s*=\s*\K.+' /etc/snell/snell-server.conf 2>/dev/null || echo "")
    echo "Current host: ${current_host}"
    echo ""
    
    new_host=$(select_obfs_host)
    
    sed -i "s|^host\s*=.*|host = $(escape_sed_replacement "$new_host")|" /etc/snell/snell-server.conf
    
    echo "Restarting Snell service..."
    systemctl restart snell.service
    log_success "obfs host changed to: ${new_host}"
}

# --- 11. 修改 DNS ---
change_dns() {
    print_header "Modify Snell Server DNS Settings"
    
    if [ ! -f /etc/snell/snell-server.conf ]; then
        log_error "Configuration file not found!"
        return 1
    fi
    
    local current_dns=$(grep -oP 'dns = \K.+' /etc/snell/snell-server.conf)
    echo "Current DNS: ${current_dns}"
    echo ""
    
    local dns_result
    dns_result=$(select_dns true 0)
    if [ $? -ne 0 ]; then
        echo "Cancelled."
        return 0
    fi
    
    local new_dns=$(echo "$dns_result" | cut -d'|' -f1)
    local dns_label=$(echo "$dns_result" | cut -d'|' -f2)
    
    sed -i "s|^dns\s*=.*|dns = $(escape_sed_replacement "$new_dns")|" /etc/snell/snell-server.conf
    
    echo "DNS changed to: ${new_dns} (${dns_label})"
    echo "Restarting Snell service..."
    systemctl restart snell.service
    
    log_success "DNS modification completed!"
}

# --- 12. 显示 Surge 节点配置 ---
show_surge_config() {
    print_header "Surge Node Configuration"
    
    if [ ! -f /etc/snell/snell-server.conf ]; then
        log_error "Configuration file not found!"
        return 1
    fi
    
    # 获取 Snell 配置，支持 0.0.0.0 和 127.0.0.1
    local listen_line=$(grep -oP 'listen = \K.+' /etc/snell/snell-server.conf)
    local snell_port=$(get_snell_port)
    local psk=$(grep -oP 'psk = \K.+' /etc/snell/snell-server.conf)
    local obfs=$(grep -oP 'obfs = \K.+' /etc/snell/snell-server.conf || echo "")
    local host=$(grep -oP 'host = \K.+' /etc/snell/snell-server.conf || echo "")
    
    echo "Getting server IP address..."
    local ip=$(get_server_ip)
    
    if [ -z "$ip" ]; then
        log_error "Failed to get server IP address!"
        return 1
    fi
    
    echo ""
    echo "Copy the following node configuration to Surge:"
    
    # 检查是否使用 Shadow-TLS
    if is_shadowtls_installed; then
        local stls_config=$(get_shadowtls_config)
        local stls_port=$(echo "$stls_config" | cut -d'|' -f1)
        local stls_password=$(echo "$stls_config" | cut -d'|' -f2)
        local stls_host=$(echo "$stls_config" | cut -d'|' -f4)
        
        echo "Snell Configuration:"
        echo "node_name = snell, ${ip}, ${stls_port}, psk=${psk}, version=5, reuse=true, shadow-tls-password=${stls_password}, shadow-tls-sni=${stls_host}, shadow-tls-version=3"
        echo ""
        
        # 如果 Snell 也可直接访问，显示直连配置
        if [[ "$listen_line" == "[::]:"* ]]; then
            echo ""
            echo "Direct Connection (without Shadow-TLS):"
            if [[ -n "$obfs" && -n "$host" ]]; then
                echo "node_name = snell, ${ip}, ${snell_port}, psk=${psk}, obfs=${obfs}, obfs-host=${host}, version=5, reuse=true"
            else
                echo "node_name = snell, ${ip}, ${snell_port}, psk=${psk}, version=5, reuse=true"
            fi
        fi
    elif [[ -n "$obfs" && -n "$host" ]]; then
        echo "node_name = snell, ${ip}, ${snell_port}, psk=${psk}, obfs=${obfs}, obfs-host=${host}, version=5, reuse=true"
    else
        echo "node_name = snell, ${ip}, ${snell_port}, psk=${psk}, version=5, reuse=true"
    fi
    
}

# --- 13. 查看当前配置 ---
show_config() {
    print_header "Current Snell Configuration"
    
    if [ ! -f /etc/snell/snell-server.conf ]; then
        log_error "Configuration file not found!"
        return 1
    fi
    
    local listen=$(grep -oP 'listen = \K.+' /etc/snell/snell-server.conf)
    local port=$(echo "$listen" | grep -oP ':\K[0-9]+$')
    local psk=$(grep -oP 'psk = \K.+' /etc/snell/snell-server.conf)
    local ipv6=$(grep -oP 'ipv6 = \K.+' /etc/snell/snell-server.conf)
    local dns=$(grep -oP 'dns = \K.+' /etc/snell/snell-server.conf)
    local obfs=$(grep -oP 'obfs = \K.+' /etc/snell/snell-server.conf)
    local host=$(grep -oP 'host = \K.+' /etc/snell/snell-server.conf)
    local ip=$(get_server_ip)
    
    print_kv "IP" "${ip}"
    print_kv "Port" "${port}"
    print_kv "PSK" "$psk"
    print_kv "IPv6" "${ipv6:-false}"
    print_kv "DNS" "${dns:-Default}"
    
    if is_shadowtls_installed; then
        local stls_config=$(get_shadowtls_config)
        local stls_port=$(echo "$stls_config" | cut -d'|' -f1)
        local stls_password=$(echo "$stls_config" | cut -d'|' -f2)
        local stls_host=$(echo "$stls_config" | cut -d'|' -f4)
        
        print_kv "Obfs" "Shadow-TLS v3"
        print_kv "  Port" "$stls_port"
        print_kv "  Password" "$stls_password"
        print_kv "  Host" "$stls_host"
    elif [ "$obfs" == "http" ]; then
        print_kv "Obfs" "http"
        print_kv "  Host" "$host"
    else
        print_kv "Obfs" "None"
    fi
     
}

# --- 14. 已安装菜单 ---
show_installed_menu() {
    local installed_version=$1
    local latest_version=$2
    
    # 检测当前混淆模式
    local current_obfs=""
    if [ -f /etc/snell/snell-server.conf ]; then
        current_obfs=$(grep -oP '^obfs\s*=\s*\K.+' /etc/snell/snell-server.conf 2>/dev/null)
    fi
    local using_shadowtls=false
    local using_obfs_http=false
    
    if is_shadowtls_installed; then
        using_shadowtls=true
    elif [ "$current_obfs" = "http" ]; then
        using_obfs_http=true
    fi
    
    clear
    print_header "Snell Server Management"
    print_kv "Current version" "v${installed_version}"
    print_kv "Latest version" "v${latest_version}"
    
    if systemctl is-active --quiet snell.service; then
        print_kv "Service status" "${GREEN}Running${PLAIN}"
    else
        print_kv "Service status" "${RED}Stopped${PLAIN}"
    fi
    
    # 显示混淆状态
    if $using_shadowtls; then
        if systemctl is-active --quiet shadow-tls-snell.service; then
            print_kv "Obfuscation" "${GREEN}Shadow-TLS v3${PLAIN}"
        else
            print_kv "Obfuscation" "${RED}Shadow-TLS (Stopped)${PLAIN}"
        fi
    elif $using_obfs_http; then
        print_kv "Obfuscation" "${CYAN}obfs http${PLAIN}"
    else
        print_kv "Obfuscation" "${GRAY}None${PLAIN}"
    fi
    
    # 显示 SS 状态（如果已安装）
    if is_ss_installed; then
        if systemctl is-active --quiet shadowsocks-rust.service; then
            print_kv "ShadowSocks" "${GREEN}Running${PLAIN}"
        else
            print_kv "ShadowSocks" "${RED}Stopped${PLAIN}"
        fi
    fi

    print_section "Options"
    print_item "1" "Uninstall Snell"
    print_item "2" "Modify Port"
    print_item "3" "Modify Password"
    print_item "4" "Modify DNS"
    print_item "5" "Manage Obfuscation →"
    print_item "6" "Restart Service"
    print_item "7" "Show Current Configuration"
    print_item "8" "Show Surge Node Configuration"
    
    # SS 共存选项
    echo ""
    if is_ss_installed; then
        print_item "20" "Manage ShadowSocks →"
    else
        print_item "20" "Install ShadowSocks + Shadow-TLS"
    fi
    
    print_item "0" "Back"
    print_item "00" "Exit Script"
}

# --- 16. Snell 菜单处理函数 (可复用) ---
handle_snell_menu() {
    local snell_latest_version=$1
    local snell_arch=$2
    local ss_latest_version=$3
    
    while true; do
        show_installed_menu "$(get_installed_version)" "$snell_latest_version"
        
        read -r -p "  Enter your choice: " choice
        echo ""
        
        case "$choice" in
            1)
                echo "Are you sure? Type 'yes' to confirm:"
                read -r confirm
                if [ "$confirm" = "yes" ]; then
                    uninstall_snell
                    return 1  # 返回 1 表示已卸载
                fi
                ;;
            2) change_port; pause ;;
            3) change_password; pause ;;
            4) change_dns; pause ;;
            5) manage_obfuscation ;;
            6)
                systemctl restart snell.service
                is_shadowtls_installed && systemctl restart shadow-tls-snell.service
                echo "Services restarted."
                pause
                ;;
            7) show_config; pause ;;
            8) show_surge_config; pause ;;
            20)
                # 切换到 SS 菜单 (由主循环分发，避免菜单互相递归嵌套)
                NEXT_MENU="ss"
                return 0
                ;;
            0) return 0 ;;  # 返回上级菜单
            00) exit 0 ;;
            *) echo "Invalid choice." ;;
        esac
    done
}

# --- 17. SS 菜单处理函数 (可复用) ---
handle_ss_menu() {
    local ss_latest_version=$1
    local snell_latest_version=$2
    local snell_arch=$3
    
    while true; do
        show_ss_menu "$(get_ss_installed_version)" "$ss_latest_version"
        
        read -r -p "  Enter your choice: " choice
        echo ""
        
        case "$choice" in
            1)
                echo "Type 'yes' to confirm:"
                read -r confirm
                if [ "$confirm" = "yes" ]; then
                    uninstall_ss
                    return 1  # 返回 1 表示已卸载
                fi
                ;;
            2) change_ss_port; pause ;;
            3) change_ss_password; pause ;;
            4) change_ss_method; pause ;;
            5) manage_ss_obfuscation ;;
            6)
                systemctl restart shadowsocks-rust.service
                is_ss_shadowtls_installed && systemctl restart shadow-tls-ss.service
                echo "Services restarted."
                pause
                ;;
            7) show_ss_config; pause ;;
            8) show_ss_surge_config; pause ;;
            20)
                # 切换到 Snell 菜单 (由主循环分发，避免菜单互相递归嵌套)
                NEXT_MENU="snell"
                return 0
                ;;
            0) return 0 ;;  # 返回上级菜单
            00) exit 0 ;;
            *) echo "Invalid choice." ;;
        esac
    done
}

# --- 18. 安装新 Snell ---
install_snell_new() {
    local snell_latest_version=$1
    local snell_arch=$2
    
    echo "Starting Snell installation..."
    echo "Detected architecture: $(uname -m) (using ${snell_arch} binary)"
    
    if download_and_install_snell "$snell_latest_version" "$snell_arch"; then
        configure_snell
        create_systemd_service
        
        if [[ "$obfs_mode" == "shadowtls" ]]; then
            echo ""
            echo "Installing Shadow-TLS v3..."
            if download_and_install_shadowtls; then
                create_shadowtls_service "$stls_port" "$stls_password" "$port" "$stls_host"
            else
                log_error "Shadow-TLS installation failed. Snell is listening on localhost only; use the Obfuscation menu to switch mode."
            fi
        fi
        
        echo ""
        log_success "Snell server installation complete!"
        show_surge_config
    else
        echo "Installation failed."
    fi
    pause
}

# --- 19. 安装新 SS ---
install_ss_new() {
    local ss_latest_version=$1
    
    echo "Starting ShadowSocks installation..."
    
    if download_and_install_ss "$ss_latest_version"; then
        configure_ss
        create_ss_service
        
        if $ss_use_shadowtls; then
            echo ""
            echo "Installing Shadow-TLS v3..."
            if download_and_install_shadowtls; then
                create_ss_shadowtls_service "$ss_stls_port" "$ss_stls_password" "$ss_port" "$ss_stls_host"
            fi
        fi
        
        echo ""
        log_success "ShadowSocks installation complete!"
        show_ss_surge_config
    else
        echo "Installation failed."
    fi
    pause
}

# --- 20. 主选择菜单 ---
show_main_selection_menu() {
    local snell_version=$1
    local ss_version=$2
    
    # 获取已安装版本
    local snell_installed=$(get_installed_version)
    local ss_installed=$(get_ss_installed_version)
    
    clear
    print_header "Proxy Server Management"
    
    # Snell 状态
    if [ -n "$snell_installed" ]; then
        if ! version_gt "$snell_version" "$snell_installed"; then
            print_kv "Snell" "${GREEN}v${snell_installed}${PLAIN} (latest)"
        else
            print_kv "Snell" "${GREEN}v${snell_installed}${PLAIN} → ${YELLOW}v${snell_version} update available${PLAIN}"
        fi
        
        # Snell 混淆状态
        local snell_obfs_status=""
        local snell_current_obfs=$(grep -oP '^obfs\s*=\s*\K.+' /etc/snell/snell-server.conf 2>/dev/null)
        if is_shadowtls_installed; then
             if systemctl is-active --quiet shadow-tls-snell.service; then
                 snell_obfs_status="${GREEN}Shadow-TLS v3${PLAIN}"
             else
                 snell_obfs_status="${RED}Shadow-TLS (Stopped)${PLAIN}"
             fi
        elif [ "$snell_current_obfs" = "http" ]; then
             snell_obfs_status="${CYAN}obfs http${PLAIN}"
        else
             snell_obfs_status="${GRAY}None${PLAIN}"
        fi
        print_kv "  Obfuscation" "${snell_obfs_status}"

    else
        print_kv "Snell" "${RED}Not installed${PLAIN}  (latest: ${GREEN}v${snell_version}${PLAIN})"
    fi
    
    # ShadowSocks 状态
    if [ -n "$ss_installed" ]; then
        if ! version_gt "$ss_version" "$ss_installed"; then
            print_kv "ShadowSocks" "${GREEN}v${ss_installed}${PLAIN} (latest)"
        else
            print_kv "ShadowSocks" "${GREEN}v${ss_installed}${PLAIN} → ${YELLOW}v${ss_version} update available${PLAIN}"
        fi
        
        # ShadowSocks 混淆状态
        local ss_obfs_status=""
        if is_ss_shadowtls_installed; then
             if systemctl is-active --quiet shadow-tls-ss.service; then
                 ss_obfs_status="${GREEN}Shadow-TLS v3${PLAIN}"
             else
                 ss_obfs_status="${RED}Shadow-TLS (Stopped)${PLAIN}"
             fi
        else
             ss_obfs_status="${GRAY}None${PLAIN}"
        fi
        print_kv "  Obfuscation" "${ss_obfs_status}"

    else
        print_kv "ShadowSocks" "${RED}Not installed${PLAIN}  (latest: ${GREEN}v${ss_version}${PLAIN})"
    fi
    
    print_section "Select the service to manage"
    print_item "1" "Snell"
    print_item "2" "ShadowSocks"
    print_item "0" "Exit"
}

# --- 获取 Shadow-TLS 最新版本 ---
get_shadowtls_latest_version() {
    local version=$(curl -fsSL --max-time 15 https://api.github.com/repos/ihciah/shadow-tls/releases/latest 2>/dev/null | \
        grep -oP '"tag_name": "v\K[0-9]+\.[0-9]+\.[0-9]+' || echo "0.3.0")
    echo "$version"
}

# --- 获取 Shadow-TLS 当前版本 ---
get_shadowtls_installed_version() {
    if [ -f /usr/local/bin/shadow-tls ]; then
        local version=$(/usr/local/bin/shadow-tls --version 2>&1 | grep -oP '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || echo "")
        echo "$version"
    else
        echo ""
    fi
}

# --- 询问是否更新 (默认 Y) ---
confirm_update() {
    local answer
    read -r -p "   Update now? [Y/n] (default: Y): " answer
    answer=${answer:-Y}
    [[ "$answer" =~ ^[Yy]$ ]]
}

# --- 检查更新并在确认后更新所有组件 ---
# 仅当最新版本严格高于已安装版本时才提示更新，避免获取版本失败时回退到旧版本造成降级
auto_update_all() {
    local snell_latest=$1
    local ss_latest=$2
    local stls_latest=$3
    local snell_arch=$4
    local updated=false

    print_header "Checking for updates"

    # 检查 Snell 更新
    local snell_current=$(get_installed_version)
    if [ "$snell_current" = "unknown" ]; then
        log_warn "Snell: installed version cannot be detected, skipping update check."
    elif [ -n "$snell_current" ] && version_gt "$snell_latest" "$snell_current"; then
        print_kv "Snell" "v${snell_current} → ${YELLOW}v${snell_latest}${PLAIN}"
        if confirm_update && download_and_install_snell "$snell_latest" "$snell_arch"; then
            systemctl restart snell.service
            log_success "Snell updated to v${snell_latest}."
            updated=true
        fi
    elif [ -n "$snell_current" ]; then
        print_kv "Snell" "${GREEN}v${snell_current}${PLAIN} (latest)"
    fi

    # 检查 ShadowSocks 更新
    local ss_current=$(get_ss_installed_version)
    if [ -n "$ss_current" ] && version_gt "$ss_latest" "$ss_current"; then
        print_kv "ShadowSocks" "v${ss_current} → ${YELLOW}v${ss_latest}${PLAIN}"
        if confirm_update && download_and_install_ss "$ss_latest"; then
            systemctl restart shadowsocks-rust.service
            log_success "ShadowSocks updated to v${ss_latest}."
            updated=true
        fi
    elif [ -n "$ss_current" ]; then
        print_kv "ShadowSocks" "${GREEN}v${ss_current}${PLAIN} (latest)"
    fi

    # 检查 Shadow-TLS 更新
    local stls_current=$(get_shadowtls_installed_version)
    if [ -n "$stls_current" ] && version_gt "$stls_latest" "$stls_current"; then
        print_kv "Shadow-TLS" "v${stls_current} → ${YELLOW}v${stls_latest}${PLAIN}"
        if confirm_update && download_and_install_shadowtls; then
            # 重启使用 Shadow-TLS 的服务
            is_shadowtls_installed && systemctl restart shadow-tls-snell.service
            is_ss_shadowtls_installed && systemctl restart shadow-tls-ss.service
            log_success "Shadow-TLS updated to v${stls_latest}."
            updated=true
        fi
    elif [ -n "$stls_current" ]; then
        print_kv "Shadow-TLS" "${GREEN}v${stls_current}${PLAIN} (latest)"
    fi

    # 检查是否有任何组件已安装
    local any_installed=false
    if [ -n "$snell_current" ] || [ -n "$ss_current" ] || [ -n "$stls_current" ]; then
        any_installed=true
    fi

    echo ""
    if $updated; then
        log_success "Updates completed."
    elif $any_installed; then
        log_success "Update check finished."
    else
        log_info "No components installed yet."
    fi
    echo ""
    sleep 2
}

# --- 进入指定服务的管理菜单；未安装则进入安装流程 ---
dispatch_service() {
    case "$1" in
        snell)
            if [ -n "$(get_installed_version)" ]; then
                handle_snell_menu "$snell_latest_version" "$snell_arch" "$ss_latest_version"
            else
                install_snell_new "$snell_latest_version" "$snell_arch"
            fi
            ;;
        ss)
            if is_ss_installed; then
                handle_ss_menu "$ss_latest_version" "$snell_latest_version" "$snell_arch"
            else
                install_ss_new "$ss_latest_version"
            fi
            ;;
    esac
}

# ==========================================
# 主程序流程
# ==========================================

clear
snell_arch=$(detect_architecture)
if [ "$snell_arch" = "unsupported" ]; then
    log_error "Unsupported architecture $(uname -m)"
    echo "This script only supports x86_64 (amd64) and aarch64 architectures."
    exit 1
fi

install_dependencies

# 获取版本信息
snell_latest_version=$(get_latest_version)
ss_latest_version=$(get_ss_latest_version)
stls_latest_version=$(get_shadowtls_latest_version)

# 检查并更新已安装的组件
auto_update_all "$snell_latest_version" "$ss_latest_version" "$stls_latest_version" "$snell_arch"

# 子菜单通过 NEXT_MENU 请求切换到另一个服务的菜单
NEXT_MENU=""

# 主循环 - 始终显示主选择菜单
while true; do
    if [ -n "$NEXT_MENU" ]; then
        target_menu=$NEXT_MENU
        NEXT_MENU=""
        dispatch_service "$target_menu"
        continue
    fi

    show_main_selection_menu "$snell_latest_version" "$ss_latest_version"

    read -r -p "  Enter your choice [0-2]: " main_choice
    echo ""

    case "$main_choice" in
        1) dispatch_service snell ;;
        2) dispatch_service ss ;;
        0) exit 0 ;;
        *)
            echo "Invalid choice. Please enter 0, 1, or 2."
            pause
            ;;
    esac
done
