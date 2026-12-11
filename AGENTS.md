# AGENTS.md

## Workflow

1. Keep changes small, focused, and easy to review.
2. Update docs when behavior or workflow changes.
3. Do not rewrite shared history unless asked.
4. Validate locally when practical.
5. When adding shell flags or arg parsing, test empty-argument cases.

## Git

### Commit ownership

1. Repo owner creates and GPG-signs commits.
2. Do not run `git commit` unless explicitly asked.
3. If asked for commit message, base it on staged changes.
4. If staged and unstaged differ, say message is staged-only.

### Commit messages

1. Headline format: `<type>(<scope>): <Headline>`.
2. Capitalize headline.
3. Keep headline at 68 chars max.
4. Keep all commit message lines at 72 chars max.
5. Use bullet-list body, start items with `*`.
6. Each bullet must be full sentence explaining what changed and why.
7. Use imperative style.

### Attribution

Every AI-assisted commit needs:

```text
Assisted-by: AGENT_NAME:MODEL_VERSION
```

- `AGENT_NAME`: AI tool or framework
- `MODEL_VERSION`: exact model identifier

Example:

```text
Assisted-by: Copilot:claude-sonnet-4.6
```

## Style

1. Keep code and config lines at 80 chars max.
2. Keep shell scripts Bash 3.2+ unless file explicitly needs newer.

## Docker and Compose

1. Pin key runtime and tool versions.
2. Minimize packages. Run non-root unless root is required.
3. Keep config portable. Avoid user-specific absolute host paths.
4. Never hardcode secrets.
5. Interactive shells: no auto-restart.
6. Handle Linux and macOS Docker socket GID differences.
7. Capsule resolves UID/GID via `id -u` / `id -g`.
   `CAPSULE_UID` / `CAPSULE_GID` override. Fallback: `1000:100`.
   The Capsule user never gets UID 0 or primary GID 0: a detected 0
   uses the fallback, and an explicit 0 or non-decimal value is refused.
8. `docker/entrypoint.sh` adjusts UID/GID, Docker socket group,
   and home ownership, then drops privileges.
9. Keep baseline image tools: `rg`, `fd`, `jq`, `shellcheck`,
   `gh`, `tree`.
10. When Dockerfile tool packages change, update README docs and tests.

## Structure

- `Dockerfile`: Debian-based image with dev tools, `mise`,
  Docker CLI/Compose, `podman`, Claude/Codex CLIs, Python, `ruff`, and
  `ty`; wraps Codex for unrestricted use. `CAPSULE_WITH_DOCKERD=1` adds a
  real Docker Engine.
- `compose.yml`: Local privileged `cli` service; mounts workspace, Docker
  socket, and home volume; permits nested Podman tests.
- `compose.github-token.yml`: Optional build and runtime GitHub token secret;
  the CLI includes this override only when `GITHUB_API_TOKEN` is nonempty.
- `Makefile`: Help, lint/check, and test entry points.
- `.github/workflows/ci.yml`: CI for lint, all suites on the host and inside
  Docker- and podman-backed Capsules, a tokenless Compose image build, and
  the fast suite under macOS Bash 3.2 with Apple container host checks.
- `bin/capsule`: User-facing command dispatcher. Omitting a subcommand keeps
  the legacy run behavior.
- `capsule.sh`: Backward-compatible wrapper for `bin/capsule`.
- `lib/capsule/common.sh`: Shared run, build, list, backend, and host-path
  logic.
- `lib/capsule/podman.sh`: Shared rootless UID/GID capacity checks for the
  launcher, doctor, E2E tests, and CI, and the session bus probe the
  launcher and doctor share.
- `lib/capsule/apple.sh`: Shared Apple container host checks (macOS, Apple
  silicon, running service) for the launcher, list, doctor, and E2E tests.
- `lib/capsule/dns.sh`: DNS servers the apple and podman backends pass to
  Capsules and builds (`CAPSULE_DNS`, else the Mac's resolvers on macOS).
- `lib/capsule/profile.sh`: Strict profile parser, generated image build, and
  backend-neutral runtime-option mapping.
- `libexec/capsule/`: Implementations of the `run`, `build`, `list`, `doctor`,
  and `completion` subcommands.
- `profiles/`: Ready-to-use backend-neutral Capsule profiles.
- `docker/entrypoint.sh`: Root entrypoint; syncs UID/GID, Docker socket
  group, nested Podman ID ranges, and home ownership, then execs as `user`.
  Under podman the container already starts as `user`, so it only refreshes
  credentials. Under Apple container the VM starts as root, so the root path
  applies and also seeds an empty home volume from `/etc/skel` once.
- `docker/capsule-docker.sh`: The Capsule's `docker` router and the
  `capsule-docker` engine switch; starts the podman API socket or a
  rootless `dockerd` on first use, and fails at once in a Capsule without an
  engine (`CAPSULE_INNER_ENGINE=none`, the apple backend).
- `docker/remap-storage.c`: Native storage ownership migration; preserves
  set-ID modes and file capabilities, including namespace-root UID remapping.
- `docker/containers.conf`, `docker/registries.conf`,
  `docker/storage.conf`: Configuration for the Capsule's inner engine,
  including the per-workspace storage path.
- `docker/setup-docker.sh`: Installs Docker APT repo, CLI, Compose,
  buildx, and the Engine when `CAPSULE_WITH_DOCKERD=1`.
- `docker/mise.sh`: Activates `mise` and Bash completions for
  interactive shells.
- `docker/compose-nvidia.yml`: Compose override that reserves all NVIDIA
  GPUs; added when a profile sets `gpu = "all"`.
- `tests/check_all.sh`: Repo-wide lint/check script.
- `tests/suite_fast.sh`: Fast Bash contract tests.
- `tests/suite_e2e.sh`: Docker- and podman-backed end-to-end tests;
  the podman case skips where the host cannot run rootless, and the Apple
  container case runs only on a Mac with `CAPSULE_E2E_APPLE=1`.
- `tests/test_all.sh`: Runs fast then e2e suites.
- `tests/lib/harness.sh`: Shared pass/fail/skip reporting, assertions, and
  summary for the suites and `check_all.sh`.
- `tests/fixtures/`: Example project, custom-Compose Capsule, test profile,
  and storage-capability probe used by the suites.
