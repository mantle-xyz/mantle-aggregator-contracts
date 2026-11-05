#!/usr/bin/env bash
# Tests declared as `name() ( ... )` run in subshells on purpose, so the environment one test sets
# up can never leak into the next.
# shellcheck disable=SC2030,SC2031
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
FIXTURE="$ROOT_DIR/test/fixtures/deployment-config.yaml"
SEP_PROFILE="$ROOT_DIR/deploy-config/mantle-sepolia/default.yaml"
MAINNET_PROFILE="$ROOT_DIR/deploy-config/mantle-mainnet/default.yaml"
# Public Anvil development values, the only signing material any committed file may contain.
DEV_KEY=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
DEV_SENDER=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
DEV_MNEMONIC='test test test test test test test test test test test junk'
TASK_ADDRESS=0x1000000000000000000000000000000000000101
# Runner boundaries (wallets, arguments, profiles, RPC, .env, output) are exercised through the mutating
# and the read-only task with the fewest inputs: one Venue address, and a saved Engine switch plan.
MUTATING_TASK=DeployPropAmmAdapter
MUTATING_TARGET=script/adapter/DeployPropAmmAdapter.s.sol:DeployPropAmmAdapter
MUTATING_INPUT=ADAPTER_MANTLE_PROPAMM_VENUE
READ_ONLY_TASK=PrepareEngineSwitchBatch
READ_ONLY_TARGET=script/router/PrepareEngineSwitchBatch.s.sol:PrepareEngineSwitchBatch
READ_ONLY_INPUT=ENGINE_SWITCH_CHECK_FILE
cd "$ROOT_DIR"

# shellcheck source=tools/deploy/config.sh
source "$ROOT_DIR/tools/deploy/config.sh"
# shellcheck source=tools/deploy/wallet.sh
source "$ROOT_DIR/tools/deploy/wallet.sh"

# The cases below decide the runtime RPC injection themselves; an endpoint exported in the caller's
# shell must not decide it for them.
unset DEPLOY_RPC_URL

fail() {
  printf 'FAIL: %s (%s; %s)\n' "$1" "$(caller 0)" "$(caller 1 2>/dev/null || true)" >&2
  exit 1
}

assert_eq() {
  [[ "$1" == "$2" ]] || fail "expected [$2], got [$1]"
}

assert_wallet_args() {
  [[ "${#expected[@]}" -eq "${#FORGE_WALLET_ARGS[@]}" ]] || fail "array length mismatch"
  local i
  for ((i = 0; i < ${#expected[@]}; i++)); do
    assert_eq "${FORGE_WALLET_ARGS[$i]}" "${expected[$i]}"
  done
}

expect_fail() {
  if "$@" >/dev/null 2>&1; then
    fail "expected failure: $*"
  fi
}

temp_dir="$(mktemp -d)"
task_profile_name="local-task-test-$$"
task_profile="$ROOT_DIR/deploy-config/mantle-sepolia/$task_profile_name.yaml"
trap 'rm -rf "$temp_dir"; rm -f "$task_profile"' EXIT

# Copies the fixture with wallets.deployer replaced by one named variant, so every wallet type is
# exercised through the only role the table accepts.
deployer_variant() {
  local variant="$1" out="$temp_dir/deployer-$1.yaml"
  cp "$FIXTURE" "$out"
  VARIANT="$variant" yq -i '.wallets.deployer = .wallets[strenv(VARIANT)]' "$out"
  printf '%s\n' "$out"
}

test_wallet_arrays() (
  local -a expected

  build_wallet_args "$FIXTURE" deployer
  expected=(--private-key "$DEV_KEY" --sender "$DEV_SENDER")
  assert_wallet_args
  assert_eq "$BROADCAST_SENDER" "$DEV_SENDER"

  build_wallet_args "$(deployer_variant mnemonicRole)" deployer
  expected=(--mnemonics "$DEV_MNEMONIC" --mnemonic-indexes 0 --sender "$DEV_SENDER")
  assert_wallet_args

  build_wallet_args "$(deployer_variant mnemonicIndexRole)" deployer
  expected=(--mnemonics "$DEV_MNEMONIC" --mnemonic-indexes 10 --sender 0xBcd4042DE499D14e55001CcbB24a551F3b954096)
  assert_wallet_args

  build_wallet_args "$(deployer_variant mnemonicPathRole)" deployer
  expected=(--mnemonics "$DEV_MNEMONIC" --mnemonic-derivation-paths "m/44'/60'/0'/0/0" --sender "$DEV_SENDER")
  assert_wallet_args

  build_wallet_args "$(deployer_variant ledgerRole)" deployer
  expected=(--ledger --mnemonic-indexes 0 --sender 0x1000000000000000000000000000000000000001)
  assert_wallet_args

  build_wallet_args "$(deployer_variant ledgerPathRole)" deployer
  expected=(--ledger --mnemonic-derivation-paths "m/44'/60'/0'/0/0" --sender 0x1000000000000000000000000000000000000002)
  assert_wallet_args

  export AWS_PROFILE=test-profile
  export AWS_KMS_KEY_IDS=must-not-survive
  build_wallet_args "$(deployer_variant kmsRole)" deployer
  expected=(--aws --sender 0x1000000000000000000000000000000000000003)
  assert_wallet_args
  assert_eq "$AWS_KMS_KEY_ID" 00000000-0000-0000-0000-000000000001
  [[ -z "${AWS_KMS_KEY_IDS+x}" ]] || fail "AWS_KMS_KEY_IDS was not cleared"

  build_wallet_args "$FIXTURE" deployer
  [[ -z "${AWS_KMS_KEY_ID+x}" ]] || fail "AWS_KMS_KEY_ID leaked to non-AWS mode"
)

test_wallet_validation_failures() (
  local broken="$temp_dir/broken.yaml" variant sender
  export AWS_PROFILE=test-profile

  # Software wallets derive the sender locally, and it must match the configured sender exactly.
  cp "$FIXTURE" "$broken"
  yq -i '.wallets.deployer.sender = "0x1000000000000000000000000000000000000009"' "$broken"
  expect_fail validate_wallet_config "$broken" deployer
  cp "$(deployer_variant mnemonicIndexRole)" "$broken"
  yq -i '.wallets.deployer.sender = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"' "$broken"
  expect_fail validate_wallet_config "$broken" deployer
  cp "$(deployer_variant mnemonicPathRole)" "$broken"
  DERIVATION="m/44'/60'/0'/0/1" yq -i '.wallets.deployer.derivationPath = strenv(DERIVATION)' "$broken"
  expect_fail validate_wallet_config "$broken" deployer

  # Placeholder or missing signing material fails before any signer is built.
  cp "$FIXTURE" "$broken"
  yq -i '.wallets.deployer.privateKey = "REPLACE_ME"' "$broken"
  expect_fail validate_wallet_config "$broken" deployer
  cp "$FIXTURE" "$broken"
  yq -i 'del(.wallets.deployer.privateKey)' "$broken"
  expect_fail validate_wallet_config "$broken" deployer
  cp "$(deployer_variant mnemonicRole)" "$broken"
  yq -i '.wallets.deployer.mnemonic = "REPLACE_ME"' "$broken"
  expect_fail validate_wallet_config "$broken" deployer
  cp "$(deployer_variant kmsRole)" "$broken"
  yq -i '.wallets.deployer.awsKmsKeyId = ""' "$broken"
  expect_fail validate_wallet_config "$broken" deployer

  # Index and derivation path are mutually exclusive, and an index must be non-negative.
  for variant in mnemonicRole ledgerRole; do
    cp "$(deployer_variant "$variant")" "$broken"
    DERIVATION="m/44'/60'/0'/0/0" yq -i '.wallets.deployer.derivationPath = strenv(DERIVATION)' "$broken"
    expect_fail validate_wallet_config "$broken" deployer
    cp "$(deployer_variant "$variant")" "$broken"
    yq -i '.wallets.deployer.mnemonicIndex = -1' "$broken"
    expect_fail validate_wallet_config "$broken" deployer
  done

  # Every wallet type, including Ledger and KMS whose sender cannot be derived offline, needs a
  # real nonzero sender address.
  for variant in deployer mnemonicRole ledgerRole kmsRole; do
    for sender in REPLACE_ME '' 0x0000000000000000000000000000000000000000 0x1234; do
      cp "$(deployer_variant "$variant")" "$broken"
      SENDER="$sender" yq -i '.wallets.deployer.sender = strenv(SENDER)' "$broken"
      expect_fail validate_wallet_config "$broken" deployer
    done
  done

  # KMS signing takes its AWS context from the operator environment, never from the profile.
  unset AWS_PROFILE AWS_REGION AWS_DEFAULT_REGION
  expect_fail validate_wallet_config "$(deployer_variant kmsRole)" deployer
  AWS_REGION=eu-west-1 validate_wallet_config "$(deployer_variant kmsRole)" deployer \
    || fail "AWS_REGION did not satisfy the KMS context requirement"

  cp "$FIXTURE" "$broken"
  yq -i '.wallets.deployer.type = "UNKNOWN"' "$broken"
  expect_fail validate_wallet_config "$broken" deployer
  cp "$FIXTURE" "$broken"
  yq -i 'del(.wallets.deployer)' "$broken"
  expect_fail validate_wallet_config "$broken" deployer
)

test_read_only_wallet_environment_is_cleared() (
  export BROADCAST_MODE=EXTERNAL BROADCAST_SENDER=0x10000000000000000000000000000000000000f2
  export AWS_KMS_KEY_ID=stale AWS_KMS_KEY_IDS=stale-many ETH_FROM=0x10000000000000000000000000000000000000f3
  export ETH_KEYSTORE=/tmp/stale-keystore ETH_KEYSTORE_ACCOUNT=stale ETH_PASSWORD=stale
  clear_read_only_wallet_environment
  local name
  for name in BROADCAST_MODE BROADCAST_SENDER AWS_KMS_KEY_ID AWS_KMS_KEY_IDS ETH_FROM ETH_KEYSTORE \
    ETH_KEYSTORE_ACCOUNT ETH_PASSWORD; do
    [[ -z "${!name+x}" ]] || fail "$name survived the read-only wallet scrub"
  done
)

test_wallet_role_table() {
  assert_eq "${DEPLOY_WALLET_ROLES[*]}" deployer
  # A wallets entry alone never makes a role selectable: the role must also be in the table.
  expect_fail validate_wallet_config "$FIXTURE" privateRole
  expect_fail build_wallet_args "$FIXTURE" privateRole
  expect_fail validate_wallet_config "$FIXTURE" '../deployer'
  # Adding a role is one table entry; the subshell keeps the extension local to this check.
  (
    DEPLOY_WALLET_ROLES+=(privateRole)
    validate_wallet_config "$FIXTURE" privateRole
  ) >/dev/null 2>&1 || fail "a one-entry role addition was not accepted"
}

test_cli_allowlist() {
  validate_cli_args --broadcast --verify --slow --non-interactive -vvvv --verbosity --verbosity
  local bad
  for bad in --resume '--sig=other()' -s --target-contract --chain=5000 --fork-block-number=1 --root=/tmp --via-ir --optimize --evm-version=paris --always-use-create-2-factory --private-key=0x01 --mnemonics -l -t --aws --gcp --unlocked --sender=0x1 --rpc-url=x -f --ffi --skip-simulation; do
    expect_fail validate_cli_args "$bad"
  done
  expect_fail validate_cli_args --verbosity 2
}

test_env_export() (
  export_profile_envs "$FIXTURE"
  assert_eq "$SAFE_TEXT" 'value with spaces; not shell syntax'
  assert_eq "$ADAPTER_MANTLE_PROPAMM_VENUE" 0x1000000000000000000000000000000000000101
  # Exported exactly as written: no 1e+24, no hex-to-decimal, no float reformatting.
  assert_eq "$LARGE_UINT" 1000000000000000000000000
  assert_eq "$HEX_UINT" 0x00ff
  assert_eq "$SIGNED_INT" -6000000
  assert_eq "$DECIMAL_TEXT" 1.50
  assert_eq "$FLAG" true

  local broken="$temp_dir/env.yaml" key value
  # Foundry honours its prefixes in any letter case, so lowercase tool-control names are reserved too.
  for key in PATH BASH_ENV LD_PRELOAD DYLD_INSERT_LIBRARIES FOUNDRY_EVM_VERSION DAPP_CHAIN_ID ETH_FROM \
    foundry_evm_version Foundry_Optimizer_Runs dapp_remappings eth_rpc_url \
    AWS_KMS_KEY_ID AWS_KMS_KEY_IDS RPC_URL CHAIN_ID BROADCAST_MODE BROADCAST_SENDER NETWORK PROFILE CONFIG_YAML \
    DEPLOY_RPC_URL DEPLOY_CHAIN_ID DEPLOY_NETWORK_NAME DEPLOY_CONFIG_YAML BOOTSTRAP_RPC_EVIDENCE_FILE \
    GOVERNANCE_RPC_EVIDENCE_FILE FEE_POLICY_RPC_EVIDENCE_FILE DEPLOYER_PRIVATE_KEY OPERATOR_PRIVATE_KEYS QA_MNEMONIC 1BAD BAD-NAME 'BAD NAME'; do
    cp "$FIXTURE" "$broken"
    KEY="$key" yq -i '.envs[strenv(KEY)] = "bad"' "$broken"
    expect_fail export_profile_envs "$broken"
  done

  # Only plain scalars are exported: null, sequences, maps and a non-mapping envs fail closed.
  for value in 'null' '[1, 2]' '{nested: true}'; do
    cp "$FIXTURE" "$broken"
    VALUE="$value" yq -i '.envs.NOT_SCALAR = (strenv(VALUE) | from_yaml)' "$broken"
    expect_fail export_profile_envs "$broken"
  done
  cp "$FIXTURE" "$broken"
  yq -i '.envs = ["ADAPTER_MANTLE_PROPAMM_VENUE"]' "$broken"
  expect_fail export_profile_envs "$broken"
  # The exporter splits on NUL, so a NUL inside a value must be rejected rather than shift keys.
  printf 'envs:\n  WITH_NUL: "a\\0ADAPTER_MANTLE_PROPAMM_VENUE"\n' >"$broken"
  expect_fail export_profile_envs "$broken"
)

test_profile_script_environment_is_scrubbed() (
  export ADAPTER_MANTLE_PROPAMM_VENUE=0x10000000000000000000000000000000000000f1
  export BROADCAST_MODE=EXTERNAL BROADCAST_SENDER=0x10000000000000000000000000000000000000f2
  export DEPLOYER_PRIVATE_KEY=0x01 FUTURE_ROLE_PRIVATE_KEY=0x02
  export TIMELOCK=0x10000000000000000000000000000000000000f3 ADAPTER_REGISTRY_GUARDIAN=0x10000000000000000000000000000000000000f4
  export ADAPTER_AGNI_FACTORY=0x10000000000000000000000000000000000000f5 ADAPTER_FUTURE_SOURCE_FACTORY=stale
  export BOOTSTRAP_VERIFY_FILE=stale BOOTSTRAP_EXECUTION_TX=stale BOOTSTRAP_RPC_EVIDENCE_FILE=stale
  export FOUNDRY_PROFILE=stale DAPP_REMAPPINGS=stale ETH_RPC_URL=http://stale.invalid AWS_KMS_KEY_IDS=stale
  export foundry_optimizer_runs=1 Foundry_Evm_Version=paris AWS_KMS_KEY_ID=stale
  export UNRELATED_SETTING=kept ETHERSCAN_API_KEY=kept ADAPTER_FORK=kept MANTLE_RPC_URL=kept
  _clear_tool_control_environment
  _clear_profile_script_environment
  local name
  for name in ADAPTER_MANTLE_PROPAMM_VENUE BROADCAST_MODE BROADCAST_SENDER DEPLOYER_PRIVATE_KEY FUTURE_ROLE_PRIVATE_KEY \
    TIMELOCK ADAPTER_REGISTRY_GUARDIAN ADAPTER_AGNI_FACTORY ADAPTER_FUTURE_SOURCE_FACTORY \
    BOOTSTRAP_VERIFY_FILE BOOTSTRAP_EXECUTION_TX BOOTSTRAP_RPC_EVIDENCE_FILE \
    FOUNDRY_PROFILE DAPP_REMAPPINGS ETH_RPC_URL AWS_KMS_KEY_IDS foundry_optimizer_runs Foundry_Evm_Version \
    AWS_KMS_KEY_ID; do
    [[ -z "${!name+x}" ]] || fail "$name survived the scrub"
  done
  assert_eq "$UNRELATED_SETTING" kept
  assert_eq "$ETHERSCAN_API_KEY" kept
  # The opt-in fork tests read these; they are not deployment inputs.
  assert_eq "$ADAPTER_FORK" kept
  assert_eq "$MANTLE_RPC_URL" kept
  [[ -n "${PATH:-}" && -n "${HOME:-}" ]] || fail "the scrub removed process variables"
)

# Every .env refusal names the file and says where its settings belong instead.
assert_dotenv_refusal() {
  local output="$1" dotenv="$2" expected
  for expected in "deployment config error: found $dotenv; this project does not use a .env" \
    'Forge would load it automatically' 'deploy-config/<NETWORK>/<PROFILE>.yaml' \
    'git-ignored local-<name>.yaml' 'deployment RPC endpoint in DEPLOY_RPC_URL' \
    'such as an explorer API key, in the shell' 'remove the .env'; do
    [[ "$output" == *"$expected"* ]] || fail "the .env refusal lacks [$expected]: $output"
  done
}

# The project keeps no settings in a .env, and Forge loads <project root>/.env automatically, so any
# entry at that path is refused without being read: content, encoding and file type make no
# difference, and a harmless explorer key is refused like a Foundry override.
test_project_dotenv_is_refused() (
  local root="$temp_dir/dotenv-repo" target="$temp_dir/dotenv-target" dotenv_case output
  mkdir -p "$root" "$target"
  _reject_project_dotenv "$root" || fail "a missing .env was refused"
  printf '%s\n' 'ETHERSCAN_API_KEY=x' >"$target/env"
  for dotenv_case in harmless empty bom crlf fifo symlink dangling-symlink directory; do
    rm -rf "$root/.env"
    case "$dotenv_case" in
      harmless) printf '%s\n' 'ETHERSCAN_API_KEY=x' >"$root/.env" ;;
      empty) : >"$root/.env" ;;
      # A UTF-8 byte-order mark before the first name, which Forge strips when it loads the file.
      bom) printf '\357\273\277%s\n' 'FOUNDRY_OPTIMIZER_RUNS=777' >"$root/.env" ;;
      crlf) printf '%s\r\n' 'ETHERSCAN_API_KEY=x' 'FOUNDRY_OPTIMIZER_RUNS=777' >"$root/.env" ;;
      fifo) mkfifo "$root/.env" ;;
      symlink) ln -s "$target/env" "$root/.env" ;;
      dangling-symlink) ln -s "$target/missing" "$root/.env" ;;
      directory) mkdir "$root/.env" ;;
    esac
    if output="$(_reject_project_dotenv "$root" 2>&1)"; then
      fail "a $dotenv_case .env was accepted"
    fi
    assert_dotenv_refusal "$output" "$root/.env"
  done
)

