# xray-reality-onekey

Xray **VLESS + TCP + REALITY + Vision** 一键部署脚本。单文件、零依赖、交互为零。

面向「一台小内存 VPS，想快速跑起一个抗封锁节点」这个场景。支持 Debian / Ubuntu / CentOS / Alpine，`x86_64` 与 `aarch64`。

---

## 为什么有这个东西

网上现成的一键脚本不少，但部署完之后卡在「客户端连不上」的坑，大多不是脚本的问题，而是三个隐蔽点：

1. **伪装站（dest）的 IPv4 不通** —— 服务端握手时按 IPv4 去连伪装站，超时后直接断流。客户端只看到 `TLS handshake failed`，完全看不出是服务端的问题。
2. **REALITY 的版本门槛** —— `minClientVer` 默认会拒绝版本号偏低的客户端，`mihomo` 报的是 `REALITY authentication failed`，和密钥错误的提示一模一样。
3. **证书 CN 与 SNI 不匹配** —— 伪装站返回的证书 CN 和你在客户端填的 SNI 对不上，主动探测一眼看穿。

这个脚本把这三件事都做成了**安装前自动检查**，并把 `minClientVer` 显式放开。

---

## 快速开始

```bash
# 默认：端口 23456，伪装站 www.apple.com
bash install.sh
bash <(curl -fsSL https://raw.githubusercontent.com/<你>/<仓库>/main/install.sh)

# 自定义端口和伪装站（推荐 443）
bash install.sh -p 443 -s www.microsoft.com

# 查看节点链接（随时重看，不需要重装）
bash install.sh info

# 查看运行状态与内存
bash install.sh status

# 完全卸载
bash install.sh uninstall
```

装完会直接打印分享链接和全部参数，复制进客户端即可。

---

## 参数

| 参数 | 说明 | 默认 |
|---|---|---|
| `-p, --port` | 监听端口 | `23456` |
| `-s, --sni` | 伪装站域名（同时作为 `dest`） | `www.apple.com` |
| `-v, --version` | Xray 版本 | `v24.9.30` |

也可以用环境变量：`PORT=443 SNI=www.microsoft.com bash install.sh`

---

## 安装前会自动做什么

脚本在真正动手之前会跑三项体检，任何一项不过就提前告警：

**1. 伪装站双栈连通性**

```bash
curl -4 https://<sni>   # IPv4 通不通
curl -6 https://<sni>   # IPv6 通不通
```

两个都不通 → 直接终止。只有一个通 → 警告（服务端可能走错协议族）。

**2. 证书 CN 与 SNI 是否匹配**

```bash
openssl s_client -connect <sni>:443 -servername <sni> | openssl x509 -subject
```

CN 不匹配 → 警告，因为这是主动探测最容易抓的特征。

**3. 运行环境**

架构、包管理器、init 系统（systemd / OpenRC）自动识别，缺 `curl/unzip/openssl` 会尝试自动装。

---

## 生成的配置

```json
{
  "log": { "loglevel": "warning" },
  "inbounds": [{
    "listen": "0.0.0.0",
    "port": 23456,
    "protocol": "vless",
    "settings": {
      "clients": [{ "id": "<UUID>", "flow": "xtls-rprx-vision" }],
      "decryption": "none"
    },
    "streamSettings": {
      "network": "tcp",
      "security": "reality",
      "realitySettings": {
        "dest": "www.apple.com:443",
        "serverNames": ["www.apple.com"],
        "privateKey": "<自动生成>",
        "shortIds": ["<自动生成>"],
        "minClientVer": "0.0.0",
        "maxClientVer": "99.99.99"
      }
    }
  }],
  "outbounds": [{ "protocol": "freedom" }]
}
```

`minClientVer: "0.0.0"` 是关键——它把 REALITY 的客户端版本检查整个放开，避免 mihomo 这类非 Xray 客户端被拦。

---

## 客户端配置对照

| 字段 | 值 |
|---|---|
| 地址 | 服务器公网 IP |
| 端口 | 安装时指定（默认 23456） |
| UUID | 脚本输出 |
| flow | `xtls-rprx-vision` |
| security | `reality` |
| SNI | 安装时指定（默认 `www.apple.com`） |
| 公钥 pbk | 脚本输出 |
| shortId | 脚本输出 |
| 指纹 fp | `chrome` |
| 传输 | `tcp` |

