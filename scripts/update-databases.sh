#!/bin/bash
# 更新 ClamAV / rkhunter 数据库
# 关键修复：rkhunter --propupd 不再每天执行（否则每天把篡改写进基线，完整性检查失效）
#         改为每周一次（PROPUPDATE_INTERVAL_DAYS），或手动 `update-databases.sh --propupd`
set -u
OPS_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1090
source "${OPS_ROOT}/config.env"
# shellcheck disable=SC1091
source "${OPS_ROOT}/lib/common.sh"

LOG_FILE="${OPS_ROOT}/logs/$(today)-update.log"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> "$LOG_FILE"; }

PROPUPDATE_DAYS="${PROPUPDATE_INTERVAL_DAYS:-7}"
FORCE_PROPUPDATE=false
[ "${1:-}" = "--propupd" ] && FORCE_PROPUPDATE=true

log "===== 开始更新数据库 ====="

# ---- ClamAV ----
# 病毒库更新交给系统 clamav-freshclam.service（每小时一次，且会 NotifyClamd）。
# 原因：该服务以 `freshclam -d` 常驻并持有 /var/log/clamav/freshclam.log 的文件锁，
#       本脚本再调 freshclam 必然报 "Failed to lock the log file: Resource temporarily unavailable"。
#       2026-12-11 实测：换 --log 路径后同一命令立即成功，证实是"日志锁"而非"病毒库锁"。
#       故本机有守护时跳过；无守护（如最小化主机）时回退为手动更新。
if ! command -v freshclam >/dev/null 2>&1; then
    log "[WARN] freshclam 未安装"
elif clamav_managed_by_system; then
    log "[INFO] ClamAV 病毒库由系统 freshclam 进程/服务维护（每小时一次），本脚本跳过更新"
else
    log "更新 ClamAV 病毒库（未发现 clamav-freshclam 守护，回退手动更新）..."
    result="$(freshclam 2>&1)"; rc=$?
    if [ "$rc" -eq 0 ]; then
        log "[OK] ClamAV 病毒库更新成功"
    elif printf '%s' "$result" | grep -q "cool-down"; then
        log "[INFO] ClamAV 仍在冷却期，跳过"
    else
        log "[WARN] ClamAV 更新失败: $(printf '%s' "$result" | tail -3 | tr '\n' ' ')"
    fi
fi

# ---- rkhunter 特征库 ----
# 镜像先探测后使用：上游只剩 sourceforge 一个镜像，站点不可达时盲目 update 会让
# 4 个数据文件逐个失败（"Update failed"）。这里先筛出可用镜像写进 mirrors.dat，
# 主镜像不可用则切换；全部不可用就直接跳过本次更新并如实告警。
if command -v rkhunter >/dev/null 2>&1; then
    if ! cmd_exists curl; then
        log "[WARN] 缺少 curl，无法探测 rkhunter 镜像，按原样更新"
        result="$(rkhunter --update 2>&1)"
        if printf '%s' "$result" | grep -q "Update failed"; then
            log "[WARN] rkhunter 部分更新失败"
        else
            log "[OK] rkhunter 特征库更新成功"
        fi
    elif rkhunter_ensure_mirror; then
        if [ "$RK_SWITCHED" = 1 ]; then
            log "[INFO] rkhunter 镜像已切换: ${RK_OLD:-（无登记）} → ${RK_MIRROR}（探测 ${RK_PROBED} 个候选，可用: ${RK_HEALTHY}）"
        else
            log "[INFO] rkhunter 镜像可用: ${RK_MIRROR}（探测 ${RK_PROBED} 个候选）"
        fi

        log "更新 rkhunter 特征库..."
        first_mirror="$RK_MIRROR"
        result="$(rkhunter --update 2>&1)"
        # 镜像可能"探测时正常、下载途中挂掉"：排除它，换下一个可用镜像重试一次
        if printf '%s' "$result" | grep -q "Update failed"; then
            if rkhunter_ensure_mirror "$first_mirror"; then
                log "[INFO] 镜像 ${first_mirror} 更新失败，已切换 ${RK_MIRROR} 重试一次"
                result="$(rkhunter --update 2>&1)"
            fi
        fi

        if printf '%s' "$result" | grep -q "Update failed"; then
            log "[WARN] rkhunter 部分更新失败（已试镜像: ${RK_HEALTHY:-无}）: $(printf '%s' "$result" | grep -iE "update failed|error|cannot|can't download" | head -3 | tr '\n' ' ')"
        else
            log "[OK] rkhunter 特征库更新成功（镜像 ${RK_MIRROR}）"
        fi
    else
        log "[WARN] rkhunter 候选镜像全部不可用（${RKHUNTER_MIRRORS:-https://rkhunter.sourceforge.net http://rkhunter.sourceforge.net}），本次跳过更新；现有特征库保持不变"
    fi

    # 属性基线：仅每周或显式请求时刷新
    last_propupd="$(state_kv_get rkhunter:propupd_epoch)"
    last_propupd="${last_propupd:-0}"
    now="$(now_epoch)"
    if [ "$FORCE_PROPUPDATE" = true ] || [ $(( now - last_propupd )) -ge $(( PROPUPDATE_DAYS * 86400 )) ]; then
        rkhunter --propupd >/dev/null 2>&1
        state_kv_set rkhunter:propupd_epoch "$now"
        log "[OK] rkhunter 属性基线已刷新（每 ${PROPUPDATE_DAYS} 天一次，或手动 --propupd）"
    else
        log "[INFO] rkhunter 属性基线保持不动（距上次 $(( (now - last_propupd) / 86400 )) 天）"
    fi
else
    log "[WARN] rkhunter 未安装"
fi

log "===== 数据库更新完成 ====="
