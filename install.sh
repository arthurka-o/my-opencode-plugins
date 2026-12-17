#!/usr/bin/env bash
#
# install.sh — run every plugin's own installer.
#
# Each plugin folder is self-contained and has its own install.sh. This script
# does nothing but run them all. To install a single plugin, run that plugin's
# installer directly:
#
#   cd plugins/anonymous-search && ./install.sh
#   cd plugins/anonymous-search && ./install.sh --dry-run
#
# Each installer does the deterministic part only and prints the path of the
# skill that finishes the job.
#
# Only --dry-run is passed through, because it is the one flag every installer
# understands. There is no --uninstall: see "Removing it" in each plugin's
# README.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

for arg in "$@"; do
  case "$arg" in
    --dry-run) ;;
    --uninstall)
      echo "there is no --uninstall; see \"Removing it\" in each plugin's README" >&2
      exit 2
      ;;
    *)
      echo "unknown option: $arg (only --dry-run is passed through)" >&2
      exit 2
      ;;
  esac
done

for installer in plugins/*/install.sh; do
  bash "$installer" "$@"
done
