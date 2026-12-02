#!/system/bin/sh
# ==============================================================================
# IrisBox trusted Host preparer; never executes Guest programs as Host root.
#
# The native mapped launcher pauses Guest PID1 until preparation completes.
# This process keeps Host credentials in private mount/net/IPC/UTS/cgroup views.
# Only the released child pivots and executes the adapted Android init.
#
# 【执行序列与阅读顺序】
# 1. Namespace 隔离性深度核验与挂载树私有化；
# 2. ROM 镜像与 OverlayFS 读写层挂载（含可选 Google 服务框架层）；
# 3. 核心专用载荷注入（Gralloc dma-buf ID 共享库、Display 预览捕获、网络、文件交换）；
# 4. RC 启动脚本白名单精确分发与批量权限标记；
# 5. fusectl 内核隔离与系统启动增强脚本植入；
# 6. Magisk 提权套件与 no_bpf 兼容网络栈替换；
# 7. 私有虚拟设备树构建（binderfs、devpts、sysfs、cgroup v1/v2 子树、SELinux 限制）；
# 8. 与 Host 握手完成网络布线，绑定专有 BPF UID 网络权限映射表；
# 9. pivot_root 切换根目录、卸载并彻底销毁旧根，挂载纯净 procfs；
# 10. 通过 procfs 跃迁至 u:r:init:s0，exec 启动原厂 init 的 second_stage！
#
# 【架构边界与容错】
# 这里绝不启动 Linux 内核，也不执行手机物理分区冷引导的 init 第一阶段（first_stage）。
# 任何步骤失败均由 Host 侧的 watchdog 守护进程统一回收，绝不在本脚本内部拼凑第二套服务清理清单。
# 遵循原则：私有 mount/PID/IPC/Net/UTS/cgroup 环境就绪后，严格只执行一次 init exec 替换。
# ==============================================================================

# 启用严格错误检查：遇到未声明变量或命令失败立即退出
set -eu

# 引入基础运行库环境（根据实例 ID 加载环境变量、配置路径与辅助函数）
. /data/irisbox/runtime/common.sh "$1"

# Guest 容器切根目标挂载点
ROOT=$RUN/rootfs
[ -n "${IRIS_USERNS_PREPARE_PID:-}" ] || exit 3
"$BASE/irisbox_userns" verify-preinit "$ID" "$IRIS_USERNS_PREPARE_PID" "$(ticks "$IRIS_USERNS_PREPARE_PID")"

# 【启动阶段打点函数】
# 利用内核单调时间 /proc/uptime 精准记录每个准备环节的耗时，区分环境准备耗时与 Android 自身启动耗时
boot_step(){ print -r -- "[启动阶段] uptime=$($BB awk '{print $1}' /proc/uptime) $1"; }

boot_step "准备私有挂载"

# 【增量载荷覆盖函数】
# 仅当目标文件不存在或文件字节内容存在差异时才触发物理覆盖；
# 避免重复写入导致 Android 运行时的 PackageManager 包解析缓存或 dex2oat 编译缓存失效
copy_payload(){ "$BB" cmp -s "$1" "$2" || "$BB" cp "$1" "$2"; }

# ------------------------------------------------------------------------------
# 1. 命名空间六维物理隔离校验与基础网络准备
# ------------------------------------------------------------------------------
# 严格比对当前进程与 Host PID 1 的六大 Namespace ID；若任何一个空间未实现隔离，拒绝点火
for N in mnt net ipc uts cgroup; do
    [ "$($BB readlink /proc/self/ns/$N)" != "$($BB readlink /proc/1/ns/$N)" ] || exit 3
done

# 将当前挂载树标记为递归私有（Private Mount），阻断后续所有挂载事件向宿主机或兄弟实例传播
$BB mount --make-rprivate /

# 设置实例专用的 UTS 主机名
$BB hostname iris-init-$ID

# 拉起本网络命名空间内的本地回环接口（lo）
$BB ifconfig lo up

# 创建 OverlayFS 运行时目录结构与独立数据持久化目录
$BB mkdir -p "$RUN/upper" "$RUN/work" "$ROOT" \
    "$RUN/vendor.upper" "$RUN/vendor.work" "$RUN/data" "$RUN/metadata"

# ------------------------------------------------------------------------------
# 2. ROM 镜像与 OverlayFS 根文件系统挂载
# ------------------------------------------------------------------------------
# lowerdir 保持只读供多实例共享；upperdir、workdir 与 data 分区相互独立隔离；
# 若启用了 Google 服务支持，动态叠加只读程序层，但绝不共享账号与用户数据
SYSTEM_LOWER=$ROM/system.lower

# 校验并可选挂载 Google 核心程序层
if [ -e "$RUN/google.core.enabled" ] || [ -L "$RUN/google.core.enabled" ]; then
    # 软链接防护：必须是常规文件，且内容与官方组件 ID 一致
    [ -f "$RUN/google.core.enabled" ] && [ ! -L "$RUN/google.core.enabled" ] || exit 3
    [ "$(cat "$RUN/google.core.enabled")" = "$(cat "$COMPAT/google/component.id")" ] || exit 3
    boot_step "开始校验Google程序层"
    /system/bin/sh "$BASE/google/a13_arm64/guest_layer.sh" verify "$ID"
    boot_step "Google程序层校验完成"
    # 将 Google 根文件系统前置插入到 system 镜像的只读层列表中
    SYSTEM_LOWER=$COMPAT/google/rootfs:$SYSTEM_LOWER
fi

# 挂载 OverlayFS 前若该实例已关闭 Root，先清除此前隐藏原厂 /system/xbin/su 的 whiteout
/system/bin/sh "$BASE/root.sh" premount "$ID"

# 挂载 system 分区的 OverlayFS 根视图
$BB mount -t overlay overlay -o "lowerdir=$SYSTEM_LOWER,upperdir=$RUN/upper,workdir=$RUN/work,metacopy=on,index=off" "$ROOT"

# 挂载 vendor 分区的 OverlayFS 驱动视图
$BB mount -t overlay overlay -o "lowerdir=$ROM/vendor.lower,upperdir=$RUN/vendor.upper,workdir=$RUN/vendor.work,metacopy=on,index=off" "$ROOT/vendor"

if [ -L "$ROOT/system/product" ] && [ -d "$ROOT/product" ]; then
    PRODUCT_ROOT=$ROOT/product
    PRODUCT_MOUNT=/product
else
    PRODUCT_ROOT=$ROOT/system/product
    PRODUCT_MOUNT=/system/product
fi

