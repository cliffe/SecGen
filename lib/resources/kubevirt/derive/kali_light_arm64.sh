#!/bin/bash
# KubeVirt arm64 golden image derivation for modules/bases/kali_light_msf (and
# kali_licensed_tools, which shares it, as on VirtualBox): SecGen boots Kali's official arm64
# genericcloud image in a builder VM (cloud-init creates the vagrant user with Vagrant's insecure
# keys and grows the disk), copies scripts/vagrant-base-update/overlay/kali over /, then runs this
# script in it as root. It makes the cloud image into the equivalent of the amd64 secgen/kali_light
# box: XFCE, Metasploit, Puppet 7, build tools, and the box's conventions
# (scripts/vagrant-base-update/update.sh). Run by KubeVirtGolden.derive
# (lib/helpers/kubevirt_golden.rb). Finishing with DERIVE-DONE (and exit 0) is success.
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
APT=(apt-get -y --allow-downgrades -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

[ "$(dpkg --print-architecture)" = arm64 ] || { echo "expected an arm64 guest, found $(dpkg --print-architecture)"; exit 1; }
grep -q '^ID=kali' /etc/os-release || { echo "expected Kali, found $(. /etc/os-release; echo "$PRETTY_NAME")"; exit 1; }
cloud-init status --wait || true

echo 'vagrant ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/vagrant
chmod 440 /etc/sudoers.d/vagrant

# Kali rotated its archive signing key in 2025 (ED65462EC8D5E4C5)
wget -qO /usr/share/keyrings/kali-archive-keyring.gpg https://archive.kali.org/archive-keyring.gpg
apt-get update
# rolling releases sometimes move a file between renamed packages without declaring Replaces, so
# dpkg refuses to overwrite it; on failure, retry allowing that
if ! "${APT[@]}" full-upgrade; then
  APT+=(-o Dpkg::Options::=--force-overwrite)
  "${APT[@]}" --fix-broken install
  "${APT[@]}" full-upgrade
fi

# packages every SecGen base needs (README-Creating-Bases.md), kernel headers for the running
# kernel flavour, and the kali_light box's desktop and Metasploit
"${APT[@]}" install curl wget rsync vim psmisc sudo build-essential dkms bzip2 tar \
  linux-image-arm64 linux-headers-arm64 \
  kali-linux-core kali-desktop-xfce metasploit-framework network-manager

# Puppet 7 from Puppet's bullseye repo (arm64 builds), as on the amd64 box: Kali's own OpenVox 9
# has no legacy facts ($operatingsystem etc.), which SecGen modules use
wget -qO /tmp/puppet7-release.deb https://apt.puppet.com/puppet7-release-bullseye.deb
dpkg -i /tmp/puppet7-release.deb
rm -f /tmp/puppet7-release.deb
cat > /etc/apt/preferences.d/secgen-puppet7 <<'EOF2'
Package: puppet-agent
Pin: origin apt.puppet.com
Pin-Priority: 1001

Package: openvox-agent ruby-openvox puppet-agent puppet facter
Pin: release n=kali-rolling
Pin-Priority: -1
EOF2
apt-get update
"${APT[@]}" purge openvox-agent ruby-openvox || true
"${APT[@]}" install puppet-agent
# /usr/bin, not /usr/local/bin: Kali's sudo secure_path leaves /usr/local/bin out, and the
# provisioner runs puppet through sudo (openvox's /usr/bin/puppet is purged above)
for b in puppet facter hiera; do ln -sf "/opt/puppetlabs/bin/$b" "/usr/bin/$b"; done
sudo -n sh -c 'puppet --version'

# Kali's systemd doesn't remount / read-write when the kernel mounted it ro (GRUB's default):
# boot rw (last wins), as on the amd64 box
if ! grep -qE '^GRUB_CMDLINE_LINUX=".*(^|[ "])rw([ "]|$)' /etc/default/grub; then
  sed -i -E 's/^GRUB_CMDLINE_LINUX="(.*)"/GRUB_CMDLINE_LINUX="\1 rw"/' /etc/default/grub
fi
# KubeVirt boots arm64 guests with UEFI and no persistent NVRAM: GRUB at the removable media path
echo 'grub-efi-arm64 grub2/force_efi_extra_removable boolean true' | debconf-set-selections
grub-install --target=arm64-efi --efi-directory=/boot/efi --force-extra-removable
update-grub

# Network: NetworkManager on every NIC, as on the amd64 box (Vagrant's configure_networks then
# only sets lab NICs that lack their address). cloud-init is removed: lab VMs have no datasource.
rm -f /etc/network/interfaces.d/50-cloud-init /etc/systemd/network/*cloud-init* /etc/netplan/*cloud-init* 2>/dev/null || true
if [ -f /etc/network/interfaces ]; then
  printf 'auto lo\niface lo inet loopback\n' > /etc/network/interfaces
fi
systemctl enable NetworkManager
"${APT[@]}" purge cloud-init || true
rm -rf /var/lib/cloud /etc/cloud /etc/sudoers.d/90-cloud-init-users
"${APT[@]}" autoremove --purge

sed -i -E '/^[^#]*[[:space:]]\/vagrant[[:space:]]/d; /^tmpfs[[:space:]]+\/tmp[[:space:]]/d' /etc/fstab
cat >> /etc/fstab <<'EOF'
tmpfs    /tmp    tmpfs    defaults,noatime   0  0
tmpfs    /vagrant    tmpfs    defaults,noatime   0  0
EOF
mkdir -p /vagrant

apt-get clean          # package lists are kept: modules install without apt-get update
rm -f /root/.bash_history /home/vagrant/.bash_history
echo DERIVE-DONE
