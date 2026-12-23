#!/usr/bin/env bash
###############################################################################
# Xray VLESS + Reality 一键安装脚本
#   无需域名 / 无需证书 / 无需面板 / 不依赖 systemd
#   - 自包含安装 Xray-core（兼容容器 / OpenVZ / Alpine / 无 systemd 环境）
#   - 自动生成 UUID / x25519 密钥 / shortId
#   - 自定义监听端口
#   - 常见 SNI 站点自动实测延迟并按延迟选择
#   - systemd / OpenRC / 后台进程 自动适配 + 开机自启
#   - 自动输出 vless:// 客户端链接 + 二维码
# 支持: Debian/Ubuntu/CentOS/RHEL/Fedora/Alpine  架构: x86_64/arm64/armv7/...
###############################################################################
set -uo pipefail
# ----------------------------- 颜色 -----------------------------------------
RED='\033[31m'; GREEN='\033[32m'; YELLOW='\033[33m'; CYAN='\033[36m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERR ]${NC} $*" >&2; }
title() { echo -e "${CYAN}============================================================${NC}"; }

# ----------------------------- 前置检查 -------------------------------------
[[ $EUID -ne 0 ]] && { error "请用 root 运行：sudo bash $0"; exit 1; }
if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
  info "安装 curl ..."
  if command -v apt >/dev/null 2>&1; then apt update -y && apt install -y curl
  elif command -v dnf >/dev/null 2>&1; then dnf install -y curl
  elif command -v yum >/dev/null 2>&1; then yum install -y curl
  elif command -v apk >/dev/null 2>&1; then apk add --no-cache curl
  fi
fi

# ----------------------------- 交互配置 -------------------------------------
title
echo -e "${CYAN}        Xray VLESS + Reality 一键安装（无域名/无证书/无面板）${NC}"
title

# 1) 端口
read -rp "请输入监听端口 [默认 443]: " IN_PORT
IN_PORT=${IN_PORT:-443}
if ! [[ "$IN_PORT" =~ ^[0-9]+$ ]] || [ "$IN_PORT" -lt 1 ] || [ "$IN_PORT" -gt 65535 ]; then
  error "端口不合法"; exit 1
fi

# 2) 伪装目标站（SNI），必须是支持 TLS1.3 + H2 的真实站点
#    常见候选站点列表：逐一实测 TLS 握手延迟后展示，供按延迟选择
CANDIDATES=(
  # —— 全球大厂 / CDN 节点密集 ——
  "www.microsoft.com"
  "www.apple.com"
  "www.cloudflare.com"
  "addons.mozilla.org"
  "www.amazon.com"
  "www.bing.com"
  "dl.google.com"
  "www.icloud.com"
  "swdist.apple.com"
  "www.wikipedia.org"
  "www.mozilla.org"
  "www.python.org"
  # —— 硬件 / 云 / 企业 ——
  "www.nvidia.com"
  "www.amd.com"
  "www.intel.com"
  "www.tesla.com"
  "www.oracle.com"
  "www.ibm.com"
  "www.dell.com"
  "www.hp.com"
  "www.adobe.com"
  "www.digitalocean.com"
  "www.jetbrains.com"
  # —— 流媒体 / 社交 / 游戏 ——
  "www.samsung.com"
  "www.spotify.com"
  "www.twitch.tv"
  "gateway.icloud.com"
  "steamcommunity.com"
  "www.speedtest.net"
  "speed.cloudflare.com"
  "www.uptimerobot.com"
  # —— 亚洲区（对日 / 韩 / 港 / 新 VPS 友好）——
  "www.lovelive-anime.jp"
  "www.yahoo.co.jp"
  "www.rakuten.co.jp"
  "www.naver.com"
  "www.daum.net"
  "time.is"
)
# 测量到目标站的延迟（毫秒）：优先 TLS 握手耗时，失败则回退 TCP 连接耗时
probe_latency() {
  local host="$1" out app conn t
  out=$(curl -o /dev/null -s --max-time 5 -w '%{time_appconnect} %{time_connect}' "https://$host/" 2>/dev/null || true)
  app=$(echo "$out" | awk '{print $1}')
  conn=$(echo "$out" | awk '{print $2}')
  t="$app"
  [[ -z "$t" || "$t" == "0.000000" ]] && t="$conn"
  [[ -z "$t" || "$t" == "0.000000" ]] && return 0
  awk -v x="$t" 'BEGIN{printf "%.0f", x*1000}'
}

echo ""
echo "正在实测各候选站点的 TLS 握手延迟（并行测试，约需数秒）..."
declare -a LAT
_tmpd=$(mktemp -d)
for _i in "${!CANDIDATES[@]}"; do
  ( probe_latency "${CANDIDATES[$_i]}" > "${_tmpd}/${_i}" ) &
