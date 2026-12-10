# ops-agent

轻量级 Linux 服务器巡检与告警系统（Bash + cron）。

> 每日采集 → 分级 → AI 判定 → **只在"必须人工处理"时发邮件**；日常报告只落盘，不打扰。

## 特性

- **13 个检查模块**：软件更新/EOL、ClamAV、rkhunter、磁盘与 inode、访问日志、错误日志、备份有效性、证书与续签、DNS 解析、资源（负载/内存/swap）、服务存活与探活、安全事件、HTTP 探活
- **只在需要时告警**：CRIT 直接发信；WARN 交给 AI 判定是否"24 小时内必须处理"，其余只落盘
- **告警去重**：CRIT 24h / WARN 3 天 / 静态问题 7 天，避免同一问题天天轰炸
- **AI 判定可切换**：从 opencode 的免费模型中动态挑选，失败自动切换下一个，模型下线无需改代码
- **两次巡检**：09:00 完整巡检；21:00 仅 CRIT（缩短磁盘满/服务挂/证书失效等关键问题的发现延迟）
- **零外部依赖**（除可选组件）：纯 Bash + cron + msmtp；对象存储、AI 判定、心跳均可关闭
- **外部心跳**：可接 healthchecks.io，cron 挂了/机器挂了会反向告警
- **可选运维工具 · 站点隔离**：`scripts/site-isolation.sh` 手动把多站从共用 `www` 迁到「每站独立用户 + 独立 php-fpm 池」，并可切独立 nginx worker（见 [docs/site-isolation.md](docs/site-isolation.md)）

## 快速开始

### 方式一：引导脚本（推荐）

一条命令完成环境自检、配置生成、依赖安装、cron 配置和干跑验证：

```bash
git clone <本仓库> /opt/ops-agent && cd /opt/ops-agent
chmod +x agent.sh modules/*.sh scripts/*.sh

# 先看计划，不做任何修改
bash scripts/bootstrap.sh --dry-run

# 正式执行（交互式，逐项确认）
bash scripts/bootstrap.sh

# 或全自动（采用默认值，适合脚本化部署）
bash scripts/bootstrap.sh --yes
```

引导脚本会自动完成：

| 步骤 | 内容 |
|---|---|
| 1/5 环境自检 | 检查 bash 版本、curl/jq/msmtp、`/root/.my.cnf`、crontab |
| 2/5 配置文件 | 若无 `config.env` 则从示例生成并 `chmod 600`；检查备份清单是否完整 |
| 3/5 可选依赖 | 按需安装 jq / msmtp / rkhunter / ClamAV（逐个确认） |
| 4/5 定时任务 | 写入 cron 区块（巡检 + 备份 + 日志轮转 + 扫描），**幂等**，重复执行不会重复添加 |
| 5/5 干跑验证 | 执行 `agent.sh --dry-run` 确认无报错 |

特点：
- **幂等**：cron 用 `# >>> ops-agent managed block` 标记包裹，重跑只替换本区块，不影响其他条目
- **可回退**：改 crontab 前自动备份到 `logs/crontab.bak-<时间戳>`
- **不猜值**：无法自动确定的配置项（SMTP、站点域名等）会提示你手动填写

常用参数：

```bash
bash scripts/bootstrap.sh --dry-run    # 只打印计划，不改任何东西
bash scripts/bootstrap.sh --deps-only  # 只装依赖，不碰 cron
bash scripts/bootstrap.sh --yes        # 非交互，全部采用默认
bash scripts/bootstrap.sh --help       # 查看完整说明
```

> 引导脚本只做「装依赖 + 写配置 + 写 cron」，**不会**修改 nginx/MySQL 等业务配置。

### 方式二：手动配置

```bash
# 1. 放到服务器
git clone <本仓库> /opt/ops-agent && cd /opt/ops-agent
chmod +x agent.sh modules/*.sh scripts/*.sh

# 2. 本地配置（私有，勿提交）
cp config.env.example config.env
chmod 600 config.env
$EDITOR config.env        # 填 SMTP、站点、路径、阈值、备份清单

# 3. 依赖
#   必需：bash 4+、cron、curl、jq、msmtp（/etc/msmtprc 配好账户）、/root/.my.cnf（MySQL 备份与探活）
#   可选：
#     - clamscan/freshclam、rkhunter、fail2ban：安全扫描
#     - acme.sh：证书续签检查
#     - qshell：七牛 Kodo 对象存储备份
#       安装与授权：https://developer.qiniu.com/kodo/1302/qshell
#       详见 config.env.example 的「对象存储」章节；不启用则保持 QINIU_ENABLED=false
#     - opencode：AI 判定（https://opencode.ai）
#     - healthchecks.io：外部心跳（见下文）
#     - 站点隔离（手动运维工具，非依赖）：scripts/site-isolation.sh（见 docs/site-isolation.md）

# 4. 先干跑，确认输出无误
bash agent.sh --dry-run

# 5. 配 cron（示例见 cron.example）
crontab -e

# 6. 可选：外部心跳（cron 掉线会反向告警），见 docs/heartbeat.md
#    把 healthchecks.io 的 ping URL 填到 config.env 的 HEARTBEAT_URL，然后验证：
bash scripts/heartbeat-test.sh
```

