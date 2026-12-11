#!/usr/bin/env bash
#------------------------------------------------------------------------------
# Capsule container engine router and switch.
#
# A Capsule on the podman backend carries its own container engine, private to
# the Capsule and to the workspace it was started for. Nothing runs until a
# container command is issued:
#
#   * `podman system service` on a Docker-compatible socket, the default. It
#     answers the Docker API, so `docker` and `docker compose` drive it, and
#     it starts no daemon of its own.
#   * A real rootless `dockerd`, started only when asked for. Projects that
#     need true Engine behaviour switch to it with `capsule-docker
#     use-dockerd`; the choice then sticks for the life of the Capsule.
#
# Invoked as `docker` this routes a command to the active engine. Invoked as
# `capsule-docker` it manages which engine that is. When the Capsule was
# started with --host-docker, the bound host socket wins over both.
#------------------------------------------------------------------------------

set -euo pipefail

readonly REAL_DOCKER="${CAPSULE_REAL_DOCKER:-/usr/bin/docker}"
readonly HOST_SOCKET="${CAPSULE_HOST_SOCKET:-/var/lib/capsule/docker.sock}"
readonly STATE_DIR="${CAPSULE_ENGINE_DIR:-/tmp/capsule-engine}"
readonly ENGINE_FILE="${STATE_DIR}/engine"
readonly PODMAN_SOCKET="${STATE_DIR}/podman.sock"
readonly PODMAN_LOG="${STATE_DIR}/podman.log"
readonly DOCKERD_SOCKET="${STATE_DIR}/dockerd.sock"
readonly DOCKERD_LOG="${STATE_DIR}/dockerd.log"
readonly DOCKERD_DATA_ROOT="${CAPSULE_INNER_DIR:-/var/lib/capsule/inner}/docker"
readonly ENGINE_LOCK="${STATE_DIR}/engine.lock"
readonly START_TIMEOUT=30
# Long enough to wait out another command's whole engine start.
readonly LOCK_TIMEOUT=$((START_TIMEOUT + 10))

# Print a message on stderr, where it cannot corrupt command output.
notice() {
  printf 'capsule: %s\n' "$*" >&2
}

# Print an error and exit.
die() {
  printf 'capsule: error: %s\n' "$*" >&2
  exit 1
}

# Create the per-Capsule state directory, private to this user.
ensure_state_dir() {
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR"
}

# Serialize engine starts and stops within this Capsule. Two first-use
# commands would otherwise each remove the socket and start an engine, and a
# dockerd whose socket the other removed stays unreachable yet keeps its data
# root. The kernel drops the lock when its holder dies, so none goes stale.
lock_engines() {
  ensure_state_dir
  exec 9>"$ENGINE_LOCK"
  flock -w "$LOCK_TIMEOUT" 9 ||
    die 'timed out waiting for another engine start in this Capsule'
}

# Release the lock before the router hands over to a long docker command.
unlock_engines() {
  exec 9>&-
}

# Print the engine this Capsule is currently using.
current_engine() {
  if [[ -r "$ENGINE_FILE" ]]; then
    cat "$ENGINE_FILE"
    return
  fi

  printf 'podman\n'
}

# Return success when a socket answers a Docker API ping. Existence alone
# proves nothing -- a stale bind mount or a leftover path would pass it --
# so the answer is what decides.
socket_responds() {
  local socket_path="$1"

  [[ -e "$socket_path" ]] || return 1
  DOCKER_CONTEXT='' DOCKER_HOST="unix://${socket_path}" "$REAL_DOCKER" version \
    >/dev/null 2>&1
}

# Wait for a socket to answer, or fail after START_TIMEOUT seconds.
wait_for_socket() {
  local socket_path="$1"
  local waited=0

  while [[ "$waited" -lt "$START_TIMEOUT" ]]; do
    if socket_responds "$socket_path"; then
      return 0
    fi
    sleep 1
    waited=$((waited + 1))
  done

  return 1
}

# Start the Podman API service unless it is already answering.
start_podman_service() {
  ensure_state_dir

  if socket_responds "$PODMAN_SOCKET"; then
    return
  fi
  lock_engines
  # Another command may have started it while this one waited.
  if socket_responds "$PODMAN_SOCKET"; then
    unlock_engines
    return
  fi

  notice 'starting podman API socket (first use)...'
  rm -f "$PODMAN_SOCKET"
  # The service outlives this command, so it must not inherit the lock.
  podman system service --time=0 "unix://${PODMAN_SOCKET}" \
    >"$PODMAN_LOG" 2>&1 9>&- &

  if ! wait_for_socket "$PODMAN_SOCKET"; then
    notice "podman API socket did not start; see ${PODMAN_LOG}"
    die 'no container engine available'
  fi
  unlock_engines
}

