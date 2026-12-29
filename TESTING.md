# 测试与验收

## 本地和 CI

在仓库根目录执行。静态检查需要 PowerShell 7 和 ShellCheck。自动化测试使用临时目录和模拟命令，不需要管理生产服务。

```bash
for file in hysteria.sh tests/*.sh; do
    bash -n "$file" || exit 1
done
pwsh -NoProfile -File tests/static-check.ps1
shellcheck --severity=warning hysteria.sh tests/*.sh
bash tests/test.sh
bash tests/anytls.sh
bash tests/certificates.sh
git diff --check
```

| 测试 | 主要覆盖范围 |
|---|---|
| `tests/test.sh` | 菜单分流、升级、IPv6、重复配置、端口归属、证书与客户端文件、并发锁、回滚、卸载重试及目录保护 |
| `tests/anytls.sh` | 单装 AnyTLS、双节点安装、链接、填充、证书同步、手动停服、开机自启和失败恢复 |
| `tests/certificates.sh` | 定时器、续期条件、订单归属、旧指令迁移、握手、重启判断及移除 Hy2 后的证书同步 |

Windows 可用 Git Bash 运行 Bash 测试。测试用 `tests/fixture.sh` 省略文件属主切换，属主和用户组由真实服务验收。若缺少 `flock`，需在 Linux 补测并发锁。`HY2_TEST_MODE=1` 仅接受 `/tmp/hy2-tests.*` 下的测试根目录，所有托管路径都须留在该目录中。

## Linux 服务验收

用可恢复快照的独立测试机，准备真实 systemd、Hysteria 和 sing-box。故障注入、重装、内核更新和卸载只在测试机执行。用 `bash hysteria.sh --version` 确认待测版本。凭据、私钥和完整链接只保存在测试机私有目录。

### 独立安装与面板

1. 空机器运行 `sudo bash hysteria.sh`，只显示 Hy2、AnyTLS、同时安装和退出。输入空行、无效编号或结束输入，不得启动安装。选 `2 → 1` 默认 TCP 8443，验证只有一条 AnyTLS 链接、一个节点服务，未安装 Hysteria 内核，没有 Hy2 配置或密码。
2. 分别测试脚本申请 IP 证书和导入已有域名证书。单装 AnyTLS 后检查诊断、握手、续期和脚本更新。模拟签发失败或 sing-box 启动失败，确认回滚后能重试。
3. 执行 `sudo hy2 --install` 安装 Hy2，验证相同 IP 不重复签发、AnyTLS 主进程号和原链接不变。分别验证菜单 `1 → 1` 和 `2 → 1` 只操作选中服务。主页和返回键不展示凭据。
4. 双节点时只卸载 Hy2，核对 AnyTLS 的进程号、配置、链接和定时器。部署新证书并验证 AnyTLS 实际加载。再装 Hy2 后只卸载 AnyTLS，确认 Hy2 进程号和文件校验值不变。
5. 单装 AnyTLS 后手动停止服务并禁用开机自启。重复安装、修改端口，确认服务仍停止且自启仍关闭。手动启动后再改端口，验证服务能在新端口握手，自启仍关闭。
6. 在 `/var/lib/hysteria` 和 `/root/hy` 分别放置测试文件。确认安装另一节点时不改无关文件权限，卸载时保留文件。仅剩 AnyTLS 时，检查导入证书应跳过已移除的 Hy2 服务。

### 旧节点升级和新装