---

## 常见问题

### 客户端报 `REALITY authentication failed`

按可能性从高到低排查：

1. **SNI 和服务器 `serverNames` 不一致**。这是最常见的。改了服务端配置但客户端还留着旧链接，症状和密钥错误完全一样。
2. **`pbk` 用了旧值**。服务器重装会重新生成密钥对，旧链接里的公钥就失效了。
3. **`sid` 不在 `shortIds` 列表里**。
4. **版本门槛**。确认服务端 `realitySettings` 里有 `"minClientVer": "0.0.0"`。

验证服务端本身是否正常，可以在服务器上自连：

```bash
# 服务端配置在跑的前提下，本地起一个客户端连自己
xray run -c /tmp/client-test.json   # 出站指向 127.0.0.1:端口
curl -x socks5h://127.0.0.1:10888 https://api.ip.sb/ip
```

自连能出网 → 服务端配置没问题，问题在客户端参数。

### 客户端连上就断，日志里是 EOF

服务端的伪装站连不上。到服务器上手动测：

```bash
curl -4 -sS -o /dev/null -w '%{http_code}\n' https://<你的SNI>
curl -6 -sS -o /dev/null -w '%{http_code}\n' https://<你的SNI>
```

哪个不通就换一个**双栈都通**的伪装站。推荐候选（已实测双栈通、证书 CN 匹配）：

- `www.apple.com`
- `www.cloudflare.com`

### 端口连不上

三层都要查：

1. 云厂商安全组
2. 如果机器是 NAT 容器，还要查宿主机/面板的端口映射
3. 容器内 `ss -lntp | grep <端口>`

### 小内存机器（64 MB 级别）

实测数据（Alpine 容器，64 MB 限额）：

| 项目 | 数值 |
|---|---|
| Xray `VmRSS` | 20–35 MB |
| **`RssAnon`（真正不可回收）** | **4–10 MB** |
| `RssFile`（mmap 的二进制页，可回收） | 15–25 MB |

**看 `RssAnon`，不要看 `VmRSS`。** 二进制本身的 file 页会被内核回收，64 MB 的机器跑 REALITY 完全够用。

真正会 OOM 的是**安装阶段**：下载并解压 25–33 MB 的二进制时会有瞬时峰值。建议安装前先停掉其他占内存的服务。

### 非 443 端口

Xray 启动时会打这条警告：

```
REALITY: Listening on non-443 ports will increase the
likelihood of your server's IP being blocked by the GFW
```

REALITY 的伪装逻辑是「看起来像访问一个正常 HTTPS 站点」，而正常 HTTPS 几乎都在 443。**能用 443 就用 443**，用不了再退到高位端口。

---

## 文件位置

| 路径 | 内容 |
|---|---|
| `/usr/local/bin/xray` | 二进制 |
| `/usr/local/etc/xray/config.json` | 配置（`600`） |
| `/etc/systemd/system/xray.service` | systemd 服务 |
| `/etc/init.d/xray` | OpenRC 服务（Alpine） |
| `/var/log/xray.log` | 日志（OpenRC） |

---

## 兼容性

| 环境 | 状态 |
|---|---|
| Debian 11/12, Ubuntu 20.04+ | ✅ |
| CentOS / Rocky / Alma 8+ | ✅ |
| Alpine 3.18+ | ✅（需 `apk add bash`） |
| systemd | ✅ |
| OpenRC | ✅ |
| x86_64 / aarch64 | ✅ |

**Alpine 用户注意**：Alpine 默认没有 bash，先执行：

```bash
apk add bash curl unzip openssl
```

---

## 版本选择

默认 `v24.9.30`。这个版本对 `mihomo` / `Clash.Meta` 的兼容面最广，实测 `v26.x` 在部分客户端上会因版本门槛被拒。

想用新版：

```bash
bash install.sh -v v25.10.1
```

---

## 安全提醒

- 本脚本只做节点部署，不涉及任何流量转发策略或用途限制。
- 部署完成后请自行确认所在地区的法律法规与网络使用政策。
- 私钥保存在 `/usr/local/etc/xray/config.json`，权限 `600`，请勿外传。

---

## License

MIT
