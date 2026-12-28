# Hysteria 2 + AnyTLS 一键安装脚本

v2.4.1 面向使用 systemd 的个人 Linux VPS。可以只装 Hy2，也可以用同一张可信公网 IP 证书运行两个节点。两项服务单独管理，密码独立，用分享链接直接导入客户端，无需域名或订阅。

| 节点 | 服务 | 新装默认端口 | 内核 |
|---|---|---|---|
| Hy2 | `hysteria-server.service` | UDP 443 | 官方 Hysteria，最低 2.9.2 |
| AnyTLS | `hy2-anytls.service` | TCP 8443 | 独立的 [sing-box 1.14.11](https://github.com/SagerNet/sing-box/releases/tag/v1.14.11) |

## 已有 Hy2，保留原节点升级

对于本脚本管理的 v2.0.13 节点，先更新管理命令，再核对证书。

```bash
sudo hy2 --update-script
sudo hy2 --version
sudo hy2 --cert-check
```

确认管理脚本为 `2.4.1` 或更新版本。`--update-script` 从本仓库 `master` 下载更新，只接受更高版本，检查 Bash 语法后替换 `/usr/bin/hy2`。它保留配置和内核，不重启服务。只想升级管理命令，到这里即可。

**给 Hy2 加装 AnyTLS** 时，先确认 Hy2 使用可信公网 IP 证书且本机握手通过。在云安全组和 VPS 防火墙放行 TCP 8443，再执行以下命令。

```bash
sudo hy2 --dual-ip
sudo hy2 --cert-check
```

- 原 Hy2 的 UDP 端口、密码、混淆、证书和客户端文件保持不变。只需导入新增的 `anytls://` 链接。可用 `sudo hy2 --links` 再次查看，链接含密码，请勿公开。
- 需要其他 TCP 端口可用 `sudo hy2 --dual-ip 9443`。已装 AnyTLS 时省略端口沿用原值。**已有域名 AnyTLS 时，此命令会将它改为 IP**，保留密码和填充方案，需重新导入 AnyTLS。保留域名时请跳过这一步。
- 两个节点均已部署，只想启用新版证书维护时，用 `sudo hy2 --cert-watch enable`。单独更新脚本会保留原续期指令和定时任务设置。
- 老版本没有在线更新入口时，按下节下载文件，再执行 `sudo bash hysteria.sh --install`。已有正常 v2 配置时只刷新管理命令。安装记录与配置不符或缺少配置时会停止，请先核对备份。**升级不要用 `--reinstall`**，该命令会重置 Hy2 配置和密码。

## 全新安装

请使用仍受维护的 Linux 发行版，准备可直连的公网 IP、systemd、flock 和 OpenSSL 1.1.1 或更新版本。AnyTLS 支持 amd64、arm64，需要 tar、gzip 和 sha256sum。脚本按架构核对下载包的 SHA-256，将内核安装为 `/usr/local/bin/hy2-sing-box`，保留系统现有的 sing-box。

放行节点所用的 UDP 和 TCP 端口。新建 ACME 订单优先用 TCP 443 验证，被占用时尝试空闲的 TCP 80。续期也需要相应端口。脚本不改防火墙和安全组。

先下载成文件，运行时选一种安装方式。请勿通过管道把脚本交给 Bash。

```bash
curl -fL --proto '=https' --proto-redir '=https' https://raw.githubusercontent.com/LIU-31415/hysteria2-onekey/master/hysteria.sh -o hysteria.sh
```

| 用途 | 命令 | 证书和行为 |
|---|---|---|
| 同一 IP 运行双节点 | `sudo bash hysteria.sh --dual-ip` | 申请可信 IP 证书，失败即停。若 Hy2 已运行而 AnyTLS 安装失败，保留 Hy2 |
| 只装 Hy2 | `sudo bash hysteria.sh --install` | 优先申请 IP 证书。首次申请失败可回退到自签名证书和 SHA-256 指纹固定 |
| 已有域名证书 | `sudo bash hysteria.sh --dual` | 按提示输入直连域名、完整证书链和未加密私钥的绝对路径、TCP 端口。全新安装时两项服务使用这张证书，已有 Hy2 时仅配置 AnyTLS |
| 自选端口、密码或证书 | `sudo bash hysteria.sh` | 选菜单 `2` 配置 Hy2 |

已有 ACME 订单异常时先处理原订单。`--dual-ip` 要求证书覆盖 Hy2 使用的 IP、通过系统信任链验证且密钥匹配。自签名或仅含域名的证书不能复用。两项服务各存一份相同的证书和私钥，私钥泄露时需要同时换证。

## 导入客户端

`sudo hy2 --links` 输出可直接复制的链接。v2rayN 请为 AnyTLS 选用支持该协议的内核，核对地址、端口和 SNI。使用可信证书时保持“跳过证书验证”关闭。

| 文件 | 内容 |
|---|---|
| `/root/hy/url.txt` 和 `/root/hy/anytls.txt` | Hy2 和 AnyTLS 链接 |
| `/root/hy/hy-client.yaml` | 官方 Hysteria 客户端 SOCKS5 配置 |
| `/root/hy/hy-client-tun.yaml` | 官方 Hysteria 客户端 TUN 配置 |

使用自签名证书时务必核对并保留 `pinSHA256`。单独跳过证书验证无法确认服务器身份。[v2rayN 8.0.5 的 sing-box 配置生成逻辑](https://github.com/2dust/v2rayN/blob/8.0.5/v2rayN/ServiceLib/Services/CoreConfig/Singbox/SingboxOutboundService.cs#L460-L485)不会仅凭该链接固定指纹，可改用官方 Hysteria 客户端加载生成的 YAML。外部证书优先选 ECDSA 或 RSA，留意[官方客户端的 Ed25519 兼容限制](https://v2.hysteria.network/docs/advanced/Full-Client-Config/#quic-parameters)。

TUN 配置会排除服务器 IP。域名解析结果改变时请更新 `ipv4Exclude` 或 `ipv6Exclude`，避免连接回环。macOS 请将 `tun.name` 改成 `utun` 加数字，例如 `utun123`。

## 证书续期和同步

`--dual-ip` 会启用每 4 小时一次的检查，附加最多 10 分钟随机延迟。日常续期仍由 acme.sh 或原签发工具负责。运行正常时检查不会重启节点。可在菜单 `9` 管理。

| 命令 | 用途 |
|---|---|
| `sudo hy2 --cert-check` | 只检查证书、续期安排、源文件差异和本机握手 |
| `sudo hy2 --cert-watch status` | 查看定时器、下次执行时间和上次失败情况 |
| `sudo hy2 --cert-watch enable` | 启用维护，并尝试迁移本脚本的旧续期指令 |
| `sudo hy2 --cert-watch run` | 立即维护一次，包括符合条件的补续、同步和生效检查 |
| `sudo hy2 --refresh-certs` | 只同步已记录来源的证书副本，不申请新证书 |
| `sudo hy2 --cert-watch disable` | 关闭定时维护，保留原签发工具的续期任务。此后需自行同步副本 |
| `sudo hy2 --cert-watch restore-hook` | 恢复本脚本旧的续期指令，换证后会重启运行中的 Hy2 |

**什么时候会断开连接**

[Hy2 在新握手时读取证书](https://v2.hysteria.network/zh/docs/advanced/Full-Server-Config/#tls)，[sing-box 监视证书和私钥文件](https://github.com/SagerNet/sing-box/blob/v1.14.11/docs/configuration/shared/tls.md#certificate_path)。维护时会校验磁盘文件并用新连接确认生效。只有间隔约 2 秒的两次握手均确认仍在提供不同的证书、磁盘证书未变且服务仍运行，才尝试重启对应服务一次，届时该服务的连接会中断。超时或认证失败不会触发这个重启。已停止的服务保持停止。

新建的受管订单换证后会请求后台检查。旧订单只有在标识、部署路径和原指令均匹配时才迁移。自定义指令和外部订单保持原样，可能仍会重启服务。管理菜单占用锁时自动维护会推迟，可退出菜单后手动执行 `--cert-watch run`。

**续期告警怎么处理**

- IP 证书剩余 72 小时、域名证书剩余 14 天时开始提醒，剩余不足 24 小时或已过期时检查失败。日志在 `sudo journalctl -u hy2-cert-watch.service -n 40 --no-pager`，没有外部通知。
- 短期 IP 证书要求 acme.sh 至少 3.1.4，并保留其正常续期任务。仅对本脚本创建且部署路径匹配的订单，续期计划逾期至少 4 小时且剩余有效期不超过 48 小时（IP）或 7 天（域名）时才尝试补续，3 小时内不重复。已有 webroot 订单沿用原网站的 TCP 80 验证目录。
- 外部证书由原工具续期，之后可执行 `sudo hy2 --refresh-certs`。旧版导入的 Hy2 证书若未记录源路径，需先重新导入。自动维护拒绝用更早到期的源证书覆盖副本。同步验证失败时尝试恢复对应副本和服务状态，签发工具写入的源文件需在原工具中处理。

## 混淆和填充

**Hy2** 新装默认 Salamander，升级沿用原设置。切换 [Gecko](https://v2.hysteria.network/zh/docs/advanced/Full-Server-Config/) 前，先核对所有设备实际使用的客户端内核。以下例子中的版本需替换为自己的版本。

```bash
sudo hy2 --check-gecko sing-box 1.14.11
sudo hy2 --obfs gecko sing-box 1.14.11
```

脚本检查服务端 Hysteria ≥ 2.9.2，客户端最低正式版为 sing-box 1.14.0、mihomo 1.19.34 或 Hysteria 2.9.2。切换会重启运行中的 Hy2，保持端口和密码，需重新导入 Hy2 并核对客户端是否保留 `gecko` 和混淆密码。执行 `sudo hy2 --obfs salamander` 可切回。Gecko 仍依赖 UDP，无法保证避免封锁。

**AnyTLS** 首次安装参考 [dun 的填充生成逻辑](https://github.com/byJoey/dun/blob/main/proto.go#L49-L77) 随机生成方案，重启、续期和重复安装沿用原方案。菜单 `8 → 6` 可修改，也可用 `sudo hy2 --anytls-padding random` 首次启用、`rotate` 重新生成或 `default` 恢复内核默认。方案变化时先运行 `sing-box check`，只重启运行中的 AnyTLS，原链接继续使用。

## 维护与卸载

运行 `sudo hy2` 打开菜单，`sudo hy2 --help` 查看命令。

- 菜单 `3 → 2` 可重新生成 Hy2 客户端文件。菜单 `4` 管理 Hy2，`8 → 3` 管理 AnyTLS。菜单 `6` 单独更新 Hysteria 内核，会短暂中断 Hy2。
- `sudo hy2 --diagnose` 核对安装记录、配置、链接、监听端口和证书。若本机正常但客户端连不上，检查安全组、实际端口和客户端内核。服务日志可用 `sudo journalctl -u hysteria-server -u hy2-anytls -n 50 --no-pager` 查看。
- 修改前脚本会建立快照，配置备份保留最近 3 份。回滚不完整时按提示保留快照并核对恢复路径。v1 节点请先备份，再按旧版流程卸载后安装 v2。
- 只删 AnyTLS 用 `sudo hy2 --remove-anytls`，输入 `REMOVE`。全部卸载用 `sudo hy2 --uninstall`，输入 `UNINSTALL`。脚本保留非本次安装创建的内核、共享 ACME 资源和其他订单。卸载中断后重新执行卸载，完成前会阻止覆盖安装记录。

开发和验收步骤见 [TESTING.md](TESTING.md)。
