# The packages that let gcc build 32-bit x86 code (-m32) on this guest: gcc-multilib on amd64,
# nothing elsewhere (arm64 has no multilib). For modules that only want it alongside their own
# native build; modules that teach 32-bit x86 itself are <arch>amd64</arch> instead.
#   ensure_packages(['build-essential'] + secgen_functions::multilib_packages())
function secgen_functions::multilib_packages() >> Array[String] {
  $facts['os']['architecture'] ? {
    /^(amd64|x86_64)$/ => ['gcc-multilib'],
    default            => [],
  }
}
