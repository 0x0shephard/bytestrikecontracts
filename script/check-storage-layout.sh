#!/usr/bin/env bash
# Checks that ClearingHouse and its delegatecall modules (ClearingHouseLogic, ClearingHouseViews,
# ClearingHouseFunding and ClearingHouseLiquidation, all built on ClearingHouseLogicBase) declare the
# same sequential storage, slot for slot: slot, offset and type (type ids normalized, as the compiler
# numbers struct ids per contract). Labels are printed but not compared (the base names some private
# ClearingHouse slots differently). ERC-7201 namespaced entries (OpenZeppelin Initializable/Ownable,
# hash-derived slots the modules never touch) are excluded.
# Exits non-zero on a mismatch.
# Usage: script/check-storage-layout.sh   (from the repository root; needs forge and jq)
set -euo pipefail

layout() {
  forge inspect "$1" storageLayout --json \
    | jq -r '.storage[] | select(.type | startswith("erc7201(") | not)
        | [.slot, .offset, (.type | gsub("\\)[0-9]+_"; ")_") | gsub("[0-9]+_storage"; "_storage"))] | @tsv'
}

ref=$(layout src/ClearingHouse.sol:ClearingHouse)
status=0
for c in src/ClearingHouseLogic.sol:ClearingHouseLogic src/ClearingHouseViews.sol:ClearingHouseViews \
  src/ClearingHouseFunding.sol:ClearingHouseFunding src/ClearingHouseLiquidation.sol:ClearingHouseLiquidation; do
  if diff <(echo "$ref") <(layout "$c") >/dev/null; then
    echo "OK    $c matches ClearingHouse ($(echo "$ref" | wc -l | tr -d ' ') variables)"
  else
    echo "FAIL  $c differs from ClearingHouse:"
    diff <(echo "$ref") <(layout "$c") || true
    status=1
  fi
done
exit $status
