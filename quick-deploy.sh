#!/bin/sh
# ============================================================================
# ESP32 Trojan-Go 一键部署（通用 Linux 版）
# 支持发行版：Debian / Ubuntu / CentOS / RHEL / Fedora / Rocky / Alma /
#             Alpine / openSUSE / Arch / Manjaro / Void / OpenWrt / 各类容器
# 支持包管理：apt / apk / dnf / yum / zypper / pacman / opkg / xbps
# 支持服务管理：systemd / OpenRC / SysV init / rc.local / 无 init 容器
# 用法：./quick-deploy.sh   或   sh quick-deploy.sh
#       （Alpine 等没有 bash 的系统会自动装好 bash 再继续，不用手动处理）
#       指定域名：DOMAIN=trojan.xxx.com ./quick-deploy.sh
#       无域名：  DOMAIN= ./quick-deploy.sh
#       换端口：  PORT=12443 ./quick-deploy.sh（默认 443）
#       只调优：  TUNE_ONLY=1 ./quick-deploy.sh（不重装，只开 BBR + 调 TCP）
# ============================================================================

# 兼容 Alpine 等没有 bash 的精简系统：先用 sh 跑起来，自动装 bash 后重新执行
if [ -z "$BASH_VERSION" ]; then
  if ! command -v bash >/dev/null 2>&1; then
    echo "未检测到 bash，尝试自动安装..."
    if command -v apk >/dev/null 2>&1; then
      apk add --no-cache bash >/dev/null 2>&1
    elif command -v apt-get >/dev/null 2>&1; then
      apt-get update >/dev/null 2>&1
      DEBIAN_FRONTEND=noninteractive apt-get install -y bash >/dev/null 2>&1
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y bash >/dev/null 2>&1
    elif command -v yum >/dev/null 2>&1; then
      yum install -y bash >/dev/null 2>&1
    elif command -v zypper >/dev/null 2>&1; then
      zypper --non-interactive install bash >/dev/null 2>&1
    elif command -v pacman >/dev/null 2>&1; then
      pacman -Sy --noconfirm --needed bash >/dev/null 2>&1
    elif command -v opkg >/dev/null 2>&1; then
      opkg update >/dev/null 2>&1
      opkg install bash >/dev/null 2>&1
    elif command -v xbps-install >/dev/null 2>&1; then
      xbps-install -Sy bash >/dev/null 2>&1
    fi
  fi
  if command -v bash >/dev/null 2>&1; then
    exec bash "$0" "$@"
  fi
  echo "自动安装 bash 失败，请先手动安装 bash，再用 ./quick-deploy.sh 运行"
  exit 1
fi
set -e

# ---------- 颜色 ----------
GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
ok() { echo -e "${GREEN}✅ $*${NC}"; }
fail() { echo -e "${RED}❌ $*${NC}"; exit 1; }
warn() { echo -e "${YELLOW}⚠️  $*${NC}"; }
info() { echo -e "${CYAN}→ $*${NC}"; }

[ "$(id -u)" = "0" ] || fail "请用 root 运行（sudo -i 后重新执行）"

# ---------- 参数 ----------
TUNE_ONLY=${TUNE_ONLY:-0}
CHECK_ONLY=${CHECK_ONLY:-0}
case "${1:-}" in
  --tune|-t)  TUNE_ONLY=1; shift ;;
  --check|-c) CHECK_ONLY=1; shift ;;
esac
DOMAIN=${DOMAIN:-${1:-""}}
PASSWORD=${PASSWORD:-${2:-""}}
# 服务端监听端口，同时也是板子补丁里要填的端口（默认 443）
PORT=${PORT:-443}
TROJAN_VER="${TROJAN_VER:-v0.10.6}"
TROJAN_DIR="/usr/local/bin/trojan-go"
TROJAN_BIN="$TROJAN_DIR/trojan-go"
CFG_FILE="/etc/trojan-go/config.json"
LOG_FILE="/var/log/trojan-go.log"
PID_FILE="/var/run/trojan-go.pid"