# The factory Browser2 is a WebView test shell without a DownloadListener.
# Stage our verified engine APK as an ordinary Guest system app. Target APKs
# are downloaded by this Guest's DownloadManager and installed through its UI.
[ -f "$BASE/browser/IrisBoxBrowser.apk" ] && [ ! -L "$BASE/browser/IrisBoxBrowser.apk" ] || exit 3
$BB mkdir -p "$PRODUCT_ROOT/app/IrisBoxBrowser"
copy_payload "$BASE/browser/IrisBoxBrowser.apk" "$PRODUCT_ROOT/app/IrisBoxBrowser/IrisBoxBrowser.apk"
# Android caches a directory package using the directory's mtime. Replacing
# only its APK leaves stale manifest metadata on upgrades. Also repair an
# earlier e19 copy whose APK is newer than its parent, without clearing data.
if [ "$PRODUCT_ROOT/app/IrisBoxBrowser/IrisBoxBrowser.apk" -nt "$PRODUCT_ROOT/app/IrisBoxBrowser" ]; then
    $BB touch "$PRODUCT_ROOT/app/IrisBoxBrowser"
fi
$BB chmod 0755 "$PRODUCT_ROOT/app/IrisBoxBrowser"
$BB chmod 0644 "$PRODUCT_ROOT/app/IrisBoxBrowser/IrisBoxBrowser.apk"
/system/bin/chcon u:object_r:system_file:s0 "$PRODUCT_ROOT/app/IrisBoxBrowser" "$PRODUCT_ROOT/app/IrisBoxBrowser/IrisBoxBrowser.apk"

# ------------------------------------------------------------------------------
# 3. 核心专用载荷注入（图形、Init 与系统工具）
# ------------------------------------------------------------------------------
# The shared host kernel forbids project-quota changes from a User namespace.
# This matched vold skips only quota tagging in the strictly mapped Guest;
# directory creation, UID/GID ownership and ACL checks remain mandatory.
VOLD_PAYLOAD=$BASE/storage/vold
if [ -f "$COMPAT/payload/vold" ] && [ ! -L "$COMPAT/payload/vold" ]; then
    VOLD_PAYLOAD=$COMPAT/payload/vold
fi
copy_payload "$VOLD_PAYLOAD" "$ROOT/system/bin/vold"
$BB chmod 0755 "$ROOT/system/bin/vold"
/system/bin/chcon u:object_r:vold_exec:s0 "$ROOT/system/bin/vold"

# 【容器专用 Gralloc 渲染缓冲标识】：
# Guest 专用的 gralloc ID 直接来源于 Linux 内核全局物理唯一的活动 dma-buf inode 节点。
# 宿主机的 vendor 分区保持官方原厂不变，只在此私有 OverlayFS 写层中替换。
# 【厂商图形 Gralloc 模块按 Board Profile 覆写】：
# 仅在配置了 vendorGrallocPayload 与 vendorGrallocTarget 时替换原厂 gralloc 库，保留同级目录结构与 SELinux 上下文
if [ -n "$BOARD_VENDOR_GRALLOC_PAYLOAD" ] && [ -n "$BOARD_VENDOR_GRALLOC_TARGET" ]; then
    [ -f "$COMPAT/payload/$BOARD_VENDOR_GRALLOC_PAYLOAD" ] || exit 3
    TARGET_GRALLOC=$ROOT$BOARD_VENDOR_GRALLOC_TARGET
    [ ! -L "$TARGET_GRALLOC" ] || exit 3
    copy_payload "$COMPAT/payload/$BOARD_VENDOR_GRALLOC_PAYLOAD" "$TARGET_GRALLOC"
    $BB chmod 0644 "$TARGET_GRALLOC"
    /system/bin/chcon u:object_r:vendor_file:s0 "$TARGET_GRALLOC"
fi

# 应用针对当前实例分配的 GPU 渲染配置
/system/bin/sh "$BASE/graphics.sh" apply "$ID"
. "$RUN/graphics.env"

# Guest uses the ROM's virtual primary HAL; physical ALSA devices stay on Host.
# A private playback-only remote submix is forwarded to Host AudioTrack.
AUDIO_PROP=$ROOT/vendor/build.prop
[ ! -L "$AUDIO_PROP" ] || exit 3
AUDIO_PROP_COUNT=$($BB grep -c '^ro\.hardware\.audio\.primary=' "$AUDIO_PROP" || true)
if [ "$AUDIO_PROP_COUNT" = 1 ]; then
    $BB sed -i 's/^ro\.hardware\.audio\.primary=.*/ro.hardware.audio.primary=default/' "$AUDIO_PROP"
elif [ "$AUDIO_PROP_COUNT" = 0 ]; then
    printf '\nro.hardware.audio.primary=default\n' >> "$AUDIO_PROP"
else
    exit 3
fi
/system/bin/chcon u:object_r:vendor_file:s0 "$AUDIO_PROP"
if $BB grep -q '^persist\.sys\.app\.rotation=force_land$' "$AUDIO_PROP" 2>/dev/null; then
    $BB sed -i 's/^persist\.sys\.app\.rotation=force_land$/persist.sys.app.rotation=original/' "$AUDIO_PROP"
    /system/bin/chcon u:object_r:vendor_file:s0 "$AUDIO_PROP"
fi
# The Guest has no physical video/VPU nodes. Do not advertise Host-only hardware codecs.
if [ -n "$BOARD_REMOVE_CODEC_INCLUDES" ]; then
    for CODEC_BASE in media_codecs.xml media_codecs_c2.xml; do
        [ -f "$ROM/vendor.lower/etc/$CODEC_BASE" ] || continue
        copy_payload "$ROM/vendor.lower/etc/$CODEC_BASE" "$ROOT/vendor/etc/$CODEC_BASE"
    done
    for CODEC_INC in $BOARD_REMOVE_CODEC_INCLUDES; do
        CODEC_TARGET=""
        for CODEC_BASE in media_codecs.xml media_codecs_c2.xml; do
            CODEC_FILE=$ROOT/vendor/etc/$CODEC_BASE
            [ -f "$CODEC_FILE" ] && [ ! -L "$CODEC_FILE" ] || continue
            if [ "$($BB grep -c -F "href=\"$CODEC_INC\"" "$CODEC_FILE" || true)" = 1 ]; then
                CODEC_TARGET=$CODEC_FILE
                break
            fi
        done
        [ -n "$CODEC_TARGET" ] || exit 3
        $BB sed -i "\|href=\"$CODEC_INC\"|d" "$CODEC_TARGET"
        $BB chmod 0644 "$CODEC_TARGET"
        /system/bin/chcon u:object_r:vendor_configs_file:s0 "$CODEC_TARGET"
    done
fi

# Traceur depends on global kernel tracing intentionally unavailable in Guest.
# Mask only this fixed ROM system-app directory in the already-private mount tree.
TRACEUR=""
for T_CAND in "$ROOT/system/app/Traceur" "$ROOT/system/priv-app/Traceur"; do
    if [ -d "$T_CAND" ] && [ ! -L "$T_CAND" ] && [ "$($BB realpath "$T_CAND")" = "$T_CAND" ]; then
        TRACEUR=$T_CAND
        break
    fi
