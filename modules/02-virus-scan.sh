#!/bin/bash
# 02-病毒扫描结果检查
# 两种模式：
#   A) 系统已托管 ClamAV（检测到 freshclam 进程 / clamav-freshclam 服务 active）
#      → 不再要求"安装 ClamAV"、不再由 ops-agent 更新病毒库；
#        监控主体换成该 freshclam 进程：存活 + 最近一次更新结果 + 库年龄 + 扫描结果。
#   B) 未托管 → 沿用原来的检查（库年龄、当日扫描日志）。
OPS_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1090
source "${OPS_ROOT}/config.env"
# shellcheck disable=SC1091
source "${OPS_ROOT}/lib/common.sh"

LOG_DATE="$(today)"
SCAN_LOG="${OPS_ROOT}/logs/${LOG_DATE}-clamav.log"

# ---------- 判定：ClamAV 是否由系统托管 ----------
CLAM_MANAGED=false
if clamav_managed_by_system; then
    CLAM_MANAGED=true
    fc_pid="$(clamav_managed_pid)"
    if [ -n "${fc_pid:-}" ]; then
        fc_secs="$(ps -o etimes= -p "$fc_pid" 2>/dev/null | tr -d ' ')"
        if [ -n "${fc_secs:-}" ]; then
            fc_up="$(( fc_secs / 86400 )) 天 $(( (fc_secs % 86400) / 3600 )) 小时"
        else
            fc_up="未知时长"
        fi
        finding INFO "virus:freshclam-process" \
            "freshclam 进程运行中（pid ${fc_pid}，已运行 ${fc_up}）" \
            "ClamAV 由系统托管，病毒库更新不归 ops-agent；本模块改为监控该进程与更新结果" ""
    else
        finding INFO "virus:freshclam-service" \
            "clamav-freshclam 服务 active（未抓到 freshclam 进程，可能命名差异或权限受限）" "" ""
    fi

    # 最近一次更新是否正常（沿用原 ClamAV 的"更新是否成功"任务）
    fc_log="${FRESHCLAM_LOG:-/var/log/clamav/freshclam.log}"
    if [ -r "$fc_log" ]; then
        fc_line="$(grep -n 'ClamAV update process started' "$fc_log" 2>/dev/null | tail -1 | cut -d: -f1)"
        if [ -n "${fc_line:-}" ]; then
            fc_cycle="$(tail -n +"$fc_line" "$fc_log" 2>/dev/null | head -40)"
            fc_start="$(printf '%s' "$fc_cycle" | head -1 | sed 's/.*update process started at //')"
            fc_epoch="$(date -d "$fc_start" +%s 2>/dev/null || echo 0)"
            fc_age_s=$(( $(now_epoch) - ${fc_epoch:-0} ))
            [ "$fc_age_s" -lt 0 ] && fc_age_s=0
            # 只把真正的失败算作错误；"Your ClamAV installation is OUTDATED" 每轮都有，
            # 属版本提示噪音，不当失败处理（否则天天误报）
            if printf '%s' "$fc_cycle" | grep -qiE "ERROR|Can't download|giving up|Update failed"; then
                finding WARN "virus:freshclam-failed" "freshclam 最近一次更新报错" \
                    "$(printf '%s' "$fc_cycle" | grep -iE "ERROR|Can't download|giving up|Update failed" | tail -2 | tr '\n' ' ')" \
                    "查 ${fc_log}；确认出网正常、ClamAV 版本未被官方 CDN 按 UA 拒绝（旧版会被 403）"
            elif [ "${fc_epoch:-0}" -gt 0 ] && [ "$fc_age_s" -ge 10800 ]; then
                finding WARN "virus:freshclam-stale" "freshclam 已 $(( fc_age_s / 3600 )) 小时未发起更新" \
                    "最后一条更新记录：${fc_start}" \
                    "确认 clamav-freshclam 服务存活与 Checks 配置；必要时 systemctl restart clamav-freshclam"
            else
                finding INFO "virus:freshclam-update" "freshclam 最近一次更新正常（$(( fc_age_s / 60 )) 分钟前）" \
                    "最后一条更新记录：${fc_start}" ""
            fi
        else
            finding INFO "virus:freshclam-log" "freshclam 日志暂无更新记录" "${fc_log}" ""
        fi
    else
        finding INFO "virus:freshclam-log" "无法读取 freshclam 日志，跳过更新结果检查" "${fc_log}" ""
    fi
fi

# ---------- 病毒库年龄检查 ----------
# 动机：扫描"通过"只说明扫过的文件没命中，若病毒库陈旧，等于拿旧名单查新病毒，
#       属于"假安心"。freshclam 失败常被忽略（本机即因 0.103.9 被 CDN 403 拒绝，
#       且 scripts/clamav-scan.sh 旧版把 stderr 丢弃，连续失败 4 周无人发现）。
#       因此必须独立校验库年龄，不能只看扫描日志。
VIRUS_DB_WARN_DAYS="${VIRUS_DB_WARN_DAYS:-7}"
VIRUS_DB_CRIT_DAYS="${VIRUS_DB_CRIT_DAYS:-30}"