# Prints the optimizer runs the real Forge config reader resolves for the production profile of the
# Foundry project in $1. Forge runs from that directory, where it finds the project's foundry.toml
# and .env.
forge_production_optimizer_runs() {
  (cd "$1" && FOUNDRY_PROFILE=production forge config --json) | jq -er '.optimizer_runs'
}

# The real Forge reads a .env whose first line starts with a UTF-8 byte-order mark: in an offline
# scratch copy of this project's foundry.toml, FOUNDRY_OPTIMIZER_RUNS=777 behind the mark replaces
# the reviewed 200 runs of the production profile. The shared check refuses that same directory.
test_forge_loads_a_bom_dotenv() (
  local root="$temp_dir/forge-dotenv" runs output
  mkdir -p "$root"
  cp "$ROOT_DIR/foundry.toml" "$root/foundry.toml"
  # Forge keeps an inherited value over the .env one, so no inherited setting may decide this case.
  _clear_tool_control_environment
  runs="$(forge_production_optimizer_runs "$root")" || fail "Forge could not read the scratch project config"
  assert_eq "$runs" 200
  printf '\357\273\277%s\n' 'FOUNDRY_OPTIMIZER_RUNS=777' >"$root/.env"
  runs="$(forge_production_optimizer_runs "$root")" || fail "Forge could not read the scratch project config"
  assert_eq "$runs" 777
  if output="$(_reject_project_dotenv "$root" 2>&1)"; then
    fail "the shared check accepted a .env that Forge loads"
  fi
  assert_dotenv_refusal "$output" "$root/.env"
)

test_profile_resolution() {
  local root="$temp_dir/repo"
  mkdir -p "$root/deploy-config/testnet" "$temp_dir/outside"
  cp "$FIXTURE" "$root/deploy-config/testnet/default.yaml"
  cp "$FIXTURE" "$temp_dir/outside/default.yaml"
  local resolved expected_resolved
  resolved="$(resolve_config_yaml "$root" testnet default)"
  expected_resolved="$(cd "$root/deploy-config/testnet" && pwd -P)/default.yaml"
  assert_eq "$resolved" "$expected_resolved"

  local segment
  for segment in '' . .. ../testnet testnet/.. testnet/ /tmp; do
    expect_fail resolve_config_yaml "$root" "$segment" default
    expect_fail resolve_config_yaml "$root" testnet "$segment"
  done
  # These names exist on disk, so only the one-safe-segment rule can reject them.
  for segment in -rf .hidden 'two words' 'semi;colon'; do
    mkdir -p "$root/deploy-config/$segment"
    cp "$FIXTURE" "$root/deploy-config/$segment/default.yaml"
    cp "$FIXTURE" "$root/deploy-config/testnet/$segment.yaml"
    expect_fail resolve_config_yaml "$root" "$segment" default
    expect_fail resolve_config_yaml "$root" testnet "$segment"
  done

  # Symlinks never select a profile, whether they escape deploy-config or stay inside it.
  ln -s "$temp_dir/outside" "$root/deploy-config/escape"
  expect_fail resolve_config_yaml "$root" escape default
  ln -s "$root/deploy-config/testnet" "$root/deploy-config/alias"
  expect_fail resolve_config_yaml "$root" alias default
  ln -s "$root/deploy-config/testnet/default.yaml" "$root/deploy-config/testnet/linked.yaml"
  expect_fail resolve_config_yaml "$root" testnet linked
  ln -s "$temp_dir/outside/default.yaml" "$root/deploy-config/testnet/outside.yaml"
  expect_fail resolve_config_yaml "$root" testnet outside
  expect_fail load_deploy_profile "$root/deploy-config/testnet/linked.yaml"

  mkdir "$root/deploy-config/testnet/directory.yaml"
  expect_fail resolve_config_yaml "$root" testnet directory
  expect_fail resolve_config_yaml "$root" testnet missing
  expect_fail resolve_config_yaml "$root" missing default
  expect_fail resolve_config_yaml "$temp_dir/no-such-repo" testnet default
}

test_network_section() (
  load_deploy_profile "$FIXTURE"
  assert_eq "$DEPLOY_NETWORK_NAME" mantle-sepolia
  assert_eq "$DEPLOY_CHAIN_ID" 5003
  assert_eq "$DEPLOY_RPC_URL" http://127.0.0.1:8545

  local broken="$temp_dir/network.yaml" edit
  for edit in 'del(.network.name)' '.network.name = ""' 'del(.network.chainId)' '.network.chainId = 0' \
    '.network.chainId = -5003' '.network.chainId = "5003x"' '.network.chainId = "0x138b"'; do
    cp "$FIXTURE" "$broken"
    yq -i "$edit" "$broken"
    expect_fail load_deploy_profile "$broken"
  done

  # A profile may omit rpcUrl so a bearer-token URL is never committed; the endpoint then comes
  # from DEPLOY_RPC_URL. A committed value still wins over the injected one.
  cp "$FIXTURE" "$broken"
  yq -i 'del(.network.rpcUrl)' "$broken"
  unset DEPLOY_RPC_URL
  expect_fail load_deploy_profile "$broken"
  export DEPLOY_RPC_URL=http://injected.invalid
  load_deploy_profile "$broken"
  assert_eq "$DEPLOY_RPC_URL" http://injected.invalid
  export DEPLOY_RPC_URL=http://injected.invalid
  load_deploy_profile "$FIXTURE"
  assert_eq "$DEPLOY_RPC_URL" http://127.0.0.1:8545
)

test_redaction() (
  local logged leaked
  logged="$(redacted_command forge script --private-key secret-key --mnemonics 'word word' \
    --mnemonic-passphrases secret-pass --private-keys second-key --rpc-url https://rpc.invalid/secret-jwt \
    --private-key=inline-key --rpc-url=https://rpc.invalid/inline-jwt --sender 0x1 'two words')"
  for leaked in secret-key 'word word' secret-pass second-key secret-jwt inline-key inline-jwt; do
    [[ "$logged" != *"$leaked"* ]] || fail "redacted command leaked $leaked"
  done
  [[ "$logged" == *'<redacted>'* ]] || fail "redaction marker missing"
  [[ "$logged" == 'forge script '* ]] || fail "command prefix changed"
  [[ "$logged" == *'--sender 0x1'* ]] || fail "non-secret arguments were dropped"
  [[ "$logged" == *'two\ words'* ]] || fail "arguments are not shell-quoted"

  # The exact arrays the runner builds never survive redaction either.
  build_wallet_args "$FIXTURE" deployer
  logged="$(redacted_command forge script "${FORGE_WALLET_ARGS[@]}")"
  [[ "$logged" != *"$DEV_KEY"* ]] || fail "private-key wallet arguments leaked"
  build_wallet_args "$(deployer_variant mnemonicRole)" deployer
  logged="$(redacted_command forge script "${FORGE_WALLET_ARGS[@]}")"
  [[ "$logged" != *"$DEV_MNEMONIC"* ]] || fail "mnemonic wallet arguments leaked"
)

