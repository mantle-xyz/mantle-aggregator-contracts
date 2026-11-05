# Public ABI compatibility only: parameter names are pinned for named SDK consumers,
# while internalType and artifact ordering are compiler details.
def _abi_name:
  type == "string" and test("^[A-Za-z_$][A-Za-z0-9_$]*$");

def _abi_base_type:
  if . == "tuple" or . == "address" or . == "bool" or . == "string"
    or . == "bytes" or . == "function" then true
  elif test("^bytes([1-9]|[12][0-9]|3[0-2])$") then true
  elif test("^u?int[1-9][0-9]*$") then
    capture("^u?int(?<bits>[0-9]+)$").bits | tonumber
    | . >= 8 and . <= 256 and . % 8 == 0
  elif test("^u?fixed[1-9][0-9]*x(0|[1-9][0-9]*)$") then
    capture("^u?fixed(?<bits>[0-9]+)x(?<decimals>[0-9]+)$")
    | (.bits | tonumber) as $bits | (.decimals | tonumber) as $decimals
    | $bits >= 8 and $bits <= 256 and $bits % 8 == 0 and $decimals <= 80
  else false end;

def _abi_parameter($event):
  if type != "object" then error("ABI parameter must be an object") else . end
  | if (.name | type) != "string" or (.name != "" and (.name | _abi_name | not))
    then error("ABI parameter has an invalid name") else . end
  | if (.type | type) != "string" then error("ABI parameter has no type") else . end
  | . as $parameter
  | (.type | capture("^(?<base>[A-Za-z][A-Za-z0-9]*)(?<arrays>(\\[(?:[1-9][0-9]*)?\\])*)$") // null) as $parts
  | if $parts == null or ($parts.base | _abi_base_type | not)
    then error("ABI parameter has an invalid type: \($parameter.type)") else . end
  | if $event and ((.indexed | type) != "boolean")
    then error("ABI event parameter has no indexed flag")
    elif ($event | not) and has("indexed")
    then error("ABI non-event parameter has an indexed flag") else . end
  | {name, type}
    + (if $parts.base == "tuple" then
        if ($parameter.components | type) != "array" then error("ABI tuple has no components")
        else {components: ($parameter.components | map(_abi_parameter(false)))} end
      elif $parameter | has("components") then error("ABI non-tuple parameter has components")
      else {} end)
    + (if $event then {indexed: $parameter.indexed} else {} end);

def _abi_parameters($event):
  if type != "array" then error("ABI parameters must be an array")
  else map(_abi_parameter($event)) end;

def _abi_entry:
  if type != "object" then error("ABI entry must be an object") else . end
  | if .type == "function" or .type == "event" or .type == "error" then
      if (.name | _abi_name | not) then error("ABI entry has an invalid name") else . end
    else . end
  | if .type == "function" then
      . as $entry
      | if (["pure", "view", "nonpayable", "payable"] | index($entry.stateMutability)) == null
        then error("ABI function has an invalid stateMutability") else . end
      | {type, name, inputs: (.inputs | _abi_parameters(false)),
          outputs: (.outputs | _abi_parameters(false)), stateMutability}
    elif .type == "event" then
      if (.anonymous | type) != "boolean" then error("ABI event has no anonymous flag") else . end
      | {type, name, inputs: (.inputs | _abi_parameters(true)), anonymous}
    elif .type == "error" then
      {type, name, inputs: (.inputs | _abi_parameters(false))}
    elif .type == "constructor" or .type == "fallback" then
      . as $entry
      | if (["nonpayable", "payable"] | index($entry.stateMutability)) == null
        then error("ABI \($entry.type) has an invalid stateMutability") else . end
      | if .type == "constructor" then
          {type, inputs: (.inputs | _abi_parameters(false)), stateMutability}
        else {type, stateMutability} end
    elif .type == "receive" then
      if .stateMutability != "payable" then error("ABI receive must be payable") else . end
      | {type, stateMutability}
    else error("Unsupported ABI entry type: \(.type)") end;

def _abi_canonical_type:
  if .type | startswith("tuple") then
    "(" + (.components | map(_abi_canonical_type) | join(",")) + ")" + (.type | ltrimstr("tuple"))
  else .type end;

def abi_signature:
  if .type == "receive" or .type == "fallback" or .type == "constructor" then .type
  else .name + "(" + (.inputs | map(_abi_canonical_type) | join(",")) + ")" end;

def abi_key: .type + ":" + abi_signature;

def normalize_abi:
  if type != "array" then error("ABI must be an array") else . end
  | map(_abi_entry) | sort_by(abi_key)
  | . as $entries
  | ([group_by(abi_key)[] | select(length > 1) | .[0] | abi_key]) as $duplicates
  | if ($duplicates | length) != 0 then error("Duplicate ABI entries: \($duplicates | join(", "))")
    else $entries | map(select(.type != "constructor")) end;

def assert_compatible($baseline):
  . as $current
  | [$baseline[] | . as $expected | abi_key as $key
      | [$current[] | select(abi_key == $key)]
      | if length == 0 then error("Missing ABI entry: \($key)")
        elif length != 1 or .[0] != $expected then error("Changed ABI entry: \($key)")
        else empty end] as $checks
  | $current;

# Interface implementation matching ignores names, but not tuple order, event indexing,
# return types or payability. Solidity permits these mutability refinements.
def _abi_parameter_shape:
  del(.name) | if has("components") then .components |= map(_abi_parameter_shape) else . end;

def _abi_wire_shape:
  if has("inputs") then .inputs |= map(_abi_parameter_shape) else . end
  | if has("outputs") then .outputs |= map(_abi_parameter_shape) else . end;

def _abi_mutability_implements($expected):
  . == $expected
    or ($expected == "view" and . == "pure")
    or ($expected == "nonpayable" and (. == "view" or . == "pure"));

def assert_implements($interface):
  . as $current
  | [$interface[] | . as $expected | abi_key as $key
      | [$current[] | select(abi_key == $key)]
      | if length != 1 then error("Missing or ambiguous interface implementation: \($key)") else .[0] end
      | . as $actual
      | if $expected.type == "function" then
          if ($actual.stateMutability | _abi_mutability_implements($expected.stateMutability) | not)
            or (($actual | _abi_wire_shape | del(.stateMutability))
              != ($expected | _abi_wire_shape | del(.stateMutability)))
          then error("Incompatible interface implementation: \($key)") else empty end
        elif ($actual | _abi_wire_shape) != ($expected | _abi_wire_shape)
        then error("Incompatible interface implementation: \($key)") else empty end] as $checks
  | $current;
