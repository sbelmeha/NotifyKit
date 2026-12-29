# NotifyKit

Send events from your iOS or macOS app to Notify. For example, you can see when someone finishes onboarding, track the value of a purchase, or get an alert when an export fails. You choose which events trigger alerts in Notify.

Build with **Xcode 26.4 or later** (Swift 6.3+, iOS 26.4 or macOS 26.4 SDK or later). Apps can deploy to **iOS 16+ or macOS 13+**. NotifyKit has no external package dependencies.

## Send your first event

### 1. Add NotifyKit in Xcode

Choose **File → Add Package Dependencies**, paste the URL below, select **Exact Version** and enter `0.2.0`. Add the **NotifyKit** library to your app target.

```text
https://github.com/sbelmeha/NotifyKit.git
```

If you already have a local checkout, choose **Add Local** and select the folder containing `Package.swift`.

### 2. Connect your app

In Notify, leave demo mode and create a project for your app. Copy the **project write key** before leaving the setup screen. If you already have a project and need a new key, choose **Manage API keys**. The write key lets your app submit events. Keep account tokens and admin credentials out of your app.

Add `import NotifyKit` to your SwiftUI app file. Put this initializer inside your existing `App` struct, replacing the placeholder with your key. If you already have an initializer, copy just the configure call.

```swift
init() {
    Notify.configure("YOUR_PROJECT_WRITE_KEY")
}
```

Call `configure` on the main actor at every launch so pending events can resume. NotifyKit sends events to Notify over HTTPS.

### 3. Send and verify

Add `import NotifyKit` to a SwiftUI view file and put this button in the view’s `body`.

```swift
Button("Send test event") {
    Task {
        do {
            let id = try await Notify.send("hello_world")
            print("Notify accepted event", id)
        } catch Notify.DeliveryError.queued, Notify.DeliveryError.throttled {
            print("Saved for automatic retry")
        } catch {
            print("Notify delivery failed", error)
        }
    }
}
```

Run your app and tap the button once. In Notify, open the project’s setup screen and tap **Refresh events**. Look for **Test event received** and `hello_world` in **Activity**.

Want a push notification? Select the project and event type in a channel and enable notifications. A returned UUID confirms that the server accepted the event. Push delivery depends on your notification settings.

## Send events from your app

Call `Notify.send` where the action succeeds or fails. Event names need no registration. Use a stable name for filtering and put details that vary in the other fields.

```swift
// Inside an async throwing function
try await Notify.send(
    "export_completed",
    title: "PDF exported",
    value: 12,
    unit: "pages",
    properties: ["format": "pdf", "includes_images": true]
)
```

Only the name is required. Use 1–100 ASCII letters, digits, dots, underscores or hyphens.

| Parameter | What to pass |
| --- | --- |
| `title`, `description`, `icon` | Display details for the event. |
| `value`, `unit` | A `Decimal` and its unit. For a sale, use the amount and currency code, such as `USD`. |
| `properties` | A dictionary of strings, numbers, booleans or arrays. For variables, use `.string(format)`, `.number(amount)` or `.bool(isPro)`. |
| `userID` | An optional pseudonymous ID for this event. By default, omitted IDs group events by installation. |
| `id`, `timestamp` | Defaults are a new UUID and the current date. If you replay an action from your own storage, reuse its original UUID and timestamp so Notify can recognize duplicates. |

## Handle delivery errors

NotifyKit saves events on disk before uploading. If a connection drops, it retries with the same event ID while your app runs or when you configure the same key on a later launch.

