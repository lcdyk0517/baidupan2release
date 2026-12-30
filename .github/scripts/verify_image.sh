#!/usr/bin/env bash
# Verify the release profile before setup and the installed files before
# write_image.sh. Use the same profile in the prepare and image jobs.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/cache_release.sh"
source scripts/utils.sh

# Reject stale boot arguments or first-boot mount IDs before building packages.
if declare -F check_boot_partuuids >/dev/null; then
    check_boot_partuuids
fi

[[ $CHROOT_DIR == "$DEVICE_OUT/full/rootfs" ]] || die "expected a full image for $DEVICE"
case "$SOC/$SOFTWARE_32BIT" in
    a133/1)
        [[ $DARSOS_CPU == cortex-a53 && $DARSOS_ARCH == armv8-a ]] ||
            die "expected the A133 CPU profile for $DEVICE"
        [[ ${A133_GPU32_VENDOR:-} == "$SOC_COMMON_DIR/gpu-blobs/powervr-ge8300/armhf" &&
           -r $A133_GPU32_VENDOR/egl/libGLESv2_POWERVR_ROGUE.so ]] ||
            die "expected the A133 armhf libraries from this dArsOS checkout"
        ;;
    a527/1)
        [[ $DARSOS_CPU == cortex-a55 && ${DARSOS_ARCH:-armv8.2-a} == armv8.2-a ]] ||
            die "expected the A527 CPU profile for $DEVICE"
        ;;
    *) die "unexpected image ABI selection for $DEVICE" ;;
esac
if [[ $DEVICE == a133-d40max ]]; then
    [[ ${KERNEL_DTB##*/} == sun50iw10p1-d40max.dtb ]] ||
        die "unexpected Diium D40MAX device tree"
    [[ $A133_KMS_ONLY == 1 && $KERNEL_LCD_INIT == 0 &&
       ${UBOOT_SD_BOOT:-0} == 1 && ${KMS_SPLASH_FALLBACK:-0} == 1 &&
       $BOOT_PANEL_SIZE == 720x720 &&
       ${A133_KMS_WIDTH}x${A133_KMS_HEIGHT} == 720x720 ]] ||
        die "expected U-Boot to initialize the Diium D40MAX 720x720 panel"
fi
case ${1:-} in
    profile) exit 0 ;;
    rootfs) ;;
    *) die "expected profile or rootfs" ;;
esac

check_elf() {
    [[ -r $CHROOT_DIR/$2 ]] || die "missing or unreadable file /$2"
    elf_matches "$1" "$CHROOT_DIR/$2" || die "expected $1 ELF in /$2"
}

check_ra() {
    local arch=$1 name=$2
    check_elf "$arch" "opt/retroarch/bin/$name"
    for core in arq_gba gpsp; do
        check_elf "$arch" "home/ars/.config/$name/cores/${core}_libretro.so"
    done
    for path in "opt/retroarch/bin/$name" "usr/local/bin/$name.sh" "opt/cmd/$name.sh"; do
        [[ -x $CHROOT_DIR/$path ]] || die "missing executable /$path"
    done
}

check_es_pipeline() {
    grep -Fxq 'Environment=DARSOS_ES_PIPELINE=1' "$CHROOT_DIR/etc/systemd/system/emulationstation.service.d/$1" ||
        die "missing $DEVICE ES service override"
    grep -aFq 'DARSOS_ES_PIPELINE' "$CHROOT_DIR/usr/bin/emulationstation/emulationstation" ||
        die "installed ES lacks $DEVICE rendering support"
}

check_d40max() {
    local splash=darsos-d40max-splash units="$CHROOT_DIR/etc/systemd/system"
    local unit="$splash.service"
    local es="$CHROOT_DIR/usr/bin/emulationstation" file
    [[ $(fdtget -t s "$KERNEL_DTB_PATH" / model) == "Diium D40MAX" ]] ||
        die "unexpected Diium D40MAX DTB model"
    # The shared A133 ES binary still uses the original DT compatible string.
    fdtget -t s "$KERNEL_DTB_PATH" / compatible | tr ' ' '\n' | grep -Fxq 'allwinner,ceres-b7' ||
        die "Diium D40MAX kernel DTB does not identify the board"
    grep -aFq 'allwinner,ceres-b7' "$es/emulationstation" ||
        die "shared A133 EmulationStation lacks Diium D40MAX support"

    for file in /run/darsos-es-storage-ready DARSOS_ES_DRM_CARD DARSOS_ES_RENDER_NODE; do
        grep -aFq "$file" "$es/emulationstation" ||
            die "D40MAX needs updated ES startup support ($file)"
    done
    for file in "$DEVICE_DIR"/early-boot/*.service; do
        cmp "$file" "$units/${file##*/}" || die "D40MAX startup service mismatch: $file"
    done
    cmp "$DEVICE_DIR/early-boot/pvrsrvkm-start.service.d/15-early.conf" \
        "$units/pvrsrvkm-start.service.d/15-early.conf" || die "missing early PowerVR setup"
    [[ ! -e $units/emulationstation.service.d/20-codec.conf &&
       ! -e $units/darsos-es-prefetch.service.d/10-a133.conf ]] ||
        die "D40MAX has conflicting startup overrides"

    check_elf aarch64 "usr/local/libexec/$splash"
    check_elf aarch64 usr/local/libexec/darsos-firstboot-display
    [[ -x $CHROOT_DIR/usr/local/libexec/$splash &&
       -s $units/$unit && -L $units/multi-user.target.wants/$unit ]] ||
        die "Diium D40MAX boot splash service is not installed and enabled"
    grep -Fxq "ExecStart=/usr/local/libexec/$splash" "$units/$unit" ||
        die "Diium D40MAX splash service does not start the installed binary"
    grep -Fxq 'ConditionPathExists=!/proc/device-tree/soc@2900000/disp@6000000/boot_fb0' "$units/$unit" ||
        die "D40MAX must keep the bootloader logo when a boot framebuffer exists"
    for file in battery_{0..5}.bmp battery_fail.bmp battery_lowest.bmp; do
        [[ -s $BOOT_LOGO_DIR/$file ]] || die "missing D40MAX charge image $file"
    done
    for file in logo.bmp logo_kernel.bmp; do
        cmp "$BOOT_LOGO_DIR/$file" "$CHROOT_DIR/usr/share/darsos/$file" ||
            die "incorrect Diium D40MAX boot fallback $file"
    done
    cmp "$ES_SPLASH" "$es/resources/splash_darkos.png" || die "incorrect Diium D40MAX launch image"
    cmp "$BOOT_LOGO_DIR/shutdown.png" "$es/resources/shutdown.png" || die "incorrect Diium D40MAX shutdown image"
    for file in boot_xr829.bin fw_xr829.bin sdd_xr829.bin; do
        cmp "$SOC_COMMON_DIR/trimui/xr829/$file" "$CHROOT_DIR/usr/lib/firmware/$file" ||
            die "incorrect Diium D40MAX Wi-Fi firmware $file"
    done
}

