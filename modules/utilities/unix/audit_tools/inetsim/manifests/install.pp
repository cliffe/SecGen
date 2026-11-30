# Installs INetSim, and dnsmasq for the hosts where INetSim's own DNS service
# cannot run (see files/inetsim-dns-needs-dnsmasq).
#
# INetSim comes from the distribution's archive when it has the package
# (Debian 12). Kali removed inetsim from kali-rolling on 2026-11-26, following
# its removal from Debian testing (Debian bug #1149133, an autopkgtest failure
# with newer IPC::Shareable). There the bundled Debian package is installed
# instead: inetsim_1.3.2+dfsg.1-8_all.deb from Debian unstable (SHA256
# 9df636ed46a28a4ebbf52e0b2190d91a5470b65259876bacd1a77fd4954692a0), the same
# build Kali shipped until then. It is architecture independent, and apt pulls
# its Perl dependencies from the archive.
class inetsim::install {
  $deb = '/opt/inetsim_1.3.2+dfsg.1-8_all.deb'

  file { $deb:
    ensure => file,
    source => 'puppet:///modules/inetsim/inetsim_1.3.2+dfsg.1-8_all.deb',
  }

  exec { 'inetsim: install from the archive, else the bundled package':
    command     => "if apt-cache policy inetsim | grep -q 'Candidate: [0-9]'; then apt-get install -y inetsim; else apt-get install -y ${deb}; fi",
    unless      => "dpkg-query -W -f '\${Status}' inetsim 2>/dev/null | grep -q 'ok installed'",
    provider    => shell,
    path        => ['/usr/bin', '/bin', '/usr/sbin', '/sbin'],
    environment => ['DEBIAN_FRONTEND=noninteractive'],
    timeout     => 1800,
    logoutput   => true,
    require     => File[$deb],
  }

  ensure_packages(['dnsmasq-base'])
}
