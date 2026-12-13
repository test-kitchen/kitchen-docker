# frozen_string_literal: true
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

require "json" unless defined?(JSON)
require "tmpdir" unless defined?(Dir.mktmpdir)

module Kitchen
  module Docker
    # Gates publication on the configured image scanners.
    class ImageScan
      # Severity order for applying the vulnerability threshold.
      SEVERITIES = %w{UNKNOWN LOW MEDIUM HIGH CRITICAL}.freeze
      # Supported scanner names in driver configuration.
      SCANNERS = %w{trivy scout}.freeze
      # Trivy settings that affect database preparation without changing policy.
      DB_ENV = %w{TRIVY_CACHE_DIR TRIVY_DB_REPOSITORY TRIVY_JAVA_DB_REPOSITORY}.freeze
      # Trivy scan timeout in seconds, including database preparation.
      TIMEOUT = 300
      # Read the active endpoint only if the context does not configure TLS.
      CONTEXT_HOST = "{{if or .TLSMaterial.docker .Endpoints.docker.SkipTLSVerify}}" \
        "{{else}}{{.Endpoints.docker.Host}}{{end}}"

      # @param driver [Kitchen::Driver::Docker] configured Docker client
      def initialize(driver)
        @driver = driver
        @scanners = driver[:publish_scanners]
        unless @scanners.is_a?(Array) && !@scanners.empty? && (@scanners - SCANNERS).empty? && @scanners.uniq == @scanners
          raise ActionFailed, "Set publish_scanners to a list containing trivy, scout, or both"
        end

        @severity = SEVERITIES.find { |severity| severity == driver[:publish_scan_severity] }
        raise ActionFailed, "Set publish_scan_severity to one of #{SEVERITIES.join(", ")}" unless @severity

        @blocking_severities = SEVERITIES.drop(SEVERITIES.index(@severity))
      end

      # @return [String] effective Docker endpoint for both publication and scanning
      def docker_host
        host = @driver.docker_capture("context", "inspect", "--format", CONTEXT_HOST, subject: "image scan")
        return host if host.match?(%r{\Aunix:///[^\r\n]+\z})
        return host if host.start_with?("tcp://") && !docker_tls?

        raise ActionFailed, "Publication scanning requires a Docker Unix socket or a TCP endpoint without TLS"
      end

      # @param image_id [String] full ID returned by Docker commit
      # @param docker_host [String] Docker endpoint used for the commit
      # @return [Hash, nil] Trivy finding counts when Trivy is enabled
      def scan(image_id, docker_host:)
        summary = scan_trivy(image_id, docker_host) if @scanners.include?("trivy")
        scan_scout(image_id, docker_host) if @scanners.include?("scout")
        summary
      end

      private

      # @param image_id [String] committed Docker image ID
      # @param docker_host [String] resolved Docker endpoint
      # @return [void]
      def scan_scout(image_id, docker_host)
        severities = @blocking_severities.map { |severity| severity == "UNKNOWN" ? "unspecified" : severity.downcase }
        process = Mixlib::ShellOut.new(@driver[:binary], "--host", docker_host, "scout", "cves",
          "--exit-code", "--only-severity", severities.join(","), "local://#{image_id}",
          environment: { "DOCKER_HOST" => docker_host, "DOCKER_CONTEXT" => nil }, timeout: TIMEOUT)
        process.run_command
        case process.exitstatus
        when 0
          nil
        when 2
          raise ActionFailed, "Docker Scout blocked publication (vulnerabilities at #{@severity} or higher)"
        else
          raise ActionFailed, "Docker Scout could not complete the image scan"
        end
      rescue Mixlib::ShellOut::CommandTimeout
        raise ActionFailed, "Docker Scout image scan timed out", cause: nil
      rescue SystemCallError, IOError
        raise ActionFailed, "Could not run the Docker Scout image scan", cause: nil
      end

      # @param image_id [String] committed Docker image ID
      # @param docker_host [String] resolved Docker endpoint
      # @return [Hash] image ID, threshold and finding counts on success
      def scan_trivy(image_id, docker_host)
        summary = summarise(run_trivy(image_id, docker_host), image_id)
        vulnerabilities = summary[:blocking_vulnerabilities]
        secrets = summary[:secrets]
        if vulnerabilities > 0 || secrets > 0
          raise ActionFailed, "Trivy blocked publication (#{vulnerabilities} vulnerabilities at #{@severity} or higher, #{secrets} secrets)"
        end

        summary
      end

      # @return [Boolean] whether Docker requests TLS outside a named context
      def docker_tls?
        %i{tls tls_verify tls_cacert tls_cert tls_key}.any? { |key| @driver[key] } ||
          %w{DOCKER_TLS DOCKER_TLS_VERIFY DOCKER_CERT_PATH}.any? { |key| !ENV[key].to_s.empty? }
      end

      # @param image_id [String] committed Docker image ID
      # @param docker_host [String] resolved Docker endpoint
      # @return [String] JSON from a successful local scan
      def run_trivy(image_id, docker_host)
        Dir.mktmpdir("kitchen-trivy-") do |dir|
          process = Mixlib::ShellOut.new("trivy", "image", "--image-src", "docker", "--docker-host", docker_host,
            "--scanners", "vuln,secret", "--image-config-scanners", "secret", "--severity", SEVERITIES.join(","),
            "--config=", "--ignorefile=", "--secret-config=", "--cache-backend", "memory", "--list-all-pkgs=false",
            "--format", "json", "--quiet", "--timeout", "#{TIMEOUT}s", "--", image_id,
            environment: scanner_environment(dir), cwd: dir, timeout: TIMEOUT + 15)
          process.run_command
          raise ActionFailed, "Trivy could not complete the image scan" unless process.exitstatus == 0

          process.stdout
        end
      rescue Errno::ENOENT
        raise ActionFailed, "Trivy was not found on PATH", cause: nil
      rescue Mixlib::ShellOut::CommandTimeout
        raise ActionFailed, "Trivy image scan timed out", cause: nil
      rescue SystemCallError, IOError
        raise ActionFailed, "Could not run the Trivy image scan", cause: nil
      end

      # @param dir [String] private directory for temporary image data
      # @return [Hash] environment overrides for the subprocess
      def scanner_environment(dir)
        # Inherited options can change what Trivy scans or where it sends reports.
        env = (ENV.keys.grep(/\ATRIVY_/) - DB_ENV).to_h { |key| [key, nil] }
        env["TRIVY_CACHE_DIR"] = File.expand_path(ENV["TRIVY_CACHE_DIR"]) if ENV["TRIVY_CACHE_DIR"]
        env.merge("TMPDIR" => dir)
      end

      # @param output [String] JSON from Trivy
      # @param image_id [String] image ID expected in the report
      # @return [Hash] only the verified image ID, threshold and counts
      def summarise(output, image_id)
        report = JSON.parse(output)
        unless report.is_a?(Hash) && report["SchemaVersion"] == 2 && report["ArtifactType"] == "container_image" &&
            report["Metadata"].is_a?(Hash) && report["Metadata"]["ImageID"] == image_id
          raise ActionFailed, "Trivy did not return a report for the committed Docker image"
        end

        summary = { image_id: image_id.dup.freeze, vulnerability_severity: @severity,
                    blocking_vulnerabilities: 0, secrets: 0 }
        result_list(report, "Results").each do |result|
          summary[:secrets] += result_list(result, "Secrets").length
          summary[:blocking_vulnerabilities] += result_list(result, "Vulnerabilities").count do |finding|
            severity = finding["Severity"] if finding.is_a?(Hash)
            raise ActionFailed, "Trivy returned an invalid vulnerability severity" unless SEVERITIES.include?(severity)

            @blocking_severities.include?(severity)
          end
        end
        summary.freeze
      rescue JSON::ParserError, EncodingError
        raise ActionFailed, "Trivy returned an invalid image scan report", cause: nil
      end

      # @param record [Hash] Trivy report or result
      # @param key [String] list field omitted by Trivy when empty
      # @return [Array] fields from the report
      def result_list(record, key)
        results = record.fetch(key, []) if record.is_a?(Hash)
        raise ActionFailed, "Trivy returned an invalid image scan report" unless results.is_a?(Array)

        results
      end
    end
  end
end
