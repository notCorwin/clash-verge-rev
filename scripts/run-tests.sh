#!/bin/bash
# Runs the ClashVergeCore unit tests.
#
# Usage: scripts/run-tests.sh [--filter <regex>]
#
# The script always builds ClashVergeScriptRunner first and exports
# CLASH_VERGE_SCRIPT_RUNNER so ScriptRunnerTests never skip.
#
# When the active toolchain includes XCTest (Xcode or a full Swift toolchain),
# arguments are forwarded to `swift test`. With Command Line Tools only, XCTest
# is unavailable, so the same test files are compiled against a small
# XCTest-compatible harness in a temporary SwiftPM package instead.
# The standalone harness supports `--filter <regex>` (and `--filter=<regex>`).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

echo "==> Building ClashVergeScriptRunner"
swift build --product ClashVergeScriptRunner
BIN_DIR="$(swift build --show-bin-path)"
HELPER="$BIN_DIR/ClashVergeScriptRunner"
if [[ ! -x "$HELPER" ]]; then
  echo "error: ClashVergeScriptRunner was not built at $HELPER" >&2
  exit 1
fi
export CLASH_VERGE_SCRIPT_RUNNER="$HELPER"

if printf 'import XCTest\n' | swiftc -typecheck - >/dev/null 2>&1; then
  exec swift test "$@"
fi

echo "XCTest is not available in this toolchain; using the standalone test harness."

if ! command -v python3 >/dev/null 2>&1; then
  echo "error: python3 is required to generate the standalone test harness" >&2
  exit 1
fi

RUNNER_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --filter)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "error: --filter requires a pattern" >&2
        exit 2
      fi
      RUNNER_ARGS+=("--filter" "$2")
      shift 2
      ;;
    --filter=*)
      filter_pattern="${1#--filter=}"
      if [[ -z "$filter_pattern" ]]; then
        echo "error: --filter requires a pattern" >&2
        exit 2
      fi
      RUNNER_ARGS+=("$1")
      shift
      ;;
    *)
      echo "error: unsupported argument for the standalone test harness: $1 (supported: --filter <regex>)" >&2
      exit 2
      ;;
  esac
done

TMP_ROOT="${TMPDIR:-/tmp}"
while [[ "$TMP_ROOT" == */ && "$TMP_ROOT" != "/" ]]; do
  TMP_ROOT="${TMP_ROOT%/}"
done
HARNESS="$(mktemp -d "$TMP_ROOT/clash-verge-test-harness.XXXXXX")"
cleanup() {
  if [[ "${KEEP_TEST_HARNESS:-0}" != "1" ]]; then
    rm -rf "$HARNESS"
  fi
}
trap cleanup EXIT

mkdir -p "$HARNESS/Sources/ClashVergeTunnelShared" \
  "$HARNESS/Sources/ClashVergeCore" \
  "$HARNESS/Sources/XCTest" \
  "$HARNESS/Tests/ClashVergeCoreTests"
cp "$ROOT"/Sources/ClashVergeTunnelShared/*.swift "$HARNESS/Sources/ClashVergeTunnelShared/"
cp "$ROOT"/Sources/ClashVergeCore/*.swift "$HARNESS/Sources/ClashVergeCore/"
cp "$ROOT"/Tests/ClashVergeCoreTests/*.swift "$HARNESS/Tests/ClashVergeCoreTests/"
cp "$ROOT/scripts/test-harness/XCTest.swift" "$HARNESS/Sources/XCTest/XCTest.swift"
python3 "$ROOT/scripts/test-harness/gen_runner.py" \
  "$HARNESS/Tests/ClashVergeCoreTests" \
  "$HARNESS/Tests/ClashVergeCoreTests/RunnerMain.swift"

cat > "$HARNESS/Package.swift" <<'SWIFT'
// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "ClashVergeTestHarness",
    platforms: [.macOS(.v13)],
    targets: [
        .target(
            name: "ClashVergeTunnelShared",
            path: "Sources/ClashVergeTunnelShared"
        ),
        .target(
            name: "ClashVergeCore",
            dependencies: ["ClashVergeTunnelShared"],
            path: "Sources/ClashVergeCore"
        ),
        .target(name: "XCTest", path: "Sources/XCTest"),
        .executableTarget(
            name: "TestHarness",
            dependencies: ["ClashVergeCore", "ClashVergeTunnelShared", "XCTest"],
            path: "Tests/ClashVergeCoreTests"
        ),
    ],
    swiftLanguageVersions: [.v5]
)
SWIFT

if ! (cd "$HARNESS" && swift build --product TestHarness); then
  echo "error: failed to build the standalone test harness" >&2
  exit 1
fi
HARNESS_BIN="$(cd "$HARNESS" && swift build --show-bin-path)"
TEST_BINARY="$HARNESS_BIN/TestHarness"
if [[ ! -x "$TEST_BINARY" ]]; then
  echo "error: standalone test harness binary was not built at $TEST_BINARY" >&2
  exit 1
fi

if [[ ${#RUNNER_ARGS[@]} -gt 0 ]]; then
  "$TEST_BINARY" "${RUNNER_ARGS[@]}"
else
  "$TEST_BINARY"
fi
