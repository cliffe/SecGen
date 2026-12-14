require 'json'
require 'base64'
require 'duplicate'

require_relative '../helpers/scenario'

class System

  attr_accessor :name
  attr_accessor :hostname
  attr_accessor :attributes # (basebox selection)
  attr_accessor :module_selectors # (filters)
  attr_accessor :module_selections # (after resolution)
  attr_accessor :network_module_selections
  attr_accessor :num_actioned_module_conflicts
  attr_accessor :memory  # (RAM allocation for the system)
  attr_accessor :memory_cap  # (optional hard cap on RAM in MB, from the scenario)
  attr_accessor :options  # (command line options hash)
  attr_accessor :scenario_path  # (path to scenario file associated with this system)

  # Attributes for resetting retry loop
  attr_accessor :available_mods
  attr_accessor :original_datastores
  attr_accessor :original_module_selectors
  attr_accessor :original_available_modules


  # Initalizes System object
  # @param [Object] name of the system
  # @param [Object] attributes such as base box selection
  # @param [Object] module_selectors these are modules that define filters for selecting the actual modules to use
  # @param [Integer, nil] memory_cap optional hard cap on RAM in MB, from the scenario's <memory_cap>
  def initialize(name, attributes, module_selectors, scenario_file, options, memory_cap: nil)
    self.name = name
    self.attributes = attributes
    self.module_selectors = module_selectors
    self.module_selections = []
    self.network_module_selections = []
    self.num_actioned_module_conflicts = 0
    self.memory = "512"
    self.memory_cap = memory_cap
    self.options = options
    self.scenario_path = scenario_file
    set_hostname
  end

  # selects from the available modules, based on the selection filters that have been specified
  # @param [Object] available_modules all available modules (vulnerabilities, services, bases)
  # @param [Object] options command line options hash
  # @return [Object] the list of selected modules
  def resolve_module_selection(available_modules, options)
    retry_count = 0

    # duplicate original data and parameters for retries
    self.available_mods = duplicate(available_modules)
    self.original_datastores = duplicate($datastore)
    self.original_module_selectors = duplicate(module_selectors)
    self.original_available_modules = duplicate(available_mods)

    begin
      selected_modules = []
      self.num_actioned_module_conflicts = 0
      if options[:ip_ranges] && !options[:proxmoxuser]
        replace_datastore_ips(options)
      end


      # for each module specified in the scenario
      module_selectors.each do |module_filter|
        added = select_modules(module_filter.module_type, module_filter.attributes, available_mods, selected_modules, module_filter.unique_id, module_filter.write_output_variable, module_filter.write_to_module_with_id, module_filter.received_inputs, module_filter.default_inputs_literals, module_filter.write_to_datastore, module_filter.received_datastores, module_filter.write_module_path_to_datastore, module_filter.explicit_inputs, deferred_network_inputs_from_selector: module_filter.deferred_network_inputs)
        reject_duplicate_of_required_with_params(added.last, selected_modules)
        selected_modules += added
      end
      selected_modules

    rescue RuntimeError=>e
      # When the scenario fails to be resolved
      # bruteforce conflict resolution (could be more intelligent)

      Print.err 'Failed to resolve scenario.'
      if self.num_actioned_module_conflicts > 0
        Print.err "During scenario generation #{num_actioned_module_conflicts} module conflict(s) occured..."
      else
        Print.err 'No conflicts, but failed to resolve scenario -- this is a sign there is something wrong in the config (scenario / modules)'
        Print.err 'Please review the scenario -- something is wrong.'
        exit 1
      end
      if retry_count < RETRIES_LIMIT
        Print.err "Re-attempting to resolve scenario (##{retry_count + 1})..."
        sleep 1
        retry_count += 1
        # reset module_filters recieved inputs
        # We need a way to distinguish between the received inputs from values vs from generators
        self.module_selectors = duplicate(self.original_module_selectors)
        self.available_mods = duplicate(self.original_available_modules)
        # reset globals
        $datastore = duplicate(self.original_datastores)
        $datastore_iterators = {}
        retry
      else
        Print.err "Tried re-randomising #{RETRIES_LIMIT} times. Still no joy."
        Print.err 'Please review the scenario -- something is wrong.'
        exit 1
      end
    end
  end

  def resolve_network_modules(available_modules, options)
    selected_modules = []
    module_selectors.each do |module_filter|
      next unless module_filter.module_type == 'network'
      selected_modules += select_modules(
        module_filter.module_type,
        module_filter.attributes,
        duplicate(available_modules),
        selected_modules,
        module_filter.unique_id,
        module_filter.write_output_variable,
        module_filter.write_to_module_with_id,
        module_filter.received_inputs,
        module_filter.default_inputs_literals,
        module_filter.write_to_datastore,
        module_filter.received_datastores,
        module_filter.write_module_path_to_datastore,
        module_filter.explicit_inputs,
        deferred_network_inputs_from_selector: module_filter.deferred_network_inputs
      )
    end
    self.network_module_selections = selected_modules
  end

  def replace_datastore_ips(options)
    begin
      if options[:ip_ranges] and $datastore['IP_addresses'] and !$datastore['replaced_ranges']
        unused_opts_ranges = duplicate(options[:ip_ranges])
        option_range_map = {} # k = ds_range, v = opts_range
        new_ip_addresses = []

        # Iterate over the DS IPs
        $datastore['IP_addresses'].each do |ds_ip_address|
          # Split the IP into ['X.X.X', 'Y']
          split_ip = ds_ip_address.split('.')
          ds_ip_array = [split_ip[0..2].join('.'), split_ip[3]]
          ds_range = ds_ip_array[0] + '.0'
          # Check if we have encountered first 3 octets before i.e. look in option_range_map for key(ds_range)
          if option_range_map.has_key? ds_range
            # if we have, grab that value (opts_range)
            opts_range = option_range_map[ds_range]
            # replace first 3 in ds_ip with first 3 in opts_range
            split_opts_range = opts_range.split('.')
            split_opts_range[3] = ds_ip_array[1]
            new_ds_ip = split_opts_range.join('.')
            # save in $datastore['IP_addresses']
            new_ip_addresses << new_ds_ip
          else #(if we haven't seen the first 3 octets before)
            # grab the first range that we haven't used yet from unused_opts_ranges with .shift (also removes the range)
            opts_range = unused_opts_ranges.shift
            # store the range mapping in option_range_map (ds_range => opts_range)
            option_range_map[ds_range] = opts_range
            # split the opts_range and replace last octet with last octet of ds_ip_address
            split_opts_range = opts_range.split('.')
            split_opts_range[3] = ds_ip_array[1]
            new_ds_ip = split_opts_range.join('.')
            # save in $datastore['IP_addresses']
            new_ip_addresses << new_ds_ip
          end
        end
        $datastore['IP_addresses'] = new_ip_addresses
        $datastore['replaced_ranges'] = true
      end
    rescue NoMethodError
      required_ranges = []
      $datastore['IP_addresses'].each { |ip_address|
        split_range = ip_address.split('.')
        split_range[3] = 0
        required_ranges << split_range.join('.')
      }
      required_ranges.uniq!
      Print.err("Fatal: Not enough ranges were provided with --network-ranges. Provided: #{options[:ip_ranges].size} Required: #{required_ranges.uniq.size}")
      exit 1
    end
  end

  # returns a list containing a module (plus any default input modules and dependencies recursively) of the module type with the required attributes
  # modules are selected from the list of available modules and will be checked against previously selected modules for conflicts
  # raises an exception when unable to resolve and the retry limit has not been reached
  def select_modules(module_type, required_attributes, available_modules, previously_selected_modules, unique_id, write_outputs_to, write_to_module_with_id, received_inputs, default_inputs_literals, write_to_datastore, received_datastores, write_module_path_to_datastore, explicit_inputs_from_selector = [], deferred_network_inputs_from_selector: {}, forwards: [], forwarded_by: nil, forward_entry: nil)
    default_modules_to_add = []

    search_list = duplicate(available_modules)
    # shuffle order of available vulnerabilities
    search_list.shuffle!

    # remove any module that is not the type of module we are adding (vulnerabilty/service)
    if module_type != 'any'
      search_list.delete_if{|x|
        x.module_type != module_type
      }
    end

    # filter to those that satisfy the attribute filters
    # select based on selected type, access, cve...
    search_list.delete_if{|module_for_possible_exclusion|
      !module_for_possible_exclusion.matches_attributes_requirement(required_attributes)
    }
    Print.verbose "Filtered to modules matching: #{required_attributes.inspect} ~= (n=#{search_list.size})"

    # required with params (<requires_with_params>): only modules that read every key being set
    unless forwards.empty?
      matched_selector = search_list.map(&:module_path)
      search_list.delete_if{|module_for_possible_exclusion|
        !reads_all_inputs(module_for_possible_exclusion, forwards)
      }
      Print.verbose "Filtered to modules reading #{forwards.map { |f| f['into'] }.uniq.inspect} ~= (n=#{search_list.size})"
      if search_list.empty? && !matched_selector.empty?
        # an authoring error, not bad luck: re-randomising cannot fix it
        Print.err "<requires_with_params>: #{forwarded_by.printable_name} sets #{forwards.map { |f| f['into'] }.uniq.inspect} on a #{module_type} matching #{required_attributes.inspect}, but none of the matching modules reads all of those keys as read_facts: #{matched_selector.uniq.join(', ')}"
        exit 1
      end
    end

    # remove non-options due to conflicts
    search_list.delete_if{|module_for_possible_exclusion|
      check_conflicts_with_list(module_for_possible_exclusion, previously_selected_modules)
    }

    # check if modules need to be unique
    # write_module_path_to_datastore
    if write_module_path_to_datastore != nil && $datastore[write_module_path_to_datastore] != nil
      search_list.delete_if{|module_for_possible_exclusion|
        ($datastore[write_module_path_to_datastore] ||=[]).include? module_for_possible_exclusion.module_path
      }
      Print.verbose "Filtering to remove non-unique #{$datastore[write_module_path_to_datastore]} ~= (n=#{search_list.size})"
    end


    if search_list.length == 0
      raise 'failed'
      Print.err 'Could not find a matching module. Please check the scenario specification'
    else
      # use from the top of the randomised list
      selected = duplicate(search_list[0])
      Print.verbose "Selecting module: #{selected.printable_name}"

      # propagate module relationships established when the filter was created
      selected.write_output_variable = write_outputs_to
      selected.write_to_module_with_id = write_to_module_with_id
      selected.write_to_datastore = write_to_datastore
      selected.unique_id = unique_id
      selected.received_inputs = received_inputs
      selected.received_datastores = received_datastores
      selected.write_module_path_to_datastore = write_module_path_to_datastore
      selected.default_inputs_literals = selected.default_inputs_literals.merge(default_inputs_literals)
      selected.explicit_inputs = explicit_inputs_from_selector
      selected.deferred_network_inputs = deferred_network_inputs_from_selector

      # add module path to write_module_path_to_datastore
      if selected.write_module_path_to_datastore != nil && selected.write_module_path_to_datastore != ''
        Print.verbose "Adding module_path to datastore (#{selected.write_module_path_to_datastore}) to ensure same module not selected multiple times"
        ($datastore[selected.write_module_path_to_datastore]||=[]).push selected.module_path

      end

      # feed in input from any received datastores
      if selected.received_datastores != {} and $datastore != {}
        Print.verbose "Receiving datastores: #{selected.received_datastores}"
        selected.received_datastores.each do |input_into, datastore_list|
          datastore_list.each do |datastore_variablename_and_access_type|
            datastore_access = datastore_variablename_and_access_type['access']
            datastore_variablename = datastore_variablename_and_access_type['variablename']
            datastore_retrieved = []
            begin
              if datastore_access == 'first'
                datastore_retrieved = [$datastore[datastore_variablename].first]
              elsif datastore_access == 'next'
                last_accessed = $datastore_iterators[datastore_variablename]
                # first use? start at beginning
                if last_accessed == nil
                  index_to_access = 0
                else
                  index_to_access = last_accessed + 1
                end
                $datastore_iterators[datastore_variablename] = index_to_access
                datastore_retrieved = [$datastore[datastore_variablename][index_to_access]]
              elsif datastore_access == 'previous'
                last_accessed = $datastore_iterators[datastore_variablename]
                # first use? start at end
                if last_accessed == nil
                  index_to_access = $datastore[datastore_variablename].size - 1
                else
                  index_to_access = last_accessed - 1
                end
                $datastore_iterators[datastore_variablename] = index_to_access
                datastore_retrieved = [$datastore[datastore_variablename][index_to_access]]
              elsif datastore_access.to_s == datastore_access.to_i.to_s
                # Test for a valid element key (integer)
                index_to_access = datastore_access.to_i
                $datastore_iterators[datastore_variablename] = index_to_access
                datastore_retrieved = [$datastore[datastore_variablename][index_to_access]]
              elsif datastore_access == "all"
                datastore_retrieved = $datastore[datastore_variablename]
              else
                Print.err "Error: invalid access value (#{datastore_access})"
                raise 'failed'
              end
            rescue NoMethodError, SyntaxError => err
              Print.err "Error accessing element (#{datastore_access}) from datastore (#{datastore_variablename}): #{err}"
              raise 'failed'
            end
            if datastore_retrieved && datastore_retrieved != [nil]
              # separate out the data if there's a 'access_json' call
              datastore_access_json = datastore_variablename_and_access_type['access_json']

              if datastore_access_json.size > 0
                # use first element when selecting access_json unless access="" is specified
                if datastore_access == 'all'
                  datastore_access = 0
                  Print.verbose "No element specified, e.g. access=\"0\", for access_json=\"#{datastore_access_json}\": using (0)"
                end

                # parse the datastore
                parsed_datastore_element = JSON.parse(datastore_retrieved.first)

                # Sanitise with whitelist of used characters: ' [ ]
                access_json = datastore_access_json.gsub(/[^A-Za-z0-9\[\]'_]/, '')

                # get data from access_json string
                begin
                  json_accessed_data = eval("parsed_datastore_element#{access_json}")
                rescue NoMethodError, SyntaxError => err
                  Print.err "Error fetching access_json (#{access_json}) from datastore (#{datastore_variablename}): #{err}"
                  raise 'failed'
                end
                # convert hashes back to json
                if json_accessed_data.is_a? Hash
                  datastore_retrieved = json_accessed_data.to_json
                elsif json_accessed_data.is_a? Array
                  datastore_retrieved = []
                  json_accessed_data.each do |data_element|
                    if data_element.is_a? Hash
                      data_element = data_element.to_json
                    end
                    datastore_retrieved << data_element
                  end
                else
                  datastore_retrieved = json_accessed_data
                end
              end
              (received_inputs[input_into] ||=[]).push(*datastore_retrieved)
              Print.verbose "Adding (#{datastore_access}) #{datastore_variablename} to #{input_into}: #{datastore_retrieved}"
            else
              Print.err "Error: can't add no data. Feeding #{datastore_retrieved} into #{input_into}"
              Print.err "Check the scenario, not enough data is generated for this datastore (#{datastore_variablename}) to access this index (#{datastore_access})"
              raise 'failed'
            end
          end
        end
      end

      # inputs set by the module that requires this one (<requires_with_params>): replaced keys
      # are set before defaults, so the defaults for these keys are not used
      appended_forwards, replaced_forwards = forwards.partition { |f| f['append'] }
      replaced_forwards.each do |forward|
        record_forward(selected, forward, forwarded_by, forward_entry, previously_selected_modules)
      end

      # if no input received from the scenario, apply default input values/modules
      default_modules_to_add += select_default_modules(selected, available_modules, previously_selected_modules + [selected])

      # feed in the input from any previous module's output
      (previously_selected_modules + default_modules_to_add).each do |previous_module|
        # if previous_module.write_to_module_with_id == unique_id && previous_module.write_output_variable && !variables_received_from_scenario.include?(previous_module.write_output_variable)
        if previous_module.write_to_module_with_id == selected.unique_id && previous_module.write_output_variable
          (selected.received_inputs[previous_module.write_output_variable] ||=[]).push(*previous_module.output)
        end
      end

      # inputs appended to by the module that requires this one (<requires_with_params>)
      appended_forwards.each do |forward|
        record_forward(selected, forward, forwarded_by, forward_entry, previously_selected_modules)
      end

      # pre-calculate any secgen_local/local.rb outputs
      if selected.local_calc_file
        Print.verbose 'Module includes local calculation of output. Processing...'
        # build arguments
        args_string = "--b64 " # Sets the flag for decoding base64
        selected.received_inputs.each do |input_key, input_values|
          puts input_values.inspect
          input_values.each do |input_element|
            if input_key == ''
              Print.warn "Warning: output values not directed to module input"
            else
              args_string += "--#{input_key}=#{Base64.strict_encode64(input_element)} "
            end
          end
        end
        # execute calculation script and format output to an array of Base64 strings
        Print.verbose "Running: ruby #{selected.local_calc_file} #{args_string[0..200]} ..."
        command = "bundle exec ruby #{selected.local_calc_file}"
        stdout, stderr, status = Open3.capture3(command, :stdin_data => args_string)
        puts stderr
        outputs = stdout.chomp

        # stop if any generators/encoders fail to execute
        unless status == 0
          Print.err "Module failed to run (#{command})"
          # TODO: this works, but subsequent attempts at resolving the scenario always fail ("Error can't add no data...")
          raise 'failed'
        end
        output_array = outputs.split("\n")
        selected.output = output_array.map { |o| (Base64.strict_decode64 o).force_encoding('UTF-8') }
      end

      # store the output of the module into a datastore, if specified
      if selected.write_to_datastore && selected.write_to_datastore.size != 0
        ($datastore[selected.write_to_datastore] ||=[]).push(*selected.output)
        Print.verbose "Storing into datastore: #{selected.write_to_datastore} = #{$datastore[selected.write_to_datastore].to_s}"
      end

      # add any modules that the selected module requires
      dependencies = select_required_modules(selected, available_modules, previously_selected_modules + default_modules_to_add + [selected])
    end

    selected_modules = dependencies + default_modules_to_add + [selected]

    Print.std "Module added: #{selected.printable_name}"

    selected_modules
  end

  def select_default_modules(selected, available_modules, previously_selected_modules)
    default_modules_to_add = []

    # detect incoming input from any previous module's output, and record the keys that will be written to
    receives_module_input_into = []
    (previously_selected_modules + default_modules_to_add).each do |previous_module|
      # TODO: track down why we sometimes get an empty "" in previous_module.write_output_variable
      if previous_module.write_to_module_with_id == selected.unique_id && previous_module.write_output_variable && previous_module.write_output_variable != ''
        receives_module_input_into.push previous_module.write_output_variable
      end
    end

    # identify which keys/variables are set via default values (to consider use of defaults)
    default_keys = selected.default_inputs_literals.keys | selected.default_inputs_selectors.keys | receives_module_input_into

    # check whether each defaults should be used
    # for each variable with a default
    default_keys.each do |default_key|
      # if there are no inputs generated by the scenario
      unless selected.received_inputs.has_key? default_key or receives_module_input_into.include? default_key
        Print.verbose "Using defaults for #{default_key}"
        # apply literal values
        if selected.default_inputs_literals.has_key? default_key
          Print.verbose "Using default literal input #{selected.default_inputs_literals[default_key]}"
          (selected.received_inputs[default_key] ||=[]).concat selected.default_inputs_literals[default_key]
        end

        # apply modules
        if selected.default_inputs_selectors.has_key? default_key
          Print.verbose "Using default module input #{selected.default_inputs_selectors[default_key].inspect}"

          default_module_selectors_to_add = selected.default_inputs_selectors[default_key]

          default_module_selectors_to_add.each do |module_to_add|
            # calculate new names for these module instances...
            def_write_to = module_to_add.write_to_module_with_id
            def_unique_id = module_to_add.unique_id
            # write to this module?
            if /^.*defaultinput$/ =~ def_write_to
              def_write_to = selected.unique_id
            end
            # nested default?
            if /^.*defaultinput/ =~ def_write_to
              def_write_to = def_write_to.gsub(/^.*defaultinput/, selected.unique_id)
            end
            if /^.*defaultinput/ =~ def_unique_id
              def_unique_id = def_unique_id.gsub(/^.*defaultinput/, selected.unique_id)
            end

            added = select_modules(module_to_add.module_type, module_to_add.attributes, available_modules, previously_selected_modules + default_modules_to_add, def_unique_id, module_to_add.write_output_variable, def_write_to, module_to_add.received_inputs, module_to_add.default_inputs_literals, module_to_add.write_to_datastore, module_to_add.received_datastores, module_to_add.write_module_path_to_datastore)
            # a module's own default, not something the scenario asked for (see record_forward)
            added.each { |m| m.selected_as_default_input = true }
            default_modules_to_add.concat added
          end
        end
      else
        Print.verbose "Scenario includes input for #{default_key} (not using default values)"
      end
    end
    default_modules_to_add
  end

  def check_conflicts_with_list(module_for_possible_exclusion, selected_modules)
    found_conflict = false
    selected_modules.each do |prev_selected|
      if module_for_possible_exclusion.conflicts_with(prev_selected) ||
          prev_selected.conflicts_with(module_for_possible_exclusion)
        Print.verbose "Excluding incompatible module: #{module_for_possible_exclusion.module_path} (conflicts with #{prev_selected.module_path})"
        self.num_actioned_module_conflicts += 1
        found_conflict = true
      end
    end
    found_conflict
  end

  # for a single dependency
  # returns a module that satisfies the requirement from a list of modules provided
  # returns nil when the requirement cannot be satisfied
  def resolve_dependency(required, provided_modules)
    provided_modules.each do |possibly_add|
      if possibly_add.matches_attributes_requirement(required)
        return possibly_add
      end
    end
    # couldn't satisfy requirement!
    return nil
  end

  # returns a list of modules that satisfies all dependencies for the given module
  # returns an empty list if there are no requirements
  def select_required_modules(required_by, available_modules, selected_modules)
    modules_to_add = []
    if required_by.requires.size > 0
      Print.verbose "Resolving dependencies for #{required_by.printable_name}"
    end

    resolved_dependencies = []
    required_by.requires.each_with_index do |required, index|
      Print.verbose "Resolving dependency: #{required.inspect}"
      params = required_by.requires_params[index]
      unless params.nil?
        # <requires_with_params>
        resolved_dependencies[index], added = select_required_module_with_params(required_by, required, params, index, available_modules, modules_to_add + selected_modules)
        modules_to_add += added
        next
      end
      # checking whether dependency is satisfied by previously selected modules
      existing = resolve_dependency(required, selected_modules)
      if existing != nil
        Print.verbose "Dependency satisfied by previously selected module: #{existing.printable_name}"
      else
        Print.verbose 'Adding required modules...'
        modules_to_add += select_modules('any', required, available_modules, modules_to_add + selected_modules, '', '', '', {}, {}, {}, {}, '')
      end
    end
    required_by.resolved_dependencies = resolved_dependencies
    modules_to_add
  end

  # a scenario that lists a service after a vulnerability that already required it with params
  # would get two copies of the service with different inputs, and which one Puppet applies is not
  # defined; stop, since the fix (list the service first) is known
  def reject_duplicate_of_required_with_params(selected, previously_selected_modules)
    return unless %w[service utility].include?(selected.module_type)
    earlier = previously_selected_modules.find { |m| m.module_path == selected.module_path && !m.forwarded_inputs.empty? }
    return unless earlier
    sources = earlier.forwarded_inputs.values.flat_map { |r| r['contributions'].map { |c| c['source'] } }.uniq.join(', ')
    Print.err "#{selected.printable_name} is listed in the scenario after #{sources}, which already required it with <requires_with_params>, so it would be selected twice. List the #{selected.module_type} before the module that requires it."
    exit 1
  end

  # --- <requires_with_params> (see README-Modules-Metadata.md) ---
  #
  # A module can require a service/utility and set some of its inputs, from literal values or
  # from its own read_facts. A replace (default) sets the key; append="true" adds to the values
  # the required module would otherwise have. Replacing a key that the scenario sets (a value,
  # datastore, network_ip or generator), or that another requirement already replaces, is a
  # clash: it counts as a module conflict, so the scenario is re-randomised (like any other
  # conflict). A key filled by the module's own default (literal or generator) is just replaced.
  #
  # Each contribution is keyed by the requiring module and the index of its requirement, so one
  # module can have several <requires_with_params> entries that resolve to the same module.

  # resolves one <requires_with_params> entry; returns [the required module, modules added]
  def select_required_module_with_params(required_by, required, params, entry, available_modules, selected_modules)
    forwards = forwards_for(required_by, params)
    existing = selected_modules.find { |candidate|
      !candidate.equal?(required_by) && candidate.module_type == params['module_type'] &&
        candidate.matches_attributes_requirement(required) && reads_all_inputs(candidate, forwards)
    }
    if existing
      Print.verbose "Dependency satisfied by previously selected module: #{existing.printable_name} (setting #{forwards.map { |f| f['into'] }.uniq.inspect})"
      reforward(existing, forwards, required_by, entry, selected_modules)
      [existing, []]
    else
      Print.verbose "Adding required #{params['module_type']} (setting #{forwards.map { |f| f['into'] }.uniq.inspect})..."
      added = select_modules(params['module_type'], required, available_modules, selected_modules, '', '', '', {}, {}, {}, {}, '',
                             forwards: forwards, forwarded_by: required_by, forward_entry: entry)
      [added.last, added]
    end
  end

  # the values one <requires_with_params> entry sets, from the source module's current inputs
  # [{'into', 'append', 'values'}]; an input whose input_facts are all unset is skipped
  def forwards_for(source, params)
    params['inputs'].map { |input|
      values = []
      found = false
      input['sources'].each do |kind, text|
        if kind == :value
          values.push(text.to_s)
          found = true
        elsif source.received_inputs.has_key?(text)
          values.concat(source.received_inputs[text].map(&:dup))
          found = true
        end
      end
      found ? { 'into' => input['into'], 'append' => input['append'], 'values' => values } : nil
    }.compact
  end

  def reads_all_inputs(candidate, forwards)
    read_facts = candidate.attributes['read_fact'] || []
    forwards.all? { |f| read_facts.include?(f['into']) }
  end

  # why replacing into on target clashes with something else that sets it, or nil
  def forward_clash_reason(target, into, source, entry, all_modules)
    if target.explicit_inputs.include?(into) || target.deferred_network_inputs.has_key?(into)
      return 'the scenario sets it'
    end
    # a generator the scenario nests in the target's <input>; the target's own default
    # generators also write to it, but those are just replaced
    if target.unique_id.to_s != '' && all_modules.any? { |m| !m.selected_as_default_input && m.write_to_module_with_id == target.unique_id && m.write_output_variable == into }
      return 'a scenario generator writes into it'
    end
    other = target.forwarded_inputs[into]['contributions'].find { |c| !c['append'] && !same_entry?(c, source, entry) }
    "#{other['source']} also replaces it" if other
  end

  def same_entry?(contribution, source, entry)
    contribution['source_id'] == source.object_id && contribution['entry'] == entry
  end

  # records one forwarded input on target and recalculates that key
  def record_forward(target, forward, source, entry, all_modules)
    into = forward['into']
    target.forwarded_inputs[into] ||= { 'base' => (target.received_inputs[into] || []).dup, 'contributions' => [] }
    unless forward['append']
      clash = forward_clash_reason(target, into, source, entry, all_modules)
      if clash
        Print.err "Clash: #{source.printable_name} sets '#{into}' on #{target.printable_name} (<requires_with_params>), but #{clash}"
        self.num_actioned_module_conflicts += 1
        raise 'failed'
      end
    end
    target.forwarded_inputs[into]['contributions'].push('source' => source.printable_name, 'source_id' => source.object_id, 'entry' => entry,
                                                         'append' => forward['append'], 'values' => forward['values'])
    recalculate_forwarded_input(target, into)
  end

  def recalculate_forwarded_input(target, into)
    record = target.forwarded_inputs[into]
    replace = record['contributions'].find { |c| !c['append'] }
    value = (replace ? replace['values'] : record['base']).dup
    record['contributions'].each { |c| value.concat(c['values']) if c['append'] }
    target.received_inputs[into] = value
  end

  # sets inputs on a module that has already been selected (and has resolved its own requires),
  # replacing anything this entry of source forwarded to it before; when that changes a value the
  # target itself forwards, passes the change on down the chain
  def reforward(target, forwards, source, entry, all_modules, depth = 0)
    if depth > 50
      Print.err "<requires_with_params>: chain too deep (a cycle?) at #{target.printable_name}"
      exit 1
    end
    if target.local_calc_file
      # only generators and encoders have secgen_local/local.rb today; kept so a utility that
      # gains one fails clearly rather than ignoring the new inputs
      Print.err "<requires_with_params>: #{source.printable_name} sets inputs on #{target.printable_name}, which has already calculated its output (secgen_local/local.rb); list the module that requires it first"
      exit 1
    end
    before = duplicate(target.received_inputs)
    touched = []
    target.forwarded_inputs.each do |into, record|
      touched.push(into) if record['contributions'].reject! { |c| same_entry?(c, source, entry) }
    end
    forwards.each do |forward|
      record_forward(target, forward, source, entry, all_modules)
    end
    touched.each { |into| recalculate_forwarded_input(target, into) }

    changed = target.received_inputs.keys.select { |key| target.received_inputs[key] != before[key] }
    # resolved_dependencies is nil until the target's own requires have been resolved
    return if changed.empty? || target.resolved_dependencies.nil?
    target.requires_params.each_with_index do |params, index|
      next if params.nil? || target.resolved_dependencies[index].nil?
      uses_changed = params['inputs'].any? { |input| input['sources'].any? { |kind, text| kind == :input_fact && changed.include?(text) } }
      next unless uses_changed
      reforward(target.resolved_dependencies[index], forwards_for(target, params), target, index, all_modules, depth + 1)
    end
  end
  # --- end <requires_with_params> ---

  def has_module(module_name)
    has_module = false
    module_selections.each do |mod|
      if mod.module_path_end == module_name
        has_module = true
      end
    end
    has_module
  end

  def get_module(module_name)
    selected_module = nil
    module_selections.each do |mod|
      if mod.module_path_end == module_name
        selected_module = mod
      end
    end
    selected_module
  end

  def set_options(opts)
    self.options = opts if opts != nil and self.options == {}
  end

  def set_hostname
    self.hostname = ScenarioHelper.get_hostname(self.options, self.scenario_path, self.name)
  end

  def get_hostname
    set_hostname
    self.hostname
  end
end
