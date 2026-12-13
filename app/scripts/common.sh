#!/usr/bin/env bash
# Redis 应用公共函数库：路径、配置生成、进程识别与停止、端口探测、安装前数据快照。
#
# 由 cmd/main、install_callback、config_callback、upgrade_callback source。
# install_init / uninstall_init / upgrade_init 执行时 target 目录可能已不存在，
# 不能依赖本文件：那三个脚本各自内嵌了“识别本应用 redis-server 进程”的同一判据
# （应用专属包用户名下的 redis-server + pidfile 兜底）和同一套快照目录布局，修改时必须同步。

set -euo pipefail

APP_NAME="${TRIM_APPNAME:-fnredis}"
APP_BASE="/var/apps/${APP_NAME}"
APPDEST="${TRIM_APPDEST:-${APP_BASE}/target}"
PKGVAR="${TRIM_PKGVAR:-/vol2/@appdata/${APP_NAME}}"
PKGETC="${TRIM_PKGETC:-/vol2/@appconf/${APP_NAME}}"

REDIS_BIN="${APPDEST}/redis/redis-server"
REDIS_CLI="${APPDEST}/redis/redis-cli"
LIB_DIR="${APPDEST}/lib"
CONF="${PKGVAR}/redis.conf"             # 托管配置：端口、密码、内存上限的唯一来源
DATA_DIR="${PKGVAR}/data"
PID_FILE="${PKGVAR}/run/redis.pid"
LOG_DIR="${PKGVAR}/logs"
LOG_FILE="${LOG_DIR}/app.log"           # 应用生命周期日志（安装、启停、设置变更）
LAUNCHER_LOG="${LOG_DIR}/launcher.log"  # redis-server 启动器的输出
ERR_LOG="${LOG_DIR}/redis.log"          # redis-server 自身日志

# 默认内存上限（MB）
DEFAULT_MAXMEMORY_MB=512

umask 027

# 以 root 手工执行时降权到应用用户，行为与飞牛调用（run-as=package）完全一致：
# 否则数据与配置会被写成 root 属主，应用用户之后反而无法启动。
if [[ "$(id -u)" == "0" ]]; then
    _run_user="${TRIM_USERNAME:-$(stat -c '%U' "$PKGVAR" 2>/dev/null || true)}"
    _run_user="${_run_user:-fnredis}"
    if [[ "$_run_user" != "root" ]] && id "$_run_user" >/dev/null 2>&1; then
        _run_home="$(getent passwd "$_run_user" 2>/dev/null | cut -d: -f6 || true)"
        if [[ -z "$_run_home" || ! -d "$_run_home" ]]; then
            _run_home="$PKGVAR"
        fi
        exec runuser -u "$_run_user" -- env HOME="$_run_home" bash "${BASH_SOURCE[1]}" "$@"
    fi
fi

is_uint() {
    [[ "${1:-}" =~ ^[0-9]+$ ]]
}

# 合法密码：字母、数字、下划线、连字符，至少 8 位。
# # $ 空格 引号等字符会被飞牛安装器截断，或破坏 redis.conf 的指令解析，直接拒绝。
is_valid_password() {
    [[ "${1:-}" =~ ^[A-Za-z0-9_-]{8,}$ ]]
}

log_msg() {
    mkdir -p "$LOG_DIR" 2>/dev/null || true
    printf '%s - %s\n' "$(date '+%F %T')" "$1" >> "$LOG_FILE" 2>/dev/null || true
}

# 失败信息写入飞牛指定的临时文件（安装/设置失败弹窗显示其内容），记录日志并退出。
fail() {
    log_msg "ERROR: $1"
    printf '%s\n' "$1" > "${TRIM_TEMP_LOGFILE:-/dev/null}" 2>/dev/null || true
    printf '%s\n' "$1" >&2
    exit 1
}

# ---- 进程 ----
# 本应用 redis-server 进程的属主 uid：以应用用户身份运行时就是自己；数据卷属主即应用专属的包用户。
redis_owner() {
    if [[ "$(id -u)" == "0" ]]; then
        stat -c '%u' "$PKGVAR" 2>/dev/null || true
    else
        id -u
    fi
}

# 本应用全部 redis-server 进程的 pid（每行一个，可能有重复）。
# 判据一：以应用专属包用户身份运行的 redis-server——该用户只服务于本应用，
#        宿主机上其他应用或容器的 redis 要么是别的用户、要么是 root，都不会被误认。
# 判据二：pidfile 里记录的进程（确认进程名确实是 redis-server 才算）。
# 不能用 /proc/<pid>/exe：它受 ptrace 权限控制，以应用用户身份读自己进程的 exe 链接会被拒绝。
redis_pids() {
    local owner pid
    owner="$(redis_owner)"
    if [[ -n "$owner" && "$owner" != "0" ]]; then
        pgrep -u "$owner" -x redis-server 2>/dev/null || true
    fi
    pid="$(head -n 1 "$PID_FILE" 2>/dev/null | tr -cd '0-9' || true)"
    if [[ -n "$pid" ]] && [[ "$(cat "/proc/${pid}/comm" 2>/dev/null || true)" == "redis-server" ]]; then
        printf '%s\n' "$pid"
    fi
}

is_running() {
    [[ -n "$(redis_pids)" ]]
}

