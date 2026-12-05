# ESP32 Trojan-Go 一键部署

给 ESP32（Arduino 框架 + mbedTLS）搭一个专属 Trojan 代理服务器。板子连上就能独立走代理听境外播客（anchor.fm、overcast.fm 等），**不依赖任何外部机场**。

- **协议**：纯 Trojan TCP+TLS（ESP32 mbedTLS 唯一能跑的 Trojan 类型）
- **位置**：本仓库 `tools/trojan/`（固件本身不参与编译，只是配套服务端工具）

---

## 🚀 快速开始（推荐）

### 一条命令（VPS 上直接跑）

```bash
curl -fsSL https://raw.githubusercontent.com/openwrt-1983/sh/main/quick-deploy.sh -o /tmp/quick-deploy.sh && sh /tmp/quick-deploy.sh
```

> `-f` 不能省。省掉后如果地址返回 404，curl 会把 `404: Not Found` 当成脚本内容喂给 shell，
> 就会报 `bash: line 1: 404:: command not found`。

### 或者把脚本传上去运行

把 `quick-deploy.sh` 传到 VPS，直接运行即可，不依赖任何外部仓库：

```bash
# 有域名（推荐，Let's Encrypt 证书）：
DOMAIN=trojan.yourdomain.com ./quick-deploy.sh

# 没域名（自签名证书）：
DOMAIN= ./quick-deploy.sh

# 指定密码（不想随机生成）：
PASSWORD=mypassword123 ./quick-deploy.sh

# 没有执行权限时：
sh quick-deploy.sh
```

> Alpine 等没有 bash 的精简系统，脚本会**自动安装 bash 后继续**，不用手动 `apk add bash`。
> 第一次运行需要能联网（安装 bash 和 trojan-go）。

支持范围：
- 发行版：Debian / Ubuntu / CentOS / RHEL / Fedora / Rocky / Alma / Alpine / openSUSE / Arch / Manjaro / Void / OpenWrt / 各类容器
- 包管理：apt / apk / dnf / yum / zypper / pacman / opkg / xbps
- 服务管理：systemd / OpenRC / SysV init / rc.local / OpenWrt procd / 无 init 的容器

脚本会自动：
1. 下载 trojan-go v0.10.6
2. 生成 TLS 证书（有域名 → Let's Encrypt；没域名 → 自签名）
3. 生成随机密码
4. **系统调优：开启 BBR + 放大 TCP 缓冲区 + MTU 探测**（容器无权限时只告警，不影响部署）
5. 写好 config.json（**已经修过所有坑**）
6. 后台启动 trojan-go
7. 最后打印出 ESP32 补丁 JSON（直接复制粘贴）

### 已经部署过，只想调优？

不用重装，一条命令：

```bash
TUNE_ONLY=1 ./quick-deploy.sh
# 或者
./quick-deploy.sh --tune
```

它只做四件事：开 BBR、把收发缓冲区放到 16 MB、开 MTU 探测、关掉空闲后慢启动；
最后打印当前拥塞控制算法。**不会碰 trojan-go 的配置和进程**。

> BBR 对高延迟 + 丢包线路（如中美 300ms、25% 丢包）通常能提升 2~5 倍吞吐。
> 如果输出是 `BBR 没有启用`，多半是容器 VPS 的 `/proc/sys` 只读，
> 去商家面板找「BBR / 加速」开关，或让客服在宿主机开启即可。

> **部署后板子连不上？** 直接看 [TROUBLESHOOT.md](TROUBLESHOOT.md)（按现象一条条对照，
> 含 NAT 容器机端口映射、单向丢包抓包判读）。下面第 9 节也有容器机专属说明。

### 部署后自检（推荐）

```bash
./quick-deploy.sh --check
```

一次打印：内核、拥塞控制（是不是 bbr）、队列调度、收发缓冲区、`ss`/`tc` 是否存在、
端口是否监听、trojan-go 服务状态，以及当前连接用 bbr 还是 cubic 的数量。
**只读检查，不改任何东西**，重装后也可以先跑这个看环境。

---

## 📋 手动部署（万一脚本不想跑）

### 第 1 步：下载 trojan-go

