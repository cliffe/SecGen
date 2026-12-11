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
# An arm64 lab's golden images come from distribution cloud images instead (see cloud_reference):
# the cloud image is uploaded, booted on an arm64 node with cloud-init creating the vagrant user,
# and a derive script turns it into the base, as above.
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

  # The public halves of lib/resources/kubevirt/vagrant_insecure_key{,_rsa} (Vagrant's published
  # insecure keys): a cloud image builder's vagrant user takes both
  VAGRANT_INSECURE_PUBLIC_KEYS = [
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIN1YdxBpNlzxDqfJyw/QKow1F+wvG9hXGoqiysfJOn5Y vagrant insecure public key',
    'ssh-rsa AAAAB3NzaC1yc2EAAAABIwAAAQEA6NF8iallvQVp22WDkTkyrtvp9eWW6A8YVr+kz4TjGYe7gHzIw+niNltGEFHzD8+v1I2YJ6oXevct1YeS0o9HZyN1Q9qgCgzUFtdOKLv6IedplqoPkcmF0aYet2PkEDo3MlTBckFXPITAMzF8dJSIFo9D8HfdOV0IAdx4O7PtixWKn5y2hMNG0zQPyUecp4pzC6kivAIhyfHilFR61RGL+GPXQ2MWZWFYbAGjyiYJnAmCP3NOTd0jMZEnDkbUvxhMmBYSdETk1rRgm+R4LOzFUGaHqHDLKLX+FIPKcF96hrucXzcWyLbIbEgE98OHlnVYCzRdK8jlqm8tehUc9c9WhQ== vagrant insecure public key'
  ].freeze

  # A derived image's builder VM size when the base names none (a cloud image is ~3 GiB)
  DEFAULT_CLOUD_DISK_SIZE = '40Gi'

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

  # What a base module says about its golden image for `arch` from a cloud image (no network
  # access): {'kind' => 'cloud', 'arch', 'module_path', 'url', 'checksum_type', 'checksum',
  # 'derive_script', 'disk_size', 'overlay', 'not_fetchable'}, or nil when it names no source.
  def self.cloud_reference(base_module, arch)
    attrs = base_module.attributes
    get = ->(name) { (attrs["kubevirt_#{arch}_#{name}"] || []).first.to_s.strip }
    url = get.call('source')
    return nil unless url.match?(%r{\Ahttps?://}i)

    checksum_type, checksum = get.call('source_checksum').split(':', 2)
    derive_script = get.call('derive_script')
    not_fetchable = if derive_script.empty?
                      "it names no <kubevirt_#{arch}_derive_script> to turn the cloud image into the base"
                    elsif checksum.to_s.empty?
                      "its cloud image has no <kubevirt_#{arch}_source_checksum> (type:hex)"
                    end
    disk_size = get.call('disk_size')
    { 'kind' => 'cloud', 'arch' => arch, 'module_path' => base_module.module_path, 'url' => url,
      'checksum_type' => checksum_type.to_s.downcase, 'checksum' => checksum.to_s.downcase,
      'derive_script' => derive_script, 'disk_size' => disk_size.empty? ? DEFAULT_CLOUD_DISK_SIZE : disk_size,
      'overlay' => get.call('overlay'), 'not_fetchable' => not_fetchable }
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
  def self.fetch(image, namespace, reference, transport, nameservers: ['1.1.1.1'], tolerations: [],
                 builder_memory: nil)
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
      derive(image, namespace, reference, transport, nameservers, tolerations, builder_memory)
    end
  end

  # Derive golden image `image` from the stand-in box behind `reference`:
  #   1. upload the box as <image>-derive-src
  #   2. boot builder VM <image>-derive on a clone of it, its NIC at VirtualBox's PCI slot
  #   3. run the derive script in it as root (detached, polled: a dist-upgrade takes a while),
  #      then reboot it and check SecGen's own key logs in
  #   4. stop it and clone its disk into <image>; delete the builder and the source
  # A failed script leaves the builder VM for inspection; the next attempt starts afresh.
  def self.derive(image, namespace, reference, transport, nameservers, tolerations = [], builder_memory = nil)
    cloud = reference['kind'] == 'cloud'
    script = File.expand_path(reference['derive_script'], ROOT_DIR)
    raise FetchError, "the derive script #{script} (#{reference['module_path']}) does not exist" unless File.file?(script)

    # The derived image must take the key lab builds log in with. The derive script installs
    # Vagrant's ed25519 insecure key (the default); a --kubevirt-ssh-key's public half is added.
    default_key = transport.usable_key(KubeVirt::DEFAULT_SSH_KEY)
    secgen_key = transport.ssh_key.to_s.empty? ? default_key : transport.ssh_key
    secgen_pub = secgen_key == default_key ? nil : public_key(secgen_key)

    source = "#{image}-derive-src"
    builder = "#{image}-derive"
    overlay = reference['overlay'].to_s.empty? ? nil : File.expand_path(reference['overlay'], ROOT_DIR)
    raise FetchError, "the overlay #{overlay} (#{reference['module_path']}) is not a directory" if overlay && !File.directory?(overlay)

    Print.info "KubeVirt: deriving golden image #{namespace}/#{image} (#{reference['module_path']}) by " \
               "running #{reference['derive_script']} in #{cloud ? "its #{reference['arch']} cloud image" : 'its stand-in box'}"
    kube = ->(args, timeout: 120) { transport.kubectl(args + ['--namespace', namespace], false, timeout: timeout) }
    kube.call(['delete', 'vm', builder, '--ignore-not-found', '--wait=true'], timeout: 300)
    kube.call(['delete', 'dv', "#{builder}-root", source, '--ignore-not-found', '--wait=true'], timeout: 300)

    cloud ? fetch_cloud_image(source, namespace, reference, transport) : fetch_box(source, namespace, reference, transport)
    source_size = kube.call(['get', 'pvc', source, '-o', 'jsonpath={.status.capacity.storage}']).strip

    Print.std "  booting builder VM #{namespace}/#{builder}#{cloud ? " (#{reference['arch']})" : ''}"
    transport.kubectl(['apply', '--namespace', namespace, '-f', '-'], false,
                      stdin_data: builder_manifest(builder, namespace, source, source_size, nameservers,
                                                   cloud ? reference : nil, tolerations, builder_memory))
    # A stand-in box only takes the RSA insecure key; cloud-init gives the cloud image's vagrant
    # user both halves
    login_key = cloud ? default_key : transport.usable_key(DERIVE_SSH_KEY)
    guest = ->(command, key: login_key, timeout: 300) { builder_ssh(transport, namespace, builder, key, command, timeout) }
    wait_for_ssh(transport, guest, builder)
    copy_overlay(transport, namespace, builder, login_key, guest, overlay) if overlay

    Print.std "  running #{File.basename(script)} in the builder (a dist-upgrade: this can take an hour)"
    transport.run_cli(transport.virtctl_cmd,
                      ['--namespace', namespace, 'scp'] + builder_ssh_args(login_key) +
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
    Print.std "  derived: #{guest.call('. /etc/os-release; echo "$PRETTY_NAME ($(uname -m))"', key: secgen_key).strip}"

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

  # Copy a directory's contents over / in the builder (as root, owned by root)
  def self.copy_overlay(transport, namespace, builder, key, guest, overlay)
    Print.std "  copying #{overlay.delete_prefix("#{ROOT_DIR}/")} over / in the builder"
    Dir.mktmpdir('secgen-overlay-') do |tmp|
      archive = File.join(tmp, 'overlay.tar.gz')
      run!(['tar', '-czf', archive, '--owner=0', '--group=0', '-C', overlay, '.'])
      transport.run_cli(transport.virtctl_cmd,
                        ['--namespace', namespace, 'scp'] + builder_ssh_args(key) +
                          [archive, "vagrant@vm/#{builder}:/tmp/secgen-overlay.tar.gz"], timeout: 300)
    end
    guest.call('sudo tar -xzf /tmp/secgen-overlay.tar.gz -C / --no-same-owner --no-overwrite-dir && rm -f /tmp/secgen-overlay.tar.gz')
  end

  # Download a cloud image, verify it, and upload it as PVC `pvc`, the disk grown to the
  # reference's disk_size (the guest grows its root filesystem on first boot). A .tar.xz (Kali's
  # cloud images) holds a raw disk, converted to qcow2 to keep the upload small.
  def self.fetch_cloud_image(pvc, namespace, reference, transport)
    source = { 'url' => reference['url'], 'checksum_type' => reference['checksum_type'], 'checksum' => reference['checksum'] }
    Print.std "  cloud image: #{File.basename(URI(source['url']).path)}"
    file = download(source)
    gib = disk_size_gib(reference['disk_size'])
    if file.end_with?('.qcow2', '.img')
      upload(transport, namespace, pvc, file, gib)
    else
      Dir.mktmpdir('secgen-golden-', File.dirname(file)) do |tmp|
        Print.std '  extracting the disk'
        run!(['tar', '-xf', file, '-C', tmp])
        disk = Dir.glob(File.join(tmp, '**', '*.{raw,img,qcow2}')).first
        raise FetchError, "#{File.basename(file)} holds no disk image (.raw, .img or .qcow2)" if disk.nil?

        qcow2 = File.join(tmp, 'disk.qcow2')
        Print.std "  converting #{File.basename(disk)} to qcow2"
        run!(['qemu-img', 'convert', '-O', 'qcow2', disk, qcow2])
        File.delete(disk)
        upload(transport, namespace, pvc, qcow2, gib)
      end
    end
    Print.std "  uploaded (the image is kept in #{File.dirname(file)} for next time)"
  end

  # '40Gi' / '40G' / '40' -> 40
  def self.disk_size_gib(size)
    match = size.to_s.strip.match(/\A(\d+)\s*(Gi|G)?\z/)
    raise FetchError, "disk size '#{size}' is not a whole number of GiB (e.g. 40Gi)" if match.nil?

    match[1].to_i
  end

  # cloud-init user data for a cloud image builder: the vagrant user (passwordless sudo,
  # password vagrant, Vagrant's insecure keys), and nothing else; the derive script does the rest
  def self.cloud_user_data
    pubs = VAGRANT_INSECURE_PUBLIC_KEYS
    <<~USERDATA
      #cloud-config
      users:
        - name: vagrant
          shell: /bin/bash
          groups: [sudo]
          sudo: ALL=(ALL) NOPASSWD:ALL
          lock_passwd: false
          plain_text_passwd: vagrant
          ssh_authorized_keys:
      #{pubs.map { |k| "      - #{k}" }.join("\n")}
      ssh_pwauth: false
      package_update: false
      package_upgrade: false
    USERDATA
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

  # `cloud`: the cloud reference for a cloud image builder (its architecture, cloud-init), or nil
  # for a stand-in box (amd64, its NIC at VirtualBox's slot)
  def self.builder_manifest(builder, namespace, source, size, nameservers, cloud = nil, tolerations = [],
                            memory = nil)
    arm64 = cloud && cloud['arch'] == 'arm64'
    interface = { 'name' => 'default', 'masquerade' => {} }
    interface['pciAddress'] = DERIVE_PCI_ADDRESS unless cloud
    volumes = [{ 'name' => 'root', 'dataVolume' => { 'name' => "#{builder}-root" } }]
    disks = [{ 'name' => 'root', 'disk' => { 'bus' => 'virtio' } }]
    if cloud
      volumes << { 'name' => 'cloudinit', 'cloudInitNoCloud' => { 'userData' => cloud_user_data } }
      disks << { 'name' => 'cloudinit', 'disk' => { 'bus' => 'virtio' } }
    end
    # a cloud image builder installs a desktop: more memory than a stand-in's dist-upgrade
    # (--kubevirt-builder-memory overrides it, e.g. on a small node)
    memory = memory.to_s.empty? ? (cloud ? '8192Mi' : '2048Mi') : memory
    domain = { 'machine' => { 'type' => arm64 ? 'virt' : 'q35' }, 'cpu' => { 'cores' => cloud ? 4 : 2 },
               'memory' => { 'guest' => memory },
               'devices' => { 'disks' => disks, 'interfaces' => [interface] } }
    domain['firmware'] = { 'bootloader' => { 'efi' => { 'secureBoot' => false } } } if arm64
    pod_spec = { 'dnsPolicy' => 'None', 'dnsConfig' => { 'nameservers' => nameservers },
                 'domain' => domain, 'networks' => [{ 'name' => 'default', 'pod' => {} }], 'volumes' => volumes }
    if cloud
      pod_spec['architecture'] = cloud['arch']
      pod_spec['tolerations'] = tolerations unless tolerations.empty?
    end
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
          'spec' => pod_spec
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
                       :builder_manifest, :golden_clone_manifest, :copy_overlay, :cloud_user_data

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
