# thu-vpn-connector

清华校园网的无头连接器。用 [zju-connect](https://github.com/Mythologyli/zju-connect)（Go 单一二进制）
替代 aTrust 图形客户端，连接清华 aTrust 网关 `vpn.tsinghua.edu.cn`，对外提供 SOCKS5 / HTTP 代理。

**背景**：清华已下架老的 SSL VPN（`sslvpn.tsinghua.edu.cn`，openconnect 时代用的），改用 aTrust 网关。
官方只发 GUI 客户端；本项目让同一套认证在命令行里常驻运行、开机自启。

> 仓库内不含任何凭据或个人路径：登录会话放在 `~/.local/state/thu-vpn-connector/`（600），
> systemd 单元是模板渲染的，安装时才写入实际的用户名与家目录。

## 组成

| 路径 | 说明 |
|---|---|
| `bin/zju-connect` | 上游二进制（不入库，`scripts/install.sh` 可下载） |
| `systemd/thu-vpn-connector.service.in` | 单元模板，`@HOME@` / `@USER@` 安装时替换 |
| `scripts/install.sh` | 下载二进制、渲染并注册单元、启动服务 |
| `scripts/relogin.sh` | 会话过期后重新认证 |
| `scripts/status.sh` | 服务、端口、隧道三层自检 |
| `scripts/healthcheck.sh` | 看门狗：探活失败时重启服务 |
| `systemd/thu-vpn-connector-health.{service.in,timer}` | 每 3 分钟跑一次看门狗 |
| `hooks/NetworkManager-99-thu-vpn-connector.in` | 网卡上线即刻同步路由，事件驱动换网 |

运行时数据（不在本仓库）：

```
~/.local/state/thu-vpn-connector/client_data.json   登录会话，600
```

## 端口

```
SOCKS5  127.0.0.1:1080
HTTP    127.0.0.1:1081
```

## 与 Clash 的关系

Clash 把校园网流量交给 `THU-VPN` 代理组，该组在 `~/service/thussl/clash-manager.py` 里被定义成
`socks5 127.0.0.1:1080`，于是链路是：

```
校园域名/IP → Clash(TUN + 规则) → THU-VPN(socks5) → 本项目 → vpn.tsinghua.edu.cn
```

两点必须同时满足，否则校园网不通：

1. Clash TUN 开启（`verge.yaml` 的 `enable_tun_mode: true`）。没有 TUN，IP 层流量不会被接管。
2. 校园域名能解析出真实 IP（`clash-manager.py` 给校内 DNS 加了公共 DNS 兜底）。
   zju-connect 的 SOCKS5 不支持 UDP，校内 DNS 查询走不了隧道。

## 会话过期怎么处理

aTrust 的授权码是一次性的：浏览器一旦访问回调地址，服务端就把码消费掉，命令行再拿同一个码会报
`invalid redirect url`。所以不能「先登录再复制地址栏」。

`scripts/relogin.sh` 的做法：

1. 临时把 `vpn.tsinghua.edu.cn` 写进 `/etc/hosts` 指到本机，让浏览器拿到码却发不出去；
2. 用**独立配置目录**启动一个 Edge 窗口（从主配置复制登录 cookie，通常不用重输密码；未登录时在窗口里登录一次），打开授权链接；
3. 从临时配置的会话文件中取出那个未被消费的码，关掉临时窗口；
4. 还原 `/etc/hosts` 并确认解析回到真实地址，用 `-oauth2-code` 兑换，写入会话文件，重启服务。

```bash
scripts/relogin.sh
```

> **为什么用独立配置目录**：主配置的 Edge 会复用已建立的连接到 `vpn.tsinghua.edu.cn`（以及缓存 DNS），
> 导致它根本不会再查 `/etc/hosts`，把授权码直接送到真实服务器消费掉（2026-12-16 复现）。
> 独立配置目录没有旧连接和缓存，拦截才稳定生效。
>
> 默认浏览器是 `microsoft-edge`（可用环境变量 `EDGE_BIN` 覆盖），cookie 取自
> `~/.config/microsoft-edge/Default`（换浏览器要改脚本里的路径/变量）。

## 认证方式变了怎么办

```bash
bin/zju-connect -protocol atrust -server vpn.tsinghua.edu.cn -port 443 -auth-info
```

会列出当前可用的 `loginDomain` / `authType`，同步改单元模板里的 `-login-domain` 与 `-auth-type`。

## 换网多久生效

两条路径：**事件驱动**为主，**轮询**兜底。

| 触发方式 | 延迟 | 说明 |
|---|---|---|
| NetworkManager 钩子 | **约 2.2 秒** | 网卡 up 立刻调 `clash-manager.py sync`，实测 2.2 s 完成路由切换 |
| clash-manager 轮询 | 最多 20 秒 | `poll_seconds: 20`，钩子没触及时兜底 |
| 隧道重绑 | +约 4 秒 | 仅当校外且探活发现隧道不可用时才重启，正常情况不打断 |

钩子的行为（`hooks/NetworkManager-99-thu-vpn-connector.in`）：

1. 只处理物理网卡（`wl* eth* en* et*`）的 `up` 事件，`setsid` 后台执行，不阻塞 NM；
2. 有界等待该网卡拿到 IPv4 默认路由（最多 15 s）；
3. **一次** `clash-manager.py sync` 同时完成判断与切换（`state` + `sync` 分开调会多花一倍探测时间）；
4. 校外时再探一次隧道：可用就跳过，不可用才重启连接器把隧道绑到新网络。

安装位置是 `/etc/NetworkManager/dispatcher.d/99-thu-vpn-connector`（root、0755，`install.sh` 渲染写入）。
日志：`journalctl -t thu-vpn-nm`。

## 隧道看门狗

aTrust 不推 DNS，zju-connect 的 keep-alive 因而关闭；网络抖动后会出现「服务 active、端口在监听、
但隧道已经不通」的半死状态，进程自己发现不了（本机实测过一次：需要重启服务才恢复）。

因此装了一个每 3 分钟的探活：

```bash
systemctl list-timers thu-vpn-connector-health.timer   # 看下次触发
journalctl -t thu-vpn-connector-health                 # 看它做过什么
```

- 探活方式：经 SOCKS5 连校内 DNS `166.111.8.28:53`
- 不通 → 自动 `systemctl restart thu-vpn-connector`
- 重启后仍不通 → 记日志提示运行 `scripts/relogin.sh`（说明是会话过期，不是抖动）

## 已知限制

- 服务端不推 DNS，zju-connect 的 keep-alive 处于关闭状态；长时间空闲后可能需要 `scripts/relogin.sh`。
- 第三方客户端可能不符合清华的客户端使用规定，账号风险自负。
- 升级：`ZJU_CONNECT_VERSION=vX.Y.Z scripts/install.sh`。


## 清华大学官方指南

官方 VPN 文档在「信息化用户服务平台 → VPN服务」栏目：<https://its.tsinghua.edu.cn/1wzcycejdh_list.jsp?urltype=tree.TreeTempUrl&wbtreeid=1771>

| 文档 | 链接 |
|---|---|
| aTrust PC 客户端安装及使用说明（2026-01-09） | [网页](https://its.tsinghua.edu.cn/1wzcycejdh_content.jsp?urltype=news.NewsContentUrl&wbtreeid=1771&wbnewsid=4536) · [PDF](https://its.tsinghua.edu.cn/__local/7/9C/35/5867650D6156C93C37F6C139B11_19811FC6_9C3F7.pdf) |
| aTrust 手机客户端安装及使用说明（2026-01-09） | [网页](https://its.tsinghua.edu.cn/1wzcycejdh_content.jsp?urltype=news.NewsContentUrl&wbtreeid=1771&wbnewsid=4535) · [PDF](https://its.tsinghua.edu.cn/__local/2/92/34/496B47C68DCA6CE503135340E62_F0112F4A_8BB81.pdf) |
| WebVPN 双因素认证操作指南（2024-08-23） | [网页](https://its.tsinghua.edu.cn/1wzcycejdh_content.jsp?urltype=news.NewsContentUrl&wbtreeid=1771&wbnewsid=4000) |

官方口径的三个要点（与本项目对应关系）：

1. **服务器地址是 `https://vpn.tsinghua.edu.cn`** —— 这就是本项目 `-server vpn.tsinghua.edu.cn` 用的网关。
2. **认证走统一身份认证（OAuth2）** —— 官方是「客户端点『前往浏览器登录』→ 跳转统一身份 → 登录后托盘图标变彩色」；
   本项目把同一段流程拆成 `-login-domain customOAuth74220 -auth-type auth/httpsOAuth2`，由 `scripts/relogin.sh` 完成。
3. **客户端只有 Windows / macOS / 手机版** —— 官方没有 Linux 命令行客户端，这也是本项目的存在理由。

旧文档（SSLVPN 时代的安卓/苹果客户端指引）仍挂在同一栏目，但那套网关已下线，不要再按它配置。

## 参考项目

上游与同类实现，按用途分：

| 项目 | 说明 |
|---|---|
| [Mythologyli/zju-connect](https://github.com/Mythologyli/zju-connect) | **本项目使用的核心**。ZJU RVPN 的 Go 实现，同时支持 `easyconnect` 与 `atrust` 两种协议，提供 TUN / SOCKS5 / HTTP |
| [chenx-dust/EZ4Connect](https://github.com/chenx-dust/EZ4Connect) | 同一作者的协议实现路线，带 GUI，支持 aTrust，适合桌面图形使用 |
| [kowyo/hitsz-connect-verge](https://github.com/kowyo/hitsz-connect-verge) | 哈工大深圳的同类封装，可作为「把命令行客户端做成桌面应用」的参考 |
| [Cedar17/zju-connect-android](https://github.com/Cedar17/zju-connect-android) | 基于 zju-connect 的 Android 端，支持 aTrust 协议 |
| [docker-easyconnect/docker-easyconnect](https://github.com/docker-easyconnect/docker-easyconnect) | 把官方 EasyConnect / aTrust 客户端跑在容器里，暴露 SOCKS5/HTTP。不想用第三方协议实现时的正统替代 |
| [kenvix/aTrustLogin](https://github.com/kenvix/aTrustLogin) | 自动化登录 aTrust（Selenium + TOTP），用于无人工干预的容器化部署 |
| [FlyingFishBall/Clear_aTrust](https://github.com/FlyingFishBall/Clear_aTrust) | 深度清理 aTrust 卸载残留，排查客户端冲突时有用 |
| [清华信息化用户服务平台 · VPN 服务](https://its.tsinghua.edu.cn/1wzcycejdh_list.jsp?urltype=tree.TreeTempUrl&wbtreeid=1771) | 官方 VPN 说明与客户端下载 |

协议本身的思路参考：aTrust 是深信服的零信任（SDP）方案，客户端通过 HTTPS 完成统一身份 OAuth，
再建立私有隧道；隧道内按资源授权放行，因此「连上 ≠ 全网通」。

## 许可证

本项目自有的脚本、单元模板与文档采用 **MIT**，见 [LICENSE](LICENSE)。

依赖与边界：

| 组件 | 许可 | 说明 |
|---|---|---|
| 本项目脚本 / systemd 模板 / 文档 | MIT | 即本仓库内容 |
| [zju-connect](https://github.com/Mythologyli/zju-connect) | **AGPL-3.0** | 上游二进制不随本仓库分发，由 `scripts/install.sh` 从上游 Releases 直接下载；使用、修改或再分发它时须遵守 AGPL-3.0 |

也就是说：本仓库的 MIT 只覆盖这里的代码。若你把 `bin/zju-connect` 一并打包分发，那一份就要按 AGPL-3.0 处理。
