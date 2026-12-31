# Hysteria 2 和 AnyTLS 一键安装脚本

v2.4.7 支持单独安装 Hy2、单独安装 AnyTLS，或同时安装两个节点。每个节点有独立密码、分享链接和服务。可以先用一个，以后再装另一个。公网 IP 证书模式无需域名。

| 节点 | 传输方式及默认端口 | 服务 | 内核 |
|---|---|---|---|
| Hy2 | UDP 443 | `hysteria-server.service` | 官方 Hysteria，最低 2.9.2 |
| AnyTLS | TCP 8443 | `hy2-anytls.service` | 首次安装使用独立的 [sing-box 1.14.12](https://github.com/SagerNet/sing-box/releases/tag/v1.14.12) |

## 第一次使用

准备一台有直连公网 IP 的 Linux VPS，需要 systemd、flock 和 OpenSSL 1.1.1 或更新版本。AnyTLS 支持 amd64 和 arm64，需要 tar、gzip 和 sha256sum。脚本校验下载包的 SHA-256，保留系统已有的 sing-box。

在 VPS 防火墙和云安全组放行所选节点的端口。自动申请和续期证书还需 TCP 443，已占用时尝试空闲的 TCP 80。仅在 TCP 80 独立验证需要时补装 socat。脚本不会修改防火墙。

下载到 VPS 后运行。已经有新版 `hysteria.sh` 的用户可以跳过下载。

```bash
curl -fL --proto '=https' --proto-redir '=https' https://raw.githubusercontent.com/LIU-31415/hysteria2-onekey/master/hysteria.sh -o hysteria.sh
sudo bash hysteria.sh --version
sudo bash hysteria.sh
```

确认版本为 `2.4.7` 或更新版本。第一次打开只有三个选择。

```text
  1) 安装 Hy2（UDP）
  2) 安装 AnyTLS（TCP）
  3) 同时安装两个节点

  0) 退出（回车）
```

只用 AnyTLS 时选 `2 → 1`，回车使用 TCP 8443，或输入自己的端口。脚本会申请可信 IP 证书、安装独立的 sing-box、开启证书维护。不会安装 Hysteria 内核或创建 Hy2 节点。

## 安装后怎么管理

以后运行 `sudo hy2` 打开面板。即使只装了 AnyTLS，管理命令也叫 `hy2`。首页显示已安装服务的运行状态和端口，选择查看链接或配置后才会显示密码。子菜单选 `0` 或直接回车返回。

| 首页编号 | 功能 |
|---|---|
| `1` | Hy2。未安装时选快速或自定义安装，已安装可管理服务、查看配置、修改参数、切换混淆或重新生成客户端文件 |
| `2` | AnyTLS。未安装时选 IP 或域名证书，已安装可管理服务、改端口、调整填充或更换证书来源 |
| `3` | 查看已安装节点的分享链接。仅在没有节点时用于同时安装两个节点 |
| `4` | 本机诊断，检查服务、端口、证书和配置 |
| `5` | 证书检查、同步和自动维护 |
| `6` | 更新与维护。可更新管理脚本、管理两个内核或卸载节点 |
| `7` | 网络优化与隐私。检查文件权限和握手、采样 UDP、管理日志，按需试用和恢复网络参数 |

首次安装 AnyTLS 会启动服务，并设置开机自启。之后重复安装、修改端口或更换证书时，已停止的 AnyTLS 保持停止，原有的开机自启设置不变。修改端口后，请用菜单 `3` 获取新链接。需要启动服务时，选 `2 → 1 → 3`。

### 从旧版升级

已安装本脚本的 v2 节点可运行以下命令。脚本从本仓库 `master` 检查更新，只接受更高版本。更新管理命令保留节点参数、证书、内核和服务运行状态。

```bash
sudo hy2 --update-script
sudo hy2 --version
sudo hy2 --cert-check
```

没有在线更新入口且已有正常 Hy2 配置时，可下载新版执行 `sudo bash hysteria.sh --install`。如果只装了 AnyTLS，`--install` 会安装 Hy2。**升级不要用 `--reinstall`**，它会重置 Hy2 的配置和密码。原安装记录与配置不符时，先核对备份。

### 网络优化与隐私

节点运行正常时保留原参数。**晚高峰视频卡顿时，保持播放，选 `7 → 5` 采样 30 秒**。也可以直接用下面的命令。检查不会重启服务，不抓包，报告不显示来源地址、密钥或分享链接。

```bash
sudo hy2 --network status      # 7 → 1，检查网络参数、私钥和分享文件权限、日志输出
sudo hy2 --network health      # 7 → 4，检查本机监听和握手
sudo hy2 --network sample 30   # 7 → 5，采样 1 至 120 秒，仅适用于 Hy2
sudo hy2 --network history     # 查看自动重启计数和近 24 小时警告及以上日志条数
```

- **Hy2 套接字丢弃**指该 UDP 监听的计数。收发缓冲错误统计整台 VPS，其他 UDP 程序也可能贡献。建议在卡顿和流畅时各测一次。没有本机错误也无法排除公网丢包、晚高峰拥塞或视频源限速。
- **缓冲错误反复增加**时，可用 `7 → 2` 临时把全机套接字收发缓冲区上限分别提高至至少 16 MiB。已有更高值保持不变。不会重启节点，已有套接字不会自动扩容，等服务下次正常启动后再对比。用 `7 → 6 → 1` 恢复原值，保留其他程序后续的调整。试用记录在 `/run`，系统重启后失效。参见 [Hysteria 性能建议](https://v2.hysteria.network/zh/docs/advanced/Performance/)。
- **高延迟线路上传受限**时可选 `7 → 3`，把服务端 QUIC 单流和单连接的接收窗口上限调到 16 和 40 MiB。可能增加内存占用，单纯看视频建议保留[默认值](https://v2.hysteria.network/zh/docs/advanced/Full-Server-Config/)。用 `7 → 6 → 2` 撤销。该选项写入 Hy2 配置，保留手动配置。
- **减少来源地址记录**可选 `7 → 7`，选择节点后选 `1` 关闭应用标准输出和错误输出，选 `2` 恢复。关闭后也看不到这些输出里的错误详情，异常统计可能不完整。已有日志、系统记录和服务商记录不受影响。

修改窗口或日志输出会短暂中断对应运行中节点的连接。已停止的服务保持停止。命令行直接执行对应操作，分别用 `--network buffers trial|restore`、`--network quic expanded|default` 和 `--network logs hy2|anytls quiet|normal`，每组竖线两侧选一项。

经节点转发的连接通常向目标网站显示 VPS 的出口地址。VPS 仍能看到接入它的来源地址。只改服务端无法阻止客户端直连、保证匿名或避免封锁。分享日志前请先遮盖地址、域名和凭据。

### 管理内核

运行 `sudo hy2`，选择 `6 → 2`。这里显示已安装节点的当前版本和可用备份，只列出适用的操作。

| 编号 | 操作 | 命令行 |
|---|---|---|
| 进入页面 | 查看本机版本和备份 | `sudo hy2 --core status` |
| 1 | 查询两个项目的最新稳定版 | `sudo hy2 --core check` |
| 2 | 更新 Hysteria（Hy2） | `sudo hy2 --core update hy2` |
| 3 | 更新专用 sing-box（AnyTLS） | `sudo hy2 --core update anytls` |
| 4 | 逐个更新已安装的内核 | `sudo hy2 --core update all` |
| 5 | 选择一个内核，恢复上次备份 | `sudo hy2 --core rollback hy2` 或 `sudo hy2 --core rollback anytls` |

菜单切换前需要确认，命令行指定目标后直接执行。**切换内核会中断该节点现有连接。** 已停止的服务保持停止，开机自启设置不变。版本相同或本机版本更高时跳过。日常改端口、换证和调整填充都沿用现有内核。

- 查新和更新需要 Python 3、curl 和 sha256sum。脚本从 [Hysteria](https://github.com/HyNetworks/hysteria/releases/latest) 和 [sing-box](https://github.com/SagerNet/sing-box/releases/latest) 的官方稳定版中按架构选包，核对 [GitHub 发布文件的 SHA-256](https://docs.github.com/en/rest/releases/assets) 和内核版本。网络失败、限流或缺少有效校验值时保留原内核。
- 每个内核保留一份本机备份，文件名以 `.hy2-previous` 和 `.hy2-previous.meta` 结尾。回退无需联网，回退成功后可再切回。请给备份和临时文件留出磁盘空间。
- 正在运行的节点切换后会检查服务和本机握手。失败时尝试恢复原内核及对应记录。两个节点分别处理，某个节点失败不会撤销另一个已完成的更新。若自动恢复失败，请保留提示中的快照。
- 只装了 AnyTLS 时，更新不会创建 Hy2 节点。请勿直接覆盖 `/usr/local/bin/hy2-sing-box`，脚本会核对它的校验值。

### 用命令直接安装

| 用途 | 脚本参数 | 行为 |
|---|---|---|
| 安装 Hy2 | `--install` | 默认 UDP 443。首次单独申请 IP 证书失败可回退到自签名和指纹固定 |
| 安装 AnyTLS | `--anytls [TCP端口]` | 单独申请或复用可信 IP 证书，申请失败即停 |
| AnyTLS 使用已有域名证书 | `--anytls-domain` | 按提示填写直连域名、证书链和未加密私钥的绝对路径、TCP 端口 |
| 同一 IP 运行两个节点 | `--dual-ip [TCP端口]` | 复用同一张可信 IP 证书。若 AnyTLS 安装失败，保留已运行的 Hy2 |
| 用已有域名证书安装双节点 | `--dual` | 新装时两个节点使用这张证书。已有 Hy2 时保留原 Hy2 |

例如 `sudo bash hysteria.sh --anytls 9443`。已安装后可用 `sudo hy2 --links` 查看分享链接。链接含密码，请勿公开。

- 已有 Hy2 时，`--anytls` 和 `--dual-ip` 要求原证书覆盖当前 IP、通过信任链校验且密钥匹配。自签名或仅含域名的证书不能复用。也可以为 AnyTLS 单独配置域名证书。
- 已有域名 AnyTLS 时，运行 IP 模式命令会切换连接地址，保留密码和填充方案。地址或端口改变后需重新导入该节点。
- 共用证书时，两项服务分别使用证书和私钥副本。任一私钥泄露都需要同时换证。为兼容旧版，只装 AnyTLS 时也会使用 `/etc/hysteria/` 存放管理记录和受管证书源文件，请勿手工删除。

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

`--anytls` 和 `--dual-ip` 会启用每 4 小时一次的检查，附加最多 10 分钟随机延迟。日常续期仍由 acme.sh 或原签发工具负责。运行正常时检查不会重启节点。可在菜单 `5` 管理。

| 命令 | 用途 |
|---|---|
| `sudo hy2 --cert-check` | 只检查证书、续期安排、源文件差异和本机握手 |
| `sudo hy2 --cert-watch status` | 查看定时器、下次执行时间和上次失败情况 |
| `sudo hy2 --cert-watch enable` | 启用维护，并尝试迁移本脚本的旧续期指令 |
| `sudo hy2 --cert-watch run` | 立即维护一次，包括符合条件的补续、同步和生效检查 |
| `sudo hy2 --refresh-certs` | 只同步已记录来源的证书副本，不申请新证书 |
| `sudo hy2 --cert-watch disable` | 关闭定时维护，保留原签发工具的续期任务。此后需自行同步副本 |
| `sudo hy2 --cert-watch restore-hook` | 仅适用于已安装 Hy2 的受管订单，恢复换证后重启 Hy2 的旧指令 |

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

**AnyTLS** 首次安装参考 [dun 的填充生成逻辑](https://github.com/byJoey/dun/blob/main/proto.go#L49-L77) 随机生成方案，重启、续期和重复安装沿用原方案。菜单 `2 → 3` 可修改，也可用 `sudo hy2 --anytls-padding random` 首次启用、`rotate` 重新生成或 `default` 恢复内核默认。方案变化时先运行 `sing-box check`，只重启运行中的 AnyTLS，原链接继续使用。

## 维护与卸载

运行 `sudo hy2` 打开菜单，`sudo hy2 --help` 查看命令。

- 菜单 `1 → 1` 和 `2 → 1` 分别管理 Hy2 和 AnyTLS 的服务与日志。`1 → 5` 重新生成 Hy2 客户端文件。`6 → 1` 更新管理脚本，`6 → 2` 管理已安装的内核。
- `sudo hy2 --diagnose` 核对安装记录、配置、链接、监听端口和证书。若本机正常但客户端连不上，检查安全组、实际端口和客户端内核。服务日志可用 `sudo journalctl -u hysteria-server -u hy2-anytls -n 50 --no-pager` 查看。
- 修改前脚本会建立快照，配置备份保留最近 3 份。回滚不完整时按提示保留快照并核对恢复路径。v1 节点请先备份，再按旧版流程卸载后安装 v2。
- 双节点状态下，`6 → 3 → 1` 或 `sudo hy2 --remove-hy2` 只卸载 Hy2，`6 → 3 → 2` 或 `sudo hy2 --remove-anytls` 只卸载 AnyTLS，输入 `REMOVE` 确认。保留另一个节点及其需要的证书、用户和管理命令。
- `6 → 3 → 9` 或 `sudo hy2 --uninstall` 卸载全部，输入 `UNINSTALL` 确认。保留预装内核、共享 ACME 资源、其他订单和 `/var/lib/hysteria` 下的文件。卸载中断后重新执行卸载，完成前会阻止覆盖安装记录。

开发和验收步骤见 [TESTING.md](TESTING.md)。
