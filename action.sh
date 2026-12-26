#!/system/bin/sh
# 应用配置（WebUI 保存后调用，也可在 KSU 管理器点模块按钮）
#
# v1.17 起不再 fork 任何守卫：模块只有一个常驻进程 service.sh。
# 本脚本写完参数后 touch run/reload，常驻进程下一轮（≤5 秒）自己重读 config.conf，
# 不重启进程、不中断调度。只有常驻进程不在时才重新拉起它。

MODDIR=${0%/*}
CONF="$MODDIR/config.conf"
LOG="$MODDIR/tidal.log"
RUN="$MODDIR/run"
PIDF="$RUN/service.pid"

[ -f "$CONF" ] && . "$CONF"

: ${SHARES_TOP:=2048}
: ${SHARES_BG:=128}
: ${SHARES_BG_GROUP:=64}
: ${UCLAMP_TOP:=25}
: ${UCLAMP_FG:=15}

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG" 2>/dev/null; }

mkdir -p "$RUN"

# 启动时锁到过的残留状态先清掉（避免保存后仍处在上次的紧张态）
rm -f "$RUN/guard_restart" 2>/dev/null

# 重新应用前台优先参数（WebUI 可能改过权重/保底）
# 注意：这里不写 CPU 频率。频率归 Scene / 系统调度器管，
#       否则每次保存系统配置都会把用户在 Scene 里调好的频率打回硬编码预设。
echo $SHARES_TOP > /dev/cpuctl/top-app/cpu.shares 2>/dev/null
echo $SHARES_BG  > /dev/cpuctl/background/cpu.shares 2>/dev/null
echo $SHARES_BG_GROUP > /dev/cpuctl/bg/cpu.shares 2>/dev/null
echo $SHARES_BG_GROUP > /dev/cpuctl/system-background/cpu.shares 2>/dev/null
echo $UCLAMP_TOP > /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null
echo 1 > /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 2>/dev/null
echo $UCLAMP_FG > /dev/cpuctl/foreground/cpu.uclamp.min 2>/dev/null

sh "$MODDIR/apply_sys.sh"

# 通知常驻进程重读配置（主循环每 5 秒检查一次）
touch "$RUN/reload" 2>/dev/null

# 等常驻进程把标志消费掉（最多 6 秒）
_i=0
while [ $_i -lt 12 ]; do
    [ -f "$RUN/reload" ] || break
    sleep 0.5
    _i=$((_i + 1))
done

# 常驻进程不在（首次安装/被手动杀）就拉起来
# 存活判定不能只用 kill -0：pid 会被复用，旧 pid 落在别的进程上时
# kill -0 照样成功，于是这里会以为服务还在，永远不再拉起。
_p=$(cat "$PIDF" 2>/dev/null)
alive=0
if [ -n "$_p" ] && [ -r "/proc/$_p/cmdline" ] && \
   grep -qa "service.sh" "/proc/$_p/cmdline" 2>/dev/null; then
    alive=1
fi
if [ "$alive" = "0" ]; then
    rm -f "$RUN/reload" "$PIDF" 2>/dev/null
    nohup sh "$MODDIR/service.sh" >/dev/null 2>&1 &
    log "常驻进程不在，已重新拉起 service.sh"
    echo "参数已应用；常驻进程已重新启动"
    exit 0
fi

log "参数已应用（常驻进程 ${_p} 已重读配置）"
echo "参数已应用（立即生效，无需重启）"
