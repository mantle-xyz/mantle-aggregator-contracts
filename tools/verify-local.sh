#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$REPO_ROOT"
# Use the same compiler/RPC/signer isolation as deployment tasks. --offline only controls
# compiler downloads; inherited fork URLs or a local .env must not change acceptance tests.
# shellcheck source=tools/deploy/config.sh
source "$REPO_ROOT/tools/deploy/config.sh"
_clear_tool_control_environment
_clear_profile_script_environment
_reject_dotenv_overrides "$REPO_ROOT"
for tool in forge cast task yq jq git shellcheck; do
  command -v "$tool" >/dev/null || { printf 'Missing required tool: %s\n' "$tool" >&2; exit 1; }
done
# This acceptance entry point never enables RPC-backed fork tests or real broadcasting.
# Wallet-mode regressions run in their own processes below.
# Export zero so Forge cannot restore an opt-in from .env after an unset.
export ADAPTER_FORK=0 RUN_EXTERNAL_WALLET_TEST=0
unset CONTRACT_SIZE_ARTIFACT_ROOT CONTRACT_SIZE_SKIP_BUILD INTERFACE_ABI_SKIP_BUILD
forge fmt --check
shellcheck tools/*.sh tools/deploy/*.sh test/tools/*.sh
forge test --offline --threads 1 --no-match-path test/adapter/MantleFork.t.sol
bash test/tools/script-broadcast.sh
bash tools/build-release-artifacts.sh
# These two gates consume the fresh AST-bearing production build above. Run them before
# storage inspection, which may rebuild artifacts with a different output selection.
CONTRACT_SIZE_SKIP_BUILD=1 bash tools/check-contract-sizes.sh
INTERFACE_ABI_SKIP_BUILD=1 bash tools/check-interface-abi.sh
bash tools/check-dependency-locks.sh
bash tools/check-storage-layout.sh
for suite in release-artifacts contract-sizes dependency-locks storage-layout interface-abi deployment-config local-acceptance; do
  bash "test/tools/$suite.sh"
done
printf 'Local acceptance checks passed. No network deployment or fork test was performed.\n'
