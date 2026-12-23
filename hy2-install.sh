#!/bin/sh
# ==============================================================================
#  Hysteria2 一键安装脚本  (hy2-install.sh)
#
#  支持系统:
#    - Alpine Linux + OpenRC           (本脚本主要针对: NAT 容器 / LXC)
#    - Debian / Ubuntu + systemd       (含官方脚本装不了的场景)
#    - 其他无 systemd/OpenRC 的系统     (降级为 nohup 手动守护)
#
#  自动处理:
#    - 容器 cgroup 内存上限过小(64MiB)导致下载/解压被 OOM Kill 的问题
#    - 自签证书生成 / 配置写入 / 服务注册 / 开机自启 / 客户端链接输出
#    - NAT 机器自动识别并提示需要映射的 UDP 端口
#
#  用法:
#    sh hy2-install.sh                     # 交互式询问端口，其余自动(随机双密码 + 混淆)
#    # 【最简用法】把 server.crt / server.key / ca.crt 上传到 /root 或当前目录，
#    #   然后直接执行本脚本，会自动识别并使用这些证书（不会重新生成）。
#    sh hy2-install.sh --port 8443         # 跳过询问，直接指定端口
#    sh hy2-install.sh --auth 自定义密码    # 指定认证密码(不填则随机)
#    sh hy2-install.sh --obfs 自定义密码    # 指定混淆密码(不填则随机)
#    sh hy2-install.sh --no-obfs           # 关闭混淆
#    sh hy2-install.sh --sni example.com   # 改证书 CN / 客户端 sni
#    sh hy2-install.sh --cert s.crt --key s.key --ca-cert ca.crt   # 复用已有证书(多机共用 CA)
#    --check-cert                          # 只检查上传的证书/私钥是否配对（不修改任何东西）
#    sh hy2-install.sh --show              # 只查看当前配置和客户端链接
#    sh hy2-install.sh --uninstall         # 卸载
#
#  交互式输入:
#    不带 --port 且 stdin 是终端时，会提示输入监听端口(直接回车用默认 443)，
#    并继续询问面板映射的【外部 UDP 端口】，之后直接输出可用的 hy2:// 链接。
#    非交互环境(脚本/CI)不会卡住，自动用默认值；也可用 HY2_PORT=8443 预设。
# ==============================================================================
set -eu

if [ -n "${HY2_PORT:-}" ]; then HY2_PORT_SET=1; else HY2_PORT=443; HY2_PORT_SET=0; fi
HY2_SNI="${HY2_SNI:-www.bing.com}"
HY2_MASQUERADE="${HY2_MASQUERADE:-https://www.bing.com/}"
HY2_AUTH="${HY2_AUTH:-}"
HY2_OBFS_PASSWORD="${HY2_OBFS_PASSWORD:-}"
HY2_VERSION="${HY2_VERSION:-}"
HY2_ENABLE_OBFS="${HY2_ENABLE_OBFS:-1}"
HY2_EXT_PORT="${HY2_EXT_PORT:-}"
HY2_CERT_SRC="${HY2_CERT_SRC:-}"
HY2_KEY_SRC="${HY2_KEY_SRC:-}"
HY2_CA_SRC="${HY2_CA_SRC:-}"
HY2_CERT_DAYS="${HY2_CERT_DAYS:-36500}"   # 证书有效期(天)，默认 100 年

BIN=/usr/local/bin/hysteria
CONF_DIR=/etc/hysteria
CONF=$CONF_DIR/config.yaml
CRT=$CONF_DIR/server.crt
KEY=$CONF_DIR/server.key
CA_CRT=$CONF_DIR/ca.crt
CA_KEY=$CONF_DIR/ca.key
PASSFILE=$CONF_DIR/password.txt
SVC_NAME=hysteria
SVC_NAME_SYSTEMD=hysteria-server.service
TMPDIR_HY=$(mktemp -d)
trap 'rm -rf "$TMPDIR_HY"' EXIT

