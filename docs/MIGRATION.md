# Migrating from the Objective-C SDK (5.x / 6.x)

This SDK is a full Swift rewrite with an async/await-first API. Existing installs migrate automatically — the stored Qonversion user id is picked up on the first launch of the new version, so your users keep their identity, purchases and entitlements. No data migration code is needed.

On that first launch the SDK also carries over the Objective-C SDK's local
caches: the cached entitlements (with their sources, renew states, dates and
store transactions) and the product → entitlements mapping. That mapping is
what powers the offline local entitlement calculation, so a user who updates
the app and opens it without a network keeps their access instead of losing it
until the first successful request. The old keys are consumed once read.

The previous SDK's offline purchase reports remain archived during the
upgrade. See [Offline purchase queue](#offline-purchase-queue-of-the-objective-c-sdk).

## Requirements

- iOS 15.0+ / macOS 12.0+ / tvOS 15.0+ / watchOS 8.0+ / visionOS 1.0+ (previously iOS 9)
- The public API is Swift. Objective-C apps can call it through an app-owned Swift adapter, or stay on 6.x.
- Swift Package Manager only — CocoaPods and Carthage are not supported anymore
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
| `logout()` | `await logout()` — await it before the next `identify` |
| `userInfo(completion)` | `try await userInfo()` |
| `products(completion)` | `try await products()` returns an array. Match `product.qonversionId` to look up a dashboard product. |
| `purchaseWithResult(product, options, completion)` | `try await purchase(product, options: options)` |
| `restore(completion)` | `try await restore()` |
| `checkEntitlements(completion)` | `try await checkEntitlements()` |
| `checkTrialIntroEligibility(productIds, completion)` | `try await checkTrialIntroEligibility(productIds)` returns a status per product ID, without the 6.x eligibility wrapper. |
| `getPromotionalOfferForProduct(product, discount, completion)` | `try await getPromotionalOffer(for: product, discountId: discountId)` |
| `syncHistoricalData()` | `syncHistoricalData()` — unchanged, still once per install |
| `setDeferredPurchasesListener(listener)` | `for await purchase in Qonversion.shared.deferredPurchases { ... }` |
| `setEntitlementsUpdateListener(listener)` *(deprecated)* | `entitlementsUpdates` — the entitlements-only projection of the same stream |
| `setPromoPurchasesDelegate(delegate)` | `for await intent in Qonversion.shared.promoPurchaseIntents { try await intent.purchase() }` |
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
| `QONEnvironment` on the configuration | Removed — see [The environment flag is gone](#the-environment-flag-is-gone). |

### User, product and storage names

- Read `user.id` for the former `user.qonversionId`, and `product.storeId` for `product.storeID`.
- Use `product.displayPrice` for localized display and `product.subscription?.subscriptionPeriod` for the billing interval. A free trial is an introductory offer whose `paymentMode` is `.freeTrial`. Its `period` and `periodCount` describe the duration. StoreKit metadata can be absent while the store is unavailable.
- If you set a custom suite in 6.x, pass the same `UserDefaults(suiteName:)` to `Configuration(userDefaults:)` on upgrade.

### External identities

Keep the existing external ID on upgrade. The SDK percent-encodes it when building the request path. The v4 SDK contract accepts email addresses, including `+`. It requires an ID of 1–255 UTF-8 bytes and excludes slash and the standalone path segments `.` and `..`. The stage contract suite includes an email identify round trip.

### Apps that make their own purchases in Analytics mode

Before adopting 7.0, move the host purchase path from `SKPaymentQueue` to StoreKit 2.
Pass the verified StoreKit 2 result to `handlePurchases(_:)` before finishing it
in the host. An unverified result, a pending concurrent report or a temporary
reporting failure returns `false`. Retry unconfirmed transactions before finishing
them. A terminally rejected purchase can return `true`, so read entitlements
separately when granting access.
Apps that still make and finish SK1 payments
can keep the 6.x SDK for automatic tracking.

In an app-hosted test on iOS 27.2, a same-launch SK1 purchase produced no automatic
SDK report. Once the host finished a consumable, neither the unfinished sweep nor a
history sync recovered it with the default StoreKit history configuration.

### Listeners became streams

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
        let result = try await intent.purchase()   // now, or keep the intent for later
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
    case .purchaseCancelled: break            // the user changed their mind — not a failure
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
resolved to another user) fails with `.cancelled` rather than a bare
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

`purchase` returns `PurchaseResult` with the verified store `transaction` and the resulting `entitlements`. The transaction is finished only after Qonversion confirms the purchase; when Qonversion is unreachable, the purchase still succeeds with locally calculated entitlements and the report is retried automatically.

## Removed APIs

| API | Replacement |
|---|---|
| `offerings(completion)` and `Product.offeringId` | Removed — offerings are gone product-wide and the backend no longer returns them. Manage paywall products with [Remote Configs](https://documentation.qonversion.io/docs/migrate-offerings-to-remote-configs). |
| `purchase(productID, completion)` and other deprecated purchase variants | `purchase(_:options:)` with a `Qonversion.Product` |
| `attribution(data, fromProvider)` | Removed — was already a deprecated no-op; attribution works automatically |
| `setNotificationsToken` / `handleNotification` | Removed — were deprecated automation APIs |
| `launchMode` implicit default | `Configuration(apiKey:launchMode:)` requires an explicit mode |
| `QONEnvironment` / `environment:` on the configuration | Removed — see below |

### The environment flag is gone

The Objective-C SDK carried a sandbox marker — `QONEnvironment` on the
configuration — and sent it with every request; the Swift rewrite additionally
put it in the user creation body. Neither exists any more: this SDK sends no
environment marker at all, and `Configuration` has no `environment` parameter.
Drop the argument from your `Configuration(...)` call; there is nothing to pass
in its place.

The marker was a host-declared claim about the build, not an observed fact, so
it was wrong whenever a host forgot to flip it — a `.sandbox` value shipped to
the App Store labelled real production data as test data. Removing it means the
SDK no longer makes that claim on your behalf.

If environment separation is needed later, it will be reintroduced deliberately,
with a backend contract behind it. Until then, do not expect the backend to
split your data by build type on the SDK's word.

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

### The identifier is no longer a user property

**Action required if you read the IDFA back out of Qonversion, or feed user
properties into another system.**

`collectAdvertisingId()` used to do two things: attach the identifier to the
device record *and* set it as the `_q_advertising_id` user property. It now
attaches it to the device record only, under the wire key `advertisingId`. The
signature and the meaning of the call are unchanged — this is about where the
value lands.

The identifier is device data, and it was being stored twice, in two places
with two lifetimes, from one call. The device record is the one that belongs to
it.

What you feel:

- `userProperties()` no longer returns `_q_advertising_id`.
- Integrations fed from user properties no longer receive the identifier
  through Qonversion. If one of yours relies on it, send it from your app.

`Qonversion.UserPropertyKey.advertisingId` still exists, so an app that wants
the old behavior can set the property itself with
`setUserProperty(key: .advertisingId, value:)` — the SDK just no longer does it
for you.

### One knock-on effect: the Facebook anonymous id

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

## Maintainer workflow for a 7.x alpha

Preview the SDK version from the package root:

```sh
ruby fastlane/prepare_alpha.rb 7.0.0-alpha.1
```

On the release branch based on `major/base`, apply the same change with
`fastlane bump version:7.0.0-alpha.1` and review the change to
`Sources/SDKVersion.swift`. The lane updates the local version. Publishing
an SPM version is a separate release decision after the alpha acceptance checks.
