#!/system/bin/sh
# ============================================================
# 鲸潮 Tidal 看门狗
# ============================================================
# 为什么需要它：Magisk / KSU 的 service.sh 由 magiskd 在 late_start 阶段执行一次，
# 之后没有任何东西负责"进程还活着吗"。只要主进程被 OOM 杀掉、被系统管家清掉、
# 或者自己因为某个节点读写异常退出，模块就会从那一刻起彻底静默 —— 用户在界面上
# 看着配置都在，实际一个优化项都没在跑，这就是"装了跟没装一样"的根因。
#
# 本脚本是一个独立的小循环，除 sleep + 读 /proc 之外什么都不做（30 秒一轮，
# 单轮开销不到 1ms），专门盯着主进程。

MODDIR=${0%/*}
RUN="$MODDIR/run"
LOG="$MODDIR/tidal.log"

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG" 2>/dev/null; }

alive() {
    [ -n "$1" ] || return 1
    [ -r "/proc/$1/cmdline" ] || return 1
    grep -qa "whale_tidal/service.sh" "/proc/$1/cmdline" 2>/dev/null
}

mkdir -p "$RUN"

# 单实例：扫 /proc 找所有在跑的 watchdog.sh，不只信 pid 文件
# （pid 文件会被后起的实例覆盖，v1.45 实测出现过两个 watchdog 并存）
for _pd in /proc/[0-9]*; do
    [ -r "$_pd/cmdline" ] || continue
    _pp=${_pd#/proc/}
    [ "$_pp" = "$$" ] && continue
    if grep -qa "whale_tidal/watchdog.sh" "$_pd/cmdline" 2>/dev/null; then
        exit 0
    fi
done

_self=$(cat "$RUN/watchdog.pid" 2>/dev/null)
if [ -n "$_self" ] && [ "$_self" != "$$" ] && [ -r "/proc/$_self/cmdline" ] \
   && grep -qa "watchdog.sh" "/proc/$_self/cmdline" 2>/dev/null; then
    exit 0
fi
echo $$ > "$RUN/watchdog.pid"

log "看门狗启动 (pid $$)"

# 连续拉起失败计数，防止某个必然失败的循环把日志刷爆
_fail=0

while true; do
    sleep 30

    _m=$(cat "$RUN/main.pid" 2>/dev/null)
    if alive "$_m"; then
        _fail=0
        continue
    fi

    # 主进程不在了：先给它 2 秒，可能是正常重启的中间态
    sleep 2
    _m=$(cat "$RUN/main.pid" 2>/dev/null)
    if alive "$_m"; then
        continue
    fi

    _fail=$((_fail + 1))
    if [ "$_fail" -gt 20 ]; then
        log "看门狗：连续 $_fail 次拉起失败，暂停 5 分钟再试（查 tidal.log 里的启动报错）"
        sleep 300
        _fail=0
        continue
    fi

    log "看门狗：主进程 ${_m:-?} 已不存在，重新拉起 service.sh（第 $_fail 次）"
    setsid sh "$MODDIR/service.sh" >/dev/null 2>&1 &
    sleep 8
done