# 结束本应用全部 redis-server 进程并确认退出。参数：$1 强杀前等待秒数
# SIGTERM 等同 SHUTDOWN：Redis 先按 save 规则落盘 RDB 再退出。
stop_redis() {
    local timeout="${1:-30}" i=0
    [[ -n "$(redis_pids)" ]] || return 0
    redis_pids | xargs -r kill 2>/dev/null || true
    while (( i < timeout )) && is_running; do
        sleep 1
        i=$((i + 1))
    done
    if is_running; then
        log_msg "Redis 未在 ${timeout} 秒内退出，强制结束"
        redis_pids | xargs -r kill -9 2>/dev/null || true
        sleep 1
    fi
    rm -f "$PID_FILE" 2>/dev/null || true
    ! is_running
}

# ---- 配置 ----

# 读取托管配置里一条指令的值（如 port / requirepass / maxmemory）。没有则返回空串，退出码恒为 0：
# 本库处于 set -e -o pipefail 之下，命令替换若把 sed 的非零退出码带出来，调用方会无提示地退出。
conf_get() {
    local value=""
    if [[ -f "$CONF" ]]; then
        value="$({ sed -n "s/^[[:space:]]*$1[[:space:]]\\{1,\\}//p" "$CONF" 2>/dev/null || true; } | head -n 1)"
    fi
    printf '%s' "$value"
}

# 把托管配置里的端口、密码、内存上限读入 REDIS_PORT / REDIS_PASSWORD / REDIS_MAXMEMORY_MB
load_conf() {
    REDIS_PORT="$(conf_get port)"
    REDIS_PORT="${REDIS_PORT:-16379}"
    REDIS_PASSWORD="$(conf_get requirepass)"
    REDIS_MAXMEMORY_MB="$(conf_get maxmemory)"
    REDIS_MAXMEMORY_MB="${REDIS_MAXMEMORY_MB%mb}"
    REDIS_MAXMEMORY_MB="${REDIS_MAXMEMORY_MB:-$DEFAULT_MAXMEMORY_MB}"
}

port_in_use() {
    [[ -n "$(ss -Hltn 2>/dev/null | awk -v p=":${REDIS_PORT:-16379}" '$4 ~ p"$"' || true)" ]]
}

# 用托管配置里的端口与密码执行一条 redis-cli 命令（输出与退出码原样返回，告警不显示）
redis_cli() {
    env LD_LIBRARY_PATH="${LIB_DIR}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" \
        "$REDIS_CLI" -h 127.0.0.1 -p "$REDIS_PORT" --no-auth-warning -a "$REDIS_PASSWORD" "$@" 2>/dev/null
}

ping_ok() {
    [[ -n "$REDIS_PASSWORD" ]] && redis_cli PING 2>/dev/null | grep -q PONG
}

# 生成托管配置。参数：$1 端口 $2 密码 $3 内存上限 MB
write_conf() {
    local port="$1" password="$2" maxmem_mb="$3"
    mkdir -p "$DATA_DIR" "$LOG_DIR" "${PKGVAR}/run"
    cat > "${CONF}.tmp" <<EOF
# 本文件由飞牛 fnOS 应用 ${APP_NAME} 自动生成，配置变更时会被整份重写。
bind 127.0.0.1
port ${port}
requirepass ${password}
dir ${DATA_DIR}
dbfilename dump.rdb
# 持久化：RDB 快照。除下面的 save 规则外，正常停止（SIGTERM，即 SHUTDOWN）时也会先落盘再退出
appendonly no
save 900 1
save 300 10
save 60 10000
stop-writes-on-bgsave-error yes
# 内存上限与淘汰策略：noeviction = 写满时返回错误，而不是悄悄删掉 key。
# 本实例承载 WeKnora 的任务队列，静默淘汰可能丢任务，宁可让写入报错。
maxmemory ${maxmem_mb}mb
maxmemory-policy noeviction
daemonize yes
pidfile ${PID_FILE}
logfile ${ERR_LOG}
EOF
    mv -f "${CONF}.tmp" "$CONF"
}

# ---- 安装前数据快照 ----
# 飞牛在任何一次安装失败（包括 install_init 的参数校验失败）后都会回滚并清空应用数据卷，
# 卸载时选择保留的数据也一起被清掉；共享目录不受影响。因此 install_init / upgrade_init
# 在动任何东西之前，先把数据目录 reflink 克隆到共享目录；数据卷被清空后，
# install_callback 发现数据目录为空，就从这里认领回来。
# 快照目录布局：backup/pre-install/{data/,redis.conf}

snapshot_dir() {
    local root
    root="$(dirname "$(dirname "$PKGVAR")")"   # /vol2/@appdata/<app> -> /vol2
    printf '%s/@appshare/%s/backup/pre-install\n' "$root" "$APP_NAME"
}

data_initialized() {
    [[ -n "$(ls -A "$DATA_DIR" 2>/dev/null || true)" ]]
}

# 把安装前快照认领回数据目录。只在数据目录为空时生效，没有快照返回 1。
adopt_snapshot() {
    local snap
    data_initialized && return 1
    snap="$(snapshot_dir)"
    [[ -d "${snap}/data" ]] || return 1
    mkdir -p "$PKGVAR"
    rm -rf "$DATA_DIR"
    if ! cp -a --reflink=auto "${snap}/data" "$DATA_DIR"; then
        rm -rf "$DATA_DIR"
        mkdir -p "$DATA_DIR"
        return 1
    fi
    if [[ -f "${snap}/redis.conf" ]]; then
        cp -a --reflink=auto "${snap}/redis.conf" "$CONF" 2>/dev/null || true
    fi
    log_msg "数据卷为空，已从安装前快照恢复数据：${snap}"
}

# 安装成功后快照即完成使命，删除；避免日后用户选择清空数据时被旧快照“复活”。
drop_snapshot() {
    rm -rf "$(snapshot_dir)" 2>/dev/null || true
}