| Result | What to do |
| --- | --- |
| `.queued` or `.throttled` | Let NotifyKit retry. Sending again with a new ID can create a duplicate. |
| `.unconfigured` | Call `Notify.configure` with a valid project write key before calling `send`. |
| `.insecureEndpoint` | NotifyKit refused an unsafe destination. Check for an SDK update. |
| `.rejected(400)` or `.rejected(413)` | Check the name, sensitive fields and [payload limits](#payload-limits). Reduce oversized events before sending again. |
| `.rejected(401)` | Verify the project write key is still active. An explicit invalid-key response clears that key’s queue and stops uploads until you configure a valid key. |
| `.queueFull` | The new event was skipped. Aggregate frequent events or drop low-priority ones. The queue holds up to 200 events or 1 MiB, whichever comes first. |

Concurrent calls share batches. Awaiting each send in a loop waits for each receipt. Avoid blocking checkout or other user actions on delivery. The SDK cannot wake a terminated app, and uninstalling the app removes pending events.

### Payload limits


- Before queueing, NotifyKit checks names (1–100 ASCII letters, digits, dots, underscores or hyphens), title (200), description (2,000), icon (64), userID (256) and unit (32). Text limits count Unicode scalars. NUL is invalid.
- Supply up to 50 properties. Keys allow 100 scalars and string values 1,000. Arrays allow 50 elements and at most two array levels beneath the properties dictionary. Invalid fields throw `Notify.DeliveryError.rejected(400)`. An otherwise valid event over 64 KiB after JSON encoding throws `.rejected(413)`. Neither error queues the event or truncates its fields.

## Choose what to track

Set these options together in the same launch call. This example disables automatic user IDs, enables Live Users and tracks verified production purchases.

```swift
Notify.configure(
    "YOUR_PROJECT_WRITE_KEY",
    trackActiveUsers: true,
    generateAnonymousUserID: false,
    trackStoreKit: true
)
```

### Group events by user

By default, a call without a `userID` uses a random ID saved in UserDefaults for this installation and project. The project owner can see it in event details and exports. Pass your own pseudonymous `userID` to override it for one event.

- To omit the automatic ID, set `generateAnonymousUserID: false` at every launch. Explicit IDs still work.
- On shared devices, call `Notify.resetAnonymousUserID()` at logout. The next anonymous event gets a fresh ID when automatic IDs are enabled. Queued events, past events and Live Users keep their existing IDs.
- When rotating project-scoped keys, the anonymous ID stays the same. Queues and Live Users are separate for each key. For legacy keys, see [key rotation](#key-rotation).

### Count live users

Set `trackActiveUsers: true` to count installations active in the last 15 minutes. This is off by default. Each device sends a separate installation ID when your app becomes active and every five minutes while active. Heartbeats are never queued. Omit the option to stop tracking.

A first report can mark fresh events as new installations for 15 minutes. Reinstalling, clearing preferences or turning on tracking for existing users can make them appear new. Review the [privacy guide](APP-PRIVACY.md) before enabling this feature.

## Track StoreKit purchases

Set `trackStoreKit: true` in your launch call to report verified purchases and subscription changes. Tracking is off by default. The first scan establishes a baseline so existing purchases won’t flood your inbox. Remove manual events that report the same purchases to avoid duplicate alerts.

To enable purchases with the other defaults, call `Notify.configure(key, trackStoreKit: true)`.

### Report purchases at checkout

The observer may only see a purchase when the app next becomes active. Finished consumables can disappear from history. For consumables or prompt reporting, forward the result from your existing checkout while tracking is enabled. NotifyKit deduplicates forwarded transactions and automatic observations.

```swift
// purchaseResult is the Product.PurchaseResult from your existing checkout.
if case .success(let verification) = purchaseResult {
    await Notify.track(transaction: verification)
}
```

Keep your verification, entitlement delivery and finishing logic. NotifyKit ignores unverified results, never finishes a transaction, starts a purchase or calls AppStore.sync(). Forwarding waits for local reconciliation, not an upload receipt.

### Test with Sandbox or Xcode

Use a separate Notify project. Add `includeStoreKitTesting: true` after `trackStoreKit: true` in your configuration. Launch once, make a test purchase and check Activity. Relaunch to check that the event appears only once. Omit the testing flag in production.

### Events

| Events | Trigger |
| --- | --- |
| `trial_started`, `trial_converted`, `trial_cancelled` | Introductory free trial, first paid renewal after it, or observed auto-renewal switch-off during it |
| `subscription_started`, `subscription_renewed`, `subscription_resubscribed` | Paid purchase, paid renewal, or purchase after a known lapse |
| `subscription_cancelled`, `subscription_reactivated` | Active subscription’s verified auto-renewal changes off or back on |
| `subscription_expired` | Verified expired status and elapsed access period |
| `subscription_billing_issue`, `subscription_billing_recovered` | Entry into retry or grace, then return to active status |
| `purchase_completed`, `purchase_refunded` | Consumable or non-consumable purchase, or an explicit full or prorated refund including subscriptions |

A renewal in billing retry or grace with an unelapsed period is held until verified recovery. Recovery can produce both the confirmed payment (renewal or trial conversion) and a separate billing recovery notice. Only the payment carries a revenue value. A retry referencing an already ended paid period does not suppress that historical payment.

When renewal is disabled or a grace period has an end date, the observer schedules a single status check just after access is due to end. Expiration still requires verified expired status. If the app is suspended or StoreKit has not updated yet, the next activation or status update can reconcile it.

A paid upgrade with purchase reason is a start. A plan change billed at renewal follows renewal rules. Scheduling a downgrade alone creates no purchase. Promotional free periods do not count as paid renewals or introductory trials. Family Sharing transactions and ambiguous revocations are excluded. Older systems or transactions may lack refund type, offer mode or reason, limiting classification. A refund does not imply the entire original price was returned.

<details>
<summary>StoreKit event fields, timing and recovery limits</summary>

Events use normal title, icon and description fields. Paid events use the transaction price and currency for value and unit when available. Catalog lookups supply only display name and subscription period. Properties, when available, are `product_id`, `product_name`, `product_type`, `subscription_group_id`, `transaction_id`, `original_transaction_id`, `price`, `currency`, `subscription_period`, `purchase_date`, `expiration_date`, `offer_type`, `offer_payment_mode`, `offer_period`, `auto_renew`, `environment`, `occurred_at` and `detected_at`. Purchase, expiration and refund timestamps use StoreKit dates. For observed state changes without a known occurrence date, the event uses detection time and omits `occurred_at`.

Review Purchase History disclosures before enabling. Transaction IDs can link purchases. With automatic IDs enabled, new trials, subscriptions, resubscriptions and one-time purchases since tracking began this session or the last ID reset share the anonymous ID used by ordinary sends. Set `generateAnonymousUserID: false` to opt out. Earlier purchases, renewals, trial conversions, refunds and other subscription updates omit the user ID. A per-event custom ID is never inherited. Receipts, signed payloads and account tokens are omitted.

### When purchases appear

- NotifyKit listens to [transaction updates](https://developer.apple.com/documentation/storekit/transaction/updates) and [subscription status updates](https://developer.apple.com/documentation/storekit/product/subscriptioninfo/status-swift.struct/updates). Apple returns a successful same-device checkout directly to the caller. An observer cannot count on a second callback.
- Launch and activation reconcile history, current entitlements and subscription status. Three additional checks around 1, 3 and 8 seconds after startup or activation read only [current entitlements](https://developer.apple.com/documentation/storekit/transaction/currententitlements) and unfinished transactions. They stop when the app resigns active. There is no continuous polling. These timers start from app lifecycle events, **not** each purchase.
- A lifetime purchase made later while continuously active may remain invisible until the next activation or launch. Payment sheet dismissal is not a reliable activation signal. Finished consumables are absent from entitlements and normally absent from history.
- The first scan silently baselines existing history and renewal state. Purchases dated from enablement onward qualify even during setup. Repeated configuration reuses the observer. Turning tracking off stops observation. Already persisted events can still be delivered and re-enabling can recover intervening purchases.

### Recovery limits

- A closed app cannot guarantee real-time reporting. If the customer never returns, events may never arrive. Multiple missed renewals can be recovered in date order from [Transaction.all](https://developer.apple.com/documentation/storekit/transaction/all). Finished consumables are normally absent. Forward them or consider Apple’s SKIncludeConsumableInAppPurchaseHistory option where supported.
- Intermediate status changes can be missed. The first verified state is a baseline. Subscription comparisons use the environment and original transaction ID, so separate purchase histories in one group do not inherit each other’s trial or billing state. A new original ID without a known prior period is treated as a new purchase. Expiration alone never implies cancellation. Device clock skew, incomplete history and StoreKit availability can affect classification.
- A local checkpoint per project write key keeps subscription state, recent transaction and refund IDs and up to 200 pending observations before handoff to the existing bounded retry queue. At capacity, the observer requests another history scan when pending observations drain. A transient change or finished consumable missing from the next scan may be lost. Very late arrivals outside the retained window may be missed. A reinstall, key change or another device has a separate baseline. Stable transaction UUIDs help the server deduplicate purchases within a project, but locally observed state changes cannot guarantee exactly-once delivery across devices.

</details>

## Privacy

Review the [App Store disclosure guide](APP-PRIVACY.md) for your SDK version, configuration and event payloads.

Choose a small allowlist of fields. Keep personal details, credentials and raw errors out of events. NotifyKit rejects recognized credential strings and reserved metadata keys such as `password`, `api_key` and `accessToken` with `rejected(400)` before queuing. The server independently checks the entire batch. Other sensitive text can still pass through.

The persistent queue holds readable event content inside the app container. Its directory is excluded from backups. Live users are optional and use an installation identifier. The package includes a privacy manifest for its own data use and UserDefaults access. Review your app’s disclosures for the fields you send, how you associate them with people and how you use them.

When available, the hosted server saves the approximate network country of each event upload with the event, even when Live Users is off. The privacy manifest declares this estimate as Coarse Location, linked for App Functionality and Analytics. The project owner can see it with the event user ID and in exports. VPNs, relays and delayed uploads can affect the estimate.

## Integration reference

<details>
<summary>Network requests, retry timing and batch limits</summary>

### HTTP transport

NotifyKit sends data only to Notify over HTTPS. Event uploads and optional activity heartbeats use an ephemeral session with no cookie storage, URL credential storage or cache. Redirects are declined so another endpoint cannot receive a forwarded request body. An unconfirmed upload stays queued for the original destination. A failed heartbeat is discarded.

### Persistent delivery

NotifyKit writes an event atomically to Application Support before uploading it. The original bytes include the event ID and timestamp. Queue directories are excluded from backup and isolated by project write key. The write key is never saved in the queue. Use the same key to resume a pending queue.

- A returned UUID means the server confirmed the event. If the app terminates before receiving confirmation, the next launch can safely resend the same ID.
- A transport failure, missing confirmation or temporary server failure leaves the event on disk. `.queued(id:)` and `.throttled(retryAfter:)` both mean the SDK owns the retry. Avoid submitting another copy.
- Delivery resumes while the app is running and on the next configuration after termination. The SDK does not launch the app in the background. The queue saves the deadline and consecutive failure count together. If a deadline passed while the app was closed, delivery resumes with up to one second of random delay.
- Retry delays double from one second to five minutes. NotifyKit waits at least the longer of that delay and the server’s `Retry-After` value (whole seconds or a GMT HTTP date). It then adds a random delay from zero to half that minimum, with the random window bounded between one and 60 seconds. For example, a 60-second server delay on the first failure results in a retry after 60–90 seconds.
- When NotifyServer explicitly rejects a deleted, revoked or invalid key with HTTP 401 and `Notify-Project-Key: invalid`, NotifyKit stops that destination’s uploads and heartbeats, removes its local queue and returns `.rejected(401)` to waiting and subsequent sends. Configure a valid replacement key to resume. Other keys keep their queues. An offline device learns of deletion on its next request.
- HTTP 408, 425, 429 and 5xx responses keep events queued. Other 4xx responses are terminal for an individual event. When a batch receives 400 or 413, the SDK tries smaller batches to isolate invalid records. The normal batch size returns after the queue drains.
- Invalid input, permanent HTTP rejection and a full queue are terminal. A file write error is surfaced to the caller. Events that never finished writing, including calls interrupted before enqueue, are not guaranteed to survive. Removing the app also removes its queue.

### Bursts and backpressure

Configure once per sender. Concurrent `send` calls share a queue and complete after the server confirms the submitted IDs. A single call uses the single-event route. Calls made one after another with `await` wait for individual receipts.

- Before queueing, NotifyKit checks names (1–100 ASCII letters, digits, dots, underscores or hyphens), title (200), description (2,000), icon (64), userID (256) and unit (32). Text limits count Unicode scalars. NUL is invalid.
- Supply up to 50 properties. Keys allow 100 scalars and string values 1,000. Arrays allow 50 elements and at most two array levels beneath the properties dictionary. Invalid fields throw `Notify.DeliveryError.rejected(400)`. An otherwise valid event over 64 KiB after JSON encoding throws `.rejected(413)`. Neither error queues the event or truncates its fields.
- The SDK initially waits 50 ms for a single event. If multiple events are waiting and the batch has room, it collects them for up to 200 ms total. Pacing counts toward that window. Arrivals never restart the timer. Retries and full batches skip the extra wait. It sends one request at a time with up to 50 events or 256 KiB. Requests start at least 100 ms apart, paced to an average of at most 50 events per second per queue. A single encoded event may be up to 64 KiB.
- Outstanding work is bounded at 200 events and 1 MiB of encoded bodies. New calls beyond either limit throw `Notify.DeliveryError.queueFull`. Skip low-priority telemetry or aggregate it before sending. Avoid retry loops.
- HTTP 429 and 503 can trigger up to two retries with delays of at most 30 seconds each while the caller waits. A longer delay or continued overload returns control to the caller while delivery stays pending. Smaller server burst limits trigger batch splitting.

Server intake limits apply to all devices sharing a project. Each submitted event counts toward the project budget, including retries. Batching reduces the number of requests.

</details>

### Key rotation

New write keys include the project UUID. For older opaque keys, first ship this SDK with the existing key. Each installation needs a successful event receipt with that key before switching to a new project-scoped key. Without that association, NotifyKit cannot safely recover the old ID. Existing split histories stay separate. Queued events and opt-in Live Users remain scoped to the individual key.

<details>
<summary>Live Users identifiers and retention</summary>

The server counts installations seen in the past 15 minutes. A fresh event upload also carries the same UUID in the `Notify-Installation-ID` header on its first attempt within 15 seconds of the event timestamp. The SDK keeps that header out of stored events and omits it on retries. Multiple devices count separately. Inactive apps leave the live count automatically. The dashboard separately retains project-specific installation hashes, active dates and hours, last daily activity times, country estimates and app versions, first-visit flags and aggregate samples for up to 730 UTC days for yearly comparisons. Pings are never queued or delivered as events. Review your app’s privacy disclosures before enabling this option.

With Live Users enabled, heartbeats and fresh uploads carrying an installation ID include the app release version from `CFBundleShortVersionString` in `Notify-App-Version` when available. Dashboard uses the latest observation per active installation to show update adoption.

### First seen

With live tracking enabled, a new installation ID also marks its first heartbeat with `Notify-First-Seen: 1`. The SDK clears the flag after a 204 response. The hosted service saves a new-user marker on fresh event uploads that match this installation during the 15 minutes after its first marked heartbeat. The marker stays with those events in the inbox and exports. IDs already created by older NotifyKit versions are not marked on upgrade. The live chart shows 15 minutes of first reports. A reinstall, cleared preferences or enabling tracking for an existing user can look like a new installation. Failed connections can delay the first report. No extra request is required.

</details>

Working on the SDK itself? See [Testing NotifyKit](TESTING.md).

## License

NotifyKit is available under the [MIT License](LICENSE).