# ---------- 系统调优：BBR + TCP 缓冲区 ----------
# 高延迟 / 丢包线路上（例如中美 300ms、25% 丢包），默认 cubic 会把吞吐压到 1/5；
# BBR 不靠丢包判断拥塞，通常能提升 2~5 倍。容器 VPS 可能无权改内核参数，
# 失败只告警，不影响部署。
tune_system() {
  info "系统调优：BBR + TCP 缓冲区..."
  echo "  内核: $(uname -r)"

  if ! command -v sysctl >/dev/null 2>&1; then
    warn "系统没有 sysctl 命令，跳过内核调优（不影响部署）"
    return 0
  fi

  SYSCTL_FILE=/etc/sysctl.d/99-trojan-esp32.conf
  mkdir -p /etc/sysctl.d 2>/dev/null || true
  cat > "$SYSCTL_FILE" <<'SYSCTL_EOF' 2>/dev/null || true
# ESP32 音频流优化：BBR + 大缓冲区 + MTU 探测
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_notsent_lowat = 16384
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 8192
fs.file-max = 1000000
SYSCTL_EOF

  # 加载 BBR 模块（已内置则忽略）
  modprobe tcp_bbr 2>/dev/null || true

  # 逐条 apply：容器里部分键不存在或只读，失败不中断
  APPLIED=0; LIMITED=0; SKIPPED=0
  if [ -f "$SYSCTL_FILE" ]; then
    while IFS= read -r line; do
      case "$line" in ''|'#'*) continue ;; esac
      key=$(echo "${line%%=*}" | tr -d ' ')
      val=$(echo "${line#*=}" | sed 's/^ *//')
      # 容器不暴露 default_qdisc，直接跳过，不算失败
      if [ ! -e "/proc/sys/$(echo "$key" | tr '.' '/')" ]; then
        SKIPPED=$((SKIPPED + 1))
        continue
      fi
      if sysctl -w "$key=$val" >/dev/null 2>&1; then
        APPLIED=$((APPLIED + 1))
      else
        LIMITED=$((LIMITED + 1))
      fi
    done < "$SYSCTL_FILE"
  else
    warn "写不了 $SYSCTL_FILE，跳过配置文件持久化"
  fi

  CC=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo unknown)
  if [ -r /proc/sys/net/core/default_qdisc ]; then
    QDISC=$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || echo unknown)
  else
    QDISC="容器不暴露"
  fi
  echo "  拥塞控制: $CC    队列: $QDISC    生效 $APPLIED 项，跳过 $SKIPPED 项，受限 $LIMITED 项"

  if [ "$CC" = "bbr" ]; then
    ok "BBR 已启用（丢包线路吞吐通常提升 2~5 倍）"
  else
    warn "BBR 没有启用（当前 $CC）。容器 VPS 常见原因："
    warn "  · 宿主机内核低于 4.9，或没有 tcp_bbr 模块"
    warn "  · /proc/sys 只读，容器无权改内核参数"
    warn "  可以在商家面板找「BBR / 加速」开关，或开工单让客服开启；不改也能正常使用。"
  fi

  if [ "$QDISC" = "容器不暴露" ]; then
    info "容器不暴露 default_qdisc，跳过检查（不影响 BBR）"
  elif [ "$QDISC" = "fq" ] || [ "$QDISC" = "fq_codel" ]; then
    ok "队列调度 $QDISC 正常"
  else
    warn "队列调度是 $QDISC，建议 fq（BBR 的配套队列）"
  fi
}

# 部署后自检：一条命令看 BBR、缓冲、端口、服务状态
check_system() {
  echo ""
  echo "============================================"
  echo " 系统自检（BBR / 缓冲 / 端口 / 服务）"
  echo "============================================"
  echo "内核: $(uname -r)"
  CC=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo unknown)
  echo "拥塞控制: $CC"
  if [ -r /proc/sys/net/core/default_qdisc ]; then
    echo "队列调度: $(cat /proc/sys/net/core/default_qdisc)"
  else
    echo "队列调度: 容器不暴露（不影响 BBR）"
  fi
  echo "接收缓冲: $(cat /proc/sys/net/ipv4/tcp_rmem 2>/dev/null || echo unknown)"
  echo "发送缓冲: $(cat /proc/sys/net/ipv4/tcp_wmem 2>/dev/null || echo unknown)"
  if lsmod 2>/dev/null | grep -q tcp_bbr; then
    echo "tcp_bbr: 已加载"
  else
    echo "tcp_bbr: 未加载（可能内核内置）"
  fi
  echo "ss: $(command -v ss 2>/dev/null || echo 缺失)    tc: $(command -v tc 2>/dev/null || echo 缺失)"

  if [ "$CC" = "bbr" ]; then
    ok "BBR 已开启"
  else
    warn "BBR 未开启，执行：TUNE_ONLY=1 $0"
  fi

  if command -v ss >/dev/null 2>&1; then
    if ss -tln 2>/dev/null | grep -q ":$PORT[[:space:]]"; then
      ok "$PORT 端口在监听"
    else
      warn "$PORT 端口没监听"
    fi
    echo "当前连接的拥塞算法统计："
    ss -tin 2>/dev/null | grep -o 'bbr\|cubic' | sort | uniq -c || true
  else
    HEXPORT=$(printf '%04X' "$PORT")
    if grep -q ":$HEXPORT" /proc/net/tcp 2>/dev/null || grep -q ":$HEXPORT" /proc/net/tcp6 2>/dev/null; then
      ok "$PORT 端口在监听（/proc 检查）"
    else
      warn "$PORT 端口没监听"
    fi
    warn "没有 ss，先安装 iproute2 再看每条连接的算法"
  fi

  case "$INIT_SYS" in
    systemd) systemctl is-active trojan-go 2>/dev/null || true ;;
    openrc)  rc-service trojan-go status 2>/dev/null || true ;;
    procd|sysv) [ -x /etc/init.d/trojan-go ] && /etc/init.d/trojan-go status 2>/dev/null || true ;;
    *) ps -ef 2>/dev/null | grep -v grep | grep trojan-go || warn "没发现 trojan-go 进程" ;;
  esac
}

# ---------- 1. 环境检测 ----------
echo ""
echo "============================================"
echo " ESP32 Trojan-Go 一键部署脚本"
echo "============================================"
echo ""

if [ "$TUNE_ONLY" = "1" ]; then
  echo " 仅系统调优模式（不重装 trojan-go）"
  echo "============================================"
  echo ""
  tune_system
  echo ""
  ok "调优完成，不需要重启 trojan-go"
  exit 0
fi

info "检测环境..."

PID1=$(cat /proc/1/comm 2>/dev/null || echo "unknown")

# 包管理器（按优先级探测；找不到也不退出，后面会给出提示）
PKG_MGR=""
for pm in apt-get apk dnf yum zypper pacman opkg xbps-install; do
  if command -v "$pm" >/dev/null 2>&1; then PKG_MGR="$pm"; break; fi
done

