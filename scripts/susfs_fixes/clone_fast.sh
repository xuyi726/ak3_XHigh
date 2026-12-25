#!/usr/bin/env bash
set -euo pipefail
pin=$(bash "$GITHUB_WORKSPACE/scripts/susfs_fixes/ref.sh" "$1" "$(git -C KernelSU rev-parse HEAD)" "$2")
url=https://gitlab.com/simonpunk/susfs4ksu.git
if [[ -n "$pin" ]]; then
  git init -q susfs4ksu
  git -C susfs4ksu fetch --depth=1 "$url" "$pin"
  git -C susfs4ksu checkout -q --detach "$pin"
else
  git clone --depth=1 --branch "$2" "$url" susfs4ksu
fi
echo "SUSFS 实际提交 $(git -C susfs4ksu rev-parse HEAD)"
