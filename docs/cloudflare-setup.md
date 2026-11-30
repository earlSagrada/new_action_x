# Cloudflare 设置指南（Xray / AriaNg / FileBrowser）

本项目使用 **REALITY "偷自己"** 架构：Xray 在 **TCP 443** 上以你**自己的域名和真实证书**作伪装，
非代理流量（浏览器、主动探测）会被转发给本机 nginx，看到的是你真实的网站。
因此**域名必须直接解析到 VPS（灰色云朵 / 仅 DNS）**。安装器的预检会自动检查这一点。

---

## TL;DR

| 记录 | 类型 | 内容 | 代理状态 |
| --- | --- | --- | --- |
| `example.com` | A | VPS IPv4 | ⚪ **仅 DNS（灰色）** |
| `file`（完整安装时） | A 或 CNAME | VPS IPv4 / `example.com` | ⚪ **仅 DNS（灰色）** |

服务商安全组 / 防火墙放行：**TCP 80、TCP 443、UDP 443** 和你的 SSH 端口。
旧版本用到的 **8500 端口已不再需要**，可以关掉。

---

## 一、为什么不能开橙色云朵

- **🟠 橙色云朵**：域名解析到 Cloudflare 的 IP（`104.x` / `172.67.x` 等），CF 会**终止 TLS**
  （用它自己的证书解密再重新加密）。REALITY 依赖端到端未被篡改的 TLS 握手，任何中间人
  （包括 CF 代理）都会让握手失败。
- **⚪ 灰色云朵**：域名直接解析到 VPS，流量直连，Cloudflare 不插手。

> 一句话：**REALITY 必须直连源站。**

自查（Windows PowerShell）：

```powershell
nslookup example.com      # 应返回 VPS 的 IP，而不是 104.x / 172.67.x
```

## 二、为什么"偷自己"比"偷 www.cloudflare.com"更安全

旧版本把 SNI 伪装成 `www.cloudflare.com`，但你的 VPS IP 并不属于 Cloudflare，且端口是 8500，
"SNI 与 IP 归属不符 + 非标准端口"本身就是明显特征。

现在：

- SNI = 你自己的域名，与 IP 完全匹配；端口为标准 443；
- 浏览器或探测者访问 `https://example.com` 会看到真实网站和合法的 Let's Encrypt 证书；
- 只有持有你的 UUID + REALITY 公钥 + shortId 的客户端才能使用代理。

## 三、能否继续用橙色云朵保护网站？

不能与本架构共存：443 端口的 TCP 由 Xray 接管，域名必须灰色。若需要隐藏源站 IP，
可以考虑 **XHTTP + CDN** 的独立方案（不在本项目一键范围内）。

## 四、常见坑

- **服务商外层防火墙**：系统内的 `ufw` 之外，还要在 AWS/Oracle/Vultr 等控制台放行端口。
- **DNS 生效有延迟**：改完后等 1~5 分钟再运行安装器（预检失败时会提示原因）。
- **AriaNg 端口是 443**：AriaNg 连接设置中端口要从默认 `6800` 改成 `443`、路径 `/jsonrpc`、开启 HTTPS。
- **SSL/TLS 模式**：灰色云朵时 Cloudflare 的 SSL/TLS 设置与本项目无关。

## 五、验证

```powershell
nslookup example.com                       # 1. 解析到 VPS 真实 IP
curl.exe -I https://example.com            # 2. 能看到正常网站（经由 REALITY 回落到 nginx）
```

VPS 上：

```bash
sudo xray-check        # 一键自检：服务、端口、证书、伪装网站、真实代理请求
sudo new-action-x --show   # 再次显示链接和二维码
```
