#!/usr/bin/env bash
# Run static, synthetic and localhost proxy tests without touching real guests.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_SANDBOX=$(mktemp -d)
trap 'rm -rf "$TEST_SANDBOX"' EXIT
printf '#!/bin/sh\nexit 1\n' > "$TEST_SANDBOX/container"
chmod +x "$TEST_SANDBOX/container"
export PATH="$TEST_SANDBOX:$PATH"
export AI_VAULT_VOL="$TEST_SANDBOX/absent-vault"
export AI_VAULT_LIMA="$TEST_SANDBOX/unused-lima"
bash "$REPO_ROOT/tests/verify.sh"
