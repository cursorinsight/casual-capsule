#!/usr/bin/env bash
if [[ "${CAPSULE_DEBUG:-}" == "1" ]]; then
  set -x
fi

set -euo pipefail

if [[ -z "${CAPSULE_ROOT:-}" ]]; then
  CAPSULE_ROOT="$(
    CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P
  )"
  export CAPSULE_ROOT
fi
# shellcheck disable=SC1091
source "$CAPSULE_ROOT/lib/capsule/podman.sh"
# shellcheck disable=SC1091
source "$CAPSULE_ROOT/lib/capsule/apple.sh"
# shellcheck disable=SC1091
source "$CAPSULE_ROOT/lib/capsule/dns.sh"
SCRIPT_DIR="$CAPSULE_ROOT"
readonly SCRIPT_DIR
readonly CAPSULE_CONTAINER_WORKDIR="/home/workspace"
readonly DEFAULT_CAPSULE_UID="1000"
readonly DEFAULT_CAPSULE_GID="100"
readonly DEFAULT_DOCKER_GID="999"
readonly DEFAULT_DARWIN_DOCKER_GID="991"
readonly DEFAULT_PODMAN_IMAGE="casual-capsule:local"
readonly DEFAULT_PODMAN_HOME_VOLUME="casual-capsule-home"
readonly DEFAULT_APPLE_MEMORY="8g"
readonly CAPSULE_INNER_DIR="${CAPSULE_INNER_DIR:-/var/lib/capsule/inner}"
CAPSULE_HOST_SOCKET="${CAPSULE_HOST_SOCKET:-/var/lib/capsule/docker.sock}"
readonly CAPSULE_HOST_SOCKET
readonly CAPSULE_SECRET_PATH="/run/secrets/github_api_token"

# shellcheck source=lib/capsule/profile.sh
# shellcheck disable=SC1091
source "$CAPSULE_ROOT/lib/capsule/profile.sh"

# Mutable runtime state. main() initializes these before use.
BUILD_MODE=""
BUILD_MODE_FLAG=""
BUILD_ONLY=0
NO_CACHE=0
NO_DOCKER_HOST_WARNING=0
PRIVATE_HOME=0
RUNTIME_ARGS=()
RUNTIME_OPTS=()
CAPSULE_CUSTOM_COMPOSE="${CAPSULE_CUSTOM_COMPOSE:-}"
CAPSULE_CUSTOM_DIR=""
REMOTE_HOST=""
REMOTE_SSH_DEST=""
REMOTE_SSH_PORT=""
REMOTE_WORKDIR=""
LOCAL_APPROVAL_PATH=""
IN_NESTED_CAPSULE=0
OUTER_CAPSULE_WORKDIR=""
DOCKER_TARGET_SCOPE=""
DOCKER_TARGET_ENGINE=""
DOCKER_TARGET_ENDPOINT=""
BASE_IMAGE_CONTEXT=""
BASE_IMAGE_OVERRIDE=""
RUNTIME_SELECTION=""
RUNTIME_BACKEND=""
HOST_DOCKER=0
INNER_WORKSPACE=""
PODMAN_RUN_ARGS=()
PODMAN_CONTAINER_NAME=""
PODMAN_SECRET_FILE=""
PODMAN_INFO_OUTPUT=""
APPLE_RUN_ARGS=()
DNS_ARGS=()
BASE_COMPOSE_CMD=()
COMPOSE_CMD=()
CAPSULE_PROFILE_HOME=""

# Print a Capsule error and exit.
die() {
  printf 'capsule: error: %s\n' "$*" >&2
  exit 1
}

# Print a Capsule warning.
warn() {
  printf 'capsule: warning: %s\n' "$*" >&2
}

