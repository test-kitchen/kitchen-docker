#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#    http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

require "spec_helper"
require "kitchen/provisioner/dummy"
require "kitchen/verifier/dummy"
require "kitchen/verifier/shell"
require "tmpdir"

describe Kitchen::Driver::Docker, "publication" do
  let(:repository) { "registry.example.org:5000/team/app" }
  let(:tag) { "#{repository}:1.2.3" }
  let(:digest) { "sha256:#{"d" * 64}" }
  let(:reference) { "#{repository}@#{digest}" }
  let(:container_id) { "c" * 64 }
  let(:image) { "sha256:#{"a" * 64}" }
  let(:base) { "sha256:#{"b" * 64}" }
  let(:state) do
    { container_id: container_id, docker_publish_container_id: container_id, image_id: base, last_action: "verify" }
  end
  let(:config) do
    { publish_ready: true, publish_repository: repository, publish_version: "1.2.3",
      dockerfile: __FILE__, build_context: false, run_command: "sleep infinity", socket: nil, wait_for_transport: false }
  end
  let(:transport) { Kitchen::Transport::Docker.new(socket: nil) }
  let(:verifier) { Kitchen::Verifier::Shell.new(remote_exec: true, command: "test -f /release-marker") }
  let(:platform) { Kitchen::Platform.new(name: "linux") }
  let(:driver) do
    described_class.new(config).tap do |d|
      instance = instance_double(Kitchen::Instance, transport: transport, verifier: verifier, platform: platform,
        name: "default-linux", logger: Kitchen.logger)
      allow(d).to receive(:windows_os?).and_return(false)
      allow(d).to receive(:info)
      allow(d).to receive(:warn)
      transport.finalize_config!(instance)
      verifier.finalize_config!(instance)
      d.finalize_config!(instance)
    end
  end

  it "does not offer a clean build on ordinary instances or for a truthy string" do
    expect(described_class.new).not_to respond_to(:publish)
    expect(described_class.new(publish_ready: "false")).not_to respond_to(:publish)
  end

  if Kitchen::Instance.method_defined?(:build) && File.executable?("/bin/bash")
    it "blocks build and publish when a verifier reads stdin before exiting 47" do
      Dir.mktmpdir do |root|
        # Stand in for docker exec -i CONTAINER, running the guest shell locally.
        binary = File.join(root, "docker")
        File.write(binary, "#!/bin/sh\nshift 3\nexec \"$@\"\n")
        File.chmod(0700, binary)
        state_file = Kitchen::StateFile.new(root, "default-linux")
        subject_driver = described_class.new(config.merge(binary: binary))
        instance = Kitchen::Instance.new(
          suite: Kitchen::Suite.new(name: "default"), platform: Kitchen::Platform.new(name: "linux"),
          driver: subject_driver, provisioner: Kitchen::Provisioner::Dummy.new,
          transport: Kitchen::Transport::Docker.new(binary: binary, socket: nil, username: nil),
          verifier: Kitchen::Verifier::Shell.new(remote_exec: true, command: "cat >/dev/null\nexit 47\n"),
          state_file: state_file, lifecycle_hooks: Kitchen::LifecycleHooks.new({}, state_file)
        )
        allow(subject_driver.send(:container)).to receive(:create) { |data| data[:container_id] = container_id }
        expect(subject_driver).not_to receive(:publish)
        expect { instance.build }.to raise_error(Kitchen::ActionFailed, /returned 47/)
        expect(state_file.read[:container_id]).to eq container_id
        expect { instance.publish }.to raise_error(Kitchen::ActionFailed, /verify successfully/)
      end
    end
  end

  it "withholds the hook before the first destroy if the non-SSH command is missing" do
    config.delete(:run_command)
    expect(driver).not_to respond_to(:publish)
    expect(driver).to respond_to(:destroy)
    expect { driver.create({}) }.to raise_error(Kitchen::ActionFailed, /non-SSH/)
  end

  it "refuses the default local context even with a custom Dockerfile" do
    config.delete(:build_context)
    expect(driver).not_to respond_to(:publish)
    expect { driver.create({}) }.to raise_error(Kitchen::ActionFailed, /build_context/)
  end

  it "requires an attached transport for streamed commands" do
    allow(self).to receive(:transport).and_return(Kitchen::Transport::Docker.new(detach: true))
    expect(driver).not_to respond_to(:publish)
  end

  context "with hardened verification enabled" do
    before { config[:publish_hardened_verify] = true }

    it "rejects host-side Shell verification before a clean build can start" do
      allow(self).to receive(:verifier).and_return(Kitchen::Verifier::Shell.new)
      expect(driver).not_to respond_to(:publish)
      expect { driver.create({}) }.to raise_error(Kitchen::ActionFailed, /remote_exec: true/)
    end

    it "rejects a verifier other than the built-in Shell verifier" do
      allow(self).to receive(:verifier).and_return(Kitchen::Verifier::Dummy.new)
      expect(driver).not_to respond_to(:publish)
    end

    it "rejects an empty guest command" do
      allow(self).to receive(:verifier).and_return(Kitchen::Verifier::Shell.new(remote_exec: true, command: " "))
      expect { driver.create({}) }.to raise_error(Kitchen::ActionFailed, /non-empty guest shell command/)
    end

    it "rejects a transport that would restore capabilities on exec" do
      allow(self).to receive(:transport).and_return(Kitchen::Transport::Docker.new(socket: nil, privileged: true))
      expect { driver.create({}) }.to raise_error(Kitchen::ActionFailed, /without detach, tty or privileged/)
    end

    it "rejects a transport connecting to a different Docker socket" do
      allow(self).to receive(:transport).and_return(Kitchen::Transport::Docker.new(socket: "unix:///wrong.sock"))
      expect { driver.create({}) }.to raise_error(Kitchen::ActionFailed, /matching Docker client settings/)
    end

    it "rejects a string in place of the opt-in boolean" do
      config[:publish_hardened_verify] = "true"
      expect { driver.create({}) }.to raise_error(Kitchen::ActionFailed, /true or false/)
    end
  end

  it "marks only a fresh build, never a reused image or container" do
    container = instance_double(Kitchen::Docker::Container::Linux)
    allow(driver).to receive(:container).and_return(container)
    allow(container).to receive(:create) { |data| data[:container_id] = container_id }
    fresh = {}
    driver.create(fresh)
    expect(fresh[:docker_publish_container_id]).to eq container_id
    [{ image_id: base }, { container_id: container_id }].each do |data|
      driver.create(data)
      expect(data).not_to have_key(:docker_publish_container_id)
    end
  end

  describe "#publish" do
    let(:calls) { [] }
    let(:source) { "#{container_id} #{base} linux true 0" }
    let(:env_names) { "PATH\nLANG" }
    let(:push_output) { "Pushed\n1.2.3: digest: #{digest} size: 530\n" }
    let(:pulled) { image }
    let(:prefix) { ["docker"] }
    let(:failures) { {} }
    let(:docker_host) { nil }

    def result(stdout = "", status: 0, stderr: "")
      instance_double(Mixlib::ShellOut, run_command: nil, exitstatus: status, stdout: stdout, stderr: stderr)
    end

    # Model the two independent tag stores at the actual process boundary.
    def respond_to_docker(args)
      return failures[args.first].call if failures.key?(args.first)

      case args.first
      when "container" then result(args.fetch(3).include?(".Config.Env") ? env_names : source)
      when "context" then result(docker_host)
      when "commit" then result("#{image}\n", stderr: "warning")
      when "tag"
        @local = args[1]
        result
      when "buildx"
        return result(@remote) if @remote

        result(status: 1, stderr: "ERROR: #{tag}: not found\n")
      when "image"
        case args[1]
        when "inspect"
          return result(pulled) if args.last == reference
          return result(@local) if @local

          result("\n", status: 1, stderr: "Error response from daemon: No such image: #{tag}\n")
        when "rm"
          @local = nil
          result
        end
      when "push"
        @remote = digest
        result(push_output)
      when "pull", "run" then result
      else raise "Unexpected call #{args.inspect}"
      end
    end

    before do
      allow(Mixlib::ShellOut).to receive(:new) do |*argv|
        if argv.first == "trivy"
          calls << argv
          next failures.fetch("trivy").call
        end

        if argv.last.is_a?(Hash)
          @exec_options = argv.pop
          argv = Shellwords.split(argv.fetch(0))
        end
        docker_prefix = prefix.dup
        docker_prefix += ["-H", docker_host] if docker_host && !argv.include?("context")
        expect(argv.shift(docker_prefix.size)).to eq docker_prefix
        calls << argv
        respond_to_docker(argv)
      end
    end

    it "commits without a tag, publishes one version and smoke tests the exact registry digest" do
      expect(driver).to receive(:info).with("[Docker] Published #{reference}")
      expect(driver.publish(state.freeze)).to eq reference
      expect(calls).to include(["commit", container_id], ["tag", image, tag], ["push", tag], ["pull", reference])
      expect(calls.last).to start_with("run", "--rm", "--pull=never", "--network=none")
      expect(calls.last.last).to eq reference
      expect(@local).to eq image
      expect(calls.map(&:first)).not_to include("context", "trivy", "create", "start", "exec")
    end

    context "with hardened verification" do
      let(:verification_id) { "e" * 64 }
      let(:verification_name) { "kitchen-hardened-12345678-1234-1234-1234-1234567890ab" }
      let(:inspect_format) { '{{.Id}} {{.Image}} {{.Name}} {{index .Config.Labels "org.test-kitchen.hardened-verification"}}' }
      let(:inspect_created) { ["container", "inspect", "--format", inspect_format, verification_id] }
      let(:inspect_name) { ["container", "inspect", "--format", inspect_format, verification_name] }
      let(:owned_container) { "#{verification_id} #{image} /#{verification_name} #{verification_name}" }
      let(:cleanup) { ["container", "rm", "--force", "--volumes", verification_id] }
      let(:capture_result) { result(verification_id) }
      let(:exec_result) do
        result.tap { |command| allow(command).to receive_messages(error!: nil, execution_time: 1) }
      end

      before do
        config[:publish_hardened_verify] = true
        allow(SecureRandom).to receive(:uuid).and_return(verification_name.delete_prefix("kitchen-hardened-"))
        allow(self).to receive(:respond_to_docker).and_wrap_original do |original, args|
          case args
          when inspect_created then result(owned_container)
          when cleanup, ["start", verification_id] then result
          else
            case args.first
            when "create" then capture_result
            when "exec" then exec_result
            else original.call(args)
            end
          end
        end
      end

      it "runs the configured verifier against the committed image before any tag or push" do
        expect(driver.publish(state.freeze)).to eq reference
        create = ["create", "--name", verification_name, "--label", "org.test-kitchen.hardened-verification=#{verification_name}",
          "--pull=never", "--network=none", "--read-only",
          "--cap-drop=ALL", "--security-opt=no-new-privileges", image]
        execute = ["exec", "-i", "-u", "kitchen", verification_id, "/bin/bash", "-c",
          "exec /bin/bash /dev/fd/3 3<&0 </dev/null"]
        commit_index = calls.index(["commit", container_id])
        expect(calls.slice(commit_index, 7)).to eq [calls[commit_index], create, inspect_created,
                                                   ["start", verification_id], execute, inspect_created, cleanup]
        expect(@exec_options[:input]).to eq verifier[:command]
        expect(calls.drop(commit_index + 7)).to include(["tag", image, tag], ["push", tag])
        expect(calls.last.last).to eq reference
      end

      it "cleans up the fresh container and skips tagging and pushing if the verifier fails" do
        allow(exec_result).to receive(:error!).and_raise(Mixlib::ShellOut::ShellCommandFailed, "verifier exited 47")
        expect { driver.publish(state.freeze) }.to raise_error(Kitchen::ActionFailed, /Hardened image verification failed: .*47/)
        expect(calls.last).to eq cleanup
        expect(calls.map(&:first)).not_to include("tag", "push", "pull")
        expect(@local).to be_nil
        expect(@remote).to be_nil
      end

      it "finds the owned container by name and cleans up by ID if create returns an invalid ID" do
        allow(self).to receive(:capture_result).and_return(result("invalid ID"))
        expect(self).to receive(:respond_to_docker).with(inspect_name).and_return(result(owned_container))
        expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /did not return a hardened verification container ID/)
        expect(calls.last).to eq cleanup
        expect(calls.map(&:first)).not_to include("exec", "tag", "push")
      end

      it "treats a confirmed missing container as already cleaned up after a create failure" do
        allow(self).to receive(:capture_result).and_return(result(status: 1))
        allow(self).to receive(:respond_to_docker).with(inspect_name)
          .and_return(result(status: 1, stderr: "Error response from daemon: No such container: #{verification_name}"))
        expect(driver).not_to receive(:warn)
        expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Docker create failed/)
        expect(calls).not_to include(cleanup)
      end

      it "leaves an unrelated container with the same name alone after a lost create response" do
        allow(self).to receive(:capture_result).and_raise(Mixlib::ShellOut::CommandTimeout, "lost acknowledgement")
        allow(self).to receive(:respond_to_docker).with(inspect_name)
          .and_return(result("#{verification_id} #{image} /#{verification_name} other-owner"))
        expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Could not run Docker create/)
        expect(calls).not_to include(cleanup)
        expect(calls.map(&:first)).not_to include("tag", "push")
      end

      it "never starts, verifies or removes the source ID returned by Docker create" do
        allow(self).to receive(:capture_result).and_return(result(container_id))
        allow(self).to receive(:respond_to_docker).with(inspect_name)
          .and_return(result("#{container_id} #{image} /#{verification_name} #{verification_name}"))
        expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /returned the source container ID/)
        expect(calls).not_to include(["container", "inspect", "--format", inspect_format, container_id])
        expect(calls.map { |args| args.first(2) }).not_to include(%w{container rm})
        expect(calls.map(&:first)).not_to include("start", "exec", "tag", "push")
      end

      it "rejects an unrelated valid ID and cleans up only the container owned by the attempt" do
        unrelated = "f" * 64
        allow(self).to receive(:capture_result).and_return(result(unrelated))
        allow(self).to receive(:respond_to_docker).with(["container", "inspect", "--format", inspect_format, unrelated])
          .and_return(result("#{unrelated} #{image} /elsewhere other-owner"))
        allow(self).to receive(:respond_to_docker).with(inspect_name).and_return(result(owned_container))
        expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /could not confirm ownership/)
        expect(calls.select { |args| args.first(2) == %w{container rm} }).to eq [cleanup]
        expect(calls.map(&:first)).not_to include("start", "exec", "tag", "push")
      end

      it "rejects a matching name and label on a container from a different image" do
        other_image = result(owned_container.sub(image, base))
        allow(self).to receive(:respond_to_docker).with(inspect_created).and_return(other_image)
        allow(self).to receive(:respond_to_docker).with(inspect_name).and_return(other_image)
        expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /could not confirm ownership/)
        expect(calls).not_to include(cleanup)
        expect(calls.map(&:first)).not_to include("start", "exec", "tag", "push")
      end

      it "leaves a renamed verification container alone and skips push" do
        renamed = "#{verification_id} #{image} /different-name #{verification_name}"
        allow(self).to receive(:respond_to_docker).with(inspect_created).and_return(result(owned_container), result(renamed))
        expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /could not confirm ownership/)
        expect(calls.map(&:first)).to include("exec")
        expect(calls).not_to include(cleanup)
        expect(calls.map(&:first)).not_to include("tag", "push")
      end

      it "keeps the verifier failure when container cleanup also fails" do
        allow(exec_result).to receive(:error!).and_raise(Mixlib::ShellOut::ShellCommandFailed, "verifier exited 47")
        allow(self).to receive(:respond_to_docker).with(cleanup).and_return(result(status: 1))
        expect(driver).to receive(:warn).with(/Could not remove hardened verification container/)
        expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /verifier exited 47/)
        expect(calls.map(&:first)).not_to include("tag", "push")
      end

      it "blocks publication when Docker cannot confirm cleanup after a successful verifier" do
        allow(self).to receive(:respond_to_docker).with(cleanup).and_return(result(status: 1))
        expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Docker container failed for #{verification_name}/)
        expect(calls.map(&:first)).not_to include("tag", "push")
      end
    end

    context "with a custom Docker client" do
      let(:prefix) { ["sudo", "-E", "/path to/docker", "-H", "unix:///a socket", "--tlsverify", "--tlskey=/a key"] }

      it "passes connection settings as distinct arguments without overriding the environment" do
        config.merge!(binary: "/path to/docker", socket: "unix:///a socket", tls_verify: true,
          tls_key: "/a key", use_sudo: true)
        expect(driver.publish(state)).to eq reference
      end
    end

    [
      { last_action: "converge" }, { last_error: "failed" }, { verification_in_progress: true },
      { verification_invalidated: true }, { publication_cleanup_pending: true }, { docker_publish_container_id: nil },
      { container_id: "f" * 64 }, { container_id: "x; pwd", docker_publish_container_id: "x; pwd" }
    ].each do |change|
      it "refuses invalid state for #{change.keys.join(", ")} before calling Docker" do
        expect { driver.publish(state.merge(change)) }.to raise_error(Kitchen::ActionFailed)
        expect(calls).to be_empty
      end
    end

    [
      { dockerfile: nil }, { dockerfile: false }, { dockerfile: "absent" }, { build_context: true },
      { docker_platform: "linux/arm64 --push" }, { run_command: "/usr/sbin/sshd -D" }, { privileged: true }, { build_options: "--push" },
      { run_options: "-e PASSWORD=secret" }, { env_variables: { KEY: "secret" } }, { remove_images: true },
      { volume: "/host:/data" }, { https_proxy: "secret" }, { publish_repository: "myorg/app" },
      { publish_repository: "registry.example.org:99999/repo" }, { publish_repository: "secret@registry.example.org/app" },
      { publish_repository: "registry.example.org/a:tag" }, { publish_repository: "registry.example.org/a;pwd" },
      { publish_version: "latest" }, { publish_version: "1.2" }, { publish_version: "1.2.3\npwd" },
      { publish_version: nil }, { publish_version: 1.2 }, { publish_scan: "true" },
      { publish_scan: true, publish_scan_severity: "HIGH,LOW" },
      { publish_sbom: true }, { publish_sbom: "true" }, { publish_sign: true },
      { publish_sign: "keyless", publish_cosign_identity: "ci@example.org" }
    ].each do |change|
      it "rejects #{change.keys.first} set to #{change.values.first.inspect}" do
        config.merge!(change)
        expect(driver).not_to respond_to(:publish)
        expect { driver.create({}) }.to raise_error(Kitchen::ActionFailed) do |error|
          expect(error.message).not_to include("secret")
        end
        expect(calls).to be_empty
      end
    end

    it "rejects Windows before inspecting the source" do
      allow(driver).to receive(:windows_os?).and_return(true)
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Linux/)
      expect(calls).to be_empty
    end

    it "rejects a proxy injected by Docker before committing" do
      allow(self).to receive(:env_names).and_return("PATH\nhttps_proxy")
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /proxy/)
      expect(calls.map(&:first).uniq).to eq ["container"]
    end

    it "rejects an unexpected source, stopped container or inherited volume" do
      [source.sub(base, image), source.sub("true", "false"), source.sub(/0$/, "1")].each do |output|
        failures["container"] = -> { result(output) }
        expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /original running/)
      end
      expect(calls.map(&:first).uniq).to eq ["container"]
    end

    it "does not replace an existing local or registry tag" do
      @local = base
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Local tag/)
      @remote = digest
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Registry tag/)
      expect(calls.map(&:first)).not_to include("commit")
      expect(@local).to eq base
    end

    it "preserves the image after evidence failure and refuses to push the version again" do
      evidence = instance_double(Kitchen::Docker::PublicationEvidence)
      allow(Kitchen::Docker::PublicationEvidence).to receive(:from_config).and_return(evidence)
      expect(evidence).to receive(:publish).with(image, scan_summary: nil) do |&push|
        expect(push.call).to eq reference
        expect(calls.last.last).to eq reference
        raise Kitchen::ActionFailed, "Cosign failed for #{reference}"
      end
      expect(driver).not_to receive(:info).with(/Published/)
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Cosign failed/)
      expect(@local).to eq image

      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Registry tag .* already exists/)
      expect(calls.count { |args| args.first == "push" }).to eq 1
      expect(calls).not_to include(["image", "rm", "--no-prune", tag])
    end

    it "leaves a tag that appeared during evidence preparation untouched" do
      evidence = instance_double(Kitchen::Docker::PublicationEvidence)
      allow(Kitchen::Docker::PublicationEvidence).to receive(:from_config).and_return(evidence)
      expect(evidence).to receive(:publish).with(image, scan_summary: nil) do |&push|
        @local = image
        push.call
      end

      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Local tag .* already exists/)
      expect(@local).to eq image
      expect(calls.map(&:first)).not_to include("tag", "push")
      expect(calls).not_to include(["image", "rm", "--no-prune", tag])
    end

    it "serialises different instances publishing to the same destination" do
      failures["commit"] = lambda do
        expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Already publishing/)
        result(image)
      end
      expect(driver.publish(state)).to eq reference
    end

    it "refuses an inconclusive registry lookup without exposing diagnostics" do
      failures["buildx"] = -> { result(status: 1, stderr: "unauthorised: secret") }
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, "Docker buildx failed for #{tag}")
      expect(calls.map(&:first)).not_to include("commit")
    end

    it "refuses a registry tag that appears during commit" do
      failures["commit"] = lambda do
        @remote = digest
        result(image)
      end
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Registry tag/)
      expect(calls.map(&:first)).not_to include("push")
      expect(@local).to be_nil
    end

    it "leaves a local tag that appears during commit alone" do
      failures["commit"] = lambda do
        @local = base
        result(image)
      end
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Local tag/)
      expect(calls.map(&:first)).not_to include("tag")
      expect(@local).to eq base
    end

    it "does not assume a failed local inspection means the tag is free" do
      failures["image"] = -> { result(status: 1, stderr: "permission denied") }
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /image failed/)
      expect(calls.map(&:first)).not_to include("commit")
    end

    it "refuses an unrecognised commit ID" do
      failures["commit"] = -> { result("warning #{image}") }
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /commit ID/)
      expect(calls.map(&:first)).not_to include("tag")
    end

    context "with the Trivy publication gate" do
      let(:docker_host) { "unix:///path with spaces/docker.sock" }
      let(:findings) { [] }
      let(:report_image) { image }
      let(:report) do
        JSON.generate("SchemaVersion" => 2, "ArtifactType" => "container_image",
          "Metadata" => { "ImageID" => report_image }, "Results" => findings)
      end

      before do
        config.merge!(publish_scan: true)
        failures["trivy"] = -> { result(report, stderr: "fake-secret-from-stderr") }
      end

      def expect_unpublished(message)
        expect { driver.publish(state.freeze) }.to raise_error(Kitchen::ActionFailed, message) do |error|
          expect(error.cause).to be_nil
        end
        expect(calls.map(&:first)).not_to include("tag", "push", "run")
        expect(@local).to be_nil
        expect(@remote).to be_nil
      end

      it "supplies the cleared scan summary for the same image to the evidence publisher" do
        evidence = instance_double(Kitchen::Docker::PublicationEvidence)
        allow(Kitchen::Docker::PublicationEvidence).to receive(:from_config).and_return(evidence)
        summary = { image_id: image, vulnerability_severity: "HIGH", blocking_vulnerabilities: 0, secrets: 0 }
        expect(evidence).to receive(:publish).with(image, scan_summary: summary) do |&push|
          expect(calls.map(&:first)).to include("trivy")
          expect(calls.map(&:first)).not_to include("tag", "push")
          push.call
        end

        expect(driver.publish(state)).to eq reference
      end

      it "scans the exact committed ID on the publishing endpoint before tagging" do
        findings << { "Vulnerabilities" => [{ "Severity" => "MEDIUM" }] }
        expect(driver.publish(state.freeze)).to eq reference
        commit = calls.index(["commit", container_id])
        scan = calls.index { |argv| argv.first == "trivy" }
        expect(scan).to eq(commit + 1)
        expect(calls[scan]).to start_with("trivy", "image", "--image-src", "docker", "--docker-host", docker_host)
        expect(calls[scan]).to include("--scanners", "vuln,secret", "--image-config-scanners", "secret", "--format", "json")
        expect(calls[scan][-2]).to eq(image)
        options = calls[scan].last
        expect(options[:environment]["TMPDIR"]).to eq(options[:cwd])
        expect(File.exist?(options[:cwd])).to be(false)
        expect(calls.index(["tag", image, tag])).to be > scan
      end

      it "applies the vulnerability threshold inclusively" do
        config.merge!(publish_scan_severity: "MEDIUM")
        findings << { "Vulnerabilities" => [{ "Severity" => "LOW" }, { "Severity" => "MEDIUM" }, { "Severity" => "HIGH" }] }
        expect_unpublished("Trivy blocked publication (2 vulnerabilities at MEDIUM or higher, 0 secrets)")
      end

      it "blocks even low severity secrets at the highest vulnerability threshold without printing matches" do
        config.merge!(publish_scan_severity: "CRITICAL")
        findings << { "Secrets" => [{ "Severity" => "LOW", "Match" => "fake-secret-from-stdout" }] }
        expect_unpublished("Trivy blocked publication (0 vulnerabilities at CRITICAL or higher, 1 secrets)")
      end

      it "blocks on a nonzero scanner exit even if stdout contains a passing report" do
        failures["trivy"] = -> { result(report, status: 1, stderr: "fake-secret-from-stderr") }
        expect_unpublished("Trivy could not complete the image scan")
      end

      it "blocks on a malformed report without exposing it or its parser error" do
        failures["trivy"] = -> { result("fake-secret-from-stdout") }
        expect_unpublished("Trivy returned an invalid image scan report")
      end

      it "blocks on a report for a different image" do
        allow(self).to receive(:report_image).and_return(base)
        expect_unpublished("Trivy did not return a report for the committed Docker image")
      end

      it "exposes only safe summary fields to subsequent publication steps" do
        findings << { "Vulnerabilities" => [{ "Severity" => "LOW", "Description" => "fake-sensitive-data" }] }
        summary = Kitchen::Docker::ImageScan.new(driver).scan(image, docker_host: docker_host)
        expect(summary).to eq(image_id: image, vulnerability_severity: "HIGH", blocking_vulnerabilities: 0, secrets: 0)
        expect(summary).to be_frozen
      end

      it "blocks if a vulnerability has an unrecognised severity" do
        findings << { "Vulnerabilities" => [{ "Severity" => "fake-sensitive-data" }] }
        expect_unpublished("Trivy returned an invalid vulnerability severity")
      end

      it "blocks on a missing scanner" do
        failures["trivy"] = -> { raise Errno::ENOENT, "fake-secret" }
        expect_unpublished("Trivy was not found on PATH")
      end

      it "blocks on scanner timeouts" do
        failures["trivy"] = -> { raise Mixlib::ShellOut::CommandTimeout, "fake-secret" }
        expect_unpublished("Trivy image scan timed out")
      end

      it "fails closed when the Docker endpoint cannot be used by Trivy" do
        allow(self).to receive(:docker_host).and_return("ssh://someone@example.com")
        expect_unpublished("Trivy requires a Docker Unix socket or a TCP endpoint without TLS")
        expect(calls.map(&:first)).to eq(["context"])
      end
    end

    it "recovers a tag installed before Docker lost its acknowledgement" do
      failures["tag"] = lambda do
        @local = image
        raise Mixlib::ShellOut::CommandTimeout, "lost acknowledgement"
      end
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /run Docker tag/)
      expect(calls.last).to eq ["image", "rm", "--no-prune", tag]
      failures.clear
      expect(driver.publish(state)).to eq reference
    end

    it "leaves another writer's tag alone after a failed tag operation" do
      failures["tag"] = lambda do
        @local = base
        result(status: 1)
      end
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /tag failed/)
      expect(@local).to eq base
    end

    it "removes only the owned tag on push failure and allows a retry" do
      failures["push"] = -> { result(status: 1, stderr: "token=secret") }
      expect { driver.publish(state.freeze) }.to raise_error(Kitchen::ActionFailed, "Docker push failed for #{tag}")
      expect(calls.last).to eq ["image", "rm", "--no-prune", tag]
      failures.clear
      expect(driver.publish(state)).to eq reference
    end

    it "never removes a replacement tag on failure" do
      failures["push"] = lambda do
        @local = base
        result(status: 1)
      end
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /push failed/)
      expect(@local).to eq base
    end

    it "discards sensitive timeout diagnostics even when cleanup fails" do
      failures["push"] = lambda do
        failures["image"] = -> { result(status: 1) }
        raise Mixlib::ShellOut::CommandTimeout, "secret"
      end
      expect(driver).to receive(:warn).with(/Cleanup failed/)
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /Could not run Docker push/) do |error|
        expect(error.cause).to be_nil
      end
    end

    [
      "Pushed", "1.2.3: digest: sha256:abc size: 1", "2.0.0: digest: sha256:#{"d" * 64} size: 1",
      "1.2.3: digest: sha256:#{"a" * 64} size: 1"
    ].each do |output|
      it "refuses missing, malformed or mismatched digest output #{output.inspect}" do
        allow(self).to receive(:push_output).and_return(output)
        expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /pushed digest/)
        expect(calls.map(&:first)).not_to include("pull")
      end
    end

    it "never runs a pulled image with the wrong ID" do
      allow(self).to receive(:pulled).and_return(base)
      expect { driver.publish(state) }.to raise_error(Kitchen::ActionFailed, /does not match/)
      expect(calls.map(&:first)).not_to include("run")
    end

    %w{container commit tag pull run}.each do |operation|
      it "fails safely if Docker #{operation} fails" do
        failures[operation] = -> { result(status: 1, stderr: "secret") }
        expect { driver.publish(state.freeze) }.to raise_error(Kitchen::ActionFailed, "Docker #{operation} failed for #{tag}")
        expect(@local).to be_nil
      end
    end
  end
end
