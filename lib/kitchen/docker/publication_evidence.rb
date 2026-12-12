#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

require "base64" unless defined?(Base64)
require "fileutils" unless defined?(FileUtils)
require "json" unless defined?(JSON)
require "open3"
require "tmpdir" unless defined?(Dir.mktmpdir)

module Kitchen
  module Docker
    # Prepares local evidence, then attaches and verifies it by registry digest.
    class PublicationEvidence
      # Cosign reads material directly from the host process environment.
      SIGNING_KEY = "KITCHEN_DOCKER_COSIGN_PRIVATE_KEY".freeze
      # A PEM-encoded public key from the publisher's trust policy.
      PUBLIC_KEY = "KITCHEN_DOCKER_COSIGN_PUBLIC_KEY".freeze
      # The in-toto predicate type assigned by Cosign to CycloneDX.
      CYCLONEDX = "https://cyclonedx.org/bom".freeze
      # The reserved predicate type emitted by Cosign 3 image signing.
      COSIGN_SIGNATURE = "https://sigstore.dev/cosign/sign/v1".freeze
      # The predicate schema for a passing pre-push vulnerability policy.
      SCAN_POLICY = "https://test-kitchen.github.io/kitchen-docker/attestations/vulnerability-policy/v1".freeze
      # Thresholds accepted by the vulnerability gate.
      SEVERITIES = %w{UNKNOWN LOW MEDIUM HIGH CRITICAL}.freeze

      # @param driver [Kitchen::Driver::Docker] configured driver
      # @param tag [String] publication destination
      # @return [PublicationEvidence, nil] requested evidence configuration
      def self.from_config(driver, tag)
        sbom = driver[:publish_sbom]
        mode = driver[:publish_sign]
        unless [true, false].include?(sbom) && [nil, "key", "keyless"].include?(mode)
          raise ActionFailed, "Set publish_sbom to a boolean and publish_sign to key or keyless"
        end
        raise ActionFailed, "An SBOM attestation requires publish_sign" if sbom && !mode

        new(driver, tag, mode) if mode
      end

      # @param driver [Kitchen::Driver::Docker] configured driver
      # @param tag [String] publication destination
      # @param mode [String] key or keyless
      def initialize(driver, tag, mode)
        @driver = driver
        @tag = tag
        @sbom = driver[:publish_sbom]
        @mode = mode
        @tlog = driver[:publish_cosign_tlog]
        @identity = driver[:publish_cosign_identity]
        @issuer = driver[:publish_cosign_issuer]
        validate_trust!
      end

      # @param image [String] immutable local Docker image ID
      # @param scan_summary [Hash, nil] sanitised result from ImageScan#scan
      # @yieldreturn [String] repository digest after push, pull, ID and smoke checks
      # @return [String] signed and verified repository digest
      def publish(image, scan_summary: nil)
        check_tools!
        directory = Dir.mktmpdir("kitchen-docker-evidence-")
        predicates = {}
        predicates["cyclonedx"] = generate_sbom(directory, image) if @sbom
        predicates[SCAN_POLICY] = write_policy(directory, image, scan_summary) unless scan_summary.nil?

        reference = yield
        write_receipt(directory, image, reference, predicates)
        finish(reference, predicates)
        complete = true
        reference
      rescue ActionFailed => e
        raise unless reference

        raise ActionFailed, "#{e.message}. Recover only #{reference} using #{directory} (see README)", cause: nil
      rescue SystemCallError
        message = "Could not write publication evidence"
        message += ". Recover only #{reference} using #{directory} (see README)" if reference
        raise ActionFailed, message, cause: nil
      ensure
        FileUtils.remove_entry(directory) if directory && (!reference || complete)
      end

      private

      # @return [void]
      def validate_trust!
        raise ActionFailed, "Set publish_cosign_tlog to a boolean" unless [true, false].include?(@tlog)

        if @mode == "keyless"
          unless @tlog && [@identity, @issuer].all? { |value| value.is_a?(String) && !value.strip.empty? }
            raise ActionFailed, "Keyless signing requires publish_cosign_identity, publish_cosign_issuer and transparency logging"
          end
        elsif @identity || @issuer
          raise ActionFailed, "Cosign certificate identity and issuer apply to keyless signing"
        end
      end

      # @return [void]
      def check_tools!
        if @mode == "key" && [SIGNING_KEY, PUBLIC_KEY].any? { |name| ENV[name].to_s.empty? }
          raise ActionFailed, "Set #{SIGNING_KEY} and #{PUBLIC_KEY} for Cosign key signing"
        end

        capture("Cosign version check", "cosign", "version")
      end

      # @param directory [String] private staging directory
      # @param image [String] immutable local ID
      # @return [String] path to the CycloneDX file
      def generate_sbom(directory, image)
        archive = File.join(directory, "image.tar")
        path = File.join(directory, "sbom.cdx.json")
        # Use the same daemon as commit, including custom socket, TLS and sudo.
        @driver.docker_capture("image", "save", "--output", archive, image, subject: @tag)
        capture("Trivy SBOM generation", "trivy", "image", "--input", File.basename(archive), "--format", "cyclonedx",
          "--output", path, "--config=", "--scanners=", "--image-config-scanners=", "--offline-scan",
          "--skip-version-check", "--cache-dir", File.join(directory, "trivy"), directory: directory)
        check_sbom!(path)
        path
      ensure
        FileUtils.rm_f(archive)
        FileUtils.rm_rf(File.join(directory, "trivy"))
      end

      # @param path [String] Trivy output
      # @return [void]
      def check_sbom!(path)
        bom = JSON.parse(File.read(path))
        component = bom.dig("metadata", "component")
        # A Docker daemon may name its image by the manifest digest, while
        # Trivy names the single image read from this archive by its config digest.
        unless bom["bomFormat"] == "CycloneDX" && bom["specVersion"].is_a?(String) &&
            component.is_a?(Hash) && component["type"] == "container" && bom.fetch("vulnerabilities", []) == []
          raise ActionFailed, "Trivy did not produce a CycloneDX SBOM for the committed image"
        end
      rescue JSON::ParserError, TypeError, NoMethodError, Errno::ENOENT
        raise ActionFailed, "Trivy did not produce a CycloneDX SBOM for the committed image", cause: nil
      end

      # @param directory [String] private staging directory
      # @param image [String] immutable local ID
      # @param summary [Hash] passed vulnerability policy
      # @return [String] path to the sanitised predicate
      def write_policy(directory, image, summary)
        unless summary.is_a?(Hash) && summary[:image_id] == image && SEVERITIES.include?(summary[:vulnerability_severity]) &&
            summary[:blocking_vulnerabilities].eql?(0) && summary[:secrets].eql?(0)
          raise ActionFailed, "Invalid vulnerability policy evidence for the committed image"
        end

        path = File.join(directory, "vulnerability-policy.json")
        File.write(path, JSON.generate(image_id: image, threshold: summary[:vulnerability_severity],
          blocking_vulnerabilities: 0, result: "pass"))
        path
      end

      # @param directory [String] private staging directory
      # @param image [String] immutable local ID
      # @param reference [String] verified repository digest
      # @param predicates [Hash] Cosign types and corresponding paths
      # @return [void]
      def write_receipt(directory, image, reference, predicates)
        File.write(File.join(directory, "verified-image.json"), JSON.pretty_generate(
          reference: reference, image_id: image, tag: @tag, attestations: predicates.transform_values { |path| File.basename(path) }
        ))
      end

      # @param reference [String] verified repository digest
      # @param predicates [Hash] Cosign types and corresponding paths
      # @return [void]
      def finish(reference, predicates)
        predicates.each do |type, path|
          capture("Cosign #{type} attestation", "cosign", "attest", *sign_args, "--type", type, "--predicate", path, reference)
          output = capture("Cosign #{type} verification", "cosign", "verify-attestation", *verify_args, "--type", type, reference)
          unless attestation_matches?(output, path, type, reference)
            raise ActionFailed, "Cosign did not verify the expected #{type} predicate"
          end
        end
        capture("Cosign signing", "cosign", "sign", *sign_args, reference)
        # Cosign 3's generic verify command can succeed on any trusted attestation.
        output = capture("Cosign signature verification", "cosign", "verify-attestation", *verify_args,
          "--type", COSIGN_SIGNATURE, reference)
        raise ActionFailed, "Could not confirm the Cosign image signature" unless signature_matches?(output, reference)
      end

      # @return [Array<String>] signing flags
      def sign_args
        args = ["--yes"]
        args.push("--key", "env://#{SIGNING_KEY}") if @mode == "key"
        args.push("--use-signing-config=false", "--tlog-upload=false") unless @tlog
        args
      end

      # @return [Array<String>] trust and claim verification flags
      def verify_args
        args = ["--check-claims=true"]
        if @mode == "key"
          args.push("--key", "env://#{PUBLIC_KEY}")
        else
          args.push("--certificate-identity", @identity, "--certificate-oidc-issuer", @issuer)
        end
        args << "--insecure-ignore-tlog=true" unless @tlog
        args
      end

      # @param output [String] Cosign's verified DSSE envelopes, one per line
      # @param path [String] the predicate we prepared
      # @param type [String] Cosign predicate type
      # @param reference [String] verified repository digest
      # @return [Boolean] an attestation matches our predicate and image
      def attestation_matches?(output, path, type, reference)
        predicate = JSON.parse(File.read(path))
        repository, digest = reference.split("@sha256:", 2)
        subject = { "name" => repository, "digest" => { "sha256" => digest } }
        verified_statements(output).any? do |statement|
          statement["predicateType"] == (type == "cyclonedx" ? CYCLONEDX : type) &&
            statement["subject"] == [subject] && statement["predicate"] == predicate
        end
      end

      # @param output [String] Cosign's verified DSSE envelopes
      # @param reference [String] verified repository digest
      # @return [Boolean] a verified statement matches Cosign's image signature
      def signature_matches?(output, reference)
        subject = { "digest" => { "sha256" => reference.split("@sha256:", 2).last } }
        subjects = [[subject], [subject.merge("annotations" => {})]]
        verified_statements(output).any? do |statement|
          statement["_type"] == "https://in-toto.io/Statement/v1" &&
            statement["predicateType"] == COSIGN_SIGNATURE && statement["predicate"] == {} &&
            subjects.include?(statement["subject"])
        end
      end

      # @param output [String] Cosign's verified DSSE envelopes, one per line
      # @return [Array<Hash>] decoded in-toto statements
      def verified_statements(output)
        output.each_line.filter_map do |line|
          envelope = JSON.parse(line)
          next unless envelope.is_a?(Hash) && envelope["payloadType"] == "application/vnd.in-toto+json" &&
            envelope["payload"].is_a?(String)

          statement = JSON.parse(Base64.strict_decode64(envelope["payload"]))
          statement if statement.is_a?(Hash)
        rescue JSON::ParserError, ArgumentError
          nil
        end
      end

      # @param operation [String] safe diagnostic label
      # @param argv [Array<String>] program and arguments
      # @param directory [String, nil] private Trivy working directory
      # @return [String] stdout, kept out of logs
      def capture(operation, *argv, directory: nil)
        if directory
          # Trivy environment options can override the files and data it reads or writes.
          blocked = ENV.keys.grep(/\ATRIVY_/) + [SIGNING_KEY, PUBLIC_KEY, "COSIGN_PASSWORD"]
          env = blocked.to_h { |key| [key, nil] }
          stdout, _stderr, status = Open3.capture3(env.merge("TMPDIR" => directory), *argv, chdir: directory)
        else
          # Keep Cosign writes in the verified repository.
          stdout, _stderr, status = Open3.capture3({ "COSIGN_REPOSITORY" => nil }, *argv)
        end
        raise ActionFailed, "#{operation} failed" unless status.success?

        stdout
      rescue SystemCallError, IOError
        raise ActionFailed, "Could not run #{operation}", cause: nil
      end
    end
  end
end
