#!/bin/bash
# 15-重启待办检查：内核已更新但未重启 / reboot-required 标记
#
# 背景：Debian 安装内核更新后需重启才生效，/var/run/reboot-required 标记会一直挂着。
#       ops-agent 原先无此项监控 —— 2026-12-13 实测该标记自 12-10 起挂了 3 天，
#       只能靠人工巡检发现。
#
# 判定逻辑：
#   1. /var/run/reboot-required 存在          → WARN（标准 Debian 标记）
#   2. 运行内核 ≠ 已安装最新内核                → WARN（标记缺失时的兜底）
#   3. 两者都正常                              → OK
OPS_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1090
source "${OPS_ROOT}/config.env"
# shellcheck disable=SC1091
source "${OPS_ROOT}/lib/common.sh"

REBOOT_FLAG="${REBOOT_FLAG:-/var/run/reboot-required}"
running_kernel="$(uname -r)"

# ---- 1. 标准标记 -----------------------------------------------------------
if [ -e "$REBOOT_FLAG" ]; then
    # 标记创建时间（若可读）
    flag_age=""
    flag_mtime="$(stat -c %Y "$REBOOT_FLAG" 2>/dev/null || true)"
    if [ -n "$flag_mtime" ]; then
        days=$(( ( $(now_epoch) - flag_mtime ) / 86400 ))
        [ "$days" -gt 0 ] && flag_age="（已挂 ${days} 天）"
    fi

    # 待重启原因（Debian 会写 /var/run/reboot-required.pkgs）
    pkgs=""
    if [ -r "${REBOOT_FLAG}.pkgs" ]; then
        pkgs="$(tr '\n' ' ' < "${REBOOT_FLAG}.pkgs" 2>/dev/null | sed 's/  */ /g')"
    fi

    finding WARN "reboot:required" "系统需要重启以完成更新${flag_age}" \
        "标记 ${REBOOT_FLAG} 存在；涉及包：${pkgs:-未知}" \
        "择机在业务低峰期重启（避开定时任务窗口）；重启前确认备份已完成"
    exit 0
fi

# ---- 2. 兜底：运行内核与已安装最新内核不一致 -------------------------------
# 标记可能被手动删除，或内核由 unattended-upgrades 安装后未生成标记。
#
# 比较基准用 /boot/vmlinuz-* 而非 dpkg 包名：
#   uname -r              → 6.12.121+deb13-amd64
#   dpkg 包名去掉前缀     → 6.12.121+deb13-amd64-unsigned  ← 带 -unsigned 后缀
# 两者格式不同，直接字符串比较必然误报（2026-12-14 实测：重启后内核已最新，
# 却报 kernel-mismatch）。/boot 下的 vmlinuz 文件名与 uname -r 格式一致。
latest_kernel=""
if cmd_exists dpkg-query; then
    latest_kernel="$(dpkg-query -W -f='${Version}\n' linux-image-amd64 2>/dev/null | head -1 || true)"
fi

installed_kernels=""
if [ -d /boot ]; then
    installed_kernels="$(ls /boot/vmlinuz-* 2>/dev/null \
        | sed 's|.*/vmlinuz-||' | sort -V 2>/dev/null | tail -1 || true)"
fi

if [ -n "$installed_kernels" ] && [ "$installed_kernels" != "$running_kernel" ]; then
    finding WARN "reboot:kernel-mismatch" "运行内核与已安装内核不一致" \
        "运行中 ${running_kernel}；已安装最新 ${installed_kernels}（meta: ${latest_kernel:-未知}）" \
        "内核更新需重启才生效；择机在业务低峰期重启"
    exit 0
fi

# ---- 3. 正常 ---------------------------------------------------------------
finding OK "reboot:none" "无需重启" "运行内核 ${running_kernel} 与已安装一致，无 reboot-required 标记" ""
