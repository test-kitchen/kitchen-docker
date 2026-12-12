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

module Kitchen
  module Docker
    # Opt-in lifecycle hooks for containers prepared for redistribution.
    module Publishing
      # Only mark a fresh build. A new kitchen.yml must never turn an existing
      # SSH test image into a publication candidate.
      #
      # @param state [Hash] mutable instance state
      # @return [void]
      def create(state)
        check_preparation!
        fresh = !state[:image_id] && !state[:container_id]
        super
        state[:docker_publish_source] = state[:container_id] if fresh
      end

      # @param state [Hash] the verified state supplied by Kitchen
      # @return [String] the immutable repository reference
      def publish(state)
        check_preparation!
        check_verification!(state)
        reference = Publisher.new(self).publish(state)
        info("[Docker] Published #{reference}")
        reference
      end

      private

      # @return [void]
      def check_preparation!
        prepared = %i{dockerfile run_command}.all? { |key| config[key].is_a?(String) && !config[key].strip.empty? }
        if windows_os? || instance.transport.name != "Docker" || !prepared || config[:run_command].match?(/\bsshd\b/i)
          raise ActionFailed, "Publishing requires a custom Linux Dockerfile, Docker transport and a non-SSH run_command"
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
        unless id.is_a?(String) && id == state[:docker_publish_source] && /\A[a-f0-9]{64}\z/.match?(id)
          raise ActionFailed, "Create and verify a new container with publish_ready enabled"
        end
      end
    end
  end
end