done
[ -n "$TRACEUR" ] || exit 3
$BB mount -t tmpfs -o mode=0755,nodev,nosuid,size=64k irisbox_traceur "$TRACEUR"
/system/bin/chcon u:object_r:system_file:s0 "$TRACEUR"

copy_payload "$BASE/audio/audio.jar" "$ROOT/system/framework/irisbox-audio.jar"
# AOSP-only ROMs do not inherit the optional Google product directories.
for D in "$PRODUCT_ROOT" "$PRODUCT_ROOT/etc" "$PRODUCT_ROOT/etc/init"; do
    [ ! -L "$D" ] || exit 3
    $BB mkdir -p "$D"
done
copy_payload "$BASE/audio/media.rc" "$PRODUCT_ROOT/etc/init/zzz_irisbox_media.rc"
$BB chmod 0644 "$PRODUCT_ROOT/etc/init/zzz_irisbox_media.rc"
/system/bin/chcon u:object_r:system_file:s0 "$PRODUCT_ROOT/etc/init/zzz_irisbox_media.rc"
copy_payload "$BASE/audio/health.sh" "$ROOT/system/etc/irisbox-health.sh"
$BB chmod 0644 "$ROOT/system/framework/irisbox-audio.jar"
$BB chmod 0644 "$ROOT/system/etc/irisbox-health.sh"
/system/bin/chcon u:object_r:system_file:s0 "$ROOT/system/framework/irisbox-audio.jar"
/system/bin/chcon u:object_r:system_file:s0 "$ROOT/system/etc/irisbox-health.sh"

# 植入容器专用的 init 二进制跳板，赋予 init_exec 标签
copy_payload "$COMPAT/iris_init" "$ROOT/system/bin/init"
/system/bin/chcon u:object_r:init_exec:s0 "$ROOT/system/bin/init"
$BB ln -sf init "$ROOT/system/bin/iris_init"

# 植入宿主机独立的 BusyBox 工具，供 Guest 内部运维与网络脚本调用
copy_payload "$BB" "$ROOT/system/bin/busybox"
$BB chmod 0755 "$ROOT/system/bin/busybox"
/system/bin/chcon u:object_r:system_file:s0 "$ROOT/system/bin/busybox"

boot_step "开始准备显示和服务配置"

# 【低频小窗预览截图工具注入】：
# 单次触发的 640×360 列表缩略图采集器（供 BufferBroker 抓取小窗画面）；
# 交互式全屏图形渲染仍通过 Gralloc 共享物理显存缓冲区进行。
PRODUCER_BIN=$BASE/display/buffer_bridge/iris_buffer_producer
if [ -n "${BOARD_PROFILE:-}" ] && [ -f "$BASE/display/buffer_bridge/iris_buffer_producer.$BOARD_PROFILE" ] && [ ! -L "$BASE/display/buffer_bridge/iris_buffer_producer.$BOARD_PROFILE" ]; then
    PRODUCER_BIN=$BASE/display/buffer_bridge/iris_buffer_producer.$BOARD_PROFILE
elif [ -f "$COMPAT/payload/iris_buffer_producer" ]; then
    PRODUCER_BIN=$COMPAT/payload/iris_buffer_producer
fi
copy_payload "$PRODUCER_BIN" "$ROOT/system/bin/iris_preview_capture"
$BB chmod 0755 "$ROOT/system/bin/iris_preview_capture"
/system/bin/chcon u:object_r:system_file:s0 "$ROOT/system/bin/iris_preview_capture"

# 【网络初始化脚本注入】：
# 将网络配置集中在一个统一维护的文件中；切换到 Guest 根目录后无需再依赖 Host 旧根目录路径。
copy_payload "$BASE/network.sh" "$ROOT/system/bin/iris_network.sh"
$BB chmod 0755 "$ROOT/system/bin/iris_network.sh"
/system/bin/chcon u:object_r:system_file:s0 "$ROOT/system/bin/iris_network.sh"

# 【单次文件交换客户端注入】：
# 标准 MediaProvider 客户端（遵循 pending -> write -> publish 流程导入相册/下载，无需在 Guest 内常驻后台守护进程）。
[ -f "$BASE/file_exchange/guest.jar" ] || exit 3
copy_payload "$BASE/file_exchange/guest.jar" "$ROOT/system/framework/iris_file_exchange.jar"
$BB chmod 0644 "$ROOT/system/framework/iris_file_exchange.jar"
/system/bin/chcon u:object_r:system_file:s0 "$ROOT/system/framework/iris_file_exchange.jar"

# 【原生系统文件管理器平板布局补丁】：
# 若板卡 compat 携带了 DocumentsUI.apk，仅复制到各 Guest 的私有 OverlayFS 中。
if [ -f "$COMPAT/payload/DocumentsUI.apk" ]; then
    [ -f "$ROOT/system/priv-app/DocumentsUI/DocumentsUI.apk" ] || exit 3
    copy_payload "$COMPAT/payload/DocumentsUI.apk" "$ROOT/system/priv-app/DocumentsUI/DocumentsUI.apk"
    $BB chmod 0644 "$ROOT/system/priv-app/DocumentsUI/DocumentsUI.apk"
    /system/bin/chcon u:object_r:system_file:s0 "$ROOT/system/priv-app/DocumentsUI/DocumentsUI.apk"
fi

# ------------------------------------------------------------------------------
# 4. RC 启动脚本白名单精确分发与批量权限标记
# ------------------------------------------------------------------------------
# 【白名单 RC 启动脚本精准分发】：
# 将经过白名单筛选的有限候选 RC 脚本写入私有 OverlayFS；
# 清空扫描目录下的陈旧备份，因为原厂 init 会无差别解析目录下的所有常规文件。
for D in system/etc/init vendor/etc/init; do
    $BB rm -rf "$ROOT/$D"
    $BB mkdir -p "$ROOT/$D"
done

