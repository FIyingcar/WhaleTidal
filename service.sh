#!/system/bin/sh
# 鲸潮 Tidal 单一服务进程
#
# 设计：整个模块只有一个常驻进程，就是本脚本。KSU 在 late_start 阶段执行它，
# 它自己完成全部职能，不再 fork 任何子脚本：
#   1) 前台优先调度（cpu.shares / uclamp.min）
#   3) 内存动态调节（紧张态软限 + 后台清理）
#   4) 游戏启动前清理
#   5) 后台清理（只杀用户自装应用，白名单 / 前台关联 / 游戏 一律豁免）
#
# 旧版的 pg_a + pg_b 互保对已删除：那两个进程 oom_score_adj 都是 0，
# 本身就在不可回收区，互相看守纯属多余，只会多占一个进程和一份内存。
#
# 配置改动生效方式：WebUI 保存后由 action.sh 写 config.conf 并 touch run/reload，
# 本进程下一轮读到标志就重读配置，不重启进程、不断调度。

MODDIR=${0%/*}
CONF="$MODDIR/config.conf"
LOG="$MODDIR/tidal.log"
RUN="$MODDIR/run"
PIDF="$RUN/service.pid"

UNLIMITED=9223372036854771712
VM_ORIG="$RUN/vm_swappiness.orig"
TGTF="$RUN/kill_targets.txt"

mkdir -p "$RUN"

# ============================================================
# 配置加载（带缺省值兜底与下限校验）
# ============================================================
load_conf() {
    # 先复位为默认值：config.conf 若缺键，不能沿用上一轮的旧值
    PG_INTERVAL=40
    MEM_COOLDOWN=300
    MEM_LOW_MB=2200
    MEM_RECOVER_MB=2700
    MEM_SOFT_LIMIT_MB=384
    MEM_SOFT_LIMIT_ENABLE=1
    SHARES_TOP=2048
    SHARES_TOP_TIGHT=3072
    SHARES_BG=128
    SHARES_BG_TIGHT=32
    SHARES_BG_GROUP=64
    UCLAMP_TOP=40
    UCLAMP_FG=15
    BG_UCLAMP_MAX=25
    BG_GROUP_UCLAMP_MAX=20
    GAME_RULES=
    PREGAME_ENABLE=1
    PREGAME_COOLDOWN=60
    BG_WHITELIST=
    BG_RESTRICT_PKGS=
    KILL_BG_ENABLE=1
    KILL_ADJ_TIGHT=200
    KILL_ADJ_NORMAL=900
    CPU_FREQ_PRESET=0
    # 手搓调度（SCHED_ENABLE=1 时接管 CPU/GPU 频率）
    # v1.61 线性调度：CPU / GPU 各一条线，负载 0~100% 线性映射到硬件最低~最高频，
    # 吸附真实 OPP 表；四档用「档位偏移」整体向上/向下平移 N 档（可正可负）。
    SCHED_ENABLE=1
    SCHED_DEFAULT_MODE=balance
    SCHED_CLAMP_MIN=256
    SCHED_FILTER=3          # 抖动过滤强度 0~10（0=直通；越大越平滑，见 pg_filt）
    SCHED_GPU_FILTER=2      # GPU 独立过滤强度 0~10（GPU 占空比变化快，默认比 CPU 轻）
    SCHED_GPU_OFFSET=4      # GPU 档位偏移 0~16（只在性能/极速档生效；省电/均衡不偏移）
    SCHED_SLEW_MS=750       # 快方向全量程过渡（ms）：性能/极速升频、省电/均衡降频
    SCHED_SLEW_SLOW_MS=2250 # 慢方向全量程过渡（ms）：省电/均衡升频、性能/极速降频
    SCHED_HOLD_MS=600       # 升频后最短驻留（ms）：0=关闭，0~5000；驻留期内不允许下调
    SCHED_TOUCH_MS=1200     # 触摸 boost 窗口（ms）：0=关闭，0~3000；触摸中断有新增就刷新窗口
    SCHED_TOUCH_BOOST=12    # 触摸窗口内的映射负载加成（0~30，百分点；抬起后映射前相加）
    SCHED_BURST_GAP=22      # 双时间尺度突发阈值：过滤值高出长基线这么多 → 该通道 3 拍快升豁免；0=关闭，0~50
    SCHED_WAKE_JUMP=40      # 低谷突醒阈值：过滤值≤20 时原始值猛跳这么多 → 直接跳半 + 3 拍快升豁免；0=关闭，0~80
    SCHED_POWERSAVE_STEP=-2
    SCHED_BALANCE_STEP=-1
    SCHED_PERFORMANCE_STEP=1
    SCHED_FAST_STEP=2
    # 线值正好卡在两档正中时的取档偏好（low=取较低档 high=取较高档），每档独立可调
    SCHED_TIE_POWERSAVE=low
    SCHED_TIE_BALANCE=low
    SCHED_TIE_PERFORMANCE=high
    SCHED_TIE_FAST=high
    SYS_CACHE_CLEAN=1
    SYS_CACHE_PKGS=
    NO_SWAP_ENABLE=1
    NO_SWAP_PKGS=
    # 内存分层：重要的留物理内存，纯后台推进 zram（扩展内存）。
    # memcg 按 uid 分组，前台/白名单/常驻/adjs<=200 的一律 swappiness=0；
    # 其余有分量的后台 swappiness=200 并主动把 inactive_anon 推走。
    # 实测这台机器扩展内存 zram 7.5G，压进去的页取回时要解压，所以只压
    # 真正不会再碰的，切回来还在用的一个都不碰。
    MEM_TIER=1
    # 后台组的 swappiness。100 是系统默认，200 表示更激进地往 zram 换。
    TIER_DROP_SW=200
    # 小于这个体积的后台应用不管，省得为几 MB 来回 fork。
    TIER_MIN_MB=30
    # adj 不大于这个值就视为"重要"（200 = 前台服务/可感知后台）。
    TIER_KEEP_ADJ=100
    # 主动换出的开关与门槛：只有超过这个体积的后台才值得推一次。
    TIER_SWAPOUT=1
    TIER_SWAPOUT_MIN_MB=80
    # 两次主动换出的最小间隔（秒），太密会拖着 zram 压缩线程一直跑。
    TIER_SWAPOUT_SEC=120
    # 白名单应用的纯缓存子进程回收，默认关闭。
    # 开着时只保 push/msf 几个关键词，微信 :tools 这类 adj 已经 900+ 的子进程
    # 每轮都被切一次，换来 20M 甚至倒跌，复启重载比省下来的多得多。
    WHITE_SUB_KILL=0
    WHITE_SUB_ADJ=900
    WHITE_SUB_KEEP=push,msf,pushservice,keepalive,remote,sync,provider,daemon,core
    # 游戏运行期间暂停后台清理。实测蛋仔 7 分钟：每 40 秒杀一次输入法只回收
    # 100~150MB，40 秒后又涨回来，而系统为了重启被杀进程要重新 fork + 读 IO，
    # 在已经满内存的机器上是净亏损。开成 1 时游戏期间只清纯缓存（adj>=900）。
    GAME_QUIET=1
    # 开麦通话音量守护。蛋仔这类 Unity 游戏一点麦克风就 setMode(MODE_IN_COMMUNICATION)，
    # 全部声音改走 STREAM_VOICE_CALL。这条流一旦被系统某次通话静音/归零就不会自己恢复，
    # 表现就是"开麦听不到队友、关麦立刻正常"。实测 settings put volume_voice 对它无效
    # （AudioService 不重读这个 key），只有注入音量键才真正改得动。
    AUDIO_GUARD=1
    # 目标音量。这条流的 Min 是 0、Max 是 9，实测 1 已经响得够用，
    # 所以默认只补到 1：目的不是"调大声音"，是把被归零的通道拉回能用。
    AUDIO_GUARD_VOL=1
    # IAudioService.reloadAudioSettings 的 transaction 编号（本机 framework 实测值）。
    # 单独 settings put 不会让 AudioService 重读，必须靠它触发一次。
    # 换机型若失效，用 `service call audio <n>` 实测后改这里即可。
    AUDIO_TX_RELOAD=58
    # 屏幕状态感知：熄屏把频率压到最低、下线部分小核。实测这台机器熄屏待机
    # 功耗里 CPU 占一大块，压下去立竿见影。
    SCREEN_OFF_POWER=1
    # 充电：解开系统侧的软限制（智能慢充、thermal 限流上限）。协议层动不了。
    CHARGE_UNLOCK=1
    # 非标充电器兼容：默认关，开了会让非标头被当成 DCP 硬拉电流。
    CHARGE_VENDOR_COMPAT=0
    # 调速器守护：把 uag 拦下来（本机切 uag 必重启）。其他 governor 不干预。
    GOV_GUARD=1
    # 调度日志开关：0=不写 sched/gpu 类日志（v1.50 默认关，减少 IO 与刷屏）
    SCHED_LOG=0

    [ -f "$CONF" ] && . "$CONF"

    case "$PG_INTERVAL" in ''|*[!0-9]*) PG_INTERVAL=40 ;; esac
    [ "$PG_INTERVAL" -lt 10 ] && PG_INTERVAL=10
    case "$MEM_COOLDOWN" in ''|*[!0-9]*) MEM_COOLDOWN=300 ;; esac
    [ "$MEM_COOLDOWN" -lt 20 ] && MEM_COOLDOWN=20
    case "$PREGAME_COOLDOWN" in ''|*[!0-9]*) PREGAME_COOLDOWN=60 ;; esac
    [ "$PREGAME_COOLDOWN" -lt 10 ] && PREGAME_COOLDOWN=10
    case "$KILL_ADJ_TIGHT" in ''|*[!0-9]*) KILL_ADJ_TIGHT=200 ;; esac
    case "$KILL_ADJ_NORMAL" in ''|*[!0-9]*) KILL_ADJ_NORMAL=900 ;; esac
    case "$WHITE_SUB_ADJ" in ''|*[!0-9]*) WHITE_SUB_ADJ=900 ;; esac
    [ "$WHITE_SUB_ADJ" -lt 900 ] && WHITE_SUB_ADJ=900
    case "$TIER_DROP_SW" in ''|*[!0-9]*) TIER_DROP_SW=200 ;; esac
    [ "$TIER_DROP_SW" -lt 100 ] && TIER_DROP_SW=100
    [ "$TIER_DROP_SW" -gt 300 ] && TIER_DROP_SW=300
    case "$TIER_MIN_MB" in ''|*[!0-9]*) TIER_MIN_MB=30 ;; esac
    [ "$TIER_MIN_MB" -lt 10 ] && TIER_MIN_MB=10
    case "$TIER_KEEP_ADJ" in ''|*[!0-9]*) TIER_KEEP_ADJ=100 ;; esac
    [ "$TIER_KEEP_ADJ" -lt 0 ] && TIER_KEEP_ADJ=0
    [ "$TIER_KEEP_ADJ" -gt 900 ] && TIER_KEEP_ADJ=900
    case "$TIER_SWAPOUT_MIN_MB" in ''|*[!0-9]*) TIER_SWAPOUT_MIN_MB=80 ;; esac
    case "$TIER_SWAPOUT_SEC" in ''|*[!0-9]*) TIER_SWAPOUT_SEC=120 ;; esac
    [ "$TIER_SWAPOUT_SEC" -lt 40 ] && TIER_SWAPOUT_SEC=40
    case "$AUDIO_GUARD_VOL" in ''|*[!0-9]*) AUDIO_GUARD_VOL=1 ;; esac
    [ "$AUDIO_GUARD_VOL" -lt 1 ] && AUDIO_GUARD_VOL=1
    [ "$AUDIO_GUARD_VOL" -gt 9 ] && AUDIO_GUARD_VOL=9
    case "$AUDIO_TX_RELOAD" in ''|*[!0-9]*) AUDIO_TX_RELOAD=58 ;; esac

    # 数值型调度参数全量校验。
    # 这些值会直接进 `$(( ))` 算术表达式：用户在 WebUI 里误填一个字母，
    # 整条表达式语法错、那一拍直接作废，表现就是"调度时灵时不灵"。
    # 统一过一遍，非法值置 0，各处使用点本来就有"0 则钳到硬件最低"的兜底。
    for _k in SCHED_CLAMP_MIN UCLAMP_TOP SCREEN_OFF_POWER SCHED_LOG; do
        eval "_kv=\$$_k"
        case "$_kv" in
            ''|*[!0-9]*) eval "$_k=0" ;;
        esac
    done
    unset _kv _k

    # 线性调度新增参数校验
    case "$SCHED_FILTER" in ''|*[!0-9]*) SCHED_FILTER=3 ;; esac
    [ "$SCHED_FILTER" -gt 10 ] && SCHED_FILTER=10
    case "$SCHED_SLEW_MS" in ''|*[!0-9]*) SCHED_SLEW_MS=750 ;; esac
    [ "$SCHED_SLEW_MS" -lt 100 ] && SCHED_SLEW_MS=100
    [ "$SCHED_SLEW_MS" -gt 10000 ] && SCHED_SLEW_MS=10000
    case "$SCHED_SLEW_SLOW_MS" in ''|*[!0-9]*) SCHED_SLEW_SLOW_MS=2250 ;; esac
    [ "$SCHED_SLEW_SLOW_MS" -lt 100 ] && SCHED_SLEW_SLOW_MS=100
    [ "$SCHED_SLEW_SLOW_MS" -gt 30000 ] && SCHED_SLEW_SLOW_MS=30000
    case "$SCHED_HOLD_MS" in ''|*[!0-9]*) SCHED_HOLD_MS=600 ;; esac
    [ "$SCHED_HOLD_MS" -gt 5000 ] && SCHED_HOLD_MS=5000
    case "$SCHED_TOUCH_MS" in ''|*[!0-9]*) SCHED_TOUCH_MS=1200 ;; esac
    [ "$SCHED_TOUCH_MS" -gt 3000 ] && SCHED_TOUCH_MS=3000
    case "$SCHED_TOUCH_BOOST" in ''|*[!0-9]*) SCHED_TOUCH_BOOST=12 ;; esac
    [ "$SCHED_TOUCH_BOOST" -gt 30 ] && SCHED_TOUCH_BOOST=30
    case "$SCHED_BURST_GAP" in ''|*[!0-9]*) SCHED_BURST_GAP=22 ;; esac
    [ "$SCHED_BURST_GAP" -gt 50 ] && SCHED_BURST_GAP=50
    case "$SCHED_WAKE_JUMP" in ''|*[!0-9]*) SCHED_WAKE_JUMP=40 ;; esac
    [ "$SCHED_WAKE_JUMP" -gt 80 ] && SCHED_WAKE_JUMP=80
    case "$SCHED_GPU_FILTER" in ''|*[!0-9]*) SCHED_GPU_FILTER=2 ;; esac
    [ "$SCHED_GPU_FILTER" -gt 10 ] && SCHED_GPU_FILTER=10
    case "$SCHED_GPU_OFFSET" in ''|*[!0-9]*) SCHED_GPU_OFFSET=4 ;; esac
    [ "$SCHED_GPU_OFFSET" -gt 16 ] && SCHED_GPU_OFFSET=16
    # 档位偏移允许负数（负数=向下档）；非法值回 0，超范围裁到 ±6 档
    for _k in SCHED_POWERSAVE_STEP SCHED_BALANCE_STEP SCHED_PERFORMANCE_STEP SCHED_FAST_STEP; do
        eval "_sv=\$$_k"
        case "$_sv" in
            -[0-9]|-[1-9][0-9]|[0-9]|[1-9][0-9]) ;;
            *) eval "$_k=0" ;;
        esac
        eval "_sv=\$$_k"
        [ "$_sv" -lt -6 ] && eval "$_k=-6"
        [ "$_sv" -gt 6 ] && eval "$_k=6"
    done
    unset _kv _k _sv
    case "$SCHED_TIE_POWERSAVE" in low|high) ;; *) SCHED_TIE_POWERSAVE=low ;; esac
    case "$SCHED_TIE_BALANCE" in low|high) ;; *) SCHED_TIE_BALANCE=low ;; esac
    case "$SCHED_TIE_PERFORMANCE" in low|high) ;; *) SCHED_TIE_PERFORMANCE=high ;; esac
    case "$SCHED_TIE_FAST" in low|high) ;; *) SCHED_TIE_FAST=high ;; esac

    # 游戏包名解析一次存好：主循环每 5 秒、排除集每次构建都要用，
    # 每次现算一遍是 3 次 fork（echo|tr|cut），这台机器一次约 19ms。
    GAME_PKGS=$(echo "$GAME_RULES" | tr ',' '\n' | cut -d'@' -f1 | tr ' ' '\n')
}

load_conf

# 日志写入 + 自轮转。
# 常驻进程一跑就是几周，单次开机几百条日志，不裁的话 tidal.log 会涨到几十 MB，
# 既占模块目录（部分管理器会把它当模块体积统计），又让 WebUI 的 tail 变慢。
# 每 200 条查一次大小，超 512KB 裁到最近 1500 行；计数器自增不 fork。
log() {
    # 小 AI 进化有独立日志 run/ai_evolve.log，不进 tidal.log（不在 WebUI「最近事件」刷屏）
    case "$1" in
        ai) return 0 ;;
    esac
    # 调度日志按开关过滤：SCHED_LOG=0 时 sched/gpu 两类不落盘（v1.50 默认）
    if [ "${SCHED_LOG:-0}" != "1" ]; then
        case "$1" in
            sched|gpu) return 0 ;;
        esac
    fi
    echo "[$(date '+%m-%d %H:%M:%S')] $*" >> "$LOG" 2>/dev/null
    PG_LOGN=$(( ${PG_LOGN:-0} + 1 ))
    if [ "$PG_LOGN" -ge 200 ]; then
        PG_LOGN=0
        _ls=$(wc -c < "$LOG" 2>/dev/null || echo 0)
        case "$_ls" in ''|*[!0-9]*) _ls=0 ;; esac
        if [ "$_ls" -gt 524288 ]; then
            tail -n 1500 "$LOG" > "$LOG.t" 2>/dev/null && mv "$LOG.t" "$LOG" 2>/dev/null
            echo "[$(date '+%m-%d %H:%M:%S')] 日志已轮转（原 ${_ls} 字节，保留最近 1500 行）" >> "$LOG"
        fi
    fi
}

# ============================================================
# 单实例判定
# ============================================================
# v1.41 及以前只靠 `kill -0 $pid` 判断"已有实例"。pid 会被系统复用，
# 旧 pid 落在一个无关进程上时 `kill -0` 照样成功 —— 于是脚本认定"已有服务在跑"
# 直接退出，而真正的服务早就没了。用户侧表现就是模块从某天开始彻底静默：
# 日志停在那一刻、日志里的优化项全是历史记录、装着跟没装一样。
# 现在改成读 /proc/$pid/cmdline，里面必须真的含 service.sh 才算活。
pg_alive() {
    [ -n "$1" ] || return 1
    [ -r "/proc/$1/cmdline" ] || return 1
    # 必须带模块目录：只匹配 "service.sh" 会把别的模块的 service.sh
    # （实测这台机器上有 NetworkEnhancer 的 busybox sh .../service.sh）
    # 认成自己，启动即"已有实例"退出，模块从此静默。
    grep -qa "whale_tidal/service.sh" "/proc/$1/cmdline" 2>/dev/null
}

# 除了 pid 文件，再扫一遍 /proc 里所有 cmdline 含 service.sh 的进程。
# 为什么两套：pid 文件会被两个实例互相覆盖（v1.45 实测在这台机器上
# 出现过两个 service.sh + 两个 watchdog 并存，日志每条写两遍、清理跑两遍），
# pid 文件记的只是最后写入的那个，另一个就成了"看不见的实例"。
# 启动时扫一遍 /proc 是一次性开销，几十毫秒，换来的是绝对不会有第二个。
_dup=0
for _pd in /proc/[0-9]*; do
    [ -r "$_pd/cmdline" ] || continue
    _pp=${_pd#/proc/}
    [ "$_pp" = "$$" ] && continue
    if grep -qa "whale_tidal/service.sh" "$_pd/cmdline" 2>/dev/null; then
        _dup=$_pp
        break
    fi
done
if [ -n "$_dup" ] && [ "$_dup" != "0" ]; then
    log "已有服务进程 (pid $_dup，/proc 扫描发现)，本次退出"
    exit 0
fi

if [ -f "$PIDF" ]; then
    _old=$(cat "$PIDF" 2>/dev/null)
    if [ "$_old" != "$$" ] && pg_alive "$_old"; then
        log "已有服务进程 (pid $_old)，本次退出"
        exit 0
    fi
    [ -n "$_old" ] && log "pid 文件残留 pid=$_old（进程已不存在，属 pid 复用或被杀），接管启动"
fi
echo $$ > "$PIDF"
echo $$ > "$RUN/main.pid"
echo $$ >> "$RUN/service.pid.hist" 2>/dev/null
tail -n 20 "$RUN/service.pid.hist" > "$RUN/service.pid.hist.tmp" 2>/dev/null && \
    mv "$RUN/service.pid.hist.tmp" "$RUN/service.pid.hist" 2>/dev/null

# 清理旧版守卫残留（v1.16 及以前会 fork pg_a/pg_b）
for _f in pg_a pg_b; do
    _p=$(cat "$RUN/$_f.pid" 2>/dev/null)
    if [ -n "$_p" ] && kill -0 "$_p" 2>/dev/null; then
        kill -9 "$_p" 2>/dev/null
        log "清理旧守卫进程 $_f (pid $_p)"
    fi
    rm -f "$RUN/$_f.pid" 2>/dev/null
done

# ============================================================
# 机型检测（仅预调机型启用 Scene 恢复与频率预设）
# ============================================================
pg_device_match() {
    [ "$PG_FORCE_ADAPT" = "1" ] && return 1
    # ro.* 是只读属性，开机后不会变，读一次缓存住。
    # 原来每轮 3 次 getprop（每次 fork 约 20ms），纯属白烧。
    if [ -z "$PG_SOC" ]; then
        PG_SOC="$(getprop ro.board.platform 2>/dev/null)$(getprop ro.soc.model 2>/dev/null)"
        PG_MDL="$(getprop ro.product.model 2>/dev/null)"
    fi
    case "$PG_SOC" in
        *mt6835*|*MT6835*) return 0 ;;
    esac
    [ "$PG_MDL" = "PKD130" ] && return 0
    return 1
}
MATCH=0
pg_device_match && MATCH=1

# ============================================================
# 看门狗
# ============================================================
# 主进程被 OOM/管家/异常杀掉之后，Magisk 不会再执行第二次 service.sh，
# 模块就此静默。watchdog.sh 是个只读 /proc 的独立小循环，这里负责把它拉起来。
pg_watchdog_start() {
    _w=$(cat "$RUN/watchdog.pid" 2>/dev/null)
    if [ -n "$_w" ] && [ -r "/proc/$_w/cmdline" ] && \
       grep -qa "whale_tidal/watchdog.sh" "/proc/$_w/cmdline" 2>/dev/null; then
        return 0
    fi
    [ -f "$MODDIR/watchdog.sh" ] || { log boot "watchdog.sh 缺失，跳过看门狗"; return 0; }
    setsid sh "$MODDIR/watchdog.sh" >/dev/null 2>&1 &
    log boot "看门狗已拉起"
}

# ============================================================
# 基础参数
# ============================================================
apply_base() {
    CF=/sys/devices/system/cpu

    # CPU 频率：默认不碰（CPU_FREQ_PRESET=0）。
    # v1.16 及以前硬编码 min=800/1100、max=1800/2200，而平台实际能到 650/700 与
    # 2000/2400，导致待机降不下来（频率驻留统计里 800/1100 占绝大多数）同时性能上限被砍。
    # 频率属于 Scene / 系统调度器的职责，模块只在用户显式开启预设时才写。
    if [ "$CPU_FREQ_PRESET" = "1" ] && [ "$SCHED_ENABLE" != "1" ] && [ "$MATCH" = "1" ]; then
        echo 1800000 > $CF/cpu0/cpufreq/scaling_max_freq 2>/dev/null
        echo sugov_ext > $CF/cpu0/cpufreq/scaling_governor 2>/dev/null
        echo 15000 > $CF/cpu0/cpufreq/sugov_ext/up_rate_limit_us 2>/dev/null
        echo 25000 > $CF/cpu0/cpufreq/sugov_ext/down_rate_limit_us 2>/dev/null
        echo 2200000 > $CF/cpu6/cpufreq/scaling_max_freq 2>/dev/null
        echo sugov_ext > $CF/cpu6/cpufreq/scaling_governor 2>/dev/null
        echo 12000 > $CF/cpu6/cpufreq/sugov_ext/up_rate_limit_us 2>/dev/null
        echo 30000 > $CF/cpu6/cpufreq/sugov_ext/down_rate_limit_us 2>/dev/null
        log cfg "CPU 频率预设已应用（用户显式开启）"
    fi

    # 手搓调度启用：先探测这台机器能控什么（CPU 集群 / GPU 节点 / uclamp），
    # 探不到的项写 0 进 run/sched_caps，前端据此把对应控件置灰禁用。
    # 同时生成 /data/powercfg.sh，给 Scene 当四档入口。
    if [ "$SCHED_ENABLE" = "1" ]; then
        pg_probe_caps
        pg_install_powercfg
    fi

    echo $SHARES_TOP > /dev/cpuctl/top-app/cpu.shares 2>/dev/null
    echo $SHARES_BG  > /dev/cpuctl/background/cpu.shares 2>/dev/null
    echo $SHARES_BG_GROUP > /dev/cpuctl/bg/cpu.shares 2>/dev/null
    echo $SHARES_BG_GROUP > /dev/cpuctl/system-background/cpu.shares 2>/dev/null

    echo $UCLAMP_TOP > /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null
    echo 1 > /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 2>/dev/null
    echo $UCLAMP_FG > /dev/cpuctl/foreground/cpu.uclamp.min 2>/dev/null

    if [ "$MATCH" = "1" ]; then
        for d in sda sdb sdc; do
            [ -f /sys/block/$d/queue/scheduler ] && echo kyber > /sys/block/$d/queue/scheduler 2>/dev/null
        done
    else
        for d in /sys/block/*; do
            sch=$d/queue/scheduler
            [ -f "$sch" ] || continue
            case "$(cat $sch 2>/dev/null)" in
                *kyber*) [ "$(cat $sch 2>/dev/null | tr -d '[]')" != "kyber" ] && echo kyber > "$sch" 2>/dev/null ;;
            esac
        done
    fi

    # swappiness 不写字面量：v1.16~v1.23 一直在这里硬写 100，等于把系统和 Scene
    # 的设定每次重载都盖掉一遍（用户反馈过这条）。改为只在没有基准时记录一次原值，
    # 进出紧张态的还原交给 set_tight / set_normal。
    [ -f "$VM_ORIG" ] || cat /proc/sys/vm/swappiness > "$VM_ORIG" 2>/dev/null
    # min_free_kbytes：11MB 在这台机器上等于没有保留，一波中等分配就能逼出
    # 直接回收（同步 stall，用户感知就是掉帧）。32MB 是 8G 机身的安全线。
    echo 32768 > /proc/sys/vm/min_free_kbytes 2>/dev/null
    echo 120   > /proc/sys/vm/vfs_cache_pressure 2>/dev/null

}

# ============================================================
# 组件与结构探测
# ============================================================
MEMCG_V1=0
if [ -d /dev/memcg/apps ]; then
    _u=$(ls -d /dev/memcg/apps/uid_* 2>/dev/null | head -1)
    [ -n "$_u" ] && MEMCG_V1=1
fi
MEMCG_SWAP_APP=$([ "$MEMCG_V1" = "1" ] && echo 100 || echo 200)

# ============================================================
# 白名单 / 前台关联：一次性构建排除集合
# ============================================================
# Android 自己用 oom_score_adj 表达进程的重要性：
#   adj < 150  前台 / 可见 —— 不论阈值怎么设都不动（清理循环里的硬安全网）
#   adj = 200  前台服务 / 可感知后台 —— 只有阈值设到 200 才会被清
#   adj >= 900 纯缓存，随时可回收
# 所以"不杀与前台关联的后台"靠 adj 阈值天然成立，白名单 / 前台同 uid / 游戏在此叠加。

PG_FRONT_PKG=""
PG_EXCL_STR=" "
PG_UID_EXCL=" "
# 白名单单独一份 uid 集：主进程永远豁免，但纯缓存子进程可以清（WHITE_SUB_KILL）
PG_UID_WHITE=" "

pg_build_excl() {
    # 60 秒内直接复用上次结果。原来每轮（重点清理）都重跑一次 dumpsys + ps，
    # 实测 dumpsys activity 28ms + ps 68ms，加上管道里的 grep/sed，每轮白烧 100ms 以上。
    # 前台包名 60 秒内变化对清理无害：新前台 adj=0，本来就过不了 adj<150 那道安全网。
    read _ux _ur < /proc/uptime
    _ui=${_ux%%.*}
    case "$_ui" in ''|*[!0-9]*) _ui=0 ;; esac
    if [ -n "$PG_EXCL_TS" ] && [ -s "$RUN/ps.snap" ] \
       && [ $((_ui - PG_EXCL_TS)) -lt 60 ] && [ $((_ui - PG_EXCL_TS)) -ge 0 ]; then
        return 0
    fi
    PG_EXCL_TS=$_ui

    # u[0-9][0-9]* 而非写死 u0：分身 / 工作资料的应用跑在 u10、u999 下，写死 u0 会漏
    PG_FRONT_PKG=$(dumpsys activity activities 2>/dev/null \
        | grep -m1 -E 'topResumedActivity|mResumedActivity' \
        | sed -n 's/.*ActivityRecord{[^ ]* u[0-9][0-9]* \([^ /]*\)\/.*/\1/p')
    # toybox grep 不认 BRE 的 '\|'，这里必须用 -E，否则永远匹配不到
    # 兜底：窗口焦点（分屏 / 某些机型 activities 里没有 topResumedActivity）
    [ -n "$PG_FRONT_PKG" ] || PG_FRONT_PKG=$(dumpsys window 2>/dev/null \
        | grep -m1 mCurrentFocus \
        | sed -n 's/.* u[0-9][0-9]* \([^ /]*\)\/.*/\1/p')

    ps -A -o PID,UID,ARGS 2>/dev/null > "$RUN/ps.snap"

    PG_EXCL_STR=" "
    for _p in $(echo "$BG_WHITELIST" | tr ',' ' '); do
        [ -n "$_p" ] && PG_EXCL_STR="$PG_EXCL_STR$_p "
    done
    for _p in $GAME_PKGS; do
        [ -n "$_p" ] && PG_EXCL_STR="$PG_EXCL_STR$_p "
    done
    [ -n "$PG_FRONT_PKG" ] && PG_EXCL_STR="$PG_EXCL_STR$PG_FRONT_PKG "

    # 排除集里每个包对应的 uid（同 uid 的进程一律不动，兄弟进程不连坐）
    #
    # 性能：这台机器 fork 一次约 19ms，逐包 stat + 逐进程 cat 会把本函数拖到 1 秒。
    # 所以 uid 用 ls -ldn 一次批量取（7 个包从 160ms 降到 37ms），
    # adj 用 awk 内建 getline 读（34 个进程从 711ms 降到 48ms）。
    # 两个循环体里都不再 fork 外部命令。
    _paths=""
    for _p in $PG_EXCL_STR; do
        _paths="$_paths /data/data/$_p"
    done
    PG_UID_EXCL=" "
    [ -n "$_paths" ] && PG_UID_EXCL=" $(ls -ldn $_paths 2>/dev/null | awk '{print $3}' | tr '\n' ' ')"

    # 白名单单独的 uid 集。实测微信 appbrand0/appbrand1 这类小程序运行时
    # PSS 才 66MB 却把 200MB 压进了 zram，纯属白占；而 push/MSF 这种长连接
    # 一杀就掉消息。所以只给"白名单应用的纯缓存子进程"开一道缝，主进程不动。
    _wpaths=""
    for _p in $(echo "$BG_WHITELIST" | tr ',' ' '); do
        [ -n "$_p" ] && _wpaths="$_wpaths /data/data/$_p"
    done
    PG_UID_WHITE=" "
    [ -n "$_wpaths" ] && PG_UID_WHITE=" $(ls -ldn $_wpaths 2>/dev/null | awk '{print $3}' | tr '\n' ' ')"

    # 回落：/data/data 下没有的包（分身应用装在 /data/user/10/、或刚卸载）
    # 只能从进程快照里查，否则它在跑的时候反而漏豁免
    for _p in $PG_EXCL_STR; do
        [ -d "/data/data/$_p" ] && continue
        _u=$(awk -v p="$_p" '$3 ~ "^"p"(:|$)" {print $2; exit}' "$RUN/ps.snap" 2>/dev/null)
        [ -n "$_u" ] && PG_UID_EXCL="$PG_UID_EXCL$_u "
    done

    # 内核级兜底：adj=0 就是当前前台（FOREGROUND_APP_ADJ）。
    # 不解析任何 dumpsys 文本，所以锁屏、分屏、分身、dumpsys 超时都不会失效。
    # 上面两条文本路径任一失败时，这里是唯一能保住前台同 uid 兄弟进程的防线。
    for _u in $(awk '{
            u = $2 + 0
            if (u < 10000) next
            f = "/proc/" $1 "/oom_score_adj"
            if ((getline v < f) > 0) { close(f); if (v + 0 == 0) print u }
        }' "$RUN/ps.snap" 2>/dev/null); do
        case "$PG_UID_EXCL" in *" $_u "*) continue ;; esac
        PG_UID_EXCL="$PG_UID_EXCL$_u "
    done
}

