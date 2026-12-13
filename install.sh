#!/usr/bin/env bash
#
# xray-reality-onekey — Xray VLESS + TCP + REALITY + Vision 一键部署
#
# 用法：
#   bash install.sh                    # 默认端口 23456，SNI www.apple.com
#   bash install.sh -p 443 -s www.microsoft.com
#   bash install.sh info               # 查看节点链接
#   bash install.sh status             # 查看运行状态
#   bash install.sh uninstall          # 完全卸载
#
# 支持：Debian/Ubuntu/CentOS/Alpine，x86_64 / aarch64
#
set -euo pipefail

# ---------- 可调默认值 ----------
XRAY_VER="${XRAY_VER:-v24.9.30}"     # 24.9.30 对 mihomo / Clash.Meta 兼容面最广
PORT="${PORT:-23456}"
SNI="${SNI:-www.apple.com}"
INSTALL_DIR="${INSTALL_DIR:-/usr/local/bin}"
CONF_DIR="${CONF_DIR:-/usr/local/etc/xray}"
CONF_FILE="${CONF_DIR}/config.json"
SERVICE_NAME="xray"

# ---------- 颜色 ----------
if [ -t 1 ]; then
  RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'
  CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
else
  RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; NC=''
fi
info()  { printf "${CYAN}[信息]${NC} %s\n" "$*"; }
ok()    { printf "${GREEN}[成功]${NC} %s\n" "$*"; }
warn()  { printf "${YELLOW}[警告]${NC} %s\n" "$*"; }
err()   { printf "${RED}[错误]${NC} %s\n" "$*" >&2; }
die()   { err "$*"; exit 1; }

# ---------- 基础检查 ----------
need_root() {
  [ "$(id -u)" -eq 0 ] || die "请用 root 运行（sudo bash install.sh）"
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)   ARCH_ZIP="64";        ARCH_LABEL="amd64" ;;
    aarch64|arm64)  ARCH_ZIP="arm64-v8a"; ARCH_LABEL="arm64" ;;
    armv7l|armv7)   ARCH_ZIP="arm32-v7a"; ARCH_LABEL="arm32" ;;
    *) die "不支持的架构：$(uname -m)" ;;
  esac
}

detect_init() {
  if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    INIT="systemd"
  elif command -v rc-service >/dev/null 2>&1; then
    INIT="openrc"
  else
    INIT="none"
  fi
}

pkg_install() {
  local pkgs_apk="$*" pkgs_deb="$*"
  if command -v apk >/dev/null 2>&1; then
    apk add --no-cache $pkgs_apk >/dev/null 2>&1 || true
  elif command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $pkgs_deb >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q $pkgs_deb >/dev/null 2>&1 || true
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q $pkgs_deb >/dev/null 2>&1 || true
  fi
}

need_tools() {
  local missing=""
  for t in curl unzip openssl; do
    command -v "$t" >/dev/null 2>&1 || missing="$missing $t"
  done
  if [ -n "$missing" ]; then
    info "安装依赖:$missing"
    pkg_install curl unzip openssl ca-certificates
  fi
  for t in curl unzip openssl; do
    command -v "$t" >/dev/null 2>&1 || die "缺少 $t，请手动安装后重试"
  done
}

