#!/usr/bin/env bash
# Keep target binaries on the SoC's draft release. Never archive the chroot,
# the checkout, Git credentials, package indexes, SSH keys or host state.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/cache_release.sh"
source scripts/utils.sh
# cache_release.sh uses both when fetching the SDK.
# shellcheck disable=SC2034
REPO=${CACHE_REPO:?} RELEASE_ID=${CACHE_RELEASE_ID:?}
profile=${EMULATOR_PROFILE:-$DEVICE_DIR/device.sh}
suffix=${SDL2_BUILD_NAME:+-$SDL2_BUILD_NAME}
sdk="$DARSOS_SYSROOT"
headers="package/sdl2/SDL$suffix/include"
key=$(
    {
        sha256sum "$here/build_environment.sh" "$here/../actions/darsos-setup/action.yml" | cut -d' ' -f1
        git ls-files -s -- scripts/{utils,device,package_paths,bootstrap_debian,bootstrap_rootfs,clone_deps}.sh \
          package/{toolchain,sdl2,sdl3,sdl3_ttf,display,emulators/lib,emulationstation/lib} \
          "devices/$SOC/cpu.sh" "devices/$SOC/soc.sh" "devices/$SOC/common" "devices/$SOC/gpu-blobs" "devices/$SOC/sdl2" \
          "${profile#$PROJECT_DIR/}" "$(realpath --relative-to=. "${profile%/*}")/patches" \
          ':!package/sdl2/patch' ':!package/sdl3/patch' ':!package/display/patch'
        if declare -F package_patch_files >/dev/null; then
            package_patch_files package/sdl2 | xargs -0 -r sha256sum
            if [[ $USE_SDL3 == 1 ]]; then package_patch_files package/sdl3 | xargs -0 -r sha256sum; fi
            if [[ $USE_PANEL_HEADER == 1 ]]; then sha256sum package/display/patch/darsos-panel.patch; fi
        fi
        if [[ $SOC == a133 ]]; then git ls-files -s -- package/darsos_a133_gbm/sdl2-kmsdrm-lifecycle.patch package/firstboot/sdl2-progress.c; fi
        if [[ -f scripts/standalone_packages.sh ]]; then
            source scripts/standalone_packages.sh
            standalone_deps runtime
            echo '--- development packages ---'
            standalone_deps build
        fi
        if [[ -f $DEVICE_DIR/packages.txt ]]; then cat "$DEVICE_DIR/packages.txt"; fi
        echo "$SOC $DEBIAN_CODE_NAME ${SDL2_BUILD_NAME:-} $FIRSTBOOT $SOFTWARE_32BIT $USE_SDL3 ${ImageOS:-linux} $(date -u +%Y-%m)"
    } | sha256sum | cut -c1-24
)
prefix="sdk-$SOC-$key-"
mkdir -p "$DEVICE_OUT"
tmp=$(mktemp -d "$DEVICE_OUT/.sdk.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
# Runtime preparation is part of the image build. Keep both the installed
# directory and loose Android libraries out of the reusable armhf sysroot.
clean_armhf_sdk() {
    local path lib="$1/usr/lib/arm-linux-gnueabihf"
    for path in "$lib"/{darsos-a133,darsos_a133_gbm.so,libIMGegl.so,libsrv_um.so,libusc.so,libglslcompiler.so} \
                "$lib"/*_POWERVR_ROGUE.so "$lib"/egl/*_POWERVR_ROGUE.so; do
        [[ ! -e $path && ! -L $path ]] || return 1
    done
}

valid() {
    local d=$1
    [[ -s $d/sdk/usr/include/SDL2/SDL.h && -s $d/sdk/usr/lib/aarch64-linux-gnu/libSDL2.so &&
       -s $d/$headers/SDL.h ]] || return 1
    if [[ $SOFTWARE_32BIT == 1 ]]; then
        [[ -s $d/package/sdl2/SDL/include/SDL.h &&
           -s $d/sysroot32/usr/lib/arm-linux-gnueabihf/libSDL2.so &&
           -s $d/package/sdl2/out/armhf/libSDL2.so ]] || return 1
        clean_armhf_sdk "$d/sysroot32" || return 1
    fi
    if [[ $USE_SDL3 == 1 ]]; then
        [[ -s $d/package/emulators/lib/libSDL3.so.0 && -d $d/package/sdl3/stage ]] || return 1
    fi
    if [[ -f scripts/bootstrap_debian.sh ]]; then
        [[ -s $d/sdk/usr/lib/aarch64-linux-gnu/libSDL2-2.0.so.0.3200.10 ]] || return 1
        if [[ ${A133_KMS_ONLY:-0} == 1 ]]; then
            [[ -s $d/sdl-deps/usr/include/gbm.h &&
               -s $d/sdl-deps/usr/lib/aarch64-linux-gnu/libdrm.so.2 &&
               -s $d/sdl-deps/usr/lib/aarch64-linux-gnu/libgbm.so.1 ]] || return 1
            if [[ $FIRSTBOOT == 1 ]]; then
                [[ -x $d/package/sdl2/build$suffix/firstboot-display ]] || return 1
            fi
        fi
    fi
    return 0
}
case $1 in
restore)
    assets=$(list_assets)
    while IFS=$'\t' read -r id name; do
        [[ $name == "$prefix"*.tzst ]] || continue
        hash=${name#"$prefix"}
        hash=${hash%.tzst}
        [[ $hash =~ ^[0-9a-f]{64}$ ]] || continue
        download_asset "$id" "$tmp/sdk.tzst"
        echo "$hash  $tmp/sdk.tzst" | sha256sum -c -
        unpack_asset "$tmp/sdk.tzst" "$tmp"
        valid "$tmp" || exit 1
        mv -T "$tmp/sdk" "$sdk"
        if [[ $SOFTWARE_32BIT == 1 ]]; then mv -T "$tmp/sysroot32" "$A527_SYSROOT32"; fi
        if [[ -d $tmp/sdl-deps ]]; then mv -T "$tmp/sdl-deps" "$DEVICE_OUT/sdl-deps"; fi
        if [[ -d $tmp/package/sdl2/build$suffix ]]; then
            mkdir -p "$DEVICE_OUT/package/sdl2"
            mv "$tmp/package/sdl2/build$suffix" "$DEVICE_OUT/package/sdl2/"
        fi
        cp -a "$tmp/package/." package/
        echo "hit=true" >> "$GITHUB_OUTPUT"
        echo "Restored $name"
        exit 0
    done <<<"$assets"
    echo "No matching SDK for $SOC ($key)"
    ;;
install)
    # Replay only the runtime installs. The SDK itself contains headers,
    # linker scripts and auxiliary libraries that do not belong on the card.
    lib=usr/lib/aarch64-linux-gnu
    file=libSDL2-2.0.so.0.3200.10
    sudo install -m644 "$sdk/$lib/$file" "$CHROOT_DIR/$lib/$file"
    sudo ln -sfn "$file" "$CHROOT_DIR/$lib/libSDL2-2.0.so.0"
    if [[ ${A133_KMS_ONLY:-0} == 1 && $FIRSTBOOT == 1 ]]; then
        sudo install -Dm755 "$DEVICE_OUT/package/sdl2/build$suffix/firstboot-display" \
            "$CHROOT_DIR/usr/local/libexec/darsos-firstboot-display"
    fi
    if [[ $SOFTWARE_32BIT == 1 ]]; then
        bash package/sdl2/install32.sh
    fi
    if [[ $USE_SDL3 == 1 ]]; then
        soname=$(readlink package/emulators/lib/libSDL3.so.0)
        [[ $soname == libSDL3.so.0.* && $soname != */* ]]
        sudo install -m644 "package/emulators/lib/$soname" "$CHROOT_DIR/$lib/$soname"
        sudo ln -sfn "$soname" "$CHROOT_DIR/$lib/libSDL3.so.0"
    fi
    ;;
save)
    paths=("$headers")
    if [[ $SOFTWARE_32BIT == 1 ]]; then
        clean_armhf_sdk "$A527_SYSROOT32" ||
            die "refusing to cache an SDK containing the A133 armhf runtime"
        # RetroArch32 uses SDL/include even when AArch64 uses SDL-a133-kms.
        if [[ -n $suffix ]]; then paths+=(package/sdl2/SDL/include); fi
        paths+=(package/sdl2/out/armhf)
    fi
    if [[ $USE_SDL3 == 1 ]]; then paths+=(package/sdl3/stage package/emulators/lib/libSDL3*.so*); fi
    # Archive portable names so any board on this SoC can restore the SDK.
    # -C only affects subsequent inputs. Preserve symlink targets verbatim.
    paths+=(-C "$DEVICE_OUT" sysroot)
    if [[ $SOFTWARE_32BIT == 1 ]]; then paths+=(sysroot32); fi
    if [[ -f scripts/bootstrap_debian.sh && ${A133_KMS_ONLY:-0} == 1 ]]; then
        paths+=(sdl-deps)
        if [[ $FIRSTBOOT == 1 ]]; then paths+=("package/sdl2/build$suffix/firstboot-display"); fi
    fi
    tar -I 'zstd -T2 -3' --transform='flags=rh;s|^sysroot\>|sdk|' \
        -cf "$tmp/sdk.tzst" "${paths[@]}"
    hash=$(sha256sum "$tmp/sdk.tzst" | cut -d' ' -f1)
    name="$prefix$hash.tzst"
    mv "$tmp/sdk.tzst" "$tmp/$name"
    upload_file "$tmp/$name"
    assets=$(list_assets)
    while IFS=$'\t' read -r id old; do
        if [[ $old == "sdk-$SOC-"*.tzst && $old != "$name" ]]; then drop_asset "$id" "$old"; fi
    done <<<"$assets"
    ;;
*) exit 2 ;;
esac