# Reject invalid XDG base directories before using them for trusted state.
validate_xdg_path() {
  local name="$1"
  local value="${!name:-}"

  if [[ -n "$value" && "$value" != /* ]]; then
    die "$name must be an absolute path: $value"
  fi
}

# Return success when a boolean environment option is enabled.
env_flag_enabled() {
  local name="$1"
  local value="${!name:-}"

  case "$value" in
    1|true|yes|on) return 0 ;;
    ''|0|false|no|off) return 1 ;;
    *) die "$name must be one of: 1, 0, true, false, yes, no, on, off" ;;
  esac
}

# Remove a trailing slash while preserving "/".
trim_trailing_slash() {
  local path="$1"

  if [[ "$path" != "/" ]]; then
    path="${path%/}"
  fi

  printf '%s\n' "$path"
}

# Join an absolute base path and suffix without mangling root.
join_host_path() {
  local base="$1"
  local suffix="$2"

  if [[ "$base" == "/" ]]; then
    printf '%s\n' "$suffix"
    return
  fi

  printf '%s%s\n' "$base" "$suffix"
}

# Resolve a container path through CAPSULE_HOST_PATH_MAP.
resolve_host_path_map() {
  local path="$1"
  local map_entries=()
  local entry=""
  local container_prefix=""
  local host_prefix=""
  local suffix=""

  if [[ -z "${CAPSULE_HOST_PATH_MAP:-}" ]]; then
    return 1
  fi

  IFS=: read -r -a map_entries <<<"${CAPSULE_HOST_PATH_MAP}"
  for entry in "${map_entries[@]}"; do
    if [[ "$entry" != *=* ]]; then
      die "invalid CAPSULE_HOST_PATH_MAP entry: $entry"
    fi

    container_prefix="$(trim_trailing_slash "${entry%%=*}")"
    host_prefix="$(trim_trailing_slash "${entry#*=}")"
    if [[ -z "$container_prefix" || -z "$host_prefix" ]]; then
      die "invalid CAPSULE_HOST_PATH_MAP entry: $entry"
    fi

    if [[ "$container_prefix" != /* || "$host_prefix" != /* ]]; then
      die "CAPSULE_HOST_PATH_MAP paths must be absolute: $entry"
    fi

    if [[ "$path" == "$container_prefix" ]]; then
      printf '%s\n' "$host_prefix"
      return 0
    fi

    if [[ "$container_prefix" == "/" ]]; then
      printf '%s\n' "$(join_host_path "$host_prefix" "$path")"
      return 0
    fi

    if [[ "$path" == "$container_prefix"/* ]]; then
      suffix="${path#"$container_prefix"}"
      printf '%s\n' "$(join_host_path "$host_prefix" "$suffix")"
      return 0
    fi
  done

  return 1
}

# Return success when CAPSULE_WORKDIR points inside a Capsule workspace.
workdir_is_capsule_path() {
  [[ "$CAPSULE_WORKDIR" == "$CAPSULE_CONTAINER_WORKDIR" ]] || \
    [[ "$CAPSULE_WORKDIR" == "$CAPSULE_CONTAINER_WORKDIR"/* ]]
}

# Initialize workdir state for host, nested-Capsule, and mapped-container runs.
initialize_workdir_state() {
  local mapped_workdir=""
  local original_host_workdir="${CAPSULE_HOST_WORKDIR:-}"

  # Consumed by profile_daemon_source in the sourced profile module.
  # shellcheck disable=SC2034
  OUTER_CAPSULE_WORKDIR="$original_host_workdir"
  export CAPSULE_WORKDIR="${CAPSULE_WORKDIR:-$(pwd -P)}"
  # Compose resolves a relative bind source from its own file, not the cwd.
  if [[ "$CAPSULE_WORKDIR" != /* ]]; then
    die "CAPSULE_WORKDIR must be an absolute path: $CAPSULE_WORKDIR"
  fi
  LOCAL_APPROVAL_PATH="$CAPSULE_WORKDIR"
  IN_NESTED_CAPSULE=0

  if [[ -n "$original_host_workdir" ]] && workdir_is_capsule_path; then
    IN_NESTED_CAPSULE=1
  fi

  if [[ -z "$original_host_workdir" ]]; then
    if mapped_workdir="$(resolve_host_path_map "$CAPSULE_WORKDIR")"; then
      export CAPSULE_HOST_WORKDIR="$mapped_workdir"
      LOCAL_APPROVAL_PATH="$mapped_workdir"
    else
      export CAPSULE_HOST_WORKDIR="$CAPSULE_WORKDIR"
    fi
    return
  fi

  if [[ "$CAPSULE_WORKDIR" == "$CAPSULE_CONTAINER_WORKDIR" ]]; then
    export CAPSULE_HOST_WORKDIR="$original_host_workdir"
    return
  fi

  if [[ "$CAPSULE_WORKDIR" == "$CAPSULE_CONTAINER_WORKDIR"/* ]]; then
    CAPSULE_HOST_WORKDIR="$(
      printf '%s%s' \
        "$original_host_workdir" \
        "${CAPSULE_WORKDIR#"$CAPSULE_CONTAINER_WORKDIR"}"
    )"
    export CAPSULE_HOST_WORKDIR
    return
  fi

  # A non-Capsule path inside a container needs CAPSULE_HOST_PATH_MAP to
  # resolve back to a daemon-host path. Without that, fall back to the local
  # path and let Docker surface any mount error.
  export CAPSULE_HOST_WORKDIR="$CAPSULE_WORKDIR"
}

# Ask the in-Capsule router where the selected daemon sees bind sources.
# Plain host Docker installations do not need the router or Podman.
configure_docker_target() {
  local resolved=""
  local status=""

  [[ -z "$REMOTE_HOST" ]] || return 0
  command -v capsule-docker >/dev/null 2>&1 || return 0
  if ! resolved="$(capsule-docker endpoint 2>/dev/null)"; then
    # Older Docker-backed images already have the correct host mapping.
    status="$(capsule-docker status 2>/dev/null || true)"
    if [[ "$status" == 'engine: host docker socket '* || \
          "$status" == 'engine: none '* ]]; then
      return 0
    fi
    die 'rebuild the outer Capsule image to resolve its inner engine endpoint'
  fi
  IFS=$'\t' read -r DOCKER_TARGET_SCOPE DOCKER_TARGET_ENGINE \
    DOCKER_TARGET_ENDPOINT <<<"$resolved"
  case "$DOCKER_TARGET_SCOPE" in
    host|external|none) return 0 ;;
    local)
      case "$DOCKER_TARGET_ENGINE:$DOCKER_TARGET_ENDPOINT" in
        podman:unix:///*|dockerd:unix:///*) ;;
        *) die 'invalid local engine endpoint from capsule-docker' ;;
      esac
      export CAPSULE_HOST_WORKDIR="$CAPSULE_WORKDIR"
      LOCAL_APPROVAL_PATH="$CAPSULE_WORKDIR"
      export CAPSULE_DOCKER_SOCKET_SOURCE="${DOCKER_TARGET_ENDPOINT#unix://}"
      ;;
    *) die 'invalid engine scope from capsule-docker' ;;
  esac
}

# Start and pin a private target only after workspace approval.
start_docker_target() {
  local resolved=""
  local expected=""

  [[ "$DOCKER_TARGET_SCOPE" == "local" ]] || return 0
  resolved="$(capsule-docker endpoint --start)"
  expected="$(printf 'local\t%s\t%s' \
    "$DOCKER_TARGET_ENGINE" "$DOCKER_TARGET_ENDPOINT")"
  [[ "$resolved" == "$expected" ]] || \
    die 'engine selection changed during launch; retry the command'
  unset DOCKER_CONTEXT
  export DOCKER_HOST="$DOCKER_TARGET_ENDPOINT"
}

# Resolve "id -u" or "id -g", with a default fallback.
detect_host_id() {
  local default_value="$1"
  local id_flag="$2"
  local detected_id=""

  if detected_id="$(id "$id_flag" 2>/dev/null)" && [[ -n "$detected_id" ]]; then
    printf '%s\n' "$detected_id"
    return 0
  fi

  printf '%s\n' "$default_value"
  return 1
}

# Succeed when a decimal id is 0, including spellings such as "00".
is_root_id() {
  case "$1" in
    ''|*[!0]*) return 1 ;;
  esac
}

# Die unless an explicit id is a decimal number. useradd and usermod resolve
# names and signed numbers too, so "root" or "+0" would get past the 0 check.
require_decimal_id() {
  case "$2" in
    ''|*[!0-9]*) die "$1 must be a decimal number: $2" ;;
  esac
}

# Resolve CAPSULE_UID and CAPSULE_GID from env, host id, or defaults.
#
# The Capsule's user never takes id 0: UID 0 would make it root and skip the
# privilege drop, and GID 0 would put it in the root group. An explicit 0 is
# refused; a detected one, from running capsule as root, gets the default.
initialize_user_ids() {
  local used_default_ids=0
  local replaced_root_ids=0

  if [[ -n "${CAPSULE_UID:-}" ]]; then
    require_decimal_id CAPSULE_UID "$CAPSULE_UID"
    if is_root_id "$CAPSULE_UID"; then
      die 'CAPSULE_UID must not be 0, because the Capsule user would be root'
    fi
    export CAPSULE_UID
  elif CAPSULE_UID="$(detect_host_id "$DEFAULT_CAPSULE_UID" "-u")"; then
    if is_root_id "$CAPSULE_UID"; then
      CAPSULE_UID="$DEFAULT_CAPSULE_UID"
      replaced_root_ids=1
    fi
    export CAPSULE_UID
  else
    export CAPSULE_UID
    used_default_ids=1
  fi

  if [[ -n "${CAPSULE_GID:-}" ]]; then
    require_decimal_id CAPSULE_GID "$CAPSULE_GID"
    if is_root_id "$CAPSULE_GID"; then
      die 'CAPSULE_GID must not be 0, because the Capsule user would join' \
        'the root group'
    fi
    export CAPSULE_GID
  elif CAPSULE_GID="$(detect_host_id "$DEFAULT_CAPSULE_GID" "-g")"; then
    if is_root_id "$CAPSULE_GID"; then
      CAPSULE_GID="$DEFAULT_CAPSULE_GID"
      replaced_root_ids=1
    fi
    export CAPSULE_GID
  else
    export CAPSULE_GID
    used_default_ids=1
  fi

  if [[ "$used_default_ids" -eq 1 ]]; then
    warn "cannot detect host UID/GID; using defaults" \
      "(${CAPSULE_UID}:${CAPSULE_GID})"
  fi
  if [[ "$replaced_root_ids" -eq 1 ]]; then
    warn "host UID/GID 0 cannot own the Capsule user; using" \
      "${CAPSULE_UID}:${CAPSULE_GID} (set CAPSULE_UID and CAPSULE_GID to" \
      "choose others)"
  fi
}

# Reset mutable option state before parsing arguments.
initialize_runtime_state() {
  DOCKER_TARGET_SCOPE=""
  DOCKER_TARGET_ENGINE=""
  DOCKER_TARGET_ENDPOINT=""
  BASE_IMAGE_CONTEXT=""
  BASE_IMAGE_OVERRIDE=""
  BUILD_MODE="none"
  BUILD_MODE_FLAG=""
  NO_CACHE=0
  NO_DOCKER_HOST_WARNING=0
  PRIVATE_HOME=0
  RUNTIME_ARGS=()
  RUNTIME_OPTS=()
  CAPSULE_CUSTOM_COMPOSE="${CAPSULE_CUSTOM_COMPOSE:-}"
  CAPSULE_CUSTOM_DIR=""
  REMOTE_HOST=""
  REMOTE_SSH_DEST=""
  REMOTE_SSH_PORT=""
  REMOTE_WORKDIR=""
  set_runtime_selection "${CAPSULE_RUNTIME:-auto}"
  RUNTIME_BACKEND=""
  HOST_DOCKER=0
  INNER_WORKSPACE=""
  PODMAN_RUN_ARGS=()
  PODMAN_CONTAINER_NAME=""
  PODMAN_SECRET_FILE=""
  PODMAN_INFO_OUTPUT=""
  APPLE_RUN_ARGS=()
  DNS_ARGS=()
  BASE_COMPOSE_CMD=()
  COMPOSE_CMD=()
  initialize_profile_state
  unset CAPSULE_HOME_MOUNT 2>/dev/null || true
}

# Apply environment options shared by run and build commands.
apply_build_option_env() {
  if env_flag_enabled CAPSULE_BUILD; then
    set_build_mode "all" "CAPSULE_BUILD"
  fi
  if env_flag_enabled CAPSULE_BUILD_CUSTOM; then
    set_build_mode "custom" "CAPSULE_BUILD_CUSTOM"
  fi
  if env_flag_enabled CAPSULE_NO_CACHE; then
    NO_CACHE=1
  fi
  if env_flag_enabled CAPSULE_NO_DOCKER_HOST_WARNING; then
    NO_DOCKER_HOST_WARNING=1
  fi
}

# Apply environment options used only when starting a Capsule.
apply_run_option_env() {
  if env_flag_enabled CAPSULE_PRIVATE_HOME; then
    PRIVATE_HOME=1
  fi
  if env_flag_enabled CAPSULE_HOST_DOCKER; then
    HOST_DOCKER=1
  fi
}

usage() {
  cat <<'EOF'
Usage: capsule run [options] [--] [command...]
       capsule [options] [--] [command...]

Options:
  -b, --build  Build base and configured profile/custom image before runtime.
  -p, --private-home  Bind-mount a per-user home directory.
      --profile NAME|PATH  Apply a Capsule profile. Repeatable.
      --publish HOST[:CONTAINER]  Publish port on host machine. Repeatable.
  -r, --remote HOST[:PORT]:/abs/path  Run on a remote Docker host over SSH.
      --runtime podman|docker|apple|auto  Backend (default: auto).
      --host-docker  Bind the host Docker socket into the Capsule.
      --workspace NAME  Use a separate podman inner engine store keyed NAME.
  -v, --volume HOST:CONTAINER[:OPTIONS]  Bind-mount a host path. Repeatable.
      --build-custom  Build only the configured profile/custom image first.
      --no-cache  Pass --no-cache to build commands run by this script.
  -h, --help   Show this help message.

Environment:
  CAPSULE_DEBUG    Enable shell xtrace when set to 1.
  CAPSULE_UID      Container user UID (auto-detected).
  CAPSULE_GID      Container user GID (auto-detected).
  DOCKER_GID       Docker socket GID (auto-detected).
  DOCKER_HOST      Docker daemon endpoint. --remote sets ssh://HOST[:PORT].
  CAPSULE_EXPECTED_DOCKER_HOST  DOCKER_HOST value to accept without a warning.
  CAPSULE_NO_DOCKER_HOST_WARNING  Never warn about DOCKER_HOST when true.
  CAPSULE_HOME_HOST_DIR  Host path used by --private-home.
  CAPSULE_HOST_PATH_MAP  Colon-separated container=host path prefixes.
  CAPSULE_BUILD    Enable --build when set to a true value.
  CAPSULE_BUILD_CUSTOM  Enable --build-custom when true.
  CAPSULE_NO_CACHE  Enable --no-cache when set to a true value.
  CAPSULE_PRIVATE_HOME  Enable --private-home when true.
  CAPSULE_PROFILES  Semicolon-separated profile names or directory paths.
  CAPSULE_REMOTE   Remote HOST[:PORT]:/absolute/workdir target.
  CAPSULE_HOST_DOCKER  Enable --host-docker when true.
  CAPSULE_PUBLISH  Semicolon-separated --publish specs.
  CAPSULE_VOLUME   Semicolon-separated --volume specs.
  CAPSULE_WORKDIR  Workspace directory (default: cwd).
  CAPSULE_CUSTOM_COMPOSE  Optional legacy Compose override file.
  CAPSULE_RUNTIME  Backend to run in: auto, podman, docker, or apple.
  CAPSULE_IMAGE    Image tag the podman and apple backends build and run.
  CAPSULE_HOME_VOLUME  podman or apple volume mounted at /home/user.
  CAPSULE_INNER_VOLUME  Volume holding the podman inner engine state.
  CAPSULE_MEMORY   Apple container VM memory (default: 8g).
  CAPSULE_CPUS     Apple container VM CPUs (default: Apple's).
  CAPSULE_DNS      DNS servers for apple and podman Capsules, or none
                   (default: on macOS, the Mac's).
  CAPSULE_WITH_DOCKERD  Build the image with a real dockerd.
EOF
}

# Return success when the custom compose file defines services.cli.image.
# YAML allows any consistent indentation, so the first service key and the
# first cli field set the levels instead of fixed widths.
custom_compose_has_cli_image() {
  local compose_file="$1"

  awk '
    function indent_of(line) {
      match(line, /^ */)
      return RLENGTH
    }
    /^[[:space:]]*services:[[:space:]]*$/ {
      in_services = 1
      in_cli = 0
      service_indent = -1
      next
    }
    /^[[:space:]]*#/ || /^[[:space:]]*$/ {
      next
    }
    in_services && /^[^[:space:]]/ {
      in_services = 0
      in_cli = 0
    }
    in_services {
      indent = indent_of($0)
      if (service_indent < 0) {
        service_indent = indent
      }
      if (indent <= service_indent) {
        in_cli = (indent == service_indent && $0 ~ /^ *cli:[[:space:]]*$/)
        field_indent = -1
        next
      }
    }
    in_cli {
      if (field_indent < 0) {
        field_indent = indent
      }
      if (indent == field_indent &&
          $0 ~ /^ *image:[[:space:]]*[^[:space:]#]+/) {
        found = 1
        exit 0
      }
    }
    END {
      exit(found ? 0 : 1)
    }
  ' "$compose_file"
}