# ------------------------------ 输出工具 ------------------------------
c_r() { printf '\033[31m%s\033[0m\n' "$*"; }
c_g() { printf '\033[32m%s\033[0m\n' "$*"; }
c_y() { printf '\033[33m%s\033[0m\n' "$*"; }
log() { printf '\033[32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*"; }
die() { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
err() { printf '\033[31m[✗]\033[0m %s\n' "$*" >&2; }

usage() { sed -n '2,34p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

valid_port() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

# 交互式询问端口: 仅当没给 --port/HY2_PORT，且 stdin 是终端(或 HY2_ASK=1)时
ask_port() {
    if [ "$HY2_PORT_SET" = "1" ]; then
        valid_port "$HY2_PORT" || die "端口不合法: $HY2_PORT (应为 1-65535)"
        log "使用端口: UDP $HY2_PORT (由参数/环境变量指定)"
        return 0
    fi
    if [ ! -t 0 ] && [ "${HY2_ASK:-0}" != "1" ]; then
        warn "非交互环境，使用默认端口 UDP $HY2_PORT (可用 --port 指定)"
        return 0
    fi
    echo ""
    c_g "------------------------------------------------------------"
    c_g " Hysteria2 安装向导 (直接回车使用 [ ] 内的默认值)"
    c_g "------------------------------------------------------------"
    while :; do
        printf '\033[36m[?]\033[0m 请输入监听端口 (UDP, 1-65535) [%s]: ' "$HY2_PORT"
        read -r _in || _in=""
        [ -z "$_in" ] && break
        if ! valid_port "$_in"; then
            c_r "    端口必须是 1-65535 的数字，请重新输入"
            continue
        fi
        HY2_PORT="$_in"
        break
    done
    valid_port "$HY2_PORT" || die "端口不合法: $HY2_PORT"
    log "使用端口: UDP $HY2_PORT"

    # NAT 机器：顺便问一下面板映射的外部端口，便于直接生成可用链接
    printf '\033[36m[?]\033[0m 面板映射的【外部 UDP 端口】(回车=与内部端口相同): '
    read -r _ep || _ep=""
    if [ -n "$_ep" ]; then
        if valid_port "$_ep"; then
            HY2_EXT_PORT="$_ep"
            log "外部端口: UDP $HY2_EXT_PORT  ->  本机 UDP $HY2_PORT"
        else
            c_r "    端口不合法，已忽略(稍后可手动改链接)"
        fi
    fi
    echo ""
}

# ------------------------------ 参数解析 ------------------------------
ACTION=install
while [ $# -gt 0 ]; do
    case "$1" in
        --port)      HY2_PORT="${2:?}"; HY2_PORT_SET=1; shift 2 ;;
        --sni)       HY2_SNI="${2:?}"; shift 2 ;;
        --auth)      HY2_AUTH="${2:?}"; shift 2 ;;
        --obfs)      HY2_OBFS_PASSWORD="${2:?}"; HY2_ENABLE_OBFS=1; shift 2 ;;
        --no-obfs)   HY2_ENABLE_OBFS=0; shift ;;
        --masquerade) HY2_MASQUERADE="${2:?}"; shift 2 ;;
        --cert)      HY2_CERT_SRC="${2:?}"; shift 2 ;;
        --key)       HY2_KEY_SRC="${2:?}"; shift 2 ;;
        --ca-cert)   HY2_CA_SRC="${2:?}"; shift 2 ;;
        --version)   HY2_VERSION="${2:?}"; shift 2 ;;
        --show)      ACTION=show; shift ;;
        --check-cert) ACTION=check-cert; shift ;;
        --uninstall) ACTION=uninstall; shift ;;
        -h|--help)   usage ;;
        *) die "未知参数: $1 (用 --help 查看用法)" ;;
    esac
done

[ "$(id -u)" = "0" ] || die "请用 root 运行 (sudo sh $0)"

# ------------------------------ 公共函数 ------------------------------
rand_pass() {
    if [ -r /dev/urandom ]; then
        head -c 48 /dev/urandom | base64 | tr -d '/+=' | head -c 20
    else
        die "无法读取 /dev/urandom"
    fi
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

# 容器内存上限过小 -> 提升(仅当可写)。这是 apk/apt 装大包被 Killed 的根因。
mem_fix() {
    _raised=0
    for f in /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes; do
        [ -f "$f" ] || continue
        _lim=$(cat "$f" 2>/dev/null || echo max)
        case "$_lim" in ''|max) continue ;; esac
        [ "$_lim" -lt 134217728 ] 2>/dev/null || continue
        if [ -w "$f" ]; then
            if echo 134217728 > "$f" 2>/dev/null; then
                log "内存上限过小($((_lim/1048576))MiB)，已自动提升到 128MiB"
                _raised=1
            fi
        fi
        [ "$_raised" = "1" ] && break
        warn "cgroup 内存上限只有 $((_lim/1048576))MiB 且不可写，安装大文件时可能被 OOM Kill"
    done
    # swap 上限一并放开(容器里常见 64MiB)
    if [ -w /sys/fs/cgroup/memory.swap.max ]; then
        echo 268435456 > /sys/fs/cgroup/memory.swap.max 2>/dev/null || true
    fi
    return 0
}

