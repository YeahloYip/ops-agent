#!/bin/bash
# ops-agent 引导安装脚本
#
# 作用：把一台新机器从「只有代码」带到「可正常运行」，自动完成：
#   1) 环境自检（bash 版本、必需命令）
#   2) 生成 config.env（若不存在，从 example 复制并 chmod 600）
#   3) 安装可选依赖（rkhunter / ClamAV / jq / msmtp，按需）
#   4) 安装 cron 任务（巡检 + 备份 + 日志轮转）
#   5) 首次干跑验证
#
# 用法：
#   bash scripts/bootstrap.sh              # 交互式，逐项确认
#   bash scripts/bootstrap.sh --yes        # 全部采用默认值（非交互）
#   bash scripts/bootstrap.sh --dry-run    # 只检查与打印计划，不做任何修改
#   bash scripts/bootstrap.sh --deps-only  # 只装依赖，不写 cron
#
# 设计原则：
#   - 幂等：重复执行不会重复添加 cron 条目
#   - 安全：改 config.env 或 crontab 前自动备份
#   - 不猜：无法确定的值（如服务器 IP）从系统读取，读不到就问

set -uo pipefail

OPS_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${OPS_ROOT}/config.env"
EXAMPLE="${OPS_ROOT}/config.env.example"
CRON_LOG="${OPS_ROOT}/logs/cron.log"

ASSUME_YES=false
DRY_RUN=false
DEPS_ONLY=false

for arg in "$@"; do
    case "$arg" in
        --yes|-y)     ASSUME_YES=true ;;
        --dry-run)    DRY_RUN=true ;;
        --deps-only)  DEPS_ONLY=true ;;
        -h|--help)    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "未知参数: $arg（--help 查看用法）" >&2; exit 1 ;;
    esac
done

# ---------- 输出辅助 ----------
if [ -t 1 ]; then
    C_OK=$'\033[32m'; C_WARN=$'\033[33m'; C_ERR=$'\033[31m'; C_DIM=$'\033[2m'; C_RST=$'\033[0m'
else
    C_OK=''; C_WARN=''; C_ERR=''; C_DIM=''; C_RST=''
fi
ok()   { printf '%s[ OK ]%s %s\n'   "$C_OK"   "$C_RST" "$*"; }
warn() { printf '%s[WARN]%s %s\n'   "$C_WARN" "$C_RST" "$*"; }
err()  { printf '%s[FAIL]%s %s\n'   "$C_ERR"  "$C_RST" "$*"; }
info() { printf '%s[ .. ]%s %s\n'   "$C_DIM"  "$C_RST" "$*"; }
step() { printf '\n=== %s ===\n' "$*"; }

# 执行或仅打印
run() {
    if [ "$DRY_RUN" = true ]; then
        printf '%s  [dry-run] %s%s\n' "$C_DIM" "$*" "$C_RST"
    else
        "$@"
    fi
}

# 交互确认；--yes 时直接通过
confirm() {
    local prompt="$1" default="${2:-n}"
    if [ "$ASSUME_YES" = true ] || [ "$DRY_RUN" = true ]; then
        return 0
    fi
    local hint="[y/N]"; [ "$default" = "y" ] && hint="[Y/n]"
    printf '%s %s ' "$prompt" "$hint"
    read -r ans
    ans="${ans:-$default}"
    case "$ans" in [yY]*) return 0 ;; *) return 1 ;; esac
}

FAILED=0
fail() { err "$*"; FAILED=$((FAILED+1)); }

# ---------- 1. 环境自检 ----------
step "1/5 环境自检"

# bash 版本（需 4+，用于关联数组等特性）
if [ "${BASH_VERSINFO[0]:-0}" -ge 4 ]; then
    ok "bash ${BASH_VERSION}"
else
    fail "bash 版本过低（需要 4+，当前 ${BASH_VERSION:-unknown}）"
fi

# 必需命令
for cmd in curl jq; do
    if command -v "$cmd" >/dev/null 2>&1; then
        ok "命令 $cmd 可用"
    else
        warn "缺少 $cmd（部分模块会跳过或降级）"
    fi
done

# msmtp（发信）
if command -v msmtp >/dev/null 2>&1; then
    ok "msmtp 可用"
    if [ -f /etc/msmtprc ]; then
        ok "/etc/msmtprc 存在"
    else
        warn "/etc/msmtprc 不存在：告警邮件无法发送，请先配置 SMTP"
    fi
