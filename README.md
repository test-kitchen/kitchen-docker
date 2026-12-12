# kitchen-docker

[![Gem Version](https://img.shields.io/gem/v/kitchen-docker.svg)](https://rubygems.org/gems/kitchen-docker)
[![License](https://img.shields.io/badge/license-Apache_2-blue.svg)](https://www.apache.org/licenses/LICENSE-2.0)

A [Test Kitchen][test_kitchen_docs] **driver** and **transport** for Docker.

The driver builds an image for each platform and runs a container from it. The
transport runs your commands inside that container with `docker exec`, so no
SSH or WinRM server is needed. Together they let you converge and verify a
cookbook against a dozen distributions in about the time it takes one virtual
machine to boot.

> **Maintainers wanted.** This driver is currently without a maintainer and has
> known issues. If you would like to take it on — including expanding the CI
> coverage — please reach out in
> [#test-kitchen on Chef Community Slack](https://chefcommunity.slack.com/archives/C2B6G1WCQ).
> Until then, we recommend [kitchen-dokken][dokken] for Chef Infra testing with
> Docker containers.

## Contents

* [Requirements](#requirements)
* [Installation](#installation)
* [Quick start](#quick-start)
* [How it works](#how-it-works)
* [Choosing an image and platform](#choosing-an-image-and-platform)
* [Driver configuration](#driver-configuration)
* [Transport configuration](#transport-configuration)
* [Logging into a container](#logging-into-a-container)
* [Other commands](#other-commands)
* [Examples](#examples)
* [Using with Chef](#using-with-chef)
* [Troubleshooting](#troubleshooting)
* [Contributing](#contributing)
* [License](#license)

## Requirements

* [Docker][docker_installation] 1.5 or newer, running locally or reachable over
  the network.
* Ruby 3.1 or newer.

## Installation

This driver ships as part of [Cinc Workstation][cinc_workstation] and
[Chef Workstation][chef_workstation]. If you have either installed, there is
nothing else to do.

To install it into a standalone Ruby:

```sh
gem install kitchen-docker
```

Or add it to your cookbook's `Gemfile`:

```ruby
gem "kitchen-docker"
```

## Quick start

Create a `kitchen.yml` in your cookbook:

```yaml
---
driver:
  name: docker

transport:
  name: docker

provisioner:
  name: cinc_infra

verifier:
  name: cinc_auditor

platforms:
  - name: ubuntu-24.04
  - name: almalinux-9

suites:
  - name: default
    run_list:
      - recipe[my_cookbook::default]
```

That is a complete configuration — no `image`, no `platform`, no
`run_command`. The driver derives them from each platform name.

Run it:

```sh
kitchen test
```

Test Kitchen will, for each platform, build an image, start a container,
converge your cookbook, run the verifier, and destroy the container. To work
interactively instead:

```sh
kitchen converge default-ubuntu-2404   # build, start, and converge
kitchen login default-ubuntu-2404      # get a shell inside the container
kitchen verify default-ubuntu-2404     # run the tests
kitchen destroy default-ubuntu-2404    # clean up
```

The examples above use the `cinc_infra` provisioner and `cinc_auditor`
verifier. If you use Chef Workstation, substitute `chef_infra` and `inspec` —
see [Using with Chef](#using-with-chef). No driver changes are needed.

## How it works

Knowing the sequence makes the configuration options below much easier to
place:

1. **Generate a Dockerfile.** The driver writes one based on `image` and
   `platform`: it installs an SSH server and `sudo`, creates the `username`
   account, and authorises the generated `public_key`. Anything in
   `provision_command` is appended. Supply your own with
   [`dockerfile`](#images-and-building) to skip all of this.
2. **Build the image**, sending `build_context` (your cookbook directory) to
   the daemon if the daemon needs it.
3. **Run a container** from the image with `run_command` as PID 1 — by default
   `sshd`, which keeps the container alive and gives Test Kitchen something to
   connect to.
4. **Run commands in it.** With `transport: docker` this is `docker exec`. With
   the default SSH transport, it is SSH to the forwarded port using the
   generated key.

Because the image is rebuilt from a Dockerfile, most driver options are
*image*-level (`build_options`, `provision_command`) or *container*-level
(`volume`, `privileged`, `forward`). The tables below are grouped that way.

## Choosing an image and platform

For most platforms, the name is all you need. The driver splits it on the first
`-` into an image and a platform family:

```yaml
platforms:
  - name: ubuntu-24.04     # image: ubuntu:24.04,    platform: ubuntu
  - name: almalinux-9      # image: almalinux:9,     platform: almalinux
  - name: fedora-latest    # image: fedora:latest,   platform: fedora
```

`centos` is special-cased, because its images are tagged `centos7` rather than
`centos:7`.

Set `image` and `platform` explicitly when the image name does not match the
distribution, which is common for vendor or mirror images:

```yaml
platforms:
  - name: centos-stream-9
    driver:
      image: dokken/centos-stream-9
      platform: centosstream
```

`platform` selects how the Dockerfile bootstraps the container, so it must be
one the driver recognises:

| `platform` | Notes |
| --- | --- |
| `debian`, `ubuntu` | Also honours [`disable_upstart`](#provisioning-the-image). |
| `rhel`, `centos`, `oraclelinux` | Shared RHEL package set. |
| `almalinux`, `rockylinux`, `centosstream` | RHEL rebuilds, each with its own package set. |
| `amazonlinux` | Adds `--allowerasing` to `dnf install`. |
| `fedora` | |
| `arch` | |
| `gentoo`, `gentoo-paludis` | |
| `opensuse`, `opensuse/leap`, `opensuse/tumbleweed`, `sles` | |
| `photon` | |
| `windows` | Uses Windows containers; see [Windows containers](#windows-containers). |

Anything else raises `Unknown platform '<name>'`. If your distribution is not
listed, supply your own [`dockerfile`](#images-and-building) instead.

## Driver configuration

Everything in this section goes under `driver:` — either at the top level, or
per-platform and per-suite:

```yaml
driver:
  name: docker
  privileged: true          # applies everywhere

platforms:
  - name: ubuntu-24.04
    driver:
      forward:              # applies to this platform only
        - 8080:80
```

### Images and building

| Option | Default | Description |
| --- | --- | --- |
| `image` | derived from the platform name | Base image for the container. |
| `platform` | derived from the platform name | Distribution family, used to bootstrap the image. See [above](#choosing-an-image-and-platform). |
| `dockerfile` | *(none)* | Path to your own Dockerfile, used instead of the generated one. Rendered as [ERB](#using-a-custom-dockerfile). |
| `build_context` | `true` locally, `false` for a remote daemon | Send the working directory to the daemon as build context. Required for `ADD` and `COPY`; slow against a remote daemon. |
| `build_options` | *(none)* | Extra flags for `docker build`, as a string or a map. |
| `build_tempdir` | working directory | Directory the generated Dockerfile is written to. A relative path is resolved against the working directory, and the path must be inside the build context, since `docker build -f` is given it relative to the working directory. |
| `use_cache` | `true` | Use Docker's build cache. `false` adds `--no-cache`. |
| `remove_images` | `false` | Remove the built image on `kitchen destroy`. |
| `package_name` | the instance name, tagged `latest` | Image `kitchen package` commits the container to. |
| `publish_ready` | `false` | Enable publication for a [fresh, reusable Linux container](#publishing-a-verified-linux-image). |
| `publish_hardened_verify` | `false` | Rerun the configured remote Shell verifier on the committed image under [the hardened profile](#verifying-the-image-under-the-hardened-profile) before pushing. |
| `publish_repository` | *(none)* | Registry host, optional port and lowercase repository path, without a scheme, credentials, tag or digest. |
| `publish_scan` | `false` | Require a successful local Trivy vulnerability and secret scan before tagging or pushing a committed image. |
| `publish_scan_severity` | `"HIGH"` | Minimum severity of vulnerabilities that block publication when scanning is enabled. Any detected secret blocks publication. |
| `publish_version` | *(none)* | Exact version string, for example `"1.2.3"` or `"v1.2.3-rc.1"`. |
| `publish_sign` | *(none)* | Sign and verify the published digest with Cosign using `keyless` or `key`. |
| `publish_sbom` | `false` | Generate a CycloneDX SBOM from the committed image and attach it as a signed attestation. Requires `publish_sign`. |
| `publish_cosign_identity` | *(none)* | Exact certificate identity for keyless verification. |
| `publish_cosign_issuer` | *(none)* | Exact certificate OIDC issuer for keyless verification. |
| `publish_cosign_tlog` | `true` | Upload to and verify against the transparency log. Set `false` only with a self-managed key. |
| `docker_platform` | *(none)* | Target architecture, passed as `--platform` to both build and run — e.g. `linux/arm64`. |

### Provisioning the image

| Option | Default | Description |
| --- | --- | --- |
| `provision_command` | *(none)* | Command, or list of commands, to run while building the image. Each becomes a `RUN` line. |
| `disable_upstart` | `true` | Neutralise upstart on Debian and Ubuntu images that ship a broken copy. Ignored on other platforms. |
| `username` | `kitchen` on Linux, unset on Windows | Account created in the image and used for the connection. |
| `private_key` | `.kitchen/docker_id_rsa` | SSH key used to reach the container. Generated on first use if absent. |
| `public_key` | `.kitchen/docker_id_rsa.pub` | Matching public key, authorised in the image. |

### Running the container

| Option | Default | Description |
| --- | --- | --- |
| `run_command` | `sshd -D …` on Linux, `ping -t localhost` on Windows | Process run as PID 1. It must stay in the foreground, or the container will exit immediately. |
| `run_options` | *(none)* | Extra flags for `docker run`, as a string or a map. |
| `instance_name` | generated, unique | `--name` for the container. Set it to give other containers a stable name to `link` to. |
| `hostname` | Docker's default | Container hostname. |
| `memory` | Docker's default | Memory limit in bytes. |
| `cpu` | Docker's default | CPU shares (relative weight). |
| `gpus` | *(none)* | Passed as `--gpus`. Requires a GPU-enabled Docker installation. |
| `isolation` | Docker's default | Isolation technology — `hyperv` or `process` for Windows containers. |
| `interactive` | `false` | Pass `-i`, keeping stdin open. |
| `tty` | `false` | Pass `-t`, allocating a pseudo-TTY. |
| `env_variables` | *(none)* | Environment variables set in the container, as a map. |
| `wait_for_transport` | `true` | Wait for the transport to answer before converging. Set `false` for containers that do not stay up. |

The container itself is always started detached — see [`detach`](#transport-configuration)
under the transport for how provisioner commands are run.

### Networking

| Option | Default | Description |
| --- | --- | --- |
| `forward` | *(none)* | Ports to publish, as `container` or `host:container`. Docker picks the host port if you omit it. |
| `publish_all` | `false` | Publish every exposed port to a random host port (`-P`). |
| `dns` | Docker's default | DNS servers for the container. |
| `add_host` | *(none)* | Extra `/etc/hosts` entries, as a map of hostname to IP. |
| `links` | *(none)* | Other containers to link, as `name:alias`. |
| `use_internal_docker_network` | `false` | Connect over the container's own IP on port 22 instead of a forwarded host port. Needed when Test Kitchen itself runs inside a container. |

### Storage

| Option | Default | Description |
| --- | --- | --- |
| `volume` | *(none)* | Volumes to add, in `docker run -v` syntax. |
| `volumes_from` | *(none)* | Containers whose volumes to mount. |
| `mount` | *(none)* | Mounts in `--mount` syntax. Requires Docker 17.05 or newer. |
| `tmpfs` | *(none)* | tmpfs mounts, e.g. `/tmp` or `/tmp:exec`. |
| `devices` | *(none)* | Host devices to share. Must be absolute paths. |

Each of these accepts a single value or a list.

### Security and privileges

| Option | Default | Description |
| --- | --- | --- |
| `privileged` | `false` | Run the container privileged. Needed for systemd, Docker-in-Docker, and some kernel-level tests. |
| `cap_add` | *(none)* | Capabilities to add, e.g. `SYS_PTRACE`. |
| `cap_drop` | *(none)* | Capabilities to drop. |
| `security_opt` | *(none)* | SELinux or AppArmor profiles — finer-grained than `privileged`. |

### Proxies

| Option | Default | Description |
| --- | --- | --- |
| `http_proxy` | *(none)* | Set as `http_proxy` and `HTTP_PROXY`, both in the image and in the running container. |
| `https_proxy` | *(none)* | Set as `https_proxy` and `HTTPS_PROXY`, in the image and the container. |
| `no_proxy` | *(none)* | Set as `no_proxy` and `NO_PROXY` **in the image only**, for use during the build. |

### Connecting to the Docker daemon

| Option | Default | Description |
| --- | --- | --- |
| `binary` | `docker` | Docker CLI to invoke — e.g. `docker.io`, or an absolute path. |
| `socket` | `$DOCKER_HOST`, else `unix:///var/run/docker.sock` (`npipe:////./pipe/docker_engine` on Windows) | Daemon to talk to. A `tcp://` value also supplies the host used for SSH to the container. |
| `use_sudo` | `false` | Run every `docker` command through `sudo`. |
| `sudo_command` | `sudo -E` | The command `use_sudo` prefixes, for hosts that use something else (`doas`, say). |
| `tls` | `false` | Use TLS when connecting. |
| `tls_verify` | `false` | Verify the daemon's certificate. |
| `tls_cacert` | *(none)* | Path to the CA certificate. |
| `tls_cert` | *(none)* | Path to the client certificate. |
| `tls_key` | *(none)* | Path to the client key. |

## Transport configuration

The `docker` transport runs commands with `docker exec` rather than over SSH or
WinRM. It is the recommended pairing with this driver, and is required for
Windows containers, which have no WinRM service:

```yaml
transport:
  name: docker
```

These options go under `transport:`, not `driver:`.

| Option | Default | Description |
| --- | --- | --- |
| `binary` | `docker` | Docker CLI to invoke. |
| `socket` | `$DOCKER_HOST`, else the platform default | Daemon to talk to. |
| `username` | `kitchen` on Linux, unset on Windows | User that commands run as (`-u`). |
| `working_dir` | *(none)* | Working directory inside the container (`-w`). |
| `temp_dir` | `/tmp`, or `$env:TEMP` on Windows | Directory used to stage uploaded files. |
| `env_variables` | *(none)* | Environment variables for each command. |
| `detach` | `false` | Run provisioner commands with `docker exec -d`, returning immediately instead of waiting for them to finish. `kitchen login` ignores it, so the shell stays usable. |
| `privileged` | `false` | Run commands with `--privileged`. |
| `interactive` | `false` | Pass `-i`. |
| `tty` | `false` | Pass `-t`. |
| `use_sudo` | `false` | Run every `docker` command through `sudo`. |
| `sudo_command` | `sudo -E` | The command `use_sudo` prefixes. |
| `tls`, `tls_verify`, `tls_cacert`, `tls_cert`, `tls_key` | as for the driver | TLS settings for the daemon connection. |

The driver and transport each read their own copy of `binary`, `socket`,
`username`, `use_sudo`, and the TLS settings. If you point one at a non-default
daemon, or need `sudo` to reach it, configure the other the same way.

## Logging into a container

`kitchen login` opens an interactive shell inside a running container, so you
do not have to look up the container ID and run `docker exec` yourself:

```sh
kitchen login default-ubuntu-2404
```

On Linux platforms this starts `/bin/bash --login -i`; on Windows platforms it
starts `powershell`. The transport's `username`, `working_dir`,
`env_variables`, and `privileged` settings are honoured, so the shell matches
the environment the provisioner ran in.

## Other commands

### `kitchen package`

Commits the container to a Docker image, so a converged instance can be kept
and reused:

```sh
kitchen package default-ubuntu-2404
```

```text
-----> Packaging remote instance
       [Docker] Packaged default-ubuntu-2404 as default-ubuntu-2404:latest (sha256:1f51c590...)
```

The image is named after the instance. Set `package_name` for something else:

```yaml
driver:
  name: docker
  package_name: myapp/under-test:candidate
```

Run `docker save` against the result if you want a tarball.

### `kitchen doctor`

Checks that the daemon is reachable and that the configuration points at
things that exist:

```sh
kitchen doctor default-ubuntu-2404
```

```text
-----> The doctor is in
       Docker daemon at unix:///var/run/docker.sock is reachable, running 29.7.2.
```

It reports every problem it finds rather than stopping at the first, and exits
non-zero when there is one: a daemon it cannot reach, a `tls_cacert`,
`tls_cert`, `tls_key`, or `dockerfile` naming a path that is not there, or a
state file naming a container the daemon no longer has.

### `kitchen list --live`

Asks Docker what state each container is actually in, rather than reporting
only the last action Test Kitchen took:

```sh
kitchen list --live
```

```text
Instance             Driver  Provisioner  Verifier  Transport  Last Action  Last Error  Live Status
default-ubuntu-2404  Docker  Shell        Dummy     Docker     Created      <None>      running
```

`running`, `stopped`, `gone` (the state file names a container the daemon does
not have), or `not created`.

## Examples

### Publishing a verified Linux image

Use a Test Kitchen version with `kitchen publish` and `kitchen build`, Docker
with Buildx, and an OCI registry where you have read and write access. Use
Docker's usual login or credential helper outside Kitchen. The driver uses
your Docker CLI and environment. Keep credentials out of `kitchen.yml`.

Set `publish_ready: true` **before creating the instance**. This confirms you
have reviewed the Dockerfile, every layer, the container configuration and
the files left by convergence and verification for redistribution. The
generated SSH image is ineligible. Use a custom Dockerfile without SSH keys
and a foreground command suitable for the published image. Set
`build_context: false` so Docker receives only the rendered Dockerfile.
Publication creates no SSH key and opens no SSH port. Invalid preparation
or destination settings disable the publish hook before a clean build can
destroy an existing source. Explicit cleanup remains available.

The smoke test requires `/bin/true`. If you execute guest commands through
the Docker transport, include `/bin/bash` and use an attached session without
a TTY. Bash reads the streamed script from `/dev/fd/3`. Commands inside the
script read from `/dev/null` unless they redirect their input. This keeps
temporary scripts out of the image and prevents a command that reads stdin
from consuming later verification steps.

For example, save this as `Dockerfile.release`.

```dockerfile
FROM alpine:3.22
```

Replace the example destination with your own registry and an unused version.
This example writes a marker into the container's writable layer and checks
it before publication.

```yaml
driver:
  name: docker
  dockerfile: Dockerfile.release
  build_context: false
  instance_name: kitchen-release-example
  run_command: sleep 3600
  publish_ready: true
  publish_repository: registry.example.org/team/app
  publish_version: "1.2.3"
transport:
  name: docker
  username: root
provisioner:
  name: dummy
lifecycle:
  post_converge:
    - local: docker exec kitchen-release-example touch /release-marker
verifier:
  name: shell
  command: docker exec kitchen-release-example test -f /release-marker
platforms:
  - name: alpine
suites:
  - name: default
```

Run `kitchen build default-alpine` for a clean test cycle. Kitchen destroys
the source after publication succeeds. To keep the verified container, run
`kitchen verify default-alpine` followed by `kitchen publish default-alpine`.
Destroy it yourself when finished. Local packaging and snapshot export
continue to use `package_name` and never push.

The driver commits the running container, tags the resulting image ID and
pushes that one version. It checks the registry digest against the push
result, pulls by digest, compares image IDs and runs `/bin/true` in a fresh
container without networking. It keeps the local tag and reports the full
`repository@sha256:…` reference. Use that reference to reproduce the result.

```sh
docker run --rm --network none --entrypoint test "$PUBLISHED_REFERENCE" -f /release-marker
```

### Scan before publishing

Install [Trivy](https://trivy.dev/docs/latest/) on the Kitchen host and add
`publish_scan: true` to the driver configuration. Set
`publish_scan_severity` to `UNKNOWN`, `LOW`, `MEDIUM`, `HIGH` (the default),
or `CRITICAL`. Vulnerabilities at or above that threshold and any detected
secret in the image filesystem or image configuration block publication.

The scan uses the full ID from Docker commit and the publisher's resolved
Docker endpoint. Trivy needs access to that Unix socket or TCP endpoint
without TLS as the user running Kitchen. Trivy can download or refresh its
vulnerability databases during a scan. It uses the usual database cache and
honours `TRIVY_CACHE_DIR`, `TRIVY_DB_REPOSITORY` and
`TRIVY_JAVA_DB_REPOSITORY`. Project Trivy configuration and ignore files
cannot override the publication policy.

Findings, a missing scanner, a timeout or an unusable report stop publication
before tagging or pushing. Kitchen keeps the source container after a
failed scan. The error shows only finding counts or a scanner failure message.

#### Verifying the image under the hardened profile

Set `publish_hardened_verify: true` under `driver` alongside
`publish_ready: true`. Use a Linux image with `/bin/bash` and configure the
built-in Shell verifier to run its command inside the container.

```yaml
verifier:
  name: shell
  remote_exec: true
  command: test -f /release-marker
```

After the source passes its normal verification, the driver starts the
committed image by ID with its configured entrypoint and command. The fresh
container has no external network, a read-only root filesystem, all
capabilities dropped and `no-new-privileges`. Its main process must stay up
while the Shell verifier runs. The verifier can use loopback and read files
already present in the image. Choose a command that can also run on the
unrestricted source.

The driver uses the configured Docker transport to stream the same guest
command into the fresh container. Use matching Docker client settings on
the driver and transport, with `detach`, `tty` and transport `privileged`
disabled. Host-side Shell commands and other verifier plugins are
unsupported for this check. This includes InSpec and verifiers that need
uploads or install steps.

The driver removes the temporary container before tagging and pushing. If
the verifier fails, Kitchen retains the source and skips publication. The
committed image may remain untagged in the local image store. The post-pull
smoke test still checks the published digest.

**Signing and SBOMs**

With Cosign 3.x on the host, set `publish_sign: keyless` and configure the exact
`publish_cosign_identity` and `publish_cosign_issuer` expected in the certificate.
Provide the OIDC identity through Cosign's ambient credential provider, such as
a GitHub Actions runner with OIDC enabled. The transparency log is enabled by
default. Opting in to signing this way authorises Cosign to publish signing
metadata to Sigstore.

For `publish_sign: key`, provide the PEM-encoded Cosign private and public keys
to the Kitchen host process in `KITCHEN_DOCKER_COSIGN_PRIVATE_KEY` and
`KITCHEN_DOCKER_COSIGN_PUBLIC_KEY`. Set Cosign's `COSIGN_PASSWORD` in the same
environment when the private key is encrypted. Keep this material out of
`kitchen.yml`, the guest and any lifecycle command. A self-managed key can use
`publish_cosign_tlog: false` to sign without a transparency service and verify
against the configured public key.

Set `publish_sbom: true` and put Trivy on the host's PATH to add a signed
CycloneDX SBOM. Kitchen exports the committed image by its local ID before
pushing and removes the temporary export after SBOM generation. The signed
attestation and image signature are published and verified against the
registry digest only after the pull and smoke checks succeed. Use a registry
that supports Cosign's OCI referrers. Kitchen finishes the build only after
every requested attestation and the image signature verify. This flow was
tested with Cosign 3.1.3 and Trivy 0.77.0.

**Before publishing**

* Leave the source unchanged from verification through publication. The
  driver checks its identity and Kitchen's verification record. It cannot
  detect every filesystem change. After a login, an interactive command or
  another modification, verify again before publishing.
* [Docker commit](https://docs.docker.com/reference/cli/docker/container/commit/)
  includes guest files and image configuration. Never introduce secrets,
  private keys, sensitive logs or build credentials. Deleting a file cannot
  sanitise an earlier layer. Check files uploaded by provisioners, verifiers
  and lifecycle hooks, including any scripts or logs they leave behind.
* Mounted data is excluded from the commit. The driver rejects mounts,
  including inherited volumes. It also rejects privileged mode, driver
  environment and proxy settings, `run_options`, `remove_images` and build
  options other than `-q` or `--quiet`. Checks for common credential and proxy
  variable names cannot detect every secret.
* Use a registry with immutable tags and reserve the destination for one
  writer. The driver checks for local and remote collisions and locks the
  tag across Kitchen processes sharing a temporary directory. Docker cannot
  atomically reserve a tag against other clients. Both client and daemon
  must reach the same registry.

**Recovery**

A failed verification blocks publication. Correct the problem and verify
again. If tagging or pushing fails, the driver keeps the source and tries
to remove only its own local tag. Check both the local tag and the registry
before retrying `kitchen publish`.
A lost response or a failed digest check can leave a published version.
Kitchen never deletes remote content or replaces an existing version.
Inspect any existing tag and use a new version if needed.

If Cosign fails after the image is verified, Kitchen keeps the source and local
tag. The error reports the exact digest and a private evidence directory.
Use `verified-image.json` there to confirm the image ID, digest and predicate
files. Finish publication with Cosign against the recorded digest, without
re-running a clean build or pushing the version again. Unset
`COSIGN_REPOSITORY` so Cosign uses the repository in the digest reference. Use
`cosign attest --type <type> --predicate <file> <digest-reference>` for each
recorded predicate, `cosign verify-attestation --type <type> <digest-reference>`
to check it, and `cosign sign <digest-reference>` followed by
`cosign verify-attestation --type https://sigstore.dev/cosign/sign/v1 <digest-reference>`
for the image signature. Apply the original trust
settings to each command:

* For keyless verification, pass `--certificate-identity` and
  `--certificate-oidc-issuer` with the configured values.
* For key signing, pass `--key env://KITCHEN_DOCKER_COSIGN_PRIVATE_KEY` when
  signing or attesting and `--key env://KITCHEN_DOCKER_COSIGN_PUBLIC_KEY`
  when verifying. If transparency logging was disabled, use
  `--use-signing-config=false --tlog-upload=false` on signing commands and
  `--insecure-ignore-tlog=true` on verification commands.

Compare verified predicate contents against the retained files. The image
signature is an in-toto v1 statement with an empty predicate and a single
unnamed subject carrying the recorded digest. After recovery, remove the
evidence directory and use `kitchen destroy` when ready to remove the source.

If source cleanup failed after a successful build, restore daemon access and retry
`kitchen destroy`. An inconclusive container inspection leaves the cleanup
checkpoint in place.

### Testing a systemd service

systemd needs to run as PID 1 with enough privileges to manage cgroups:

```yaml
platforms:
  - name: almalinux-9
    driver:
      run_command: /usr/sbin/init
      privileged: true
      volume: /sys/fs/cgroup:/sys/fs/cgroup:ro
```

Because `run_command` is no longer `sshd`, pair this with `transport: docker`
so Test Kitchen does not try to connect over SSH.

### Using a custom Dockerfile

Point `dockerfile` at your own file to bypass the generated one entirely:

```yaml
platforms:
  - name: custom
    driver:
      dockerfile: test/Dockerfile
      username: dockerfile
      password: dockerfile
```

The file is rendered as an **ERB template**, and every driver configuration key
is available as an instance variable of the same name — `@username`, `@image`,
`@public_key`, and so on, including keys you invent yourself (`@password`
above). That is how a custom Dockerfile authorises the key Test Kitchen will
connect with:

```erb
FROM almalinux:latest
RUN dnf install -y sudo openssh-server openssh-clients which curl
RUN ssh-keygen -t rsa -f /etc/ssh/ssh_host_rsa_key
RUN useradd -d /home/<%= @username %> -m -s /bin/bash <%= @username %>
RUN echo '<%= @username %> ALL=(ALL) NOPASSWD:ALL' >> /etc/sudoers
RUN mkdir -p /home/<%= @username %>/.ssh && chmod 0700 /home/<%= @username %>/.ssh
RUN echo '<%= IO.read(@public_key).strip %>' >> /home/<%= @username %>/.ssh/authorized_keys
```

A working copy lives in [`test/Dockerfile`](test/Dockerfile). Your Dockerfile
is responsible for the SSH server and the `authorized_keys` entry — the driver
adds nothing to it.

### Building for another architecture

```yaml
platforms:
  - name: ubuntu-24.04
    driver:
      docker_platform: linux/arm64
```

This requires emulation — install QEMU binfmt handlers (`docker run --privileged
--rm tonistiigi/binfmt --install all`) or use a Buildx builder that can reach a
native node.

### Using a remote daemon over TLS

```yaml
driver:
  name: docker
  socket: tcp://docker.example.com:2376
  tls: true
  tls_verify: true
  tls_cacert: ~/.docker/ca.pem
  tls_cert: ~/.docker/cert.pem
  tls_key: ~/.docker/key.pem

transport:
  name: docker
  socket: tcp://docker.example.com:2376
  tls: true
  tls_verify: true
  tls_cacert: ~/.docker/ca.pem
  tls_cert: ~/.docker/cert.pem
  tls_key: ~/.docker/key.pem
```

`build_context` defaults to `false` against a remote daemon, since sending the
whole working directory over the network is slow. Set it to `true` if your
Dockerfile uses `ADD` or `COPY`.

### Windows containers

```yaml
driver:
  name: docker

transport:
  name: docker
  socket: tcp://localhost:2375

platforms:
  - name: windows-2022
    driver:
      image: mcr.microsoft.com/windows/servercore:ltsc2022
      platform: windows
      isolation: hyperv
```

Windows containers have no WinRM service, so `transport: docker` is required
rather than optional. If you use the InSpec verifier on Windows, the named-pipe
socket will not work — the daemon must listen on TCP. Add `hosts` to
`C:\ProgramData\docker\config\daemon.json`:

```json
{
  "hosts": ["tcp://0.0.0.0:2375"]
}
```

### Building behind a proxy

```yaml
driver:
  name: docker
  http_proxy: http://proxy.example.com:8080
  https_proxy: http://proxy.example.com:8080
  no_proxy: localhost,127.0.0.1,.internal.example.com
```

### Linking containers together

Give the container a stable name, then link to it from another suite:

```yaml
suites:
  - name: database
    driver:
      instance_name: db

  - name: web
    driver:
      links:
        - db:db
```

### Running Test Kitchen inside a container

When Test Kitchen itself runs in a container, forwarded host ports are not
reachable. Connect over the Docker network instead:

```yaml
driver:
  name: docker
  use_internal_docker_network: true
```

### Passing flags the driver has no option for

`build_options` and `run_options` are escape hatches, accepting either a raw
string or a map that is expanded into flags:

```yaml
driver:
  build_options:
    rm: false
    build-arg: VERSION=1.2.3
  run_options: --ip=1.2.3.4
```

## Using with Chef

This driver is not tied to Cinc. It builds images and runs containers; it does
not install either distribution — that is the provisioner's job. If you use
[Chef Workstation][chef_workstation] rather than
[Cinc Workstation][cinc_workstation], use `chef_infra` and `inspec`:

```yaml
provisioner:
  name: chef_infra

verifier:
  name: inspec
```

No driver configuration changes are needed.

## Troubleshooting

**The container exits immediately.** `run_command` must stay in the
foreground. A command that forks and returns leaves the container with nothing
running, and Docker stops it.

**`Unknown platform '<name>'`.** The `platform` value is not one the driver can
bootstrap. Set it to a supported family, or supply your own
[`dockerfile`](#using-a-custom-dockerfile).

**`ADD` or `COPY` cannot find a file.** Set `build_context: true`. It defaults
to `false` against a remote daemon.

**Permission denied talking to the daemon.** Either add your user to the
`docker` group, or set `use_sudo: true` under **both** `driver:` and
`transport:` -- the transport runs its own `docker exec` and `docker cp`.

**Anything else.** Run with `-l debug`:

```sh
kitchen converge default-ubuntu-2404 -l debug
```

The debug log contains the generated Dockerfile and the exact `docker build`
and `docker run` command lines, which is usually enough to see what went wrong.

## Contributing

Bug reports and pull requests are welcome on [GitHub][repo]; please report
issues on [GitHub Issues][issues].

See [CONTRIBUTING.md](CONTRIBUTING.md) for development setup, how to run the
unit and integration tests, and the release process.

## License

Copyright 2013-2016, [Sean Porter](https://github.com/portertech)
Copyright 2015-2016, [Noah Kantrowitz](https://github.com/coderanger)

Licensed under the Apache License, Version 2.0. You may obtain a copy of the
License at <https://www.apache.org/licenses/LICENSE-2.0>. See
[LICENSE](LICENSE) for the full text.

[issues]:              https://github.com/test-kitchen/kitchen-docker/issues
[repo]:                https://github.com/test-kitchen/kitchen-docker
[dokken]:              https://github.com/test-kitchen/kitchen-dokken
[docker_installation]: https://docs.docker.com/engine/install/
[test_kitchen_docs]:   https://kitchen.ci/docs/getting-started/introduction/
[cinc_workstation]:    https://cinc.sh/start/workstation/
[chef_workstation]:    https://www.chef.io/downloads/tools/workstation
