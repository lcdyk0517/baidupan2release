#!/bin/bash
# Shared by libretro_cores.sh and standalone_emulators.sh: one GitHub draft
# release used as a build cache. Draft releases are not addressable by tag,
# hence the release id. Source this file (the caller's "set -euo pipefail"
# applies); REPO and RELEASE_ID select the release. Functions marked "errexit
# ignored" are called from a condition and check every command themselves.
#
# The release holds two kinds of archive per component:
#
#   <component>__<id>.tar.zst    the built program, restored as is when the
#                                inputs it was built from have not changed
#   ccache__<component>.tar.part-NN
#                                the compiled objects (ccache), used whenever
#                                the component is built again; see "Object
#                                caches" below
#
# Environment: GH_TOKEN; CACHE_REPO and CACHE_TAG for cache_ensure; REBUILD
# (space separated components) forces a rebuild wherever it is consulted.

die() {
    echo "ERROR: $*" >&2
    exit 1
}

cache_read_only() {
    # The output draft is a different release, even in the same repo.
    [[ ${CACHE_READ_ONLY:-0} == 1 && $REPO == "${CACHE_REPO:-}" &&
       $RELEASE_ID == "${CACHE_RELEASE_ID:-}" ]]
}

elf_matches() { # <architecture> <binary>
    # Inspect the ELF header only. The RELR-adjusted Mali library has no
    # section table and some versions of readelf diagnose its dynamic section.
    python3 - "$1" "$2" <<'PYTHON'
import struct
import sys

arch, path = sys.argv[1:]
try:
    with open(path, "rb") as f:
        hdr = f.read(64)
except OSError:
    sys.exit(1)
if len(hdr) < 52 or hdr[:4] != b"\x7fELF" or hdr[5:7] != b"\x01\x01":
    sys.exit(1)
kind, machine = struct.unpack_from("<HH", hdr, 16)
if kind not in (2, 3):  # executable or shared object
    sys.exit(1)
if arch == "armhf" and hdr[4] == 1 and machine == 40:
    flags, = struct.unpack_from("<I", hdr, 36)
    # Require EF_ARM_ABI_FLOAT_HARD and reject the soft-float flag.
    sys.exit(0 if flags & 0x600 == 0x400 else 1)
sys.exit(0 if arch == "aarch64" and len(hdr) == 64 and hdr[4] == 2 and machine == 183 else 1)
PYTHON
}

summary() {
    [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
    echo "$1" >>"$GITHUB_STEP_SUMMARY"
}

require_api() { # <name of the variable holding the repository>
    : "${GH_TOKEN:?GH_TOKEN is required}"
    : "${!1:?set $1}"
}

is_rebuilding() { # <component>: named in REBUILD
    case " ${REBUILD:-} " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

# The jobs in a repository share the installation token's REST budget.
# Only wait for an actual exhausted quota, never for a permissions error.
wait_for_quota() {
    local reset delay
    reset=$(gh api rate_limit --jq '.resources.core | select(.remaining == 0) | .reset') || return 1
    [[ "$reset" =~ ^[0-9]+$ ]] || return 1
    delay=$((reset - $(date +%s) + 5 + RANDOM % 15))
    (( delay > 0 && delay <= 3620 )) || return 1
    echo "REST quota exhausted, waiting ${delay}s for reset" >&2
    sleep "$delay"
}

gh_api() { # gh api with a few retries: the API drops a connection now and then
    local attempt response
    for attempt in 1 2 3 4; do
        # Discard partial pages on failure, otherwise retries duplicate rows.
        if response=$(gh api "$@"); then
            printf '%s\n' "$response"
            return 0
        fi
        if [[ $attempt == 1 ]] && wait_for_quota; then continue; fi
        echo "WARN: gh api $* failed (attempt $attempt)" >&2
        sleep $((attempt * 3))
    done
    return 1
}

fetch_assets() { # "id<TAB>name" per asset of the release
    gh_api --paginate "repos/$REPO/releases/$RELEASE_ID/assets?per_page=100" \
        --jq '.[] | [.id, .name] | @tsv'
}

# Each build group owns distinct component names. Its pre-build listing
# covers all old archives and parts. Refresh on ambiguous uploads or cleanup.
list_assets() {
    if [[ -v asset_snapshot ]]; then
        printf '%s\n' "$asset_snapshot"
    else
        fetch_assets
    fi
}

asset_id_of() { # <asset list> <archive name>
    awk -F'\t' -v want="$2" '$2 == want { print $1; exit }' <<<"$1"
}

drop_asset() { # <asset id> <asset name>
    if cache_read_only; then return 0; fi
    gh_api -X DELETE "repos/$REPO/releases/assets/$1" >/dev/null ||
        echo "WARN: could not remove $2 from release $RELEASE_ID" >&2
}

cache_ensure() { # prints the id of the cache draft release, creating it once
    local releases release_id title
    require_api CACHE_REPO
    : "${CACHE_TAG:?CACHE_TAG is required}"
    REPO="$CACHE_REPO"
    releases="$(gh_api --paginate "repos/$CACHE_REPO/releases?per_page=100" \
        --jq '.[] | [.id, .tag_name, .draft] | @tsv')"
    release_id="$(awk -F'\t' -v tag="$CACHE_TAG" '$2 == tag && $3 == "true" { print $1; exit }' <<<"$releases")"
    if [ -z "$release_id" ]; then
        if awk -F'\t' -v tag="$CACHE_TAG" '$2 == tag { found = 1 } END { exit found ? 0 : 1 }' <<<"$releases"; then
            die "release $CACHE_TAG already exists in $CACHE_REPO and is not a draft"
        fi
        case "$CACHE_TAG" in
            darsos-core-cache-a133-dual) title="dArsOS Cache A133" ;;
            darsos-core-cache-a527) title="dArsOS Cache A527" ;;
            *) title="dArsOS build cache (${CACHE_TAG#darsos-core-cache-})" ;;
        esac
        release_id="$(gh_api -X POST "repos/$CACHE_REPO/releases" \
            -f "tag_name=$CACHE_TAG" \
            -f "name=$title" \
            -f "body=Draft cache of libretro cores and standalone emulators: each built program, and the compiled objects (ccache) that rebuild it incrementally." \
            -F draft=true --jq .id)"
    fi
    echo "$release_id"
}

