#!/bin/bash

# Linux Reinstall Script
# Interactive wrapper for leitbogioro/Tools InstallNET.sh
# Based on: https://github.com/leitbogioro/Tools

set -euo pipefail

INSTALL_URL="https://raw.githubusercontent.com/leitbogioro/Tools/master/Linux_reinstall/InstallNET.sh"
TMP_DIR=""

# Colors & Styling (非终端或设置了 NO_COLOR 时自动关闭颜色)
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[0;33m'
BLUE=$'\033[0;34m'
CYAN=$'\033[0;36m'
BOLD=$'\033[1m'
PLAIN=$'\033[0m'
if [[ ! -t 1 || -n "${NO_COLOR+x}" || "${TERM:-}" == "dumb" ]]; then
    RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; BOLD=""; PLAIN=""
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

cleanup_temp() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}

# 从 /dev/tty 读取输入 (兼容 curl | bash 管道执行)，EOF 或无终端时返回非零
read_input() {
    local __dest="$1" __prompt="$2" __val=""
    if [[ -r /dev/tty && -w /dev/tty ]]; then
        printf '  %s%s%s ' "$CYAN" "$__prompt" "$PLAIN" > /dev/tty
        IFS= read -r __val < /dev/tty || return 1
    elif [[ -t 0 ]]; then
        printf '  %s%s%s ' "$CYAN" "$__prompt" "$PLAIN"
        IFS= read -r __val || return 1
    else
        log_err "Interactive terminal (/dev/tty) is required."
        return 1
    fi
    printf -v "$__dest" '%s' "$__val"
}

# ask_yes_no DEST "Prompt" (默认 N，接受 y/yes/n/no/空)
ask_yes_no() {
    local __dest="$1" __prompt="$2" __ans=""
    while true; do
        read_input __ans "$__prompt [y/N]:" || return 1
        case "$__ans" in
            [yY]|[yY][eE][sS])
                printf -v "$__dest" '%s' "1"
                return 0
                ;;
            ""|[nN]|[nN][oO])
                printf -v "$__dest" '%s' "0"
                return 0
                ;;
            *)
                log_warn "Please enter y or n (default: N)."
                ;;
        esac
    done
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_err "This script must be run as root."
        exit 1
    fi
}

check_downloader() {
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        log_err "Either curl or wget is required to download InstallNET.sh."
        exit 1
    fi
}

