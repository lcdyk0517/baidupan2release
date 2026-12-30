#!/bin/bash
# Build cache for the standalone emulators of build-darsos-image.yml.
#
# Runs at the root of a dArsOS checkout (or with DARSOS_ROOT set to it). The
# archives live in the same draft release as the libretro cores:
#
#   sa-<emulator>__<id>.tar.zst        the built emulator, restored as is when
#                                      nothing it is built from has changed
#   ccache__sa-<emulator>.tar.part-NN  the compiled objects, used whenever the
#                                      emulator is built again: after a commit
#                                      bump or a patch change only what changed
#                                      is compiled
#
# The program archive holds, relative to the repository root, the files that
# scripts/install_emulationstation.sh and scripts/install_emulators.sh take
# from package/. Its id covers the build script, the patches, the other inputs
# named in the table, the pinned sources and everything the emulators are
# built against.
#
#   ids         print "<emulator> <hash>" for every emulator
#   restore     unpack the cached emulators into package/
#   build       build the emulators whose outputs are missing and cache them;
#               exits 1 at the end if any of them failed
#   status      print the emulators whose outputs are still missing
#
# Environment: GH_TOKEN, CACHE_REPO, CACHE_RELEASE_ID (GitHub API), JOBS
# (default 4), REBUILD (space separated emulators to build again),
# BUILD_BUDGET (minutes the builds of one invocation may take, default 320).
set -euo pipefail

ROOT="${DARSOS_ROOT:-$PWD}"
JOBS="${JOBS:-4}"
BUILD_BUDGET="${BUILD_BUDGET:-320}"
REPO="${ASSET_REPO:-${CACHE_REPO:-}}"
RELEASE_ID="${ASSET_RELEASE_ID:-${CACHE_RELEASE_ID:-}}"
# Bump when the archive layout changes; part of every hash.
FORMAT=1
# shellcheck source=cache_release.sh
. "$(dirname "${BASH_SOURCE[0]}")/cache_release.sh"
export JOBS

# name | build script | outputs | directories to drop once the emulator is
# cached (all relative to the repository root) | clone_deps.sh entry that pins
# its sources | other files of the repository the build uses.
# The first output is the program itself; the others are data that may be
# absent upstream. The two RetroArch builds share one source checkout, dropped
# after the 32-bit build. Dolphin's and DSperate's data lives in their source
# trees, which are therefore kept.
EMULATORS=(
    "emulationstation|package/emulationstation/build.sh|package/emulationstation/emulationstation|package/emulationstation/src package/emulationstation/build||"
    "online-netplay-tools|package/online-netplay-tools/build.sh|package/online-netplay-tools/out|||"
    "ppsspp|package/ppsspp/build.sh|package/ppsspp/PPSSPPSDL|package/ppsspp/ppsspp package/ppsspp/build|ppsspp|"
    "ppsspp-2021|package/ppsspp-2021/build.sh|package/ppsspp-2021/PPSSPPSDL|package/ppsspp-2021/src||package/toolchain/x11-headers"
    "flycast|package/flycast/build.sh|package/flycast/flycast|package/flycast/src package/flycast/build|flycast|package/flycast/clang-toolchain.cmake package/flycast/flycast-v2.7.profdata.xz"
    "yabasanshiro-pirry|package/yabasanshiro-pirry/build.sh|package/yabasanshiro-pirry/yabasanshiro-pirry|package/yabasanshiro-pirry/src package/yabasanshiro-pirry/build|yabasanshiro-pirry|"
    "retroarch|package/retroarch/build.sh|package/retroarch/retroarch||retroarch|"
    "retroarch32|package/retroarch/build32.sh|package/retroarch/retroarch32|package/retroarch/RetroArch package/retroarch/src package/retroarch/src32 package/retroarch/build|retroarch|"
    "dolphin|package/dolphin/build.sh|package/dolphin/dolphin-emu-nogui package/dolphin/src/Data/Sys|package/dolphin/build|dolphin|"
    "dsperate|package/dsperate/build.sh|package/dsperate/dsperate package/dsperate/src/configs/default.ini|package/dsperate/build|dsperate|"
    "mupen64plus|package/mupen64plus/build.sh|package/mupen64plus/out|package/mupen64plus/src package/mupen64plus/build|mupen64plus|"
    "scummvm|package/scummvm/build.sh|package/scummvm/out|package/scummvm/src package/scummvm/build|scummvm-sa|"
    "openbor|package/openbor/build.sh|package/openbor/OpenBOR|package/openbor/src package/openbor/build|openbor|"
)