download_asset() {
    download_once "$@" || { wait_for_quota && download_once "$@"; }
}

download_once() { # <asset id> <file>
    curl -fsSL --retry 5 --retry-delay 5 --connect-timeout 20 \
        -H "Authorization: Bearer $GH_TOKEN" \
        -H "Accept: application/octet-stream" \
        "https://api.github.com/repos/$REPO/releases/assets/$1" \
        -o "$2"
}

unpack_asset() { # <archive> <directory>; false when the archive is not usable
    tar -I 'zstd -d' -xf "$1" -C "$2"
}

post_asset() {
    post_once "$@" || { wait_for_quota && post_once "$@"; }
}

post_once() { # <file> <asset name>; errexit ignored
    local upload_url
    # Draft releases are only addressable by id, so this is the plain REST
    # upload rather than "gh release upload <tag>".
    upload_url="https://uploads.github.com/repos/$REPO/releases/$RELEASE_ID/assets?name=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$2")"
    curl -fsSL --retry 3 --retry-delay 5 --connect-timeout 20 -X POST \
        -H "Authorization: Bearer $GH_TOKEN" \
        -H "Content-Type: application/octet-stream" \
        --data-binary @"$1" "$upload_url" >/dev/null
}

upload_file() { # <file>; errexit ignored. Replaces a same-named asset.
    if cache_read_only; then die "cannot overwrite the shared dual-ABI cache"; fi
    local name assets old_id old_name
    name="$(basename "$1")"
    # Replace an asset left under the same name (e.g. by a retried upload or
    # an earlier run of this release).
    assets="$(list_assets)" || return 1
    while IFS=$'\t' read -r old_id old_name; do
        [ "$old_name" = "$name" ] && drop_asset "$old_id" "$old_name"
    done <<<"$assets"
    if ! post_asset "$1" "$name"; then
        # A retried POST may have landed before the client saw an error.
        assets="$(fetch_assets)" || return 1
        [ -n "$(asset_id_of "$assets" "$name")" ] || return 1
    fi
    echo "uploaded: $name"
}

# ── Object caches ─────────────────────────────────────────────────────────────
# Compiled objects are kept with ccache, the way ROCKNIX does it. Each
# component gets one ccache directory, stored as a tar stream cut into parts of
# 1900 MiB (a release asset may not exceed 2 GiB). The name identifies the
# component only: ccache finds an object by its preprocessed source, compiler
# and flags, so the objects of an older commit or patch are reused as they are
# and only what changed is compiled again.
#
#   objcache_restore NAME DIR   unpack NAME's cache into DIR (false: none)
#   use_ccache DIR              route the cross compilers through ccache in DIR
#   ccache_report LABEL         print this build's hits and misses
#   objcache_save NAME DIR      store DIR as NAME

CCACHE_ROOT="${CCACHE_ROOT:-${RUNNER_TEMP:-/tmp}/darsos-ccache}"
# Each part must stay below the 2 GiB limit of a release asset.
OBJ_PART="${OBJ_PART:-1900m}"

