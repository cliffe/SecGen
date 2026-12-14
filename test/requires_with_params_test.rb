# Unit tests for the <requires_with_params> resolver in lib/objects/system.rb.
#
# They build Module objects by hand (no module directories, no VMs) and run
# System#resolve_module_selection on them, so they cover the cases no real module
# exercises yet: a replaced key whose default is a generator, two entries from one
# module onto the same service, clashes, and what scenario.xml writes for a replay.
#
# Run from the SecGen root:  bundle exec ruby test/requires_with_params_test.rb

require 'minitest/autorun'
require 'nokogiri'
require_relative '../lib/helpers/print'
require_relative '../lib/objects/module'
require_relative '../lib/objects/system'
require_relative '../lib/output/xml_scenario_generator'

class RequiresWithParamsTest < Minitest::Test
  SVC = 'modules/services/unix/test/svc'.freeze

  def setup
    $datastore = {}
    $datastore_iterators = {}
  end

  # --- builders ---

  def mod(type, path, read_facts = [])
    m = Module.new(type)
    m.module_path = path
    m.attributes = { 'module_path' => [path], 'name' => [File.basename(path)], 'read_fact' => read_facts }
    m
  end

  # a service reading a, b, c and d: a defaults to a generator's output, b and c to literals
  def available
    gen = mod('generator', 'modules/generators/test/gen')
    svc = mod('service', SVC, %w[a b c d])
    svc.default_inputs_literals = { 'b' => ['bdef'], 'c' => ['cdef'] }
    default_gen = Module.new('generator')
    default_gen.unique_id = 'adefaultinput'
    default_gen.write_output_variable = 'a'
    default_gen.write_to_module_with_id = 'servicedefaultinput'
    default_gen.attributes = { 'module_path' => ['.*/gen'] }
    svc.default_inputs_selectors = { 'a' => [default_gen] }
    [gen, svc]
  end

  # a vulnerability with one <requires_with_params> entry per element of entries;
  # each entry is a list of [into, append, value]
  def vuln(name, *entries)
    v = mod('vulnerability', "modules/vulnerabilities/unix/test/#{name}")
    entries.each do |inputs|
      v.requires.push('module_path' => ['.*/svc'])
      v.requires_params.push('module_type' => 'service',
                             'inputs' => inputs.map { |into, append, value| { 'into' => into, 'append' => append, 'sources' => [[:value, value]] } })
    end
    v
  end

  def selector(type, path_re, uid, explicit = {})
    s = Module.new(type)
    s.unique_id = uid
    s.attributes = { 'module_path' => [path_re] }
    explicit.each do |key, values|
      s.received_inputs[key] = values
      s.explicit_inputs << key
    end
    s
  end

  def resolve(modules, selectors)
    system = System.new('test', {}, selectors, 'test.xml', {})
    system.define_singleton_method(:sleep) { |*| }
    selected = nil
    _, err = capture_io do
      selected = system.resolve_module_selection(modules, {})
    rescue SystemExit
      selected = :exited
    end
    flunk "resolution stopped:\n#{err}" if selected == :exited
    system.module_selections = selected
    [system, selected]
  end

  def service_in(selected)
    services = selected.select { |m| m.module_path == SVC }
    assert_equal 1, services.size, 'expected exactly one copy of the service'
    services.first
  end

  # resolution must stop (exit 1) with a message matching message on stderr
  def assert_fails(modules, selectors, message)
    system = System.new('test', {}, selectors, 'test.xml', {})
    system.define_singleton_method(:sleep) { |*| }
    _, err = capture_io do
      assert_raises(SystemExit) { system.resolve_module_selection(modules, {}) }
    end
    assert_match(message, err)
  end

  def scenario_xml(system)
    Nokogiri::XML(XmlScenarioGenerator.new([system], 'test.xml', 'now').output).remove_namespaces!
  end

  def written_inputs(doc)
    doc.xpath('//service/input').map { |i| [i['into'], i.xpath('value').map(&:text)] }.to_h
  end

  # --- replace and append ---

  def test_replace_skips_the_default_and_append_adds_to_it
    v = vuln('v', [['b', false, 'B'], ['c', true, 'C']])
    _, selected = resolve(available + [v], [selector('vulnerability', '.*/v', 'v')])
    svc = service_in(selected)
    assert_equal ['B'], svc.received_inputs['b']
    assert_equal %w[cdef C], svc.received_inputs['c']
  end

  def test_replace_and_appends_from_several_modules
    v1 = vuln('v1', [['b', false, 'B1'], ['c', true, 'C1']])
    v2 = vuln('v2', [['b', true, 'B2'], ['c', true, 'C2']])
    _, selected = resolve(available + [v1, v2], [selector('vulnerability', '.*/v1', 'v1'), selector('vulnerability', '.*/v2', 'v2')])
    svc = service_in(selected)
    assert_equal %w[B1 B2], svc.received_inputs['b']
    assert_equal %w[cdef C1 C2], svc.received_inputs['c']
  end

  # review finding 2: entries were keyed by module only, so the second wiped the first
  def test_two_entries_from_one_module_onto_one_service_both_apply
    v = vuln('v', [['b', false, 'B']], [['c', false, 'C']])
    _, selected = resolve(available + [v], [selector('vulnerability', '.*/v', 'v')])
    svc = service_in(selected)
    assert_equal ['B'], svc.received_inputs['b']
    assert_equal ['C'], svc.received_inputs['c']
  end

  def test_two_entries_from_one_module_replacing_one_key_clash
    v = vuln('v', [['b', false, 'B']], [['b', false, 'B2']])
    assert_fails(available + [v], [selector('vulnerability', '.*/v', 'v')], /also replaces it/)
  end

  # --- service listed in the scenario ---

  def test_service_listed_first_takes_the_inputs
    v = vuln('v', [['b', false, 'B'], ['c', true, 'C']])
    _, selected = resolve(available + [v], [selector('service', '.*/svc', 'svc'), selector('vulnerability', '.*/v', 'v')])
    svc = service_in(selected)
    assert_equal ['B'], svc.received_inputs['b']
    assert_equal %w[cdef C], svc.received_inputs['c']
  end

  # review finding 1: the service's own default generator counted as a scenario generator
  def test_replacing_a_key_with_a_default_generator_on_a_listed_service
    v = vuln('v', [['a', false, 'A']])
    _, selected = resolve(available + [v], [selector('service', '.*/svc', 'svc'), selector('vulnerability', '.*/v', 'v')])
    assert_equal ['A'], service_in(selected).received_inputs['a']
  end

  # review finding 3: listed after, the service was selected twice with different inputs
  def test_service_listed_after_the_vulnerability_fails
    v = vuln('v', [['b', false, 'B']])
    assert_fails(available + [v], [selector('vulnerability', '.*/v', 'v'), selector('service', '.*/svc', 'svc')],
                 /List the service before the module that requires it/)
  end

  # --- clashes with the scenario ---

  def test_replacing_a_key_the_scenario_sets_clashes
    v = vuln('v', [['b', false, 'B']])
    assert_fails(available + [v], [selector('service', '.*/svc', 'svc', 'b' => ['SCEN']), selector('vulnerability', '.*/v', 'v')],
                 /the scenario sets it/)
  end

  def test_appending_to_a_key_the_scenario_sets_is_allowed
    v = vuln('v', [['b', true, 'B']])
    _, selected = resolve(available + [v], [selector('service', '.*/svc', 'svc', 'b' => ['SCEN']), selector('vulnerability', '.*/v', 'v')])
    assert_equal %w[SCEN B], service_in(selected).received_inputs['b']
  end

  # review finding 6: a <network_ip> input is set by the scenario too
  def test_replacing_a_network_ip_key_clashes
    v = vuln('v', [['d', false, '10.0.0.1']])
    svc_selector = selector('service', '.*/svc', 'svc')
    svc_selector.deferred_network_inputs['d'] = [{ system: 'other', vlan: 1 }]
    assert_fails(available + [v], [svc_selector, selector('vulnerability', '.*/v', 'v')], /the scenario sets it/)
  end

  def test_replacing_a_key_a_scenario_generator_writes_clashes
    v = vuln('v', [['a', false, 'A']])
    scenario_gen = selector('generator', '.*/gen', 'gen')
    scenario_gen.write_to_module_with_id = 'svc'
    scenario_gen.write_output_variable = 'a'
    assert_fails(available + [v], [scenario_gen, selector('service', '.*/svc', 'svc'), selector('vulnerability', '.*/v', 'v')],
                 /a scenario generator writes into it/)
  end

  # review finding 5: a key the service does not read gave a generic error
  def test_a_key_the_service_does_not_read_names_the_key
    v = vuln('v', [['zzz', false, 'Z']])
    assert_fails(available + [v], [selector('vulnerability', '.*/v', 'v')], /sets \["zzz"\].*#{Regexp.escape(SVC)}/)
  end

  # --- scenario.xml for a replay ---

  def test_scenario_xml_leaves_out_replaced_keys_and_writes_appends_from_their_base
    v = vuln('v', [['a', false, 'A'], ['b', false, 'B'], ['c', true, 'C']])
    system, = resolve(available + [v], [selector('vulnerability', '.*/v', 'v')])
    inputs = written_inputs(scenario_xml(system))
    refute inputs.key?('a')
    refute inputs.key?('b')
    assert_equal ['cdef'], inputs['c']
  end

  # the replay of the scenario above: the service is listed first with c = cdef
  def test_replay_gives_the_same_inputs
    v = vuln('v', [['a', false, 'A'], ['b', false, 'B'], ['c', true, 'C']])
    _, first = resolve(available + [v], [selector('vulnerability', '.*/v', 'v')])
    _, replay = resolve(available + [v], [selector('service', '.*/svc', 'svc', 'c' => ['cdef']), selector('vulnerability', '.*/v', 'v')])
    %w[a b c].each do |key|
      assert_equal service_in(first).received_inputs[key], service_in(replay).received_inputs[key], "input #{key}"
    end
  end
end