# ============================================================
# 后台清理
# ============================================================
# 只针对用户自装应用。pm list packages -3 会把 com.coloros.alarmclock（闹钟）、
# com.coloros.calendar（日历）这类厂商预装也当第三方，所以还要按厂商前缀排除，
# 否则闹钟被杀就不响了。排除表是白名单机制：宁可漏杀，不可误杀。

pg_list_targets() {
    _now=$(date +%s)
    _mt=$(stat -c %Y "$TGTF" 2>/dev/null)
    [ -z "$_mt" ] && _mt=0
    if [ -s "$TGTF" ] && [ $((_now - _mt)) -lt 300 ]; then
        return 0
    fi
    pm list packages -3 2>/dev/null | sed 's/^package://' > "$RUN/pm3.raw"
    : > "$RUN/tg.new"
    while read -r _p; do
        [ -z "$_p" ] && continue
        case "$_p" in
            # 厂商 / 系统 / 框架：动不得
            com.oplus.*|com.coloros.*|com.oppo.*|com.heytap.*|com.android.*|android|android.*)
                continue ;;
            com.google.*|com.mediatek.*|com.mtk.*|com.qualcomm.*|com.qti.*|com.unisoc.*)
                continue ;;
            # 模块自身生态：杀了会自断手脚
            com.sukisu.*|me.weishu.kernelsu|com.omarea.*|org.frknkrc44.*)
                continue ;;
            io.github.xiaotong6666.fusehide|com.luckyzyx.luckytool|roro.stellar.manager)
                continue ;;
            com.window.hook|top.hookvip.pro|com.aistra.hail)
                continue ;;
        esac
        echo "$_p" >> "$RUN/tg.new"
    done < "$RUN/pm3.raw"
    if [ -s "$RUN/tg.new" ]; then
        mv "$RUN/tg.new" "$TGTF" 2>/dev/null
    fi
    rm -f "$RUN/pm3.raw" "$RUN/tg.new" 2>/dev/null
}

# 杀后台：$1 = adj 阈值，$2 = 标签，$3 = 可选的目标包列表（给了就只杀这些）
pg_kill_bg() {
    _th=$1
    _tag=$2
    _only=$3

    _syscache=" "
    if [ -n "$_only" ]; then
        _tgt=" $(echo "$_only" | tr ',' ' ') "
    else
        pg_list_targets
        _tgt=" "
        [ -s "$TGTF" ] && _tgt=" $(tr '\n' ' ' < "$TGTF") "
        # 厂商后台缓存（欧加系的云服务/统计/AI/互联组件）：只占内存不干正事。
        # 下面给它们单独钉死 adj>=900，任何档位都不会碰更活跃的进程。
        if [ "$SYS_CACHE_CLEAN" = "1" ] && [ -n "$SYS_CACHE_PKGS" ]; then
            _syscache=" $(echo "$SYS_CACHE_PKGS" | tr ',' ' ') "
            _tgt="$_tgt $_syscache"
        fi
    fi
    [ -n "$(echo "$_tgt" | tr -d ' ')" ] || return 0

    pg_build_excl
    _before=$(( $(awk '/^MemAvailable:/{print $2}' /proc/meminfo 2>/dev/null) / 1024 ))

    : > "$RUN/killed.log"
    while read -r _pid _uid _args; do
        case "$_pid" in ''|*[!0-9]*) continue ;; esac
        [ "$_uid" -ge 10000 ] 2>/dev/null || continue
        _base=${_args%%:*}
        [ -z "$_base" ] && continue
        case "$_tgt" in *" $_base "*) ;; *) continue ;; esac

        # 豁免：白名单 / 前台 / 游戏，命中任一就默认整组不动。
        # 唯一例外是白名单应用的「纯缓存子进程」——主进程必须活着，
        # 但 :appbrand0 / :appbrand1 这种小程序运行时可以随时回收。
        _exempt=0
        case "$PG_UID_EXCL" in *" $_uid "*) _exempt=1 ;; esac
        case "$PG_EXCL_STR" in *" $_base "*) _exempt=1 ;; esac
        if [ "$_exempt" = "1" ]; then
            # 前台 / 游戏 uid 不在白名单里，整组不动
            case "$PG_UID_WHITE" in *" $_uid "*) ;; *) continue ;; esac
            [ "$WHITE_SUB_KILL" = "1" ] || continue
            # 必须是 :sub 形式的子进程，主进程（cmdline 里没有冒号）一律跳过
            case "$_args" in
                *:*) _sub="${_args#*:}"; _sub="${_sub%% *}" ;;
                *) continue ;;
            esac
            # 长连接 / 常驻服务类子进程杀了会掉消息、掉推送，白名单里的保护词
            _sublc=$(echo "$_sub" | tr 'A-Z' 'a-z')
            case " $(echo "$WHITE_SUB_KEEP" | tr ',' ' ') " in
                *" $_sublc "*) continue ;;
            esac
        fi

        _adj=$(cat "/proc/$_pid/oom_score_adj" 2>/dev/null)
        [ -z "$_adj" ] && continue
        # 安全网：adj<150 = 前台 / 可见，不论阈值怎么设都不动
        [ "$_adj" -lt 150 ] 2>/dev/null && continue
        _th2=$_th
        case "$_syscache" in *" $_base "*) [ "$_th2" -lt 900 ] && _th2=900 ;; esac
        # 白名单子进程的回收门槛单独设，默认 900（只碰纯缓存），
        # 不能被「常规清理深度 200」带下去，否则会误伤可感知后台
        if [ "$_exempt" = "1" ]; then
            [ "$_th2" -lt "$WHITE_SUB_ADJ" ] && _th2=$WHITE_SUB_ADJ
        fi
        [ "$_adj" -ge "$_th2" ] 2>/dev/null || continue
        if kill -9 "$_pid" 2>/dev/null; then
            echo "$_base(adj=$_adj)" >> "$RUN/killed.log"
        fi
    done < "$RUN/ps.snap"

    _k=0
    if [ -f "$RUN/killed.log" ]; then
        _k=$(wc -l < "$RUN/killed.log" 2>/dev/null)
    fi
    case "$_k" in ''|*[!0-9]*) _k=0 ;; esac
    if [ "$_k" -gt 0 ]; then
        sleep 1
        _after=$(( $(awk '/^MemAvailable:/{print $2}' /proc/meminfo 2>/dev/null) / 1024 ))
        log kill "清理[$_tag adj>=${_th}] 杀掉 ${_k} 个: $(tr '\n' ' ' < "$RUN/killed.log" | cut -c1-260) | 可用 ${_before}M -> ${_after}M"
    else
        # "重点"每 40 秒跑一次，绝大多数轮次都是空转，记日志纯属刷屏——
        # 2000 行日志只能留 22 小时，被这种噪音挤掉的都是要用的历史。
        case "$_tag" in
            重点) ;;
            *)
                # 空转日志 1 小时最多一条：每 10 分钟一条照样把 tidal.log 刷成全是它
                read -r _ku _kr 2>/dev/null < /proc/uptime
                _ku=${_ku%%.*}; _ku=${_ku:-0}
                if [ $(( _ku - ${PG_KILLNOP_TS:-0} )) -ge 3600 ]; then
                    PG_KILLNOP_TS=$_ku
                    log kill "清理[$_tag adj>=${_th}] 无可清理进程（可用 ${_before}M）"
                fi ;;
        esac
    fi
    rm -f "$RUN/killed.log" 2>/dev/null
}

