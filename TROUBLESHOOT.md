# 排查手册：飞机飞不出去 / 测速不通

全部结论来自真实抓包和日志，不靠猜。按下面的顺序走，一条一条排除。

---

## 0. 先分清"哪一段"断了

板子点「国外」测速时，`/log` 里一条完整的成功链路长这样：

```text
trojan outer connect node=shlii 172.245.43.235:60655
trojan TCP connect 172.245.43.235:60655 ok (303ms)
trojan outer TLS ok 172.245.43.235:60655 (1107ms)
trojan inner TLS ok for www.google.com
trojan tunnel established www.google.com:443 (inner TLS)
trojan speed probe google via tunnel -> code=204 (3703ms) UP
```

任何一行缺失，就对应下面的某一种故障。

---

## 1. 症状对照表

| 日志表现 | 含义 | 去哪查 |
|---|---|---|
| `rc=1 (200~300ms)` | 端口没人监听，直接 RST | 服务没起 / 端口改错 |
| `rc=1 (5000~8000ms)` | SYN 没人回，端口不可达 | 面板映射 / 防火墙 / IP 被拦 |
| `rc=2` TLS 握手 15~20 秒失败 | 连上了但握不上手 | 见第 4 节（单向丢包） |
| `outer TLS ok` 但 `inner TLS ... -0x0001` 卡 15 秒 | 对端不认 Trojan | 端口上不是 trojan-go，或密码不对 |
| `code=-1` 但 `code=200` 直连正常 | 只有隧道这条路有问题 | 同上 |

---

## 2. 服务端确认（在 VPS 上跑）

```bash
ss -lntp | grep ':端口号'          # 有没有 trojan-go 在听
ps aux | grep -v grep | grep trojan
curl -k -m 5 https://127.0.0.1:端口号/ -o /dev/null -w '%{http_code}\n'
```

- `ss` 没输出 → 服务没起来：`/etc/init.d/trojan-go restart`（或 systemd）；
- `curl` 返回 `403` → 服务正常（trojan-go 把普通 HTTP 转给 fallback，这是**正常现象**，不是错误）；
- `curl` 返回 `Connection refused` → 监听确实没了。

### 密码核对

```bash
grep -o '"password":\[[^]]*\]' /etc/trojan-go/config.json
printf '%s' '你的密码' | openssl dgst -sha224
```

算出的 SHA224 必须和板子日志 `frame sent: ... pwd=xxxxxxxx...` 前 8 位一致。
一致就说明密码没问题，别再怀疑密码。

---

## 3. NAT 容器机：监听端口 ≠ 外部端口

判断是不是这类机器：

```bash
ip -4 addr show scope global    # 看到 10.x / 172.16-31.x / 192.168.x 就是
curl -s ifconfig.me             # 公网 IP 和上面不一样 → NAT
```

这类机器**必须**在商家面板配置：

```text
外部端口  →  内网 10.x.x.x:监听端口
```

三个常见坑：

1. 面板映射的内网端口还是旧值（比如 trojan-go 已经从 443 改成 8443，映射还指向 443）；
2. 用了「自动分配」，每次同步都换一个外部端口，板子补丁永远跟不上；
3. 补丁里填了**监听端口**而不是**外部端口**。

板子补丁里的 `port` 必须是**外部端口**。

---

## 4. 单向丢包：TCP 能连、TLS 永远握不上

典型日志：板子 `outer TLS 20 秒失败`，同时服务端 trojan-go 打：

```text
tcp connection from 你的公网IP:xxxxx
tls handshake failed | EOF
```

这说明 TCP 三次握手成立，但服务器发的证书段客户收不到。用抓包定性：

```bash
# Alpine / Debian 都装得上
apk add --no-cache tcpdump      # 或 apt-get install -y tcpdump

tcpdump -ni any -c 60 host 你的公网IP
```

看三种情况：

- 服务器发出 `seq 1:1161 (1160 字节)` 后**一直重传**，客户端只 ACK 了更小的段 → **服务器→客户端方向丢包**；
- 连 `SYN-ACK`（60 字节）都要重传 3~4 次 → 线路整体丢包，跟 MTU 无关；
- 服务器段全部被 ACK，但客户端不继续发 → 才是客户端侧问题。

同时确认容器自身没有限速：

```bash
tc -s qdisc show dev eth0        # 关注 dropped / netem loss
```

`qdisc noqueue`、`dropped 0` 说明容器发得出去，问题在主机、中转或运营商。

**结论处理**：这类单向丢包的 NAT 容器机不适合做节点，带抓包结果找服务商，或换独立公网 IP 的 KVM。

> MTU 调整（把本机 MTU 降到 1280/1000）只在"大包丢、小包全通"时有用。
> 如果 60 字节的 SYN-ACK 都在丢，降 MTU 无效，不要在这上面浪费时间。

---

## 5. 板子侧其它要点

- 建连用的是 `setConnectionTimeout`，不是 `setTimeout`。核心默认 3 秒，慢线路会被误判（R352）。
- 日志里 `tunnel failed for github.com:443` 的 `443` 是**目标网站端口**，不是你的节点端口；节点端口看 `outer connect node=... <IP>:<PORT>` 那一行。
- 补丁 JSON 最外层只能有**一对** `[]`，多个节点用逗号分隔；两个独立数组只会读第一个。
- 节点列表里 `enabled` 字段目前固件不读取，开关只看「全球通 → 代理：开」。

---

## 6. 一分钟自检脚本

```bash
# 在 VPS 上
PORT=8443
ss -lntp | grep ":$PORT"
curl -k -m 5 https://127.0.0.1:$PORT/ -o /dev/null -w 'HTTP %{http_code}\n'
grep -o '"password":\[[^]]*\]' /etc/trojan-go/config.json
ip -4 addr show scope global | grep inet
```

`HTTP 403` + `ss` 有 trojan-go + 密码一致 + 记住内网 IP，这四项齐了，
剩下的问题一定在"公网到这台机器"这一段，用第 3、4 节的办法查。
