# 服务器安全加固基线（LNMP）

> 适用于 Debian 13 + 自编译 nginx(`/usr/local/nginx`) + `php8.4-fpm` + MariaDB 的单机多站环境。
> 本文是**已实施的加固基线 + 残余事项**的长期参考（非一次性报告）。
> 站点隔离（独立用户/独立 FPM 池/独立 nginx 用户）的实现与操作见 [site-isolation.md](site-isolation.md)。

## 0. 原则

- 最小权限、职责分离：Web 服务器、各站点 PHP、数据库、运维各用独立安全主体。
- 纵深防御：WAF + fail2ban + 文件权限 + 只读巡检，多层而非单点。
- 变更留痕：改前备份 + 权限快照，可回滚。
- **巡检 agent（`agent.sh`）只读**：不做写库/改文件/重启；加固类写操作由人工按本文/对应脚本执行。

---

## 1. SSH（`/etc/ssh/sshd_config`）

全局（`Match User root` 之前）：

```text
PermitRootLogin prohibit-password
PasswordAuthentication no
X11Forwarding no
MaxAuthTries 3
LoginGraceTime 30
ClientAliveInterval 300
```

- root 仅密钥；`/root/.ssh` 700、`authorized_keys` 600。
- 变更后：`sshd -t && systemctl reload ssh`；**务必保留会话并新开窗口验证密钥登录**。
- 算法：Debian 13 的 OpenSSH 默认即安全集（无 DES/MD5）。

## 2. fail2ban（`/etc/fail2ban/jail.d/`）

- `[sshd]`：`maxretry=5`、`findtime=10m`、`bantime=1d`（默认 10m 太短，会被反复解封）。
- `[recidive]`：`maxretry=3`、`findtime=1d`、`bantime=1w`（多次被封的惯犯长期封禁）。
- `[nginx-antibot]`：除原有 `400|403|404` 规则外，**新增 catch-all 444 规则**（WAF `return 444` 仅由 `$waf_block` 触发，444 必为恶意探测）。
- `ignoreip`：`127.0.0.1/8 ::1 <服务器本机IP>`（避免本机监控/自检被误封）。
- 验证：`fail2ban-client status sshd|nginx-antibot|recidive`、`fail2ban-client get sshd bantime`。

## 3. Nginx

- `server_tokens off`；TLS 仅 1.2/1.3；安全响应头 `X-Content-Type-Options/X-Frame-Options/Referrer-Policy`。
- **限速只作用于 PHP**：`limit_req_zone` 保留，但 `limit_req` 只放在各站 **PHP location** 内；静态资源不再被限速（避免正常用户加载多图触发 429）。`limit_conn` 可保留 server 级。
- **上传/公开存储目录禁止执行 PHP**：`location ~* ^/(uploads|storage)/.*\.php$ { deny all; }`，且必须位于通用 PHP location 之前。
- WAF：`include waf/antibot.conf` + `if ($waf_block) { return 444; }`（拦 `.env`/`.git`/wp-* 等扫描）。
- 静态站（如 Astro）对 `.php` 直接 `return 404`。
- `nginx -t` 通过后才能 `reload`。

## 4. 文件与目录权限

- 站点 `.env`：`640 root:<站点组>`（仅本站 PHP 用户可读）。
- `.env.testing/.dusk/.backup-*` 等：`600`（且最好不入库；含真实密钥的需轮换）。
- 站点配置 `config/main-local.php` 等：`640`（不要 755）。
- Web 根禁止世界可写（避免 777）。
- **代码只读**：代码树 `root:<站点组>`（PHP 只读，不能篡改代码）；仅运行目录可写（见 site-isolation）。

## 5. MariaDB

- `bind-address = 127.0.0.1`（只本机）：`/etc/mysql/mariadb.conf.d/50-server.cnf`。
- `local_infile = 0`（防 SQLi 读文件）：配置持久化 + `SET GLOBAL local_infile=0`。
- root 使用 `unix_socket`；业务账号最小权限（无 SUPER/FILE/GRANT 之外的多余权限）。
- 需要远程连库时用 SSH 隧道，不开 3306 公网（见 [mysql-access.md](mysql-access.md)）。