# 服务管理器（容器里可能装了 systemctl 但 PID1 不是 systemd，必须以 /run/systemd/system 为准）
INIT_SYS="none"
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  INIT_SYS="systemd"
elif command -v rc-service >/dev/null 2>&1 && [ -d /etc/init.d ]; then
  INIT_SYS="openrc"
elif [ -f /etc/openwrt_release ] && [ -d /etc/init.d ]; then
  INIT_SYS="procd"
elif [ -d /etc/init.d ] && command -v service >/dev/null 2>&1; then
  INIT_SYS="sysv"
fi

# 各组件存在性
has() { command -v "$1" >/dev/null 2>&1 && echo 1 || echo 0; }
HAS_UFW=$(has ufw)
HAS_FIREWALLD=$(has firewall-cmd)
HAS_IPT=$(has iptables)
HAS_NFT=$(has nft)
HAS_CURL=$(has curl)
HAS_WGET=$(has wget)
HAS_OPENSSL=$(has openssl)
HAS_CERTBOT=$(has certbot)
HAS_NOHUP=$(has nohup)
HAS_SETSID=$(has setsid)
HAS_PKILL=$(has pkill)
HAS_UNZIP=$(has unzip)
HAS_PYTHON3=$(has python3)
HAS_SS=$(has ss)
HAS_NETSTAT=$(has netstat)

case "$(uname -m)" in
  x86_64|amd64)      TG_ARCH="amd64" ;;
  aarch64|arm64)     TG_ARCH="arm64" ;;
  armv7l|armv7|armv8l) TG_ARCH="armv7" ;;
  i386|i486|i586|i686) TG_ARCH="386" ;;
  *) fail "不支持的 CPU 架构: $(uname -m)（支持 x86_64 / arm64 / armv7 / i386）" ;;
esac

echo "  PID1:        $PID1"
echo "  包管理器:    ${PKG_MGR:-未找到}"
echo "  服务管理:    $INIT_SYS"
echo "  防火墙:      ufw=$HAS_UFW firewalld=$HAS_FIREWALLD iptables=$HAS_IPT nft=$HAS_NFT"
echo "  curl/wget:   $HAS_CURL/$HAS_WGET"
echo "  openssl:     $HAS_OPENSSL"
echo "  certbot:     $HAS_CERTBOT"
echo "  nohup/setsid/pkill: $HAS_NOHUP/$HAS_SETSID/$HAS_PKILL"
echo "  unzip/python3: $HAS_UNZIP/$HAS_PYTHON3"
echo "  架构:        $TG_ARCH"

# ---------- NAT / 容器机检测 ----------
# 实测教训：NAT 容器机（内网 10.x + 公网共享 IP）上，监听端口 ≠ 外部可连端口，
# 必须靠商家面板把「外部端口」映射到「本机内网 IP:端口」，且补丁里填外部端口。
PUB_IP=""
if [ "$HAS_CURL" = "1" ]; then
  PUB_IP=$(curl -4 -s --max-time 5 https://api.ipify.org 2>/dev/null || true)
elif [ "$HAS_WGET" = "1" ]; then
  PUB_IP=$(wget -4 -qO- --timeout=5 https://api.ipify.org 2>/dev/null || true)
fi
LOCAL_IPS=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1)
IS_NAT=0
for _ip in $LOCAL_IPS; do
  case "$_ip" in
    10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) IS_NAT=1 ;;
  esac
done
if [ "$IS_NAT" = "1" ]; then
  echo ""
  warn "检测到本机使用内网地址（NAT 容器机）"
  echo "     公网 IP: ${PUB_IP:-未知}   内网 IP: $LOCAL_IPS"
  echo "     这类机器必须到商家面板配置端口映射："
  echo "         外部端口  →  ${LOCAL_IPS}:${PORT}"
  echo "     板子补丁里的 port 要填【外部端口】，不是 ${PORT}。"
  echo "     面板用「自动分配」每次同步都可能换号，建议手动固定一个外部端口。"
fi

# 无 pkill 时的兜底：按命令行关键字结束进程
kill_pattern() {
  if [ "$HAS_PKILL" = "1" ]; then
    pkill -f "$1" 2>/dev/null || true
  else
    ps -ef 2>/dev/null | grep -v grep | grep "$1" | awk '{print $2}' | while read -r _pid; do
      [ -n "$_pid" ] && kill "$_pid" 2>/dev/null || true
    done
  fi
}

# 自检模式：只检查，不安装、不修改任何东西
if [ "$CHECK_ONLY" = "1" ]; then
  check_system
  exit 0
fi


# ---------- 2. 基础依赖 ----------
echo ""
info "步骤 1/5: 准备依赖..."

export DEBIAN_FRONTEND=noninteractive

# 包名在不同发行版里的差异
pkg_name() {
  case "$1" in
    openssl)
      [ "$PKG_MGR" = "opkg" ] && echo "openssl-util" || echo "openssl" ;;
    python3)
      [ "$PKG_MGR" = "pacman" ] && echo "python" || echo "python3" ;;
    ss)
      case "$PKG_MGR" in
        opkg)   echo "ip-full" ;;
        dnf|yum) echo "iproute" ;;
        *)      echo "iproute2" ;;
      esac ;;
    *) echo "$1" ;;
  esac
}