# Feeds the exact arrays build_wallet_args produces to the real Forge CLI parser.
test_real_foundry_parsers() (
  local variant config
  for variant in deployer mnemonicRole mnemonicIndexRole mnemonicPathRole; do
    config="$(deployer_variant "$variant")"
    build_wallet_args "$config" deployer
    FOUNDRY_OUT="$temp_dir/forge-out" FOUNDRY_CACHE_PATH="$temp_dir/forge-cache" \
      forge script test/fixtures/WalletCliSmoke.s.sol:WalletCliSmoke --offline "${FORGE_WALLET_ARGS[@]}" >/dev/null \
      || fail "Forge rejected the $variant wallet arguments"
  done
)

# Profiles git would track: operator-local profiles are ignored by .gitignore, and the temporary
# Task profile exists only while this script runs.
committed_profiles() {
  local profile
  for profile in "$ROOT_DIR"/deploy-config/*/*.yaml; do
    [[ -f "$profile" ]] || continue
    case "$(basename "$profile")" in
      local-*.yaml) continue ;;
    esac
    printf '%s\n' "$profile"
  done
}

# Every committed profile declares exactly the role table and the same env keys, every wallet is
# structurally complete, and every committed secret is REPLACE_ME, or, in the development template
# only, a public Anvil value. A real key or mnemonic in deploy-config fails here before it is pushed.
test_committed_profiles() (
  local profile network chain_id expected_roles roles reference_envs envs role type field value count=0
  expected_roles="$(printf '%s\n' "${DEPLOY_WALLET_ROLES[@]}" | sort | tr '\n' ' ')"
  reference_envs="$(yq -r '.envs | keys | .[]' "$SEP_PROFILE" | sort | tr '\n' ' ')"
  while IFS= read -r profile; do
    count=$((count + 1))
    network="$(basename "$(dirname "$profile")")"
    case "$network" in
      mantle-mainnet) chain_id=5000 ;;
      mantle-sepolia) chain_id=5003 ;;
      *) fail "$network has no expected chain ID in this test" ;;
    esac
    resolve_config_yaml "$ROOT_DIR" "$network" "$(basename "$profile" .yaml)" >/dev/null
    DEPLOY_RPC_URL=http://injected.invalid load_deploy_profile "$profile"
    assert_eq "$DEPLOY_NETWORK_NAME" "$network"
    assert_eq "$DEPLOY_CHAIN_ID" "$chain_id"

    roles="$(yq -r '.wallets | keys | .[]' "$profile" | sort | tr '\n' ' ')"
    assert_eq "$roles" "$expected_roles"
    envs="$(yq -r '.envs | keys | .[]' "$profile" | sort | tr '\n' ' ')"
    assert_eq "$envs" "$reference_envs"
    (export_profile_envs "$profile") || fail "$profile envs do not export"

    for role in "${DEPLOY_WALLET_ROLES[@]}"; do
      type="$(ROLE="$role" yq -r '.wallets[strenv(ROLE)].type // ""' "$profile")"
      case "$type" in
        PRIVATE_KEY) field=privateKey ;;
        MNEMONIC) field=mnemonic ;;
        # A Ledger account is pinned explicitly, never left to the default index.
        LEDGER)
          field=mnemonicIndex
          ROLE="$role" yq -e '.wallets[strenv(ROLE)] | has("derivationPath")' "$profile" >/dev/null 2>&1 && field=derivationPath
          ;;
        AWS_KMS) field=awsKmsKeyId ;;
        *) fail "$profile wallet $role has unknown type $type" ;;
      esac
      for field in sender "$field"; do
        ROLE="$role" FIELD="$field" yq -e \
          '.wallets[strenv(ROLE)][strenv(FIELD)] != null and (.wallets[strenv(ROLE)][strenv(FIELD)] | tostring | length > 0)' \
          "$profile" >/dev/null || fail "$profile wallet $role is missing $field"
      done
      ROLE="$role" yq -e \
        '.wallets[strenv(ROLE)] | keys | all_c(test("^(type|sender|privateKey|mnemonic|mnemonicIndex|derivationPath|awsKmsKeyId)$"))' \
        "$profile" >/dev/null || fail "$profile wallet $role has an unknown field"
      for field in privateKey mnemonic; do
        value="$(ROLE="$role" FIELD="$field" yq -r '.wallets[strenv(ROLE)][strenv(FIELD)] // ""' "$profile")"
        [[ -z "$value" || "$value" == REPLACE_ME ]] && continue
        if [[ "$network" == mantle-sepolia ]]; then
          [[ "$field" == privateKey && "$value" == "$DEV_KEY" ]] && continue
          [[ "$field" == mnemonic && "$value" == "$DEV_MNEMONIC" ]] && continue
        fi
        fail "$profile wallet $role commits a non-placeholder $field"
      done
    done
  done < <(committed_profiles)
  assert_eq "$count" 2

  # The committed mainnet skeleton can never sign, and its placeholders stay placeholders.
  expect_fail validate_wallet_config "$MAINNET_PROFILE" deployer
  validate_wallet_config "$SEP_PROFILE" deployer || fail "the development template wallet is unusable"
)

# Every env key any committed profile declares must be in _clear_profile_script_environment.
# A key that is exported from a profile but never scrubbed lets a value set for one network survive
# into the next run against a different network, which is silent and chain-specific: the run looks
# normal and binds the wrong deployment. This is an invariant, not a spot check, so adding a key to
# a profile without registering it here fails immediately rather than on the day it matters.
test_every_profile_env_key_is_scrubbed() {
  local profile key missing=()
  for profile in "$ROOT_DIR"/deploy-config/*/*.yaml; do
    [[ -f "$profile" ]] || continue
    while IFS= read -r key; do
      [[ -n "$key" ]] || continue
      _profile_script_name "$key" || missing+=("$(basename "$(dirname "$profile")")/$(basename "$profile"):$key")
    done < <(yq -r '.envs // {} | keys | .[]' "$profile")
  done
  ((${#missing[@]} == 0)) \
    || fail "profile env keys missing from _profile_script_name: ${missing[*]}"
}

# The fake tools are written with literal $-expressions, which expand only when the tools run.
# shellcheck disable=SC2016
write_fake_task_tools() {
  local fake_bin="$temp_dir/fake-bin"
  mkdir -p "$fake_bin"
  # The fake cast records every RPC request and, when asked, fails the way cast does: by echoing
  # the endpoint. Wallet derivation still goes to the real binary, which never touches the network.
  cat >"$fake_bin/cast" <<'CAST'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == chain-id ]]; then
  printf '%s\n' "$*" >>"${FAKE_CAST_LOG:?}"
  if [[ "${FAKE_CAST_FAIL:-}" == 1 ]]; then
    printf 'Error: error sending request for url (%s)\n' "$3" >&2
    exit 1
  fi
  printf '%s\n' "${FAKE_CHAIN_ID:-5003}"
elif [[ "${1:-}" == rpc ]]; then
  method="$4"
  printf 'rpc %s\n' "$method" >>"${FAKE_CAST_LOG:?}"
  if [[ "${FAKE_RPC_FAILURE:-}" == "transport-$method" ]]; then
    printf 'Error: error sending request for url (%s)\n' "$3" >&2
    exit 1
  fi
  block_hash=0x2222222222222222222222222222222222222222222222222222222222222222
  case "$method" in
    eth_blockNumber)
      if [[ "${FAKE_RPC_FAILURE:-}" == snapshot ]]; then printf '"not-a-quantity"\n'; else printf '"0x20"\n'; fi
      ;;
    eth_getTransactionReceipt)
      if [[ "${FAKE_RPC_FAILURE:-}" == absent ]]; then printf 'null\n'; exit 0; fi
      tx="$5"; block=0x1f; status=0x1; destination=null
      case "${FAKE_RPC_FAILURE:-}" in
        unsuccessful) status=0x0 ;;
        receipt-call) destination='"0x1000000000000000000000000000000000000101"' ;;
        transaction) tx=0x3333333333333333333333333333333333333333333333333333333333333333 ;;
        future) block=0x21 ;;
        block) block=invalid ;;
      esac
      jq -cn --arg tx "$tx" --arg block "$block" --arg hash "$block_hash" --arg status "$status" --argjson destination "$destination" \
        '{status:$status, transactionHash:$tx, blockNumber:$block, blockHash:$hash, transactionIndex:"0x0", logs:[], to:$destination, contractAddress:"0x1000000000000000000000000000000000000101"}'
      ;;
    eth_getTransactionByHash)
      if [[ "${FAKE_RPC_FAILURE:-}" == transaction-null ]]; then printf 'null\n'; exit 0; fi
      destination=null
      [[ "${FAKE_RPC_FAILURE:-}" != transaction-call ]] || destination='"0x1000000000000000000000000000000000000101"'
      jq -cn --arg tx "$5" --arg hash "$block_hash" --argjson destination "$destination" \
        '{hash:$tx, to:$destination, blockNumber:"0x1f", blockHash:$hash, transactionIndex:"0x0"}'
      ;;
    eth_getBlockByNumber)
      [[ "${FAKE_RPC_FAILURE:-}" != canonical ]] || block_hash=0x3333333333333333333333333333333333333333333333333333333333333333
      jq -cn --arg hash "$block_hash" \
        '{number:"0x1f", hash:$hash, transactions:["0x1111111111111111111111111111111111111111111111111111111111111111"]}'
      ;;
    *) exit 1 ;;
  esac
else
  exec "$REAL_CAST_BIN" "$@"
fi
CAST
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'set -euo pipefail' \
    ': "${FAKE_FORGE_LOG:?}"' \
    '{' \
    '  printf "BEGIN\n"' \
    '  for key in BROADCAST_MODE BROADCAST_SENDER AWS_KMS_KEY_ID AWS_KMS_KEY_IDS FOUNDRY_PROFILE FOUNDRY_OPTIMIZER FOUNDRY_OPTIMIZER_RUNS FOUNDRY_EVM_VERSION FOUNDRY_ETH_RPC_URL DAPP_BUILD_OPTIMIZE ETH_RPC_URL ETH_FROM ETH_KEYSTORE ETH_PASSWORD foundry_optimizer_runs GOVERNANCE_MULTISIG OPERATOR_MULTISIG GUARDIAN ADAPTER_REGISTRY WRAPPED_NATIVE FEE_RECIPIENT ROUTER_ADDRESS ROUTER_MAX_INSTRUCTIONS ROUTER_MAX_JIT_CANDIDATES ROUTER_MAX_MERGE_INPUTS ROUTER_MAX_ROUTE_BYTES ROUTER_MAX_QUOTE_GAS ROUTER_QUOTE_GAS_RESERVE TIMELOCK ADAPTER_REGISTRY_GUARDIAN ADAPTER_MOE_CLASSIC_FACTORY ADAPTER_MOE_LB_FACTORY ADAPTER_AGNI_FACTORY ADAPTER_FLUXION_FACTORY ADAPTER_OKU_FACTORY ADAPTER_FUSIONX_FACTORY ADAPTER_MANTLE_PROPAMM_VENUE ROUTER_MANIFEST REGISTRY_MANIFEST ADAPTERS_MANIFEST BOOTSTRAP_CHECK_FILE BOOTSTRAP_VERIFY_FILE BOOTSTRAP_EXECUTION_TX BOOTSTRAP_RPC_EVIDENCE_FILE GOVERNANCE_MANIFEST GOVERNANCE_DEPLOYMENT_TX GOVERNANCE_RPC_EVIDENCE_FILE FEE_BPS FEE_POLICY_SALT FEE_POLICY_CHECK_FILE FEE_POLICY_VERIFY_FILE FEE_POLICY_EXECUTION_TX FEE_POLICY_RPC_EVIDENCE_FILE ENGINE_MANIFEST ENGINE_SWITCH_SALT ENGINE_SWITCH_CHECK_FILE ENGINE_SWITCH_VERIFY_FILE ENGINE_SWITCH_EXECUTION_TX ENGINE_SWITCH_RPC_EVIDENCE_FILE ADAPTER_REGISTRATION_MANIFEST ADAPTER_REGISTRATION_SOURCE ADAPTER_REGISTRATION_QUOTE_GAS ADAPTER_REGISTRATION_REVISION ADAPTER_REGISTRATION_SALT ADAPTER_REGISTRATION_CHECK_FILE ADAPTER_REGISTRATION_VERIFY_FILE ADAPTER_REGISTRATION_EXECUTION_TX ADAPTER_REGISTRATION_RPC_EVIDENCE_FILE SMOKE_FILE ADAPTER_MOE_CLASSIC_QUOTE_GAS ADAPTER_MOE_CLASSIC_REVISION ADAPTER_MOE_LB_QUOTE_GAS ADAPTER_MOE_LB_REVISION ADAPTER_AGNI_QUOTE_GAS ADAPTER_AGNI_REVISION ADAPTER_FLUXION_QUOTE_GAS ADAPTER_FLUXION_REVISION ADAPTER_OKU_QUOTE_GAS ADAPTER_OKU_REVISION ADAPTER_FUSIONX_QUOTE_GAS ADAPTER_FUSIONX_REVISION DEPLOYER_PRIVATE_KEY FUTURE_ROLE_PRIVATE_KEY FOUNDRY_MATCH_TEST RPC_URL DEPLOY_RPC_URL PROPAMM_FORK SEPOLIA_RPC_URL; do' \
    '    printf "ENV_%s=%s\n" "$key" "${!key-}"' \
    '  done' \
    '  evidence=${BOOTSTRAP_RPC_EVIDENCE_FILE:-${FEE_POLICY_RPC_EVIDENCE_FILE:-${ENGINE_SWITCH_RPC_EVIDENCE_FILE:-${ADAPTER_REGISTRATION_RPC_EVIDENCE_FILE:-${GOVERNANCE_RPC_EVIDENCE_FILE:-}}}}}' \
    '  if [[ -n "$evidence" ]]; then' \
    '    block=$(jq -r .verificationBlock "$evidence")' \
    '    tx=$(jq -r .receipt "$evidence" | jq -r .transactionHash)' \
    '    printf "EVIDENCE_BLOCK=%s\nEVIDENCE_TX=%s\n" "$block" "$tx"' \
    '  fi' \
    '  for arg in "$@"; do printf "ARG=%s\n" "$arg"; done' \
    '  printf "END\n"' \
    '} >>"$FAKE_FORGE_LOG"' \
    '[[ -z "${FAKE_FORGE_STDOUT-}" ]] || cat "$FAKE_FORGE_STDOUT"' \
    'exit "${FAKE_FORGE_EXIT:-0}"' >"$fake_bin/forge"
  chmod +x "$fake_bin/cast" "$fake_bin/forge"
  FAKE_BIN="$fake_bin"
  FAKE_FORGE_LOG="$temp_dir/forge.log"
  FAKE_CAST_LOG="$temp_dir/cast.log"
  REAL_CAST_BIN="$(command -v cast)"
  : >"$FAKE_FORGE_LOG"
  : >"$FAKE_CAST_LOG"
}