declare -A bundles=()
if [ -f "$ROOT/scripts/utils.sh" ]; then
    # shellcheck disable=SC1091
    source "$ROOT/scripts/utils.sh"
    # Older device profiles export this switch. GENie and ScummVM
    # interpret even USE_SDL3=0 as an explicit build option.
    export -n USE_SDL3
    selected=()
    for entry in "${EMULATORS[@]}"; do
        case "${entry%%|*}" in
            online-netplay-tools) [[ -f $ROOT/package/online-netplay-tools/build.sh ]] || continue ;;
            retroarch32) [ "$SOFTWARE_32BIT" = 1 ] || continue ;;
            dolphin) [[ $USE_DRM == 1 && ${A133_KMS_ONLY:-0} == 0 ]] || continue ;;
            ppsspp) [[ $USE_SDL3 == 1 || ${A133_KMS_ONLY:-0} == 1 ]] || continue ;;
            emulationstation)
                entry="${entry/package\/emulationstation\/emulationstation|/${ES_BIN#"$ROOT"/}|}"
                entry="${entry/package\/emulationstation\/build|/${ES_BUILD_DIR#"$ROOT"/}|}"
                ;;
        esac
        selected+=("$entry")
    done
    EMULATORS=("${selected[@]}")

    # Older source_sha builds predate the self-contained emulator bundles.
    # Read the target's own list so the cache and installer select the same SoC.
    if [[ -f $ROOT/scripts/standalone_packages.sh ]]; then
        source "$ROOT/scripts/standalone_packages.sh"
        for name in "${STANDALONE_BUNDLES[@]}"; do
            dir="package/$name"
            fetch=$name
            drop="$dir/src"
            extra="$dir/build-packages.txt $dir/runtime-packages.txt"
            if ! declare -F package_patch_files >/dev/null; then extra="$dir/patches $extra"; fi
            case "$name" in
                fake08) fetch=fake08-sa ;;
                krkr2)
                    # Engine and library revisions are pinned in its build.sh.
                    fetch=sdl3
                    drop=
                    if [[ $SOC == a133 ]]; then drop=package/sdl3/SDL; fi
                    ;;
                armsx2)
                    drop+=" $dir/plutovg $dir/plutosvg"
                    extra+=" $dir/PCSX2.ini.template"
                    if ! declare -F package_patch_files >/dev/null; then extra+=" package/display/patches/darsos-panel.patch"; fi
                    ;;
            esac
            bundles[$dir/out]=$name
            EMULATORS+=("$name|$dir/build.sh|$dir/out|$drop|$fetch|$extra")
        done
    fi
fi

require_checkout() {
    [ -f "$ROOT/package/emulationstation/build.sh" ] || die "not a dArsOS checkout: $ROOT (run this at the dArsOS root)"
    [ -f "$ROOT/scripts/clone_deps.sh" ] || die "$ROOT/scripts/clone_deps.sh is missing"
}

require_cache() {
    require_api CACHE_REPO
    : "${CACHE_RELEASE_ID:?CACHE_RELEASE_ID is required (see libretro_cores.sh cache-ensure)}"
    # Both are read by the functions of cache_release.sh.
    # shellcheck disable=SC2034
    REPO="$CACHE_REPO" RELEASE_ID="$CACHE_RELEASE_ID"
}

emulator_name() { # <table line>
    echo "${1%%|*}"
}

input_files() { # <paths relative to the repository root>: their contents, in a fixed order
    local p
    for p in $1; do
        if [ -d "$ROOT/$p" ]; then
            (cd "$ROOT" && find "$p" -xtype f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum)
        elif [ -e "$ROOT/$p" ]; then
            (cd "$ROOT" && sha256sum "$p")
        else
            echo "missing input: $p"
        fi
    done
}