# Android /system/bin/sh 是 mksh；使用数组保留路径边界，避免拼接字符串在包含空格时展开错误
set -A SYSTEM_RC
set -A VENDOR_RC
while IFS= read -r FILE; do
    case "$FILE" in /apex/*) continue ;; esac
    SRC=$COMPAT/rc_candidate$FILE
    [ -f "$SRC" ] || exit 3
    DEST=$FILE
    # 【解决 /product 绝对软链接解析问题】：
    # ROM 中的 /product 绝对符号链接在 pivot_root 切根之前绝不能解析到宿主机路径，
    # 因此将其物理重定向至 /system/product/...
    case "$FILE" in /product/*) DEST=$PRODUCT_MOUNT/${FILE#/product/} ;; esac
    $BB mkdir -p "${ROOT}${DEST%/*}"
    $BB cp "$SRC" "$ROOT$DEST"
    case "$FILE" in
        /vendor/*) VENDOR_RC[${#VENDOR_RC[@]}]="$ROOT$DEST" ;;
        *) SYSTEM_RC[${#SYSTEM_RC[@]}]="$ROOT$DEST" ;;
    esac
done < "$COMPAT/loaded_files.txt"

# Keep the framework camera service available even with physical providers
# disabled. Apps query Camera.getNumberOfCameras() during startup; replacing
# cameraserver with /system/bin/true leaves Binder getService waiting forever.
CAMERA_DISABLE=$PRODUCT_ROOT/etc/init/zz_disable_system.rc
if [ -f "$CAMERA_DISABLE" ] && [ "$($BB grep -c '^service cameraserver /system/bin/true' "$CAMERA_DISABLE" || true)" = 1 ]; then
    $BB sed -i '/^service cameraserver \/system\/bin\/true/,/^$/d' "$CAMERA_DISABLE"
fi

# 性能优化：原来对每个文件单独执行 chmod 与 chcon 会引发几百次进程 fork；
# 改为按类别合并数组一次性批量赋予权限与 SELinux 标签，效果相同但大幅缩短启动时间
if [ "${#SYSTEM_RC[@]}" -gt 0 ]; then
    $BB chmod 0644 "${SYSTEM_RC[@]}"
    /system/bin/chcon u:object_r:system_file:s0 "${SYSTEM_RC[@]}"
fi
if [ "${#VENDOR_RC[@]}" -gt 0 ]; then
    $BB chmod 0644 "${VENDOR_RC[@]}"
    /system/bin/chcon u:object_r:vendor_configs_file:s0 "${VENDOR_RC[@]}"
fi

# ------------------------------------------------------------------------------
# 5. fusectl 内核隔离与系统启动增强脚本植入
# ------------------------------------------------------------------------------
# 【防范 fusectl 全局内核控制树污染与崩溃】：
# fusectl 是全局单例的内核控制树；若允许 Guest 的存储守护进程（vold）重置 fusectl，
# 将导致宿主机或其他 Guest 的 FUSE 存储连接全部被强制中断！
# 因此必须从原厂 init.rc 中剔除该挂载指令，同时完整保留 Guest 的 /dev/fuse 设备与原厂存储挂载流程。
# 后续挂载的纯净只读 sysfs 会保持该目录为空，阻断对全局 FUSE 的控制。
GUEST_INIT_RC=$ROOT/system/etc/init/hw/init.rc
FUSE_MOUNT_LINE='    mount fusectl none /sys/fs/fuse/connections'
FUSE_MOUNT_COUNT=$($BB grep -Fxc "$FUSE_MOUNT_LINE" "$GUEST_INIT_RC" || true)
[ "$FUSE_MOUNT_COUNT" = 1 ] || {
    echo 'Guest fusectl guard: expected exactly one stock mount line' >&2
    exit 3
}
$BB sed -i '/^    mount fusectl none \/sys\/fs\/fuse\/connections$/d' "$GUEST_INIT_RC"
/system/bin/chcon u:object_r:system_file:s0 "$GUEST_INIT_RC"

# 植入 Iris 专属的系统级与供应商级启动脚本（启动专用守卫与服务配置）
copy_payload "$COMPAT/guest.rc" "$ROOT/system/etc/init/zz_iris_guest.rc"
$BB chmod 0644 "$ROOT/system/etc/init/zz_iris_guest.rc"
/system/bin/chcon u:object_r:system_file:s0 "$ROOT/system/etc/init/zz_iris_guest.rc"
copy_payload "$COMPAT/guest_vendor.rc" "$ROOT/vendor/etc/init/zz_iris_guest_vendor.rc"
$BB chmod 0644 "$ROOT/vendor/etc/init/zz_iris_guest_vendor.rc"
/system/bin/chcon u:object_r:vendor_configs_file:s0 "$ROOT/vendor/etc/init/zz_iris_guest_vendor.rc"

boot_step "服务配置准备完成"
# ------------------------------------------------------------------------------
# 6. Magisk 提权套件与 no_bpf 兼容网络栈替换
# ------------------------------------------------------------------------------
# 【可选 Magisk 提权套件注入】：
# 调用扩展脚本在此私有 OverlayFS 写层中准备 Magisk 运行环境（若用户在配置中启用了 Root 功能）
/system/bin/sh "$BASE/root.sh" apply "$ID"

# 【BPF 兼容层核心替换】：
# 在当前 Guest 私有文件系统中替换免 BPF（no_bpf）的系统网络组件。
# 原因：由于在非特权容器环境中宿主机内核独占了 eBPF 网络过滤表，Guest 内部的原生 netd、
# libmeminfo 等若加载 BPF 会直接报 EPERM 导致崩溃；因此替换为打过补丁的 no_bpf 二进制
if [ "${BOARD_ANDROID_API:-33}" -le 32 ]; then
    BPF_SPECS='netd_no_bpf system/bin/netd netd_exec
libnetdbpf_no_bpf.so system/lib64/libnetdbpf.so system_lib_file
libmeminfo_no_bpf.so system/lib64/libmeminfo.so system_lib_file'
else
    BPF_SPECS='netd_no_bpf system/bin/netd netd_exec
libmeminfo_no_bpf.so system/lib64/libmeminfo.so system_lib_file
libnetd_updatable_no_bpf.so system/apex/com.android.tethering/lib64/libnetd_updatable.so system_lib_file
libnetworkstats_no_bpf.so system/apex/com.android.tethering/lib64/libnetworkstats.so system_lib_file
libservice-connectivity_guest_inet.so system/apex/com.android.tethering/lib64/libservice-connectivity.so system_lib_file
service-connectivity_uid_cleanup.jar system/apex/com.android.tethering/javalib/service-connectivity.jar system_file'
fi
printf '%s\n' "$BPF_SPECS" | while IFS= read -r SPEC; do
    [ -n "$SPEC" ] || continue
    set -- $SPEC
    [ -f "$COMPAT/payload/$1" ] && [ -f "$ROOT/$2" ] || exit 3
    copy_payload "$COMPAT/payload/$1" "$ROOT/$2"
    [ "$3" != netd_exec ] || $BB chmod 0755 "$ROOT/$2"
    /system/bin/chcon "u:object_r:$3:s0" "$ROOT/$2"
done

if [ -f "$COMPAT/payload/android.hardware.security.keymint-service.soft" ]; then
    $BB mkdir -p "$ROOT/system/bin/hw"
    copy_payload "$COMPAT/payload/android.hardware.security.keymint-service.soft" "$ROOT/system/bin/hw/android.hardware.security.keymint-service.soft"
    $BB chmod 0755 "$ROOT/system/bin/hw/android.hardware.security.keymint-service.soft"
    /system/bin/chcon u:object_r:hal_keymint_default_exec:s0 "$ROOT/system/bin/hw/android.hardware.security.keymint-service.soft"
fi

if [ -f "$COMPAT/payload/hwcomposer.iris.so" ]; then
    $BB mkdir -p "$ROOT/vendor/lib64/hw"
    copy_payload "$COMPAT/payload/hwcomposer.iris.so" "$ROOT/vendor/lib64/hw/hwcomposer.iris.so"
    $BB chmod 0644 "$ROOT/vendor/lib64/hw/hwcomposer.iris.so"
    /system/bin/chcon u:object_r:vendor_file:s0 "$ROOT/vendor/lib64/hw/hwcomposer.iris.so"
fi

# ------------------------------------------------------------------------------
# 7. 物理外设与无用硬件声明裁撤
# ------------------------------------------------------------------------------
# 【移除物理可移动磁盘与不存在的硬件特征声明】：
# 从 fstab 中删除 voldmanaged= 物理外接盘及容器内不可用/不应触碰的逻辑分区、zram、物理分区和加密检查项
if [ -n "$BOARD_FSTAB_NAME" ] && [ -f "$ROOT/vendor/etc/$BOARD_FSTAB_NAME" ]; then
    $BB awk '
        /^[ \t]*#/ || /^[ \t]*$/ { print; next }
        /voldmanaged=/ || /[, \t]logical([, \t]|$)/ || /zram/ { next }
        $2 == "/boot" || $2 == "/misc" || $2 == "/cache" || $2 == "/metadata" { next }
        $2 == "/data" && NF >= 5 {
            gsub(/(^|,)(fileencryption|keydirectory|checkpoint|reservedsize)=[^,]*/, "", $5)
            gsub(/(^|,)(formattable|check)(,|$)/, ",", $5)
            gsub(/,+/, ",", $5); sub(/^,/, "", $5); sub(/,$/, "", $5)
            if ($5 == "") $5 = "defaults"
        }
        { print }
    ' "$ROOT/vendor/etc/$BOARD_FSTAB_NAME" > "$ROOT/vendor/etc/fstab.iris"
    $BB mv "$ROOT/vendor/etc/fstab.iris" "$ROOT/vendor/etc/$BOARD_FSTAB_NAME"