# The committed Sepolia profile with a local RPC and no task inputs filled.
prepare_bare_task_profile() {
  [[ -f "$SEP_PROFILE" ]] || fail "Mantle Sepolia profile missing"
  cp "$SEP_PROFILE" "$task_profile"
  yq -i '.network.rpcUrl = "http://task.invalid"' "$task_profile"
}

# The bare profile plus the one input each of the two runner-boundary tasks needs.
prepare_task_profile() {
  prepare_bare_task_profile
  ADDRESS="$TASK_ADDRESS" MUTATING="$MUTATING_INPUT" READ_ONLY="$READ_ONLY_INPUT" yq -i \
    '.envs[strenv(MUTATING)] = strenv(ADDRESS) | .envs[strenv(READ_ONLY)] = strenv(ADDRESS)' "$task_profile"
}

# Replaces the temporary profile's deployer with one fixture variant.
use_deployer_variant() {
  VARIANT="$1" FIXTURE="$FIXTURE" yq -i \
    '.wallets.deployer = (load(strenv(FIXTURE)) | .wallets[strenv(VARIANT)])' "$task_profile"
}

# Runs one command with the fake forge and cast first on PATH and the temporary profile selected.
# Leading NAME=value words go to env after the defaults, so a case can override any of them.
task_env() {
  : >"$FAKE_FORGE_LOG"
  : >"$FAKE_CAST_LOG"
  env PATH="$FAKE_BIN:$PATH" AWS_PROFILE=task-test REAL_CAST_BIN="$REAL_CAST_BIN" \
    FAKE_FORGE_LOG="$FAKE_FORGE_LOG" FAKE_CAST_LOG="$FAKE_CAST_LOG" \
    NETWORK=mantle-sepolia PROFILE="$task_profile_name" "$@"
}

# Calls the runner directly, the way the Taskfile does, so internal arguments can be exercised.
run_runner() (
  : >"$FAKE_FORGE_LOG"
  : >"$FAKE_CAST_LOG"
  export PATH="$FAKE_BIN:$PATH" AWS_PROFILE=task-test REAL_CAST_BIN FAKE_FORGE_LOG FAKE_CAST_LOG
  run_deploy_script "$ROOT_DIR" mantle-sepolia "$task_profile_name" "$@"
)

assert_log_line() {
  grep -Fx -- "$1" "$FAKE_FORGE_LOG" >/dev/null || fail "missing Forge log line: $1"
}

forge_calls() {
  grep -c '^BEGIN$' "$FAKE_FORGE_LOG" || true
}

forge_args() {
  sed -n 's/^ARG=//p' "$FAKE_FORGE_LOG"
}

# The run failed closed before its first RPC request and before Forge.
assert_no_tool_calls() {
  [[ ! -s "$FAKE_CAST_LOG" ]] || fail "$1 reached the RPC chain check"
  [[ ! -s "$FAKE_FORGE_LOG" ]] || fail "$1 reached Forge"
}

test_taskfile_public_surface_and_mappings() {
  [[ -f "$ROOT_DIR/Taskfile.yaml" ]] || fail "Taskfile.yaml missing"
  local actual_tasks expected_args
  actual_tasks="$(task --list --json | jq -r '.tasks[].name' | sort | tr '\n' ' ' | sed 's/ $//')"
  assert_eq "$actual_tasks" 'CalibrateGas Check CheckCoverage CheckE2E CheckFork CheckSepoliaFork Coverage DeployAdapterRegistry DeployAdapters DeployEngine DeployGovernance DeployPropAmmAdapter DeployRouter PrepareAdapterRegistrationBatch PrepareBootstrapBatch PrepareEngineSwitchBatch PrepareFeePolicyBatch SwapSmoke VerifyAdapterRegistration VerifyEngineSwitch VerifyFeePolicy VerifyGovernance VerifyRouterDeployment'

  task_env task CheckE2E -- --list >"$temp_dir/e2e-scenarios.txt"
  assert_no_tool_calls 'E2E scenario listing'
  grep -Fx 'split-merge' "$temp_dir/e2e-scenarios.txt" >/dev/null || fail 'E2E scenario catalog missing'

  prepare_task_profile
  task_env task "$MUTATING_TASK" -- --broadcast -vvvv >/dev/null
  assert_eq "$(forge_calls)" 1
  expected_args="$(printf '%s\n' script "$ROOT_DIR/$MUTATING_TARGET" \
    --rpc-url http://task.invalid --private-key "$DEV_KEY" --sender "$DEV_SENDER" --broadcast -vvvv)"
  assert_eq "$(forge_args)" "$expected_args"
  assert_log_line 'ENV_FOUNDRY_PROFILE=production'
  assert_log_line 'ENV_BROADCAST_MODE=EXTERNAL'
  assert_log_line "ENV_BROADCAST_SENDER=$DEV_SENDER"
  assert_log_line "ENV_$MUTATING_INPUT=$TASK_ADDRESS"
  assert_log_line 'ENV_DEPLOYER_PRIVATE_KEY='
  assert_eq "$(cat "$FAKE_CAST_LOG")" 'chain-id --rpc-url http://task.invalid'

  # Without --broadcast the mutating task is a Forge dry run with the same signer selection.
  task_env task "$MUTATING_TASK" >/dev/null
  expected_args="$(printf '%s\n' script "$ROOT_DIR/$MUTATING_TARGET" \
    --rpc-url http://task.invalid --private-key "$DEV_KEY" --sender "$DEV_SENDER")"
  assert_eq "$(forge_args)" "$expected_args"

  task_env task "$READ_ONLY_TASK" -- -vvvv >/dev/null
  assert_eq "$(forge_calls)" 1
  expected_args="$(printf '%s\n' script "$ROOT_DIR/$READ_ONLY_TARGET" \
    --rpc-url http://task.invalid -vvvv)"
  assert_eq "$(forge_args)" "$expected_args"
  assert_log_line 'ENV_FOUNDRY_PROFILE=production'
  assert_log_line 'ENV_BROADCAST_MODE='
  assert_log_line 'ENV_BROADCAST_SENDER='
  assert_log_line 'ENV_AWS_KMS_KEY_ID='
  assert_log_line "ENV_$READ_ONLY_INPUT=$TASK_ADDRESS"
  assert_eq "$(cat "$FAKE_CAST_LOG")" 'chain-id --rpc-url http://task.invalid'

  task_env task "$READ_ONLY_TASK" >/dev/null
  expected_args="$(printf '%s\n' script "$ROOT_DIR/$READ_ONLY_TARGET" \
    --rpc-url http://task.invalid)"
  assert_eq "$(forge_args)" "$expected_args"
}

# Router inputs must come from the selected profile; inherited dependency addresses never fill gaps.
test_router_task_profile_and_arguments() {
  local key expected_args
  local -a dependency_keys=(TIMELOCK GOVERNANCE_MULTISIG OPERATOR_MULTISIG GUARDIAN ADAPTER_REGISTRY WRAPPED_NATIVE)
  local -a limit_keys=(ROUTER_MAX_INSTRUCTIONS ROUTER_MAX_JIT_CANDIDATES ROUTER_MAX_MERGE_INPUTS
    ROUTER_MAX_ROUTE_BYTES ROUTER_MAX_QUOTE_GAS ROUTER_QUOTE_GAS_RESERVE)
  local -a router_keys=("${dependency_keys[@]}" "${limit_keys[@]}")
  prepare_task_profile
  expect_fail task_env GOVERNANCE_MULTISIG="$TASK_ADDRESS" task DeployRouter
  assert_no_tool_calls "DeployRouter without profile dependencies"
  fill_task_profile_envs "${router_keys[@]}"
  # Fee configuration belongs to the shared bootstrap batch, not the proxy deployment.
  yq -i 'del(.envs.FEE_RECIPIENT) | .envs.ROUTER_MAX_QUOTE_GAS = "1000000"' "$task_profile"
  task_env TIMELOCK=stale GOVERNANCE_MULTISIG=stale FEE_RECIPIENT=stale \
    ROUTER_MAX_QUOTE_GAS=123 task DeployRouter >/dev/null
  expected_args="$(printf '%s\n' script "$ROOT_DIR/script/router/DeployRouter.s.sol:DeployRouter" \
    --rpc-url http://task.invalid --private-key "$DEV_KEY" --sender "$DEV_SENDER")"
  assert_eq "$(forge_args)" "$expected_args"
  assert_log_line 'ENV_FOUNDRY_PROFILE=production'
  assert_log_line 'ENV_BROADCAST_MODE=EXTERNAL'
  assert_log_line "ENV_BROADCAST_SENDER=$DEV_SENDER"
  for key in "${dependency_keys[@]}"; do
    assert_log_line "ENV_$key=$TASK_ADDRESS"
  done
  assert_log_line 'ENV_FEE_RECIPIENT='
  assert_log_line 'ENV_ROUTER_MAX_INSTRUCTIONS=32'
  assert_log_line 'ENV_ROUTER_MAX_JIT_CANDIDATES=8'
  assert_log_line 'ENV_ROUTER_MAX_MERGE_INPUTS=4'
  assert_log_line 'ENV_ROUTER_MAX_ROUTE_BYTES=65536'
  assert_log_line 'ENV_ROUTER_MAX_QUOTE_GAS=1000000'
  assert_log_line 'ENV_ROUTER_QUOTE_GAS_RESERVE=50000'
  for key in "${router_keys[@]}"; do
    expect_task_requires_input DeployRouter "$key" "${router_keys[@]}"
  done
}

# Resource limits are rejected locally, before RPC access, including values too large for shell arithmetic.
test_router_resource_limits_fail_before_rpc() {
  local key value index
  local -a dependencies=(TIMELOCK GOVERNANCE_MULTISIG OPERATOR_MULTISIG GUARDIAN ADAPTER_REGISTRY WRAPPED_NATIVE)
  local -a limits=(ROUTER_MAX_INSTRUCTIONS ROUTER_MAX_JIT_CANDIDATES ROUTER_MAX_MERGE_INPUTS
    ROUTER_MAX_ROUTE_BYTES ROUTER_MAX_QUOTE_GAS ROUTER_QUOTE_GAS_RESERVE)
  local -a lower_invalid=(0 -1 1 63 0 29999)
  local -a upper_invalid=(65536 256 256 4294967296 4294967296 4294967296)
  for index in "${!limits[@]}"; do
    key="${limits[$index]}"
    for value in "${lower_invalid[$index]}" "${upper_invalid[$index]}" -1 1.5 true '1+1' 999999999999999999999999; do
      prepare_task_profile
      fill_task_profile_envs "${dependencies[@]}" "${limits[@]}"
      KEY="$key" VALUE="$value" yq -i '.envs[strenv(KEY)] = strenv(VALUE)' "$task_profile"
      expect_fail task_env task DeployRouter -- --broadcast
      assert_no_tool_calls "DeployRouter with invalid $key"
    done
  done

  # Zero additional JIT candidates is valid; custom limits must reach Forge verbatim.
  prepare_task_profile
  fill_task_profile_envs "${dependencies[@]}" "${limits[@]}"
  yq -i '.envs.ROUTER_MAX_INSTRUCTIONS = "48" |
    .envs.ROUTER_MAX_JIT_CANDIDATES = "0" | .envs.ROUTER_MAX_MERGE_INPUTS = "5" |
    .envs.ROUTER_MAX_ROUTE_BYTES = "8192" | .envs.ROUTER_MAX_QUOTE_GAS = "10000000" |
    .envs.ROUTER_QUOTE_GAS_RESERVE = "90000"' "$task_profile"
  task_env task DeployRouter >/dev/null
  assert_log_line 'ENV_ROUTER_MAX_INSTRUCTIONS=48'
  assert_log_line 'ENV_ROUTER_MAX_JIT_CANDIDATES=0'
  assert_log_line 'ENV_ROUTER_MAX_MERGE_INPUTS=5'
  assert_log_line 'ENV_ROUTER_MAX_ROUTE_BYTES=8192'
  assert_log_line 'ENV_ROUTER_MAX_QUOTE_GAS=10000000'
  assert_log_line 'ENV_ROUTER_QUOTE_GAS_RESERVE=90000'

  # The full uint8 merge limit is configurable, independently of other route limits.
  yq -i '.envs.ROUTER_MAX_MERGE_INPUTS = "255"' "$task_profile"
  task_env task DeployRouter >/dev/null
  assert_log_line 'ENV_ROUTER_MAX_MERGE_INPUTS=255'
}

