require_relative '../../../../../lib/post_provision_test'
require 'shellwords'

class Bind9ZoneTransferTest < PostProvisionTest
  def initialize
    self.module_name = 'bind9_zone_transfer'
    self.module_path = get_module_path(__FILE__)
    super
  end

  # This module sets up the bind9 service through <requires_with_params>: it makes the zone
  # transferable to anyone (allow_transfer 'any') and appends its own dns_records to the
  # zone. So the zone itself (domain, ns_hostname, serial, the full record list) is read
  # from bind9's inputs, and the records this module leaked from its own.
  #
  # Inputs and how each is covered:
  #   dns_records (own)       - each A/AAAA host and the TXT flag must appear in the AXFR
  #                             and in bind9's final record list.
  #   bind9 domain            - the zone the AXFR targets; declared and valid.
  #   bind9 ns_hostname/serial- checked in the SOA.
  #   bind9 allow_transfer    - must be 'any' (set by this module); checked in
  #                             named.conf.local and proven by the AXFR.
  #   bind9 dns_records       - every record of the zone resolves.
  def test_module
    super
    bind9          = get_json_inputs('bind9')
    domain         = bind9['domain']&.first
    ns_hostname    = bind9['ns_hostname']&.first
    serial         = bind9['serial']&.first
    allow_transfer = bind9['allow_transfer']&.first
    zone_records   = bind9['dns_records'] || []
    own_records    = self.json_inputs['dns_records'] || []

    own = parse_records(own_records)
    leaked_hosts = own.select { |_, t, _, _| %w[A AAAA].include?(t) }.map { |h, _, _, _| h }
    flag_values  = own.select { |_, t, v, _| t == 'TXT' && v =~ /flag\{.*\}/ }.map { |_, _, v, _| v }

    tier(1) do
      test_local_command('bind9 installed?', 'dpkg -l bind9 | grep -E "^ii"', 'bind9')
      test_local_command('named config is valid', 'named-checkconf && echo conf-ok', 'conf-ok')
      fail_check('bind9 inputs found', 'no json_inputs for the bind9 service on this system') if bind9.empty?
      # requires_with_params reached the service: its inputs carry this module's settings
      check_true("bind9 allow_transfer is 'any' (set by this module)", allow_transfer == 'any', "got #{allow_transfer.inspect}")
      own_records.each do |record|
        check_true("bind9 zone includes #{record.split('|').first(2).join(' ')}", zone_records.include?(record), 'record missing from bind9 dns_records')
      end
      if domain
        test_local_command("zone #{domain} declared", 'cat /etc/bind/named.conf.local', "zone \"#{domain}\"")
        test_local_command("zone #{domain} is valid", "named-checkzone #{domain.shellescape} /etc/bind/db.#{domain.shellescape}", 'OK')
        test_local_command('allow-transfer { any; } in named.conf.local', 'cat /etc/bind/named.conf.local', 'allow-transfer { any; }')
      end
    end

    tier(2) do
      test_local_command('named running?', 'ps -ef | grep "[n]amed"', 'named')
      test_service_up(port: 53)

      if domain
        soa = "dig +short @127.0.0.1 #{domain.shellescape} SOA"
        test_local_command("#{domain} SOA names #{ns_hostname}", soa, "#{ns_hostname}.") if ns_hostname
        test_local_command("#{domain} SOA serial #{serial}", soa, serial) if serial

        # the vulnerability: an unrestricted AXFR hands the whole zone to anyone
        axfr = "dig axfr @127.0.0.1 #{domain.shellescape}"
        test_local_command('unrestricted zone transfer allowed', "#{axfr} | grep -E 'XFR size|Transfer failed'", 'XFR size')
        leaked_hosts.each do |host|
          fqdn = host == '@' ? domain : "#{host}.#{domain}"
          test_local_command("AXFR leaks host #{fqdn}", axfr, fqdn)
        end
        flag_values.each do |flag|
          test_local_command('AXFR leaks the TXT flag', axfr, flag)
        end
      end
    end

    # every record in the zone resolves over a normal query
    parse_records(zone_records).each do |hostname, type, value, priority|
      next unless domain
      fqdn = hostname == '@' ? domain : "#{hostname}.#{domain}"
      expected = case type
                 when 'A', 'AAAA', 'TXT' then value
                 when 'MX' then "#{priority || '10'} #{value}."
                 when 'CNAME', 'NS', 'PTR' then "#{value}."
                 end
      next if expected.nil?
      tier(2) { test_local_command("#{fqdn} #{type} resolves", "dig +short @127.0.0.1 #{fqdn.shellescape} #{type}", expected) }
    end

    # TODO tier 3 (exploit): wire up test_msf_exploit with auxiliary/gather/enum_dns
  end

  def check_true(name, ok, detail)
    ok ? pass_check(name) : fail_check(name, detail)
  end

  # dns_record strings: "hostname|type|value[|priority]", or the legacy "hostname=ip"
  def parse_records(records)
    records.map { |record|
      if record.include?('|')
        hostname, type, value, priority = record.split('|')
        [hostname, type&.upcase, value, priority]
      else
        hostname, value = record.split('=')
        [hostname, 'A', value, nil]
      end
    }.reject { |h, t, v, _| h.nil? || t.nil? || v.nil? }
  end
end

Bind9ZoneTransferTest.new.run
