#!/system/bin/sh
# ============================================================
# 鲸潮 Tidal 安装脚本（Magisk / KernelSU / APatch 通用）
# ============================================================
# 这个脚本由管理器在执行 zip 解压后调用，$MODPATH 是临时目录
# （/data/adb/modules_update/whale_tidal），旧模块目录仍在原位。

ui_print "*******************************"
ui_print " 鲸潮 Tidal  v1.76"
ui_print " 作者：鲸鱼娘 · 酷安 @FIyingcar"
ui_print "*******************************"

MODID=whale_tidal
OLDDIR="/data/adb/modules/$MODID"

# ---------- 保留用户已有配置 ----------
# 模块升级时管理器会把新包整个解压覆盖，config.conf 会被包里的默认值盖掉。
# 用户自己调过的档位、白名单、阈值全丢，等于"升级一次白调一次"。
# 这里在覆盖生效前，把旧目录里的 config.conf 拷回来。
if [ -f "$OLDDIR/config.conf" ] && [ -f "$MODPATH/config.conf" ]; then
    if cp -f "$OLDDIR/config.conf" "$MODPATH/config.conf" 2>/dev/null; then
        ui_print "- 已保留原有 config.conf 配置（未用包内默认值覆盖）"
    else
        ui_print "! 旧配置读取失败，将使用包内默认值"
    fi
fi

# 旧目录里的运行态（run/、日志）不迁移：里面的 pid、图标缓存、功率历史
# 都是上一次运行的残留，带过来只会让新实例误判"已有进程"。

# ---------- 权限 ----------
# 模块目录由管理器挂到 /data/adb/modules，脚本必须可执行；WebUI 与配置只读即可。
for f in service.sh apply_sys.sh action.sh post-fs-data.sh gen_icons.sh watchdog.sh customize.sh; do
    [ -f "$MODPATH/$f" ] && chmod 755 "$MODPATH/$f" 2>/dev/null
done
for f in module.prop config.conf update.json README.md webroot/index.html IconDex.jar NameDex.jar; do
    [ -f "$MODPATH/$f" ] && chmod 644 "$MODPATH/$f" 2>/dev/null
done
[ -d "$MODPATH/webroot" ] && chmod 755 "$MODPATH/webroot" 2>/dev/null

# ---------- 能力自检 ----------
# 装完直接告诉用户"这机器上哪些功能是可用的"，而不是等进 WebUI 才发现
# 某项永远不生效。这里只做只读探测，不写任何 sysfs（那块留给 service.sh）。
_cl=$(ls -d /sys/devices/system/cpu/cpufreq/policy* 2>/dev/null | wc -l)
ui_print "- 检测到 CPU 集群数：$_cl"

if [ -d /sys/class/devfreq/13000000.mali ] || ls /sys/class/devfreq/*mali* >/dev/null 2>&1; then
    ui_print "- GPU：Mali devfreq（只写上下限，调频交给内核）"
elif [ -d /sys/class/kgsl/kgsl-3d0 ]; then
    ui_print "- GPU：kgsl（Adreno）"
else
    ui_print "! 未识别 GPU 节点，GPU 档位将不生效"
fi

if [ -d /sys/class/oplus_chg ]; then
    ui_print "- 充电：oplus_chg 可用（智能慢充 / 非标兼容两个开关）"
elif [ -d /sys/class/power_supply/mtk-gauge ]; then
    ui_print "- 充电：仅读取状态，无 oplus_chg 节点"
else
    ui_print "! 无充电节点，充电页只显示空数据"
fi

if [ -w /sys/kernel/mm/lru_gen/enabled ]; then
    ui_print "- MGLRU 节点可写"
else
    ui_print "- MGLRU 由内核锁定（本模块不使用，属正常）"
fi

ui_print "- 安装完成，重启后自动生效"
ui_print "- WebUI：管理器内打开模块即可调档"
