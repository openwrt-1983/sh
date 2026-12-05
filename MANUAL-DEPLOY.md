# Trojan 服务端手动部署手册（通用 Linux）

> 这是**不跑脚本**时的手动步骤。能跑脚本就优先用 `quick-deploy.sh`，它会自动完成下面所有事。
>
> 适用：Debian / Ubuntu / CentOS / RHEL / Fedora / Rocky / Alma / Alpine / openSUSE /
> Arch / Manjaro / Void / OpenWrt / 各类容器 VPS。
> 命令按你的发行版挑对应的那一条执行，不用全抄。

---

## 0. 先记住四个坑

1. 配置字段是 **`run_type`**（下划线），不是 `run-type`。
2. trojan-go 启动时会**拨号校验回落地址**，`127.0.0.1:80` 没人监听会直接
   `FATAL invalid redirect address`。所以必须先在 `127.0.0.1:8080` 起一个回落网页（第 6 步）。
3. 容器 VPS 的**商家面板安全组**和系统内防火墙是两层，面板上没放行，里面开了也没用。
4. **NAT 容器机**（本机只有 10.x 内网 IP）：监听端口 ≠ 外部端口，面板必须做端口映射；
   板子补丁里的 `port` 要填**外部端口**，不是 `local_port`（详见第 9.1 节）。

> 板子已经连不上、要按现象排查？直接看 [TROUBLESHOOT.md](TROUBLESHOOT.md)。

---

## 1. 登录 VPS

```bash
ssh root@你的VPS_IP
```

---

## 2. 环境自检

```bash
# PID 1 是什么（判断 init 系统）
cat /proc/1/comm

# 发行版
cat /etc/os-release 2>/dev/null || cat /etc/issue

# 有没有这些工具
for c in bash curl wget unzip openssl python3 ss netstat systemctl rc-service procd ufw firewall-cmd iptables nft; do
  command -v "$c" >/dev/null 2>&1 && echo "$c: 有" || echo "$c: 无"
done
```

对照结果：

| PID 1 | init 类型 | 看第 8 步哪一节 |
|---|---|---|
| `systemd` | systemd | 8.1 |
| `init` + 有 `rc-service` | OpenRC（Alpine） | 8.2 |
| 有 `/etc/openwrt_release` | OpenWrt procd | 8.3 |
| `init` + 有 `/etc/init.d` | SysV | 8.4 |
| 其它（bash、容器） | 无 init | 8.5 |

---

## 3. 安装依赖

只需要：`curl`（或 wget）、`unzip`、`openssl`、`python3`（回落网页/JSON 校验，可选）、
`iproute2`（提供 `ss`/`tc`，用于看端口和 BBR 是否真的在用，可选但推荐）。
脚本需要 bash；手动部署不需要。

```bash
# Debian / Ubuntu
apt-get update && apt-get install -y curl unzip openssl python3 ca-certificates iproute2

# Alpine
apk add --no-cache curl unzip openssl python3 ca-certificates iproute2 iproute2-ss bash

# CentOS / RHEL / Fedora / Rocky / Alma
dnf install -y curl unzip openssl python3 ca-certificates iproute iproute-tc   # 老系统把 dnf 换成 yum

# openSUSE
zypper --non-interactive install curl unzip openssl python3 ca-certificates iproute2

# Arch / Manjaro
pacman -Sy --noconfirm --needed curl unzip openssl python ca-certificates iproute2

# OpenWrt
opkg update && opkg install curl unzip openssl-util python3-light ca-bundle ip-full

# Void
xbps-install -Sy curl unzip openssl python3 ca-certificates iproute2
```

> 包名差异：OpenWrt 的 openssl 叫 `openssl-util`，Arch 的 python3 叫 `python`。

---

## 4. 下载 trojan-go

先看架构：

```bash
uname -m
```

| `uname -m` | 下载文件 |
|---|---|
| x86_64 / amd64 | `trojan-go-linux-amd64.zip` |
| aarch64 / arm64 | `trojan-go-linux-arm64.zip` |
| armv7l / armv7 | `trojan-go-linux-armv7.zip` |
| i386 / i686 | `trojan-go-linux-386.zip` |

