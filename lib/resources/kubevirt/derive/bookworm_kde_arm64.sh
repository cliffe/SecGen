#!/bin/bash
# KubeVirt arm64 golden image derivation for modules/bases/debian_bookworm_desktop_kde: SecGen
# boots Debian's official bookworm genericcloud arm64 image in a builder VM (cloud-init creates the
# vagrant user with Vagrant's insecure keys and grows the disk), copies
# scripts/vagrant-base-update/overlay/bookworm over /, then runs this script in it as root. It
# makes the cloud image into the equivalent of the amd64 secgen/bookworm-base box: KDE desktop,
# Puppet, build tools, and the box's conventions (README-Creating-Bases.md). Run by
# KubeVirtGolden.derive (lib/helpers/kubevirt_golden.rb). Finishing with DERIVE-DONE (and exit 0)
# is success.
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
APT=(apt-get -y -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

[ "$(dpkg --print-architecture)" = arm64 ] || { echo "expected an arm64 guest, found $(dpkg --print-architecture)"; exit 1; }
grep -q '^12\.' /etc/debian_version || { echo "expected Debian 12 (Bookworm), found $(cat /etc/debian_version)"; exit 1; }
# cloud-init's first boot (user, disk growth) must be over before it is removed below
cloud-init status --wait || true

# Vagrant's conventions: passwordless sudo, and the amd64 box's root password (its description)
echo 'vagrant ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/vagrant
chmod 440 /etc/sudoers.d/vagrant
echo 'root:puppet' | chpasswd

# The same sources as the amd64 box (scripts/vagrant-base-update/update.sh)
rm -f /etc/apt/sources.list.d/debian.sources
cat > /etc/apt/sources.list <<'SRC'
deb http://deb.debian.org/debian bookworm main contrib non-free-firmware
deb http://deb.debian.org/debian bookworm-updates main contrib non-free-firmware
deb http://security.debian.org/debian-security bookworm-security main contrib non-free-firmware
SRC
apt-get update
"${APT[@]}" full-upgrade

# Debian's generic arm64 kernel in place of the cloud one, which leaves out the graphics (virtio-gpu
# DRM) and input drivers a desktop needs; linux-headers-arm64 matches it, for modules that build
# kernel code (lime, ebpf_tracing)
"${APT[@]}" install linux-image-arm64 linux-headers-arm64
# packages every SecGen base needs (README-Creating-Bases.md), the desktop, and Puppet (Debian's own,
# as on the amd64 box)
"${APT[@]}" install curl wget rsync vim psmisc sudo build-essential dkms bzip2 tar \
  ifupdown task-kde-desktop puppet
"${APT[@]}" purge 'linux-image-*cloud-arm64' 'linux-headers-*cloud-arm64' || true
puppet --version

# KubeVirt boots arm64 guests with UEFI and no persistent NVRAM, so GRUB must be at the removable
# media path (\EFI\BOOT\BOOTAA64.EFI) as well as Debian's
echo 'grub-efi-arm64 grub2/force_efi_extra_removable boolean true' | debconf-set-selections
grub-install --target=arm64-efi --efi-directory=/boot/efi --force-extra-removable
update-grub

# Network: DHCP on the first NIC (the pod network) with ifupdown, as on the amd64 box, so
# Vagrant's configure_networks can add the lab NICs to /etc/network/interfaces; the builder's NIC
# sits where a lab VM's first NIC does. cloud-init is removed: lab VMs have no datasource for it.
nic=$(ip -o route show default | awk '{print $5; exit}')
[ -n "$nic" ] || { echo "no default route: cannot tell the first NIC's name"; exit 1; }
cat > /etc/network/interfaces <<EOF
# The loopback network interface
auto lo
iface lo inet loopback

# The pod network (KubeVirt masquerade)
allow-hotplug ${nic}
iface ${nic} inet dhcp
EOF
rm -f /etc/network/interfaces.d/50-cloud-init /etc/systemd/network/*cloud-init* /etc/netplan/*cloud-init* 2>/dev/null || true
"${APT[@]}" purge cloud-init cloud-guest-utils cloud-initramfs-growroot || true
rm -rf /var/lib/cloud /etc/cloud /etc/sudoers.d/90-cloud-init-users
# The cloud image configures its NIC with systemd-networkd; ifupdown does that now, and
# networkd-wait-online would fail (and hold up every boot) waiting for a link it no longer manages
systemctl disable systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service 2>/dev/null || true
# NetworkManager (from the desktop) leaves interfaces in /etc/network/interfaces alone
"${APT[@]}" autoremove --purge

# Vagrant/Puppet working files go to tmpfs, so they are not left on generated VMs
sed -i -E '/^[^#]*[[:space:]]\/vagrant[[:space:]]/d; /^tmpfs[[:space:]]+\/tmp[[:space:]]/d' /etc/fstab
cat >> /etc/fstab <<'EOF'
tmpfs    /tmp    tmpfs    defaults,noatime   0  0
tmpfs    /vagrant    tmpfs    defaults,noatime   0  0
EOF
mkdir -p /vagrant

apt-get clean          # package lists are kept: modules install without apt-get update
rm -f /root/.bash_history /home/vagrant/.bash_history
echo DERIVE-DONE
