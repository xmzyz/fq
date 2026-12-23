#!/bin/bash
#
# AnyTLS 一键搭建脚本 (基于 sing-box 官方二进制)
# ---------------------------------------------------------------
# 特点:
#   * 零编译 — 直接下载 sing-box 预编译二进制 (自动选 musl / glibc 构建)
#   * 零包管理依赖 — 不碰 apt/dpkg/apk, 适合包管理环境已损坏的服务器
#   * 兼容 Alpine / busybox / 无 systemd / 无 openssl / 只有 wget 的系统
#   * 交互式询问端口, 自动放行防火墙
#   * 输出可复制的分享链接 (sing-box / mihomo / Shadowrocket 通用)
#
# 用法: sudo bash anytls-install.sh
#       sudo bash anytls-install.sh info      # 查看节点信息
#       sudo bash anytls-install.sh status    # 查看运行状态
#       sudo bash anytls-install.sh restart   # 重启服务
#       sudo bash anytls-install.sh uninstall # 卸载
#
# 可用环境变量 (无人值守):
#   SB_VERSION=1.14.3  PORT=8443  PASSWORD=xxx  DOMAIN=example.com  EMBEDDED_CERT=1
# ---------------------------------------------------------------

set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

info()  { echo -e "${BLUE}[INFO]${NC}  $*"; }
ok()    { echo -e "${GREEN}[ OK ]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()   { echo -e "${RED}[FAIL]${NC}  $*" >&2; }
die()   { err "$*"; exit 1; }

[ "$(id -u)" -eq 0 ] || die "请用 root 运行: sudo bash $0"

# ============================================================================
#  兼容性工具层 — 适配 Alpine/busybox、无 systemd、无 openssl、无 curl 的系统
# ============================================================================
have() { command -v "$1" >/dev/null 2>&1; }

# 下载文件: 优先 curl, 回退 wget。$1=URL $2=输出文件
fetch() {
    local url="$1" out="$2"
    if have curl; then
        curl -fL --connect-timeout 15 --max-time 900 -o "$out" "$url" 2>/dev/null
    elif have wget; then
        wget -q --timeout=15 --tries=2 -O "$out" "$url" 2>/dev/null
    else
        return 127
    fi
}

# 抓取文本 (coreutils install 缺失时不影响)
fetch_text() {
    local url="$1"
    if have curl; then
        curl -fsSL --connect-timeout 10 --max-time 25 "$url" 2>/dev/null
    elif have wget; then
        wget -qO- --timeout=10 --tries=1 "$url" 2>/dev/null
    fi
}

# 安装文件 (install 缺失时回退 cp)
install_file() {
    local mode="$1" src="$2" dst="$3"
    if have install; then
        install -m "$mode" "$src" "$dst"
    else
        cp -f "$src" "$dst" && chmod "$mode" "$dst"
    fi
}

# 是否 musl 系统 (Alpine 等)
is_musl() {
    local f
    for f in /lib/ld-musl-*.so.1 /lib/ld-musl-*.so; do
        [ -e "$f" ] && return 0
    done
    if have ldd && ldd --version 2>&1 | head -1 | grep -qi musl; then return 0; fi
    if [ -r /etc/os-release ] && grep -Eqi '^ID=.*alpine' /etc/os-release 2>/dev/null; then return 0; fi
    return 1
}

# 二进制能否真正运行 (glibc/musl 不匹配时会报 not found / GLIBC_x.xx not found)
bin_runs() {
    local bin="$1" out
    [ -x "$bin" ] || return 1
    out="$("$bin" version 2>&1)" || return 1
    case "$out" in
        *"not found"*|*GLIBC_*|*"No such file"*|*"cannot execute"*|*"Exec format"*) return 1 ;;
    esac
    return 0
}

# 版本比较: ver_ge A B  => A >= B  (纯 shell, 不依赖 sort -V)
ver_ge() {
    local a="${1#v}" b="${2#v}" i x y
    local -a A=() B=()
    IFS='.' read -r -a A <<<"$a"
    IFS='.' read -r -a B <<<"$b"
    for i in 0 1 2; do
        x="${A[$i]:-0}"; y="${B[$i]:-0}"
        x="${x//[!0-9]/}"; y="${y//[!0-9]/}"
        [ -z "$x" ] && x=0
        [ -z "$y" ] && y=0
        if [ "$x" -gt "$y" ]; then return 0; fi
        if [ "$x" -lt "$y" ]; then return 1; fi
    done
    return 0
}

# PEM 结构自检 (无 openssl 时使用), 顺带清掉 Windows 传输带进来的 CR
pem_ok() {
    local f="$1" kind="$2"
    [ -s "$f" ] || return 1
    if LC_ALL=C grep -q $'\r' "$f" 2>/dev/null; then
        sed -i 's/\r$//' "$f" 2>/dev/null || true
    fi
    grep -q -- "-----BEGIN ${kind}-----" "$f" 2>/dev/null || return 1
    grep -q -- "-----END ${kind}-----" "$f" 2>/dev/null || return 1
    return 0
}

# ============================================================================
#  服务管理层 — systemd / OpenRC / sysvinit / 无 init(容器) 四种兜底
# ============================================================================
SB_BIN="/usr/local/bin/sing-box"
SB_DIR="/etc/sing-box"
SB_CONF="${SB_DIR}/config.json"
INFO_FILE="${SB_DIR}/node-info.txt"
SERVICE_MODE="none"
CTL_BIN="/usr/local/bin/anytls-ctl"
SB_LOG="/var/log/sing-box/sing-box.log"
SB_LOGDIR="/var/log/sing-box"
SB_PIDFILE="/run/sing-box.pid"
MIN_SB_VER="1.12.0"     # anytls 协议自 sing-box 1.12.0 开始支持
DEFAULT_SB_VER="1.14.3"

# 把 init/ctl 脚本里写死的路径校正成实际使用的变量值
fix_paths_in_file() {
    local f="$1"
    sed -i -e "s#^PIDFILE=.*#PIDFILE=${SB_PIDFILE}#" \
           -e "s#^LOGDIR=.*#LOGDIR=${SB_LOGDIR}#" \
           -e "s#^BIN=.*#BIN=${SB_BIN}#" \
           -e "s#^CONF=.*#CONF=${SB_CONF}#" \
           -e "s#^LOG=.*#LOG=${SB_LOG}#" \
           -e "s#^command=.*#command=\"${SB_BIN}\"#" \
           -e "s#^command_args=.*#command_args=\"run -c ${SB_CONF}\"#" \
           -e "s#^pidfile=.*#pidfile=\"${SB_PIDFILE}\"#" \
           -e "s#^output_log=.*#output_log=\"${SB_LOG}\"#" \
           -e "s#^error_log=.*#error_log=\"${SB_LOG}\"#" "$f" 2>/dev/null || true
}