# Start the rootless Docker daemon unless it is already answering.
start_dockerd() {
  ensure_state_dir

  if socket_responds "$DOCKERD_SOCKET"; then
    return
  fi

  if ! command -v dockerd-rootless.sh >/dev/null 2>&1; then
    die 'this image has no dockerd; rebuild with CAPSULE_WITH_DOCKERD=1'
  fi
  lock_engines
  if socket_responds "$DOCKERD_SOCKET"; then
    unlock_engines
    return
  fi

  notice 'starting docker daemon (first use)...'
  rm -f "$DOCKERD_SOCKET"
  XDG_RUNTIME_DIR="$STATE_DIR" \
    dockerd-rootless.sh --host="unix://${DOCKERD_SOCKET}" \
    --data-root="$DOCKERD_DATA_ROOT" \
    --exec-root="${STATE_DIR}/docker-exec" --pidfile="${STATE_DIR}/docker.pid" \
    >"$DOCKERD_LOG" 2>&1 9>&- &

  if ! wait_for_socket "$DOCKERD_SOCKET"; then
    notice "docker daemon did not start; see ${DOCKERD_LOG}"
    die 'dockerd unavailable'
  fi
  unlock_engines
}

# Resolve routing without starting an engine unless explicitly requested.
# Output is scope, engine, endpoint, separated by tabs. Configuration flags
# are forwarded to the real client's context queries. Like Docker, a
# nonempty DOCKER_HOST wins over DOCKER_CONTEXT.
resolve_endpoint() {
  local start="$1"
  local engine=""
  local context="${DOCKER_CONTEXT:-}"
  local endpoint="${DOCKER_HOST:-}"
  shift

  if [[ -z "$endpoint" ]]; then
    if [[ -z "$context" ]]; then
      context="$("$REAL_DOCKER" "$@" context show)"
    fi
    if [[ -n "${DOCKER_CONTEXT:-}" || "$context" != "default" ]]; then
      endpoint="$("$REAL_DOCKER" "$@" context inspect \
        --format '{{(index .Endpoints "docker").Host}}' "$context")"
      [[ -n "$endpoint" ]] || die 'cannot resolve Docker context endpoint'
    fi
  fi

  case "$endpoint" in
    "unix://${PODMAN_SOCKET}") engine=podman ;;
    "unix://${DOCKERD_SOCKET}") engine=dockerd ;;
    ''|"unix://${HOST_SOCKET}") ;;
    *) printf 'external\texternal\t%s\n' "$endpoint"; return ;;
  esac

  if [[ -z "$engine" ]] && socket_responds "$HOST_SOCKET"; then
    printf 'host\tdocker\tunix://%s\n' "$HOST_SOCKET"
    return
  fi

  if [[ -z "$engine" ]]; then
    if [[ "${CAPSULE_INNER_ENGINE:-}" == none && ! -e "$HOST_SOCKET" ]]; then
      [[ "$start" -eq 0 ]] || require_inner_engine
      printf 'none\tnone\t-\n'
      return
    fi
    case "${CAPSULE_REQUIRE_HOST_DOCKER:-0}" in
      1|true|yes|on)
        if [[ "$start" -eq 1 ]]; then
          die "requested host Docker socket is unavailable: $HOST_SOCKET"
        fi
        printf 'host\tdocker\tunix://%s\n' "$HOST_SOCKET"
        return
        ;;
    esac
    if [[ "${CAPSULE_INNER_ENGINE:-}" == "none" ]]; then
      [[ "$start" -eq 0 ]] || require_inner_engine
      printf 'none\tnone\t-\n'
      return
    fi
    engine="$(current_engine)"
  fi

  case "$engine" in
    dockerd)
      [[ "$start" -eq 0 ]] || start_dockerd
      endpoint="unix://${DOCKERD_SOCKET}"
      ;;
    *)
      engine=podman
      [[ "$start" -eq 0 ]] || start_podman_service
      endpoint="unix://${PODMAN_SOCKET}"
      ;;
  esac
  printf 'local\t%s\t%s\n' "$engine" "$endpoint"
}

# Expose the same routing decision to Capsule's launcher.
cmd_endpoint() {
  local start=0

  if [[ "$#" -eq 1 && "$1" == "--start" ]]; then
    start=1
  elif [[ "$#" -ne 0 ]]; then
    die 'usage: capsule-docker endpoint [--start]'
  fi
  resolve_endpoint "$start"
}

# Stop when this Capsule has no engine of its own: an Apple container VM
# cannot run podman or dockerd, which would otherwise fail only later, at the
# first container they try to start.
require_inner_engine() {
  if [[ "${CAPSULE_INNER_ENGINE:-}" == "none" ]]; then
    die 'this Capsule has no container engine (apple runtime);' \
      'use --runtime podman or docker to run containers'
  fi
}

