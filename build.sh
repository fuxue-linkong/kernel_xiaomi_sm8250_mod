#!/bin/bash

# Some logics of this script are copied from [scripts/build_kernel]. Thanks to UtsavBalar1231.

# Ensure the script exits on error
set -e

TOOLCHAIN_PATH=$HOME/proton-clang/proton-clang-20210522/bin
GIT_COMMIT_ID=$(git rev-parse --short=8 HEAD)
TARGET_DEVICE=$1
VARIANT="${3:-miui}"
# Optional build tag inserted into the zip name, e.g. BPF. CI passes it for
# the backport-5.10-bpf branch so its artifacts cannot be confused with the
# android15-lineage22-mod ones. Empty for local/legacy builds.
BUILD_TAG="${4:-}"
ZIP_TAG=""
if [ -n "$BUILD_TAG" ]; then
    ZIP_TAG="_${BUILD_TAG}"
fi

if [ -z "$1" ]; then
    echo "Error: No argument provided, please specific a target device."
    echo "Usage: bash build.sh <device> [ksu] [miui|aosp|both] [tag]"
    echo "Examples:"
    echo "Build for elish with KernelSU, MIUI variant (default):"
    echo "    bash build.sh elish ksu"
    echo "Build for elish with KernelSU, AOSP variant:"
    echo "    bash build.sh elish ksu aosp"
    echo "Build for elish with KernelSU, both MIUI and AOSP variants:"
    echo "    bash build.sh elish ksu both"
    echo "Build for the bpf branch (adds _BPF to the zip name):"
    echo "    bash build.sh elish ksu aosp BPF"
    exit 1
fi

case "$VARIANT" in
    miui|aosp|both) ;;
    *)
        echo "Error: unsupported variant [$VARIANT]."
        echo "Valid variants: miui, aosp, both"
        exit 1
        ;;
esac



if [ ! -d $TOOLCHAIN_PATH ]; then
    echo "TOOLCHAIN_PATH [$TOOLCHAIN_PATH] does not exist."
    echo "Please ensure the toolchain is there, or change TOOLCHAIN_PATH in the script to your toolchain path."
    exit 1
fi

echo "TOOLCHAIN_PATH: [$TOOLCHAIN_PATH]"
export PATH="$TOOLCHAIN_PATH:$PATH"

if ! command -v aarch64-linux-gnu-ld >/dev/null 2>&1; then
    echo "[aarch64-linux-gnu-ld] does not exist, please check your environment."
    exit 1
fi

if ! command -v arm-linux-gnueabi-ld >/dev/null 2>&1; then
    echo "[arm-linux-gnueabi-ld] does not exist, please check your environment."
    exit 1
fi

if ! command -v clang >/dev/null 2>&1; then
    echo "[clang] does not exist, please check your environment."
    exit 1
fi


# Enable ccache for speed up compiling 
export CCACHE_DIR="$HOME/.cache/ccache_mikernel" 
export CC="ccache gcc"
export CXX="ccache g++"
export PATH="/usr/lib/ccache:$PATH"
echo "CCACHE_DIR: [$CCACHE_DIR]"


MAKE_ARGS="ARCH=arm64 SUBARCH=arm64 O=out CC=clang CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- CROSS_COMPILE_COMPAT=arm-linux-gnueabi- CLANG_TRIPLE=aarch64-linux-gnu-"


if [ "$1" == "j1" ]; then
    make $MAKE_ARGS -j1
    exit
fi

if [ "$1" == "continue" ]; then
    make $MAKE_ARGS -j$(nproc)
    exit
fi