detect_service_mgr() {
    if [ -d /run/systemd/system ] && have systemctl; then
        SERVICE_MODE="systemd"
    elif have rc-service && have rc-update && [ -d /etc/init.d ]; then
        SERVICE_MODE="openrc"
    elif [ -d /etc/init.d ] && have start-stop-daemon; then
        SERVICE_MODE="sysvinit"
    elif have systemctl; then
        SERVICE_MODE="systemd"   # systemctl 在但 systemd 未当 PID1 (容器), 试完再兜底
    else
        SERVICE_MODE="standalone"
    fi
    info "服务管理方式: ${SERVICE_MODE}"
}

write_ctl_script() {
    cat > "$CTL_BIN" <<'CTLEOF'
#!/bin/sh
# AnyTLS / sing-box 控制脚本 (无 systemd 环境使用)
PIDFILE=/run/sing-box.pid
LOGDIR=/var/log/sing-box
BIN=/usr/local/bin/sing-box
CONF=/etc/sing-box/config.json
LOG=/var/log/sing-box/sing-box.log
running() {
    [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE" 2>/dev/null)" 2>/dev/null
}
case "${1:-}" in
    start)
        if running; then echo "sing-box already running (pid $(cat "$PIDFILE"))"; exit 0; fi
        mkdir -p "$LOGDIR"
        nohup "$BIN" run -c "$CONF" >>"$LOG" 2>&1 &
        echo $! > "$PIDFILE"
        sleep 1
        running && echo "sing-box started (pid $(cat "$PIDFILE"))" || { echo "sing-box failed to start, see $LOG"; exit 1; }
        ;;
    stop)
        if running; then kill "$(cat "$PIDFILE")" 2>/dev/null; sleep 1; fi
        rm -f "$PIDFILE"; echo "sing-box stopped"
        ;;
    restart)
        "$0" stop >/dev/null 2>&1; sleep 1; "$0" start
        ;;
    status)
        if running; then echo "sing-box running (pid $(cat "$PIDFILE"))"; exit 0
        else echo "sing-box stopped"; exit 3; fi
        ;;
    *) echo "Usage: $0 {start|stop|restart|status}"; exit 2 ;;
esac
CTLEOF
    chmod 0755 "$CTL_BIN" 2>/dev/null || true
    fix_paths_in_file "$CTL_BIN"

    # 尽量挂上开机自启 (存在哪种机制就用哪种, 全部失败也不影响本次运行)
    if [ -d /etc/local.d ]; then
        printf '#!/bin/sh\n%s start\n' "$CTL_BIN" > /etc/local.d/anytls.start
        chmod 0755 /etc/local.d/anytls.start 2>/dev/null || true
        have rc-update && rc-update add local default >/dev/null 2>&1
    fi
    if [ -f /etc/rc.local ] && [ -x /etc/rc.local ]; then
        grep -q "$CTL_BIN start" /etc/rc.local 2>/dev/null || \
            printf '%s start\n' "$CTL_BIN" >> /etc/rc.local
    fi
}

write_init_openrc() {
    cat > /etc/init.d/sing-box <<'OPENRCEOF'
#!/sbin/openrc-run
name="sing-box"
description="sing-box AnyTLS service"
command="/usr/local/bin/sing-box"
command_args="run -c /etc/sing-box/config.json"
command_background="true"
pidfile="/run/sing-box.pid"
output_log="/var/log/sing-box/sing-box.log"
error_log="/var/log/sing-box/sing-box.log"
depend() {
    need net
    after firewall
}
OPENRCEOF
    chmod 0755 /etc/init.d/sing-box 2>/dev/null || true
    fix_paths_in_file /etc/init.d/sing-box
}

write_init_sysv() {
    cat > /etc/init.d/sing-box <<'SVEOF'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          sing-box
# Required-Start:    $network
# Required-Stop:     $network
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: sing-box AnyTLS service
### END INIT INFO
BIN=/usr/local/bin/sing-box
CONF=/etc/sing-box/config.json
LOGDIR=/var/log/sing-box
LOG=/var/log/sing-box/sing-box.log
PIDFILE=/run/sing-box.pid
case "$1" in
    start)
        mkdir -p "$LOGDIR"
        start-stop-daemon --start --background --make-pidfile --pidfile "$PIDFILE" \
            --exec "$BIN" -- -c "$CONF" >>"$LOG" 2>&1
        ;;
    stop)
        start-stop-daemon --stop --pidfile "$PIDFILE" --retry 5 2>/dev/null
        rm -f "$PIDFILE"
        ;;
    restart)
        "$0" stop; sleep 1; "$0" start
        ;;
    status)
        if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
            echo "sing-box running"; exit 0
        else
            echo "sing-box stopped"; exit 3
        fi
        ;;
    *) echo "Usage: $0 {start|stop|restart|status}"; exit 2 ;;
esac
exit 0
SVEOF
    chmod 0755 /etc/init.d/sing-box 2>/dev/null || true
    fix_paths_in_file /etc/init.d/sing-box
}

setup_service_files() {
    case "$SERVICE_MODE" in
        systemd)
            cat > /etc/systemd/system/sing-box.service <<'UNITEOF'
[Unit]
Description=sing-box service
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target

[Service]
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=/usr/local/bin/sing-box run -c /etc/sing-box/config.json
Restart=on-failure
RestartSec=10s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
UNITEOF
            ;;
        openrc)  write_init_openrc ;;
        sysvinit) write_init_sysv ;;
        standalone) write_ctl_script ;;
    esac
}

# 启动 + 开机自启; systemd 启动失败自动回退独立进程模式
svc_restart_hint() {
    case "$SERVICE_MODE" in
        systemd)    echo "systemctl restart sing-box" ;;
        standalone) echo "${CTL_BIN} restart" ;;
        *)          echo "/etc/init.d/sing-box restart" ;;
    esac
}

start_service() {
    case "$SERVICE_MODE" in
        systemd)
            systemctl daemon-reload >/dev/null 2>&1 || true
            systemctl enable sing-box >/dev/null 2>&1 || true
            systemctl restart sing-box >/dev/null 2>&1 || true
            sleep 2
            if systemctl is-active --quiet sing-box 2>/dev/null; then return 0; fi
            warn "systemd 启动失败 (容器内常见), 回退为独立进程模式"
            SERVICE_MODE="standalone"
            setup_service_files
            "$CTL_BIN" restart
            ;;
        openrc)
            rc-update add sing-box default >/dev/null 2>&1 || true
            rc-service sing-box restart >/dev/null 2>&1 || /etc/init.d/sing-box restart
            ;;
        sysvinit)
            if have update-rc.d; then update-rc.d sing-box defaults >/dev/null 2>&1 || true
            elif have chkconfig; then chkconfig --add sing-box >/dev/null 2>&1 || true
            fi
            /etc/init.d/sing-box restart
            ;;
        standalone)
            "$CTL_BIN" restart
            ;;
    esac
}