1. 以 v2.0.13 的 Hy2 为起点，使用自定义 UDP 端口和 Salamander。用 `systemctl show -p MainPID --value hysteria-server` 记录进程号。用 `sha256sum` 记录服务单元、配置、安装状态、证书、私钥和客户端文件的校验值。
2. 通过 `--update-script` 更新到已发布版本。验证本地候选版本时改用 `sudo bash hysteria.sh --install`。重复执行 `--install`，确认原文件和进程号都不变。保留安装记录，暂时移走配置，应拒绝安装且不产生新密码。恢复原配置。
3. 执行 `sudo hy2 --cert-check` 和 `sudo hy2 --dual-ip`。原 Hy2 进程号和文件保持不变。核对 `sudo hy2 --links` 第一行与原链接一致，第二行使用同一 IP、独立密码和 TCP 8443。核对 AnyTLS 的配置和密钥权限为 640，状态和链接为 600。重复安装不应重启任一服务。
4. 另从已装双节点的旧版验证 `--cert-watch enable`。对比原订单，符合条件时只有 `Le_ReloadCmd` 变化。自定义指令、外部订单、其他部署目标和重复字段不得被覆盖。执行 `--cert-watch restore-hook` 再启用，检查两次迁移结果。
5. 用不同快照分别测试全新 `--dual-ip 9443`、`--dual` 和 `--install`。可信 IP 模式签发失败应停止。单装 Hy2 时首次签发失败可回退到带指纹的自签名证书。测试 IP 和域名模式相互切换，保留原 Hy2 和 AnyTLS 密码。
6. 分别模拟端口已占用、监听进程归属不明、IP 不匹配、自签名 IP 复用、证书与私钥不匹配。确认操作失败且原节点不变。核对同号 TCP 与 UDP 监听互不干扰。

### 客户端与独立重启

1. 开启证书验证，分别从两条链接建立客户端连接，访问同一测试页并比对正文。使用错误的 AnyTLS 密码应失败。核对官方 Hy2 的 SOCKS5 配置、TUN 排除地址和实际客户端导入结果。
2. `--check-gecko sing-box 1.14.11` 不应改变文件。`--obfs gecko sing-box 1.13.9` 应失败。用受支持的版本切换，检查服务端、两份 YAML 和链接的混淆参数，AnyTLS 进程号不变。再用 `--obfs salamander` 恢复原链接。
3. `--anytls-padding random` 重复执行应复用已有方案，`rotate` 应改变方案，`default` 应移除自定义填充。全过程 Hy2 进程号和两条链接保持不变。停止目标服务后修改，确认仍然停止。
4. 分别使 Gecko、填充切换和内核更新在启动阶段失败，核对原文件、服务运行状态与连接能否恢复。配置备份最多保留 3 份。模拟恢复失败时应保留快照并提示路径。

### 证书热更新和续期

1. 用仅测试机信任的 CA 签发三张含相同 IP SAN 的证书，每次更换密钥并延长有效期。两个节点各建立一条不自动重连的长连接，持续收发并校验序号。用真实 acme.sh 的 `--install-cert` 依次部署后两张。
2. 每次等待 `hy2-cert-watch.service` 同时满足 `ActiveState=inactive` 和 `Result=success`。核对证书和密钥副本、原连接、两项进程号和链接。执行 `--cert-check` 用新连接确认实际生效。另测停止 AnyTLS 后同步，服务应保持停止。
3. 让一项服务持续出示旧证书。只读检查应报告差异，维护时连续两次确认才重启该服务。超时、认证失败、检查期间文件变化或服务停止时均不应重启。同步失败应恢复对应副本。
4. 仅对模拟订单设置计划逾期 6 小时、证书剩余不足 24 小时。检查模式只告警，维护模式只补续指定订单一次。失败后立即再执行应受冷却限制。外部订单、缺少订单、路径不符均不能触发补续。
5. 验证已有 HTTP-01 webroot 订单能沿用网站目录和 TCP 80，诊断后无临时验证文件。模拟切换证书失败并同时更新其他订单，回滚须保留其他订单的新状态。
6. 验证定时器启停、手动维护及菜单锁冲突。关闭维护后确认原 acme.sh 续期任务仍在。公网验收另需实际签发、正常续期后复查到期时间与本机握手，并从外网连接两个节点。

### 卸载和重试

- `sudo hy2 --remove-anytls` 输入 `REMOVE`，验证只移除 AnyTLS，Hy2 保持可用。
- 恢复双节点快照。`sudo hy2 --uninstall` 输入 `UNINSTALL`，确认受管服务、定时器、管理命令和客户端文件已清理。预装内核、共享账号、其他证书和验证目录应保留。
- 分别模拟定时任务移除失败、缺少 acme.sh 和订单已停用后清理中断。失败时必须保留卸载进度并阻止覆盖安装。排除故障后再执行卸载应成功，不能影响其他订单。