# ============================================================
# 内存状态切换
# ============================================================
set_tight() {
    echo $SHARES_TOP_TIGHT > /dev/cpuctl/top-app/cpu.shares 2>/dev/null
    echo $SHARES_BG_TIGHT  > /dev/cpuctl/background/cpu.shares 2>/dev/null
    if [ ! -f "$VM_ORIG" ]; then
        cat /proc/sys/vm/swappiness > "$VM_ORIG" 2>/dev/null
    fi
    if [ "$MEM_SOFT_LIMIT_ENABLE" = "1" ]; then
        limit=$((MEM_SOFT_LIMIT_MB * 1048576))

        # NO_SWAP_PKGS 由 keep_in_ram 钉 swappiness=0。这里若再给它写 soft_limit
        # 和 MEMCG_SWAP_APP，两个函数会每 5 秒互相覆盖，白折腾还多写几次 memcg。
        # 用户既然点名要它常驻，就整组跳过，本来也不该受软限约束。
        _ns_paths=""
        for _np in $(echo "$NO_SWAP_PKGS" | tr ',' ' '); do
            [ -n "$_np" ] && _ns_paths="$_ns_paths /data/data/$_np"
        done
        _ns_uids=" "
        [ -n "$_ns_paths" ] && _ns_uids=" $(ls -ldn $_ns_paths 2>/dev/null | awk '{print $3}' | tr '\n' ' ')"

        # 一次批量取 background cgroup 全部进程的属主，避免逐 pid fork（本机 fork 约 19ms）
        _bgpaths=""
        for pid in $(cat /dev/cpuctl/background/cgroup.procs 2>/dev/null); do
            _bgpaths="$_bgpaths /proc/$pid"
        done
        _bguids=""
        [ -n "$_bgpaths" ] && _bguids=$(ls -ldn $_bgpaths 2>/dev/null | awk '$3 >= 10000 {print $3}' | sort -u)

        : > "$RUN/tight_uids.txt"
        for uid in $_bguids; do
            # 白名单 / 前台关联：不加软限
            case "$PG_UID_EXCL" in *" $uid "*) continue ;; esac
            case "$_ns_uids"    in *" $uid "*) continue ;; esac
            d="/dev/memcg/apps/uid_$uid"
            [ -d "$d" ] || continue
            [ -f "$d/memory.soft_limit_in_bytes" ] || continue
            if echo "$limit" > "$d/memory.soft_limit_in_bytes" 2>/dev/null; then
                # 分层开着时后台本来就该是激进换出，别在这里退回 100 又让 tier 改回来
                _bgsw=$MEMCG_SWAP_APP
                [ "$MEM_TIER" = "1" ] && _bgsw=$TIER_DROP_SW
                echo "$_bgsw" > "$d/memory.swappiness" 2>/dev/null
                echo "$uid" >> "$RUN/tight_uids.txt"
            fi
        done
        sort -u "$RUN/tight_uids.txt" -o "$RUN/tight_uids.txt" 2>/dev/null
    fi
    # 全局 swappiness：实测这台机器写进去 15 秒内就被 ColorOS 的 hybridswap
    # 改回 100（zram 由厂商托管），所以这一行基本是尽力而为，不能当作生效手段。
    # 真正有效的是下面逐 memcg 的 memory.swappiness，那个不会被系统重置。
    echo 60 > /proc/sys/vm/swappiness 2>/dev/null
}

set_normal() {
    echo $SHARES_TOP > /dev/cpuctl/top-app/cpu.shares 2>/dev/null
    echo $SHARES_BG  > /dev/cpuctl/background/cpu.shares 2>/dev/null
    if [ -f "$VM_ORIG" ]; then
        cat "$VM_ORIG" > /proc/sys/vm/swappiness 2>/dev/null
    else
        echo 100 > /proc/sys/vm/swappiness 2>/dev/null
    fi
    if [ -f "$RUN/tight_uids.txt" ]; then
        # 同上：分层开着时恢复值就是分层目标，不是系统的 100
        _bgsw=$MEMCG_SWAP_APP
        [ "$MEM_TIER" = "1" ] && _bgsw=$TIER_DROP_SW
        while read uid; do
            [ -z "$uid" ] && continue
            d="/dev/memcg/apps/uid_$uid"
            echo $UNLIMITED > "$d/memory.soft_limit_in_bytes" 2>/dev/null
            echo "$_bgsw" > "$d/memory.swappiness" 2>/dev/null
        done < "$RUN/tight_uids.txt"
        rm -f "$RUN/tight_uids.txt" 2>/dev/null
    fi
}

# ============================================================
# 常驻不换出：把指定应用的 memcg swappiness 钉成 0
# 依据：Scene 被换出 86MB 时，GC 要逐页解压，主线程实测卡 9049ms 触发 ANR。
# 只动 memory.swappiness，不碰 soft_limit，不影响其它应用回收。
# ============================================================
keep_in_ram() {
    [ "$NO_SWAP_ENABLE" = "1" ] || return 0
    [ -n "$NO_SWAP_PKGS" ] || return 0
    # 复用 pg_build_excl 那次 ps 快照：4 个包各跑 pidof+stat+cat 是 12 次 fork（实测 255ms），
    # 而快照里 pid 和 uid 都是现成的，整段退化成纯 shell 内建循环（约 10ms）。
    # 快照不存在（关掉了后台清理就没人建）时自己补一次，否则本功能会静默失效。
    if [ ! -s "$RUN/ps.snap" ]; then
        ps -A -o PID,UID,ARGS > "$RUN/ps.snap" 2>/dev/null
    fi
    # 一次 awk 把目标 uid 挑出来，再进 shell 循环。
    # 原来先用 echo|tr|tr 把包名表转成空格分隔（3 次 fork），再对 816 行快照逐行
    # 做字符串匹配——80ms 里有 90% 花在这上面。逗号表直接丢给 awk 自己 split 即可。
    while read -r _u _base; do
        [ -z "$_u" ] && continue
        _d="/dev/memcg/apps/uid_$_u"
        [ -d "$_d" ] || continue
        read -r _sw < "$_d/memory.swappiness" 2>/dev/null
        [ "$_sw" = "0" ] && continue
        echo 0 > "$_d/memory.swappiness" 2>/dev/null && log mem "常驻不换出: $_base (uid=$_u)"
    done <<EOF
$(awk -v np="$NO_SWAP_PKGS" '
    BEGIN { n = split(np, P, ","); for (i = 1; i <= n; i++) if (P[i] != "") want[P[i]] = 1 }
    {
        u = $2 + 0
        if (u < 10000) next
        b = $3; sub(/:.*/, "", b)
        if (!(b in want)) next
        if (u in seen) next
        seen[u] = 1
        print u, b
    }' "$RUN/ps.snap" 2>/dev/null)
EOF
}

# ============================================================
# 内存分层：重要的钉在物理内存，纯后台推进扩展内存（zram）
#
# memcg 按 uid 分组（/dev/memcg/apps/uid_xxx），每个 uid 自己有一套
# memory.swappiness 和 memory.force_shrink_anon。实测三条结论：
#   · swappiness 写进去不会被 ColorOS 覆盖（被锁死的是全局
#     /proc/sys/vm/swappiness，那个 15 秒就被改回 100）
#   · force_shrink_anon 写字节数 = 把这个 cgroup 的 inactive_anon 往 zram 推。
#     实测 173MB 的 app 一次推走 57MB；但只认 inactive_anon，紧接着再推
#     只掉 2.9MB，所以要跟着轮询慢慢来，不能指望一把清空
#   · force_swapin / force_swapout 写进去毫无反应，别指望能把页拉回来；
#     KEEP 组切回前台靠缺页自然回填
#
# 保护面：白名单、游戏、前台、NO_SWAP_PKGS，以及 adj<=TIER_KEEP_ADJ 的
# 所有进程（覆盖"跟前台有关联的后台"，比如 push/播放器/投屏）。
# ============================================================
# 分段落计时：PG_PROFILE=1 时每轮把各段耗时写进 run/prof.log，用来定位谁在烧 CPU。
# 全部走 shell 内建（read / echo 重定向），不 fork，开着也不会污染测量结果。
PG_PROFILE=${PG_PROFILE:-0}
_pf() {
    [ "$PG_PROFILE" = "1" ] || return 0
    read _pt _pr < /proc/uptime
    echo "$1 $_pt" >> "$RUN/prof.raw"
}
_pf_report() {
    [ "$PG_PROFILE" = "1" ] || return 0
    awk 'NR==1{s=$2;p=$2;next}{printf "%s=%dms ", $1, ($2-p)*1000; p=$2}
         END{printf "总计=%dms\n", (p-s)*1000}' "$RUN/prof.raw" >> "$RUN/prof.log"
    if [ "$(wc -l < "$RUN/prof.log" 2>/dev/null)" -gt 40 ]; then
        tail -n 40 "$RUN/prof.log" > "$RUN/prof.tmp" && mv "$RUN/prof.tmp" "$RUN/prof.log"
    fi
}

pg_mem_tier() {
    [ "$MEM_TIER" = "1" ] || return 0
    [ "$MEMCG_V1" = "1" ] || return 0
    _base=/dev/memcg/apps
    [ -d "$_base" ] || return 0

    # 一趟 ps 扫出所有"值得留在物理内存"的 uid：
    # 白名单 + 常驻名单按包名直接匹配（不依赖 PG_UID_EXCL 是否已构建，
    # 那个只在清理时才刷），再按 adj 兜一层，覆盖白名单没列但正被前台用的。
    # 全在 awk 内建里做完，不逐进程 fork。
    _pins=$(echo "$BG_WHITELIST,$NO_SWAP_PKGS" | tr ',' ' ' | tr -s ' ')
    # 直接读 ps 快照，不再自己起一次 ps（68ms）；快照由 keep_in_ram 兜底保证存在
    _lowadj=$(awk -v lim="$TIER_KEEP_ADJ" \
            -v pins="$_pins" '
        BEGIN { n = split(pins, P, " ") }
        $1 ~ /^[0-9]+$/ {
            u = $2 + 0
            if (u < 10000) next
            if (u in seen) next
            pin = 0
            for (i = 1; i <= n; i++) {
                if (P[i] != "" && $0 ~ ("(^| )" P[i] "(:|$)")) { pin = 1; break }
            }
            f = "/proc/" $1 "/oom_score_adj"
            if ((getline v < f) > 0) {
                close(f)
                if (v + 0 <= lim || pin) { seen[u] = 1; print u }
            }
        }' "$RUN/ps.snap" 2>/dev/null | tr '\n' ' ')
    _keep=" $PG_UID_EXCL $_lowadj "

    # 所有 uid 目录的用量一次读完。逐个 cat 要 170 多次 fork，这样只起一个 awk。
    # 小于 10MB 的连 stat 都不读，省掉大部分没内容的空 uid。
    ls -d "$_base"/uid_* 2>/dev/null | awk '
        {
            d = $0
            f = d "/memory.usage_in_bytes"
            if ((getline v < f) > 0) close(f); else v = 0
            if (v + 0 < 10485760) next
            f = d "/memory.swappiness"
            if ((getline s < f) > 0) close(f); else s = -1
            sw = 0; ia = 0
            f = d "/memory.stat"
            while ((getline ln < f) > 0) {
                if (ln ~ /^total_swap /) { split(ln, a, " "); sw = a[2] }
                else if (ln ~ /^total_inactive_anon /) { split(ln, a, " "); ia = a[2] }
            }
            close(f)
            n = split(d, p, "_")
            print p[n], int(v / 1048576), s, int(sw / 1048576), int(ia / 1048576)
        }' > "$RUN/tier.snap" 2>/dev/null

    read -r _now _nr < /proc/uptime
    _now=${_now%%.*}
    case "$_now" in ''|*[!0-9]*) _now=0 ;; esac
    _do_swap=0
    if [ "$TIER_SWAPOUT" = "1" ] && [ $((_now - ${last_tier_swap:-0})) -ge "$TIER_SWAPOUT_SEC" ]; then
        _do_swap=1
        last_tier_swap=$_now
    fi

    _nk=0; _nd=0; _pushed=0; _total=0
    while read -r _u _mb _sw _swmb _inact; do
        [ -z "$_u" ] && continue
        case "$_u" in ''|*[!0-9]*) continue ;; esac
        _total=$((_total + _mb))
        case "$_keep" in
            *" $_u "*)
                # 重要的：钉成 0，不再往 zram 走
                if [ "$_sw" != "0" ]; then
                    echo 0 > "$_base/uid_$_u/memory.swappiness" 2>/dev/null
                    _nk=$((_nk + 1))
                fi
                ;;
            *)
                [ "$_mb" -lt "$TIER_MIN_MB" ] && continue
                if [ "$_sw" != "$TIER_DROP_SW" ]; then
                    echo "$TIER_DROP_SW" > "$_base/uid_$_u/memory.swappiness" 2>/dev/null
                    _nd=$((_nd + 1))
                fi
                # 主动推走：只推已经冷下来的 inactive_anon，小于 8MB 不值得动手
                if [ "$_do_swap" = "1" ] && [ "$_mb" -ge "$TIER_SWAPOUT_MIN_MB" ] && [ "$_inact" -gt 8 ]; then
                    echo $((_inact * 1048576)) > "$_base/uid_$_u/memory.force_shrink_anon" 2>/dev/null
                    _pushed=$((_pushed + _inact))
                fi
                ;;
        esac
    done < "$RUN/tier.snap"

    if [ "$_nk" -gt 0 ] || [ "$_nd" -gt 0 ] || [ "$_pushed" -gt 0 ]; then
        # 分层日志节流：60 秒最多一条（巡检每 20 秒一轮，swappiness 来回切时
        # 原本每轮都写一条把 tidal.log 刷满；实际改动照旧执行，只是少记日志）
        read -r _tl _tr 2>/dev/null < /proc/uptime
        _tl=${_tl%%.*}
        case "$_tl" in ''|*[!0-9]*) _tl=0 ;; esac
        if [ $(( _tl - ${PG_TIER_LOG_TS:-0} )) -ge 60 ]; then
            PG_TIER_LOG_TS=$_tl
            log mem "分层：钉物理 $_nk 个 / 转 zram $_nd 个 / 推走 ${_pushed}MB（在管 ${_total}MB）"
        fi
    fi
}

# 启动自愈：解除上次残留软限
if [ -f "$RUN/tight_uids.txt" ]; then
    while read _uid; do
        [ -z "$_uid" ] && continue
        _d="/dev/memcg/apps/uid_$_uid"
        echo $UNLIMITED > "$_d/memory.soft_limit_in_bytes" 2>/dev/null
        [ "$MEMCG_V1" = "1" ] && echo 100 > "$_d/memory.swappiness" 2>/dev/null
    done < "$RUN/tight_uids.txt"
    rm -f "$RUN/tight_uids.txt" 2>/dev/null
    log mem "启动自愈：已解除上次残留的软限"
fi
# 上次若恰好在紧张态被杀，vm.swappiness 会停在 60，这里还原成记录过的基准值
if [ -f "$VM_ORIG" ]; then
    _vm=$(cat "$VM_ORIG" 2>/dev/null)
    if [ -n "$_vm" ] && [ "$(cat /proc/sys/vm/swappiness 2>/dev/null)" != "$_vm" ]; then
        cat "$VM_ORIG" > /proc/sys/vm/swappiness 2>/dev/null
        log mem "启动自愈：swappiness 还原为 $_vm"
    fi
fi

# 游戏是否在运行
game_running() {
    [ -z "$GAME_RULES" ] && return 1
    for pkg in $GAME_PKGS; do
        [ -z "$pkg" ] && continue
        pidof "$pkg" >/dev/null 2>&1 && return 0
    done
    return 1
}

