class bind9_zone_transfer::install {
  # Nothing to apply: the misconfiguration (allow-transfer { any; } and the leaked
  # records) is set on the bind9 service module through <requires_with_params> in
  # secgen_metadata.xml, and bind9's own Puppet writes it.
}