if [ ! -f "arch/arm64/configs/${TARGET_DEVICE}_defconfig" ]; then
    echo "No target device [${TARGET_DEVICE}] found."
    echo "Avaliable defconfigs, please choose one target from below down:"
    ls arch/arm64/configs/*_defconfig
    exit 1
fi


# Check clang is existing.
echo "[clang --version]:"
clang --version



KSU_ZIP_STR=NoKernelSU
if [ "$2" == "ksu" ]; then
    KSU_ENABLE=1
    KSU_ZIP_STR=BakaSU
else
    KSU_ENABLE=0
fi


echo "TARGET_DEVICE: $TARGET_DEVICE"

if [ $KSU_ENABLE -eq 1 ]; then
    echo "KSU is enabled (BakaSU)"
    # ReSukiSU 已更名为 BakaSU（同一项目，仓库迁移至 Baka-SU/BakaSU）。
    # 锁定到固定 commit（2026-12-26 main）以保证构建可复现。
    # 相对上一版（99ff0a2，2026-11-28）的变化与 4.19 适配核验：
    # - 64 个上游提交，其中 30 条 kernel 相关。主线：
    #   UID 策略快照/事件通知（新增 policy/uid_policy.c，用 anon_inode_getfd 等
    #   4.19 全可用，eventpoll.h include 已由上游修复）；selinux_hide 改为运行时
    #   符号解析（security_validate_transition/cap_capable/audit_log_n_untrustedstring
    #   走 kallsyms 函数指针，4.19 原型分支正确，解析失败优雅降级到原函数）；
    #   preinit_runner 链接兜底（ld.gold 无 noseparate-code 时回退，并对
    #   mmap_min_addr>0 的老内核加 -Ttext=0x18000，修复 4.19 panic）。
    # - inline_hook_check.mk / manual_hook_check.mk / susfs_compat.mk / setup.sh
    #   与上一版完全一致，8 个挂点要求不变（fs/stat.c 的 ksu_handle_vfs_fstat 等）。
    # - static_export_check.mk 的 inode_doinit_with_dentry 检查改为无条件执行：
    #   grep 要求 hooks.c 含 "static int inode_doinit_with_dentry"，本内核
    #   hooks.c:239/1487 满足，检查通过；latest_granting 等仍只查无 selinux_state 内核。
    # - kernel_compat.mk 新增 strscpy(4.3+)/strscpy_pad(5.2+)/alloc_anon_inode(3.13+)/
    #   alloc_file_pseudo(4.19+) 探测，都有版本 fallback：本内核 string.h 有
    #   strscpy/strscpy_pad、fs.h 有 alloc_anon_inode，均命中；alloc_file_pseudo
    #   声明在 file.h，fs.h 探测不命中，但 4.19+ 按版本号直接使用该函数，本内核
    #   fs/file_table.c 已 EXPORT_SYMBOL 且 file_wrapper.c include 了 file.h，无影响。
    # - file_wrapper.c 的 >=4.19 分支并入 #else（4.19 代码路径不变），并补 fput
    #   修复 wrapped file 引用泄漏；linux/aio.h 本内核存在。
    # - Kbuild：uid_policy.o 新增；dynamic_manager.o 只在 CONFIG_KSU_MULTI_MANAGER_
    #   SUPPORT 下编译（本仓库未开）；移除 -Wno-implicit-function-declaration /
    #   -Wno-int-conversion 告警抑制（上游已清理隐式声明）。
    # - Kconfig：删除 KSU_TOOLKIT_SUPPORT（本仓库未启用）；KSU_SUSFS_HIDE_KSU_SUSFS_
    #   SYMBOLS 默认 y → n，为保持旧构建行为（/proc/kallsyms 隐藏 ksu/susfs 符号，
    #   本仓库 susfs 为运行时过滤实现，见 kernel/kallsyms.c），在下方 scripts/config
    #   显式 -e；KSU_SUSFS_PRIORITY_UID_FILTER 默认 y 不变，仍由 -e KSU_SUSFS 自动带出。
    # - patch_sucompat.py 锚点已对新版 sucompat.c 实测通过（签名与 static_branch
    #   锚点未动，仅 include 顺序调整、去日志与 PT_REGS_SET_SYSCALL_PARM1 宏化）。
    # Update BAKASU_COMMIT when bumping BakaSU.
    # 上游 setup.sh 会在 drivers/ 下建立 kernelsu 软链接，并追加 CONFIG_KSU 的 Makefile/Kconfig 条目。
    BAKASU_COMMIT=591cb52819a0c2fb5f4e3d1cf239eba5a201a842
    curl -LSs "https://raw.githubusercontent.com/Baka-SU/BakaSU/main/kernel/setup.sh" | bash -s "$BAKASU_COMMIT"

    # BakaSU 上游 sucompat 的 SUSFS 版 ksu_handle_faccessat 仍缺少 uid 校验，
    # 会把任何进程对 /system/bin/su 的 access()/faccessat() 改写成 /system/bin/sh，
    # 导致检测软件误报 su 存在（详见 patch_sucompat.py）。补丁幂等，锚点失配即失败。
    echo "Hardening sucompat faccessat path..."
    python3 patch_sucompat.py KernelSU/kernel/feature/sucompat.c
else
    echo "KSU is disabled"
fi


echo "Cleaning..."

rm -rf out/
rm -rf anykernel/

echo "Clone AnyKernel3 for packing kernel (repo: https://github.com/liyafe1997/AnyKernel3)"
git clone https://github.com/liyafe1997/AnyKernel3 -b kona --single-branch --depth=1 anykernel

# Add date to local version
local_version_str="-perf"
local_version_date_str="-FuXue-$(date +%Y%m%d)"

DTS_SOURCE=arch/arm64/boot/dts/vendor/qcom

# Restore the working tree even when a build fails midway. Both steps are
# idempotent on a successful build.
cleanup() {
    sed -i "s/${local_version_date_str}/${local_version_str}/g" \
        "arch/arm64/configs/${TARGET_DEVICE}_defconfig" 2>/dev/null || true
    if [ -d .dts.bak ]; then
        rm -rf "${DTS_SOURCE}"
        mv .dts.bak "${DTS_SOURCE}"
    fi
}
trap cleanup EXIT

sed -i "s/${local_version_str}/${local_version_date_str}/g" arch/arm64/configs/${TARGET_DEVICE}_defconfig

# ------------- Building for AOSP -------------
# AOSP builds keep the stock display DTS untouched; the MIUI-specific panel
# and refresh-rate edits are applied only in the MIUI block below.

if [ "$VARIANT" != "miui" ]; then

echo "Building for AOSP......"
rm -rf out/

make $MAKE_ARGS ${TARGET_DEVICE}_defconfig

# Disable DEBUG_INFO to avoid gcc-objdump DWARF5 warning spam
scripts/config --file out/.config -d DEBUG_INFO

if [ $KSU_ENABLE -eq 1 ]; then
    # KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS 上游默认已改为 n，显式开启以保持
    # /proc/kallsyms 隐藏 ksu/susfs 符号的旧行为（见上方 BAKASU_COMMIT 注释）。
    scripts/config --file out/.config \
    -e KSU \
    -e KSU_SUSFS \
    -e KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS \
    -e KSU_MANUAL_HOOK
else
    scripts/config --file out/.config -d KSU
fi

# elish_defconfig enables CONFIG_REKERNEL, whose binder_alloc code uses
# WARN_AHEAD_SPACE from millet.h. That header only exists under
# CONFIG_XIAOMI_MIUI -> CONFIG_MILLET, which the AOSP variant deliberately
# leaves off (no MIUI userspace on third-party ROMs), so turn Re:Kernel off.
scripts/config --file out/.config -d REKERNEL

make $MAKE_ARGS -j$(nproc)

if [ -f "out/arch/arm64/boot/Image" ]; then
    echo "The file [out/arch/arm64/boot/Image] exists. AOSP Build successfully."
else
    echo "The file [out/arch/arm64/boot/Image] does not exist. Seems AOSP build failed."
    exit 1
fi

echo "Generating [out/arch/arm64/boot/dtb]......"
find out/arch/arm64/boot/dts -name '*.dtb' -exec cat {} + >out/arch/arm64/boot/dtb

rm -rf anykernel/kernels/

mkdir -p anykernel/kernels/

cp out/arch/arm64/boot/Image anykernel/kernels/
cp out/arch/arm64/boot/dtb anykernel/kernels/

cd anykernel

ZIP_FILENAME=Kernel_AOSP_${TARGET_DEVICE}_${KSU_ZIP_STR}${ZIP_TAG}_$(date +'%Y%m%d_%H%M%S')_anykernel3_${GIT_COMMIT_ID}.zip

zip -r0 $ZIP_FILENAME ./* -x .git .gitignore out/ ./*.zip

mv $ZIP_FILENAME ../

cd ..

echo "Build for AOSP finished."

fi

# ------------- End of Building for AOSP -------------


# ------------- Building for MIUI -------------

if [ "$VARIANT" != "aosp" ]; then

echo "Clearning [out/] and build for MIUI....."
rm -rf out/

dts_source="${DTS_SOURCE}"

# Backup dts
rm -rf .dts.bak
cp -a ${dts_source} .dts.bak

# Correct panel dimensions on MIUI builds
sed -i 's/<154>/<1537>/g' ${dts_source}/dsi-panel-j1s*
sed -i 's/<154>/<1537>/g' ${dts_source}/dsi-panel-j2*
sed -i 's/<155>/<1544>/g' ${dts_source}/dsi-panel-j3s-37-02-0a-dsc-video.dtsi
sed -i 's/<155>/<1545>/g' ${dts_source}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi
sed -i 's/<155>/<1546>/g' ${dts_source}/dsi-panel-k11a-38-08-0a-dsc-cmd.dtsi
sed -i 's/<155>/<1546>/g' ${dts_source}/dsi-panel-l11r-38-08-0a-dsc-cmd.dtsi
sed -i 's/<70>/<695>/g' ${dts_source}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi
sed -i 's/<70>/<695>/g' ${dts_source}/dsi-panel-j3s-37-02-0a-dsc-video.dtsi
sed -i 's/<70>/<695>/g' ${dts_source}/dsi-panel-k11a-38-08-0a-dsc-cmd.dtsi
sed -i 's/<70>/<695>/g' ${dts_source}/dsi-panel-l11r-38-08-0a-dsc-cmd.dtsi
sed -i 's/<71>/<710>/g' ${dts_source}/dsi-panel-j1s*
sed -i 's/<71>/<710>/g' ${dts_source}/dsi-panel-j2*

# Enable back mi smartfps while disabling qsync min refresh-rate
sed -i 's/\/\/ mi,mdss-dsi-pan-enable-smart-fps/mi,mdss-dsi-pan-enable-smart-fps/g' ${dts_source}/dsi-panel*
sed -i 's/\/\/ mi,mdss-dsi-smart-fps-max_framerate/mi,mdss-dsi-smart-fps-max_framerate/g' ${dts_source}/dsi-panel*
sed -i 's/\/\/ qcom,mdss-dsi-pan-enable-smart-fps/qcom,mdss-dsi-pan-enable-smart-fps/g' ${dts_source}/dsi-panel*
sed -i 's/qcom,mdss-dsi-qsync-min-refresh-rate/\/\/qcom,mdss-dsi-qsync-min-refresh-rate/g' ${dts_source}/dsi-panel*

# Enable back refresh rates supported on MIUI
sed -i 's/120 90 60/120 90 60 50 30/g' ${dts_source}/dsi-panel-g7a-36-02-0c-dsc-video.dtsi
sed -i 's/120 90 60/120 90 60 50 30/g' ${dts_source}/dsi-panel-g7a-37-02-0a-dsc-video.dtsi
sed -i 's/120 90 60/120 90 60 50 30/g' ${dts_source}/dsi-panel-g7a-37-02-0b-dsc-video.dtsi
sed -i 's/144 120 90 60/144 120 90 60 50 48 30/g' ${dts_source}/dsi-panel-j3s-37-02-0a-dsc-video.dtsi


# Enable back brightness control from dtsi
sed -i 's/\/\/39 00 00 00 00 00 03 51 03 FF/39 00 00 00 00 00 03 51 03 FF/g' ${dts_source}/dsi-panel-j9-38-0a-0a-fhd-video.dtsi
sed -i 's/\/\/39 00 00 00 00 00 03 51 0D FF/39 00 00 00 00 00 03 51 0D FF/g' ${dts_source}/dsi-panel-j2-p2-1-38-0c-0a-dsc-cmd.dtsi
sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${dts_source}/dsi-panel-j1s-42-02-0a-dsc-cmd.dtsi
sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${dts_source}/dsi-panel-j1s-42-02-0a-mp-dsc-cmd.dtsi
sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${dts_source}/dsi-panel-j2-mp-42-02-0b-dsc-cmd.dtsi
sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${dts_source}/dsi-panel-j2-p2-1-42-02-0b-dsc-cmd.dtsi
sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${dts_source}/dsi-panel-j2s-mp-42-02-0a-dsc-cmd.dtsi
sed -i 's/\/\/39 01 00 00 00 00 03 51 00 00/39 01 00 00 00 00 03 51 00 00/g' ${dts_source}/dsi-panel-j2-38-0c-0a-dsc-cmd.dtsi
sed -i 's/\/\/39 01 00 00 00 00 03 51 00 00/39 01 00 00 00 00 03 51 00 00/g' ${dts_source}/dsi-panel-j2-38-0c-0a-dsc-cmd.dtsi
sed -i 's/\/\/39 01 00 00 00 00 03 51 03 FF/39 01 00 00 00 00 03 51 03 FF/g' ${dts_source}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi
sed -i 's/\/\/39 01 00 00 00 00 03 51 03 FF/39 01 00 00 00 00 03 51 03 FF/g' ${dts_source}/dsi-panel-j9-38-0a-0a-fhd-video.dtsi
sed -i 's/\/\/39 01 00 00 00 00 03 51 07 FF/39 01 00 00 00 00 03 51 07 FF/g' ${dts_source}/dsi-panel-j1u-42-02-0b-dsc-cmd.dtsi
sed -i 's/\/\/39 01 00 00 00 00 03 51 07 FF/39 01 00 00 00 00 03 51 07 FF/g' ${dts_source}/dsi-panel-j2-42-02-0b-dsc-cmd.dtsi
sed -i 's/\/\/39 01 00 00 00 00 03 51 07 FF/39 01 00 00 00 00 03 51 07 FF/g' ${dts_source}/dsi-panel-j2-p1-42-02-0b-dsc-cmd.dtsi
sed -i 's/\/\/39 01 00 00 00 00 03 51 0F FF/39 01 00 00 00 00 03 51 0F FF/g' ${dts_source}/dsi-panel-j1u-42-02-0b-dsc-cmd.dtsi
sed -i 's/\/\/39 01 00 00 00 00 03 51 0F FF/39 01 00 00 00 00 03 51 0F FF/g' ${dts_source}/dsi-panel-j2-42-02-0b-dsc-cmd.dtsi
sed -i 's/\/\/39 01 00 00 00 00 03 51 0F FF/39 01 00 00 00 00 03 51 0F FF/g' ${dts_source}/dsi-panel-j2-p1-42-02-0b-dsc-cmd.dtsi
sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${dts_source}/dsi-panel-j1s-42-02-0a-dsc-cmd.dtsi
sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${dts_source}/dsi-panel-j1s-42-02-0a-mp-dsc-cmd.dtsi
sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${dts_source}/dsi-panel-j2-mp-42-02-0b-dsc-cmd.dtsi
sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${dts_source}/dsi-panel-j2-p2-1-42-02-0b-dsc-cmd.dtsi
sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${dts_source}/dsi-panel-j2s-mp-42-02-0a-dsc-cmd.dtsi
sed -i 's/\/\/39 01 00 00 01 00 03 51 03 FF/39 01 00 00 01 00 03 51 03 FF/g' ${dts_source}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi
sed -i 's/\/\/39 01 00 00 11 00 03 51 03 FF/39 01 00 00 11 00 03 51 03 FF/g' ${dts_source}/dsi-panel-j2-p2-1-38-0c-0a-dsc-cmd.dtsi


make $MAKE_ARGS ${TARGET_DEVICE}_defconfig

# Disable DEBUG_INFO to avoid gcc-objdump DWARF5 warning spam
scripts/config --file out/.config -d DEBUG_INFO

if [ $KSU_ENABLE -eq 1 ]; then
    # KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS 上游默认已改为 n，显式开启以保持
    # /proc/kallsyms 隐藏 ksu/susfs 符号的旧行为（见上方 BAKASU_COMMIT 注释）。
    scripts/config --file out/.config \
    -e KSU \
    -e KSU_SUSFS \
    -e KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS \
    -e KSU_MANUAL_HOOK
else
    scripts/config --file out/.config -d KSU
fi


scripts/config --file out/.config \
    --set-str STATIC_USERMODEHELPER_PATH /system/bin/micd \
    -e PERF_CRITICAL_RT_TASK	\
    -e SF_BINDER		\
    -e OVERLAY_FS		\
    -d DEBUG_FS \
    -e MIGT \
    -e MIGT_ENERGY_MODEL \
    -e MIHW \
    -e PACKAGE_RUNTIME_INFO \
    -e BINDER_OPT \
    -e KPERFEVENTS \
    -e MILLET \
    -e PERF_HUMANTASK \
    -e LTO_CLANG \
    -e THINLTO \
    -d LOCALVERSION_AUTO \
    -e SF_BINDER \
    -e XIAOMI_MIUI \
    -d MI_MEMORY_SYSFS \
    -e TASK_DELAY_ACCT \
    -e MIUI_ZRAM_MEMORY_TRACKING \
    -d CONFIG_MODULE_SIG_SHA512 \
    -d CONFIG_MODULE_SIG_HASH \
    -e MI_FRAGMENTION \
    -e PERF_HELPER \
    -e BOOTUP_RECLAIM \
    -e MI_RECLAIM \
    -e RTMM \

make $MAKE_ARGS -j$(nproc)



if [ -f "out/arch/arm64/boot/Image" ]; then
    echo "The file [out/arch/arm64/boot/Image] exists. MIUI Build successfully."
else
    echo "The file [out/arch/arm64/boot/Image] does not exist. Seems MIUI build failed."
    exit 1
fi

echo "Generating [out/arch/arm64/boot/dtb]......"
find out/arch/arm64/boot/dts -name '*.dtb' -exec cat {} + >out/arch/arm64/boot/dtb


# Restore modified dts
rm -rf ${dts_source}
mv .dts.bak ${dts_source}

rm -rf anykernel/kernels/
mkdir -p anykernel/kernels/

cp out/arch/arm64/boot/Image anykernel/kernels/
cp out/arch/arm64/boot/dtb anykernel/kernels/

echo "Build for MIUI finished."

# ------------- End of Building for MIUI -------------
#  If you don't need MIUI you can comment out the above block [Building for MIUI]


cd anykernel 

ZIP_FILENAME=Kernel_MIUI_${TARGET_DEVICE}_${KSU_ZIP_STR}${ZIP_TAG}_$(date +'%Y%m%d_%H%M%S')_anykernel3_${GIT_COMMIT_ID}.zip

zip -r0 $ZIP_FILENAME ./* -x .git .gitignore out/ ./*.zip

mv $ZIP_FILENAME ../

cd ..

fi

echo "Done. The flashable zip(s):"
ls -1 ./*.zip 2>/dev/null || true