# ============================================================
# 手搓调度器：动态锁频（通用，不绑定机型）
#
# 为什么自己写：这台机器实测 sugov_ext 在 sched_util_clamp_min=1024 下永远
# 看到满负载，空闲也顶在 1.8/2.2GHz；改成 0 又走另一个极端，util 在 0 和满值
# 之间大幅摆动，频率只在最低和最高两端跳，中间档全跳过。conservative 稳是稳，
# 但小核 77% 时间顶在 max，反而更费电。自己算利用率，档位和滞回都能控。
#
# 通用性：不写死任何 cpu 编号。
#   - 集群靠 /sys/devices/system/cpu/cpu[0-9]*/cpufreq/related_cpus 去重得出，
#     最多三组（小核 / 中核 / 大核）。
#   - GPU 先扫 /sys/class/devfreq 找 mali/gpu/kgsl/3d0 节点，再退回
#     /sys/class/kgsl/kgsl-3d0，两者都没有就判定为"不可控"。
#   - uclamp 只在 /proc/sys/kernel/sched_util_clamp_min 可写时启用。
#   探不到的项全部记 0 写进 run/sched_caps，前端据此把对应控件置灰禁用，
#   绝不假装能改。
#
# 调频方式（v1.61 线性调度）：
#   CPU / GPU 各一条线性线（负载 0~100% → 硬件最低~最高频），吸附真实 OPP 表；
#   四档模式 = 在 OPP 索引上整体「向上/向下偏移 N 档」（偏移量 WebUI 可调）；
#   负载先过强度可调的 EMA 抖动过滤；频点变化按「全量程过渡时间」限速滑行
#   （默认 1500ms 从最低到最高/反向，0.5s 一拍）；目标卡在两档正中时
#   省电/均衡取较低档，性能/极速取较高档。
# 档位：powersave / balance / performance / fast，与 Scene 的
# 性能配置一一对应。Scene 只写 run/sched_mode（通过 /data/powercfg.sh），
# 模块下一拍切换，Scene 自己不再写任何 sysfs，两边不再互相顶。
# ============================================================
PG_NCL=0
PG_HAS_CPUFREQ=0
PG_CL0=; PG_CL1=; PG_CL2=
PG_CL0_MIN=; PG_CL0_MAX=; PG_CL1_MIN=; PG_CL1_MAX=; PG_CL2_MIN=; PG_CL2_MAX=
PG_CL0_FQ=; PG_CL1_FQ=; PG_CL2_FQ=
PG_CL0_OPPS=; PG_CL1_OPPS=; PG_CL2_OPPS=
PG_GPU_NODE=; PG_GPU_MIN=; PG_GPU_MAX=; PG_GPU_KIND=none; PG_GPU_FQ=; PG_GPU_GOV=; PG_GPU_LAST_MAX=
PG_GPU_OPPS=
PG_HAS_UCLAMP=0
PG_LOAD0=; PG_LOAD1=; PG_LOAD2=      # 各 CPU 簇（大中小核簇）过滤后的负载（0~100）
PG_CPU_RAW0=0; PG_CPU_RAW1=0; PG_CPU_RAW2=0   # 各簇瞬时负载（波形用）
PG_GPU_LOAD=; PG_GPU_RAW=0           # GPU 过滤后 / 瞬时负载（三拍中值）
PG_GRAW_A=; PG_GRAW_B=                   # GPU 原始采样前两拍（中值过滤用）
PG_TRD_0=0; PG_TRD_1=0; PG_TRD_2=0; PG_TRD_G=0   # 各通道连续同向趋势计数（带符号）
PG_TRN_0=0; PG_TRN_1=0; PG_TRN_2=0; PG_TRN_G=0   # 各通道同向累计净变化（带符号；变化点检测用）
PG_HOLD_0=0; PG_HOLD_1=0; PG_HOLD_2=0; PG_HOLD_G=0   # 各通道升频驻留截止时刻（ms，PG_NOW 同源）
PG_BASE_0=; PG_BASE_1=; PG_BASE_2=; PG_BASE_G=       # 各通道长窗基线（双时间尺度突发检测）
PG_BB_0=0; PG_BB_1=0; PG_BB_2=0; PG_BB_G=0           # 各通道剩余突发拍数（>0 时升频用快方向过渡）
PG_TOUCH_NAME=; PG_TOUCH_LAST=; PG_TOUCH_UNTIL=0     # 触摸中断名 / 上次计数 / boost 窗口截止(ms)
PG_GPU_UTIL_SRC=                     # GPU 负载节点（探测：MTK GED / 高通 kgsl 等）
PG_TG_0=; PG_TG_1=; PG_TG_2=; PG_TG_G=   # 各 CPU 簇 / GPU 当前滑行档索引
PG_MODE=; PG_OFF=0; PG_TIE=low; PG_SLOWDIR=up; PG_LAST_MS=
PG_TICKN=0
PG_LOG_TS=0

# ---------- 能力探测：把"这台机器能控什么"写成 run/sched_caps ----------
pg_probe_caps() {
    PG_NCL=0
    PG_HAS_CPUFREQ=0
    PG_CL0=; PG_CL1=; PG_CL2=
    PG_CL0_MIN=; PG_CL0_MAX=; PG_CL1_MIN=; PG_CL1_MAX=; PG_CL2_MIN=; PG_CL2_MAX=
    PG_CL0_OPPS=; PG_CL1_OPPS=; PG_CL2_OPPS=

    # 集群：related_cpus 相同的 cpu 属于同一集群，按首次出现顺序编号
    _seen=
    for _d in /sys/devices/system/cpu/cpu[0-9]*/cpufreq; do
        [ -d "$_d" ] || continue
        [ -w "$_d/scaling_max_freq" ] || continue
        [ -w "$_d/scaling_min_freq" ] || continue
        _rel=$(cat "$_d/related_cpus" 2>/dev/null)
        if [ -z "$_rel" ]; then
            _rel=${_d%/cpufreq}
            _rel=${_rel##*/cpu}
        fi
        _rel=$(printf '%s' "$_rel" | tr ',' ' ')
        case " $_seen " in *" $_rel "*) continue ;; esac
        _seen="$_seen $_rel"
        _lo=$(cat "$_d/cpuinfo_min_freq" 2>/dev/null)
        [ -z "$_lo" ] && _lo=$(cat "$_d/scaling_min_freq" 2>/dev/null)
        _hi=$(cat "$_d/cpuinfo_max_freq" 2>/dev/null)
        [ -z "$_hi" ] && _hi=$(cat "$_d/scaling_max_freq" 2>/dev/null)
        [ -z "$_hi" ] && continue
        # 存一份降序频率表，写频前把目标吸附到真实档位（写表外的值内核会取整）
        # 兼容：部分机型没有 scaling_available_frequencies，回退 boost 表 / time_in_state / 两端点
        _fq=$(cat "$_d/scaling_available_frequencies" 2>/dev/null)
        [ -z "$_fq" ] && _fq=$(cat "$_d/scaling_boost_frequencies" 2>/dev/null)
        if [ -z "$_fq" ] && [ -r "$_d/stats/time_in_state" ]; then
            _fq=$(awk '$1 > 0 { print $1 }' "$_d/stats/time_in_state" 2>/dev/null | tr '\n' ' ')
        fi
        [ -z "$_fq" ] && _fq="$_lo $_hi"
        # 线性调度用升序 OPP 表（索引 0=最低档 … 最后一档=最高频）
        _ops=$(printf '%s' "$_fq" | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -n | tr '\n' ' ')
        case "$PG_NCL" in
            0) PG_CL0="$_rel"; PG_CL0_MIN=$_lo; PG_CL0_MAX=$_hi; PG_CL0_FQ=$_fq; PG_CL0_OPPS=$_ops ;;
            1) PG_CL1="$_rel"; PG_CL1_MIN=$_lo; PG_CL1_MAX=$_hi; PG_CL1_FQ=$_fq; PG_CL1_OPPS=$_ops ;;
            2) PG_CL2="$_rel"; PG_CL2_MIN=$_lo; PG_CL2_MAX=$_hi; PG_CL2_FQ=$_fq; PG_CL2_OPPS=$_ops ;;
            *) continue ;;
        esac
        PG_NCL=$((PG_NCL + 1))
    done
    [ "$PG_NCL" -gt 0 ] && PG_HAS_CPUFREQ=1

    # GPU：devfreq 优先，kgsl 兜底
    PG_GPU_NODE=; PG_GPU_MIN=; PG_GPU_MAX=; PG_GPU_KIND=none; PG_GPU_FQ=; PG_GPU_GOV=; PG_GPU_LAST_MAX=; PG_GPU_OPPS=
    for _g in /sys/class/devfreq/*; do
        [ -d "$_g" ] || continue
        case "${_g##*/}" in
            *mali*|*gpu*|*kgsl*|*3d0*|*gpufreq*) ;;
            *) continue ;;
        esac
        [ -w "$_g/max_freq" ] || [ -w "$_g/min_freq" ] || continue
        # available_frequencies 是降序的真实 OPP 表，写频前必须吸附到表内档位。
        # 实测往表外写 660000000 会被内核转成 20453000 这种莫名其妙的值。
        _fq=$(cat "$_g/available_frequencies" 2>/dev/null)
        _gmax=$(printf '%s' "$_fq" | tr ' ' '\n' | sort -n | tail -1)
        [ -z "$_gmax" ] && _gmax=$(cat "$_g/max_freq" 2>/dev/null)
        [ -z "$_gmax" ] && continue
        _gmin=$(printf '%s' "$_fq" | tr ' ' '\n' | sort -n | head -1)
        [ -z "$_gmin" ] && _gmin=$(cat "$_g/min_freq" 2>/dev/null)
        PG_GPU_NODE=$_g
        PG_GPU_KIND=devfreq
        PG_GPU_MAX=$_gmax
        PG_GPU_MIN=${_gmin:-0}
        PG_GPU_FQ=$_fq
        # GPU 线性调度 OPP 表：转 MHz 升序（GPU 频率到 1.1GHz，用 MHz 做乘除防 32 位溢出）
        PG_GPU_OPPS=$(printf '%s' "$_fq" | tr ' ' '\n' | awk '$1 > 0 { print int($1 / 1000000) }' | sort -n | uniq | tr '\n' ' ')
        if [ -z "$PG_GPU_OPPS" ]; then
            _gm=$(( ${PG_GPU_MIN:-0} / 1000000 )); _gx=$(( ${PG_GPU_MAX:-0} / 1000000 ))
            [ "$_gx" -gt "$_gm" ] && PG_GPU_OPPS="$_gm $_gx"
        fi
        # 挑一个真正按负载动态调的调速器。dummy 是固定频率，等于没调速，
        # 这台机器出厂就是 dummy，GPU 要么吊在最低频要么顶在最高频。
        _avail=$(cat "$_g/available_governors" 2>/dev/null)
        # 这里记的是「动态调频态的基准 governor」。performance / userspace /
        # powersave 都是"被锁频"的状态，不是出厂态 —— 如果上次进程是被强杀在
        # 锁频态里，探测读到的就是 performance，把它当基准的话退出游戏后
        # 还原成 performance，GPU 就永远顶在满频。统一归到 dummy（MTK 默认，
        # 调频权在 GED 手里）。
        PG_GPU_GOV=$(cat "$_g/governor" 2>/dev/null)
        case "$PG_GPU_GOV" in
            ""|performance|userspace|powersave) PG_GPU_GOV=dummy ;;
        esac
        break
    done
    if [ -z "$PG_GPU_NODE" ] && [ -w /sys/class/kgsl/kgsl-3d0/max_gpuclk ]; then
        _gmax=$(cat /sys/class/kgsl/kgsl-3d0/max_gpuclk 2>/dev/null)
        if [ -n "$_gmax" ]; then
            PG_GPU_NODE=/sys/class/kgsl/kgsl-3d0
            PG_GPU_KIND=kgsl
            PG_GPU_MAX=$_gmax
            PG_GPU_MIN=$(cat /sys/class/kgsl/kgsl-3d0/min_gpuclk 2>/dev/null)
            [ -z "$PG_GPU_MIN" ] && PG_GPU_MIN=0
        fi
    fi

    # GED（Graphics Engine Driver）：MTK 在 /sys/kernel/ged/hal 下暴露的
    # 游戏/图像调度接口。Mali 的 devfreq governor 是 dummy，真正决定
    # "这一帧该跑多高"的是 GED 自己，所以对接 GED 比压 devfreq 更贴近驱动。
    # 这里只探 gpu_boost_level 一个口子：它最稳、语义最明确（0 = 不干预，
    # 正数 = 拉高 dvfs 档位），其余 dvfs_margin_value 之类改了会连带影响待机功耗，
    # 不值得为了几帧手感去赌。
    PG_GED_BOOST=; PG_GED_BOOST_LV=6; PG_GED_LAST=
    if [ -e /sys/kernel/ged/hal/gpu_boost_level ]; then
        if echo 0 > /sys/kernel/ged/hal/gpu_boost_level 2>/dev/null; then
            PG_GED_BOOST=/sys/kernel/ged/hal/gpu_boost_level
        fi
    fi

    # GPU 负载来源：各平台暴露位置不同，探测一次记住
    #   MTK  GED: /sys/kernel/ged/hal/gpu_utilization（第一字段百分比）
    #   高通 : /sys/class/kgsl/kgsl-3d0/gpu_busy_percentage（"12 %"）等
    PG_GPU_UTIL_SRC=
    for _up in /sys/kernel/ged/hal/gpu_utilization \
               /sys/class/kgsl/kgsl-3d0/gpu_busy_percentage \
               /sys/devices/platform/kgsl-3d0.0/kgsl/kgsl-3d0/gpu_busy_percentage \
               /sys/class/kgsl/kgsl-3d0/devfreq/gpu_busy_percentage \
               /sys/kernel/gpu/gpu_busy; do
        [ -r "$_up" ] && { PG_GPU_UTIL_SRC=$_up; break; }
    done

    # 触摸中断名：/proc/interrupts 里以 touch 开头的字段（MTK 常见 "touch-00"），
    # 每拍读它的中断计数增量判断「正在摸屏」，做触摸 boost；找不到就留空自动跳过。
    PG_TOUCH_NAME=
    if [ -r /proc/interrupts ]; then
        PG_TOUCH_NAME=$(awk '{ for (i=1; i<=NF; i++) if ($i ~ /^touch/) { print $i; exit } }' /proc/interrupts 2>/dev/null)
    fi

    # 调速器基准：记下出厂/用户当前的 governor，守护时只往这个值上还原。
    # 不能硬写 sugov_ext —— 别的机型可能是 schedutil 或别家的私有调速器。
    _gc0=${PG_CL0%% *}; [ -z "$_gc0" ] && _gc0=0
    PG_GOV_BASE=$(cat "/sys/devices/system/cpu/cpu$_gc0/cpufreq/scaling_governor" 2>/dev/null)

    # uclamp 全局下限：很多 ROM 不给写，探一下再决定是否启用
    if [ -w /proc/sys/kernel/sched_util_clamp_min ]; then
        PG_HAS_UCLAMP=1
    else
        PG_HAS_UCLAMP=0
    fi

    {
        echo "CPU_CLUSTERS=$PG_NCL"
        echo "CPUFREQ=$PG_HAS_CPUFREQ"
        echo "UCLAMP=$PG_HAS_UCLAMP"
        echo "GPU_KIND=$PG_GPU_KIND"
        echo "GPU_GOV=$PG_GPU_GOV"
        echo "GPU_MIN=$PG_GPU_MIN"
        echo "GPU_MAX=$PG_GPU_MAX"
        echo "CL0=$PG_CL0"
        echo "CL1=$PG_CL1"
        echo "CL2=$PG_CL2"
        echo "CL0_MIN=$PG_CL0_MIN"
        echo "CL1_MIN=$PG_CL1_MIN"
        echo "CL2_MIN=$PG_CL2_MIN"
        echo "CL0_MAX=$PG_CL0_MAX"
        echo "CL1_MAX=$PG_CL1_MAX"
        echo "CL2_MAX=$PG_CL2_MAX"
        echo "CL0_OPPS=$PG_CL0_OPPS"
        echo "CL1_OPPS=$PG_CL1_OPPS"
        echo "CL2_OPPS=$PG_CL2_OPPS"
        echo "GPU_OPPS=$PG_GPU_OPPS"
    } > "$RUN/sched_caps" 2>/dev/null

    if [ -n "$PG_GED_BOOST" ]; then _gedok=可写; else _gedok=不可用; fi
    log sched "能力探测：集群 $PG_NCL（${PG_CL0:-无}|${PG_CL1:-无}|${PG_CL2:-无}） GPU=$PG_GPU_KIND(${PG_GPU_MAX:-0}) GED=$_gedok uclamp=$PG_HAS_UCLAMP"
}

# ---------- 档位上限 ----------
pg_mode_offset() {   # $1=模式名 → PG_OFF 档位偏移(可负) / PG_TIE 平局偏好(low|high) / PG_SLOWDIR 慢方向(up|down)
    # 省电/均衡 = 慢升快降（慢方向 up）；性能/极速 = 快升慢降（慢方向 down）
    case "$1" in
        powersave)   PG_OFF=${SCHED_POWERSAVE_STEP:-0};   PG_TIE=${SCHED_TIE_POWERSAVE:-low};   PG_SLOWDIR=up ;;
        balance)     PG_OFF=${SCHED_BALANCE_STEP:-0};     PG_TIE=${SCHED_TIE_BALANCE:-low};     PG_SLOWDIR=up ;;
        performance) PG_OFF=${SCHED_PERFORMANCE_STEP:-0}; PG_TIE=${SCHED_TIE_PERFORMANCE:-high}; PG_SLOWDIR=down ;;
        fast)        PG_OFF=${SCHED_FAST_STEP:-0};        PG_TIE=${SCHED_TIE_FAST:-high};       PG_SLOWDIR=down ;;
        *)           PG_OFF=0; PG_TIE=low; PG_SLOWDIR=up ;;
    esac
}

# ---------- 写频点 ----------
# $1=集群成员  $2=min  $3=max
# 顺序必须"先 max 后 min"：先抬 min 的话，一旦新 min 高于旧 max 会出现瞬时
# min>max（实测读到过 1500000-1200000），内核的钳制行为各家不一样，别赌。
#
# v1.42：同一 policy 下所有 cpu 的 scaling_*_freq 都指向同一个文件
# （readlink 实测 cpu0..cpu5 → cpufreq/policy0/scaling_max_freq），
# 写一个等于写全部。v1.41 及以前遍历 6 个小核写 6 次、2 个大核写 2 次，
# 1 秒一拍就是每秒 8 次无意义的 sysfs 写，纯烧电。现在每簇只写一次。
pg_cpu_push() {
    _c=${1%% *}
    [ -n "$_c" ] || return 0
    # 动态变量名只能用 eval 取：${PG_WRMAX_$_c} 在 mksh 里不是间接引用，
    # 会原样当成一个字面量变量名，取出来永远是空 —— 结果是"每次都写"。
    eval "_pmax=\$PG_WRMAX_$_c"
    eval "_pmin=\$PG_WRMIN_$_c"
    if [ "$3" != "$_pmax" ]; then
        echo "$3" > "/sys/devices/system/cpu/cpu$_c/cpufreq/scaling_max_freq" 2>/dev/null
        eval "PG_WRMAX_$_c=\$3"
    fi
    if [ "$2" != "$_pmin" ]; then
        echo "$2" > "/sys/devices/system/cpu/cpu$_c/cpufreq/scaling_min_freq" 2>/dev/null
        eval "PG_WRMIN_$_c=\$2"
    fi
}

# 值裁剪：$1=目标 $2=下限 $3=上限 → PG_V
pg_clamp() {
    PG_V=$1
    [ -n "$2" ] && [ "$PG_V" -lt "$2" ] && PG_V=$2
    [ -n "$3" ] && [ "$PG_V" -gt "$3" ] && PG_V=$3
    return 0
}