done
wait || true
for _i in "${!CANDIDATES[@]}"; do
  LAT[$_i]=$(cat "${_tmpd}/${_i}" 2>/dev/null || true)
done
rm -rf "${_tmpd}"

# 找出延迟最低的候选
best_idx=-1; best_val=""
for _i in "${!CANDIDATES[@]}"; do
  _m="${LAT[$_i]}"
  [[ -z "$_m" ]] && continue
  if [[ -z "$best_val" || "$_m" -lt "$best_val" ]]; then best_val="$_m"; best_idx="$_i"; fi
done

echo ""
echo "请选择伪装的目标网站 (SNI / dest)："
echo "（延迟为 TLS 握手 RTT，越低握手越快；需支持 TLS1.3 + HTTP/2）"
for _i in "${!CANDIDATES[@]}"; do
  _n=$(( _i + 1 ))
  _h="${CANDIDATES[$_i]}"
  _m="${LAT[$_i]}"
  if [[ -n "$_m" ]]; then _lab="${_m} ms"; else _lab="超时 / 不支持 TLS1.3"; fi
  if [[ "$_i" == "$best_idx" ]]; then _star="  ⭐推荐"; else _star=""; fi
  printf "  %2d) %-28s %-22s%s\n" "$_n" "$_h" "$_lab" "$_star"
done
echo "   c) 自定义"
DEFAULT_IDX=1
[[ "$best_idx" -ge 0 ]] && DEFAULT_IDX=$(( best_idx + 1 ))
read -rp "选择 [默认自动选最低延迟 ${DEFAULT_IDX}]: " SNI_CHOICE

if [[ -z "${SNI_CHOICE:-}" ]]; then
  if [[ "$best_idx" -ge 0 ]]; then DEST_HOST="${CANDIDATES[$best_idx]}"; else DEST_HOST="www.microsoft.com"; fi
elif [[ "$SNI_CHOICE" =~ ^[0-9]+$ ]] && (( SNI_CHOICE >= 1 && SNI_CHOICE <= ${#CANDIDATES[@]} )); then
  DEST_HOST="${CANDIDATES[$(( SNI_CHOICE - 1 ))]}"
elif [[ "${SNI_CHOICE,,}" == "c" ]]; then
  read -rp "请输入目标域名(不带端口): " DEST_HOST
  [[ -z "${DEST_HOST:-}" ]] && DEST_HOST="www.microsoft.com"
else
  warn "输入无效，已自动选择最低延迟站点"
  if [[ "$best_idx" -ge 0 ]]; then DEST_HOST="${CANDIDATES[$best_idx]}"; else DEST_HOST="www.microsoft.com"; fi
fi
[[ -z "${DEST_HOST:-}" ]] && DEST_HOST="www.microsoft.com"
info "已选择 SNI: ${DEST_HOST}"
DEST="${DEST_HOST}:443"

# ----------------------------- 安装 Xray ------------------------------------
# 自包含安装，不依赖系统 systemd（兼容容器 / OpenVZ / Alpine / 无 init 环境）
XRAY_BIN="/usr/local/bin/xray"
info "安装 Xray-core（自包含，不依赖 systemd）..."
if [[ -x "$XRAY_BIN" ]]; then
  info "检测到已安装的 Xray，跳过下载"
else
  case "$(uname -m)" in
    i386|i686)      XRAY_MACHINE="32" ;;
    amd64|x86_64)   XRAY_MACHINE="64" ;;
    armv6l)         XRAY_MACHINE="arm32-v6" ;;
    armv7|armv7l)   XRAY_MACHINE="arm32-v7a" ;;
    armv8|aarch64)  XRAY_MACHINE="arm64-v8a" ;;
    mips)           XRAY_MACHINE="mips32" ;;
    mipsle)         XRAY_MACHINE="mips32le" ;;
    mips64)         XRAY_MACHINE="mips64" ;;
    mips64le)       XRAY_MACHINE="mips64le" ;;
    ppc64)          XRAY_MACHINE="ppc64" ;;
    ppc64le)        XRAY_MACHINE="ppc64le" ;;
    riscv64)        XRAY_MACHINE="riscv64" ;;
    s390x)          XRAY_MACHINE="s390x" ;;
    *) error "不支持的架构: $(uname -m)"; exit 1 ;;
  esac
  _tmpd=$(mktemp -d)
  _zip="${_tmpd}/xray.zip"
  _mirrors=(
    "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XRAY_MACHINE}.zip"
    "https://ghfast.top/https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XRAY_MACHINE}.zip"
    "https://gh-proxy.com/https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XRAY_MACHINE}.zip"
  )
  _ok=0
  for _url in "${_mirrors[@]}"; do
    info "下载: ${_url}"
    if command -v curl >/dev/null 2>&1; then
      curl -fL --retry 2 --connect-timeout 10 -o "$_zip" "$_url" && { _ok=1; break; }
    else
      wget -O "$_zip" "$_url" && { _ok=1; break; }
    fi
  done
  [[ "$_ok" -eq 1 && -s "$_zip" ]] || { error "下载 Xray 失败（GitHub 及镜像均不可用）"; exit 1; }
  if command -v unzip >/dev/null 2>&1; then
    unzip -o "$_zip" -d "$_tmpd" >/dev/null
  elif command -v busybox >/dev/null 2>&1; then
    busybox unzip -o "$_zip" -d "$_tmpd" >/dev/null
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import sys,zipfile;zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$_zip" "$_tmpd"
  else
    error "缺少 unzip，请先安装: apt install unzip / apk add unzip / yum install unzip"; exit 1
  fi
  [[ -f "${_tmpd}/xray" ]] || { error "解压后未找到 xray 可执行文件"; exit 1; }
  install -m 0755 "${_tmpd}/xray" "$XRAY_BIN"
  rm -rf "$_tmpd"
