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

require "spec_helper"

describe Kitchen::Docker::PublicationEvidence do
  let(:repository) { "registry.example.org/app" }
  let(:tag) { "#{repository}:1.2.3" }
  let(:digest) { "d" * 64 }
  let(:reference) { "#{repository}@sha256:#{digest}" }
  let(:image) { "sha256:#{"a" * 64}" }
  let(:driver) { Kitchen::Driver::Docker.new(options) }
  let(:options) do
    { publish_sbom: true, publish_sign: "keyless", publish_cosign_identity: "ci@example.org",
      publish_cosign_issuer: "https://example.org" }
  end
  let(:scan_policy) { described_class::SCAN_POLICY }
  let(:signature_type) { "https://sigstore.dev/cosign/sign/v1" }
  let(:evidence) { described_class.from_config(driver, tag) }
  let(:calls) { [] }
  let(:predicates) { {} }
  let(:failure) { nil }
  let(:verified_digest) { digest }
  let(:verified_predicate) { nil }
  let(:signed_digest) { digest }
  let(:signed_subject) { { digest: { sha256: signed_digest }, annotations: {} } }
  let(:sign_statement) do
    { _type: "https://in-toto.io/Statement/v1", predicateType: signature_type, subject: [signed_subject], predicate: {} }
  end
  let(:sbom_format) { "CycloneDX" }
  let(:summary) do
    { image_id: image, vulnerability_severity: "HIGH", blocking_vulnerabilities: 0,
      secrets: 0, raw_report: "private finding" }
  end
  let(:bom) do
    { "bomFormat" => sbom_format, "specVersion" => "1.7", "vulnerabilities" => [],
      "metadata" => { "component" => { "type" => "container" } } }
  end

  around do |example|
    Dir.mktmpdir do |root|
      @root = root
      example.run
    end
  end

  before do
    allow(Dir).to receive(:tmpdir).and_return(@root)
    allow(driver).to receive(:docker_capture).with("image", "save", "--output", kind_of(String), image, subject: tag) do |*args|
      File.write(args[3], "image archive")
      calls << ["docker", "save", image]
    end
    allow(Open3).to receive(:capture3) do |env, tool, command, *args, chdir: nil|
      calls << [tool, command, *args]
      expect(env["COSIGN_REPOSITORY"]).to be_nil if tool == "cosign"
      if [tool, command] == failure
        ["credential in stdout", "private finding in stderr", instance_double(Process::Status, success?: false)]
      else
        output = mock_output(tool, command, args, chdir)
        [output, "private finding in stderr", instance_double(Process::Status, success?: true)]
      end
    end
  end

  def mock_output(tool, command, args, directory)
    if tool == "trivy"
      expect(File.read(File.join(directory, args.fetch(args.index("--input") + 1)))).to eq("image archive")
      File.write(args.fetch(args.index("--output") + 1), JSON.generate(bom))
    elsif command == "attest"
      predicates[args.fetch(args.index("--type") + 1)] = JSON.parse(File.read(args.fetch(args.index("--predicate") + 1)))
    elsif command == "verify-attestation"
      type = args.fetch(args.index("--type") + 1)
      return encode_statement(sign_statement) if type == signature_type

      statement = { predicateType: type == "cyclonedx" ? described_class::CYCLONEDX : type,
                    subject: [{ name: repository, digest: { sha256: verified_digest } }],
                    predicate: verified_predicate || predicates.fetch(type) }
      return encode_statement(statement)
    end
    ""
  end

  def encode_statement(statement)
    JSON.generate(payloadType: "application/vnd.in-toto+json", payload: Base64.strict_encode64(JSON.generate(statement))) + "\n"
  end

  it "generates the SBOM before the push and publishes only the safe predicates to the verified digest" do
    expect(evidence.publish(image, scan_summary: summary) do
      expect(calls.map(&:first)).to eq(%w{cosign docker trivy})
      expect(Dir.glob("#{@root}/**/image.tar")).to be_empty
      reference
    end).to eq(reference)
    expect(calls.drop(3).map { |_, command, *| command }).to eq(%w{attest verify-attestation attest verify-attestation sign verify-attestation})
    expect(calls.drop(3).map(&:last).uniq).to eq([reference])
    expect(calls.last).to include("--check-claims=true", "--certificate-identity", "ci@example.org",
      "--certificate-oidc-issuer", "https://example.org", "--type", signature_type)
    expect(predicates.fetch("cyclonedx")).to eq(bom)
    expect(predicates.fetch(scan_policy)).to eq({ "image_id" => image, "threshold" => "HIGH", "blocking_vulnerabilities" => 0, "result" => "pass" })
    expect(Dir.children(@root)).to be_empty
  end

  context "with a key and no transparency service" do
    let(:options) { { publish_sign: "key", publish_cosign_tlog: false } }

    it "signs without generating evidence and passes only environment references to Cosign" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with(described_class::SIGNING_KEY).and_return("private material")
      allow(ENV).to receive(:[]).with(described_class::PUBLIC_KEY).and_return("public material")
      expect(evidence.publish(image) { reference }).to eq(reference)
      expect(calls.map { |_, command, *| command }).to eq(%w{version sign verify-attestation})
      expect(calls[1]).to include("--key", "env://#{described_class::SIGNING_KEY}", "--use-signing-config=false", "--tlog-upload=false")
      expect(calls[2]).to include("--key", "env://#{described_class::PUBLIC_KEY}", "--insecure-ignore-tlog=true")
    end
  end

  context "with inadequate keyless trust" do
    let(:options) { { publish_sign: "keyless", publish_cosign_identity: "ci@example.org", publish_cosign_tlog: false } }

    it "rejects the configuration before running any commands" do
      expect { evidence }.to raise_error(Kitchen::ActionFailed, /Keyless signing requires/)
      expect(calls).to be_empty
    end
  end

  context "when Trivy fails" do
    let(:failure) { %w{trivy image} }

    it "blocks the push and disposes of the archive and any transient evidence" do
      expect { evidence.publish(image) { raise "unexpected push" } }
        .to raise_error(Kitchen::ActionFailed, "Trivy SBOM generation failed")
      expect(Dir.children(@root)).to be_empty
    end
  end

  context "when Trivy produces a different document format" do
    let(:sbom_format) { "not CycloneDX" }

    it "blocks the push" do
      expect { evidence.publish(image) { raise "unexpected push" } }
        .to raise_error(Kitchen::ActionFailed, /SBOM for the committed image/)
    end
  end

  it "rejects a failed or unrelated scan summary before any push" do
    [summary.merge(secrets: 1), summary.merge(blocking_vulnerabilities: 1), summary.merge(image_id: "other")].each do |report|
      expect { evidence.publish(image, scan_summary: report) { raise "unexpected push" } }
        .to raise_error(Kitchen::ActionFailed, /Invalid vulnerability policy evidence/)
    end
    expect(Dir.children(@root)).to be_empty
  end

  it "does not attest or sign when the publisher cannot verify the digest" do
    expect { evidence.publish(image) { raise Kitchen::ActionFailed, "unconfirmed digest" } }
      .to raise_error(Kitchen::ActionFailed, "unconfirmed digest")
    expect(calls.map { |argv| argv[1] }).to eq(%w{version save image})
    expect(Dir.children(@root)).to be_empty
  end

  context "when attestation verification returns different evidence" do
    let(:verified_predicate) { { "bomFormat" => "CycloneDX", "specVersion" => "1.0" } }

    it "preserves the prepared evidence and directs recovery to the original digest" do
      expect { evidence.publish(image, scan_summary: summary) { reference } }
        .to raise_error(Kitchen::ActionFailed, /expected cyclonedx predicate.*Recover only #{Regexp.escape(reference)}/)
      expect(calls.map { |argv| argv[1] }).not_to include("sign")
      directory = File.join(@root, Dir.children(@root).fetch(0))
      expect(File.stat(directory).mode & 0o777).to eq(0o700)
      expect(Dir.children(directory)).to contain_exactly("sbom.cdx.json", "vulnerability-policy.json", "verified-image.json")
      expect(JSON.parse(File.read(File.join(directory, "verified-image.json")))).to include("reference" => reference, "image_id" => image)
      expect(File.read(File.join(directory, "vulnerability-policy.json"))).not_to include("private finding", "secrets")
    end
  end

  context "when image signature verification fails" do
    let(:options) { super().merge(publish_sbom: false) }
    let(:failure) { %w{cosign verify-attestation} }

    it "reports the phase and verified registry reference without exposing subprocess diagnostics" do
      expect { evidence.publish(image) { reference } }
        .to raise_error(Kitchen::ActionFailed, /Cosign signature verification failed\. Recover only #{Regexp.escape(reference)}/)
      expect(Dir.glob("#{@root}/**/verified-image.json").size).to eq(1)
    end
  end

  context "when Cosign succeeds but returns only a signed CycloneDX attestation" do
    let(:sign_statement) { super().merge(predicateType: described_class::CYCLONEDX, predicate: bom) }

    it "requires a verified image signature before completing publication" do
      expect { evidence.publish(image) { reference } }
        .to raise_error(Kitchen::ActionFailed, /Could not confirm the Cosign image signature.*Recover only/)
      expect(Dir.glob("#{@root}/**/verified-image.json").size).to eq(1)
    end
  end

  context "when Cosign returns an image signature for a different digest" do
    let(:signed_digest) { "e" * 64 }

    it "rejects the signature" do
      expect { evidence.publish(image) { reference } }
        .to raise_error(Kitchen::ActionFailed, /Could not confirm the Cosign image signature/)
    end
  end

  context "when a custom attestation uses the reserved image signature type" do
    let(:sign_statement) do
      super().merge(_type: "https://in-toto.io/Statement/v0.1", subject: [signed_subject.merge(name: repository)])
    end

    it "rejects the custom statement" do
      expect { evidence.publish(image) { reference } }
        .to raise_error(Kitchen::ActionFailed, /Could not confirm the Cosign image signature/)
    end
  end

  context "when the signing command fails" do
    let(:failure) { %w{cosign sign} }

    it "keeps the recovery receipt and evidence without running signature verification" do
      expect { evidence.publish(image) { reference } }
        .to raise_error(Kitchen::ActionFailed, /Cosign signing failed\. Recover only #{Regexp.escape(reference)}/)
      expect(calls.last).to start_with("cosign", "sign")
      expect(Dir.glob("#{@root}/**/verified-image.json").size).to eq(1)
      expect(Dir.glob("#{@root}/**/sbom.cdx.json").size).to eq(1)
    end
  end

  context "when Cosign reports the predicate for another digest" do
    let(:verified_digest) { "e" * 64 }

    it "blocks publication before signing the image" do
      expect { evidence.publish(image) { reference } }
        .to raise_error(Kitchen::ActionFailed, /did not verify the expected cyclonedx predicate/)
      expect(calls.map { |argv| argv[1] }).not_to include("sign")
    end
  end
end
