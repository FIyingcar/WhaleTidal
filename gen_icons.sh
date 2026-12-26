#!/system/bin/sh
# 生成已装应用图标缓存（run/icons/<pkg>.img），供 WebUI 应用选择器显示
# 方案1: IconDex.jar 从 APK 资源表直接加载图标（AssetManager + Resources，不跨进程）
# 方案2: 方案1 没拿到的，用 unzip 从 APK 里抠 ic_launcher（兜底，资源混淆的应用无效）
#
# 增量逻辑：已存在的 .img 直接跳过，只补新装/缺失的。
# 尺寸上限放到 80KB —— 系统渲染的图标一般 192~512px，PNG 在 30~80KB，
# 旧的 15KB 上限会把它们全删掉，等于一个图标都留不下来。压缩交给前端 canvas 做。

MODDIR=${0%/*}
OUT="$MODDIR/run/icons"
RUN="$MODDIR/run"
mkdir -p "$OUT"

PKGS=$(pm list packages -3 2>/dev/null | sed 's/package://')

# 包列表指纹：WebUI 用它判断缓存是否过期（新装/卸载应用会变）
SIG=$(printf '%s' "$PKGS" | md5sum 2>/dev/null | cut -d' ' -f1)
[ -z "$SIG" ] && SIG=$(printf '%s' "$PKGS" | cksum 2>/dev/null | cut -d' ' -f1)

# ---------- 应用名导出 ----------
# 统一写到 run/appnames.txt（WebUI 读的就是这个），再同步一份到 icons/ 下兼容旧版
if [ -f "$MODDIR/NameDex.jar" ] && [ -n "$PKGS" ]; then
    CLASSPATH="$MODDIR/NameDex.jar" app_process /system/bin AppName "$RUN/appnames.txt" $PKGS >/dev/null 2>&1
    [ -s "$RUN/appnames.txt" ] && cp -f "$RUN/appnames.txt" "$OUT/appnames.txt" 2>/dev/null
fi

# ---------- 方案1: 从 APK 资源表直接加载（主路径） ----------
# IconDex 已重写：不再走 PackageManager.getApplicationIcon()（Android 15 上
# 非应用进程调它会被拒，拿到的全是同一张全透明图），改成
# getApplicationInfo 读元数据 → AssetManager.addAssetPath 把 APK 挂成本进程
# 资源表 → Resources 解析 icon 资源 ID → BitmapDrawable 直取 Bitmap。
# 全程不跨进程，微信/抖音这种资源混淆的也能出图。
if [ -f "$MODDIR/IconDex.jar" ]; then
    _todo=""
    for p in $PKGS; do
        [ -z "$p" ] && continue
        [ -s "$OUT/$p.img" ] && continue
        [ -f "$OUT/$p.done" ] && continue
        _todo="$_todo $p"
    done
    if [ -n "$_todo" ]; then
        CLASSPATH="$MODDIR/IconDex.jar" app_process /system/bin IconDump "$OUT" $_todo 2>&1 \
            | grep -E "DONE|FAIL|NO_" | head -5
    fi
fi

# ---------- 方案2: 从 APK 里直接抠图标 ----------
# 按优先级：
#   1. 文件名带 ic_launcher / app_icon / appicon / launcher_icon 的 png/webp
#   2. res/mipmap-* 下最大的 png/webp（老应用的图标都在这）
#   3. res/drawable-* 下大于 2KB 的最大 png/webp（兜底）
# 拿不到就留空 —— 前端会显示首字母方块，总比"所有应用一个图标"强。
# 注意：抖音这类用 AAB 资源混淆的 APK，res 下面的文件名变成 r/4bo.xml，
# 这里必然拿不到，属于预期，不是 bug。
for p in $PKGS; do
    [ -z "$p" ] && continue
    [ -s "$OUT/$p.img" ] && continue
    # 上一轮已经确认拿不到（资源混淆 / AAB 重写文件名），别再花 36 秒重扫一遍
    [ -f "$OUT/$p.done" ] && continue
    _best=""; _bsz=0
    for _apk in $(pm path "$p" 2>/dev/null | sed 's/package://'); do
        [ -f "$_apk" ] || continue
        _cand=$(unzip -l "$_apk" 2>/dev/null | awk '
            $4 ~ /\.(png|webp)$/ && $4 ~ /(ic_launcher|app_icon|appicon|launcher_icon|ic_app)/                 { print $1, $4 }' | sort -rn | head -1)
        [ -z "$_cand" ] && _cand=$(unzip -l "$_apk" 2>/dev/null | awk '
            $4 ~ /^res\/mipmap/ && $4 ~ /\.(png|webp)$/ { print $1, $4 }' | sort -rn | head -1)
        [ -z "$_cand" ] && _cand=$(unzip -l "$_apk" 2>/dev/null | awk '
            $4 ~ /^res\/drawable/ && $4 ~ /\.(png|webp)$/ && $1 > 2000 { print $1, $4 }' \
            | sort -rn | head -1)
        [ -z "$_cand" ] && continue
        _sz=${_cand%% *}; _nm=${_cand#* }
        case "$_sz" in ''|*[!0-9]*) continue ;; esac
        if [ "$_sz" -gt "$_bsz" ]; then _best="$_apk|$_nm"; _bsz=$_sz; fi
    done
    [ -z "$_best" ] && { touch "$OUT/$p.done" 2>/dev/null; continue; }
    _apk=${_best%%|*}; _nm=${_best#*|}
    unzip -p "$_apk" "$_nm" > "$OUT/$p.img" 2>/dev/null
    [ -s "$OUT/$p.img" ] || rm -f "$OUT/$p.img"
done

# ---------- 写 per-pkg .done 标记 ----------
for p in $PKGS; do
    [ -z "$p" ] && continue
    [ -f "$OUT/$p.done" ] || touch "$OUT/$p.done"
done

# ---------- 清掉大于 80KB 的图标（异常大的多半是带画布的整图） ----------
for f in "$OUT"/*.img; do
    [ -f "$f" ] || continue
    sz=$(wc -c < "$f" 2>/dev/null)
    case "$sz" in ''|*[!0-9]*) rm -f "$f"; continue ;; esac
    [ "$sz" -gt 81920 ] && rm -f "$f"
done

# ---------- 清理已卸载应用的残留 ----------
for f in "$OUT"/*.img "$OUT"/*.done; do
    [ -f "$f" ] || continue
    b=$(basename "$f"); p=${b%.*}
    printf '%s\n' "$PKGS" | grep -qx "$p" || rm -f "$f"
done

# ---------- 写指纹与完成标记 ----------
echo "$SIG" > "$RUN/icons/.sig" 2>/dev/null
touch "$RUN/.icons_done" 2>/dev/null

echo "done $(ls "$OUT"/*.img 2>/dev/null | wc -l) icons sig=$SIG"
