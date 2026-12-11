#!/usr/bin/env bash
#-------------------------------------------------------------------------------
# Copyright (C) 2026- Cursor Insight
#
# SPDX-License-Identifier: Apache-2.0
#-------------------------------------------------------------------------------
# Run all lint checks.
#-------------------------------------------------------------------------------

set -euo pipefail

ROOT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)"
readonly CAPSULE_CONTAINER_WORKDIR="/home/workspace"
cd "$ROOT_DIR"

shopt -s nullglob

dclint_files=(
  compose*.y*ml
  docker/compose*.y*ml
  tests/fixtures/*/compose.y*ml
)
hadolint_files=(
  Dockerfile
  tests/fixtures/*/Dockerfile
)
shellcheck_files=(
  *.sh
  bin/*
  docker/*.sh
  lib/capsule/*.sh
  libexec/capsule/*
  tests/*.sh
  tests/lib/*.sh
  tests/fixtures/*/*.sh
)

# CI pins the same ShellCheck release (.github/workflows/ci.yml); bump both
# together. Each release adds warnings, so another version can pass here
# and fail there.
readonly SHELLCHECK_VERSION="0.12.0"
readonly SHELLCHECK_IMAGE="koalaman/shellcheck:v${SHELLCHECK_VERSION}"

# Tools already reported as not the pinned version, space-separated.
version_warned=" "

# shellcheck disable=SC1091
source "$ROOT_DIR/tests/lib/harness.sh"

resolve_docker_mount_root() {
  local root_dir="$1"
  local container_workdir="${CAPSULE_WORKDIR:-$CAPSULE_CONTAINER_WORKDIR}"
  local host_workdir="${CAPSULE_HOST_WORKDIR:-}"

  if [[ -z "$host_workdir" ]]; then
    printf '%s\n' "$root_dir"
    return
  fi

  if [[ "$root_dir" == "$container_workdir" ]]; then
    printf '%s\n' "$host_workdir"
    return
  fi

  if [[ "$root_dir" == "$container_workdir"/* ]]; then
    printf '%s%s\n' \
      "$host_workdir" \
      "${root_dir#"$container_workdir"}"
    return
  fi

  printf '%s\n' "$root_dir"
}

run_docker_linter() {
  local image="$1"
  local entrypoint="$2"  # leave "" to use the image default
  local category="$3"
  shift 3
  local files=("$@")
  local docker_mount_root=""
  local output=""

  local ep_args=()
  if [[ -n "$entrypoint" ]]; then
    ep_args=(--entrypoint "$entrypoint")
  fi

  local abs_files=()
  local f
  for f in "${files[@]}"; do
    abs_files+=("/mnt/$f")
  done

  docker_mount_root="$(resolve_docker_mount_root "$ROOT_DIR")"
  if output="$(
    docker run --rm \
      -v "$docker_mount_root:/mnt" \
      ${ep_args[@]+"${ep_args[@]}"} \
      "$image" \
      "${abs_files[@]}" 2>&1
  )"; then
    pass
    return 0
  fi

  fail "$category checks failed with $image."
  if [[ -n "$output" ]]; then
    printf '%s\n' "$output" >&2
  fi
  return 1
}

# Return success when a tool is installed and can actually run. A mise shim
# sits on PATH for every tool mise knows about, whether or not a version is
# installed, so "command -v" alone would report a linter that errors out the
# moment it is called.
tool_is_usable() {
  local tool="$1"

  command -v "$tool" >/dev/null 2>&1 \
    && "$tool" --version >/dev/null 2>&1
}

# Succeed when no version is wanted or the tool reports it. Only shellcheck
# is pinned, and it prints "version: X.Y.Z" on a line of its own. Builtins
# only, as check_all.sh may run with a minimal PATH.
tool_has_version() {
  local tool="$1"
  local version="$2"
  local output=""
  local nl=$'\n'

  [[ -n "$version" ]] || return 0
  output="$("$tool" --version 2>/dev/null)" || return 1
  [[ "$nl$output$nl" == *"${nl}version: $version$nl"* ]]
}

run_local_linter() {
  local tool="$1"
  shift
  local output=""

  if output="$("$tool" "$@" 2>&1)"; then
    pass
    return 0
  fi
  fail "$tool checks failed."
  if [[ -n "$output" ]]; then
    printf '%s\n' "$output" >&2
  fi
  return 1
}

run_linter() {
  local tool="$1"
  local version="$2"  # the version CI pins; "" accepts any
  local docker_image="$3"
  local docker_ep="$4"  # entrypoint override; "" for image default
  local category="$5"
  shift 5
  local files=("$@")

  if [[ "${#files[@]}" -eq 0 ]]; then
    skip "no $category files; skipping $tool"
    return 0
  fi

  if tool_is_usable "$tool" && tool_has_version "$tool" "$version"; then
    run_local_linter "$tool" "${files[@]}"
    return
  fi

  if [[ -n "$docker_image" ]] \
       && command -v docker >/dev/null 2>&1; then
    run_docker_linter \
      "$docker_image" "$docker_ep" "$category" "${files[@]}"
    return
  fi

  # Without Docker, another version still catches most problems, so run it
  # and say once that CI may report more.
  if tool_is_usable "$tool"; then
    if [[ "$version_warned" != *" $tool "* ]]; then
      version_warned+="$tool "
      printf '\nWARN: %s is not version %s, which CI runs; %s\n' \
        "$tool" "$version" 'it may pass what CI rejects' >&2
    fi
    run_local_linter "$tool" "${files[@]}"
    return
  fi

  skip "$tool unavailable; skipping $category lint"
  return 0
}

status=0
run_linter dclint "" zavoloklom/dclint "" \
  Compose "${dclint_files[@]}" || status=1
run_linter hadolint "" hadolint/hadolint /bin/hadolint \
  Dockerfile "${hadolint_files[@]}" || status=1
for shellcheck_file in "${shellcheck_files[@]}"; do
  run_linter shellcheck "$SHELLCHECK_VERSION" "$SHELLCHECK_IMAGE" "" \
    shell "$shellcheck_file" || status=1
done

harness_summary || status=1

exit "$status"