service_active() {
    case "$SERVICE_MODE" in
        systemd)   systemctl is-active --quiet sing-box 2>/dev/null ;;
        openrc)    rc-service sing-box status >/dev/null 2>&1 || /etc/init.d/sing-box status >/dev/null 2>&1 ;;
        sysvinit)  /etc/init.d/sing-box status >/dev/null 2>&1 ;;
        standalone) "$CTL_BIN" status >/dev/null 2>&1 ;;
    esac
}

stop_service() {
    case "$SERVICE_MODE" in
        systemd)   systemctl stop sing-box >/dev/null 2>&1 || true ;;
        openrc)    rc-service sing-box stop >/dev/null 2>&1 || /etc/init.d/sing-box stop >/dev/null 2>&1 || true ;;
        sysvinit)  [ -x /etc/init.d/sing-box ] && /etc/init.d/sing-box stop >/dev/null 2>&1 || true ;;
        standalone) [ -x "$CTL_BIN" ] && "$CTL_BIN" stop >/dev/null 2>&1 || true ;;
    esac
}

# 设为 1 则使用脚本内嵌的固定证书 (单文件部署, 无需额外上传证书, 也无需 openssl)
# 设为空则跳过内嵌证书, 走外部查找 / certbot / 自签
EMBEDDED_CERT=1

# ---------------------------- 子命令 ----------------------------
show_info() {
    if [ ! -f "$INFO_FILE" ]; then
        die "未找到节点信息, 请先安装"
    fi
    echo
    cat "$INFO_FILE"
    echo
}

show_status() {
    detect_service_mgr
    echo
    echo "--- 服务状态 (${SERVICE_MODE}) ---"
    if [ "$SERVICE_MODE" = "systemd" ] && have systemctl; then
        systemctl status sing-box --no-pager 2>&1 | head -14
    else
        service_active && echo "sing-box: 运行中" || echo "sing-box: 未运行"
    fi
    echo
    echo "--- 端口监听 ---"
    PORT_NOW="$(sed -n 's/.*"listen_port"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$SB_CONF" 2>/dev/null | head -1)"
    if [ -z "$PORT_NOW" ]; then
        echo "无法从配置读取端口"
    elif have ss && ss -lntp 2>/dev/null | grep -q ":${PORT_NOW} "; then
        ss -lntp 2>/dev/null | grep ":${PORT_NOW} "
    elif have netstat && netstat -lntp 2>/dev/null | grep -q ":${PORT_NOW} "; then
        netstat -lntp 2>/dev/null | grep ":${PORT_NOW} "
    else
        # busybox 环境可能既无 ss 也无 netstat, 直接读 /proc
        HEXPORT="$(printf '%04X' "$PORT_NOW" 2>/dev/null)"
        if [ -n "$HEXPORT" ] && grep -qi ":${HEXPORT} " /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
            echo "端口 ${PORT_NOW} 正在监听 (/proc/net/tcp)"
        else
            echo "端口 ${PORT_NOW} 未监听"
        fi
    fi
    echo
}

do_restart() {
    detect_service_mgr
    start_service
    sleep 1
    service_active && ok "sing-box 已重启" || die "sing-box 重启失败, 请查看日志"
    exit 0
}

do_uninstall() {
    echo
    read -rp "确认卸载 AnyTLS? 将停止服务并删除配置 [y/N]: " C
    [[ "${C:-N}" =~ ^[Yy]$ ]] || { info "已取消"; exit 0; }

    detect_service_mgr
    stop_service
    case "$SERVICE_MODE" in
        systemd)
            systemctl disable sing-box >/dev/null 2>&1 || true
            rm -f /etc/systemd/system/sing-box.service
            systemctl daemon-reload >/dev/null 2>&1 || true
            ;;
        openrc)
            rc-update del sing-box default >/dev/null 2>&1 || true
            rm -f /etc/init.d/sing-box
            ;;
        sysvinit)
            if have update-rc.d; then update-rc.d sing-box remove >/dev/null 2>&1 || true; fi
            rm -f /etc/init.d/sing-box
            ;;
        standalone)
            rm -f "$CTL_BIN" /etc/local.d/anytls.start
            ;;
    esac
    rm -rf "$SB_DIR" "$SB_LOGDIR"
    warn "配置已删除。sing-box 二进制保留在 ${SB_BIN} (如需删除: rm -f ${SB_BIN})"
    ok "卸载完成"
    exit 0
}

case "${1:-}" in
    info)      show_info; exit 0 ;;
    status)    show_status; exit 0 ;;
    restart)   do_restart ;;
    uninstall) do_uninstall ;;
esac

echo
echo -e "${BOLD}================ AnyTLS 一键搭建 ================${NC}"
echo

# ---------------------------- 环境自检 ----------------------------
if ! have curl && ! have wget; then
    die "未找到 curl / wget, 无法下载。Alpine 请先: apk add --no-cache curl"
fi
if ! have tar; then
    die "未找到 tar, 无法解包"
fi

# ---------------------------- 询问端口 ----------------------------
DEFAULT_PORT=8443
if [ -n "${PORT:-}" ]; then
    PORT="$PORT"
else
    while true; do
        read -rp "请输入监听端口 [默认 ${DEFAULT_PORT}]: " INPUT_PORT
        PORT="${INPUT_PORT:-$DEFAULT_PORT}"
        if ! [[ "$PORT" =~ ^[0-9]+$ ]]; then
            err "端口必须是数字"
            continue
        fi
        [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] && break
        err "端口范围应为 1-65535"
    done
fi
ok "使用端口: ${PORT}"

# ---------------------------- 询问密码 ----------------------------
echo
if [ -n "${PASSWORD:-}" ]; then
    :
else
    read -rp "请输入 AnyTLS 密码 (留空自动生成): " INPUT_PWD
    if [ -z "$INPUT_PWD" ]; then
        PASSWORD="$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | head -c 20)"
        ok "已自动生成密码"
    else
        PASSWORD="$INPUT_PWD"
    fi
fi

# ---------------------------- 域名 (可选) ----------------------------
echo
info "AnyTLS 需要 TLS。可提供域名自动签证书, 或留空用自签。"
if [ -n "${DOMAIN:-}" ]; then
    :
else
    read -rp "请输入域名 (留空=自签名): " DOMAIN
fi

# ---------------------------- 架构 / libc 检测 ----------------------------
echo
info "检测架构与 libc..."
ARCH="$(uname -m)"
case "$ARCH" in
    x86_64|amd64)          SB_ARCH="amd64";  DEB_ARCH="amd64" ;;
    i386|i486|i586|i686|x86) SB_ARCH="386";   DEB_ARCH="i386" ;;
    aarch64|arm64)         SB_ARCH="arm64";  DEB_ARCH="arm64" ;;
    armv7l|armv7)          SB_ARCH="armv7";  DEB_ARCH="armhf" ;;
    armv6l)                SB_ARCH="armv6";  DEB_ARCH="armel" ;;
    riscv64)               SB_ARCH="riscv64"; DEB_ARCH="riscv64" ;;
    loongarch64)           SB_ARCH="loong64"; DEB_ARCH="loongarch64" ;;
    mips64el|mips64le)     SB_ARCH="mips64le"; DEB_ARCH="mips64el" ;;
    mipsel|mipsle)         SB_ARCH="mipsle-softfloat"; DEB_ARCH="mipsel" ;;
    ppc64le|powerpc64le)   SB_ARCH="ppc64le"; DEB_ARCH="ppc64el" ;;
    s390x)                 SB_ARCH="s390x";  DEB_ARCH="s390x" ;;
    *) die "不支持的架构: ${ARCH}" ;;
