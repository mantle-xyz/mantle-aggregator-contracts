#!/usr/bin/env bash

deploy_config_error() {
  printf 'deployment config error: %s\n' "$1" >&2
  return 1
}

# Foundry and Dapptools read FOUNDRY_*, DAPP_* and ETH_* from the environment, so an inherited value
# could silently change the compiler, the RPC or the signer. Foundry matches its prefixes in any
# letter case (foundry_evm_version changes the build exactly like FOUNDRY_EVM_VERSION), so they are
# matched case-insensitively here.
_tool_control_name() {
  case "$1" in
    [Ff][Oo][Uu][Nn][Dd][Rr][Yy]_*|[Dd][Aa][Pp][Pp]_*|[Ee][Tt][Hh]_*) return 0 ;;
    AWS_KMS_KEY_ID|AWS_KMS_KEY_IDS) return 0 ;;
  esac
  return 1
}

# Names come from `compgen -e` rather than parsed `env` output, which a multi-line value can forge.
_clear_tool_control_environment() {
  local name names
  names="$(compgen -e)" || return 1
  while IFS= read -r name; do
    if _tool_control_name "$name"; then unset "$name"; fi
  done <<<"$names"
}

# Every script input a profile may export, plus the runner-owned broadcast selection and legacy-mode
# signing keys. test_every_profile_env_key_is_scrubbed requires every envs key of every committed
# profile to be listed here.
_profile_script_name() {
  case "$1" in
    GOVERNANCE_DELAY_SECONDS|GOVERNANCE_MANIFEST|GOVERNANCE_DEPLOYMENT_TX|GOVERNANCE_RPC_EVIDENCE_FILE|FEE_BPS|FEE_POLICY_*|SMOKE_FILE) return 0 ;;
    MANTLE_AGGREGATOR|GOVERNANCE_MULTISIG|OPERATOR_MULTISIG|GUARDIAN|WRAPPED_NATIVE|FEE_RECIPIENT|TIMELOCK) return 0 ;;
    # Per-source factories match by suffix, so ADAPTER_FORK, which opts into the fork tests, stays usable.
    ADAPTER_REGISTRY|ADAPTER_REGISTRY_GUARDIAN|ADAPTER_*_FACTORY|ADAPTER_*_VENUE|ROUTER_*) return 0 ;;
    REGISTRY_MANIFEST|ADAPTERS_MANIFEST|BOOTSTRAP_CHECK_FILE|BOOTSTRAP_VERIFY_FILE|BOOTSTRAP_EXECUTION_TX|BOOTSTRAP_RPC_EVIDENCE_FILE) return 0 ;;
    ADAPTER_*_QUOTE_GAS|ADAPTER_*_REVISION) return 0 ;;
    ENGINE_MANIFEST|ENGINE_SWITCH_*|ADAPTER_REGISTRATION_*) return 0 ;;
    BROADCAST_MODE|BROADCAST_SENDER) return 0 ;;
    # Legacy-mode keys such as DEPLOYER_PRIVATE_KEY. Task runs always sign in EXTERNAL mode, so no
    # inherited key, for the current role set or a future one, ever reaches Forge.
    *_PRIVATE_KEY) return 0 ;;
  esac
  return 1
}

# Unsets every profile script input, so a value set for one network or profile can never survive
# into a run against another.
_clear_profile_script_environment() {
  local name names
  names="$(compgen -e)" || return 1
  while IFS= read -r name; do
    if _profile_script_name "$name"; then unset "$name"; fi
  done <<<"$names"
}