# A replacement Engine takes only the Router address and the six limits, all from the profile, and
# rejects malformed limits locally before RPC access.
test_engine_task_profile_and_arguments() {
  local key value expected_args
  local -a engine_keys=(ROUTER_ADDRESS ROUTER_MAX_INSTRUCTIONS ROUTER_MAX_JIT_CANDIDATES ROUTER_MAX_MERGE_INPUTS
    ROUTER_MAX_ROUTE_BYTES ROUTER_MAX_QUOTE_GAS ROUTER_QUOTE_GAS_RESERVE)
  prepare_task_profile
  fill_task_profile_envs "${engine_keys[@]}"
  yq -i '.envs.ROUTER_MAX_QUOTE_GAS = "20000000"' "$task_profile"
  task_env ROUTER_ADDRESS=stale ROUTER_MAX_QUOTE_GAS=123 task DeployEngine >/dev/null
  expected_args="$(printf '%s\n' script "$ROOT_DIR/script/router/DeployEngine.s.sol:DeployEngine" \
    --rpc-url http://task.invalid --private-key "$DEV_KEY" --sender "$DEV_SENDER")"
  assert_eq "$(forge_args)" "$expected_args"
  assert_log_line 'ENV_FOUNDRY_PROFILE=production'
  assert_log_line "ENV_ROUTER_ADDRESS=$TASK_ADDRESS"
  assert_log_line 'ENV_ROUTER_MAX_QUOTE_GAS=20000000'
  for key in "${engine_keys[@]}"; do
    expect_task_requires_input DeployEngine "$key" "${engine_keys[@]}"
  done
  for value in 0 1.5 '1+1' 4294967296; do
    prepare_task_profile
    fill_task_profile_envs "${engine_keys[@]}"
    VALUE="$value" yq -i '.envs.ROUTER_MAX_INSTRUCTIONS = strenv(VALUE)' "$task_profile"
    expect_fail task_env task DeployEngine -- --broadcast
    assert_no_tool_calls "DeployEngine with invalid ROUTER_MAX_INSTRUCTIONS $value"
  done
}

# Uses explicit resource limits for Router inputs and a fixture address for other task inputs.
fill_task_profile_envs() {
  local key value
  for key in "$@"; do
    case "$key" in
      GOVERNANCE_DELAY_SECONDS) value=60 ;;
      ROUTER_MAX_INSTRUCTIONS) value=32 ;;
      ROUTER_MAX_JIT_CANDIDATES) value=8 ;;
      ROUTER_MAX_MERGE_INPUTS) value=4 ;;
      ROUTER_MAX_ROUTE_BYTES) value=65536 ;;
      ROUTER_MAX_QUOTE_GAS) value=2000000 ;;
      ROUTER_QUOTE_GAS_RESERVE) value=50000 ;;
      *) value="$TASK_ADDRESS" ;;
    esac
    KEY="$key" VALUE="$value" yq -i '.envs[strenv(KEY)] = strenv(VALUE)' "$task_profile"
  done
}

# Usage: expect_task_requires_input TASK INPUT KEYS...
# KEYS are all of TASK's inputs. With every other key filled, TASK must stop before any RPC request
# or Forge call when INPUT is a placeholder or absent from the profile, even though the shell exports
# a value for it.
expect_task_requires_input() {
  local task_name="$1" input="$2" mode
  shift 2
  for mode in placeholder absent; do
    prepare_bare_task_profile
    fill_task_profile_envs "$@"
    if [[ "$mode" == placeholder ]]; then
      KEY="$input" yq -i '.envs[strenv(KEY)] = "REPLACE_ME"' "$task_profile"
    else
      KEY="$input" yq -i 'del(.envs[strenv(KEY)])' "$task_profile"
    fi
    expect_fail task_env "$input=$TASK_ADDRESS" task "$task_name"
    assert_no_tool_calls "$task_name with $input $mode"
  done
}

# Registry and adapter inputs must come from the selected profile; inherited values never fill gaps.
# Each task needs every one of its own inputs and none of the other task's.
test_adapter_task_profiles_and_arguments() {
  local key expected_args
  local -a registry_keys=(TIMELOCK GOVERNANCE_MULTISIG ADAPTER_REGISTRY_GUARDIAN)
  local -a factory_keys=(ADAPTER_MOE_CLASSIC_FACTORY ADAPTER_MOE_LB_FACTORY ADAPTER_AGNI_FACTORY
    ADAPTER_FLUXION_FACTORY ADAPTER_OKU_FACTORY ADAPTER_FUSIONX_FACTORY)

  # The registry runs with its own inputs while the factories stay placeholders.
  prepare_task_profile
  fill_task_profile_envs "${registry_keys[@]}"
  task_env TIMELOCK=stale ADAPTER_REGISTRY_GUARDIAN=stale task DeployAdapterRegistry >/dev/null
  expected_args="$(printf '%s\n' script "$ROOT_DIR/script/adapter/DeployAdapterRegistry.s.sol:DeployAdapterRegistry" \
    --rpc-url http://task.invalid --private-key "$DEV_KEY" --sender "$DEV_SENDER")"
  assert_eq "$(forge_args)" "$expected_args"
  assert_log_line 'ENV_FOUNDRY_PROFILE=production'
  assert_log_line 'ENV_BROADCAST_MODE=EXTERNAL'
  assert_log_line "ENV_BROADCAST_SENDER=$DEV_SENDER"
  for key in "${registry_keys[@]}"; do
    assert_log_line "ENV_$key=$TASK_ADDRESS"
  done
  for key in "${registry_keys[@]}"; do
    expect_task_requires_input DeployAdapterRegistry "$key" "${registry_keys[@]}"
  done

  # The adapters run with the factories alone, as on mainnet before the governance step.
  prepare_task_profile
  fill_task_profile_envs "${factory_keys[@]}"
  task_env ADAPTER_OKU_FACTORY=stale task DeployAdapters -- --broadcast >/dev/null
  expected_args="$(printf '%s\n' script "$ROOT_DIR/script/adapter/DeployAdapters.s.sol:DeployAdapters" \
    --rpc-url http://task.invalid --private-key "$DEV_KEY" --sender "$DEV_SENDER" --broadcast)"
  assert_eq "$(forge_args)" "$expected_args"
  for key in "${factory_keys[@]}"; do
    assert_log_line "ENV_$key=$TASK_ADDRESS"
  done
  for key in "${factory_keys[@]}"; do
    expect_task_requires_input DeployAdapters "$key" "${factory_keys[@]}"
  done

  # The PropAMM pair needs its Venue alone and none of the six factories.
  prepare_task_profile
  fill_task_profile_envs ADAPTER_MANTLE_PROPAMM_VENUE
  task_env ADAPTER_MANTLE_PROPAMM_VENUE=stale task DeployPropAmmAdapter -- --broadcast >/dev/null
  expected_args="$(printf '%s\n' script "$ROOT_DIR/script/adapter/DeployPropAmmAdapter.s.sol:DeployPropAmmAdapter" \
    --rpc-url http://task.invalid --private-key "$DEV_KEY" --sender "$DEV_SENDER" --broadcast)"
  assert_eq "$(forge_args)" "$expected_args"
  assert_log_line "ENV_ADAPTER_MANTLE_PROPAMM_VENUE=$TASK_ADDRESS"
  expect_task_requires_input DeployPropAmmAdapter ADAPTER_MANTLE_PROPAMM_VENUE ADAPTER_MANTLE_PROPAMM_VENUE
}

# Bootstrap preparation and pre-execution checks never select a signer or broadcast.
test_bootstrap_task_profiles_and_arguments() {
  local key bad_arg expected_args
  local -a keys=(ROUTER_MANIFEST REGISTRY_MANIFEST ADAPTERS_MANIFEST FEE_RECIPIENT
    ADAPTER_MOE_CLASSIC_QUOTE_GAS ADAPTER_MOE_CLASSIC_REVISION
    ADAPTER_MOE_LB_QUOTE_GAS ADAPTER_MOE_LB_REVISION ADAPTER_AGNI_QUOTE_GAS ADAPTER_AGNI_REVISION
    ADAPTER_FLUXION_QUOTE_GAS ADAPTER_FLUXION_REVISION ADAPTER_OKU_QUOTE_GAS ADAPTER_OKU_REVISION
    ADAPTER_FUSIONX_QUOTE_GAS ADAPTER_FUSIONX_REVISION)
  prepare_task_profile
  fill_task_profile_envs "${keys[@]}"
  # Read-only preparation must work without a usable deployer wallet.
  yq -i '.wallets.deployer.privateKey = "REPLACE_ME"' "$task_profile"
  task_env ROUTER_MANIFEST=stale REGISTRY_MANIFEST=stale ADAPTERS_MANIFEST=stale \
    BOOTSTRAP_CHECK_FILE=stale ADAPTER_MOE_CLASSIC_QUOTE_GAS=stale ADAPTER_MOE_CLASSIC_REVISION=stale \
    BROADCAST_MODE=EXTERNAL DEPLOYER_PRIVATE_KEY=stale task PrepareBootstrapBatch >/dev/null
  expected_args="$(printf '%s\n' script "$ROOT_DIR/script/router/PrepareBootstrapBatch.s.sol:PrepareBootstrapBatch" \
    --rpc-url http://task.invalid)"
  assert_eq "$(forge_args)" "$expected_args"
  assert_log_line 'ENV_FOUNDRY_PROFILE=production'
  assert_log_line 'ENV_BROADCAST_MODE='
  assert_log_line 'ENV_BROADCAST_SENDER='
  assert_log_line 'ENV_DEPLOYER_PRIVATE_KEY='
  assert_log_line 'ENV_BOOTSTRAP_CHECK_FILE='
  for key in "${keys[@]}"; do
    assert_log_line "ENV_$key=$TASK_ADDRESS"
    _profile_script_name "$key" || fail "bootstrap input $key is not scrubbed"
  done
  for key in "${keys[@]}"; do
    expect_task_requires_input PrepareBootstrapBatch "$key" "${keys[@]}"
  done
  prepare_task_profile
  fill_task_profile_envs "${keys[@]}"
  for bad_arg in --broadcast --verify; do
    expect_fail task_env task PrepareBootstrapBatch -- "$bad_arg"
    assert_no_tool_calls "PrepareBootstrapBatch $bad_arg"
  done

  # Check mode reads the frozen batch; it needs no generation inputs or wallet.
  prepare_task_profile
  yq -i '.envs = {"GOVERNANCE_DELAY_SECONDS": 60, "BOOTSTRAP_CHECK_FILE": "deployments/reviewed-batch.json"} | del(.wallets)' "$task_profile"
  task_env BOOTSTRAP_CHECK_FILE=stale ROUTER_MANIFEST=stale ADAPTER_AGNI_REVISION=stale \
    task PrepareBootstrapBatch >/dev/null
  assert_eq "$(forge_args)" "$expected_args"
  assert_log_line 'ENV_BOOTSTRAP_CHECK_FILE=deployments/reviewed-batch.json'
  assert_log_line 'ENV_ROUTER_MANIFEST='
  assert_log_line 'ENV_ADAPTER_AGNI_REVISION='
  assert_log_line 'ENV_BROADCAST_MODE='
  assert_log_line 'ENV_BROADCAST_SENDER='
  yq -i '.envs.BOOTSTRAP_CHECK_FILE = "REPLACE_ME"' "$task_profile"
  expect_fail task_env task PrepareBootstrapBatch
  assert_no_tool_calls 'bootstrap check with a placeholder batch file'
}

