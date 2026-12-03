#!/usr/bin/env bash
#
# install.sh — run every plugin's own installer.
#
# Each plugin folder is self-contained and has its own install.sh. This script
# does nothing but run them all. To install or remove a single plugin, run that
# plugin's installer directly:
#
#   cd plugins/fleet && ./install.sh
#   cd plugins/fleet && ./install.sh --uninstall
#
# Arguments are passed straight through to every installer, so they have to be
# ones every plugin understands: --dry-run and --uninstall.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

for installer in plugins/*/install.sh; do
  bash "$installer" "$@"
done
