#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "Usage: $0 /path/to/pmaports" >&2
  exit 1
fi

PMAPORTS_DIR="$(cd "$1" && pwd)"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [ ! -f "$PMAPORTS_DIR/pmaports.cfg" ]; then
  echo "Error: '$PMAPORTS_DIR' does not look like a pmaports checkout (missing pmaports.cfg)" >&2
  exit 1
fi

mkdir -p "$PMAPORTS_DIR/device/downstream"
for pkg in device-motorola-cuscoi firmware-motorola-cuscoi linux-motorola-cuscoi; do
  rm -rf "$PMAPORTS_DIR/device/downstream/$pkg"
  cp -a "$REPO_ROOT/device/downstream/$pkg" "$PMAPORTS_DIR/device/downstream/$pkg"
  echo "Installed device/downstream/$pkg into $PMAPORTS_DIR"
done