else
    warn "未安装 msmtp：告警邮件无法发送"
fi

# MySQL 凭据
if [ -f /root/.my.cnf ]; then
    ok "/root/.my.cnf 存在（备份与探活使用）"
else
    warn "/root/.my.cnf 不存在：数据库备份与探活会失败"
    info "建议：root 用 unix_socket 时执行"
    info "  printf '[client]\\nuser=root\\n' > /root/.my.cnf && chmod 600 /root/.my.cnf"
fi

# cron
if command -v crontab >/dev/null 2>&1; then
    ok "crontab 可用"
else
    fail "缺少 crontab（请安装 cron）"
fi

# ---------- 2. 生成 config.env ----------
step "2/5 配置文件"

if [ -f "$CONFIG" ]; then
    ok "config.env 已存在，保留不动"
    if [ "$(stat -c %a "$CONFIG" 2>/dev/null)" != "600" ]; then
        warn "config.env 权限不是 600，正在修正"
        run chmod 600 "$CONFIG"
    fi
else
    if [ ! -f "$EXAMPLE" ]; then
        fail "找不到 config.env.example，无法生成配置"
    else
        info "config.env 不存在，将从 config.env.example 复制"
        run cp "$EXAMPLE" "$CONFIG"
        run chmod 600 "$CONFIG"
        ok "已生成 config.env（权限 600）"
        warn "请编辑 config.env 填写：SMTP、SITES、REQUIRED_SERVICES、路径等"
        info "  \$EDITOR $CONFIG"
        if [ "$DRY_RUN" = false ]; then
            echo
            info "以下配置项必须按本机实际情况修改（当前为模板值）："
            grep -nE '^(SITES|REQUIRED_SERVICES|WEBROOT|LOGDIR|BACKUP_DIR|NGINX_VHOST_DIR|ACME_HOME|SERVER_IP|SERVER_NAME|OS_NAME)=' "$CONFIG" | sed 's/^/    /'
        fi
    fi
fi

# 配置项完整性检查（仅提示，不阻断）
if [ -f "$CONFIG" ]; then
    # 在子 shell 中 source 并直接输出缺失项，避免污染当前环境
    _miss="$(bash -c '
        set +u
        source "$1" >/dev/null 2>&1
        miss=""
        for v in DAILY_DBS FILE_BACKUP_DIRS LOCAL_RETAIN_DAYS WEBROOT BACKUP_DIR; do
            eval "val=\${${v}:-}"
            [ -z "${val}" ] && miss="${miss} ${v}"
        done
        printf "%s" "${miss}"
    ' _ "$CONFIG" 2>/dev/null)"
    if [ -n "${_miss}" ]; then
        warn "config.env 缺少配置项:${_miss}（备份功能不可用）"
    else
        ok "备份清单配置完整"
    fi
    unset _miss
fi

# ---------- 3. 可选依赖 ----------
step "3/5 可选依赖"

install_pkgs() {
    local pkgs="$1" desc="$2"
    if [ -z "$pkgs" ]; then
        ok "$desc 已安装"
        return 0
    fi
    info "$desc 缺失，需要安装: $pkgs"
    if confirm "是否安装 $desc？" y; then
        if [ "$DRY_RUN" = true ]; then
            printf '%s  [dry-run] apt-get install -y %s%s\n' "$C_DIM" "$pkgs" "$C_RST"
        else
            # shellcheck disable=SC2086
            if DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $pkgs >/dev/null 2>&1; then
                ok "$desc 安装完成"
            else
                fail "$desc 安装失败（可稍后手动执行: apt-get install -y $pkgs）"
            fi
        fi
    else
        warn "跳过安装 $desc"
    fi
}

# jq（多处解析 JSON）
command -v jq >/dev/null 2>&1 || install_pkgs "jq" "jq"
# msmtp（发信）
command -v msmtp >/dev/null 2>&1 || install_pkgs "msmtp msmtp-mta" "msmtp"
# rkhunter（rootkit 扫描）
command -v rkhunter >/dev/null 2>&1 || install_pkgs "rkhunter" "rkhunter"