```bash
VER="v0.10.6"
curl -L -o /tmp/tg.zip "https://github.com/p4gefau1t/trojan-go/releases/download/${VER}/trojan-go-linux-amd64.zip"
mkdir -p /usr/local/bin/trojan-go
unzip -o /tmp/tg.zip -d /usr/local/bin/trojan-go
chmod +x /usr/local/bin/trojan-go/trojan-go
/usr/local/bin/trojan-go/trojan-go --version   # 应该输出 trojan-go v0.10.6
```

### 第 2 步：生成 TLS 证书

**有域名（推荐）：**
```bash
apt install -y certbot
certbot certonly --standalone -d YOUR_DOMAIN --agree-tos --register-unsafely-without-email
# 证书在：/etc/letsencrypt/live/YOUR_DOMAIN/fullchain.pem + privkey.pem
```

**没域名（自签名，跳过 GFW 探测）：**
```bash
mkdir -p /etc/trojan-go/certs
openssl req -x509 -newkey rsa:2048 -keyout /etc/trojan-go/certs/key.pem \
  -out /etc/trojan-go/certs/cert.pem -days 3650 -nodes -subj "/CN=trojan"
```

### 第 3 步：写 config.json

**⚠️ 踩过的所有坑（非常重要）：**

| 错误做法 | 后果 | 正确做法 |
|---|---|---|
| 加 `"type": "trojan"` | `unknown proxy type:` | ❌ 删掉，原版 trojan-go 根本没有 type 字段 |
| `run-type: "server"` | 字段名不对 | ✅ 用 `run_type`（下划线） |
| `remote_addr: "127.0.0.1"` | `connection refused` | ✅ 用 `"example.com"`（真实能连的 HTTP 服务器） |
| 用 heredoc 写 JSON | bash/VPS 奇怪解析行为 | ✅ 用 `echo "一行挤的 JSON"` |
| 没配 `fallback_addr` | fallback 自动去连 127.0.0.1:80 | ✅ 显式配 `fallback_addr: "example.com"` |

**正确的 config.json（一行挤，复制粘贴改密码和证书路径就行）：**

```bash
PASSWORD=$(openssl rand -hex 16)
CERT="/etc/trojan-go/certs/cert.pem"   # Let's Encrypt 改: /etc/letsencrypt/live/YOUR_DOMAIN/fullchain.pem
KEY="/etc/trojan-go/certs/key.pem"    # Let's Encrypt 改: /etc/letsencrypt/live/YOUR_DOMAIN/privkey.pem

echo "{\"run_type\":\"server\",\"local_addr\":\"0.0.0.0\",\"local_port\":443,\"remote_addr\":\"example.com\",\"remote_port\":80,\"password\":[\"$PASSWORD\"],\"disable_http_check\":true,\"ssl\":{\"verify\":false,\"verify_hostname\":false,\"cert\":\"$CERT\",\"key\":\"$KEY\",\"fallback_addr\":\"example.com\",\"fallback_port\":80,\"plain_http_response\":\"HTTP/1.1 200 OK\\r\\nContent-Length: 0\\r\\n\\r\\n\"},\"tcp\":{\"no_delay\":true,\"keep_alive\":true}}" > /etc/trojan-go/config.json

echo "密码: $PASSWORD"    # 记下来！
cat /etc/trojan-go/config.json   # 确认写对了
```

### 第 4 步：启动

**systemd 环境（搬瓦工、Vultr 等常规 VPS）：**
```bash
cat > /etc/systemd/system/trojan-go.service << 'EOF'
[Unit]
Description=Trojan-Go Server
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
systemctl enable trojan-go && systemctl restart trojan-go
systemctl status trojan-go    # 应该显示 active (running)
```

**init/容器化环境（shlii.io 等轻量 VPS）：**
```bash
mkdir -p /var/log
pkill -f trojan-go 2>/dev/null; sleep 1
nohup /usr/local/bin/trojan-go/trojan-go -config /etc/trojan-go/config.json > /var/log/trojan-go.log 2>&1 &

sleep 3
ps aux | grep trojan | grep -v grep     # 应该有进程
cat /var/log/trojan-go.log              # 应该没有 FATAL
```

### 第 5 步：验证 443 端口

```bash
ss -tlnp 2>/dev/null | grep 443 || netstat -tlnp 2>/dev/null | grep 443
# 应该看到 0.0.0.0:443 LISTEN
```

**如果没在监听：**
- 检查商家面板的**安全组/防火墙**（shlii.io 独立面板），手动开 `443/TCP 入站 0.0.0.0/0`
- `iptables -I INPUT -p tcp --dport 443 -j ACCEPT`