fetch_pins() { # <clone_deps entry>: the lines of clone_deps.sh that pin its sources
    local script="$ROOT/scripts/clone_deps.sh" block line
    [ -n "$1" ] || return 0
    block="$(awk -v n="$1" '
        /^    if / && index($0, " want " n " \"$@\"; then") { on = 1; next }
        on && $0 == "    fi" { print; exit }
        on' "$script")"
    if [ -z "$block" ]; then
        # Not found: hash the whole script short of the libretro core table,
        # which changes often and no standalone emulator uses. That rebuilds
        # more than needed, but never less.
        echo "WARN: no \"if want $1\" block in clone_deps.sh; hashing the whole script for it" >&2
        sed '/^core_info() {/,/^}/d' "$script"
        return 0
    fi
    (
        # The block names the pin variables of clone_deps.sh: give them their
        # values, so that the hash follows a pin and not the variable's name.
        set +u
        # shellcheck disable=SC2034  # DIR is read by the lines evaluated below
        DIR=
        eval "$(sed -n -E '/^[A-Z_0-9]+(REF|URL|REPO)=/p' "$script")"
        while IFS= read -r line; do
            eval "printf '%s\n' \"${line//\"/\\\"}\""
        done <<<"$block"
    )
}

common_inputs() { # what every standalone emulator is built against
    cat "$ROOT/scripts/package_paths.sh" "$ROOT/scripts/utils.sh" "$ROOT"/package/toolchain/a527-toolchain.cmake \
        "$ROOT"/package/toolchain/build_sysroot.sh "$ROOT"/package/toolchain/build_sysroot32.sh \
        "$ROOT"/package/sdl2/build.sh "$ROOT"/package/sdl2/build32.sh \
        "$ROOT"/package/sdl3/build.sh "$ROOT"/package/sdl3_ttf/build.sh
    # The compiler wrappers and the prebuilt runtime libraries linked in.
    find "$ROOT/package/toolchain/bin" "$ROOT/package/emulators/lib" \
        "$ROOT/package/emulationstation/lib" -type f -print0 2>/dev/null |
        LC_ALL=C sort -z | xargs -0 -r cat
    if [ -n "${DEVICE_DIR:-}" ]; then
        local profile sdl2="devices/$SOC/common/patches/sdl2"
        if [[ ! -d "$ROOT/devices/$SOC/common" ]]; then sdl2="devices/$SOC/sdl2"; fi
        profile=$(realpath --relative-to="$ROOT" "${EMULATOR_PROFILE:-$DEVICE_DIR/device.sh}")
        if declare -F package_patch_files >/dev/null; then
            input_files "devices/$SOC/cpu.sh devices/$SOC/soc.sh $profile"
            patch_inputs package/sdl2
            if [[ $USE_SDL3 == 1 ]]; then patch_inputs package/sdl3; fi
            if [[ $USE_PANEL_HEADER == 1 ]]; then input_files package/display/patch/darsos-panel.patch; fi
        else
            # Older source_sha checkouts keep the panel series in devices/.
            input_files "devices/$SOC/cpu.sh devices/$SOC/soc.sh $profile ${profile%/*}/patches $sdl2"
            # SDL uses the shared rotation reader only on boards with panel patches.
            if [[ -n ${PANEL_PATCHES:-} && -f $ROOT/package/display/patches/darsos-panel.patch ]]; then
                input_files "package/display/patches/darsos-panel.patch"
            elif [[ -f $ROOT/package/display/darsos_panel.h ]]; then
                input_files "package/display/darsos_panel.h"
            fi
        fi
        if [[ ${A133_KMS_ONLY:-0} == 1 ]]; then
            # The checked-out SoC profile selects the SDL2 KMS patch.
            local kms_patch
            kms_patch=$(realpath --relative-to="$ROOT" "$SDL2_PATCH")
            input_files "devices/a133/common/kms.sh devices/a133/common/kms/build-sdl2.sh $kms_patch"
        fi
    fi
    echo "$FORMAT"
}

patch_inputs() { # <package directory> [ABI], scoped by the source checkout
    (cd "$ROOT" && package_patch_files "$@" | xargs -0 -r sha256sum)
}

script_inputs() { # legacy source_sha with package-local patches/
    local dir f
    dir="$ROOT/$(dirname "$1")"
    cat "$ROOT/$1"
    # Scripts that glob a patch directory get all of it; the others only the
    # patches they name.
    if grep -q 'patches/\*' "$ROOT/$1"; then
        cat "$dir"/patches/* 2>/dev/null || true
    else
        for f in "$dir"/patches/*; do
            [ -e "$f" ] || continue
            if [[ $1 == package/retroarch/build32.sh && ${A133_KMS_ONLY:-0} == 0 && $f == */a133-armhf-*.patch ]]; then
                continue
            fi
            if grep -qF "${f##*/}" "$ROOT/$1"; then cat "$f"; fi
        done
    fi
}