# 把一个目标值推到所有集群。集群数与档位上限的映射：
#   1 集群 → 用大核上限（单集群机器不分大小核）
#   2 集群 → cl0 小核，cl1 大核
#   3 集群 → cl0 小核，cl1 取两者均值，cl2 大核
#
# 只压天花板：max 给「目标 ×1.35」（封顶到档位上限），min 一律放回硬件最低。
#
# 为什么不锁 min：早先版本把 min 也锁到目标值，等于把频率钉死在一个点上，
# 下一拍目标一变就是一次硬跳——读数上就是 650/810/1064 几个值来回闪。
# 而且 min 一抬，内核 governor 就没了往下走的余地，只能照着我们给的台阶跳。
# 现在 min 恒为硬件最低、只动 max，频点由 governor 在 [最低, 天花板] 之间
# 自己渐变，我们只负责"这一档最高能到哪"。同样的负载下观感平滑得多。
# OPPO 那套动态抬 min（900M/1.2G/1.5G 三个台阶）也正是"一闪一闪"的元凶，
# 每拍照写一次 min=硬件最低，顺便就把它压回去了。
# 锁频写点：把一簇的 scaling_min_freq 与 scaling_max_freq 写成同一个值。
# 写序按方向选：降频先写 min 再写 max，升频先写 max 再写 min，避免瞬时
# min>max 被内核拒掉（拒掉后读回还是旧值会一直卡住）。读用 read 内建，不 fork。
pg_cpu_lock() {   # $1=集群成员  $2=目标频率（已 snap 到 OPP）
    _c=${1%% *}
    [ -n "$_c" ] || return 0
    _f=$2
    [ -n "$_f" ] || return 0
    _fq="/sys/devices/system/cpu/cpu$_c/cpufreq"
    [ -r "$_fq/scaling_min_freq" ] || return 0
    IFS= read -r _cmin < "$_fq/scaling_min_freq" 2>/dev/null
    IFS= read -r _cmax < "$_fq/scaling_max_freq" 2>/dev/null
    [ "$_cmin" = "$_f" ] && [ "$_cmax" = "$_f" ] && return 0
    case "$_cmin" in ''|*[!0-9]*) _cmin=$_f ;; esac
    if [ "$_f" -lt "$_cmin" ]; then
        echo "$_f" > "$_fq/scaling_min_freq" 2>/dev/null
        echo "$_f" > "$_fq/scaling_max_freq" 2>/dev/null
    else
        echo "$_f" > "$_fq/scaling_max_freq" 2>/dev/null
        echo "$_f" > "$_fq/scaling_min_freq" 2>/dev/null
    fi
    IFS= read -r _cmin < "$_fq/scaling_min_freq" 2>/dev/null
    IFS= read -r _cmax < "$_fq/scaling_max_freq" 2>/dev/null
    if [ "$_cmin" != "$_f" ] || [ "$_cmax" != "$_f" ]; then
        echo "$_f" > "$_fq/scaling_min_freq" 2>/dev/null
        echo "$_f" > "$_fq/scaling_max_freq" 2>/dev/null
    fi
    eval "PG_WRMAX_$_c=\$_f"
    eval "PG_WRMIN_$_c=\$_f"
    return 0
}

# CPU 锁定频率：每簇把 min=max 写成同一个频点（每秒由 tick 重新计算后再锁）。
# v1.50 之前是「min 放硬件最低、只写 max 天花板」，由 governor 在区间里自己走；
# 现在按用户要求改成单点锁频，等价于把 governor 的决策权收回到模块手里。
# 目标先按档位上限裁剪，再吸附到真实 OPP 频点，避免写表外值。
# ============================================================
# v1.70 线性调度核心（负载波形 → 频率）
#   CPU / GPU 各按自己的负载（0~100%，经对称抖动过滤）线性映射到硬件
#   最低频~最高频：f = fmin + (fmax - fmin) * load / 100；
#   再按「档位偏移」在真实 OPP 表上平移 N 档后吸附到最接近档位；
#   正好卡在两档频率正中（2*delta == span）时按模式偏好取低/高档；
#   频点变化按「全量程过渡时间」限速：快/慢方向各自一个时间，
#   慢方向随档位（省电/均衡慢升快降，性能/极速快升慢降）；
#   每 0.3s 一拍内拆 4 个子步推进（按真实间隔推进），升降都能看到逐档台阶。
#   负载历史波形逐拍记录在 run/load_hist，供 WebUI 示波器预览。
# ============================================================
# 抖动过滤（升降完全对称、缓升缓降，强度由 F=SCHED_FILTER 0~10 控制）：
#   F=0 直通；F 越大越平滑。
#   死区 dead = (F+1)/3：|本次-旧| ≤ dead 的微小纹波不跟（F=10 时 ±3% 内不动）
#   其余无论幅度多大都走同一档 EMA (旧×F + 新)/(F+1) 四舍五入——不再有「大跳变走快道」，
#   剧烈抖动（20↔85 来回）也只按 1/11 慢慢挪，不会一拍一个尖峰。
#   趋势确认（借 CUSUM 变化点检测的思路）：PG_TRN 累计「同向」的净变化（方向翻转即清零），
#   只有「连续同向 ≥3 拍 且 累计净变 ≥ dead*4」或「连续同向 ≥6 拍」才认为负载真在朝一个方向走，
#   有效权重降为 F//3（F=10→3，每拍 ~1/4 差距）；方向一翻转或进死区立即清零复位到 F。
#   来回抖动每次反向把累计清零，永远够不到确认线 —— 抖不穿；真实阶跃/斜坡 3 拍就能确认。
#   每通道一个带符号趋势计数 PG_TRD_<通道>：正=连续上升拍数，负=连续下降拍数。
pg_filt() {   # $1=上一次过滤值(可空)  $2=本拍瞬时值  $3=F(0=直通)  $4=通道标记(0/1/2/G) → PG_F
    _rv=$2
    case "$_rv" in ''|*[!0-9]*) _rv=0 ;; esac
    [ "$_rv" -gt 100 ] && _rv=100
    _ch=${4:-X}
    if [ -z "$1" ]; then PG_F=$_rv; eval "PG_TRD_$_ch=0; PG_TRN_$_ch=0"; return 0; fi
    _fw=${3:-3}
    case "$_fw" in ''|*[!0-9]*) _fw=3 ;; esac
    if [ "$_fw" -le 0 ]; then PG_F=$_rv; eval "PG_TRD_$_ch=0; PG_TRN_$_ch=0"; return 0; fi
    [ "$_fw" -gt 10 ] && _fw=10
    _dead=$(( (_fw + 1) / 3 ))
    eval "_trd=\${PG_TRD_$_ch:-0}"
    eval "_trn=\${PG_TRN_$_ch:-0}"
    _d=$(( _rv - $1 ))
    _fd=$_d; [ "$_fd" -lt 0 ] && _fd=$(( -_fd ))
    if [ "$_fd" -le "$_dead" ]; then
        # 死区：小纹波直接忽略，趋势与累计清零
        PG_F=$1; _trd=0; _trn=0
    else
        if [ "$_d" -gt 0 ]; then
            if [ "$_trd" -gt 0 ]; then _trd=$(( _trd + 1 )); else _trd=1; _trn=0; fi
            if [ "$_trn" -gt 0 ]; then _trn=$(( _trn + _d )); else _trn=$_d; fi
        else
            if [ "$_trd" -lt 0 ]; then _trd=$(( _trd - 1 )); else _trd=-1; _trn=0; fi
            if [ "$_trn" -lt 0 ]; then _trn=$(( _trn + _d )); else _trn=$_d; fi
        fi
        _an=$_trn; [ "$_an" -lt 0 ] && _an=$(( -_an ))
        _at=$_trd; [ "$_at" -lt 0 ] && _at=$(( -_at ))
        _thr=$(( _dead * 4 )); [ "$_thr" -lt 6 ] && _thr=6
        _fe=$_fw
        if { [ "$_at" -ge 3 ] && [ "$_an" -ge "$_thr" ]; } || [ "$_at" -ge 6 ]; then
            _fe=$(( _fw / 3 )); [ "$_fe" -lt 1 ] && _fe=1
        fi
        PG_F=$(( ($1 * _fe + _rv + (_fe + 1) / 2) / (_fe + 1) ))
        [ "$PG_F" -gt 100 ] && PG_F=100
    fi
    eval "PG_TRD_$_ch=$_trd; PG_TRN_$_ch=$_trn"
    return 0
}

# 升频驻留（借 interactive 的 hispeed 驻留 / boost hold 思路）：
#   目标高于当前滑行档 → 刷新该通道驻留截止 = now + SCHED_HOLD_MS；
#   驻留未到期且目标低于当前档 → 压住不降（输出当前档）；只拦下降不拦上升。
pg_hold() {   # $1=通道 key(0/1/2/G)  $2=目标档  $3=now(ms) → PG_HT(驻留后的目标)
    PG_HT=$2
    _hms=${SCHED_HOLD_MS:-600}
    case "$_hms" in ''|*[!0-9]*) _hms=600 ;; esac
    [ "$_hms" -gt 0 ] || return 0
    eval "_hc=\${PG_TG_$1:-}"
    [ -n "$_hc" ] || return 0
    if [ "$2" -gt "$_hc" ]; then
        eval "PG_HOLD_$1=\$(( $3 + _hms ))"
    elif [ "$2" -lt "$_hc" ]; then
        eval "_hd=\${PG_HOLD_$1:-0}"
        [ "$3" -lt "$_hd" ] && PG_HT=$_hc
    fi
    return 0
}

# 双时间尺度突发 + 低谷突醒（借 WALT burst 思路）：
#   PG_BASE_<ch>：长窗基线（过滤后负载的慢 EMA，时间常数 ~16 拍≈4.8s）。
#   突发：过滤值高出基线 ≥ SCHED_BURST_GAP → 记 3 拍突发（PG_BB），并把基线吸附到当前值防连触；
#         突发期内该通道上升方向改用快方向过渡（豁免慢升）。抖动早被过滤压平，抬不过基线+gap，不会误触。
#   低谷突醒：过滤值 ≤20（低谷）且原始值比它猛跳 ≥ SCHED_WAKE_JUMP → 直接跳过一半（把慢滤波拖住的
#         第一拍抬起来），同时记 3 拍突发。阈值大才触发。
pg_burst() {   # $1=ch  $2=raw  $3=过滤后负载 → PG_BF(新负载) / PG_BB(本拍突发剩余拍数)
    _ch=$1; _raw=$2; _ld=$3
    case "$_raw" in ''|*[!0-9]*) _raw=0 ;; esac
    case "$_ld"  in ''|*[!0-9]*) _ld=0 ;; esac
    [ "$_raw" -gt 100 ] && _raw=100
    [ "$_ld"  -gt 100 ] && _ld=100
    _gap=${SCHED_BURST_GAP:-22}; case "$_gap" in ''|*[!0-9]*) _gap=22 ;; esac
    [ "$_gap" -gt 50 ] && _gap=50
    _wj=${SCHED_WAKE_JUMP:-40}; case "$_wj" in ''|*[!0-9]*) _wj=40 ;; esac
    [ "$_wj" -gt 80 ] && _wj=80
    eval "_bb=\${PG_BB_$_ch:-0}"
    [ "$_bb" -gt 0 ] && _bb=$(( _bb - 1 ))
    eval "_base=\${PG_BASE_$_ch:-}"
    if [ -z "$_base" ]; then
        _base=$_ld
    else
        # 低谷突醒：仍在低谷却突然大幅起跳
        if [ "$_wj" -gt 0 ] && [ "$_ld" -le 20 ] && [ $(( _raw - _ld )) -ge "$_wj" ]; then
            _ld=$(( _ld + (_raw - _ld) / 2 ))
            _bb=3
        fi
        # 长窗基线慢 EMA（+8 四舍五入）
        _base=$(( (15 * _base + _ld + 8) / 16 ))
        # 突发：过滤值明显高出基线
        if [ "$_gap" -gt 0 ] && [ $(( _ld - _base )) -ge "$_gap" ]; then
            _bb=3
            _base=$_ld
        fi
    fi
    eval "PG_BASE_$_ch=$_base; PG_BB_$_ch=$_bb"
    PG_BF=$_ld; PG_BB=$_bb
    return 0
}

pg_line_pick() {
    # $1=负载 0..100  $2=升序 OPP 表  $3=档位偏移(可负)  $4=平局偏好 low|high
    # 输出：PG_N=档数  PG_I=吸附档索引  PG_V=对应频率
    _ld=$1; _ops=$2; _off=$3; _pref=$4
    PG_V=; PG_I=0; PG_N=0
    [ -n "$_ops" ] || return 0
    _n=0; _fmin=; _fmax=
    for _f in $_ops; do
        [ -z "$_fmin" ] && _fmin=$_f
        _fmax=$_f
        _n=$(( _n + 1 ))
    done
    PG_N=$_n
    [ "$_n" -gt 0 ] || return 0
    [ "$_ld" -lt 0 ] && _ld=0
    [ "$_ld" -gt 100 ] && _ld=100
    # 线性线：负载 0 → fmin，负载 100 → fmax，中间线性插值
    _ft=$(( _fmin + (_fmax - _fmin) * _ld / 100 ))
    # 找到线值所在的 OPP 区间 [i, i+1]，记下区间内偏移 delta / 区间宽 span
    _i=0; _delta=0; _span=1
    if [ "$_ft" -gt "$_fmin" ]; then
        _k=0; _prev=$_fmin
        for _f in $_ops; do
            if [ "$_k" -gt 0 ] && [ "$_ft" -le "$_f" ]; then
                _i=$(( _k - 1 ))
                _delta=$(( _ft - _prev ))
                _span=$(( _f - _prev ))
                break
            fi
            _prev=$_f
            _k=$(( _k + 1 ))
        done
    fi
    # 档位偏移：在 OPP 索引空间平移 N 档（保留区间内相对位置）
    _j=$(( _i + _off ))
    if [ "$_j" -lt 0 ]; then
        _pick=0
    elif [ "$_j" -ge $(( _n - 1 )) ]; then
        _pick=$(( _n - 1 ))
    elif [ $(( _delta * 2 )) -gt "$_span" ]; then
        _pick=$(( _j + 1 ))
    elif [ $(( _delta * 2 )) -lt "$_span" ]; then
        _pick=$_j
    else
        case "$_pref" in high) _pick=$(( _j + 1 )) ;; *) _pick=$_j ;; esac
    fi
    PG_I=$_pick
    _k=0
    for _f in $_ops; do
        if [ "$_k" -eq "$_pick" ]; then PG_V=$_f; break; fi
        _k=$(( _k + 1 ))
    done
    return 0
}

pg_opp_val() {   # $1=升序 OPP 表  $2=索引 → PG_V（取不到为空）
    PG_V=
    _k=0
    for _f in $1; do
        if [ "$_k" -eq "$2" ]; then PG_V=$_f; return 0; fi
        _k=$(( _k + 1 ))
    done
    return 0
}

pg_now_ms() {   # 读 /proc/uptime 转毫秒（内建 read，不 fork）→ PG_MS
    IFS= read -r _up _rest < /proc/uptime 2>/dev/null
    _up=${_up%% *}
    case "$_up" in ''|*[!0-9.]*) PG_MS=0; return 0 ;; esac
    _s=${_up%%.*}; _f=${_up#*.}
    [ "$_f" = "$_up" ] && _f=0
    case "$_f" in
        ?) _f=${_f}0 ;;
        ??) ;;
        *) _f=${_f%"${_f#??}"} ;;
    esac
    PG_MS=$(( _s * 1000 + _f * 10 ))
    return 0
}

pg_ramp() {
    # 子步滑行：$1=状态变量名  $2=目标档索引  $3=总档数  $4=升全量程ms  $5=降全量程ms  $6=本子步真实间隔ms → PG_SI
    # 每子步推进 (N-1)*真实间隔/该方向过渡时间 档，小数部分存 PG_ACC_<状态> 累积到下一子步，
    # 不再逐子步向上取整：不管拍子实际花多久，最低↔最高走完的时长都贴着设定值。
    eval "_old=\${$1:-}"
    eval "_acc=\${PG_ACC_$1:-0}"
    if [ -z "$_old" ] || [ "$3" -le 1 ]; then
        PG_SI=$2; _acc=0
    else
        _dt=${6:-100}
        [ "$_dt" -lt 10 ] && _dt=10
        [ "$_dt" -gt 1000 ] && _dt=1000
        if [ "$2" -gt "$_old" ]; then
            _t=$4; _dir=1
        elif [ "$2" -lt "$_old" ]; then
            _t=$5; _dir=-1
        else
            _t=0; _dir=0
        fi
        if [ "$_dir" = "0" ] || [ -z "$_t" ] || [ "$_t" -le 0 ]; then
            PG_SI=$2; _acc=0
        else
            _jump=$(( ($3 - 1) * _dt * 1000 / _t + _acc ))
            _step=$(( _jump / 1000 ))
            _acc=$(( _jump % 1000 ))
            if [ "$_dir" = "1" ]; then
                PG_SI=$(( _old + _step ))
                if [ "$PG_SI" -ge "$2" ]; then PG_SI=$2; _acc=0; fi
            else
                PG_SI=$(( _old - _step ))
                if [ "$PG_SI" -le "$2" ]; then PG_SI=$2; _acc=0; fi
            fi
        fi
    fi
    eval "$1=\$PG_SI"
    eval "PG_ACC_$1=$_acc"
}

# 吸附到真实 OPP 档位：$1=目标  $2=降序频率表  → PG_V（表里第一个 <= 目标的）
# 往表外写会被内核取整成怪值（实测 GPU 写 660000000 变成 20453000），
# 所以所有 sysfs 写频前都过一遍这个函数。
pg_snap() {
    PG_V=$1
    [ -z "$2" ] && return 0
    _last=
    for _f in $2; do
        _last=$_f
        if [ "$_f" -le "$1" ]; then
            PG_V=$_f
            return 0
        fi
    done
    # 目标比表里最低档还低就贴到最低档，别写表外的值
    [ -n "$_last" ] && PG_V=$_last
    return 0
}

# GPU 频点：$1=档位百分比(5~100)  $2=1 表示设备空闲，落到硬件最低频
#
# 为什么换 userspace：simple_ondemand 只升不降，把 max 从 1.1G 压到 390M 之后
# cur_freq 能在 1072M 上坐二十秒不动，降一档还得借 powersave 踢一脚再切回来，
# 中间那一下就是画面一卡。userspace 不自己动频——目标写多少就停多少，
# 想让它稳就稳，想让它落就落，代价是所有决策都得我们自己来。
pg_gpu_apply() {   # $1=目标频率(Hz，已吸附到 OPP 档)  $2=1 表示熄屏/空闲态
    [ "$PG_GPU_KIND" = "none" ] && return 0
    [ -z "$PG_GPU_MAX" ] && return 0
    _gt=${1:-$PG_GPU_MIN}
    [ "$2" = "1" ] && _gt=$PG_GPU_MIN
    [ -z "$_gt" ] && _gt=$PG_GPU_MIN
    _gmin=$PG_GPU_MIN
    [ -n "$_gmin" ] && [ "$_gmin" -gt "$_gt" ] && _gmin=$_gt
    case "$PG_GPU_KIND" in
        devfreq)
            _gnode=$PG_GPU_NODE
            _ggov=; _gnow_min=; _gnow_max=
            [ -r "$_gnode/governor" ] && IFS= read -r _ggov < "$_gnode/governor" 2>/dev/null
            [ -r "$_gnode/min_freq" ] && IFS= read -r _gnow_min < "$_gnode/min_freq" 2>/dev/null
            [ -r "$_gnode/max_freq" ] && IFS= read -r _gnow_max < "$_gnode/max_freq" 2>/dev/null
            case "$_gnow_min" in ''|*[!0-9]*) _gnow_min=$_gmin ;; esac
            case "$_gnow_max" in ''|*[!0-9]*) _gnow_max=$_gt ;; esac
            # 活跃锁 performance 让 min=max 真正钉死；空闲/熄屏还给内核（dummy）
            if [ "$2" = "1" ] || [ "$PG_DEEP" = "1" ]; then
                [ "$_ggov" != "$PG_GPU_GOV" ] && echo "$PG_GPU_GOV" > "$_gnode/governor" 2>/dev/null
            else
                [ "$_ggov" != "performance" ] && echo performance > "$_gnode/governor" 2>/dev/null
            fi
            # min=max 写同一个值：升频先 max 后 min，降频先 min 后 max，再读回校验
            if [ "$_gnow_min" != "$_gt" ] || [ "$_gnow_max" != "$_gt" ]; then
                if [ "$_gt" -lt "$_gnow_min" ]; then
                    echo "$_gt" > "$_gnode/min_freq" 2>/dev/null
                    echo "$_gt" > "$_gnode/max_freq" 2>/dev/null
                else
                    echo "$_gt" > "$_gnode/max_freq" 2>/dev/null
                    echo "$_gt" > "$_gnode/min_freq" 2>/dev/null
                fi
                _rmin=; _rmax=
                IFS= read -r _rmin < "$_gnode/min_freq" 2>/dev/null
                IFS= read -r _rmax < "$_gnode/max_freq" 2>/dev/null
                if [ "$_rmin" != "$_gt" ] || [ "$_rmax" != "$_gt" ]; then
                    echo "$_gt" > "$_gnode/min_freq" 2>/dev/null
                    echo "$_gt" > "$_gnode/max_freq" 2>/dev/null
                fi
            fi
            PG_GPU_LAST_MAX=$_gt
            PG_GPU_LAST_MIN=$_gt ;;
        kgsl)
            [ -w "$PG_GPU_NODE/max_gpuclk" ] && echo "$_gt" > "$PG_GPU_NODE/max_gpuclk" 2>/dev/null
            [ -w "$PG_GPU_NODE/min_gpuclk" ] && echo "$_gmin" > "$PG_GPU_NODE/min_gpuclk" 2>/dev/null ;;
    esac
}