objcache_parts() { # <archive name>: "id<TAB>name" of its stored parts, in order
    list_assets | awk -F'\t' -v p="$1.part-" 'index($2, p) == 1' | sort -t "$(printf '\t')" -k2,2
}

objcache_restore() { # <archive name> <directory>; false when there is none or it is unusable
    local id name files=() part
    while IFS=$'\t' read -r id name; do
        [ -n "$id" ] || continue
        part="/tmp/$name"
        download_asset "$id" "$part" || {
            rm -f "${files[@]}" "$part"
            return 1
        }
        files+=("$part")
    done < <(objcache_parts "$1")
    [ ${#files[@]} -gt 0 ] || return 1
    rm -rf "$2" "$2.tmp"
    mkdir -p "$2.tmp"
    # The parts are one tar stream cut into pieces, so they are read in order.
    if ! cat "${files[@]}" | tar -xf - -C "$2.tmp"; then
        rm -f "${files[@]}"
        rm -rf "$2.tmp"
        return 1
    fi
    rm -f "${files[@]}"
    mv "$2.tmp/$(basename "$2")" "$2"
    rmdir "$2.tmp"
    echo "object cache: restored $1 (${#files[@]} part(s))"
}

objcache_save() { # <archive name> <directory>; errexit ignored
    if cache_read_only; then return 0; fi
    local base="/tmp/$1" id name part failed=0 assets
    local old=() new=()
    while IFS=$'\t' read -r id name; do
        [ -n "$id" ] || continue
        old+=("$name")
    done < <(objcache_parts "$1")
    rm -f "$base".part-*
    # ccache may be removing a temporary file while tar reads the directory;
    # a second pass then succeeds.
    if ! tar -cf - -C "$(dirname "$2")" "$(basename "$2")" 2>/dev/null |
        split -b "$OBJ_PART" -d -a 2 - "$base.part-"; then
        rm -f "$base".part-*
        if ! tar -cf - -C "$(dirname "$2")" "$(basename "$2")" |
            split -b "$OBJ_PART" -d -a 2 - "$base.part-"; then
            rm -f "$base".part-*
            return 1
        fi
    fi
    for part in "$base".part-*; do
        [ -e "$part" ] || continue
        new+=("${part#/tmp/}")
    done
    for part in "$base".part-*; do
        upload_file "$part" || failed=1
    done
    rm -f "$base".part-*
    if [ "$failed" = 1 ]; then
        # Parts of two archives must never be read as one stream.
        local asset_snapshot
        asset_snapshot=$(fetch_assets) || return 1
        while IFS=$'\t' read -r id name; do
            [ -n "$id" ] && drop_asset "$id" "$name"
        done < <(objcache_parts "$1")
        return 1
    fi
    # A shorter new archive leaves parts of the old one behind.
    assets="$(list_assets)" || return 1
    for name in "${old[@]}"; do
        case " ${new[*]-} " in
            *" $name "*) ;;
            *) drop_asset "$(asset_id_of "$assets" "$name")" "$name" ;;
        esac
    done
    echo "object cache: saved $1 (${#new[@]} part(s), $(du -sh "$2" | cut -f1))"
}

use_ccache() { # <directory>: the dArsOS compiler wrappers cache into it
    export A527_CCACHE=1
    export CCACHE_DIR="$1"
    # Paths inside the checkout count relative to it, so an object matches
    # wherever the checkout lives.
    export CCACHE_BASEDIR="$ROOT"
    export CCACHE_NOHASHDIR=true
    # The settings of ROCKNIX's builds: the compiler is identified by its
    # content, objects are compressed and header timestamps are ignored.
    export CCACHE_COMPILERCHECK="${CCACHE_COMPILERCHECK:-content}"
    export CCACHE_COMPRESS="${CCACHE_COMPRESS:-1}"
    export CCACHE_COMPRESSLEVEL="${CCACHE_COMPRESSLEVEL:-6}"
    export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-20G}"
    export CCACHE_SLOPPINESS="${CCACHE_SLOPPINESS:-pch_defines,time_macros,include_file_mtime,include_file_ctime}"
    mkdir -p "$CCACHE_DIR"
    # The counters are zeroed so that ccache_report covers this build alone.
    ccache -z >/dev/null 2>&1 || true
}

ccache_report() { # <label>: what the last build compiled and reused
    local stats hits misses
    stats="$(ccache --print-stats)" || return 0
    hits="$(awk -F'\t' '$1 == "direct_cache_hit" || $1 == "preprocessed_cache_hit" { n += $2 } END { print n + 0 }' <<<"$stats")"
    misses="$(awk -F'\t' '$1 == "cache_miss" { print $2 + 0 }' <<<"$stats")"
    echo "object cache: $misses compiled, $hits reused ($1)"
    summary "- $1: $misses files compiled, $hits reused from the object cache"
}