# Post-bootstrap acceptance needs only the frozen batch and its actual execution transaction.
# Neither a stale shell value nor wallet credentials may change which deployment is verified.
test_router_verification_task_profiles_and_arguments() {
  local key bad_arg expected_args evidence_file failure output
  local execution_tx=0x1111111111111111111111111111111111111111111111111111111111111111
  local -a keys=(BOOTSTRAP_VERIFY_FILE BOOTSTRAP_EXECUTION_TX)
  prepare_task_profile
  EXECUTION_TX="$execution_tx" yq -i '.envs = {
    "GOVERNANCE_DELAY_SECONDS": 60,
      "BOOTSTRAP_VERIFY_FILE": "deployments/reviewed-bootstrap.json",
      "BOOTSTRAP_EXECUTION_TX": strenv(EXECUTION_TX)
    } | del(.wallets)' "$task_profile"
  task_env BOOTSTRAP_VERIFY_FILE=stale BOOTSTRAP_EXECUTION_TX=stale BOOTSTRAP_CHECK_FILE=stale \
    ROUTER_MANIFEST=stale REGISTRY_MANIFEST=stale ADAPTERS_MANIFEST=stale BOOTSTRAP_RPC_EVIDENCE_FILE=stale \
    BROADCAST_MODE=EXTERNAL BROADCAST_SENDER="$DEV_SENDER" DEPLOYER_PRIVATE_KEY=stale \
    ETH_KEYSTORE=stale ETH_PASSWORD=stale AWS_KMS_KEY_ID=stale \
    task VerifyRouterDeployment -- -vvvv >/dev/null
  expected_args="$(printf '%s\n' script "$ROOT_DIR/script/router/VerifyRouterDeployment.s.sol:VerifyRouterDeployment" \
    --rpc-url http://task.invalid --fork-block-number 32 -vvvv)"
  assert_eq "$(forge_calls)" 1
  assert_eq "$(forge_args)" "$expected_args"
  assert_log_line 'ENV_FOUNDRY_PROFILE=production'
  assert_log_line 'ENV_BOOTSTRAP_VERIFY_FILE=deployments/reviewed-bootstrap.json'
  assert_log_line "ENV_BOOTSTRAP_EXECUTION_TX=$execution_tx"
  assert_log_line 'EVIDENCE_BLOCK=32'
  assert_log_line "EVIDENCE_TX=$execution_tx"
  evidence_file="$(sed -n 's/^ENV_BOOTSTRAP_RPC_EVIDENCE_FILE=//p' "$FAKE_FORGE_LOG")"
  [[ "$evidence_file" == "$ROOT_DIR/deployments/.router-verify."* && ! -e "$evidence_file" ]] \
    || fail 'verification did not remove its temporary RPC evidence after success'
  for key in BROADCAST_MODE BROADCAST_SENDER DEPLOYER_PRIVATE_KEY ETH_KEYSTORE ETH_PASSWORD AWS_KMS_KEY_ID \
    BOOTSTRAP_CHECK_FILE ROUTER_MANIFEST REGISTRY_MANIFEST ADAPTERS_MANIFEST; do
    assert_log_line "ENV_$key="
  done
  assert_eq "$(cat "$FAKE_CAST_LOG")" "$(printf '%s\n' 'chain-id --rpc-url http://task.invalid' \
    'rpc eth_blockNumber' 'rpc eth_getTransactionReceipt' 'rpc eth_getBlockByNumber')"

  # RPC failures and invalid responses must never reach Forge; endpoint diagnostics stay private.
  yq -i '.network.rpcUrl = "http://task.invalid/private-rpc-token"' "$task_profile"
  for failure in transport-eth_blockNumber transport-eth_getTransactionReceipt transport-eth_getBlockByNumber \
    snapshot absent unsuccessful transaction future block canonical; do
    output="$(task_env "FAKE_RPC_FAILURE=$failure" task VerifyRouterDeployment 2>&1 || true)"
    [[ ! -s "$FAKE_FORGE_LOG" ]] || fail "invalid verification evidence reached Forge: $failure"
    [[ "$output" != *private-rpc-token* ]] || fail "verification RPC failure exposed endpoint: $failure"
  done
  expect_fail task_env FAKE_FORGE_EXIT=1 task VerifyRouterDeployment
  evidence_file="$(sed -n 's/^ENV_BOOTSTRAP_RPC_EVIDENCE_FILE=//p' "$FAKE_FORGE_LOG")"
  [[ -n "$evidence_file" && ! -e "$evidence_file" ]] \
    || fail 'verification did not remove its temporary RPC evidence after Forge failure'
  for key in "${keys[@]}"; do
    _profile_script_name "$key" || fail "verification input $key is not scrubbed"
    expect_task_requires_input VerifyRouterDeployment "$key" "${keys[@]}"
  done

  prepare_task_profile
  fill_task_profile_envs "${keys[@]}"
  for bad_arg in --broadcast --verify --private-key --sender --fork-block-number; do
    expect_fail task_env task VerifyRouterDeployment -- "$bad_arg"
    assert_no_tool_calls "VerifyRouterDeployment $bad_arg"
  done
  yq -i '.envs.BOOTSTRAP_RPC_EVIDENCE_FILE = "deployments/forged-receipt.json"' "$task_profile"
  expect_fail task_env task VerifyRouterDeployment
  assert_no_tool_calls 'profile-supplied RPC evidence'

  # The following task must not inherit the previous verification's environment.
  prepare_task_profile
  task_env BOOTSTRAP_VERIFY_FILE=stale BOOTSTRAP_EXECUTION_TX=stale BOOTSTRAP_RPC_EVIDENCE_FILE=stale \
    task "$READ_ONLY_TASK" >/dev/null
  assert_log_line 'ENV_BOOTSTRAP_VERIFY_FILE='
  assert_log_line 'ENV_BOOTSTRAP_EXECUTION_TX='
  assert_log_line 'ENV_BOOTSTRAP_RPC_EVIDENCE_FILE='
}

# Each wallet type reaches Forge as exactly one signer selection through the full Task path.
test_task_wallet_types() {
  local variant wallet_args
  for variant in mnemonicIndexRole mnemonicPathRole ledgerRole ledgerPathRole kmsRole; do
    prepare_task_profile
    use_deployer_variant "$variant"
    task_env AWS_KMS_KEY_IDS=stale-many task "$MUTATING_TASK" -- --broadcast >/dev/null
    assert_eq "$(forge_calls)" 1
    case "$variant" in
      mnemonicIndexRole)
        wallet_args="$(printf '%s\n' --mnemonics "$DEV_MNEMONIC" --mnemonic-indexes 10 \
          --sender 0xBcd4042DE499D14e55001CcbB24a551F3b954096)"
        ;;
      mnemonicPathRole)
        wallet_args="$(printf '%s\n' --mnemonics "$DEV_MNEMONIC" --mnemonic-derivation-paths "m/44'/60'/0'/0/0" \
          --sender "$DEV_SENDER")"
        ;;
      ledgerRole)
        wallet_args="$(printf '%s\n' --ledger --mnemonic-indexes 0 --sender 0x1000000000000000000000000000000000000001)"
        ;;
      ledgerPathRole)
        wallet_args="$(printf '%s\n' --ledger --mnemonic-derivation-paths "m/44'/60'/0'/0/0" \
          --sender 0x1000000000000000000000000000000000000002)"
        ;;
      kmsRole)
        wallet_args="$(printf '%s\n' --aws --sender 0x1000000000000000000000000000000000000003)"
        assert_log_line 'ENV_AWS_KMS_KEY_ID=00000000-0000-0000-0000-000000000001'
        ;;
    esac
    assert_eq "$(forge_args)" "$(printf '%s\n%s\n%s\n%s\n%s\n%s\n' script \
      "$ROOT_DIR/$MUTATING_TARGET" --rpc-url http://task.invalid \
      "$wallet_args" --broadcast)"
    assert_log_line 'ENV_AWS_KMS_KEY_IDS='
    assert_log_line 'ENV_BROADCAST_MODE=EXTERNAL'
    assert_log_line "ENV_BROADCAST_SENDER=$(yq -r '.wallets.deployer.sender' "$task_profile")"
    [[ "$variant" == kmsRole ]] || assert_log_line 'ENV_AWS_KMS_KEY_ID='
  done
}

test_read_only_tasks_reject_mutating_cli_flags() {
  prepare_task_profile
  local bad_arg
  for bad_arg in --broadcast --verify; do
    expect_fail task_env task "$READ_ONLY_TASK" -- "$bad_arg"
    assert_no_tool_calls "$READ_ONLY_TASK $bad_arg"
    expect_fail task_env task "$READ_ONLY_TASK" -- -vvvv "$bad_arg"
    assert_no_tool_calls "$READ_ONLY_TASK -vvvv $bad_arg"
  done
}

test_taskfile_fail_closed_boundaries() {
  prepare_task_profile

  # The chain check is the last gate before Forge, so a mismatch reaches cast but never Forge.
  local task_name chain_id
  for task_name in "$MUTATING_TASK" "$READ_ONLY_TASK"; do
    for chain_id in 5000 not-a-chain-id; do
      expect_fail task_env FAKE_CHAIN_ID="$chain_id" task "$task_name"
      [[ -s "$FAKE_CAST_LOG" ]] || fail "$task_name did not check the RPC chain ID"
      [[ ! -s "$FAKE_FORGE_LOG" ]] || fail "$task_name chain ID $chain_id reached Forge"
    done
  done

  local bad_arg
  for task_name in "$MUTATING_TASK" "$READ_ONLY_TASK"; do
    for bad_arg in --resume '--rpc-url=x' '--sig=other()' --private-key=0x01 --sender --ffi --skip-simulation \
      "--broadcast;touch $temp_dir/task-injected" "\$(touch $temp_dir/task-injected)"; do
      expect_fail task_env task "$task_name" -- "$bad_arg"
      assert_no_tool_calls "$task_name $bad_arg"
    done
  done
  [[ ! -e "$temp_dir/task-injected" ]] || fail "CLI argument was evaluated as shell syntax"

  # Placeholders and missing values fail closed before the first RPC request.
  local value
  for value in REPLACE_ME ''; do
    prepare_task_profile
    KEY="$READ_ONLY_INPUT" VALUE="$value" yq -i '.envs[strenv(KEY)] = strenv(VALUE)' "$task_profile"
    expect_fail task_env task "$READ_ONLY_TASK"
    assert_no_tool_calls "$READ_ONLY_INPUT=[$value]"
  done
  prepare_task_profile
  KEY="$READ_ONLY_INPUT" yq -i 'del(.envs[strenv(KEY)])' "$task_profile"
  expect_fail task_env "$READ_ONLY_INPUT=deployments/inherited.json" task "$READ_ONLY_TASK"
  assert_no_tool_calls "inherited $READ_ONLY_INPUT replacing a missing YAML key"
  # The mutating task does not take that input, and an inherited one never reaches it either.
  task_env "$READ_ONLY_INPUT=deployments/inherited.json" task "$MUTATING_TASK" -- --broadcast >/dev/null
  assert_log_line "ENV_$READ_ONLY_INPUT="

  local field
  for field in sender privateKey; do
    prepare_task_profile
    FIELD="$field" yq -i '.wallets.deployer[strenv(FIELD)] = "REPLACE_ME"' "$task_profile"
    expect_fail task_env task "$MUTATING_TASK" -- --broadcast
    assert_no_tool_calls "REPLACE_ME deployer $field"
  done
  prepare_task_profile
  yq -i '.wallets.deployer.sender = "0x1000000000000000000000000000000000000009"' "$task_profile"
  expect_fail task_env task "$MUTATING_TASK" -- --broadcast
  assert_no_tool_calls "deployer sender mismatch"

  prepare_task_profile
  yq -i '.network.name = "mantle-mainnet"' "$task_profile"
  expect_fail task_env task "$MUTATING_TASK" -- --broadcast
  assert_no_tool_calls "network/profile name mismatch"

  prepare_task_profile
  yq -i '.network.chainId = "five thousand"' "$task_profile"
  expect_fail task_env task "$READ_ONLY_TASK"
  assert_no_tool_calls "non-numeric profile chain ID"

  local reserved
  for reserved in DEPLOY_CHAIN_ID DEPLOY_CONFIG_YAML FOUNDRY_PROFILE BROADCAST_SENDER DEPLOYER_PRIVATE_KEY; do
    prepare_task_profile
    KEY="$reserved" yq -i '.envs[strenv(KEY)] = "5000"' "$task_profile"
    expect_fail task_env task "$READ_ONLY_TASK"
    assert_no_tool_calls "reserved env key $reserved"
  done

  # NETWORK and PROFILE select a file, so traversal, aliases and unknown names fail first.
  prepare_task_profile
  local selector
  for selector in NETWORK=../deploy-config/mantle-sepolia NETWORK=/tmp NETWORK=missing-network NETWORK= \
    "PROFILE=../mantle-sepolia/$task_profile_name" "PROFILE=$task_profile_name.yaml" PROFILE=missing; do
    expect_fail task_env "$selector" task "$READ_ONLY_TASK"
    assert_no_tool_calls "$selector"
  done

  # The runner's internal arguments fail closed too, although only the Taskfile supplies them.
  expect_fail run_runner sideways deployer "$MUTATING_TARGET"
  assert_no_tool_calls "unknown runner mode"
  expect_fail run_runner read-only deployer "$READ_ONLY_TARGET"
  assert_no_tool_calls "read-only runner given a wallet role"
  expect_fail run_runner mutating NONE "$MUTATING_TARGET"
  assert_no_tool_calls "mutating runner without a wallet role"
  expect_fail run_runner mutating deployer script/Unlisted.s.sol:Unlisted
  assert_no_tool_calls "unlisted script target"
}