install_pkgs() {
  [ -n "$PKG_MGR" ] || { echo "  找不到包管理器，请手动安装：$*"; return 1; }
  case "$PKG_MGR" in
    apt-get)
      apt-get update 2>&1 | tail -3
      apt-get install -y "$@" 2>&1 | tail -5 ;;
    apk)
      apk add --no-cache "$@" 2>&1 | tail -5 ;;
    dnf)
      dnf install -y "$@" 2>&1 | tail -5 ;;
    yum)
      yum install -y "$@" 2>&1 | tail -5 ;;
    zypper)
      zypper --non-interactive install "$@" 2>&1 | tail -5 ;;
    pacman)
      pacman -Sy --noconfirm --needed "$@" 2>&1 | tail -5 ;;
    opkg)
      opkg update >/dev/null 2>&1 || true
      opkg install "$@" 2>&1 | tail -5 ;;
    xbps-install)
      xbps-install -Sy "$@" 2>&1 | tail -5 ;;
    *)
      echo "  未知包管理器: $PKG_MGR"
      return 1 ;;
  esac
}

# 收集缺失的基础命令，按发行版映射包名后一次性安装
MISSING=""
for cmd in curl unzip openssl python3 ss; do
  command -v "$cmd" >/dev/null 2>&1 || MISSING="$MISSING $(pkg_name "$cmd")"
done
if [ -n "$MISSING" ]; then
  info "缺少:$MISSING，尝试自动安装..."
  install_pkgs $MISSING || true
fi

# Alpine 的 iproute2 拆成子包，ss 可能在 iproute2-ss 里
if ! command -v ss >/dev/null 2>&1 && [ "$PKG_MGR" = "apk" ]; then
  apk add --no-cache iproute2-ss >/dev/null 2>&1 || true
fi

command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || \
  command -v python3 >/dev/null 2>&1 || \
  fail "没有 curl / wget / python3，无法下载文件；请先安装其中一个（curl 或 wget）"

if ! command -v openssl >/dev/null 2>&1; then
  fail "没有 openssl 且自动安装失败。请手动装好再重跑：
  Debian/Ubuntu: apt-get update && apt-get install -y openssl
  Alpine:        apk add openssl
  CentOS/RHEL:   yum install -y openssl
  Arch:          pacman -S openssl
  openSUSE:      zypper install openssl
  OpenWrt:       opkg update && opkg install openssl-util"
fi

# 有域名但没 certbot 时尝试装一次（装不上就回落自签名）
if [ -n "$DOMAIN" ] && ! command -v certbot >/dev/null 2>&1; then
  info "尝试安装 certbot（失败会自动改用自签名证书）..."
  install_pkgs certbot >/dev/null 2>&1 || true
  HAS_CERTBOT=$(has certbot)
fi

ok "依赖就绪"

# 部署时顺便调优（失败不影响部署）
tune_system || true

# ---------- 回落后端 ----------
# trojan-go 启动时会拨号校验回落地址，连不上直接 FATAL；新 VPS 内部通常没有网页服务，
# 这里起一个 127.0.0.1:8080 的静态网页兜底（不要用 127.0.0.1:80，多数容器 VPS 内部没监听）。
FALLBACK_ADDR="127.0.0.1"
FALLBACK_PORT=8080
FALLBACK_DIR="/var/www/trojan-fallback"
mkdir -p "$FALLBACK_DIR"
[ -f "$FALLBACK_DIR/index.html" ] || echo "ok" > "$FALLBACK_DIR/index.html"

start_fallback() {
  kill_pattern "http.server $FALLBACK_PORT"
  kill_pattern "busybox httpd"
  : > /var/log/trojan-fallback.log 2>/dev/null || true
  if command -v python3 &>/dev/null; then
    # 不用 --directory（Python 3.6 及以下不支持），改为先 cd 再起
    ( cd "$FALLBACK_DIR" && nohup python3 -m http.server "$FALLBACK_PORT" --bind 127.0.0.1 >>/var/log/trojan-fallback.log 2>&1 & )
  elif command -v busybox &>/dev/null; then
    nohup busybox httpd -f -p "$FALLBACK_PORT" -h "$FALLBACK_DIR" >>/var/log/trojan-fallback.log 2>&1 &
  fi
  if command -v curl &>/dev/null; then
    for i in 1 2 3 4 5; do
      if curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$FALLBACK_PORT/"; then
        ok "回落后端已启动 (127.0.0.1:$FALLBACK_PORT)"
        return 0
      fi
      sleep 1
    done
    warn "本地回落后端起不来：$(tail -2 /var/log/trojan-fallback.log 2>/dev/null | tr '\n' ' ')"
    warn "改用 1.1.1.1:80 作为回落地址"
    FALLBACK_ADDR="1.1.1.1"
    FALLBACK_PORT=80
    if curl -s -o /dev/null --max-time 3 "http://$FALLBACK_ADDR/"; then
      ok "外部回落可连 ($FALLBACK_ADDR:$FALLBACK_PORT)"
    else
      warn "外部回落也连不上，可能出站 80 被封，启动可能失败"
    fi
  fi
}
start_fallback

# ---------- 3. 下载 trojan-go ----------
echo ""
info "步骤 2/5: 下载 trojan-go ($TROJAN_VER)..."

mkdir -p "$TROJAN_DIR"
ZIP="/tmp/trojan-go.zip"

if [ ! -f "$TROJAN_BIN" ]; then
  URL="https://github.com/p4gefau1t/trojan-go/releases/download/${TROJAN_VER}/trojan-go-linux-${TG_ARCH}.zip"
  DL_OK=0
  for i in 1 2 3; do
    info "下载尝试 $i/3: $URL"
    if command -v curl >/dev/null 2>&1; then
      curl -fL --connect-timeout 10 --retry 2 -o "$ZIP" "$URL" && DL_OK=1 && break
    elif command -v wget >/dev/null 2>&1; then
      wget -q -T 15 -O "$ZIP" "$URL" && DL_OK=1 && break
    elif command -v python3 >/dev/null 2>&1; then
      python3 - "$URL" "$ZIP" <<'PYEOF' && DL_OK=1 && break