# Route a docker command to the active engine.
run_docker() {
  local resolved=""
  local argument=""
  local skip_value=0
  local config_value=0
  local config_args=()
  local compose=0

  if [[ -n "${DOCKER_CONTEXT:-}" ]] ||
    [[ -n "${DOCKER_HOST:-}" &&
       "$DOCKER_HOST" != "unix://${HOST_SOCKET}" ]]; then
    exec "$REAL_DOCKER" "$@"
  fi

  for argument in "$@"; do
    if [[ "$skip_value" -eq 1 ]]; then
      if [[ "$config_value" -eq 1 ]]; then
        config_args=(--config "$argument")
        config_value=0
      fi
      skip_value=0
      continue
    fi
    if [[ "$compose" -eq 1 ]]; then
      case "$argument" in
        config|version|help|--help|-h|--version)
          exec "$REAL_DOCKER" "$@"
          ;;
        -f|--file|-p|--project-name|--env-file|--profile|--project-directory|\
        --ansi|--parallel|--progress)
          skip_value=1
          ;;
        -*) ;;
        *) compose=0; break ;;
      esac
      continue
    fi
    case "$argument" in
      -H|--host|-H?*|--host=*|-c|--context|-c?*|--context=*)
        exec "$REAL_DOCKER" "$@"
        ;;
      --config)
        config_value=1
        skip_value=1
        ;;
      --config=*)
        config_args=("$argument")
        ;;
      -l|--log-level|--tlscacert|--tlscert|--tlskey)
        skip_value=1
        ;;
      compose)
        compose=1
        ;;
      context|help|--help|-h|--version|-v)
        exec "$REAL_DOCKER" "$@"
        ;;
      --) break ;;
      -*) ;;
      *) break ;;
    esac
  done

  if [[ "$skip_value" -eq 1 || "$compose" -eq 1 || "$#" -eq 0 ]]; then
    exec "$REAL_DOCKER" "$@"
  fi

  resolved="$(resolve_endpoint 1 \
    ${config_args[@]+"${config_args[@]}"})" || return
  if [[ "$resolved" == external$'\t'* ]]; then
    exec "$REAL_DOCKER" "$@"
  fi
  export DOCKER_HOST="${resolved##*$'\t'}"
  exec "$REAL_DOCKER" "$@"
}

# Switch this Capsule to the real Docker daemon and start it.
cmd_use_dockerd() {
  require_inner_engine
  ensure_state_dir
  start_dockerd
  printf 'dockerd\n' >"$ENGINE_FILE"
  notice 'engine: dockerd'
}

# Switch this Capsule back to the Podman API socket.
cmd_use_podman() {
  ensure_state_dir
  printf 'podman\n' >"$ENGINE_FILE"
  notice 'engine: podman'
}

# Report which engine is selected and what is actually running.
cmd_status() {
  local engine=""
  local podman_state="stopped"
  local dockerd_state="stopped"

  engine="$(current_engine)"
  socket_responds "$PODMAN_SOCKET" && podman_state="running"
  socket_responds "$DOCKERD_SOCKET" && dockerd_state="running"

  if socket_responds "$HOST_SOCKET"; then
    printf 'engine: host docker socket (--host-docker)\n'
  elif [[ "${CAPSULE_INNER_ENGINE:-}" == "none" ]]; then
    printf 'engine: none (apple runtime)\n'
  else
    printf 'engine: %s\n' "$engine"
  fi

  printf 'podman api socket: %s\n' "$podman_state"
  printf 'dockerd: %s\n' "$dockerd_state"
}

# Stop whatever this Capsule started, leaving the choice in place.
cmd_stop() {
  # Wait for a start in progress rather than remove the socket under it.
  lock_engines
  if socket_responds "$DOCKERD_SOCKET"; then
    pkill -f 'dockerd-rootless' 2>/dev/null || true
  fi

  if socket_responds "$PODMAN_SOCKET"; then
    pkill -f 'podman system service' 2>/dev/null || true
  fi

  rm -f "$PODMAN_SOCKET" "$DOCKERD_SOCKET"
  unlock_engines
  notice 'engines stopped'
}

usage() {
  cat <<'EOF'
Usage: capsule-docker <command>

Commands:
  use-dockerd  Start the real rootless Docker daemon and route to it.
  use-podman   Route to the Podman API socket (the default).
  status       Show the selected engine and what is running.
  endpoint [--start]  Print scope, engine and endpoint as tab-separated fields.
  stop         Stop the engines this Capsule started.
EOF
}

main() {
  case "$(basename -- "$0")" in
    docker|docker-compose)
      run_docker "$@"
      ;;
  esac

  case "${1:-}" in
    use-dockerd) cmd_use_dockerd ;;
    use-podman) cmd_use_podman ;;
    status) cmd_status ;;
    endpoint) shift; cmd_endpoint "$@" ;;
    stop) cmd_stop ;;
    -h|--help|"") usage ;;
    *) die "unknown command: $1" ;;
  esac
}

main "$@"
