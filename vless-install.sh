#!/bin/sh
# ==============================================================================
#  VLESS + WebSocket + TLS 一键安装脚本  (vless-install.sh)
#  专为「Cloudflare 套 CDN」设计: 客户端连 Cloudflare 边缘, CF 回源到本机
#
#  支持系统:
#    - Debian / Ubuntu + systemd
#    - Alpine Linux + OpenRC          (NAT 容器 / LXC 也能装)
#    - 其他无 systemd/OpenRC 的系统    (降级为 nohup 手动守护)
#
#  用法:
#    sh vless-install.sh                                  # 交互式向导(问域名/端口/路径)
#    sh vless-install.sh --domain v.example.com           # 指定域名(必填), 其余自动
#    sh vless-install.sh --domain v.example.com --port 443
#    sh vless-install.sh --domain v.example.com --ext-port 8443   # 面板映射的外部 TCP 端口
#    sh vless-install.sh --domain v.example.com --path /mypath    # 自定义 WS 路径
#    sh vless-install.sh --domain v.example.com --uuid xxxxxxxx   # 自定义 UUID
#    sh vless-install.sh --cert s.crt --key s.key         # 用真证书(CF 可开「完全(严格)」)
#    sh vless-install.sh --version v26.12.22              # 指定 Xray 版本
#    sh vless-install.sh --domain v.example.com --no-tls  # 回源不走 TLS: 本机明文 WS(80), CF 模式=灵活(Flexible)
#    sh vless-install.sh --show                           # 只看当前配置和链接
#    sh vless-install.sh --uninstall                      # 卸载
#
#  装完要做的事(脚本末尾也会打印):
#    1. 域名 DNS 记录 A -> 服务器公网 IP, 开小黄云(Proxied)
#    2. Cloudflare SSL/TLS 加密模式: 默认(TLS 回源)= 完全(Full); --no-tls 时 = 灵活(Flexible)
#    3. 端口必须是 Cloudflare 支持的回源端口:
#       默认(TLS) 443/2053/2083/2087/2096/8443; --no-tls(明文) 80/8080/8880/2052/2082/2086/2095
# ==============================================================================
set -eu

if [ -n "${VLESS_PORT:-}" ]; then VLESS_PORT_SET=1; else VLESS_PORT=443; VLESS_PORT_SET=0; fi
VLESS_DOMAIN="${VLESS_DOMAIN:-}"
VLESS_EXT_PORT="${VLESS_EXT_PORT:-}"
VLESS_PATH="${VLESS_PATH:-}"
VLESS_UUID="${VLESS_UUID:-}"
VLESS_VERSION="${VLESS_VERSION:-}"
VLESS_CERT_SRC="${VLESS_CERT_SRC:-}"
VLESS_KEY_SRC="${VLESS_KEY_SRC:-}"
VLESS_CERT_DAYS="${VLESS_CERT_DAYS:-36500}"   # 自签证书有效期(天)
VLESS_TLS="${VLESS_TLS:-1}"                   # 1=回源 TLS(默认), 0=回源明文(CF 灵活模式)

BIN=/usr/local/bin/xray
CONF_DIR=/etc/xray
CONF=$CONF_DIR/config.json
CRT=$CONF_DIR/server.crt
KEY=$CONF_DIR/server.key
INFO=$CONF_DIR/info.txt
SVC_NAME=xray
SVC_NAME_SYSTEMD=xray.service
LOG=/var/log/xray.log
TMPD=$(mktemp -d)
trap 'rm -rf "$TMPD"' EXIT

# Cloudflare 回源支持的端口
CF_PORTS="443 2053 2083 2087 2096 8443"          # 回源 TLS
CF_PORTS_PLAIN="80 8080 8880 2052 2082 2086 2095"  # 回源明文

# ------------------------------ 输出工具 ------------------------------
c_r() { printf '\033[31m%s\033[0m\n' "$*"; }
c_g() { printf '\033[32m%s\033[0m\n' "$*"; }
c_y() { printf '\033[33m%s\033[0m\n' "$*"; }
log() { printf '\033[32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*"; }
die() { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

valid_port() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

valid_domain() {
    case "$1" in ''|*[!A-Za-z0-9.-]*) return 1 ;; esac
    case "$1" in *.*) return 0 ;; *) return 1 ;; esac
}

