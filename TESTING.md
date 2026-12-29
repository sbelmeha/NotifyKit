# Testing NotifyKit

Use Xcode 26.4 or later. GitHub Actions runs these checks on Xcode 26.4 for pull requests and pushes to `main`. To reproduce them, run both commands from the package root on macOS.

```sh
swift test
xcodebuild -scheme NotifyKit -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

The server fixtures, batching benchmark and hosted StoreKit tests below run separately.

## Integration fixture

Run `swift test` from NotifyKit. For the optional integration test, set `NOTIFY_TEST_ADMIN_TOKEN` to the disposable server’s development login secret in your test shell. The test signs in to a temporary account, creates a project, submits sample data, and revokes its session. The account and sample data remain in the test database.

## Reliability checks

`swift test` covers retry timing, receipt verification and both disk queue limits using simulated
transports. For the optional end-to-end suite, place NotifyServer next to NotifyKit and run
`./benchmarks/load.sh reliability` from NotifyServer on macOS. It starts a disposable test fixture
and runs Swift Testing in two separate processes using a temporary copy of this package.
No project keys or running services are required.

### StoreKit integration tests

From the package root, run the standalone test host on an installed iOS 17+ simulator. Substitute your device name if needed. The SDK still supports iOS 16.

```sh
xcodebuild -project StoreKitTests/StoreKitHost.xcodeproj -scheme StoreKitHost \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -parallel-testing-enabled NO test
```

The serialized Swift Testing suite uses SKTestSession with the local NotifyKit.storekit catalog. It resets only the test host’s simulated transactions. The host exercises Product.purchase(), activation scans, repeated forwarding, trial and paid cancellations, reactivation, conversion, renewal, offline catch-up, refunds and replay. Paid plans in a separate group cover retry with and without billing grace, recovery, expiration, resubscription, immediate upgrades and scheduled downgrades. It runs the SDK observer and disk queue against an in-memory HTTP recorder. No Apple account, Notify server or credentials are needed. These tests run separately from `swift test`.

The natural checkout tests call Product.purchase(), finish in the host and record the first SDK detection by matching event IDs to HTTP requests. The three-minute continuous-activity test runs in real time. Keep the simulator active. The automated suite disables SKTestSession dialogs, so these measurements cannot establish how a live purchase sheet affects lifecycle notifications, sandbox timing or APNs delivery.

For real simulator background and process transitions, run `bash StoreKitTests/lifecycle.sh SIMULATOR_UDID` on a dedicated booted simulator. It switches to Settings and back, then runs two separate host processes with the same SDK storage. These recovery checks are separate from checkout timing.

To inspect the simulated sheet separately, run the following after the lifecycle script on the same simulator. Confirm the no-charge Xcode purchase and dismiss the success alert. The test logs activation counts and detection time relative to the purchase result. In two iOS 27.2 simulator runs, the visible lifetime checkout caused two activation cycles and Transaction.updates arrived before the result returned. The same late purchase without dialogs produced no activation or callback. Neither behavior is guaranteed on a real device.

```sh
xcodebuild -project StoreKitTests/StoreKitHost.xcodeproj -scheme StoreKitHost \
  -destination 'platform=iOS Simulator,id=SIMULATOR_UDID' -parallel-testing-enabled NO \
  'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG NOTIFY_LIFECYCLE' \
  '-only-testing:StoreKitTests/StoreKitIntegrationTests/visiblePaymentSheet()' test-without-building
```

Xcode can reuse transaction numbers after clearing test history. Xcode-only identities include purchase dates so a fresh purchase still generates an event. Production and sandbox identities keep using the environment and transaction number.

## Measuring batching locally

Run `NOTIFY_BATCH_BENCHMARK=1 swift test --filter pacedBatching` to send three-second
streams at 10, 25 and 50 events per second through the disk queue with simulated
HTTP receipts. The test prints upload counts and p95 time from send to receipt.
Calls overlap in this test. A loop that awaits each receipt before sending the next
event has only one event outstanding at a time.
