# Replace the config.guess/config.sub under $directory with the distribution's current ones
# (autotools-dev), on guests other than amd64. Old autoconf scripts (2001-2008, as in bundled
# vulnerable sources) predate aarch64 and make ./configure fail on arm64 with "cannot guess build
# type". Declare it between unpacking and configuring:
#   secgen_functions::refresh_config_scripts { 'proftpd': directory => '/usr/local/src/proftpd' }
define secgen_functions::refresh_config_scripts (
  String $directory,
) {
  unless $facts['os']['architecture'] =~ /^(amd64|x86_64)$/ {
    ensure_packages(['autotools-dev'])
    $find = "find '${directory}' -type f '(' -name config.guess -o -name config.sub ')'"
    exec { "refresh config.guess/config.sub in ${directory}":
      command  => "${find} | while read -r f; do cp \"/usr/share/misc/\$(basename \"\$f\")\" \"\$f\"; done",
      onlyif   => "${find} -exec grep -L aarch64 {} + | grep -q .",
      provider => shell,
      path     => ['/bin', '/usr/bin', '/sbin', '/usr/sbin'],
      require  => Package['autotools-dev'],
    }
  }
}
