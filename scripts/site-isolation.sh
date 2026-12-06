#!/usr/bin/env bash
# ============================================================================
# site-isolation.sh  —— 可选运维工具：把站点迁移到“独立 Unix 用户 + 独立 PHP-FPM 池”
#
# ⚠️ 这是【手动运维工具】，会修改生产配置（用户 / 权限 / php-fpm 池 / nginx 接线）。
#    它不属于只读巡检 agent，不会被 agent.sh 或 cron 自动调用；
#    必须由运维人员手动执行，且默认 DRY-RUN，确认后加 --apply。
#
# 作用：
#   - 每站一个独立 Unix 用户 + 独立 php-fpm pool + 独立 socket；
#   - 代码只读；仅运行目录（storage / runtime / bootstrap-cache / public-uploads）可写；
#   - .env 仅本站用户可读（切断跨站读取）；
#   - 可选把 nginx worker 切成独立用户（--with-nginx-user，一次性、幂等）。
#
# 自动识别：
#   Laravel : storage/、bootstrap/cache/、public/uploads(如存在)
#   Yii2    : frontend/runtime、backend/runtime、console/runtime、*/web/assets
#   静态站（vhost 无 fastcgi_pass）自动跳过。
#   新池 socket 属主自动对齐当前 nginx worker 用户（www 或 nginx）。
#
# 用法（在服务器上以 root 执行；详见 docs/site-isolation.md）：
#   bash scripts/site-isolation.sh --site <域名>                          # dry-run 查看计划
#   bash scripts/site-isolation.sh --site <域名> --apply                  # 执行单站迁移
#   bash scripts/site-isolation.sh --site <域名> --apply --with-nginx-user   # 一次性切 nginx 用户
#   bash scripts/site-isolation.sh --rollback /root/site-migrate-<域名>-<ts>
#
# 可选：--root /path 覆盖站点根；--user site_xxx 覆盖用户名。
# 适用：Debian 13 + 自编译 nginx(/usr/local/nginx) + php8.4-fpm(/etc/php/8.4/fpm)。
# ============================================================================
set -euo pipefail

# ---------- 默认值 / 目标 ----------
NGINX_USER_TARGET="nginx"           # 全局切换时目标 nginx worker 用户
NGINX_CONF="/usr/local/nginx/conf/nginx.conf"
NGINX_BIN="/usr/sbin/nginx"
FPM_POOL_DIR="/etc/php/8.4/fpm/pool.d"
SHARED_POOL="${FPM_POOL_DIR}/lnmp.conf"
NGINX_TEMP_DIRS=(/var/lib/nginx/body /var/lib/nginx/fastcgi /var/lib/nginx/proxy /var/lib/nginx/scgi /var/lib/nginx/uwsgi)

SITE=""
SITE_ROOT=""
SITE_USER=""
SITE_GROUP=""
VHOST=""
POOL=""
SOCK=""
SOCK_OWNER=""          # 由当前 nginx worker 用户推导

DRY_RUN=1
WITH_NGINX=0
ACTION="apply"
ROLLBACK_DIR=""
TS="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR=""

# ---------- 输出/执行封装 ----------
c_red=$'\e[31m'; c_grn=$'\e[32m'; c_yel=$'\e[33m'; c_cyn=$'\e[36m'; c_off=$'\e[0m'
log(){ printf '%s[ info ]%s %s\n' "$c_cyn" "$c_off" "$*"; }
warn(){ printf '%s[warn ]%s %s\n' "$c_yel" "$c_off" "$*"; }
die(){ printf '%s[fatal]%s %s\n' "$c_red" "$c_off" "$*" >&2; exit 1; }
run(){ if [[ $DRY_RUN -eq 1 ]]; then printf '%s[dry-run]%s %s\n' "$c_yel" "$c_off" "$*"; else printf '%s[ exec ]%s %s\n' "$c_grn" "$c_off" "$*"; eval "$@"; fi; }
backup_file(){ local f="$1"; [[ -f "$f" ]] || return 0; [[ $DRY_RUN -eq 0 ]] || return 0; mkdir -p "$BACKUP_DIR"; local d="${BACKUP_DIR}/$(echo "$f" | sed 's#/#__#g')"; cp -a "$f" "$d"; log "备份 $f -> $d"; }
require_root(){ [[ "$(id -u)" -eq 0 ]] || die "必须以 root 运行"; }

usage(){ sed -n '2,34p' "$0"; }