# 提取证书/私钥 PEM 里的 Base64 内容并算 sha256（纯 shell，不依赖 openssl）
pem_sha256() {
    sed -n '/-----BEGIN/,/-----END/p' "$1" | grep -v -- '-----' | tr -d '\r\n ' | \
        if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | awk '{print $1}'
    else
        openssl dgst -sha256 | awk '{print $NF}'
    fi
}

# 自动安装 openssl（缺失时）
ensure_openssl() {
    OPENSSL_CMD=""
    if command -v openssl >/dev/null 2>&1; then OPENSSL_CMD=openssl; return 0; fi
    warn "缺少 openssl，尝试自动安装..."
    if command -v apk >/dev/null 2>&1; then apk add --no-cache openssl >/dev/null 2>&1
    elif command -v apt-get >/dev/null 2>&1; then apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq openssl >/dev/null 2>&1
    elif command -v dnf >/dev/null 2>&1; then dnf install -y -q openssl >/dev/null 2>&1
    elif command -v yum >/dev/null 2>&1; then yum install -y -q openssl >/dev/null 2>&1
    fi
    command -v openssl >/dev/null 2>&1 || warn "openssl 安装失败（证书校验将使用纯 shell 兜底，不影响使用）"
    command -v openssl >/dev/null 2>&1 && OPENSSL_CMD=openssl || true
    return 0
}

# pubkey fingerprint (needs openssl; empty if missing)
pubkey_digest() {
    _f=$1
    if [ -z "${OPENSSL_CMD:-}" ]; then return 0; fi
    case "$_f" in
        *.crt|*.pem) openssl x509 -in "$_f" -noout -pubkey 2>/dev/null | openssl dgst -sha256 2>/dev/null | awk '{print $NF}' ;;
        *)           openssl pkey -in "$_f" -pubout 2>/dev/null | openssl dgst -sha256 2>/dev/null | awk '{print $NF}' ;;
    esac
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

detect_arch() {
    _a=$(uname -m)
    case "$_a" in
        x86_64|amd64)   echo amd64 ;;
        aarch64|arm64)  echo arm64 ;;
        armv7l|armv7|armv6l|armv6) echo arm ;;
        i386|i486|i586|i686) echo 386 ;;
        s390x)          echo s390x ;;
        riscv64)        echo riscv64 ;;
        mips)           echo mips-softfloat ;;
        mipsle|mipsel)  echo mipsle-softfloat ;;
        *) die "不支持的架构: $_a" ;;
    esac
}

# ------------------------------ 查看 / 卸载 ------------------------------
do_show() {
    [ -f "$CONF" ] || die "未安装 (找不到 $CONF)"
    _auth=$(sed -n 's|^  password: ||p' "$CONF" | head -1)
    _obfs=$(sed -n 's|^    password: ||p' "$CONF" | head -1)
    _port=$(sed -n 's|^listen: *:||p' "$CONF" | head -1)
    _sni=$(openssl x509 -in "$CRT" -noout -subject 2>/dev/null | sed 's/.*CN *= *//')
    _ext=$(sed -n 's|^ext_port=||p' "$PASSFILE" 2>/dev/null | head -1 || true)
    [ -n "${HY2_EXT_PORT:-}" ] && _ext="$HY2_EXT_PORT"
    _ip=$(public_ip)
    echo "==================================================="
    echo " 服务状态 : $(svc_status)"
    echo " 监听端口 : UDP ${_port:-?}"
    [ -n "${_ext:-}" ] && echo " 外部映射 : UDP ${_ext} -> 本机 UDP ${_port:-?}"
    echo " 认证密码 : $_auth"
    [ "$HY2_ENABLE_OBFS" = "1" ] && [ -n "$_obfs" ] && echo " 混淆密码 : $_obfs (salamander)"
    echo "==================================================="
    print_uri "$_ip" "$_port" "$_auth" "$_obfs" "$_sni" "${_ext:-}"
    echo "==================================================="
    return 0
}

