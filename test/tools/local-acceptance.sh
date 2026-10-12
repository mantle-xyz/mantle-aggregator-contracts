#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
TEMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEMP_ROOT"' EXIT
mkdir -p "$TEMP_ROOT/tools/deploy" "$TEMP_ROOT/test/tools" "$TEMP_ROOT/bin"
cp "$REPO_ROOT/tools/verify-local.sh" "$TEMP_ROOT/tools/verify-local.sh"
cp "$REPO_ROOT/tools/deploy/config.sh" "$TEMP_ROOT/tools/deploy/config.sh"
for file in build-release-artifacts check-contract-sizes check-dependency-locks check-storage-layout check-interface-abi; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$TEMP_ROOT/tools/$file.sh"
done
for file in script-broadcast release-artifacts contract-sizes dependency-locks storage-layout interface-abi deployment-config local-acceptance; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$TEMP_ROOT/test/tools/$file.sh"
done
cat >"$TEMP_ROOT/bin/forge" <<'FORGE'
#!/usr/bin/env bash
set -euo pipefail
for name in FOUNDRY_ETH_RPC_URL FOUNDRY_PROFILE FOUNDRY_MATCH_TEST FOUNDRY_FFI ETH_RPC_URL foundry_optimizer_runs DEPLOYER_PRIVATE_KEY BROADCAST_SENDER CONTRACT_SIZE_ARTIFACT_ROOT CONTRACT_SIZE_SKIP_BUILD INTERFACE_ABI_SKIP_BUILD; do
  [[ -z "${!name+x}" ]] || { printf 'inherited override: %s\n' "$name" >&2; exit 1; }
done
[[ "${ADAPTER_FORK:-}" == 0 && "${RUN_EXTERNAL_WALLET_TEST:-}" == 0 ]]
printf '%s\n' "$*" >>"${ACCEPTANCE_TEST_LOG:?}"
FORGE
chmod +x "$TEMP_ROOT/bin/forge"
for tool in cast task yq jq git shellcheck; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$TEMP_ROOT/bin/$tool"
  chmod +x "$TEMP_ROOT/bin/$tool"
done
export ACCEPTANCE_TEST_LOG="$TEMP_ROOT/calls.log"
env PATH="$TEMP_ROOT/bin:$PATH" FOUNDRY_ETH_RPC_URL=https://rpc.invalid FOUNDRY_PROFILE=wrong \
  FOUNDRY_MATCH_TEST=NoTests FOUNDRY_FFI=true ETH_RPC_URL=https://rpc.invalid foundry_optimizer_runs=1 \
  CONTRACT_SIZE_ARTIFACT_ROOT=/wrong CONTRACT_SIZE_SKIP_BUILD=1 INTERFACE_ABI_SKIP_BUILD=1 \
  DEPLOYER_PRIVATE_KEY=invalid BROADCAST_SENDER=stale ADAPTER_FORK=1 RUN_EXTERNAL_WALLET_TEST=1 \
  bash "$TEMP_ROOT/tools/verify-local.sh" >/dev/null
[[ "$(cat "$ACCEPTANCE_TEST_LOG")" == "$(printf '%s\n' 'fmt --check' 'test --offline --threads 1 --no-match-path test/adapter/MantleFork.t.sol')" ]]
: >"$ACCEPTANCE_TEST_LOG"
printf 'ADAPTER_FORK=1\nRUN_EXTERNAL_WALLET_TEST=1\n' >"$TEMP_ROOT/.env"
env PATH="$TEMP_ROOT/bin:$PATH" bash "$TEMP_ROOT/tools/verify-local.sh" >/dev/null
[[ -s "$ACCEPTANCE_TEST_LOG" ]]
: >"$ACCEPTANCE_TEST_LOG"
printf 'FOUNDRY_ETH_RPC_URL=https://rpc.invalid\n' >"$TEMP_ROOT/.env"
if env PATH="$TEMP_ROOT/bin:$PATH" bash "$TEMP_ROOT/tools/verify-local.sh" >/dev/null 2>&1; then
  printf 'local-acceptance: unsafe .env was accepted\n' >&2; exit 1
fi
[[ ! -s "$ACCEPTANCE_TEST_LOG" ]]
printf 'local-acceptance: PASS\n'
