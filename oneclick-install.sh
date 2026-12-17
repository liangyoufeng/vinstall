#!/usr/bin/env bash
# Geto v2.1.8
# Ubuntu / Debian / CentOS 一键节点（IP 直连，无域名/CDN）
#
#   bash <(curl -fsSL https://www.geto.im/oneclick/install.sh)
#   装好后: geto
#
# 仅安装到你自己的 VPS。必须用 bash <(curl ...)，不要用 curl | bash。

set -o pipefail
set +o histexpand
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"
if locale -a 2>/dev/null | grep -qiE 'C\.UTF-8|C\.utf8'; then
    export LANG=C.UTF-8 LC_ALL=C.UTF-8
elif locale -a 2>/dev/null | grep -qiE 'en_US\.utf8|en_US\.UTF-8'; then
    export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
else
    export LANG=C LC_ALL=C
fi

export PYTHONIOENCODING=utf-8
export PYTHONUTF8=1
NP_VERSION="2.1.8"
XRAY_VERSION="v26.6.27"
VERSION="$NP_VERSION"
NODE_HOME="/usr/local/nodeprotocol"
NP_SELF_URLS=(
    "https://v4.gh-proxy.org/https://raw.githubusercontent.com/liangyoufeng/vinstall/refs/heads/main/oneclick-install.sh.sh"
)
META_DIR="$NODE_HOME/meta"
CLASH_DIR="$NODE_HOME/clash"
XRAY_CONF="/usr/local/etc/xray/config.json"
XRAY_BIN="/usr/local/bin/xray"
XRAY_API_PORT=10085
HY2_CONF="/etc/hysteria/config.yaml"
HY2_BIN="/usr/local/bin/hysteria"
HY2_RESTART_DROP_IN="/etc/systemd/system/hysteria-server.service.d/50-geto-restart.conf"

RED='\033[0;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BLUE='\033[1;34m'
MAGENTA='\033[1;35m'
BOLD='\033[1m'
NC='\033[0m'

ok()   { echo -e "${GREEN}[OK]${NC} $*" >&2; }
info() { echo -e "${CYAN}[INFO]${NC} $*" >&2; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
err()  { echo -e "${RED}[ERR]${NC} $*" >&2; }
die()  { err "$*"; exit 1; }

need_root() { [[ $(id -u) -eq 0 ]] || die "请使用 root 运行：sudo -i 后再执行"; }

need_tty() {
    if [[ ! -t 0 ]]; then
        cat >&2 <<'EOF'
请使用进程替换运行（不要 curl | bash，否则无法交互）：
  bash <(curl -fsSL https://www.geto.im/oneclick/install.sh)
EOF
        exit 1
    fi
}

pause() { echo; read -rp "按回车返回菜单..." _; }

ask() {
    local prompt="$1" default="${2-}" input
    if [[ -n "$default" ]]; then
        read -rp "$prompt [$default]: " input
        printf '%s' "${input:-$default}"
    else
        read -rp "$prompt: " input
        printf '%s' "$input"
    fi
}

rand_alnum() { tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c "${1:-16}"; }
rand_hex()   { tr -dc 'a-f0-9' </dev/urandom 2>/dev/null | head -c "${1:-16}"; }
rand_path()  { echo "/$(tr -dc 'a-z0-9' </dev/urandom | head -c 10)"; }

rand_fp() { echo chrome; }

rand_port() {
    local p i
    for i in $(seq 1 200); do
        p=$(( ( $(od -An -N2 -tu2 </dev/urandom | tr -d ' ') % 64535 ) + 1001 ))
        if valid_port "$p" && ! port_taken "$p"; then
            echo "$p"; return 0
        fi
    done
    echo "$((RANDOM % 64535 + 1001))"
}

valid_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 )) && [[ "$p" != "22" ]]
}

port_used_tcp() {
    local p="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -H -lnt "( sport = :$p )" 2>/dev/null | grep -q .
    else
        netstat -lnt 2>/dev/null | grep -qE "[.:]${p}[[:space:]]"
    fi
}

port_used_udp() {
    local p="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -H -lnu "( sport = :$p )" 2>/dev/null | grep -q .
    else
        netstat -lnu 2>/dev/null | grep -qE "[.:]${p}[[:space:]]"
    fi
}

xray_port_used() {
    local p="$1"
    [[ -f "$XRAY_CONF" ]] || return 1
    python3 - "$XRAY_CONF" "$p" <<'PY' 2>/dev/null
import json,sys
try:
    conf=json.load(open(sys.argv[1],encoding="utf-8"))
except Exception:
    sys.exit(1)
port=int(sys.argv[2])
sys.exit(0 if any(int(i.get("port") or 0)==port for i in conf.get("inbounds",[])) else 1)
PY
}

meta_port_used() {
    local p="$1" f cur
    [[ -d "$META_DIR" ]] || return 1
    shopt -s nullglob
    for f in "$META_DIR"/*.json; do
        cur="$(load_meta "$f" port)"
        [[ "$cur" == "$p" ]] && return 0
    done
    return 1
}

# TCP/UDP 同一端口号也算冲突，避免 VLESS 443 和 Hy2 443 同时占用
port_taken() {
    local p="$1"
    port_used_tcp "$p" || port_used_udp "$p" || xray_port_used "$p" || meta_port_used "$p"
}

meta_exists() { [[ -f "$META_DIR/$1.json" ]]; }

detect_os() {
    OS_ID=""; OS_VER=""; OS_PRETTY=""; PKG=""
    if [[ -f /etc/os-release ]]; then
        OS_ID="$(. /etc/os-release; printf '%s' "${ID:-unknown}")"
        OS_VER="$(. /etc/os-release; printf '%s' "${VERSION_ID:-}")"
        OS_PRETTY="$(. /etc/os-release; printf '%s' "${PRETTY_NAME:-}")"
    fi
    [[ -n "$OS_PRETTY" ]] || OS_PRETTY="${OS_ID:-unknown} ${OS_VER}"
    VERSION="$NP_VERSION"
    case "$OS_ID" in
        ubuntu|debian) PKG="apt" ;;
        centos|rhel|rocky|almalinux|fedora|ol|anolis|opencloudos|alinux) PKG="yum" ;;
        *)
            if command -v apt-get >/dev/null 2>&1; then PKG="apt"
            elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then PKG="yum"
            else die "不支持的系统，仅支持 Ubuntu / Debian / CentOS 系"
            fi
            ;;
    esac
}

install_deps() {
    if command -v python3 >/dev/null 2>&1 && command -v openssl >/dev/null 2>&1 \
        && command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
        echo "依赖已存在，跳过软件包安装"
        mkdir -p "$NODE_HOME" "$META_DIR" "$CLASH_DIR" /var/log/xray
        ok "依赖就绪"
        return 0
    fi
    if [[ "$PKG" == "apt" ]]; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -y
        apt-get install -y curl wget ca-certificates unzip openssl python3 qrencode \
            iproute2 net-tools tar gzip coreutils procps
    else
        local yumcmd="yum"
        command -v dnf >/dev/null 2>&1 && yumcmd="dnf"
        $yumcmd install -y curl wget ca-certificates unzip openssl python3 tar gzip \
            iproute net-tools procps-ng || true
        $yumcmd install -y epel-release || true
        $yumcmd install -y qrencode python3 || true
    fi
    command -v python3 >/dev/null || die "python3 安装失败"
    command -v openssl >/dev/null || die "openssl 安装失败"
    command -v curl >/dev/null || die "curl 安装失败"
    if ! command -v jq >/dev/null 2>&1; then
        info "正在安装 jq"
        install_core jq || die "jq 安装失败"
    fi
    mkdir -p "$NODE_HOME" "$META_DIR" "$CLASH_DIR" /var/log/xray
    ok "依赖就绪"
}

_np_realpath() { readlink -f "$1" 2>/dev/null || printf '%s' "$1"; }

# bash <(curl ...) 时 BASH_SOURCE 是已读完的管道，cat 会得到空文件；
# 也不能 cat 自己覆盖自己，否则会把已保存的脚本截成 0 字节。
_np_is_self_script() {
    local f="$1" n
    [[ -f "$f" && -s "$f" ]] || return 1
    n="$(wc -c < "$f" | tr -d '[:space:]')"
    [[ "$n" =~ ^[0-9]+$ ]] && (( n > 20000 )) || return 1
    grep -q '^#!/usr/bin/env bash' "$f" 2>/dev/null || return 1
    grep -q 'NP_VERSION=' "$f" 2>/dev/null || return 1
    grep -q 'main_menu()' "$f" 2>/dev/null || return 1
}

persist_self() {
    mkdir -p "$NODE_HOME"
    local dest="$NODE_HOME/install.sh"
    local src="${BASH_SOURCE[0]:-}"
    local src_real dest_real tmp url

    dest_real="$(_np_realpath "$dest")"
    if [[ -n "$src" && -f "$src" && -s "$src" ]]; then
        src_real="$(_np_realpath "$src")"
        if [[ "$src_real" != "$dest_real" ]] && _np_is_self_script "$src"; then
            cp -f "$src" "$dest"
        fi
    fi

    if ! _np_is_self_script "$dest"; then
        tmp="$(mktemp 2>/dev/null || echo /tmp/np-self.$$)"
        for url in "${NP_SELF_URLS[@]}"; do
            if curl -fsSL --max-time 30 "$url" -o "$tmp" 2>/dev/null && _np_is_self_script "$tmp"; then
                cp -f "$tmp" "$dest"
                break
            fi
        done
        rm -f "$tmp"
    fi

    if _np_is_self_script "$dest"; then
        chmod +x "$dest"
        ln -sf "$dest" /usr/local/bin/geto
        ln -sf "$dest" /usr/local/bin/np
        ln -sf "$dest" /usr/local/bin/nodeprotocol
    else
        warn "未能写入 geto（本地脚本为空且下载失败），请重新执行安装命令"
    fi
}

enable_bbr() {
    mkdir -p /etc/sysctl.d
    if sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1; then
        printf 'net.ipv4.tcp_congestion_control=bbr\n' > /etc/sysctl.d/99-bbr.conf
        ok "BBR 已启用"
    else
        printf 'net.ipv4.tcp_congestion_control=bbr\n' > /etc/sysctl.d/99-bbr.conf
        warn "当前内核可能不支持 BBR，已写入 /etc/sysctl.d/99-bbr.conf"
    fi
}

# 稳定性 / 低延迟 / 带宽：不改协议指纹。故意不用 TCP Fast Open，避免握手特征变化。
enable_net_tune() {
    mkdir -p /etc/sysctl.d
    cat > /etc/sysctl.d/99-nodeprotocol-net.conf <<'EOF'
net.core.default.qdisc=fq
net.ipv4.tcp_slow_start_after_idle=0
net.ipv4.tcp_mtu_probing=1
net.ipv4.tcp_tw_reuse=1
net.ipv4.tcp_fin_timeout=15
net.ipv4.tcp_keepalive_time=600
net.ipv4.tcp_keepalive_intvl=30
net.ipv4.tcp_keepalive_probes=3
net.ipv4.tcp_max_syn_backlog=8192
net.core.somaxconn=4096
net.core.netdev_max_backlog=16384
net.core.rmem_max=16777216
net.core.wmem_max=16777216
net.ipv4.tcp_rmem=4096 87380 16777216
net.ipv4.tcp_wmem=4096 65536 16777216
net.ipv4.tcp_notsent_lowat=16384
net.ipv4.ip_local_port_range=1024 65535
net.ipv4.conf.all.rp_filter=2
net.ipv4.conf.default.rp_filter=2
EOF
    sysctl -p /etc/sysctl.d/99-nodeprotocol-net.conf >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.all.rp_filter=2 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.default.rp_filter=2 >/dev/null 2>&1 || true
    local _rp
    for _rp in /proc/sys/net/ipv4/conf/*/rp_filter; do
        [[ -f "$_rp" ]] || continue
        echo 2 > "$_rp" 2>/dev/null || true
    done
    ok "已应用网络稳定性与延迟参数"
}

detect_hy2_bandwidth() {
    local iface speed
    iface="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
    speed="$(cat "/sys/class/net/${iface}/speed" 2>/dev/null || true)"
    if [[ "$speed" =~ ^[0-9]+$ ]] && (( speed >= 100 && speed <= 100000 )); then
        echo "${speed} mbps"
    else
        echo "1000 mbps"
    fi
}

install_speedtest_cli() {
    if command -v speedtest >/dev/null 2>&1 && speedtest --version 2>/dev/null | grep -qi ookla; then
        return 0
    fi
    local arch url tmp
    case "$(uname -m)" in
        x86_64) arch="x86_64" ;;
        aarch64|arm64) arch="aarch64" ;;
        *) warn "当前架构暂无官方 Speedtest CLI，跳过测速"; return 1 ;;
    esac
    url="https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-${arch}.tgz"
    tmp="$(mktemp -d)"
    if ! curl -fsSL --max-time 60 "$url" | tar -xz -C "$tmp"; then
        rm -rf "$tmp"
        warn "官方 Speedtest CLI 下载失败，跳过测速"
        return 1
    fi
    if [[ -x "$tmp/speedtest" ]]; then
        install -m 0755 "$tmp/speedtest" /usr/local/bin/speedtest
        rm -rf "$tmp"
        return 0
    fi
    rm -rf "$tmp"
    warn "官方 Speedtest CLI 安装失败，跳过测速"
    return 1
}

run_speedtest() {
    echo
    echo "正在测速，请稍候..."
    install_speedtest_cli || return 0
    local json
    json="$(speedtest --accept-license --accept-gdpr --format=json --progress=no 2>/dev/null)" || true
    if [[ -z "$json" ]]; then
        warn "测速失败，不影响节点使用"
        return 0
    fi
    local stmp
    stmp="$(mktemp)"
    printf '%s' "$json" > "$stmp"
    python3 - "$stmp" <<'PY'
# -*- coding: utf-8 -*-
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.stdout.buffer.write("测速失败\n".encode("utf-8"))
    sys.exit(0)

def mbps(b):
    try:
        return float(b) * 8.0 / 1e6
    except Exception:
        return 0.0

def wrap(color, text):
    return "\033[%sm%s\033[0m" % (color, text)

ping = (d.get("ping") or {})
down = mbps((d.get("download") or {}).get("bandwidth"))
up = mbps((d.get("upload") or {}).get("bandwidth"))
try:
    lat = float(ping.get("latency") or 0)
except Exception:
    lat = 0.0

if lat <= 80:
    lat_s = wrap("1;32", "%.1f 毫秒" % lat)
elif lat <= 180:
    lat_s = wrap("1;33", "%.1f 毫秒" % lat)
else:
    lat_s = wrap("1;31", "%.1f 毫秒" % lat)

def speed_s(v):
    t = "%.2f Mbps/秒" % v
    if v >= 100:
        return wrap("1;32", t)
    if v >= 20:
        return wrap("1;33", t)
    return wrap("1;31", t)

out = "延迟    %s\n下载    %s\n上传    %s\n测速完成\n" % (lat_s, speed_s(down), speed_s(up))
sys.stdout.buffer.write(out.encode("utf-8"))
PY
    rm -f "$stmp"
}