esac

LIBC="glibc"
if is_musl; then
    LIBC="musl"
    ok "检测到 musl 系统 (Alpine 等), 将使用 musl 静态构建"
else
    ok "检测到 glibc 系统"
fi
ok "架构: ${ARCH} -> ${SB_ARCH}"

# ---------------------------- 版本探测 ----------------------------
# 说明: GitHub API 在某些服务器上被墙/被代理拦截, 所以做三级回退
detect_latest_version() {
    local v=""
    if [ -n "${SB_VERSION:-}" ]; then
        echo "${SB_VERSION#v}"; return 0
    fi
    # 1) GitHub API
    v="$(fetch_text "https://api.github.com/repos/SagerNet/sing-box/releases/latest" \
        | tr ',' '\n' \
        | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
    v="${v#v}"
    # 2) releases/latest 的 302 重定向 (不依赖 API)
    if [ -z "$v" ] || ! [[ "$v" =~ ^[0-9] ]]; then
        v="$(fetch_text "https://github.com/SagerNet/sing-box/releases/latest" \
            | grep -i '^location:' | tail -1 \
            | sed -n 's#.*/tag/\(v\?[0-9][^/[:space:]]*\).*#\1#p' | head -1)"
        v="${v#v}"
    fi
    # 3) 已知稳定版 (必须 >= 1.12.0, 否则没有 anytls)
    if [ -z "$v" ] || ! [[ "$v" =~ ^[0-9] ]]; then
        warn "无法探测最新版本, 使用内置稳定版 ${DEFAULT_SB_VER}"
        v="$DEFAULT_SB_VER"
    fi
    # 版本下限保护: 老版本没有 anytls 协议
    if ! ver_ge "$v" "$MIN_SB_VER"; then
        warn "探测到 ${v} 不含 anytls 协议, 改用 ${DEFAULT_SB_VER}"
        v="$DEFAULT_SB_VER"
    fi
    echo "$v"
}

# ---------------------------- 下载 sing-box ----------------------------
NEED_INSTALL=1
if [ -x "$SB_BIN" ] && bin_runs "$SB_BIN"; then
    SB_RUN_VER="$("$SB_BIN" version 2>/dev/null | head -1 | sed -n 's/.*version \([0-9][0-9.]*\).*/\1/p')"
    if [ -z "$SB_RUN_VER" ] || ver_ge "$SB_RUN_VER" "$MIN_SB_VER"; then
        ok "检测到已安装 sing-box: $("$SB_BIN" version 2>/dev/null | head -1)"
        NEED_INSTALL=0
    else
        warn "已安装的 sing-box ${SB_RUN_VER} 不支持 anytls (需 >= ${MIN_SB_VER}), 将重新安装"
    fi
fi

if [ "$NEED_INSTALL" -eq 1 ]; then
    if [ -e "$SB_BIN" ]; then
        warn "移除无法使用/版本过旧的 ${SB_BIN}"
        rm -f "$SB_BIN"
    fi

    info "获取 sing-box 最新版本号..."
    SB_VER="$(detect_latest_version)"
    ok "sing-box 版本: ${SB_VER}"

    # 候选下载地址, 按优先级排列
    # 可通过 SB_MIRROR 指定镜像前缀 (例如 https://ghproxy.com/https://github.com)
    build_candidates() {
        local ver="$1"
        local base="https://github.com/SagerNet/sing-box/releases/download/v${ver}"
        CANDIDATES=()
        # musl 静态构建 (Alpine 首选, 官方只对部分架构提供)
        if [ "$LIBC" = "musl" ]; then
            case "$SB_ARCH" in
                amd64|arm64|386|armv7|loong64|riscv64|mipsle-softfloat)
                    CANDIDATES+=("${base}/sing-box-${ver}-linux-${SB_ARCH}-musl.tar.gz") ;;
            esac
        fi
        # 通用 tar.gz (glibc)
        CANDIDATES+=("${base}/sing-box-${ver}-linux-${SB_ARCH}.tar.gz")
        # glibc 专用命名 (1.12+ 才有)
        CANDIDATES+=("${base}/sing-box-${ver}-linux-${SB_ARCH}-glibc.tar.gz")
        # deb (Debian/Ubuntu), 用 ar 解包, 不依赖 dpkg
        CANDIDATES+=("${base}/sing-box_${ver}_linux_${DEB_ARCH:-$SB_ARCH}.deb")
        # 镜像前缀 (仅当用户显式设置 SB_MIRROR 时启用)
        if [ -n "${SB_MIRROR:-}" ]; then
            local i
            for i in "${!CANDIDATES[@]}"; do
                CANDIDATES[$i]="${SB_MIRROR%/}/${CANDIDATES[$i]}"
            done
        fi
    }

    TMP="$(mktemp -d 2>/dev/null || echo /tmp/sb.$$)"
    mkdir -p "$TMP"
    INSTALLED=""

    # 依次尝试 最新版 -> 若干旧版 (老系统 glibc 太低时旧版可能反而能跑)
    TRY_VERSIONS="$SB_VER 1.13.0 1.12.0"
    for VER_TRY in $TRY_VERSIONS; do
        build_candidates "$VER_TRY"
        for URL in "${CANDIDATES[@]}"; do
            FNAME="$(basename "$URL")"
            info "下载 ${FNAME} ..."
            rm -rf "${TMP:?}"/* 2>/dev/null || true
            rm -f "${TMP}/pkg"
            if ! fetch "$URL" "${TMP}/pkg"; then
                warn "下载失败: ${URL}"
                continue
            fi
            [ -s "${TMP}/pkg" ] || { warn "下载文件为空"; continue; }

            case "$FNAME" in
                *.tar.gz)
                    # 在子 shell 里解包, 避免污染当前工作目录
                    if ( cd "$TMP" && tar -xzf pkg 2>/dev/null ); then
                        SB_FOUND="$(find "$TMP" -name 'sing-box' -type f 2>/dev/null | head -1)"
                        if [ -n "$SB_FOUND" ] && install_file 0755 "$SB_FOUND" "$SB_BIN"; then
                            :
                        else
                            rm -f "$SB_BIN"
                        fi
                    fi
                    ;;
                *.deb)
                    if have ar; then
                        if ( cd "$TMP" && ar x pkg 2>/dev/null && tar -xf data.tar.* 2>/dev/null ); then
                            if [ -f "${TMP}/usr/bin/sing-box" ]; then
                                install_file 0755 "${TMP}/usr/bin/sing-box" "$SB_BIN"
                            elif [ -f "${TMP}/usr/local/bin/sing-box" ]; then
                                install_file 0755 "${TMP}/usr/local/bin/sing-box" "$SB_BIN"
                            fi
                        fi
                    else
                        warn "无 ar 命令, 跳过 deb"
                    fi
                    ;;
            esac

            if [ -x "$SB_BIN" ] && bin_runs "$SB_BIN"; then
                INSTALLED="$VER_TRY"
                break
            fi
            if [ -x "$SB_BIN" ]; then
                warn "二进制无法运行 (libc 不匹配?): $("$SB_BIN" version 2>&1 | head -1)"
                rm -f "$SB_BIN"
            fi
        done
        [ -n "$INSTALLED" ] && break
        rm -rf "${TMP:?}"/* 2>/dev/null || true
    done

    rm -rf "$TMP"
    hash -r 2>/dev/null || true
    [ -x "$SB_BIN" ] || die "sing-box 安装失败。请检查: 1) 能否访问 github.com  2) 架构/libc 是否受支持 (可试 SB_VERSION=1.12.0 bash $0)"
    ok "sing-box 安装完成: $("$SB_BIN" version 2>/dev/null | head -1)"

    # anytls 协议自 1.12.0 起才有, 双保险
    SB_RUN_VER="$("$SB_BIN" version 2>/dev/null | head -1 | sed -n 's/.*version \([0-9][0-9.]*\).*/\1/p')"
    if [ -n "$SB_RUN_VER" ] && ! ver_ge "$SB_RUN_VER" "$MIN_SB_VER"; then
        die "sing-box ${SB_RUN_VER} 不支持 anytls 协议, 需要 >= ${MIN_SB_VER}。请指定 SB_VERSION=1.14.3 重试"
    fi
