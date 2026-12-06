# 站点隔离：独立 Unix 用户 + 独立 PHP-FPM 池

> 可选工具。用于把一台 LNMP 上的多个站点从“共用 `www` 用户”改为“**每站独立用户 + 独立 php-fpm 池 + 独立 socket**”，并可把 nginx worker 切换为独立用户。目的：一个站点被攻破时，不能篡改其它站点代码、不能读写其它站点 `.env`、不能冒用其它站点进程。

> ⚠️ 本工具会**修改生产配置**（新建用户、改属主/权限、写 php-fpm 池、改 nginx 接线、重载服务）。它**不是**只读巡检 agent 的一部分，不会被 `agent.sh` / cron 自动执行；必须由运维人员手动运行，默认 DRY-RUN，确认后加 `--apply`。

## 1. 适用场景与前提

- 单机 LNMP：自编译 nginx（`/usr/local/nginx`）+ `php8.4-fpm`（`/etc/php/8.4/fpm`）+ Debian 13。
- 多个 PHP 站点共享同一个 `www` 用户名下运行（存在横向风险）。
- 静态站（vhost 无 `fastcgi_pass`）会被自动跳过，无需迁移。

## 2. 目标架构

```text
nginx worker  = nginx（独立用户，只做静态服务 + 连接各站 FPM socket）

站点            独立用户                 独立 socket
brilliancesteel site_brilliancesteel  /run/php/php8.4-brilliancesteel.sock
yeahlo.net      site_yeahlo           /run/php/php8.4-yeahlo.sock
yukee.net       site_yukee            /run/php/php8.4-yukee.sock
fairmetal.net   静态，无 PHP，跳过
```

每个池：`pm=ondemand`（按需起 worker，空闲回收，不预留内存）、`listen.owner/group = nginx`、`0660`。

### 权限矩阵（迁移后）

| 目标 | root | `site_x` | 其他站点用户 | nginx worker |
|---|---|---|---|---|
| 读/写代码 | ✅ | 读（组） | ❌ | 只读 public |
| 写 `storage`/`runtime`/`cache`/`uploads` | ✅ | ✅（属主） | ❌ | ❌ |
| 读 `.env` | ✅ | ✅（组） | ❌ | ❌ |
| 连本站 FPM socket | — | — | ❌ | ✅（socket 属主为 nginx） |

## 3. 用法

在**服务器上以 root** 执行：

```bash
# 1) 先 dry-run 看计划（只读，不改任何东西）
bash scripts/site-isolation.sh --site brilliancesteel.co.nz

# 2) 执行单站迁移（nginx worker 已存在则不改全局）
bash scripts/site-isolation.sh --site brilliancesteel.co.nz --apply
bash scripts/site-isolation.sh --site yukee.net --apply

# 3) 可选：一次性把 nginx worker 切成独立用户（幂等；已是 nginx 则自动跳过）
bash scripts/site-isolation.sh --site <域名> --apply --with-nginx-user

# 4) 回滚（每站独立备份）
bash scripts/site-isolation.sh --rollback /root/site-migrate-<域名>-<时间戳>
```

可选参数：

- `--root /path`：站点根目录（默认 `/home/wwwroot/<域名>`）
- `--user site_xxx`：自定义站点用户名（默认 `site_<域名的首段>`）

## 4. 脚本做了什么

1. 建独立系统用户/组 `site_<slug>`（`nologin`、无 home）。
2. 全量权限快照（`/root/site-migrate-<域名>-<ts>/perms-before.txt`）。
3. 属主/权限：
   - 代码树 `root:site_<slug>`（站点用户只读，不能改代码）；
   - 运行目录 `site_<slug>:site_<slug>` 可写（见下“自动识别”）；
   - `.env` → `root:site_<slug> 640`（仅本站可读）。
4. 写独立 FPM 池 `/etc/php/8.4/fpm/pool.d/site_<slug>.conf`。
5. 改该站 vhost 的 `fastcgi_pass` 指向独立 socket。
6. `php-fpm -t` → 重载/重启 fpm；`nginx -t` → 重载 nginx。

### 自动识别的可写目录

- **Laravel**：`storage/`、`bootstrap/cache/`、`public/uploads/`（如存在）
- **Yii2**：`frontend/runtime`、`backend/runtime`、`console/runtime`、`*/web/assets`
- 识别不到会 warning，需人工确认框架的写路径。

## 5. 安全模型与边界（务必了解）