# 校验 RFC 1123 主机名 (允许单段主机名或 FQDN，总长 1..253)
validate_hostname() {
    local h="$1"
    [[ ${#h} -ge 1 && ${#h} -le 253 ]] || return 1
    [[ "$h" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

# 校验 SSH 端口 (1..65535，不允许前导零)
validate_port() {
    local p="$1"
    [[ "$p" =~ ^[1-9][0-9]{0,4}$ ]] || return 1
    (( p >= 1 && p <= 65535 ))
}

# 校验密码不含空白符或控制字符
validate_password() {
    local pwd="$1"
    [[ -n "$pwd" ]] || return 1
    case "$pwd" in
        *[[:space:][:cntrl:]]*) return 1 ;;
        *) return 0 ;;
    esac
}

# 检测上游 InstallNET.sh 在生成 preseed/启动参数时容易出问题的 shell 元字符
has_shell_metachars() {
    local pwd="$1"
    case "$pwd" in
        *[\$\`\"\'\\]*) return 0 ;;
        *) return 1 ;;
    esac
}

# 生成 18 位随机字母数字密码 (避免 tr | head 在 pipefail 下触发 SIGPIPE)
generate_password() {
    local raw="" chunk="" attempts=0
    while (( ${#raw} < 18 && attempts < 10 )); do
        chunk=$(dd if=/dev/urandom bs=256 count=1 2>/dev/null | LC_ALL=C tr -dc 'A-Za-z0-9')
        raw+="$chunk"
        attempts=$((attempts + 1))
    done
    (( ${#raw} >= 18 )) || return 1
    printf '%s' "${raw:0:18}"
}

# 安全格式化命令行用于展示 (避免 eval 字符串拼接)
format_cmd() {
    local out="" arg=""
    for arg in "$@"; do
        if [[ -n "$out" ]]; then
            out+=" "
        fi
        out+=$(printf '%q' "$arg")
    done
    printf '%s' "$out"
}

# 构造传递给 InstallNET.sh 的参数数组 (写入全局 CMD_ARGS)
build_install_args() {
    local os_flag="$1" os_ver="$2" hostname_val="$3" port_val="$4" pwd_val="$5"
    local supports_ck="$6" ck_val="$7" supports_bbr="$8" bbr_val="$9"
    local supports_dns="${10}" dns_val="${11}" f2b_val="${12}"

    CMD_ARGS=("$os_flag" "$os_ver")
    if [[ -n "$hostname_val" ]]; then
        CMD_ARGS+=(-hostname "$hostname_val")
    fi
    CMD_ARGS+=(-port "$port_val" -pwd "$pwd_val")

    if [[ "$supports_ck" == "1" ]]; then
        CMD_ARGS+=(--cloudkernel "$ck_val")
    fi
    if [[ "$supports_bbr" == "1" && "$bbr_val" == "1" ]]; then
        CMD_ARGS+=(--bbr)
    fi
    if [[ "$supports_dns" == "1" && "$dns_val" == "1" ]]; then
        CMD_ARGS+=(--setdns)
    fi
    CMD_ARGS+=(--fail2ban "$f2b_val")
}

# 下载 InstallNET.sh (保持 TLS 证书校验，优先 curl，回退 wget)
download_installer() {
    local dest="$1"
    log_info "Downloading InstallNET.sh..."
    if command -v curl >/dev/null 2>&1; then
        if ! curl -fsSL --connect-timeout 15 --max-time 60 -o "$dest" "$INSTALL_URL"; then
            log_err "Failed to download InstallNET.sh via curl."
            return 1
        fi
    elif command -v wget >/dev/null 2>&1; then
        if ! wget -T 15 -t 2 -O "$dest" "$INSTALL_URL"; then
            log_err "Failed to download InstallNET.sh via wget."
            return 1
        fi
    else
        log_err "Neither curl nor wget is available."
        return 1
    fi

    if [[ ! -s "$dest" ]] || ! head -n 1 "$dest" | grep -q '^#!'; then
        log_err "Downloaded InstallNET.sh is empty or invalid."
        return 1
    fi
    log_success "Downloaded InstallNET.sh."
}

main() {
    check_root
    check_downloader

    print_header "Linux Reinstall"
    print_section "Select Target OS"
    print_item 1 "Debian 13"
    print_item 2 "Ubuntu 24.04"
    print_item 3 "Rocky 9"
    print_item 4 "Alma 9"
    print_item 5 "Alpine Edge"
    print_item 0 "Exit"
    echo ""

    local choice="" os_flag="" os_ver="" os_name=""
    local supports_ck="0" supports_bbr="0" supports_dns="0"
    while true; do
        read_input choice "Select [0-5]:" || exit 1
        case "$choice" in
            1) os_flag="-debian"; os_ver="trixie"; os_name="Debian 13"; supports_ck="1"; supports_bbr="1"; supports_dns="1"; break ;;
            2) os_flag="-ubuntu"; os_ver="24.04";  os_name="Ubuntu 24.04"; break ;;
            3) os_flag="-rocky";  os_ver="9";      os_name="Rocky 9"; break ;;
            4) os_flag="-alma";   os_ver="9";      os_name="Alma 9"; break ;;
            5) os_flag="-alpine"; os_ver="edge";   os_name="Alpine Edge"; supports_ck="1"; break ;;
            0) log_info "Cancelled."; exit 0 ;;
            *) log_warn "Invalid selection. Please enter 0-5." ;;
        esac
    done

    print_section "Configuration"

    # Hostname (avoid bash builtin HOSTNAME)
    local new_hostname=""
    while true; do
        read_input new_hostname "Hostname (Enter to keep default):" || exit 1
        if [[ -z "$new_hostname" ]] || validate_hostname "$new_hostname"; then
            break
        fi
        log_warn "Invalid hostname. Use letters, digits, hyphens, and dots only (RFC 1123)."
    done

    # SSH Port
    local port=""
    while true; do
        read_input port "SSH port [22]:" || exit 1
        port="${port:-22}"
        if validate_port "$port"; then
            break
        fi
        log_warn "Invalid SSH port. Enter an integer between 1 and 65535."
    done

    # Root Password
    local user_pwd="" password="" keep_special=""
    while true; do
        read_input user_pwd "Root password (Enter to auto-generate 18-char password):" || exit 1
        if [[ -z "$user_pwd" ]]; then
            if ! password=$(generate_password); then
                log_err "Failed to generate random password."
                exit 1
            fi
            log_info "Auto-generated 18-character root password."
            break
        fi

        if ! validate_password "$user_pwd"; then
            log_warn "Password must not contain spaces or control characters."
            continue
        fi

        if has_shell_metachars "$user_pwd"; then
            log_warn "Password contains shell metacharacters (\$ \` \" ' \\), which upstream InstallNET.sh may mishandle."
            ask_yes_no keep_special "Keep this password anyway?" || exit 1
            if [[ "$keep_special" != "1" ]]; then
                continue
            fi
        fi

        password="$user_pwd"
        break
    done

    # Optional features
    local ck="0" bbr="0" setdns="0" f2b="0"
    if [[ "$supports_ck" == "1" ]]; then
        log_info "Cloud kernel reduces footprint, but may fail to boot on VMware/VirtualBox or break VNC on some ARM VPS."
        ask_yes_no ck "Use cloud kernel?" || exit 1
    fi

    if [[ "$supports_bbr" == "1" ]]; then
        ask_yes_no bbr "Enable BBR?" || exit 1
    fi

    if [[ "$supports_dns" == "1" ]]; then
        ask_yes_no setdns "Set DNS to Google/Cloudflare (--setdns)?" || exit 1
    fi

    ask_yes_no f2b "Enable fail2ban?" || exit 1

    CMD_ARGS=()
    build_install_args \
        "$os_flag" "$os_ver" "$new_hostname" "$port" "$password" \
        "$supports_ck" "$ck" "$supports_bbr" "$bbr" \
        "$supports_dns" "$setdns" "$f2b"

    local cmd_preview=""
    cmd_preview=$(format_cmd bash InstallNET.sh "${CMD_ARGS[@]}")

    print_section "Summary"
    print_kv "OS" "$os_name"
    print_kv "Hostname" "${new_hostname:-(default)}"
    print_kv "SSH Port" "$port"
    if [[ "$supports_ck" == "1" ]]; then
        print_kv "Cloud Kernel" "$( [[ "$ck" == "1" ]] && echo "enabled" || echo "disabled" )"
    fi
    if [[ "$supports_bbr" == "1" ]]; then
        print_kv "BBR" "$( [[ "$bbr" == "1" ]] && echo "enabled" || echo "disabled" )"
    fi
    if [[ "$supports_dns" == "1" ]]; then
        print_kv "Set DNS" "$( [[ "$setdns" == "1" ]] && echo "enabled (--setdns)" || echo "disabled" )"
    fi
    print_kv "Fail2ban" "$( [[ "$f2b" == "1" ]] && echo "enabled" || echo "disabled" )"
    printf '  %-18s %s%s%s\n' "Password" "$GREEN" "$password" "$PLAIN"
    print_kv "Command" "$cmd_preview"

    echo ""
    log_warn "Reinstalling will wipe all data on the target disk. Save the password and SSH port above."

    local confirm=""
    read_input confirm "Type 'yes' to confirm reinstall:" || exit 1
    if [[ "$confirm" != "yes" ]]; then
        log_info "Cancelled."
        exit 0
    fi

    TMP_DIR=$(mktemp -d)
    trap cleanup_temp EXIT
    trap 'cleanup_temp; exit 130' INT TERM

    local install_script="${TMP_DIR}/InstallNET.sh"
    download_installer "$install_script"

    log_info "Starting InstallNET.sh..."
    bash "$install_script" "${CMD_ARGS[@]}"
}

if [[ "${BASH_SOURCE[0]:-}" == "$0" || -z "${BASH_SOURCE[0]:-}" ]]; then
    main "$@"
fi
