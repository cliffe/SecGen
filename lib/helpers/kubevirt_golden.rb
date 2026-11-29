require 'json'
require 'net/http'
require 'uri'
require 'digest'
require 'fileutils'
require 'tmpdir'
require 'open3'
require_relative 'print'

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
  HTTP_REDIRECTS = 5
  DIGESTS = { 'sha256' => Digest::SHA256, 'sha512' => Digest::SHA512, 'sha384' => Digest::SHA384,
              'sha1' => Digest::SHA1, 'md5' => Digest::MD5 }.freeze

  def self.box_cache_dir
    dir = ENV['SECGEN_BOX_CACHE'].to_s
    return dir unless dir.empty?

    File.join(ENV['XDG_CACHE_HOME'].to_s.empty? ? File.join(Dir.home, '.cache') : ENV['XDG_CACHE_HOME'],
              'secgen', 'boxes')
  end

  # What a base module says about its box, as stored in a project (no network access):
  # {'module_path', 'url', 'box', 'version', 'not_fetchable'}, or nil when it names no box URL.
  #
  # Only a base's own box, published as it is used, is fetched: one with a <vagrant_box> and no
  # <virtualbox_warning>. A base without a <vagrant_box> borrows another base's box as a stand-in
  # (Buster's <url> is the Stretch box), and a <virtualbox_warning> marks a box that is a stand-in
  # or untested (the Stretch box needs changes before it boots usefully on KubeVirt). Their golden
  # images are prepared by hand; 'not_fetchable' says why.
  def self.box_reference(base_module)
    attrs = base_module.attributes
    url = (attrs['url'] || []).first.to_s.strip
    return nil unless url.match?(%r{\Ahttps?://}i)

    box = (attrs['vagrant_box'] || []).first.to_s.strip
    warning = (attrs['virtualbox_warning'] || []).first.to_s.strip
    not_fetchable = if box.empty?
                      "the base has no Vagrant box of its own (<vagrant_box>): its <url> is a stand-in"
                    elsif !warning.empty?
                      "its box carries a <virtualbox_warning> (a stand-in or untested box): #{warning}"
                    end
    { 'module_path' => base_module.module_path,
      'url' => url,
      'box' => box,
      'version' => (attrs['vagrant_box_version'] || []).first.to_s.strip,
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

  # Fetch the box behind `reference` and upload it as golden image `image` in `namespace`.
  def self.fetch(image, namespace, reference, transport)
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

    source = resolve(reference)
    Print.info "KubeVirt: fetching golden image #{namespace}/#{image} from #{source['box']} " \
               "#{source['version']} (#{reference['module_path']})"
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
    Print.std "  #{namespace}/#{image} is ready (box kept in #{File.dirname(box)} for next time)"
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
    run!(['curl', '-fSL', '--retry', '5', '--retry-delay', '5', '--no-progress-meter',
          '-C', '-', '-o', path, source['url']])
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
  end

  # curl, tar and qemu-img run to completion (curl retries a stalled transfer itself)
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
    length.to_s.empty? ? nil : length.to_i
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
