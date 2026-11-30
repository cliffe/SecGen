require 'json'
require 'net/http'
require 'uri'
require 'digest'
require 'fileutils'
require 'tmpdir'
require 'open3'
require_relative 'print'
require_relative 'constants'

# Golden images for the KubeVirt provider, fetched from the bases' published Vagrant boxes.
#
# A base module names its box as for the other providers: <url> (a Vagrant catalog JSON, or
# the .box itself), <vagrant_box> and <vagrant_box_version>. When a golden image a lab needs
# is missing from the golden namespace, this fetches it:
#
#   1. resolve the box: the catalog's entry for the base's version, VirtualBox provider (the
#      box is a tar holding the provider's VMDK disk), with the catalog's checksum
#   2. download it into a cache (SECGEN_BOX_CACHE, default ~/.cache/secgen/boxes), resuming a
#      partial download, and verify the checksum; a verified box is reused next time
#   3. extract the VMDK, read its virtual size and convert it to qcow2 (qemu-img)
#   4. upload it with virtctl image-upload through CDI's upload proxy (a kubectl port-forward),
#      as a DataVolume sized at the virtual size + 10% for filesystem overhead
#
# A base with no box of its own (one whose <url> is a stand-in box) can name a
# <kubevirt_derive_script>: its golden image is then derived from the stand-in instead (see derive):
# the box is uploaded as above, booted in a builder VM, the script run in it as root, and the
# builder's disk cloned into the golden image.
#
# Needs curl, tar and qemu-img where SecGen runs (the KubeVirt development container,
# docker/Dockerfile.dev, has them all), and cluster access to the golden namespace and cdi.
class KubeVirtGolden
  class FetchError < StandardError; end

  BOX_PROVIDER = 'virtualbox'
  CDI_NAMESPACE = 'cdi'
  CDI_UPLOAD_SERVICE = 'cdi-uploadproxy'
  # Filesystem overhead on the PVC, as for scripts/kubevirt-rke2-setup --golden-image
  SIZE_HEADROOM = 1.1
  UPLOAD_TIMEOUT = 3600
  # A download counts as stalled after DOWNLOAD_STALL seconds below DOWNLOAD_MIN_SPEED bytes/s, and
  # is resumed on a new connection (a long-lived one can slow to a crawl while fresh ones run at
  # full speed); progress is printed every DOWNLOAD_PROGRESS seconds
  DOWNLOAD_MIN_SPEED = 512 * 1024
  DOWNLOAD_STALL = 60
  DOWNLOAD_PROGRESS = 60
  DOWNLOAD_ATTEMPTS = 10
  HTTP_REDIRECTS = 5
  # Derivation (see derive). The stand-in boxes only accept Vagrant's RSA insecure key.
  DERIVE_SSH_KEY = File.join(ROOT_DIR, 'lib', 'resources', 'kubevirt', 'vagrant_insecure_key_rsa')
  # VirtualBox's slot for a VM's first NIC: the box's own network config (enp0s3) then works
  DERIVE_PCI_ADDRESS = '0000:00:03.0'
  DERIVE_TIMEOUT = 3 * 3600
  DERIVE_POLL = 30
  DERIVE_SSH_FAILURES = 10
  DERIVE_GUEST_SCRIPT = '/tmp/secgen-derive.sh'
  DERIVE_GUEST_LOG = '/tmp/secgen-derive.log'
  DERIVE_GUEST_RC = '/tmp/secgen-derive.rc'
  # Matches the running script but not the pgrep's own shell (whose command line holds this)
  DERIVE_GUEST_PGREP = 'bash /tmp/[s]ecgen-derive.sh'
  DIGESTS = { 'sha256' => Digest::SHA256, 'sha512' => Digest::SHA512, 'sha384' => Digest::SHA384,
              'sha1' => Digest::SHA1, 'md5' => Digest::MD5 }.freeze

  def self.box_cache_dir
    dir = ENV['SECGEN_BOX_CACHE'].to_s
    return dir unless dir.empty?

    File.join(ENV['XDG_CACHE_HOME'].to_s.empty? ? File.join(Dir.home, '.cache') : ENV['XDG_CACHE_HOME'],
              'secgen', 'boxes')
  end

  # What a base module says about its box, as stored in a project (no network access):
  # {'module_path', 'url', 'box', 'version', 'derive_script', 'not_fetchable'}, or nil when it
  # names no box URL.
  #
  # A base's own box, published as it is used, is fetched: one with a <vagrant_box> and no
  # <virtualbox_warning>. A base without a <vagrant_box> borrows another base's box as a stand-in
  # (Buster's <url> is the Stretch box), and a <virtualbox_warning> marks a box that is a stand-in
  # or untested. Such a base's golden image is derived from the stand-in when the base names a
  # <kubevirt_derive_script> ('derive_script', relative to the SecGen root), and is otherwise
  # prepared by hand: 'not_fetchable' says why.
  def self.box_reference(base_module)
    attrs = base_module.attributes
    url = (attrs['url'] || []).first.to_s.strip
    return nil unless url.match?(%r{\Ahttps?://}i)

    box = (attrs['vagrant_box'] || []).first.to_s.strip
    warning = (attrs['virtualbox_warning'] || []).first.to_s.strip
    derive_script = (attrs['kubevirt_derive_script'] || []).first.to_s.strip
    not_fetchable = if !derive_script.empty?
                      nil
                    elsif box.empty?
                      "the base has no Vagrant box of its own (<vagrant_box>): its <url> is a stand-in"
                    elsif !warning.empty?
                      "its box carries a <virtualbox_warning> (a stand-in or untested box): #{warning}"
                    end
    { 'module_path' => base_module.module_path,
      'url' => url,
      'box' => box,
      'version' => (attrs['vagrant_box_version'] || []).first.to_s.strip,
      'derive_script' => derive_script,
      'not_fetchable' => not_fetchable }
  end

  # The box to download for a reference: {'url', 'checksum_type', 'checksum', 'box', 'version'}.
  # A catalog URL is resolved to the reference's version (or its newest, when the base pins none).
  def self.resolve(reference)
    url = reference['url']
    unless URI(url).path.end_with?('.json')
      return { 'url' => url, 'checksum_type' => nil, 'checksum' => nil,
               'box' => reference['box'], 'version' => reference['version'] }
    end

    catalog = JSON.parse(http_get(url))
    versions = catalog['versions'] || []
    wanted = reference['version'].to_s
    entry = if wanted.empty?
              versions.max_by { |v| Gem::Version.new(v['version']) rescue Gem::Version.new('0') }
            else
              versions.find { |v| v['version'] == wanted }
            end
    if entry.nil?
      raise FetchError, "the box catalog #{url} has no version #{wanted.empty? ? '(none at all)' : wanted} " \
                        "(it lists #{versions.map { |v| v['version'] }.join(', ')})"
    end
    provider = (entry['providers'] || []).find { |p| p['name'] == BOX_PROVIDER }
    if provider.nil?
      raise FetchError, "the box catalog #{url} has no #{BOX_PROVIDER} box for version #{entry['version']}"
    end

    { 'url' => provider['url'], 'checksum_type' => provider['checksum_type'], 'checksum' => provider['checksum'],
      'box' => catalog['name'] || reference['box'], 'version' => entry['version'] }
  rescue JSON::ParserError => e
    raise FetchError, "the box catalog #{url} is not valid JSON: #{e.message}"
  end

  # Fetch the box behind `reference` and upload it as golden image `image` in `namespace`, or
  # derive the image from it when the reference names a derive script. `nameservers` is the
  # builder VM's DNS (as for lab VMs: the pod network's resolver is unreachable from a guest).
  def self.fetch(image, namespace, reference, transport, nameservers: ['1.1.1.1'])
    unless reference['not_fetchable'].to_s.empty?
      raise FetchError, "#{namespace}/#{image} is not fetched automatically: #{reference['not_fetchable']}. " \
                        "Prepare it by hand (see 'Preparing golden images' in README-KubeVirt.md)"
    end
    %w[curl tar qemu-img].each do |tool|
      next if system('sh', '-c', "command -v #{tool} >/dev/null 2>&1")

      raise FetchError, "#{tool} is needed to fetch golden images and is not installed here " \
                        '(qemu-img: package qemu-img on openSUSE/Fedora, qemu-utils on Debian/Ubuntu; ' \
                        'or run SecGen in the KubeVirt development container, docker/secgen-dev.sh)'
    end

    if reference['derive_script'].to_s.empty?
      Print.info "KubeVirt: fetching golden image #{namespace}/#{image} (#{reference['module_path']})"
      fetch_box(image, namespace, reference, transport)
      Print.std "  #{namespace}/#{image} is ready"
    else
      derive(image, namespace, reference, transport, nameservers)
    end
  end

  # Derive golden image `image` from the stand-in box behind `reference`:
  #   1. upload the box as <image>-derive-src
  #   2. boot builder VM <image>-derive on a clone of it, its NIC at VirtualBox's PCI slot
  #   3. run the derive script in it as root (detached, polled: a dist-upgrade takes a while),
  #      then reboot it and check SecGen's own key logs in
  #   4. stop it and clone its disk into <image>; delete the builder and the source
  # A failed script leaves the builder VM for inspection; the next attempt starts afresh.
  def self.derive(image, namespace, reference, transport, nameservers)
    script = File.expand_path(reference['derive_script'], ROOT_DIR)
    raise FetchError, "the derive script #{script} (#{reference['module_path']}) does not exist" unless File.file?(script)

    # The derived image must take the key lab builds log in with. The derive script installs
    # Vagrant's ed25519 insecure key (the default); a --kubevirt-ssh-key's public half is added.
    default_key = transport.usable_key(KubeVirt::DEFAULT_SSH_KEY)
    secgen_key = transport.ssh_key.to_s.empty? ? default_key : transport.ssh_key
    secgen_pub = secgen_key == default_key ? nil : public_key(secgen_key)

    source = "#{image}-derive-src"
    builder = "#{image}-derive"
    Print.info "KubeVirt: deriving golden image #{namespace}/#{image} (#{reference['module_path']}) by " \
               "running #{reference['derive_script']} in its stand-in box"
    kube = ->(args, timeout: 120) { transport.kubectl(args + ['--namespace', namespace], false, timeout: timeout) }
    kube.call(['delete', 'vm', builder, '--ignore-not-found', '--wait=true'], timeout: 300)
    kube.call(['delete', 'dv', "#{builder}-root", source, '--ignore-not-found', '--wait=true'], timeout: 300)

    fetch_box(source, namespace, reference, transport)
    source_size = kube.call(['get', 'pvc', source, '-o', 'jsonpath={.status.capacity.storage}']).strip

    Print.std "  booting builder VM #{namespace}/#{builder}"
    transport.kubectl(['apply', '--namespace', namespace, '-f', '-'], false,
                      stdin_data: builder_manifest(builder, namespace, source, source_size, nameservers))
    rsa_key = transport.usable_key(DERIVE_SSH_KEY)
    guest = ->(command, key: rsa_key, timeout: 300) { builder_ssh(transport, namespace, builder, key, command, timeout) }
    wait_for_ssh(transport, guest, builder)

    Print.std "  running #{File.basename(script)} in the builder (a dist-upgrade: this can take an hour)"
    transport.run_cli(transport.virtctl_cmd,
                      ['--namespace', namespace, 'scp'] + builder_ssh_args(rsa_key) +
                        [script, "vagrant@vm/#{builder}:#{DERIVE_GUEST_SCRIPT}"], timeout: 300)
    # The status is written to a temporary file and renamed, so a poll never reads it half-written
    guest.call("sudo rm -f #{DERIVE_GUEST_RC} #{DERIVE_GUEST_RC}.tmp && " \
               "sudo sh -c '(bash #{DERIVE_GUEST_SCRIPT} > #{DERIVE_GUEST_LOG} 2>&1; " \
               "echo $? > #{DERIVE_GUEST_RC}.tmp; mv #{DERIVE_GUEST_RC}.tmp #{DERIVE_GUEST_RC}) " \
               "< /dev/null > /dev/null 2>&1 &'")
    rc = wait_for_script(transport, guest, builder)
    unless rc.zero?
      log = guest.call("tail -n 25 #{DERIVE_GUEST_LOG}") rescue '(the log could not be read)'
      raise FetchError, "the derive script failed (exit #{rc}) in builder VM #{namespace}/#{builder}; " \
                        "the end of its log (#{DERIVE_GUEST_LOG} in the guest):\n#{log}\n" \
                        "The builder is kept for inspection (virtctl -n #{namespace} console #{builder}); " \
                        'the next fetch deletes it and starts again'
    end

    if secgen_pub
      Print.std "  adding the public half of #{transport.ssh_key} to the vagrant user's authorized_keys"
      guest.call("echo '#{secgen_pub}' | sudo tee -a /home/vagrant/.ssh/authorized_keys > /dev/null")
    end
    Print.std '  rebooting the builder to check it boots and takes SecGen\'s SSH key'
    boot_id = guest.call('cat /proc/sys/kernel/random/boot_id').strip
    begin
      guest.call('sudo systemctl reboot', timeout: 60)
    rescue KubeVirt::TransportError
      nil # the session drops as the guest goes down
    end
    transport.wait_until("builder VM #{builder} to come back up with SecGen's SSH key", timeout: 900, interval: 10) do
      guest.call('cat /proc/sys/kernel/random/boot_id', key: secgen_key, timeout: 60).strip != boot_id
    rescue KubeVirt::TransportError
      false
    end
    Print.std "  derived: Debian #{guest.call('cat /etc/debian_version', key: secgen_key).strip}"

    Print.std "  cloning the builder's disk into #{namespace}/#{image}"
    transport.run_cli(transport.virtctl_cmd, ['--namespace', namespace, 'stop', builder], timeout: 120)
    transport.wait_until("builder VM #{builder} to stop", timeout: 600, interval: 5) do
      kube.call(['get', 'vmi', builder, '--ignore-not-found', '-o', 'jsonpath={.metadata.name}']).strip.empty?
    end
    size = kube.call(['get', 'pvc', "#{builder}-root", '-o', 'jsonpath={.status.capacity.storage}']).strip
    begin
      transport.kubectl(['apply', '--namespace', namespace, '-f', '-'], false,
                        stdin_data: golden_clone_manifest(image, namespace, "#{builder}-root", size, reference))
      transport.wait_until("golden image #{image} to be cloned", timeout: UPLOAD_TIMEOUT, interval: 10) do
        phase = kube.call(['get', 'dv', image, '-o', 'jsonpath={.status.phase}']).strip
        raise FetchError, "cloning #{builder}-root into #{namespace}/#{image} failed" if phase == 'Failed'

        phase == 'Succeeded'
      end
    rescue StandardError
      # An unfinished golden DataVolume blocks every later build (golden_image_present?): remove it.
      # The builder stays, as for a failed script.
      Print.err "  the clone failed: removing #{namespace}/#{image} so the next run can derive it again"
      delete_quietly(transport, namespace, image)
      raise
    end
    kube.call(['delete', 'vm', builder, '--wait=true'], timeout: 300)
    kube.call(['delete', 'dv', source, '--ignore-not-found'], timeout: 300)
    Print.std "  #{namespace}/#{image} is ready"
  end

  # The public half of a private key (ssh-keygen -y): key type and data only, no comment
  def self.public_key(key)
    out, err, status = Open3.capture3('ssh-keygen', '-y', '-P', '', '-f', key)
    unless status.success?
      raise FetchError, "cannot read the public half of #{key} (ssh-keygen -y: #{err.strip}); " \
                        'a derived golden image needs it to take that key (a key with a passphrase cannot be used)'
    end
    fields = out.split
    raise FetchError, "ssh-keygen -y gave no public key for #{key}" if fields.size < 2

    fields.first(2).join(' ')
  rescue Errno::ENOENT
    raise FetchError, 'ssh-keygen is needed to derive a golden image for --kubevirt-ssh-key, and is not installed here'
  end

  def self.builder_ssh_args(key)
    ['--username', 'vagrant', '--identity-file', key,
     '--local-ssh-opts=-o StrictHostKeyChecking=no', '--local-ssh-opts=-o UserKnownHostsFile=/dev/null',
     '--local-ssh-opts=-o LogLevel=ERROR', '--local-ssh-opts=-o IdentitiesOnly=yes',
     '--local-ssh-opts=-o ServerAliveInterval=30']
  end

  def self.builder_ssh(transport, namespace, builder, key, command, timeout)
    transport.run_cli(transport.virtctl_cmd,
                      ['--namespace', namespace, 'ssh'] + builder_ssh_args(key) + ['-c', command, "vm/#{builder}"],
                      timeout: timeout)
  end

  def self.wait_for_ssh(transport, guest, builder)
    transport.wait_until("builder VM #{builder} to accept SSH", timeout: 900, interval: 10) do
      guest.call('true', timeout: 60)
      true
    rescue KubeVirt::TransportError
      false
    end
  end

  # Poll the detached script until it writes its exit status. Silence is not success: a script
  # that is neither running nor finished (the guest rebooted, or it was killed) is an error.
  def self.wait_for_script(transport, guest, builder)
    status = "if [ -e #{DERIVE_GUEST_RC} ]; then echo \"rc=$(cat #{DERIVE_GUEST_RC})\"; " \
             "elif pgrep -f '#{DERIVE_GUEST_PGREP}' >/dev/null; then " \
             "echo running; else echo lost; fi; tail -n 1 #{DERIVE_GUEST_LOG}"
    deadline = Time.now + DERIVE_TIMEOUT
    failures = 0
    polls = 0
    loop do
      begin
        out = guest.call(status, timeout: 120)
        failures = 0
      rescue KubeVirt::TransportError => e
        failures += 1
        raise FetchError, "lost contact with builder VM #{builder}: #{e.message}" if failures >= DERIVE_SSH_FAILURES

        sleep DERIVE_POLL
        next
      end
      state, last = out.lines.map(&:strip)
      if state.to_s.start_with?('rc=')
        # Only a number is a status: anything else is read as still running, never as success
        return Integer(state.delete_prefix('rc='), 10) if state.match?(/\Arc=\d+\z/)
      elsif state == 'lost'
        raise FetchError, "the derive script in builder VM #{builder} is neither running nor finished"
      end
      raise FetchError, "the derive script did not finish in #{DERIVE_TIMEOUT / 3600} hours" if Time.now > deadline

      Print.std "  ... #{last.to_s[0, 120]}" if (polls % 10).zero?
      polls += 1
      sleep DERIVE_POLL
    end
  end

  def self.builder_manifest(builder, namespace, source, size, nameservers)
    { 'apiVersion' => 'kubevirt.io/v1', 'kind' => 'VirtualMachine',
      'metadata' => { 'name' => builder, 'labels' => { 'app.kubernetes.io/part-of' => 'secgen', 'secgen.io/role' => 'derive' } },
      'spec' => {
        'runStrategy' => 'Always',
        'dataVolumeTemplates' => [{ 'metadata' => { 'name' => "#{builder}-root" },
                                    'spec' => { 'source' => { 'pvc' => { 'name' => source, 'namespace' => namespace } },
                                                'storage' => { 'accessModes' => ['ReadWriteOnce'],
                                                               'resources' => { 'requests' => { 'storage' => size } } } } }],
        'template' => {
          'metadata' => { 'labels' => { 'kubevirt.io/domain' => builder, 'app.kubernetes.io/part-of' => 'secgen' } },
          'spec' => {
            'dnsPolicy' => 'None', 'dnsConfig' => { 'nameservers' => nameservers },
            'domain' => {
              'machine' => { 'type' => 'q35' }, 'cpu' => { 'cores' => 2 }, 'memory' => { 'guest' => '2048Mi' },
              'devices' => { 'disks' => [{ 'name' => 'root', 'disk' => { 'bus' => 'virtio' } }],
                             'interfaces' => [{ 'name' => 'default', 'masquerade' => {}, 'pciAddress' => DERIVE_PCI_ADDRESS }] }
            },
            'networks' => [{ 'name' => 'default', 'pod' => {} }],
            'volumes' => [{ 'name' => 'root', 'dataVolume' => { 'name' => "#{builder}-root" } }]
          }
        }
      } }.to_json
  end

  def self.golden_clone_manifest(image, namespace, pvc, size, reference)
    { 'apiVersion' => 'cdi.kubevirt.io/v1beta1', 'kind' => 'DataVolume',
      'metadata' => { 'name' => image, 'labels' => { 'app.kubernetes.io/part-of' => 'secgen' },
                      'annotations' => { 'cdi.kubevirt.io/storage.bind.immediate.requested' => 'true',
                                         'secgen.io/derived-from' => reference['url'],
                                         'secgen.io/derive-script' => reference['derive_script'] } },
      'spec' => { 'source' => { 'pvc' => { 'name' => pvc, 'namespace' => namespace } },
                  'storage' => { 'accessModes' => ['ReadWriteOnce'], 'resources' => { 'requests' => { 'storage' => size } } } } }.to_json
  end
  private_class_method :public_key, :builder_ssh_args, :builder_ssh, :wait_for_ssh, :wait_for_script,
                       :builder_manifest, :golden_clone_manifest

  # Download the box behind `reference` and upload its disk as PVC `image` in `namespace`.
  def self.fetch_box(image, namespace, reference, transport)
    source = resolve(reference)
    name = source['box'].to_s.empty? ? File.basename(URI(source['url']).path) : "#{source['box']} #{source['version']}"
    Print.std "  box: #{name.strip}"
    if source['checksum'].to_s.empty?
      Print.err "  warning: #{source['url']} comes with no checksum: the download cannot be verified"
    end

    box = download(source)
    Dir.mktmpdir('secgen-golden-', File.dirname(box)) do |tmp|
      Print.std '  extracting the disk'
      run!(['tar', '-xf', box, '-C', tmp])
      vmdk = Dir.glob(File.join(tmp, '**', '*.vmdk')).first
      raise FetchError, "#{box} holds no .vmdk disk (is it a #{BOX_PROVIDER} box?)" if vmdk.nil?

      virtual = JSON.parse(run!(['qemu-img', 'info', '--output=json', vmdk]))['virtual-size'].to_i
      raise FetchError, "cannot read the virtual size of #{File.basename(vmdk)}" unless virtual.positive?

      gib = ((virtual * SIZE_HEADROOM) / (1 << 30)).ceil
      qcow2 = File.join(tmp, 'disk.qcow2')
      Print.std "  converting #{File.basename(vmdk)} (#{(virtual.to_f / (1 << 30)).round(1)} GiB virtual) to qcow2"
      run!(['qemu-img', 'convert', '-O', 'qcow2', vmdk, qcow2])
      File.delete(vmdk)

      upload(transport, namespace, image, qcow2, gib)
    end
    Print.std "  uploaded (the box is kept in #{File.dirname(box)} for next time)"
  end

  # Download into the cache, resuming a partial file, and verify it. Returns the path.
  def self.download(source)
    dir = box_cache_dir
    FileUtils.mkdir_p(dir)
    path = File.join(dir, File.basename(URI(source['url']).path))

    if File.exist?(path) && verified?(path, source)
      Print.std "  using the cached box #{path}"
      return path
    end

    size = remote_size(source['url'])
    # A complete but unverifiable (or corrupt) file would make curl's resume fail: start over.
    File.delete(path) if File.exist?(path) && size && File.size(path) >= size
    gib = ->(bytes) { "#{(bytes.to_f / (1 << 30)).round(1)} GiB" }
    if File.exist?(path)
      Print.std "  resuming #{source['url']} (#{gib.call(File.size(path))}#{size ? " of #{gib.call(size)}" : ''} so far)"
    else
      Print.std "  downloading #{source['url']}#{size ? " (#{gib.call(size)})" : ''}"
    end
    # A stalled transfer (see DOWNLOAD_MIN_SPEED) is curl's exit 28.
    # Retried here rather than with curl's --retry, which restarts from the offset -C - found at
    # the start (byte 0 for a new download): each new curl resumes from what is on disk.
    argv = ['curl', '-fSL', '--no-progress-meter', '--speed-limit', DOWNLOAD_MIN_SPEED.to_s,
            '--speed-time', DOWNLOAD_STALL.to_s, '-C', '-', '-o', path, source['url']]
    (1..DOWNLOAD_ATTEMPTS).each do |attempt|
      curl = Thread.new { Open3.capture3(*argv) }
      until curl.join(DOWNLOAD_PROGRESS)
        got = File.exist?(path) ? File.size(path) : 0
        Print.std "  #{gib.call(got)}#{size ? " of #{gib.call(size)} (#{(100.0 * got / size).floor}%)" : ''}"
      end
      _out, err, status = curl.value
      break if status.success?
      # 6/7 resolve/connect, 18 partial file, 28 stalled, 35 TLS, 52/56 dropped connection
      unless [6, 7, 18, 28, 35, 52, 56].include?(status.exitstatus) && attempt < DOWNLOAD_ATTEMPTS
        raise FetchError, "curl failed (exit #{status.exitstatus}): #{err.strip}"
      end

      Print.err "  download interrupted (#{err.strip}); resuming (attempt #{attempt + 1} of #{DOWNLOAD_ATTEMPTS})"
      sleep 5
    end
    if size && File.size(path) != size
      raise FetchError, "the download of #{source['url']} is incomplete (#{File.size(path)} of #{size} bytes); " \
                        'run again to resume it'
    end
    unless verified?(path, source)
      File.delete(path)
      raise FetchError, "#{source['url']} does not match its #{source['checksum_type']} checksum " \
                        '(the download was removed; run again to retry)'
    end
    path
  end

  # True when the file matches the source's checksum. A source with no checksum is trusted
  # when the file is as large as the server says.
  def self.verified?(path, source)
    type = source['checksum_type'].to_s.downcase
    expected = source['checksum'].to_s.downcase
    if expected.empty?
      size = remote_size(source['url'])
      return !size.nil? && File.size(path) == size
    end
    digest = DIGESTS[type]
    raise FetchError, "unsupported checksum type '#{type}' for #{source['url']}" if digest.nil?

    Print.std "  verifying #{File.basename(path)} (#{type})"
    digest.file(path).hexdigest == expected
  end

  def self.upload(transport, namespace, image, qcow2, gib)
    # A DataVolume there already is another run's upload (callers check for, or delete, a stale
    # one first): leave it alone rather than upload over it, or delete it if this upload fails
    unless transport.kubectl(['get', 'datavolume', image, '--namespace', namespace, '--ignore-not-found',
                              '-o', 'jsonpath={.metadata.name}'], false, timeout: 60).strip.empty?
      raise FetchError, "#{namespace}/#{image} appeared while this run was fetching it (another build " \
                        'uploading it?): wait for that one, or delete the DataVolume and run again'
    end
    created = true
    Print.std "  uploading to #{namespace}/#{image} (#{gib}Gi) through CDI's upload proxy"
    transport.with_service_port_forward(CDI_NAMESPACE, CDI_UPLOAD_SERVICE, 443) do |port|
      # --force-bind: with a WaitForFirstConsumer storage class (local-path) the PVC would
      # otherwise wait for a pod that never comes.
      transport.run_cli(transport.virtctl_cmd,
                        ['image-upload', 'dv', image, '--namespace', namespace, "--size=#{gib}Gi",
                         "--image-path=#{qcow2}", "--uploadproxy-url=https://127.0.0.1:#{port}",
                         '--insecure', '--force-bind', '--wait-secs=600'],
                        timeout: UPLOAD_TIMEOUT)
    end
  rescue StandardError => e
    # A failed upload leaves the DataVolume waiting for one, which the next run would take for
    # an image in progress: it is ours, so remove it. Not when virtctl found one already there
    # (another run won the race to create it).
    if created && !e.message.match?(/already exists/i)
      Print.err "  upload failed: removing #{namespace}/#{image} so the next run can fetch it again"
      delete_quietly(transport, namespace, image)
    end
    raise
  end

  # Cleanup after a failure: a failure of its own is reported, not raised, so the error that
  # led here (perhaps the cluster itself being unreachable) is the one the user sees
  def self.delete_quietly(transport, namespace, datavolume)
    transport.kubectl(['delete', 'datavolume', datavolume, '--namespace', namespace, '--ignore-not-found'],
                      false, timeout: 120)
  rescue StandardError => e
    Print.err "  could not remove #{namespace}/#{datavolume} (#{e.message.lines.first.to_s.strip}): " \
              "delete it by hand (kubectl -n #{namespace} delete datavolume #{datavolume})"
  end
  private_class_method :delete_quietly

  # curl, tar and qemu-img run to completion (download handles its own retries)
  def self.run!(argv)
    out, err, status = Open3.capture3(*argv)
    return out if status.success?

    raise FetchError, "#{argv.first} failed (exit #{status.exitstatus}): #{(err.strip.empty? ? out : err).strip}"
  end
  private_class_method :run!

  def self.http_get(url, limit = HTTP_REDIRECTS)
    response = http_request(Net::HTTP::Get, url, limit)
    response.body.to_s
  end

  # The Content-Length the server reports for url (after redirects), or nil.
  def self.remote_size(url)
    length = http_request(Net::HTTP::Head, url, HTTP_REDIRECTS)['content-length']
    # A missing or zero length is unknown: a 0 would also divide the progress line by zero
    length.to_i.positive? ? length.to_i : nil
  rescue FetchError
    nil
  end

  def self.http_request(klass, url, limit)
    raise FetchError, "too many redirects fetching #{url}" if limit.negative?

    uri = URI(url)
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                                                   open_timeout: 30, read_timeout: 120) do |http|
      http.request(klass.new(uri))
    end
    case response
    when Net::HTTPSuccess then response
    when Net::HTTPRedirection then http_request(klass, URI.join(url, response['location']).to_s, limit - 1)
    else raise FetchError, "#{url}: HTTP #{response.code} #{response.message}"
    end
  rescue SocketError, SystemCallError, Net::OpenTimeout, Net::ReadTimeout, OpenSSL::SSL::SSLError => e
    raise FetchError, "cannot fetch #{url}: #{e.message}"
  end
end