# ---------- 探测公网地址 ----------
# 优先 IPv6：NAT 容器/共享 IP 环境里，IPv4 往往是出口共用的，IPv6 才是机器独占
get_public_addr() {
  local a=""
  a=$(curl -6 -fsS -m 8 https://api6.ipify.org 2>/dev/null || true)
  if [ -z "$a" ]; then
    a=$(curl -4 -fsS -m 8 https://api.ipify.org 2>/dev/null || true)
  fi
  if [ -z "$a" ]; then
    a=$(curl -fsS -m 8 https://api.ip.sb/ip 2>/dev/null | tr -d ' \n' || true)
  fi
  printf '%s' "$a"
}

# 地址是 IPv6 时链接里要加方括号
fmt_host() {
  case "$1" in
    *:*) printf '[%s]' "$1" ;;
    *)   printf '%s' "$1" ;;
  esac
}

# ---------- SNI 双栈体检（本项目踩过的最大坑）----------
check_sni() {
  local host="$1" ok4=0 ok6=0 cn=""
  info "检查伪装站 $host 的连通性..."
  if curl -4 -sS -o /dev/null -m 6 "https://$host" 2>/dev/null; then ok4=1; fi
  if curl -6 -sS -o /dev/null -m 6 "https://$host" 2>/dev/null; then ok6=1; fi

  if [ $ok4 -eq 0 ] && [ $ok6 -eq 0 ]; then
    die "伪装站 $host 从本机 IPv4/IPv6 都不通，REALITY 会立刻断开。换一个站（-s 参数）"
  fi
  if [ $ok4 -eq 0 ]; then
    warn "$host 的 IPv4 不通（只有 IPv6 通）。若本机按 IPv4 连接会失败，建议换站"
  fi
  if [ $ok6 -eq 0 ]; then
    warn "$host 的 IPv6 不通（只有 IPv4 通）"
  fi

  cn=$(echo | timeout 8 openssl s_client -connect "$host:443" -servername "$host" 2>/dev/null \
        | openssl x509 -noout -subject 2>/dev/null | sed -n 's/.*CN *= *\([^,]*\).*/\1/p' | head -1)
  if [ -n "$cn" ]; then
    case "$cn" in
      *"$host"*|"$host") ok "证书 CN=$cn，与 SNI 匹配" ;;
      *\**)
        case "$cn" in
          \**."${host#*.}") ok "证书 CN=$cn（通配符覆盖 $host）" ;;
          *) warn "证书 CN=$cn 与 SNI=$host 不匹配，主动探测可能识别出来" ;;
        esac
        ;;
      *) warn "证书 CN=$cn 与 SNI=$host 不匹配，主动探测可能识别出来" ;;
    esac
  else
    warn "拿不到 $host 的证书，跳过 CN 校验"
  fi
}

# ---------- 生成参数 ----------
gen_uuid() {
  if [ -r /proc/sys/kernel/random/uuid ]; then
    cat /proc/sys/kernel/random/uuid
  else
    "$INSTALL_DIR/xray" uuid
  fi
}

gen_keypair() {
  local out
  out=$("$INSTALL_DIR/xray" x25519 2>/dev/null)
  # 输出格式随版本变：
  #   v24.x  -> "Private key: xxx" / "Public key: xxx"
  #   v25.x  -> "PrivateKey: xxx"  / "PublicKey: xxx"
  #   v26.x  -> "PrivateKey: xxx"  / "Password (PublicKey): xxx"
  PRIV=$(printf '%s\n' "$out" | awk -F': *' 'tolower($0) ~ /private/ {print $2; exit}')
  PUB=$(printf '%s\n' "$out" | awk -F': *' 'tolower($0) ~ /public/ {print $2; exit}')
  [ -n "$PRIV" ] && [ -n "$PUB" ] || die "生成 x25519 密钥失败"
}

gen_sid() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 4
  else
    head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n'
  fi
}

# ---------- 安装 Xray ----------
install_xray() {
  local url tmp
  url="https://github.com/XTLS/Xray-core/releases/download/${XRAY_VER}/Xray-linux-${ARCH_ZIP}.zip"
  tmp=$(mktemp -d)
  info "下载 Xray ${XRAY_VER} (${ARCH_LABEL})..."
  if ! curl -LfsS -m 300 -o "$tmp/x.zip" "$url"; then
    rm -rf "$tmp"
    die "下载失败。请检查网络，或换版本：XRAY_VER=v25.10.1 bash install.sh"
  fi
  unzip -o -q "$tmp/x.zip" -d "$tmp" || { rm -rf "$tmp"; die "解压失败"; }
  [ -f "$tmp/xray" ] || { rm -rf "$tmp"; die "压缩包里没有 xray 可执行文件"; }
  install -m 0755 "$tmp/xray" "$INSTALL_DIR/xray"
  rm -rf "$tmp"
  ok "已安装 $("$INSTALL_DIR/xray" version 2>/dev/null | head -1)"
}

# ---------- 写配置 ----------
write_config() {
  mkdir -p "$CONF_DIR"
  chmod 700 "$CONF_DIR"
  cat > "$CONF_FILE" <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": ${PORT},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "flow": "xtls-rprx-vision"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "dest": "${SNI}:443",
          "serverNames": [
            "${SNI}"
          ],
          "privateKey": "${PRIV}",
          "shortIds": [
            "${SID}"
          ],
          "minClientVer": "0.0.0",
          "maxClientVer": "99.99.99"
        }
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom"
    }
  ]
}
EOF
  chmod 600 "$CONF_FILE"
  "$INSTALL_DIR/xray" run -test -c "$CONF_FILE" >/dev/null 2>&1 \
    || die "配置校验失败，请运行 $INSTALL_DIR/xray run -test -c $CONF_FILE 查看原因"
  ok "配置已写入 $CONF_FILE"
}

