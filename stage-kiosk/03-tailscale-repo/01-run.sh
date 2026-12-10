#!/bin/bash -e
#
# Tailscale apt repository. The package itself is installed by the next
# sub-stage (04-tailscale/00-packages), which needs this repo to exist first.

KEYRING=/usr/share/keyrings/tailscale-archive-keyring.gpg

install -d -m 0755 "${ROOTFS_DIR}/usr/share/keyrings"
install -d -m 0755 "${ROOTFS_DIR}/etc/apt/sources.list.d"

curl -fsSL --retry 3 --retry-delay 2 \
	https://pkgs.tailscale.com/stable/debian/trixie.noarmor.gpg \
	-o "${ROOTFS_DIR}${KEYRING}"
chmod 0644 "${ROOTFS_DIR}${KEYRING}"

echo "deb [signed-by=${KEYRING}] https://pkgs.tailscale.com/stable/debian trixie main" \
	> "${ROOTFS_DIR}/etc/apt/sources.list.d/tailscale.list"

# Refresh the package lists now: pi-gen installs the next sub-stage's packages
# without an implicit `apt-get update`, so a brand new repo would not be seen.
on_chroot << 'EOF'
apt-get update
EOF