# Record the selected build mode and reject conflicting build flags.
set_build_mode() {
  local new_mode="$1"
  local new_flag="$2"

  if [[ "$BUILD_MODE" == "none" ]]; then
    BUILD_MODE="$new_mode"
    BUILD_MODE_FLAG="$new_flag"
    return
  fi

  if [[ "$BUILD_MODE" == "$new_mode" ]]; then
    return
  fi

  if [[ "$BUILD_MODE_FLAG" == CAPSULE_* ]] && [[ "$new_flag" == -* ]]; then
    BUILD_MODE="$new_mode"
    BUILD_MODE_FLAG="$new_flag"
    return
  fi

  die "$new_flag cannot be combined with $BUILD_MODE_FLAG"
}

# Parse HOST[:PORT]:/abs/path into REMOTE_* globals.
parse_remote_target() {
  local remote_target="$1"
  local remote_err='--remote requires HOST[:PORT]:/absolute/workdir'

  if [[ -n "$REMOTE_HOST" ]]; then
    die '--remote cannot be specified more than once'
  fi

  if [[ "$remote_target" =~ ^(.+):(/.*)$ ]]; then
    REMOTE_HOST="${BASH_REMATCH[1]}"
    REMOTE_WORKDIR="${BASH_REMATCH[2]}"
  elif [[ "$remote_target" =~ ^[^:]+$ ]] || \
       [[ "$remote_target" =~ ^[^:]+:[0-9]+$ ]] || \
       [[ "$remote_target" =~ ^\[[^]]+\](:[0-9]+)?$ ]]; then
    REMOTE_HOST="$remote_target"
    REMOTE_WORKDIR=""
  else
    die "$remote_err"
  fi

  if [[ -z "$REMOTE_HOST" ]]; then
    die "$remote_err"
  fi

  REMOTE_SSH_DEST="$REMOTE_HOST"
  REMOTE_SSH_PORT=""
  if [[ "$REMOTE_HOST" =~ ^([^:]+):([0-9]+)$ ]]; then
    REMOTE_SSH_DEST="${BASH_REMATCH[1]}"
    REMOTE_SSH_PORT="${BASH_REMATCH[2]}"
  elif [[ "$REMOTE_HOST" =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
    REMOTE_SSH_DEST="${BASH_REMATCH[1]}"
    REMOTE_SSH_PORT="${BASH_REMATCH[2]}"
  elif [[ "$REMOTE_HOST" =~ ^\[([^]]+)\]$ ]]; then
    REMOTE_SSH_DEST="${BASH_REMATCH[1]}"
  fi

  if [[ -n "$REMOTE_WORKDIR" ]] && [[ "$REMOTE_WORKDIR" != /* ]]; then
    die "--remote workdir must be absolute: $REMOTE_WORKDIR"
  fi
}

# Append non-empty semicolon-separated specs from one runtime option env var.
append_runtime_option_specs() {
  local option="$1"
  local specs="$2"
  local spec=""

  while [[ "$specs" == *";"* ]]; do
    spec="${specs%%;*}"
    if [[ -n "$spec" ]]; then
      RUNTIME_OPTS+=("$option" "$spec")
    fi
    specs="${specs#*;}"
  done

  if [[ -n "$specs" ]]; then
    RUNTIME_OPTS+=("$option" "$specs")
  fi
}

# Apply runtime options supplied by environment variables.
append_runtime_option_env() {
  if [[ -n "${CAPSULE_PUBLISH:-}" ]]; then
    append_runtime_option_specs "--publish" "$CAPSULE_PUBLISH"
  fi

  if [[ -n "${CAPSULE_VOLUME:-}" ]]; then
    append_runtime_option_specs "--volume" "$CAPSULE_VOLUME"
  fi
}

# Record the requested runtime backend, rejecting unknown names.
set_runtime_selection() {
  local selection="$1"

  case "$selection" in
    auto|docker|podman|apple)
      RUNTIME_SELECTION="$selection"
      ;;
    *)
      die "unknown runtime: $selection (use podman, docker, apple, or auto)"
      ;;
  esac
}

# Record the named inner engine store for a podman Capsule. The name ends up
# in a volume name, so it is held to the characters one allows.
set_inner_workspace() {
  local name="$1"

  case "$name" in
    '')
      die '--workspace requires a NAME'
      ;;
    [!A-Za-z0-9]*|*[!A-Za-z0-9_-]*)
      die "--workspace NAME must start with a letter or digit and hold" \
        "only letters, digits, '-' and '_': ${name}"
      ;;
  esac
  INNER_WORKSPACE="$name"
}

# Parse CLI flags and collect runtime arguments.
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -b|--build)
        set_build_mode "all" "$1"
        shift
        ;;
      --build-custom)
        set_build_mode "custom" "$1"
        shift
        ;;
      --no-cache)
        NO_CACHE=1
        shift
        ;;
      -p|--private-home)
        PRIVATE_HOME=1
        shift
        ;;
      --profile)
        if [[ $# -lt 2 ]] || [[ -z "${2:-}" ]] || [[ "${2:-}" == -* ]]; then
          die '--profile requires a name or directory path'
        fi
        PROFILE_PATHS+=("$2")
        shift 2
        ;;
      --profile=*)
        if [[ -z "${1#--profile=}" ]]; then
          die '--profile requires a name or directory path'
        fi
        PROFILE_PATHS+=("${1#--profile=}")
        shift
        ;;
      --publish)
        if [[ $# -lt 2 ]] || [[ -z "${2:-}" ]] || [[ "${2:-}" == -* ]]; then
          die '--publish requires HOST[:CONTAINER] port parameter'
        fi
        RUNTIME_OPTS+=(--publish "$2")
        shift 2
        ;;
      --publish=*)
        if [[ -z "${1#--publish=}" ]]; then
          die '--publish requires HOST[:CONTAINER] port parameter'
        fi
        RUNTIME_OPTS+=(--publish "${1#--publish=}")
        shift
        ;;
      -r|--remote)
        if [[ $# -lt 2 ]] || [[ "${2:-}" == -* ]]; then
          die '--remote requires HOST[:PORT]:/absolute/workdir'
        fi
        parse_remote_target "$2"
        shift 2
        ;;
      --remote=*)
        parse_remote_target "${1#--remote=}"
        shift
        ;;
      -v|--volume)
        if [[ $# -lt 2 ]] || [[ -z "${2:-}" ]] || [[ "${2:-}" == -* ]]; then
          die '--volume requires HOST:CONTAINER mount volume spec'
        fi
        RUNTIME_OPTS+=(--volume "$2")
        shift 2
        ;;
      --volume=*)
        if [[ -z "${1#--volume=}" ]]; then
          die '--volume requires HOST:CONTAINER mount volume spec'
        fi
        RUNTIME_OPTS+=(--volume "${1#--volume=}")
        shift
        ;;
      --runtime)
        if [[ $# -lt 2 ]] || [[ "${2:-}" == -* ]]; then
          die '--runtime requires podman, docker, apple, or auto'
        fi
        set_runtime_selection "$2"
        shift 2
        ;;
      --runtime=*)
        set_runtime_selection "${1#--runtime=}"
        shift
        ;;
      --host-docker)
        HOST_DOCKER=1
        shift
        ;;
      --workspace)
        if [[ $# -lt 2 ]] || [[ -z "${2:-}" ]] || [[ "${2:-}" == -* ]]; then
          die '--workspace requires a NAME'
        fi
        set_inner_workspace "$2"
        shift 2
        ;;
      --workspace=*)
        set_inner_workspace "${1#--workspace=}"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      --)
        shift
        RUNTIME_ARGS+=("$@")
        break
        ;;
      *)
        RUNTIME_ARGS+=("$1")
        shift
        ;;
    esac
  done
}

# Apply the remote target supplied through the environment unless CLI won.
apply_remote_env() {
  if [[ -z "$REMOTE_HOST" ]] && [[ -n "${CAPSULE_REMOTE:-}" ]]; then
    parse_remote_target "$CAPSULE_REMOTE"
  fi
}

# Require a remote workdir for run and build operations.
validate_operation() {
  local remote_err='--remote requires HOST[:PORT]:/absolute/workdir'

  if [[ "$BUILD_ONLY" -ne 1 ]] && \
    [[ -n "$REMOTE_HOST" ]] && [[ -z "$REMOTE_WORKDIR" ]]; then
    die "$remote_err"
  fi
}

# Validate and normalize CAPSULE_CUSTOM_COMPOSE when configured.
configure_custom_compose() {
  local custom_compose_dir=""

  if [[ -z "$CAPSULE_CUSTOM_COMPOSE" ]]; then
    return
  fi

  if [[ -n "${PROFILE_DIRS[0]+set}" ]]; then
    die 'profiles cannot be combined with CAPSULE_CUSTOM_COMPOSE'
  fi

  if [[ ! -e "$CAPSULE_CUSTOM_COMPOSE" ]]; then
    die "custom compose file not found: $CAPSULE_CUSTOM_COMPOSE"
  fi

  if [[ ! -r "$CAPSULE_CUSTOM_COMPOSE" ]]; then
    die "custom compose file is not readable: $CAPSULE_CUSTOM_COMPOSE"
  fi

  custom_compose_dir="$(
    CDPATH='' cd -- "$(dirname -- "$CAPSULE_CUSTOM_COMPOSE")" && pwd -P
  )"
  CAPSULE_CUSTOM_DIR="$custom_compose_dir"
  CAPSULE_CUSTOM_COMPOSE="$CAPSULE_CUSTOM_DIR/$(basename \
    -- "$CAPSULE_CUSTOM_COMPOSE")"
  export CAPSULE_CUSTOM_COMPOSE CAPSULE_CUSTOM_DIR

  if ! custom_compose_has_cli_image "$CAPSULE_CUSTOM_COMPOSE"; then
    die 'custom compose must define services.cli.image'
  fi
}

# Reject build modes that require configuration not currently present.
validate_build_mode() {
  if [[ "$BUILD_MODE" == "custom" ]] && \
    [[ -z "$CAPSULE_CUSTOM_COMPOSE" ]] && \
    [[ -z "${PROFILE_DIRS[0]+set}" ]]; then
    die '--build-custom requires a profile or CAPSULE_CUSTOM_COMPOSE'
  fi
}

# Move the legacy approval file out of the new config directory's path.
migrate_legacy_capsule_config() {
  local legacy_path="$1"
  local destination="$2"
  local temporary="${legacy_path}.migration"

  if [[ -L "$legacy_path" ]]; then
    die 'replace legacy config symlink with a regular approval file before' \
      "retrying: $legacy_path"
  fi
  if [[ -e "$temporary" || -L "$temporary" ]]; then
    if [[ -L "$temporary" || ! -f "$temporary" ]]; then
      die "legacy config recovery path is not a file: $temporary"
    fi
    if [[ -e "$destination" || -L "$destination" ]]; then
      die "legacy config recovery destination exists: $destination"
    fi
    if [[ -e "$legacy_path" && ! -d "$legacy_path" ]]; then
      die "legacy config and recovery file both exist: $legacy_path"
    fi
  else
    if [[ -d "$legacy_path" ]] || [[ ! -e "$legacy_path" ]]; then
      return
    fi
    if [[ ! -f "$legacy_path" ]]; then
      die "legacy config path is not a file: $legacy_path"
    fi
    if ! mv "$legacy_path" "$temporary"; then
      die "cannot prepare legacy config migration: $legacy_path"
    fi
  fi
  if ! mkdir -p "$(dirname -- "$destination")"; then
    die "cannot create config directory: $(dirname -- "$destination")"
  fi
  if ! mv "$temporary" "$destination"; then
    die "cannot migrate legacy config to: $destination"
  fi
  warn "migrated approval list to $destination"
}

# Initialize standard config locations before profiles are resolved.
initialize_capsule_paths() {
  local config_home="${XDG_CONFIG_HOME:-$HOME/.config}"
  local config_dir=""
  local default_config=""

  validate_xdg_path XDG_CONFIG_HOME
  validate_xdg_path XDG_CACHE_HOME
  validate_xdg_path XDG_RUNTIME_DIR

  config_home="$(trim_trailing_slash "$config_home")"
  config_dir="$(join_host_path "$config_home" "/capsule")"
  default_config="$config_dir/approved-directories"

  # Read by resolve_profile_dir() in the sourced profile module.
  # shellcheck disable=SC2034
  CAPSULE_PROFILE_HOME="$config_dir/profiles"
  if [[ -z "${CAPSULE_CONFIG:-}" ]]; then
    if [[ "$config_dir" == "$HOME/.config/capsule" ]]; then
      migrate_legacy_capsule_config "$config_dir" "$default_config"
    fi
    CAPSULE_CONFIG="$default_config"
  fi
}

# Create the allowlist file's parent directory when a run needs it.
initialize_capsule_config() {
  mkdir -p "$(dirname -- "$CAPSULE_CONFIG")"
}

# Prompt once before writing a new allowlist entry.
ensure_allowlist_entry() {
  local approval_key="$1"
  local prompt="$2 ([y]es/[N]no/[o]nly once)? "
  local key=""

  if grep -Fxqs "$approval_key" "$CAPSULE_CONFIG"; then
    return
  fi

  if [[ ! -t 0 ]]; then
    die "$approval_key not in allowlist; pre-approve in $CAPSULE_CONFIG"
  fi

  read -rs -n 1 -p "$prompt" key || true
  if [[ $key == 'y' || $key == 'Y' ]]; then
    printf 'y\n' >&2
    printf '%s\n' "$approval_key" >>"$CAPSULE_CONFIG"
    return
  fi

  if [[ $key == 'o' || $key == 'O' ]]; then
    printf 'o\n' >&2
    return
  fi

  printf 'n\n' >&2
  exit 1
}

# Return the allowlist key used for --remote approvals.
remote_approval_key() {
  printf 'ssh://%s%s\n' "$REMOTE_HOST" "$REMOTE_WORKDIR"
}

# Require allowlist approval for a local daemon-host workspace path.
require_local_approval() {
  ensure_allowlist_entry \
    "$LOCAL_APPROVAL_PATH" \
    "Allow capsule to run in ${LOCAL_APPROVAL_PATH}"
}

# Require allowlist approval for a remote daemon-host workspace path.
require_remote_approval() {
  ensure_allowlist_entry \
    "$(remote_approval_key)" \
    "Allow capsule to run on ${REMOTE_HOST} with workspace ${REMOTE_WORKDIR}"
}

# Run a helper command over SSH against the configured remote host.
run_remote_ssh() {
  local remote_cmd="$1"
  local ssh_args=()

  if [[ -n "$REMOTE_SSH_PORT" ]]; then
    ssh_args=(-p "$REMOTE_SSH_PORT")
  fi

  # Keep ssh off stdin: it would drain input meant for the Capsule, or the
  # rows a caller is still reading.
  # shellcheck disable=SC2029
  ssh "${ssh_args[@]+${ssh_args[@]}}" \
    "$REMOTE_SSH_DEST" "$remote_cmd" </dev/null 2>/dev/null || true
}

# Detect the Docker socket GID on the remote host.
detect_remote_docker_gid() {
  local detect_gid_cmd=""

  detect_gid_cmd="stat -c '%g' /var/run/docker.sock 2>/dev/null || "
  detect_gid_cmd="${detect_gid_cmd}stat -f '%g' /var/run/docker.sock "
  detect_gid_cmd="${detect_gid_cmd}2>/dev/null"
  run_remote_ssh "$detect_gid_cmd"
}

# Resolve the remote user's default private-home directory.
detect_remote_home_dir() {
  run_remote_ssh "printf '%s/.capsule-home' \"\$HOME\""
}

# Return the default host path used by --private-home.
default_private_home_dir() {
  local home_dir=""

  home_dir="$(trim_trailing_slash "$HOME")"
  join_host_path "$home_dir" "/.capsule-home"
}

# Resolve the default private home through CAPSULE_HOST_PATH_MAP.
resolve_mapped_private_home_dir() {
  local default_home_dir="$1"

  if resolve_host_path_map "$default_home_dir"; then
    return
  fi

  die '--private-home with CAPSULE_HOST_PATH_MAP requires a mapping for '\
    "$HOME"' or explicit CAPSULE_HOME_HOST_DIR'
}

# Resolve the host path bound to /home/user for --private-home.
configure_private_home() {
  local create_private_home_dir=0
  local default_home_dir=""

  if [[ -z "${CAPSULE_HOME_HOST_DIR:-}" ]]; then
    if [[ -n "$REMOTE_HOST" ]]; then
      CAPSULE_HOME_HOST_DIR="$(detect_remote_home_dir)"
      if [[ -z "$CAPSULE_HOME_HOST_DIR" ]]; then
        die 'failed to resolve remote private home path'
      fi
    elif [[ "$IN_NESTED_CAPSULE" -eq 1 && \
            "$DOCKER_TARGET_SCOPE" != "local" ]]; then
      die '--private-home inside Capsule requires CAPSULE_HOME_HOST_DIR or '\
        'an outer Capsule started with --private-home'
    else
      default_home_dir="$(default_private_home_dir)"
      if [[ -n "${CAPSULE_HOST_PATH_MAP:-}" && \
            "$DOCKER_TARGET_SCOPE" != "local" ]]; then
        CAPSULE_HOME_HOST_DIR="$(
          resolve_mapped_private_home_dir "$default_home_dir"
        )"
      else
        CAPSULE_HOME_HOST_DIR="$default_home_dir"
        create_private_home_dir=1
      fi
    fi
  fi

  if [[ "$CAPSULE_HOME_HOST_DIR" != /* ]]; then
    die "private home path must be absolute: $CAPSULE_HOME_HOST_DIR"
  fi

  if [[ "$create_private_home_dir" -eq 1 ]]; then
    mkdir -p "$CAPSULE_HOME_HOST_DIR"
  fi

  export CAPSULE_HOME_HOST_DIR
  export CAPSULE_HOME_MOUNT="${CAPSULE_HOME_HOST_DIR}:/home/user"
}

# Apply approval and runtime env setup for local or remote Docker daemons.
configure_target_mode() {
  if [[ "$BUILD_ONLY" -eq 1 ]]; then
    if [[ -n "$REMOTE_HOST" ]]; then
      export DOCKER_HOST="ssh://$REMOTE_HOST"
    fi
    return
  fi

  if [[ -z "$REMOTE_HOST" ]]; then
    require_local_approval
    return
  fi

  require_remote_approval
  export DOCKER_HOST="ssh://$REMOTE_HOST"
  export CAPSULE_HOST_WORKDIR="$REMOTE_WORKDIR"
}

# Return the local Docker socket path, if one is discoverable.
detect_local_docker_socket_path() {
  local docker_sock_path=""
  local docker_host_sock_path=""
  local context_host=""

  # Prefer the active Docker socket so the container user can access the
  # daemon through the mounted socket without running as root.
  if [[ -n "${DOCKER_HOST:-}" ]] && [[ "${DOCKER_HOST}" == unix://* ]]; then
    docker_host_sock_path="${DOCKER_HOST#unix://}"
    if [[ -e "$docker_host_sock_path" ]]; then
      docker_sock_path="$docker_host_sock_path"
    fi
  fi

  if [[ -z "$docker_sock_path" ]] && [[ -e /var/run/docker.sock ]]; then
    docker_sock_path="/var/run/docker.sock"
  elif [[ -z "$docker_sock_path" ]] && command -v docker >/dev/null 2>&1; then
    context_host="$(
      docker context inspect \
        --format '{{(index .Endpoints "docker").Host}}' 2>/dev/null || true
    )"
    if [[ "$context_host" == unix://* ]]; then
      docker_sock_path="${context_host#unix://}"
    fi
  fi

  printf '%s\n' "$docker_sock_path"
}

# Return the gid for a local Unix socket path.
detect_socket_gid() {
  local socket_path="$1"
  local detected_gid=""

  if detected_gid="$(stat -c '%g' "$socket_path" 2>/dev/null)"; then
    printf '%s\n' "$detected_gid"
    return 0
  fi

  if detected_gid="$(stat -f '%g' "$socket_path" 2>/dev/null)"; then
    printf '%s\n' "$detected_gid"
    return 0
  fi

  if detected_gid="$(stat -c '%g' "$socket_path")" && \
    [[ -n "$detected_gid" ]]; then
    printf '%s\n' "$detected_gid"
    return 0
  fi

  return 1
}

# Return the default Docker socket gid for the local platform.
default_local_docker_gid() {
  if [[ "$(uname -s)" == "Darwin" ]]; then
    printf '%s\n' "$DEFAULT_DARWIN_DOCKER_GID"
    return
  fi

  printf '%s\n' "$DEFAULT_DOCKER_GID"
}

# Detect DOCKER_GID for local Docker usage.
detect_local_docker_gid() {
  local socket_path=""
  local detected_gid=""

  socket_path="$(detect_local_docker_socket_path)"
  if [[ -n "$socket_path" ]] && [[ -e "$socket_path" ]]; then
    if detected_gid="$(detect_socket_gid "$socket_path")"; then
      if [[ "$(uname -s)" == "Darwin" ]] && [[ "$detected_gid" == "20" ]]; then
        printf '%s\n' "$DEFAULT_DARWIN_DOCKER_GID"
        return
      fi

      printf '%s\n' "$detected_gid"
      return
    fi
  fi

  default_local_docker_gid
}

# Resolve DOCKER_GID from env, remote Docker, or the local Docker socket.
configure_docker_gid() {
  local detected_gid=""

  if [[ -n "${DOCKER_GID:-}" ]]; then
    export DOCKER_GID
    return
  fi

  if [[ -n "$REMOTE_HOST" ]]; then
    detected_gid="$(detect_remote_docker_gid)"
    if [[ -z "$detected_gid" ]]; then
      detected_gid="$DEFAULT_DOCKER_GID"
    fi
    export DOCKER_GID="$detected_gid"
    return
  fi

  DOCKER_GID="$(detect_local_docker_gid)"
  export DOCKER_GID
}

#------------------------------------------------------------------------------
# podman backend
#
# podman runs the Capsule as a rootless container that carries its own
# container engine:
#
#   host -> podman -> capsule -> its own engine -> the project's containers
#
# The Capsule's engine is private to the workspace it was started for, so a
# project brought up inside one Capsule cannot see the host's containers or
# another workspace's. What needs a Docker daemon on the host (--remote over
# ssh://, compose overrides) stays on the Docker backend, as does a host that
# cannot run rootless containers.
#------------------------------------------------------------------------------

# Print the reason podman cannot be launched at all, if any.
podman_launcher_reason() {
  if ! command -v podman >/dev/null 2>&1; then
    printf '%s\n' 'podman is not installed'
  fi
}

# Print the reason the session bus would stop rootless podman, if any. With
# the systemd cgroup manager, runc and crun ask systemd on that bus for every
# container's scope, and a bus without systemd, such as one dbus-launch
# started, fails them with an error that never names the bus. Podman itself
# switches to cgroupfs when it finds no bus, so only an existing bus is
# probed, and podman is asked which manager it settled on only after the
# probe fails.
podman_session_bus_reason() {
  local manager=""

  [[ "$(uname -s)" != "Darwin" ]] || return 0
  if [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]] &&
    [[ ! -e "${XDG_RUNTIME_DIR:-}/bus" ]]; then
    return 0
  fi
  command -v busctl >/dev/null 2>&1 || return 0
  if session_bus_has_systemd; then
    return 0
  fi

  manager="$(
    podman info --format '{{.Host.CgroupManager}}' 2>/dev/null
  )" || return 0
  [[ "$manager" == "systemd" ]] || return 0

  printf 'systemd does not answer on the session bus (%s)\n' \
    "$(session_bus_remedy)"
}

# Print the reason a path is unusable from a podman machine, if any. The
# machine shares the user home with its guest, so a workspace outside it has
# no path the VM can resolve.
podman_vm_path_reason() {
  local path="$1"
  local label="$2"

  if [[ "$(uname -s)" != "Darwin" ]]; then
    return
  fi

  if [[ "$path" != "$HOME" ]] && [[ "$path" != "$HOME"/* ]]; then
    printf '%s is outside %s and the podman machine cannot see it\n' \
      "$label" "$HOME"
  fi
}

# Print the first profile path a podman machine cannot access.
podman_vm_profile_reason() {
  local index=0
  local profile_dir=""
  local reason=""
  local source=""

  for profile_dir in ${PROFILE_DIRS[@]+"${PROFILE_DIRS[@]}"}; do
    reason="$(podman_vm_path_reason "$profile_dir" 'a profile directory')"
    if [[ -n "$reason" ]]; then
      printf '%s\n' "$reason"
      return
    fi
  done

  [[ "$BUILD_ONLY" -eq 1 ]] && return

  while [[ -n "${PROFILE_VOLUME_SPECS[$index]+set}" ]]; do
    source="${PROFILE_VOLUME_SPECS[$index]%%:*}"
    source="$(
      profile_absolute_source \
        "$source" "${PROFILE_VOLUME_DIRS[$index]}"
    )"
    reason="$(podman_vm_path_reason "$source" 'a profile volume source')"
    if [[ -n "$reason" ]]; then
      printf '%s\n' "$reason"
      return
    fi
    index=$((index + 1))
  done
}

# Capture how podman sees itself, once, for the checks that read it. One
# call answers both questions that matter: whether it is rootless, and
# whether this user has a sub-id range to map containers into.
capture_podman_info() {
  PODMAN_INFO_OUTPUT="$(podman_info_summary)" || PODMAN_INFO_OUTPUT=""
}

# Print the reason this invocation needs the Docker backend, if any.
podman_request_reason() {
  if [[ -n "$REMOTE_HOST" ]]; then
    printf '%s\n' '--remote needs a Docker daemon to reach over ssh://'
    return
  fi

  if [[ -n "$CAPSULE_CUSTOM_COMPOSE" ]]; then
    printf '%s\n' 'a custom compose file needs the Docker backend'
  fi
}

# Print the reason this invocation cannot use Apple container, if any. Each
# names a feature the container CLI or its VM bind mounts do not provide.
apple_request_reason() {
  local reason=""

  reason="$(podman_request_reason)"
  if [[ -n "$reason" ]]; then
    printf '%s\n' "$reason"
  elif [[ "$PROFILE_GPU" == "all" ]]; then
    printf '%s\n' 'a GPU profile cannot reach a GPU from a container VM'
  elif [[ -n "${PROFILE_HOST_SPECS[0]+set}" ]]; then
    printf '%s\n' 'profile host mappings need --add-host, which it lacks'
  elif [[ "$PROFILE_HAS_FRAGMENT" -eq 1 ]]; then
    printf '%s\n' 'profile Dockerfile fragments need build contexts'
  elif [[ "$HOST_DOCKER" -eq 1 ]]; then
    printf '%s\n' '--host-docker sockets admit only root in a container VM'
  elif [[ "$PRIVATE_HOME" -eq 1 ]]; then
    printf '%s\n' '--private-home cannot keep file ownership on its mounts'
  fi
}

# Choose the backend, preferring podman and naming the reason whenever it
# falls back, so the runtime in use is never a surprise.
resolve_runtime_backend() {
  local reason=""
  local launcher_reason=""

  if [[ "$RUNTIME_SELECTION" == "docker" ]]; then
    RUNTIME_BACKEND="docker"
    return
  fi

  # Apple container is opt-in: "auto" never probes it, and an explicit
  # request never falls back to another backend.
  if [[ "$RUNTIME_SELECTION" == "apple" ]]; then
    reason="$(apple_host_reason)"
    if [[ -z "$reason" ]]; then
      reason="$(apple_request_reason)"
    fi
    if [[ -n "$reason" ]]; then
      die "cannot use apple: ${reason}; choose --runtime auto, podman," \
        "or docker"
    fi
    RUNTIME_BACKEND="apple"
    return
  fi

  launcher_reason="$(podman_launcher_reason)"
  reason="$(podman_request_reason)"

  if [[ -z "$reason" ]]; then
    reason="$launcher_reason"
  fi

  if [[ -z "$reason" ]]; then
    reason="$(podman_vm_path_reason "$CAPSULE_HOST_WORKDIR" 'the workspace')"
  fi

  if [[ -z "$reason" ]]; then
    reason="$(podman_vm_profile_reason)"
  fi

  if [[ -z "$reason" ]]; then
    capture_podman_info
    reason="$(podman_host_reason "$PODMAN_INFO_OUTPUT")"
  fi

  if [[ -z "$reason" ]]; then
    reason="$(podman_session_bus_reason)"
  fi

  if [[ -z "$reason" ]]; then
    RUNTIME_BACKEND="podman"
    return
  fi

  if [[ "$RUNTIME_SELECTION" == "podman" ]]; then
    die "cannot use podman: ${reason}; choose --runtime auto or docker"
  fi
  # A host with no podman installed is the ordinary case under "auto" and
  # stays quiet; every other fallback says why podman was not used.
  if [[ -z "$launcher_reason" ]]; then
    warn "not using podman: ${reason}"
  fi

  RUNTIME_BACKEND="docker"
}

# Print the endpoint of the Docker context in effect when DOCKER_HOST is not
# set, or nothing. With DOCKER_HOST set, Docker would report it instead.
docker_context_endpoint() {
  command -v docker >/dev/null 2>&1 || return 0
  env -u DOCKER_HOST docker context inspect \
    --format '{{(index .Endpoints "docker").Host}}' 2>/dev/null || true
}

# Warn when an inherited endpoint can silently select another Docker daemon.
# Docker prefers DOCKER_HOST over DOCKER_CONTEXT, so a context does not hide
# it. A private inner engine is pinned over any inherited endpoint, and an
# endpoint equal to the context's, such as the default socket under the
# default context, selects no other daemon. Users who set DOCKER_HOST on
# purpose can name its value in CAPSULE_EXPECTED_DOCKER_HOST, which still
# warns about a leftover pointing anywhere else, or turn the warning off with
# CAPSULE_NO_DOCKER_HOST_WARNING.
warn_docker_host_override() {
  [[ -n "${DOCKER_HOST:-}" && -z "$REMOTE_HOST" ]] || return 0
  [[ "$DOCKER_TARGET_SCOPE" != "local" ]] || return 0
  [[ "$DOCKER_HOST" != "unix://${CAPSULE_HOST_SOCKET}" ]] || return 0
  [[ "$NO_DOCKER_HOST_WARNING" -eq 0 ]] || return 0
  [[ "$DOCKER_HOST" != "${CAPSULE_EXPECTED_DOCKER_HOST:-}" ]] || return 0
  [[ "$DOCKER_HOST" != "$(docker_context_endpoint)" ]] || return 0

  warn 'DOCKER_HOST is set; Docker may use a different daemon with different' \
    'workspace paths, images, and home volumes (including agent logins and' \
    'sessions). Unset DOCKER_HOST if unintended, or set' \
    'CAPSULE_EXPECTED_DOCKER_HOST to the same value if deliberate; for' \
    'remote runs, use --remote HOST:/absolute/workdir.'
}

# Return the image tag the podman backend builds and runs.
podman_image_name() {
  printf '%s\n' "${CAPSULE_IMAGE:-$DEFAULT_PODMAN_IMAGE}"
}

# Use the current container path when a nested Capsule selects local podman.
# CAPSULE_HOST_WORKDIR names the outer Docker daemon's filesystem, which the
# podman process inside this Capsule cannot see or bind-mount.
configure_nested_podman_workdir() {
  if [[ "$IN_NESTED_CAPSULE" -eq 1 ]]; then
    CAPSULE_HOST_WORKDIR="$CAPSULE_WORKDIR"
    export CAPSULE_HOST_WORKDIR
  fi
}

# Reduce a path to a short, stable, filesystem-safe token.
path_token() {
  local path="$1"

  printf '%s' "$path" | cksum | cut -d' ' -f1
}

# Return a container name that is readable in "podman ps" and unique per run.
# An optional maximum length shortens the workspace part to fit it.
podman_container_name() {
  local max_length="${1:-}"
  local workspace_name=""
  local namespace=""
  local suffix=""
  local room=0

  workspace_name="$(basename -- "$CAPSULE_HOST_WORKDIR")"
  workspace_name="$(printf '%s' "$workspace_name" | tr -c 'A-Za-z0-9_-' '-')"
  workspace_name="${workspace_name:-workspace}"
  if [[ -n "$PROFILE_NAMESPACE" ]]; then
    namespace="-${PROFILE_NAMESPACE}"
  fi
  suffix="${namespace}-$$"

  if [[ -n "$max_length" ]]; then
    room=$((max_length - 8 - ${#suffix}))
    [[ "$room" -ge 1 ]] || room=1
    workspace_name="${workspace_name:0:$room}"
  fi

  printf 'capsule-%s%s\n' "$workspace_name" "$suffix"
}

# Return the volume holding this workspace's inner engine state.
#
# It is keyed on the workspace path, so every project gets its own images,
# volumes and containers, and two projects never share an engine's storage.
# --workspace NAME keys a further store on the same path; as a flag it wins
# over CAPSULE_INNER_VOLUME.
podman_inner_volume() {
  local workspace_name=""
  local namespace=""
  local store=""

  if [[ -n "${CAPSULE_INNER_VOLUME:-}" ]] && [[ -z "$INNER_WORKSPACE" ]]; then
    printf '%s\n' "$CAPSULE_INNER_VOLUME"
    return
  fi

  workspace_name="$(basename -- "$CAPSULE_HOST_WORKDIR")"
  workspace_name="$(printf '%s' "$workspace_name" | tr -c 'A-Za-z0-9_-' '-')"
  if [[ -n "$PROFILE_NAMESPACE" ]]; then
    namespace="-${PROFILE_NAMESPACE}"
  fi
  if [[ -n "$INNER_WORKSPACE" ]]; then
    store="-${INNER_WORKSPACE}"
  fi

  printf 'capsule-inner-%s%s-%s%s\n' \
    "${workspace_name:-workspace}" \
    "$namespace" \
    "$(path_token "$CAPSULE_HOST_WORKDIR")" \
    "$store"
}

# Print the host directory for the launcher's per-run files. A macOS podman
# machine shares HOME, not arbitrary host cache paths.
podman_runtime_dir() {
  if [[ "$(uname -s)" == "Darwin" ]]; then
    printf '%s\n' "$HOME/.cache/capsule/runtime"
  elif [[ -z "${XDG_RUNTIME_DIR:-}" ]]; then
    printf '%s\n' "${XDG_CACHE_HOME:-$HOME/.cache}/capsule/runtime"
  else
    printf '%s\n' "$XDG_RUNTIME_DIR/capsule"
  fi
}

# Refuse to start on an inner engine volume a running Capsule uses. Each
# Capsule runs an engine of its own and keeps its runtime state private, so a
# second engine on the volume takes the first one's running containers for
# leftovers of a reboot and resets them.
#
# Checking alone leaves a gap until the first container appears, so the
# launcher also holds a lock on the volume, on fd 8, for as long as its
# Capsule runs. It is taken after the last podman query, so no engine helper
# can inherit it. macOS has no flock(1); there the check applies alone.
claim_podman_inner_volume() {
  local volume=""
  local lock_dir=""

  refuse_used_podman_inner_volume
  volume="$(podman_inner_volume)"
  command -v flock >/dev/null 2>&1 || return 0
  lock_dir="$(podman_runtime_dir)"
  mkdir -p "$lock_dir"
  chmod 700 "$lock_dir"
  exec 8>"${lock_dir}/inner-${volume//[!A-Za-z0-9_.-]/_}.lock"
  if ! flock -n 8; then
    refuse_shared_inner_volume 'another Capsule' "$volume"
  fi
}

# Explain why this Capsule cannot share the volume, and the ways around it.
# Die when a running container uses this workspace's inner engine volume.
refuse_used_podman_inner_volume() {
  local volume=""
  local holders=""
  local newline=$'\n'

  volume="$(podman_inner_volume)"
  if ! holders="$(podman ps --filter "volume=${volume}" \
    --format '{{.Names}}')"; then
    die "cannot check whether a running Capsule uses ${volume}"
  fi
  if [[ -n "$holders" ]]; then
    refuse_shared_inner_volume "${holders//$newline/, }" "$volume"
  fi
}

refuse_shared_inner_volume() {
  die "${1} already runs on inner engine volume ${2}, and a second" \
    "engine would reset its containers; use --workspace NAME for a" \
    "separate store, --runtime docker, or CAPSULE_INNER_VOLUME"
}

# Write the GitHub token where podman can mount it as a runtime secret.
configure_podman_secret() {
  local secret_dir=""

  if [[ -z "${GITHUB_API_TOKEN:+set}" ]]; then
    return
  fi

  secret_dir="$(podman_runtime_dir)"
  mkdir -p "$secret_dir"
  chmod 700 "$secret_dir"
  PODMAN_SECRET_FILE="${secret_dir}/github_api_token.$$"
  (
    set +x
    umask 077
    printf '%s' "$GITHUB_API_TOKEN" >"$PODMAN_SECRET_FILE"
  )
}

# Remove the per-run token file once the container is gone.
cleanup_podman_state() {
  if [[ -n "$PODMAN_SECRET_FILE" ]]; then
    rm -f "$PODMAN_SECRET_FILE"
    PODMAN_SECRET_FILE=""
  fi
}

# Remove all per-run files created for container startup.
cleanup_runtime_state() {
  cleanup_podman_state
  cleanup_profile_environment
}

# Fail early when the local image was never built, because podman would
# otherwise try to pull a tag that exists on no registry.
require_podman_image() {
  local image=""

  image="$(podman_runtime_image_name)"
  if [[ -n "${CAPSULE_IMAGE:-}" && "$PROFILE_HAS_FRAGMENT" -eq 0 ]]; then
    return
  fi

  if podman image exists "$image" 2>/dev/null; then
    return
  fi

  die "image ${image} is not built; run: capsule build"
}

# Return the image selected after applying image-building profiles.
podman_runtime_image_name() {
  if [[ "$PROFILE_HAS_FRAGMENT" -eq 1 ]]; then
    printf '%s\n' "$PROFILE_IMAGE"
    return
  fi
  podman_image_name
}

# Build the Capsule image with podman or Apple container, handing it the
# token as a build secret so it reaches the build without reaching a layer.
run_image_build() {
  local engine="$1"
  local mise_version="$2"
  local build_args=(build)

  # Build in Docker format: the OCI format podman defaults to drops
  # the Dockerfile SHELL directive, which would run every RUN step
  # under /bin/sh instead of the bash the image expects. Apple's
  # BuildKit-based builder keeps it.
  if [[ "$engine" == "podman" ]]; then
    build_args+=(--format docker)
  fi
  build_args+=(
    -t "$(podman_image_name)"
    --build-arg "MISE_VERSION=${mise_version}"
    --build-arg "CAPSULE_UID=${CAPSULE_UID}"
    --build-arg "CAPSULE_GID=${CAPSULE_GID}"
  )

  if [[ "$NO_CACHE" -eq 1 ]]; then
    build_args+=(--no-cache)
  fi

  # Build steps resolve names like the Capsule will.
  build_args+=(${DNS_ARGS[@]+"${DNS_ARGS[@]}"})

  if [[ -n "${MISE_SYSTEM_TOOLS:-}" ]]; then
    build_args+=(--build-arg "MISE_SYSTEM_TOOLS=${MISE_SYSTEM_TOOLS}")
  fi

  if [[ -n "${CAPSULE_WITH_DOCKERD:-}" ]]; then
    build_args+=(--build-arg "CAPSULE_WITH_DOCKERD=${CAPSULE_WITH_DOCKERD}")
  fi

  if [[ -n "${GITHUB_API_TOKEN:+set}" ]]; then
    build_args+=(
      --secret "id=github_api_token,env=GITHUB_API_TOKEN"
    )
  fi

  "$engine" "${build_args[@]}" "$SCRIPT_DIR"
}

# Translate backend-neutral runtime options into podman flags.
append_podman_runtime_options() {
  local index=0
  local option=""
  local value=""

  while [[ "$index" -lt "${#RUNTIME_OPTS[@]}" ]]; do
    option="${RUNTIME_OPTS[$index]}"
    value="${RUNTIME_OPTS[$((index + 1))]}"
    index=$((index + 2))

    case "$option" in
      --publish) PODMAN_RUN_ARGS+=(--publish "$value") ;;
      --volume) PODMAN_RUN_ARGS+=(--volume "$value") ;;
      --env) PODMAN_RUN_ARGS+=(--env "$value") ;;
      --env-file) PODMAN_RUN_ARGS+=(--env-file "$value") ;;
      --add-host) PODMAN_RUN_ARGS+=(--add-host "$value") ;;
      *) die "unsupported runtime option for podman: $option" ;;
    esac
  done
}

# Bind the host Docker socket, but only when the run asked for it. The point
# of this backend is an engine of the Capsule's own, so reaching the host
# daemon is a deliberate act rather than a default.
append_podman_host_docker() {
  local socket_path=""

  if [[ "$HOST_DOCKER" -ne 1 ]]; then
    return
  fi

  # An explicit endpoint decides. Probing past a DOCKER_HOST the caller set
  # would bind a different daemon than the one they named.
  if [[ -n "${DOCKER_HOST:-}" ]]; then
    if [[ "${DOCKER_HOST}" != unix://* ]]; then
      die "--host-docker cannot bind a non-socket DOCKER_HOST: ${DOCKER_HOST}"
    fi
    socket_path="${DOCKER_HOST#unix://}"
  else
    socket_path="$(detect_local_docker_socket_path)"
  fi

  if [[ -z "$socket_path" ]] || [[ ! -e "$socket_path" ]]; then
    die '--host-docker found no Docker socket on this host'
  fi

  if [[ "$(uname -s)" == "Linux" ]]; then
    if [[ "${PODMAN_INFO_OUTPUT##* }" != "crun" ]]; then
      die '--host-docker requires crun to preserve supplementary groups;' \
        'set runtime = "crun" in containers.conf'
    fi
    PODMAN_RUN_ARGS+=(--group-add keep-groups)
  fi
  PODMAN_RUN_ARGS+=(
    --volume "${socket_path}:${CAPSULE_HOST_SOCKET}"
    --env CAPSULE_REQUIRE_HOST_DOCKER=1
  )
}

# Assemble the "podman run" invocation for this run.
#
# The container is privileged, label-disabled and given /dev/fuse because it
# runs an engine of its own: nesting needs to mount a proc and stack image
# layers. Rootless, "privileged" grants only what the calling user already
# has, so the Capsule still cannot exceed its owner on the host.
build_podman_run_args() {
  local home_mount="${CAPSULE_HOME_MOUNT:-}"

  if [[ -z "$home_mount" ]]; then
    home_mount="${CAPSULE_HOME_VOLUME:-$DEFAULT_PODMAN_HOME_VOLUME}"
    home_mount="${home_mount}:/home/user"
  fi

  PODMAN_RUN_ARGS=(
    run --rm --interactive
    --name "$PODMAN_CONTAINER_NAME"
    --hostname capsule
    --privileged
    --security-opt label=disable
    --device /dev/fuse
    --user user
    --userns "keep-id:uid=${CAPSULE_UID},gid=${CAPSULE_GID}"
    --workdir "$CAPSULE_CONTAINER_WORKDIR"
    --volume "${CAPSULE_HOST_WORKDIR}:${CAPSULE_CONTAINER_WORKDIR}"
    --volume "$home_mount"
    --volume "$(podman_inner_volume):/var/lib/capsule/inner"
    ${DNS_ARGS[@]+"${DNS_ARGS[@]}"}
    --env "CAPSULE_UID=${CAPSULE_UID}"
    --env "CAPSULE_HOST_WORKDIR=${CAPSULE_HOST_WORKDIR}"
  )

  if [[ -n "$PODMAN_SECRET_FILE" ]]; then
    PODMAN_RUN_ARGS+=(
      --volume "${PODMAN_SECRET_FILE}:${CAPSULE_SECRET_PATH}:ro"
    )
  fi

  if [[ -t 0 ]] && [[ -t 1 ]]; then
    PODMAN_RUN_ARGS+=(--tty)
  fi

  append_podman_host_docker
  if [[ "$PROFILE_GPU" == "all" ]]; then
    PODMAN_RUN_ARGS+=(--device nvidia.com/gpu=all)
  fi
  if [[ -n "${PROFILE_RUNTIME_OPTS[0]+set}" ]]; then
    RUNTIME_OPTS=(
      "${PROFILE_RUNTIME_OPTS[@]}"
      ${RUNTIME_OPTS[@]+"${RUNTIME_OPTS[@]}"}
    )
  fi
  append_podman_runtime_options

  PODMAN_RUN_ARGS+=("$(podman_runtime_image_name)")

  if [[ "${#RUNTIME_ARGS[@]}" -gt 0 ]]; then
    PODMAN_RUN_ARGS+=("${RUNTIME_ARGS[@]}")
  fi
}

# Run the whole podman path: build when asked, then start the Capsule.
run_podman_backend() {
  local mise_version=""
  local exit_code=0

  configure_nested_podman_workdir
  PODMAN_CONTAINER_NAME="$(podman_container_name)"
  configure_dns
  configure_podman_secret
  trap cleanup_runtime_state EXIT INT TERM

  # A Capsule on the inner volume would refuse this one only after the
  # build, so refuse before spending the time; the lock comes before run.
  if [[ "$BUILD_ONLY" -ne 1 && "$BUILD_MODE" != "none" ]]; then
    refuse_used_podman_inner_volume
  fi
  if [[ "$BUILD_MODE" == "all" ]]; then
    mise_version="$(fetch_mise_version)"
    run_image_build podman "$mise_version"
  fi
  if [[ "$BUILD_MODE" == "all" || "$BUILD_MODE" == "custom" ]]; then
    run_profile_build podman "$(podman_image_name)"
  fi

  if [[ "$BUILD_ONLY" -eq 1 ]]; then
    cleanup_runtime_state
    return
  fi

  require_podman_image
  build_podman_run_args
  claim_podman_inner_volume
  podman "${PODMAN_RUN_ARGS[@]}" 8>&- || exit_code=$?

  cleanup_runtime_state
  return "$exit_code"
}

# Fail early when the local image was never built, because Apple container
# would otherwise try to pull the tag from docker.io.
require_apple_image() {
  local image=""

  [[ -z "${CAPSULE_IMAGE:-}" ]] || return 0
  image="$(podman_image_name)"
  if ! container image inspect "$image" >/dev/null 2>&1; then
    die "image ${image} is not built; run: capsule build --runtime apple"
  fi
}

# Create the home volume up front. "container run" would create it too, but
# then prints a notice into the Capsule's output on first use.
ensure_apple_home_volume() {
  local volume="$1"

  if container volume inspect "$volume" >/dev/null 2>&1; then
    return
  fi
  if ! container volume create "$volume" >/dev/null; then
    die "cannot create container volume: $volume"
  fi
}

# Translate backend-neutral runtime options into container flags.
append_apple_runtime_options() {
  local index=0
  local option=""
  local value=""

  while [[ "$index" -lt "${#RUNTIME_OPTS[@]}" ]]; do
    option="${RUNTIME_OPTS[$index]}"
    value="${RUNTIME_OPTS[$((index + 1))]}"
    index=$((index + 2))

    case "$option" in
      --publish) APPLE_RUN_ARGS+=(--publish "$value") ;;
      --volume) APPLE_RUN_ARGS+=(--volume "$value") ;;
      --env) APPLE_RUN_ARGS+=(--env "$value") ;;
      --env-file) APPLE_RUN_ARGS+=(--env-file "$value") ;;
      *) die "unsupported runtime option for apple: $option" ;;
    esac
  done
}

# Assemble the "container run" invocation for this run.
#
# The VM starts the image as root, so the entrypoint's root path matches the
# account to the host user and drops privileges, as on Docker. Bind mounts
# write as the host user but show every file as root-owned, which git would
# otherwise refuse as dubious ownership. The Capsule has no engine of its
# own, so "docker" inside fails at once instead of at the first container.
build_apple_run_args() {
  local home_volume="$1"

  APPLE_RUN_ARGS=(
    run --rm --interactive
    --name "$(podman_container_name 63)"
    --workdir "$CAPSULE_CONTAINER_WORKDIR"
    --volume "${CAPSULE_HOST_WORKDIR}:${CAPSULE_CONTAINER_WORKDIR}"
    --volume "${home_volume}:/home/user"
    --memory "${CAPSULE_MEMORY:-$DEFAULT_APPLE_MEMORY}"
    ${DNS_ARGS[@]+"${DNS_ARGS[@]}"}
    --env "CAPSULE_UID=${CAPSULE_UID}"
    --env "CAPSULE_GID=${CAPSULE_GID}"
    --env "CAPSULE_HOST_WORKDIR=${CAPSULE_HOST_WORKDIR}"
    --env CAPSULE_INNER_ENGINE=none
    --env CAPSULE_REQUIRE_HOST_DOCKER=1
    --env GIT_CONFIG_COUNT=1
    --env GIT_CONFIG_KEY_0=safe.directory
    --env 'GIT_CONFIG_VALUE_0=*'
  )

  if [[ -n "${CAPSULE_CPUS:-}" ]]; then
    APPLE_RUN_ARGS+=(--cpus "$CAPSULE_CPUS")
  fi

  if [[ -n "$PODMAN_SECRET_FILE" ]]; then
    APPLE_RUN_ARGS+=(
      --volume "${PODMAN_SECRET_FILE}:${CAPSULE_SECRET_PATH}:ro"
    )
  fi

  if [[ -t 0 ]] && [[ -t 1 ]]; then
    APPLE_RUN_ARGS+=(--tty)
  fi
  # Image and VM progress lines would otherwise land in piped output.
  if [[ ! -t 1 ]]; then
    APPLE_RUN_ARGS+=(--progress none)
  fi

  if [[ -n "${PROFILE_RUNTIME_OPTS[0]+set}" ]]; then
    RUNTIME_OPTS=(
      "${PROFILE_RUNTIME_OPTS[@]}"
      ${RUNTIME_OPTS[@]+"${RUNTIME_OPTS[@]}"}
    )
  fi
  append_apple_runtime_options

  APPLE_RUN_ARGS+=("$(podman_image_name)")

  if [[ "${#RUNTIME_ARGS[@]}" -gt 0 ]]; then
    APPLE_RUN_ARGS+=("${RUNTIME_ARGS[@]}")
  fi
}

# Collect the --dns flags apple and podman builds and runs share.
configure_dns() {
  local servers=""
  local server=""

  DNS_ARGS=()
  if ! servers="$(capsule_dns_servers)"; then
    die "CAPSULE_DNS must list IP addresses or none: ${CAPSULE_DNS}"
  fi
  for server in $servers; do
    DNS_ARGS+=(--dns "$server")
  done
}

# Run the whole Apple container path: build when asked, then start the
# Capsule. Profile images are never built, since resolution rejects the
# Dockerfile fragments that would need them.
run_apple_backend() {
  local mise_version=""
  local exit_code=0
  local home_volume="${CAPSULE_HOME_VOLUME:-$DEFAULT_PODMAN_HOME_VOLUME}"

  configure_dns
  configure_podman_secret
  trap cleanup_runtime_state EXIT INT TERM

  if [[ "$BUILD_MODE" == "all" ]]; then
    mise_version="$(fetch_mise_version)"
    run_image_build container "$mise_version"
  fi

  if [[ "$BUILD_ONLY" -eq 1 ]]; then
    cleanup_runtime_state
    return
  fi

  require_apple_image
  ensure_apple_home_volume "$home_volume"
  build_apple_run_args "$home_volume"
  container "${APPLE_RUN_ARGS[@]}" || exit_code=$?

  cleanup_runtime_state
  return "$exit_code"
}

# Initialize base and merged docker compose command arrays.
initialize_compose_commands() {
  BASE_COMPOSE_CMD=(
    docker compose
    -f "$SCRIPT_DIR/compose.yml"
  )
  COMPOSE_CMD=(
    docker compose
    -f "$SCRIPT_DIR/compose.yml"
  )
  if [[ -n "${PROFILE_DIRS[0]+set}" ]]; then
    BASE_COMPOSE_CMD=(
      docker compose
      --project-name "$PROFILE_BASE_PROJECT_NAME"
      -f "$SCRIPT_DIR/compose.yml"
    )
    COMPOSE_CMD=(
      docker compose
      --project-name "$CAPSULE_COMPOSE_PROJECT_NAME"
      -f "$SCRIPT_DIR/compose.yml"
    )
  fi
  if [[ -n "${GITHUB_API_TOKEN:+set}" ]]; then
    BASE_COMPOSE_CMD+=(-f "$SCRIPT_DIR/compose.github-token.yml")
    COMPOSE_CMD+=(-f "$SCRIPT_DIR/compose.github-token.yml")
  fi
  if [[ -n "$BASE_IMAGE_OVERRIDE" ]]; then
    COMPOSE_CMD+=(-f "$BASE_IMAGE_OVERRIDE")
  fi
  if [[ -n "$CAPSULE_CUSTOM_COMPOSE" ]]; then
    COMPOSE_CMD+=(-f "$CAPSULE_CUSTOM_COMPOSE")
  fi
  if [[ -n "$PROFILE_COMPOSE_OVERRIDE" ]]; then
    COMPOSE_CMD+=( -f "$PROFILE_COMPOSE_OVERRIDE" )
  fi
  if [[ "$PROFILE_GPU" == "all" ]]; then
    COMPOSE_CMD+=( -f "$SCRIPT_DIR/docker/compose-nvidia.yml" )
  fi
}

# Fetch the current mise release used by image builds.
fetch_mise_version() {
  local mise_version=""

  if ! mise_version="$(curl -fsSL https://mise.en.dev/VERSION)"; then
    die 'failed to fetch MISE_VERSION'
  fi

  if [[ -z "$mise_version" ]]; then
    die 'fetched empty MISE_VERSION'
  fi

  printf '%s\n' "$mise_version"
}

# Run "docker compose build" with the common MISE_VERSION build arg.
run_compose_build() {
  local mise_version="$1"
  local build_no_cache_args=()
  shift

  if [[ "$NO_CACHE" -eq 1 ]]; then
    build_no_cache_args=(--no-cache)
  fi

  "$@" build \
    ${build_no_cache_args[@]+"${build_no_cache_args[@]}"} \
    --build-arg "MISE_VERSION=${mise_version}" cli
}

# Atomically publish an OCI layout; concurrent exporters may reuse the winner.
export_local_base_image() (
  local image_id="$1"
  local destination="$2"
  local temporary=""

  temporary="$(mktemp -d "${destination%/*}/.export.XXXXXX")"
  trap 'rm -rf -- "$temporary"' EXIT
  mkdir "$temporary/$image_id"
  podman save --format oci-dir \
    --output "$temporary/$image_id/layout" "$image_id"
  printf '%s\n' "$image_id" >"$temporary/$image_id/.complete"
  # BSD mv can lose a race between checking the target and renaming it.
  # Reuse a completed winner for this image, but preserve real move errors.
  if ! mv -n "$temporary/$image_id" "${destination%/*}/" \
    2>"$temporary/publish-error"; then
    if [[ -f "$destination/.complete" ]] && \
      [[ "$(cat "$destination/.complete")" == "$image_id" ]]; then
      return 0
    fi
    cat "$temporary/publish-error" >&2
    return 1
  fi
)

# Make the private Podman image available to the separate BuildKit worker.
# Normal Docker installations never enter this path or invoke Podman.
prepare_local_base_context() {
  local image=""
  local image_id=""
  local cache_root="$CAPSULE_INNER_DIR/build-contexts"
  local cache_dir=""
  local digest=""
  local context_spec=""
  local override_tmp=""
  local single_quote="'"
  local doubled_quote="''"

  [[ "$DOCKER_TARGET_SCOPE:$DOCKER_TARGET_ENGINE" == local:podman ]] || \
    return 0
  image="$(docker_base_image_name)"
  if ! image_id="$(docker image inspect --format '{{.Id}}' "$image" \
    2>/dev/null)"; then
    die "base image $image is not built; run: capsule build --runtime docker"
  fi
  image_id="${image_id#sha256:}"
  [[ "$image_id" =~ ^[0-9a-f]{64}$ ]] || die 'invalid base image identity'
  cache_dir="$cache_root/$image_id"
  mkdir -p "$cache_root"
  chmod 700 "$cache_root"
  if [[ ! -e "$cache_dir" ]]; then
    printf 'capsule: exporting base image context for %s\n' "$image" >&2
    export_local_base_image "$image_id" "$cache_dir"
  else
    printf 'capsule: reusing base image context for %s\n' "$image" >&2
  fi
  if [[ ! -f "$cache_dir/.complete" ]] || \
    [[ "$(cat "$cache_dir/.complete")" != "$image_id" ]]; then
    die "incomplete base image cache: $cache_dir; clear it when builds stop"
  fi
  if ! digest="$(jq -er '.manifests[0].digest | strings |
    select(test("^sha256:[0-9a-f]{64}$"))' \
    "$cache_dir/layout/index.json")"; then
    die "invalid base image cache: $cache_dir; clear it when builds stop"
  fi
  BASE_IMAGE_CONTEXT="oci-layout://${cache_dir}/layout@${digest}"

  [[ -n "$CAPSULE_CUSTOM_COMPOSE" ]] || return 0
  BASE_IMAGE_OVERRIDE="$cache_dir/compose-$(path_token "$image").yml"
  # Match Buildx's context-name normalization; Bake keeps keys verbatim.
  context_spec="${image%:latest}=$BASE_IMAGE_CONTEXT"
  # Escape Compose interpolation and YAML single quotes in generated paths.
  context_spec="${context_spec//\$/\$\$}"
  context_spec="${context_spec//$single_quote/$doubled_quote}"
  override_tmp="$(mktemp "$cache_dir/.compose.XXXXXX")"
  {
    printf '%s\n' 'services:' '  cli:' '    build:'
    printf '%s\n' '      additional_contexts:'
    printf "        - '%s'\n" "$context_spec"
  } >"$override_tmp"
  mv -f "$override_tmp" "$BASE_IMAGE_OVERRIDE"
  initialize_compose_commands
}

# Execute the build steps requested by --build or --build-custom.
run_requested_builds() {
  local mise_version="$1"

  if [[ "$BUILD_MODE" == "all" ]]; then
    run_compose_build "$mise_version" "${BASE_COMPOSE_CMD[@]}"
    if [[ -n "$CAPSULE_CUSTOM_COMPOSE" || "$PROFILE_HAS_FRAGMENT" -eq 1 ]]; then
      prepare_local_base_context
    fi
    if [[ -n "$CAPSULE_CUSTOM_COMPOSE" ]]; then
      run_compose_build "$mise_version" "${COMPOSE_CMD[@]}"
    elif [[ "$PROFILE_HAS_FRAGMENT" -eq 1 ]]; then
      run_profile_build docker "$(docker_base_image_name)"
    fi
  fi

  if [[ "$BUILD_MODE" == "custom" ]]; then
    prepare_local_base_context
    if [[ -n "$CAPSULE_CUSTOM_COMPOSE" ]]; then
      run_compose_build "$mise_version" "${COMPOSE_CMD[@]}"
    else
      run_profile_build docker "$(docker_base_image_name)"
    fi
  fi
}

# Print the command that builds the selected Docker profile image.
docker_profile_build_command() {
  local command="capsule build"
  local profile_dir=""
  local quoted=""

  for profile_dir in ${PROFILE_DIRS[@]+"${PROFILE_DIRS[@]}"}; do
    printf -v quoted '%q' "$profile_dir"
    command="$command --profile $quoted"
  done
  command="$command --runtime docker"
  if [[ -n "$REMOTE_HOST" ]]; then
    printf -v quoted '%q' "$REMOTE_HOST"
    command="$command --remote $quoted"
  fi
  printf '%s\n' "$command"
}

# Refuse to let Compose fall back to the base image for a profile runtime.
require_docker_profile_image() {
  local inspect_error=""

  [[ "$PROFILE_HAS_FRAGMENT" -eq 1 ]] || return 0

  if inspect_error="$(
    docker image inspect "$PROFILE_IMAGE" 2>&1 >/dev/null
  )"; then
    return
  fi

  if [[ "$inspect_error" == *"No such image"* ]]; then
    die "profile image ${PROFILE_IMAGE} is not built; run:" \
      "$(docker_profile_build_command)"
  fi

  die "unable to inspect profile image ${PROFILE_IMAGE}:" "$inspect_error"
}

# Run the runtime container and remove per-run files after it exits.
run_capsule_runtime() {
  local exit_code=0
  local runtime_command=()
  local runtime_pid=""

  runtime_command=(
    "${COMPOSE_CMD[@]}" run --rm
    ${PROFILE_RUNTIME_OPTS[@]+"${PROFILE_RUNTIME_OPTS[@]}"} \
    "${RUNTIME_OPTS[@]+${RUNTIME_OPTS[@]}}" \
    cli "${RUNTIME_ARGS[@]+${RUNTIME_ARGS[@]}}"
  )
  if [[ -z "$PROFILE_ENV_FILE" ]]; then
    exec "${runtime_command[@]}"
  fi

  (
    trap - INT TERM
    exec "${runtime_command[@]}"
  ) <&0 &
  runtime_pid=$!
  trap 'kill -INT "$runtime_pid" 2>/dev/null || true' INT
  trap 'kill -TERM "$runtime_pid" 2>/dev/null || true' TERM
  while true; do
    if wait "$runtime_pid"; then
      exit_code=0
      break
    else
      exit_code=$?
    fi
    if ! kill -0 "$runtime_pid" 2>/dev/null; then
      break
    fi
  done
  trap - INT TERM
  cleanup_runtime_state
  return "$exit_code"
}

main() {
  local mise_version=""

  initialize_runtime_state
  apply_build_option_env
  apply_profile_env
  if [[ "$BUILD_ONLY" -ne 1 ]]; then
    apply_run_option_env
    append_runtime_option_env
  fi
  parse_args "$@"
  apply_remote_env

  if [[ "$BUILD_ONLY" -eq 1 ]] && [[ "$BUILD_MODE" == "none" ]]; then
    set_build_mode "all" "build command"
  fi
  validate_operation

  initialize_workdir_state
  initialize_user_ids
  initialize_capsule_paths
  configure_profiles
  apply_profile_namespace
  configure_custom_compose
  validate_build_mode
  resolve_runtime_backend
  if [[ -n "$INNER_WORKSPACE" && "$RUNTIME_BACKEND" != "podman" ]]; then
    warn "--workspace only selects a podman store; ignoring it on the" \
      "${RUNTIME_BACKEND} backend"
  fi
  if [[ "$RUNTIME_BACKEND" == "docker" ]]; then
    configure_docker_target
    warn_docker_host_override
  fi
  if [[ "$BUILD_ONLY" -ne 1 ]]; then
    initialize_capsule_config
  fi
  configure_target_mode

  if [[ "$RUNTIME_BACKEND" == "podman" ]]; then
    # Consumed by generate_profile_build_files from the sourced profile module.
    # shellcheck disable=SC2034
    PROFILE_BASE_IMAGE="$(podman_image_name)"
  fi
  generate_profile_build_files
  if [[ "$BUILD_ONLY" -ne 1 ]]; then
    configure_profile_runtime
  fi

  if [[ "$BUILD_ONLY" -ne 1 ]] && [[ "$PRIVATE_HOME" -eq 1 ]]; then
    configure_private_home
  fi

  if [[ "$RUNTIME_BACKEND" == "podman" ]]; then
    run_podman_backend
    return
  fi
  if [[ "$RUNTIME_BACKEND" == "apple" ]]; then
    run_apple_backend
    return
  fi

  start_docker_target
  configure_docker_gid
  initialize_compose_commands

  if [[ "$BUILD_MODE" != "none" ]]; then
    if [[ "$BUILD_MODE" == "all" || -n "$CAPSULE_CUSTOM_COMPOSE" ]]; then
      mise_version="$(fetch_mise_version)"
    fi
    run_requested_builds "$mise_version"
  fi

  if [[ "$BUILD_ONLY" -eq 1 ]]; then
    return
  fi

  require_docker_profile_image
  run_capsule_runtime
}