# ---------- 注册服务 ----------
install_service() {
  case "$INIT" in
    systemd)
      cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=Xray Service (VLESS+TCP+REALITY+Vision)
After=network.target nss-lookup.target

[Service]
User=root
ExecStart=${INSTALL_DIR}/xray run -c ${CONF_FILE}
Restart=on-failure
RestartSec=3
LimitNOFILE=512000

[Install]
WantedBy=multi-user.target
EOF
      systemctl daemon-reload
      systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1
      systemctl restart "${SERVICE_NAME}"
      ;;
    openrc)
      cat > "/etc/init.d/${SERVICE_NAME}" <<EOF
#!/sbin/openrc-run
name="${SERVICE_NAME}"
description="Xray Service (VLESS+TCP+REALITY+Vision)"
command="${INSTALL_DIR}/xray"
command_args="run -c ${CONF_FILE}"
command_background=true
pidfile="/run/${SERVICE_NAME}.pid"
output_log="/var/log/${SERVICE_NAME}.log"
error_log="/var/log/${SERVICE_NAME}.log"
supervisor="supervise-daemon"
respawn_delay_seconds=3
respawn_max=0
EOF
      chmod 0755 "/etc/init.d/${SERVICE_NAME}"
      rc-update add "${SERVICE_NAME}" default >/dev/null 2>&1 || true
      rc-service "${SERVICE_NAME}" restart >/dev/null 2>&1 || rc-service "${SERVICE_NAME}" start
      ;;
    *)
      die "没有检测到 systemd / OpenRC，请手动把 $INSTALL_DIR/xray run -c $CONF_FILE 挂到守护进程"
      ;;
  esac
  sleep 2
  ok "服务已启动（$INIT）"
}

# ---------- 状态 / 链接 ----------
read_state() {
  [ -f "$CONF_FILE" ] || die "没找到配置 $CONF_FILE，先运行安装"
  UUID=$(sed -n 's/.*"id": *"\([^"]*\)".*/\1/p' "$CONF_FILE" | head -1)
  PRIV=$(sed -n 's/.*"privateKey": *"\([^"]*\)".*/\1/p' "$CONF_FILE" | head -1)
  # shortIds / serverNames 是 JSON 数组（多行），不能按单行 sed 抓
  SID=$(grep -A2 '"shortIds"' "$CONF_FILE" | sed -n 's/^[[:space:]]*"\([0-9a-fA-F]\{0,16\}\)".*/\1/p' | head -1)
  SNI=$(sed -n 's/.*"dest": *"\([^":]*\):443".*/\1/p' "$CONF_FILE" | head -1)
  [ -n "$SNI" ] || SNI=$(grep -A2 '"serverNames"' "$CONF_FILE" | sed -n 's/^[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
  PORT=$(sed -n 's/.*"port": *\([0-9]*\).*/\1/p' "$CONF_FILE" | head -1)
  [ -n "$UUID" ] && [ -n "$PRIV" ] && [ -n "$PORT" ] || die "解析配置失败"

  local out
  out=$("$INSTALL_DIR/xray" x25519 -i "$PRIV" 2>/dev/null || true)
  PUB=$(printf '%s\n' "$out" | awk -F': *' 'tolower($0) ~ /public/ {print $2; exit}')
  [ -n "$PUB" ] || die "从私钥推导公钥失败"
}

show_link() {
  read_state
  local addr host
  addr=$(get_public_addr)
  [ -n "$addr" ] || die "取不到公网地址，请手动把 IP 填进链接"
  host=$(fmt_host "$addr")
  local tag="Reality-${PORT}"

  printf "\n${BOLD}============ 节点信息 ============${NC}\n"
  printf "  地址      : %s\n" "$addr"
  printf "  端口      : %s\n" "$PORT"
  printf "  UUID      : %s\n" "$UUID"
  printf "  flow      : xtls-rprx-vision\n"
  printf "  security  : reality\n"
  printf "  SNI       : %s\n" "$SNI"
  printf "  公钥(pbk) : %s\n" "$PUB"
  printf "  shortId   : %s\n" "$SID"
  printf "  指纹(fp)  : chrome\n"
  printf "\n${BOLD}============ 分享链接 ============${NC}\n"
  printf "vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp&headerType=none#%s\n\n" \
    "$UUID" "$host" "$PORT" "$SNI" "$PUB" "$SID" "$tag"
}

show_status() {
  printf "\n"
  case "$INIT" in
    systemd) systemctl status "${SERVICE_NAME}" --no-pager -l 2>&1 | head -12 ;;
    openrc)  rc-service "${SERVICE_NAME}" status 2>&1 ;;
    *)       ps -eo pid,rss,args | grep '[x]ray run' || echo "未运行" ;;
  esac
  printf "\n监听：\n"
  (ss -lntp 2>/dev/null || netstat -lntp 2>/dev/null) | grep -E ":${PORT:-0}\b" || echo "  端口未监听"
  printf "\n内存：\n"
  local p
  p=$(pidof xray 2>/dev/null | awk '{print $1}')
  if [ -n "$p" ]; then
    grep -E 'VmRSS|RssAnon' "/proc/$p/status" 2>/dev/null | sed 's/^/  /'
  fi
  printf "\n"
}