---

## 🟢 验证服务端通了

**VPS 上跑：**
```bash
echo "=== 进程 ==="
ps aux | grep trojan | grep -v grep
echo "=== 日志 ==="
cat /var/log/trojan-go.log
echo "=== 端口 ==="
ss -tlnp 2>/dev/null | grep 443
echo "=== 公网 IP ==="
curl -sL ifconfig.me
echo ""
```

**本地电脑上跑（Node.js 验证）：**
```bash
node test-server.js VPS公网IP 443 VPS公网IP 你的密码 example.com 80
# 成功：1.5 秒静默 → TUNNEL OK → 收到 example.com HTTP 响应
# 失败：立即返回 HTTP 400（443 跑的不是 trojan-go）
```

---

## 🔌 ESP32 板子配置

### 刷固件

1. 按仓库 README 下载对应容量的固件 zip（首次用 `merged`，日常升级用 `app`）；
2. 浏览器打开 `http://192.168.1.65/update` 上传，或按 README 用 `esptool.py` 烧写；
3. 等待重启。

### 导入 trojan 补丁

1. 浏览器打开 `http://192.168.1.65/patches`；
2. 拉到页面最底部，找到 **「预留备用」** 组；
3. 把下面 JSON 粘贴进文本框（或保存成 `.json` 后「选择文件」上传）：

```json
[
  {
    "name": "My-VPS",
    "server": "你的VPS公网IP或域名",
    "port": 443,
    "password": "你的密码",
    "sni": "你的VPS公网IP或域名（和 server 一样）"
  }
]
```

4. 提交后，在机器上「网络播放 → 全球通 → 代理：开」启用；节点在该面板的「飞机」里选择。

### 看板子日志

```bash
curl -s http://192.168.1.65/log | grep -i trojan | tail -15
# 成功：trojan tunnel ok -> anchor.fm:443
# 失败：trojan CONNECT fail → HTTP 400 Bad Request（服务端没跑起来）
```

---

## 🛠️ 日常管理

| 操作 | systemd 环境 | nohup 环境 |
|---|---|---|
| 看日志 | `journalctl -u trojan-go -f` | `tail -f /var/log/trojan-go.log` |
| 状态 | `systemctl status trojan-go` | `ps aux \| grep trojan` |
| 重启 | `systemctl restart trojan-go` | `pkill -f trojan-go; bash quick-deploy.sh` |
| 停 | `systemctl stop trojan-go` | `pkill -f trojan-go` |
| 改密码 | 改 config.json → 重启 | 同左 |

---

## ❓ 排错手册（按“安装 → 启动 → 板子 → 速度”的顺序查）

> 排查原则：**先 VPS 服务端，再板子客户端，最后才怀疑线路。**
> 每一步都写清楚“看到什么算正常”，照着对就行。

### 阶段 0：先学会看板子日志

浏览器打开 `http://<板子IP>/log`，搜 `trojan`、`aud`、`m4a`：

| 日志 | 含义 | 正常吗 |
|---|---|---|
| `trojan TCP connect 1.2.3.4:443 ok (1200ms)` | TCP 建连成功 | 小于 3000ms 正常；大于 3000ms 线路差 |
| `trojan TUNNEL OK -> anchor.fm:443` | 外层 TLS + 认证 + 内层 TLS 全通 | 出现这行说明隧道没问题 |
| `trojan speed probe ... via tunnel -> code=301 (1200ms)` | 隧道里拿到了 HTTP 响应 | 正常 |
| `code=-1 (0ms)` | 隧道刚建好就被 HTTPClient 关掉 | 老固件 bug，R274 已修，升级固件 |
| `code=-1 (2500ms)` | 直连超时 | 测速时代理没开，或这个域名没走隧道 |
| `aud ... bitrate=128038` | 音频码率 128 kbps | 需要 16 KB/s 才能流畅 |
| `audioFileSeek ... in 48623 ms` | 跳转时读了 48 秒 | 隧道带宽不足，见阶段 8 |

三条判据，记住就能自己定位：

1. `bitrate ÷ 8` = 每秒需要的字节数。实际下载速度低于它，**一定卡**，和代码无关。
2. TCP 建连超过 3 秒 = 线路 RTT 高或丢包，不是加密慢。
3. `TUNNEL OK` 之后还是 `code=-1` 才是代码问题；`TUNNEL OK` 且 `code=200/301` 说明隧道完全正常。