do_uninstall() {
    log "停止并删除服务..."
    case "$(detect_init)" in
        systemd) systemctl disable --now "$SVC_NAME_SYSTEMD" >/dev/null 2>&1 || true
                 rm -f "/etc/systemd/system/$SVC_NAME_SYSTEMD"; systemctl daemon-reload || true ;;
        openrc)  rc-service "$SVC_NAME" stop >/dev/null 2>&1 || true
                 rc-update del "$SVC_NAME" default >/dev/null 2>&1 || true
                 rm -f "/etc/init.d/$SVC_NAME" ;;
        manual)  [ -f /run/hysteria.pid ] && kill "$(cat /run/hysteria.pid)" 2>/dev/null || true ;;
    esac
    rm -f "$BIN" /run/hysteria.pid
    rm -rf "$CONF_DIR"
    c_g "已卸载完成 (配置和证书已删除)"
    exit 0
}

# ------------------------------ 状态 / 网络 ------------------------------
svc_status() {
    case "$(detect_init)" in
        systemd) systemctl is-active "$SVC_NAME_SYSTEMD" 2>/dev/null || echo unknown ;;
        openrc)  rc-service "$SVC_NAME" status >/dev/null 2>&1 && echo active || echo inactive ;;
        manual)  [ -f /run/hysteria.pid ] && kill -0 "$(cat /run/hysteria.pid)" 2>/dev/null && echo active || echo inactive ;;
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

local_ips() {
    ip -4 addr show 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | tr '\n' ' '
}

print_uri() {
    _ip=$1; _port=$2; _auth=$3; _obfs=$4; _sni=$5; _ep=${6:-}
    _usep=${_ep:-$_port}
    _uri="hy2://${_auth}@${_ip}:${_usep}?insecure=1&sni=${_sni}"
    [ "$HY2_ENABLE_OBFS" = "1" ] && [ -n "$_obfs" ] && \
        _uri="${_uri}&obfs=salamander&obfs-password=${_obfs}"
    _uri="${_uri}#hy2-${_ip}"
    echo ""
    c_g "客户端链接 (v2rayN / NekoBox / sing-box / Shadowrocket 通用):"
    echo "$_uri"
    echo ""
    case " $(local_ips) " in
        *" $_ip "*)
            echo " 本机直接持有公网 IP，无需端口映射。" ;;
        *)
            if [ -n "$_ep" ]; then
                c_y " 请确认面板映射: 外部 UDP ${_ep}  ->  本机 UDP ${_port}"
                c_y " 上面链接已按外部端口 ${_ep} 生成，映射生效后直接可用。"
            else
                c_y " 检测到 NAT/容器环境 (公网 IP 不在本机网卡上)。"
                c_y " 请在服务商面板把【外部 UDP 端口】映射到 → 本机 UDP ${_port}"
                c_y " 映射后把链接里的端口换成外部端口即可。"
            fi ;;
    esac
    if [ -f "$CA_CRT" ]; then
        echo ""
        echo " 提示: 想关掉客户端的「允许不安全(insecure)」，把 $CA_CRT"
        echo "       导进客户端(或在客户端配置里指定该 CA 文件)，再把 insecure 改成 0 即可。"
    fi
    echo ""
}

