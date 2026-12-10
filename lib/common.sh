#!/bin/bash
# 公共工具函数：配置加载、finding 输出、状态读写、文本处理

# 定位仓库根目录（lib/ 的上一级）
OPS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# 统一 PATH：cron 默认 PATH 只有 /usr/bin:/bin，缺少 /usr/sbin，
# 会导致 iptables / ss / nginx 等系统命令找不到而产生误报。
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

# 查找 iptables 可执行文件（PATH 异常时兜底绝对路径）
iptables_bin() {
    local b
    b="$(command -v iptables 2>/dev/null || true)"
    [ -n "$b" ] && { printf '%s' "$b"; return 0; }
    for b in /usr/sbin/iptables /sbin/iptables /usr/local/sbin/iptables; do
        [ -x "$b" ] && { printf '%s' "$b"; return 0; }
    done
    return 1
}

# 加载配置（调用方通常已 source，这里做兜底）
if [ ! -f "${OPS_ROOT}/config.env" ]; then
    echo "缺少 ${OPS_ROOT}/config.env" >&2
    echo "请先执行：cp ${OPS_ROOT}/config.env.example ${OPS_ROOT}/config.env && chmod 600 ${OPS_ROOT}/config.env" >&2
    exit 1
fi
if [ -z "${SERVER_NAME:-}" ]; then
    # shellcheck disable=SC1090
    source "${OPS_ROOT}/config.env"
fi

STATE_DIR="${OPS_ROOT}/logs/.state"
mkdir -p "$STATE_DIR"

# ---- finding 输出 -----------------------------------------------------------
# 格式：LEVEL|KEY|TITLE|DETAIL|SUGGEST
# LEVEL: CRIT / WARN / INFO / OK
finding() {
    local level="$1" key="$2" title="$3" detail="${4:-}" suggest="${5:-}"
    # 去除换行与分隔符，保证单行输出
    detail="$(printf '%s' "$detail" | tr '\n|' '  ' | sed 's/  */ /g' | cut -c1-500)"
    suggest="$(printf '%s' "$suggest" | tr '\n|' '  ' | sed 's/  */ /g' | cut -c1-300)"
    printf '%s|%s|%s|%s|%s\n' "$level" "$key" "$title" "$detail" "$suggest"
}

# ---- 时间与数值 -------------------------------------------------------------
now_epoch() { date +%s; }
today()     { date "+%Y-%m-%d"; }

# 整数安全比较：ge_num A B  → A >= B 时返回 0
ge_num() { [ "$(printf '%s' "${1:-0}" | tr -dc '0-9')" -ge "$(printf '%s' "${2:-0}" | tr -dc '0-9')" ] 2>/dev/null; }

cmd_exists() { command -v "$1" >/dev/null 2>&1; }

# ---- ClamAV 托管判定 --------------------------------------------------------
# 背景：若主机已自带 ClamAV 更新器（Debian 的 clamav-freshclam 以 `freshclam -d`
# 常驻并每小时更新），则 ops-agent 不应再要求"安装 ClamAV"、也不应再自己更新病毒库
# ——重复更新只会撞上它的 /var/log/clamav/freshclam.log 文件锁（2026-12-11 实测）。
# 命中托管时，监控主体改为该 freshclam 进程本身：存活 + 最近一次更新结果 + 库年龄。
clamav_managed_pid() { pgrep -x freshclam 2>/dev/null | head -1; }

clamav_managed_by_system() {
    [ -n "$(clamav_managed_pid)" ] && return 0
    cmd_exists systemctl && systemctl is-active --quiet clamav-freshclam 2>/dev/null && return 0
    return 1
}


# ---- rkhunter 更新镜像 ------------------------------------------------------
# 背景：上游 mirrors.dat 目前只剩 rkhunter.sourceforge.net 一个镜像；该站不可达时
# `rkhunter --update` 会对 mirrors.dat/programs_bad.dat/backdoorports.dat/suspscan.dat
# 逐个下载失败并报 "Update failed"，巡检只能给一条 WARN，无法自愈（2026-12-11 实遇）。
# 做法：更新前先探测候选镜像（HTTP 200 且首行为 Version:xxxxxxxxxx），把可用镜像
# 按优先级写进 mirrors.dat，交给 rkhunter 自己的镜像轮换重试；主镜像不可用时切换并
# 记录日志；全部不可用则不动原文件、跳过本次更新（避免 4×N 次必然失败的下载）。
# 注意：镜像基址不能带结尾斜杠——rkhunter 用 egrep 正则解析该文件，结尾斜杠会失配。
rkhunter_db_dir()       { printf '%s' "${RKHUNTER_DB_DIR:-/var/lib/rkhunter/db}"; }
rkhunter_mirrors_file() { printf '%s/mirrors.dat' "$(rkhunter_db_dir)"; }

# 候选镜像（空格分隔，按优先级）；可在 config.env 用 RKHUNTER_MIRRORS 覆盖
rkhunter_mirror_candidates() {
    printf '%s' "${RKHUNTER_MIRRORS:-https://rkhunter.sourceforge.net http://rkhunter.sourceforge.net}"
}

# 探测单个镜像是否真的可用（200 且拿到合法的数据文件，排除 404 页面/拦截页）
rkhunter_mirror_ok() {
    local base="${1%/}" out code first
    [ -n "$base" ] || return 1
    out="$(curl --location --silent --show-error --max-time "${RKHUNTER_MIRROR_PROBE_TIMEOUT:-12}" \
        --write-out '\n%{http_code}' "${base}/1.4/programs_bad.dat" 2>/dev/null)" || return 1
    code="$(printf '%s' "$out" | tail -1 | tr -dc '0-9')"
    first="$(printf '%s' "$out" | head -1 | tr -d '\r')"
    [ "$code" = "200" ] || return 1
    printf '%s' "$first" | grep -qE '^Version:[0-9]{10}$'
}