# rkhunter 在线更新配置：Debian 包默认 WEB_CMD=/bin/false（无下载器）+
# MIRRORS_MODE=1（只认 local= 镜像，而 mirrors.dat 里只有 remote=，等于零镜像）+
# UPDATE_MIRRORS=0，三者叠加会让 `rkhunter --update` 全部失败（2026-12-11 实遇）。
# 用 /etc/rkhunter.conf.local 覆盖而不改 dpkg 管理的 /etc/rkhunter.conf，便于回滚。
ensure_rkhunter_update_conf() {
    command -v rkhunter >/dev/null 2>&1 || return 0
    local changed=0
    if [ ! -x /usr/local/bin/rkhunter-webcmd ]; then
        if [ "$DRY_RUN" = true ]; then
            info "将创建 /usr/local/bin/rkhunter-webcmd（带 --location 的下载包装）"
        else
cat > /usr/local/bin/rkhunter-webcmd <<'RKHEOF'
#!/bin/sh
# rkhunter WEB_CMD 包装：--location 跟随跳转（SourceForge 对 http 返回 301），失败即报错
exec /usr/bin/curl --location --fail --silent --show-error "$@"
RKHEOF
            chmod 755 /usr/local/bin/rkhunter-webcmd
            changed=1
        fi
    fi
    if [ ! -f /etc/rkhunter.conf.local ]; then
        if [ "$DRY_RUN" = true ]; then
            info "将创建 /etc/rkhunter.conf.local（启用在线更新 + 指定 WEB_CMD）"
        else
cat > /etc/rkhunter.conf.local <<'RKHEOF'
# 本地覆盖（ops-agent 维护，回滚：删除本文件）
# 修复 Debian 默认关闭在线更新：UPDATE_MIRRORS=0 / MIRRORS_MODE=1(仅 local= 镜像) / WEB_CMD=/bin/false
UPDATE_MIRRORS=1
MIRRORS_MODE=0
WEB_CMD=/usr/local/bin/rkhunter-webcmd
RKHEOF
            chmod 644 /etc/rkhunter.conf.local
            changed=1
        fi
    fi
    [ "$changed" = 1 ] && ok "rkhunter 在线更新配置已写入（/etc/rkhunter.conf.local + webcmd 包装）"
    return 0
}
ensure_rkhunter_update_conf
# ClamAV（病毒扫描）：系统已自带 freshclam 进程时说明 ClamAV 由系统托管，不再重复安装
if command -v clamscan >/dev/null 2>&1; then
    ok "ClamAV 已安装"
elif pgrep -x freshclam >/dev/null 2>&1; then
    ok "ClamAV 已由系统托管（freshclam 进程在跑），跳过安装"
else
    install_pkgs "clamav clamav-freshclam" "ClamAV"
fi

if [ "$DEPS_ONLY" = true ]; then
    step "完成（--deps-only，未修改 cron）"
    [ "$FAILED" -eq 0 ] && ok "依赖检查通过" || err "有 ${FAILED} 项失败"
    exit $([ "$FAILED" -eq 0 ] && echo 0 || echo 1)
fi

# ---------- 4. cron ----------
step "4/5 定时任务"

AGENT="${OPS_ROOT}/agent.sh"
SCRIPTS="${OPS_ROOT}/scripts"

# 生成期望的 cron 条目（用 OPS_ROOT 实际路径，而非模板里的 /opt/ops-agent）
build_cron_block() {
    cat <<EOF
# >>> ops-agent managed block (bootstrap.sh 生成，请勿手改本区块) >>>
# 巡检：09:00 完整；21:00 仅 CRIT
0 9 * * * ${AGENT} >> ${CRON_LOG} 2>&1
0 21 * * * ${AGENT} --crit-only >> ${CRON_LOG} 2>&1

# 备份：数据日备（上传对象存储）；周备/月备；文件月备（仅本地）
5 0 * * * ${SCRIPTS}/backup.sh daily >> ${CRON_LOG} 2>&1
15 0 * * 1 ${SCRIPTS}/backup.sh weekly >> ${CRON_LOG} 2>&1
25 0 1 * * ${SCRIPTS}/backup.sh monthly >> ${CRON_LOG} 2>&1
35 0 1 * * ${SCRIPTS}/backup.sh file >> ${CRON_LOG} 2>&1

# 日志轮转：每月 1 日
0 0 1 * * ${SCRIPTS}/log-rotate.sh >> ${CRON_LOG} 2>&1
# <<< ops-agent managed block <<<
EOF
}