fi

# ---------------------------- TLS 证书 ----------------------------
mkdir -p "$SB_DIR"
CERT="${SB_DIR}/cert.pem"
KEY="${SB_DIR}/key.pem"
INSTALLED_CERT=""
CERT_MODE="self-signed"
CERT_PIN=""
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd 2>/dev/null || echo .)"

# 证书来源优先级:
#   1) 环境变量 CERT_FILE / KEY_FILE
#   2) 脚本同目录 anytls-cert.pem / anytls-key.pem
#   3) 脚本内嵌的固定证书 (tee 写入, 单文件即可部署, 无需 openssl)
#   4) /root、/etc/anytls 下的同名文件 (手动上传)
#   5) 域名 + certbot (Let's Encrypt)
#   6) 现场生成自签证书: 有 openssl 用 openssl, 没有则用 sing-box 自带的 tls-keypair
#
# ===============================================================
# 内嵌固定证书 (有效期至 2126-09-02, 所有服务器共用此证书)
# SHA256 指纹: 9a95e08a2aa6b112e41102929ef3042575474e26e20bab2a0b948f8ce49621ec
# ===============================================================
write_embedded_cert() {
    tee "$CERT" >/dev/null <<'__CERT_EOF__'
-----BEGIN CERTIFICATE-----
MIIDyjCCArKgAwIBAgIUKbuFh9mbDDFWhm3yWlsNX0nF41IwDQYJKoZIhvcNAQEL
BQAwNTEVMBMGA1UEAwwMd3d3LmJpbmcuY29tMQ8wDQYDVQQKDAZBbnlUTFMxCzAJ
BgNVBAYTAlVTMCAXDTI2MDkyNjE3NTQyN1oYDzIxMjYwOTAyMTc1NDI3WjA1MRUw
EwYDVQQDDAx3d3cuYmluZy5jb20xDzANBgNVBAoMBkFueVRMUzELMAkGA1UEBhMC
VVMwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQDL29ElF6WGsFTbgtTA
fhdXGaAdOQXhf10gerLVAYDmn8reInVFpLdkeHOBkvirC0BuMoM3EMwiBH7rjYvl
lPsafDkYGTkk7EObZC3CJWbsJZDe7a+8F8f4NX46INRspL4HcsGxSKGCfeG5kYqJ
0OZCw4USwqwqlPwtLIL99ZspnUYOl7sTnJ903h+qFnw2CR9RCNxq3XKky1zYPP1Q
rRvNHFGCfElddpfx9OCrpFXw7w/40GQknP3K1O9l8iJAbuPW7NSgE7Pl9Uhs5HOQ
R6oewvamcs2EVKU4xhrvgMKLoWB8yV0ZsGWhOjQ45DQc+gYDtvvsSL9IqjGn4e9Z
5iXpAgMBAAGjgc8wgcwwHQYDVR0OBBYEFCBoDMQGluwfbKzj4jVnFwBLdC2uMB8G
A1UdIwQYMBaAFCBoDMQGluwfbKzj4jVnFwBLdC2uMA8GA1UdEwEB/wQFMAMBAf8w
eQYDVR0RBHIwcIIMd3d3LmJpbmcuY29tggoqLmJpbmcuY29tgg8qLm1pY3Jvc29m
dC5jb22CCyouYXBwbGUuY29tghAqLmNsb3VkZmxhcmUuY29tgg8qLmFtYXpvbmF3
cy5jb22CEyoud2luZG93c3VwZGF0ZS5jb20wDQYJKoZIhvcNAQELBQADggEBAIqY
kTLnAiAdgSd3U9/pdAChTV5Mxr5L2nrxFxJWVrOIWducr2HFrHdS2ocDl4MjppIy
kQ+FFofDAJOQDtn7VbN0W0bHiCuSBopgeVH2mu1j3ZrJjHvcb4Iz2Mt3DWDRMm7k
q8oXDoDBnE3WzECGe7z9yDseLKl1f/P8ID7Sx6sjN9Ptg1NMRkqk242xWNRBAPlB
qbmndBwZuhm7jynyytv/yWY8ydCYCNBbpTfTl+VMw/kHZt3TxDm08xqR/08Fi+yj
F1O/muMJulEE/tIfjMJ1i475PHPIR/YDEt0DyHfCyYBPmz7ag419toFWjzL429tp
b8N7OLu7MlQ1xKViDTM=
-----END CERTIFICATE-----
__CERT_EOF__
    chmod 0644 "$CERT" 2>/dev/null || true

    tee "$KEY" >/dev/null <<'__KEY_EOF__'
-----BEGIN PRIVATE KEY-----
MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQDL29ElF6WGsFTb
gtTAfhdXGaAdOQXhf10gerLVAYDmn8reInVFpLdkeHOBkvirC0BuMoM3EMwiBH7r
jYvllPsafDkYGTkk7EObZC3CJWbsJZDe7a+8F8f4NX46INRspL4HcsGxSKGCfeG5
kYqJ0OZCw4USwqwqlPwtLIL99ZspnUYOl7sTnJ903h+qFnw2CR9RCNxq3XKky1zY
PP1QrRvNHFGCfElddpfx9OCrpFXw7w/40GQknP3K1O9l8iJAbuPW7NSgE7Pl9Uhs
5HOQR6oewvamcs2EVKU4xhrvgMKLoWB8yV0ZsGWhOjQ45DQc+gYDtvvsSL9IqjGn
4e9Z5iXpAgMBAAECggEACFKeLFZyMi3LxKgHyzxI14wa5BEzTacecphm6a4eT9Mx
Q0SC/GRJ4ZF5j/jcnVeDiLimN1CV95jngID1t6+6IAppETQwpDnDHQ/PBcXzBuwV
7IwJUyx+CzujaT+RGQ28Ge4UEm43ZrVkLhLrkKOch22XvBH0A8t6yGQ+4fFKM8vw
dQwxTfr+VV7AKH3eN+G0MXh9Gan0SY5GJfRbna83loNR4iTlg4lONcLXJAyc42wj
DrKkZwpxw3aUfWz0EghPbYylCvjhNM7pMgB28n7nO5MCWFf83fABLjUGsXRF+mte
V2fEl3GUHxvAOcP95j24xrdd+EwvyVYHKDHL0Z0smwKBgQDvvwJEDE45DG7xqum/
i06i+z9PKZStLXPYcUIyntyCO6yVL8ZFFMSuFhk5uU6B48GtyfoaDt1PTs5/QFz5
UTNWoCWtMIz0WkVVk7TK+UbDfFDBo+7tZRS5wtaPsNoxiieBvy+K31hvCMBv3JY/
o5Rk88SuV0iALIhKr5rAIdEULwKBgQDZrfOcge7YVmrVjjUHxFyo7RYcCT+RzySP
J6ko/4shzx2jD9uSVM9zD8JT7HbE53uMyV3C6P2se+r41vt+jtjtHSEGa6XsKtKB
HvKOb6FDhm/VXFubOBHGdISZptEEZyJAPOxdr73Sxx2PFOmVHPAqXMS1yZEjna2r
M8jHzcypZwKBgQDZhc7Cev/GFxfaQR5QYk745UktxCZXcjP3n9tWHnkn2Ijf2zbj
mtJQuVAt5YnrpAAodGdtmSsHOBN3tagltZ0E7c0BdFmPow/hc2DIAKBJ4dNLvjec
QOgrGzKdsPJnnFf4CsVSFQ8hvykK1XOlTf/oEJzVKfBoCv+l8+pOhOA0lQKBgBPN
eV4BjALuSaXH3Bcqy+sqNlqylK/lEkRbrU3ngXa/6shMxwLW6FBlXJ5Z4qwjCuBR
6U+z9m/cjhG5LQPkZuObRMfavytu8duBPzup+Be2gTH9xu+l+Cf/rZh0zosB/uGt
KSuUs0YbixrbIizIhyiza8nF3ohI7eWnPlq+5CF9AoGAJITn6YL4PHUDWOH5nbVa
J19QmrrUb0R389x1CpKOBhhwb/0CdhAx9poSsqwXE8KWgvGhISEgDnsUV5RglbiH
4/BkK1arzXjGWaaxCehlFYd1mgVmtsLkSyzQB5ERXM5rgSlRWOJ5ZJdbS7aj+2Li
+2OVnZvzUxLH+NGdqjbw4w4=
-----END PRIVATE KEY-----
__KEY_EOF__
    chmod 0600 "$KEY" 2>/dev/null || true

    # 校验: 有 openssl 就严格校验; 没有 (Alpine 常见) 只做 PEM 结构校验, 不再因此退出
    if have openssl; then
        if ! openssl x509 -in "$CERT" -noout >/dev/null 2>&1; then
            die "内嵌证书写入校验失败 (openssl 校验未通过, 可能是文件被 CRLF 污染)"
        fi
        if ! grep -q 'PRIVATE KEY' "$KEY" 2>/dev/null; then
            die "内嵌私钥写入校验失败"
        fi
        local cmod kmod
        cmod="$(openssl x509 -in "$CERT" -noout -modulus 2>/dev/null | openssl md5 2>/dev/null)"
        kmod="$(openssl rsa -in "$KEY" -noout -modulus 2>/dev/null | openssl md5 2>/dev/null)"
        if [ -n "$cmod" ] && [ -n "$kmod" ] && [ "$cmod" != "$kmod" ]; then
            warn "证书与私钥不匹配, 请检查"
        fi
    else
        warn "未检测到 openssl (Alpine 基础镜像默认没有), 仅做 PEM 结构校验"
        pem_ok "$CERT" "CERTIFICATE" || die "内嵌证书写入校验失败 (PEM 结构不完整)"
        pem_ok "$KEY" "PRIVATE KEY" || die "内嵌私钥写入校验失败 (PEM 结构不完整)"
        ok "PEM 结构校验通过 (可执行 apk add openssl 获得完整校验)"
    fi
}

