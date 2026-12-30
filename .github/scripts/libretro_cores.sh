#!/bin/bash
# libretro core grouping and build cache for build-darsos-image.yml.
#
# Core commands run at the root of a dArsOS checkout (or with DARSOS_ROOT set
# to it). Two caches live in one persistent draft release (see
# cache_release.sh):
#
#   <core>__<id>.tar.zst        the built core, restored as is when nothing it
#                               is built from has changed. The identity comes
#                               from dArsOS scripts/core_cache_id.sh: the pinned
#                               commit, every file of the recipe and the
#                               compiler wrappers.
#   ccache__<core>.tar.part-NN  the compiled objects, used whenever the core is
#                               built again: after a commit bump or a change to
#                               a patch only what changed is compiled.
#
#   groups                       print the number of core groups
#   plan GROUP                   print the cores of GROUP in build order
#   cache-ensure                 print the id of the cache draft release, creating it if needed
#   restore --group N | --all    unpack cached cores; --all also drops the archives
#                                of cores that no longer exist
#   build   --group N | --all    build the cores whose outputs are missing and cache
#                                them; exits 1 at the end if any of them failed
#   status                       print the cores whose outputs are still missing
#   upload FILE                  put FILE into a release, replacing a same-named asset
#
# Environment: GH_TOKEN, CACHE_REPO, CACHE_RELEASE_ID and CACHE_TAG (GitHub
# API), JOBS (default 4), REBUILD (space separated cores to build again),
# BUILD_BUDGET (minutes the builds of one invocation may take, default 320: a
# job ends at 360, and a core that runs out of time still has the objects it
# compiled so far stored). "upload" targets ASSET_REPO / ASSET_RELEASE_ID
# instead of the cache release when they are set.
set -euo pipefail

ROOT="${DARSOS_ROOT:-$PWD}"
JOBS="${JOBS:-4}"
BUILD_BUDGET="${BUILD_BUDGET:-320}"
REPO="${ASSET_REPO:-${CACHE_REPO:-}}"
RELEASE_ID="${ASSET_RELEASE_ID:-${CACHE_RELEASE_ID:-}}"
# shellcheck source=cache_release.sh
. "$(dirname "${BASH_SOURCE[0]}")/cache_release.sh"
export JOBS

# Number of core groups. It must equal the dedicated slots plus the heavy lines
# below; the workflow derives its build matrix from "groups". The split exists
# because GitHub-hosted runners cap a job at 6 hours (4 vCPUs) while a cold
# build of every core takes far longer.
if [ -f "$ROOT/scripts/utils.sh" ]; then
    # shellcheck disable=SC1091
    source "$ROOT/scripts/utils.sh"
    # Older device profiles export this switch. GENie and ScummVM
    # interpret even USE_SDL3=0 as an explicit build option.
    export -n USE_SDL3
fi
SOFTWARE_32BIT="${SOFTWARE_32BIT:-1}"
# One build of several hours per slot: nothing else fits beside it.
# Names are package/libretro directories of the dArsOS checkout.
DEDICATED=(
    "mess" # MAME with every driver
    "mame" # MAME arcade drivers only
)
# HBMAME needs two runners on cold builds. The suffix scopes only the CI
# task and its cache archive. Both architectures use the same recipe.
if [[ -f $ROOT/package/libretro/hbmame/build32.sh ]]; then
    DEDICATED+=(hbmame.aarch64)
    if [[ $SOFTWARE_32BIT == 1 ]]; then DEDICATED+=(hbmame.armhf); fi
else
    DEDICATED+=(hbmame)
    if [[ $SOFTWARE_32BIT == 1 ]]; then
        DEDICATED+=(hbmame32)
    fi
fi
# One line per remaining slot: builds that take tens of minutes each. "plan"
# deals all cores not named here or above round-robin over these slots.
HEAVY=(
    "mametiger scummvm"
    "ppsspp swanstation azahar easyrpg duckstation"
    "flycast fly_flycast flycast_xtreme"
    "fbneo hbneo km_fbneo_xtreme_amped"
    "vice yabause yabasanshiro km_ludicrousn64_2k22_xtreme_amped mupen64plus_next parallel_n64"
    "mednafen_psx_hw mesen mgba dosbox_pure melonds bsnes tic80 numero"
    "mednafen_supergrafx hatari np2kai nekop2 px68k x1 atari800 stella puae puae2021"
    "ecwolf arq_psx arq_psx_archives arq_n64 arq_sat arq_gba onscripter onsyuri same_cdi stella2014"
)