import sys, urllib.request
urllib.request.urlretrieve(sys.argv[1], sys.argv[2])
PYEOF
    else
      fail "没有 curl / wget / python3，无法下载"
    fi
    sleep 2
  done
  [ $DL_OK -eq 1 ] || fail "下载 trojan-go 失败（架构 $TG_ARCH）。可手动下载放到 $TROJAN_BIN：
  $URL"

  # 解压（unzip 或 busybox unzip）
  if command -v unzip &>/dev/null; then
    unzip -o "$ZIP" -d "$TROJAN_DIR"
  else
    busybox unzip -o "$ZIP" -d "$TROJAN_DIR" 2>/dev/null || python3 -m zipfile -e "$ZIP" "$TROJAN_DIR" 2>/dev/null || fail "解压失败"
  fi

  chmod +x "$TROJAN_BIN"
fi

"$TROJAN_BIN" --version 2>/dev/null && ok "trojan-go 就绪: $($TROJAN_BIN --version 2>&1 | head -1)" || fail "trojan-go 二进制有问题"

# ---------- 4. 证书 ----------
echo ""
info "步骤 3/5: 生成 TLS 证书..."

mkdir -p /etc/trojan-go

if [ -n "$DOMAIN" ] && [ $HAS_CERTBOT -eq 1 ]; then
  # Let's Encrypt
  info "尝试 Let's Encrypt 证书 (domain=$DOMAIN)..."
  certbot certonly --standalone -d "$DOMAIN" --agree-tos --register-unsafely-without-email --non-interactive 2>/dev/null || {
    warn "Let's Encrypt 失败（域名没解析或 80 端口被占），切换自签名"
    CERT_MODE="selfsigned"
  }
  if [ -d "/etc/letsencrypt/live/$DOMAIN" ]; then
    CERT_FILE="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
    KEY_FILE="/etc/letsencrypt/live/$DOMAIN/privkey.pem"
    CERT_MODE="letsencrypt"
    ok "Let's Encrypt 证书 OK"
  fi
fi

if [ "${CERT_MODE}" != "letsencrypt" ]; then
  mkdir -p /etc/trojan-go/certs
  CERT_FILE="/etc/trojan-go/certs/cert.pem"
  KEY_FILE="/etc/trojan-go/certs/key.pem"
  if [ -f "$CERT_FILE" ] && [ -f "$KEY_FILE" ]; then
    ok "复用已有自签名证书（不重新生成）"
  else
    command -v openssl &>/dev/null || fail "没有 openssl，生成不了证书。请手动安装：
  Debian/Ubuntu: apt-get update && apt-get install -y openssl
  Alpine:        apk add openssl
  CentOS/RHEL:   yum install -y openssl"
    info "生成自签名证书..."
    openssl req -x509 -newkey rsa:2048 -keyout "$KEY_FILE" -out "$CERT_FILE" \
      -days 3650 -nodes -subj "/C=US/ST=CA/L=SF/O=ESP32/CN=${DOMAIN:-trojan}" || fail "openssl 生成证书失败"
    ok "自签名证书 OK (CN=${DOMAIN:-trojan})"
  fi
fi

[ -f "$CERT_FILE" ] && ok "cert: $CERT_FILE" || fail "证书文件不存在"
[ -f "$KEY_FILE" ]  && ok "key:  $KEY_FILE"  || fail "私钥文件不存在"

# ---------- 5. 密码 + 配置 ----------
echo ""
info "步骤 4/5: 写入配置..."

if [ -z "$PASSWORD" ]; then
  # 重跑时复用旧密码，避免板子配置和服务器对不上
  if [ -f "$CFG_FILE" ]; then
    # 用 sed 而不是 grep -oP：BusyBox 的 grep 不支持 -P
    PASSWORD=$(sed -n 's/.*"password"[[:space:]]*:[[:space:]]*\[[[:space:]]*"\([^"]*\)".*/\1/p' "$CFG_FILE" | head -1)
  fi
  if [ -n "$PASSWORD" ]; then
    info "复用已有密码: $PASSWORD"
  else
    PASSWORD=$(openssl rand -hex 16 2>/dev/null || head -c 32 /dev/urandom | xxd -p)
    info "随机生成密码: $PASSWORD"
  fi
else
  info "使用指定密码: $PASSWORD"
fi

# SNI：有域名用域名，没有留空
SNI_VAL="${DOMAIN:-}"

mkdir -p /etc/trojan-go

# ⚠️ trojan-go v0.10+ 正确配置（踩坑总结）：
# 1. 没有 "type" 字段（原版不需要，加了反而报 unknown proxy type）
# 2. remote_addr/remote_port 必填 —— 必须是真实能连的 HTTP 服务
#    脚本会自动在 127.0.0.1:8080 起一个静态网页作为回落后端
# 3. 用 echo 一行挤 JSON，不要 heredoc（避免 bash/VPS 奇怪解析行为）

