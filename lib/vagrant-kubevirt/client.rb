require "json"
require "open3"
require "shellwords"
require "timeout"

module VagrantPlugins
  module Kubevirt
    # A thin wrapper over the kubectl and virtctl binaries. The plugin drives the cluster through
    # them rather than through a Ruby Kubernetes client, so it uses whatever auth the kubeconfig
    # has (exec plugins, OIDC, client certs) and adds no gems to Vagrant's embedded Ruby.
    class Client
      DEFAULT_TIMEOUT = 120

      attr_reader :namespace

      def initialize(config, logger: nil)
        @config = config
        @namespace = config.namespace
        @logger = logger
      end

      def self.for(machine)
        new(machine.provider_config, logger: Log4r::Logger.new("vagrant_kubevirt::client"))
      end

      # ---------------------------------------------------------------- generic

      def kubectl(args, namespaced: true, stdin: nil, timeout: DEFAULT_TIMEOUT, allow_fail: false)
        run(tool_path(@config.kubectl, "kubectl"), kubectl_args(args, namespaced),
            stdin: stdin, timeout: timeout, allow_fail: allow_fail)
      end

      def virtctl(args, timeout: DEFAULT_TIMEOUT, allow_fail: false)
        run(tool_path(@config.virtctl, "virtctl"), global_args + ["--namespace", @namespace] + args,
            timeout: timeout, allow_fail: allow_fail)
      end

      def get_json(kind, name, namespaced: true)
        out = kubectl(["get", kind, name, "-o", "json", "--ignore-not-found"],
                      namespaced: namespaced)
        out.strip.empty? ? nil : JSON.parse(out)
      end

      def list_json(kind, selector: nil, namespaced: true)
        args = ["get", kind, "-o", "json"]
        args += ["-l", selector] if selector
        JSON.parse(kubectl(args, namespaced: namespaced)).fetch("items", [])
      end

      def apply(objects, namespaced: true)
        payload = JSON.generate("apiVersion" => "v1", "kind" => "List", "items" => Array(objects))
        # Machines come up in parallel and share lab networks, so two can apply the same object
        # at once; kubectl apply's get-then-create then fails the loser with AlreadyExists.
        # Re-applying is the fix: the object exists now, so the retry patches it.
        attempts = 0
        begin
          attempts += 1
          kubectl(["apply", "-f", "-"], namespaced: namespaced, stdin: payload)
        rescue Errors::KubectlError => e
          raise unless attempts < 4 && e.message.include?("AlreadyExists")
          sleep(rand * 2)
          retry
        end
        Array(objects).size
      end

      def create(object, namespaced: true)
        kubectl(["create", "-f", "-"], namespaced: namespaced, stdin: JSON.generate(object))
      end

      def delete(kind, name, namespaced: true, wait: false)
        kubectl(["delete", kind, name, "--ignore-not-found", "--wait=#{wait}"], namespaced: namespaced)
      end

      def patch(kind, name, patch, type: "merge", namespaced: true)
        kubectl(["patch", kind, name, "--type", type, "-p", JSON.generate(patch)],
                namespaced: namespaced)
      end

      def api_group_served?(group)
        kubectl(["api-versions"], namespaced: false).lines.any? { |l| l.start_with?("#{group}/") }
      end

      def nodes
        list_json("nodes", namespaced: false)
      end

      def services_cluster_ips
        list_json("services", namespaced: false).flat_map do |svc|
          Array(svc.dig("spec", "clusterIPs") || svc.dig("spec", "clusterIP"))
        end.reject { |ip| ip.nil? || ip == "None" || ip.empty? }
      end

      # Poll a block until it returns truthy. The block's last falsy reason (a String it returns
      # via `next [false, why]`) ends up in the timeout error.
      def wait_until(what, timeout:, interval: 5)
        deadline = Time.now + timeout
        detail = ""
        loop do
          result = yield
          ok, why = result.is_a?(Array) ? result : [result, nil]
          return ok if ok
          detail = why.to_s if why
          if Time.now > deadline
            raise Errors::WaitTimeout, what: what, timeout: timeout, detail: detail
          end
          sleep interval
        end
      end

      # ---------------------------------------------------------------- ssh

      # The ProxyCommand that reaches the guest's sshd through the KubeVirt API server
      # (virtctl port-forward --stdio). Nothing is exposed: no Service, no NodePort.
      def ssh_proxy_command(vm_name, port = 22)
        cmd = [tool_path(@config.virtctl, "virtctl")] + global_args +
              ["port-forward", "--stdio=true", "vmi/#{vm_name}.#{@namespace}", port.to_s]
        cmd.map { |a| Shellwords.escape(a) }.join(" ")
      end

      private

      def kubectl_args(args, namespaced)
        global_args + (namespaced ? ["--namespace", @namespace] : []) + args
      end

      def global_args
        a = []
        a += ["--kubeconfig", @config.kubeconfig] if @config.kubeconfig
        a += ["--context", @config.context] if @config.context
        a
      end

      def tool_path(configured, tool)
        return configured if configured.include?("/") && File.executable?(configured)
        found = ENV["PATH"].to_s.split(File::PATH_SEPARATOR).map { |d| File.join(d, configured) }
                           .find { |p| File.executable?(p) && !File.directory?(p) }
        raise Errors::ToolMissing, tool: tool, path: configured unless found
        found
      end

      def run(binary, args, stdin: nil, timeout: DEFAULT_TIMEOUT, allow_fail: false)
        printable = ([File.basename(binary)] + args).join(" ")
        @logger&.debug("exec: #{printable}")
        stdout = stderr = ""
        status = nil
        Open3.popen3(binary, *args) do |i, o, e, t|
          i.write(stdin) if stdin
          i.close
          out_reader = Thread.new { o.read }
          err_reader = Thread.new { e.read }
          unless t.join(timeout)
            Process.kill("TERM", t.pid) rescue nil
            t.join(5) || (Process.kill("KILL", t.pid) rescue nil)
            raise Errors::KubectlError, tool: File.basename(binary), status: "timeout after #{timeout}s",
                                        command: printable, stderr: ""
          end
          stdout = out_reader.value.to_s
          stderr = err_reader.value.to_s
          status = t.value
        end
        if !status.success? && !allow_fail
          raise Errors::KubectlError, tool: File.basename(binary), status: status.exitstatus,
                                      command: printable, stderr: stderr.strip
        end
        allow_fail ? [stdout, stderr, status] : stdout
      end
    end
  end
end
