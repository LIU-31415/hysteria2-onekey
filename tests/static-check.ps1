$ErrorActionPreference = 'Stop'

$projectRoot = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $projectRoot 'hysteria.sh'
$content = [IO.File]::ReadAllText($scriptPath)
$bytes = [IO.File]::ReadAllBytes($scriptPath)

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

Assert-True ($content.StartsWith("#!/usr/bin/env bash`n")) 'hysteria.sh 缺少 Bash shebang 或不是 LF 换行。'
Assert-True (-not ($bytes -contains 13)) 'hysteria.sh 包含 CRLF。'

$functionNames = [regex]::Matches($content, '(?m)^([A-Za-z_][A-Za-z0-9_]*)\(\)') |
    ForEach-Object { $_.Groups[1].Value }
$duplicates = $functionNames | Group-Object | Where-Object Count -gt 1
Assert-True ($null -eq $duplicates) "存在重复函数：$($duplicates.Name -join ', ')"

$required = @(
    'https://get.hy2.sh/',
    '--certificate-profile shortlived',
    '--keylength ec-256',
    '--days -3',
    'pinSHA256',
    'ipv4Exclude',
    'ipv6Exclude',
    'CapabilityBoundingSet=CAP_NET_BIND_SERVICE',
    'listen: :${SERVER_PORT}',
    "od -An -v -tx1",
    'rollback_transaction',
    'ensure_cron_available',
    'ensure_acme_cron_job',
    'acme_has_certificate',
    'HY2_TEST_MODE',
    'MIN_SAFE_CORE_VERSION="2.9.2"',
    'MIN_ACME_VERSION="3.1.4"',
    'HY2_TEST_ROOT',
    'transaction_snapshot_is_valid',
    'check_service_health',
    'check_listener',
    'read_record',
    'uninstall_pending',
    'acme_cert_owned',
    'hysteria_core_owned',
    'ensure_install_scope_safe',
    'managed_paths_are_safe',
    'remove_managed_data_files',
    '--install) quick_install 0',
    '--dual|--dual-ip|--anytls|--anytls-domain) dual_install "$@"',
    '--cert-watch) shift; watch_command "$@"',
    'certificate_cycle check',
    'hy2-cert-watch.timer',
    'shared_ip_source',
    'live_certificate',
    'retry_owned_order',
    'confirm_hot_certificate',
    'update_owned_hook',
    '--reloadcmd "$ACME_HOT_HOOK"',
    'systemctl --no-block start hy2-cert-watch.service',
    'checked_config && update_owned_hook legacy',
    'prepare_any_only',
    '--anytls-domain) standalone=1; shift',
    '--remove-hy2) remove_hy2',
    'save_installer_state anytls',
    'menu_node Hy2 UDP',
    'menu_node AnyTLS TCP',
    '-verify_return_error',
    '--dual) shift ;;',
    '--dual-ip) share_ip=1; shift',
    '--links) show_links',
    '--check-gecko) shift; gecko_compat "$@"',
    '--obfs) shift; change_obfs "$@"',
    '--anytls-padding) shift; change_padding "$@"',
    'obfs_type=%s',
    'check_obfs_section',
    '"padding_scheme"',
    'padding_json',
    '--refresh-certs) refresh_imports',
    '--remove-anytls) any_remove',
    'anytls://',
    'any_port_check',
    'any_check_cert',
    'any_guard',
    'stage_finish',
    '--core) shift; core_command "$@"',
    'core_release',
    'core_verify_running',
    'core_backup_read',
    'core_backup_remove',
    'core_menu',
    '--network) shift; network_command "$@"',
    'udp_snapshot',
    'udp_restore',
    'quic_status',
    'privacy_active',
    'network_permissions',
    'uninstall_menu',
    '--reinstall) quick_install 1',
    '脚本不会修改防火墙',
    '有效安装状态，拒绝删除可能由其他方式创建的 Hysteria',
    '请输入 UNINSTALL 确认'
)
foreach ($text in $required) {
    Assert-True ($content.Contains($text)) "缺少关键实现：$text"
}

$forbidden = @(
    'systemctl status "$unit" --no-pager -l',
    'journalctl -u "$unit" -n',
    'chmod o+r',
    'iptables-persistent',
    'iptables',
    'ip6tables',
    'firewall-cmd',
    'ufw ',
    'nftables',
    '--firewall-apply',
    'CAP_NET_ADMIN',
    'CAP_NET_RAW',
    'PORT_MODE',
    'PORT_START',
    'PORT_END',
    '20000-30000',
    'SCRIPT_URL',
    'sniff:',
    'masquerade:',
    'mport=',
    "sed '/--cron/d' /etc/crontab",
    'curl -fsSL https://get.hy2.sh/ | bash'
    '--set-default-ca'
)
foreach ($text in $forbidden) {
    Assert-True (-not $content.Contains($text)) "发现不安全或过时实现：$text"
}

Write-Output 'Static checks passed.'