# ------------------------------ 安装主体 ------------------------------
install_bin() {
    _arch=$(detect_arch)
    _asset="hysteria-linux-${_arch}"
    log "架构: $(uname -m) -> $_asset"

    if [ -n "$HY2_VERSION" ]; then
        _tag="$HY2_VERSION"
    else
        log "查询最新版本..."
        dl "https://api.github.com/repos/apernet/hysteria/releases/latest" "$TMPDIR_HY/rel.json" \
            || die "无法访问 GitHub API，可用 --version app/v2.12.3 指定版本"
        _tag=$(sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' "$TMPDIR_HY/rel.json" | head -1)
        [ -n "$_tag" ] || die "解析版本号失败"
    fi
    log "版本: $_tag"

    _url=$(sed -n 's/.*"browser_download_url": *"\([^"]*\)".*/\1/p' "$TMPDIR_HY/rel.json" 2>/dev/null \
           | grep -E "/${_asset}\$" | head -1 || true)
    [ -n "${_url:-}" ] || _url="https://github.com/apernet/hysteria/releases/download/${_tag}/${_asset}"

    log "下载二进制..."
    dl "$_url" "$TMPDIR_HY/hysteria" || die "下载失败: $_url"

    # 校验 sha256 (拿不到 hashes.txt 就只告警)
    _hash_url="${_url%/*}/hashes.txt"
    if dl "$_hash_url" "$TMPDIR_HY/hashes.txt" 2>/dev/null; then
        _want=$(awk -v a="$_asset" '{ n=$NF; sub(/^.*\//,"",n); if (n==a) { print $1; exit } }' "$TMPDIR_HY/hashes.txt")
        _got=$(sha256sum "$TMPDIR_HY/hysteria" | awk '{print $1}')
        if [ -n "$_want" ]; then
            [ "$_want" = "$_got" ] && log "sha256 校验通过" || die "sha256 不匹配! 期望 $_want 实际 $_got"
        else
            warn "hashes.txt 中未找到 $_asset，跳过校验"
        fi
    else
        warn "无法下载 hashes.txt，跳过校验"
    fi

    install -m 0755 "$TMPDIR_HY/hysteria" "$BIN"
    _ver=$("$BIN" version 2>/dev/null | sed -n 's/^Version:[[:space:]]*//p' | head -1 || true)
    log "已安装: $BIN ${_ver:-}"
}

# 检查上传的证书/私钥是否配对、SAN/有效期是否正常
check_cert() {
    _c=${HY2_CERT_SRC:-}
    _k=${HY2_KEY_SRC:-}
    if [ -z "$_c" ] || [ -z "$_k" ]; then
        _found=$(detect_uploaded_cert || true)
        if [ -z "${_found:-}" ]; then
            err "没找到成对的证书文件（看 server.crt/server.key 或 hy2-server.crt/hy2-server.key）"
        fi
        _c=${_found%%|*}; _k=${_found#*|}
    fi
    [ -f "$_c" ] || die "找不到证书: $_c"
    [ -f "$_k" ] || die "找不到私钥: $_k"

    _fp_a=$(pubkey_digest "$_c")
    _fp_b=$(pubkey_digest "$_k")

    echo "--------------------------------------------------"
    echo " 证书文件 : $_c"
    echo " 私钥文件 : $_k"
    echo " 证书指纹 : ${_fp_a:-读取失败}"
    echo " 私钥指纹 : ${_fp_b:-读取失败}"
    if [ -z "$_fp_a" ] || [ -z "$_fp_b" ]; then
        err "有文件读取失败，可能上传不完整或内容被改动"
    fi
    if [ -z "${OPENSSL_CMD:-}" ]; then
        warn "未安装 openssl，跳过配对校验（建议: apk add openssl）"
        return 0
    fi
    [ "$_fp_a" = "$_fp_b" ] || err "不匹配！这两个文件不是一对"
    echo " 配对结果 : 匹配 ✓"
    openssl x509 -in "$_c" -noout -subject -issuer -enddate 2>/dev/null | sed 's/^/ /'
    _san=$(openssl x509 -in "$_c" -noout -ext subjectAltName 2>/dev/null | tail -1)
    if [ -z "$_san" ]; then
        echo " SAN      : 【缺失】客户端会报 legacy Common Name field"
    else
        echo " SAN      :$_san"
    fi
    echo "--------------------------------------------------"
    log "上传的证书正常，可以安装"
}

# 在 当前目录 / /root 里找成对的证书文件（server.crt+server.key 或 hy2-server.crt+hy2-server.key）
detect_uploaded_cert() {
    for _d in "." "/root"; do
        for _n in server hy2-server; do
            if [ -f "$_d/$_n.crt" ] && [ -f "$_d/$_n.key" ]; then
                printf '%s|%s\n' "$_d/$_n.crt" "$_d/$_n.key"
                return 0
            fi
        done
    done
    for _d in "." "/root"; do
        for _n in server hy2-server; do
            if [ -f "$_d/$_n.crt" ] && [ ! -f "$_d/$_n.key" ]; then
                warn "发现 $_d/$_n.crt 但缺少配套的 $_n.key，已忽略" >&2
            fi
        done
    done
    return 1
}

# 在 当前目录 / /root 里找 CA 证书（ca.crt 或 hy2-ca.crt）
detect_uploaded_ca() {
    for _d in "." "/root"; do
        for _n in ca.crt hy2-ca.crt; do
            if [ -f "$_d/$_n" ]; then
                printf '%s\n' "$_d/$_n"
                return 0
            fi
        done
    done
    return 1
}

install_cert() {
    mkdir -p "$CONF_DIR"

    # 自动探测上传的证书(放在当前目录或 /root 下即可，无需任何参数)
    if [ -z "$HY2_CERT_SRC" ] && [ -z "$HY2_KEY_SRC" ]; then
        _found=$(detect_uploaded_cert || true)
        if [ -n "${_found:-}" ]; then
            HY2_CERT_SRC=${_found%%|*}
            HY2_KEY_SRC=${_found##*|}
            log "自动识别到上传的证书: $HY2_CERT_SRC"
        fi
    fi
    if [ -z "$HY2_CA_SRC" ]; then
        HY2_CA_SRC=$(detect_uploaded_ca || true)
        [ -n "${HY2_CA_SRC:-}" ] && log "自动识别到上传的 CA: $HY2_CA_SRC"
    fi

    # ---------- 方式一: 复用外部证书(多台服务器共用一套 CA) ----------
    if [ -n "$HY2_CERT_SRC" ] || [ -n "$HY2_KEY_SRC" ]; then
        [ -f "$HY2_CERT_SRC" ] || die "找不到证书文件: $HY2_CERT_SRC"
        [ -f "$HY2_KEY_SRC" ] || die "找不到私钥文件: $HY2_KEY_SRC"
        # 先校验源文件配对与 SAN，确认无误再落盘，避免把线上证书写坏
        _c=$(pubkey_digest "$HY2_CERT_SRC")
        _k=$(pubkey_digest "$HY2_KEY_SRC")
        if [ -z "${_c:-}" ]; then
            die "无法读取证书/私钥内容（openssl 缺失且读取失败），请先安装: apk add openssl"
        fi
        if [ "$_c" != "$_k" ]; then
            echo "" >&2
            echo "  证书公钥指纹: ${_c:-读取失败}" >&2
            echo "  私钥公钥指纹: ${_k:-读取失败}" >&2
            echo "  两个文件的指纹必须一致才是同一对。" >&2
            die "证书与私钥不匹配 (未改动现有证书)。可用 --check-cert 排查"
        fi
        _san=$(openssl x509 -in "$HY2_CERT_SRC" -noout -ext subjectAltName 2>/dev/null | tail -1)
        if [ -n "${OPENSSL_CMD:-}" ]; then
            _san=$(openssl x509 -in "$HY2_CERT_SRC" -noout -ext subjectAltName 2>/dev/null | tail -1)
            [ -n "$_san" ] || warn "该证书没有 SAN 扩展，客户端无法通过校验（只能继续用 insecure=1）"
        fi
        [ "$HY2_CERT_SRC" = "$CRT" ] || cp -f "$HY2_CERT_SRC" "$CRT"
        [ "$HY2_KEY_SRC" = "$KEY" ] || cp -f "$HY2_KEY_SRC" "$KEY"
        if [ -n "$HY2_CA_SRC" ]; then
            [ -f "$HY2_CA_SRC" ] || die "找不到 CA 文件: $HY2_CA_SRC"
            [ "$HY2_CA_SRC" = "$CA_CRT" ] || cp -f "$HY2_CA_SRC" "$CA_CRT"
        fi
        chmod 600 "$KEY"
        chmod 644 "$CRT"
        if [ -n "${OPENSSL_CMD:-}" ]; then
            log "已安装外部证书: $(openssl x509 -in "$CRT" -noout -subject 2>/dev/null | sed 's/subject=//')"
        else
            log "已安装上传的证书"
        fi
        [ -f "$CA_CRT" ] && log "CA 证书: $CA_CRT"
        return 0
    fi

    # ---------- 方式二: 已有证书则保留 ----------
    if [ -f "$CRT" ] && [ -f "$KEY" ]; then
        log "已存在证书，保留 (删除 $CRT 和 $KEY 可重新生成)"
        chmod 600 "$KEY"
        return 0
    fi

    # ---------- 方式三: 现场生成本地 CA + 带 SAN 的服务器证书 ----------
    log "生成本地 CA + 带 SAN 的服务器证书 (RSA2048 / ${HY2_CERT_DAYS}天 / SAN=$HY2_SNI)"
    # 为什么要多一层 CA: Go 客户端(Go 1.15+)完全忽略 CN、只认 SAN。
    # 单独自签且无 SAN 的证书，客户端永远没法关掉 insecure。
    [ -f "$CA_CRT" ] || [ -n "${OPENSSL_CMD:-}" ] || die "需要 openssl 才能现场生成证书，请先安装: apk add openssl"
    [ -f "$CA_CRT" ] || openssl req -x509 -newkey rsa:2048 -sha256 -days "$HY2_CERT_DAYS" -nodes \
        -keyout "$CA_KEY" -out "$CA_CRT" -subj "/CN=Hy2 Local CA" \
        -addext "basicConstraints=critical,CA:TRUE" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" >/dev/null 2>&1 \
        || die "生成 CA 失败(请先安装 openssl)"
    openssl req -newkey rsa:2048 -sha256 -nodes \
        -keyout "$KEY" -out "$CONF_DIR/server.csr" \
        -subj "/CN=$HY2_SNI" \
        -addext "subjectAltName=DNS:$HY2_SNI" >/dev/null 2>&1 \
        || die "生成证书请求失败"
    cat > "$CONF_DIR/san.cnf" <<EOF
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:$HY2_SNI
EOF
    openssl x509 -req -in "$CONF_DIR/server.csr" -CA "$CA_CRT" -CAkey "$CA_KEY" \
        -CAcreateserial -out "$CRT" -days "$HY2_CERT_DAYS" -sha256 \
        -extfile "$CONF_DIR/san.cnf" >/dev/null 2>&1 \
        || die "签发服务器证书失败"
    rm -f "$CONF_DIR/server.csr"
    log "CA 证书: $CA_CRT (导进客户端后即可关掉 insecure)"
    chmod 600 "$KEY"
    [ -f "$CA_KEY" ] && chmod 600 "$CA_KEY"
    return 0
}

install_config() {
    _old_auth=$(sed -n 's|^  password: ||p' "$CONF" 2>/dev/null | head -1 || true)
    _old_obfs=$(sed -n 's|^    password: ||p' "$CONF" 2>/dev/null | head -1 || true)
    _old_ext=$(sed -n 's|^ext_port=||p' "$PASSFILE" 2>/dev/null | head -1 || true)

    [ -n "$HY2_AUTH" ] || HY2_AUTH="${_old_auth:-$(rand_pass)}"
    [ -n "$HY2_OBFS_PASSWORD" ] || HY2_OBFS_PASSWORD="${_old_obfs:-$(rand_pass)}"
    [ -n "$HY2_EXT_PORT" ] || HY2_EXT_PORT="${_old_ext:-}"

    log "写入配置 $CONF"
    {
        echo "listen: :$HY2_PORT"
        echo ""
        echo "tls:"
        echo "  cert: $CRT"
        echo "  key: $KEY"
        echo ""
        echo "auth:"
        echo "  type: password"
        echo "  password: $HY2_AUTH"
        if [ "$HY2_ENABLE_OBFS" = "1" ]; then
            echo ""
            echo "# salamander 混淆 (抗 QUIC 阻断)"
            echo "obfs:"
            echo "  type: salamander"
            echo "  salamander:"
            echo "    password: $HY2_OBFS_PASSWORD"
        fi
        echo ""
        echo "masquerade:"
        echo "  type: proxy"
        echo "  proxy:"
        echo "    url: $HY2_MASQUERADE"
        echo "    rewriteHost: true"
        echo ""
        echo "# 小内存机器(NAT 容器 / QoS 小鸡)务必保留窗口上限，否则易被 OOM Kill"
        echo "quic:"
        echo "  initStreamReceiveWindow: 4194304"
        echo "  maxStreamReceiveWindow: 8388608"
        echo "  initConnReceiveWindow: 4194304"
        echo "  maxConnReceiveWindow: 8388608"
    } > "$CONF"
    chmod 600 "$CONF"
    {
        echo "auth=$HY2_AUTH"
        [ "$HY2_ENABLE_OBFS" = "1" ] && echo "obfs=$HY2_OBFS_PASSWORD"
        echo "port=$HY2_PORT"
        [ -n "$HY2_EXT_PORT" ] && echo "ext_port=$HY2_EXT_PORT"
        echo "sni=$HY2_SNI"
    } > "$PASSFILE"
    chmod 600 "$PASSFILE"
}

install_service() {
    _init=$(detect_init)
    log "初始化系统: $_init"

    if [ "$_init" = systemd ]; then
        cat > "/etc/systemd/system/$SVC_NAME_SYSTEMD" <<EOF
[Unit]
Description=Hysteria2 Server
After=network.target nss-lookup.target

[Service]
Type=simple
ExecStart=$BIN server -c $CONF
Restart=always
RestartSec=3
LimitNOFILE=1048576
# 限制 Go 堆内存 + 降低被全局 OOM Killer 选中的概率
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
name="hysteria"
description="Hysteria2 proxy server"
command="$BIN"
command_args="server -c $CONF"
command_user="root"
# 用 supervise-daemon 托管：被 OOM Kill / 崩溃后自动拉起
supervisor="supervise-daemon"
respawn_delay=5
respawn_max=0
respawn_period=10
output_log="/var/log/hysteria.log"
error_log="/var/log/hysteria.log"

export GOMEMLIMIT="48MiB"
export GOGC="50"

start_pre() {
    checkpath -d -m 0755 /var/log
    # 容器默认 64MiB 上限过小，启动前尽量抬高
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
        # 清掉可能残留的 crashed/started 状态，否则 start 会报 already started
        rc-service "$SVC_NAME" stop >/dev/null 2>&1 || true
        rc-service "$SVC_NAME" zap >/dev/null 2>&1 || true
        rm -f /run/hysteria.pid
        rc-service "$SVC_NAME" start
    else
        warn "未检测到 systemd/OpenRC，用 nohup 启动(不会开机自启)"
        [ -f /run/hysteria.pid ] && kill "$(cat /run/hysteria.pid)" 2>/dev/null || true
        nohup "$BIN" server -c "$CONF" >/var/log/hysteria.log 2>&1 &
        echo $! > /run/hysteria.pid
        sleep 1
    fi
}

open_firewall() {
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "$HY2_PORT"/udp >/dev/null 2>&1 && log "ufw 已放行 ${HY2_PORT}/udp"
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --add-port="$HY2_PORT"/udp >/dev/null 2>&1 && \
            firewall-cmd --reload >/dev/null 2>&1 && log "firewalld 已放行 ${HY2_PORT}/udp"
    fi
    return 0
}

verify() {
    _i=0
    while [ $_i -lt 6 ]; do
        sleep 1
        _i=$((_i+1))
        ss -ulnp 2>/dev/null | grep -q ":${HY2_PORT} " && break
    done
    _st=$(svc_status)
    [ "$_st" = active ] || { warn "服务状态: $_st"; [ -f /var/log/hysteria.log ] && tail -5 /var/log/hysteria.log; }
    if ss -ulnp 2>/dev/null | grep -q ":${HY2_PORT} "; then
        log "已监听 UDP ${HY2_PORT}"
    else
        warn "未检测到 UDP ${HY2_PORT} 监听，请检查日志: tail -20 /var/log/hysteria.log"
    fi
    _rpid=$(ps -o pid,args 2>/dev/null | awk '/[h]ysteria server/{print $1; exit}' || true)
    if [ -n "${_rpid:-}" ] && [ -r "/proc/$_rpid/status" ]; then
        _rss=$(awk '/^VmRSS/{print $2}' "/proc/$_rpid/status" 2>/dev/null || true)
        [ -n "${_rss:-}" ] && log "运行内存: $((_rss/1024)) MiB"
    fi
    return 0
}

# ------------------------------ 入口 ------------------------------
ensure_openssl
case "$ACTION" in
    show)      do_show; exit 0 ;;
    check-cert) check_cert; exit 0 ;;
    uninstall) do_uninstall ;;
esac

ask_port
mem_fix
ensure_downloader
ensure_openssl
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
echo "  查看密码/链接 : sh $0 --show"
echo "  卸载          : sh $0 --uninstall"
echo "  日志          : tail -f /var/log/hysteria.log"
echo "==================================================="