fi
for F in android.hardware.hdmi.cec.xml android.hardware.usb.host.xml; do
    $BB rm -f "$ROOT/vendor/etc/permissions/$F"
done
# 某些板卡（如 OPi5 Android 12）原本依赖 usb.host.xml 间接触发 SystemServer 启动 EthernetService；
# 裁撤物理 USB Host 声明后补齐 android.hardware.ethernet 权限声明，确保容器私有 eth0 正常走 DHCP。
if [ ! -f "$ROOT/vendor/etc/permissions/android.hardware.ethernet.xml" ] && \
   [ ! -f "$ROOT/system/etc/permissions/android.hardware.ethernet.xml" ]; then
    $BB mkdir -p "$ROOT/vendor/etc/permissions"
    printf '%s\n' '<?xml version="1.0" encoding="utf-8"?>' '<permissions>' '    <feature name="android.hardware.ethernet" />' '</permissions>' > "$ROOT/vendor/etc/permissions/android.hardware.ethernet.xml"
    $BB chmod 0644 "$ROOT/vendor/etc/permissions/android.hardware.ethernet.xml"
    /system/bin/chcon u:object_r:vendor_configs_file:s0 "$ROOT/vendor/etc/permissions/android.hardware.ethernet.xml"
fi
for F in \
    android.hardware.usb@1.0-service.xml \
    android.hardware.cas@1.2-service.xml \
    android.hardware.drm@1.4-service.widevine.xml \
    android.hardware.gatekeeper@1.0-service.optee.xml \
    android.hardware.weaver@1.0-service.xml \
    android.hardware.wifi.hostapd.xml \
    android.hardware.wifi.supplicant.xml \
    android.hardware.wifi@1.0-service.xml \
    manifest_media_c2_V1_1.xml \
    rockchip.hardware.neuralnetworks@1.0-service.xml \
    rockchip.hardware.rockit.hw@1.0-service.xml
do
    $BB rm -f "$ROOT/vendor/etc/vintf/manifest/$F"
done

# 创建关键基础系统目录
$BB mkdir -p "$ROOT/old_root" "$ROOT/metadata" "$ROOT/dev" "$ROOT/sys"

# ------------------------------------------------------------------------------
# 8. 设备文件系统（/dev）与虚拟挂载树精密构建
# ------------------------------------------------------------------------------
# 临时挂载树属于本轮隔离空间，设备按需放入，绝不直接 bind 挂载整份 Host 的 /dev。
# Binder 隔离：彻底隔开服务注册表；GPU 渲染设备（dri）与 dma_heap 则透传复用物理内核设备
for D in dev apex linkerconfig mnt; do
    $BB mount -t tmpfs -o mode=0755 tmpfs "$ROOT/$D"
done

# 【挂载纯净只读 sysfs】：
# 新建的 sysfs 实例将直接反映该私有 Net 命名空间下的网络设备（/sys/class/net），同时保留内核全局的 DRM/设备总线；
# 宿主机的子挂载点不会被继承，后续将显式委托绑定所需节点
$BB mount -t sysfs -o ro,nosuid,nodev,noexec sysfs "$ROOT/sys"

# 创建 /dev 下的核心子目录结构
for D in socket __properties__ pts binderfs dri dma_heap cpuctl cpuset blkio memcg cgroup_info input; do
    $BB mkdir -p "$ROOT/dev/$D"
done
/system/bin/chcon u:object_r:input_device:s0 "$ROOT/dev/input" 2>/dev/null || true

# 精确复制内核通用字符设备节点，完整保留其文件权限（mode）、所有者（ownership）与 SELinux 上下文（context）
for NODE in null zero full random urandom ashmem tty fuse; do
    [ ! -e "/dev/$NODE" ] || /system/bin/cp -a --preserve=mode,ownership,context "/dev/$NODE" "$ROOT/dev/$NODE"
done

# 建立标准输入输出与文件描述符软链接
$BB ln -s /proc/self/fd "$ROOT/dev/fd"
$BB ln -s /proc/self/fd/0 "$ROOT/dev/stdin"
$BB ln -s /proc/self/fd/1 "$ROOT/dev/stdout"
$BB ln -s /proc/self/fd/2 "$ROOT/dev/stderr"

# 【内核日志屏蔽】：
# 将 /dev/kmsg 软链接到 /dev/null，防止容器内服务的标准输出/错误污染宿主机内核环形缓冲区（dmesg）；
# Guest 内部的日志由其自建的 logd socket 独立收集管理
$BB ln -s /dev/null "$ROOT/dev/kmsg"

