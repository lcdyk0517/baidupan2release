#!/usr/bin/env bash
# Keep target binaries on the SoC's draft release. Never archive the chroot,
# the checkout, Git credentials, package indexes, SSH keys or host state.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/cache_release.sh"
source scripts/utils.sh
REPO=${CACHE_REPO:?}
RELEASE_ID=${CACHE_RELEASE_ID:?}
profile=${EMULATOR_PROFILE:-$DEVICE_DIR/device.sh}
suffix=${SDL2_BUILD_NAME:+-$SDL2_BUILD_NAME}
sdk="$DARSOS_SYSROOT"
headers="package/sdl2/SDL$suffix/include"
key=$(
    {
        sha256sum "$here/build_environment.sh" "$here/../actions/darsos-setup/action.yml" | cut -d' ' -f1
        git ls-files -s -- scripts/{utils,device,package_paths,bootstrap_rootfs,clone_deps}.sh \
          package/{toolchain,sdl2,sdl3,sdl3_ttf,display,emulators/lib,emulationstation/lib} \
          "devices/$SOC/soc.sh" "devices/$SOC/common" "devices/$SOC/gpu-blobs" "devices/$SOC/sdl2" \
          "${profile#$PROJECT_DIR/}" "$(realpath --relative-to=. "${profile%/*}")/patches"
        if [[ -f $DEVICE_DIR/packages.txt ]]; then cat "$DEVICE_DIR/packages.txt"; fi
        echo "$SOC $DEBIAN_CODE_NAME $SOFTWARE_32BIT $USE_SDL3 ${ImageOS:-linux} $(date -u +%Y-%m)"
    } | sha256sum | cut -c1-24
)
prefix="sdk-$SOC-$key-"
mkdir -p "$DEVICE_OUT"
tmp=$(mktemp -d "$DEVICE_OUT/.sdk.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
valid() {
    local d=$1
    [[ -s $d/sdk/usr/include/SDL2/SDL.h && -s $d/sdk/usr/lib/aarch64-linux-gnu/libSDL2.so &&
       -s $d/$headers/SDL.h ]] || return 1
    if [[ $SOFTWARE_32BIT == 1 ]]; then
        [[ -d $d/sysroot32/usr/lib/arm-linux-gnueabihf && -d $d/package/sdl2/out/armhf ]] || return 1
    fi
    if [[ $USE_SDL3 == 1 ]]; then
        [[ -s $d/package/emulators/lib/libSDL3.so.0 && -d $d/package/sdl3/stage ]] || return 1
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
        cp -a "$tmp/package/." package/
        echo "hit=true" >> "$GITHUB_OUTPUT"
        echo "Restored $name"
        break
    done <<<"$assets"
    ;;
save)
    paths=("$headers")
    if [[ $SOFTWARE_32BIT == 1 ]]; then paths+=(package/sdl2/out/armhf); fi
    if [[ $USE_SDL3 == 1 ]]; then paths+=(package/sdl3/stage package/emulators/lib/libSDL3*.so*); fi
    # Archive portable names so any board on this SoC can restore the SDK.
    # -C only affects subsequent inputs. Preserve symlink targets verbatim.
    paths+=(-C "$DEVICE_OUT" sysroot)
    if [[ $SOFTWARE_32BIT == 1 ]]; then paths+=(sysroot32); fi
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