# ---------- 卸载 ----------
do_uninstall() {
  info "停止并移除服务..."
  case "$INIT" in
    systemd)
      systemctl stop "${SERVICE_NAME}" 2>/dev/null || true
      systemctl disable "${SERVICE_NAME}" 2>/dev/null || true
      rm -f "/etc/systemd/system/${SERVICE_NAME}.service"
      systemctl daemon-reload
      ;;
    openrc)
      rc-service "${SERVICE_NAME}" stop 2>/dev/null || true
      rc-update del "${SERVICE_NAME}" default 2>/dev/null || true
      rm -f "/etc/init.d/${SERVICE_NAME}"
      ;;
  esac
  rm -f "$INSTALL_DIR/xray"
  rm -rf "$CONF_DIR"
  ok "已卸载（配置目录 $CONF_DIR 已删除）"
}

# ---------- 参数解析 ----------
ACTION="install"
while [ $# -gt 0 ]; do
  case "$1" in
    install|info|status|uninstall) ACTION="$1"; shift ;;
    -p|--port) PORT="${2:?}"; shift 2 ;;
    -s|--sni)  SNI="${2:?}";  shift 2 ;;
    -v|--version) XRAY_VER="${2:?}"; shift 2 ;;
    -h|--help)
      cat <<'USAGE'

xray-reality-onekey — Xray VLESS + TCP + REALITY + Vision 一键部署

用法：
  bash install.sh                          # 默认端口 23456，SNI www.apple.com
  bash install.sh -p 443 -s www.microsoft.com
  bash install.sh info                     # 查看节点链接
  bash install.sh status                   # 查看运行状态
  bash install.sh uninstall                # 完全卸载

参数：
  -p, --port     监听端口（默认 23456）
  -s, --sni      伪装站域名（默认 www.apple.com）
  -v, --version  Xray 版本（默认 v24.9.30）
  -h, --help     显示本帮助

支持：Debian / Ubuntu / CentOS / Alpine，x86_64 / aarch64
USAGE
      exit 0 ;;
    *) die "未知参数：$1（-h 看帮助）" ;;
  esac
done

case "$PORT" in
  ''|*[!0-9]*) die "端口必须是数字" ;;
esac
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "端口范围 1-65535"

# ---------- 主流程 ----------
detect_arch
detect_init

case "$ACTION" in
  install)
    need_root
    need_tools
    printf "\n${BOLD}Xray REALITY 一键部署${NC}\n"
    info "架构 $ARCH_LABEL | 端口 $PORT | SNI $SNI | 版本 $XRAY_VER | 初始化 $INIT"
    check_sni "$SNI"
    install_xray
    gen_keypair
    UUID=$(gen_uuid)
    SID=$(gen_sid)
    info "已生成 UUID / x25519 密钥对 / shortId"
    write_config
    install_service
    show_link
    warn "记得在服务商面板放行 ${PORT} 端口（云厂商的安全组 + 容器端口映射）"
    [ "$PORT" -ne 443 ] && warn "REALITY 监听非 443 端口会提高被识别概率，能用 443 就用 443"
    ;;
  info)     read_state; show_link ;;
  status)   show_status ;;
  uninstall) need_root; do_uninstall ;;
esac
