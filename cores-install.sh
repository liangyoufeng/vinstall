#!/usr/bin/env bash
set -euo pipefail

base="https://v4.gh-proxy.org/https://raw.githubusercontent.com/liangyoufeng/vinstall/refs/heads/main/"
core="${1:-}"
arch="$(uname -m)"
case "$core:$arch" in
    xray:x86_64)
        file="xray/v26.6.27/Xray-linux-64.zip"
        sha256="b3e5902d06d6282fe53cfa2fc426058b9aeaa429b2c812e20887cd47f26d08bf"
        ;;
    xray:aarch64|xray:arm64)
        file="xray/v26.6.27/Xray-linux-arm64-v8a.zip"
        sha256="13a251379bea366c2cf10363ad71e75734193d401f26f518bf0c25e5c8f8c931"
        ;;
    hysteria:x86_64)
        file="hysteria/v2.14.0/hysteria-linux-amd64"
        sha256="fc25edff9948708cb00a4ff01f3bccde677660aca050133bb1ad46c6860362d2"
        ;;
    hysteria:aarch64|hysteria:arm64)
        file="hysteria/v2.14.0/hysteria-linux-arm64"
        sha256="e7c52241299fe85aba11e9d36e85d8d88ddbb5799ac0e33d272219d20e313bab"
        ;;
    jq:x86_64)
        file="jq/1.7.1/jq-linux-amd64"
        sha256="5942c9b0934e510ee61eb3e30273f1b3fe2590df93933a93d7c58b81d19c8ff5"
        ;;
    jq:aarch64|jq:arm64)
        file="jq/1.7.1/jq-linux-arm64"
        sha256="4dd2d8a0661df0b22f1bb9a1f9830f06b6f3b8f7d91211a1ef5d7c4f06a8b4a5"
        ;;
    xrayL:x86_64)
        file="xray/v1.8.3/Xray-linux-64.zip"
        sha256="858a2f819acd29d21109f83b06ace5188d88c6487af8475a898bdb6b5f618421"
        ;;
    xrayL:aarch64|xrayL:arm64)
        file="xray/v1.8.3/Xray-linux-arm64-v8a.zip"
        sha256="64a2a670885490692054f36763fddac185486be334672743229969090b6f6ed3"
        ;;
    *) printf '不支持的核心或架构：%s / %s\n' "$core" "$arch" >&2; exit 1 ;;
esac

# 面板安装和服务启动可能同时检查核心。
exec 9>"/run/geto-${core}.lock"
flock 9
case "$core" in
    xray)
        version="$(/usr/local/bin/xray version 2>/dev/null || true)"
        if [[ "$version" == *"Xray 26.6.27 "* && -s /usr/local/share/xray/geoip.dat && -s /usr/local/share/xray/geosite.dat ]]; then
            exit 0
        fi
        ;;
    hysteria) [[ ! -x /usr/local/bin/hysteria ]] || exit 0 ;;
    jq) ! command -v jq >/dev/null 2>&1 || exit 0 ;;
    xrayL) [[ ! -x /usr/local/bin/xrayL ]] || exit 0 ;;
esac

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
download() {
    curl -fsS --connect-timeout 15 --max-time 120 -o "$2" "$base/$1" || {
        printf '下载失败：%s/%s\n' "$base" "$1" >&2
        return 1
    }
}

asset="$work/${file##*/}"
download "$file" "$asset"
printf '%s  %s\n' "$sha256" "$asset" | sha256sum -c --status || {
    printf 'SHA-256 校验失败：%s\n' "$file" >&2
    exit 1
}

case "$core" in
    xray)
        # 兼容缺少 systemd-sysusers 的旧系统。
        if ! command -v systemd-sysusers >/dev/null 2>&1; then
            systemd-sysusers() {
                [[ "$(cat)" == 'u xray - "Xray" /var/empty' ]] || return 1
                getent group xray >/dev/null || groupadd --system xray || return 1
                id -u xray >/dev/null 2>&1 || useradd --system --gid xray --home-dir /var/empty --shell /sbin/nologin xray
            }
            export -f systemd-sysusers
        fi
        download xray/install-release.sh "$work/install.sh"
        bash "$work/install.sh" install --local "$asset" --no-update-service
        ;;
    hysteria)
        download hysteria/install-server.sh "$work/install.sh"
        bash "$work/install.sh" --local "$asset"
        ;;
    jq) install -m 0755 "$asset" /usr/local/bin/jq ;;
    xrayL)
        unzip -q "$asset" xray -d "$work"
        install -m 0755 "$work/xray" /usr/local/bin/xrayL
        ;;
esac