# ---------- 充电 ----------
# 这台机器标称 45W（10V/4.5A SuperVOOC）。实际功率由三层决定，逐层看：
#
#   第 1 层 协议：充电器能不能和手机谈成。看 /sys/class/oplus_chg/common/
#          adapter_power（充电器报出来的能力）和 protocol_type、fast_charge。
#          这层软件改不了 —— 线材不是 VOOC 五针线、充电口有氧化、用了
#          第三方只有 5V 的充电器，都会卡在这里，表现就是 adapter_power
#          只有 2500（电脑 USB 口）或 10000 出头。
#   第 2 层 温度：battery/cool_down、limit_svooc_current。电池或充电口
#          温度超标时 oplus_chg 会逐级降流，这是保护，不该硬顶。
#   第 3 层 策略：slow_chg_en（系统"智能慢充"）、non_standard_chg_switch
#          （对第三方充电器的兼容开关）。这两项是明确的开关位，改了不会被覆盖。
#
#   battery/current_max 不碰 —— 它由 thermal HAL 的 cooling device 驱动，
#   我们写完下一次温控轮询就覆盖回去，属于"看着生效其实没有"，不做。
#
# 所以这里不硬写一个电流值 —— 写了会被 oplus_chg 的 HAL 立刻覆盖，
# 只是看着"生效"了。能做的是：读清楚卡在哪一层，把第 3 层的限制解开，
# 把结论写进日志和 WebUI。
CHGD=/sys/class/oplus_chg
pg_charge_tick() {
    [ -d "$CHGD" ] || return 0

    # 充电这块只保留两个开关，其余全部砍掉。
    # 原因：真正决定功率的是 vendor.oplus.hardware.charger 这个 HAL，
    # 充电曲线编在 /odm/bin/hw/ 那个 ELF 里，用户态写 battery/current_max
    # 下一轮就被 thermal cooling device 覆盖回去。所有"功率诊断"都建立在
    # 一个量纲不统一的节点上（average_current_get 普通充电是 mA、进 VOOC 变 0.1mA），
    # 测出来的数既不准也没法让用户拿去做什么 —— 不如不显示。
    #
    # 留下的是两个真正的开关位，改了不会被 HAL 覆盖：
    #   slow_chg_en            系统的"智能慢充"（夜间、长时间插电保护）
    #   non_standard_chg_switch 第三方充电器兼容
    _sc=$(cat "$CHGD/battery/slow_chg_en" 2>/dev/null)

    if [ "$CHARGE_UNLOCK" = "1" ]; then
        # slow_chg_en 是四元组（主充/从充各一路），任何一位为 1 都说明系统在压功率
        case "$_sc" in
            *1*) echo "0,0,0,0" > "$CHGD/battery/slow_chg_en" 2>/dev/null && \
                 log chg "已关闭智能慢充（原 $_sc）" ;;
        esac
        if [ "$CHARGE_VENDOR_COMPAT" = "1" ]; then
            [ "$(cat "$CHGD/common/non_standard_chg_switch" 2>/dev/null)" != "1" ] && \
                echo 1 > "$CHGD/common/non_standard_chg_switch" 2>/dev/null && \
                log chg "已打开非标充电器兼容"
        fi
    fi

    # 精简快照，只留状态与两个开关的当前值
    _onl=$(cat /sys/class/power_supply/battery/status 2>/dev/null)
    _cap=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)
    _bt=$(cat "$CHGD/battery/batt_temp" 2>/dev/null)
    _ns=$(cat "$CHGD/common/non_standard_chg_switch" 2>/dev/null)
    {
        echo "status=$_onl"
        echo "capacity=$_cap"
        echo "batt_temp=$_bt"
        echo "slow_chg=$_sc"
        echo "vendor_compat=$_ns"
        echo "ts=$(date +%s)"
    } > "$RUN/charge.txt" 2>/dev/null

    # 充电日志节流：电量快充时十几秒就涨 1%，原来签里带容量导致每 1% 一条。
    # 现在只在 状态/两个开关 变化时记，另加 10 分钟一条进度心跳。
    _lsig="$_onl|$_sc|$_ns"
    read -r _cu _cr 2>/dev/null < /proc/uptime
    _cu=${_cu%%.*}; _cu=${_cu:-0}
    if [ "$_lsig" != "${PG_CHG_LSIG:-}" ] || [ $(( _cu - ${PG_CHG_LSIG_TS:-0} )) -ge 600 ]; then
        PG_CHG_LSIG=$_lsig
        PG_CHG_LSIG_TS=$_cu
        if [ "$_onl" = "Charging" ] || [ "$_onl" = "Full" ]; then
            log chg "充电 $_onl 电量 ${_cap:-?}% 温度 ${_bt:-?} 智能慢充=${_sc:-?} 非标兼容=${_ns:-?}"
        fi
    fi
}


# v1.42 重写思路（对照 v1.41 的四个毛病）：
#
#  1) 【不省电】v1.41 用"档位上限 × 固定百分比曲线"算天花板，曲线是拍脑袋定的
#     （util 12% → 28%、25% → 45%……），换个负载就过冲。空载时也只是"给到最低"，
#     并没有真正让 CPU 落底。更难的是 util 一秒抖动，天花板就跟着抖。
#     → 现在改成 schedutil 系的爬山法：目标是让 CPU 忙在 70% 附近，
#       天花板按 util/70 伸缩，单次最多 ±40%，再用 EMA 把 util 抖掉。
#       空载（util ≤ 3）直接压到硬件最低，让 CPU 进 idle 深睡。
#
#  2) 【双簇没分开算】MT6835 是 6×A55 + 2×A76。v1.41 的 awk 只看"八核合计"和
#     "第一颗大核"，合计被六颗小核稀释（两个大核满转只读 25%），
#     单看大核又在纯小核负载时读 0%。现在两个簇各自累计，取较大值。
#
#  3) 【每拍大量无效写】同一 policy 下 6 个 cpufreq 目录指向同一个文件，
#     写一个等于写全部；v1.41 遍历写 6+2 次。现在每簇一次，且值没变不写（见 pg_cpu_push）。
#     sched_mode / uclamp 也不再每拍 cat。
#
#  4) 【GPU 每次降档 sleep 1 秒】v1.41 靠 `echo powersave; sleep 1; echo dummy`
#     强制落频，那一秒画面是钉死的。现在只写 devfreq 的 max/min，governor 不碰，
#     并把抬频交给 GED（详见 pg_apply_gpu）。
# ---------- 熄屏省电 ----------
# 这台机器熄屏待机时八核全在线、天花板挂在档位上限，一晚上能掉 8% 以上。
# 熄屏期间没有任何交互需求，唯一任务是"别漏电"。
#
# 三个动作，从便宜到贵：
#   1. 两簇天花板压到硬件最低（一次 sysfs 写，立即生效）
#   2. GPU 落到最低频
#   3. 下线 2~5 这四颗小核（hotplug，实测本机写 online=0/1 都返回 0）
#
# 保留 cpu0/cpu1（小核）和 cpu6/cpu7（大核）：定时器、网络保活、息屏音乐
# 都要靠它们，全下线的唤醒延迟肉眼可见。四颗下线省的是静态漏电，实测有效。
#
# 屏幕状态读 /sys/class/drm/card0/card0-DSI-1/dpms —— 单值 sysfs，
# 比 dumpsys power（要起 binder、走 ActivityManager）便宜两个数量级。
DPMS=/sys/class/drm/card0/card0-DSI-1/dpms
CS_OFF=${SCREEN_OFF_CORES:-2 3 4 5}

pg_screen_read() {
    [ -e "$DPMS" ] || { PG_SCR=none; return 0; }
    _d=$(cat "$DPMS" 2>/dev/null)
    case "$_d" in
        Off) PG_SCR=off ;;
        On)  PG_SCR=on  ;;
        *)   PG_SCR=none ;;
    esac
}

pg_screen_deep() {
    [ "$PG_DEEP" = "1" ] && return 0
    PG_DEEP=1
    if [ "$PG_HAS_CPUFREQ" = "1" ]; then
        for _ci in 0 1 2; do
            eval "_cm=\$PG_CL${_ci}"
            [ -n "$_cm" ] || continue
            eval "_lo=\$PG_CL${_ci}_MIN"
            [ -z "$_lo" ] && _lo=${PG_CL0_MIN:-650000}
            pg_cpu_lock "$_cm" "$_lo"
        done
    fi
    [ "$PG_GPU_KIND" != "none" ] && pg_gpu_apply "$PG_GPU_MIN" 1

    _cnt=0
    for _cc in $CS_OFF; do
        [ -w "/sys/devices/system/cpu/cpu$_cc/online" ] || continue
        echo 0 > "/sys/devices/system/cpu/cpu$_cc/online" 2>/dev/null && _cnt=$(( _cnt + 1 ))
    done
    log sched "熄屏省电：频率落最低、GPU 落最低、下线 $_cnt 颗小核"
}

pg_screen_wake() {
    [ "$PG_DEEP" = "1" ] || return 0
    PG_DEEP=0
    PG_OFF_N=0
    _cnt=0
    for _cc in $CS_OFF; do
        [ -w "/sys/devices/system/cpu/cpu$_cc/online" ] || continue
        [ "$(cat "/sys/devices/system/cpu/cpu$_cc/online" 2>/dev/null)" = "0" ] || continue
        echo 1 > "/sys/devices/system/cpu/cpu$_cc/online" 2>/dev/null && _cnt=$(( _cnt + 1 ))
    done
    # 唤醒后过滤/滑行状态清零：第一拍直接按当前负载落到目标
    PG_LOAD0=; PG_LOAD1=; PG_LOAD2=; PG_GPU_LOAD=; PG_TG_0=; PG_TG_1=; PG_TG_2=; PG_TG_G=; PG_ACC_PG_TG_0=; PG_ACC_PG_TG_1=; PG_ACC_PG_TG_2=; PG_ACC_PG_TG_G=; PG_TRD_0=0; PG_TRD_1=0; PG_TRD_2=0; PG_TRD_G=0; PG_TRN_0=0; PG_TRN_1=0; PG_TRN_2=0; PG_TRN_G=0; PG_HOLD_0=0; PG_HOLD_1=0; PG_HOLD_2=0; PG_HOLD_G=0; PG_BASE_0=; PG_BASE_1=; PG_BASE_2=; PG_BASE_G=; PG_BB_0=0; PG_BB_1=0; PG_BB_2=0; PG_BB_G=0; PG_TOUCH_LAST=; PG_TOUCH_UNTIL=0
    PG_CPU_RAW0=0; PG_CPU_RAW1=0; PG_CPU_RAW2=0; PG_GPU_RAW=0
    log sched "亮屏恢复：$_cnt 颗小核上线，交回线性调度"
}

pg_screen_tick() {
    [ "$SCREEN_OFF_POWER" = "1" ] || return 0
    [ "$PG_SCR" = "none" ] && return 0

    # 深度省电期间把检测降频到 ~5 秒一次（0.3s 拍 × 17）：每拍 cat 一次 dpms 等于
    # 每 0.5 秒把 CPU 从 idle 里叫醒一次，省下来的电又原样还回去了。
    if [ "$PG_DEEP" = "1" ]; then
        PG_OFF_N=$(( ${PG_OFF_N:-0} + 1 ))
        [ $((PG_OFF_N % 17)) -ne 0 ] && return 0
    fi

    pg_screen_read
    case "$PG_SCR" in
        off)
            if [ "$PG_DEEP" != "1" ]; then
                PG_OFF_N=$(( ${PG_OFF_N:-0} + 1 ))
                # 熄屏后 3 秒才动手（0.3s 拍 × 10）：有人是误触锁屏、或者正在放歌切后台，
                # 立刻下线会让这些场景卡一下。
                [ "$PG_OFF_N" -ge 10 ] && pg_screen_deep
            fi ;;
        on)
            pg_screen_wake ;;
    esac
}