## 判定流程

```
13 个检查模块 → findings（CRIT / WARN / INFO / OK）
      │
      ├─ CRIT  → 直接发邮件（P0，规则决定，不经 AI）
      ├─ WARN  → AI 判定（opencode 免费模型）
      │           ├─ notify=true  → 发邮件（P1）
      │           └─ notify=false → 不发信，只记报告
      └─ INFO/OK → 只记报告
      │
      └─ 去重：CRIT 24h / 普通 WARN 3 天 / 静态问题（sshd、EOL、端口）7 天
```

- **AI 只能升级不能降级**：CRIT 永远发信；AI 仅用于过滤 WARN 噪音。
- **AI 不可用时回退**：`JUDGE_FALLBACK_NOTIFY=true` 则 WARN 也发；或 `JUDGE_FALLBACK_WARN_MIN` 达到数量阈值才发（默认保守：只发 CRIT）。
- **模型动态切换**：每天从 `opencode models` 里筛名字含 `free` 的模型，按偏好排序逐个尝试；成功的模型记入 `logs/.state/kv.tsv` 下次优先使用。

## 目录结构

```
ops-agent/
├── agent.sh                  # 入口：采集→报告→判定→发信
├── config.env.example        # 配置模板（复制为 config.env）

├── lib/
│   ├── common.sh             # finding 输出、状态读写
│   ├── notify.sh             # HTML 邮件（msmtp）
│   ├── alert.sh              # 分级、去重窗口、发送判定
│   └── judge.sh              # AI 判定（免费模型，自动切换）
├── modules/                  # 14 个检查模块
├── scripts/                  # 备份 / 病毒扫描 / rootkit / 基线更新 / 日志轮转 / 引导安装 / 站点隔离(site-isolation.sh)
│   └── bootstrap.sh          # 一键引导安装（环境自检 + 依赖 + cron）
├── docs/                     # architecture.md / heartbeat.md / mysql-access.md / site-isolation.md / hardening.md
├── cron.example              # crontab 示例（已错峰）
├── logs/                     # 运行数据（不入库）
├── LICENSE
└── SECURITY.md
```

## 检查模块

| 模块 | 内容 | 告警条件 |
|---|---|---|
| 01-software-update | 安全更新、EOL、apt 索引 | 有安全更新→CRIT；EOL→WARN |
| 02-virus-scan | ClamAV 结果；**检测到 freshclam 进程时改为监控该进程**（存活/最近更新/库年龄） | 感染→CRIT；未扫描、freshclam 报错或 3 小时未更新→WARN |
| 03-vulnerability | rkhunter、SSH 配置、端口暴露 | rootkit→CRIT；弱配置/数据库端口公网→WARN |
| 04-disk-space | 磁盘、inode、日增长 | ≥90%→CRIT；≥85% 或日增 5%→WARN |
| 05-access-log | 当日请求/403/5xx 统计 | 5xx 超阈值→WARN |
| 06-error-log | error_log（剔除 WAF 噪音） | 后端连接失败/真实错误多→WARN |
| 07-backup | 备份新鲜度、gzip 完整性、体积、云端回读 | 缺失/损坏/未更新→CRIT |
| 08-cert-renewal | 证书到期、acme 续签计划、线上与磁盘一致性 | 过期/≤7 天/未 reload→CRIT |
| 09-active-sites | 域名解析 | 解析异常→WARN |
| 10-system-resources | 负载、内存、swap、TOP 进程 | 负载/内存超限→CRIT 或 WARN |
| 11-service-health | 服务存活、nginx -t、MySQL、PHP socket | 服务挂→CRIT |
| 12-security-events | SSH 爆破、fail2ban 封禁、WAF 拦截量 | 爆破/封禁超阈值→WARN |
| 13-http-probe | 各站点 HTTPS 探活 | 5xx/连不上→CRIT；慢→WARN |

## 使用方式

```bash
bash agent.sh                # 正常巡检（仅在需要处理时发信）
bash agent.sh --dry-run      # 只跑检查并输出结论，不发信（改完先跑这个）
bash agent.sh --report-only  # 生成报告，不做判定
bash agent.sh --crit-only    # 只发 P0（不跑 AI、不发 WARN），报告存 logs/YYYY-MM-DD-report-crit.log
bash agent.sh --force        # 强制发一封（验证邮件链路）

bash scripts/backup.sh daily|weekly|monthly|file|all
bash scripts/clamav-scan.sh
bash scripts/rkhunter-scan.sh
bash scripts/update-databases.sh [--propupd]
bash scripts/log-rotate.sh
bash scripts/heartbeat-test.sh [--fail]   # 手动测试心跳（见 docs/heartbeat.md）
bash scripts/mysql-guard.sh status|apply|open|close|list|expire   # 3306 访问控制（见 docs/mysql-access.md）
bash scripts/site-isolation.sh --site <域名> [--apply] [--with-nginx-user]   # 站点独立用户/池隔离（见 docs/site-isolation.md）
```

