# Changing a service from another module

Read this before writing a module (usually a vulnerability) that needs a
setting of a service another SecGen module installs: an exposed listen address,
`allow-transfer`, `TraceEnable`, a pg_hba rule, a sudoers rule, a vhost, a file
in a TFTP root. It says which of three patterns to use, and what not to do.
The mechanics of `<requires_with_params>` are in `README-Modules-Metadata.md`
("requires_with_params").

## Why it matters

Each module is a separate `puppet apply`. A vulnerability that redeclares the
service's class (`class { '::apache': trace_enable => 'On' }`) renders the
service again with the defaults plus its one setting, so the scenario's own
values for that service are lost, and the last module to run decides the
settings for every module on the box. A vulnerability that edits the file the
service rendered (`sed -i`, `file_line`, `>>`) depends on that template's exact
text, fails silently when the pattern stops matching, and is undone by any
later run that renders the file again. Neither is visible to SecGen, the
service's `secgen_test` or a verifier reading the scenario.

## Pick the pattern

| What the vulnerability needs | Pattern | How |
|---|---|---|
| A value the service renders into its own config: port, listen address, `allow-transfer`, `recursion`, `TraceEnable`, `listen_addresses`, a feature switch (`--create`, `--enable-v2`) | **`<requires_with_params>`** | Set the service's read_fact. If the service has no read_fact for it, add one to the service first (see "Adding a read_fact to a service"). |
| A list entry the service renders into a file it owns: DNS records, pg_hba rules, extra database roles | **`<requires_with_params>` with `append="true"`** | The service takes a list read_fact and renders every entry. Appends never clash. |
| Something the vulnerability adds that the software reads from a directory: a vhost, a sudoers rule, an SNMP community, an sshd setting, a file in a TFTP root, keys in a store | **A file of its own (drop-in)** | Write its own file into a directory the software already includes (`conf.d`, `sshd_config.d`, `sudoers.d`, `conf-enabled`, `snmpd.conf.d`, the served directory), in the vulnerability's own run, and reload the service. Still use `<requires>` (or `<requires_with_params>` for any rendered value it also needs). |
| A different build of the software itself: a backdoored tarball, a pinned vulnerable release | **Ship it in the vulnerability** | The vulnerability installs its own software (vsftpd_234_backdoor, proftpd_133c) and has no service base. The `defined()` hook (unrealirc and `unrealirc_3281_backdoor`) stays where it is used today; don't add new ones. |

### No in-place edits of another module's file in new modules

Don't `sed`, `file_line`, `augeas`, `tee -a` or `cat >>` a file that another
SecGen module renders, and don't redeclare another module's classes. Each case
that used to need it has a route:

| File | Instead |
|---|---|
| `sshd_config` | A file in `/etc/ssh/sshd_config.d/`. Debian 12 includes that directory at the top of `sshd_config` and sshd keeps the first value it reads, so the drop-in wins. |
| `apache2.conf` | A file in `conf-enabled` (or `a2enconf`), or `<requires_with_params>` once the apache service has a read_fact for the setting. |
| `/etc/sudoers` | A file in `/etc/sudoers.d/` (mode 0440, checked with `visudo -cf`). |
| `pg_hba.conf` | Rules appended to the postgresql service's list read_fact; the service renders them at the top of the file. PostgreSQL 15 has no include for pg_hba. |
| `postgresql.conf` | A read_fact on the service (`listen_addresses`, `port`); settings with no read_fact can go in `conf.d`. |
| `smb.conf` | A read_fact on the samba service, or an include directory. The samba service needs that work first. |
| `/etc/default/<daemon>` (tftpd-hpa, etcd) | A read_fact on the service that owns the file. |

Where the table names a service read_fact that the service doesn't have yet, add it first ("Adding a read_fact to a service").

A vulnerability that edits **its own** application's config during its own
install (Drupal's `settings.php`, Lucee's port) is ordinary module code and is
fine. If a new vulnerability finds neither an include directory nor a service
read_fact, the service needs one first: add it (next section) rather than
editing the file.

Existing modules that use the older patterns keep working. Port them only when
you are extending them or they are broken.

## Settings that several vulnerabilities need

A replace (`<input into="x">` without `append`) on a key that something else
also sets is a clash, even when the values are equal: the scenario sets it,
a scenario generator writes into it, or a second module replaces it. A clash
re-randomises the scenario, so two vulnerabilities that both replace
`listen_address` can never share a box.

So split a service's settings into two kinds:

- **Owned by one module**: a value only one module should decide (bind9's
  `allow_transfer` set by `bind9_zone_transfer`, a port a scenario picks).
  Use a replace.
- **Shared**: anything more than one vulnerability on the same service could
  need, mostly exposure and feature switches (`listen_address`,
  `listen_addresses`, `allow_create`, `enable_v2`). Make the read_fact a list,
  have each vulnerability **append** its value, and have the service render
  the most permissive value present: `'*'` or `0.0.0.0` if any entry is,
  `true` if any entry is. The default stays the safe value (`127.0.0.1`,
  `false`), so the service on its own is unchanged.

For example, once the postgresql service has a list `listen_addresses`
read_fact (bind9's `allow_transfer` is a working replace on master):

```xml
<!-- a postgres vulnerability's secgen_metadata.xml (illustrative) -->
<requires_with_params>
  <service module_path=".*/postgresql">
    <input into="listen_addresses" append="true"><value>*</value></input>
  </service>
</requires_with_params>
```

```puppet
# postgresql/manifests/config.pp (illustrative): '*' wins over any other address
$addresses = $secgen_parameters['listen_addresses']
$listen_addresses = ('*' in $addresses) ? {
  true    => '*',
  default => join(unique($addresses), ','),
}
```

## Adding a read_fact to a service

- Its `<default_input>` is what the service renders today, so a scenario that
  doesn't set it builds the same box. The exception is a default that is
  insecure only because nobody overrode a Forge default (Apache's
  `TraceEnable On`): default that to the secure value.
- Document in the description whether it is owned (replace) or shared
  (append, most permissive wins).
- The service's own `secgen_test` checks the value from its `json_inputs`,
  which now hold what the vulnerabilities set (see the test skill), so the
  same test passes on the plain service and under every vulnerability.
- Do the service change as its own commit, and build the service's own test
  scenario again: the service alone must still pass.

## Scenarios

- A vulnerability that sets the service's inputs needs nothing from the
  scenario for those inputs. Don't also set them on the service in the
  scenario: for a replaced key that is a clash. Appended keys are fine.
- List the service before the vulnerability when the scenario configures the
  service itself (`build-secgen-scenario`).
- Two vulnerabilities on one service combine when every shared setting is an
  append and their replaces don't overlap.

## Tests

- The vulnerability's `secgen_test` reads the service's final inputs with
  `get_json_inputs('<service directory>')`, for example
  `get_json_inputs('bind9')['allow_transfer']`, not its own copy.
- A vulnerability test asserts the exposure it relies on (the service answers
  from the attacker VM), not only that a value is in a file.

## Review checklist

- [ ] No in-place edit of, or class redeclaration for, a file another module renders.
- [ ] Every rendered setting goes through `<requires_with_params>`; every `into`
      key is a read_fact of the service.
- [ ] Settings other vulnerabilities may also need are appended, not replaced.
- [ ] Additive config is a file of the module's own in an included directory.
- [ ] Inputs the vulnerability used to take only to pass them on to the service
      (copies of the service's username, port, database) are gone, or forwarded
      with `<input_fact>`.
- [ ] Scenarios using the module don't also set the replaced keys on the service.