echo "{\"run_type\":\"server\",\"local_addr\":\"0.0.0.0\",\"local_port\":$PORT,\"remote_addr\":\"$FALLBACK_ADDR\",\"remote_port\":$FALLBACK_PORT,\"password\":[\"$PASSWORD\"],\"ssl\":{\"verify\":false,\"verify_hostname\":false,\"cert\":\"$CERT_FILE\",\"key\":\"$KEY_FILE\",\"fallback_addr\":\"$FALLBACK_ADDR\",\"fallback_port\":$FALLBACK_PORT},\"tcp\":{\"no_delay\":true,\"keep_alive\":true}}" > "$CFG_FILE"

# 显示确认（让用户能肉眼检查回落地址不是空的）
echo "写入的配置："
echo "  remote_addr: $FALLBACK_ADDR:$FALLBACK_PORT"
echo "  cert:        $CERT_FILE"
echo "  key:         $KEY_FILE"
echo "  password:    $PASSWORD"

# 验证 JSON 格式（多种方式兜底）
JSON_OK=0
if command -v python3 &>/dev/null; then
  python3 -m json.tool "$CFG_FILE" > /dev/null 2>&1 && JSON_OK=1
elif command -v node &>/dev/null; then
  node -e "JSON.parse(require('fs').readFileSync('$CFG_FILE'))" 2>/dev/null && JSON_OK=1
fi

if [ $JSON_OK -eq 1 ]; then
  ok "JSON 格式 OK"
else
  # 打印出来让用户手动检查
  warn "JSON 格式可能有问题（没 python3/node 无法自动验证）"
  echo "----- 当前 $CFG_FILE 内容 -----"
  cat "$CFG_FILE"
  echo "--------------------------------"
fi

# ---------- 6. 启动 ----------
echo ""
info "步骤 5/5: 启动 trojan-go..."

mkdir -p /var/log /var/run

# 统一启动脚本：先确保回落网页在跑，再启动 trojan-go（各 init 系统都调它）
cat > /usr/local/bin/trojan-start.sh << 'STARTEOF'
#!/bin/sh
FB_DIR="/var/www/trojan-fallback"
mkdir -p "$FB_DIR"
[ -f "$FB_DIR/index.html" ] || echo "ok" > "$FB_DIR/index.html"
running() { ps -ef 2>/dev/null | grep -v grep | grep -q "$1"; }
if command -v python3 >/dev/null 2>&1; then
  running "http.server 8080" || ( cd "$FB_DIR" && nohup python3 -m http.server 8080 --bind 127.0.0.1 >/dev/null 2>&1 & )
elif command -v busybox >/dev/null 2>&1; then
  running "httpd.*8080" || nohup busybox httpd -f -p 8080 -h "$FB_DIR" >/dev/null 2>&1 &
fi
exec /usr/local/bin/trojan-go/trojan-go -config /etc/trojan-go/config.json
STARTEOF
chmod +x /usr/local/bin/trojan-start.sh

# 停掉旧实例（systemd / openrc / sysv / 裸进程都处理）
case "$INIT_SYS" in
  systemd) systemctl stop trojan-go 2>/dev/null || true ;;
  openrc)  rc-service trojan-go stop 2>/dev/null || true ;;
  procd)   [ -x /etc/init.d/trojan-go ] && /etc/init.d/trojan-go stop 2>/dev/null || true ;;
  sysv)    [ -x /etc/init.d/trojan-go ] && /etc/init.d/trojan-go stop 2>/dev/null || true ;;
esac
kill_pattern "trojan-go"
sleep 1

# 端口检查：目标端口被别的服务占用时直接说清楚
port_busy() {
  if [ "$HAS_SS" = "1" ]; then
    ss -tln 2>/dev/null | grep -qE ":$PORT[[:space:]]"
  elif [ "$HAS_NETSTAT" = "1" ]; then
    netstat -tln 2>/dev/null | grep -qE ":$PORT[[:space:]]"
  else
    _hex=$(printf '%04X' "$PORT")
    grep -q ":$_hex" /proc/net/tcp 2>/dev/null || grep -q ":$_hex" /proc/net/tcp6 2>/dev/null
  fi
}
if port_busy; then
  warn "$PORT 端口被占用："
  [ "$HAS_SS" = "1" ] && ss -tlnp 2>/dev/null | grep ":$PORT" || true
  [ "$HAS_NETSTAT" = "1" ] && netstat -tlnp 2>/dev/null | grep ":$PORT" || true
  fail "请先停掉占用 $PORT 的服务（如 nginx/apache），再重跑本脚本"
fi

case "$INIT_SYS" in
  systemd)
    cat > /etc/systemd/system/trojan-go.service << SVCEOF
[Unit]
Description=Trojan-Go Server for ESP32
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/trojan-start.sh
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
SVCEOF
    systemctl daemon-reload
    systemctl enable trojan-go 2>/dev/null || true
    systemctl restart trojan-go
    sleep 3
    systemctl is-active --quiet trojan-go 2>/dev/null && ok "systemd 启动成功" || warn "systemd 启动可能失败，检查 journalctl -u trojan-go"
    ;;
  procd)
    cat > /etc/init.d/trojan-go << 'PROCDEOF'
#!/bin/sh /etc/rc.common
START=99
USE_PROCD=1
start_service() {
  procd_open_instance
  procd_set_param command /usr/local/bin/trojan-start.sh
  procd_set_param respawn
  procd_set_param stdout 1
  procd_set_param stderr 1
  procd_close_instance
}
PROCDEOF
    chmod +x /etc/init.d/trojan-go
    /etc/init.d/trojan-go enable 2>/dev/null || true
    /etc/init.d/trojan-go restart
    sleep 3
    ps -ef 2>/dev/null | grep -v grep | grep -q "trojan-go" && ok "procd 启动成功" || warn "procd 启动可能失败，检查 logread | grep trojan"
    ;;
  openrc)
    cat > /etc/init.d/trojan-go << 'OPENRCEOF'
