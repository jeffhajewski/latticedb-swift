#!/usr/bin/env bash
# Stages LatticeDBCore.xcframework from a local latticedb checkout into Artifacts/.
set -euo pipefail

SWIFT_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_REPO_ROOT="${LATTICE_REPO_ROOT:-${SWIFT_REPO_ROOT}/../latticedb}"
XCF_SRC="${CORE_REPO_ROOT}/zig-out/xcframework/LatticeDBCore.xcframework"

if [[ ! -d "${XCF_SRC}" ]]; then
  echo "==> Building LatticeDBCore.xcframework from ${CORE_REPO_ROOT}..."
  "${CORE_REPO_ROOT}/scripts/build_xcframework.sh" --macos-only --optimize ReleaseSafe
fi

mkdir -p "${SWIFT_REPO_ROOT}/Artifacts"
rm -rf "${SWIFT_REPO_ROOT}/Artifacts/LatticeDBCore.xcframework"
cp -R "${XCF_SRC}" "${SWIFT_REPO_ROOT}/Artifacts/LatticeDBCore.xcframework"
echo "==> Staged Artifacts/LatticeDBCore.xcframework"
