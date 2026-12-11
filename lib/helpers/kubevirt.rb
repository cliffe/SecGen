require 'erb'
require 'json'

require_relative 'constants'
require_relative 'print'
require_relative 'network'
require_relative 'kubevirt_connection'
require_relative 'kubevirt_golden'

# The KubeVirt provider.
#
# Like the other providers, the build is Vagrant's: the generated Vagrantfile configures each
# system for the vagrant-kubevirt plugin (a fork maintained for SecGen, see README-KubeVirt.md),
# which creates the VirtualMachine (its root disk a CDI clone of the base's golden image),
# reaches the guest with `virtctl port-forward --stdio` as its SSH proxy, runs the puppet
# provisioners, and on destroy deletes the VM, its disk and the lab networks no VM uses any
# more. Each scenario <network> is an ordinary `private_network`, which the plugin turns into a
# Kube-OVN logical switch (or a node-local bridge) of the lab's own.
#
# What stays here is what Vagrant has no notion of: the golden images (fetched into the golden
# namespace from the bases' boxes), the lab namespace with its quota and clone access, the
# size each clone needs, and the plugin settings written into the Vagrantfile.
#
# What a lab VM may reach (egress, other namespaces) is the cluster's policy, not SecGen's: every
# lab VM's launcher pod carries secgen.io/lab-vm=true, secgen.io/lab=<namespace> and
# secgen.io/phase=provisioning|ready for a NetworkPolicy to select.
class KubeVirtFunctions
  # Raised when the lab cannot be built. secgen.rb turns it into a user-facing error.
  class BuildError < StandardError; end

  # No default: unless --kubevirt-storage-class names one, the clones use the cluster's
  # default StorageClass.
  DEFAULT_STORAGE_CLASS = nil
  DEFAULT_GOLDEN_NAMESPACE = 'secgen-bases'
  DEFAULT_CPUS = '2'

  # Resolver handed to lab guests. A masquerade guest can reach neither the cluster's DNS
  # nor (with dnsPolicy Default) the node's resolver, so guests are always given an explicit
  # nameserver. Override with --kubevirt-dns.
  DEFAULT_DNS_NAMESERVERS = ['1.1.1.1'].freeze

  # A CDI cross-namespace clone is rejected with this wording when the lab namespace's
  # service accounts cannot read the golden image's namespace.
  CLONE_PERMISSION_ERROR = 'insufficient permissions in clone source namespace'

  NAMESPACE_QUOTA_TEMPLATE = "#{ROOT_DIR}/lib/templates/kubevirt_namespace_quota.yaml.erb"
  CLONE_RBAC_TEMPLATE = "#{ROOT_DIR}/lib/templates/kubevirt_clone_rbac.yaml.erb"

  TEST_CONTEXT_FILE = 'kubevirt_test_context.json'

  # Labels on every lab VM's virt-launcher pod (see the class comment). The phase label is
  # 'provisioning' until the plugin has run the provisioners, then 'ready'.
  LAB_VM_LABEL = 'secgen.io/lab-vm'
  LAB_ID_LABEL = 'secgen.io/lab'
  LAB_PHASE_LABEL = 'secgen.io/phase'
  LAB_PHASE_PROVISIONING = 'provisioning'
  LAB_PHASE_READY = 'ready'

  # 'spread' (the default) lets a lab bigger than any one node's free memory still build;
  # 'compact' keeps a lab on one node. Anything else is a node name.
  DEFAULT_PLACEMENT = 'spread'

  # Guest architectures. A lab is built for one (--kubevirt-arch, default amd64); for arm64 the
  # resolver only picks bases with a <kubevirt_arm64_image> and modules whose <arch> allows it.
  DEFAULT_ARCH = 'amd64'
  ARCHES = %w[amd64 arm64].freeze
  # The nodes arm64 guests run on (TinyMM: the Sparks) carry a NoSchedule taint for other work:
  # arm64 VMs tolerate it. Override with --kubevirt-arm64-toleration key[=value] ('none': none).
  DEFAULT_ARM64_TOLERATIONS = [{ 'key' => 'harryslab.io/gpu', 'operator' => 'Exists', 'effect' => 'NoSchedule' }].freeze
  LAB_NETWORK_BACKENDS = %w[auto ovn bridge].freeze

  # A bare ERB context for the namespace templates.
  class TemplateContext
    attr_accessor :namespace, :golden_namespace

    def get_binding
      binding
    end
  end

  # @return [Boolean] is this secgen process using the KubeVirt provider? The lab namespace
  #   is what selects it (kubectl, virtctl and the plugin use the ambient kubeconfig).
  def self.provider_kubevirt?(options)
    !options[:kubevirtnamespace].to_s.empty?
  end

  def self.transport(options)
    KubeVirt.from_options(options)
  end

  # What a generated KubeVirt project recorded about where its lab lives, or nil.
  def self.project_context(project_dir)
    path = "#{project_dir}/#{TEST_CONTEXT_FILE}"
    return nil unless File.file?(path)

    JSON.parse(File.read(path))
  rescue JSON::ParserError => e
    raise BuildError, "cannot read #{path}: #{e.message}"
  end

  # Commands on an existing project act on the lab it was generated for: a missing
  # --kubevirt-namespace is taken from the project (and selects the provider), a different one
  # is refused. Returns true if the project is a KubeVirt project. Updates options in place.
  def self.apply_project_context!(project_dir, options)
    context = project_context(project_dir)
    return false if context.nil?

    recorded = context['namespace'].to_s
    given = options[:kubevirtnamespace].to_s
    if recorded.empty?
      raise BuildError, "#{project_dir}/#{TEST_CONTEXT_FILE} does not name the lab's namespace"
    elsif given.empty?
      options[:kubevirtnamespace] = recorded
      Print.info "KubeVirt namespace : #{recorded} (from the project)"
    elsif given != recorded
      raise BuildError, "this project was generated for namespace '#{recorded}', not '#{given}': " \
                        'its Vagrantfile names that namespace. Drop --kubevirt-namespace, or regenerate ' \
                        "the project with --kubevirt-namespace #{given}."
    end

    if options[:kubevirtkubeconfig].to_s.empty? && !context['kubeconfig'].to_s.empty?
      options[:kubevirtkubeconfig] = context['kubeconfig']
      Print.info "KubeVirt kubeconfig : #{context['kubeconfig']} (from the project)"
    end
    # Projects from before --kubevirt-arch are amd64
    recorded_arch = context['arch'].to_s.empty? ? DEFAULT_ARCH : context['arch'].to_s
    if options[:kubevirtarch].to_s.empty?
      options[:kubevirtarch] = recorded_arch
    elsif arch(options) != recorded_arch
      raise BuildError, "this project was generated for #{recorded_arch}, not #{arch(options)}: drop --kubevirt-arch"
    end
    true
  end

  def self.storage_class(options)
    value = options[:kubevirtstorageclass].to_s
    value.empty? ? DEFAULT_STORAGE_CLASS : value
  end

  def self.golden_namespace(options)
    value = options[:kubevirtgoldennamespace].to_s
    value.empty? ? DEFAULT_GOLDEN_NAMESPACE : value
  end

  def self.cpus(options)
    value = options[:kubevirtcpus].to_s
    value.empty? ? DEFAULT_CPUS : value
  end

  # The guest's secgen_package_mirror fact (see secgen_functions::mirror_url): KubeVirt guests are
  # KVM, which mirror_url would otherwise take for Hacktivity's Proxmox/oVirt and send to a
  # mirror unreachable from anywhere else. 'none' (upstream URLs) unless --kubevirt-package-mirror.
  def self.package_mirror(options)
    mirror = options[:kubevirtpackagemirror].to_s.strip
    return 'none' if mirror.empty?
    raise BuildError, "--kubevirt-package-mirror must be an http(s) URL, not '#{mirror}'" unless mirror.match?(%r{\Ahttps?://[A-Za-z0-9._~:/%-]+\z}i)

    mirror
  end

  def self.dns_nameservers(options)
    configured = options[:kubevirtdns].to_s.split(/[,\s]+/).reject(&:empty?)
    configured.empty? ? DEFAULT_DNS_NAMESERVERS.dup : configured
  end

  def self.placement(options)
    value = options[:kubevirtplacement].to_s
    value.empty? ? DEFAULT_PLACEMENT : value
  end

  def self.arch(options)
    value = options[:kubevirtarch].to_s.strip.downcase
    value = 'arm64' if value == 'aarch64'
    value = 'amd64' if value == 'x86_64'
    return DEFAULT_ARCH if value.empty?
    raise BuildError, "--kubevirt-arch must be one of #{ARCHES.join(', ')}, not '#{value}'" unless ARCHES.include?(value)

    value
  end

  # The golden image attribute of a base for an architecture: amd64 <kubevirt_image>, arm64
  # <kubevirt_arm64_image>
  def self.image_attribute(arch)
    arch == 'arm64' ? 'kubevirt_arm64_image' : 'kubevirt_image'
  end

  # Leave out the modules a lab of this architecture cannot use: bases without a golden image for
  # it, and modules whose <arch> list (default: any) does not name it. Only arm64 labs filter:
  # every base and module is amd64 already.
  def self.filter_modules_for_arch(modules, options)
    arch = self.arch(options)
    return modules if arch == DEFAULT_ARCH

    attribute = image_attribute(arch)
    left_out = modules.select do |mod|
      if mod.module_type == 'base'
        (mod.attributes[attribute] || []).first.to_s.strip.empty?
      else
        arches = mod.attributes['arch'] || []
        !arches.empty? && !arches.include?(arch)
      end
    end
    bases = left_out.count { |mod| mod.module_type == 'base' }
    Print.info "KubeVirt #{arch}: leaving out #{bases} base(s) with no #{arch} golden image and " \
               "#{left_out.size - bases} module(s) marked for other architectures (<arch>)"
    modules - left_out
  end

  # The tolerations an arm64 lab VM carries (Kubernetes toleration hashes)
  def self.tolerations(options)
    return [] unless arch(options) == 'arm64'

    configured = options[:kubevirtarm64toleration].to_s.strip
    return DEFAULT_ARM64_TOLERATIONS.map(&:dup) if configured.empty?
    return [] if configured == 'none'

    configured.split(',').map do |entry|
      key, value = entry.strip.split('=', 2)
      raise BuildError, "--kubevirt-arm64-toleration: '#{entry}' is not key[=value]" if key.to_s.empty?

      value.nil? ? { 'key' => key, 'operator' => 'Exists', 'effect' => 'NoSchedule' }
                 : { 'key' => key, 'operator' => 'Equal', 'value' => value, 'effect' => 'NoSchedule' }
    end
  end

  # 'auto' (the plugin picks ovn when the cluster serves kubeovn.io), 'ovn' or 'bridge'.
  def self.lab_network_backend(options)
    value = options[:kubevirtlabnetwork].to_s
    value.empty? ? 'auto' : value
  end

  # KubeVirt object names must be valid DNS-1123 labels; system names may hold underscores or
  # capitals. The same rule is applied by PostProvisionTest#kubevirt_vm_name.
  def self.vm_name(system_name)
    name = system_name.to_s.downcase.gsub(/[^a-z0-9-]+/, '-')
    name = name.sub(/\A-+/, '').sub(/-+\z/, '')
    name = 'secgen-vm' if name.empty?
    name[0, 63].sub(/-+\z/, '')
  end

  # The NAD (and Vagrant network name) of a scenario VLAN: every system on the VLAN shares it.
  def self.network_name(vlan)
    "secgen-net-#{vlan}"
  end

  # ------------------------------------------------------------------ project generation

  # Called while the project is generated: makes sure the golden images exist (their sizes go
  # into the Vagrantfile, since a clone may not be smaller than its source), and returns the
  # per-system plugin settings Vagrantfile.erb writes, keyed by system name. Also records the
  # (non-secret) test context: the namespace and kubeconfig path.
  def self.prepare_project(systems, out_dir, options)
    names = systems.map { |system| vm_name(system.name) }
    duplicates = names.select { |name| names.count(name) > 1 }.uniq
    unless duplicates.empty?
      raise BuildError, "these systems resolve to the same Kubernetes object name: #{duplicates.join(', ')}. " \
                        'Rename the systems in the scenario: KubeVirt object names may only contain ' \
                        'lowercase letters, digits and "-".'
    end

    transport = self.transport(options)
    wanted = systems.to_h { |system| golden_image_and_reference(system, options) }
    ensure_golden_images(wanted, options, transport) if options[:kubevirtimagesize].to_s.empty?

    settings = systems.to_h do |system|
      image = golden_image_for(system, options)
      [system.name, { 'vm_name' => vm_name(system.name), 'golden_image' => image,
                      'disk_size' => clone_size(image, options, transport) }]
    end

    context = { 'namespace' => options[:kubevirtnamespace].to_s, 'arch' => arch(options) }
    kubeconfig = options[:kubevirtkubeconfig].to_s
    context['kubeconfig'] = kubeconfig unless kubeconfig.empty?
    File.write("#{out_dir}/#{TEST_CONTEXT_FILE}", JSON.pretty_generate(context))
    settings
  end

  # The golden image a system clones from, declared by its base module as
  # <kubevirt_image>secgen-base-...</kubevirt_image> (<kubevirt_arm64_image> for an arm64 lab).
  def self.golden_image_for(system, options)
    base_module = system.module_selections.find { |mod| mod.module_type == 'base' }
    raise BuildError, "system '#{system.name}' has no base module: cannot resolve a KubeVirt image" if base_module.nil?

    attribute = image_attribute(arch(options))
    image = (base_module.attributes[attribute] || []).first.to_s
    if image.empty?
      raise BuildError, "base #{base_module.module_path} is not available on KubeVirt #{arch(options)}: add " \
                        "<#{attribute}>secgen-base-name</#{attribute}> to its secgen_metadata.xml " \
                        "(see 'Preparing golden images' in README-KubeVirt.md)"
    end
    image
  end

  # [golden image, reference]: where a missing golden image comes from (nil: nowhere).
  def self.golden_image_and_reference(system, options)
    image = golden_image_for(system, options)
    base_module = system.module_selections.find { |mod| mod.module_type == 'base' }
    [image, reference_for(base_module, options)]
  end

  def self.reference_for(base_module, options)
    if arch(options) == 'arm64'
      KubeVirtGolden.cloud_reference(base_module, 'arm64')
    else
      KubeVirtGolden.box_reference(base_module)
    end
  end

  # Fetch every golden image in `wanted` ({image => box reference or nil}) that the golden
  # namespace does not have, unless --kubevirt-no-fetch-bases.
  def self.ensure_golden_images(wanted, options, transport)
    namespace = golden_namespace(options)
    wanted.each do |image, reference|
      next if golden_image_present?(transport, namespace, image)

      if options[:kubevirtnofetch]
        raise BuildError, "golden image #{namespace}/#{image} does not exist, and --kubevirt-no-fetch-bases " \
                          "is set: upload it yourself (see 'Preparing golden images' in README-KubeVirt.md)"
      end
      if reference.nil?
        raise BuildError, "golden image #{namespace}/#{image} does not exist, and its base names no box " \
                          "to fetch it from: upload it yourself (see 'Preparing golden images' in README-KubeVirt.md)"
      end
      unless reference['not_fetchable'].to_s.empty?
        raise BuildError, "golden image #{namespace}/#{image} does not exist, and it is not fetched " \
                          "automatically: #{reference['not_fetchable']}. Prepare it by hand (see 'Preparing " \
                          "golden images' in README-KubeVirt.md)"
      end
      ensure_golden_namespace(transport, namespace)
      KubeVirtGolden.fetch(image, namespace, reference, transport, nameservers: dns_nameservers(options),
                                                                   tolerations: tolerations(options),
                                                                   builder_memory: options[:kubevirtbuildermemory])
    end
  rescue KubeVirtGolden::FetchError, KubeVirt::TransportError => e
    raise BuildError, "cannot fetch a golden image: #{e.message}"
  end

  # Is the golden image there and usable? An upload that never finished is neither.
  def self.golden_image_present?(transport, namespace, image)
    dv_phase = transport.kubectl(['get', 'datavolume', image, '--namespace', namespace, '--ignore-not-found',
                                  '-o', 'jsonpath={.status.phase}'], false, timeout: 60).strip
    if !dv_phase.empty? && dv_phase != 'Succeeded'
      raise BuildError, "golden image #{namespace}/#{image} exists but is not ready (DataVolume phase " \
                        "#{dv_phase}): wait for it, or delete it to fetch it again " \
                        "(kubectl -n #{namespace} delete datavolume #{image})"
    end
    !transport.kubectl(['get', 'pvc', image, '--namespace', namespace, '--ignore-not-found',
                        '-o', 'jsonpath={.metadata.name}'], false, timeout: 60).strip.empty?
  end

  def self.ensure_golden_namespace(transport, namespace)
    exists = !transport.kubectl(['get', 'namespace', namespace, '--ignore-not-found',
                                 '-o', 'jsonpath={.metadata.name}'], false, timeout: 60).strip.empty?
    return if exists

    Print.info "KubeVirt: creating the golden image namespace '#{namespace}'"
    transport.kubectl(['create', 'namespace', namespace], false)
  end

  # kubevirt-fetch-bases: fetch the golden images of these base modules (missing ones only).
  def self.fetch_bases(base_modules, options, all_bases: false)
    wanted = {}
    attribute = image_attribute(arch(options))
    base_modules.each do |base|
      image = (base.attributes[attribute] || []).first.to_s
      next if image.empty?

      wanted[image] ||= reference_for(base, options)
    end
    raise BuildError, "none of these bases has a KubeVirt #{arch(options)} image (<#{attribute}>)" if wanted.empty?

    transport = self.transport(options)
    namespace = golden_namespace(options)
    present, missing = wanted.keys.partition { |image| golden_image_present?(transport, namespace, image) }
    present.each { |image| Print.std "KubeVirt: #{namespace}/#{image} already exists" }
    # Every base (no scenario given): skip, rather than fail on, images prepared by hand.
    skipped = []
    if all_bases
      skipped = missing.reject { |image| wanted[image].nil? || wanted[image]['not_fetchable'].to_s.empty? }
      skipped.each { |image| Print.err "KubeVirt: skipping #{namespace}/#{image}: #{wanted[image]['not_fetchable']}" }
      missing -= skipped
    end
    ensure_golden_images(wanted.slice(*missing), options.merge(kubevirtnofetch: false), transport)
    Print.info "KubeVirt: #{missing.size} golden image(s) fetched, #{present.size} already present" \
               "#{skipped.empty? ? '' : ", #{skipped.size} to prepare by hand (README-KubeVirt.md)"}"
    true
  end

  # The size of the clone: a clone may not be smaller than its source, so the golden PVC's own
  # size is read from the cluster; --kubevirt-image-size overrides it.
  def self.clone_size(golden_image, options, transport)
    override = options[:kubevirtimagesize].to_s
    return override unless override.empty?

    namespace = golden_namespace(options)
    begin
      size = transport.kubectl(['get', 'pvc', golden_image, '--namespace', namespace,
                                '-o', 'jsonpath={.spec.resources.requests.storage}'], false).strip
      return size unless size.empty?

      raise BuildError, "golden image #{namespace}/#{golden_image} exists but reports no size"
    rescue KubeVirt::TransportError => e
      raise BuildError, "cannot read the golden image #{namespace}/#{golden_image}: #{e.message}\n" \
                        'Prepare the golden image and run where kubectl can reach the cluster, or pass ' \
                        '--kubevirt-image-size <size, e.g. 34Gi> (at least the source size).'
    end
  end

  # ------------------------------------------------------------------ build

  # Before `vagrant up`: the lab namespace (created with --kubevirt-create-namespace, with its
  # quota and clone access to the golden images).
  def self.prepare_build(options)
    transport = self.transport(options)
    Print.info "KubeVirt: using namespace '#{transport.namespace}'"
    ensure_lab_namespace(transport, options)
  rescue KubeVirt::TransportError => e
    raise BuildError, e.message
  end

  def self.ensure_lab_namespace(transport, options)
    namespace = transport.namespace.to_s
    if transport.namespace_exists?
      Print.info "KubeVirt: namespace '#{namespace}' already exists"
      return true
    end
    unless options[:kubevirtcreatenamespace]
      raise BuildError, "namespace '#{namespace}' does not exist. Create it and give it clone " \
                        "access to the golden images (see 'Cluster RBAC' in README-KubeVirt.md), or pass " \
                        '--kubevirt-create-namespace to have SecGen create it.'
    end

    Print.info "KubeVirt: creating namespace '#{namespace}'"
    transport.ensure_namespace

    context = TemplateContext.new
    context.namespace = namespace
    transport.apply(render(NAMESPACE_QUOTA_TEMPLATE, context))

    golden = golden_namespace(options)
    context.golden_namespace = golden
    # The Role and RoleBinding belong to the golden-image namespace, named explicitly here.
    transport.kubectl(['apply', '--namespace', golden, '-f', '-'], false,
                      stdin_data: render(CLONE_RBAC_TEMPLATE, context))
    Print.info "KubeVirt: granted namespace '#{namespace}' clone access in '#{golden}'"
    true
  end

  # A vagrant failure worth explaining rather than just reporting.
  def self.explain_vagrant_failure(output, options)
    return unless output.to_s.include?(CLONE_PERMISSION_ERROR)

    Print.err 'The cluster refused the cross-namespace clone of a golden image.'
    Print.err "The lab namespace's service accounts need 'create' on datavolumes/source in " \
              "'#{golden_namespace(options)}': see \"Cluster RBAC\" in README-KubeVirt.md, or create the " \
              'namespace with --kubevirt-create-namespace, which grants it.'
  end

  # Scenario network settings that a lab network cannot honour, said out loud.
  def self.warn_network_module_limits(systems, options)
    systems.each do |system|
      system.network_module_selections.each do |mod|
        next unless mod.module_type == 'network'

        type = (mod.attributes['type'] || []).first.to_s
        if type != 'private_network'
          Print.warn "KubeVirt: #{system.name} has a #{type} interface (#{mod.module_path}): a KubeVirt lab " \
                     'has no bridged host network, so no interface is created for it (the guest keeps its ' \
                     'pod-network interface). See "Networking" in README-KubeVirt.md.'
          next
        end

        %w[default_gateway dns_nameservers routes].each do |input|
          values = (mod.received_inputs[input] || []).reject { |value| value.to_s.empty? }
          next if values.empty?

          vlan = NetworkFunctions.compute_vlan(mod, options[:proxmoxvlan].to_s.empty? ? 0 : options[:proxmoxvlan].to_i)
          Print.warn "KubeVirt: #{system.name}'s VLAN #{vlan} network sets #{input} (#{values.join(', ')}), which " \
                     'is NOT applied: a lab network is a plain L2 segment, and the guest keeps its pod-network ' \
                     'interface as its default route. Put a router VM on the network if the lab needs one.'
        end
      end
    end
  end

  def self.render(template_path, context)
    ERB.new(File.read(template_path), trim_mode: '<>-').result(context.get_binding)
  end
end
