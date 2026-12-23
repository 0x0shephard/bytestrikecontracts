#!/usr/bin/env bash
# Checks that ClearingHouse and its delegatecall modules (ClearingHouseLogic, ClearingHouseViews,
# ClearingHouseFunding and ClearingHouseLiquidation, all built on ClearingHouseLogicBase) declare the
# same sequential storage, slot for slot: slot, offset, normalized label and type (type ids normalized,
# as the compiler numbers struct ids per contract, and the three slot 11-12 placeholder labels in
# ClearingHouseLogicBase mapped to their ClearingHouse names). ERC-7201 namespaced entries (OpenZeppelin
# Initializable/Ownable, hash-derived slots the modules never touch) are excluded.
# Exits non-zero on a mismatch.
# Usage: script/check-storage-layout.sh   (from the repository root; needs forge and jq)
set -euo pipefail

layout() {
  forge inspect "$1" storageLayout --json \
    | jq -r '
        def norm_type: gsub("\\)[0-9]+_"; ")_") | gsub("[0-9]+_storage"; "_storage");
        def norm_label:
          if . == "_slot11AllowlistManager" then "allowlistManager"
          elif . == "_slot11AllowlistEnforced" then "allowlistEnforced"
          elif . == "_slot12AllowedTraders" then "allowedTraders"
          else . end;
        (
          .storage[]
          | select(.type | startswith("erc7201(") | not)
          | ["VAR", .slot, .offset, (.label | norm_label), (.type | norm_type)]
          | @tsv
        ),
        (
          .types
          | to_entries
          | map(select(.value.members != null))
          | sort_by(.key | norm_type)[]
          | (.key | norm_type) as $sname
          | .value.members[]
          | ["STRUCT", $sname, .slot, .offset, .label, (.type | norm_type)]
          | @tsv
        )'
}

ref=$(layout src/ClearingHouse.sol:ClearingHouse)
var_count=$(echo "$ref" | grep -c '^VAR' || true)
struct_count=$(echo "$ref" | grep -c '^STRUCT' || true)
status=0
for c in src/ClearingHouseLogic.sol:ClearingHouseLogic src/ClearingHouseViews.sol:ClearingHouseViews \
  src/ClearingHouseFunding.sol:ClearingHouseFunding src/ClearingHouseLiquidation.sol:ClearingHouseLiquidation; do
  if diff <(echo "$ref") <(layout "$c") >/dev/null; then
    echo "OK    $c matches ClearingHouse ($var_count variables, $struct_count struct members)"
  else
    echo "FAIL  $c differs from ClearingHouse:"
    diff <(echo "$ref") <(layout "$c") || true
    status=1
  fi
done
exit $status
