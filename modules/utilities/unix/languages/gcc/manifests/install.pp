class gcc::install {

  if $operatingsystemrelease == 'kali-rolling' {
      # first remove the currently installed gcc versions
    package { 'libgcc-9-dev':
      ensure => 'purged',
    }
  }

  # build-essential already depends on g++ and make; they are listed so that
  # other modules (and the secgen_test) can rely on them being present.
  # gcc-multilib (gcc -m32) on amd64 only: arm64 has no multilib
  package { ['build-essential', 'g++', 'make'] + secgen_functions::multilib_packages():
    ensure => 'installed',
  }
}