test_runtime_rpc_injection() {
  prepare_task_profile
  yq -i 'del(.network.rpcUrl)' "$task_profile"
  expect_fail task_env task "$READ_ONLY_TASK"
  assert_no_tool_calls "missing rpcUrl"
  task_env DEPLOY_RPC_URL=http://injected.invalid task "$READ_ONLY_TASK" >/dev/null
  assert_eq "$(cat "$FAKE_CAST_LOG")" 'chain-id --rpc-url http://injected.invalid'
  assert_log_line 'ARG=http://injected.invalid'
  task_env DEPLOY_RPC_URL=http://injected.invalid task "$MUTATING_TASK" -- --broadcast >/dev/null
  assert_log_line 'ARG=http://injected.invalid'

  # A committed profile value still wins over the injected endpoint.
  prepare_task_profile
  task_env DEPLOY_RPC_URL=http://injected.invalid task "$READ_ONLY_TASK" >/dev/null
  assert_eq "$(cat "$FAKE_CAST_LOG")" 'chain-id --rpc-url http://task.invalid'
  ! grep -Fq injected "$FAKE_FORGE_LOG" || fail "the injected endpoint overrode the profile rpcUrl"
}

# The .env guard runs inside the runner, before the first RPC request or Forge call. A temporary
# project root with a copied profile proves it without touching this checkout's own .env: the run
# succeeds without a .env, and then even a harmless one stops it.
test_runner_refuses_project_dotenv() (
  local root="$temp_dir/dotenv-runner" output
  prepare_task_profile
  mkdir -p "$root/deploy-config/mantle-sepolia"
  cp "$task_profile" "$root/deploy-config/mantle-sepolia/default.yaml"
  export PATH="$FAKE_BIN:$PATH" AWS_PROFILE=task-test REAL_CAST_BIN FAKE_FORGE_LOG FAKE_CAST_LOG
  : >"$FAKE_FORGE_LOG"
  : >"$FAKE_CAST_LOG"
  run_deploy_script "$root" mantle-sepolia default read-only NONE "$READ_ONLY_TARGET" \
    >/dev/null || fail "the runner failed without a .env"
  assert_eq "$(forge_calls)" 1
  printf '%s\n' 'ETHERSCAN_API_KEY=x' >"$root/.env"
  : >"$FAKE_FORGE_LOG"
  : >"$FAKE_CAST_LOG"
  if output="$(run_deploy_script "$root" mantle-sepolia default read-only NONE \
    "$READ_ONLY_TARGET" 2>&1)"; then
    fail "a harmless .env did not stop the runner"
  fi
  assert_dotenv_refusal "$output" "$root/.env"
  assert_no_tool_calls "a read-only task with a harmless .env"
  printf '\357\273\277%s\n' 'FOUNDRY_OPTIMIZER_RUNS=777' >"$root/.env"
  : >"$FAKE_FORGE_LOG"
  : >"$FAKE_CAST_LOG"
  if output="$(run_deploy_script "$root" mantle-sepolia default mutating deployer \
    "$MUTATING_TARGET" --broadcast 2>&1)"; then
    fail "a .env with a byte-order mark did not stop the runner"
  fi
  assert_dotenv_refusal "$output" "$root/.env"
  assert_no_tool_calls "a mutating task with a byte-order-mark .env"
)

test_parent_tool_environment_is_cleared() {
  prepare_task_profile
  local task_name name
  for task_name in "$MUTATING_TASK" "$READ_ONLY_TASK"; do
    task_env FOUNDRY_PROFILE=malicious FOUNDRY_OPTIMIZER=false FOUNDRY_OPTIMIZER_RUNS=1 FOUNDRY_EVM_VERSION=paris \
      FOUNDRY_ETH_RPC_URL=http://stale.invalid DAPP_BUILD_OPTIMIZE=0 ETH_RPC_URL=http://stale.invalid \
      ETH_FROM=0x1000000000000000000000000000000000000001 ETH_KEYSTORE=/tmp/stale-keystore ETH_PASSWORD=stale \
      DEPLOYER_PRIVATE_KEY=0x01 FUTURE_ROLE_PRIVATE_KEY=0x02 foundry_optimizer_runs=1 \
      task "$task_name" -- -vvvv >/dev/null
    assert_eq "$(forge_calls)" 1
    assert_log_line 'ENV_FOUNDRY_PROFILE=production'
    for name in FOUNDRY_OPTIMIZER FOUNDRY_OPTIMIZER_RUNS FOUNDRY_EVM_VERSION FOUNDRY_ETH_RPC_URL DAPP_BUILD_OPTIMIZE \
      ETH_RPC_URL ETH_FROM ETH_KEYSTORE ETH_PASSWORD DEPLOYER_PRIVATE_KEY FUTURE_ROLE_PRIVATE_KEY foundry_optimizer_runs; do
      assert_log_line "ENV_$name="
    done
  done
}

# Writes a Forge --json result for the Sepolia suite: COUNT tests, the first with status FIRST.
write_sepolia_results() {
  jq -n --arg suite 'test/adapter/MantleSepoliaPropAmmFork.t.sol:MantleSepoliaPropAmmForkTest' \
    --argjson count "$1" --arg first "$2" \
    '{($suite): {test_results: ([range($count)] | map({key: "testFork\(.)()",
      value: {status: (if . == 0 then $first else "Success" end)}}) | from_entries)}}' >"$3"
}

# task CheckSepoliaFork gets the same isolation as task CheckFork: no inherited tool setting reaches Forge, so
# the verified bytecode is the release build, and a project .env stops it before Forge. Forge exits 0 when no
# test is selected, so only six successful suite results pass.
test_sepolia_fork_task_isolates_forge() {
  local results="$temp_dir/sepolia-results.json" name variant count status output root
  write_sepolia_results 6 Success "$results"
  task_env FAKE_FORGE_STDOUT="$results" FOUNDRY_PROFILE=malicious FOUNDRY_OPTIMIZER_RUNS=777 \
    foundry_optimizer_runs=777 FOUNDRY_EVM_VERSION=paris FOUNDRY_MATCH_TEST=NoSuchTest DAPP_BUILD_OPTIMIZE=0 \
    ETH_RPC_URL=http://stale.invalid RPC_URL=http://stale.invalid DEPLOY_RPC_URL=http://stale.invalid \
    DEPLOYER_PRIVATE_KEY=0x01 PROPAMM_FORK=false SEPOLIA_RPC_URL=http://archive.invalid \
    task CheckSepoliaFork >/dev/null
  assert_eq "$(forge_calls)" 1
  assert_eq "$(forge_args)" "$(printf '%s\n' test --offline --threads 1 --json --match-path \
    test/adapter/MantleSepoliaPropAmmFork.t.sol)"
  for name in FOUNDRY_PROFILE FOUNDRY_OPTIMIZER_RUNS foundry_optimizer_runs FOUNDRY_EVM_VERSION FOUNDRY_MATCH_TEST \
    DAPP_BUILD_OPTIMIZE ETH_RPC_URL RPC_URL DEPLOY_RPC_URL DEPLOYER_PRIVATE_KEY; do
    assert_log_line "ENV_$name="
  done
  assert_log_line 'ENV_PROPAMM_FORK=true'
  assert_log_line 'ENV_SEPOLIA_RPC_URL=http://archive.invalid'

  for variant in '5 Success' '6 Failure' '6 Skipped' '0 Success'; do
    read -r count status <<<"$variant"
    write_sepolia_results "$count" "$status" "$results"
    expect_fail task_env FAKE_FORGE_STDOUT="$results" task CheckSepoliaFork
  done
  printf '{}\n' >"$results"
  expect_fail task_env FAKE_FORGE_STDOUT="$results" task CheckSepoliaFork
  write_sepolia_results 6 Success "$results"
  expect_fail task_env FAKE_FORGE_STDOUT="$results" FAKE_FORGE_EXIT=1 task CheckSepoliaFork

  root="$temp_dir/sepolia-dotenv"
  mkdir -p "$root/tools/deploy"
  root="$(cd "$root" && pwd -P)"
  cp "$ROOT_DIR/tools/verify-sepolia-fork.sh" "$root/tools/"
  cp "$ROOT_DIR/tools/deploy/config.sh" "$root/tools/deploy/"
  printf '%s\n' 'FOUNDRY_OPTIMIZER_RUNS=777' >"$root/.env"
  : >"$FAKE_FORGE_LOG"
  if output="$(env PATH="$FAKE_BIN:$PATH" FAKE_FORGE_LOG="$FAKE_FORGE_LOG" FAKE_FORGE_STDOUT="$results" \
    bash "$root/tools/verify-sepolia-fork.sh" 2>&1)"; then
    fail "a project .env did not stop the Sepolia fork check"
  fi
  assert_dotenv_refusal "$output" "$root/.env"
  [[ ! -s "$FAKE_FORGE_LOG" ]] || fail "the Sepolia fork check reached Forge despite a project .env"
}

test_read_only_tasks_clear_inherited_wallet_environment() {
  prepare_task_profile
  task_env AWS_KMS_KEY_ID=stale AWS_KMS_KEY_IDS=stale-many BROADCAST_MODE=EXTERNAL \
    BROADCAST_SENDER=0x1000000000000000000000000000000000000001 task "$READ_ONLY_TASK" -- -vvvv >/dev/null
  assert_log_line 'ENV_BROADCAST_MODE='
  assert_log_line 'ENV_BROADCAST_SENDER='
  assert_log_line 'ENV_AWS_KMS_KEY_ID='
  assert_log_line 'ENV_AWS_KMS_KEY_IDS='

  # A mutating task replaces an inherited selection with the profile's own; it never inherits it.
  task_env BROADCAST_MODE=LEGACY_PRIVATE_KEY BROADCAST_SENDER=0x1000000000000000000000000000000000000001 \
    task "$MUTATING_TASK" -- --broadcast >/dev/null
  assert_log_line 'ENV_BROADCAST_MODE=EXTERNAL'
  assert_log_line "ENV_BROADCAST_SENDER=$DEV_SENDER"
}

# Operator-facing output names the network, role, sender and script, and nothing that can sign or
# authenticate: no private key, no mnemonic and no RPC endpoint, on success or on failure.
test_task_output_carries_no_secrets() {
  local output leaked
  prepare_task_profile
  output="$(task_env task "$MUTATING_TASK" -- --broadcast 2>&1)"
  [[ "$output" == *"deployment task: network=mantle-sepolia role=deployer sender=$DEV_SENDER"* ]] \
    || fail "the deployment banner is missing: $output"
  output+="$(task_env task "$READ_ONLY_TASK" 2>&1)"
  use_deployer_variant mnemonicRole
  output+="$(task_env task "$MUTATING_TASK" -- --broadcast 2>&1)"
  yq -i '.wallets.deployer.sender = "0x1000000000000000000000000000000000000009"' "$task_profile"
  output+="$(task_env task "$MUTATING_TASK" -- --broadcast 2>&1 || true)"

  prepare_task_profile
  yq -i 'del(.network.rpcUrl)' "$task_profile"
  output+="$(task_env DEPLOY_RPC_URL=https://rpc.invalid/secret-jwt-path FAKE_CAST_FAIL=1 \
    task "$MUTATING_TASK" -- --broadcast 2>&1 || true)"
  [[ -s "$FAKE_CAST_LOG" ]] || fail "the failing RPC case never reached the chain check"
  output+="$(task_env DEPLOY_RPC_URL=https://rpc.invalid/secret-jwt-path FAKE_CHAIN_ID=1 \
    task "$READ_ONLY_TASK" 2>&1 || true)"
  for leaked in "$DEV_KEY" "${DEV_KEY#0x}" "$DEV_MNEMONIC" secret-jwt-path; do
    [[ "$output" != *"$leaked"* ]] || fail "Task output leaked a secret"
  done
}

test_mainnet_profile_is_fail_closed() {
  # The committed skeleton stops every task on REPLACE_ME before any RPC request or Forge call.
  expect_fail task_env NETWORK=mantle-mainnet PROFILE=default task DeployAdapterRegistry -- --broadcast
  assert_no_tool_calls "mainnet DeployAdapterRegistry"
  expect_fail task_env NETWORK=mantle-mainnet PROFILE=default task DeployAdapters -- --broadcast
  assert_no_tool_calls "mainnet DeployAdapters"
  expect_fail task_env NETWORK=mantle-mainnet PROFILE=default task DeployPropAmmAdapter -- --broadcast
  assert_no_tool_calls "mainnet DeployPropAmmAdapter"
  expect_fail task_env NETWORK=mantle-mainnet PROFILE=default task PrepareBootstrapBatch
  assert_no_tool_calls "mainnet PrepareBootstrapBatch"
  expect_fail task_env NETWORK=mantle-mainnet PROFILE=default task VerifyRouterDeployment
  assert_no_tool_calls "mainnet VerifyRouterDeployment"
}