check_bundles() {
    local name program
    local -a commands=(cart j2me krkr2)
    source scripts/standalone_packages.sh
    for name in "${STANDALONE_BUNDLES[@]}"; do
        standalone_ready "$name" "$CHROOT_DIR/opt/$name" || die "incomplete /opt/$name"
        case $name in
            fake08) check_elf aarch64 opt/fake08/fake08 ;;
            gametank) check_elf aarch64 opt/gametank/GameTankEmulator ;;
            phoneme)
                for program in runMidlet cldc_vm; do
                    check_elf armhf "opt/phoneme/bin/$program"
                done
                for program in launcher sdl m3g micro3d; do
                    check_elf aarch64 "opt/phoneme/bin/phoneme-$program"
                done
                ;;
            krkr2)
                check_elf aarch64 opt/krkr2/krkr2
                if [[ $SOC == a133 ]]; then
                    check_elf aarch64 opt/krkr2/lib/libSDL3.so.0
                fi
                ;;
            armsx2)
                check_elf aarch64 opt/armsx2/bin/armsx2-sdl
                commands+=(ps2)
                ;;
            malisx2)
                check_elf aarch64 opt/malisx2/libvulkan_malisx2.so
                grep -Fq '/opt/malisx2/libvulkan_malisx2.so' "$CHROOT_DIR/opt/malisx2/malisx2.json" ||
                    die "incorrect MaliSX2 ICD path"
                ;;
        esac
    done
    for name in "${commands[@]}"; do
        [[ -x $CHROOT_DIR/usr/local/bin/$name.sh ]] || die "missing executable /usr/local/bin/$name.sh"
    done
    if [[ $SOC == a133 ]]; then
        [[ ! -e $CHROOT_DIR/opt/armsx2 && ! -e $CHROOT_DIR/opt/malisx2 &&
           ! -e $CHROOT_DIR/usr/local/bin/ps2.sh ]] || die "unexpected PS2 components on A133"
    fi
}

if [[ -f scripts/standalone_packages.sh ]]; then check_bundles; fi
check_elf aarch64 usr/bin/emulationstation/emulationstation
if [[ $DEVICE == a133-d40max ]]; then
    check_d40max
    check_es_pipeline 95-d40max.conf
elif [[ -f $DEVICE_DIR/rootfs/etc/systemd/system/emulationstation.service.d/95-brick.conf ]]; then
    check_es_pipeline 95-brick.conf
fi
check_elf aarch64 opt/ppsspp/PPSSPPSDL
check_elf aarch64 opt/yabasanshiro-pirry/yabasanshiro-pirry
check_elf aarch64 opt/ppsspp-2021/PPSSPPSDL
check_ra aarch64 retroarch
check_ra armhf retroarch32
armhf=usr/lib/arm-linux-gnueabihf
check_elf armhf "$armhf/libSDL2-2.0.so.0"
if [[ $SOC == a133 ]]; then
    check_elf aarch64 usr/local/lib/darsos-a133-native/darsos_a133_gbm.so
    check_elf aarch64 usr/lib/aarch64-linux-gnu/libVkLayer_a133_kms.so
    bash scripts/check_a133_armhf.sh "$CHROOT_DIR" 1
    echo "Verified A133 ARM64 and armhf image with GE8300 GLES2."
else
    check_elf aarch64 usr/lib/aarch64-linux-gnu/libmali.so.0
    check_elf armhf "$armhf/libmali.so.0"
    for link in libEGL.so.1 libGLESv2.so.2; do
        [[ $CHROOT_DIR/$armhf/$link -ef $CHROOT_DIR/$armhf/libmali.so.0 ]] ||
            die "armhf $link does not resolve to Mali"
    done
    echo "Verified A527 ARM64 and armhf image with Mali."
fi
