#!/usr/bin/env bash
# Run native Android checks against the local mock and save screenshots to docs/app/.
set -euo pipefail
APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_DEVICE="${1:-emulator-5554}"
TEST_API="${ZUOYUE_TEST_API:-http://10.0.2.2:7790}"
TEST_SERVICE="${2:-automatic}"
TEST_SCHOOL="${ZUOYUE_TEST_SCHOOL:-http://10.0.2.2:7793}"
TEST_AUTOMATIC_SCHOOL="${ZUOYUE_TEST_AUTOMATIC_SCHOOL:-http://10.0.2.2:7792}"

# Flutter VM Service / DDS must reach localhost directly; wildcard 127.* is insufficient.
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
export NO_PROXY=127.0.0.1,localhost,10.0.2.2
export no_proxy="$NO_PROXY"
cd "$APP_DIR"
# Switching from a release build must regenerate registration for the test plugin.
case "$TEST_SERVICE" in
  manual)
    flutter drive --driver=test_driver/app_driver.dart --target=integration_test/direct_flow_test.dart \
      -d "$TEST_DEVICE" --no-enable-impeller --dart-define="ZUOYUE_SCHOOL=$TEST_SCHOOL"
    ;;
  automatic)
    flutter drive --driver=test_driver/app_driver.dart --target=integration_test/app_flow_test.dart \
      -d "$TEST_DEVICE" --no-enable-impeller --dart-define="ZUOYUE_API=$TEST_API" \
      --dart-define="ZUOYUE_SCHOOL=$TEST_AUTOMATIC_SCHOOL"
    ;;
  *) echo "service must be manual or automatic" >&2; exit 2 ;;
esac