## 定时任务

见 `cron.example`。要点：

- 09:00 完整巡检、21:00 仅 CRIT 巡检
- 备份任务错峰（daily 00:05 / weekly 周一 00:15 / monthly 1 日 00:25 / file 1 日 00:35），避免数据库备份与文件打包抢 IO
- `update-databases.sh` 默认每 7 天才刷新一次 rkhunter 属性基线（`PROPUPDATE_INTERVAL_DAYS`），避免把每天的文件变更写成"可信基线"

## 邮件

- 主题：`[需处理][P0] <主机名> - <一句话结论>`（RFC 2047 编码，中文不乱码）
- 正文：问题表格（级别/问题/证据/建议动作）＋ AI 建议处理顺序 ＋ 已抑制项说明 ＋ 报告路径
- 只有 P0（规则）与 AI 判定需要处理的 P1（WARN）才会发送
- 发送记录：`logs/.state/mail.log`

## 外部心跳（cron 掉线检测）

所有检查都在同一台机器上，若 cron/系统整体异常导致 agent 根本没跑，本地无法自证。
因此支持外部 dead-man 心跳：每次巡检结束向 healthchecks.io 报活，超时未报则由对方反向告警。

**启用步骤**（详细图文说明见 [docs/heartbeat.md](docs/heartbeat.md)）：

1. 注册 <https://healthchecks.io/>（免费），**Create Check**：
   - Period = **12 hours**（对应 09:00 / 21:00 两次巡检）、Grace = **2 hours**
   - Channels 勾选 **Email**（否则掉线不会通知你）
2. 复制 Check 页面的 ping URL（形如 `https://hc-ping.com/<uuid>`）
3. 填入 `config.env`（私有文件，勿提交）：

   ```bash
   HEARTBEAT_ENABLED=true
   HEARTBEAT_URL="https://hc-ping.com/<uuid>"
   ```

4. 手动验证一次：`bash scripts/heartbeat-test.sh`，回面板确认 **Last Ping / Up**
5. 运行时的行为：

   | 场景 | 动作 | 面板 |
   |---|---|---|
   | 巡检正常（无 CRIT） | `GET <url>` | Up |
   | 巡检发现 CRIT | `GET <url>/fail` | Down（同时项目自己也会发邮件） |
   | 超 Period+Grace 无 ping | — | 反向告警：cron 挂了 / 机器挂了 / 脚本崩溃 |

- `--dry-run` / `--report-only` 不 ping，避免调试时掩盖真实故障；ping 结果记录在 `logs/.state/heartbeat.log`
- 未配置 `HEARTBEAT_URL` 或 `HEARTBEAT_ENABLED=false` 时自动跳过，不影响巡检
- 免费计划 20 个 Check 足够本项目使用；换用其他支持「GET 即存活」的服务也可，只需改 `HEARTBEAT_URL`

## 排查

```bash
tail -50 logs/$(date +%F)-report.log      # 今日完整报告（含结论/抑制原因）
cat logs/.state/judge-$(date +%F).log     # AI 审计：候选模型、耗时、原始 JSON
cat logs/.state/kv.tsv                    # 当前使用的模型、磁盘基线、rkhunter 基线时间
cat logs/.state/alerted.tsv               # 去重表（key / 上次发送 epoch / 级别）
```

## 安全

- 服务器加固基线（SSH / fail2ban / Nginx / 权限 / MariaDB / swap / auditd / 站点隔离 / 残余事项）见 [docs/hardening.md](docs/hardening.md)
- 真实凭据只存在于本地的 `config.env` / `/root/.my.cnf`，均不入库（见 `SECURITY.md`）
- 数据库口令不放在命令行（`ps` 可见），统一走 `/root/.my.cnf`
- **MySQL 3306 公网关闭**：`scripts/mysql-guard.sh` 用 iptables 守卫链控制，
  默认只允许本机回环，按需 `open <IP> <分钟>` 临时放行并自动过期
- **推荐日常走 SSH 隧道**（不开任何端口、不配白名单、流量加密），详见
  [docs/mysql-access.md](docs/mysql-access.md)：

  ```bash
  # 本地执行：本地 13306 → 服务器 127.0.0.1:3306
  ssh -N -L 13306:127.0.0.1:3306 user@203.0.113.10
  # 另开终端，像连本地库一样连
  mysql -h 127.0.0.1 -P 13306 -u dbuser -p
  ```
- **SSH 加固（推荐）**：`PasswordAuthentication no` + `PermitRootLogin prohibit-password`
  —— 只允许密钥登录，root 不提供密码方式；VNC/控制台登录不经过 sshd，不受影响
- 邮件只发不收，建议 SMTP 使用无其他用途的账号与授权码

## 许可

MIT，详见 `LICENSE`。