# 按依赖情况追加扫描任务
build_scan_block() {
    local block=""
    if command -v freshclam >/dev/null 2>&1 || command -v clamscan >/dev/null 2>&1; then
        block="${block}
# ClamAV：每日更新病毒库并扫描
30 0 * * * ${SCRIPTS}/update-databases.sh >> ${CRON_LOG} 2>&1
2 1 * * * ${SCRIPTS}/clamav-scan.sh >> ${CRON_LOG} 2>&1"
    fi
    if command -v rkhunter >/dev/null 2>&1; then
        block="${block}
# rkhunter：每日扫描
45 0 * * * ${SCRIPTS}/rkhunter-scan.sh >> ${CRON_LOG} 2>&1"
    fi
    printf '%s\n' "$block"
}

CURRENT_CRON="$(crontab -l 2>/dev/null || true)"

if printf '%s' "$CURRENT_CRON" | grep -q 'ops-agent managed block'; then
    ok "cron 中已存在 ops-agent 区块"
    if confirm "是否重新生成（会替换现有区块）？" n; then
        NEW_CRON="$(printf '%s\n' "$CURRENT_CRON" | sed '/# >>> ops-agent managed block/,/# <<< ops-agent managed block <<</d')"
        NEW_CRON="$(printf '%s\n%s%s\n' "$NEW_CRON" "$(build_cron_block)" "$(build_scan_block)" | sed '/^$/N;/^\n$/D')"
        if [ "$DRY_RUN" = true ]; then
            printf '%s  [dry-run] 将写入 crontab:%s\n' "$C_DIM" "$C_RST"
            printf '%s\n' "$NEW_CRON" | sed 's/^/    /'
        else
            cp_cron_backup() { crontab -l > "${OPS_ROOT}/logs/crontab.bak-$(date +%Y%m%d_%H%M%S)" 2>/dev/null || true; }
            cp_cron_backup
            printf '%s\n' "$NEW_CRON" | crontab -
            ok "cron 已更新（原 crontab 已备份到 logs/）"
        fi
    else
        info "保留现有 cron"
    fi
else
    info "将添加以下 cron 条目："
    printf '%s\n' "$(build_cron_block)$(build_scan_block)" | sed 's/^/    /'
    if confirm "是否写入 crontab？" y; then
        if [ "$DRY_RUN" = true ]; then
            printf '%s  [dry-run] crontab 未修改%s\n' "$C_DIM" "$C_RST"
        else
            crontab -l > "${OPS_ROOT}/logs/crontab.bak-$(date +%Y%m%d_%H%M%S)" 2>/dev/null || true
            { printf '%s\n' "$CURRENT_CRON"; build_cron_block; build_scan_block; } | sed '/^$/N;/^\n$/D' | crontab -
            ok "cron 已写入（原 crontab 已备份到 logs/）"
        fi
    else
        warn "跳过 cron 配置"
    fi
fi

# 确保日志目录存在
run mkdir -p "${OPS_ROOT}/logs"

# ---------- 5. 首次干跑 ----------
step "5/5 干跑验证"

if [ "$DRY_RUN" = true ]; then
    info "跳过实际干跑（--dry-run）"
else
    info "执行 agent.sh --dry-run（不写状态、不发邮件）"
    if timeout 180 bash "$AGENT" --dry-run 2>&1 | tail -20; then
        ok "干跑完成"
    else
        fail "干跑失败，请检查上面的输出"
    fi
fi

# ---------- 总结 ----------
step "完成"
if [ "$FAILED" -eq 0 ]; then
    ok "引导安装结束，无失败项"
    echo
    info "后续建议："
    echo "    1. 检查 config.env 中的 SMTP / SITES / 路径是否都改成本机实际值"
    echo "    2. 手动验证一次备份：bash scripts/backup.sh daily"
    echo "    3. 手动验证一次发信：bash scripts/heartbeat-test.sh（若启用心跳）"
    echo "    4. 查看 cron：crontab -l"
    echo "    5. 日志位置：${OPS_ROOT}/logs/"
    exit 0
else
    err "有 ${FAILED} 项失败，请按上面提示处理后重跑"
    exit 1
fi