### 阶段 1：下载脚本就失败

| 现象 | 原因 | 解决 |
|---|---|---|
| `bash: line 1: 404:: command not found` | 地址 404（仓库私有/路径错），curl 把错误页喂给了 shell | 用带 `-f` 的命令：`curl -fsSL URL -o /tmp/q.sh && sh /tmp/q.sh` |
| `curl: (22) ... 404` | 同样是地址不对 | 打开仓库确认文件名和分支是 `main` |
| `curl: (35) SSL connect error` / 卡住 | 本机到 raw.githubusercontent.com 被重置 | 用手机热点、或直接把脚本复制成文件传上去 |
| `Permission denied` | 没有执行权限 | `chmod +x quick-deploy.sh` 或 `sh quick-deploy.sh` |
| `bash: not found` | Alpine 精简系统没 bash | 用 `sh quick-deploy.sh`；脚本会自动装 bash，**不要**先敲 `bash` |

### 阶段 2：安装依赖失败

| 现象 | 原因 | 解决 |
|---|---|---|
| `ss: not found` / `命令未找到` | 没装 iproute2 | Alpine：`apk add iproute2 iproute2-ss`；Debian：`apt-get install -y iproute2`；脚本现在会自动装 |
| `unzip: not found` | 精简系统没解压工具 | Debian：`apt-get install -y unzip`；Alpine：`apk add unzip` |
| `openssl: not found` | 没装 openssl | Debian：`apt-get install -y openssl`；OpenWrt：`opkg install openssl-util` |
| `python3: not found` | 没装 python | 可选；不装会回落 busybox httpd，不影响代理 |
| `apt-get: not found` | 不是 Debian 系 | Alpine 用 `apk`，CentOS 用 `dnf/yum`，Arch 用 `pacman`；脚本会自动识别 |
| `System has not been booted with systemd` | 容器里没有 systemd | 正常，脚本会用 nohup / rc.local / procd 启动，不用管 |

### 阶段 3：证书和端口

| 现象 | 原因 | 解决 |
|---|---|---|
| `certbot` 失败、`Challenge failed` | 域名没解析到这台 VPS，或 80 端口没开 | `nslookup 你的域名` 确认是 VPS IP；安全组开 80/TCP；不行就用自签名（`DOMAIN=` 留空） |
| `invalid redirect address` / `fallback` 报错 | 没起 8080 回落网页，或 `fallback_addr` 指向 127.0.0.1 | 脚本会自动起 8080；手动部署见 MANUAL 第 3 步 |
| `address already in use` | 端口被 nginx / apache 占了 | `ss -tlnp \| grep :443` 看进程，停掉或改 `PORT=12443` |
| 端口在监听但外面连不上 | 商家安全组 / 防火墙没放行 | 面板安全组加入站 TCP 端口；系统内 `ufw allow 443/tcp` 或 `firewall-cmd --add-port=443/tcp --permanent` |
| 换端口后板子连不上 | 补丁里的 `port` 没跟着改 | 补丁 JSON 的 `port` 必须和 `local_port` 一致 |

### 阶段 4：config.json 写错

| 报错 / 现象 | 原因 | 解决 |
|---|---|---|
| `unknown proxy type:` | 加了 `"type": "trojan"` | **删掉**，原版 trojan-go 没有 type 字段 |
| 启动即退出、无日志 | 用了 `run-type` | 必须写 `run_type`（下划线） |
| `connection refused 127.0.0.1:80` | `remote_addr` 填了 127.0.0.1，但 VPS 没网页服务 | 改成 `"example.com"`（真实能连的网站） |
| JSON 解析错误 | heredoc 写 JSON 被 shell 转义搞乱 | 用一行 `echo "{\"...\"}" > config.json` |
| 证书路径错 | 自签名和 Let's Encrypt 路径不同 | 自签名：`/etc/trojan-go/certs/`；LE：`/etc/letsencrypt/live/域名/` |

### 阶段 5：启动失败

```bash
# systemd
systemctl status trojan-go --no-pager
journalctl -u trojan-go -n 30 --no-pager

# 容器 / nohup
ps aux | grep trojan | grep -v grep
cat /var/log/trojan-go.log | tail -30
```