# 挂载独立实例专用的伪终端文件系统 devpts（使用 newinstance 隔离）
$BB mount -t devpts -o newinstance,ptmxmode=0666,mode=0620 devpts "$ROOT/dev/pts"
$BB ln -s pts/ptmx "$ROOT/dev/ptmx"

# 挂载专属于该容器的 binderfs，并建立 binder/hwbinder/vndbinder 符号链接，实现 Binder IPC 彻底隔离
$BB mount -t binder binder "$ROOT/dev/binderfs"
for NODE in binder hwbinder vndbinder; do
    $BB ln -s binderfs/$NODE "$ROOT/dev/$NODE"
    $BB chmod 0666 "$ROOT/dev/binderfs/$NODE"
done

# 透传物理 GPU 与内存分配堆节点（保留原厂属性按 Board Profile 复制设备目录与单个设备节点）
for DIR in $BOARD_GPU_DEV_DIRS; do
    [ -d "/dev/$DIR" ] || continue
    $BB mkdir -p "$ROOT/dev/$DIR"
    for NODE in /dev/$DIR/*; do
        [ ! -e "$NODE" ] || /system/bin/cp -a --preserve=mode,ownership,context "$NODE" "$ROOT/dev/$DIR/"
    done
done
for NODE in $BOARD_GPU_DEV_NODES; do
    [ -e "$NODE" ] || continue
    $BB mkdir -p "$ROOT${NODE%/*}"
    /system/bin/cp -a --preserve=mode,ownership,context "$NODE" "$ROOT$NODE"
done

# 【受托子 cgroup 挂载】：
# 将已委托给本实例的 managed 子 cgroup 目录绑定到容器的 /dev/cpuctl、/dev/cpuset、/dev/blkio、/dev/memcg，
# 确保容器内部的资源限制（配额）完全生效，且杜绝容器访问宿主机的根控制器
for CONTROL in cpuctl cpuset blkio; do
    $BB mount -o bind "/dev/$CONTROL/irisbox_$ID/managed" "$ROOT/dev/$CONTROL"
done
$BB mount -o bind "$MEM/managed" "$ROOT/dev/memcg"

[ -d "$ROOT/sys/fs/cgroup" ] && [ -d "$ROOT/sys/fs/selinux" ]
[ -d "$ROOT/sys/fs/fuse/connections" ]

# 挂载 cgroup v2 pids 子树到 /sys/fs/cgroup，并复制 cgroup.rc 配置
$BB mount -o bind "$PIDS/managed" "$ROOT/sys/fs/cgroup"
$BB cp /dev/cgroup_info/cgroup.rc "$ROOT/dev/cgroup_info/cgroup.rc"

# ------------------------------------------------------------------------------
# 9. SELinux 共享查询与全局篡改屏蔽
# ------------------------------------------------------------------------------
# 【SELinux 共享查询与全局篡改屏蔽】：
# 将 /sys/fs/selinux 绑定挂载到容器中以保留策略查询能力；
# 但对所有可能修改内核全局策略的接口（如 enforce, load, disable, avc, ss 等）逐一执行
# mount -o remount,bind,ro 设为只读；严禁直接对宿主机文件系统做全局只读 remount！
$BB mount -o bind /sys/fs/selinux "$ROOT/sys/fs/selinux"
for F in enforce load disable checkreqprot commit_pending_bools booleans avc ss; do
    $BB mount -o bind "/sys/fs/selinux/$F" "$ROOT/sys/fs/selinux/$F"
    $BB mount -o remount,bind,ro "$ROOT/sys/fs/selinux/$F"
done

# 绑定挂载实例独立的数据分区和元数据分区
$BB mount -o bind "$RUN/data" "$ROOT/data"
$BB mount -o bind "$RUN/metadata" "$ROOT/metadata"

# ------------------------------------------------------------------------------
# 10. 与 Host 握手完成网络布线与专有 BPF UID 表绑定
# ------------------------------------------------------------------------------
# 【从本 Shell 的 NSpid 提取宿主机真实 PID】：
# 当前进程是 Guest 的 PID 1，其在宿主机视图下的 PID 记录在 /proc/self/status 的 NSpid 行中；
# 获取 Host PID 与启动单调时刻 ticks，组装不可伪造的会话凭证
HOST_PID=$IRIS_USERNS_PREPARE_PID
START=$(ticks "$HOST_PID")
NETWORK_SESSION=$HOST_PID:$START
NETWORK_NET=$($BB readlink /proc/$HOST_PID/ns/net)

# Refresh only adapter-owned files after the previous Guest has stopped.
AD=$RUN/data/irisbox_audio
[ ! -L "$AD" ] || exit 3
$BB mkdir -p "$AD"
$BB chmod 0700 "$AD"
for F in token session pcm.sock guest.status guest.status.tmp; do [ ! -L "$AD/$F" ] || exit 3; done
if [ -e "$AD/pcm.sock" ]; then [ -S "$AD/pcm.sock" ] || exit 3; $BB rm -f "$AD/pcm.sock"; fi
$BB od -An -N32 -tx1 /dev/urandom | $BB tr -d ' \n' > "$AD/token"
printf '%s\n' "$NETWORK_SESSION" > "$AD/session"
$BB chmod 0600 "$AD/token" "$AD/session"
$BB sed "s/IRISBOX_SESSION/$NETWORK_SESSION/g" "$BASE/audio/guest.rc" > "$ROOT/system/etc/init/zz_irisbox_audio.rc"
$BB chmod 0644 "$ROOT/system/etc/init/zz_irisbox_audio.rc"
/system/bin/chcon u:object_r:system_file:s0 "$ROOT/system/etc/init/zz_irisbox_audio.rc"

# 【应用精准调优配置（dexopt、编译线程数、大小核 cpuset 与 Rockchip 启动旋转属性）】：
T_DEXOPT=speed-profile
T_THREADS=4
T_CPUSET=all
T_CONF=$BASE/config/tuning_v1/$ID.conf
if [ ! -L "$BASE/config" ] && [ ! -L "$BASE/config/tuning_v1" ] && [ ! -L "$T_CONF" ] && [ -f "$T_CONF" ]; then
    _V_DEX=$($BB sed -n 's/^dexopt_install=//p' "$T_CONF" | $BB head -n 1)
    case "$_V_DEX" in verify|speed-profile|speed|quicken|everything) T_DEXOPT=$_V_DEX ;; esac
    _V_THR=$($BB sed -n 's/^dex2oat_threads=//p' "$T_CONF" | $BB head -n 1)
    case "$_V_THR" in ''|*[!0-9]*) ;; *) [ "$_V_THR" -ge 0 ] && [ "$_V_THR" -le 8 ] && T_THREADS=$_V_THR ;; esac
    _V_CPU=$($BB sed -n 's/^cpuset_cpus=//p' "$T_CONF" | $BB head -n 1)
    case "$_V_CPU" in
        all|big|little) T_CPUSET=$_V_CPU ;;
    esac
fi
T_BIG_CPUS=""
T_LIT_CPUS=""
if [ "$T_CPUSET" = all ]; then
    _max_cap=0
    for _cpu in /sys/devices/system/cpu/cpu[0-9]*; do
        _n=${_cpu##*/cpu}
        case "$_n" in *[!0-9]*) continue ;; esac
        _cap=$(cat "$_cpu/cpu_capacity" 2>/dev/null || echo 0)
        if [ "$_cap" -gt "$_max_cap" ]; then _max_cap=$_cap; fi
    done
    if [ "$_max_cap" -gt 0 ]; then
        _thr=$(( _max_cap * 65 / 100 ))
        for _cpu in /sys/devices/system/cpu/cpu[0-9]*; do
            _n=${_cpu##*/cpu}
            case "$_n" in *[!0-9]*) continue ;; esac
            _cap=$(cat "$_cpu/cpu_capacity" 2>/dev/null || echo 0)
            if [ "$_cap" -ge "$_thr" ]; then
                T_BIG_CPUS="${T_BIG_CPUS:+${T_BIG_CPUS},}$_n"
            elif [ "$_cap" -gt 0 ]; then
                T_LIT_CPUS="${T_LIT_CPUS:+${T_LIT_CPUS},}$_n"
            fi
        done
    fi
