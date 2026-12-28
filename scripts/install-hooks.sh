#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

chmod +x scripts/*.sh scripts/hooks/*
git config core.hooksPath scripts/hooks
echo "✅ 已启用 Git Hooks: core.hooksPath = $(git config --get core.hooksPath)"