| 现象 | 原因 | 解决 |
|---|---|---|
| `active (failed)` | 配置或证书路径错 | 看 `journalctl` 第一条 FATAL |
| 进程起来几秒就没了 | 端口被占 / 证书读不到 | 看日志；`ss -tlnp` 查占用 |
| `nohup` 启动后 SSH 一断就没了 | 没写 rc.local / 没用 setsid | 脚本会写 rc.local；手动用 `setsid nohup ... &` |
| 重启 VPS 后代理失效 | 没做开机自启 | systemd `enable`；容器写 `/etc/rc.local`；OpenWrt 用 procd |

### 阶段 6：服务端到底通不通

```bash
# 1. 端口
ss -tlnp | grep 443

# 2. 本地 TLS 握手（自签名会有 verify 警告，正常）
openssl s_client -connect 127.0.0.1:443 -servername example.com </dev/null 2>/dev/null | head -5

# 3. 公网 IP
curl -s ifconfig.me; echo

# 4. Node 工具（在电脑上）
node test-server.js VPS_IP 443 VPS_IP 密码 example.com 80
# 成功：1.5 秒静默 → TUNNEL OK → 收到 HTTP 响应
# 失败：立刻 400 → 443 上跑的不是 trojan-go
```

### 阶段 7：板子端

| 现象 | 原因 | 解决 |
|---|---|---|
| `/patches` 里没有「飞机」按钮 | 「预留备用」组没有有效补丁 | 重新导入含 `server` / `password` / `port` 的 JSON |
| 导入提示格式错误 | 不是数组、缺字段、文件超过 16 KiB | 用 `trojan-converter.html` 转换后再导入 |
| 代理开了还是「不通」 | 节点没选、密码错、端口错 | 面板里点「飞机」选中节点；对照 VPS 的 `config.json` |
| 国内站点也变慢 | 误以为所有流量都走代理 | 国内域名本来直连，看 `/log` 是否出现不该有的 `TUNNEL OK` |
| 播一会儿断，日志 `cooldown` | 连续失败进入冷却 | 等 5 分钟，或修好线路后重启板子 |
| 换台后很久才出声 | 每次新建隧道要 1~3 秒（双层 TLS） | 正常现象；线路差时更明显，见阶段 8 |

### 阶段 8：能连，但很慢 / 播放卡

先量化，不要凭感觉。板子上抓一分钟日志，看三个数：

1. **TCP 建连耗时**：`trojan TCP connect ... ok (xxxxms)`
2. **隧道实际吞吐**：一段下载的字节数 ÷ 秒数
3. **音频需求**：`bitrate ÷ 8`

举例（真实案例）：

```
bitrate=128038        → 需要 16 KB/s
47 秒下了 353 KB      → 实际 7.5 KB/s
TCP 建连 1300~5700ms  → RTT 高且有丢包
```

7.5 < 16，所以一定卡。这时按下面顺序查：

```bash
# 1. 延迟和丢包（家里电脑，Windows）
ping -n 20 你的VPS_IP
tracert 你的VPS_IP

# 2. VPS 上确认 BBR
./quick-deploy.sh --check
# 或者
cat /proc/sys/net/ipv4/tcp_congestion_control   # 要看到 bbr

# 3. 看真实连接用的算法（需要 iproute2）
ss -tin | grep -o 'bbr\|cubic' | sort | uniq -c
```

判断标准：

| 延迟 | 结论 |
|---|---|
| 东京/香港 40~80ms | 正常 |
| 100~180ms | 偏慢但能用 |
| 300ms 以上 | 线路绕路（常见：走美国再回亚洲），实时音频很难流畅 |

**为什么 300ms 会这么惨**：ESP32 的 TCP 接收窗口只有约 5.7 KB，
`5.7KB ÷ 0.325s ≈ 17.5 KB/s`，一丢包就掉到 7 KB/s，而音频要 16 KB/s，刚好不够。

能做的和不能做的：

| 手段 | 效果 | 说明 |
|---|---|---|
| 服务端开 BBR | 明显改善丢包影响 | 已内置脚本，`TUNE_ONLY=1` |
| 换低延迟节点 / 让商家换 IP | 最有效 | 325ms 是物理绕路，配置改不了 |
| 板子端连接复用、并行下载 | 能绕开小窗口 | 需要改固件，属于客户端优化 |
| 优先 http 音源 | 少一层内层 TLS | 很多电台本身是 http |
| 调大 lwIP 窗口 | 上限提高 | 要重编内核，成本高 |