#!/sbin/openrc-run
name="trojan-go"
description="Trojan-Go Server for ESP32"
command="/usr/local/bin/trojan-start.sh"
command_background=true
pidfile="/var/run/trojan-go.pid"
output_log="/var/log/trojan-go.log"
error_log="/var/log/trojan-go.log"
depend() { need net; }
OPENRCEOF
    chmod +x /etc/init.d/trojan-go
    rc-update add trojan-go default 2>/dev/null || true
    rc-service trojan-go restart 2>/dev/null || rc-service trojan-go start
    sleep 3
    rc-service trojan-go status >/dev/null 2>&1 && ok "OpenRC 启动成功" || warn "OpenRC 启动可能失败，检查 /var/log/trojan-go.log"
    ;;
  sysv)
    cat > /etc/init.d/trojan-go << 'SYSVEOF'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          trojan-go
# Required-Start:    $network $remote_fs
# Required-Stop:     $network $remote_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Trojan-Go Server for ESP32
### END INIT INFO
PIDFILE=/var/run/trojan-go.pid
LOGFILE=/var/log/trojan-go.log
case "$1" in
  start)
    /usr/local/bin/trojan-start.sh >>"$LOGFILE" 2>&1 &
    echo $! > "$PIDFILE"
    ;;
  stop)
    [ -f "$PIDFILE" ] && kill "$(cat "$PIDFILE")" 2>/dev/null
    rm -f "$PIDFILE"
    ;;
  restart)
    "$0" stop
    sleep 1
    "$0" start
    ;;
  status)
    [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null && echo running || echo stopped
    ;;
  *)
    echo "Usage: $0 {start|stop|restart|status}"
    exit 1
    ;;
esac
SYSVEOF
    chmod +x /etc/init.d/trojan-go
    if command -v update-rc.d >/dev/null 2>&1; then
      update-rc.d trojan-go defaults 2>/dev/null || true
    elif command -v chkconfig >/dev/null 2>&1; then
      chkconfig --add trojan-go 2>/dev/null || true
    fi
    /etc/init.d/trojan-go restart
    sleep 3
    /etc/init.d/trojan-go status >/dev/null 2>&1 && ok "SysV 启动成功" || warn "SysV 启动可能失败，检查 /var/log/trojan-go.log"
    ;;
  *)
    # 容器 / 无 init：直接后台运行
    if [ "$HAS_NOHUP" = "1" ]; then
      nohup /usr/local/bin/trojan-start.sh > "$LOG_FILE" 2>&1 &
    elif [ "$HAS_SETSID" = "1" ]; then
      setsid /usr/local/bin/trojan-start.sh > "$LOG_FILE" 2>&1 &
    else
      /usr/local/bin/trojan-start.sh > "$LOG_FILE" 2>&1 &
    fi
    TROJAN_PID=$!
    echo "$TROJAN_PID" > "$PID_FILE"
    sleep 3
    if kill -0 "$TROJAN_PID" 2>/dev/null; then
      ok "后台进程存活 PID=$TROJAN_PID"
    else
      fail "进程已退出！日志：\n$(tail -20 "$LOG_FILE")"
    fi
    # rc.local 兜底开机自启
    touch /etc/rc.local 2>/dev/null || true
    if [ -f /etc/rc.local ] && ! grep -q "trojan-start.sh" /etc/rc.local 2>/dev/null; then
      sed -i '/^exit 0$/i\ nohup /usr/local/bin/trojan-start.sh > /var/log/trojan-go.log 2>\&1 &' /etc/rc.local 2>/dev/null || true
      grep -q "trojan-start.sh" /etc/rc.local 2>/dev/null || echo 'nohup /usr/local/bin/trojan-start.sh > /var/log/trojan-go.log 2>&1 &' >> /etc/rc.local
      chmod +x /etc/rc.local 2>/dev/null || true
      ok "rc.local 已配置开机自启"
    fi
    ;;
esac

# 监听检查
echo ""
info "监听检查..."
HEXPORT=$(printf '%04X' "$PORT")
port_listening() {
  if [ "$HAS_SS" = "1" ]; then
    ss -tln 2>/dev/null | grep -qE ":$PORT[[:space:]]"
  elif [ "$HAS_NETSTAT" = "1" ]; then
    netstat -tln 2>/dev/null | grep -qE ":$PORT[[:space:]]"
  else
    grep -q ":$HEXPORT" /proc/net/tcp 2>/dev/null || grep -q ":$HEXPORT" /proc/net/tcp6 2>/dev/null
  fi
}
if port_listening; then
  ok "$PORT 端口在监听"
else
  warn "$PORT 端口没监听！商家安全组可能没开"
fi

# ---------- 防火墙 ----------
echo ""
info "防火墙..."
if [ "$HAS_UFW" = "1" ]; then
  ufw allow 22/tcp 2>/dev/null || true
  ufw allow "$PORT"/tcp 2>/dev/null || true
  ufw --force enable 2>/dev/null || true
  ok "ufw OK"
elif [ "$HAS_FIREWALLD" = "1" ]; then
  firewall-cmd --permanent --add-port="$PORT"/tcp 2>/dev/null || true
  firewall-cmd --reload 2>/dev/null || true
  ok "firewalld OK"