find_cert_pair() {
    for dir in "$SCRIPT_DIR" /root /etc/anytls; do
        if [ -f "${dir}/anytls-cert.pem" ] && [ -f "${dir}/anytls-key.pem" ]; then
            FOUND_CERT_DIR="$dir"
            return 0
        fi
    done
    return 1
}

# 无 openssl 时用 sing-box 自签 (sing-box generate tls-keypair)
gen_self_signed_singbox() {
    local cn="$1" months="${2:-1200}" out key cert
    out="$("$SB_BIN" generate tls-keypair "$cn" -m "$months" 2>/dev/null)" || return 1
    key="$(printf '%s\n' "$out" | sed -n '/-----BEGIN PRIVATE KEY-----/,/-----END PRIVATE KEY-----/p')"
    cert="$(printf '%s\n' "$out" | sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p')"
    [ -n "$key" ] && [ -n "$cert" ] || return 1
    printf '%s\n' "$key"  > "$KEY"
    printf '%s\n' "$cert" > "$CERT"
    chmod 0600 "$KEY" 2>/dev/null || true
    chmod 0644 "$CERT" 2>/dev/null || true
    return 0
}

FOUND_CERT_DIR=""
if [ -n "${CERT_FILE:-}" ] && [ -n "${KEY_FILE:-}" ] \
        && [ -f "${CERT_FILE}" ] && [ -f "${KEY_FILE}" ]; then
    info "使用环境变量指定的证书: ${CERT_FILE}"
    install_file 0644 "${CERT_FILE}" "$CERT"
    install_file 0600 "${KEY_FILE}" "$KEY"
    INSTALLED_CERT="external"
    CERT_MODE="fixed"
elif find_cert_pair; then
    info "找到外部证书: ${FOUND_CERT_DIR}/anytls-cert.pem"
    install_file 0644 "${FOUND_CERT_DIR}/anytls-cert.pem" "$CERT"
    install_file 0600 "${FOUND_CERT_DIR}/anytls-key.pem" "$KEY"
    INSTALLED_CERT="fixed-file"
    CERT_MODE="fixed"
