class kali_fuzzing::install{
  package { ['kali-tools-fuzzing']:
    ensure => 'installed',
  }

  # kali compile 32-bit for fuzzing lab purposes (x86 only: there is no i386 libc on arm64)
  if $facts['os']['architecture'] =~ /^(amd64|x86_64)$/ {
    ensure_packages("libc6-dev-i386")
  }

  # ensure ncat is installed for testing purposes
  ensure_packages("ncat")

}