# 取病毒库构建时间 → epoch
# 注意：daily.cvd 与 daily.cld 可能同时存在（.cvd 是下载的新格式，.cld 是本地压缩的旧文件）。
# ClamAV 实际会选版本号更高的那个，所以这里也取"最新的"而非"最先找到的"，
# 否则残留的旧 .cld 会让年龄检查永远报旧——那正是本机踩过的坑。
virus_db_epoch() {
    local f build_epoch epoch best=0
    command -v sigtool >/dev/null 2>&1 || return 1
    for f in /var/lib/clamav/daily.cvd /var/lib/clamav/daily.cld /var/lib/clamav/main.cvd; do
        [ -f "$f" ] || continue
        build_epoch="$(sigtool --info "$f" 2>/dev/null | awk -F': ' '/^Build time:/{print $2}')"
        [ -z "${build_epoch:-}" ] && continue
        epoch="$(date -d "$build_epoch" +%s 2>/dev/null)" || continue
        [ -n "${epoch:-}" ] && [ "$epoch" -gt "$best" ] && best="$epoch"
    done
    [ "$best" -gt 0 ] && { printf '%s' "$best"; return 0; }
    return 1
}

# 取"最新那个库"的版本号（与 virus_db_epoch 保持同一口径）
virus_db_version() {
    local f v best_epoch=0 best_ver=""
    command -v sigtool >/dev/null 2>&1 || return 1
    for f in /var/lib/clamav/daily.cvd /var/lib/clamav/daily.cld; do
        [ -f "$f" ] || continue
        v="$(sigtool --info "$f" 2>/dev/null | awk -F': ' '/^Version:/{print $2; exit}')"
        [ -z "${v:-}" ] && continue
        local e
        e="$(sigtool --info "$f" 2>/dev/null | awk -F': ' '/^Build time:/{print $2}' | xargs -r -I{} date -d "{}" +%s 2>/dev/null)"
        if [ -n "${e:-}" ] && [ "$e" -gt "$best_epoch" ]; then
            best_epoch="$e"; best_ver="$v"
        fi
    done
    printf '%s' "$best_ver"
}

db_epoch="$(virus_db_epoch || true)"
if [ -n "${db_epoch:-}" ]; then
    db_age_d=$(( ( $(now_epoch) - db_epoch ) / 86400 ))
    [ "$db_age_d" -lt 0 ] && db_age_d=0
    db_ver="$(virus_db_version || true)"
    db_detail="病毒库版本 ${db_ver:-未知}，构建于 $(date -d "@${db_epoch}" '+%Y-%m-%d')（${db_age_d} 天前）"
    if [ "$db_age_d" -ge "$VIRUS_DB_CRIT_DAYS" ]; then
        finding CRIT "virus:db-stale" "病毒库已 ${db_age_d} 天未更新（超过 ${VIRUS_DB_CRIT_DAYS} 天）" \
            "${db_detail}" \
            "freshclam 大概率已失败：查 /var/log/clamav/freshclam.log；若 ClamAV 版本过旧被 CDN 拒绝需升级"
    elif [ "$db_age_d" -ge "$VIRUS_DB_WARN_DAYS" ]; then
        finding WARN "virus:db-old" "病毒库已 ${db_age_d} 天未更新（超过 ${VIRUS_DB_WARN_DAYS} 天）" \
            "${db_detail}" \
            "检查 freshclam 是否成功：freshclam --verbose；确认网络与 ClamAV 版本是否受支持"
    else
        finding INFO "virus:db" "病毒库较新（${db_age_d} 天前）" "${db_detail}" ""
    fi
else
    if [ "$CLAM_MANAGED" = true ]; then
        db_hint="系统已托管 freshclam，但仍取不到库年龄：确认 ClamAV 安装完整（command -v sigtool）与 /var/lib/clamav/ 下的 daily/main 文件"
    else
        db_hint="确认 clamav 已安装：command -v sigtool；ls -la /var/lib/clamav/"
    fi
    finding WARN "virus:db-unknown" "无法确认病毒库年龄" \
        "sigtool 不可用或 /var/lib/clamav 下无 daily/main 库文件" \
        "$db_hint"
fi

# ---------- 当日扫描结果 ----------
if [ ! -f "$SCAN_LOG" ]; then
    scan_hint="检查 scripts/clamav-scan.sh 与 cron 是否执行、clamscan 是否可用"
    [ "$CLAM_MANAGED" = false ] && scan_hint="${scan_hint}；确认 clamav 已安装"
    finding WARN "virus:scan-missing" "今日 ClamAV 扫描未执行" \
        "缺少 ${SCAN_LOG}" \
        "$scan_hint"
    exit 0
fi

if ! grep -q "扫描完成时间" "$SCAN_LOG" 2>/dev/null; then
    finding WARN "virus:scan-incomplete" "ClamAV 扫描未完成" \
        "$(tail -3 "$SCAN_LOG" | tr '\n' ' ')" \
        "检查是否超时或 clamscan 异常退出"
    exit 0
fi

scanned=$(grep -oE '总扫描文件: [0-9]+' "$SCAN_LOG" | tail -1 | grep -oE '[0-9]+' || echo 0)
infected=$(grep -oE '总感染文件: [0-9]+' "$SCAN_LOG" | tail -1 | grep -oE '[0-9]+' || echo 0)
finished=$(grep '扫描完成时间' "$SCAN_LOG" | tail -1 | sed 's/.*: //')

if [ "${infected:-0}" -gt 0 ]; then
    detail="$(grep -E 'FOUND$' "$SCAN_LOG" | head -5 | tr '\n' ';')"
    finding CRIT "virus:infected" "发现 ${infected} 个恶意文件" \
        "扫描 ${scanned} 个文件，命中：${detail}" \
        "立即隔离/删除文件、排查入侵入口、检查 crontab 与 webshell"
else
    finding INFO "virus:clean" "ClamAV 扫描通过（${scanned} 个文件）" "完成时间 ${finished}" ""
fi