GROUP_SLOTS=$((${#DEDICATED[@]} + ${#HEAVY[@]}))

require_checkout() {
    [ -d "$ROOT/package/libretro" ] || die "not a dArsOS checkout: $ROOT (run this at the dArsOS root)"
    [ -f "$ROOT/scripts/core_cache_id.sh" ] || die "$ROOT/scripts/core_cache_id.sh is missing; the dArsOS ref must contain it"
}

require_cache() {
    require_api CACHE_REPO
    : "${CACHE_RELEASE_ID:?CACHE_RELEASE_ID is required (see cache-ensure)}"
    # Both are read by the functions of cache_release.sh.
    # shellcheck disable=SC2034
    REPO="$CACHE_REPO" RELEASE_ID="$CACHE_RELEASE_ID"
}

check_plan() {
    local listed=() line words name
    for line in "${DEDICATED[@]}" "${HEAVY[@]}"; do
        read -r -a words <<<"$line"
        listed+=("${words[@]}")
    done
    [ "$(printf '%s\n' "${listed[@]}" | LC_ALL=C sort -u | wc -l)" -eq "${#listed[@]}" ] ||
        die "a core is listed twice in the group plan"
}

# A listed core can disappear from dArsOS; that must not fail the build, it
# only leaves its slot lighter.
scheduled_core() { # <core>: prints it when it is listed and has a recipe
    is_scheduled "$1" || return 0
    if [ -f "$ROOT/package/libretro/${1%.*}/build.sh" ]; then
        if [ -n "$(core_arches "$1")" ]; then echo "$1"; fi
    else
        echo "WARN: $1 is in the group plan but has no recipe in this checkout; ignored" >&2
    fi
}

all_cores() {
    local d recipe task split
    for d in "$ROOT"/package/libretro/*/; do
        [ -f "$d/build.sh" ] || continue
        recipe=$(basename "$d")
        split=0
        for task in "${DEDICATED[@]}"; do
            if [[ $task == "$recipe".* ]]; then
                echo "$task"
                split=1
            fi
        done
        (( ! split )) || continue
        if [ -n "$(core_arches "$recipe")" ]; then echo "$recipe"; fi
    done | LC_ALL=C sort
}

# Arch list a recipe builds when called without arguments (libretro/common.sh).
core_arches() {
    local arches
    if [[ $1 == *.* ]]; then echo "${1##*.}"; return; fi
    # grep exits 1 when the recipe has no ARCHES line; that is the default case.
    arches="$(grep -m1 '^ARCHES=' "$ROOT/package/libretro/$1/build.sh" | cut -d= -f2- | tr -d "\"'" || true)"
    arches="${arches:-aarch64 armhf}"
    if [ "$SOFTWARE_32BIT" = 0 ]; then
        if [[ " $arches " == *" aarch64 "* ]]; then echo aarch64; fi
    else
        echo "$arches"
    fi
}

# Use the same outputs as the image installer, including every VICE variant.
# Older dArsOS revisions only provide the architecture list.
declare -A CORE_OUTPUTS=()
if [[ -f $ROOT/scripts/es_systems_variants.py ]] &&
   grep -q -- '--core-manifest' "$ROOT/scripts/es_systems_variants.py"; then
    manifest=$(python3 "$ROOT/scripts/es_systems_variants.py" --core-manifest)
    while read -r recipe base arch; do
        [[ -n $recipe ]] || continue
        CORE_OUTPUTS[$recipe]+=" $arch/${base}_libretro.so"
    done <<<"$manifest"
fi

core_complete() {
    local arch file selected=${2:-} recipe=${1%.*} found=0
    if [[ $1 == *.* ]]; then selected=${1##*.}; fi
    if (( ${#CORE_OUTPUTS[@]} )); then
        [[ -n ${CORE_OUTPUTS[$recipe]:-} ]] || return 1
        for file in ${CORE_OUTPUTS[$recipe]}; do
            [[ -z $selected || ${file%%/*} == "$selected" ]] || continue
            found=1
            elf_matches "${file%%/*}" "$ROOT/package/libretro/$recipe/out/$file" || return 1
        done
        [[ $found == 1 ]] || return 1
        return 0
    fi
    for arch in $(core_arches "$1"); do
        [[ -z $selected || $arch == "$selected" ]] || continue
        for file in "$ROOT/package/libretro/$recipe/out/$arch/"*_libretro.so; do
            [[ -f $file ]] && elf_matches "$arch" "$file" || return 1
        done
    done
    return 0
}

is_scheduled() { # <core>: named in DEDICATED or HEAVY
    local line name
    for line in "${DEDICATED[@]}" "${HEAVY[@]}"; do
        for name in $line; do
            [ "$name" = "$1" ] && return 0
        done
    done
    return 1
}

plan() { # <group>
    local g="$1" shared i=0 core
    [ "$g" -ge 0 ] && [ "$g" -lt "$GROUP_SLOTS" ] || die "group must be between 0 and $((GROUP_SLOTS - 1))"
    shared=$((GROUP_SLOTS - ${#DEDICATED[@]}))
    if [ "$g" -lt ${#DEDICATED[@]} ]; then
        scheduled_core "${DEDICATED[$g]}"
        return 0
    fi
    for core in ${HEAVY[$((g - ${#DEDICATED[@]}))]}; do
        scheduled_core "$core"
    done
    for core in $(all_cores); do
        if ! is_scheduled "$core"; then
            if [ $(( ${#DEDICATED[@]} + i % shared )) -eq "$g" ]; then
                echo "$core"
            fi
            i=$((i + 1))
        fi
    done
    return 0
}

core_output() {
    if [[ $1 == *.* ]]; then echo "out/${1##*.}"; else echo out; fi
}

restore_cores() { # [--prune] <core>...
    local prune=0 assets core id name asset_id restored=0 old_id old_name
    if [ "${1:-}" = "--prune" ]; then
        prune=1
        shift
    fi
    assets="$(list_assets)"
    for core in "$@"; do
        [ -f "$ROOT/package/libretro/${core%.*}/build.sh" ] || die "unknown libretro core: $core"
        id="$(bash "$ROOT/scripts/core_cache_id.sh" "${core%.*}")"
        name="${core}__${id}.tar.zst"
        asset_id="$(asset_id_of "$assets" "$name")"
        # Archives kept for an older recipe of this core are never used again.
        while IFS=$'\t' read -r old_id old_name; do
            case "$old_name" in
                "$core"__*.tar.zst) [ "$old_name" = "$name" ] || drop_asset "$old_id" "$old_name" ;;
            esac
        done <<<"$assets"
        is_rebuilding "${core%.*}" && continue
        [ -n "$asset_id" ] || continue
        rm -rf "$ROOT/package/libretro/${core%.*}/$(core_output "$core")"
        # A download or archive problem only costs a rebuild of this core.
        if ! download_asset "$asset_id" "/tmp/$name"; then
            echo "WARN: could not download $name; rebuilding $core" >&2
        elif ! unpack_asset "/tmp/$name" "$ROOT/package/libretro/${core%.*}"; then
            echo "WARN: $name is not a usable archive; rebuilding $core" >&2
            drop_asset "$asset_id" "$name"
        elif core_complete "$core"; then
            restored=$((restored + 1))
            echo "cache hit: $core ($name)"
        else
            echo "WARN: $name does not hold a complete $core; rebuilding it" >&2
            rm -rf "$ROOT/package/libretro/${core%.*}/$(core_output "$core")"
        fi
        rm -f "/tmp/$name"
    done
    if [ "$prune" = 1 ]; then
        # Every core is known at this point, so any other archive is obsolete
        # ("sa-" archives, with or without compiled objects, belong to the
        # standalone emulators). The same goes for the compiled objects of a
        # core that no longer exists.
        while IFS=$'\t' read -r old_id old_name; do
            if [[ "$old_name" == ccache__sa-* ]]; then
                continue
            elif [[ "$old_name" == ccache__* ]]; then
                core="${old_name#ccache__}"
                core="${core%%.tar.part-*}"
            elif [[ "$old_name" == *.tar.zst && "$old_name" != sa-* ]]; then
                core="${old_name%%__*}"
            else
                continue
            fi
            [ -f "$ROOT/package/libretro/${core%.*}/build.sh" ] || drop_asset "$old_id" "$old_name"
        done <<<"$assets"
    fi
    echo "Restored $restored cached libretro cores"
    if [[ $prune == 0 && $restored == "$#" && -n ${GITHUB_OUTPUT:-} ]]; then
        echo "complete=true" >> "$GITHUB_OUTPUT"
    fi
}

have_ccache() { # ccache is part of the CI image; without it cores are still built
    if [ -z "${ccache_checked:-}" ]; then
        ccache_available=1
        command -v ccache >/dev/null 2>&1 || {
            echo "WARN: ccache is not installed; cores are built without the object cache" >&2
            ccache_available=
        }
        ccache_checked=1
    fi
    [ -n "$ccache_available" ]
}

build_one() { # <core>: the core's recipe (libretro/common.sh)
    local d="$ROOT/package/libretro/${1%.*}"
    if [[ $1 == *.* ]]; then
        "$d/build.sh" "${1##*.}"
    elif [ "$1" = stella ] || [ "$SOFTWARE_32BIT" = 0 ]; then
        # The armhf cross g++ is not guaranteed to support C++23; the image
        # uses the aarch64 build (same as the reference build).
        "$d/build.sh" aarch64
    else
        "$d/build.sh"
    fi
}

build_core() { # <core>: build_one, stopped once the build budget is spent
    local left=$((deadline - SECONDS)) rc=0
    if [ "$left" -le 0 ]; then
        echo "::error::the build budget of $BUILD_BUDGET minutes is used up; $1 was not built"
        return 124
    fi
    # timeout runs the recipe in a process group of its own and stops make and
    # the compilers together; 124 is its "timed out".
    timeout -k 120 "$left" bash "$0" _build-one "$1" || rc=$?
    [ "$rc" != 124 ] || echo "::error::$1 stopped after $((left / 60)) minutes of build time"
    return "$rc"
}

cache_core() { # <core>; called with errexit ignored, so every failure is explicit
    local core="$1" id name archive
    id="$(bash "$ROOT/scripts/core_cache_id.sh" "${core%.*}")" || return 1
    name="${core}__${id}.tar.zst"
    archive="/tmp/$name"
    # zstd refuses to overwrite, and a half-written archive must never be used.
    rm -f "$archive"
    tar -cf - -C "$ROOT/package/libretro/${core%.*}" "$(core_output "$core")" | zstd -q -T0 -3 -o "$archive" || return 1
    upload_file "$archive" || {
        rm -f "$archive"
        return 1
    }
    rm -f "$archive"
    echo "cached: $name"
}

build_cores() { # <core>...
    local core started built=0 present=0 rc cache_dir budget_gone=0
    local failed=() cached=() skipped=()
    local asset_snapshot
    local deadline=$((SECONDS + BUILD_BUDGET * 60))
    for core in "$@"; do
        [ -f "$ROOT/package/libretro/${core%.*}/build.sh" ] || die "unknown libretro core: $core"
        echo "::group::libretro core: $core"
        if is_rebuilding "${core%.*}"; then
            echo "REBUILD: building $core again"
            rm -rf "$ROOT/package/libretro/${core%.*}/$(core_output "$core")"
        elif core_complete "$core"; then
            echo "already built: $core"
            present=$((present + 1))
            echo "::endgroup::"
            continue
        fi
        # Out of build time: nothing more is built, and no object cache is
        # fetched or stored for what cannot be built.
        [ $((deadline - SECONDS)) -gt 0 ] || budget_gone=1
        if [ "$budget_gone" = 1 ]; then
            echo "::error::$core was not built: the build budget of $BUILD_BUDGET minutes is used up"
            failed+=("$core")
            echo "::endgroup::"
            continue
        fi
        if (( built == 0 )); then
            # cache_release.sh reads this dynamically scoped snapshot.
            # shellcheck disable=SC2034
            asset_snapshot=$(fetch_assets) || return 1
        fi
        built=$((built + 1))
        started=$SECONDS
        # The objects of an earlier build of this core, whatever its commit
        # or patches were, are what makes this an incremental build.
        cache_dir="$CCACHE_ROOT/$core"
        if have_ccache; then
            objcache_restore "ccache__$core.tar" "$cache_dir" || {
                rm -rf "$cache_dir" "$cache_dir.tmp"
                echo "no stored objects for $core yet: compiling it from scratch"
            }
            use_ccache "$cache_dir"
        fi
        # Keep going after a failure: every core that does build gets cached,
        # and the run reports all broken cores instead of only the first one.
        rc=0
        build_core "$core" || rc=$?
        if have_ccache; then
            ccache_report "$core"
            # The objects compiled so far are worth storing even when the
            # build failed or ran out of time; trim to CCACHE_MAXSIZE first.
            ccache -M "$CCACHE_MAXSIZE" >/dev/null 2>&1 || true
            objcache_save "ccache__$core.tar" "$cache_dir" ||
                echo "WARN: the compiled objects of $core could not be stored" >&2
            rm -rf "$cache_dir" "$cache_dir.tmp"
        fi
        [ "$rc" != 124 ] || budget_gone=1
        if [ "$rc" != 0 ]; then
            # Parallel builds can bury the first error far above the log tail.
            local log
            for log in "$DEVICE_OUT/package/libretro/${core%.*}/build/"*.log; do
                [ -f "$log" ] || continue
                grep -inEm 12 -C 2 'error:|CMake Error|undefined reference|invalid option|Killed signal|No rule to make' "$log" >&2 || true
            done
            echo "::error::libretro core failed to build: $core"
            failed+=("$core")
        elif [[ $core == duckstation && ! -e $ROOT/package/libretro/duckstation/out/aarch64/duckstation_libretro.so ]]; then
            # Its recipe deliberately skips an unavailable upstream download.
            echo "::warning::libretro core $core produced no output; skipped by its recipe"
            skipped+=("$core")
        elif ! core_complete "$core"; then
            echo "::error::$core missing or wrong ELF architecture, expected $(core_arches "$core")"
            failed+=("$core")
        elif cache_read_only; then
            echo "built for this image only: $core"
        elif ! cache_core "$core"; then
            echo "::error::libretro core $core was built but could not be cached"
            failed+=("$core")
        else
            cached+=("$core")
        fi
        echo "finished $core in $((SECONDS - started))s"
        # Sources and intermediates take GBs; only out/ is used from here on.
        rm -rf "$DEVICE_OUT/package/libretro/${core%.*}" "$ROOT/package/libretro/${core%.*}/src"
        echo "::endgroup::"
    done
    echo "Built $built libretro cores ($present already present)"
    if [ ${#cached[@]} -gt 0 ]; then
        summary "- libretro cores built and cached (${#cached[@]}): ${cached[*]}"
    fi
    if [ ${#skipped[@]} -gt 0 ]; then
        summary "- libretro cores skipped by their recipe (${#skipped[@]}): ${skipped[*]}"
    fi
    if [ ${#failed[@]} -gt 0 ]; then
        echo "::error::libretro cores not built: ${failed[*]}"
        summary "- libretro cores **not built** (${#failed[@]}): ${failed[*]}"
        return 1
    fi
}

status_cores() {
    local core arch missing
    for core in $(all_cores); do
        missing=""
        for arch in $(core_arches "$core"); do
            core_complete "$core" "$arch" || missing="$missing $arch"
        done
        [ -z "$missing" ] || echo "$core:$missing"
    done
}

selection() { # [--group N | --all] → the core names
    case "${1:-}" in
        --group) plan "$2" ;;
        --all) all_cores ;;
        *) die "expected --group N or --all" ;;
    esac
}

command="${1:-}"
[ -n "$command" ] || die "usage: $0 {groups|plan|cache-ensure|restore|build|status|upload} ..."
shift

case "$command" in
    groups)
        echo "$GROUP_SLOTS"
        ;;
    plan)
        require_checkout
        check_plan
        plan "$1"
        ;;
    cache-ensure)
        cache_ensure
        ;;
    upload)
        [ -n "${1:-}" ] && [ -f "$1" ] || die "upload needs an existing file"
        require_api ASSET_REPO
        require_api ASSET_RELEASE_ID
        # Both are read by the functions of cache_release.sh.
        # shellcheck disable=SC2034
        REPO="$ASSET_REPO" RELEASE_ID="$ASSET_RELEASE_ID"
        upload_file "$1" || die "could not upload $1"
        ;;
    # Internal: one recipe in a process of its own, with the object cache
    # already configured by build_cores in the environment.
    _build-one)
        require_checkout
        build_one "${1:?core name required}"
        ;;
    restore | build)
        require_checkout
        require_cache
        check_plan
        names="$(selection "$@")"
        read -r -a cores <<<"${names//$'\n'/ }"
        if [ "$command" = build ]; then
            build_cores "${cores[@]}"
        elif [ "${1:-}" = "--all" ]; then
            restore_cores --prune "${cores[@]}"
        else
            restore_cores "${cores[@]}"
        fi
        ;;
    status)
        require_checkout
        status_cores
        ;;
    *)
        die "unknown command: $command"
        ;;
esac
