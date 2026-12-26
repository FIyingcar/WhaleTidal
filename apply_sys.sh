#!/system/bin/sh
# 应用系统服务级设置（horae / WiFi / 游戏模式 / 内核参数 / 温控 / 后台治理）
# 由 service.sh（开机）和 action.sh（WebUI 保存）调用
# 用法: apply_sys.sh          正常应用全部配置
#       apply_sys.sh pregame  游戏前一次性清理（drop_caches+碎片整理+fstrim）
#
# 机型适配：SoC 为 MT6835（OPPO PKD130）时直接套用预调值；
#          其他机型自动计算（cpuset 小核范围 / GPU 温控点通配），不适用项自动跳过。
#          测试异机型路径: PG_FORCE_ADAPT=1 sh apply_sys.sh

MODDIR=${0%/*}
CONF="$MODDIR/config.conf"
LOG="$MODDIR/tidal.log"

[ -f "$CONF" ] && . "$CONF"

: ${HORAE_DISABLE:=1}
: ${WIFI_SCAN_DISABLE:=1}
: ${WIFI_POWER_SAVE:=1}
: ${WIFI_SLEEP_FOLLOW_SCREEN:=1}
: ${GAME_MODE_PERF:=}
: ${GAME_FPS:=}
: ${GAME_DOWNSCALE:=}
: ${GAME_RULES:=}
: ${MAX_CACHED_PROCESSES:=16}
: ${BG_RESTRICT_PKGS:=}
: ${CPUSET_BG_WIDE:=1}
: ${CPUIDLE_TEO:=1}
: ${RT_UNLIMITED:=1}
: ${MAX_MAP_COUNT:=131072}
: ${F2FS_IDLE_GC:=1}
: ${THERMAL_GPU_TRIP_C:=90}
# 原 Scene 附加优化项（0 = 不修改）
: ${BG_UCLAMP_MAX:=25}
: ${BG_GROUP_UCLAMP_MAX:=20}
: ${SCHED_CHILD_RUNS_FIRST:=1}
: ${DIRTY_RATIO:=10}
: ${WATERMARK_SCALE:=100}
: ${COMPACTION_PROACTIVENESS:=40}
: ${READ_AHEAD_KB:=1024}
: ${NR_REQUESTS:=256}

log() { echo "[$(date '+%m-%d %H:%M:%S')] [sys] $*" >> "$LOG" 2>/dev/null; }

# ---------- 机型检测 ----------
# 返回 0 = 与预调机型匹配（MT6835 / PKD130）
pg_device_match() {
    [ "$PG_FORCE_ADAPT" = "1" ] && return 1
    soc="$(getprop ro.board.platform 2>/dev/null)$(getprop ro.soc.model 2>/dev/null)"
    case "$soc" in
        *mt6835*|*MT6835*) return 0 ;;
    esac
    [ "$(getprop ro.product.model 2>/dev/null)" = "PKD130" ] && return 0
    return 1
}
MATCH=0
pg_device_match && MATCH=1

# ---------- 小核范围自动计算 ----------
# 原理: 读每颗在线核心的 cpuinfo_max_freq，排除最高频簇（大核），
#       剩下的即小核，格式化为 cpuset 范围串（如 0-5 或 0-3,6）
pg_little_cpus() {
    maxf=0
    for c in /sys/devices/system/cpu/cpu[0-9]*; do
        [ "$(cat $c/online 2>/dev/null)" = "0" ] && continue
        f=$(cat $c/cpufreq/cpuinfo_max_freq 2>/dev/null) || continue
        [ "$f" -gt "$maxf" ] && maxf=$f
    done
    [ "$maxf" -le 0 ] && return 1
    lst=""
    for c in /sys/devices/system/cpu/cpu[0-9]*; do
        [ "$(cat $c/online 2>/dev/null)" = "0" ] && continue
        f=$(cat $c/cpufreq/cpuinfo_max_freq 2>/dev/null) || continue
        [ "$f" -lt "$maxf" ] && lst="$lst ${c#/sys/devices/system/cpu/cpu}"
    done
    [ -z "$lst" ] && return 1
    sorted=$(printf '%s\n' $lst | sort -n | tr '\n' ' ')
    out=""; start=""; prev=""
    for n in $sorted; do
        if [ -z "$start" ]; then start=$n; prev=$n; continue; fi
        if [ $((n - prev)) -eq 1 ]; then prev=$n; continue; fi
        [ "$start" = "$prev" ] && out="$out,$start" || out="$out,$start-$prev"
        start=$n; prev=$n
    done
    [ "$start" = "$prev" ] && out="$out,$start" || out="$out,$start-$prev"
    echo "${out#,}"
}

# ---------- 游戏前一次性清理 ----------
if [ "$1" = "pregame" ]; then
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null && log "游戏前: 页缓存已清"
    echo 1 > /proc/sys/vm/compact_memory 2>/dev/null && log "游戏前: 内存碎片已整理"
    fstrim -v /data >/dev/null 2>&1 && log "游戏前: fstrim 完成" || log "游戏前: fstrim 不可用"
    echo "游戏前清理完成"
    exit 0
fi

# ---------- horae 系统调度（OPPO 专属，异机型 setprop 无效无害） ----------
if [ "$HORAE_DISABLE" = "1" ]; then
    setprop persist.sys.horae.enable 0 2>/dev/null
    log "horae 已关闭"
else
    setprop persist.sys.horae.enable 1 2>/dev/null
    log "horae 已开启"
fi

# ---------- cpuset 后台放宽（匹配=0-5 预调，其他机型自动算小核） ----------
if [ "$CPUSET_BG_WIDE" = "1" ]; then
    if [ "$MATCH" = "1" ]; then
        bg="0-5"
    else
        bg=$(pg_little_cpus 2>/dev/null)
        [ -n "$bg" ] && log "自适应: 检测到小核范围 $bg"
    fi
    if [ -n "$bg" ]; then
        echo "$bg" > /dev/cpuset/background/cpus 2>/dev/null && log "cpuset background -> $bg"
        if [ -d /dev/cpuset/bg ]; then
            echo "$bg" > /dev/cpuset/bg/cpus 2>/dev/null
        fi
    else
        log "cpuset 跳过（无法确定核心布局）"
    fi
fi

# ---------- cpuidle governor menu -> teo ----------
if [ "$CPUIDLE_TEO" = "1" ] && [ -f /sys/devices/system/cpu/cpuidle/current_governor ]; then
    echo teo > /sys/devices/system/cpu/cpuidle/current_governor 2>/dev/null
    g=$(cat /sys/devices/system/cpu/cpuidle/current_governor 2>/dev/null)
    if [ "$g" = "teo" ]; then
        log "cpuidle governor -> teo"
    else
        log "cpuidle 切换 teo 失败（当前: $g）"
    fi
fi

# ---------- RT 线程不限流 ----------
if [ "$RT_UNLIMITED" = "1" ]; then
    echo -1 > /proc/sys/kernel/sched_rt_runtime_us 2>/dev/null && log "sched_rt_runtime -> -1"
fi

# ---------- mmap 映射上限 ----------
if [ -n "$MAX_MAP_COUNT" ] && [ "$MAX_MAP_COUNT" != "0" ]; then
    echo "$MAX_MAP_COUNT" > /proc/sys/vm/max_map_count 2>/dev/null && log "max_map_count -> $MAX_MAP_COUNT"
fi

# ---------- f2fs 空闲 GC ----------
if [ "$F2FS_IDLE_GC" = "1" ]; then
    for d in /sys/fs/f2fs/dm-*; do
        [ -f "$d/gc_idle" ] && echo 1 > "$d/gc_idle" 2>/dev/null
    done
    log "f2fs 空闲 GC 已开启"
fi

# ---------- GPU 温控点放宽 ----------
# 通配所有 gpu* 类型 zone（PKD130 是 gpu2，其他机型可能是 gpu/gpu0/...），写入失败自动跳过
if [ -n "$THERMAL_GPU_TRIP_C" ] && [ "$THERMAL_GPU_TRIP_C" != "0" ]; then
    for z in /sys/class/thermal/thermal_zone*; do
        t=$(cat $z/type 2>/dev/null)
        case "$t" in
            gpu*) ;;
            *) continue ;;
        esac
        cur=$(cat $z/trip_point_0_temp 2>/dev/null)
        tgt=$((THERMAL_GPU_TRIP_C * 1000))
        if [ -n "$cur" ] && [ "$cur" != "$tgt" ]; then
            if echo "$tgt" > $z/trip_point_0_temp 2>/dev/null; then
                log "GPU 温控点($t): $((cur/1000))C -> ${THERMAL_GPU_TRIP_C}C"
            else
                log "GPU 温控点($t) 只读，保持 $((cur/1000))C"
            fi
        fi
    done
fi

# ---------- 原 Scene 附加优化项：直接写 sysfs/proc，不依赖 Scene ----------
if [ -n "$BG_UCLAMP_MAX" ] && [ "$BG_UCLAMP_MAX" != "0" ] && [ -f /dev/cpuctl/background/cpu.uclamp.max ]; then
    echo "$BG_UCLAMP_MAX" > /dev/cpuctl/background/cpu.uclamp.max 2>/dev/null && log "background uclamp.max -> $BG_UCLAMP_MAX"
fi
if [ -n "$BG_GROUP_UCLAMP_MAX" ] && [ "$BG_GROUP_UCLAMP_MAX" != "0" ] && [ -f /dev/cpuctl/bg/cpu.uclamp.max ]; then
    echo "$BG_GROUP_UCLAMP_MAX" > /dev/cpuctl/bg/cpu.uclamp.max 2>/dev/null && log "bg uclamp.max -> $BG_GROUP_UCLAMP_MAX"
fi
if [ "$SCHED_CHILD_RUNS_FIRST" = "0" ] || [ "$SCHED_CHILD_RUNS_FIRST" = "1" ]; then
    echo "$SCHED_CHILD_RUNS_FIRST" > /proc/sys/kernel/sched_child_runs_first 2>/dev/null && log "sched_child_runs_first -> $SCHED_CHILD_RUNS_FIRST"
fi
if [ -n "$DIRTY_RATIO" ] && [ "$DIRTY_RATIO" != "0" ]; then
    echo "$DIRTY_RATIO" > /proc/sys/vm/dirty_ratio 2>/dev/null && log "dirty_ratio -> $DIRTY_RATIO"
fi
if [ -n "$WATERMARK_SCALE" ] && [ "$WATERMARK_SCALE" != "0" ]; then
    echo "$WATERMARK_SCALE" > /proc/sys/vm/watermark_scale_factor 2>/dev/null && log "watermark_scale_factor -> $WATERMARK_SCALE"
fi
if [ -n "$COMPACTION_PROACTIVENESS" ] && [ "$COMPACTION_PROACTIVENESS" != "0" ]; then
    echo "$COMPACTION_PROACTIVENESS" > /proc/sys/vm/compaction_proactiveness 2>/dev/null && log "compaction_proactiveness -> $COMPACTION_PROACTIVENESS"
fi
# 磁盘项：只对 f2fs 格式化的块设备生效，避免硬编码 dm-82
for f in /sys/fs/f2fs/*; do
    dev=$(basename "$f")
    q="/sys/block/$dev/queue"
    [ -f "$q/read_ahead_kb" ] && [ -n "$READ_AHEAD_KB" ] && [ "$READ_AHEAD_KB" != "0" ] && \
        echo "$READ_AHEAD_KB" > "$q/read_ahead_kb" 2>/dev/null && log "$dev read_ahead_kb -> $READ_AHEAD_KB"
    [ -f "$q/nr_requests" ] && [ -n "$NR_REQUESTS" ] && [ "$NR_REQUESTS" != "0" ] && \
        echo "$NR_REQUESTS" > "$q/nr_requests" 2>/dev/null && log "$dev nr_requests -> $NR_REQUESTS"
done

# ---------- WiFi 后台扫描 ----------
if [ "$WIFI_SCAN_DISABLE" = "1" ]; then
    settings put global wifi_scan_always_enabled 0 2>/dev/null
    log "WiFi 后台扫描已关闭"
fi

# WiFi 休眠策略：0=跟随屏幕（息屏进省电）、1=仅充电时活跃、2=始终活跃。
# 2 会让屏幕黑了还持续收包，实测息屏中断 68 次/秒；改 0 后降到 17 次/秒。
if [ "$WIFI_SLEEP_FOLLOW_SCREEN" = "1" ]; then
    _wsp=$(settings get global wifi_sleep_policy 2>/dev/null)
    if [ "$_wsp" != "0" ]; then
        settings put global wifi_sleep_policy 0 2>/dev/null && log "WiFi 休眠策略 -> 跟随屏幕（原值 $_wsp）"
    fi
fi

# ---------- 缓存进程上限 ----------
# 这个键是个逗号分隔的 key=value 列表，直接 put 整串会把系统原有的其它参数一起抹掉
# （v1.25 及以前就是这么干的，设备上最终只剩 max_cached_processes=32 这一项）。
# 改为读出来只替换自己的那一项，其余原样保留。
if [ "$MAX_CACHED_PROCESSES" != "0" ] && [ -n "$MAX_CACHED_PROCESSES" ]; then
    _amc=$(settings get global activity_manager_constants 2>/dev/null)
    case "$_amc" in
        null|"")
            _amc_new="max_cached_processes=$MAX_CACHED_PROCESSES" ;;
        *max_cached_processes=*)
            _amc_new=$(echo "$_amc" | sed "s/max_cached_processes=[0-9]*/max_cached_processes=$MAX_CACHED_PROCESSES/") ;;
        *)
            _amc_new="$_amc,max_cached_processes=$MAX_CACHED_PROCESSES" ;;
    esac
    if settings put global activity_manager_constants "$_amc_new" 2>/dev/null; then
        log "缓存进程上限: $MAX_CACHED_PROCESSES"
    fi
