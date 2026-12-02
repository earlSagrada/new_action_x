# 客户端隐私设置：WebRTC / IP 泄露 / 指纹 / 环境不一致

适用场景：在 Firefox 里通过本项目的 Xray 上网，用
[who.1ms.dog](https://who.1ms.dog/zh-cn/)、[egress.1ms.dog](https://egress.1ms.dog/zh-cn/)、
[ipqs.1ms.dog](https://ipqs.1ms.dog/zh-cn/) 这类网站检测时出现了红色项目。

---

## 0. 先分清两类结果

| 类型 | 检测项（举例） | 含义 | 要不要修 |
|---|---|---|---|
| **真泄露** | WebRTC 泄露、DNS 泄露、IPv6 绕过代理、分流导致部分网站看到真实 IP | 网站能拿到你的**真实 IP / 所在地** | **要修**（下文第 1–3 节） |
| **"像代理"的信号** | 时区/语言和 IP 不一致、机房 IP、连接指纹、往返延迟 | 网站猜你**在用代理**，但拿不到真实 IP | 可选（第 5 节） |
| **"被篡改"的信号** | 环境被篡改、指纹浏览器痕迹、谎言检测 | 浏览器在**伪造/加噪**指纹，反而显得与众不同 | 按需求取舍（第 4 节） |

任何 VPS 代理都会被识别为"机房 IP"，TCP/IP 指纹也是 VPS 的 Linux 而不是你的 Windows，
这些在代理原理上无法消除，也**不等于泄露**。

---

## 1. 服务器端（本项目已处理，执行一次更新即可）

```powershell
ssh vps "new-action-x --update --yes"
```

更新后服务器端会：

- **固定一个出口 IP**：优先使用 VPS 的 IPv4 出口，只有目标网站没有 IPv4 时才走 IPv6。
  以前同一台 VPS 会对有的网站用 IPv4、对有的网站用 IPv6，检测站会显示"多个出口"。
- **DNS 走加密 DoH**：解析请求通过 DoH 发给 Cloudflare 1.1.1.1 和 Google 8.8.8.8，
  DNS 解析器的位置和出口 IP 位置一致，VPS 服务商也看不到你查询了哪些域名。
- **封堵内网访问**：即使用"解析到内网地址的域名"，也无法通过代理访问 VPS 上的内部服务。

## 2. 客户端：让所有流量（包括 UDP）都进代理 —— 推荐 v2rayN 的 TUN 模式

浏览器的 **WebRTC 用 UDP 直连**（STUN），而"系统代理"只代理 HTTP/HTTPS 的 TCP 流量，
所以只开系统代理时，WebRTC 会绕过代理把真实 IP 告诉网站。这是最常见的"WebRTC 泄露 / IP 泄露"原因。

在 v2rayN 中（不同版本菜单名称略有不同）：

1. **以管理员身份运行 v2rayN**，因为 TUN 模式需要创建虚拟网卡。
2. 打开**启用 Tun**（主界面底部开关）。这样所有程序的 TCP 和 UDP 都进代理，包括 WebRTC 和 HTTP/3。
3. 在 *设置 → 参数设置 → Tun 模式设置* 里**启用 IPv6**。否则 IPv6 流量可能绕过 TUN 直连，泄露你的真实 IPv6。
4. **路由**：如果你不在中国大陆，请选择**全局**（全部走代理），而不是"绕过大陆"。
   在分流模式下，部分网站会走直连并看到你的真实 IP，检测站把这种情况标为"分流"。
5. 开启 TUN 后可以**关掉系统代理**，避免两套机制叠加。

## 3. Firefox 设置（不用 TUN 时必做，用 TUN 时也建议做）

在地址栏输入 `about:config`，搜索并修改下面几项：

| 设置项 | 值 | 作用 |
|---|---|---|
| `media.peerconnection.ice.proxy_only_if_behind_proxy` | `true` | 有代理时，WebRTC 只能经代理连接 |
| `media.peerconnection.ice.default_address_only` | `true` | WebRTC 只暴露默认路由地址 |
| `media.peerconnection.ice.no_host` | `true` | 不暴露局域网 IP 和 IPv6 网卡地址 |
| `network.proxy.socks_remote_dns` | `true` | 使用 SOCKS 代理时，DNS 也由代理解析，防止 DNS 泄露 |

如果你**完全不用**网页视频通话或网页会议，可以把 `media.peerconnection.enabled` 设为 `false`，
彻底关闭 WebRTC（最彻底，但网页会议、视频通话会失效）。

**代理设置**（*设置 → 常规 → 网络设置*）：

- **用 TUN 时**：选择"不使用代理"或"使用系统代理"都可以。
- **不用 TUN 时**：手动配置 SOCKS v5 为 `127.0.0.1`，端口填 v2rayN 设置里显示的本地端口（常见为 `10808`），
  并勾选 **"使用 SOCKS v5 时代理 DNS 查询"**。

## 4. "环境被篡改 / 指纹浏览器痕迹"：只能二选一

这类红项通常来自你**自己开启的防指纹措施**，常见来源有：

- `privacy.resistFingerprinting = true`（RFP）。它会把时区改成 UTC、给 Canvas 加噪声。
- `privacy.fingerprintingProtection = true`，或在增强型跟踪保护（ETP）里选了"严格"。
  新版 Firefox 的严格模式会随机化 Canvas 等数值。
- 修改指纹的扩展：CanvasBlocker、Chameleon、各种 User-Agent 切换器，以及 Arkenfox 这类 `user.js` 配置。

检测站发现这些数值"不可能"或前后矛盾，就会报"被篡改"。
这里的取舍是：**加噪声能防止跨站长期追踪，但会让你在人群里显得很特别**。所以：

- **日常上网、想看起来"正常"**（推荐）：使用**标准 Firefox**，关闭 RFP 和改指纹的扩展，
  ETP 选"标准"，只保留 uBlock Origin 这类广告拦截扩展。
  检查方法：在 `about:config` 搜索 `resistFingerprinting` 和 `fingerprintingProtection`，确认都是 `false`；
  在 `about:addons` 停用改指纹的扩展。
- **需要匿名、不想被追踪**：不要自己拼凑方案，直接使用
  [Mullvad Browser](https://mullvad.net/browser) 或 [Tor Browser](https://www.torproject.org/)。
  它们让所有用户的指纹一样，"被篡改"是有意为之，且隐藏在大量相同用户中。
  Mullvad Browser 可以直接通过本项目的代理上网（按第 3 节设置 SOCKS v5 即可）。

不要再用扩展去"修复被篡改"，每多一层伪装就多一个破绽。

## 5. 时区、语言和 IP 不一致（可选）

- **时区**：浏览器时区来自你电脑的系统时区。VPS 在伦敦（Europe/London），
  如果你电脑的时区是其他地区，检测站就会报"时区和 IP 不一致"。
  最自然的解决办法是**选一个和你所在时区一致的 VPS 机房**（例如人在德国就用 Vultr 法兰克福），
  延迟也会更低。用扩展伪造时区会被"谎言检测"发现，反而更糟。
- **语言**：中文浏览器配英国 IP 在海外华人中很常见，这只是"信号"，不是泄露。
  如果确实想消除这一项，可以在 Firefox *设置 → 语言* 里把英文排在首位。
- **机房 IP、欺诈分数（ipqs）**：Vultr 属于数据中心网络，这是 VPS 的固有属性。
  如果要"原生住宅 IP"，需要另购住宅 IP 服务，不在本项目范围内。

## 6. 复测清单

按顺序完成：服务器更新 → v2rayN TUN + IPv6 + 全局 → Firefox 设置 → 重启 Firefox。然后复测：

| 检测项 | 期望结果 |
|---|---|
| egress：所有检测点 | 都显示 **同一个 VPS IPv4**；IPv6 检测点显示 VPS 的 IPv6 或不可用，**不会**出现你家的 IP |
| egress：WebRTC（UDP） | 显示 VPS 的 IP，或者"无/被阻止" |
| who：DNS 泄露 | 解析器位于 Cloudflare 或 Google 在英国附近的节点 |
| who：局域网地址 / IPv6 泄露网卡 MAC | 无 |
| who：环境被篡改 / 指纹浏览器痕迹 | 按第 4 节使用标准 Firefox 后应消失；用 Mullvad 或 Tor 时属于正常现象 |
| who：机房 IP / 连接指纹 / 往返延迟 | 仍会显示，这是代理固有特征（见第 0 节） |
