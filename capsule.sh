#!/usr/bin/env bash
set -euo pipefail

# Follow symlinks so a linked wrapper still finds bin/capsule beside it.
script_path="${BASH_SOURCE[0]}"
while [[ -L "$script_path" ]]; do
  script_dir="$(CDPATH='' cd -- "$(dirname -- "$script_path")" && pwd -P)"
  script_path="$(readlink "$script_path")"
  [[ "$script_path" == /* ]] || script_path="$script_dir/$script_path"
done
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$script_path")" && pwd -P)"
if [[ "${1-}" == "-h" || "${1-}" == "--help" ]]; then
  exec "$SCRIPT_DIR/bin/capsule" run "$@"
fi
exec "$SCRIPT_DIR/bin/capsule" "$@"