# ============================================================
# 线性调度 tick（0.3 秒一拍，拍内 4 个子步）
#   CPU: /proc/stat 每簇 util（单核≥85% 用该核 util 代表簇）→ 对称抖动过滤
#        → 每簇各自线性映射 → 档位偏移 → OPP 吸附（平局按模式偏好）→ 分方向滑行 → min=max 锁频
#   GPU: GPU 负载（GED / kgsl 等）→ 同款过滤 → 独立的 GPU 负载线（OPP MHz）→ 同样偏移/吸附/滑行
#   滑行：快方向用 SCHED_SLEW_MS、慢方向用 SCHED_SLEW_SLOW_MS（慢方向随档位，见 pg_mode_offset），
#         每拍 4 个子步逐档推进并写频（按真实间隔算步长），升降都能看到台阶
#   load_hist 每拍记一行 6 值：簇0瞬时 簇1瞬时 GPU瞬时 | 簇0过滤 簇1过滤 GPU过滤
#   SCHED_FILTER=0..10（0=直通；死区 + 对称慢 EMA，连续同向 ≥3 拍且累计净变达阈值才加速）；GPU 另有 SCHED_GPU_FILTER 与 SCHED_GPU_OFFSET（仅性能/极速生效）
#   SCHED_HOLD_MS：升频后最短驻留（ms），驻留期内只许升不许降（interactive hispeed 驻留 / boost hold 思路），0=关闭
#   触摸 boost：/proc/interrupts 的 touch 中断有新增 → SCHED_TOUCH_MS 窗口内映射负载 +SCHED_TOUCH_BOOST
#   双时间尺度突发 / 低谷突醒（pg_burst）：过滤值高出长基线 ≥ SCHED_BURST_GAP、或低谷(≤20)原始值猛跳 ≥ SCHED_WAKE_JUMP
#     → 该通道记 3 拍突发（PG_BB），突发期内上升方向用快方向过渡（豁免慢升）
# ============================================================
pg_sched_tick() {
    # 熄屏检测放最前面：它不受"有没有 cpufreq / GPU 节点"限制
    pg_screen_tick
    # 早退也要睡满一拍（节拍由 tick 自己控制，主循环不再额外 sleep）
    if [ "$PG_DEEP" = "1" ] || { [ "$PG_HAS_CPUFREQ" != "1" ] && [ "$PG_GPU_KIND" = "none" ]; }; then
        sleep 0.3
        return 0
    fi

    PG_TICKN=$(( ${PG_TICKN:-0} + 1 ))

    # ---- 档位：内建 read 读 run/sched_mode（零 fork，可每拍）----
    _m=
    if [ -r "$RUN/sched_mode" ]; then
        IFS= read -r _m < "$RUN/sched_mode" 2>/dev/null
    fi
    case "$_m" in powersave|balance|performance|fast) ;; *) _m=${SCHED_DEFAULT_MODE:-balance} ;; esac
    [ -z "$_m" ] && _m=balance
    if [ "$_m" != "$PG_MODE" ]; then
        PG_MODE=$_m
        pg_mode_offset "$_m"
        # 切档立即生效：清空滑行状态，下一拍直接吸附到新档位的目标
        PG_TG_0=; PG_TG_1=; PG_TG_2=; PG_TG_G=; PG_ACC_PG_TG_0=; PG_ACC_PG_TG_1=; PG_ACC_PG_TG_2=; PG_ACC_PG_TG_G=
        PG_HOLD_0=0; PG_HOLD_1=0; PG_HOLD_2=0; PG_HOLD_G=0
        if [ "$PG_HAS_UCLAMP" = "1" ] && [ -n "$SCHED_CLAMP_MIN" ]; then
            _cl=
            [ -r /proc/sys/kernel/sched_util_clamp_min ] && IFS= read -r _cl < /proc/sys/kernel/sched_util_clamp_min 2>/dev/null
            [ "$_cl" != "$SCHED_CLAMP_MIN" ] && echo "$SCHED_CLAMP_MIN" > /proc/sys/kernel/sched_util_clamp_min 2>/dev/null
        fi
        log sched "档位 → $PG_MODE（偏移 ${PG_OFF} 档，平局取 $PG_TIE）"
    fi

    _F=${SCHED_FILTER:-3}
    case "$_F" in ''|*[!0-9]*) _F=3 ;; esac
    [ "$_F" -gt 10 ] && _F=10

    # ---- 触摸 boost 窗口状态（计数随 /proc/stat 的同一次 awk 取回，零额外 fork）----
    _tboost=0
    pg_now_ms; _tnow=$PG_MS

    # ---- CPU 负载：簇均 util（单核≥85% 时用该核 util 代表簇）→ EMA 过滤 ----
    _cld=
    if [ "$PG_HAS_CPUFREQ" = "1" ]; then
        _c0=${PG_CL0%% *}; [ -z "$_c0" ] && _c0=0
        _c1=${PG_CL1%% *}; case "$_c1" in ''|*[!0-9]*) _c1=9999 ;; esac
        _c2=${PG_CL2%% *}; case "$_c2" in ''|*[!0-9]*) _c2=9999 ;; esac
        [ "$_c2" -lt "$_c1" ] && _c2=$_c1
        [ -f "$RUN/cpu_prev" ] || : > "$RUN/cpu_prev" 2>/dev/null
        set -- $(awk -v c1="$_c1" -v c2="$_c2" -v pf="$RUN/cpu_prev" -v tn="$PG_TOUCH_NAME" '
            function add(i, t, d, u) {
                if (t <= 0 || d < 0) return
                u = (t - d) * 100 / t
                if (u < 0) u = 0
                if (u > 100) u = 100
                if (i < c1)       { s0 += t; d0 += d; if (u > m0) m0 = u }
                else if (i < c2)  { s1 += t; d1 += d; if (u > m1) m1 = u }
                else              { s2 += t; d2 += d; if (u > m2) m2 = u }
            }
            FILENAME == pf {
                if (NF == 3) { pt[$1] = $2; pi[$1] = $3 }
                next
            }
            /^cpu[0-9]+ / {
                idx = substr($1, 4) + 0
                tot = $2 + $3 + $4 + $5 + $6 + $7 + $8
                idl = $5 + $6
                if (idx in pt) add(idx, tot - pt[idx], idl - pi[idx])
                snap = snap sprintf("%d %d %d\n", idx, tot, idl)
            }
            FILENAME == "/proc/interrupts" {
                for (i = 1; i <= NF; i++) if ($i == tn) {
                    for (j = 2; j < i && $j ~ /^[0-9]+$/; j++) tc += $j
                    break
                }
            }
            END {
                if (s0 > 0 || s1 > 0 || s2 > 0) {
                    u0 = (s0 > 0) ? (s0 - d0) * 100 / s0 : 0
                    u1 = (s1 > 0) ? (s1 - d1) * 100 / s1 : 0
                    u2 = (s2 > 0) ? (s2 - d2) * 100 / s2 : 0
                    printf "%.0f %.0f %.0f %.0f %.0f %.0f %d\n", u0, u1, u2, m0, m1, m2, tc
                }
                printf "%s", snap > pf
            }' "$RUN/cpu_prev" /proc/stat /proc/interrupts 2>/dev/null)
        _tcnt=${7:-0}
        if [ "$PG_HAS_CPUFREQ" = "1" ] && [ -n "$PG_TOUCH_NAME" ] && [ "${SCHED_TOUCH_MS:-0}" -gt 0 ]; then
            case "$_tcnt" in ''|*[!0-9]*) _tcnt=0 ;; esac
            if [ -n "$PG_TOUCH_LAST" ] && [ "$_tcnt" -gt "$PG_TOUCH_LAST" ]; then
                PG_TOUCH_UNTIL=$(( _tnow + SCHED_TOUCH_MS ))
            fi
            PG_TOUCH_LAST=$_tcnt
        fi
        if [ "${SCHED_TOUCH_MS:-0}" -gt 0 ] && [ "$_tnow" -lt "${PG_TOUCH_UNTIL:-0}" ]; then
            _tboost=${SCHED_TOUCH_BOOST:-12}
            case "$_tboost" in ''|*[!0-9]*) _tboost=0 ;; esac
        fi
        if [ -n "${1:-}" ]; then
            _u0=$1; _u1=$2; _u2=$3; _m0=$4; _m1=$5; _m2=$6
            # 每簇瞬时负载：簇均 util，单核≥85% 用该簇最高单核 util 代表簇（防单核满载被平均稀释）
            _r0=$_u0; [ "$_m0" -ge 85 ] && [ "$_m0" -gt "$_r0" ] && _r0=$_m0
            _r1=$_u1; [ "$_m1" -ge 85 ] && [ "$_m1" -gt "$_r1" ] && _r1=$_m1
            _r2=$_u2; [ "$_m2" -ge 85 ] && [ "$_m2" -gt "$_r2" ] && _r2=$_m2
            [ "$_r0" -gt 100 ] && _r0=100
            [ "$_r1" -gt 100 ] && _r1=100
            [ "$_r2" -gt 100 ] && _r2=100
            PG_CPU_RAW0=$_r0; PG_CPU_RAW1=$_r1; PG_CPU_RAW2=$_r2
            pg_filt "$PG_LOAD0" "$_r0" "$_F" 0; PG_LOAD0=$PG_F
            pg_filt "$PG_LOAD1" "$_r1" "$_F" 1; PG_LOAD1=$PG_F
            pg_filt "$PG_LOAD2" "$_r2" "$_F" 2; PG_LOAD2=$PG_F
            # 双时间尺度突发 / 低谷突醒（改写负载 + 标记快升豁免）
            pg_burst 0 "$_r0" "$PG_LOAD0"; PG_LOAD0=$PG_BF
            pg_burst 1 "$_r1" "$PG_LOAD1"; PG_LOAD1=$PG_BF
            pg_burst 2 "$_r2" "$PG_LOAD2"; PG_LOAD2=$PG_BF
            _cld=$PG_LOAD0
            [ "$PG_LOAD1" -gt "$_cld" ] && _cld=$PG_LOAD1
            [ "$PG_LOAD2" -gt "$_cld" ] && _cld=$PG_LOAD2
        fi
    fi

    # ---- CPU：每簇用自己簇的负载走自己的线 → 偏移 → 吸附 → 得到目标档位 ----
    _tg0=; _tg1=; _tg2=; _tn0=; _tn1=; _tn2=
    if [ "$PG_HAS_CPUFREQ" = "1" ] && [ -n "$_cld" ]; then
        for _ci in 0 1 2; do
            eval "_ops=\$PG_CL${_ci}_OPPS"
            [ -n "$_ops" ] || continue
            eval "_cldn=\$PG_LOAD${_ci}"
            [ -z "$_cldn" ] && _cldn=$_cld
            # 触摸 boost：窗口内映射负载整体抬 SCHED_TOUCH_BOOST 个百分点（封顶 100）
            if [ "$_tboost" -gt 0 ]; then
                _cldn=$(( _cldn + _tboost ))
                [ "$_cldn" -gt 100 ] && _cldn=100
            fi
            pg_line_pick "$_cldn" "$_ops" "$PG_OFF" "$PG_TIE"
            [ -n "$PG_V" ] || continue
            eval "_tg${_ci}=\$PG_I; _tn${_ci}=\$PG_N"
        done
    fi

    # ---- GPU：单独一条线（GED gpu_utilization 0~100 → GPU OPP MHz）----
    _tgg=; _tng=
    if [ "$PG_GPU_KIND" != "none" ]; then
        _graw=0
        if [ -n "$PG_GPU_UTIL_SRC" ] && [ -r "$PG_GPU_UTIL_SRC" ]; then
            # mksh 的 read 内建读 sysfs 可能读空，用 cat 稳妥
            _gline=$(cat "$PG_GPU_UTIL_SRC" 2>/dev/null)
            # 兼容各平台输出："12 0 0"（GED）/ "12 %"（kgsl）/ "12.5" 等，取首个整数
            _gtok=${_gline%% *}
            _gtok=${_gtok%%.*}
            _gtok=${_gtok%%%}
            case "$_gtok" in ''|*[!0-9]*) _gtok=0 ;; esac
            # GED 的 gpu_utilization 同一节点会偶发单拍输出 "0 0 100"（满载时首字段突然为 0），
            # 直接吃首字段会把 GPU 负载打成 0、频率砸回 390M；三拍取中值滤掉单拍毛刺，
            # 持续的真实升降两拍内照常跟上（同一拍 CPU 不受影响）。
            _ga=$_gtok
            _gb=${PG_GRAW_A:-$_ga}
            _gc=${PG_GRAW_B:-$_ga}
            if [ "$_ga" -gt "$_gb" ]; then _gx=$_ga; _ga=$_gb; _gb=$_gx; fi
            if [ "$_gb" -gt "$_gc" ]; then _gx=$_gb; _gb=$_gc; _gc=$_gx; fi
            if [ "$_ga" -gt "$_gb" ]; then _gx=$_ga; _ga=$_gb; _gb=$_gx; fi
            _graw=$_gb
            PG_GRAW_B=$PG_GRAW_A; PG_GRAW_A=$_gtok
        fi
        [ "$_graw" -gt 100 ] && _graw=100
        PG_GPU_RAW=$_graw
        # GPU 用独立过滤强度（SCHED_GPU_FILTER，默认 2）：GPU util 是占空比，
        # 变化快，套 CPU 的强过滤会把升频拖慢。
        _gf=${SCHED_GPU_FILTER:-2}
        case "$_gf" in ''|*[!0-9]*) _gf=2 ;; esac
        [ "$_gf" -gt 10 ] && _gf=10
        pg_filt "$PG_GPU_LOAD" "$_graw" "$_gf" G; PG_GPU_LOAD=$PG_F
        pg_burst G "$_graw" "$PG_GPU_LOAD"; PG_GPU_LOAD=$PG_BF
        if [ -n "$PG_GPU_OPPS" ]; then
            # GPU 线不做负载放大，直接按过滤后的 util 0~100 映射；
            # 档位偏移是 GPU 自己的独立项 SCHED_GPU_OFFSET（默认 4 档），
            # 只在性能/极速档生效，省电/均衡不偏移。
            _goff=0
            case "$PG_MODE" in
                performance|fast)
                    _goff=${SCHED_GPU_OFFSET:-4}
                    case "$_goff" in ''|*[!0-9]*) _goff=4 ;; esac
                    [ "$_goff" -gt 16 ] && _goff=16
                    ;;
            esac
            _gldn=$PG_GPU_LOAD
            if [ "$_tboost" -gt 0 ]; then
                _gldn=$(( _gldn + _tboost ))
                [ "$_gldn" -gt 100 ] && _gldn=100
            fi
            pg_line_pick "$_gldn" "$PG_GPU_OPPS" "$_goff" "$PG_TIE"
            [ -n "$PG_V" ] && { _tgg=$PG_I; _tng=$PG_N; }
        fi
    fi

    # ---- 方向化过渡时间：慢方向随档位（省电/均衡慢升、性能/极速慢降）----
    if [ "$PG_SLOWDIR" = "down" ]; then
        _um=$SCHED_SLEW_MS; _dm=$SCHED_SLEW_SLOW_MS
    else
        _um=$SCHED_SLEW_SLOW_MS; _dm=$SCHED_SLEW_MS
    fi

    # ---- 拍内 4 个子步：每子步按真实间隔朝目标推一截并写频，子步间睡 0.03s ----
    _tf0=; _tf1=; _gf=
    _ss=0
    while [ "$_ss" -lt 4 ]; do
        pg_now_ms; _now=$PG_MS
        if [ -z "$PG_LAST_MS" ] || [ "$_now" -le "$PG_LAST_MS" ]; then
            _dt=100
        else
            _dt=$(( _now - PG_LAST_MS ))
        fi
        PG_LAST_MS=$_now
        for _ci in 0 1 2; do
            eval "_tt=\$_tg${_ci}"
            [ -n "$_tt" ] || continue
            eval "_tn=\$_tn${_ci}"
            pg_hold "$_ci" "$_tt" "$_now"; _tt=$PG_HT
            eval "_bb2=\${PG_BB_${_ci}:-0}"
            if [ "$_bb2" -gt 0 ]; then _cu=$SCHED_SLEW_MS; else _cu=$_um; fi
            pg_ramp "PG_TG_$_ci" "$_tt" "$_tn" "$_cu" "$_dm" "$_dt"
            eval "_ops=\$PG_CL${_ci}_OPPS"
            pg_opp_val "$_ops" "$PG_SI"
            [ -n "$PG_V" ] || continue
            eval "_cm=\$PG_CL${_ci}"
            pg_cpu_lock "$_cm" "$PG_V"
            [ "$_ci" = "0" ] && _tf0=$PG_V
            [ "$_ci" = "1" ] && _tf1=$PG_V
        done
        if [ -n "$_tgg" ]; then
            _gt2=$_tgg
            pg_hold G "$_gt2" "$_now"; _gt2=$PG_HT
            _gbb=${PG_BB_G:-0}
            if [ "$_gbb" -gt 0 ]; then _gu=$SCHED_SLEW_MS; else _gu=$_um; fi
            pg_ramp "PG_TG_G" "$_gt2" "$_tng" "$_gu" "$_dm" "$_dt"
            pg_opp_val "$PG_GPU_OPPS" "$PG_SI"
            if [ -n "$PG_V" ]; then
                pg_gpu_apply "$(( PG_V * 1000000 ))" 0
                _gf=$PG_V
            fi
        fi
        _ss=$(( _ss + 1 ))
        [ "$_ss" -lt 4 ] && sleep 0.03
    done

    # ---- 调速器守护：只拦 uag（本机切它会重启），约 10 秒查一次 ----
    if [ "$GOV_GUARD" = "1" ] && [ -n "$PG_GOV_BASE" ] && [ "$PG_GOV_BASE" != "uag" ] \
       && [ $(( PG_TICKN % 33 )) -eq 0 ]; then
        _c0=${PG_CL0%% *}; [ -z "$_c0" ] && _c0=0
        _gov=
        [ -r "/sys/devices/system/cpu/cpu$_c0/cpufreq/scaling_governor" ] && \
            IFS= read -r _gov < "/sys/devices/system/cpu/cpu$_c0/cpufreq/scaling_governor" 2>/dev/null
        if [ "$_gov" = "uag" ]; then
            echo "$PG_GOV_BASE" > "/sys/devices/system/cpu/cpu$_c0/cpufreq/scaling_governor" 2>/dev/null
            log sched "检测到 uag 调速器（本机会重启），已还原成 $PG_GOV_BASE"
        fi
    fi

    # ---- 负载波形（WebUI 示波器）：每拍追加一行「簇0瞬时 簇1瞬时 GPU瞬时 簇0过滤 簇1过滤 GPU过滤」----
    echo "${PG_CPU_RAW0:-0} ${PG_CPU_RAW1:-0} ${PG_GPU_RAW:-0} ${PG_LOAD0:-0} ${PG_LOAD1:-0} ${PG_GPU_LOAD:-0}" >> "$RUN/load_hist" 2>/dev/null
    if [ $(( PG_TICKN % 33 )) -eq 0 ]; then
        tail -n 400 "$RUN/load_hist" > "$RUN/load_hist.t" 2>/dev/null && \
            mv "$RUN/load_hist.t" "$RUN/load_hist" 2>/dev/null
    fi

    # ---- WebUI 实时点：每 10 拍（3 秒）写一次当前负载/档位/实际频点 ----
    if [ $(( PG_TICKN % 10 )) -eq 0 ]; then
        echo "${_cld:-0} ${PG_GPU_LOAD:-0} ${PG_MODE:-balance} ${_tf0:-0} ${_tf1:-0} ${_gf:-0}" \
            > "$RUN/line_now.tmp" 2>/dev/null && mv "$RUN/line_now.tmp" "$RUN/line_now" 2>/dev/null
    fi

    # ---- 摘要日志（每 300 秒，SCHED_LOG=1 才落盘）----
    if [ $(( PG_TICKN % 1000 )) -eq 0 ]; then
        log sched "线性：CPU负载=${_cld:-—}% GPU负载=${PG_GPU_LOAD:-—}% 档=$PG_MODE 偏移=${PG_OFF} 过滤=$_F 过渡=${SCHED_SLEW_MS}/${SCHED_SLEW_SLOW_MS}ms 慢方向=$PG_SLOWDIR 小核=${_tf0:--} 大核=${_tf1:--} GPU=${_gf:--}MHz"
    fi
}

# ---------- 生成 /data/powercfg.sh：Scene 的四档入口 ----------
# 官方约定（helloklf/vtools wiki）：脚本响应 init/powersave/balance/performance/fast，
# Scene 调用它时只传一个动作名，我们只认档位，
# 参数全在 config.conf 里，Scene 改不了参数，只能切档。
pg_install_powercfg() {
    [ "$SCHED_ENABLE" = "1" ] || return 0
    _t=/data/powercfg.sh
    cat > "$_t" 2>/dev/null <<'PGEOF'
#!/system/bin/sh
# 鲸潮 Tidal 调度入口：Scene 通过它切换模块的四档。
# 只做一件事 —— 把动作名写进 run/sched_mode，实际调频全在模块里。
# 参数（四档档位偏移/过滤/过渡）由模块 config.conf 决定，这里不接受第二个参数。
MODDIR=__MODDIR__
case "$1" in
    init)
        # 场景模式启动时的一次性动作，顺手把档位文件补齐
        [ -f "$MODDIR/run/sched_mode" ] || echo balance > "$MODDIR/run/sched_mode"
        ;;
    powersave|balance|performance|fast)
        echo "$1" > "$MODDIR/run/sched_mode.tmp" 2>/dev/null && \
            mv "$MODDIR/run/sched_mode.tmp" "$MODDIR/run/sched_mode" 2>/dev/null
        ;;
esac
exit 0
PGEOF
    # 模块 id 换了也不用改模板：生成后把真实路径填进去
    sed -i "s|__MODDIR__|$MODDIR|" "$_t" 2>/dev/null
    [ -s "$_t" ] && chmod 755 "$_t" 2>/dev/null
    ls -l "$_t" >/dev/null 2>&1 && log sched "已生成 /data/powercfg.sh（Scene 四档入口）"
    pg_scene_manifest_sync
}

# Scene「配置」页显示的版本号来自它自己 app 私有的 files/manifest.json（旧值停在 v1.41）。
# 根因：该文件被设了 chattr +i（immutable），root 写/mv/chcon 全是 EPERM，
# 跟 SELinux 无关。现在 chattr -i 后直接改写原文件（治本），写失败才退回
# nsenter bind 挂载的旧方案。内容取 module.prop 的 version。
pg_scene_manifest_sync() {
    _sdir=/data/data/com.omarea.vtools/files
    _sf=$_sdir/manifest.json
    [ -f "$_sf" ] || return 0
    _mv=$(grep '^version=' "$MODDIR/module.prop" 2>/dev/null | head -1 | cut -d= -f2)
    _mc=$(grep '^versionCode=' "$MODDIR/module.prop" 2>/dev/null | head -1 | cut -d= -f2)
    [ -z "$_mv" ] && return 0
    [ -z "$_mc" ] && _mc=0
    _want="${_mv} Outside"
    _cur=$(grep '"version"' "$_sf" 2>/dev/null | head -1 | sed 's/.*"\([^"]*\)".*/\1/')
    [ "$_cur" = "$_want" ] && return 0

    # 旧方案（bind 挂载）如果还挂着，先拆掉
    _sp=$(pidof com.omarea.vtools 2>/dev/null | tr ' ' '\n' | head -1)
    if [ -n "$_sp" ] && grep -q "files/manifest.json" "/proc/$_sp/mountinfo" 2>/dev/null; then
        nsenter -t "$_sp" -m -- umount "$_sf" 2>/dev/null
    fi

    # 治本：这个文件带 chattr +i（immutable）——那才是之前 root 写不进去的真正原因
    # （不是 SELinux）。chattr -i 之后直接原地改写原文件，Scene 读到的就是真文件，
    # 不依赖 Scene 进程存活、不依赖挂载；旧内容备份一份到 /data/local/tmp。
    cat > "$RUN/.scene_manifest" 2>/dev/null <<EOF
{
  "version": "${_want}",
  "versionCode": ${_mc},
  "author": "鲸潮调度 Tidal",
  "projectUrl": "http://vtools.omarea.com/",
  "features": {
    "strict": true,
    "pedestal": false
  }
}
EOF
    chattr -i "$_sf" 2>/dev/null
    [ -f /data/local/tmp/manifest_before_tidal.json ] || cp "$_sf" /data/local/tmp/manifest_before_tidal.json 2>/dev/null
    if cat "$RUN/.scene_manifest" > "$_sf" 2>/dev/null && grep -q "$_want" "$_sf" 2>/dev/null; then
        rm -f "$RUN/.scene_manifest" "$_sdir/.manifest.new" 2>/dev/null
        log sched "Scene 配置版本已改为 $_want（已去 immutable 直接改写）"
        return 0
    fi
    rm -f "$RUN/.scene_manifest" 2>/dev/null

    # 万一 chattr 不可用/写失败，退回旧方案：Scene 进程命名空间 bind 挂载
    [ -n "$_sp" ] || return 0
    _appuid=$(stat -c %u "$_sf" 2>/dev/null)
    [ -n "$_appuid" ] || return 0
    _ctx=$(ls -Z "$_sf" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if ($i ~ /^u:object_r:/) {print $i; break}}')
    _new="$_sdir/.manifest.new"
    cat > "$RUN/.scene_manifest" 2>/dev/null <<EOF
{
  "version": "${_want}",
  "versionCode": ${_mc},
  "author": "鲸潮调度 Tidal",
  "projectUrl": "http://vtools.omarea.com/",
  "features": {
    "strict": true,
    "pedestal": false
  }
}
EOF
    su "$_appuid" -c "cat '$RUN/.scene_manifest' > '$_new'" 2>/dev/null
    [ -s "$_new" ] || { rm -f "$RUN/.scene_manifest" 2>/dev/null; return 0; }
    chmod 666 "$_new" 2>/dev/null
    [ -n "$_ctx" ] && chcon "$_ctx" "$_new" 2>/dev/null
    nsenter -t "$_sp" -m -- mount --bind "$_new" "$_sf" 2>/dev/null
    rm -f "$RUN/.scene_manifest" 2>/dev/null
    return 0
}