# New operations share the established signer isolation and receipt acquisition boundaries.
test_operational_task_mappings() {
  local task_name key bad_arg evidence_file failure
  for task_name in DeployGovernance SwapSmoke; do
    prepare_task_profile
    if [[ "$task_name" == DeployGovernance ]]; then key=GOVERNANCE_MULTISIG; else key=SMOKE_FILE; fi
    fill_task_profile_envs "$key"
    task_env task "$task_name" >/dev/null
    assert_log_line 'ENV_BROADCAST_MODE=EXTERNAL'
    assert_log_line "ENV_BROADCAST_SENDER=$DEV_SENDER"
    [[ "$(forge_args)" != *--broadcast* ]] || fail "$task_name broadcast without an explicit flag"
    expect_task_requires_input "$task_name" "$key" "$key"
  done

  prepare_task_profile
  fill_task_profile_envs ROUTER_ADDRESS GOVERNANCE_MULTISIG FEE_BPS FEE_RECIPIENT FEE_POLICY_SALT
  yq -i '.envs.FEE_BPS = 0' "$task_profile"
  task_env task PrepareFeePolicyBatch >/dev/null
  assert_log_line 'ENV_FEE_BPS=0'
  assert_log_line 'ENV_BROADCAST_MODE='
  for key in ROUTER_ADDRESS GOVERNANCE_MULTISIG FEE_BPS FEE_RECIPIENT FEE_POLICY_SALT; do
    expect_task_requires_input PrepareFeePolicyBatch "$key" \
      ROUTER_ADDRESS GOVERNANCE_MULTISIG FEE_BPS FEE_RECIPIENT FEE_POLICY_SALT
  done
  prepare_task_profile
  yq -i '.envs = {"GOVERNANCE_DELAY_SECONDS": 60, "FEE_POLICY_CHECK_FILE": "deployments/reviewed-fee.json"} | del(.wallets)' "$task_profile"
  task_env task PrepareFeePolicyBatch >/dev/null
  assert_log_line 'ENV_FEE_POLICY_CHECK_FILE=deployments/reviewed-fee.json'
  expect_fail task_env task PrepareFeePolicyBatch -- --broadcast
  assert_no_tool_calls 'fee batch preparation with broadcast'

  # Engine switch preparation: the DeployEngine manifest, the reviewing multisig and a salt, or a saved plan.
  prepare_bare_task_profile
  fill_task_profile_envs ENGINE_MANIFEST GOVERNANCE_MULTISIG ENGINE_SWITCH_SALT
  task_env task PrepareEngineSwitchBatch >/dev/null
  assert_log_line "ENV_ENGINE_MANIFEST=$TASK_ADDRESS"
  assert_log_line 'ENV_BROADCAST_MODE='
  for key in ENGINE_MANIFEST GOVERNANCE_MULTISIG ENGINE_SWITCH_SALT; do
    expect_task_requires_input PrepareEngineSwitchBatch "$key" ENGINE_MANIFEST GOVERNANCE_MULTISIG ENGINE_SWITCH_SALT
  done
  prepare_task_profile
  yq -i '.envs = {"GOVERNANCE_DELAY_SECONDS": 60, "ENGINE_SWITCH_CHECK_FILE": "deployments/reviewed-switch.json"} | del(.wallets)' "$task_profile"
  task_env task PrepareEngineSwitchBatch >/dev/null
  assert_log_line 'ENV_ENGINE_SWITCH_CHECK_FILE=deployments/reviewed-switch.json'
  expect_fail task_env task PrepareEngineSwitchBatch -- --broadcast
  assert_no_tool_calls 'engine switch preparation with broadcast'

  # Adapter registration: one source of a deployment manifest, its admission terms, the Router, the
  # reviewing multisig and a salt, or a saved plan.
  local -a registration_keys=(ADAPTER_REGISTRATION_MANIFEST ADAPTER_REGISTRATION_SOURCE ADAPTER_REGISTRATION_QUOTE_GAS
    ADAPTER_REGISTRATION_REVISION ROUTER_ADDRESS GOVERNANCE_MULTISIG ADAPTER_REGISTRATION_SALT)
  prepare_task_profile
  fill_task_profile_envs "${registration_keys[@]}"
  task_env task PrepareAdapterRegistrationBatch >/dev/null
  assert_log_line "ENV_ADAPTER_REGISTRATION_MANIFEST=$TASK_ADDRESS"
  assert_log_line 'ENV_BROADCAST_MODE='
  for key in "${registration_keys[@]}"; do
    expect_task_requires_input PrepareAdapterRegistrationBatch "$key" "${registration_keys[@]}"
  done
  prepare_task_profile
  yq -i '.envs = {"GOVERNANCE_DELAY_SECONDS": 60, "ADAPTER_REGISTRATION_CHECK_FILE": "deployments/reviewed-registration.json"} | del(.wallets)' "$task_profile"
  task_env task PrepareAdapterRegistrationBatch >/dev/null
  assert_log_line 'ENV_ADAPTER_REGISTRATION_CHECK_FILE=deployments/reviewed-registration.json'
  expect_fail task_env task PrepareAdapterRegistrationBatch -- --broadcast
  assert_no_tool_calls 'adapter registration preparation with broadcast'

  local tx=0x1111111111111111111111111111111111111111111111111111111111111111
  local plan_key tx_key evidence_key
  for task_name in VerifyFeePolicy VerifyEngineSwitch VerifyAdapterRegistration VerifyGovernance; do
    if [[ "$task_name" == VerifyFeePolicy ]]; then
      plan_key=FEE_POLICY_VERIFY_FILE; tx_key=FEE_POLICY_EXECUTION_TX; evidence_key=FEE_POLICY_RPC_EVIDENCE_FILE
    elif [[ "$task_name" == VerifyEngineSwitch ]]; then
      plan_key=ENGINE_SWITCH_VERIFY_FILE; tx_key=ENGINE_SWITCH_EXECUTION_TX; evidence_key=ENGINE_SWITCH_RPC_EVIDENCE_FILE
    elif [[ "$task_name" == VerifyAdapterRegistration ]]; then
      plan_key=ADAPTER_REGISTRATION_VERIFY_FILE; tx_key=ADAPTER_REGISTRATION_EXECUTION_TX
      evidence_key=ADAPTER_REGISTRATION_RPC_EVIDENCE_FILE
    else
      plan_key=GOVERNANCE_MANIFEST; tx_key=GOVERNANCE_DEPLOYMENT_TX; evidence_key=GOVERNANCE_RPC_EVIDENCE_FILE
    fi
    prepare_task_profile
    PLAN="$plan_key" TX_KEY="$tx_key" TX="$tx" yq -i \
      '.envs = {"GOVERNANCE_DELAY_SECONDS": 60} | .envs[strenv(PLAN)] = "deployments/reviewed.json" | .envs[strenv(TX_KEY)] = strenv(TX) | del(.wallets)' "$task_profile"
    task_env "$evidence_key=stale" task "$task_name" >/dev/null
    assert_log_line 'EVIDENCE_BLOCK=32'
    assert_log_line "EVIDENCE_TX=$tx"
    assert_log_line 'ENV_BROADCAST_MODE='
    evidence_file="$(sed -n "s/^ENV_$evidence_key=//p" "$FAKE_FORGE_LOG")"
    [[ -n "$evidence_file" && ! -e "$evidence_file" ]] || fail 'receipt evidence was not cleaned'
    for failure in absent unsuccessful future canonical; do
      expect_fail task_env "FAKE_RPC_FAILURE=$failure" task "$task_name"
      [[ ! -s "$FAKE_FORGE_LOG" ]] || fail 'invalid operation receipt reached Forge'
    done
    if [[ "$task_name" == VerifyGovernance ]]; then
      for failure in transaction-null transaction-call receipt-call; do
        expect_fail task_env "FAKE_RPC_FAILURE=$failure" task "$task_name"
        [[ ! -s "$FAKE_FORGE_LOG" ]] || fail 'invalid CREATE evidence reached Forge'
      done
    fi
    for bad_arg in --broadcast --private-key --fork-block-number; do
      expect_fail task_env task "$task_name" -- "$bad_arg"
      assert_no_tool_calls "$task_name $bad_arg"
    done
    EVIDENCE_KEY="$evidence_key" yq -i '.envs[strenv(EVIDENCE_KEY)] = "forged.json"' "$task_profile"
    expect_fail task_env task "$task_name"
    assert_no_tool_calls 'operator-supplied operation evidence'
  done
  for task_name in DeployGovernance SwapSmoke PrepareFeePolicyBatch VerifyFeePolicy PrepareEngineSwitchBatch VerifyEngineSwitch PrepareAdapterRegistrationBatch VerifyAdapterRegistration VerifyGovernance; do
    expect_fail task_env NETWORK=mantle-mainnet PROFILE=default task "$task_name"
    assert_no_tool_calls "unconfigured mainnet $task_name"
  done
}

# Every governance entry point requires an explicit, bounded delay before RPC/signing.
test_governance_delay_profile_validation() {
  local value task_name output
  for task_name in DeployGovernance DeployAdapterRegistry DeployRouter PrepareBootstrapBatch VerifyRouterDeployment PrepareFeePolicyBatch VerifyFeePolicy VerifyGovernance; do
    prepare_task_profile
    fill_task_profile_envs GOVERNANCE_MULTISIG TIMELOCK OPERATOR_MULTISIG GUARDIAN ADAPTER_REGISTRY WRAPPED_NATIVE \
      ADAPTER_REGISTRY_GUARDIAN ROUTER_MAX_INSTRUCTIONS ROUTER_MAX_JIT_CANDIDATES ROUTER_MAX_MERGE_INPUTS \
      ROUTER_MAX_ROUTE_BYTES ROUTER_MAX_QUOTE_GAS ROUTER_QUOTE_GAS_RESERVE GOVERNANCE_MANIFEST GOVERNANCE_DEPLOYMENT_TX \
      BOOTSTRAP_CHECK_FILE BOOTSTRAP_VERIFY_FILE BOOTSTRAP_EXECUTION_TX FEE_POLICY_CHECK_FILE \
      FEE_POLICY_VERIFY_FILE FEE_POLICY_EXECUTION_TX
    for value in 0 -1 1.5 true '1+1' 4294967296 999999999999999999999 REPLACE_ME; do
      VALUE="$value" yq -i '.envs.GOVERNANCE_DELAY_SECONDS = strenv(VALUE)' "$task_profile"
      if output="$(task_env GOVERNANCE_DELAY_SECONDS=60 task "$task_name" 2>&1)"; then
        fail "invalid governance delay accepted for $task_name"
      fi
      [[ "$output" == *GOVERNANCE_DELAY_SECONDS* ]] || fail "wrong rejection for $task_name delay: $output"
      assert_no_tool_calls "invalid governance delay for $task_name"
    done
    yq -i 'del(.envs.GOVERNANCE_DELAY_SECONDS)' "$task_profile"
    expect_fail task_env GOVERNANCE_DELAY_SECONDS=60 task "$task_name"
    assert_no_tool_calls "missing governance delay for $task_name"
  done
  for value in 1 60 172800 4294967295; do
    prepare_task_profile
    fill_task_profile_envs GOVERNANCE_MULTISIG
    VALUE="$value" yq -i '.envs.GOVERNANCE_DELAY_SECONDS = strenv(VALUE)' "$task_profile"
    task_env task DeployGovernance >/dev/null
    assert_log_line 'ENV_FOUNDRY_PROFILE=production'
  done
}

test_wallet_role_table
test_wallet_arrays
test_wallet_validation_failures
test_read_only_wallet_environment_is_cleared
test_cli_allowlist
test_env_export
test_profile_script_environment_is_scrubbed
test_project_dotenv_is_refused
test_forge_loads_a_bom_dotenv
test_profile_resolution
test_network_section
test_redaction
test_real_foundry_parsers
test_committed_profiles
test_every_profile_env_key_is_scrubbed
write_fake_task_tools
test_taskfile_public_surface_and_mappings
test_router_task_profile_and_arguments
test_router_resource_limits_fail_before_rpc
test_engine_task_profile_and_arguments
test_adapter_task_profiles_and_arguments
test_bootstrap_task_profiles_and_arguments
test_router_verification_task_profiles_and_arguments
test_operational_task_mappings
test_task_wallet_types
test_read_only_tasks_reject_mutating_cli_flags
test_taskfile_fail_closed_boundaries
test_runtime_rpc_injection
test_runner_refuses_project_dotenv
test_parent_tool_environment_is_cleared
test_sepolia_fork_task_isolates_forge
test_read_only_tasks_clear_inherited_wallet_environment
test_task_output_carries_no_secrets
test_mainnet_profile_is_fail_closed

printf 'deployment-config: PASS\n'

test_governance_delay_profile_validation
