# NotifyKit

This repository is a standalone Swift package for sender apps. Keep the public API small, preserve iOS 16 and macOS 13 compatibility, and keep UIKit confined to presence and StoreKit lifecycle observation. Do not require a checkout of the server or receiver app to build the package.

- Keep public entry points in `Sources/NotifyKit/Notify.swift`, delivery in `Delivery/` and presence in `Presence/`.
- Keep queues isolated by project key and endpoint. Never write credentials to the queue or logs. Keep delivery fixed to Notify over HTTPS. Endpoint injection is internal to tests.
- Persist before upload. Preserve IDs, timestamps and exact encoded bytes across retries. Bound storage and batch sizes. Honor backoff on relaunch.
- Use Swift Testing. Use Xcode 26.4+ (Swift 6.3+). Run `swift test` on macOS and the unsigned iOS Release build in TESTING.md. Keep these checks in sync with .github/workflows/ci.yml. Only set `NOTIFY_TEST_ADMIN_TOKEN` for a disposable loopback integration server.
- Run hosted StoreKitTest coverage from this root with `xcodebuild -project StoreKitTests/StoreKitHost.xcodeproj -scheme StoreKitHost -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -parallel-testing-enabled NO test`. Substitute an installed iOS 17+ simulator. Keep the host, catalog and StoreKitTest dependency outside the SDK target.
- For background and process recovery run `bash StoreKitTests/lifecycle.sh SIMULATOR_UDID` on a dedicated booted simulator.
- Document public API and delivery changes in the README. Keep tokens, personal Xcode settings and generated files out of Git.

## Security checks

Run `gitleaks git --redact --log-opts=--all .` for history and
`gitleaks git --pre-commit --staged --redact .` before committing. Keep the Notify
rules alongside the default detectors. Review Dependabot updates before merging.