emulator_id() { # <table line>
    local script outputs _ fetch extra
    IFS='|' read -r script outputs _ fetch extra <<<"${1#*|}"
    {
        if declare -F package_patch_files >/dev/null; then
            cat "$ROOT/$script"
            local abi=aarch64
            if [[ $script == */build32.sh ]]; then abi=armhf; fi
            patch_inputs "${script%/*}" "$abi"
            if [[ $USE_PANEL_HEADER == 0 ]]; then
                case "$script" in
                    package/flycast/build.sh|package/ppsspp/build.sh)
                        input_files package/display/patch/darsos-panel.patch ;;
                esac
            fi
        elif [[ -n ${bundles[$outputs]:-} ]]; then
            cat "$ROOT/$script"
        else
            script_inputs "$script"
        fi
        if [[ -n ${bundles[$outputs]:-} ]]; then
            case ${bundles[$outputs]} in
                phoneme|armsx2|malisx2) declare -f install_build_tools ;;
            esac
        fi
        if [[ ${A133_KMS_ONLY:-0} == 1 && $script == package/ppsspp-2021/build.sh && -f $ROOT/devices/a133/common/kms/ppsspp-2021-sdl2.patch ]]; then
            input_files "devices/a133/common/kms/ppsspp-2021-sdl2.patch"
        fi
        if [[ ${A133_KMS_ONLY:-0} == 1 && $script == package/retroarch/build32.sh ]]; then
            if [[ -f $ROOT/package/darsos_a133_gbm/sdl2-kmsdrm-lifecycle.patch ]]; then
                input_files "package/darsos_a133_gbm/sdl2-kmsdrm-lifecycle.patch"
            fi
            # Older source_sha builds used loose files. New additions are hashed by script_inputs.
            if [[ -f $ROOT/package/a133-gpu32/android/frame_upload.h ]]; then
                input_files "package/a133-gpu32/android/frame_upload.h"
            fi
        fi
        if [[ $script == package/yabasanshiro-pirry/build.sh && -f $ROOT/package/yabasanshiro-pirry/ui_tr.c ]]; then
            input_files "package/yabasanshiro-pirry/ui_tr.c"
        fi
        if [[ -z ${PANEL_PATCHES:-} && -f $ROOT/package/display/patches/darsos-panel.patch ]]; then
            case "$script" in
                package/flycast/build.sh|package/ppsspp/build.sh)
                    input_files "package/display/patches/darsos-panel.patch" ;;
            esac
        fi
        fetch_pins "$fetch"
        input_files "$extra"
        common_inputs
    } | sha256sum | awk '{print substr($1,1,12)}'
}

outputs_present() { # <outputs>: the program (first path) exists
    local program="${1%% *}"
    [[ -n $program && -e $ROOT/$program ]] || return 1
    if [[ -n ${bundles[$program]:-} ]]; then
        standalone_ready "${bundles[$program]}" "$ROOT/$program"
        return
    fi
    case "$program" in
        package/retroarch/retroarch) elf_matches aarch64 "$ROOT/$program" ;;
        package/retroarch/retroarch32) elf_matches armhf "$ROOT/$program" ;;
    esac
}

remove_outputs() { # <outputs>
    local p
    for p in $1; do
        rm -rf "${ROOT:?}/$p"
    done
}

restore_emulators() {
    local line name script outputs _ id archive asset_id restored=0 old_id old_name known e component
    local assets
    assets="$(list_assets)"
    for line in "${EMULATORS[@]}"; do
        name="$(emulator_name "$line")"
        IFS='|' read -r script outputs _ <<<"${line#*|}"
        id="$(emulator_id "$line")"
        archive="sa-${name}__${id}.tar.zst"
        asset_id="$(asset_id_of "$assets" "$archive")"
        # Archives kept for an older recipe of this emulator are never used again.
        while IFS=$'\t' read -r old_id old_name; do
            case "$old_name" in
                "sa-$name"__*.tar.zst) [ "$old_name" = "$archive" ] || drop_asset "$old_id" "$old_name" ;;
            esac
        done <<<"$assets"
        is_rebuilding "$name" && continue
        [ -n "$asset_id" ] || continue
        remove_outputs "$outputs"
        # A download or archive problem only costs a rebuild of this emulator.
        if ! download_asset "$asset_id" "/tmp/$archive"; then
            echo "WARN: could not download $archive; rebuilding $name" >&2
        elif ! unpack_asset "/tmp/$archive" "$ROOT"; then
            echo "WARN: $archive is not a usable archive; rebuilding $name" >&2
            drop_asset "$asset_id" "$archive"
        elif ! outputs_present "$outputs"; then
            echo "WARN: $archive does not hold a complete $name; rebuilding it" >&2
            remove_outputs "$outputs"
        else
            restored=$((restored + 1))
            echo "cache hit: $name ($archive)"
        fi
        rm -f "/tmp/$archive"
    done
    # Every emulator is known at this point, so any other emulator archive is
    # obsolete, including the compiled objects of a removed one (the libretro
    # cores prune their own).
    while IFS=$'\t' read -r old_id old_name; do
        case "$old_name" in
            "sa-"*__*.tar.zst) component="${old_name#sa-}" ;;
            ccache__sa-*) component="${old_name#ccache__sa-}" ;;
            *) continue ;;
        esac
        component="${component%%__*}"
        component="${component%%.tar.part-*}"
        known=0
        for e in "${EMULATORS[@]}"; do
            [ "$component" = "$(emulator_name "$e")" ] && known=1
        done
        [ "$known" = 1 ] || drop_asset "$old_id" "$old_name"
    done <<<"$assets"
    echo "Restored $restored cached standalone emulators"
}

