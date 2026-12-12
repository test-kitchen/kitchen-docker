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

require "digest" unless defined?(Digest)
require "tmpdir" unless defined?(Dir.mktmpdir)
require_relative "image_scan"
require_relative "publication_evidence"

module Kitchen
  module Docker
    # Publishes a single version using the caller's Docker client and credentials.
    class Publisher
      # One DNS label in a registry hostname.
      HOST = /[a-z0-9](?:[a-z0-9-]*[a-z0-9])?/
      # One lowercase repository path component.
      PART = /[a-z0-9]+(?:[._-][a-z0-9]+)*/
      # Require a registry so Docker cannot silently select Docker Hub.
      REPOSITORY = %r{\A(?:localhost|#{HOST}(?:\.#{HOST})+)(?::([1-9]\d{0,4}))?/(?:#{PART}/)*#{PART}\z}
      # Three numeric components, optionally prefixed with v or suffixed with a prerelease.
      VERSION = /\Av?\d+\.\d+\.\d+(?:-[a-z0-9]+(?:[.-][a-z0-9]+)*)?\z/i
      # Full Docker image IDs and registry digests share this spelling.
      DIGEST = /sha256:[a-f0-9]{64}/

      # @param driver [Kitchen::Driver::Docker] configured Docker driver
      def initialize(driver)
        @driver = driver
        @repository = driver[:publish_repository]
        @version = driver[:publish_version]
        validate_destination!
        unless [true, false].include?(driver[:publish_scan])
          raise ActionFailed, "Set publish_scan to true or false"
        end

        @image_scan = ImageScan.new(driver) if driver[:publish_scan]
        @tag = "#{@repository}:#{@version}"
        @evidence = PublicationEvidence.from_config(driver, @tag)
      end

      # @param state [Hash] verified source
      # @yieldparam image [String] final local image ID for pre-push checks
      # @return [String] repository pinned to its registry digest
      def publish(state, &pre_push_check)
        with_tag_lock do
          publish_locked(state, &pre_push_check)
        end
      end

      private

      # @param state [Hash] verified source
      # @yieldparam image [String] final local image ID for pre-push checks
      # @return [String] verified digest reference
      def publish_locked(state, &pre_push_check)
        @docker_host = @image_scan&.docker_host
        check_source!(state)
        raise ActionFailed, "Registry tag #{@tag} already exists" if registry_digest
        raise ActionFailed, "Local tag #{@tag} already exists" if local_id

        image = docker("commit", state[:container_id])
        raise ActionFailed, "Docker did not return a commit ID" unless /\A#{DIGEST}\z/.match?(image)

        scan_summary = @image_scan&.scan(image, docker_host: @docker_host)
        pre_push_check&.call(image)
        @evidence ? @evidence.publish(image, scan_summary: scan_summary) { push(image) } : push(image)
      ensure
        @docker_host = nil
      end

      # @return [void]
      def validate_destination!
        match = @repository.is_a?(String) && REPOSITORY.match(@repository)
        unless match && @repository.size <= 255 && match[1].to_i <= 65535
          raise ActionFailed, "Set publish_repository to an explicit registry host and repository path"
        end
        unless @version.is_a?(String) && @version.size <= 128 && VERSION.match?(@version)
          raise ActionFailed, "Set publish_version to an exact version such as '1.2.3'"
        end
      end

      # @param state [Hash] verified source
      # @yieldparam image [String] final local image ID for pre-push checks
      # @return [void]
      def check_source!(state)
        format = "{{.Id}} {{.Config.Image}} {{.Platform}} {{.State.Running}} {{len .Mounts}}"
        source = docker("container", "inspect", "--format", format, state[:container_id])
        unless source == "#{state[:container_id]} #{state[:image_id]} linux true 0"
          raise ActionFailed, "Expected the original running Linux container without mounts"
        end

        # Docker can inject proxy settings even without driver options. Ask
        # only for variable names so values never reach Kitchen.
        names = '{{range .Config.Env}}{{println (index (split . "=") 0)}}{{end}}'
        keys = docker("container", "inspect", "--format", names, state[:container_id])
        if keys.match?(/(?:_PROXY|TOKEN|SECRET|PASSWORD|PRIVATE_KEY|ACCESS_KEY|API_KEY)/i)
          raise ActionFailed, "Remove proxy and credential environment variables before publishing"
        end
      end

      # Kitchen locks by instance. Two different instances can target one tag.
      # @yield while holding the local tag lock
      # @return [String] published reference
      def with_tag_lock
        path = File.join(Dir.tmpdir, "kitchen-docker-#{Digest::SHA256.hexdigest(@tag)}.lock")
        File.open(path, File::RDWR | File::CREAT | File::NOFOLLOW, 0600) do |file|
          raise ActionFailed, "Already publishing #{@tag}" unless file.flock(File::LOCK_EX | File::LOCK_NB)

          yield
        end
      end

      # @return [String, nil] local image ID, or nil for an unused tag
      def local_id
        docker("image", "inspect", "--format", "{{.Id}}", @tag,
          missing: "Error response from daemon: No such image: #{@tag}")
      end

      # @return [String, nil] registry digest, or nil only for an explicit miss
      def registry_digest
        docker("buildx", "imagetools", "inspect", "--format", "{{.Manifest.Digest}}", @tag,
          missing: "ERROR: #{@tag}: not found")
      end

      # @param image [String] committed ID
      # @return [String] verified digest reference
      def push(image)
        # Evidence preparation can take time. Protect tags created while it ran.
        raise ActionFailed, "Local tag #{@tag} already exists" if local_id

        begin
          # A lost response can leave the tag installed even on failure.
          docker("tag", image, @tag)
          raise ActionFailed, "Registry tag #{@tag} already exists" if registry_digest
          raise ActionFailed, "Local tag #{@tag} changed" unless local_id == image

          output = docker("push", @tag)
          verify(output, image)
        rescue ActionFailed
          remove_failed_tag(image)
          raise
        end
      end

      # @param image [String] committed ID
      # @return [void]
      def remove_failed_tag(image)
        docker("image", "rm", "--no-prune", @tag) if local_id == image
      rescue ActionFailed
        @driver.warn("[Docker] Check local tag #{@tag} before retrying. Cleanup failed.")
      end

      # @param output [String] successful push stdout
      # @param image [String] committed ID
      # @return [String] verified digest reference
      def verify(output, image)
        digests = output.scan(/^#{Regexp.escape(@version)}: digest: (#{DIGEST}) size: \d+$/).flatten
        unless digests.size == 1 && registry_digest == digests.first
          raise ActionFailed, "Could not confirm the pushed digest. Check #{@tag} before retrying."
        end

        reference = "#{@repository}@#{digests.first}"
        docker("pull", reference)
        unless docker("image", "inspect", "--format", "{{.Id}}", reference) == image
          raise ActionFailed, "Pulled image does not match the committed image"
        end

        docker("run", "--rm", "--pull=never", "--network=none", "--read-only", "--cap-drop=ALL",
          "--security-opt=no-new-privileges", "--entrypoint=/bin/true", reference)
        reference
      end

      # @param args [Array<String>] Docker arguments
      # @param missing [String, nil] precise diagnostic for an absent tag
      # @return [String, nil] stdout, or nil for an absent tag
      def docker(*args, missing: nil)
        @driver.docker_capture(*args, subject: @tag, missing: missing, host: @docker_host || @driver[:socket])
      end
    end
  end
end
