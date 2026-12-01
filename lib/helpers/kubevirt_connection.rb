require 'fileutils'
require 'json'
require 'open3'
require 'socket'
require 'timeout'
require 'tmpdir'

require_relative 'print'

# kubectl/virtctl plumbing for the parts of the KubeVirt provider Vagrant does not cover: the
# lab namespace and the golden images (lib/helpers/kubevirt_golden.rb). The lab VMs themselves
# are the vagrant-kubevirt plugin's.
#
# Credentials never enter the project directory: kubectl and virtctl use the ambient
# KUBECONFIG unless --kubevirt-kubeconfig is given, and only that path is recorded.
class KubeVirt
  class TransportError < StandardError; end

  # A CLI ran to completion but exited non-zero. Carries the command's own streams and exit
  # status separately from the message, so a caller that inspects output (the post-provision
  # tests) never mistakes the command line in the message for something the command printed.
  class CommandFailed < TransportError
    attr_reader :stdout, :stderr, :exit_status

    def initialize(message, stdout: '', stderr: '', exit_status: nil)
      super(message)
      @stdout = stdout
      @stderr = stderr
      @exit_status = exit_status
    end
  end

  # SecGen's bases are its existing Vagrant boxes, which ship with the published Vagrant
  # "insecure" key in the vagrant user's authorized_keys - hence no key injection step is
  # needed for provisioning. That key is public knowledge by design; it is NOT a secret
  # and confers nothing beyond access to a lab VM.
  DEFAULT_SSH_KEY = File.expand_path('../resources/kubevirt/vagrant_insecure_key', __dir__)

  # Generous default: image uploads and puppet runs are both slow.
  DEFAULT_TIMEOUT = 900

  # The binaries are stored as kubectl_cmd/virtctl_cmd, not kubectl/virtctl: accessors with
  # those names would be overwritten by the kubectl(args)/virtctl(args) methods below.
  attr_accessor :namespace, :kubeconfig, :kubectl_cmd, :virtctl_cmd, :ssh_key, :verbose

  def initialize(namespace, kubeconfig: nil, kubectl: 'kubectl', virtctl: 'virtctl',
                 ssh_key: nil, verbose: false)
    self.namespace = namespace
    self.kubeconfig = kubeconfig
    self.kubectl_cmd = kubectl
    self.virtctl_cmd = virtctl
    self.ssh_key = usable_key(ssh_key.nil? || ssh_key.empty? ? DEFAULT_SSH_KEY : ssh_key)
    self.verbose = verbose
  end

  # ssh ignores a private key that group/others can read ("UNPROTECTED PRIVATE KEY FILE"), and a
  # git checkout gives the vendored key whatever the umask allows (0664 under umask 002, the
  # default for many container/dev setups). Hand ssh a 0600 copy instead of failing every login.
  #
  # The copy goes in a directory of its own made by Dir.mktmpdir (0700, unpredictable name), and
  # is created with O_EXCL|O_NOFOLLOW: a fixed name in a shared /tmp could be pre-created or
  # symlinked by another user, and the key written into their file. One copy per source key per
  # process (SecGen makes several transports), removed when the process exits.
  @key_copies = {}
  class << self
    attr_reader :key_copies
  end

  def usable_key(path)
    return path unless File.file?(path) && File.stat(path).mode.anybits?(0o077)

    KubeVirt.key_copies[path] ||= begin
      dir = Dir.mktmpdir('secgen-kubevirt-key-')
      at_exit { FileUtils.remove_entry(dir, true) }
      copy = File.join(dir, File.basename(path))
      File.open(copy, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |file|
        file.write(File.read(path))
      end
      copy
    end
  end

  # Build a transport from the command line options hash.
  def self.from_options(options)
    new(options[:kubevirtnamespace],
        kubeconfig: options[:kubevirtkubeconfig],
        kubectl: options[:kubevirtkubectl] || 'kubectl',
        virtctl: options[:kubevirtvirtctl] || 'virtctl',
        ssh_key: options[:kubevirtsshkey],
        verbose: options[:verbose])
  end

  # ---------------------------------------------------------------- process plumbing

  def cli_env
    env = {}
    kubecfg = kubeconfig.to_s
    env['KUBECONFIG'] = kubecfg unless kubecfg.empty?
    env
  end

  # kubectl with the lab namespace applied, unless the caller passes cluster_scoped: true
  # or already names a namespace itself.
  def kubectl_args(args, namespaced = true)
    return args unless namespaced

    ns = namespace.to_s
    return args if ns.empty?
    return args if args.include?('-n') || args.include?('--namespace') ||
                   args.include?('-A') || args.include?('--all-namespaces')

    ['--namespace', ns] + args
  end

  def kubectl(args, namespaced = true, options = {})
    run_cli(kubectl_cmd, kubectl_args(args, namespaced), options)
  end

  # Run a CLI, returning stdout. Raises TransportError on non-zero exit or timeout.
  # Reads stdout and stderr on separate threads: reading them in sequence deadlocks when
  # a child fills the pipe buffer of the stream we are not currently draining.
  def run_cli(binary, args, options = {})
    timeout = options[:timeout] || DEFAULT_TIMEOUT
    Print.verbose "  $ #{binary} #{args.join(' ')}" if verbose

    stdout = ''
    stderr = ''
    status = nil
    Open3.popen3(cli_env, binary.to_s, *args.map(&:to_s)) do |stdin, out, err, wait|
      begin
        stdin.write(options[:stdin_data].to_s)
      rescue Errno::EPIPE
        # A command that never reads stdin (e.g. most kubectl verbs) may exit first.
      end
      begin
        stdin.close
      rescue StandardError
        nil
      end
      out_reader = Thread.new { out.read.to_s }
      err_reader = Thread.new { err.read.to_s }
      begin
        Timeout.timeout(timeout) do
          stdout = out_reader.value
          stderr = err_reader.value
          status = wait.value
        end
      rescue Timeout::Error
        begin
          Process.kill('KILL', wait.pid)
        rescue StandardError
          nil
        end
        raise TransportError, "#{binary} #{args.join(' ')} timed out after #{timeout}s"
      end
    end

    if status.nil? || !status.success?
      code = status.nil? ? 'unknown' : status.exitstatus
      detail = stderr.strip.empty? ? stdout.strip : stderr.strip
      raise CommandFailed.new("#{binary} #{args.join(' ')} failed (exit #{code}): #{detail}",
                              stdout: stdout, stderr: stderr, exit_status: status&.exitstatus)
    end
    stdout
  end

  # ---------------------------------------------------------------- object operations

  def apply(manifest_yaml, options = {})
    kubectl(['apply', '-f', '-'], true, options.merge(stdin_data: manifest_yaml))
  end

  def namespace_exists?
    !kubectl(['get', 'namespace', namespace, '-o', 'jsonpath={.metadata.name}'], false,
             timeout: 60).strip.empty?
  rescue TransportError
    false
  end

  def ensure_namespace
    return true if namespace_exists?

    kubectl(['create', 'namespace', namespace], false)
    true
  end

  def wait_until(description, timeout: 300, interval: 5)
    deadline = Time.now + timeout
    loop do
      return true if yield
      raise TransportError, "timed out after #{timeout}s waiting for #{description}" if Time.now > deadline

      sleep interval
    end
  end

  # ---------------------------------------------------------------- port-forwards

  def free_port
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    server.close
    port
  end

  def tcp_open?(host, port, timeout = 2)
    socket = Socket.tcp(host, port, connect_timeout: timeout)
    socket.close
    true
  rescue StandardError
    false
  end

  # A kubectl port-forward to a Service (e.g. CDI's upload proxy) for the duration of the
  # block, which is given the local port.
  def with_service_port_forward(service_namespace, service, service_port, wait: 30)
    local_port = free_port
    pid = Process.spawn(cli_env, kubectl_cmd.to_s, '--namespace', service_namespace.to_s, 'port-forward',
                        "svc/#{service}", "#{local_port}:#{service_port}", out: File::NULL, err: File::NULL)
    begin
      wait_until("port-forward to #{service_namespace}/#{service}:#{service_port} to come up",
                 timeout: wait, interval: 1) { tcp_open?('127.0.0.1', local_port, 1) }
      yield local_port
    ensure
      terminate(pid)
    end
  end

  def terminate(pid)
    return if pid.nil?

    Process.kill('TERM', pid)
    begin
      Timeout.timeout(10) { Process.wait(pid) }
    rescue Timeout::Error
      begin
        Process.kill('KILL', pid)
      rescue StandardError
        nil
      end
    rescue Errno::ECHILD
      nil
    end
  rescue Errno::ESRCH
    nil
  rescue Errno::EPERM, Errno::EACCES => e
    # Cleanup runs in ensure blocks: raising here would hide the error that got us there. Still
    # try SIGKILL, and reap the child if it has gone, so it is not left behind as a zombie.
    killed = begin
      Process.kill('KILL', pid)
      true
    rescue StandardError
      false
    end
    reaped = begin
      Timeout.timeout(killed ? 10 : 1) { Process.wait(pid) }
      true
    rescue Timeout::Error, Errno::ECHILD
      false
    end
    unless reaped
      Print.err "could not stop process #{pid} (#{e.message}): it is still running, and holds its port " \
                "until it is stopped by hand (kill #{pid})"
    end
  end
end