cache_emulator() { # <name> <hash> <outputs>; errexit ignored
    local archive="/tmp/sa-$1__$2.tar.zst" out=() p
    for p in $3; do
        [ -e "$ROOT/$p" ] && out+=("$p")
    done
    # zstd refuses to overwrite, and a half-written archive must never be used.
    rm -f "$archive"
    tar -cf - -C "$ROOT" "${out[@]}" | zstd -q -T0 -3 -o "$archive" || {
        rm -f "$archive"
        return 1
    }
    upload_file "$archive" || {
        rm -f "$archive"
        return 1
    }
    rm -f "$archive"
    echo "cached: $(basename "$archive")"
}

have_ccache() { # ccache is part of the CI image; without it emulators are still built
    if [ -z "${ccache_checked:-}" ]; then
        ccache_available=1
        command -v ccache >/dev/null 2>&1 || {
            echo "WARN: ccache is not installed; emulators are built without the object cache" >&2
            ccache_available=
        }
        ccache_checked=1
    fi
    [ -n "$ccache_available" ]
}

# Called only for a cache miss or an explicit rebuild. Keep host-only tools
# in this job and the Python/Rust environment in the disposable work tree.
install_build_tools() {
    [[ ${GITHUB_ACTIONS:-} == true ]] || return 0
    local -a packages
    case "$1" in
        package/phoneme/build.sh)
            # The unversioned multilib meta-package conflicts with the
            # gcc-arm-linux-gnueabihf package used by the kernel recipe.
            packages=(gawk "g++-$(gcc -dumpversion)-multilib")
            ;;
        package/armsx2/build.sh|package/malisx2/build.sh)
            packages=(clang-19 llvm-19 lld-19)
            if [[ $1 == package/malisx2/build.sh ]]; then
                packages+=(libclang-19-dev python3-venv)
            fi
            ;;
        *) return 0 ;;
    esac
    sudo apt-get install -y --no-install-recommends "${packages[@]}"
    if [[ $1 == package/malisx2/build.sh ]]; then
        local host="$DEVICE_OUT/package/malisx2/host"
        /usr/bin/python3 -m venv "$host"
        "$host/bin/python" -m pip install 'meson==1.12.0' Mako PyYAML
        export LIBCLANG_PATH=/usr/lib/llvm-19/lib
        cargo install --locked --version 0.72.1 --root "$host" bindgen-cli
        export PATH="$host/bin:$PATH"
    fi
}

