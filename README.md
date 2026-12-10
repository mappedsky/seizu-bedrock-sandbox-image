# seizu-bedrock-sandbox-image

A container image that runs [Seizu](https://github.com/mappedsky/seizu)'s chat
sandbox on [Amazon Bedrock AgentCore Runtime](https://docs.aws.amazon.com/bedrock-agentcore/latest/devguide/agents-tools-runtime.html).

Seizu's `bedrock` sandbox provider (`SANDBOX_PROVIDER=bedrock`) runs each
conversation's sandbox as one AgentCore Runtime session, and talks to the image
inside it over the **`seizu-sandbox/1`** protocol: one JSON operation per
`POST /invocations` request — run Python, run a shell command, read, write and
list files — plus the optional `exec` capability: commands that outlive the
request starting them, read back incrementally, each with an environment of its
own. This repository is one implementation of that protocol. The
protocol itself is defined in the Seizu repository
(`docs/root/dev/sandbox-image-protocol.md`); `conformance/` holds the copy of its
schema and checker this image is tested against.

## What is in the image

| | |
|---|---|
| Platforms | `linux/arm64` (what AgentCore Runtime runs) and `linux/amd64` (for running it locally) |
| Base | `python:3.15-slim-trixie`, pinned by digest |
| Python libraries | `pandas`, `numpy`, `scipy`, `matplotlib` (Agg backend), `requests`, `pyyaml`, `openpyxl`, `tabulate`, and their dependencies — wheels only, installed from `uv.lock` with their hashes checked |
| System packages | None beyond the base image |
| User | `1000:1000`, non-root |
| `$HOME` | `/home/user`, a symlink to the workspace mount `/mnt/workspace`, so everything Seizu writes there persists between turns |
| Server | `sandbox/server.py`, standard library only, on port 8080 |
| Capabilities | `exec` (`exec_start`, `exec_read`, `exec_kill`) |

Python runs in one persistent interpreter per session, as in a notebook:
variables survive between calls within a turn, a trailing expression's `repr()`
is returned, and top-level `await` works. Output written by subprocesses and C
extensions is captured along with `print`. When a session is stopped at the end
of a turn, its files persist and its interpreter does not.

## The agent image

Seizu's CVE remediation runs a coding agent (Claude Code, Codex or opencode) in a
sandbox of its own, on a second AgentCore runtime with internet access and no
workspace storage. That sandbox needs tools the chat sandbox does not, and its
user cannot install them, so they come in a second image built from the same
`Dockerfile`: the `agent` target, published as
`ghcr.io/mappedsky/seizu-bedrock-sandbox-image-agent`. It is the chat image
with these added:

| Tool | Version | Pinned by |
|---|---|---|
| `git` | 2.47.3 | Exact version, from the Debian archive as of `DEBIAN_SNAPSHOT` (`snapshot.debian.org`) |
| `gh` | 2.105.0 | Release tarball, SHA-256 |
| Node.js and `npm` | 26.13.1 (LTS) | Release tarball, SHA-256 |
| `uv` | 0.13.8 | Image digest, as in the chat image |
| `claude` (Claude Code) | 2.1.330 | `agent/package-lock.json` integrity hashes |
| `codex` (Codex CLI) | 0.172.0 | `agent/package-lock.json` integrity hashes |
| `opencode` | 1.19.6 | `agent/package-lock.json` integrity hashes |

The CLIs are root-owned and their self-updates are off
(`DISABLE_AUTOUPDATER`, `OPENCODE_DISABLE_AUTOUPDATE`; Codex, installed from
npm, does not update itself), so a session runs the versions the image was
built with. Seizu's install step finds `gh` and the CLI already present and
installs nothing, so `REMEDIATION_GH_VERSION` does not apply. The image is
several times the chat image's size, almost all of it the CLIs' native
binaries.

A repository whose tests need another toolchain (Go, a JDK, a different
Python) needs it in the image too: build your own image `FROM` this one,
pinned the same way, and run `scripts/check-image.sh` against it.

## Using it with Seizu

AgentCore Runtime pulls images from Amazon ECR, so copy the `linux/arm64` image
into a repository in your account, and point Seizu at it **by digest**:

```bash
VERSION=0.1.0
ECR=123456789012.dkr.ecr.us-east-1.amazonaws.com/seizu-sandbox

aws ecr get-login-password | crane auth login --username AWS --password-stdin "${ECR%%/*}"
crane copy --platform linux/arm64 \
  "ghcr.io/mappedsky/seizu-bedrock-sandbox-image:${VERSION}" "${ECR}:${VERSION}"
crane digest "${ECR}:${VERSION}"
```

```
SANDBOX_PROVIDER=bedrock
SANDBOX_BEDROCK_IMAGE=123456789012.dkr.ecr.us-east-1.amazonaws.com/seizu-sandbox@sha256:...
```

The agent image is copied the same way, from
`ghcr.io/mappedsky/seizu-bedrock-sandbox-image-agent`, into its own repository:

```
SANDBOX_AGENT_SANDBOX_PROVIDER=bedrock
SANDBOX_AGENT_BEDROCK_IMAGE=123456789012.dkr.ecr.us-east-1.amazonaws.com/seizu-sandbox-agent@sha256:...
```

The rest of the setup — execution role, network, storage mode, IAM — is in
Seizu's sandbox installation docs (and, for the agent, its CVE remediation
docs). Two things from there matter when choosing
an image:

- **With `session` storage, changing the image erases every conversation's
  files**, because changing it updates the runtime. Upgrade deliberately, or use
  `s3` storage.
- **Code in the sandbox can read the runtime execution role's credentials.**
  The image holds no credentials of its own; keep the role to what the runtime
  needs.

### Verifying an image

Each published image carries a signed build-provenance attestation, plus
BuildKit provenance and an SBOM:

```bash
gh attestation verify \
  oci://ghcr.io/mappedsky/seizu-bedrock-sandbox-image:0.1.0 \
  --repo mappedsky/seizu-bedrock-sandbox-image
```

### Tags

| Tag | Published from |
|---|---|
| `0.1.0`, `0.1`, `latest` | A `v0.1.0` release tag |
| `edge` | The latest commit on `main` |
| `sha-<commit>` | Every commit on `main`, and every release |

The agent image, `ghcr.io/mappedsky/seizu-bedrock-sandbox-image-agent`, takes
the same tags from the same commits.

## Configuration

The image needs no configuration. These environment variables exist for
operators who manage the runtime themselves, and for tests:

| Variable | Default | What it controls |
|---|---|---|
| `SEIZU_SANDBOX_STORAGE_SEMANTICS` | detected | `posix` or `object`: what `hello` reports. Detected from the filesystem under `/mnt/workspace` (an S3 mount is `object`) |
| `SEIZU_SANDBOX_MAX_OUTPUT_BYTES` | `1048576` | Output kept per stream (stdout, stderr) per call; the rest is counted and dropped |
| `SEIZU_SANDBOX_MAX_FILE_BYTES` | `67108864` | Largest file `read_file` returns |
| `SEIZU_SANDBOX_MAX_REQUEST_BYTES` | `100663296` | Largest request body accepted |
| `SEIZU_SANDBOX_PORT` | `8080` | Listening port. AgentCore Runtime requires 8080 |
| `SEIZU_SANDBOX_EXEC_DIR` | `/tmp/seizu-exec` | Where `exec` command output is kept until `exec_kill`. Outside the workspace, so it never persists |
| `SEIZU_SANDBOX_MAX_EXEC_OUTPUT_BYTES` | `268435456` | Output kept per `exec` command; the rest is counted, dropped, and noted at the end |
| `SEIZU_SANDBOX_MAX_EXEC_COMMANDS` | `64` | `exec` commands held at once; `exec_kill` releases one |

`SEIZU_SANDBOX_*` variables are removed from the environment sandboxed code
runs with.

## Security model

- **One session, one microVM.** AgentCore Runtime gives every session its own
  VM, so the sandboxed code and the server share a user without sharing
  anything with another conversation. Sandboxed code can stop its own server;
  that ends only its own session.
- **The server cannot be changed from inside the sandbox.** It runs as
  `python3 -I` from root-owned files, so a module, `.pth` file or `PYTHON*`
  variable the sandboxed code plants is not loaded by it.
- **Logs never carry data.** The server logs the operation, its outcome and its
  duration — never code, commands, file contents or output, since AgentCore
  sends container logs to CloudWatch. `scripts/check-image.sh` checks this
  against the built image.
- **An `exec` env reaches one command.** Seizu passes a credential (a GitHub
  token, say) to a single step through `exec_start`'s `env`. It is added to
  that process's environment only, never logged, never written to disk, and
  never echoed in an error; a later command, `run_bash` or `run_python` does not
  see it. Its validation errors name the variable, never the value.
- **Nothing secret or unique is generated at start-up.** AgentCore may restore
  one snapshot of a started container into every session, so the interpreter
  starts lazily on the first `run_python`.
- **Every input is pinned:** the base image and uv by digest, Python packages
  by hash, GitHub Actions and pre-commit hooks by commit. Dependencies resolve
  only to releases at least seven days old. The agent image adds release
  tarballs by SHA-256, the CLIs by the lockfile's integrity hashes, and git from
  a dated Debian snapshot at an exact version.
- **The agent image runs third-party code at build time.** `npm ci` runs the
  install scripts of Claude Code and opencode, which copy each package's native
  binary into place; they run in the build only, from the locked packages.
  Codex has none: its binary is a locked platform package.

Report vulnerabilities as described in [SECURITY.md](SECURITY.md).

## Development

Needs [uv](https://docs.astral.sh/uv/) and Docker.

```bash
make test     # unit tests, including the Seizu conformance checker against an in-process server
make lint     # pre-commit: ruff, mypy, shellcheck, actionlint, zizmor
make check    # build the image for this machine and check it (conformance, persistence, logs)
make check-agent  # the same for the agent image, plus its tools, run through exec
```

`make check` runs the image with a fresh Docker volume at `/mnt/workspace`, runs
`conformance/sandbox_image_conformance.py` against it, then replaces the
container with a new one on the same volume and checks the workspace came back
and the interpreter did not — what a stopped AgentCore session does.

**Updating the protocol.** When Seizu changes the protocol or its checker, copy
them in from that Seizu commit and make the image pass:

```bash
scripts/sync-conformance.sh <seizu commit SHA>
make test check
```

**Adding a library.** Add it to the `sandbox` group in `pyproject.toml`, run
`uv lock`, and add it to the import check in the `Dockerfile`.

**Updating the agent image's tools.** Use releases at least seven days old.

- *The CLIs:* change the versions in `agent/package.json`, then
  `cd agent && npm install --package-lock-only --ignore-scripts`.
- *Node.js or gh:* change the version in the URLs in the `Dockerfile`, and each
  architecture's `--checksum` to the value in the release's `SHASUMS256.txt`
  (Node.js) or `gh_<version>_checksums.txt` (gh).
- *git:* move `DEBIAN_SNAPSHOT` to a newer timestamp, and the exact versions to
  what that snapshot holds (`apt-cache policy git libatomic1` in a container
  using it).

Then `make check-agent`.

**Releasing.** Tag a commit on `main` as `v<major>.<minor>.<patch>`; the
`Publish` workflow builds and publishes it.

## License

Apache 2.0; see [LICENSE](LICENSE).