get_public_ip() {
    if [[ -n "${PUBLIC_IP:-}" ]]; then
        echo "$PUBLIC_IP"
        return 0
    fi
    local ip="" src
    for src in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip https://ip.sb; do
        ip="$(curl -4 -fsS --max-time 6 "$src" 2>/dev/null | tr -d '[:space:]')"
        [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { PUBLIC_IP="$ip"; echo "$ip"; return 0; }
    done
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
    PUBLIC_IP="${ip:-127.0.0.1}"
    echo "$PUBLIC_IP"
}

is_public_ipv4() {
    local ip="$1" a b c d
    [[ "$ip" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || return 1
    a="${BASH_REMATCH[1]}"; b="${BASH_REMATCH[2]}"; c="${BASH_REMATCH[3]}"; d="${BASH_REMATCH[4]}"
    (( a<=255 && b<=255 && c<=255 && d<=255 )) || return 1
    (( a==0 || a==10 || a==127 || a>=224 )) && return 1
    (( a==169 && b==254 )) && return 1
    (( a==192 && b==168 )) && return 1
    (( a==172 && b>=16 && b<=31 )) && return 1
    (( a==100 && b>=64 && b<=127 )) && return 1
    return 0
}

collect_public_ips() {
    local ip primary seen="" out=()
    primary="$(get_public_ip)"
    if is_public_ipv4 "$primary"; then
        out+=("$primary")
        seen="|$primary|"
    fi
    while read -r ip; do
        [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
        is_public_ipv4 "$ip" || continue
        [[ "$seen" == *"|$ip|"* ]] && continue
        out+=("$ip")
        seen="${seen}|$ip|"
    done < <(ip -4 -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1)
    if [[ ${#out[@]} -eq 0 ]]; then
        out+=("${primary:-127.0.0.1}")
    fi
    PUBLIC_IPS=("${out[@]}")
}

choose_install_ips() {
    local i c nips idx ch sel seen
    collect_public_ips
    INSTALL_IPS=()
    nips=${#PUBLIC_IPS[@]}
    if (( nips <= 1 )); then
        INSTALL_IPS=("${PUBLIC_IPS[@]}")
        return 0
    fi
    echo >&2
    echo -e "${BOLD}检测到多个公网 IP${NC}" >&2
    echo "请选择要安装的 IP（每个 IP 独立端口、独立密钥；同一协议不会在同一 IP 上重复安装）" >&2
    echo "  0) 全部IP安装" >&2
    i=1
    for ip in "${PUBLIC_IPS[@]}"; do
        echo "  $i) ${ip}" >&2
        i=$((i+1))
    done
    echo >&2
    echo "说明：" >&2
    echo "  直接回车或输入 0  = 全部 IP 都生成链接（输入1-2，就只安装第1个跟第2个，不生成第3个）" >&2
    while true; do
        read -rp "请输入数字 [0]: " c
        c="${c//[[:space:]]/}"
        if [[ -z "$c" || "$c" == "0" ]]; then
            INSTALL_IPS=("${PUBLIC_IPS[@]}")
            return 0
        fi
        local ok=1 tokens t a b j
        sel=()
        seen="|"
        IFS=',' read -ra tokens <<< "$c"
        for t in "${tokens[@]}"; do
            if [[ "$t" =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]]; then
                a="${t%%-*}"
                b="${t##*-}"
                if (( a > b )); then warn "区间无效：$t"; ok=0; break; fi
                for ((j=a; j<=b; j++)); do
                    if ! (( j >= 1 && j <= nips )); then
                        warn "没有第 ${j} 个 IP"
                        ok=0
                        break
                    fi
                    [[ "$seen" == *"|$j|"* ]] && continue
                    sel+=("${PUBLIC_IPS[$((j-1))]}")
                    seen="${seen}${j}|"
                done
                [[ "$ok" == 1 ]] || break
            elif [[ "$t" =~ ^[1-9][0-9]*$ ]]; then
                if ! (( t >= 1 && t <= nips )); then
                    warn "没有第 ${t} 个 IP"
                    ok=0
                    break
                fi
                [[ "$seen" == *"|$t|"* ]] && continue
                sel+=("${PUBLIC_IPS[$((t-1))]}")
                seen="${seen}${t}|"
            else
                warn "请输入 0、序号或区间，例如 1-2 或 1,3"
                ok=0
                break
            fi
        done
        if [[ "$ok" != 1 || ${#sel[@]} -eq 0 ]]; then
            continue
        fi
        INSTALL_IPS=("${sel[@]}")
        echo "已选择：${INSTALL_IPS[*]}" >&2
        return 0
    done
}

ip_to_tag() {
    printf '%s-%s' "$1" "$(printf '%s' "$2" | tr '.' '-')"
}

np_proto_tag() {
    local prefix="$1" ip="$2"
    if (( ${#PUBLIC_IPS[@]} > 1 )); then
        ip_to_tag "$prefix" "$ip"
    else
        printf '%s' "$prefix"
    fi
}

np_listen_addr() {
    local ip="$1"
    if (( ${#PUBLIC_IPS[@]} > 1 )); then
        printf '%s' "$ip"
    else
        printf '%s' "0.0.0.0"
    fi
}

filter_install_ips() {
    local prefix="$1" ip tag kept=()
    if (( ${#PUBLIC_IPS[@]} > 1 )) && meta_exists "$prefix"; then
        warn "检测到旧版整机节点（多 IP 共用同一端口）。请先到菜单 9 卸载后再按 IP 分别安装。"
        return 1
    fi
    for ip in "${INSTALL_IPS[@]}"; do
        tag="$(np_proto_tag "$prefix" "$ip")"
        if meta_exists "$tag"; then
            warn "${ip} 已安装该协议，跳过"
        else
            kept+=("$ip")
        fi
    done
    INSTALL_IPS=("${kept[@]}")
    if (( ${#INSTALL_IPS[@]} == 0 )); then
        warn "所选 IP 都已安装该协议"
        return 1
    fi
    return 0
}

print_nodes_with_sep() {
    local n=$# t
    if (( n > 1 )); then
        for t in "$@"; do
            echo
            echo "---------------------"
            print_node "$t"
        done
        echo
        echo "---------------------"
    elif (( n == 1 )); then
        print_node "$1"
    fi
}

open_firewall() {
    local port="$1" proto="${2:-tcp}"
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi active; then
        ufw allow "${port}/${proto}" >/dev/null 2>&1 || true
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -qi running; then
        firewall-cmd --add-port="${port}/${proto}" >/dev/null 2>&1 || true
        firewall-cmd --permanent --add-port="${port}/${proto}" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi
    if command -v iptables >/dev/null 2>&1; then
        iptables -C INPUT -p "$proto" --dport "$port" -j ACCEPT >/dev/null 2>&1 || \
            iptables -I INPUT -p "$proto" --dport "$port" -j ACCEPT >/dev/null 2>&1 || true
    fi
    if command -v semanage >/dev/null 2>&1; then
        semanage port -a -t http_port_t -p "$proto" "$port" >/dev/null 2>&1 || \
        semanage port -m -t http_port_t -p "$proto" "$port" >/dev/null 2>&1 || true
    fi
}

close_firewall() {
    local port="$1" proto="${2:-tcp}"
    command -v ufw >/dev/null 2>&1 && ufw delete allow "${port}/${proto}" >/dev/null 2>&1 || true
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -qi running; then
        firewall-cmd --permanent --remove-port="${port}/${proto}" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi
    command -v iptables >/dev/null 2>&1 && iptables -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true
}

choose_mode() {
    echo >&2
    echo -e "${BOLD}安装模式${NC}" >&2
    echo "  1) 小白全自动（推荐）" >&2
    echo "  2) 自定义配置" >&2
    local c
    read -rp "请选择 [1]: " c
    [[ "${c:-1}" == "2" ]] && echo custom || echo auto
}

pick_stable_port() {
    rand_port
}

choose_tcp_port() {
    local preferred="$1" mode="$2" p
    if [[ "$mode" == "auto" ]]; then
        pick_stable_port
        return
    fi
    while true; do
        p="$(ask "请输入 TCP 端口" "${preferred:-}")"
        if ! valid_port "$p"; then warn "端口不合法（1-65535，不要用 22）"; continue; fi
        if port_taken "$p"; then warn "端口 $p 已被占用"; continue; fi
        echo "$p"; return
    done
}

choose_udp_port() {
    local preferred="$1" mode="$2" p
    if [[ "$mode" == "auto" ]]; then
        pick_stable_port
        return
    fi
    while true; do
        p="$(ask "请输入 UDP 端口" "${preferred:-}")"
        if ! valid_port "$p"; then warn "端口不合法"; continue; fi
        if port_taken "$p"; then warn "端口 $p 已被占用"; continue; fi
        echo "$p"; return
    done
}


pick_random_host() { pick_stable_host "$@"; }

pick_stable_host() {
    local given="${1-}"
    if [[ -n "$given" ]]; then
        printf '%s\n' "$given" | sed 's#^https\?://##; s#[/:].*##'
        return
    fi
    python3 - <<'PY'
import base64
import ipaddress
import re
import shutil
import socket
import ssl
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

# Same default candidate list as 3x-ui's live Reality scanner.
SCAN_CANDIDATES = [
    "www.cloudflare.com",
    "www.microsoft.com",
    "www.amazon.com",
    "aws.amazon.com",
    "www.samsung.com",
    "www.nvidia.com",
    "www.amd.com",
    "www.intel.com",
    "www.sony.com",
    "dl.google.com",
]

# Reality copies one handshake message into an 8192-byte buffer. Microsoft's
# certificate record is larger than that, so a passed TLS probe still cannot
# finish the proxy handshake.
REALITY_CERT_LIMIT = 7800
SCAN_TIMEOUT = 8


def clean_host(given):
    s = (given or "").strip()
    s = s.replace("https://", "").replace("http://", "")
    return s.split("/")[0].split(":")[0]


def _microsoft_host(host):
    host = (host or "").lower().rstrip(".")
    return host == "microsoft.com" or host.endswith(".microsoft.com")


def _private_target(host):
    try:
        infos = socket.getaddrinfo(host, 443, type=socket.SOCK_STREAM)
    except Exception:
        return False
    for info in infos:
        try:
            ip = ipaddress.ip_address(info[4][0])
        except Exception:
            continue
        if ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_reserved or ip.is_multicast:
            return True
    return False


def _chain_der_len(ssock, host, timeout):
    if hasattr(ssock, "get_unverified_chain"):
        try:
            chain = ssock.get_unverified_chain() or []
            total = 0
            for item in chain:
                if isinstance(item, (bytes, bytearray)):
                    total += len(item)
            if total:
                return total
        except Exception:
            pass
    if not shutil.which("openssl"):
        return None
    try:
        proc = subprocess.run(
            [
                "openssl", "s_client",
                "-connect", "%s:443" % host,
                "-servername", host,
                "-tls1_3",
                "-alpn", "h2",
                "-showcerts",
            ],
            input=b"",
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=timeout,
        )
    except Exception:
        return None
    text = (proc.stdout or b"").decode("latin1", "replace")
    total = 0
    for pem in re.findall(
        r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----",
        text,
        re.S,
    ):
        body = "".join(pem.splitlines()[1:-1])
        try:
            total += len(base64.b64decode(body))
        except Exception:
            continue
    return total or None


def _client_context(restrict_x25519):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = True
    ctx.verify_mode = ssl.CERT_REQUIRED
    ctx.load_default_certs()
    try:
        ctx.set_alpn_protocols(["h2", "http/1.1"])
    except Exception:
        return None
    try:
        ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    except Exception:
        return None
    if restrict_x25519:
        set_curve = False
        for name in ("X25519", "x25519"):
            try:
                ctx.set_ecdh_curve(name)
                set_curve = True
                break
            except Exception:
                continue
        if not set_curve:
            return None
    return ctx


def probe_reality_candidate(host, timeout=SCAN_TIMEOUT, restrict_x25519=True):
    host = clean_host(host)
    if not host or _microsoft_host(host) or _private_target(host):
        return None
    ctx = _client_context(restrict_x25519)
    if ctx is None:
        return None
    sock = None
    ssock = None
    try:
        started = time.perf_counter()
        sock = socket.create_connection((host, 443), timeout=timeout)
        sock.settimeout(timeout)
        ssock = ctx.wrap_socket(sock, server_hostname=host)
        version = ssock.version() or ""
        alpn = ssock.selected_alpn_protocol() or ""
        if "1.3" not in version or alpn != "h2":
            return None
        latency = int((time.perf_counter() - started) * 1000) or 1
        chain_len = _chain_der_len(ssock, host, timeout)
        if chain_len is not None and chain_len > REALITY_CERT_LIMIT:
            return None
        return latency
    except Exception:
        return None
    finally:
        if ssock is not None:
            try:
                ssock.close()
            except Exception:
                pass
        if sock is not None:
            try:
                sock.close()
            except Exception:
                pass


def _scan_best(restrict_x25519):
    scored = []
    workers = min(10, len(SCAN_CANDIDATES))
    with ThreadPoolExecutor(max_workers=workers) as pool:
        futures = {
            pool.submit(probe_reality_candidate, host, SCAN_TIMEOUT, restrict_x25519): idx
            for idx, host in enumerate(SCAN_CANDIDATES)
        }
        for fut in as_completed(futures):
            idx = futures[fut]
            try:
                latency = fut.result()
            except Exception:
                latency = None
            if latency:
                scored.append((latency, idx, SCAN_CANDIDATES[idx]))
    if not scored:
        return ""
    scored.sort()
    return scored[0][2]


def pick_stable_host(given=""):
    if given:
        return clean_host(given)
    host = ""
    try:
        host = _scan_best(True)
        if not host:
            host = _scan_best(False)
    except Exception:
        host = ""
    return host or "www.cloudflare.com"

print(pick_stable_host(''))
PY
}

urlenc() {
    python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"
}

b64() {
    python3 -c 'import sys,base64; print(base64.b64encode(sys.argv[1].encode()).decode().rstrip("="))' "$1"
}

print_qr() {
    local text="$1"
    if command -v qrencode >/dev/null 2>&1; then
        echo -e "${BOLD}二维码${NC}"
        qrencode -t ANSIUTF8 "$text" 2>/dev/null || qrencode -t UTF8 "$text" 2>/dev/null || warn "二维码生成失败"
    else
        warn "未安装 qrencode，跳过二维码"
    fi
}

save_meta() {
    local tag="$1"
    local tmp="$META_DIR/.$tag.json.tmp"
    mkdir -p "$META_DIR"
    cat > "$tmp"
    python3 -c 'import json,sys; json.load(open(sys.argv[1],encoding="utf-8"))' "$tmp" \
        || { rm -f "$tmp"; die "内部配置 JSON 无效"; }
    mv -f "$tmp" "$META_DIR/$tag.json"
}

load_meta() {
    PYTHONIOENCODING=utf-8 python3 -c 'import json,sys
v=json.load(open(sys.argv[1],encoding="utf-8")).get(sys.argv[2],"")
if v is None:
    v=""
sys.stdout.buffer.write((str(v)+"\n").encode("utf-8"))
' "$1" "$2" 2>/dev/null || true
}

# ---------------- Xray ----------------
install_core() (
    local installer
    installer="$(mktemp)" || exit 1
    trap 'rm -f "$installer"' EXIT
    curl -fsS --connect-timeout 15 --max-time 30 -o "$installer" https://v4.gh-proxy.org/https://github.com/liangyoufeng/vinstall/blob/main/cores-install.sh &&
        bash "$installer" "$1"
)

xray_pin_ok() {
    [[ -x "$XRAY_BIN" ]] || return 1
    local ver
    ver="$("$XRAY_BIN" version 2>/dev/null | head -n1)"
    [[ "$ver" == *"${XRAY_VERSION#v}"* ]]
}

ensure_xray_logs() {
    local user group
    user="$(systemctl show xray.service -p User --value)" || return 1
    group="$(systemctl show xray.service -p Group --value)" || return 1
    user="${user:-root}"
    if [[ -z "$group" ]]; then group="$(id -gn "$user")" || return 1; fi
    mkdir -p /var/log/xray || return 1
    touch /var/log/xray/access.log /var/log/xray/error.log || return 1
    chown "$user:$group" /var/log/xray /var/log/xray/access.log /var/log/xray/error.log || return 1
    chmod 750 /var/log/xray || return 1
    chmod 640 /var/log/xray/access.log /var/log/xray/error.log
}

install_xray() {
    if ! xray_pin_ok || [[ ! -s /usr/local/share/xray/geoip.dat || ! -s /usr/local/share/xray/geosite.dat ]]; then
        install_core xray || die "Xray 安装失败，请查看上方具体错误"
    fi
    [[ -x "$XRAY_BIN" ]] || die "Xray 安装后未找到二进制"
    ensure_xray_logs || die "Xray 日志权限设置失败"
    ok "Xray 已就绪"
}

ensure_xray_base() {
    mkdir -p /usr/local/etc/xray /var/log/xray
    if [[ -f "$XRAY_CONF" ]]; then
        if python3 - "$XRAY_CONF" <<'PY' 2>/dev/null
import json,sys
json.load(open(sys.argv[1],encoding="utf-8"))
PY
        then
            patch_xray_privacy
            return 0
        fi
        warn "现有 Xray 配置损坏，将重建（会保留能解析的 inbound）"
    fi
    cat > "$XRAY_CONF" <<'EOF'
{
  "log": {
    "loglevel": "warning",
    "access": "/var/log/xray/access.log",
    "error": "/var/log/xray/error.log"
  },
  "dns": {
    "servers": [
      "1.1.1.1",
      "8.8.8.8",
      "https://1.1.1.1/dns-query",
      "https://8.8.8.8/dns-query"
    ],
    "queryStrategy": "UseIPv4"
  },
  "inbounds": [],
  "policy": {
    "levels": {
      "0": {
        "handshake": 8,
        "connIdle": 86400,
        "uplinkOnly": 8,
        "downlinkOnly": 8
      }
    }
  },
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": { "domainStrategy": "UseIPv4" }
    },
    { "tag": "block", "protocol": "blackhole" }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      { "type": "field", "ip": ["geoip:private"], "outboundTag": "block" }
    ]
  }
}
EOF
    patch_xray_privacy
}

patch_xray_privacy() {
    [[ -f "$XRAY_CONF" ]] || return 0
    python3 - "$XRAY_CONF" <<'PY'
import json,sys
path=sys.argv[1]
conf=json.load(open(path,encoding="utf-8"))
conf["dns"]={
  "servers": ["1.1.1.1","8.8.8.8","https://1.1.1.1/dns-query","https://8.8.8.8/dns-query"],
  "queryStrategy": "UseIPv4"
}
pol=conf.setdefault("policy", {})
pol["levels"]={"0":{"handshake":8,"connIdle":86400,"uplinkOnly":8,"downlinkOnly":8}}
for ib in conf.get("inbounds") or []:
    ss=ib.get("streamSettings") or {}
    so=ss.get("sockopt") or {}
    if "tcpKeepAliveIdle" in so:
        so.pop("tcpKeepAliveIdle", None)
        so.pop("tcpNoDelay", None)
        if so:
            ss["sockopt"]=so
        else:
            ss.pop("sockopt", None)
        ib["streamSettings"]=ss
    rs=ss.get("realitySettings")
    if isinstance(rs, dict):
        dest=rs.get("target") or rs.get("dest") or ""
        if dest:
            dest=str(dest)
            if ":" not in dest:
                dest=dest+":443"
            rs["target"]=dest
            rs["dest"]=dest
        for key in ("fingerprint","settings","password","publicKey","serverName","shortId","spiderX","mldsa65Verify","maxClientVer","maxTimediff","maxTimeDiff"):
            rs.pop(key, None)
        rs["show"]=False
        rs["xver"]=int(rs.get("xver") or 0)
        rs["minClientVer"]="0.0.0"
        sids=[str(x) for x in (rs.get("shortIds") or []) if str(x)]
        if not sids:
            sids=[""]
        rs["shortIds"]=sids
    if ss.get("network")=="xhttp":
        xs=ss.get("xhttpSettings") if isinstance(ss.get("xhttpSettings"), dict) else {}
        xs.setdefault("mode","auto")
        xs.setdefault("path","/")
        xs["host"]=""
        ss["xhttpSettings"]=xs
    if ss:
        ib["streamSettings"]=ss
conf["stats"]={}
conf["api"]={"tag":"api","services":["StatsService","HandlerService","RoutingService"]}
user_ibs=[i for i in (conf.get("inbounds") or []) if i.get("tag")!="api"]
user_ibs.insert(0, {
    "tag":"api","listen":"127.0.0.1","port":10085,
    "protocol":"dokodemo-door","settings":{"address":"127.0.0.1"},
})
conf["inbounds"]=user_ibs
outs=[]
has_direct=False
for ob in conf.get("outbounds") or []:
    if ob.get("tag")=="direct" or ob.get("protocol")=="freedom":
        if ob.get("tag")=="direct":
            has_direct=True
        st=ob.setdefault("settings", {}) or {}
        st["domainStrategy"]="UseIPv4"
        ob["settings"]=st
    outs.append(ob)
if not has_direct:
    outs.insert(0, {"tag":"direct","protocol":"freedom","settings":{"domainStrategy":"UseIPv4"}})
if not any(o.get("tag")=="api" for o in outs):
    outs.append({"tag":"api","protocol":"freedom"})
conf["outbounds"]=outs
rt=conf.setdefault("routing", {})
rt["domainStrategy"]="IPIfNonMatch"
rules=[r for r in (rt.get("rules") or []) if "api" not in (r.get("inboundTag") or [])]
if not any("geoip:private" in str(r.get("ip")) for r in rules):
    rules.insert(0, {"type":"field","ip":["geoip:private"],"outboundTag":"block"})
rules.insert(0, {"type":"field","inboundTag":["api"],"outboundTag":"api"})
rt["rules"]=rules
json.dump(conf, open(path,"w",encoding="utf-8"), ensure_ascii=False, indent=2)
PY
}

xray_bind_inbound_ip() {
    local tag="$1" ip="$2" out_tag
    [[ -n "$tag" && -n "$ip" ]] || return 0
    [[ "$ip" == "0.0.0.0" || "$ip" == "127.0.0.1" ]] && return 0
    (( ${#PUBLIC_IPS[@]} > 1 )) || return 0
    [[ -f "$XRAY_CONF" ]] || return 0
    python3 - "$XRAY_CONF" "$tag" "$ip" <<'PY'
import json,sys
path,tag,ip=sys.argv[1],sys.argv[2],sys.argv[3]
out_tag="direct-"+ip.replace(".","-")
conf=json.load(open(path,encoding="utf-8"))
ob={
  "tag": out_tag,
  "protocol": "freedom",
  "sendThrough": ip,
  "settings": {"domainStrategy": "UseIPv4"}
}
outs=[o for o in (conf.get("outbounds") or []) if o.get("tag")!=out_tag]
# 追加在 direct/block 之后，避免变成默认出站
outs.append(ob)
conf["outbounds"]=outs
rt=conf.setdefault("routing", {})
rules=[]
for r in (rt.get("rules") or []):
    tags=list(r.get("inboundTag") or [])
    if tag in tags and r.get("outboundTag","").startswith("direct-"):
        continue
    rules.append(r)
rule={"type":"field","ruleTag":"geto-"+tag,"inboundTag":[tag],"outboundTag":out_tag}
idx=0
for i,r in enumerate(rules):
    if "geoip:private" in str(r.get("ip") or []):
        idx=i+1
rules.insert(idx, rule)
rt["rules"]=rules
json.dump(conf, open(path,"w",encoding="utf-8"), ensure_ascii=False, indent=2)
PY
}

xray_remove_inbound() {
    local tag="$1"
    [[ -f "$XRAY_CONF" ]] || return 0
    python3 - "$XRAY_CONF" "$tag" <<'PY'
import json,sys
path,tag=sys.argv[1],sys.argv[2]
conf=json.load(open(path,encoding="utf-8"))
conf["inbounds"]=[i for i in conf.get("inbounds",[]) if i.get("tag")!=tag]
rt=conf.setdefault("routing", {})
drop_outs=set()
rules=[]
for r in (rt.get("rules") or []):
    tags=list(r.get("inboundTag") or [])
    if tag in tags:
        rest=[t for t in tags if t!=tag]
        ot=r.get("outboundTag") or ""
        if ot.startswith("direct-") and ot!="direct":
            drop_outs.add(ot)
        if rest:
            r=dict(r)
            r["inboundTag"]=rest
            rules.append(r)
        continue
    rules.append(r)
still=set()
for r in rules:
    ot=r.get("outboundTag") or ""
    if ot:
        still.add(ot)
drop_outs={x for x in drop_outs if x not in still}
keep=("direct","block")
conf["outbounds"]=[o for o in (conf.get("outbounds") or []) if o.get("tag") in keep or o.get("tag") not in drop_outs]
rt["rules"]=rules
json.dump(conf, open(path,"w",encoding="utf-8"), ensure_ascii=False, indent=2)
print(len([i for i in conf["inbounds"] if i.get("tag")!="api"]))
PY
}

xray_remove_relay() {
    local tag="$1" out_tag="${2:-}"
    [[ -f "$XRAY_CONF" ]] || return 0
    python3 - "$XRAY_CONF" "$tag" "$out_tag" <<'PY'
import json,sys
path,tag,out_tag=sys.argv[1],sys.argv[2],sys.argv[3]
conf=json.load(open(path,encoding="utf-8"))
conf["inbounds"]=[i for i in conf.get("inbounds",[]) if i.get("tag")!=tag]
if out_tag:
    conf["outbounds"]=[o for o in conf.get("outbounds",[]) if o.get("tag")!=out_tag]
rt=conf.setdefault("routing", {})
rules=[]
for r in rt.get("rules") or []:
    tags=r.get("inboundTag") or []
    if tag in tags:
        continue
    rules.append(r)
rt["rules"]=rules
json.dump(conf, open(path,"w",encoding="utf-8"), ensure_ascii=False, indent=2)
print(len([i for i in (conf.get("inbounds") or []) if i.get("tag")!="api"]))
PY
}

np_share() {
    python3 - "$@" <<'PY'
# -*- coding: utf-8 -*-
from __future__ import print_function
import base64, json, re, sys
try:
    from urllib.parse import urlparse, parse_qs, quote, unquote, urlencode
except ImportError:
    from urlparse import urlparse, parse_qs
    from urllib import quote, unquote, urlencode

def b64decode(s):
    s = (s or "").strip().replace("-", "+").replace("_", "/")
    s += "=" * ((4 - len(s) % 4) % 4)
    return base64.b64decode(s.encode("utf-8"))

def b64encode_str(s):
    return base64.b64encode(s.encode("utf-8")).decode("ascii")

def hostport(netloc):
    netloc = netloc or ""
    if netloc.startswith("["):
        m = re.match(r"^\[(.+)\]:(\d+)$", netloc)
        if m:
            return m.group(1), int(m.group(2))
        if netloc.startswith("[") and netloc.endswith("]"):
            return netloc[1:-1], None
    if ":" in netloc:
        h, p = netloc.rsplit(":", 1)
        if p.isdigit():
            return h, int(p)
    return netloc, None

def parse_ss(link):
    rest = link.split(":", 1)[1]
    if rest.startswith("//"):
        rest = rest[2:]
    name = ""
    if "#" in rest:
        rest, name = rest.split("#", 1)
        name = unquote(name)
    plugin = ""
    if "/?" in rest or "?" in rest:
        if "/?" in rest:
            rest, q = rest.split("/?", 1)
        else:
            rest, q = rest.split("?", 1)
        qs = parse_qs(q)
        plugin = (qs.get("plugin") or [""])[0]
    userinfo, host, port = "", "", None
    if "@" in rest:
        userinfo, hp = rest.rsplit("@", 1)
        host, port = hostport(hp)
        try:
            dec = b64decode(userinfo).decode("utf-8", "replace")
            if ":" in dec:
                userinfo = dec
        except Exception:
            userinfo = unquote(userinfo)
    else:
        try:
            dec = b64decode(rest).decode("utf-8", "replace")
        except Exception:
            dec = ""
        if "@" in dec:
            return parse_ss("ss://" + dec + (("#" + quote(name)) if name else ""))
        userinfo = dec
    method, password = "", ""
    if ":" in userinfo:
        method, password = userinfo.split(":", 1)
    return {
        "scheme": "ss", "host": host, "port": port, "method": method,
        "password": password, "name": name, "plugin": plugin,
        "user": "", "is_socks": False
    }

def parse_vmess(link):
    raw = link.split("://", 1)[1]
    if "#" in raw:
        raw = raw.split("#", 1)[0]
    obj = json.loads(b64decode(raw).decode("utf-8"))
    port = obj.get("port") or 0
    try:
        port = int(port)
    except Exception:
        port = 0
    return {
        "scheme": "vmess", "host": obj.get("add") or "", "port": port,
        "uuid": obj.get("id") or "", "name": obj.get("ps") or "",
        "obj": obj, "user": "", "password": "", "is_socks": False
    }

def parse_generic(link):
    u = urlparse(link.strip())
    scheme = (u.scheme or "").lower()
    if scheme in ("hy2",):
        scheme = "hysteria2"
    user = unquote(u.username or "")
    password = unquote(u.password or "") if u.password is not None else ""
    host = u.hostname or ""
    port = u.port
    name = unquote(u.fragment or "")
    qs = parse_qs(u.query)
    params = {k: (v[0] if v else "") for k, v in qs.items()}
    is_socks = scheme in ("socks", "socks5", "socks5h", "socks4", "socks4a")
    return {
        "scheme": scheme, "host": host, "port": port, "user": user,
        "password": password, "name": name, "params": params,
        "is_socks": is_socks, "path": u.path or ""
    }

def parse(link):
    link = (link or "").strip().replace("\r", "").replace("\n", "")
    try:
        low = link.lower()
        if low.startswith("vmess://"):
            return parse_vmess(link)
        if low.startswith("ss://"):
            return parse_ss(link)
        return parse_generic(link)
    except Exception:
        return {"scheme": "", "host": "", "port": 0, "user": "", "password": "", "name": "", "is_socks": False}

def fmt_host(host, port):
    h = host or ""
    if ":" in h and not h.startswith("["):
        h = "[%s]" % h
    return "%s:%s" % (h, port)

def rewrite(link, new_host, new_port, new_name):
    info = parse(link)
    scheme = info["scheme"]
    new_port = int(new_port)
    if scheme == "vmess":
        obj = dict(info.get("obj") or {})
        obj["add"] = new_host
        obj["port"] = str(new_port)
        obj["ps"] = new_name
        return "vmess://" + b64encode_str(json.dumps(obj, separators=(",", ":"), ensure_ascii=False))
    if scheme == "ss":
        userinfo = "%s:%s" % (info.get("method") or "", info.get("password") or "")
        out = "ss://%s@%s" % (b64encode_str(userinfo).rstrip("="), fmt_host(new_host, new_port))
        if info.get("plugin"):
            out += "/?plugin=" + quote(info["plugin"], safe="")
        return out + "#" + quote(new_name)
    u = urlparse(link.strip().replace("\r", ""))
    auth = u.username or ""
    if u.password is not None:
        auth += ":" + (u.password or "")
    netloc = fmt_host(new_host, new_port)
    if auth:
        netloc = "%s@%s" % (auth, netloc)
    q = u.query
    path = u.path or ""
    if scheme in ("hysteria2", "hy2", "hysteria"):
        if not path:
            path = "/"
    return "%s://%s%s%s%s#%s" % (
        u.scheme, netloc, path,
        ("?" + q) if q else "",
        "",
        quote(new_name)
    )

def qbool(v):
    return str(v).lower() in ("1", "true", "yes", "on")

def clash_from_link(link, name, server, port):
    info = parse(link)
    scheme = info["scheme"]
    port = int(port)
    if scheme == "vmess":
        o = info.get("obj") or {}
        net = o.get("net") or "tcp"
        tls = o.get("tls") or ""
        lines = [
            "  - name: %s" % name,
            "    type: vmess",
            "    server: %s" % server,
            "    port: %s" % port,
            "    uuid: %s" % (o.get("id") or ""),
            "    alterId: %s" % (o.get("aid") or 0),
            "    cipher: %s" % (o.get("scy") or "auto"),
            "    udp: true",
            "    network: %s" % net,
        ]
        if tls and str(tls).lower() not in ("none", "off", "false", "0"):
            lines.append("    tls: true")
            if qbool(o.get("skip-cert-verify") or o.get("allowInsecure")):
                lines.append("    skip-cert-verify: true")
        if o.get("sni"):
            lines.append("    servername: %s" % o.get("sni"))
        if o.get("fp"):
            lines.append("    client-fingerprint: %s" % o.get("fp"))
        if tls == "reality" and o.get("pbk"):
            lines.append("    reality-opts:")
            lines.append("      public-key: %s" % o.get("pbk"))
            lines.append("      short-id: %s" % (o.get("sid") or ""))
        if net == "ws":
            lines.append("    ws-opts:")
            lines.append("      path: %s" % (o.get("path") or "/"))
            if o.get("host"):
                lines.append("      headers:")
                lines.append("        Host: %s" % o.get("host"))
        if net == "grpc":
            lines.append("    grpc-opts:")
            lines.append("      grpc-service-name: %s" % (o.get("path") or ""))
        return "\n".join(lines)
    if scheme == "ss":
        return "\n".join([
            "  - name: %s" % name,
            "    type: ss",
            "    server: %s" % server,
            "    port: %s" % port,
            "    cipher: %s" % (info.get("method") or ""),
            "    password: %s" % (info.get("password") or ""),
            "    udp: true",
        ])
    if scheme in ("hysteria2", "hy2"):
        p = info.get("params") or {}
        lines = [
            "  - name: %s" % name,
            "    type: hysteria2",
            "    server: %s" % server,
            "    port: %s" % port,
            "    password: %s" % (info.get("user") or info.get("password") or ""),
            "    skip-cert-verify: true",
        ]
        sni = p.get("sni") or p.get("peer") or ""
        if sni:
            lines.append("    sni: %s" % sni)
        obfs = p.get("obfs") or ""
        opw = p.get("obfs-password") or p.get("obfsPassword") or ""
        if obfs:
            lines.append("    obfs: %s" % obfs)
            if opw:
                lines.append("    obfs-password: %s" % opw)
        pin = p.get("pinSHA256") or p.get("pinsha256") or p.get("fingerprint") or ""
        if pin:
            h = pin.replace(":", "").replace(" ", "")
            if h and len(h) % 2 == 0:
                pin = ":".join(h[i:i + 2] for i in range(0, len(h), 2)).upper()
            lines.append("    fingerprint: %s" % pin)
        lines.append("    alpn:")
        lines.append("      - h3")
        return "\n".join(lines)
    if scheme == "trojan":
        p = info.get("params") or {}
        net = p.get("type") or "tcp"
        lines = [
            "  - name: %s" % name,
            "    type: trojan",
            "    server: %s" % server,
            "    port: %s" % port,
            "    password: %s" % (info.get("user") or info.get("password") or ""),
            "    udp: true",
            "    sni: %s" % (p.get("sni") or p.get("peer") or server),
            "    skip-cert-verify: %s" % ("true" if qbool(p.get("allowInsecure") or p.get("insecure")) else "false"),
        ]
        if net == "ws":
            lines.append("    network: ws")
            lines.append("    ws-opts:")
            lines.append("      path: %s" % (p.get("path") or "/"))
            if p.get("host"):
                lines.append("      headers:")
                lines.append("        Host: %s" % p.get("host"))
        return "\n".join(lines)
    if scheme == "vless":
        p = info.get("params") or {}
        net = p.get("type") or "tcp"
        sec = p.get("security") or "none"
        uuid = info.get("user") or ""
        lines = [
            "  - name: %s" % name,
            "    type: vless",
            "    server: %s" % server,
            "    port: %s" % port,
            "    uuid: %s" % uuid,
            "    network: %s" % net,
            "    udp: true",
        ]
        flow = p.get("flow") or ""
        if flow:
            lines.append("    flow: %s" % flow)
        if sec in ("tls", "reality"):
            lines.append("    tls: true")
            if p.get("sni"):
                lines.append("    servername: %s" % p.get("sni"))
            if p.get("fp"):
                lines.append("    client-fingerprint: %s" % p.get("fp"))
            if qbool(p.get("allowInsecure") or p.get("insecure")):
                lines.append("    skip-cert-verify: true")
        if sec == "reality":
            lines.append("    reality-opts:")
            lines.append("      public-key: %s" % (p.get("pbk") or ""))
            lines.append("      short-id: %s" % (p.get("sid") or ""))
        if net == "ws":
            lines.append("    ws-opts:")
            lines.append("      path: %s" % (p.get("path") or "/"))
            host = p.get("host") or p.get("sni") or ""
            if host:
                lines.append("      headers:")
                lines.append("        Host: %s" % host)
        if net == "grpc":
            lines.append("    grpc-opts:")
            lines.append("      grpc-service-name: %s" % (p.get("serviceName") or p.get("path") or ""))
        if net == "xhttp":
            lines.append("    xhttp-opts:")
            lines.append("      path: %s" % (p.get("path") or "/"))
            lines.append("      mode: %s" % (p.get("mode") or "auto"))
        return "\n".join(lines)
    return ""

cmd = sys.argv[1] if len(sys.argv) > 1 else ""
if cmd == "info":
    info = parse(sys.argv[2] if len(sys.argv) > 2 else "")
    out = {
        "scheme": info.get("scheme") or "",
        "host": info.get("host") or "",
        "port": info.get("port") or 0,
        "user": info.get("user") or "",
        "password": info.get("password") or "",
        "name": info.get("name") or "",
        "is_socks": bool(info.get("is_socks")),
    }
    sys.stdout.write(json.dumps(out, ensure_ascii=False))
elif cmd == "rewrite":
    sys.stdout.write(rewrite(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]))
elif cmd == "clash":
    sys.stdout.write(clash_from_link(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]))
else:
    sys.exit(2)
PY
}

xray_test_restart() {
    if ! "$XRAY_BIN" run -test -c "$XRAY_CONF" >/tmp/np-xray-test.log 2>&1 \
       && ! "$XRAY_BIN" -test -config "$XRAY_CONF" >/tmp/np-xray-test.log 2>&1; then
        err "Xray 配置校验失败："
        cat /tmp/np-xray-test.log >&2
        return 1
    fi
    systemctl enable xray >/dev/null 2>&1 || true
    systemctl restart xray
    sleep 1
    systemctl is-active --quiet xray || { journalctl -u xray -n 30 --no-pager; return 1; }
    ok "Xray 已运行"
}

xray_config_ok() {
    if "$XRAY_BIN" run -test -c "$XRAY_CONF" >/tmp/np-xray-test.log 2>&1 \
       || "$XRAY_BIN" -test -config "$XRAY_CONF" >/tmp/np-xray-test.log 2>&1; then
        return 0
    fi
    err "Xray 配置校验失败："
    cat /tmp/np-xray-test.log >&2
    return 1
}

xray_api_call() {
    local kind="$1" sub="$2" out rc text
    shift 2
    rc=0
    out="$("$XRAY_BIN" api "$sub" --server="127.0.0.1:${XRAY_API_PORT}" -timeout 8 "$@" 2>&1)" || rc=$?
    [[ "$rc" == "0" ]] && return 0
    text="$(printf '%s' "$out" | tr '[:upper:]' '[:lower:]')"
    if [[ "$kind" == "add" ]]; then
        [[ "$text" == *"existing tag"* || "$text" == *"already exist"* ]]
        return
    fi
    [[ "$text" == *"not found"* || "$text" == *"not exist"* ]]
}

xray_hot_add() {
    local tag="$1" dir failed=0
    dir="$(mktemp -d /tmp/np-xray.XXXXXX)"
    python3 - "$XRAY_CONF" "$tag" "$dir" <<'PY'
import json, os, sys
path, tag, dest = sys.argv[1], sys.argv[2], sys.argv[3]
conf = json.load(open(path, encoding="utf-8"))
inbound = next((i for i in (conf.get("inbounds") or []) if i.get("tag") == tag), None)
if not inbound:
    sys.exit(1)
json.dump({"inbounds": [inbound]}, open(os.path.join(dest, "ib.json"), "w", encoding="utf-8"))
rules = [r for r in ((conf.get("routing") or {}).get("rules") or []) if tag in (r.get("inboundTag") or [])]
outs = []
seen = set()
for r in rules:
    ot = r.get("outboundTag") or ""
    if not ot or ot in ("direct", "block", "api") or ot in seen:
        continue
    ob = next((o for o in (conf.get("outbounds") or []) if o.get("tag") == ot), None)
    if ob:
        outs.append(ob)
        seen.add(ot)
if outs:
    json.dump({"outbounds": outs}, open(os.path.join(dest, "ob.json"), "w", encoding="utf-8"))
if rules:
    json.dump({"routing": {"rules": rules}}, open(os.path.join(dest, "rule.json"), "w", encoding="utf-8"))
PY
    if [[ $? -ne 0 ]]; then
        rm -rf "$dir"
        return 1
    fi
    if [[ -f "$dir/ob.json" ]]; then
        xray_api_call add ado "$dir/ob.json" || failed=1
    fi
    if [[ -f "$dir/rule.json" ]]; then
        xray_api_call add adrules -append "$dir/rule.json" || failed=1
    fi
    xray_api_call add adi "$dir/ib.json" || failed=1
    rm -rf "$dir"
    return "$failed"
}

xray_apply_tag() {
    local tag="$1"
    xray_config_ok || return 1
    if ! systemctl is-active --quiet xray 2>/dev/null; then
        xray_test_restart
        return
    fi
    if xray_hot_add "$tag"; then
        ok "Xray 已热更新"
        return 0
    fi
    xray_test_restart
}

xray_apply_removed() {
    local tag="$1" out_tag="${2:-}" failed=0
    xray_config_ok || return 1
    if ! systemctl is-active --quiet xray 2>/dev/null; then
        xray_test_restart
        return
    fi
    xray_api_call remove rmi "$tag" || failed=1
    if [[ -n "$out_tag" ]]; then
        xray_api_call remove rmo "$out_tag" || failed=1
    fi
    if [[ "$failed" == "1" ]]; then
        xray_test_restart
        return
    fi
    ok "Xray 已热更新"
}

gen_reality_keys() {
    local out priv pub derived
    out="$("$XRAY_BIN" x25519 2>/dev/null)" || die "生成 Reality 密钥失败"
    priv="$(echo "$out" | awk -F': *' 'tolower($1) ~ /private/{gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2; exit}')"
    pub="$(echo "$out" | awk -F': *' 'tolower($1) ~ /public/{gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2; exit}')"
    [[ -z "$pub" ]] && pub="$(echo "$out" | awk -F': *' 'tolower($1) ~ /^password/{gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2; exit}')"
    if [[ -n "$priv" ]]; then
        derived="$("$XRAY_BIN" x25519 -i "$priv" 2>/dev/null)" || true
        if [[ -n "$derived" ]]; then
            pub="$(echo "$derived" | awk -F': *' 'tolower($1) ~ /public/{gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2; exit}')"
            [[ -z "$pub" ]] && pub="$(echo "$derived" | awk -F': *' 'tolower($1) ~ /^password/{gsub(/^[ \t]+|[ \t]+$/,"",$2); print $2; exit}')"
        fi
    fi
    [[ -n "$priv" && -n "$pub" ]] || die "解析 Reality 密钥失败: $out"
    REALITY_PRIV="$priv"
    REALITY_PUB="$pub"
}

gen_uuid() {
    if [[ -x "$XRAY_BIN" ]]; then
        "$XRAY_BIN" uuid 2>/dev/null && return
    fi
    cat /proc/sys/kernel/random/uuid
}

# ---------------- Hysteria2 ----------------
install_hy2_bin() {
    if [[ -x "$HY2_BIN" ]] || command -v hysteria >/dev/null 2>&1; then
        command -v hysteria >/dev/null 2>&1 && HY2_BIN="$(command -v hysteria)"
        ok "Hysteria2 已安装"
        return 0
    fi
    info "正在安装 Hysteria2"
    install_core hysteria || die "Hysteria2 安装失败"
    [[ -x "$HY2_BIN" ]] || die "Hysteria2 安装后未找到二进制"
    ok "Hysteria2 安装完成"
}

hy2_ensure_restart_policy() {
    local policy=$'[Service]\nRestart=on-failure\nRestartSec=3s'
    if [[ -f "$HY2_RESTART_DROP_IN" && "$(cat "$HY2_RESTART_DROP_IN")" == "$policy" ]]; then
        [[ "$(systemctl show -p NeedDaemonReload --value hysteria-server.service)" == "no" ]] && return 0
    else
        mkdir -p "${HY2_RESTART_DROP_IN%/*}" || return 1
        printf '%s\n' "$policy" > "$HY2_RESTART_DROP_IN" || return 1
    fi
    systemctl daemon-reload
}

hy2_restart() {
    hy2_ensure_restart_policy || die "无法配置 Hysteria2 自动重启"
    systemctl enable hysteria-server.service >/dev/null 2>&1 || true
    systemctl restart hysteria-server.service
    sleep 1
    if systemctl is-active --quiet hysteria-server.service; then
        ok "Hysteria2 已运行"
    else
        journalctl -u hysteria-server -n 40 --no-pager
        die "Hysteria2 启动失败"
    fi
}

hy2_start_tagged() {
    local tag="$1" conf="$2"
    if [[ "$tag" == "hysteria2" ]]; then
        if [[ "$conf" != "$HY2_CONF" ]]; then
            cp -f "$conf" "$HY2_CONF"
        fi
        hy2_restart
        return
    fi
    local unit="np-${tag}.service"
    cat > "/etc/systemd/system/${unit}" <<EOF
[Unit]
Description=NodeProtocol Hysteria2 ${tag}
After=network.target

[Service]
Type=simple
ExecStart=${HY2_BIN} server -c ${conf}
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$unit" >/dev/null 2>&1 || true
    systemctl restart "$unit"
    sleep 1
    if systemctl is-active --quiet "$unit"; then
        ok "Hysteria2 ${tag} 已运行"
    else
        journalctl -u "$unit" -n 40 --no-pager
        die "Hysteria2 启动失败"
    fi
}

hy2_stop_tagged() {
    local tag="$1"
    if [[ "$tag" == "hysteria2" ]]; then
        systemctl stop hysteria-server >/dev/null 2>&1 || true
        systemctl disable hysteria-server >/dev/null 2>&1 || true
        rm -f "$HY2_CONF" /etc/hysteria/server.crt /etc/hysteria/server.key
        return
    fi
    local unit="np-${tag}.service"
    systemctl stop "$unit" >/dev/null 2>&1 || true
    systemctl disable "$unit" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/${unit}"
    rm -f "/etc/hysteria/${tag}.yaml" "/etc/hysteria/${tag}.crt" "/etc/hysteria/${tag}.key"
    systemctl daemon-reload >/dev/null 2>&1 || true
}

make_selfsigned() {
    local cn="$1" crt="$2" key="$3"
    mkdir -p "$(dirname "$crt")"
    if openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
        -keyout "$key" -out "$crt" -subj "/CN=${cn}" \
        -addext "subjectAltName=DNS:${cn}" -days 3650 >/dev/null 2>&1; then
        return 0
    fi
    openssl req -x509 -nodes -newkey rsa:2048 -keyout "$key" -out "$crt" \
        -subj "/CN=${cn}" -days 3650 >/dev/null 2>&1 || die "生成自签证书失败"
}

hy2_cert_pin() {
    local crt="$1"
    [[ -f "$crt" ]] || return 0
    openssl x509 -noout -fingerprint -sha256 -in "$crt" 2>/dev/null | awk -F= '{print $2}' | tr -d '[:space:]'
}

hy2_pin_hex() {
    printf '%s' "${1//:/}" | tr 'A-F' 'a-f'
}

hy2_pin_for_tag() {
    local tag="$1" f="$META_DIR/$tag.json" pin crt
    pin="$(load_meta "$f" pin)"
    if [[ -z "$pin" ]]; then
        if [[ "$tag" == "hysteria2" ]]; then
            crt="/etc/hysteria/server.crt"
        else
            crt="/etc/hysteria/${tag}.crt"
        fi
        pin="$(hy2_cert_pin "$crt")"
    fi
    printf '%s' "$pin"
}

# ---------------- 输出 ----------------
print_node() {
    local tag="$1"
    local f="$META_DIR/$tag.json"
    [[ -f "$f" ]] || { warn "没有找到 $tag"; return 1; }

    local proto server port share clash_name
    proto="$(load_meta "$f" protocol)"
    server="$(load_meta "$f" server)"
    port="$(load_meta "$f" port)"
    share="$(build_share "$tag")"
    clash_name="$(load_meta "$f" name)"

    echo
    echo -e "${BOLD}========== ${proto}信息 ==========${NC}"
    echo
    print_qr "$share"
    echo
    if [[ "$tag" == socks5* || "$tag" == http* ]]; then
        echo -e "${GREEN}+--------------------------------------------+${NC}"
        echo -e "${GREEN}| 名称   : ${clash_name}${NC}"
        echo -e "${GREEN}| 服务器 : ${server}${NC}"
        echo -e "${GREEN}| 端口   : ${port}${NC}"
        echo -e "${GREEN}| 用户   : $(load_meta "$f" user)${NC}"
        echo -e "${GREEN}| 密码   : $(load_meta "$f" password)${NC}"
        echo -e "${GREEN}+--------------------------------------------+${NC}"
        echo
    fi
    echo -e "${BOLD}分享链接${NC}"
    echo -e "${GREEN}${share}${NC}"
    echo
    echo -e "${BOLD}Clash Meta 一键导入${NC}"
    mkdir -p "$CLASH_DIR"
    NP_SERVER="$server" write_clash_yaml "$CLASH_DIR/$tag.yaml" "$tag"
    NP_SERVER="$server" print_clash_import "$tag" "$clash_name"
}

write_clash_yaml() {
    local out="$1"
    shift
    python3 - "$out" "$@" <<'PY'
import json, os, sys
out = sys.argv[1]
tags = sys.argv[2:]
items = []
names = []
for tag in tags:
    path = os.path.join("/usr/local/nodeprotocol/meta", tag + ".json")
    m = json.load(open(path, encoding="utf-8"))
    servers = m.get("servers") if isinstance(m.get("servers"), list) else []
    servers = [x for x in servers if x]
    if not servers and m.get("server"):
        servers = [m.get("server")]
    one = os.environ.get("NP_SERVER") or ""
    if one:
        servers = [one]
    if not servers:
        continue
    port = int(m.get("port") or 0)
    base_name = m.get("name", tag)
    kind = m.get("kind") or ""
    if m.get("clash_item") and kind not in ("socks-vless",) and not (
        tag.startswith("vless-xhttp") or tag.startswith("vless-reality")
        or tag.startswith("vmess-ws")
        or tag.startswith("hysteria2")
        or tag.startswith("ss2022") or tag.startswith("http") or tag.startswith("socks5")
    ):
        names.append(base_name)
        items.append(m.get("clash_item"))
        continue
    for server in servers:
        name = base_name if len(servers) == 1 else ("%s-%s" % (base_name, server))
        block = ""
        if tag.startswith("vless-xhttp"):
            block = f"""  - name: {name}
    type: vless
    server: {server}
    port: {port}
    uuid: {m['uuid']}
    network: xhttp
    tls: true
    udp: true
    servername: {m['sni']}
    client-fingerprint: {m['fp']}
    reality-opts:
      public-key: {m['pbk']}
      short-id: {m['sid']}
    xhttp-opts:
      path: {m['path']}
      mode: auto"""
        elif tag.startswith("vless-reality") or kind == "socks-vless":
            block = f"""  - name: {name}
    type: vless
    server: {server}
    port: {port}
    uuid: {m['uuid']}
    network: tcp
    tls: true
    udp: true
    flow: xtls-rprx-vision
    servername: {m['sni']}
    client-fingerprint: {m['fp']}
    reality-opts:
      public-key: {m['pbk']}
      short-id: {m['sid']}"""
        elif tag.startswith("vmess-ws"):
            host = m.get("host") or m.get("sni") or ""
            host_hdr = f"\n      headers:\n        Host: {host}" if host else ""
            block = f"""  - name: {name}
    type: vmess
    server: {server}
    port: {port}
    uuid: {m['uuid']}
    alterId: 0
    cipher: auto
    udp: true
    network: ws
    ws-opts:
      path: {m.get('path') or '/'}{host_hdr}"""
        elif tag.startswith("hysteria2"):
            import subprocess
            obfs = m.get("obfs") or ""
            pin = (m.get("pin") or "").strip()
            if not pin:
                crt = "/etc/hysteria/server.crt" if tag == "hysteria2" else "/etc/hysteria/%s.crt" % tag
                try:
                    out = subprocess.check_output(
                        ["openssl", "x509", "-noout", "-fingerprint", "-sha256", "-in", crt],
                        text=True, stderr=subprocess.DEVNULL,
                    )
                    pin = out.split("=", 1)[-1].strip()
                except Exception:
                    pin = ""
            extra = ""
            if obfs:
                extra += f"\n    obfs: salamander\n    obfs-password: {obfs}"
            if pin:
                extra += f"\n    fingerprint: {pin}"
            block = f"""  - name: {name}
    type: hysteria2
    server: {server}
    port: {port}
    password: {m['password']}
    sni: {m['sni']}
    skip-cert-verify: true{extra}
    alpn:
      - h3"""
        elif tag.startswith("ss2022"):
            block = f"""  - name: {name}
    type: ss
    server: {server}
    port: {port}
    cipher: {m['method']}
    password: {m['password']}
    udp: true"""
        elif tag.startswith("http"):
            block = f"""  - name: {name}
    type: http
    server: {server}
    port: {port}
    username: {m['user']}
    password: {m['password']}
    tls: false"""
        elif tag.startswith("socks5"):
            block = f"""  - name: {name}
    type: socks5
    server: {server}
    port: {port}
    username: {m['user']}
    password: {m['password']}
    udp: true"""
        else:
            continue
        items.append(block)
        names.append(name)
proxy_list = "\n".join("      - %s" % n for n in names)
body = """mixed-port: 7890
allow-lan: false
bind-address: '*'
mode: rule
log-level: warning
ipv6: false
unified-delay: true
tcp-concurrent: true
find-process-mode: strict

dns:
  enable: true
  listen: 0.0.0.0:1053
  ipv6: false
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  use-hosts: true
  default-nameserver:
    - 8.8.8.8
    - 1.1.1.1
  nameserver:
    - https://1.1.1.1/dns-query
    - https://8.8.8.8/dns-query
  fallback:
    - https://dns.google/dns-query
    - tls://1.1.1.1:853
  fallback-filter:
    geoip: true
    geoip-code: CN
    ipcidr:
      - 240.0.0.0/4
  fake-ip-filter:
    - '*.lan'
    - '*.local'
    - localhost
    - time.*.com
    - ntp.*.com
    - '+.market.xiaomi.com'

tun:
  enable: true
  stack: mixed
  auto-route: true
  auto-detect-interface: true
  strict-route: true
  dns-hijack:
    - any:53
    - tcp://any:53

proxies:
""" + "\n".join(items) + """
proxy-groups:
  - name: PROXY
    type: select
    proxies:
""" + proxy_list + """
rules:
  - GEOSITE,private,DIRECT
  - GEOIP,private,DIRECT,no-resolve
  - MATCH,PROXY
"""
open(out, "w", encoding="utf-8").write(body)
PY
}

ensure_clash_sub() {
    mkdir -p "$CLASH_DIR" "$NODE_HOME"
    local subj="$NODE_HOME/sub.json" py="$NODE_HOME/clash_sub.py" port token
    if [[ -f "$subj" ]]; then
        port="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1],encoding="utf-8")).get("port",""))' "$subj" 2>/dev/null || true)"
        token="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1],encoding="utf-8")).get("token",""))' "$subj" 2>/dev/null || true)"
    fi
    if [[ -z "$port" || -z "$token" ]]; then
        port="$(rand_port)"
        token="$(rand_alnum 20)"
        python3 - "$subj" "$port" "$token" <<'PY'
import json,sys
json.dump({"port": sys.argv[2], "token": sys.argv[3]}, open(sys.argv[1],"w",encoding="utf-8"))
PY
    fi
    cat > "$py" <<'PY'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
from http.server import BaseHTTPRequestHandler, HTTPServer
import json, os, re
CONF = "/usr/local/nodeprotocol/sub.json"
DIR = "/usr/local/nodeprotocol/clash"

class H(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_GET(self):
        try:
            c = json.load(open(CONF, encoding="utf-8"))
        except Exception:
            self.send_error(500)
            return
        token = str(c.get("token") or "")
        path = self.path.split("?", 1)[0].strip("/")
        parts = [p for p in path.split("/") if p]
        if not token or not parts or parts[0] != token:
            self.send_error(404)
            return
        name = "all.yaml"
        if len(parts) >= 2:
            name = parts[1]
            if not name.endswith(".yaml"):
                name += ".yaml"
        if not re.match(r"^[\w.-]+$", name):
            self.send_error(404)
            return
        fp = os.path.join(DIR, name)
        if not os.path.isfile(fp):
            self.send_error(404)
            return
        data = open(fp, "rb").read()
        self.send_response(200)
        self.send_header("Content-Type", "text/yaml; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

if __name__ == "__main__":
    c = json.load(open(CONF, encoding="utf-8"))
    HTTPServer(("0.0.0.0", int(c["port"])), H).serve_forever()
PY
    chmod +x "$py"
    local pybin
    pybin="$(command -v python3)"
    cat > /etc/systemd/system/np-clash-sub.service <<EOF
[Unit]
Description=NodeProtocol Clash subscription
After=network.target
[Service]
Type=simple
ExecStart=${pybin} ${py}
Restart=always
RestartSec=2
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable np-clash-sub >/dev/null 2>&1 || true
    systemctl restart np-clash-sub >/dev/null 2>&1 || true
    open_firewall "$port" tcp
    if systemctl is-active --quiet np-clash-sub; then
        return 0
    fi
    return 1
}

print_clash_import() {
    local file_tag="$1" disp_name="${2:-$1}"
    local subj="$NODE_HOME/sub.json" ip port token url click
    if ! ensure_clash_sub; then
        echo -e "配置文件: ${CLASH_DIR}/${file_tag}.yaml"
        warn "订阅服务未启动，请把该文件复制到 Clash Meta 导入"
        return 0
    fi
    ip="${NP_SERVER:-$(get_public_ip)}"
    port="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1],encoding="utf-8"))["port"])' "$subj")"
    token="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1],encoding="utf-8"))["token"])' "$subj")"
    url="http://${ip}:${port}/${token}/${file_tag}.yaml"
    click="clash://install-config?url=$(urlenc "$url")&name=$(urlenc "$disp_name")"
    echo "Clash Meta / Clash Verge：新建配置 → 从 URL 导入，粘贴下面链接"
    echo -e "${GREEN}${url}${NC}"
    echo "或把下面整段粘贴到浏览器 / Clash 导入："
    echo -e "${GREEN}${click}${NC}"
    echo "若打不开，请在云安全组放行 TCP ${port}"
}

print_clash_import_all() {
    local subj="$NODE_HOME/sub.json" ip port token url click
    if ! ensure_clash_sub; then
        echo -e "配置文件: ${CLASH_DIR}/all.yaml"
        warn "订阅服务未启动，请把该文件复制到 Clash Meta 导入"
        return 0
    fi
    ip="$(get_public_ip)"
    port="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1],encoding="utf-8"))["port"])' "$subj")"
    token="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1],encoding="utf-8"))["token"])' "$subj")"
    url="http://${ip}:${port}/${token}/all.yaml"
    click="clash://install-config?url=$(urlenc "$url")&name=$(urlenc "Geto-All")"
    echo
    echo -e "${CYAN}+--------------------------------------------+${NC}"
    echo -e "${CYAN}| Clash Meta 全部节点一键导入${NC}"
    echo -e "${CYAN}|${NC}"
    echo -e "${CYAN}| 从 URL 导入，粘贴下面链接${NC}"
    echo -e "${CYAN}| ${GREEN}${url}${NC}"
    echo -e "${CYAN}| 或粘贴到浏览器 / Clash：${NC}"
    echo -e "${CYAN}| ${GREEN}${click}${NC}"
    echo -e "${CYAN}| 若打不开，请在云安全组放行 TCP ${port}${NC}"
    echo -e "${CYAN}+--------------------------------------------+${NC}"
    echo
}

build_share() {
    local tag="$1" f="$META_DIR/$tag.json"
    local server port uuid sni pbk sid fp path flow name password method user
    server="$(load_meta "$f" server)"; port="$(load_meta "$f" port)"
    [[ -n "${NP_SERVER:-}" ]] && server="$NP_SERVER"
    name="$(load_meta "$f" name)"
    case "$tag" in
        vless-xhttp*)
            uuid="$(load_meta "$f" uuid)"; sni="$(load_meta "$f" sni)"
            pbk="$(load_meta "$f" pbk)"; sid="$(load_meta "$f" sid)"; fp="$(load_meta "$f" fp)"
            path="$(load_meta "$f" path)"
            local spx; spx="$(load_meta "$f" spx)"
            echo "vless://${uuid}@${server}:${port}?encryption=none&security=reality&sni=$(urlenc "$sni")&fp=${fp}&pbk=$(urlenc "$pbk")&sid=${sid}&type=xhttp&path=$(urlenc "$path")&host=&mode=auto&spx=$(urlenc "${spx:-/}")#$(urlenc "$name")"
            ;;
        vless-reality*)
            uuid="$(load_meta "$f" uuid)"; sni="$(load_meta "$f" sni)"
            pbk="$(load_meta "$f" pbk)"; sid="$(load_meta "$f" sid)"; fp="$(load_meta "$f" fp)"
            local spx; spx="$(load_meta "$f" spx)"
            echo "vless://${uuid}@${server}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$(urlenc "$sni")&fp=${fp}&pbk=$(urlenc "$pbk")&sid=${sid}&type=tcp&headerType=none&spx=$(urlenc "${spx:-/}")#$(urlenc "$name")"
            ;;
        hysteria2*)
            password="$(load_meta "$f" password)"; sni="$(load_meta "$f" sni)"
            local obfs pin pinhex extra=""
            obfs="$(load_meta "$f" obfs)"
            pin="$(hy2_pin_for_tag "$tag")"
            pinhex="$(hy2_pin_hex "$pin")"
            [[ -n "$obfs" ]] && extra="${extra}&obfs=salamander&obfs-password=$(urlenc "$obfs")"
            [[ -n "$pinhex" ]] && extra="${extra}&pinSHA256=$(urlenc "$pinhex")"
            echo "hysteria2://${password}@${server}:${port}/?insecure=1&sni=$(urlenc "$sni")${extra}#$(urlenc "$name")"
            ;;
        vmess-ws*)
            uuid="$(load_meta "$f" uuid)"
            path="$(load_meta "$f" path)"
            local host; host="$(load_meta "$f" host)"
            [[ -n "$host" ]] || host="$(load_meta "$f" sni)"
            PYTHONIOENCODING=utf-8 python3 - "$uuid" "$server" "$port" "$name" "$host" "$path" <<'PY'
import json,base64,sys
uuid,server,port,name,host,path=sys.argv[1:7]
obj={
  "v":"2","ps":name,"add":server,"port":str(port),"id":uuid,
  "aid":"0","scy":"auto","net":"ws","type":"none","host":host,
  "path":path or "/","tls":"none"
}
sys.stdout.buffer.write(("vmess://"+base64.b64encode(json.dumps(obj,separators=(",",":"),ensure_ascii=False).encode("utf-8")).decode("ascii")+"\n").encode("utf-8"))
PY
            ;;
        ss2022*)
            method="$(load_meta "$f" method)"; password="$(load_meta "$f" password)"
            echo "ss://$(b64 "${method}:${password}")@${server}:${port}#$(urlenc "$name")"
            ;;
        http*)
            user="$(load_meta "$f" user)"; password="$(load_meta "$f" password)"
            echo "http://${user}:${password}@${server}:${port}#$(urlenc "$name")"
            ;;
        socks5*)
            user="$(load_meta "$f" user)"; password="$(load_meta "$f" password)"
            echo "socks5://${user}:${password}@${server}:${port}#$(urlenc "$name")"
            ;;
        *)
            local kind
            kind="$(load_meta "$f" kind)"
            if [[ "$kind" == "socks-vless" ]]; then
                uuid="$(load_meta "$f" uuid)"; sni="$(load_meta "$f" sni)"
                pbk="$(load_meta "$f" pbk)"; sid="$(load_meta "$f" sid)"; fp="$(load_meta "$f" fp)"
                local spx; spx="$(load_meta "$f" spx)"
                echo "vless://${uuid}@${server}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$(urlenc "$sni")&fp=${fp}&pbk=$(urlenc "$pbk")&sid=${sid}&type=tcp&headerType=none&spx=$(urlenc "${spx:-/}")#$(urlenc "$name")"
            elif [[ "$kind" == "dokodemo" ]]; then
                load_meta "$f" client_share | tr -d '\n'
                echo
            fi
            ;;
    esac
}

list_installed_tags() {
    local t f
    shopt -s nullglob
    for t in vless-reality vless-xhttp hysteria2 ss2022 http socks5 vmess-ws vmess-reality; do
        meta_exists "$t" && echo "$t"
        for f in "$META_DIR"/${t}-*.json; do
            [[ -f "$f" ]] && basename "$f" .json
        done
    done
    for f in "$META_DIR"/relay-*.json; do
        [[ -f "$f" ]] || continue
        basename "$f" .json
    done
}

prepare_common() {
    persist_self
    install_deps
    enable_bbr
    enable_net_tune
}

install_vless_reality() {
    local mode dest_in dest sni fp spx ip tag port uuid sid listen name
    local done_tags=() first=1
    choose_install_ips || return 1
    filter_install_ips vless-reality || return 1
    mode="$(choose_mode)"
    prepare_common || return 1
    install_xray
    ensure_xray_base

    dest_in=""
    [[ "$mode" == "custom" ]] && dest_in="$(ask "伪装域名（留空则自动扫描）" "")"
    dest="$(pick_random_host "$dest_in")"
    sni="$dest"
    [[ "$mode" == "custom" ]] && sni="$(ask "SNI / serverName" "$sni")"
    [[ -n "$dest" && -n "$sni" ]] || { err "伪装域名不能为空"; return 1; }
    fp="$(rand_fp)"
    [[ "$mode" == "custom" ]] && fp="$(ask "客户端指纹 chrome/firefox/safari/ios/edge" "$fp")"
    spx="$(rand_path)"

    for ip in "${INSTALL_IPS[@]}"; do
        tag="$(np_proto_tag vless-reality "$ip")"
        listen="$(np_listen_addr "$ip")"
        if [[ "$first" == 1 ]]; then
            port="$(choose_tcp_port "" "$mode")"
            first=0
        else
            port="$(choose_tcp_port "" auto)"
        fi
        uuid="$(gen_uuid)"
        sid="$(rand_hex 8)"
        gen_reality_keys
        info "写入 Xray inbound（${ip}:${port}）..."
        python3 - "$XRAY_CONF" "$tag" "$listen" "$port" "$uuid" "$dest" "$sni" "$REALITY_PRIV" "$sid" <<'PY'
import json,sys
path,tag,listen=sys.argv[1],sys.argv[2],sys.argv[3]
port=int(sys.argv[4]); uuid=sys.argv[5]; dest=sys.argv[6]; sni=sys.argv[7]
priv=sys.argv[8]; sid=sys.argv[9]
inbound={
  "tag": tag,
  "listen": listen,
  "port": port,
  "protocol": "vless",
  "settings": {
    "clients": [{"id": uuid, "flow": "xtls-rprx-vision"}],
    "decryption": "none"
  },
  "streamSettings": {
    "network": "tcp",
    "security": "reality",
    "realitySettings": {
      "show": False,
      "dest": dest+":443",
      "target": dest+":443",
      "xver": 0,
      "serverNames": [sni],
      "privateKey": priv,
      "shortIds": [sid],
      "minClientVer": "0.0.0"
    },
    "tcpSettings": {"header": {"type": "none"}}
  },
  "sniffing": {"enabled": True, "destOverride": ["http","tls","quic"]}
}
conf=json.load(open(path,encoding="utf-8"))
conf["inbounds"]=[i for i in conf.get("inbounds",[]) if i.get("tag")!=tag]
conf["inbounds"].append(inbound)
json.dump(conf, open(path,"w",encoding="utf-8"), ensure_ascii=False, indent=2)
PY
        xray_bind_inbound_ip "${tag:-}" "${ip:-}"
        xray_apply_tag "$tag" || die "Xray 启动失败"
        open_firewall "$port" tcp
        name="Geto-Reality-${port}"
        save_meta "$tag" <<EOF
{
  "tag": "$tag",
  "protocol": "VLESS + TCP + Reality + Vision",
  "name": "$name",
  "server": "$ip",
  "port": "$port",
  "uuid": "$uuid",
  "sni": "$sni",
  "dest": "${dest}:443",
  "pbk": "$REALITY_PUB",
  "sid": "$sid",
  "fp": "$fp",
  "spx": "$spx",
  "priv": "$REALITY_PRIV"
}
EOF
        ok "安装完成 ${ip}:${port}  伪装站 ${dest}  SNI=${sni}"
        done_tags+=("$tag")
    done
    print_nodes_with_sep "${done_tags[@]}"
    run_speedtest
}

install_hysteria2() {
    local mode masq_in masq ip tag port password name bw conf crt key listen pin
    local done_tags=() first=1
    choose_install_ips || return 1
    filter_install_ips hysteria2 || return 1
    mode="$(choose_mode)"
    prepare_common || return 1
    install_hy2_bin

    masq_in=""
    [[ "$mode" == "custom" ]] && masq_in="$(ask "伪装站点（留空则自动扫描）" "")"
    masq="$(pick_random_host "$masq_in")"
    [[ -n "$masq" ]] || { err "伪装站点不能为空"; return 1; }
    [[ "$mode" == "custom" ]] && masq="$(ask "伪装 / SNI 域名" "$masq")"
    bw="$(detect_hy2_bandwidth)"

    for ip in "${INSTALL_IPS[@]}"; do
        tag="$(np_proto_tag hysteria2 "$ip")"
        listen="$(np_listen_addr "$ip")"
        if [[ "$first" == 1 ]]; then
            port="$(choose_udp_port "443" "$mode")"
            first=0
        else
            port="$(choose_udp_port "" auto)"
        fi
        password="$(rand_alnum 24)"
        mkdir -p /etc/hysteria
        if [[ "$tag" == "hysteria2" ]]; then
            conf="$HY2_CONF"
            crt="/etc/hysteria/server.crt"
            key="/etc/hysteria/server.key"
        else
            conf="/etc/hysteria/${tag}.yaml"
            crt="/etc/hysteria/${tag}.crt"
            key="/etc/hysteria/${tag}.key"
        fi
        make_selfsigned "$masq" "$crt" "$key"
        pin="$(hy2_cert_pin "$crt")"
        if id hysteria >/dev/null 2>&1; then
            chown hysteria:hysteria "$crt" "$key" 2>/dev/null || true
        fi
        chmod 600 "$key"
        cat > "$conf" <<EOF
listen: ${listen}:${port}

tls:
  cert: ${crt}
  key: ${key}
  sniGuard: disable

auth:
  type: password
  password: ${password}

masquerade:
  type: proxy
  proxy:
    url: https://${masq}/
    rewriteHost: true
    insecure: true

bandwidth:
  up: ${bw}
  down: ${bw}

ignoreClientBandwidth: true

quic:
  initStreamReceiveWindow: 8388608
  maxStreamReceiveWindow: 8388608
  initConnReceiveWindow: 20971520
  maxConnReceiveWindow: 20971520
  maxIdleTimeout: 120s
  keepAlivePeriod: 10s
EOF
        if [[ "$listen" != "0.0.0.0" ]]; then
            cat >> "$conf" <<EOF

outbounds:
  - name: default
    type: direct
    direct:
      mode: auto
      bindIPv4: ${ip}
EOF
        fi
        if id hysteria >/dev/null 2>&1; then
            chown hysteria:hysteria "$conf" "$crt" "$key" 2>/dev/null || true
        fi
        hy2_start_tagged "$tag" "$conf"
        open_firewall "$port" udp
        name="Geto-Hy2-${port}"
        save_meta "$tag" <<EOF
{
  "tag": "$tag",
  "protocol": "Hysteria2",
  "name": "$name",
  "server": "$ip",
  "port": "$port",
  "password": "$password",
  "sni": "$masq",
  "masq": "https://${masq}/",
  "pin": "$pin"
}
EOF
        ok "安装完成 ${ip}:${port}  伪装 ${masq}，UDP ${port}，带宽 ${bw}"
        done_tags+=("$tag")
    done
    print_nodes_with_sep "${done_tags[@]}"
    run_speedtest
}

install_ss2022() {
    local mode method password ip tag port listen name
    local done_tags=() first=1
    choose_install_ips || return 1
    filter_install_ips ss2022 || return 1
    mode="$(choose_mode)"
    prepare_common || return 1
    install_xray
    ensure_xray_base
    method="2022-blake3-aes-256-gcm"
    if [[ "$mode" == "custom" ]]; then
        method="$(ask "加密（2022-blake3-aes-256-gcm / 2022-blake3-aes-128-gcm）" "$method")"
    fi

    for ip in "${INSTALL_IPS[@]}"; do
        tag="$(np_proto_tag ss2022 "$ip")"
        listen="$(np_listen_addr "$ip")"
        if [[ "$method" == *256* ]]; then
            password="$(openssl rand -base64 32 | tr -d '\n')"
        else
            password="$(openssl rand -base64 16 | tr -d '\n')"
        fi
        if [[ "$first" == 1 ]]; then
            port="$(choose_tcp_port "" "$mode")"
            first=0
        else
            port="$(choose_tcp_port "" auto)"
        fi
        info "写入 Xray inbound（${ip}:${port}）..."
        python3 - "$XRAY_CONF" "$tag" "$listen" "$port" "$method" "$password" <<'PY'
import json,sys
path,tag,listen=sys.argv[1],sys.argv[2],sys.argv[3]
port=int(sys.argv[4]); method=sys.argv[5]; password=sys.argv[6]
inbound={
  "tag": tag,
  "listen": listen,
  "port": port,
  "protocol": "shadowsocks",
  "settings": {
    "method": method,
    "password": password,
    "network": "tcp,udp"
  },
  "sniffing": {"enabled": True, "destOverride": ["http","tls","quic"]}
}
conf=json.load(open(path,encoding="utf-8"))
conf["inbounds"]=[i for i in conf.get("inbounds",[]) if i.get("tag")!=tag]
conf["inbounds"].append(inbound)
json.dump(conf, open(path,"w",encoding="utf-8"), ensure_ascii=False, indent=2)
PY
        xray_bind_inbound_ip "${tag:-}" "${ip:-}"
        xray_apply_tag "$tag" || die "Xray 启动失败"
        open_firewall "$port" tcp
        open_firewall "$port" udp
        name="Geto-SS2022-${port}"
        save_meta "$tag" <<EOF
{
  "tag": "$tag",
  "protocol": "Shadowsocks 2022",
  "name": "$name",
  "server": "$ip",
  "port": "$port",
  "method": "$method",
  "password": "$password"
}
EOF
        ok "安装完成 ${ip}:${port}"
        done_tags+=("$tag")
    done
    print_nodes_with_sep "${done_tags[@]}"
    run_speedtest
}

install_http() {
    local mode ip tag port user password listen name
    local done_tags=() first=1
    choose_install_ips || return 1
    filter_install_ips http || return 1
    mode="$(choose_mode)"
    prepare_common || return 1
    install_xray
    ensure_xray_base

    for ip in "${INSTALL_IPS[@]}"; do
        tag="$(np_proto_tag http "$ip")"
        listen="$(np_listen_addr "$ip")"
        if [[ "$first" == 1 ]]; then
            port="$(choose_tcp_port "" "$mode")"
            first=0
        else
            port="$(choose_tcp_port "" auto)"
        fi
        user="np$(rand_alnum 8)"
        password="$(rand_alnum 16)"
        if [[ "$mode" == "custom" && ${#done_tags[@]} -eq 0 ]]; then
            user="$(ask "用户名" "$user")"
            password="$(ask "密码" "$password")"
        fi
        info "写入 Xray inbound（${ip}:${port}）..."
        python3 - "$XRAY_CONF" "$tag" "$listen" "$port" "$user" "$password" <<'PY'
import json,sys
path,tag,listen=sys.argv[1],sys.argv[2],sys.argv[3]
port=int(sys.argv[4]); user=sys.argv[5]; password=sys.argv[6]
inbound={
  "tag": tag,
  "listen": listen,
  "port": port,
  "protocol": "http",
  "settings": {
    "timeout": 86400,
    "accounts": [{"user": user, "pass": password}],
    "allowTransparent": True
  }
}
conf=json.load(open(path,encoding="utf-8"))
conf["inbounds"]=[i for i in conf.get("inbounds",[]) if i.get("tag")!=tag]
conf["inbounds"].append(inbound)
json.dump(conf, open(path,"w",encoding="utf-8"), ensure_ascii=False, indent=2)
PY
        xray_bind_inbound_ip "${tag:-}" "${ip:-}"
        xray_apply_tag "$tag" || die "Xray 启动失败"
        open_firewall "$port" tcp
        name="Geto-HTTP-${port}"
        save_meta "$tag" <<EOF
{
  "tag": "$tag",
  "protocol": "HTTP",
  "name": "$name",
  "server": "$ip",
  "port": "$port",
  "user": "$user",
  "password": "$password"
}
EOF
        ok "安装完成 ${ip}:${port}"
        done_tags+=("$tag")
    done
    print_nodes_with_sep "${done_tags[@]}"
    run_speedtest
}

install_socks5() {
    local mode ip tag port user password listen name
    local done_tags=() first=1
    choose_install_ips || return 1
    filter_install_ips socks5 || return 1
    mode="$(choose_mode)"
    prepare_common || return 1
    install_xray
    ensure_xray_base

    for ip in "${INSTALL_IPS[@]}"; do
        tag="$(np_proto_tag socks5 "$ip")"
        listen="$(np_listen_addr "$ip")"
        if [[ "$first" == 1 ]]; then
            port="$(choose_tcp_port "" "$mode")"
            first=0
        else
            port="$(choose_tcp_port "" auto)"
        fi
        user="np$(rand_alnum 8)"
        password="$(rand_alnum 16)"
        if [[ "$mode" == "custom" && ${#done_tags[@]} -eq 0 ]]; then
            user="$(ask "用户名" "$user")"
            password="$(ask "密码" "$password")"
        fi
        info "写入 Xray inbound（${ip}:${port}）..."
        python3 - "$XRAY_CONF" "$tag" "$listen" "$port" "$user" "$password" <<'PY'
import json,sys
path,tag,listen=sys.argv[1],sys.argv[2],sys.argv[3]
port=int(sys.argv[4]); user=sys.argv[5]; password=sys.argv[6]
inbound={
  "tag": tag,
  "listen": listen,
  "port": port,
  "protocol": "socks",
  "settings": {
    "auth": "password",
    "accounts": [{"user": user, "pass": password}],
    "udp": True
  },
  "sniffing": {"enabled": True, "destOverride": ["http","tls","quic"]}
}
conf=json.load(open(path,encoding="utf-8"))
conf["inbounds"]=[i for i in conf.get("inbounds",[]) if i.get("tag")!=tag]
conf["inbounds"].append(inbound)
json.dump(conf, open(path,"w",encoding="utf-8"), ensure_ascii=False, indent=2)
PY
        xray_bind_inbound_ip "${tag:-}" "${ip:-}"
        xray_apply_tag "$tag" || die "Xray 启动失败"
        open_firewall "$port" tcp
        open_firewall "$port" udp
        name="Geto-SOCKS5-${port}"
        save_meta "$tag" <<EOF
{
  "tag": "$tag",
  "protocol": "SOCKS5",
  "name": "$name",
  "server": "$ip",
  "port": "$port",
  "user": "$user",
  "password": "$password"
}
EOF
        ok "安装完成 ${ip}:${port}"
        done_tags+=("$tag")
    done
    print_nodes_with_sep "${done_tags[@]}"
    run_speedtest
}

install_vmess_ws() {
    local mode dest_in dest sni path ip tag port uuid listen name
    local done_tags=() first=1
    choose_install_ips || return 1
    local oldf oldtag
    shopt -s nullglob
    for ip in "${INSTALL_IPS[@]}"; do
        tag="$(np_proto_tag vmess-ws "$ip")"
        [[ -f "$META_DIR/$tag.json" ]] || continue
        warn "正在替换已有 VMess：${tag}"
        uninstall_tag "$tag"
    done
    for oldf in "$META_DIR"/vmess-reality.json "$META_DIR"/vmess-reality-*.json; do
        [[ -f "$oldf" ]] || continue
        oldtag="$(basename "$oldf" .json)"
        warn "正在卸载旧版 VMess Reality：${oldtag}"
        uninstall_tag "$oldtag"
    done
    filter_install_ips vmess-ws || return 1
    mode="$(choose_mode)"
    prepare_common || return 1
    install_xray
    ensure_xray_base

    dest_in=""
    [[ "$mode" == "custom" ]] && dest_in="$(ask "伪装 Host（留空则自动扫描）" "")"
    dest="$(pick_random_host "$dest_in")"
    sni="$dest"
    [[ -n "$dest" && -n "$sni" ]] || { err "伪装 Host 不能为空"; return 1; }
    [[ "$mode" == "custom" ]] && sni="$(ask "WebSocket Host" "$sni")"
    path="$(rand_path)"
    [[ "$mode" == "custom" ]] && path="$(ask "WebSocket path" "$path")"
    [[ "$path" == /* ]] || path="/$path"

    for ip in "${INSTALL_IPS[@]}"; do
        tag="$(np_proto_tag vmess-ws "$ip")"
        listen="$(np_listen_addr "$ip")"
        if [[ "$first" == 1 ]]; then
            port="$(choose_tcp_port "" "$mode")"
            first=0
        else
            port="$(choose_tcp_port "" auto)"
        fi
        uuid="$(gen_uuid)"
        info "写入 Xray inbound（${ip}:${port}）..."
        python3 - "$XRAY_CONF" "$tag" "$listen" "$port" "$uuid" "$path" <<'PY'
import json,sys
path,tag,listen=sys.argv[1],sys.argv[2],sys.argv[3]
port=int(sys.argv[4]); uuid=sys.argv[5]; wspath=sys.argv[6]
inbound={
  "tag": tag,
  "listen": listen,
  "port": port,
  "protocol": "vmess",
  "settings": {
    "clients": [{"id": uuid, "alterId": 0}],
    "disableInsecureEncryption": True
  },
  "streamSettings": {
    "network": "ws",
    "security": "none",
    "wsSettings": {
      "path": wspath
    }
  },
  "sniffing": {"enabled": True, "destOverride": ["http","tls","quic"]}
}
conf=json.load(open(path,encoding="utf-8"))
conf["inbounds"]=[i for i in conf.get("inbounds",[]) if i.get("tag")!=tag]
conf["inbounds"].append(inbound)
json.dump(conf, open(path,"w",encoding="utf-8"), ensure_ascii=False, indent=2)
PY
        xray_bind_inbound_ip "${tag:-}" "${ip:-}"
        xray_apply_tag "$tag" || die "Xray 启动失败"
        open_firewall "$port" tcp
        name="Geto-VMess-${port}"
        save_meta "$tag" <<EOF
{
  "tag": "$tag",
  "protocol": "VMess + WS",
  "name": "$name",
  "server": "$ip",
  "port": "$port",
  "uuid": "$uuid",
  "sni": "$sni",
  "host": "$sni",
  "path": "$path",
  "tls": "none"
}
EOF
        ok "安装完成 ${ip}:${port}  WS ${path}  Host=${sni}"
        done_tags+=("$tag")
    done
    print_nodes_with_sep "${done_tags[@]}"
    run_speedtest
}

install_relay() {
    echo
    echo -e "${BOLD}添加中转${NC}"
    echo "粘贴落地节点分享链接（任意来源均可）"
    echo "SOCKS 会转成 VLESS + Reality，其他协议走任意门转发"
    local link
    read -rp "节点链接: " link
    link="$(printf '%s' "$link" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [[ -n "$link" ]] || { warn "链接为空"; return 1; }

    local info rhost rport is_socks ruser rpass scheme
    info="$(np_share info "$link")" || { err "无法解析链接"; return 1; }
    scheme="$(printf '%s' "$info" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("scheme") or "")')"
    rhost="$(printf '%s' "$info" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("host") or "")')"
    rport="$(printf '%s' "$info" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("port") or 0)')"
    is_socks="$(printf '%s' "$info" | python3 -c 'import json,sys; print("1" if json.load(sys.stdin).get("is_socks") else "0")')"
    ruser="$(printf '%s' "$info" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("user") or "")')"
    rpass="$(printf '%s' "$info" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("password") or "")')"
    [[ -n "$rhost" && "$rport" =~ ^[1-9][0-9]*$ ]] || { err "链接里没有有效的服务器地址/端口"; return 1; }

    prepare_common || return 1
    install_xray
    ensure_xray_base

    local tag port server name dest sni uuid sid fp spx out_tag
    tag="relay-$(rand_hex 6)"
    while meta_exists "$tag"; do tag="relay-$(rand_hex 6)"; done
    port="$(choose_tcp_port "" auto)"
    server="$(get_public_ip)"
    name="Geto-Relay-${port}"

    if [[ "$is_socks" == "1" ]]; then
        dest="$(pick_random_host "")"
        sni="$dest"
        [[ -n "$dest" ]] || { err "伪装域名不能为空"; return 1; }
        uuid="$(gen_uuid)"
        sid="$(rand_hex 8)"
        fp="$(rand_fp)"
        spx="$(rand_path)"
        gen_reality_keys
        out_tag="${tag}-out"
        python3 - "$XRAY_CONF" "$tag" "$out_tag" "$port" "$uuid" "$dest" "$sni" "$REALITY_PRIV" "$sid" "$rhost" "$rport" "$ruser" "$rpass" <<'PY'
import json,sys
path,tag,out_tag=sys.argv[1],sys.argv[2],sys.argv[3]
listen_port=int(sys.argv[4]); uuid=sys.argv[5]; dest=sys.argv[6]; sni=sys.argv[7]
priv=sys.argv[8]; sid=sys.argv[9]; rhost=sys.argv[10]; rport=int(sys.argv[11])
ruser,rpass=sys.argv[12],sys.argv[13]
inbound={
  "tag": tag, "listen": "0.0.0.0", "port": listen_port, "protocol": "vless",
  "settings": {"clients": [{"id": uuid, "flow": "xtls-rprx-vision"}], "decryption": "none"},
  "streamSettings": {
    "network": "tcp", "security": "reality",
    "realitySettings": {
      "show": False, "dest": dest+":443", "target": dest+":443", "xver": 0,
      "serverNames": [sni], "privateKey": priv, "shortIds": [sid],
      "minClientVer": "0.0.0"
    },
    "tcpSettings": {"header": {"type": "none"}}
  },
  "sniffing": {"enabled": True, "destOverride": ["http","tls","quic"]}
}
server={"address": rhost, "port": rport}
if ruser:
    server["users"]=[{"user": ruser, "pass": rpass}]
outbound={"tag": out_tag, "protocol": "socks", "settings": {"servers": [server]}}
rule={"type": "field", "ruleTag": "geto-"+tag, "inboundTag": [tag], "outboundTag": out_tag}
conf=json.load(open(path,encoding="utf-8"))
conf["inbounds"]=[i for i in conf.get("inbounds",[]) if i.get("tag")!=tag]
conf["inbounds"].append(inbound)
conf["outbounds"]=[o for o in conf.get("outbounds",[]) if o.get("tag")!=out_tag]
conf["outbounds"].append(outbound)
rt=conf.setdefault("routing", {})
rules=[r for r in (rt.get("rules") or []) if tag not in (r.get("inboundTag") or [])]
rules.insert(0, rule)
rt["rules"]=rules
json.dump(conf, open(path,"w",encoding="utf-8"), ensure_ascii=False, indent=2)
PY
        xray_apply_tag "$tag" || die "Xray 启动失败"
        open_firewall "$port" tcp
        save_meta "$tag" <<EOF
{
  "tag": "$tag",
  "kind": "socks-vless",
  "protocol": "中转（SOCKS5→VLESS Reality）",
  "name": "$name",
  "server": "$server",
  "port": "$port",
  "uuid": "$uuid",
  "sni": "$sni",
  "dest": "${dest}:443",
  "pbk": "$REALITY_PUB",
  "sid": "$sid",
  "fp": "$fp",
  "spx": "$spx",
  "priv": "$REALITY_PRIV",
  "out_tag": "$out_tag",
  "dest_addr": "$rhost",
  "dest_port": "$rport"
}
EOF
        ok "已添加中转。SOCKS5 已转为 VLESS + Reality，落地 ${rhost}:${rport}"
    else
        python3 - "$XRAY_CONF" "$tag" "$port" "$rhost" "$rport" <<'PY'
import json,sys
path,tag=sys.argv[1],sys.argv[2]
listen_port=int(sys.argv[3]); rhost=sys.argv[4]; rport=int(sys.argv[5])
inbound={
  "tag": tag, "listen": "0.0.0.0", "port": listen_port,
  "protocol": "dokodemo-door",
  "settings": {
    "address": rhost, "port": rport, "network": "tcp,udp",
    "rewriteAddress": rhost, "rewritePort": rport,
    "allowedNetwork": "tcp,udp", "followRedirect": False
  },
  "sniffing": {"enabled": False}
}
conf=json.load(open(path,encoding="utf-8"))
conf["inbounds"]=[i for i in conf.get("inbounds",[]) if i.get("tag")!=tag]
conf["inbounds"].append(inbound)
json.dump(conf, open(path,"w",encoding="utf-8"), ensure_ascii=False, indent=2)
PY
        if ! xray_apply_tag "$tag"; then
            python3 - "$XRAY_CONF" "$tag" "$port" "$rhost" "$rport" <<'PY'
import json,sys
path,tag=sys.argv[1],sys.argv[2]
listen_port=int(sys.argv[3]); rhost=sys.argv[4]; rport=int(sys.argv[5])
inbound={
  "tag": tag, "listen": "0.0.0.0", "port": listen_port,
  "protocol": "dokodemo-door",
  "settings": {"address": rhost, "port": rport, "network": "tcp,udp", "followRedirect": False},
  "sniffing": {"enabled": False}
}
conf=json.load(open(path,encoding="utf-8"))
conf["inbounds"]=[i for i in conf.get("inbounds",[]) if i.get("tag")!=tag]
conf["inbounds"].append(inbound)
json.dump(conf, open(path,"w",encoding="utf-8"), ensure_ascii=False, indent=2)
PY
            xray_apply_tag "$tag" || die "Xray 启动失败"
        fi
        open_firewall "$port" tcp
        open_firewall "$port" udp
        local client_share clash_item
        client_share="$(np_share rewrite "$link" "$server" "$port" "$name")"
        clash_item="$(np_share clash "$link" "$name" "$server" "$port")"
        python3 - "$META_DIR/$tag.json" "$tag" "$name" "$server" "$port" "$rhost" "$rport" "$client_share" "$clash_item" "$scheme" <<'PY'
import json,sys
path=sys.argv[1]
meta={
  "tag": sys.argv[2],
  "kind": "dokodemo",
  "protocol": "中转（任意门）",
  "name": sys.argv[3],
  "server": sys.argv[4],
  "port": sys.argv[5],
  "dest_addr": sys.argv[6],
  "dest_port": sys.argv[7],
  "client_share": sys.argv[8],
  "clash_item": sys.argv[9],
  "origin_scheme": sys.argv[10]
}
json.dump(meta, open(path,"w",encoding="utf-8"), ensure_ascii=False, indent=2)
PY
        ok "已添加中转。任意门转发到 ${rhost}:${rport}，请放行 TCP/UDP ${port}"
    fi
    print_node "$tag"
}

# ---------------- 查看 / 卸载 ----------------
menu_view() {
    local tags t c i
    mapfile -t tags < <(list_installed_tags)
    if [[ ${#tags[@]} -eq 0 ]]; then
        warn "还没有安装任何协议"; return
    fi
    echo
    echo -e "${BOLD}已安装节点${NC}"
    i=1
    for t in "${tags[@]}"; do
        echo "  $i) $(load_meta "$META_DIR/$t.json" protocol)  $(load_meta "$META_DIR/$t.json" server):$(load_meta "$META_DIR/$t.json" port)"
        i=$((i+1))
    done
    echo "  0) 全部打印"
    read -rp "请选择: " c
    if [[ "$c" == "0" ]]; then
        for t in "${tags[@]}"; do print_node "$t"; done
        write_combined_clash
        return
    fi
    if [[ "$c" =~ ^[0-9]+$ ]] && (( c>=1 && c<=${#tags[@]} )); then
        print_node "${tags[$((c-1))]}"
    fi
}

write_combined_clash() {
    local tags
    mapfile -t tags < <(list_installed_tags)
    [[ ${#tags[@]} -gt 0 ]] || return
    write_clash_yaml "$CLASH_DIR/all.yaml" "${tags[@]}"
    print_clash_import_all
}

uninstall_tag() {
    local tag="$1"
    local f="$META_DIR/$tag.json" port kind out_tag left
    [[ -f "$f" ]] || { warn "未安装 $tag"; return; }
    port="$(load_meta "$f" port)"
    kind="$(load_meta "$f" kind)"
    if [[ "$tag" == relay-* ]]; then
        out_tag="$(load_meta "$f" out_tag)"
        left="$(xray_remove_relay "$tag" "$out_tag")"
        close_firewall "$port" tcp
        [[ "$kind" == "dokodemo" ]] && close_firewall "$port" udp
        xray_apply_removed "$tag" "$out_tag" || warn "Xray 重启异常，请检查 $XRAY_CONF"
        rm -f "$f" "$CLASH_DIR/$tag.yaml"
        ok "已卸载 $tag"
        return
    fi
    case "$tag" in
        hysteria2|hysteria2-*)
            hy2_stop_tagged "$tag"
            close_firewall "$port" udp
            ;;
        ss2022|ss2022-*|socks5|socks5-*)
            left="$(xray_remove_inbound "$tag")"
            close_firewall "$port" tcp
            close_firewall "$port" udp
            xray_apply_removed "$tag" || warn "Xray 重启异常，请检查 $XRAY_CONF"
            ;;
        *)
            left="$(xray_remove_inbound "$tag")"
            close_firewall "$port" tcp
            xray_apply_removed "$tag" || warn "Xray 重启异常，请检查 $XRAY_CONF"
            ;;
    esac
    rm -f "$f" "$CLASH_DIR/$tag.yaml" \
        "$NODE_HOME/certs/${tag}.crt" "$NODE_HOME/certs/${tag}.key" \
        "/usr/local/etc/xray/certs/${tag}.crt" "/usr/local/etc/xray/certs/${tag}.key"
    ok "已卸载 $tag"
}

uninstall_programs() {
    local port u
    if [[ -f "$NODE_HOME/sub.json" ]]; then
        port="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1],encoding="utf-8")).get("port",""))' "$NODE_HOME/sub.json" 2>/dev/null || true)"
        [[ "$port" =~ ^[0-9]+$ ]] && close_firewall "$port" tcp
    fi
    systemctl stop np-clash-sub >/dev/null 2>&1 || true
    systemctl disable np-clash-sub >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/np-clash-sub.service

    shopt -s nullglob
    for u in /etc/systemd/system/np-hysteria2*.service; do
        [[ -f "$u" ]] || continue
        systemctl stop "$(basename "$u")" >/dev/null 2>&1 || true
        systemctl disable "$(basename "$u")" >/dev/null 2>&1 || true
        rm -f "$u"
    done
    systemctl stop hysteria-server >/dev/null 2>&1 || true
    systemctl disable hysteria-server >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/hysteria-server.service /etc/systemd/system/hysteria-server@.service
    rm -f "$HY2_RESTART_DROP_IN"
    rmdir "${HY2_RESTART_DROP_IN%/*}" 2>/dev/null || true
    rm -rf /etc/hysteria
    rm -f /usr/local/bin/hysteria /usr/bin/hysteria

    systemctl stop xray 'xray@*.service' logrotate@xray.timer >/dev/null 2>&1 || true
    systemctl disable xray logrotate@xray.timer >/dev/null 2>&1 || true
    rm -f /usr/local/bin/xray /usr/bin/xray
    rm -rf /usr/local/etc/xray /usr/local/share/xray /var/log/xray
    rm -f /etc/systemd/system/xray.service /etc/systemd/system/xray@.service
    rm -rf /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d
    rm -f /etc/logrotate.d/xray

    rm -f /etc/sysctl.d/99-nodeprotocol-net.conf
    rm -f /usr/local/bin/geto /usr/local/bin/np /usr/local/bin/nodeprotocol
    rm -rf "$NODE_HOME"
    systemctl daemon-reload >/dev/null 2>&1 || true
    ok "已删除 Xray、Hysteria2、订阅服务和 geto 命令"
}

uninstall_all() {
    local tags t
    mapfile -t tags < <(list_installed_tags)
    for t in "${tags[@]}"; do uninstall_tag "$t"; done
}

uninstall_complete() {
    local c
    echo
    echo "将删除：全部节点、Xray、Hysteria2、Clash 订阅、geto 命令"
    read -rp "确认完整卸载？输入 y 继续: " c
    [[ "$c" == "y" || "$c" == "Y" ]] || { info "已取消"; return 0; }
    uninstall_all
    uninstall_programs
    ok "完整卸载完成"
    exit 0
}

menu_uninstall() {
    local tags t c i
    mapfile -t tags < <(list_installed_tags)
    echo
    echo -e "${BOLD}卸载${NC}"
    i=1
    if [[ ${#tags[@]} -eq 0 ]]; then
        echo "没有已安装的协议节点"
    else
        for t in "${tags[@]}"; do
            echo "  $i) $(load_meta "$META_DIR/$t.json" protocol)  $(load_meta "$META_DIR/$t.json" server):$(load_meta "$META_DIR/$t.json" port)"
            i=$((i+1))
        done
        echo "  a) 卸载全部协议（保留 Xray/Hy2 程序）"
    fi
    echo "  b) 完整卸载（全部协议 + Xray/Hy2 程序）"
    echo "  0) 返回"
    read -rp "请选择: " c
    [[ "$c" == "0" || -z "$c" ]] && return
    if [[ "$c" == "a" || "$c" == "A" ]]; then
        [[ ${#tags[@]} -eq 0 ]] && { warn "没有可卸载的协议"; return; }
        uninstall_all
        return
    fi
    if [[ "$c" == "b" || "$c" == "B" ]]; then
        uninstall_complete
        return
    fi
    if [[ "$c" =~ ^[0-9]+$ ]] && (( c>=1 && c<=${#tags[@]} )); then
        uninstall_tag "${tags[$((c-1))]}"
    fi
}

banner() {
    clear 2>/dev/null || true
    local os_name ipstr
    os_name="${OS_PRETTY:-${OS_ID:-unknown} ${OS_VER}}"
    collect_public_ips
    ipstr="$(printf '%s、' "${PUBLIC_IPS[@]}")"
    ipstr="${ipstr%、}"
    echo "当前检测到信息"
    echo "操作系统：${os_name}"
    echo "服务器IP：${ipstr}"
    echo "--------------------------------------------------"
    echo "当前geto版本：v${NP_VERSION}"
    echo "--------------------------------------------------"
    echo "安装（可共存，一次装一种）"
    echo "  1) VLESS + TCP + Reality + Vision     直连（最推荐）"
    echo "  2) Hysteria2                          UDP 加速"
    echo "  3) Shadowsocks 2022                   轻量"
    echo "  4) HTTP + 账号密码                    指纹浏览器"
    echo "  5) SOCKS5 明文 + 账号密码             指纹浏览器"
    echo "  6) VMess + WS                         直连（抗墙弱）"
    echo
    echo "中转"
    echo "  7) 添加中转（粘贴节点链接）"
    echo
    echo "管理"
    echo "  8) 查看配置 / 重新输出链接、二维码、Clash"
    echo "  9) 卸载"
    echo "  0) 退出"
    echo "  关闭 SSH 后，输入 geto 可调出当前信息"
    echo
}

main_menu() {
    local c
    while true; do
        banner
        read -rp "请输入选项: " c
        case "$c" in
            1) install_vless_reality; pause ;;
            2) install_hysteria2; pause ;;
            3) install_ss2022; pause ;;
            4) install_http; pause ;;
            5) install_socks5; pause ;;
            6) install_vmess_ws; pause ;;
            7) install_relay; pause ;;
            8) menu_view; pause ;;
            9) menu_uninstall; pause ;;
            0) exit 0 ;;
            *) warn "无效选项"; sleep 1 ;;
        esac
    done
}

main() {
    need_root
    need_tty
    detect_os
    mkdir -p "$NODE_HOME" "$META_DIR" "$CLASH_DIR"
    persist_self
    if meta_exists hysteria2 && [[ "$(systemctl show -p LoadState --value hysteria-server.service 2>/dev/null)" == "loaded" ]]; then
        hy2_ensure_restart_policy || warn "无法配置 Hysteria2 自动重启"
    fi
    if [[ -f "$XRAY_CONF" ]]; then
        ensure_xray_base
    fi
    main_menu
}

main "$@"