### 阶段 9：容器 VPS 专属问题

| 现象 | 说明 | 处理 |
|---|---|---|
| `cat: /proc/sys/net/core/default_qdisc: No such file` | 容器不暴露这个键 | **正常**，不影响 BBR；新版内核 BBR 自带 pacing |
| `sysctl: permission denied` / `Read-only file system` | 容器没有内核权限 | 去商家面板找「BBR / 加速」开关，或开工单 |
| 没有 `systemd` | 容器常见 | 脚本自动改用 nohup / rc.local；`systemctl` 命令不用敲 |
| 没有 `ss` | 没装 iproute2 | `apk add iproute2 iproute2-ss`（Debian：`apt-get install -y iproute2`），脚本也会自动装 |
| `modprobe: not found` | 容器没有模块工具 | 不影响，看 `tcp_congestion_control` 是不是 bbr 即可 |

### 阶段 10：NAT 容器机（监听端口 ≠ 外部端口）

先判断是不是这类机器：

```bash
ip -4 addr show scope global   # 只有 10.x / 172.16-31.x / 192.168.x → 内网地址
curl -s ifconfig.me            # 公网 IP 和上面不一样 → NAT，公网是运营商/宿主机共享的
```

这类机器（如 shlii.io 的 LXC）**必须**在商家面板做端口映射：

```text
外部端口（面板分配）  →  内网 10.x.x.x:监听端口（config.json 的 local_port）
```

三个最常见的坑：

| 现象 | 原因 | 解决 |
|---|---|---|
| `ss` 有监听，外面连不上 | 面板映射没配 / 指向旧端口 | 面板加 `外部端口 → 内网IP:local_port` |
| 映射每次重启就变 | 用了「自动分配」 | 改成手动固定一个外部端口 |
| 板子 210ms 立即 RST | 补丁 `port` 填成了内网监听端口 | 改成**外部端口**（本机日志里 `outer connect node=... <IP>:<PORT>` 那个） |
| 能到服务端但 TLS 握不上 | 见 TROUBLESHOOT.md 第 4 节单向丢包 | 抓包定性，必要时换 KVM |

> 一句话：**`local_port` 是容器内监听端口，补丁里的 `port` 是外面能连的端口，NAT 机器上这两个数通常不一样。**

### 常用命令合集

```bash
# 一键自检（只读）
./quick-deploy.sh --check

# 只调优，不重装
TUNE_ONLY=1 ./quick-deploy.sh

# 看端口
ss -tlnp | grep 443

# 看服务
systemctl status trojan-go --no-pager || ps aux | grep trojan | grep -v grep

# 看日志
journalctl -u trojan-go -n 50 --no-pager || tail -50 /var/log/trojan-go.log

# 重启
systemctl restart trojan-go || (pkill -f trojan-go; setsid nohup /usr/local/bin/trojan-go/trojan-go -config /etc/trojan-go/config.json >/var/log/trojan-go.log 2>&1 &)

# 测试延迟（家里电脑）
ping -n 20 你的VPS_IP
```

### 安全提醒

- 补丁里的密码是明文，存在板子 LittleFS 里，别把 `/backup.txt` 发给别人；
- GitHub token 一旦在聊天/截图里出现过，立刻去 Settings → Developer settings 撤销重建；
- 自签名证书只适合自己用，别拿去做公开站点。

---

## 📁 文件清单

```
tools/trojan/
├── quick-deploy.sh       ⭐ 一键部署脚本（主入口）
├── README.md              本文件（含按阶段排错）
├── TROUBLESHOOT.md        ⭐ 板子连不上时的排查手册（症状 → 抓包 → 结论）
├── MANUAL-DEPLOY.md       详细手动部署手册
├── test-server.js         Node.js 服务端验证工具
├── trojan-converter.html  节点订阅转换器（离线 HTML）
└── trojan-config.json     ESP32 补丁示例
```

---

## 🔄 重装 VPS 一键命令

```bash
# 新 VPS 上直接跑（3 分钟搞定，先把 quick-deploy.sh 传上去）
DOMAIN= bash quick-deploy.sh

# 记住脚本最后打印的密码和公网 IP，板子 /patches「预留备用」组导入 JSON 即可
```
