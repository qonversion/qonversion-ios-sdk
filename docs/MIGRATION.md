# Migrating from the Objective-C SDK (5.x / 6.x) to Swift SDK 7

This SDK is a full Swift rewrite with an async/await-first API. Existing installs migrate automatically — the stored Qonversion user id is picked up on the first launch of the new version, so your users keep their identity, purchases and entitlements. No data migration code is needed.

On that first launch the SDK also carries over the Objective-C SDK's local
caches: the cached entitlements (with their sources, renew states, dates and
store transactions) and the product → entitlements mapping. That mapping is
what lets the SDK calculate access from verified StoreKit purchases offline.
The SDK can also reuse valid cached access. The old keys are consumed once read.

The previous SDK's offline purchase reports remain archived during the
upgrade. See [Offline purchase queue](#offline-purchase-queue-of-the-objective-c-sdk).

## Requirements

- iOS 15.0+ / macOS 12.0+ / tvOS 15.0+ / watchOS 8.0+ / visionOS 1.0+ (previously iOS 9)
- The public API is Swift. Objective-C apps can call it through an app-owned Swift adapter, or stay on 6.x.
- Use Swift Package Manager and [set the minimum version to 7.0.0](../README.md#installation). A requirement of `from: "6.0.0"` stays on 6.x. CocoaPods and Carthage are no longer supported.
- Purchases run natively on StoreKit 2; StoreKit 1 is not used
- App Store promoted purchases surface via `promoPurchaseIntents` on iOS 16.4+ and macOS 14.4+ (a known gap on iOS 15.0–16.3). StoreKit declares `PurchaseIntent` unavailable on watchOS, tvOS and visionOS, so there the stream exists but finishes immediately — a `for await` over it is safe and returns at once
- On visionOS, call `setPurchaseConfirmationScene(_:)` before purchasing — see [visionOS purchases](#visionos-purchases)

On Mac Catalyst, SDK device metadata reports the host macOS version. On older systems this can differ from the iOS compatibility version reported by 6.x.

## API mapping

Every completion-handler API became `async`. Errors are thrown instead of passed to callbacks.

| Objective-C SDK | Swift SDK |
|---|---|
| `Qonversion.initWithConfig(configuration)` | `Qonversion.initialize(with: configuration)` |
| `identify(userID)` / `identify(userID, completion)` | `try await identify(userID)` |
| `logout()` | `await logout()` — use for explicit sign-out |
| `userInfo(completion)` | `try await userInfo()` |
| `products(completion)` | `try await products()` returns an array. Match `product.qonversionId` to look up a dashboard product. |
| `purchaseWithResult(product, options, completion)` | `try await purchase(product, options: options)` |
| `restore(completion)` | `try await restore()` |
| `checkEntitlements(completion)` | `try await checkEntitlements()` |
| `checkTrialIntroEligibility(productIds, completion)` | `try await checkTrialIntroEligibility(productIds)` returns a status per product ID, without the 6.x eligibility wrapper. |
| `getPromotionalOfferForProduct(product, discount, completion)` | `try await getPromotionalOffer(for: product, discountId: discountId, appAccountToken: token)` |
| `syncHistoricalData()` | `syncHistoricalData()` — unchanged, still once per install |
| `setDeferredPurchasesListener(listener)` | `for await purchase in Qonversion.shared.deferredPurchases { ... }` |
| `setEntitlementsUpdateListener(listener)` *(deprecated)* | `entitlementsUpdates` — the entitlements-only projection of the same stream |
| `setPromoPurchasesDelegate(delegate)` | [`Qonversion.shared.promoPurchaseIntents`](#listeners-became-streams) |
| `handlePurchases([QONStoreKit2PurchaseModel], completion)` | `await handlePurchases([VerificationResult<Transaction>]) -> Bool` — pass StoreKit 2 results directly; the returned flag replaces the completion |
| `setUserProperty:value:` / `setCustomUserProperty:value:` | `setUserProperty(key:value:)` / `setCustomUserProperty(key:value:)` — the key-first order and `.tenjinAnalyticsInstallationId` are preserved |
| `userProperties(completion)` | `try await userProperties()` |
| `forceSendProperties(completion)` | `await forceSendProperties()` |
| `collectAppleSearchAdsAttribution()` / `collectAdvertisingId()` | unchanged |
| `remoteConfig(...)` / `remoteConfigList(...)` | `try await remoteConfig(contextKey:)` / `try await remoteConfigList(...)` |
| `attachUserToExperiment` / `detach...` / `...RemoteConfiguration` | unchanged, `async throws` |
| `invalidateRemoteConfigsCache` | `invalidateRemoteConfigsCache()` — unchanged: synchronous, no request of its own |
| `presentCodeRedemptionSheet()` | unchanged; plus `presentOfferCodeRedeemSheet(in:)` on iOS 16+ |
| `isFallbackFileAccessible()` | unchanged |
| `QONEnvironment` on the configuration | Pass `environment: .sandbox` to `Configuration` for test builds. See [Sandbox users](#sandbox-users). |

### User, product and storage names

- Read `user.id` for the former `user.qonversionId`, and `product.storeId` for `product.storeID`.
- Use `product.displayPrice` for localized display and `product.subscription?.subscriptionPeriod` for the billing interval. StoreKit metadata can be absent while the store is unavailable.
- Use `product.category` for `.subscription`, `.inApp` or `.unknown`. The more specific `product.type` distinguishes consumables, non-consumables, non-renewing subscriptions and auto-renewable subscriptions.
- Version 6.18 exposed paid introductory periods in `trialPeriod` too. Read those from `product.subscription?.introductoryOffer?.period` in 7.
- Use `product.hasTrialOffer` and `product.trialPeriod` for a configured free trial. `product.hasIntroOffer` covers paid introductory pricing only (`.payAsYouGo` or `.payUpFront`). Read the price and billing schedule from `product.subscription?.introductoryOffer`.
- Without StoreKit metadata the category is `.unknown`, both flags are false and the trial period is `nil`. Check `checkTrialIntroEligibility(_:)` before promising an offer to a user. An `.eligible` status can apply to paid pricing. Only show a free trial if `product.hasTrialOffer` is also true. The product still describes the configured offer after that user has consumed it.
- If you set a custom suite in 6.x, pass the same `UserDefaults(suiteName:)` to `Configuration(userDefaults:)` on upgrade.

### External identities

Keep the existing external ID on upgrade. The SDK percent-encodes it when building the request path. The v4 SDK contract accepts email addresses, including `+`. It requires an ID of 1–255 UTF-8 bytes and excludes slash and the standalone path segments `.` and `..`. The stage contract suite includes an email identify round trip.

Call `try await Qonversion.shared.identify(newID)` directly to switch accounts, including when the new ID has never signed in. If the current profile already belongs to another account and the server returns `user_already_converted`, the SDK requests a separate profile for the new ID. An existing ID selects its linked profile.

Use `await Qonversion.shared.logout()` when the user explicitly signs out. It restores the installation’s original user ID, which can stay the same if the first sign-in linked a new external ID to that user. If sign-out is in progress, let it complete before the next sign-in. If identification fails, keep the next account's paid features unavailable until identification succeeds. A purchase waiting for that call also fails before StoreKit opens. Retry the purchase after you confirm the intended account.

### Apps that make their own purchases in Analytics mode

Before adopting 7.0, move the host purchase path from `SKPaymentQueue` to StoreKit 2.
Deliver the verified purchase to its rightful account idempotently, even when
Qonversion is offline. Persist delivery by transaction ID across retries.
Pass the verified StoreKit 2 result to `handlePurchases(_:)` before finishing it
in the host. An unverified result, a pending concurrent report or a temporary
reporting failure returns `false`. Retry unconfirmed transactions before finishing
them. If the transaction belongs to a previous account, keep it pending until that account returns. Do not retry under the next account. A terminally rejected purchase can return `true`, so read entitlements
separately when granting access.
Apps that still make and finish SK1 payments
can keep the 6.x SDK for automatic tracking.

In an app-hosted test on iOS 27.2, a same-launch SK1 purchase produced no automatic
SDK report. Once the host finished a consumable, neither the unfinished sweep nor a
history sync recovered it with the default StoreKit history configuration.

### Listeners became streams

The deferred stream also receives renewals and transactions from other devices.
Check the product type and deduplicate by transaction ID before granting goods.
Observe revocations through `entitlementsUpdates`. Use a long-lived consumer per event stream. Live subscribers can receive the same transaction. Unread events can be delivered to a replacement subscriber while the app is running. The buffer does not survive process termination.

Delegate/listener protocols are gone. Both streams follow the style of StoreKit's `Transaction.updates`: every access returns an independent stream, subscribe from as many places as you need, and promo purchase intents arriving before your first subscription are buffered. To accept an App Store promoted purchase, subscribe to `promoPurchaseIntents` and call `purchase()` on the intent. In 6.x the SDK accepted the store payment by default when the app had no delegate.

```swift
// before: conforming to QONDeferredPurchasesListener
Task {
    for await purchase in Qonversion.shared.deferredPurchases {
        // purchase.transaction and purchase.entitlements, like QONPurchaseResult;
        // purchase.entitlementsSource tells whether the backend answered or
        // the SDK calculated them locally
        refreshUI(with: purchase.entitlements)
    }
}

// before: conforming to QONPromoPurchasesDelegate
Task {
    for await intent in Qonversion.shared.promoPurchaseIntents {
        do {
            let result = try await intent.purchase()
            refreshUI(with: result.entitlements)
        } catch {
            // Handle cancellation or failure and keep listening.
        }
    }
}
```

### Errors

`NSError` with `QONErrorCode` became the thrown `QonversionError` with a typed `type`:

```swift
do {
    let result = try await Qonversion.shared.purchase(product)
} catch let error as QonversionError {
    switch error.type {
    case .purchaseReportingFailed:
        // Store purchase succeeded. Do not buy again. Check access or offer Restore.
        _ = try await Qonversion.shared.checkEntitlements()
    case .purchaseCanceled: break            // the user changed their mind — not a failure
    case .purchaseInProgress: break           // another purchase call for this product is running
    case .purchasePending: break              // Ask to Buy / SCA: completes later via deferredPurchases
    default: showError(error.message)         // error.error carries the underlying failure
    }
}
```

The numeric `QONErrorCode` is gone. What the backend answered is still available
unfiltered on `error.apiCode` (a snake_case slug) and `error.apiType`
(`internal` | `logical` | `request` | `resource`, absent on the `/v4/web`
surface), so handling more specific than `type` stays possible.

`type` is derived from the HTTP status and then refined by the backend code.
The refinement never overrides the two classifications the SDK acts on itself:
401/402/403 stay `.critical` (they latch the revoked-key stop) and 5xx stays
`.internal` (it drives the offline entitlements fallback). In code migrating
from `QONErrors.isAuthorizationError`, inspect `QonversionError.type` for
`.critical`, including the underlying `QonversionError` when an operation
wraps the network failure.

These are the backend codes that map to a type of their own; anything else
keeps the status-derived type and reaches you as `apiCode`:

| Backend code | `QonversionErrorType` |
|---|---|
| `invalid_data`, `invalid_request`, `validation_error`, `invalid_entitlement_data` | `.invalidRequest` |
| `not_found`, `relation_not_found` | `.resourceNotFound` |
| `too_many_requests` | `.rateLimitExceeded` |
| `purchase_fraud` | `.fraudPurchase` |
| `store_not_configured`, `store_creds_failed`, `token_not_found` | `.projectConfigError` |
| `subscription_period_parse_error`, `apple_purchase_type_error`, `conflicting_purchase_found` | `.receiptValidationError` |

`.paymentNotAllowed` and `.storeProductNotAvailable` have no backend code — they
come from StoreKit failures (parental controls, a product missing from the
current storefront).

`.networkConnectionFailed` also has no backend code: it means the request never
reached the backend at all (a connection-class `URLError` after the transport
retries were exhausted). The legacy SDK surfaced these as raw `NSURLError`s;
here the underlying failure stays available on `error.error`. A response that
arrived but could not be read remains `.invalidResponse`.

One mapping is contextual: on the remote config endpoints `not_found` and
`relation_not_found` mean *this user (or this context key) has no
configuration*, not "the SDK asked for something that does not exist". There
they become `.remoteConfigurationNotAvailable` — the counterpart of the ObjC
SDK's `QONErrorCodeRemoteConfigurationNotAvailable`. Everywhere else the 404
family stays `.resourceNotFound`.

A load abandoned because the SDK switched users (a logout, or an identify that
resolved to another user) fails with `.canceled` rather than a bare
`CancellationError` — the call is safe to repeat once the switch is done.

`userInfo()` answers from the persisted user record when the network fetch
fails, like the Objective-C SDK always did; it throws only when there is no
user at all.

Remote config failures are no longer flattened into
`.loadingRemoteConfigFailed`: a classified backend failure reaches you with its
own `type`, `apiCode` and `apiType`. `.loadingRemoteConfigFailed` and
`.loadingRemoteConfigListFailed` are now what they say — the failure could not
be classified.

### Remote config source is optional

`RemoteConfig.source` is now `Source?`. The backend reports no source for an
unassigned config, and treating that as a malformed payload used to fail the
whole decode — one sourceless config took the entire list down with it. Unwrap
it (`config.source?.contextKey`) where you read it. For an assigned source, the default context now has a nil `contextKey`; update comparisons that previously checked for an empty string.

### visionOS purchases

visionOS has no scene-less StoreKit purchase call: the system needs to know
which of the app's scenes the purchase sheet belongs to. Name it once, the same
way `presentOfferCodeRedeemSheet(in:)` takes a scene:

```swift
Qonversion.initialize(with: configuration)

// visionOS only — the method does not exist on other platforms
Qonversion.shared.setPurchaseConfirmationScene(windowScene)

let result = try await Qonversion.shared.purchase(product)
```

Call it **after `Qonversion.initialize(with:)`** and before the first
`purchase(_:options:)`, and update it when the scene your paywall lives in
changes. Calling it before `initialize` drops the scene and logs a warning.
The scene is held weakly, so a discarded scene is not kept alive. Purchasing
without one throws a `QonversionError` of type `.purchaseSceneMissing` instead
of crashing. Nothing changes on iOS, macOS, tvOS or watchOS.

### Purchase result

On a clean install, `purchase()` and `restore()` require a backend user before they call StoreKit. If creating or loading that user fails, these calls throw. Retry when the network is available. The bundled fallback file can support offline access checks, but cannot create the user.

`purchase` returns `PurchaseResult` with the verified store `transaction` and the resulting `entitlements`. If the purchase report fails because Qonversion is unreachable, the SDK can return locally calculated entitlements and keep the report for a retry. Local access does not confirm server delivery. If the app never runs again, the SDK cannot guarantee delivery.

## Removed APIs

| API | Replacement |
|---|---|
| `offerings(completion)` and `Product.offeringId` | Removed — offerings are gone product-wide and the backend no longer returns them. Manage paywall products with [Remote Configs](https://documentation.qonversion.io/docs/migrate-offerings-to-remote-configs). |
| `purchase(productID, completion)` and other deprecated purchase variants | `purchase(_:options:)` with a `Qonversion.Product` |
| `attribution(data, fromProvider)` | Removed — was already a deprecated no-op; attribution works automatically |
| `setNotificationsToken` / `handleNotification` | Removed — were deprecated automation APIs |
| `launchMode` implicit default | `Configuration(projectKey:launchMode:)` requires an explicit mode |

## Sandbox users

Use the regular project key and choose the user environment before initialization.
The default is `.production`. For example, a test build can use:

```swift
let configuration = Qonversion.Configuration(
    projectKey: projectKey,
    launchMode: .subscriptionManagement,
    environment: .sandbox
)
Qonversion.initialize(with: configuration)
```

This marks new Qonversion users as sandbox users even before their first purchase.
StoreKit determines the environment of each transaction independently. The SDK
adds the `test_` prefix to the credential once. A key that already starts with
`test_` keeps its sandbox behavior even with the default configuration.

Use separate installations for testing and production. Changing the effective
key between launches resets local SDK state, including the anonymous user and
cached entitlements. A 6.x upgrade can reuse an existing user ID. This setting
does not reclassify previously created users.

## Detailed restore results

Keep calling `restore()` for the dictionary of entitlements. To handle individual
transaction reporting failures alongside access, call `restoreWithResult()` once
instead. Both methods continue to the next transaction after a failed report.

```swift
let result = try await Qonversion.shared.restoreWithResult()
let premium = result.entitlements["premium"]?.active == true
for failure in result.failures {
    print(failure.productId, failure.error.apiCode ?? failure.error.message)
}
```

The simple method can throw after a partial success, for example on an
unclassified 422. Use the detailed method to preserve both access and errors.
An empty failures array does not prove a complete restore. A user change can
discard earlier reports and a failed store read can return existing access.
A failure identifies the StoreKit product, optional transaction ID and error.
An offline purchase may grant access locally even if its report failed.
Use entitlements to decide access. The failures list covers attempted reports
only. A store read failure can still return existing backend entitlements.
Handle thrown errors when the overall restore cannot return access.

### Purchase reports that require action

When v4 returns HTTP 422 with `restore_required`, offer the user an explicit
Restore action. For `invalid_transaction`, inspect the failure before trying
again. Neither response confirms delivery. The SDK keeps the transaction
unfinished and stops automatic reporting for that user and transaction.
A successful Restore clears the restriction. Use `restoreWithResult()` to
inspect individual failures alongside any available entitlements.

In Analytics mode, `handlePurchases(_:)` returns `false` for these responses.
The app still owns StoreKit completion. Avoid immediate retry loops.

A legacy `purchase_fraud` response can mean that store data is temporarily
unavailable. The SDK keeps the signed report for a later check. HTTP 429
and 503 also retain the report and delay retries, respecting `Retry-After`.
Only 503 of these two responses permits a new local entitlement calculation.

A purchase acknowledgement must include the same `user_id` as the request.
An empty or different ID leaves delivery unconfirmed. Restore and history
sync keep the current profile and its identity. There is no need to identify
again after either call.

## Historical purchases

Both `restore()` and `syncHistoricalData()` report the latest verified,
non-revoked subscription transaction for each original transaction ID and
product ID pair. Separate purchases of the same one-time product are reported
by transaction ID. The SDK can only report transactions available from StoreKit.
An upgrade preserves the once-per-install history sync flag.

## User fields

`Qonversion.User` exposes `originalAppVersion` — the app version the user
originally downloaded from the App Store, for grandfathering older installs.

The SDK resolves it on the device from the StoreKit 2 app transaction; the
backend neither serves nor accepts the field. It is read once per process and
persisted with the user, so `userInfo()` carries it whether the user came from
the network or from the local cache. Expect `nil` below iOS 16, macOS 13,
tvOS 16 or watchOS 9, and whenever the store cannot be reached — a missing
version is never an error, so plan the grandfathering branch for `nil`.

## Purchase and deferred purchase provenance

`PurchaseResult` and `DeferredPurchase` both carry `entitlementsSource`
(`.backend` / `.localCalculation`), so an integrator can tell an answer the
Qonversion backend confirmed from one the SDK computed on the device while the
backend was unreachable.

## Entitlement fields

`Qonversion.Entitlement` exposes the same information as `QONEntitlement`: next
to `id`, `active`, `source`, `renewState`, `startedDate`, `expirationDate` and
`productId` it carries `grantType`, `renewsCount`, `trialStartDate`,
`firstPurchaseDate`, `lastPurchaseDate`, `autoRenewDisableDate`,
`lastActivatedOfferCode` and `transactions`.

`transactions` is a list of `Qonversion.Entitlement.StoreTransaction` — the
billing history records behind the entitlement (`QONTransaction` in the
Objective-C SDK). The StoreKit wrapper returned by purchases keeps its own
name, `Qonversion.Transaction`.

The eight additional fields depend on the backend response. If the gateway
omits them, the SDK exposes `.purchase`, zero, nil dates or codes, and an empty
transaction list. A fresh server response replaces cached history. In particular,
an empty list alone cannot establish that the customer never transacted.

### `renewState` and non-renewable products

The API answers `will_renew`, `canceled` or `billing_issue` — and nothing else.
A non-renewable purchase (a consumable, a lifetime product) is expressed by
sending **no subscription object at all**, so `.nonRenewable` is derived, using
the backend's own rule: no renew state on a non-manual source means
non-renewable; on a manual grant there is no store subscription to report a
state for, so it stays `.unknown`.

`QONRenewState` in the Objective-C SDK had the same five cases, so switch
statements port unchanged — only where `.nonRenewable` comes from differs.

## Fallback file

The bundled fallback file keeps the same name (`qonversion_ios_fallbacks.json`) and shape: `products`, `products_permissions` and `remote_config_list` are honored when the API is unreachable and no cache exists yet.

A product row's App Store id may be spelled `store_id` (what the Objective-C
SDK read, and what the files already in your bundle use) or `apple_product_id`
(the spelling of the `/v4/products` API). `store_id` wins when both are
present, so an unmodified file from the previous SDK generation keeps working.

Every section and every row is read independently: a malformed product row is
skipped instead of discarding the file, and a broken `products` section no
longer takes `products_permissions` and `remote_config_list` down with it.

## SDK crash reporting

The Objective-C SDK installed an uncaught-exception handler and captured
exceptions whose stack ran through Qonversion (`QONExceptionManager`). That is
back, with the same scope — **NSException only**, no signal handlers, no Mach
exception ports, so it never competes with the crash reporter your app already
uses — and the handler that was installed before it is always called
afterwards.

What changed: the queue of pending reports is hard-bounded (five, oldest
dropped) instead of unbounded files in the app's Documents directory, and the
whole call stack is scanned instead of stopping at the first app frame.

Nothing is sent for your app's own crashes; a stack with no Qonversion frame is
ignored.

## IDFA and the Kids Category

For the standard integration, link the `Qonversion` package product. It includes the advertising identifier provider. Call `collectAdvertisingId()` after the user grants tracking permission.

For an app migrating from the `Qonversion/NoIdfa` CocoaPods subspec or the `QonversionNoIdfa` SPM product, link `QonversionNoIdfa`. This omits the provider and its AdSupport dependency. Both products expose the `Qonversion` module. Select one core product per app.

### Facebook anonymous ID

When collecting Facebook integration data, the SDK reads the Facebook anonymous ID if the advertising identifier is unavailable. This includes apps using the `QonversionNoIdfa` product and devices where tracking permission was denied.

## NoCodes screens

SDK 7.0 removes the `NoCodes` product and its screen presentation APIs. If your app shows dashboard-built screens through this module, keep using SDK 6.x until you replace that flow. When upgrading, remove the package product, its imports and its delegate setup. You can continue to use Remote Configs and purchase products from your own screens.

## Web2App redemption

Version 7.0 removes the 6.x Web2App methods `handleRedemptionLink(url:completion:)`
and `reissueRedemption(email:completion:)`. There is no 7.0 replacement for either
method. If your app redeems a web purchase from a deep link or requests a new
redemption email, keep it on SDK 6.x while it offers that flow. For a cross-platform
app, keep the wrapper version that embeds native SDK 6.x. Check native deep-link
handlers and wrapper calls before upgrading.

App Store offer codes use a separate StoreKit flow. Apps that only present
Apple's offer-code sheet can migrate using the offer-code API listed above.

## Offline purchase queue of the Objective-C SDK

Version 6.18 stored purchase reports that received HTTP 5xx responses by
transaction ID under `com.qonversion.keys.requests.stored.purchases`. After
repeated connection failures, it stored purchase, init and attribution requests
together under `storedRequests`. Version 7 preserves both archives in the
6.x SDK defaults suite and in the host's custom defaults when configured.

Version 7 checks both archives against the active project and user at launch.
An entry must match the effective project key (including the old debug prefix),
both user identifiers, and a locally verified, unrevoked StoreKit transaction
with the same transaction ID, original transaction ID and product ID. Version 7
builds a fresh v4 report from that transaction. It never submits the old HTTP
request or app receipt. The backend looks up the signed transaction with Apple
using the transaction ID.

Matching copies across both archives and defaults suites share one v4 retry.
Once the report is queued, a per-project and per-user record prevents another
import on the next launch. Both original archives remain intact. Missing,
ambiguous and mismatched entries stay in place for later reconciliation.

**Some finished purchases cannot be recovered on the device.** In Analytics
mode the app may have finished the transaction before the SDK delivered it.
[StoreKit transaction history](https://developer.apple.com/documentation/storekit/transaction/all)
normally excludes finished consumables. Before upgrading, reconcile any
outstanding reports with your server. Apple recommends server-side tracking
of consumable deliveries before enabling
[`SKIncludeConsumableInAppPurchaseHistory`](https://developer.apple.com/documentation/bundleresources/information-property-list/skincludeconsumableinapppurchasehistory).

## Preparing a stable 7.x release

Preview the version change from the package root.

```sh
ruby fastlane/prepare_release.rb 7.0.0
```

Run `fastlane bump version:7.0.0` to update `Sources/SDKVersion.swift` locally.
The command accepts stable 7.x versions only. Check the diff and run
`ruby .github/scripts/test_prepare_release.rb`. The lane does not create a tag or
publish a release. The Swift package tag and the SDK version must match.