# ---------- 参数解析 ----------
args=("$@")
for ((i=0;i<${#args[@]};i++)); do
  a="${args[$i]}"
  case "$a" in
    --site)            SITE="${args[$((i+1))]:-}" ;;
    --site=*)          SITE="${a#*=}" ;;
    --root)            SITE_ROOT="${args[$((i+1))]:-}" ;;
    --root=*)          SITE_ROOT="${a#*=}" ;;
    --user)            SITE_USER="${args[$((i+1))]:-}" ;;
    --user=*)          SITE_USER="${a#*=}" ;;
    --apply)           DRY_RUN=0 ;;
    --dry-run)         DRY_RUN=1 ;;
    --with-nginx-user) WITH_NGINX=1 ;;
    --rollback)        ACTION="rollback"; ROLLBACK_DIR="${args[$((i+1))]:-}" ;;
    --rollback=*)      ACTION="rollback"; ROLLBACK_DIR="${a#*=}" ;;
    -h|--help)         usage; exit 0 ;;
  esac
done

# ---------- 推导 ----------
derive() {
  [[ -n "$SITE" ]] || die "缺少 --site <域名>（或使用 --rollback）"
  local slug; slug="$(echo "$SITE" | sed -E 's/\..*$//' | tr 'A-Z' 'a-z' | sed -E 's/[^a-z0-9]+/_/g')"
  [[ -n "$SITE_ROOT" ]] || SITE_ROOT="/home/wwwroot/${SITE}"
  [[ -n "$SITE_USER" ]] || SITE_USER="site_${slug}"
  SITE_GROUP="$SITE_USER"
  VHOST="/usr/local/nginx/conf/vhost/${SITE}.conf"
  SOCK="/run/php/php8.4-${slug}.sock"
  POOL="${FPM_POOL_DIR}/site_${slug}.conf"
}

# 当前 nginx worker 用户（socket 属主必须与之相同，nginx 才能连）
current_nginx_user(){ awk '/^[[:space:]]*user[[:space:]]/{print $2; exit}' "$NGINX_CONF"; }

# vhost 里当前的 unix socket
current_vhost_sock(){ grep -oE 'unix:[^; ]+' "$VHOST" 2>/dev/null | head -1 | sed 's/^unix://'; }

# 框架可写目录探测
detect_writable() {
  WRITABLE=()
  if [ -d "$SITE_ROOT/storage" ]; then WRITABLE+=("$SITE_ROOT/storage"); fi
  if [ -d "$SITE_ROOT/bootstrap/cache" ]; then WRITABLE+=("$SITE_ROOT/bootstrap/cache"); fi
  if [ -d "$SITE_ROOT/public/uploads" ]; then WRITABLE+=("$SITE_ROOT/public/uploads"); fi
  local d
  for d in frontend/runtime backend/runtime console/runtime api/runtime; do
    if [ -d "$SITE_ROOT/$d" ]; then WRITABLE+=("$SITE_ROOT/$d"); fi
  done
  for d in frontend/web/assets backend/web/assets api/web/assets; do
    if [ -d "$SITE_ROOT/$d" ]; then WRITABLE+=("$SITE_ROOT/$d"); fi
  done
}

# ============================================================================
# 回滚
# ============================================================================
do_rollback() {
  require_root
  [[ -n "$ROLLBACK_DIR" && -d "$ROLLBACK_DIR" ]] || die "回滚目录无效：$ROLLBACK_DIR"
  [[ -f "$ROLLBACK_DIR/meta.env" ]] || die "回滚目录缺少 meta.env"
  # shellcheck disable=SC1090
  source "$ROLLBACK_DIR/meta.env"
  log "回滚站点 $SITE（root=$SITE_ROOT, pool=$POOL, vhost=$VHOST）"
  if [[ -f "$POOL" ]]; then run "rm -f '$POOL'"; fi
  local f src
  for f in "$NGINX_CONF" "$VHOST" "$SHARED_POOL"; do
    src="${ROLLBACK_DIR}/$(echo "$f" | sed 's#/#__#g')"
    if [[ -f "$src" ]]; then run "cp -a '$src' '$f'"; fi
  done
  if [[ -f "$ROLLBACK_DIR/perms-before.txt" ]]; then
    warn "恢复属主/权限（按快照）"
    if [[ $DRY_RUN -eq 0 ]]; then
      while read -r mode owner group path; do [[ -e "$path" ]] || continue; chown "$owner:$group" "$path" 2>/dev/null || true; chmod "$mode" "$path" 2>/dev/null || true; done < "$ROLLBACK_DIR/perms-before.txt"
    fi
  fi
  run "php-fpm8.4 -t"
  run "systemctl restart php8.4-fpm"     # socket 属主回退需重建
  run "$NGINX_BIN -t -c '$NGINX_CONF'"
  run "systemctl restart nginx"
  warn "如需删用户：userdel '$SITE_USER' 2>/dev/null; groupdel '$SITE_GROUP' 2>/dev/null"
  log "回滚完成，请人工验收。"
}