fi
[[ -x "$XRAY_BIN" ]] || { error "Xray 安装失败"; exit 1; }
info "Xray 版本: $($XRAY_BIN version | head -n1)"

# ----------------------------- 生成密钥 -------------------------------------
info "生成 UUID ..."
UUID=$($XRAY_BIN uuid)
info "生成 x25519 密钥对 ..."
KEYS=$($XRAY_BIN x25519)
PRIVATE_KEY=$(echo "$KEYS" | grep -i 'private' | awk '{print $NF}' || true)
PUBLIC_KEY=$(echo  "$KEYS" | grep -i 'public'  | awk '{print $NF}' || true)
if [[ -z "$PRIVATE_KEY" || -z "$PUBLIC_KEY" ]]; then
  # 兼容旧版输出格式
  PRIVATE_KEY=$(echo "$KEYS" | sed -n '1p' | awk '{print $NF}')
  PUBLIC_KEY=$(echo  "$KEYS" | sed -n '2p' | awk '{print $NF}')
fi
[[ -z "$PRIVATE_KEY" || -z "$PUBLIC_KEY" ]] && { error "密钥生成失败:\n$KEYS"; exit 1; }

info "生成 shortId ..."
SHORT_ID=$(openssl rand -hex 8 2>/dev/null || head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')

# ----------------------------- 写配置 ---------------------------------------
info "写入配置文件 /usr/local/etc/xray/config.json ..."
mkdir -p /usr/local/etc/xray
cat > /usr/local/etc/xray/config.json <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": ${IN_PORT},
      "protocol": "vless",
      "settings": {
        "clients": [
          { "id": "${UUID}", "flow": "xtls-rprx-vision" }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${DEST}",
          "xver": 0,
          "serverNames": [ "${DEST_HOST}" ],
          "privateKey": "${PRIVATE_KEY}",
          "shortIds": [ "${SHORT_ID}" ]
        }
      },
      "sniffing": { "enabled": true, "destOverride": [ "http", "tls", "quic" ] }
    }
  ],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "block" }
  ]
}
EOF

# 校验配置
$XRAY_BIN run -test -config /usr/local/etc/xray/config.json && info "配置校验通过"

# ----------------------------- 启动服务 -------------------------------------
info "启动并设置开机自启 ..."
if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
  # ---- systemd ----
  cat > /etc/systemd/system/xray.service <<'UNIT'
[Unit]
Description=Xray Service
After=network.target nss-lookup.target

[Service]
User=root
ExecStart=/usr/local/bin/xray run -config /usr/local/etc/xray/config.json
Restart=on-failure
RestartSec=5
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable xray >/dev/null 2>&1 || true
  systemctl restart xray
  sleep 1
  systemctl is-active --quiet xray && info "Xray 运行中 ✅ (systemd)" || { error "启动失败，查看: journalctl -u xray -n 50"; exit 1; }
  INIT_MODE="systemd"
elif command -v rc-service >/dev/null 2>&1 && [[ -d /etc/init.d ]]; then
  # ---- OpenRC (Alpine 等) ----
  cat > /etc/init.d/xray <<'INIT'
#!/sbin/openrc-run
name="xray"
command="/usr/local/bin/xray"
command_args="run -config /usr/local/etc/xray/config.json"
command_background="yes"
pidfile="/run/xray.pid"
output_log="/var/log/xray.log"
error_log="/var/log/xray.log"
depend() { need net; }
INIT
  chmod +x /etc/init.d/xray
  rc-update add xray default >/dev/null 2>&1 || true
  rc-service xray restart >/dev/null 2>&1 || rc-service xray start || { error "启动失败"; exit 1; }
  sleep 1
  info "Xray 运行中 ✅ (OpenRC)"
  INIT_MODE="openrc"