```bash
VER="v0.10.6"
ARCH="amd64"          # 按上表改成 arm64 / armv7 / 386
URL="https://github.com/p4gefau1t/trojan-go/releases/download/${VER}/trojan-go-linux-${ARCH}.zip"

mkdir -p /usr/local/bin/trojan-go
if command -v curl >/dev/null 2>&1; then
  curl -fL -o /tmp/tg.zip "$URL"
elif command -v wget >/dev/null 2>&1; then
  wget -O /tmp/tg.zip "$URL"
else
  python3 -c "import urllib.request;urllib.request.urlretrieve('$URL','/tmp/tg.zip')"
fi

if command -v unzip >/dev/null 2>&1; then
  unzip -o /tmp/tg.zip -d /usr/local/bin/trojan-go
else
  python3 -m zipfile -e /tmp/tg.zip /usr/local/bin/trojan-go
fi
chmod +x /usr/local/bin/trojan-go/trojan-go
/usr/local/bin/trojan-go/trojan-go --version
```

---

## 5. 生成 TLS 证书

### 有域名（推荐）

先把域名 A 记录解析到 VPS IP，然后：

```bash
# 安装 certbot（按发行版）
apt-get install -y certbot        # Debian/Ubuntu
# apk add --no-cache certbot      # Alpine
# dnf install -y certbot          # CentOS/Fedora
# pacman -S --needed certbot      # Arch

certbot certonly --standalone -d 你的域名.com --agree-tos --register-unsafely-without-email

# 证书路径（记下来）：
# /etc/letsencrypt/live/你的域名/fullchain.pem
# /etc/letsencrypt/live/你的域名/privkey.pem
```

> certbot 会临时占用 80 端口，装之前先停掉 nginx/apache；装不上就改用自签名。

### 没域名（自签名）

```bash
mkdir -p /etc/trojan-go/certs
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -keyout /etc/trojan-go/certs/key.pem \
  -out /etc/trojan-go/certs/cert.pem \
  -subj "/C=JP/ST=Tokyo/L=Tokyo/O=ESP32/CN=trojan"
```

---

## 6. 起回落网页（必须）

trojan-go 启动时会校验回落地址，必须先让 `127.0.0.1:8080` 有东西在听：

```bash
mkdir -p /var/www/trojan-fallback
echo "ok" > /var/www/trojan-fallback/index.html

# 优先 python3
if command -v python3 >/dev/null 2>&1; then
  ( cd /var/www/trojan-fallback && nohup python3 -m http.server 8080 --bind 127.0.0.1 \
      >/var/log/trojan-fallback.log 2>&1 & )
elif command -v busybox >/dev/null 2>&1; then
  nohup busybox httpd -f -p 8080 -h /var/www/trojan-fallback \
      >/var/log/trojan-fallback.log 2>&1 &
else
  echo "没有 python3 也没有 busybox，请先装 python3"
fi

sleep 1
curl -s -o /dev/null -w "回落网页 HTTP %{http_code}\n" http://127.0.0.1:8080/
```

---

## 7. 写配置文件

```bash
TROJAN_PASS=$(openssl rand -hex 16)
echo "密码（记下来）: $TROJAN_PASS"
mkdir -p /etc/trojan-go
```

把下面整段复制执行，**只需要改 `CERT_FILE` / `KEY_FILE` 两个路径**（有域名用 Let's Encrypt，没域名用自签名）：

```bash
CERT_FILE="/etc/letsencrypt/live/你的域名.com/fullchain.pem"
KEY_FILE="/etc/letsencrypt/live/你的域名.com/privkey.pem"
# 自签名改成：
# CERT_FILE="/etc/trojan-go/certs/cert.pem"
# KEY_FILE="/etc/trojan-go/certs/key.pem"

PORT=443
FALLBACK_ADDR="127.0.0.1"
FALLBACK_PORT=8080

cat > /etc/trojan-go/config.json <<EOF
{"run_type":"server","local_addr":"0.0.0.0","local_port":${PORT},"remote_addr":"${FALLBACK_ADDR}","remote_port":${FALLBACK_PORT},"password":["${TROJAN_PASS}"],"ssl":{"verify":false,"verify_hostname":false,"cert":"${CERT_FILE}","key":"${KEY_FILE}","fallback_addr":"${FALLBACK_ADDR}","fallback_port":${FALLBACK_PORT}},"tcp":{"no_delay":true,"keep_alive":true}}
EOF

python3 -m json.tool /etc/trojan-go/config.json >/dev/null 2>&1 \
  && echo "JSON OK" || echo "JSON 格式有问题，检查上面两个路径"
```