1. **静态文件必须 world-readable**：nginx worker 是单一用户，要服务所有站 `public/`。所以 `public/` 及 `storage/app/public` 保持 755/644（世界可读）。可被其他站读，但那是公网本来就能访问的内容。
2. **`.env`/`storage/logs`/`runtime` 等私密目录**：仅本站用户可读（640/750），其它站读不到。
3. **socket 归属**：FPM socket 的 `listen.owner/group` 必须是 **nginx worker 用户**，否则 nginx 连不上。因此彻底隔离要求“站点用户 ≠ nginx worker 用户”——本工具用 `--with-nginx-user` 保证这一点。
4. **`listen.owner` 变更必须 restart php-fpm**：`reload`（USR2）不会改变已存在 socket 的属主；脚本在 `--with-nginx-user` 阶段和 `--rollback` 时用 `systemctl restart php8.4-fpm`，避免 502。

## 6. 验证清单（每次迁移后核对）

```bash
# 新池 worker 属主 = site_<slug>（ondemand：请求时才起）
ps -eo user,args | grep 'php-fpm: pool site_' | grep -v grep

# 站点
curl -sk -o /dev/null -w '%{http_code}\n' -H 'Host: <域名>' https://127.0.0.1/

# 权限
sudo -u site_<slug> test -w <站点根>/storage && echo 'storage writable OK'
sudo -u site_<slug> test -w <站点根>/app && echo 'app writable BAD' || echo 'app denied OK'
sudo -u www test -r <站点根>/.env && echo '.env readable by www BAD' || echo '.env denied OK'

# git 仍干净（属主/权限变更不影响 git 跟踪位）
git -C <站点根> status --porcelain | wc -l
```

## 7. 回滚

每站的备份目录含：`meta.env`、`perms-before.txt`、以及被改配置的副本（nginx.conf / vhost / 共享池）。

```bash
bash scripts/site-isolation.sh --rollback /root/site-migrate-<域名>-<ts>
```

回滚会：删除该站新池、还原 vhost/nginx.conf/共享池、按快照恢复属主权限、`restart php-fpm` + `restart nginx`。

## 8. 与只读巡检 agent 的关系

- `agent.sh` 只做**只读巡检 + 备份**，不会调用本脚本，也不会改配置/重启。
- `site-isolation.sh` 是**人工运维工具**，需显式 `--apply`，并且建议在有人值守、能开第二个 SSH 会话时执行。
- 迁移后站点/服务状态可继续由 `agent.sh` 巡检覆盖（`11-service-health` 会检查 `php8.4-fpm` 等）。

## 9. 常见问题

- **迁移后站点 502**：多为 socket 属主与 nginx worker 用户不一致。检查 `ls -l /run/php/php8.4-*.sock` 属主是否等于 nginx worker 用户；改过 `listen.owner` 后必须 `systemctl restart php8.4-fpm`。
- **上传/写文件失败**：确认对应运行目录已归站点用户且 775/664；Laravel 的 `public/uploads`、Yii 的 `web/assets` 是否被识别。
- **只想迁移某站、不想动 nginx**：不加 `--with-nginx-user`，只对该站 `--apply`；只要 nginx worker 已是独立用户（或暂时接受过渡期），即可。
- **新增站点**：直接 `bash scripts/site-isolation.sh --site <新域名> --apply`。

## 10. 附：本机落地现状（运维记录，2026-12-06 完成）

> 记录生产服务器当前已实施的隔离状态，供核对与交接。

- **nginx worker 用户**：`nginx`（独立，不再与任何站点共用）。
- **共享 `[www]` 池**：已停用（`pool.d/lnmp.conf` → `lnmp.conf.disabled`），原共享 socket `/tmp/php-cgi8.4.sock` 已移除；无任何 vhost 再指向它。
- **各池模式**：`pm=ondemand`、`max_children=8`、空闲 10s 回收（无请求时 0 常驻 worker）。

| 站点 | 独立用户 | 独立 socket | 运行期可写目录 |
|---|---|---|---|
| brilliancesteel.co.nz | `site_brilliancesteel` | `/run/php/php8.4-brilliancesteel.sock` | `storage`、`bootstrap/cache`、`public/uploads` |
| yeahlo.net | `site_yeahlo` | `/run/php/php8.4-yeahlo.sock` | `storage`、`bootstrap/cache`、`public/uploads` |
| yukee.net | `site_yukee` | `/run/php/php8.4-yukee.sock` | `frontend/runtime`、`backend/runtime`、`console/runtime`、`frontend/web/assets`、`backend/web/assets` |
| fairmetal.net | —（静态） | — | — |

- 权限：代码 `root:<站点组>` 只读；`.env` `640 root:<站点组>`；上述运行目录 `site_<x>` 可写。
- 所有 FPM socket 属主为 `nginx:nginx 0660`。
- `www` 用户目前已无任何进程使用（可后续确认后清理）。
- 备份/回滚：每站迁移的备份与权限快照在 `/root/site-migrate-<域名>-<时间戳>/`。
