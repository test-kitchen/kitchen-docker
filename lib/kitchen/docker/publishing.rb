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

require_relative "publisher"
require_relative "hardened_verifier"

module Kitchen
  module Docker
    # Opt-in lifecycle hooks for containers prepared for redistribution.
    module Publishing
      # Core checks for this hook before the initial destroy of a clean build.
      # Invalid settings must still allow an explicit destroy for recovery.
      module Hook
        # @param state [Hash] the verified state supplied by Kitchen
        # @return [String] the immutable repository reference
        def publish(state)
          check_preparation!
          check_verification!(state)
          reference = @publisher.publish(state) { |image| @hardened_verifier&.verify(image, source_id: state[:container_id]) }
          info("[Docker] Published #{reference}")
          reference
        end
      end

      # @param instance [Kitchen::Instance] instance with platform and transport
      # @return [self] the configured driver
      def finalize_config!(instance)
        super
        begin
          check_preparation!
          case config[:publish_hardened_verify]
          when true
            @hardened_verifier = HardenedVerifier.new(self)
          when false
            @hardened_verifier = nil
          else
            raise ActionFailed, "Set publish_hardened_verify to true or false"
          end
          @publisher = Publisher.new(self)
          extend Hook
        rescue ActionFailed => e
          @publication_error = e.message
          warn("[Docker] Publication disabled. #{@publication_error}")
        end
        self
      end

      # Only mark a fresh build. A new kitchen.yml must never turn an existing
      # SSH test image into a publication candidate.
      #
      # @param state [Hash] mutable instance state
      # @return [void]
      def create(state)
        raise ActionFailed, @publication_error if @publication_error

        check_preparation!
        fresh = !state[:image_id] && !state[:container_id]
        super
        state[:docker_publish_container_id] = state[:container_id] if fresh
      end

      private

      # @return [void]
      def check_preparation!
        prepared = %i{dockerfile run_command}.all? { |key| config[key].is_a?(String) && !config[key].strip.empty? }
        if windows_os? || instance.transport.name != "Docker" || !prepared || config[:run_command].match?(/\bsshd\b/i)
          raise ActionFailed, "Publishing requires a custom Linux Dockerfile, Docker transport and a non-SSH run_command"
        end

        unless File.file?(config[:dockerfile]) && File.readable?(config[:dockerfile]) && config[:build_context] == false
          raise ActionFailed, "Use a readable custom Dockerfile and build_context: false for publication"
        end
        if instance.transport[:detach] || instance.transport[:tty]
          raise ActionFailed, "Publishing requires an attached Docker transport without a TTY"
        end
        if config[:docker_platform] && !%r{\Alinux/[a-z0-9_]+(?:/[a-z0-9_.-]+)?\z}.match?(config[:docker_platform].to_s)
          raise ActionFailed, "Set docker_platform to a single Linux platform"
        end

        unsafe = %i{env_variables http_proxy https_proxy no_proxy run_options privileged
                    volume volumes_from mount tmpfs remove_images}.select { |key| config[key] }
        # An arbitrary build option can publish or replace a tag before verification.
        unsafe << :build_options unless [nil, "-q", "--quiet"].include?(config[:build_options])
        raise ActionFailed, "Remove these driver settings before publishing: #{unsafe.join(", ")}" unless unsafe.empty?
      end

      # @param state [Hash] Kitchen instance state
      # @return [void]
      def check_verification!(state)
        unless state[:last_action] == "verify" && state[:last_error].nil? &&
            !state[:verification_in_progress] && !state[:verification_invalidated] && !state[:publication_cleanup_pending]
          raise ActionFailed, "Run kitchen verify successfully before publishing"
        end

        id = state[:container_id]
        unless id.is_a?(String) && id == state[:docker_publish_container_id] && /\A[a-f0-9]{64}\z/.match?(id)
          raise ActionFailed, "Create and verify a new container with publish_ready enabled"
        end
      end
    end
  end
end
