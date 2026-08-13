# Cloudflare 设置指南（Xray / AriaNg / FileBrowser）

本文解释在 Cloudflare 上如何为本项目正确配置 DNS，以及背后的原理。
如果你的**网页能打开但 Xray 连不上**，几乎都是本文描述的「橙色云朵代理」问题。

---

## TL;DR（快速结论）

| 服务 | 端口 | Cloudflare 代理（橙色云朵） | 说明 |
| --- | --- | --- | --- |
| 网站 / AriaNg / FileBrowser | 443 (HTTPS) | ✅ 可以开（灰色也行） | 走标准 HTTP/HTTPS，CF 能代理 |
| **Xray VLESS-Reality** | **8500** | ❌ **必须灰色（仅 DNS）** | 非标准端口 + Reality 直连，CF 代理会破坏它 |

**Xray 用到的那条 DNS 记录，代理状态必须是「灰色云朵 / 仅 DNS」。**

---

## 一、橙色云朵 vs 灰色云朵

Cloudflare 每条 DNS 记录都有一个「代理状态」开关：

- **🟠 橙色云朵（已代理 / Proxied）**
  - 域名解析出来的是 **Cloudflare 的 IP**（如 `104.21.x.x` / `172.67.x.x`），不是你的 VPS。
  - 所有流量先到 Cloudflare，再由 CF 转发到你的源站。
  - CF 会**终止 TLS**（用它自己的证书解密流量再重新加密），并且**只转发有限的几个端口**。
  - 好处：隐藏源站真实 IP、抗 DDoS、CDN 缓存。

- **⚪ 灰色云朵（仅 DNS / DNS only）**
  - 域名直接解析成**你的 VPS 真实 IP**。
  - 流量**直连**你的服务器，Cloudflare 不插手。
  - 代价：暴露源站 IP，失去 CF 的防护/缓存。

判断方法——在本地跑：

```powershell
nslookup shinchan-choco-ice.uk
```

- 返回 `104.x` / `172.67.x` → 橙色云朵（被代理）
- 返回你的 VPS IP（如 `192.248.151.183`）→ 灰色云朵（仅 DNS）

---

## 二、为什么 Xray Reality 不能走橙色云朵

Xray 的 XHTTP + Reality 配置监听在 **8500** 端口，客户端需要**直连**你的 VPS。橙色云朵会同时踩两个雷：

### 1. 端口不被代理

Cloudflare 代理**只转发固定的一小撮 HTTP/HTTPS 端口**（80、443、2053、2083、2087、2096、8443 等）。
**8500 不在列表内**，所以经过 CF 代理的请求根本到不了你的服务器，表现就是**连接超时**：

```
* connect to 104.21.33.159 port 8500 ... failed: Timed out
* Failed to connect to shinchan-choco-ice.uk:8500 ...
curl: (28) ...
```

注意上面解析出的是 CF 的 IP，说明流量压根没到 VPS。

### 2. Reality 依赖真实 TLS 直连

即使你把 Xray 改到 443，橙色云朵仍然行不通：

- Reality 的核心是**伪装成对某个真实网站（如 `www.cloudflare.com`）的 TLS 握手**，靠的是端到端未被篡改的 TLS 指纹。
- 橙色云朵会**解密并重建 TLS**（TLS termination），Reality 的握手特征被破坏，服务端直接判定为非法流量并断开。

> 一句话：**Reality 必须直连源站，任何中间人（含 CF 代理）都会让它失败。**

---

## 三、两种可行方案

### 方案 A：主域名整体走「仅 DNS」（本项目当前采用）

把主域名的 A 记录改成灰色云朵，所有服务（网页 + Xray）都直连 VPS。

| 名称 | 类型 | 内容 | 代理状态 |
| --- | --- | --- | --- |
| `shinchan-choco-ice.uk` | A | `192.248.151.183` | ⚪ 仅 DNS（灰色） |
| `file` | CNAME | `shinchan-choco-ice.uk` | ⚪ 仅 DNS（灰色） |
| `www` | CNAME | `shinchan-choco-ice.uk` | ⚪ 仅 DNS（灰色） |

- ✅ 最简单，Xray 直接用主域名 `shinchan-choco-ice.uk:8500` 即可连通。
- ⚠️ 缺点：**源站真实 IP 对外暴露**，失去 Cloudflare 的 DDoS 防护和 CDN。

> CNAME 记录跟随目标的代理状态；主域名设为灰色后，`file` / `www` 也应保持灰色，避免又走回代理。

### 方案 B：网站走代理，单独一条灰色记录给 Xray（更安全）

主域名继续用橙色云朵保护网站，另开一个**仅 DNS** 的子域名专供 Xray 直连。

| 名称 | 类型 | 内容 | 代理状态 |
| --- | --- | --- | --- |
| `shinchan-choco-ice.uk` | A | `192.248.151.183` | 🟠 已代理（网站/AriaNg/FileBrowser） |
| `direct` | A | `192.248.151.183` | ⚪ 仅 DNS（灰色，给 Xray） |

然后把 VLESS 链接里的**连接地址**改成 `direct.shinchan-choco-ice.uk`，端口仍为 `8500`：

- **SNI 保持 `www.cloudflare.com` 不变**（这是 Reality 的伪装目标，与你的域名无关）。
- `pbk` / `sid` / `uuid` / `path=/xray` / `type=xhttp` 全部照旧。

- ✅ 网站仍受 CF 保护，只有 Xray 那条记录暴露 IP。
- ⚠️ 注意：`direct` 子域名仍然暴露了源站 IP（这是直连所必需的，无法避免）。

---

## 四、注意事项 / 常见坑

- **SSL/TLS 加密模式**：如果主域名走橙色云朵，Cloudflare 后台 SSL/TLS 模式请设为 **Full (strict)**，与源站的 Let's Encrypt 证书匹配，避免重定向循环。灰色云朵则与此设置无关。
- **AriaNg 端口仍是 443**：无论走不走代理，AriaNg 连接设置里的端口都要从默认 `6800` 改成 `443`、路径 `/jsonrpc`、开启 TLS。详见 README。
- **服务商防火墙 / 安全组**：把 DNS 改成灰色后，还要确认 VPS 服务商（AWS/Oracle/Vultr 等）的**外层安全组**放行了 TCP/UDP **8500**，以及 443。这一层独立于系统内的 `ufw`/`iptables`。
- **DNS 生效有延迟**：改完代理状态后等 1~2 分钟，再用下面的命令验证。

---

## 五、验证清单

本地（Windows PowerShell）：

```powershell
# 1. 确认域名解析到 VPS 真实 IP，而不是 CF 的 104.x / 172.67.x
nslookup shinchan-choco-ice.uk

# 2. 确认 8500 端口能直连（应显示 Connected，而不是 Timed out）
curl.exe -v telnet://shinchan-choco-ice.uk:8500
```

VPS 上：

```bash
# Xray 是否在 8500 监听
ss -tulnp | grep 8500

# 连接时实时看错误日志
tail -f /var/log/xray/error.log

# 一键自检（会自动识别端口）
xray-check
```

只要 `nslookup` 返回真实 IP 且 `curl telnet` 能 `Connected`，客户端用对应地址即可连上 Xray。