> 443 被 nginx 占用时，把 `PORT` 改成 `12443`，板子补丁里的 `port` 也要跟着改。

---

## 8. 启动

### 8.1 systemd

```bash
cat > /etc/systemd/system/trojan-go.service <<'EOF'
[Unit]
Description=Trojan-Go Server for ESP32
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/trojan-go/trojan-go -config /etc/trojan-go/config.json
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now trojan-go
systemctl status trojan-go --no-pager
```

### 8.2 OpenRC（Alpine）

```bash
cat > /etc/init.d/trojan-go <<'EOF'
#!/sbin/openrc-run
name="trojan-go"
command="/usr/local/bin/trojan-go/trojan-go"
command_args="-config /etc/trojan-go/config.json"
command_background=true
pidfile="/var/run/trojan-go.pid"
output_log="/var/log/trojan-go.log"
error_log="/var/log/trojan-go.log"
depend() { need net; }
EOF
chmod +x /etc/init.d/trojan-go
rc-update add trojan-go default
rc-service trojan-go restart
rc-service trojan-go status
```

### 8.3 OpenWrt（procd）

```bash
cat > /etc/init.d/trojan-go <<'EOF'
#!/bin/sh /etc/rc.common
START=99
USE_PROCD=1
start_service() {
  procd_open_instance
  procd_set_param command /usr/local/bin/trojan-go/trojan-go -config /etc/trojan-go/config.json
  procd_set_param respawn
  procd_set_param stdout 1
  procd_set_param stderr 1
  procd_close_instance
}
EOF
chmod +x /etc/init.d/trojan-go
/etc/init.d/trojan-go enable
/etc/init.d/trojan-go restart
```

### 8.4 SysV init

```bash
cat > /etc/init.d/trojan-go <<'EOF'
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
case "$1" in
  start)
    /usr/local/bin/trojan-go/trojan-go -config /etc/trojan-go/config.json \
      >>/var/log/trojan-go.log 2>&1 &
    echo $! > "$PIDFILE"
    ;;
  stop)
    [ -f "$PIDFILE" ] && kill "$(cat "$PIDFILE")" 2>/dev/null
    rm -f "$PIDFILE"
    ;;
  restart) "$0" stop; sleep 1; "$0" start ;;
  status) [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null && echo running || echo stopped ;;
  *) echo "Usage: $0 {start|stop|restart|status}"; exit 1 ;;
esac
EOF
chmod +x /etc/init.d/trojan-go
command -v update-rc.d >/dev/null 2>&1 && update-rc.d trojan-go defaults
command -v chkconfig  >/dev/null 2>&1 && chkconfig --add trojan-go
/etc/init.d/trojan-go restart
```

### 8.5 无 init（容器）

```bash
# 有 nohup 用 nohup，没有就 setsid，再没有直接后台
if command -v nohup >/dev/null 2>&1; then
  nohup /usr/local/bin/trojan-go/trojan-go -config /etc/trojan-go/config.json \
    >/var/log/trojan-go.log 2>&1 &
elif command -v setsid >/dev/null 2>&1; then
  setsid /usr/local/bin/trojan-go/trojan-go -config /etc/trojan-go/config.json \
    >/var/log/trojan-go.log 2>&1 &
else
  /usr/local/bin/trojan-go/trojan-go -config /etc/trojan-go/config.json \
    >/var/log/trojan-go.log 2>&1 &
fi
echo $! > /var/run/trojan-go.pid
```

容器一般没有 rc.local，重启后需要重新执行；想让容器自动跑，用商家面板的启动命令/计划任务。

---

## 9. 防火墙