# Forge loads <project root>/.env automatically and keeps every variable it finds there that is not
# already set, so a .env could hand back a name the caller just scrubbed: a FOUNDRY_* setting could
# change the compiled bytecode, a *_PRIVATE_KEY or BROADCAST_* value the signer. The project keeps
# no settings in a .env, so any entry at that path fails the run: a file of any content, a
# directory, or a symlink, even a dangling one. Nothing is read, so no encoding detail such as a
# byte-order mark or CRLF line endings can change the outcome. Every caller runs this check before
# its first Forge call.
_reject_project_dotenv() {
  local dotenv="$1/.env"
  [[ ! -e "$dotenv" && ! -L "$dotenv" ]] \
    || deploy_config_error "found $dotenv; this project does not use a .env, and Forge would load it automatically.
  Deployment inputs belong in deploy-config/<NETWORK>/<PROFILE>.yaml, with operator-local values in a
  git-ignored local-<name>.yaml profile, and the deployment RPC endpoint in DEPLOY_RPC_URL. Export any
  other tool setting, such as an explorer API key, in the shell instead, then remove the .env." \
    || return 1
}

_safe_segment() {
  case "$1" in
    ''|.|..|*/*) return 1 ;;
  esac
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]
}

resolve_config_yaml() {
  local root_dir="$1"
  local network="$2"
  local profile="$3"
  _safe_segment "$network" || deploy_config_error "NETWORK must be one safe path segment" || return 1
  _safe_segment "$profile" || deploy_config_error "PROFILE must be one safe path segment" || return 1

  local config_root="$root_dir/deploy-config"
  [[ -d "$config_root" ]] || deploy_config_error "deploy-config directory not found" || return 1
  [[ ! -L "$config_root/$network" ]] || deploy_config_error "network directory must not be a symlink" || return 1

  local physical_root
  physical_root="$(cd "$config_root" && pwd -P)" || return 1
  local network_dir="$config_root/$network"
  [[ -d "$network_dir" ]] || deploy_config_error "network profile directory not found" || return 1
  local physical_network
  physical_network="$(cd "$network_dir" && pwd -P)" || return 1
  case "$physical_network/" in
    "$physical_root"/*) ;;
    *) deploy_config_error "network profile escapes deploy-config" || return 1 ;;
  esac

  local candidate="$physical_network/$profile.yaml"
  [[ -f "$candidate" && ! -L "$candidate" ]] || deploy_config_error "profile file not found or is a symlink" || return 1
  printf '%s\n' "$candidate"
}

load_deploy_profile() {
  local config_yaml="$1"
  [[ -f "$config_yaml" && ! -L "$config_yaml" ]] || deploy_config_error "invalid profile file" || return 1

  # Captured before the profile value overwrites it: a profile must be able to omit the RPC
  # endpoint entirely so a bearer-token URL is never committed. A value in the profile still
  # wins; otherwise the endpoint is injected at runtime through DEPLOY_RPC_URL.
  local injected_rpc_url="${DEPLOY_RPC_URL:-}"
  DEPLOY_NETWORK_NAME="$(yq -r '.network.name // ""' "$config_yaml")" || return 1
  DEPLOY_CHAIN_ID="$(yq -r '.network.chainId // ""' "$config_yaml")" || return 1
  DEPLOY_RPC_URL="$(yq -r '.network.rpcUrl // ""' "$config_yaml")" || return 1
  [[ -n "$DEPLOY_RPC_URL" ]] || DEPLOY_RPC_URL="$injected_rpc_url"
  [[ -n "$DEPLOY_NETWORK_NAME" ]] || deploy_config_error "network.name is required" || return 1
  [[ "$DEPLOY_CHAIN_ID" =~ ^[1-9][0-9]*$ ]] || deploy_config_error "network.chainId must be positive" || return 1
  [[ -n "$DEPLOY_RPC_URL" ]] \
    || deploy_config_error "network.rpcUrl is required: set it in the profile or export DEPLOY_RPC_URL" \
    || return 1
  export DEPLOY_NETWORK_NAME DEPLOY_CHAIN_ID DEPLOY_RPC_URL
}

_valid_env_name() {
  local name="$1"
  [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
  if _tool_control_name "$name"; then return 1; fi
  case "$name" in
    PATH|BASH_ENV|ENV|CDPATH|IFS|HOME|SHELLOPTS|BASHOPTS|GLOBIGNORE|PROMPT_COMMAND|ZDOTDIR|PWD|OLDPWD|SHELL) return 1 ;;
    LD_*|DYLD_*) return 1 ;;
    RPC_URL|CHAIN_ID|BROADCAST_MODE|BROADCAST_SENDER|NETWORK|PROFILE|CONFIG_YAML|BOOTSTRAP_RPC_EVIDENCE_FILE|GOVERNANCE_RPC_EVIDENCE_FILE|FEE_POLICY_RPC_EVIDENCE_FILE|ENGINE_SWITCH_RPC_EVIDENCE_FILE|ADAPTER_REGISTRATION_RPC_EVIDENCE_FILE) return 1 ;;
    # Runner-owned state: a profile key must not replace the RPC, chain ID or profile path that the
    # runner itself resolved and validated.
    DEPLOY_*) return 1 ;;
    # Signing material comes only from typed wallets fields, never from envs.
    *_PRIVATE_KEY|*_PRIVATE_KEYS|*MNEMONIC*) return 1 ;;
  esac
  return 0
}

export_profile_envs() {
  local config_yaml="$1"
  yq -e '(.envs // {}) | tag == "!!map"' "$config_yaml" >/dev/null 2>&1 \
    || deploy_config_error "profile envs must be a mapping" || return 1
  # Values are exported exactly as written. A typed round trip through JSON would turn an unquoted
  # 1000000000000000000000000 into 1e+24 and 0x00ff into 255, so every value must be a plain scalar
  # and is converted to its literal text before it leaves yq.
  local invalid json
  invalid="$(yq -r '(.envs // {}) | to_entries | .[] | select(.value | tag | test("^!!(str|int|float|bool)$") | not) | .key' "$config_yaml")" || return 1
  [[ -z "$invalid" ]] || deploy_config_error "profile env must be a plain scalar: ${invalid%%$'\n'*}" || return 1
  json="$(yq -o=json '(.envs // {}) | map_values(tostring)' "$config_yaml")" || return 1
  # The pairs below are NUL-delimited, so a NUL inside a value would shift every later key.
  printf '%s' "$json" | jq -e 'all(.[]; contains("\u0000") | not)' >/dev/null \
    || deploy_config_error "profile env values must not contain NUL" || return 1
  local key value
  while IFS= read -r -d '' key && IFS= read -r -d '' value; do
    _valid_env_name "$key" || deploy_config_error "reserved or invalid env key: $key" || return 1
    export "$key=$value"
  done < <(printf '%s' "$json" | jq -j 'to_entries[] | .key, "\u0000", .value, "\u0000"')
}

require_profile_envs() {
  local config_yaml="$1"
  shift
  local key
  for key in "$@"; do
    KEY="$key" yq -e \
      '(.envs | has(strenv(KEY)))
        and (.envs[strenv(KEY)] != null)
        and ((.envs[strenv(KEY)] | tostring) != "")
        and ((.envs[strenv(KEY)] | tostring) != "REPLACE_ME")' \
      "$config_yaml" >/dev/null 2>&1 \
      || deploy_config_error "profile envs.$key is required for this task" || return 1
  done
}

# The profile envs each script needs, keyed by its exact Taskfile target. An unlisted target fails,
# so the runner can only reach a script that has an entry here; adding a script is one entry.
require_task_profile_envs() {
  local config_yaml="$1" script_target="$2"
  local -a required=()
  case "$script_target" in
    script/DeployAggregator.s.sol:DeployAggregator) ;;
    script/governance/DeployGovernance.s.sol:DeployGovernance) required=(GOVERNANCE_MULTISIG) ;;
    script/governance/VerifyGovernance.s.sol:VerifyGovernance) required=(GOVERNANCE_MANIFEST GOVERNANCE_DEPLOYMENT_TX) ;;
    script/router/SwapSmoke.s.sol:SwapSmoke) required=(SMOKE_FILE) ;;
    script/router/PrepareFeePolicyBatch.s.sol:PrepareFeePolicyBatch)
      if [[ -n "${FEE_POLICY_CHECK_FILE:-}" ]]; then
        required=(FEE_POLICY_CHECK_FILE)
      else
        required=(ROUTER_ADDRESS GOVERNANCE_MULTISIG FEE_BPS FEE_RECIPIENT FEE_POLICY_SALT)
      fi
      ;;
    script/router/VerifyFeePolicy.s.sol:VerifyFeePolicy) required=(FEE_POLICY_VERIFY_FILE FEE_POLICY_EXECUTION_TX) ;;
    script/router/PrepareEngineSwitchBatch.s.sol:PrepareEngineSwitchBatch)
      if [[ -n "${ENGINE_SWITCH_CHECK_FILE:-}" ]]; then
        required=(ENGINE_SWITCH_CHECK_FILE)
      else
        required=(ENGINE_MANIFEST GOVERNANCE_MULTISIG ENGINE_SWITCH_SALT)
      fi
      ;;
    script/router/VerifyEngineSwitch.s.sol:VerifyEngineSwitch)
      required=(ENGINE_SWITCH_VERIFY_FILE ENGINE_SWITCH_EXECUTION_TX)
      ;;
    script/router/DeployRouter.s.sol:DeployRouter)
      required=(TIMELOCK GOVERNANCE_MULTISIG OPERATOR_MULTISIG GUARDIAN ADAPTER_REGISTRY WRAPPED_NATIVE
        ROUTER_MAX_INSTRUCTIONS ROUTER_MAX_JIT_CANDIDATES ROUTER_MAX_MERGE_INPUTS
        ROUTER_MAX_ROUTE_BYTES ROUTER_MAX_QUOTE_GAS ROUTER_QUOTE_GAS_RESERVE)
      ;;
    script/router/DeployEngine.s.sol:DeployEngine)
      required=(ROUTER_ADDRESS ROUTER_MAX_INSTRUCTIONS ROUTER_MAX_JIT_CANDIDATES ROUTER_MAX_MERGE_INPUTS
        ROUTER_MAX_ROUTE_BYTES ROUTER_MAX_QUOTE_GAS ROUTER_QUOTE_GAS_RESERVE)
      ;;
    script/adapter/DeployAdapterRegistry.s.sol:DeployAdapterRegistry) required=(TIMELOCK GOVERNANCE_MULTISIG ADAPTER_REGISTRY_GUARDIAN) ;;
    script/adapter/DeployAdapters.s.sol:DeployAdapters)
      required=(ADAPTER_MOE_CLASSIC_FACTORY ADAPTER_MOE_LB_FACTORY ADAPTER_AGNI_FACTORY ADAPTER_FLUXION_FACTORY
        ADAPTER_OKU_FACTORY ADAPTER_FUSIONX_FACTORY)
      ;;
    script/adapter/DeployPropAmmAdapter.s.sol:DeployPropAmmAdapter) required=(ADAPTER_MANTLE_PROPAMM_VENUE) ;;
    script/adapter/PrepareAdapterRegistrationBatch.s.sol:PrepareAdapterRegistrationBatch)
      if [[ -n "${ADAPTER_REGISTRATION_CHECK_FILE:-}" ]]; then
        required=(ADAPTER_REGISTRATION_CHECK_FILE)
      else
        required=(ADAPTER_REGISTRATION_MANIFEST ADAPTER_REGISTRATION_SOURCE ADAPTER_REGISTRATION_QUOTE_GAS
          ADAPTER_REGISTRATION_REVISION ROUTER_ADDRESS GOVERNANCE_MULTISIG ADAPTER_REGISTRATION_SALT)
      fi
      ;;
    script/adapter/VerifyAdapterRegistration.s.sol:VerifyAdapterRegistration)
      required=(ADAPTER_REGISTRATION_VERIFY_FILE ADAPTER_REGISTRATION_EXECUTION_TX)
      ;;
    script/router/PrepareBootstrapBatch.s.sol:PrepareBootstrapBatch)
      if [[ -n "${BOOTSTRAP_CHECK_FILE:-}" ]]; then
        required=(BOOTSTRAP_CHECK_FILE)
      else
        required=(ROUTER_MANIFEST REGISTRY_MANIFEST ADAPTERS_MANIFEST FEE_RECIPIENT
          ADAPTER_MOE_CLASSIC_QUOTE_GAS ADAPTER_MOE_CLASSIC_REVISION
          ADAPTER_MOE_LB_QUOTE_GAS ADAPTER_MOE_LB_REVISION ADAPTER_AGNI_QUOTE_GAS ADAPTER_AGNI_REVISION
          ADAPTER_FLUXION_QUOTE_GAS ADAPTER_FLUXION_REVISION ADAPTER_OKU_QUOTE_GAS ADAPTER_OKU_REVISION
          ADAPTER_FUSIONX_QUOTE_GAS ADAPTER_FUSIONX_REVISION)
      fi
      ;;
    script/router/VerifyRouterDeployment.s.sol:VerifyRouterDeployment)
      required=(BOOTSTRAP_VERIFY_FILE BOOTSTRAP_EXECUTION_TX)
      ;;
    script/VerifyAggregator.s.sol:VerifyAggregator) required=(MANTLE_AGGREGATOR) ;;
    *) deploy_config_error "unsupported deployment script target: $script_target" || return 1 ;;
  esac
  case "$script_target" in
    script/governance/*|script/router/DeployRouter.s.sol:*|script/adapter/DeployAdapterRegistry.s.sol:*|script/router/PrepareBootstrapBatch.s.sol:*|script/router/VerifyRouterDeployment.s.sol:*|script/router/PrepareFeePolicyBatch.s.sol:*|script/router/VerifyFeePolicy.s.sol:*|script/router/PrepareEngineSwitchBatch.s.sol:*|script/router/VerifyEngineSwitch.s.sol:*|script/adapter/PrepareAdapterRegistrationBatch.s.sol:*|script/adapter/VerifyAdapterRegistration.s.sol:*)
      required+=(GOVERNANCE_DELAY_SECONDS)
      ;;
  esac
  ((${#required[@]} == 0)) || require_profile_envs "$config_yaml" "${required[@]}" || return 1
  if [[ " ${required[*]-} " == *" GOVERNANCE_DELAY_SECONDS "* ]]; then
    _require_resource_limit GOVERNANCE_DELAY_SECONDS 1 4294967295 || return 1
  fi
  if [[ "$script_target" == script/router/DeployRouter.s.sol:DeployRouter \
    || "$script_target" == script/router/DeployEngine.s.sol:DeployEngine ]]; then
    _require_resource_limit ROUTER_MAX_INSTRUCTIONS 1 65535 || return 1
    _require_resource_limit ROUTER_MAX_JIT_CANDIDATES 0 255 || return 1
    _require_resource_limit ROUTER_MAX_MERGE_INPUTS 2 255 || return 1
    _require_resource_limit ROUTER_MAX_ROUTE_BYTES 64 4294967295 || return 1
    _require_resource_limit ROUTER_MAX_QUOTE_GAS 1 4294967295 || return 1
    _require_resource_limit ROUTER_QUOTE_GAS_RESERVE 30000 4294967295 || return 1
  fi
}

# All values are uint32 or narrower. Validate their spelling and length before shell arithmetic;
# an oversized integer or shell expression must fail before contacting an RPC or loading a signer.
_require_resource_limit() {
  local key="$1" minimum="$2" maximum="$3" value
  value="${!key-}"
  [[ "$value" =~ ^(0|[1-9][0-9]*)$ && ${#value} -le 10 ]] \
    || deploy_config_error "$key must be a decimal integer between $minimum and $maximum" || return 1
  ((value >= minimum && value <= maximum)) \
    || deploy_config_error "$key must be between $minimum and $maximum" || return 1
}

_validate_rpc_chain() {
  local actual
  # cast's own diagnostics can echo the endpoint, and an injected endpoint may carry a bearer
  # token, so only this generic message is printed when the call fails.
  actual="$(cast chain-id --rpc-url "$DEPLOY_RPC_URL" 2>/dev/null)" \
    || deploy_config_error "cannot read RPC chain ID" || return 1
  [[ "$actual" =~ ^[1-9][0-9]*$ ]] || deploy_config_error "RPC returned an invalid chain ID" || return 1
  [[ "$actual" == "$DEPLOY_CHAIN_ID" ]] \
    || deploy_config_error "RPC chain ID $actual does not match profile $DEPLOY_CHAIN_ID" || return 1
}

# Every check here is local. The RPC chain check runs later, only after the task's profile envs
# and wallet have passed too, so a placeholder profile fails closed without contacting any endpoint.
prepare_deploy_task() {
  local root_dir="$1" network="$2" profile="$3"
  shift 3
  _clear_tool_control_environment || return 1
  _clear_profile_script_environment || return 1
  _reject_project_dotenv "$root_dir" || return 1
  DEPLOY_CONFIG_YAML="$(resolve_config_yaml "$root_dir" "$network" "$profile")" || return 1
  load_deploy_profile "$DEPLOY_CONFIG_YAML" || return 1
  [[ "$DEPLOY_NETWORK_NAME" == "$network" ]] \
    || deploy_config_error "profile network.name $DEPLOY_NETWORK_NAME does not match NETWORK $network" || return 1
  export_profile_envs "$DEPLOY_CONFIG_YAML" || return 1
  validate_cli_args "$@" || return 1
  export DEPLOY_CONFIG_YAML
}

_read_only_cli_args() {
  READ_ONLY_CLI_ARGS=()
  local arg
  for arg in "$@"; do
    case "$arg" in
      --broadcast|--verify)
        deploy_config_error "read-only task rejects mutating flag: $arg" || return 1
        ;;
      *) READ_ONLY_CLI_ARGS+=("$arg") ;;
    esac
  done
}

_invoke_forge_script() {
  local root_dir="$1" script_target="$2" wallet_mode="$3"
  shift 3
  local compiler_profile=production
  local -a command=(forge script "$root_dir/$script_target" --rpc-url "$DEPLOY_RPC_URL")
  if [[ "$wallet_mode" == mutating ]]; then
    command+=("${FORGE_WALLET_ARGS[@]}")
  fi
  command+=("$@")
  FOUNDRY_PROFILE="$compiler_profile" "${command[@]}"
}

# JSON-RPC quantities are untrusted strings. Restrict block numbers to exact JSON-safe integers
# before shell arithmetic or embedding them in the evidence envelope.
_verification_block_number() {
  [[ "$1" =~ ^0x[0-9a-fA-F]{1,13}$ ]] || return 1
  printf '%s\n' "$((16#${1#0x}))"
}

# Foundry's vm.rpc ABI-encodes JSON objects; it does not return raw JSON text. Collect raw evidence
# using cast and pin the Forge fork to the same snapshot. This subshell owns its temporary file and
# EXIT trap, so cleanup cannot replace the caller's traps or leak the file into another task.
_invoke_router_verification() (
  local root_dir="$1" script_target="$2"
  shift 2
  local tx_key evidence_key transaction='' transaction_arg
  case "$script_target" in
    script/router/VerifyRouterDeployment.s.sol:VerifyRouterDeployment)
      tx_key=BOOTSTRAP_EXECUTION_TX; evidence_key=BOOTSTRAP_RPC_EVIDENCE_FILE ;;
    script/router/VerifyFeePolicy.s.sol:VerifyFeePolicy)
      tx_key=FEE_POLICY_EXECUTION_TX; evidence_key=FEE_POLICY_RPC_EVIDENCE_FILE ;;
    script/router/VerifyEngineSwitch.s.sol:VerifyEngineSwitch)
      tx_key=ENGINE_SWITCH_EXECUTION_TX; evidence_key=ENGINE_SWITCH_RPC_EVIDENCE_FILE ;;
    script/adapter/VerifyAdapterRegistration.s.sol:VerifyAdapterRegistration)
      tx_key=ADAPTER_REGISTRATION_EXECUTION_TX; evidence_key=ADAPTER_REGISTRATION_RPC_EVIDENCE_FILE ;;
    script/governance/VerifyGovernance.s.sol:VerifyGovernance)
      tx_key=GOVERNANCE_DEPLOYMENT_TX; evidence_key=GOVERNANCE_RPC_EVIDENCE_FILE ;;
    *) deploy_config_error "unsupported receipt verifier" || return 1 ;;
  esac
  local execution_tx="${!tx_key}"
  local snapshot_raw snapshot receipt receipt_block_raw receipt_block canonical evidence_file=''
  [[ "${execution_tx:-}" =~ ^0x[0-9a-fA-F]{64}$ ]] \
    && [[ "$execution_tx" != 0x0000000000000000000000000000000000000000000000000000000000000000 ]] \
    || deploy_config_error "$tx_key must be a nonzero transaction hash" || return 1

  # Suppress cast diagnostics: an RPC endpoint can contain a bearer token.
  snapshot_raw="$(cast rpc --rpc-url "$DEPLOY_RPC_URL" eth_blockNumber 2>/dev/null)" \
    || deploy_config_error "cannot read verification snapshot" || return 1
  snapshot_raw="$(printf '%s' "$snapshot_raw" | jq -er 'select(type == "string")')" \
    || deploy_config_error "RPC returned an invalid verification snapshot" || return 1
  snapshot="$(_verification_block_number "$snapshot_raw")" \
    || deploy_config_error "RPC returned an invalid verification snapshot" || return 1
  receipt="$(cast rpc --rpc-url "$DEPLOY_RPC_URL" eth_getTransactionReceipt "$execution_tx" 2>/dev/null)" \
    || deploy_config_error "cannot read execution receipt" || return 1
  printf '%s' "$receipt" | jq -e --arg tx "$execution_tx" '
    type == "object" and .status == "0x1" and (.logs | type == "array")
    and (.transactionHash | type == "string") and (.transactionHash | ascii_downcase) == ($tx | ascii_downcase)
    and (.blockHash | type == "string") and (.blockHash | test("^0x[0-9a-fA-F]{64}$"))
    and .blockHash != "0x0000000000000000000000000000000000000000000000000000000000000000"
    and (.blockNumber | type == "string")' >/dev/null 2>&1 \
    || deploy_config_error "execution receipt is absent, unsuccessful, or invalid" || return 1
  receipt_block_raw="$(printf '%s' "$receipt" | jq -r '.blockNumber')" || return 1
  receipt_block="$(_verification_block_number "$receipt_block_raw")" \
    || deploy_config_error "RPC returned an invalid execution block" || return 1
  ((receipt_block <= snapshot)) \
    || deploy_config_error "execution is newer than the verification snapshot; retry" || return 1
  canonical="$(cast rpc --rpc-url "$DEPLOY_RPC_URL" eth_getBlockByNumber "$receipt_block_raw" false 2>/dev/null)" \
    || deploy_config_error "cannot read canonical execution block" || return 1
  printf '%s' "$canonical" | jq -e --argjson receipt "$receipt" '
    type == "object" and .number == $receipt.blockNumber and .hash == $receipt.blockHash
    and (.transactions | type == "array")' >/dev/null 2>&1 \
    || deploy_config_error "execution receipt does not match the canonical execution block" || return 1

  [[ -d "$root_dir/deployments" && ! -L "$root_dir/deployments" ]] \
    || deploy_config_error "deployments must be an existing directory, not a symlink" || return 1
  evidence_file="$(mktemp "$root_dir/deployments/.router-verify.XXXXXX.json")" || return 1
  trap '[[ -z "$evidence_file" ]] || rm -f "$evidence_file"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  jq -n --arg receipt "$receipt" --arg canonical "$canonical" --argjson block "$snapshot" \
    '{receipt: $receipt, canonical: $canonical, verificationBlock: $block}' >"$evidence_file" || return 1
  if [[ "$tx_key" == GOVERNANCE_DEPLOYMENT_TX ]]; then
    transaction="$(cast rpc --rpc-url "$DEPLOY_RPC_URL" eth_getTransactionByHash "$execution_tx" 2>/dev/null)" \
      || deploy_config_error "cannot read governance deployment transaction" || return 1
    printf '%s' "$transaction" | jq -e --argjson receipt "$receipt" '
      type == "object" and has("to") and .to == null
      and ($receipt | has("to")) and $receipt.to == null
      and ($receipt.contractAddress | type == "string")
      and ($receipt.contractAddress | test("^0x[0-9a-fA-F]{40}$"))
      and .hash == $receipt.transactionHash
      and .blockHash == $receipt.blockHash and .blockNumber == $receipt.blockNumber
      and .transactionIndex == $receipt.transactionIndex' >/dev/null 2>&1 \
      || deploy_config_error "governance deployment transaction does not match receipt" || return 1
    transaction_arg="$(jq -c --arg transaction "$transaction" '. + {transaction: $transaction}' "$evidence_file")" || return 1
    printf '%s\n' "$transaction_arg" >"$evidence_file"
  fi
  export "$evidence_key=$evidence_file"
  _invoke_forge_script "$root_dir" "$script_target" read-only --fork-block-number "$snapshot" "$@"
)

run_deploy_script() {
  local root_dir="$1" network="$2" profile="$3" mode="$4" role="$5" script_target="$6"
  shift 6
  prepare_deploy_task "$root_dir" "$network" "$profile" "$@" || return 1
  require_task_profile_envs "$DEPLOY_CONFIG_YAML" "$script_target" || return 1

  if [[ "$mode" == mutating ]]; then
    # Validated before the chain check, so a REPLACE_ME wallet never reaches the network.
    validate_wallet_config "$DEPLOY_CONFIG_YAML" "$role" || return 1
    _validate_rpc_chain || return 1
    build_wallet_args "$DEPLOY_CONFIG_YAML" "$role" || return 1
    BROADCAST_MODE=EXTERNAL
    export BROADCAST_MODE BROADCAST_SENDER
    printf 'deployment task: network=%s role=%s sender=%s script=%s\n' \
      "$DEPLOY_NETWORK_NAME" "$role" "$BROADCAST_SENDER" "$script_target"
    _invoke_forge_script "$root_dir" "$script_target" mutating "$@" || return 1
  elif [[ "$mode" == read-only ]]; then
    [[ "$role" == NONE ]] || deploy_config_error "read-only task must not select wallet role $role" || return 1
    _read_only_cli_args "$@" || return 1
    _validate_rpc_chain || return 1
    clear_read_only_wallet_environment
    FORGE_WALLET_ARGS=()
    printf 'deployment task: network=%s role=read-only script=%s\n' "$DEPLOY_NETWORK_NAME" "$script_target"
    if [[ "$script_target" == script/router/VerifyRouterDeployment.s.sol:VerifyRouterDeployment \
      || "$script_target" == script/router/VerifyFeePolicy.s.sol:VerifyFeePolicy \
      || "$script_target" == script/router/VerifyEngineSwitch.s.sol:VerifyEngineSwitch \
      || "$script_target" == script/adapter/VerifyAdapterRegistration.s.sol:VerifyAdapterRegistration \
      || "$script_target" == script/governance/VerifyGovernance.s.sol:VerifyGovernance ]]; then
      if ((${#READ_ONLY_CLI_ARGS[@]} == 0)); then
        _invoke_router_verification "$root_dir" "$script_target" || return 1
      else
        _invoke_router_verification "$root_dir" "$script_target" "${READ_ONLY_CLI_ARGS[@]}" || return 1
      fi
    elif ((${#READ_ONLY_CLI_ARGS[@]} == 0)); then
      _invoke_forge_script "$root_dir" "$script_target" read-only || return 1
    else
      _invoke_forge_script "$root_dir" "$script_target" read-only "${READ_ONLY_CLI_ARGS[@]}" || return 1
    fi
  else
    deploy_config_error "invalid task runner mode: $mode" || return 1
  fi
}
