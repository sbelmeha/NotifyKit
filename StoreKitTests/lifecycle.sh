#!/bin/bash
# Usage from the package root: bash StoreKitTests/lifecycle.sh SIMULATOR_UDID
set -euo pipefail
device="${1:?Pass a booted iOS Simulator UDID}"
logs=$(mktemp -d)
echo "Lifecycle test logs in $logs"
build=(xcodebuild -project StoreKitTests/StoreKitHost.xcodeproj -scheme StoreKitHost
       -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO
       'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG NOTIFY_LIFECYCLE')
run_test() {
    local name=$1
    "${build[@]}" "-only-testing:StoreKitTests/StoreKitIntegrationTests/$name()" test-without-building >"$logs/$name" 2>&1 ||
        { tail -40 "$logs/$name"; return 1; }
    grep 'MEASURE' "$logs/$name"
    grep 'Test run with 1 test in 1 suite passed' "$logs/$name"
}
"${build[@]}" build-for-testing >"$logs/build" 2>&1 || { tail -40 "$logs/build"; exit 1; }
run_test foregroundRecovery &
runner=$!
for ((i=0; i<360; i++)); do
    if grep -qs 'MEASURE ready-for-background' "$logs/foregroundRecovery"; then
        xcrun simctl launch "$device" com.apple.Preferences
        sleep 2
        xcrun simctl launch "$device" org.notifykit.StoreKitHost
        break
    fi
    kill -0 "$runner" 2>/dev/null || break
    sleep 0.25
done
wait "$runner"
run_test beforeExit
run_test afterLaunch