build_emulators() {
    local line name script outputs drop fetch extra start built=0 present=0 id rc cache_dir budget_gone=0
    local failed=() cached=()
    local asset_snapshot
    local deadline=$((SECONDS + BUILD_BUDGET * 60))
    for line in "${EMULATORS[@]}"; do
        name="$(emulator_name "$line")"
        IFS='|' read -r script outputs drop fetch extra <<<"${line#*|}"
        echo "::group::standalone emulator: $name"
        if is_rebuilding "$name"; then
            echo "REBUILD: building $name again"
            remove_outputs "$outputs"
        elif outputs_present "$outputs"; then
            echo "already built: $name"
            present=$((present + 1))
            echo "::endgroup::"
            continue
        fi
        # Out of build time: nothing more is built, and no object cache is
        # fetched or stored for what cannot be built.
        [ $((deadline - SECONDS)) -gt 0 ] || budget_gone=1
        if [ "$budget_gone" = 1 ]; then
            echo "::error::$name was not built: the build budget of $BUILD_BUDGET minutes is used up"
            failed+=("$name")
            echo "::endgroup::"
            continue
        fi
        # cache_release.sh reads the dynamically scoped snapshot.
        if (( built == 0 )); then
            # shellcheck disable=SC2034
            asset_snapshot=$(fetch_assets) || return 1
        fi
        built=$((built + 1))
        start=$SECONDS
        # The objects of an earlier build of this emulator, whatever its
        # commit or patches were, are what makes this an incremental build.
        cache_dir="$CCACHE_ROOT/sa-$name"
        if have_ccache; then
            objcache_restore "ccache__sa-$name.tar" "$cache_dir" || {
                rm -rf "$cache_dir" "$cache_dir.tmp"
                echo "no stored objects for $name yet: compiling it from scratch"
            }
            use_ccache "$cache_dir"
        fi
        # Keep going after a failure: every emulator that does build gets
        # cached, and the run reports all broken ones at once.
        id="$(emulator_id "$line")"
        rc=0
        # timeout runs the build in a process group of its own, so make and
        # the compilers stop with it; 124 is its "timed out".
        timeout -k 120 "$((deadline - SECONDS))" bash "$0" _build-one "$script" || rc=$?
        if have_ccache; then
            ccache_report "$name"
            # The objects compiled so far are worth storing even when the
            # build failed or ran out of time; trim to CCACHE_MAXSIZE first.
            ccache -M "$CCACHE_MAXSIZE" >/dev/null 2>&1 || true
            objcache_save "ccache__sa-$name.tar" "$cache_dir" ||
                echo "WARN: the compiled objects of $name could not be stored" >&2
            rm -rf "$cache_dir" "$cache_dir.tmp"
        fi
        if [ "$rc" = 124 ]; then
            budget_gone=1
            echo "::error::standalone emulator $name ran out of build time"
            failed+=("$name")
        elif [ "$rc" != 0 ]; then
            echo "::error::standalone emulator failed to build: $name"
            failed+=("$name")
        elif ! outputs_present "$outputs"; then
            echo "::error::standalone emulator $name produced no ${outputs%% *}"
            failed+=("$name")
        elif cache_read_only; then
            echo "built for this image only: $name"
        elif ! cache_emulator "$name" "$id" "$outputs"; then
            echo "::error::standalone emulator $name was built but could not be cached"
            failed+=("$name")
        else
            cached+=("$name")
        fi
        echo "finished $name in $((SECONDS - start))s"
        # Sources and intermediates take GBs; the outputs stay for installation.
        local p
        rm -rf -- "${DEVICE_OUT:?}/${script%/*}"
        for p in $drop; do
            rm -rf "${ROOT:?}/$p"
        done
        echo "::endgroup::"
    done
    echo "Built $built standalone emulators ($present already present)"
    if [ ${#cached[@]} -gt 0 ]; then
        summary "- standalone emulators built and cached (${#cached[@]}): ${cached[*]}"
    fi
    if [ ${#failed[@]} -gt 0 ]; then
        echo "::error::standalone emulators not built: ${failed[*]}"
        summary "- standalone emulators **not built** (${#failed[@]}): ${failed[*]}"
        return 1
    fi
}

status_emulators() {
    local line name script outputs
    for line in "${EMULATORS[@]}"; do
        name="$(emulator_name "$line")"
        IFS='|' read -r script outputs _ <<<"${line#*|}"
        outputs_present "$outputs" && continue
        echo "$name"
    done
}

ids() {
    local line
    for line in "${EMULATORS[@]}"; do
        echo "$(emulator_name "$line") $(emulator_id "$line")"
    done
}

command="${1:-}"
[ -n "$command" ] || die "usage: $0 {ids|restore|build|status}"
shift

case "$command" in
    ids)
        require_checkout
        ids
        ;;
    restore)
        require_checkout
        require_cache
        restore_emulators
        ;;
    build)
        require_checkout
        require_cache
        build_emulators
        ;;
    status)
        require_checkout
        status_emulators
        ;;
    # Internal: one build script in a process of its own, with the object
    # cache already configured by build_emulators in the environment.
    _build-one)
        require_checkout
        cd "$ROOT"
        install_build_tools "${1:?build script required}"
        bash "$1"
        ;;
    *)
        die "unknown command: $command"
        ;;
esac