# 去掉用户粘贴时带上的 https:// 和路径
norm_domain() {
    _d=${1#*://}
    printf '%s' "${_d%%/*}"
}

# ------------------------------ 交互向导 ------------------------------
ask_all() {
    _tty=0
    { [ -t 0 ] || [ "${VLESS_ASK:-0}" = "1" ]; } && _tty=1

    if [ -z "$VLESS_DOMAIN" ]; then
        [ "$_tty" = "1" ] || die "必须指定域名: --domain your.domain (域名要已接入 Cloudflare)"
        echo ""
        c_g "------------------------------------------------------------"
        c_g " VLESS + WS + TLS (Cloudflare CDN) 安装向导 (回车用 [ ] 默认值)"
        c_g "------------------------------------------------------------"
        while :; do
            printf '\033[36m[?]\033[0m 你的域名 (已接入 Cloudflare 的, 如 v.example.com): '
            read -r _in || _in=""
            _in=$(norm_domain "$_in")
            if valid_domain "$_in"; then VLESS_DOMAIN="$_in"; break; fi
            c_r "    域名格式不对，请重新输入"
        done
    fi
    VLESS_DOMAIN=$(norm_domain "$VLESS_DOMAIN")
    valid_domain "$VLESS_DOMAIN" || die "域名不合法: $VLESS_DOMAIN"
    log "域名: $VLESS_DOMAIN"
    if [ "$VLESS_TLS" = "0" ]; then
        [ "$VLESS_PORT_SET" = "1" ] || VLESS_PORT=80
        log "回源模式: 明文 WS (CF 灵活/Flexible) -> 本机 TCP $VLESS_PORT, 客户端连 CF 的 443"
    else
        log "回源模式: TLS (CF 完全/Full) -> 本机 TCP $VLESS_PORT"
    fi

    if [ "$_tty" = "1" ]; then
        if [ "$VLESS_PORT_SET" != "1" ]; then
            while :; do
                printf '\033[36m[?]\033[0m 本机监听端口 (TCP, 1-65535) [%s]: ' "$VLESS_PORT"
                read -r _in || _in=""
                [ -z "$_in" ] && break
                if valid_port "$_in"; then VLESS_PORT="$_in"; break; fi
                c_r "    端口必须是 1-65535 的数字，请重新输入"
            done
        fi
        valid_port "$VLESS_PORT" || die "端口不合法: $VLESS_PORT"
        log "使用端口: TCP $VLESS_PORT"

        if [ "$VLESS_TLS" != "0" ]; then
            printf '\033[36m[?]\033[0m 面板映射的【外部 TCP 端口】(回车=与监听端口相同, 必须能被 CF 回源): '
            read -r _ep || _ep=""
            if [ -n "$_ep" ]; then
                if valid_port "$_ep"; then
                    VLESS_EXT_PORT="$_ep"
                    log "外部端口: TCP $VLESS_EXT_PORT  ->  本机 TCP $VLESS_PORT"
                else
                    c_r "    端口不合法，已忽略(稍后可手动改链接)"
                fi
            fi
        fi

        if [ -z "$VLESS_PATH" ]; then
            printf '\033[36m[?]\033[0m WebSocket 路径 (回车=随机生成): '
            read -r _in || _in=""
            [ -n "$_in" ] && VLESS_PATH="$_in"
        fi
        echo ""
    fi

    valid_port "$VLESS_PORT" || die "端口不合法: $VLESS_PORT"
    [ -n "$VLESS_PATH" ] || VLESS_PATH="/$(rand_hex 12)"
    case "$VLESS_PATH" in /*) ;; *) VLESS_PATH="/$VLESS_PATH" ;; esac
    case "$VLESS_PATH" in
        *[!A-Za-z0-9/_.-]*) die "WS 路径只能包含字母数字和 / _ . - : $VLESS_PATH" ;;
    esac
    if [ -n "$VLESS_EXT_PORT" ]; then
        valid_port "$VLESS_EXT_PORT" || die "外部端口不合法: $VLESS_EXT_PORT"
        _usep=$VLESS_EXT_PORT
    else
        _usep=$VLESS_PORT
    fi
    if [ "$VLESS_TLS" = "0" ]; then
        # 回源明文: CF 固定回源到本机监听的明文端口, 客户端连的是 CF 的 443
        case " $CF_PORTS_PLAIN " in
            *" $_usep "*) ;;
            *) warn "端口 $_usep 不在 Cloudflare 明文回源端口里 ($CF_PORTS_PLAIN)";;
        esac
    else
        case " $CF_PORTS " in
            *" $_usep "*) ;;
            *) warn "端口 $_usep 不在 Cloudflare 支持的回源端口里 ($CF_PORTS)"
               warn "CF 回源只会连 443/2053/2083/2087/2096/8443, 面板映射的外部端口必须是其中之一" ;;
        esac
    fi
}

# ------------------------------ 参数解析 ------------------------------
ACTION=install
while [ $# -gt 0 ]; do
    case "$1" in
        --domain)   VLESS_DOMAIN="${2:?}"; shift 2 ;;
        --port)     VLESS_PORT="${2:?}"; VLESS_PORT_SET=1; shift 2 ;;
        --ext-port) VLESS_EXT_PORT="${2:?}"; shift 2 ;;
        --path)     VLESS_PATH="${2:?}"; shift 2 ;;
        --uuid)     VLESS_UUID="${2:?}"; shift 2 ;;
        --cert)     VLESS_CERT_SRC="${2:?}"; shift 2 ;;
        --key)      VLESS_KEY_SRC="${2:?}"; shift 2 ;;
        --version)  VLESS_VERSION="${2:?}"; shift 2 ;;
        --no-tls)   VLESS_TLS=0; shift ;;
        --show)     ACTION=show; shift ;;
        --uninstall) ACTION=uninstall; shift ;;
        -h|--help)  usage ;;
        *) die "未知参数: $1 (用 --help 查看用法)" ;;
    esac
done

[ "$(id -u)" = "0" ] || die "请用 root 运行 (sudo sh $0)"

# ------------------------------ 公共函数 ------------------------------
rand_hex() {
    head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-"$1"
}

detect_init() {
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        echo systemd
    elif command -v rc-service >/dev/null 2>&1 && [ -d /etc/init.d ]; then
        echo openrc
    else
        echo manual
    fi
}

# 容器 cgroup 内存上限过小 -> 提升(仅当可写)。否则下载/解压会被 OOM Kill。
mem_fix() {
    for f in /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes; do
        [ -f "$f" ] || continue
        _lim=$(cat "$f" 2>/dev/null || echo max)
        case "$_lim" in ''|max) continue ;; esac
        [ "$_lim" -lt 134217728 ] 2>/dev/null || continue
        if [ -w "$f" ] && echo 134217728 > "$f" 2>/dev/null; then
            log "内存上限过小($((_lim/1048576))MiB)，已自动提升到 128MiB"
        else
            warn "cgroup 内存上限只有 $((_lim/1048576))MiB 且不可写，安装时可能被 OOM Kill"
        fi
        break
    done
    [ -w /sys/fs/cgroup/memory.swap.max ] && echo 268435456 > /sys/fs/cgroup/memory.swap.max 2>/dev/null || true
    return 0
}

ensure_openssl() {
    command -v openssl >/dev/null 2>&1 && return 0
    warn "缺少 openssl，尝试自动安装..."
    if command -v apk >/dev/null 2>&1; then apk add --no-cache openssl >/dev/null 2>&1
    elif command -v apt-get >/dev/null 2>&1; then apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq openssl >/dev/null 2>&1
    elif command -v dnf >/dev/null 2>&1; then dnf install -y -q openssl >/dev/null 2>&1
    elif command -v yum >/dev/null 2>&1; then yum install -y -q openssl >/dev/null 2>&1
    fi
    command -v openssl >/dev/null 2>&1 || warn "openssl 安装失败(自签证书将无法生成)"
    return 0
}

ensure_downloader() {
    if command -v curl >/dev/null 2>&1; then DL=curl; return 0; fi
    if command -v wget >/dev/null 2>&1; then DL=wget; return 0; fi
    warn "缺少 curl/wget，尝试自动安装..."
    if command -v apk >/dev/null 2>&1; then apk add --no-cache curl
    elif command -v apt-get >/dev/null 2>&1; then apt-get update -qq && apt-get install -y -qq curl
    elif command -v dnf >/dev/null 2>&1; then dnf install -y -q curl
    elif command -v yum >/dev/null 2>&1; then yum install -y -q curl
    else die "请先手动安装 curl 或 wget"; fi
    command -v curl >/dev/null 2>&1 || die "curl 安装失败"
    DL=curl
}

dl() { # dl <url> <out>
    if [ "$DL" = curl ]; then curl -fsSL --retry 2 --max-time 300 -o "$2" "$1"
    else wget -q -O "$2" --timeout=60 "$1"; fi
}

unzip_to() { # unzip_to <zip> <dir>
    if command -v unzip >/dev/null 2>&1; then unzip -o -q "$1" -d "$2"; return $?; fi
    if command -v busybox >/dev/null 2>&1; then busybox unzip -o -q "$1" -d "$2"; return $?; fi
    return 1
}

ensure_unzip() {
    unzip_to "$1" "$2" 2>/dev/null && return 0
    warn "缺少 unzip，尝试自动安装..."
    if command -v apk >/dev/null 2>&1; then apk add --no-cache unzip >/dev/null 2>&1
    elif command -v apt-get >/dev/null 2>&1; then apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq unzip >/dev/null 2>&1
    elif command -v dnf >/dev/null 2>&1; then dnf install -y -q unzip >/dev/null 2>&1
    elif command -v yum >/dev/null 2>&1; then yum install -y -q unzip >/dev/null 2>&1
    fi
    unzip_to "$1" "$2" || die "解压失败(没有 unzip，且自动安装失败): 请手动安装 unzip"
}

# Xray 官方 asset 名 (Xray-linux-64.zip / Xray-linux-arm64-v8a.zip / ...)
xray_asset() {
    case "$(uname -m)" in
        x86_64|amd64)    echo Xray-linux-64.zip ;;
        aarch64|arm64)   echo Xray-linux-arm64-v8a.zip ;;
        armv7l|armv7)    echo Xray-linux-arm32-v7a.zip ;;
        armv6l|armv6)    echo Xray-linux-arm32-v6.zip ;;
        i386|i486|i586|i686) echo Xray-linux-32.zip ;;
        s390x)           echo Xray-linux-s390x.zip ;;
        riscv64)         echo Xray-linux-riscv64.zip ;;
        loongarch64|loong64) echo Xray-linux-loong64.zip ;;
        ppc64le)         echo Xray-linux-ppc64le.zip ;;
        *) die "不支持的架构: $(uname -m)" ;;
    esac
}

# ------------------------------ 查看 / 卸载 ------------------------------
info_get() { sed -n "s|^$1=||p" "$INFO" 2>/dev/null | head -1 || true; }

svc_status() {
    case "$(detect_init)" in
        systemd) systemctl is-active "$SVC_NAME_SYSTEMD" 2>/dev/null || echo unknown ;;
        openrc)  rc-service "$SVC_NAME" status >/dev/null 2>&1 && echo active || echo inactive ;;
        manual)  [ -f /run/xray.pid ] && kill -0 "$(cat /run/xray.pid)" 2>/dev/null && echo active || echo inactive ;;
    esac
}

public_ip() {
    _ip=""
    for _u in https://api.ipify.org https://ifconfig.me/ip https://ip.sb; do
        _ip=$(curl -fsS --max-time 6 "$_u" 2>/dev/null | tr -d '[:space:]' || true)
        case "$_ip" in ''|*[!0-9a-fA-F:.]*) _ip="" ;; *) break ;; esac
    done
    echo "$_ip"
}

local_ips() { ip -4 addr show 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | tr '\n' ' '; }

do_show() {
    [ -f "$CONF" ] || die "未安装 (找不到 $CONF)"
    _uuid=$(info_get uuid)
    _path=$(info_get path)
    _port=$(info_get port)
    _ext=$(info_get ext_port)
    _domain=$(info_get domain)
    _tls=$(info_get tls); [ -n "$_tls" ] || _tls=1
    [ -n "$VLESS_EXT_PORT" ] && [ "$_tls" != "0" ] && _ext="$VLESS_EXT_PORT"
    if [ "$_tls" = "0" ]; then
        _usep=443            # 客户端连 CF 边缘(443), CF 明文回源到本机 _port
        _ext_show=$_port
    else
        _usep=${_ext:-$_port}
        _ext_show=$_ext
    fi
    _enc=$(printf '%s' "$_path" | sed 's|/|%2F|g')
    _uri="vless://${_uuid}@${_domain}:${_usep}?encryption=none&security=tls&sni=${_domain}&type=ws&host=${_domain}&path=${_enc}#vless-${_domain}"

    echo "==================================================="
    echo " 服务状态 : $(svc_status)"
    echo " 监听端口 : TCP ${_port:-?}"
    if [ "$_tls" = "0" ]; then
        echo " 回源模式 : 明文 WS (CF 灵活/Flexible), 外部 TCP ${_ext_show} -> 本机 TCP ${_port:-?}"
    else
        echo " 回源模式 : TLS (CF 完全/Full)"
        [ -n "${_ext_show:-}" ] && echo " 外部映射 : TCP ${_ext_show} -> 本机 TCP ${_port:-?}"
    fi
    echo " 域名/SNI : ${_domain:-?}"
    echo " UUID     : $_uuid"
    echo " WS 路径  : $_path"
    echo "==================================================="
    echo ""
    c_g "客户端链接 (v2rayN / NekoBox / sing-box / Shadowrocket 通用):"
    echo "$_uri"
    echo ""
    _ip=$(public_ip)
    c_y "Cloudflare 侧需要满足:"
    c_y "  1) DNS: A 记录 ${_domain} -> ${_ip:-服务器公网IP}, 代理状态=小黄云(Proxied)"
    if [ "$_tls" = "0" ]; then
        c_y "  2) SSL/TLS -> 加密模式 = 灵活(Flexible)  [CF 回源走明文 HTTP, 客户端连 CF 仍是 CF 证书]"
        c_y "  3) CF 明文回源端口只能是 80/8080/8880/2052/2082/2086/2095 -> 当前本机: ${_port}"
    else
        c_y "  2) SSL/TLS -> 加密模式 = 完全(Full)  [自签证书用这个; 换真证书才能用 完全(严格)]"
        c_y "  3) CF 回源端口只能是 443/2053/2083/2087/2096/8443 -> 当前用的: ${_usep}"
    fi
    echo ""
    case " $(local_ips) " in
        *" $_ip "*)
            echo " 本机直接持有公网 IP，无需端口映射。" ;;
        *)
            if [ -n "${_ext_show:-}" ]; then
                c_y " 请确认面板映射: 外部 TCP ${_ext_show}  ->  本机 TCP ${_port}"
            else
                c_y " 检测到 NAT/容器环境 (公网 IP 不在本机网卡上)。"
                c_y " 请在服务商面板把【外部 TCP 端口】映射到 → 本机 TCP ${_port}"
                if [ "$_tls" = "0" ]; then
                    c_y " 映射的外部端口必须是 CF 明文回源端口 (80/8080/8880/2052/2082/2086/2095)"
                else
                    c_y " 映射的外部端口必须是 CF 回源端口 (443/2053/2083/2087/2096/8443)"
                fi
            fi ;;
    esac
    echo ""
}

do_uninstall() {
    log "停止并删除服务..."
    case "$(detect_init)" in
        systemd) systemctl disable --now "$SVC_NAME_SYSTEMD" >/dev/null 2>&1 || true
                 rm -f "/etc/systemd/system/$SVC_NAME_SYSTEMD"; systemctl daemon-reload || true ;;
        openrc)  rc-service "$SVC_NAME" stop >/dev/null 2>&1 || true
                 rc-update del "$SVC_NAME" default >/dev/null 2>&1 || true
                 rm -f "/etc/init.d/$SVC_NAME" ;;
        manual)  [ -f /run/xray.pid ] && kill "$(cat /run/xray.pid)" 2>/dev/null || true ;;
    esac
    rm -f "$BIN" /run/xray.pid
    rm -rf "$CONF_DIR"
    c_g "已卸载完成 (配置和证书已删除)"
    exit 0
}

# ------------------------------ 安装主体 ------------------------------
install_bin() {
    _asset=$(xray_asset)
    log "架构: $(uname -m) -> $_asset"

    if [ -n "$VLESS_VERSION" ]; then
        _tag="$VLESS_VERSION"
    else
        log "查询最新版本..."
        dl "https://api.github.com/repos/XTLS/Xray-core/releases/latest" "$TMPD/rel.json" \
            || die "无法访问 GitHub API，可用 --version v26.12.22 指定版本"
        _tag=$(sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' "$TMPD/rel.json" | head -1)
        [ -n "$_tag" ] || die "解析版本号失败"
    fi
    log "版本: $_tag"

    _base="https://github.com/XTLS/Xray-core/releases/download/${_tag}"
    log "下载 $_asset ..."
    dl "${_base}/${_asset}" "$TMPD/xray.zip" || die "下载失败: ${_base}/${_asset}"

    # 校验 SHA2-256 (.dgst 里就是 SHA2-256= <hex>)
    if dl "${_base}/${_asset}.dgst" "$TMPD/xray.dgst" 2>/dev/null; then
        _want=$(awk -F'= *' '$1=="SHA2-256"{print $2}' "$TMPD/xray.dgst" | tr -d '\r' | head -1)
        _got=$(sha256sum "$TMPD/xray.zip" | awk '{print $1}')
        if [ -n "$_want" ]; then
            [ "$_want" = "$_got" ] && log "sha256 校验通过" || die "sha256 不匹配! 期望 $_want 实际 $_got"
        else
            warn ".dgst 中未找到 SHA2-256，跳过校验"
        fi
    else
        warn "无法下载 .dgst，跳过校验"
    fi

    mkdir -p "$TMPD/x"
    ensure_unzip "$TMPD/xray.zip" "$TMPD/x"
    _bin=$(find "$TMPD/x" -type f -name xray | head -1)
    [ -n "${_bin:-}" ] || die "压缩包里没找到 xray 可执行文件"
    install -m 0755 "$_bin" "$BIN"
    log "已安装: $BIN $("$BIN" version 2>/dev/null | head -1)"
}

install_cert() {
    mkdir -p "$CONF_DIR"
    [ "$VLESS_TLS" = "0" ] && { log "回源明文模式，不需要证书"; return 0; }

    if [ -n "$VLESS_CERT_SRC" ] || [ -n "$VLESS_KEY_SRC" ]; then
        [ -f "$VLESS_CERT_SRC" ] || die "找不到证书文件: $VLESS_CERT_SRC"
        [ -f "$VLESS_KEY_SRC" ] || die "找不到私钥文件: $VLESS_KEY_SRC"
        _c=$(openssl x509 -in "$VLESS_CERT_SRC" -noout -pubkey 2>/dev/null | openssl dgst -sha256 2>/dev/null | awk '{print $NF}')
        _k=$(openssl pkey -in "$VLESS_KEY_SRC" -pubout 2>/dev/null | openssl dgst -sha256 2>/dev/null | awk '{print $NF}')
        [ -n "${_c:-}" ] && [ "$_c" = "$_k" ] || die "证书与私钥不匹配 (未改动现有证书)"
        [ "$VLESS_CERT_SRC" = "$CRT" ] || cp -f "$VLESS_CERT_SRC" "$CRT"
        [ "$VLESS_KEY_SRC" = "$KEY" ] || cp -f "$VLESS_KEY_SRC" "$KEY"
        chmod 600 "$KEY"; chmod 644 "$CRT"
        log "已安装外部证书: $(openssl x509 -in "$CRT" -noout -subject 2>/dev/null | sed 's/subject=//')"
        return 0
    fi

    if [ -f "$CRT" ] && [ -f "$KEY" ]; then
        log "已存在证书，保留 (删除 $CRT 和 $KEY 可重新生成)"
        chmod 600 "$KEY"
        return 0
    fi

    command -v openssl >/dev/null 2>&1 || die "需要 openssl 生成证书，请先安装: apt-get install -y openssl / apk add openssl"
    log "生成自签证书 (RSA2048 / ${VLESS_CERT_DAYS}天 / SAN=$VLESS_DOMAIN)"
    # CF 是「完全(Full)」模式，自签即可；客户端看到的是 CF 的证书，不受影响
    openssl req -x509 -newkey rsa:2048 -sha256 -days "$VLESS_CERT_DAYS" -nodes \
        -keyout "$KEY" -out "$CRT" -subj "/CN=$VLESS_DOMAIN" \
        -addext "basicConstraints=critical,CA:FALSE" \
        -addext "keyUsage=critical,digitalSignature,keyEncipherment" \
        -addext "extendedKeyUsage=serverAuth" \
        -addext "subjectAltName=DNS:$VLESS_DOMAIN" >/dev/null 2>&1 \
        || die "生成自签证书失败"
    chmod 600 "$KEY"
    return 0
}

install_config() {
    _old_uuid=$(info_get uuid)
    _old_path=$(info_get path)
    _old_ext=$(info_get ext_port)

    [ -n "$VLESS_UUID" ] || VLESS_UUID="${_old_uuid:-$(cat /proc/sys/kernel/random/uuid 2>/dev/null || true)}"
    [ -n "$VLESS_UUID" ] || VLESS_UUID=$("$BIN" uuid 2>/dev/null | head -1 || true)
    [ -n "$VLESS_UUID" ] || die "生成 UUID 失败，请用 --uuid 手动指定"
    [ -n "$VLESS_PATH" ] || VLESS_PATH="${_old_path:-/$(rand_hex 12)}"
    [ -n "$VLESS_EXT_PORT" ] || VLESS_EXT_PORT="${_old_ext:-}"

    log "写入配置 $CONF"
    if [ "$VLESS_TLS" = "0" ]; then
        _stream='        "network": "ws",
        "security": "none",
        "wsSettings": { "path": "'"$VLESS_PATH"'" }'
    else
        _stream='        "network": "ws",
        "security": "tls",
        "tlsSettings": {
          "certificates": [
            { "certificateFile": "'"$CRT"'", "keyFile": "'"$KEY"'" }
          ]
        },
        "wsSettings": { "path": "'"$VLESS_PATH"'" }'
    fi
    cat > "$CONF" <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": $VLESS_PORT,
      "protocol": "vless",
      "settings": {
        "clients": [ { "id": "$VLESS_UUID", "flow": "" } ],
        "decryption": "none"
      },
      "streamSettings": {
$_stream
      },
      "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
    }
  ],
  "outbounds": [
    { "protocol": "freedom", "settings": { "domainStrategy": "UseIPv4" } }
  ]
}
EOF
    chmod 600 "$CONF"
    {
        echo "uuid=$VLESS_UUID"
        echo "path=$VLESS_PATH"
        echo "port=$VLESS_PORT"
        [ -n "$VLESS_EXT_PORT" ] && echo "ext_port=$VLESS_EXT_PORT"
        echo "domain=$VLESS_DOMAIN"
        echo "tls=$VLESS_TLS"
    } > "$INFO"
    chmod 600 "$INFO"
}

install_service() {
    _init=$(detect_init)
    log "初始化系统: $_init"

    if [ "$_init" = systemd ]; then
        cat > "/etc/systemd/system/$SVC_NAME_SYSTEMD" <<EOF
[Unit]
Description=Xray VLESS+WS+TLS Server
After=network.target nss-lookup.target

[Service]
Type=simple
ExecStart=$BIN run -c $CONF
Restart=always
RestartSec=3
LimitNOFILE=1048576
# 限制 Go 堆内存，小内存容器里别被 OOM Kill
Environment=GOMEMLIMIT=48MiB
Environment=GOGC=50
OOMScoreAdjust=-200

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable "$SVC_NAME_SYSTEMD" >/dev/null 2>&1 || true
        systemctl restart "$SVC_NAME_SYSTEMD"
    elif [ "$_init" = openrc ]; then
        cat > "/etc/init.d/$SVC_NAME" <<EOF
#!/sbin/openrc-run
name="xray"
description="Xray VLESS+WS+TLS proxy server"
command="$BIN"
command_args="run -c $CONF"
command_user="root"
supervisor="supervise-daemon"
respawn_delay=5
respawn_max=0
respawn_period=10
output_log="$LOG"
error_log="$LOG"

export GOMEMLIMIT="48MiB"
export GOGC="50"

start_pre() {
    checkpath -d -m 0755 /var/log
    if [ -w /sys/fs/cgroup/memory.max ]; then
        echo 134217728 > /sys/fs/cgroup/memory.max 2>/dev/null || true
    fi
    return 0
}

depend() {
    need net
    after firewall
}
EOF
        chmod 0755 "/etc/init.d/$SVC_NAME"
        rc-update add "$SVC_NAME" default >/dev/null 2>&1 || true
        rc-service "$SVC_NAME" stop >/dev/null 2>&1 || true
        rc-service "$SVC_NAME" zap >/dev/null 2>&1 || true
        rm -f /run/xray.pid
        rc-service "$SVC_NAME" start
    else
        warn "未检测到 systemd/OpenRC，用 nohup 启动(不会开机自启)"
        [ -f /run/xray.pid ] && kill "$(cat /run/xray.pid)" 2>/dev/null || true
        nohup "$BIN" run -c "$CONF" >"$LOG" 2>&1 &
        echo $! > /run/xray.pid
        sleep 1
    fi
}

open_firewall() {
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "$VLESS_PORT"/tcp >/dev/null 2>&1 && log "ufw 已放行 ${VLESS_PORT}/tcp"
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --add-port="$VLESS_PORT"/tcp >/dev/null 2>&1 && \
            firewall-cmd --reload >/dev/null 2>&1 && log "firewalld 已放行 ${VLESS_PORT}/tcp"
    fi
    return 0
}

verify() {
    "$BIN" run -test -c "$CONF" >/dev/null 2>&1 || die "配置自检失败，执行 $BIN run -test -c $CONF 查看原因"
    _i=0
    while [ $_i -lt 6 ]; do
        sleep 1
        _i=$((_i+1))
        ss -ltnp 2>/dev/null | grep -q ":${VLESS_PORT} " && break
    done
    _st=$(svc_status)
    [ "$_st" = active ] || { warn "服务状态: $_st"; tail -5 "$LOG" 2>/dev/null; }
    if ss -ltnp 2>/dev/null | grep -q ":${VLESS_PORT} "; then
        log "已监听 TCP ${VLESS_PORT}"
    else
        warn "未检测到 TCP ${VLESS_PORT} 监听，请看日志: $BIN run -test -c $CONF"
    fi
    # 本机自测: 打 WS 路径应返回 400/101(说明 WS 在正常应答), 不是连接失败
    if [ "$VLESS_TLS" = "0" ]; then _scheme=http; _kflag=""; else _scheme=https; _kflag=-k; fi
    _code=$(curl $_kflag -s --max-time 6 -o /dev/null -w '%{http_code}' \
        -H "Upgrade: websocket" -H "Connection: Upgrade" \
        "${_scheme}://127.0.0.1:${VLESS_PORT}${VLESS_PATH}" 2>/dev/null || true)
    case "$_code" in
        101|400|404|403) log "本机 WS 自测通过 (HTTP $_code)" ;;
        *) warn "本机 WS 自测异常 (HTTP ${_code:-无响应})，看日志: tail -20 $LOG" ;;
    esac
    # 域名是否已经走 CF
    _srv=$(curl -sI --max-time 8 "https://${VLESS_DOMAIN}/" 2>/dev/null | tr -d '\r' \
        | awk -F': ' 'tolower($1)=="server"{print tolower($2)}' | head -1 || true)
    case "$_srv" in
        *cloudflare*) log "域名已走 Cloudflare CDN ✓" ;;
        *) warn "https://${VLESS_DOMAIN}/ 没看到 Cloudflare 头: 确认 DNS 记录开了小黄云(Proxied)" ;;
    esac
    return 0
}

# ------------------------------ 入口 ------------------------------
case "$ACTION" in
    show)      do_show; exit 0 ;;
    uninstall) do_uninstall ;;
esac

ask_all
mem_fix
ensure_downloader
ensure_openssl
if ss -ltn 2>/dev/null | grep -q ":${VLESS_PORT} "; then
    die "TCP ${VLESS_PORT} 已被占用(可能装了 nginx/其他代理)，请换个端口或用 --port 指定"
fi
install_bin
install_cert
install_config
install_service
open_firewall
verify

c_g "===================== 安装完成 ====================="
do_show
echo "常用命令:"
case "$(detect_init)" in
    systemd) echo "  systemctl status|restart|stop $SVC_NAME_SYSTEMD" ;;
    openrc)  echo "  rc-service $SVC_NAME status|restart|stop" ;;
esac
echo "  查看链接/配置 : sh $0 --show"
echo "  卸载          : sh $0 --uninstall"
echo "  日志          : tail -f $LOG"
echo "==================================================="
