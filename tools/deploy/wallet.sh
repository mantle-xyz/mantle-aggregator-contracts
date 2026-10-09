#!/usr/bin/env bash

# Signing roles a mutating Task may select, one per line. A role is usable only when it is listed
# here AND every profile declares a matching wallets.<role> entry, so adding a role is one line
# here plus that entry; test/tools/deployment-config.sh keeps the two in step.
DEPLOY_WALLET_ROLES=(
  deployer
)

deploy_wallet_error() {
  printf 'deployment wallet error: %s\n' "$1" >&2
  return 1
}

_wallet_role_valid() {
  local role
  [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_]*$ ]] || return 1
  for role in "${DEPLOY_WALLET_ROLES[@]}"; do
    [[ "$1" != "$role" ]] || return 0
  done
  return 1
}

_wallet_value() {
  local config_yaml="$1"
  local role="$2"
  local field="$3"
  ROLE="$role" FIELD="$field" yq -r '.wallets[strenv(ROLE)][strenv(FIELD)] // ""' "$config_yaml"
}

_normalize_address() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

_valid_address() {
  [[ "$1" =~ ^0x[0-9a-fA-F]{40}$ ]] && [[ "$(_normalize_address "$1")" != 0x0000000000000000000000000000000000000000 ]]
}

_wallet_selector() {
  local config_yaml="$1"
  local role="$2"
  local path index
  path="$(_wallet_value "$config_yaml" "$role" derivationPath)" || return 1
  index="$(_wallet_value "$config_yaml" "$role" mnemonicIndex)" || return 1
  if [[ -n "$path" && -n "$index" ]]; then
    deploy_wallet_error "$role must select derivationPath or mnemonicIndex, not both" || return 1
  fi
  if [[ -n "$path" ]]; then
    WALLET_SELECTOR_KIND=path
    WALLET_SELECTOR_VALUE="$path"
  else
    index="${index:-0}"
    [[ "$index" =~ ^[0-9]+$ ]] || deploy_wallet_error "$role mnemonicIndex must be non-negative" || return 1
    WALLET_SELECTOR_KIND=index
    WALLET_SELECTOR_VALUE="$index"
  fi
}

# Applies every structural and local-derivation rule without building CLI arguments or opening a
# Ledger or KMS session, so a run can fail closed before it contacts any RPC endpoint.
validate_wallet_config() {
  local config_yaml="$1"
  local role="$2"
  _wallet_role_valid "$role" || deploy_wallet_error "invalid wallet role: $role" || return 1
  local type sender derived secret
  type="$(_wallet_value "$config_yaml" "$role" type)" || return 1
  sender="$(_wallet_value "$config_yaml" "$role" sender)" || return 1
  [[ -n "$type" ]] || deploy_wallet_error "wallet role not found: $role" || return 1
  _valid_address "$sender" || deploy_wallet_error "$role sender must be a nonzero address" || return 1

  case "$type" in
    PRIVATE_KEY)
      secret="$(_wallet_value "$config_yaml" "$role" privateKey)" || return 1
      [[ -n "$secret" ]] || deploy_wallet_error "$role privateKey is required" || return 1
      derived="$(cast wallet address "$secret" 2>/dev/null)" || deploy_wallet_error "$role privateKey cannot derive sender" || return 1
      [[ "$(_normalize_address "$derived")" == "$(_normalize_address "$sender")" ]] || deploy_wallet_error "$role privateKey does not match sender" || return 1
      ;;
    MNEMONIC)
      secret="$(_wallet_value "$config_yaml" "$role" mnemonic)" || return 1
      [[ -n "$secret" ]] || deploy_wallet_error "$role mnemonic is required" || return 1
      _wallet_selector "$config_yaml" "$role" || return 1
      local -a derive_args
      derive_args=(cast wallet address --mnemonic "$secret")
      if [[ "$WALLET_SELECTOR_KIND" == path ]]; then
        derive_args+=(--mnemonic-derivation-path "$WALLET_SELECTOR_VALUE")
      else
        derive_args+=(--mnemonic-index "$WALLET_SELECTOR_VALUE")
      fi
      derived="$("${derive_args[@]}" 2>/dev/null)" || deploy_wallet_error "$role mnemonic cannot derive sender" || return 1
      [[ "$(_normalize_address "$derived")" == "$(_normalize_address "$sender")" ]] || deploy_wallet_error "$role mnemonic does not match sender" || return 1
      ;;
    LEDGER)
      _wallet_selector "$config_yaml" "$role" || return 1
      ;;
    AWS_KMS)
      secret="$(_wallet_value "$config_yaml" "$role" awsKmsKeyId)" || return 1
      [[ -n "$secret" ]] || deploy_wallet_error "$role awsKmsKeyId is required" || return 1
      if [[ -z "${AWS_PROFILE:-}" && -z "${AWS_REGION:-}" && -z "${AWS_DEFAULT_REGION:-}" ]]; then
        deploy_wallet_error "$role requires AWS_PROFILE, AWS_REGION, or AWS_DEFAULT_REGION" || return 1
      fi
      ;;
    *) deploy_wallet_error "unknown wallet type for $role: $type" || return 1 ;;
  esac
}