# ============================================================================
# 预检
# ============================================================================
preflight() {
  require_root
  derive
  log "站点=$SITE | root=$SITE_ROOT | user=$SITE_USER | pool=$POOL | sock=$SOCK"
  log "模式=$([[ $DRY_RUN -eq 1 ]] && echo DRY-RUN || echo APPLY) | nginx-user切换=$([[ $WITH_NGINX -eq 1 ]] && echo YES || echo NO) | 当前nginx worker=$(current_nginx_user)"
  [[ -d "$SITE_ROOT" ]] || die "站点根不存在：$SITE_ROOT"
  [[ -f "$VHOST" ]] || die "vhost 不存在：$VHOST"
  [[ -f "$NGINX_CONF" ]] || die "nginx.conf 不存在"
  command -v php-fpm8.4 >/dev/null || die "缺少 php-fpm8.4"
  "$NGINX_BIN" -t -c "$NGINX_CONF" >/dev/null 2>&1 || die "当前 nginx 配置已异常，先修好"
  if ! grep -q 'fastcgi_pass' "$VHOST"; then
    warn "vhost 无 fastcgi_pass → 静态站/无 PHP，跳过迁移。"; exit 0
  fi
  detect_writable
  if [[ ${#WRITABLE[@]} -eq 0 ]]; then warn "未识别到常规可写目录，请人工确认框架写路径！"; else log "可写目录：${WRITABLE[*]}"; fi
  log "vhost 当前 socket：$(current_vhost_sock)"
  SOCK_OWNER="$(current_nginx_user)"
  if getent passwd "$SITE_USER" >/dev/null; then warn "用户 $SITE_USER 已存在（将复用）"; fi
  if [[ -f "$POOL" ]]; then warn "池文件已存在，将被覆盖（旧文件会备份）"; fi
}

# ============================================================================
# 阶段A：全局 nginx worker 用户切换（幂等）
# ============================================================================
apply_nginx_user_switch() {
  local cur; cur="$(current_nginx_user)"
  if [[ "$cur" == "$NGINX_USER_TARGET" ]]; then
    log "nginx worker 已是 '$cur'，跳过全局切换"; return 0
  fi
  log "=== 阶段A（全局）：nginx worker '$cur' -> '$NGINX_USER_TARGET' ==="
  getent group "$NGINX_USER_TARGET" >/dev/null || run "groupadd --system '$NGINX_USER_TARGET'"
  getent passwd "$NGINX_USER_TARGET" >/dev/null || run "useradd --system --no-create-home --shell /usr/sbin/nologin -g '$NGINX_USER_TARGET' '$NGINX_USER_TARGET'"
  backup_file "$NGINX_CONF"
  run "sed -i -E 's/^([[:space:]]*)user[[:space:]]+[^;]+;/\\1user ${NGINX_USER_TARGET} ${NGINX_USER_TARGET};/' '$NGINX_CONF'"
  local d
  for d in "${NGINX_TEMP_DIRS[@]}"; do if [[ -d "$d" ]]; then run "chown -R ${NGINX_USER_TARGET}:${NGINX_USER_TARGET} '$d' && chmod 700 '$d'"; fi; done
  if [[ -f "$SHARED_POOL" ]] && grep -qE '^[[:space:]]*listen\.(owner|group)[[:space:]]*=[[:space:]]*www' "$SHARED_POOL"; then
    backup_file "$SHARED_POOL"
    run "sed -i -E 's/^([[:space:]]*listen\.owner[[:space:]]*=[[:space:]]*)www/\\1${NGINX_USER_TARGET}/; s/^([[:space:]]*listen\.group[[:space:]]*=[[:space:]]*)www/\\1${NGINX_USER_TARGET}/' '$SHARED_POOL'"
  fi
  NGINX_USER_CHANGED=1
}

# ============================================================================
# 阶段B：站点用户 / 权限 / pool / vhost
# ============================================================================
ensure_site_user(){
  getent group "$SITE_GROUP" >/dev/null || run "groupadd --system '$SITE_GROUP'"
  getent passwd "$SITE_USER" >/dev/null || run "useradd --system --no-create-home --shell /usr/sbin/nologin -g '$SITE_GROUP' '$SITE_USER'"
}
snapshot_perms(){
  if [[ $DRY_RUN -eq 0 ]]; then
    mkdir -p "$BACKUP_DIR"; find "$SITE_ROOT" -printf '%m %u %g %p\n' > "$BACKUP_DIR/perms-before.txt"
    log "权限快照：$BACKUP_DIR/perms-before.txt ($(wc -l < "$BACKUP_DIR/perms-before.txt") 条)"
  else log "[dry-run] 将生成权限快照"; fi
}
apply_ownership(){
  log "=== 属主/权限 ==="
  run "chown -R root:${SITE_GROUP} '$SITE_ROOT'"
  run "chown -R root:root '$SITE_ROOT/.git'"
  local d
  for d in "${WRITABLE[@]}"; do
    run "chown -R ${SITE_USER}:${SITE_GROUP} '$d'"
    run "find '$d' -type d -exec chmod 775 {} +"
    run "find '$d' -type f -exec chmod 664 {} +"
  done
  if [[ -f "$SITE_ROOT/.env" ]]; then run "chown root:${SITE_GROUP} '$SITE_ROOT/.env'"; run "chmod 640 '$SITE_ROOT/.env'"; fi
}
write_pool(){
  log "=== 写 FPM 池 $POOL ==="
  backup_file "$POOL"
  local owner="${SOCK_OWNER}"
  if [[ $DRY_RUN -eq 1 ]]; then log "[dry-run] 将写 $POOL (user=$SITE_USER, listen=$SOCK, listen.owner=$owner)"; return 0; fi
  cat > "$POOL" <<EOF
[${SITE_USER}]
; ${SITE} 独立池（migrate-site-dedicated.sh 生成）
user = ${SITE_USER}
group = ${SITE_GROUP}
listen = ${SOCK}
listen.owner = ${owner}
listen.group = ${owner}
listen.mode = 0660
pm = ondemand
pm.max_children = 8
pm.process_idle_timeout = 10s
pm.max_requests = 500
chdir = ${SITE_ROOT}
catch_workers_output = yes
security.limit_extensions = .php .phar
EOF
  chmod 644 "$POOL"; log "已写 $POOL"
}
patch_vhost(){
  log "=== vhost fastcgi_pass -> $SOCK ==="
  local cur; cur="$(current_vhost_sock)"
  if [[ "$cur" == "$SOCK" ]]; then warn "vhost 已指向新 socket，跳过"; return 0; fi
  [[ -n "$cur" ]] || die "未能从 vhost 解析出当前 socket"
  backup_file "$VHOST"
  run "sed -i 's#unix:${cur};#unix:${SOCK};#g' '$VHOST'"
  if [[ $DRY_RUN -eq 0 ]]; then grep -q "unix:${SOCK}" "$VHOST" || die "替换失败，请人工检查 vhost"; fi
}
reload_services(){
  log "=== 语法检查 + 重载 ==="
  run "php-fpm8.4 -t"
  if [[ $WITH_NGINX -eq 1 ]]; then run "systemctl restart php8.4-fpm"; else run "systemctl reload php8.4-fpm"; fi
  run "$NGINX_BIN -t -c '$NGINX_CONF'"
  if [[ "${NGINX_USER_CHANGED:-0}" -eq 1 ]]; then run "systemctl restart nginx"; else run "systemctl reload nginx"; fi
}
verify(){
  log "=== 验证命令 ==="
  cat <<EOF
  ps -eo user,args | grep 'php-fpm: pool ${SITE_USER}' | grep -v grep
  ls -l ${SOCK}
  sudo -u ${SITE_USER} test -w ${WRITABLE[0]:-${SITE_ROOT}/storage} && echo 'writable OK'
  curl -sk -o /dev/null -w '%{http_code}\n' -H 'Host: ${SITE}' https://127.0.0.1/
  git -C ${SITE_ROOT} status --porcelain | wc -l
EOF
}

# ============================================================================
# 主流程
# ============================================================================
main(){
  require_root
  if [[ "$ACTION" == "rollback" ]]; then do_rollback; exit 0; fi
  NGINX_USER_CHANGED=0
  preflight
  BACKUP_DIR="/root/site-migrate-${SITE}-${TS}"
  if [[ $DRY_RUN -eq 0 ]]; then mkdir -p "$BACKUP_DIR"; cat > "$BACKUP_DIR/meta.env" <<EOF
SITE="$SITE"
SITE_ROOT="$SITE_ROOT"
SITE_USER="$SITE_USER"
SITE_GROUP="$SITE_GROUP"
VHOST="$VHOST"
POOL="$POOL"
SOCK="$SOCK"
WITH_NGINX=$WITH_NGINX
EOF
    log "备份目录：$BACKUP_DIR"
  else log "[dry-run] 备份目录：$BACKUP_DIR"; fi

  if [[ $WITH_NGINX -eq 1 ]]; then apply_nginx_user_switch; else log "跳过阶段A（如需切到独立 nginx 用户加 --with-nginx-user）"; fi
  ensure_site_user
  snapshot_perms
  apply_ownership
  write_pool
  patch_vhost
  reload_services
  verify

  if [[ $DRY_RUN -eq 1 ]]; then warn "DRY-RUN 结束，未做修改。确认后加 --apply。"; else log "完成。回滚：bash $0 --rollback $BACKUP_DIR"; fi
}

main "$@"
