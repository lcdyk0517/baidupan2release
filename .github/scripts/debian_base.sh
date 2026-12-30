#!/usr/bin/env bash
# The standalone builder is the only writer for a SoC. Only archive the
# unmounted Debian package stage, before credentials, overlays and board setup.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
source "$here/cache_release.sh"
source scripts/utils.sh
REPO=${CACHE_REPO:?} RELEASE_ID=${CACHE_RELEASE_ID:?}
key=$(
    {
        sha256sum "$here/debian_base.sh" | cut -d' ' -f1
        git ls-files -s -- scripts/{bootstrap_debian,bootstrap_rootfs,utils,device}.sh \
            package/toolchain/{armhf_packages.txt,provision_armhf.sh} "devices/$SOC/common/mali32" \
            "devices/$SOC/soc.sh" "devices/$SOC/common/gpu-blobs"
        if [[ -f scripts/standalone_packages.sh ]]; then
            source scripts/standalone_packages.sh
            standalone_deps runtime
        fi
        if [[ -f $DEVICE_DIR/packages.txt ]]; then cat "$DEVICE_DIR/packages.txt"; fi
        echo "$SOC $DEBIAN_CODE_NAME $SOFTWARE_32BIT $(date -u +%Y-%m)"
    } | sha256sum | cut -c1-24
)
prefix="debian-$SOC-$key-"
mkdir -p "$DEVICE_OUT"
tmp=$(mktemp -d "$DEVICE_OUT/.debian.XXXXXXXX")
trap 'sudo rm -rf -- "$tmp"' EXIT
[[ $CHROOT_DIR == "$DEVICE_OUT/full/rootfs" ]] || die "unexpected rootfs path"
case "$1" in
restore|probe)
    [[ ! -e $CHROOT_DIR ]] || die "expected a fresh image workspace"
    assets=$(list_assets)
    while IFS=$'\t' read -r id name; do
        [[ $name == "$prefix"*.tzst ]] || continue
        hash=${name#"$prefix"}
        hash=${hash%.tzst}
        [[ $hash =~ ^[0-9a-f]{64}$ ]] || continue
        if [[ $1 == probe ]]; then
            echo "hit=true" >> "$GITHUB_OUTPUT"
            echo "Debian package base already available for $SOC"
            exit 0
        fi
        download_asset "$id" "$tmp/base.tzst"
        echo "$hash  $tmp/base.tzst" | sha256sum -c -
        mkdir -p "$tmp/rootfs" "$(dirname "$CHROOT_DIR")"
        sudo tar --numeric-owner --xattrs --acls -I zstd -xpf "$tmp/base.tzst" -C "$tmp/rootfs"
        [[ -f $tmp/rootfs/.darsos-debian-base && -s $tmp/rootfs/etc/debian_version &&
           -s $tmp/rootfs/var/lib/dpkg/status && ! -e $tmp/rootfs/home/ars ]] || exit 1
        sudo mv -T "$tmp/rootfs" "$CHROOT_DIR"
        echo "hit=true" >> "$GITHUB_OUTPUT"
        echo "Restored $name"
        exit 0
    done <<<"$assets"
    echo "No matching Debian base for $SOC ($key)"
    ;;
save)
    [[ $GITHUB_JOB == standalone && -f $CHROOT_DIR/.darsos-debian-base &&
       ! -e $CHROOT_DIR/home/ars && ! -e $CHROOT_DIR/etc/apt/apt.conf.d/99proxy ]] ||
        die "refusing to archive a configured rootfs"
    mounts=$(findmnt -rn -o TARGET)
    if grep -Fq "$CHROOT_DIR/" <<<"$mounts"; then die "rootfs still has live mounts"; fi
    sudo awk -F: '$2 !~ /^[!*]/ { exit 1 }' "$CHROOT_DIR/etc/shadow" ||
        die "refusing to archive a base with configured passwords"
    # Keep directory modes and dpkg metadata. Never capture host bind mounts,
    # generated identities, host resolvers, private state or package indexes.
    sudo tar -C "$CHROOT_DIR" --numeric-owner --xattrs --acls --one-file-system \
        --exclude='./dev/*' --exclude='./proc/*' --exclude='./sys/*' --exclude='./run/*' \
        --exclude='./tmp/*' --exclude='./root/*' --exclude='./home/*' --exclude='./var/tmp/*' \
        --exclude='./etc/ssh/ssh_host_*' --exclude='./etc/ssl/private/*' \
        --exclude='./etc/ssl/certs/ssl-cert-snakeoil.pem' --exclude='./etc/machine-id' \
        --exclude='./etc/hostname' --exclude='./etc/hosts' --exclude='./etc/resolv.conf' \
        --exclude='./var/lib/dbus/machine-id' --exclude='./var/lib/systemd/random-seed' \
        --exclude='./var/lib/samba/private/*' --exclude='./var/lib/NetworkManager/*' \
        --exclude='./var/cache/apt/*' --exclude='./var/lib/apt/lists/*' --exclude='./var/log/*' \
        --exclude='./usr/bin/qemu-aarch64-static' -cf - . | zstd -T2 -3 -q > "$tmp/base.tzst"
    hash=$(sha256sum "$tmp/base.tzst" | cut -d' ' -f1)
    name="$prefix$hash.tzst"
    mv "$tmp/base.tzst" "$tmp/$name"
    upload_file "$tmp/$name"
    assets=$(list_assets)
    while IFS=$'\t' read -r id old; do
        if [[ $old == "debian-$SOC-"*.tzst && $old != "$name" ]]; then drop_asset "$id" "$old"; fi
    done <<<"$assets"
    ;;
*) exit 2 ;;
esac