```bash
# ufw
ufw allow 22/tcp; ufw allow 443/tcp; ufw --force enable

# firewalld（CentOS/RHEL/Fedora）
firewall-cmd --permanent --add-port=443/tcp
firewall-cmd --reload

# iptables
iptables -I INPUT -p tcp --dport 443 -j ACCEPT

# nftables
nft add rule inet filter input tcp dport 443 accept
```

都没有就跳过，但**商家面板的安全组必须放行 443/TCP**（独立一层）。

### 9.1 NAT 容器机：端口映射（重点）

先确认是不是 NAT 机器：

```bash
ip -4 addr show scope global    # 只有 10.x / 172.16-31.x / 192.168.x
curl -s ifconfig.me             # 公网 IP ≠ 上面的内网 IP
```

如果是，`local_port` 只是**容器内监听端口**，外面连不到，必须在商家面板加一条映射：

```text
外部端口（面板分配）  →  内网 10.x.x.x:local_port
```

对应关系举例（实测 shlii.io）：

```text
60655（外部，板子补丁填这个） → 10.10.2.80:8443（trojan-go 的 local_port）
```

要点：

1. 面板改完映射要重新同步/重启容器，`ss -lntp` 确认 `local_port` 在听；
2. 别用「自动分配端口」，每次同步都会变；手动固定一个；
3. 板子补丁 `"port"` 填**外部端口**；`"server"` 填公网 IP；
4. 想快速定位是哪一段断了，用 `tcpdump -ni any -c 60 host 你的公网IP`（见 TROUBLESHOOT.md 第 4 节）。

---

## 10. 系统调优（BBR + TCP 缓冲区）

高延迟/丢包线路上，这一步提升最明显：

```bash
cat >/etc/sysctl.d/99-trojan-esp32.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.core.rmem_max=16777216
net.core.wmem_max=16777216
net.ipv4.tcp_rmem=4096 87380 16777216
net.ipv4.tcp_wmem=4096 65536 16777216
net.ipv4.tcp_mtu_probing=1
net.ipv4.tcp_slow_start_after_idle=0
net.ipv4.tcp_fastopen=3
net.ipv4.tcp_notsent_lowat=16384
net.core.somaxconn=4096
net.ipv4.tcp_max_syn_backlog=8192
EOF

modprobe tcp_bbr 2>/dev/null || true
sysctl --system 2>/dev/null || sysctl -p /etc/sysctl.d/99-trojan-esp32.conf
sysctl net.ipv4.tcp_congestion_control
```

看到 `bbr` 就成了。容器里提示只读/报错，就去商家面板找「BBR/加速」开关，或让客服在宿主机开。

---

## 11. 验证

```bash
# 看端口（三选一）
ss -tlnp | grep :443
netstat -tlnp | grep :443
grep -q ":01BB" /proc/net/tcp && echo "443 在监听"   # 01BB 是 443 的十六进制

# 看日志
tail -30 /var/log/trojan-go.log
```

成功日志：

```
[INFO] trojan-go v0.10.6 initializing
[INFO] trojan-go v0.10.6 is listening on 0.0.0.0:443
```

在你自己电脑上验证 TLS：

```bash
echo | openssl s_client -connect 你的VPS_IP:443 -servername 你的域名 2>&1 | openssl x509 -noout -subject
```

能看到证书主题就说明通了（自签名也能看到，只是浏览器不信任）。

### 一键自检（只读，不改任何东西）

如果脚本在机器上，直接：

```bash
./quick-deploy.sh --check
```

会一次打印：内核、拥塞控制（bbr/cubic）、队列调度、收发缓冲、`ss`/`tc` 是否存在、
端口监听、服务状态、当前连接用 bbr 还是 cubic。重装后也可以先跑这个看环境。

> 容器里 `/proc/sys/net/core/default_qdisc` 可能不存在，这是正常的，**不影响 BBR**；
> 新版内核 BBR 自带 pacing，不强制需要 fq。

### 常见错误

