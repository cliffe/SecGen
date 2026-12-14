class { "golang":
  arch => $facts['os']['architecture'] ? { /^(arm64|aarch64)$/ => 'linux-arm64', default => 'linux-amd64' },
  version => '1.9',
}