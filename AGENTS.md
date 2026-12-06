# AGENTS.md — ops-agent（服务器巡检 / 告警 agent）

先读根 `../AGENTS.md` 全局硬规则；本文件是项目深上下文。

## 基本信息
| 项 | 值 |
|---|---|
| 类型 | Bash + cron + msmtp（零外部依赖，可选 ClamAV/rkhunter/fail2ban/acme/qshell/opencode） |
| 本地路径 | `D:\Yeahlo\project\yeahlo\ops-agent` |
| git | 本地有**两个远端**：`origin`=github `YeahloYip/ops-agent`、`gitee`=gitee `Yeahlo/ops-agent`；**生产只跟 gitee**（见下方"部署链路"） |
| 生产部署 | `root@103.51.145.37:/home/wwwroot/backup/ops-agent`（`config.env` 私有，勿动/勿回显） |

## 部署链路（2026-11-21 已统一，务必按此操作）
- 本地 `origin` → GitHub `YeahloYip/ops-agent`
- 本地 `gitee`  → Gitee `Yeahlo/ops-agent`
- 生产 `origin` → Gitee `Yeahlo/ops-agent`

**发布必须推两个远端**，否则生产拉不到：
```bash
git push origin main && git push gitee main   # 缺一不可
ssh aoyo 'cd /home/wwwroot/backup/ops-agent && git pull && bash agent.sh --dry-run'
```

- 只推 `origin`（GitHub）是**最易犯的错**：生产跟的是 Gitee，`git pull` 会显示已最新但拿不到新代码。
- 生产若出现 `git status` dirty，说明有人直接改过文件（绕过 git）。**先 `git stash` 再 `pull`，
  确认 `git diff stash@{0}` 无差异后 `git stash drop`**，不要直接 checkout/clean。
- 排查：本地 `git remote -v`、`git ls-remote --heads origin`、`git ls-remote --heads gitee`；
  生产 `git log --oneline -1`、`git status -sb`。

## 结构
- `agent.sh`：入口（采集→分级→AI 判定→只在"必须处理"时发邮件）。
- `modules/01..13`：软件更新/EOL、病毒、漏洞、磁盘、访问日志、错误日志、备份、证书、服务、资源、安全、HTTP 探活等。
- `lib/`：`common.sh` `alert.sh` `judge.sh` `notify.sh`。
- `scripts/`：`backup.sh` `clamav-scan.sh` `heartbeat-test.sh` `log-rotate.sh` `mysql-guard.sh` `rkhunter-scan.sh` `update-databases.sh` `site-isolation.sh`（手动运维工具）。
- 配置：`config.env`（私有，**唯一配置文件**，含备份清单与对象存储）——**被 .gitignore 忽略，禁止提交/回显密钥**。

## 命令 / 验证
- 干跑：`bash agent.sh --dry-run`（改完模块必先跑）。
- 真实巡检：`bash agent.sh`（只读检查 + 按配置备份；会写 `logs/`、`BACKUP_DIR`）。
- 语法检查：`bash -n modules/*.sh lib/*.sh agent.sh`；有 shellcheck 就 `shellcheck`。

## 规则（重点）
- 改 `modules/`、`lib/`、`scripts/`、`agent.sh`：本地 `bash -n` + `--dry-run` → push → 用户确认 → 服务器 `git pull` → `--dry-run` 复验。
- **绝不**在对话里输出 `config.env` 的 SMTP、密钥、HEARTBEAT_URL 等。
- 这是"管理 agent"，它对生产只做**只读巡检**与**备份落盘**（既定 cron 行为）；**AI 不得借它去执行写库/改文件/重启**。
- 生产 `config.env` 属用户私有配置，需修改时由用户执行，AI 只给建议。
- `scripts/site-isolation.sh` 是**手动运维工具**（会改生产：建用户/改属主权限/写 php-fpm 池/改 nginx 接线/重载服务），**不属于只读巡检**，不得由 `agent.sh`/cron 调用；必须人工 `--apply` 执行，默认 dry-run。详见 `docs/site-isolation.md`。