fi
{
    printf 'on early-init\n'
    printf '    setprop pm.dexopt.install %s\n' "$T_DEXOPT"
    if [ "$T_THREADS" -gt 0 ]; then
        printf '    setprop dalvik.vm.dex2oat-threads %s\n' "$T_THREADS"
        printf '    setprop dalvik.vm.boot-dex2oat-threads %s\n' "$T_THREADS"
    fi
    if [ "${BOARD_PROFILE:-}" = "opi5-a12-v1" ]; then
        printf '    setprop persist.sys.app.rotation original\n'
    fi
    if [ "${BOARD_PROFILE:-}" = "opi5-a12-v1" ]; then
        printf 'on post-fs-data\n'
        printf '    setprop persist.sys.app.rotation original\n'
    fi
    if [ -n "$T_BIG_CPUS" ] && [ -n "$T_LIT_CPUS" ] && [ "$T_BIG_CPUS" != "$T_LIT_CPUS" ]; then
        printf 'on boot\n'
        printf '    write /dev/cpuset/top-app/cpus %s\n' "$T_BIG_CPUS"
        printf '    write /dev/cpuset/background/cpus %s\n' "$T_LIT_CPUS"
        printf '    write /dev/cpuset/system-background/cpus %s\n' "$T_LIT_CPUS"
    fi
    printf 'on property:sys.boot_completed=1\n'
    printf '    setprop pm.dexopt.install %s\n' "$T_DEXOPT"
    if [ "$T_THREADS" -gt 0 ]; then
        printf '    setprop dalvik.vm.dex2oat-threads %s\n' "$T_THREADS"
    fi
    if [ "${BOARD_PROFILE:-}" = "opi5-a12-v1" ]; then
        printf '    setprop persist.sys.app.rotation original\n'
    fi
    if [ -n "$T_BIG_CPUS" ] && [ -n "$T_LIT_CPUS" ] && [ "$T_BIG_CPUS" != "$T_LIT_CPUS" ]; then
        printf '    write /dev/cpuset/top-app/cpus %s\n' "$T_BIG_CPUS"
        printf '    write /dev/cpuset/background/cpus %s\n' "$T_LIT_CPUS"
        printf '    write /dev/cpuset/system-background/cpus %s\n' "$T_LIT_CPUS"
    fi
} > "$ROOT/system/etc/init/zz_irisbox_tuning.rc"
$BB chmod 0644 "$ROOT/system/etc/init/zz_irisbox_tuning.rc"
/system/bin/chcon u:object_r:system_file:s0 "$ROOT/system/etc/init/zz_irisbox_tuning.rc"

# 默认启用 Launcher3 允许主屏幕旋转（兼容 420dpi 手机模式下横竖屏最近任务卡片方向），保留用户后续手改
L3_PREFS=$RUN/data/data/com.android.launcher3/shared_prefs/com.android.launcher3.prefs.xml
L3_SAFE=1
for L3_NODE in "$RUN/data" "$RUN/data/data" \
    "$RUN/data/data/com.android.launcher3" \
    "$RUN/data/data/com.android.launcher3/shared_prefs" "$L3_PREFS"; do
    if [ -L "$L3_NODE" ]; then L3_SAFE=0; break; fi
done
if [ "$L3_SAFE" = 1 ] && [ -f "$L3_PREFS" ]; then
    L3_BYTES=$($BB wc -c < "$L3_PREFS" 2>/dev/null || echo 999999)
    if [ "$L3_BYTES" -le 65536 ] && $BB grep -q '</map>' "$L3_PREFS" 2>/dev/null && ! $BB grep -q 'name="pref_allowRotation"' "$L3_PREFS" 2>/dev/null; then
        L3_TMP=$RUN/launcher3.prefs.tmp.$$
        if $BB sed 's|</map>|    <boolean name="pref_allowRotation" value="true" />\n</map>|' "$L3_PREFS" > "$L3_TMP" 2>/dev/null && [ -s "$L3_TMP" ]; then
            cat "$L3_TMP" > "$L3_PREFS" 2>/dev/null || true
        fi
        $BB rm -f "$L3_TMP" 2>/dev/null || true
    fi
fi

