#!/usr/bin/env bash
# Run in a separate job. Never select "latest" or a cache release.
set -euo pipefail
umask 077
: "${BAIDU_COOKIE:?Missing BAIDU_COOKIE}" "${RELEASE_ID:?}" "${TARGETS:?}"
work=$(mktemp -d "${RUNNER_TEMP:?}/darsos-sync.XXXXXXXX")
trap 'rm -r -- "$work"' EXIT
cd "$work"
export BAIDUPCS_GO_CONFIG_DIR="$work/config"
mkdir "$BAIDUPCS_GO_CONFIG_DIR"

fail() { echo "::error::$*" >&2; exit 1; }

fetch() {
    local api=$1 file=$2 attempt
    for attempt in 1 2 3; do
        if gh api -H 'Accept: application/octet-stream' "$api" > "$file"; then
            return 0
        fi
        sleep "$((attempt * 5))"
    done
    fail "Could not download $file"
}

api="repos/$RELEASE_REPO/releases"
[[ $RELEASE_ID =~ ^[0-9]+$ ]] || fail "Invalid release ID"
gh api "$api/$RELEASE_ID" > release.json
title=$(jq -er --arg tag "darsos-$GITHUB_RUN_NUMBER" \
    'select(.draft and .tag_name == $tag) | .name' release.json)
[[ $title =~ ^dArsOS\ [0-9]{8}\ [0-9]{6}$ ]] || fail "Unexpected release name"
jq -e --argjson targets "$TARGETS" '
    ($targets | map(.image)) as $images |
    ($images | length > 0 and (unique | length) == length and
        all(.[]; test("^dArsOS-A(133|527)-[a-zA-Z0-9_-]+[.]img$"))) and
    all(.assets[]; .size > 0 and .state == "uploaded") and
    ((.assets | map(.name) | sort) == ([$images[] + (".xz", ".sha256")] | sort))
' release.json >/dev/null || fail "Expected one XZ and SHA256 pair per selected device"
mapfile -t images < <(jq -r '.[].image' <<< "$TARGETS")

download() {
    local file=$1 id size
    read -r id size < <(jq -r --arg name "$file" \
        '.assets[] | select(.name == $name) | [.id,.size] | @tsv' release.json)
    fetch "$api/assets/$id" "$file"
    [[ $(stat -c %s "$file") == "$size" ]] || fail "Truncated release asset $file"
}

# The client can exit zero after a rejected upload. Check its success marker
# and read the byte count back from Baidu. Multipart MD5 is not authoritative.
upload() {
    local file=$1 size attempt check
    size=$(stat -c %s "$file")
    for attempt in 1 2 3; do
        echo "Uploading $file ($size bytes), attempt $attempt"
        if BaiduPCS-Go upload --norapid --policy overwrite "$file" "$dir/" >upload.log 2>&1 &&
           grep -Fq '上传文件成功' upload.log && ! grep -Fq '以下文件上传失败' upload.log; then
            for check in 1 2 3; do
                if BaiduPCS-Go meta "$dir/$file" >meta.log 2>&1 &&
                   grep -Eq "文件大小[^0-9]*$size," meta.log; then
                    echo "Verified $file ($size bytes)" | tee -a "$GITHUB_STEP_SUMMARY"
                    return 0
                fi
                sleep 5
            done
        fi
        sleep "$((attempt * 5))"
    done
    fail "Upload or remote size verification failed for $file"
}

# Do not print the client's login or network diagnostics. They may contain
# account details. Keep the cookie and config out of the checkout.
BaiduPCS-Go login -cookies="$BAIDU_COOKIE" >login.log 2>&1 || fail "Baidu login failed"
unset BAIDU_COOKIE
dir=""
for part in 'lcdyk有的掌机' dArsOS "$title"; do
    dir+="/$part"
    BaiduPCS-Go mkdir "$dir" >/dev/null 2>&1 || true
done
BaiduPCS-Go meta "$dir" >meta.log 2>&1 && grep -Fq '目录路径' meta.log ||
    fail "Cannot access $dir. Check BAIDU_COOKIE and folder permissions."
echo "### $dir" | tee -a "$GITHUB_STEP_SUMMARY"

# Keep only one pair on the runner. Never pass paths from a downloaded
# checksum file to a filesystem command.
for image in "${images[@]}"; do
    download "$image.sha256"
    download "$image.xz"
    hash=$(sha256sum "$image.xz")
    grep -Fxq "$hash" "$image.sha256" || fail "SHA256 mismatch for $image.xz"
    upload "$image.xz"
    upload "$image.sha256"
    unlink "$image.xz"
    unlink "$image.sha256"
done
echo "Verified ${#images[@]} image pairs on Baidu Netdisk." | tee -a "$GITHUB_STEP_SUMMARY"
