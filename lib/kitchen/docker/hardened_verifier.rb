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

require "kitchen/verifier/shell"
require "securerandom" unless defined?(SecureRandom)
require_relative "../transport/docker"

module Kitchen
  module Docker
    # Runs the configured remote verifier on a disposable copy of the artifact.
    class HardenedVerifier
      # Options that must select the same Docker client and daemon for exec.
      CLIENT_OPTIONS = %i{binary socket tls tls_verify tls_cacert tls_cert tls_key use_sudo sudo_command}.freeze
      # Full container IDs returned by the Docker CLI.
      CONTAINER_ID = /\A[a-f0-9]{64}\z/
      # Identifies the container created for this verification attempt.
      OWNER_LABEL = "org.test-kitchen.hardened-verification".freeze

      # @param driver [Kitchen::Driver::Docker] configured publication driver
      def initialize(driver)
        @driver = driver
        @verifier = driver.instance.verifier
        check_verifier!
        check_transport!(driver.instance.transport)
      end

      # @param image [String] full image ID from Docker commit
      # @param source_id [String] original container that is being published
      # @return [void]
      def verify(image, source_id:)
        name = "kitchen-hardened-#{SecureRandom.uuid}"
        @driver.info("[Docker] Verifying the committed image under the hardened profile")
        id = create_container(name, image, source_id)
        docker(name, "start", id)
        @verifier.call(container_id: id, docker_publish_container_id: id, docker_hardened_verification: true)
      rescue Transport::TransportFailed => e
        raise ActionFailed, "Hardened image verification failed: #{e.message}"
      ensure
        remove_container(name, id, image, source_id, $!) if name
      end

      private

      # @param name [String] unique name and ownership label value for this attempt
      # @param image [String] full image ID from Docker commit
      # @param source_id [String] original container that is being published
      # @return [String] ID of the owned container
      def create_container(name, image, source_id)
        candidate = docker(name, "create", "--name", name, "--label", "#{OWNER_LABEL}=#{name}",
          "--pull=never", "--network=none", "--read-only",
          "--cap-drop=ALL", "--security-opt=no-new-privileges", image)
        raise ActionFailed, "Docker returned the source container ID for hardened verification" if candidate == source_id
        raise ActionFailed, "Docker did not return a hardened verification container ID" unless CONTAINER_ID.match?(candidate)

        owned_container_id(name, candidate, image, source_id) ||
          raise(ActionFailed, "Docker did not find the created hardened verification container #{name}")
      end

      # @return [void]
      def check_verifier!
        unless @verifier.instance_of?(Kitchen::Verifier::Shell) && @verifier[:remote_exec] == true
          raise ActionFailed, "Hardened verification requires the Shell verifier with remote_exec: true"
        end

        command = @verifier[:command]
        unless command.is_a?(String) && !command.strip.empty?
          raise ActionFailed, "Set verifier command to a non-empty guest shell command for hardened verification"
        end
      end

      # @param transport [Kitchen::Transport::Base] transport configured for the instance
      # @return [void]
      def check_transport!(transport)
        if !transport.instance_of?(Transport::Docker) || @driver.instance.platform.name.include?("windows") ||
            %i{detach tty privileged}.any? { |key| transport[key] }
          raise ActionFailed, "Hardened verification requires the Linux Docker transport without detach, tty or privileged"
        end

        unless CLIENT_OPTIONS.all? { |key| @driver[key] == transport[key] }
          raise ActionFailed, "Use matching Docker client settings on the driver and transport for hardened verification"
        end
      end

      # @param name [String] private container name, known even if create loses its response
      # @param id [String, nil] validated ID when create was acknowledged
      # @param image [String] full image ID from Docker commit
      # @param source_id [String] original container that is being published
      # @param verification_error [Exception, nil] an error to preserve during cleanup
      # @return [void]
      def remove_container(name, id, image, source_id, verification_error)
        owned_id = owned_container_id(name, id || name, image, source_id)
        return unless owned_id

        docker(name, "container", "rm", "--force", "--volumes", owned_id,
          missing: "Error response from daemon: No such container: #{owned_id}")
      rescue ActionFailed
        raise unless verification_error

        @driver.warn("[Docker] Could not remove hardened verification container #{name}")
      end

      # @param name [String] private container name
      # @param target [String] returned container ID, or name after an inconclusive create
      # @param image [String] full image ID from Docker commit
      # @param source_id [String] original container that is being published
      # @return [String, nil] ID of the owned container or nil for confirmed absence
      def owned_container_id(name, target, image, source_id)
        format = %({{.Id}} {{.Image}} {{.Name}} {{index .Config.Labels "#{OWNER_LABEL}"}})
        output = docker(name, "container", "inspect", "--format", format, target,
          missing: "Error response from daemon: No such container: #{target}")
        return unless output

        id = output.split.first
        unless CONTAINER_ID.match?(id) && id != source_id && [name, id].include?(target) &&
            output == "#{id} #{image} /#{name} #{name}"
          raise ActionFailed, "Docker could not confirm ownership of hardened verification container #{name}"
        end

        id
      end

      # @param name [String] temporary container name for diagnostics
      # @param args [Array<String>] Docker command arguments
      # @param missing [String, nil] precise diagnostic for an absent container
      # @return [String, nil] Docker stdout or confirmed absence
      def docker(name, *args, missing: nil)
        @driver.docker_capture(*args, subject: name, missing: missing)
      end
    end
  end
end
