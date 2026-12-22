#!/usr/bin/env bash

set -euo pipefail

minimum="${1:-90.0}"
output="${2:-coverage.lcov}"
profile=""
while IFS= read -r candidate; do
  if [[ -n "$profile" ]]; then
    echo "::error::Multiple Swift coverage profiles found. Use one build system per coverage run."
    exit 1
  fi
  profile="$candidate"
done < <(find .build -type f \( -path '*/debug/codecov/default.profdata' -o \
  -path '.build/out/Products/Debug/codecov/default.profdata' \))

products="${profile%/codecov/*}"
objects=()
if [[ "$products" == .build/out/Products/Debug ]]; then
  for target in LuxoClientTests LuxoCompilerTests LuxoNIOTests; do
    binary="$products/$target.xctest/Contents/MacOS/$target"
    if [[ ! -f "$binary" || ! -x "$binary" ]]; then
      echo "::error::Swift test binary was not found: $binary"
      exit 1
    fi
    if [[ "${#objects[@]}" -gt 0 ]]; then objects+=(-object); fi
    objects+=("$binary")
  done
elif [[ -n "$profile" ]]; then
  for candidate in "$products"/*.xctest/Contents/MacOS/*PackageTests; do
    if [[ -f "$candidate" && -x "$candidate" ]]; then
      objects+=("$candidate")
      break
    fi
  done
fi

if [[ "${#objects[@]}" -eq 0 ]]; then
  echo "::error::Swift coverage profile or test binary was not found"
  exit 1
fi

report="$(xcrun llvm-cov report "${objects[@]}" \
  -instr-profile="${profile}" \
  -ignore-filename-regex='(.build|Tests)/' \
  Sources/LuxoClient Sources/LuxoCompiler Sources/LuxoNIO)"
printf '%s\n' "${report}"

coverage="$(awk '/^TOTAL/ { gsub("%", "", $10); print $10 }' <<<"${report}")"
if [[ -z "${coverage}" ]]; then
  echo "::error::Unable to read total line coverage"
  exit 1
fi

if ! awk -v actual="${coverage}" -v required="${minimum}" \
  'BEGIN { exit !(actual + 0 >= required + 0) }'; then
  echo "::error::Source line coverage ${coverage}% is below ${minimum}%"
  exit 1
fi

xcrun llvm-cov export "${objects[@]}" \
  -instr-profile="${profile}" \
  -format=lcov \
  -ignore-filename-regex='(.build|Tests)/' \
  Sources/LuxoClient Sources/LuxoCompiler Sources/LuxoNIO >"${output}"

echo "Source line coverage ${coverage}% meets ${minimum}%"