# 开麦通话音量守护：只判一件事 —— 通话音流是不是 0，是 0 就补到 AUDIO_GUARD_VOL。
# 这条流的 Min 是 0（dumpsys 里写着 `Min: 0`），所以 0 在系统眼里是合法音量，
# 按音量下键能一路按到 0 并且再也不会自己回来，表现就是"开麦听不到队友、
# 关麦立刻正常"。
#
# 修复不走音量键，走「写设置 + 叫音频服务重读」：
#   settings put system volume_voice / volume_voice_speaker
#   service call audio 58    # IAudioService.reloadAudioSettings
# 单写 settings 是无效的（AudioService 只在启动时读一次，这坑踩过），
# 紧接着叫它重读一遍就当场生效。实测媒体、铃声、闹钟一条都没动。
# 相比 input keyevent 24：不会打在"当前活跃流"上跑偏，也不弹音量条。
pg_audio_guard() {
    [ "$AUDIO_GUARD" = "1" ] || return 0
    _d=$(dumpsys audio 2>/dev/null)
    _blk=${_d#*"- STREAM_VOICE_CALL:"}
    _blk=${_blk%%"- STREAM_"*}
    _vol=${_blk#*"streamVolume:"}
    _vol=${_vol%%[!0-9]*}
    [ "$_vol" = "0" ] || return 0
    settings put system volume_voice "$AUDIO_GUARD_VOL" 2>/dev/null
    settings put system volume_voice_speaker "$AUDIO_GUARD_VOL" 2>/dev/null
    service call audio "$AUDIO_TX_RELOAD" >/dev/null 2>&1
    # 复核一次：音频服务正在切模式时重读可能被吞掉，把真实结果记进日志
    _d=$(dumpsys audio 2>/dev/null)
    _blk=${_d#*"- STREAM_VOICE_CALL:"}
    _blk=${_blk%%"- STREAM_"*}
    _vol=${_blk#*"streamVolume:"}
    _vol=${_vol%%[!0-9]*}
    case "$_vol" in
        0|'') log audio "开麦通话音流为 0，已写入 $AUDIO_GUARD_VOL 并请求重读，复核仍是 ${_vol:-未知}" ;;
        *) log audio "开麦通话音流为 0，已改为 $_vol/9" ;;
    esac
}

# 通话音量持久值兜底。AudioService 只在启动时读 settings，所以这里改的是
# "下次开机"的状态；当次会话由 pg_audio_guard 现场救。只碰 0 和空值，
# 用户自己调到的 1~9 一律保留。
pg_audio_seed() {
    [ "$AUDIO_GUARD" = "1" ] || return 0
    for _k in volume_voice volume_voice_speaker; do
        _v=$(settings get system "$_k" 2>/dev/null)
        case "$_v" in
            ''|null|0)
                if settings put system "$_k" "$AUDIO_GUARD_VOL" >/dev/null 2>&1; then
                    log audio "开机修正 $_k: ${_v:-空} -> $AUDIO_GUARD_VOL"
                fi
                ;;
        esac
    done
}

# 下发 GameManager 干预配置（包名@模式@帧率@降采样）
# v1.25 之前这里只取了包名，后三个参数从来没生效过：界面上写着"按 custom 下发"，
# 实际只是把包名加进清理排除集。现在真正调用 `cmd game`。
apply_game_rule() {
    _target=$1
    [ -z "$GAME_RULES" ] && return 0
    for _rule in $(echo "$GAME_RULES" | tr ',' ' '); do
        _p=${_rule%%@*}
        [ "$_p" = "$_target" ] || continue
        _rest=${_rule#*@}
        # 只有包名、没有 @ 参数：不下发，保持系统原状
        [ "$_rest" = "$_rule" ] && return 0
        _mode=${_rest%%@*}
        _rest2=${_rest#*@}
        if [ "$_rest2" = "$_rest" ]; then
            _fps=""
            _ds=""
        else
            _fps=${_rest2%%@*}
            _ds=${_rest2#*@}
            [ "$_ds" = "$_rest2" ] && _ds=""
        fi
        # 只接受 GameManager 认可的值，避免一条非法配置把整条规则弄废
        case "$_fps" in
            30|45|60|90|120|disable) ;;
            *) _fps="" ;;
        esac
        case "$_ds" in
            0.3|0.35|0.4|0.45|0.5|0.55|0.6|0.65|0.7|0.75|0.8|0.85|0.9|disable) ;;
            *) _ds="" ;;
        esac

        if [ -n "$_fps" ] || [ -n "$_ds" ]; then
            _a=""
            [ -n "$_fps" ] && _a="$_a --fps $_fps"
            [ -n "$_ds" ] && _a="$_a --downscale $_ds"
            if cmd game set $_a "$_target" >/dev/null 2>&1; then
                log game "已下发 $_target fps=${_fps:-保持} 降采样=${_ds:-保持}"
            else
                log game "下发失败 $_target (fps=$_fps ds=$_ds)"
            fi
        else
            case "$_mode" in
                standard|performance|battery|custom)
                    if cmd game mode "$_mode" "$_target" >/dev/null 2>&1; then
                        log game "已切换 $_target -> $_mode"
                    fi
                    ;;
            esac
        fi
        return 0
    done
}


# ============================================================
# 启动
# ============================================================
log "服务进程启动 (pid $$) 单进程模式 周期=${PG_INTERVAL}s 清理冷却=${MEM_COOLDOWN}s"

# 开机等待：Magisk late_start 阶段 /data 早就挂好了，真正要等的是 zygote
# 起来、包管理初始化完，`/data/data/android` 才会出现。
# v1.41 及以前先盲等 8 秒、再 2 秒一轮最多轮 120 秒，最坏情况开机后两分多钟
# 才有第一条优化落地 —— 用户感受就是"装了什么都没发生"。
# 现在先等 3 秒（给 kernel 的 sysfs 节点稳定时间），之后 0.5 秒一轮、上限 10 秒；
# 后面的每一步都自带节点存在性判断，某个节点没就绪只少那一项，不拖累整体。
sleep 3
_i=0
while [ $_i -lt 20 ]; do
    [ -d /data/data/android ] && break
    sleep 0.5
    _i=$((_i + 1))
done
[ "$_i" -ge 20 ] && log boot "等 /data/data/android 超时（约 13s），不等了，继续应用"

# 看门狗：主进程被杀 / 异常退出后自动拉起，别让模块静默失效
pg_watchdog_start

apply_base
log "基础参数已应用（CPU 频率预设=$CPU_FREQ_PRESET）"

sh "$MODDIR/apply_sys.sh"
log "系统服务设置已应用"

# 不再碰 Scene 的无障碍服务：无障碍一开，Scene 的监视器就走不通
# （实测 150 秒取数 0 次，界面提示"此功能仅在ADB或ROOT模式下可用"）。
# 这条配置由用户在 Scene 里自己决定，模块不代劳。

pg_audio_seed

STATE=NORMAL
last_clean=0
last_pregame=0
CYCLE=$((PG_INTERVAL / 5))
[ "$CYCLE" -lt 1 ] && CYCLE=1
TICK=0
SEENF="$RUN/pregame_seen.txt"
: > "$SEENF"

while true; do
    # ============ 手搓调度 ============
    # 调频不在这里做 —— 下面有一个 0.3 秒一拍的独立循环专门跑 pg_sched_tick。
    # v1.41 在这里也调了一次，等于每个大轮多跑一拍、采样窗口被两个调用点
    # 交替消耗，算出来的 util 时间基准是乱的（一拍 1 秒、一拍 5 秒）。

    # ============ 充电状态（每轮 5 秒） ============
    # 原来 20 秒一轮，插上充电器要等快半分钟才有第一条数据，用户体感就是
    # "采得太慢"。十几个节点顺序 cat，一次总共不到 2ms，5 秒一轮完全扛得住。
    pg_charge_tick

    # ============ 手动清理（WebUI 点“立即清理” → touch run/clean_now） ============
    # am kill-all 只作用于 cached 进程，本机实测长期为 0，等于空转；
    # 手动清理直接按紧张态阈值真杀第三方后台。
    if [ -f "$RUN/clean_now" ]; then
        rm -f "$RUN/clean_now" 2>/dev/null
        log kill "收到手动清理请求"
        pg_kill_bg "$KILL_ADJ_TIGHT" "手动"
        if game_running; then
            log mem "游戏运行中，保留页缓存"
        else
            echo 1 > /proc/sys/vm/drop_caches 2>/dev/null
            echo 1 > /proc/sys/vm/compact_memory 2>/dev/null
        fi
    fi

    # ============ 配置热重载（action.sh 写配置后 touch reload） ============
    if [ -f "$RUN/reload" ]; then
        load_conf
        apply_base
        CYCLE=$((PG_INTERVAL / 5))
        [ "$CYCLE" -lt 1 ] && CYCLE=1
        rm -f "$RUN/reload" 2>/dev/null
        log cfg "配置已重载：周期=${PG_INTERVAL}s 冷却=${MEM_COOLDOWN}s 清理开关=$KILL_BG_ENABLE 白名单=[$BG_WHITELIST]"
    fi

    # ============ 游戏启动检测（每 5s，仅 pidof） ============
    if [ "$PREGAME_ENABLE" = "1" ] && [ -n "$GAME_RULES" ]; then
        for pkg in $GAME_PKGS; do
            [ -z "$pkg" ] && continue
            if pidof "$pkg" >/dev/null 2>&1; then
                now=$(date +%s)
                if ! grep -qxF "$pkg" "$SEENF" 2>/dev/null; then
                    echo "$pkg" >> "$SEENF"
                    # 每次游戏拉起都重新下发一次：GameManager 配置可能被游戏助手改掉，
                    # 且不受启动清理的冷却限制（那是省 IO，跟配置无关）
                    apply_game_rule "$pkg"
                    if [ $((now - last_pregame)) -ge "$PREGAME_COOLDOWN" ]; then
                        echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
                        echo 1 > /proc/sys/vm/compact_memory 2>/dev/null
                        last_pregame=$now
                        log pregame "检测到 $pkg 启动，已执行游戏前清理（页缓存+碎片整理）"
                    else
                        log pregame "检测到 $pkg 启动，清理冷却中跳过"
                    fi
                fi
            else
                # [ -s ] 是内建，SEENF 为空时不必 fork 一个 grep
                if [ -s "$SEENF" ] && grep -qxF "$pkg" "$SEENF" 2>/dev/null; then
                    grep -Fxv -- "$pkg" "$SEENF" > "$SEENF.tmp" 2>/dev/null && mv "$SEENF.tmp" "$SEENF"
                fi
            fi
        done
        # 游戏标记文件：GPU 那侧要用它决定"要不要把 min 顶到 max 锁频"。
        # 用文件而不是每次都 pidof：pidof 是 fork，pg_apply_gpu 会被每拍调到。
        _any=0
        for pkg in $GAME_PKGS; do
            [ -z "$pkg" ] && continue
            pidof "$pkg" >/dev/null 2>&1 && { _any=1; break; }
        done
        if [ "$_any" = "1" ]; then
            [ -f "$RUN/gaming" ] || { : > "$RUN/gaming"; log game "游戏标记已置位"; }
        else
            [ -f "$RUN/gaming" ] && { rm -f "$RUN/gaming"; log game "游戏标记已清除"; }
        fi
    fi

    TICK=$((TICK + 1))
    # 每 12 轮（约 60 秒）确保 Scene 的 manifest 挂载还在（Scene 重启会换 pid）
    if [ $((TICK % 12)) -eq 0 ]; then
        pg_scene_manifest_sync
    fi
    if [ $((TICK % CYCLE)) -eq 0 ]; then
        [ "$PG_PROFILE" = "1" ] && : > "$RUN/prof.raw"
        _pf t0

        # ---- 0. 常驻应用钉 swappiness ----
        # 不能合并进内存分层：pg_mem_tier 只处理 ≥10MB 的 uid，常驻应用刚起来
        # 还没涨上去时会被漏掉，那样"不换出"在最该生效的头几秒恰好失效。
        keep_in_ram
        _pf keep_in_ram

        # ---- 0b. 内存分层（重要留物理 / 后台进 zram）----
        # 一 ps + 一 awk + 一 ls 扫完所有 uid，实际改动时才 fork。
        pg_mem_tier
        _pf mem_tier

        # ---- 1. uclamp 前台保底补回 ----
        cur_uc=$(cat /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null)
        case "$cur_uc" in
            0.00|""|0)
                echo $UCLAMP_TOP > /dev/cpuctl/top-app/cpu.uclamp.min 2>/dev/null
                echo 1 > /dev/cpuctl/top-app/cpu.uclamp.latency_sensitive 2>/dev/null
                echo $UCLAMP_FG > /dev/cpuctl/foreground/cpu.uclamp.min 2>/dev/null
                log mem "补回前台保底算力 uclamp=$UCLAMP_TOP"
                ;;
        esac

        # ---- 2. 开麦通话音量守护 ----
        # 不看前台是谁、不管有没有在玩游戏，只看通话音流是不是 0。
        # dumpsys audio 实测 50ms，用时间戳卡成 30 秒一次。
        if [ "$AUDIO_GUARD" = "1" ]; then
            read -r _ax _ar < /proc/uptime
            _ai=${_ax%%.*}
            case "$_ai" in ''|*[!0-9]*) _ai=0 ;; esac
            # 节流 60 秒：周期 40 秒，原来卡 30 秒等于每轮都跑，dumpsys audio 一次 300ms+。
            # 开了麦发现静音晚一分钟完全可接受，换回的是每两轮少一次全量 dump。
            if [ $((_ai - ${last_audio:-0})) -ge 60 ]; then
                last_audio=$_ai
                pg_audio_guard
            fi
        fi
        _pf audio

        # ---- 3. 内存动态调节 ----
        avail_kb=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo 2>/dev/null)
        avail_mb=$((avail_kb / 1024))
        # 用 /proc/uptime 代替 date：都是"秒数"，但 read 是 shell 内建，省一次 fork（20ms/轮）
        read -r now _nr < /proc/uptime
        now=${now%%.*}
        case "$now" in ''|*[!0-9]*) now=0 ;; esac

        if [ "$avail_mb" -lt "$MEM_LOW_MB" ]; then
            if [ "$STATE" != "TIGHT" ]; then
                STATE=TIGHT
                pg_build_excl
                set_tight
                uids=$(wc -l < "$RUN/tight_uids.txt" 2>/dev/null)
                log mem "进入紧张态 ${avail_mb}M：前台优先 + ${uids:-0} 个应用软限 ${MEM_SOFT_LIMIT_MB}M"
            fi
            if [ "$KILL_BG_ENABLE" = "1" ] && [ $((now - last_clean)) -ge "$MEM_COOLDOWN" ]; then
                if [ "$GAME_QUIET" = "1" ] && game_running; then
                    # 游戏期间只回收纯缓存，不动 adj 200~900 的可感知后台：
                    # 那些进程杀了会被系统立刻拉回，来回抖动比省下的内存更伤帧率
                    pg_kill_bg 900 "游戏"
                else
                    pg_kill_bg "$KILL_ADJ_TIGHT" "紧张"
                fi
                if game_running; then
                    log mem "游戏运行中，已保留页缓存"
                else
                    echo 1 > /proc/sys/vm/drop_caches 2>/dev/null
                fi
                last_clean=$now
            fi
        else
            if [ "$avail_mb" -gt "$MEM_RECOVER_MB" ] && [ "$STATE" = "TIGHT" ]; then
                STATE=NORMAL
                set_normal
                log mem "恢复宽松态 ${avail_mb}M：已解除软限"
            fi
            # 宽松态的常规清理只扫真空壳（adj>=900 且已经没人要的），
            # 可感知后台留给紧张态和内存分层，别在宽裕时打扰。
            if [ "$KILL_BG_ENABLE" = "1" ] && [ $((now - last_clean)) -ge "$MEM_COOLDOWN" ]; then
                if [ "$GAME_QUIET" = "1" ] && game_running; then
                    pg_kill_bg 900 "游戏"
                else
                    pg_kill_bg "$KILL_ADJ_NORMAL" "常规"
                fi
                last_clean=$now
            fi
        fi
        _pf mem_adjust

        # ---- 5. 重点清理名单：不看内存状态，adj>=200 就杀 ----
        # 卡成 120 秒一次：名单里的应用退后台后停留几十秒再清完全可以接受，
        # 而每轮都跑等于每 40 秒起一次 ps + 遍历，纯烧电。
        if [ "$KILL_BG_ENABLE" = "1" ] && [ -n "$BG_RESTRICT_PKGS" ]; then
            read _rx _rr < /proc/uptime
            _ri=${_rx%%.*}
            case "$_ri" in ''|*[!0-9]*) _ri=0 ;; esac
            if [ $((_ri - ${last_restrict:-0})) -ge 120 ]; then
                last_restrict=$_ri
                pg_kill_bg 200 "重点" "$BG_RESTRICT_PKGS"
            fi
        fi
        _pf restrict
        _pf_report
    fi

    # 日志轮转：原来 400/150 太抠，清理日志每 40 秒一条，只留得住一个多小时，
    # 排查 ANR / 误杀时历史不够看。改成 2000/800（约 150KB，能留 8 小时以上）。
    # 顺便降频：wc 也是 fork，没必要 5 秒查一次行数。
    if [ $((TICK % 12)) -eq 0 ] && [ -f "$LOG" ] && [ "$(wc -l < "$LOG")" -gt 2000 ]; then
        tail -n 800 "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG" 2>/dev/null
    fi

    # 调度器 0.3 秒一拍：节拍由 pg_sched_tick 内部的 4 个子步控制（子步间睡 0.03s，实测一拍约 0.3s），
    # 主循环这里不再额外 sleep；调频按线性线吸附 OPP + 分方向滑行，
    # 频点值没变时 pg_cpu_lock / pg_gpu_apply 读回相同直接跳过写入。
    if [ "$SCHED_ENABLE" = "1" ]; then
        _n=0
        # 16 拍 × 约 0.3 秒 ≈ 4.8 秒，主循环周期仍约 5 秒
        while [ "$_n" -lt 16 ]; do
            pg_sched_tick
            _n=$((_n + 1))
        done
    else
        sleep 5
    fi
done