elif [ -n "$EMBEDDED_CERT" ]; then
    info "写入脚本内嵌的固定证书 (100 年有效期, 无需 openssl)"
    write_embedded_cert
    INSTALLED_CERT="embedded"
    CERT_MODE="fixed"
elif [ -n "$DOMAIN" ] && have certbot; then
    info "使用 certbot 申请 Let's Encrypt 证书..."
    certbot certonly --standalone -d "$DOMAIN" --non-interactive \
        --agree-tos --register-unsafely-without-email \
        --http-01-port 80 >/dev/null 2>&1 \
        && { CERT="/etc/letsencrypt/live/${DOMAIN}/fullchain.pem";
             KEY="/etc/letsencrypt/live/${DOMAIN}/privkey.pem";
             INSTALLED_CERT="letsencrypt"; CERT_MODE="public";
             ok "证书申请成功"; } \
        || warn "certbot 申请失败, 回退自签"
fi

if [ -z "$INSTALLED_CERT" ]; then
    info "生成临时自签证书 (3650 天)..."
    CN="${DOMAIN:-www.bing.com}"
    if have openssl; then
        openssl req -x509 -newkey rsa:2048 -nodes \
            -keyout "$KEY" -out "$CERT" -days 3650 \
            -subj "/CN=${CN}" >/dev/null 2>&1 \
            || die "生成自签名证书失败 (openssl)"
        INSTALLED_CERT="selfmade"
        CERT_MODE="self-signed"
        ok "自签名证书已生成 (openssl)"
    elif gen_self_signed_singbox "$CN" 1200; then
        INSTALLED_CERT="selfmade-sb"
        CERT_MODE="self-signed"
        ok "自签名证书已生成 (sing-box 内置, 无 openssl 也能用)"
    else
        die "无法生成证书: 系统既无 openssl, sing-box 自签也失败。请设 EMBEDDED_CERT=1 或安装 openssl"
    fi
fi

chmod 600 "$KEY" 2>/dev/null || true
chmod 644 "$CERT" 2>/dev/null || true

# 最终确认证书文件真的在 (certbot 路径可能不存在)
[ -s "$CERT" ] || die "证书文件缺失: ${CERT}"
[ -s "$KEY" ] || die "私钥文件缺失: ${KEY}"

# 计算证书公钥固定值 (sing-box 1.13+ 客户端 certificate_public_key_sha256 用 base64)
if have openssl && [ -f "$CERT" ]; then
    CERT_PIN="$(openssl x509 -in "$CERT" -pubkey -noout 2>/dev/null \
        | openssl pkey -pubin -outform der 2>/dev/null \
        | openssl dgst -sha256 -binary 2>/dev/null \
        | openssl enc -base64 2>/dev/null | tr -d '\n')"
    # 同时给出传统十六进制指纹, 方便肉眼核对
    CERT_FP_HEX="$(openssl x509 -in "$CERT" -noout -fingerprint -sha256 2>/dev/null \
        | sed 's/.*=//' | tr -d ':' | tr 'A-Z' 'a-z')"
else
    CERT_FP_HEX=""
fi

# ---------------------------- 生成配置 ----------------------------
info "生成 sing-box 配置..."

cat > "$SB_CONF" <<EOF
{
  "log": {
    "level": "warn",
    "output": "${SB_LOG}",
    "timestamp": true
  },
  "inbounds": [
    {
      "type": "anytls",
      "tag": "anytls-in",
      "listen": "::",
      "listen_port": ${PORT},
      "users": [
        {
          "password": "${PASSWORD}"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${DOMAIN:-www.bing.com}",
        "certificate_path": "${CERT}",
        "key_path": "${KEY}"
      }
    }
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF

mkdir -p "$SB_LOGDIR"

# 校验配置
if ! "$SB_BIN" check -c "$SB_CONF" >/dev/null 2>&1; then
    warn "配置校验未通过, 详情:"
    "$SB_BIN" check -c "$SB_CONF" 2>&1 | head -20
    die "配置文件有误"
fi
ok "配置校验通过"

# ---------------------------- 启动服务 ----------------------------
echo
detect_service_mgr
info "创建服务 (${SERVICE_MODE})..."
setup_service_files
start_service

sleep 2
service_active || die "sing-box 未能常驻, 请查看日志 (journalctl -u sing-box -n 50 或 ${SB_LOG})"
ok "sing-box 服务运行中"

# ---------------------------- 防火墙 ----------------------------
echo
info "放行防火墙端口 ${PORT} ..."
FW_DONE=0

if have ufw && ufw status 2>/dev/null | grep -qi active; then
    ufw allow "${PORT}/tcp" >/dev/null 2>&1 && { ok "ufw: 已放行 ${PORT}/tcp"; FW_DONE=1; }
fi

if [ "$FW_DONE" -eq 0 ] && have firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="${PORT}/tcp" >/dev/null 2>&1
    firewall-cmd --reload >/dev/null 2>&1 && { ok "firewalld: 已放行 ${PORT}/tcp"; FW_DONE=1; }
fi

if [ "$FW_DONE" -eq 0 ] && have iptables; then
    if ! iptables -C INPUT -p tcp --dport "${PORT}" -j ACCEPT 2>/dev/null; then
        iptables -I INPUT -p tcp --dport "${PORT}" -j ACCEPT 2>/dev/null \
            && { ok "iptables: 已放行 ${PORT}/tcp"; FW_DONE=1; }
    else
        ok "iptables: 规则已存在"
        FW_DONE=1
    fi
    if [ "$FW_DONE" -eq 1 ]; then
        if have netfilter-persistent; then
            netfilter-persistent save >/dev/null 2>&1 && info "iptables 规则已持久化"
        elif [ -d /etc/iptables ]; then
            iptables-save > /etc/iptables/rules.v4 2>/dev/null && info "iptables 规则已写入 /etc/iptables/rules.v4"
        fi
    fi
fi

if [ "$FW_DONE" -eq 0 ]; then
    warn "未检测到活动防火墙, 跳过"
    if is_musl; then
        warn "Alpine 如需本机防火墙: apk add --no-cache iptables 后重跑或手动放行 ${PORT}/tcp"
    fi
    warn "云服务器请在控制台安全组放行 TCP ${PORT}"
fi

# ---------------------------- 公网 IP ----------------------------
PUBLIC_IP=""
for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://ipv4.icanhazip.com"; do
    PUBLIC_IP="$(fetch_text "$url" | tr -d '[:space:]')"
    [[ "$PUBLIC_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && break
    PUBLIC_IP=""
done
[ -z "$PUBLIC_IP" ] && { PUBLIC_IP="<服务器IP>"; warn "无法获取公网 IP"; }

HOST_DISPLAY="${DOMAIN:-$PUBLIC_IP}"

# ---------------------------- 输出分享链接 ----------------------------
# 密码做 URL 编码 (优先 python3, 回退纯 shell; 生成的密码本身已是 URL 安全字符)
PWD_ENC=""
if have python3; then
    PWD_ENC="$(printf '%s' "$PASSWORD" | python3 -c "import sys,urllib.parse;print(urllib.parse.quote(sys.stdin.read()))" 2>/dev/null)"
fi
if [ -z "$PWD_ENC" ]; then
    # 纯 shell 编码: 只处理 @ : / ? # % 空格 等必要字符
    PWD_ENC="$(printf '%s' "$PASSWORD" | sed -e 's/%/%25/g' -e 's/ /%20/g' -e 's/@/%40/g' \
        -e 's/:/%3A/g' -e 's|/|%2F|g' -e 's/?/%3F/g' -e 's/#/%23/g')"
fi

# insecure 标志: 仅公开证书(CA 可信)时为 0
INSECURE_FLAG="$([ "$CERT_MODE" = "public" ] && echo 0 || echo 1)"
SNI_VAL="${DOMAIN:-www.bing.com}"
SHARE_LINK="anytls://${PWD_ENC}@${HOST_DISPLAY}:${PORT}?insecure=${INSECURE_FLAG}&sni=${SNI_VAL}#AnyTLS-${HOST_DISPLAY}"

case "$INSTALLED_CERT" in
    letsencrypt)  CERT_DESC="Let's Encrypt (${DOMAIN})" ;;
    fixed-file)   CERT_DESC="固定证书 (${FOUND_CERT_DIR})" ;;
    external)     CERT_DESC="固定证书 (环境变量指定)" ;;
    embedded)     CERT_DESC="内嵌固定证书 (100 年)" ;;
    selfmade-sb)  CERT_DESC="自签证书 (sing-box 生成)" ;;
    selfmade)     CERT_DESC="临时自签证书 (3650 天)" ;;
    *)            CERT_DESC="临时自签证书 (3650 天)" ;;