## 6. 系统

- **swap**：2G（`/swapfile` + `/etc/fstab`），`vm.swappiness=10`（3.9G 内存跑 MariaDB+PHP，防 OOM）。
- **unattended-upgrades**：仅 Debian **Security** 源，`Automatic-Reboot=false`（只自动装安全更新，不自动重启）。
- **auditd**：最小规则，监控身份/权限/SSH 关键文件：
  ```text
  -w /etc/passwd  -p wa -k identity
  -w /etc/shadow  -p wa -k identity
  -w /etc/group   -p wa -k identity
  -w /etc/sudoers -p wa -k sudoers
  -w /etc/sudoers.d -p wa -k sudoers
  -w /etc/ssh/sshd_config -p wa -k sshd
  -w /root/.ssh   -p wa -k rootkeys
  ```
  不建议一开始全量 `execve`（日志爆炸）。
- 文件系统防护：`fs.protected_hardlinks/symlinks=1`；`kernel.unprivileged_bpf_disabled=2`。
- AppArmor 已启用（nginx/php 未强制约束，属后续可选）。

## 7. 站点隔离（独立账户）

每站独立 Unix 用户 + 独立 php-fpm 池 + 独立 socket；nginx worker 独立用户。
完整原理、权限矩阵、操作与回滚见 [site-isolation.md](site-isolation.md)。
工具：`scripts/site-isolation.sh`（手动运维，默认 dry-run）。

## 8. 备份与监控（要点）

- 数据库：`DAILY_DBS`（如核心库）+ `WEEKLY_DBS`（其余），云端对象存储；本地保留按 `LOCAL_RETAIN_DAYS`。
- 文件：整站 tar 备份（注意异地/加密）。
- 巡检：`agent.sh` 09:00 完整 + 21:00 仅 CRIT；报告落 `logs/`。
- 外部心跳：`HEARTBEAT_URL`（healthchecks 类）解决“整机/cron 挂了无人知”。配置步骤见 [heartbeat.md](heartbeat.md)。
- 备份“有文件”≠“可恢复”，需定期做真实恢复演练（恢复到临时库/目录验证）。

## 9. 残余事项 / TODO（按优先级）

1. **云端与异地**：开启备份云端自动校验（如 `QINIU_VERIFY=true`）；文件备份至少每周异地/加密一份；做一次真实恢复演练。
2. **外部心跳**：配置 `HEARTBEAT_URL`，避免全站静默失效无人知（步骤见 [heartbeat.md](heartbeat.md)）。
3. **HSTS**：为尚未配置的站点补 `Strict-Transport-Security`（先确认全子域 HTTPS，暂不盲目 `includeSubDomains`）。
4. **CSP**：先用 `Content-Security-Policy-Report-Only` 观察，勿直接上严格策略（Livewire 站尤其）。
5. **内核参数**：按需评估关闭 ICMP redirect、调整 `rp_filter`、`kptr_restrict`、`ptrace_scope`（需验证兼容性，勿照抄）。
6. **密钥**：若历史 `.env` 曾含真实凭据并被 git 跟踪，需 `git rm` + 轮换 + 清理历史。
7. **纵深**：auditd 可扩展到 nginx/php/fail2ban 配置 watch；PHP `session.use_strict_mode=1` 需先测兼容性。
8. **遗留组件**：EOL 组件（如 v2ray 4.x）确认不用则停用、需要则升级。
9. **清理**：`www` 用户在所有站点迁移后已无进程使用，可后续确认后 `userdel`；`rc.local` 里重建 host key 的非标准逻辑可下线。

## 10. 复核口子

- 只读巡检：`bash agent.sh --dry-run`
- 手工复核要点：`sshd -T`、`fail2ban-client status`、`nginx -t`、`mysql -N -e "SHOW VARIABLES LIKE 'local_infile'"`、`swapon --show`、`systemctl --failed`、各站 `curl -sk -H 'Host: <域名>' https://127.0.0.1/`。