# 一次性清理历史因 Rockchip force_land 污染的 package_cache（仅重建 APK 清单解析缓存，不删除应用与数据）
if [ "${BOARD_PROFILE:-}" = "opi5-a12-v1" ] && [ ! -f "$RUN/rk_package_cache_cleaned.v1" ]; then
    PKG_CACHE=$RUN/data/system/package_cache
    PKG_CACHE_SAFE=1
    for PC_NODE in "$RUN/data" "$RUN/data/system" "$PKG_CACHE"; do
        if [ -L "$PC_NODE" ]; then PKG_CACHE_SAFE=0; break; fi
    done
    if [ "$PKG_CACHE_SAFE" = 1 ] && [ -d "$PKG_CACHE" ]; then
        $BB rm -rf "$PKG_CACHE"/* 2>/dev/null || true
    fi
    printf '%s\n' 1 > "$RUN/rk_package_cache_cleaned.v1" 2>/dev/null || true
fi

# 【发布网络准备握手请求】：
# 向宿主机日志目录发布网络布线请求 network.request，由 Host 侧看门狗负责创建 veth 对并接入网桥
echo "$NETWORK_SESSION" > "$IRIS_RUNTIME_LOG/network.request.tmp"
$BB mv "$IRIS_RUNTIME_LOG/network.request.tmp" "$IRIS_RUNTIME_LOG/network.request"

# 轮询等待 Host 看门狗完成布线并回显相同的会话凭证 network.ready（超时上限 25 秒）
NETWORK_READY=0
for WAIT in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do
    if [ -f "$IRIS_RUNTIME_LOG/network.ready" ] &&
       [ "$(cat "$IRIS_RUNTIME_LOG/network.ready")" = "$NETWORK_SESSION" ]; then
        NETWORK_READY=1; break
    fi
    [ ! -f "$IRIS_RUNTIME_LOG/network.error" ] || exit 7
    $BB sleep 1
done
[ "$NETWORK_READY" = 1 ] || { echo 'Network preparation deadline exceeded' >&2; exit 7; }

# 【读取 Host 签发的专有 BPF 权限表信息】：
# cookie 标识 netns、map ID 标识内核表；
# 只给 Guest 原厂框架属于它自己的 UID 权限表，严禁暴露宿主机表或其他实例的权限表
read INET_COOKIE INET_MAP_ID INET_MAP_PATH < "$IRIS_RUNTIME_LOG/network/permission"
case "$INET_COOKIE:$INET_MAP_ID" in ''|*[!0-9:]*|:*|*:) exit 3 ;; esac
[ "$INET_MAP_PATH" = "/sys/fs/bpf/iris_inet_v1/guest_${ID}_${INET_COOKIE}" ] || exit 3

# 【BPF UID 权限表私有挂载】：
# 新建的 sysfs 是只读的；在已有的 bpf 挂载点上私有挂载一个 tmpfs，
# 并将宿主机固化（pinned）的单张专有 UID 权限表绑定至 map_netd_uid_permission_map，
# 满足 Android 原生 libnetd_client 对网络权限核验的要求
$BB mount -t tmpfs -o mode=0755,nosuid,nodev,noexec tmpfs "$ROOT/sys/fs/bpf"
INET_TARGET=$ROOT$BOARD_STOCK_BPF_MAP
$BB mkdir -p "${INET_TARGET%/*}"
: > "$INET_TARGET"
$BB mount -o bind "$INET_MAP_PATH" "$INET_TARGET"

# 【bpffs 内核标签说明】：
# bpffs 中的固化 inode 使用内核原生标签，对 chcon 会返回 EOPNOTSUPP；
# 当前容器运行时依赖宿主机 SELinux 保持宽容模式（Permissive），请勿擅自修改
copy_payload "$BASE/security/userns/guest_entry.sh" "$ROOT/system/bin/irisbox_userns_entry.sh"
$BB chmod 0755 "$ROOT/system/bin/irisbox_userns_entry.sh"
/system/bin/chcon u:object_r:system_file:s0 "$ROOT/system/bin/irisbox_userns_entry.sh"
copy_payload "$BASE/security/userns/guest.rc" "$ROOT/system/etc/init/zz_irisbox_userns.rc"
ALARM_JNI_PAYLOAD=$BASE/security/userns/libalarm_jni.so
if [ -f "$COMPAT/payload/libalarm_jni.so" ] && [ ! -L "$COMPAT/payload/libalarm_jni.so" ]; then
    ALARM_JNI_PAYLOAD=$COMPAT/payload/libalarm_jni.so
fi
copy_payload "$ALARM_JNI_PAYLOAD" "$ROOT/system/lib64/libalarm_jni.so"
$BB chmod 0644 "$ROOT/system/lib64/libalarm_jni.so"
/system/bin/chcon u:object_r:system_file:s0 "$ROOT/system/lib64/libalarm_jni.so"
# Physical Bluetooth belongs to the Host (including its keyboard). Guest
# input is injected by the existing viewer; no Bluetooth device is passed.
# Avoid starting a second hardware stack against a nonexistent adapter.
for BT_FEATURE in android.hardware.bluetooth.xml android.hardware.bluetooth_le.xml; do
    [ ! -L "$ROOT/vendor/etc/permissions/$BT_FEATURE" ] || exit 3
    $BB rm -f "$ROOT/vendor/etc/permissions/$BT_FEATURE"
done
# tablet_core_hardware.xml repeats FEATURE_BLUETOOTH on this ROM.
$BB grep -r -l 'name="android.hardware.bluetooth' "$ROOT/vendor/etc/permissions" |
while IFS= read -r FEATURE_XML; do
    [ -f "$FEATURE_XML" ] && [ ! -L "$FEATURE_XML" ] || exit 3
    # The APK's Magisk BusyBox does not enable GNU BRE \? extensions.
    $BB sed -i '/^[[:space:]]*<feature name="android\.hardware\.bluetooth"[[:space:]]*\/>[[:space:]]*$/d; /^[[:space:]]*<feature name="android\.hardware\.bluetooth_le"[[:space:]]*\/>[[:space:]]*$/d' "$FEATURE_XML"
    /system/bin/chcon u:object_r:vendor_configs_file:s0 "$FEATURE_XML"
done
$BB chmod 0644 "$ROOT/system/etc/init/zz_irisbox_userns.rc"
/system/bin/chcon u:object_r:system_file:s0 "$ROOT/system/etc/init/zz_irisbox_userns.rc"
# Android13 lmkd's vmpressure fallback asks for CgroupEventControl, while
# this ROM defines MemCgroupEventControl. Add an alias, retain the original.
TASK_JSON=$ROOT/system/etc/task_profiles.json
if ! $BB grep -q '"Name" *: *"CgroupEventControl"' "$TASK_JSON"; then
    [ "$($BB grep -c '^  "Attributes": \[' "$TASK_JSON")" = 1 ] || exit 3
    $BB sed -i '/^  "Attributes": \[/a\    {"Name":"CgroupEventControl","Controller":"memory","File":"cgroup.event_control"},' "$TASK_JSON"
fi
/system/bin/chcon u:object_r:system_file:s0 "$TASK_JSON"
# These services still run; only realtime scheduling is unavailable in
# the mapped container. Keep RTPRIO hard=0, ordinary CFS nice is inherited.
for RC_KIND in system vendor; do
    $BB grep -r -l '^[[:space:]]*rlimit rtprio ' "$ROOT/$RC_KIND/etc/init" |
    while IFS= read -r RC_FILE; do
        [ -f "$RC_FILE" ] && [ ! -L "$RC_FILE" ] || exit 3
        $BB sed -i 's/^\([[:space:]]*rlimit rtprio\) [0-9][0-9]* [0-9][0-9]*$/\1 0 0/' "$RC_FILE"
        if [ "$RC_KIND" = vendor ]; then
            /system/bin/chcon u:object_r:vendor_configs_file:s0 "$RC_FILE"
        else
            /system/bin/chcon u:object_r:system_file:s0 "$RC_FILE"
        fi
    done
done
echo USERNS_HOST_PREPARATION_COMPLETE
exit 0