esac

# 落盘节点信息 (供 info 子命令)
cat > "$INFO_FILE" <<INFOEOF
========================================
 AnyTLS 节点信息
========================================
 地址   : ${HOST_DISPLAY}
 端口   : ${PORT}
 密码   : ${PASSWORD}
 SNI    : ${SNI_VAL}
 协议   : AnyTLS
 证书   : ${CERT_DESC}
 服务   : ${SERVICE_MODE}
 指纹   : ${CERT_FP_HEX:-N/A}

 分享链接:
 ${SHARE_LINK}

 生成时间: $(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
========================================
INFOEOF
chmod 600 "$INFO_FILE" 2>/dev/null || true

echo
echo -e "${BOLD}${GREEN}==================== 搭建完成 ====================${NC}"
echo
echo -e "${BOLD}服务信息${NC}"
echo -e "  地址   : ${HOST_DISPLAY}:${PORT}"
echo -e "  端口   : ${PORT}"
echo -e "  密码   : ${PASSWORD}"
echo -e "  协议   : AnyTLS"
echo -e "  证书   : ${CERT_DESC}"
echo -e "  服务   : ${SERVICE_MODE}$([ "$SERVICE_MODE" = "standalone" ] && echo " (控制: ${CTL_BIN} start|stop|restart|status)")"
if [ -n "$CERT_FP_HEX" ]; then
    echo -e "  指纹   : ${CERT_FP_HEX}"
fi
if [ "$CERT_MODE" != "public" ]; then
    echo -e "  ${YELLOW}注: 非公开证书, 客户端需开启 insecure / skip-cert-verify${NC}"
fi
if [ "$INSTALLED_CERT" = "embedded" ]; then
    echo -e "  ${YELLOW}注: 内嵌证书为全网共用, 仅作伪装, 不具备唯一性安全, 请配合密码使用${NC}"
fi
echo

echo -e "${BOLD}${BLUE}>>>>>> 分享链接 (sing-box / Shadowrocket / Stash 通用) <<<<<<${NC}"
echo
echo -e "${GREEN}${SHARE_LINK}${NC}"
echo

echo -e "${BOLD}${BLUE}>>>>>> sing-box 客户端 outbound 配置 <<<<<<${NC}"
echo
cat <<JSONEOF
{
  "type": "anytls",
  "tag": "anytls-out",
  "server": "${HOST_DISPLAY}",
  "server_port": ${PORT},
  "password": "${PASSWORD}",
  "tls": {
    "enabled": true,
    "server_name": "${DOMAIN:-www.bing.com}"$( [ "$CERT_MODE" != "public" ] && echo ',
    "insecure": true' )$( [ -n "$CERT_PIN" ] && [ "$CERT_MODE" = "public" ] && echo ",
    \"certificate_public_key_sha256\": [\"${CERT_PIN}\"]" )
  }
}
JSONEOF
echo

echo -e "${BOLD}${BLUE}>>>>>> mihomo / Clash Meta 配置 <<<<<<${NC}"
echo
cat <<YAMLEOF
proxies:
  - name: AnyTLS-${HOST_DISPLAY}
    type: anytls
    server: ${HOST_DISPLAY}
    port: ${PORT}
    password: "${PASSWORD}"
    client-fingerprint: chrome
    skip-cert-verify: $([ "$CERT_MODE" = "public" ] && echo false || echo true)
    sni: "${DOMAIN:-www.bing.com}"
YAMLEOF
echo

if [ -n "$CERT_PIN" ]; then
    echo -e "${BOLD}${BLUE}>>>>>> 证书固定 (可选, 比 insecure 更安全) <<<<<<${NC}"
    echo
    echo -e "sing-box 1.13+ 客户端可填入 certificate_public_key_sha256 (base64):"
    echo -e "${GREEN}${CERT_PIN}${NC}"
    echo -e "填后可关闭 insecure, 既免证书校验又防中间人。"
    echo
fi

echo -e "${BOLD}常用命令${NC}"
case "$SERVICE_MODE" in
    systemd)
        echo -e "  状态   : systemctl status sing-box"
        echo -e "  日志   : journalctl -u sing-box -f"
        ;;
    standalone)
        echo -e "  状态   : ${CTL_BIN} status"
        echo -e "  日志   : tail -f ${SB_LOG}"
        ;;
    *)
        echo -e "  状态   : rc-service sing-box status   (或 /etc/init.d/sing-box status)"
        echo -e "  日志   : tail -f ${SB_LOG}"
        ;;
esac
echo -e "  改配置 : nano/vi ${SB_CONF} && $(svc_restart_hint)"
echo -e "  测试   : sing-box check -c ${SB_CONF}"
echo -e "  信息   : bash $0 info"
echo
echo -e "${YELLOW}提醒: 云服务器需在控制台安全组放行 TCP ${PORT}${NC}"
echo
echo -e "${BOLD}${GREEN}===================================================${NC}"
echo