fi

# ---------- 后台受限应用 ----------
if [ -n "$BG_RESTRICT_PKGS" ]; then
    echo "$BG_RESTRICT_PKGS" | tr ',' '\n' | while read p; do
        [ -z "$p" ] && continue
        am set-standby-bucket "$p" restricted >/dev/null 2>&1 && log "后台受限: $p"
    done
fi

# ---------- 游戏干预规则（支持任意多个游戏） ----------
# 格式: GAME_RULES=包名@模式@帧率@降采样,包名@模式@帧率@降采样,...
# 模式: performance/standard/battery，可留空；帧率: 30/45/60/90/120；降采样: 0.5~0.9
# 帧率或降采样非空时走 cmd game set（custom 干预），否则按模式走 cmd game mode
if [ -n "$GAME_RULES" ]; then
    echo "$GAME_RULES" | tr ',' '\n' | while IFS='@' read -r pkg mode fps ds; do
        pkg=$(echo "$pkg" | tr -d ' ')
        mode=$(echo "$mode" | tr -d ' ')
        fps=$(echo "$fps" | tr -d ' ')
        ds=$(echo "$ds" | tr -d ' ')
        [ -z "$pkg" ] && continue
        if [ -n "$fps" ] || [ -n "$ds" ]; then
            ARGS=""
            [ -n "$fps" ] && ARGS="$ARGS --fps $fps"
            [ -n "$ds" ] && ARGS="$ARGS --downscale $ds"
            cmd game set $ARGS "$pkg" >/dev/null 2>&1 \
                && log "游戏干预 $pkg:$ARGS" || log "游戏干预失败 $pkg（未安装或系统不支持）"
        elif [ -n "$mode" ]; then
            cmd game mode "$mode" "$pkg" >/dev/null 2>&1 \
                && log "游戏模式 $pkg -> $mode" || log "游戏模式失败 $pkg（未安装或系统不支持）"
        fi
    done
fi

# ---------- WiFi 省电（wlan0 就绪较晚，延迟执行） ----------
# 语义订正：WIFI_POWER_SAVE=1 表示「保持省电」，驱动 power_save on，息屏后不再
# 满功率收包；0 表示关闭省电，延迟更低但待机更费电。
#
# v1.34 及以前这里是反的（1 就执行 power_save off），等于每次开机主动把 WiFi
# 省电关掉，再叠加 wifi_sleep_policy=2，息屏时 WiFi 一直全速跑。真机实测：
# 息屏 30 秒内 1928 次唤醒里 1835 次来自 WLAN（95%），是待机耗电的主要来源。
(
    sleep 30
    if [ "$WIFI_POWER_SAVE" = "1" ]; then
        iw dev wlan0 set power_save on 2>/dev/null && log "WiFi 保持省电（息屏不持续收包）"
    else
        iw dev wlan0 set power_save off 2>/dev/null && log "WiFi 省电已关闭（低延迟）"
    fi
) >/dev/null 2>&1 &