else
  # ---- 通用兜底：后台常驻 + crontab 开机自启 ----
  warn "未检测到 systemd/OpenRC，使用后台进程模式"
  command -v pkill >/dev/null 2>&1 && pkill -f 'xray run -config' >/dev/null 2>&1 || true
  nohup "$XRAY_BIN" run -config /usr/local/etc/xray/config.json >/var/log/xray.log 2>&1 &
  sleep 1
  if command -v pgrep >/dev/null 2>&1 && pgrep -f 'xray run -config' >/dev/null 2>&1; then
    if command -v crontab >/dev/null 2>&1; then
      ( crontab -l 2>/dev/null | grep -v 'xray run -config'; echo "@reboot /usr/local/bin/xray run -config /usr/local/etc/xray/config.json >/var/log/xray.log 2>&1 &" ) | crontab - 2>/dev/null || true
    fi
    info "Xray 运行中 ✅ (后台进程，日志 /var/log/xray.log)"
    INIT_MODE="background"
  else
    error "启动失败，查看 /var/log/xray.log"; exit 1
  fi
fi

# ----------------------------- 放行防火墙 -----------------------------------
info "尝试放行防火墙端口 ${IN_PORT} ..."
if command -v ufw >/dev/null 2>&1; then ufw allow "${IN_PORT}/tcp" >/dev/null 2>&1 || true
elif command -v firewall-cmd >/dev/null 2>&1; then firewall-cmd --permanent --add-port="${IN_PORT}/tcp" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 || true
fi
# 提示云厂商安全组需手动放行

# ----------------------------- 获取公网 IP ----------------------------------
SERVER_IP=$(curl -s4 --max-time 5 https://api.ipify.org || curl -s4 --max-time 5 https://ifconfig.me || echo "你的服务器IP")

# ----------------------------- 输出结果 -------------------------------------
CLIENT_LINK="vless://${UUID}@${SERVER_IP}:${IN_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${DEST_HOST}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp&headerType=none#Reality-${SERVER_IP}"

echo ""
title
echo -e "${GREEN}            ✅ 安装完成，以下是客户端配置信息${NC}"
title
echo -e "地址(Address)  : ${CYAN}${SERVER_IP}${NC}"
echo -e "端口(Port)     : ${CYAN}${IN_PORT}${NC}"
echo -e "UUID           : ${CYAN}${UUID}${NC}"
echo -e "流控(Flow)     : ${CYAN}xtls-rprx-vision${NC}"
echo -e "传输(Network)  : ${CYAN}tcp${NC}"
echo -e "安全(Security) : ${CYAN}reality${NC}"
echo -e "SNI            : ${CYAN}${DEST_HOST}${NC}"
echo -e "公钥(PublicKey): ${CYAN}${PUBLIC_KEY}${NC}"
echo -e "指纹(Fingerprint): ${CYAN}chrome${NC}"
echo -e "ShortId        : ${CYAN}${SHORT_ID}${NC}"
echo ""
echo -e "${YELLOW}客户端分享链接 (可直接导入 v2rayN / Nekobox / Shadowrocket 等):${NC}"
echo -e "${GREEN}${CLIENT_LINK}${NC}"
echo ""

# ----------------------------- 二维码 ---------------------------------------
if command -v qrencode >/dev/null 2>&1; then
  qrencode -t ANSIUTF8 "$CLIENT_LINK"
else
  warn "未安装 qrencode，跳过二维码。可安装: apt install qrencode"
fi

# 保存信息
cat > /root/reality-info.txt <<EOF
安装时间: $(date '+%F %T')
地址: ${SERVER_IP}
端口: ${IN_PORT}
UUID: ${UUID}
Flow: xtls-rprx-vision
Security: reality
SNI: ${DEST_HOST}
PublicKey: ${PUBLIC_KEY}
ShortId: ${SHORT_ID}
分享链接: ${CLIENT_LINK}
EOF
info "以上信息已保存到 /root/reality-info.txt"
echo ""
case "${INIT_MODE:-}" in
  systemd) echo "常用命令： systemctl status xray | systemctl restart xray | journalctl -u xray -f" ;;
  openrc)  echo "常用命令： rc-service xray status | rc-service xray restart | tail -f /var/log/xray.log" ;;
  *)       echo "常用命令： pgrep -af 'xray run' ; pkill -f 'xray run' ; /usr/local/bin/xray run -config /usr/local/etc/xray/config.json &" ;;
esac
