#!/system/bin/sh
# post-fs-data：尝试把 zram 压缩算法预设为 zstdn
#
# 安全策略（重要）：
#   只在 zram 尚未初始化（disksize=0）时写 comp_algorithm，
#   绝不执行 swapoff / reset —— 这台机器的 zram 由 hybridswap 接管，
#   reset 之后 disksize 无法再写入，会导致整台机器没有 swap。
#   如果初始化已经完成，就保持原样（lz4 也能正常工作）。

MODDIR=${0%/*}
LOG="$MODDIR/tidal.log"

(
    Z=/sys/block/zram0
    [ -f "$Z/comp_algorithm" ] || exit 0

    grep -q '\[zstdn\]' "$Z/comp_algorithm" 2>/dev/null && exit 0

    # 等 init 完成 comp_algorithm 的默认写入
    sleep 4

    ds=$(cat "$Z/disksize" 2>/dev/null)
    if [ -z "$ds" ] || [ "$ds" = "0" ]; then
        if echo zstdn > "$Z/comp_algorithm" 2>/dev/null; then
            echo "[$(date '+%m-%d %H:%M:%S')] zram 算法预设成功 -> $(cat "$Z/comp_algorithm" 2>/dev/null)" >> "$LOG"
        else
            echo "[$(date '+%m-%d %H:%M:%S')] zram 算法预设失败（写入被拒）" >> "$LOG"
        fi
    else
        echo "[$(date '+%m-%d %H:%M:%S')] zram 已初始化(disksize=$ds)，跳过算法切换" >> "$LOG"
    fi
) &