# mirrors.dat 里已登记的镜像（按文件顺序）
rkhunter_listed_mirrors() {
    local f
    f="$(rkhunter_mirrors_file)"
    [ -f "$f" ] || return 0
    sed -nE 's/^(local|remote|mirror)=(https?:\/\/[^[:space:]]+)$/\2/p' "$f" | tr '\n' ' '
}

rkhunter_current_mirror() { rkhunter_listed_mirrors | awk '{print $1}'; }

# 写入镜像列表：沿用原 Version 行（否则会被判为过期、被上游列表覆盖掉自定义镜像），
# 只留一个滚动备份 mirrors.dat.bak.opsagent（回滚：cp 回去即可）
rkhunter_write_mirrors() {
    local f dir ver tmp url existed=0
    f="$(rkhunter_mirrors_file)"; dir="$(dirname "$f")"
    [ -d "$dir" ] || return 1
    [ "$#" -gt 0 ] || return 1
    [ -f "$f" ] && existed=1
    ver="$(sed -nE 's/^Version:([0-9]+)$/\1/p' "$f" 2>/dev/null | head -1)"
    ver="${ver:-2021020602}"
    tmp="$(mktemp)" || return 1
    {
        printf 'Version:%s\n' "$ver"
        for url in "$@"; do printf 'remote=%s\n' "${url%/}"; done
    } > "$tmp" || { rm -f "$tmp"; return 1; }
    [ "$existed" = 1 ] && cp -p "$f" "${f}.bak.opsagent"
    # 用重定向覆盖而非 mv，保留原文件的属主与权限位
    cat "$tmp" > "$f" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
    [ "$existed" = 1 ] || chmod 600 "$f"
    return 0
}

# 选择并应用可用镜像。返回 0 表示有可用镜像，并设置：
#   RK_MIRROR   选中的镜像（写入 mirrors.dat 的首条）
#   RK_HEALTHY  所有探测通过的镜像（按优先级，空格分隔）
#   RK_OLD      改写前的镜像（可能为空）
#   RK_SWITCHED 1 = 本次改写了 mirrors.dat
#   RK_PROBED   实际探测的候选数量
# 用法：rkhunter_ensure_mirror [排除的镜像]
rkhunter_ensure_mirror() {
    local exclude="${1:-}" url seen=" " healthy=""
    RK_MIRROR=""; RK_HEALTHY=""; RK_SWITCHED=0; RK_PROBED=0
    RK_OLD="$(rkhunter_current_mirror)"
    cmd_exists curl || return 1
    for url in $(rkhunter_mirror_candidates); do
        url="${url%/}"
        case " $seen " in *" $url "*) continue ;; esac
        [ -n "$exclude" ] && [ "$url" = "$exclude" ] && continue
        seen="$seen$url "
        RK_PROBED=$((RK_PROBED + 1))
        if rkhunter_mirror_ok "$url"; then
            healthy="${healthy:+$healthy }$url"
        fi
    done
    [ -n "$healthy" ] || return 1
    RK_HEALTHY="$healthy"
    RK_MIRROR="${healthy%% *}"
    # 首选镜像和当前登记的一致就不动文件，避免每次巡检都改写
    if [ "$RK_MIRROR" != "$RK_OLD" ]; then
        # shellcheck disable=SC2086
        rkhunter_write_mirrors $healthy && RK_SWITCHED=1
    fi
    return 0
}

# ---- 状态文件 ---------------------------------------------------------------
# 键值状态：state_kv_get KEY / state_kv_set KEY VALUE
state_kv_get() {
    local file="${STATE_DIR}/kv.tsv"
    [ -f "$file" ] || { echo ""; return; }
    awk -F'\t' -v k="$1" '$1==k{print $2; found=1} END{if(!found) print ""}' "$file"
}

state_kv_set() {
    local file="${STATE_DIR}/kv.tsv" key="$1" val="$2" tmp
    touch "$file"
    tmp="$(mktemp)"
    awk -F'\t' -v k="$key" '$1!=k' "$file" > "$tmp"
    printf '%s\t%s\n' "$key" "$val" >> "$tmp"
    mv "$tmp" "$file"
}

# 告警去重表：alert_state_get KEY → 上次发送的 epoch（无则 0）
alert_state_get() {
    local file="${STATE_DIR}/alerted.tsv"
    [ -f "$file" ] || { echo 0; return; }
    local v
    v="$(awk -F'\t' -v k="$1" '$1==k{print $2}' "$file" | tail -1)"
    echo "${v:-0}"
}

alert_state_set() {
    local file="${STATE_DIR}/alerted.tsv" key="$1" epoch="$2" level="$3" tmp
    touch "$file"
    tmp="$(mktemp)"
    awk -F'\t' -v k="$key" '$1!=k' "$file" > "$tmp"
    printf '%s\t%s\t%s\n' "$key" "$epoch" "$level" >> "$tmp"
    mv "$tmp" "$file"
}

# ---- 通用文本处理 -----------------------------------------------------------
# 安全计数：不产生 "0\n0"
count_lines() { grep -c . 2>/dev/null || true; }

# 取第一个数字（无则 0）
first_num() { grep -oE '[0-9]+' <<<"${1:-}" | head -1 | grep . || echo 0; }
