#!/bin/bash
# KubeVirt golden image derivation for modules/bases/debian_buster_desktop_kde: there is no
# published Buster box, so SecGen boots the base's stand-in Debian 9 (Stretch) desktop box in a
# builder VM and runs this script in it as root, to dist-upgrade it to Debian 10 (Buster) from
# archive.debian.org. Run by KubeVirtGolden.derive (lib/helpers/kubevirt_golden.rb); the builder
# VM's NIC is at VirtualBox's PCI slot, so the box's own enp0s3 network config works.
# Finishing with DERIVE-DONE (and exit 0) is success.
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
APT="apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold"

grep -q '^9\.' /etc/debian_version || { echo "expected Debian 9 (Stretch), found $(cat /etc/debian_version)"; exit 1; }

# On its first boot the box runs its overdue apt-daily jobs, and PackageKit (D-Bus activated, so
# masked rather than stopped), which take dpkg's lock. Off for this boot only; then wait for the
# lock (Stretch's apt has no DPkg::Lock::Timeout)
systemctl mask --runtime --now packagekit.service apt-daily.service apt-daily-upgrade.service 2>/dev/null || true
for _ in $(seq 1 120); do
  fuser /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1 || break
  sleep 5
done

# Vagrant's insecure keys, both halves, in authorized_keys: the box only accepts the RSA half
# (in the deprecated authorized_keys2), and SecGen logs in with the ed25519 one
install -d -m 700 -o vagrant -g vagrant /home/vagrant/.ssh
{ cat /home/vagrant/.ssh/authorized_keys2 2>/dev/null || true
  echo 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIN1YdxBpNlzxDqfJyw/QKow1F+wvG9hXGoqiysfJOn5Y vagrant insecure public key'
} | sort -u > /home/vagrant/.ssh/authorized_keys
chown vagrant:vagrant /home/vagrant/.ssh/authorized_keys; chmod 600 /home/vagrant/.ssh/authorized_keys

# Buster from the archive (its Release files are past their Valid-Until)
cat > /etc/apt/sources.list <<'SRC'
deb http://archive.debian.org/debian buster main contrib non-free
deb http://archive.debian.org/debian-security buster/updates main contrib non-free
SRC
echo 'Acquire::Check-Valid-Until "false";' > /etc/apt/apt.conf.d/99secgen-archive

# GRUB was installed to the VirtualBox disk's id, which is gone: install to /dev/vda
echo 'grub-pc grub-pc/install_devices multiselect /dev/vda' | debconf-set-selections

# Stretch's keyring (2017.5) predates the keys the archive now signs Buster with: install
# Buster's, fetched over HTTPS and pinned by its hash in Buster's (signed) Packages index
KEYRING=debian-archive-keyring_2019.1+deb10u1_all.deb
wget -q -O /tmp/$KEYRING https://archive.debian.org/debian/pool/main/d/debian-archive-keyring/$KEYRING
echo "54f799da5506e144f1ab1563a45c6914c58850b2c9d5ac5f4800d5a39f84dc9e  /tmp/$KEYRING" | sha256sum -c -
dpkg -i /tmp/$KEYRING; rm -f /tmp/$KEYRING

# Stretch's appstreamcli fails on Buster's metadata, failing apt-get update: off until upgraded
if [ -e /etc/apt/apt.conf.d/50appstream ]; then mv /etc/apt/apt.conf.d/50appstream /root/50appstream.off; fi
apt-get update
$APT upgrade
$APT dist-upgrade
if [ -e /root/50appstream.off ]; then mv /root/50appstream.off /etc/apt/apt.conf.d/50appstream; fi
$APT autoremove --purge
grub-install /dev/vda
update-grub

# DHCP on the KubeVirt provider's first NIC (enp1s0 on its q35 layout) as well as VirtualBox's
grep -q '^iface enp1s0' /etc/network/interfaces || printf '\nallow-hotplug enp1s0\niface enp1s0 inet dhcp\n' >> /etc/network/interfaces

# VirtualBox Guest Additions cannot start outside VirtualBox (this image is for KubeVirt)
systemctl disable vboxadd.service vboxadd-service.service 2>/dev/null || true

apt-get clean          # package lists are kept: modules install without apt-get update
rm -f /root/.bash_history /home/vagrant/.bash_history
echo DERIVE-DONE
