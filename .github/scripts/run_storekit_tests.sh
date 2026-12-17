#!/usr/bin/env bash
# DEV-2301: run StoreKitSessionTests app-hosted on an iOS simulator.
#
# A plain `swift test` has no application host the storekitagent accepts, so
# those tests skip there. Here they run inside the StoreKitTestHost app through
# the QonversionStoreKitTests target, which is compiled with
# QONVERSION_REQUIRE_STOREKIT (a missing store fails instead of skipping), and
# the result bundle is then checked: every test declared in the source must
# have run and passed. A skip, an expected failure or a missing test fails.
#
# No credentials and no backend: the tests stub the HTTP boundary and the host
# app never configures the SDK.
#
# Usage (from anywhere in the repository, on macOS with Xcode 16+):
#   .github/scripts/run_storekit_tests.sh
# Optional: STOREKIT_SIMULATOR_UDID=<udid> to pin a simulator,
#           STOREKIT_DESTINATION=<xcodebuild destination> to select a runtime,
#           STOREKIT_RESULT_BUNDLE=<path> to move the .xcresult.
set -euo pipefail

cd "$(dirname "$0")/../.."

EXPECTED_TEST_COUNT=10
SOURCE=Tests/QonversionUnitTests/StoreKitSessionTests.swift
RESULT_BUNDLE="${STOREKIT_RESULT_BUNDLE:-build/StoreKitTests.xcresult}"

destination="${STOREKIT_DESTINATION:-}"
if [[ -z "$destination" ]]; then
  udid="${STOREKIT_SIMULATOR_UDID:-$(python3 .github/scripts/storekit_lane.py pick-simulator)}"
  destination="platform=iOS Simulator,id=$udid"
fi
echo "StoreKit test destination: $destination"

if [[ -e "$RESULT_BUNDLE" ]]; then
  echo "Result bundle already exists at $RESULT_BUNDLE. Choose a new STOREKIT_RESULT_BUNDLE path." >&2
  exit 1
fi
mkdir -p "$(dirname "${RESULT_BUNDLE}")"

set +e
xcodebuild test \
  -project Qonversion.xcodeproj \
  -scheme QonversionStoreKitTests \
  -destination "$destination" \
  -test-timeouts-enabled YES -maximum-test-execution-time-allowance 60 \
  -parallel-testing-enabled NO \
  -only-testing:QonversionStoreKitTests/StoreKitSessionTests \
  -resultBundlePath "${RESULT_BUNDLE}"
xcodebuild_status=$?
set -e

# Checked even after a failing xcodebuild, so the log names every test's fate;
# a missing result bundle fails here too.
assert_status=0
python3 .github/scripts/storekit_lane.py assert-results \
  --xcresult "${RESULT_BUNDLE}" \
  --source "${SOURCE}" \
  --expect-count "${EXPECTED_TEST_COUNT}" || assert_status=$?

if [ "${xcodebuild_status}" -ne 0 ]; then
  echo "xcodebuild test exited with ${xcodebuild_status}" >&2
  exit "${xcodebuild_status}"
fi
exit "${assert_status}"