| 日志 | 原因 | 解决 |
|---|---|---|
| `FATAL invalid redirect address` | 回落 8080 没人监听 | 先做第 6 步，`curl 127.0.0.1:8080` 要返回 200 |
| `unknown proxy type` | 配置缺 `run_type` | 用第 7 步的完整 JSON，字段是下划线 |
| `address already in use` | 端口被 nginx 等占用 | `ss -tlnp \| grep 443` 找出来，换 12443 |
| `cannot assign requested address` | 容器 NAT，没有独立公网 IP | 在商家面板做端口映射（第 9.1 节），补丁填外部端口 |
| `ss` 在听、外面连不上 | NAT 机器没做映射，或映射指向旧端口 | 面板加 `外部端口 → 内网IP:local_port` |
| `permission denied` 证书 | 路径不对/权限不足 | `ls -la` 检查，证书 644、私钥 600 |
| `ss: not found` | 没装 iproute2（Alpine 拆成 iproute2-ss） | `apk add iproute2 iproute2-ss`；Debian：`apt-get install -y iproute2` |
| `default_qdisc: No such file` | 容器不暴露这个内核键 | **正常**，不影响 BBR，跳过 |
| `sysctl: permission denied` / `Read-only file system` | 容器没有内核权限 | 去商家面板开 BBR/加速，或开工单 |
| `bash: not found` | Alpine 精简系统没有 bash | 用 `sh quick-deploy.sh`，不要先敲 `bash` |
| `404:: command not found` | 下载地址 404，错误页被当成脚本执行 | 用 `curl -fsSL URL -o /tmp/q.sh && sh /tmp/q.sh` |
| `systemctl: command not found` | 容器/精简系统没有 systemd | 用 8.5 的容器启动方式，或 OpenRC/procd |

### 速度不对怎么判断（不是配置问题）

先量化三个数：TCP 建连耗时、隧道实际下载速度、音频码率。

- 音频需求 = `bitrate ÷ 8`（128 kbps 就是 16 KB/s）；
- 实际吞吐 < 需求 → 一定卡，和 trojan-go 配置无关；
- ESP32 的 TCP 接收窗口约 5.7 KB，`5.7KB ÷ RTT` 就是单连接理论上限；
  300ms 时约 17.5 KB/s，一丢包降到 7 KB/s，刚好吃不消。

处理：服务端开 BBR（第 10 步）；`ping`/`tracert` 看是否绕路；300ms 以上让商家换 IP
或换优化线路。完整的按阶段排错见同目录 `README.md` 的「排错手册」；
**TCP 能连但 TLS 永远握不上**（常见于 NAT 容器机单向丢包）的抓包判读见 `TROUBLESHOOT.md`。

---

## 12. 生成 ESP32 补丁

把值换成你的：

```json
[
  {
    "name": "ESP32-Trojan",
    "server": "你的VPS_IP或域名",
    "port": 443,
    "password": "第7步生成的密码",
    "sni": "你的域名（没域名就填VPS_IP）"
  }
]
```

板子上的操作：

1. 浏览器打开 `http://板子IP/patches`，拉到最底部「预留备用」组；
2. 粘贴上面的 JSON，或保存成 `.json` 上传；
3. 机器上「网络播放 → 全球通 → 代理：开」，再从「飞机」里选节点；
4. 点「国外」测速；不通就看板子 `/log` 里的 `trojan` 行。

---

## 13. 日常管理

| 操作 | systemd | OpenRC | SysV / procd | 容器 |
|---|---|---|---|---|
| 看日志 | `journalctl -u trojan-go -f` | `tail -f /var/log/trojan-go.log` | `tail -f /var/log/trojan-go.log` | `tail -f /var/log/trojan-go.log` |
| 重启 | `systemctl restart trojan-go` | `rc-service trojan-go restart` | `/etc/init.d/trojan-go restart` | 杀掉 PID 后重新执行 8.5 |
| 状态 | `systemctl status trojan-go` | `rc-service trojan-go status` | `/etc/init.d/trojan-go status` | `ps -ef \| grep trojan` |

---

## 14. 校验密码哈希（和板子日志对比）

板子日志里的 `pwd=` 是 `SHA224(密码)` 的十六进制，可以在这里对一下：

```bash
printf '%s' '你的密码' | openssl dgst -sha224
```

两边一致，说明板子里的密码没填错。