elif [ "$HAS_IPT" = "1" ]; then
  iptables -I INPUT -p tcp --dport "$PORT" -j ACCEPT 2>/dev/null || true
  ok "iptables OK"
elif [ "$HAS_NFT" = "1" ]; then
  nft add rule inet filter input tcp dport "$PORT" accept 2>/dev/null || \
    warn "nftables 规则没加成功，请手动放行 $PORT/tcp"
  ok "nftables OK（如果失败请手动放行）"
else
  warn "没有 ufw / firewalld / iptables / nft —— 商家面板上的安全组一定要开 $PORT/tcp"
fi

# 没有 init 系统时，rc.local 自启已在启动步骤里处理；有 init 的由服务管理器负责

# ---------- 9. 日志 ----------
echo ""
info "最近日志（tail -15）..."
if [ -s "$LOG_FILE" ]; then
  tail -15 "$LOG_FILE"
elif [ "$INIT_SYS" = "systemd" ]; then
  journalctl -u trojan-go -n 15 2>/dev/null || echo "(拿不到日志)"
else
  echo "(暂无日志，检查 $LOG_FILE)"
fi

# ---------- 10. 输出 ESP32 补丁 ----------
echo ""
echo "============================================"
ok "✅ 部署完成！"
echo "============================================"
echo ""

# SNI 值（有域名用域名，没有用 VPS IP）
if [ -n "$DOMAIN" ]; then
  SNI_OUT="$DOMAIN"
  SERVER_OUT="$DOMAIN"
else
  # 自动探测 VPS 公网 IP（curl / wget / python3 三选一）
  SERVER_OUT=""
  for u in https://api.ipify.org https://ifconfig.me; do
    if command -v curl >/dev/null 2>&1; then
      SERVER_OUT=$(curl -s --max-time 3 "$u" 2>/dev/null)
    elif command -v wget >/dev/null 2>&1; then
      SERVER_OUT=$(wget -qO- --timeout=3 "$u" 2>/dev/null)
    elif command -v python3 >/dev/null 2>&1; then
      SERVER_OUT=$(python3 -c "import urllib.request,sys;print(urllib.request.urlopen(sys.argv[1],timeout=3).read().decode().strip())" "$u" 2>/dev/null)
    fi
    [ -n "$SERVER_OUT" ] && break
  done
  [ -n "$SERVER_OUT" ] || SERVER_OUT="YOUR_VPS_IP"
  SNI_OUT="$SERVER_OUT"
fi

echo -e "${YELLOW}📋 ESP32 补丁 JSON（复制到板子 /patches → 底部「预留备用」组）：${NC}"
echo "------------------------------------------------------------------------"
echo "["
echo "  {"
echo "    \"name\": \"ESP32-Trojan\","
echo "    \"server\": \"$SERVER_OUT\","
echo "    \"port\": $PORT,"
echo "    \"password\": \"$PASSWORD\","
echo "    \"sni\": \"$SNI_OUT\""
echo "  }"
echo "]"
echo "------------------------------------------------------------------------"
echo ""
echo "板子刷完固件后："
echo "  1) 打开 http://192.168.1.65/patches，拉到最底部「预留备用」组"
echo "  2) 粘贴上面的 JSON 或保存成 .json 上传"
echo "  3) 机器上「网络播放 → 全球通 → 代理：开」，再从「飞机」里选节点"
echo "  4) 点“国外”测速，不通就看板子 /log 里的 trojan 行"
echo ""
echo -e "${CYAN}日常管理：${NC}"
case "$INIT_SYS" in
  systemd)
    echo "  日志:  journalctl -u trojan-go -f"
    echo "  状态: systemctl status trojan-go"
    echo "  重启: systemctl restart trojan-go"
    ;;
  openrc)
    echo "  日志:  tail -f $LOG_FILE"
    echo "  状态: rc-service trojan-go status"
    echo "  重启: rc-service trojan-go restart"
    ;;
  sysv)
    echo "  日志:  tail -f $LOG_FILE"
    echo "  状态: /etc/init.d/trojan-go status"
    echo "  重启: /etc/init.d/trojan-go restart"
    ;;
  procd)
    echo "  日志:  logread -f | grep trojan"
    echo "  状态: /etc/init.d/trojan-go status"
    echo "  重启: /etc/init.d/trojan-go restart"
    ;;
  *)
    echo "  日志:  tail -f $LOG_FILE"
    echo "  进程: ps -ef | grep trojan"
    echo "  重启: kill \$(cat $PID_FILE); nohup /usr/local/bin/trojan-start.sh > $LOG_FILE 2>&1 &"
    echo "  停止: kill \$(cat $PID_FILE)"
    ;;
esac
echo ""
echo -e "${CYAN}本机自检（密码哈希，和板子 /log 里 trojan 行的 pwd= 对比）：${NC}"
if [ "$HAS_OPENSSL" = "1" ]; then
  PWD_HASH=$(printf '%s' "$PASSWORD" | openssl dgst -sha224 2>/dev/null | awk '{print $NF}')
  echo "  密码:   $PASSWORD"
  echo "  SHA224: $PWD_HASH"
  echo "  板子日志应出现: pwd=${PWD_HASH:0:8}..."
else
  echo "  printf '%s' '$PASSWORD' | openssl dgst -sha224"
fi
echo ""
if [ "$PORT" != "443" ]; then
  warn "当前监听端口是 $PORT。如果商家面板是「公网端口 → 容器端口」映射，"
  warn "请确认面板把公网端口映射到容器 $PORT，板子补丁里的 port 要填公网端口。"
fi
echo ""
