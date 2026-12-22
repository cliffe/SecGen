# Returns a package repository URL: on KVM guests (the Hacktivity Proxmox/oVirt infrastructure)
# via the local package mirror there, otherwise (VirtualBox etc.) the upstream URL unchanged.
#   secgen_functions::mirror_url('https://download.docker.com/linux/debian')
#     KVM:        http://172.33.0.44/download.docker.com/linux/debian
#     VirtualBox: https://download.docker.com/linux/debian
#
# A provider whose guests are KVM but not on that infrastructure (KubeVirt) says which mirror to
# use with the external fact secgen_package_mirror: 'none' for the upstream URL, or a mirror's base
# URL laid out as above (http://mirror.example/download.docker.com/linux/debian). The fact, when
# set, wins over the KVM check.
#
# A module with a metadata.json sees this function only if it lists SecGen-secgen_functions in its
# dependencies (Puppet 5's loader hides modules a module does not depend on).
function secgen_functions::mirror_url($upstream_url) {
  $mirror = $facts['secgen_package_mirror']
  if $mirror =~ String and $mirror != '' {
    if $mirror == 'none' {
      $upstream_url
    } else {
      regsubst($upstream_url, '^https?://', "${regsubst($mirror, '/+$', '')}/")
    }
  } elsif $facts['virtual'] == 'kvm' {
    regsubst($upstream_url, '^https?://', 'http://172.33.0.44/')
  } else {
    $upstream_url
  }
}
