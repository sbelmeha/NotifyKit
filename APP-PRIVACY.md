# App privacy for apps that send events with NotifyKit

Start with the package revision in your app’s archive, the options supplied to `Notify.configure`, the events you send and how Notify processes them. Your App Store answers cover your entire app, including other libraries. [Apple’s privacy definitions](https://developer.apple.com/app-store/app-privacy-details/) explain collection, purposes, linkage and tracking.

## Inventory each enabled path

| What your build sends | Categories to review | Decision |
| --- | --- | --- |
| Onboarding steps, signups, feature use and event times | Product Interaction | Select Analytics for funnel or behavior measurement. Select App Functionality for data needed to operate the feature. Select both if both uses apply. |
| Developer-supplied account ID | User ID | Treat a stable account identifier as linked. Never send email addresses, names or credentials as a substitute for an opaque ID. |
| Automatically generated event user ID | User ID and potentially Device ID | A persistent random identifier can group activity across launches. Review whether it identifies an installation, a person or both. It can remain linkable without a real name. |
| HTTP event uploads | Coarse Location | Notify retains the approximate network country when available. Include this in your review even when Live Users is off. |
| Optional Live Users | Device ID, Product Interaction and Coarse Location | An installation ID and activity updates support audience counts. The hosted service can use country estimates derived from the network. Assess the Analytics purpose and linkage to events from the same installation. |
| Verified purchases, plan names, renewals and transaction amounts | Purchase History | Review the actual amount and properties. Consider additional financial categories if you collect that information. Never send card data. |
| Error categories or performance measurements | Other Diagnostic Data, Performance Data or Crash Data as applicable | Distinguish a business event such as a cancelled checkout from a technical failure. Prefer a small set of status codes to raw error strings or stack traces. |
| Text, titles, descriptions and custom properties | Other User Content or the specific category represented by each value | A developer-defined constant and a user-entered field have different implications. Check every key, value and identifier before enabling delivery. |

## Check your configuration

- **Automatic StoreKit events.** With `trackStoreKit` enabled, NotifyKit sends verified purchase and subscription details to Notify. By default, new trials, subscriptions, resubscriptions and one-time purchases share the anonymous ID used for ordinary events such as onboarding. This links checkout activity to an installation. Set `generateAnonymousUserID: false` to disable automatic IDs for both paths. StoreKit events never inherit a custom ID from a separate send.
- **Purchase history.** Purchases dated before tracking began in the current session or before the latest ID reset omit the user ID. Renewals, trial conversions, refunds and other subscription updates also omit it. Transaction and original transaction IDs can still link purchases over time. Review Purchase History, linkage, purposes and retention. The SDK manifest declares Purchase History and User ID as linked. StoreKit events omit account tokens, signed payloads and receipts. See [StoreKit event fields](README.md#track-storekit-purchases).
- **Event identity.** By default, NotifyKit generates a random ID per installation and project when you omit `userID`. This ID can persist across write key rotations. To omit it, set `generateAnonymousUserID: false` and omit explicit IDs. Resetting the ID affects future sends. Queued and previously retained events can still carry the old ID. The unique ID used to retry a single event is separate.
- **Presence.** Live Users is off by default. Enabling `trackActiveUsers` sends an installation ID on activation, periodically while active and with eligible new events. The hosted service counts live activity over 15 minutes. The dashboard separately retains project-specific installation hashes, active dates and hours, last daily activity times and country estimates, first-visit flags and aggregate samples for up to 730 UTC days for yearly comparisons. During the first-visit window it stores a new-user marker with matching event uploads. This marker can be linked to any user ID on the event. Turning off presence does not turn off event identity. Check both switches independently.
- **Network country.** Notify estimates the country from the upload network when available and stores it with the event, even when Live Users is off. The estimate can be linked to an event user ID or an active installation. Notify uses it to display country in event details and to analyze activity by country. The [package manifest](Sources/NotifyKit/PrivacyInfo.xcprivacy) declares Coarse Location as linked for App Functionality and Analytics. Notify does not use it for tracking or access GPS.
- **Local storage.** Offline queuing delays transmission. Notify’s hosted 30-day event window starts on receipt. A locally queued event is still intended for upload.
- **Tracking.** Review [Apple’s tracking rules](https://developer.apple.com/app-store/user-privacy-and-data-use/) across partners. Audience counts alone do not establish cross-company advertising tracking. Reassess advertising, data broker sharing and identity matching separately.

## Before shipping

1. Test a fresh installation, account switch, background return, relaunch and offline retry with synthetic events in a dedicated test project. Check which identifiers are sent and when they change.
2. For each retained field, record source, purpose, recipient, retention, linkage and tracking. Include purchases and other business-specific data the package cannot infer.
3. Explain the use of Notify, optional activity counts, retention, controls and the contact route for privacy requests in your app’s policy. Confirm which data can be located or removed for an individual.
4. Compare the signed archive privacy report with your inventory. Resolve discrepancies and complete [App Store Connect’s App Privacy form](https://developer.apple.com/help/app-store-connect/manage-app-information/manage-app-privacy/) for your app.