_clear_signer_environment() {
  unset AWS_KMS_KEY_ID AWS_KMS_KEY_IDS ETH_FROM ETH_KEYSTORE ETH_KEYSTORE_ACCOUNT ETH_PASSWORD
}

build_wallet_args() {
  local config_yaml="$1"
  local role="$2"
  _clear_signer_environment
  validate_wallet_config "$config_yaml" "$role" || return 1

  local type sender secret
  type="$(_wallet_value "$config_yaml" "$role" type)" || return 1
  sender="$(_wallet_value "$config_yaml" "$role" sender)" || return 1
  FORGE_WALLET_ARGS=()
  case "$type" in
    PRIVATE_KEY)
      secret="$(_wallet_value "$config_yaml" "$role" privateKey)" || return 1
      FORGE_WALLET_ARGS=(--private-key "$secret" --sender "$sender")
      ;;
    MNEMONIC)
      secret="$(_wallet_value "$config_yaml" "$role" mnemonic)" || return 1
      _wallet_selector "$config_yaml" "$role" || return 1
      FORGE_WALLET_ARGS=(--mnemonics "$secret")
      if [[ "$WALLET_SELECTOR_KIND" == path ]]; then
        FORGE_WALLET_ARGS+=(--mnemonic-derivation-paths "$WALLET_SELECTOR_VALUE")
      else
        FORGE_WALLET_ARGS+=(--mnemonic-indexes "$WALLET_SELECTOR_VALUE")
      fi
      FORGE_WALLET_ARGS+=(--sender "$sender")
      ;;
    LEDGER)
      _wallet_selector "$config_yaml" "$role" || return 1
      FORGE_WALLET_ARGS=(--ledger)
      if [[ "$WALLET_SELECTOR_KIND" == path ]]; then
        FORGE_WALLET_ARGS+=(--mnemonic-derivation-paths "$WALLET_SELECTOR_VALUE")
      else
        FORGE_WALLET_ARGS+=(--mnemonic-indexes "$WALLET_SELECTOR_VALUE")
      fi
      FORGE_WALLET_ARGS+=(--sender "$sender")
      ;;
    AWS_KMS)
      AWS_KMS_KEY_ID="$(_wallet_value "$config_yaml" "$role" awsKmsKeyId)" || return 1
      export AWS_KMS_KEY_ID
      FORGE_WALLET_ARGS=(--aws --sender "$sender")
      ;;
  esac
  BROADCAST_SENDER="$sender"
  export BROADCAST_SENDER
}

clear_read_only_wallet_environment() {
  _clear_signer_environment
  unset BROADCAST_MODE BROADCAST_SENDER
}

validate_cli_args() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --broadcast|--verify|--slow|--non-interactive|--verbosity|-v|-vv|-vvv|-vvvv|-vvvvv) ;;
      *) deploy_wallet_error "CLI argument is not allowed: $arg" || return 1 ;;
    esac
  done
}

# Renders a command for logs with every signing secret replaced. RPC URLs are redacted too: a
# runtime-injected endpoint may carry a bearer token in its path or query.
redacted_command() {
  local redact_next=false
  local arg quoted output=''
  for arg in "$@"; do
    if [[ "$redact_next" == true ]]; then
      output="${output}<redacted> "
      redact_next=false
      continue
    fi
    case "$arg" in
      --private-key=*|--private-keys=*|--mnemonics=*|--mnemonic-passphrases=*|--rpc-url=*)
        output="${output}${arg%%=*}=<redacted> "
        continue
        ;;
    esac
    printf -v quoted '%q' "$arg"
    output="${output}${quoted} "
    case "$arg" in
      --private-key|--private-keys|--mnemonics|--mnemonic-passphrases|--rpc-url) redact_next=true ;;
    esac
  done
  printf '%s\n' "${output% }"
}
