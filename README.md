<h1 align="center">
    Qonversion
</h1>

Qonversion - In-app subscription monetization: implement subscriptions and grow your app’s revenue with A/B experiments 

* In-app subscription management SDK
* API and webhooks to make your subscription data available where you need it
* Seamless Stripe integration to enable cross-platform access management
* Subscribers CRM with user-level transactions
* Instant access to real-time subscription analytics
* Built-in A/B experiments for subscription business model

<p align="center">
     <a href="https://qonversion.io"><img width="90%" src="https://qcdn3.sfo3.digitaloceanspaces.com/github/qonversion_platform.png">
     </a>
</p>

[![SPM Compatible](https://img.shields.io/badge/SPM-compatible-green.svg?style=flat)](https://documentation.qonversion.io/docs/ios-sdk-setup)
[![Release](https://img.shields.io/github/v/release/qonversion/qonversion-ios-sdk?style=flat)](https://github.com/qonversion/qonversion-ios-sdk/releases)
[![MIT License](https://img.shields.io/badge/license-MIT-blue.svg?style=flat)](https://qonversion.io)

## Getting Started

### Requirements

- iOS 15.0+ / macOS 12.0+ / tvOS 15.0+ / watchOS 8.0+ / visionOS 1.0+
- Purchases run natively on StoreKit 2
- The public API is async/await-first
- A Qonversion project: sign up at [qonversion.io](https://qonversion.io), create products and entitlements in the Dashboard, and grab the project key from **Settings**

### Core concepts

| Concept | What it is |
|---|---|
| **Product** | A Qonversion product linked to an App Store product. You operate Qonversion product ids in code, so changing the underlying store product doesn't require an app release. |
| **Entitlement** | The access level a purchase unlocks (e.g. `premium`). One entitlement can be unlocked by many products across platforms — an Apple subscription and a Stripe payment can grant the same access. Check entitlements, not receipts. |
| **User** | Every install gets an anonymous Qonversion user; link it to your own user id with `identify`. Entitlements follow the user across devices and platforms. |

The flow: the app buys a store product → the SDK reports the purchase to Qonversion, which validates it with Apple → the user's entitlements update everywhere (device, other platforms, webhooks, integrations).

### Installation

SDK 7 is available through Swift Package Manager. For an existing 5.x or 6.x app, follow the [migration guide](docs/MIGRATION.md) before changing the version requirement.

In Xcode: **File → Add Package Dependencies…**, paste the repository URL and add the `Qonversion` library to your app target:

```
https://github.com/qonversion/qonversion-ios-sdk
```

Or in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/qonversion/qonversion-ios-sdk", from: "7.0.0")
],
targets: [
    .target(name: "YourApp", dependencies: [
        .product(name: "Qonversion", package: "qonversion-ios-sdk")
    ])
]
```

### Initialization

Initialize the SDK once, as early as possible on app launch — `application(_:didFinishLaunchingWithOptions:)` or your `App` initializer:

```swift
import Qonversion

let configuration = Qonversion.Configuration(
    projectKey: "YOUR_PROJECT_KEY",          // Qonversion Dashboard → Settings
    launchMode: .subscriptionManagement
)
Qonversion.initialize(with: configuration)
```

Initialization is synchronous and never blocks the launch. In the background it warms everything up: creates the backend user, refreshes the product → entitlements mapping, resumes purchase reports left unfinished by previous sessions, and starts observing out-of-band transactions (renewals, Ask to Buy approvals, purchases on other devices, offer code redemptions).

The first call wins: a repeated `initialize(with:)` is ignored in full, and the SDK keeps running with the configuration of the first one. Switching to another project key requires restarting the process — a mismatched repeated call is logged as an error.

All configuration options:

```swift
let configuration = Qonversion.Configuration(
    projectKey: "YOUR_PROJECT_KEY",
    launchMode: .subscriptionManagement,
    proxyURL: "your.proxy.domain",       // optional
    entitlementsCacheLifetime: .month,   // default .month
    logLevel: .warning                   // default .verbose
)
```

| Option | What it does |
|---|---|
| `proxyURL` | Routes all SDK traffic through your server — for regions where the API domain may be unreachable. Contact Qonversion before using it. |
| `entitlementsCacheLifetime` | How long cached entitlements stay eligible for the offline fallback: `.week`, `.twoWeeks`, `.month`, `.twoMonths`, `.threeMonths`, `.sixMonths`, `.year`, `.unlimited`. |
| `logLevel` | Minimal severity written to the unified log: `.verbose`, `.debug`, `.warning`, `.error`, `.critical`, or `.disabled`. |

The bundled fallback file is looked up in the app bundle first and then in the
app's Documents directory, so it can also be dropped there at runtime.

### Launch modes

Pick the mode by who owns the purchase flow — it defines who finishes StoreKit transactions, and finishing them twice or never are both bugs:

| | `.subscriptionManagement` | `.analytics` |
|---|---|---|
| Who calls StoreKit | The SDK (`purchase`, `restore`) | Your own code |
| Who finishes transactions | The SDK — strictly after Qonversion confirms the purchase | Your app; the SDK never touches them |
| How purchases reach Qonversion | Automatically | You pass them via `handlePurchases` |
| Out-of-band transactions (renewals, Ask to Buy, other devices) | The SDK reports **and finishes** them | The SDK reports them, your app finishes them |
| Deferred purchase signal | `deferredPurchases` fires in both modes — the transaction plus the resulting entitlements | same |
| Entitlements | Calculated by Qonversion, with an on-device fallback | Available the same way |

Use `.subscriptionManagement` for a full integration where Qonversion is the source of truth for access. Use `.analytics` when you keep your existing StoreKit code and want revenue analytics, integrations, and the subscribers CRM on top of it.

### Users and identity

Every install starts as an anonymous Qonversion user (`QON_...`). After your own sign-in, link it:

```swift
let user = try await Qonversion.shared.identify("your_user_id")
```

Call `identify` directly to switch accounts. No intermediate `logout()` is required.

- A new ID links to the current anonymous user. Purchases made before sign-in stay with that account.
- If the current profile already belongs to another account, the SDK requests a separate profile for the new ID.
- An existing ID switches to its linked profile. A profile change clears user-scoped caches so entitlements and remote configs can reload for the right account.

```swift
await Qonversion.shared.logout()   // Return to the original user ID for this installation.

let user = try await Qonversion.shared.userInfo()
// user.id — the Qonversion user id (pass to support, find in the CRM)
// user.identityId — your id if the user is identified
```

If you linked a new ID, the Qonversion user ID can stay the same after logout. If you switched to an existing account, logout restores the original installation ID. Use `logout()` for explicit sign-out. Wait for `identify` to succeed before showing the next account’s access.

Upgrades from 6.x keep the stored Qonversion user ID. Reuse the same project key and any custom UserDefaults suite.

### Products

```swift
let products = try await Qonversion.shared.products()
```

Products come enriched with App Store data, ready for a paywall:

```swift
for product in products {
    // Identity
    product.qonversionId       // "pro_monthly" — the id you operate in code
    product.storeId            // "com.app.pro.monthly" — the App Store product id

    // Display (localized by the store)
    product.displayName        // "Pro Monthly"
    product.displayPrice       // "$9.99"
    product.price              // Decimal(9.99)

    // Subscription details (nil for non-subscriptions)
    product.subscription?.subscriptionPeriod     // 1 month
    product.subscription?.introductoryOffer      // trial / intro price, if configured
    product.subscription?.promotionalOffers      // promo offers configured in App Store Connect

    // The raw store product, when you need the full StoreKit API
    product.storeProduct         // StoreKit.Product?, nil until the store answers
    product.isStoreProductLinked // whether the store product is attached
}
```

### Trial and intro eligibility

StoreKit checks eligibility for both free trials and paid introductory offers. Show a free trial only when the product has a trial and the user is eligible. If the catalog or StoreKit cannot provide an answer, the status is `.unknown`.

```swift
let products = try await Qonversion.shared.products()
if let product = products.first(where: { $0.qonversionId == "pro_monthly" }) {
    let eligibility = try await Qonversion.shared.checkTrialIntroEligibility([product.qonversionId])
    switch eligibility[product.qonversionId] {
    case .eligible where product.hasTrialOffer:
        print("Start your free trial")
    case .eligible where product.hasIntroOffer:
        print("See introductory pricing")
    default:
        print(product.displayPrice ?? "View subscription")
    }
}
```

### Making purchases

```swift
let products = try await Qonversion.shared.products()
let result = try await Qonversion.shared.purchase(products[0])

result.transaction                            // the verified store transaction
result.entitlements["premium"]?.active        // access right after the purchase
```

In Subscription Management mode, the SDK finishes the transaction **only after Qonversion confirms the purchase**. In Analytics mode, your app owns completion. Handle cancellations and pending purchases separately.

```swift
do {
    let result = try await Qonversion.shared.purchase(product)
} catch let error as QonversionError {
    switch error.type {
    case .purchaseCanceled: break     // the user changed their mind — not a failure
    case .purchasePending: break       // completes later via deferredPurchases
    default: showError(error.message)  // error.error carries the underlying failure
    }
}
```

When the failure came from the Qonversion API, `error.apiCode` carries the
backend code verbatim (`relation_not_found`, `purchase_fraud`, …) and
`error.apiType` its class (`internal`, `logical`, `request`, `resource`) — for
handling more specific than `error.type`.

**On visionOS**, name the scene the purchase sheet is confirmed in before
purchasing; StoreKit has no scene-less purchase call there:

```swift
Qonversion.shared.setPurchaseConfirmationScene(windowScene)   // visionOS only
```

Call it after `Qonversion.initialize(with:)` — earlier and the scene is dropped
with a warning in the log. Purchasing without it throws `.purchaseSceneMissing`
rather than crashing.

Attach context to a purchase:

```swift
let options = Qonversion.PurchaseOptions(
    quantity: 1,                       // consumables
    contextKeys: ["main_paywall"],     // ties the purchase to remote config contexts
    screenUid: "scr_42"                // the screen that initiated the purchase
)
let result = try await Qonversion.shared.purchase(product, options: options)
```

`contextKeys` and `screenUid` survive the whole purchase lifecycle — including Ask to Buy approvals that arrive days later and app restarts in between.

Promotional offers (win-back discounts for existing subscribers) are signed by Qonversion — no server code on your side:

```swift
let offer = try await Qonversion.shared.getPromotionalOffer(for: product, discountId: "promo_id")
let options = Qonversion.PurchaseOptions(promoOffer: offer)
let result = try await Qonversion.shared.purchase(product, options: options)
```

Eligibility is Qonversion's answer, and "not eligible" is a normal one: it arrives as a `QonversionError` of type `.promoOfferNotEligible` and means the paywall shows the full price.

If you map purchases to your own accounts with an `appAccountToken`, pass the same value to both calls — the App Store checks the signed offer against the token the purchase carries:

```swift
let token = UUID()
let offer = try await Qonversion.shared.getPromotionalOffer(for: product, discountId: "promo_id", appAccountToken: token)
let options = Qonversion.PurchaseOptions(promoOffer: offer, appAccountToken: token)
```

**First launch without a connection.** Both `purchase()` and `restore()` require a Qonversion user. If the SDK cannot create or load one, these calls throw before contacting StoreKit. Retry when connectivity returns.

**After StoreKit accepts a purchase.** If the report fails because of a connection error or HTTP 503, the SDK can calculate entitlements locally and retry the report on a later launch. HTTP 429 delays reporting and does not unlock new access. A local grant does not confirm delivery. If the app never runs again, the SDK cannot guarantee delivery.

### Checking access

```swift
let entitlements = try await Qonversion.shared.checkEntitlements()

if let premium = entitlements["premium"], premium.active {
    // unlock the feature
}
```

Call it as often as you need — on every screen, on every appearance. A backend answer is served straight from the cache for five minutes, concurrent calls share a single request, and the cache is refreshed early if it holds an entitlement that has passed its own expiration.

| Field | Meaning |
|---|---|
| `active` | Whether the access is currently granted. The only field you need for gating. |
| `source` | Where the purchase came from: `.appStore`, `.playStore`, `.stripe`, `.manual`. |
| `renewState` | `.willRenew`, `.canceled` (active until expiration), `.billingIssue` (grace period — worth a payment-update prompt), `.nonRenewable` (a consumable or lifetime purchase — the API sends no subscription for it), `.unknown` (a manual grant, which has no store subscription). |
| `startedDate` / `expirationDate` | Period bounds; `expirationDate == nil` means lifetime access. |
| `productId` | The Qonversion product that granted the access. |

**Offline access checks.** If Qonversion is unreachable, `checkEntitlements()` can use valid cached access or calculate access from verified StoreKit purchases and the product-to-entitlement mapping. When neither source can provide an answer, the check can throw. Bundling `qonversion_ios_fallbacks.json` supplies the mapping even on the first launch. It does not create a backend user.

```json
{
    "products": [
        {"id": "pro_monthly", "store_id": "com.app.pro.monthly"}
    ],
    "products_permissions": {
        "pro_monthly": ["premium"]
    },
    "remote_config_list": [
        {
            "payload": {"paywall_title": "Go Pro"},
            "source": {"uid": "src_1", "name": "main", "type": "remote_configuration", "assignment_type": "auto", "context_key": null}
        }
    ]
}
```

The App Store id may also be spelled `apple_product_id` — both keys are read, `store_id` first. Sections and rows are parsed independently, so one malformed row costs you that row and nothing else.

The same file also answers `remoteConfig()` calls when the API is unreachable — bundle the configs your launch screens depend on.

### Listening for updates

The streams follow the style of StoreKit's `Transaction.updates`: every access returns an independent stream. Start the listeners once, right after initialization:

```swift
Task {
    for await purchase in Qonversion.shared.deferredPurchases {
        // fired after the SDK processes an out-of-band transaction:
        // renewals, Ask to Buy and SCA approvals, purchases on other
        // devices, offer code redemptions — in BOTH launch modes
        grantAccess(with: purchase.entitlements, for: purchase.transaction)
    }
}

// Only interested in the access state? Use the entitlements-only projection:
Task {
    for await entitlements in Qonversion.shared.entitlementsUpdates {
        refreshUI(with: entitlements)
    }
}

Task {
    for await intent in Qonversion.shared.promoPurchaseIntents {
        // a purchase started from the App Store product page
        // (delivered on iOS 16.4+ and macOS 14.4+; a known gap on
        // iOS 15.0-16.3. StoreKit has no promoted purchases on
        // watchOS, tvOS or visionOS: there the stream finishes at once);
        // On iOS 18+ and macOS 15+, intent.purchase() applies the App Store
        // win-back offer unless you explicitly pass a different offer.
        // Call purchase() now, or keep the intent and trigger it
        // when the app is ready (e.g. after onboarding)
        do {
            let result = try await intent.purchase()
            refreshUI(with: result.entitlements)
        } catch {
            // Handle cancellation or failure and keep listening.
        }
    }
}
```

Keep one long-lived consumer per event stream. Both `deferredPurchases` and `promoPurchaseIntents` broadcast live events to all active subscribers. Within the same account, events with no subscriber wait in memory for the next one. In Analytics mode, switching to a different Qonversion user ID discards unread purchase events, even on an open stream. StoreKit can redeliver unfinished transactions when the original user returns. If a reader exits early, unread events that no other subscriber has received become available again.

Deduplicate deliveries by transaction ID and persist fulfilled purchases. The in-memory buffer disappears when the process exits. StoreKit may redeliver unfinished transactions on a later launch.

`entitlementsUpdates` carries access snapshots. New subscribers can read the latest buffered snapshot.

### Restore and historical data

```swift
let entitlements = try await Qonversion.shared.restore()
```

Restore syncs App Store purchases for the current Qonversion user and returns the resulting entitlements. Restore and history sync keep the current profile. If the App Store is unreachable, the SDK can return existing entitlements. Use [`restoreWithResult()`](docs/MIGRATION.md#detailed-restore-results) to inspect individual reporting failures.

```swift
Qonversion.shared.syncHistoricalData()
```

Call it once after the first launch of the app version that integrates the SDK — it reports the user's past transactions so existing subscribers appear in the analytics with their real history. After a successful sync, later calls on the same install do nothing. Failed syncs can be retried.

### Analytics mode

Keep your own StoreKit 2 purchase code and feed the results to Qonversion:

```swift
// your purchase flow
let result = try await storeProduct.purchase()
if case .success(let verificationResult) = result {
    let reported = await Qonversion.shared.handlePurchases([verificationResult])
    // If reported is false, keep the transaction unfinished and retry.
    // Check access separately before delivering the purchase.
}

// and your transaction updates listener
for await update in StoreKit.Transaction.updates {
    await Qonversion.shared.handlePurchases([update])
}
```

Your app owns the StoreKit lifecycle in Analytics mode. The SDK deduplicates reports from the purchase result and the updates stream. If another report for the same transaction is still in flight, `handlePurchases` returns `false`. An unverified result or an unconfirmed report also returns `false`. The SDK queues transport failures for replay.

A `true` result includes definitive refusals such as invalid receipts. Check entitlements or your own delivery record before granting access.

### User properties

Properties power segmentation in analytics and are passed to integrations (AppsFlyer, Adjust, Firebase, etc.). They are batched and sent with a small delay:

```swift
Qonversion.shared.setUserProperty(key: .email, value: "test@example.com")
Qonversion.shared.setUserProperty(key: .appsFlyerUserId, value: "af_id_123")
Qonversion.shared.setCustomUserProperty(key: "tier", value: "gold")

let properties = try await Qonversion.shared.userProperties()
```

Defined keys: `.email`, `.name`, `.userId`, `.advertisingId`, `.appsFlyerUserId`, `.adjustAdId`, `.kochavaDeviceId`, `.firebaseAppInstanceId`, `.appMetricaDeviceId`, `.appMetricaUserProfileId`, `.pushWooshUserId`, `.pushWooshHwId`.

### Attribution

```swift
// Apple Search Ads (iOS 14.3+): call on launch, the SDK fetches and
// reports the attribution token by itself
Qonversion.shared.collectAppleSearchAdsAttribution()

// IDFA: call after the user grants the App Tracking Transparency permission
Qonversion.shared.collectAdvertisingId()
```

### IDFA and the Kids Category

Choose one core product when adding the package:

- `Qonversion` includes the advertising identifier provider. Call `collectAdvertisingId()` after the user grants tracking permission.
- `QonversionNoIdfa` omits the provider and its AdSupport linkage. Choose this product for Kids Category apps. Your code still imports `Qonversion`.

The framework target in this repository’s `Qonversion.xcodeproj` includes the IDFA provider. To omit it in Xcode, select `QonversionNoIdfa` when adding the Swift package.

The Sample requests tracking permission when you tap **More → Other → Collect Advertising ID**. Its launch option only reads the ID after authorization. Include `NSUserTrackingUsageDescription` in your app when requesting permission. A simulator can return an all-zero identifier even after authorization.

Apple Search Ads attribution uses AdServices and works with both products.

### Remote config

Remote config delivers JSON payloads controlled from the Dashboard and powers A/B experiments — paywall copy, feature flags, pricing tests:

```swift
let remoteConfig = try await Qonversion.shared.remoteConfig()
let paywallTitle = remoteConfig.payload?["paywall_title"] as? String

// scoped by context key, e.g. per screen
let onboardingConfig = try await Qonversion.shared.remoteConfig(contextKey: "onboarding")

// experiment info, when the user is in one
remoteConfig.experiment?.name
remoteConfig.experiment?.group.type   // .control / .treatment
```

Link purchases to the experiment that drove them by passing the same context keys to `PurchaseOptions(contextKeys:)`.

### Sample

Run the `Sample` scheme in `Qonversion.xcodeproj` to try purchases, restore, entitlements and remote configs with your project key.

## In-App Subscription Implementation & Management

<p align="center">
     <a href="https://documentation.qonversion.io/docs/integrations-overview"><img width="90%" src="https://user-images.githubusercontent.com/13959241/161107203-8ef3ecee-86be-47a2-ac57-b21d3da19339.png">
     </a>
</p>

1. Qonversion SDK provides three simple methods to manage subscriptions:
	* Get in-app product details
	* Make purchases
	* Check subscription status to manage premium access
2. Qonversion communicates with Apple or Google platforms both through SDK and server-side to process native in-app payments and keep subscription statuses up to date.
3. You can use Qonversion webhooks and API in addition to SDK to get user-level data where you need it.

See the [quick start guide documentation](https://documentation.qonversion.io/docs/quickstart).

## Analytics

Qonversion provides advanced subscription analytics out-of-the-box. You can monitor real-time metrics from new users and trial-to-paid conversions to revenue, MRR, ARR, cohort retention and more. Understand your customers and make better decisions with precise subscription analytics.

<p align="center">
     <a href="https://documentation.qonversion.io/docs/analytics"><img width="90%" src="https://files.readme.io/9a4fdf6-Analytics.png">
     </a>
</p>


## A/B Experiments

Qonversion's A/B Experiments feature provides everything required to quickly launch paywall and other monetization experiments, analyze results and roll out winning versions without releasing a new app build. Qonversion A/B Experiments include:

* User segmentation by country, install date, app version, free/paying user
* Traffic allocation
* Advanced subscription analytics
* Visualization of A/B experiments results
* Statistical significance of the results
* Roll out winning versions without app release with remote config


<p align="center">
     <a href="https://documentation.qonversion.io/docs/subscription-ab-testing"><img width="90%" src="https://qcdn3.sfo3.digitaloceanspaces.com/github/ab_tests.png">
     </a>
</p>

See more details [here](https://documentation.qonversion.io/docs/paywall-experiments).

## Integrations

Send user-level subscription data to your favorite platforms.

* Amplitude
* Mixpanel
* Appsflyer
* Adjust
* Singular
* CleverTap
* [All other integrations here](qonversion.io/integrations)

<p align="center">
     <a href="https://documentation.qonversion.io/docs/integrations-overview"><img width="90%", src="https://qcdn3.sfo3.digitaloceanspaces.com/github/integrations.png">
     </a>
</p>

## Why Qonversion?

* **No headaches with Apple's StoreKit & Google Billing.** Qonversion provides simple methods to handle Apple StoreKit & Google Billing purchase flow.
* **Receipt validation.** Qonversion validates user receipts with Apple and Google to provide 100% accurate purchase information and subscription statuses. It also prevents unauthorized access to the premium features of your app.
* **Track and increase your revenue.** Qonversion provides detailed real-time revenue analytics including cohort analysis, trial conversion rates, country segmentation, and much more.
* **Integrations with the leading mobile platforms.** Qonversion allows sending data to platforms like AppsFlyer, Adjust, Branch, Tenjin, Facebook Ads, Amplitude, Mixpanel, and many others.
* **Change promoted in-app products.** Change promoted in-app products anytime without app releases.
* **A/B test** and identify winning in-app purchases, subscriptions or paywals.
* **Cross-device and cross-platform access management.** If you provide user authorization in your app, you can easily set Qonversion to provide premium access to authorized users across devices and operating systems.
* **SDK caches the data.** Qonversion SDK caches purchase data including in-app products and entitlements, so the user experience is not affected even with the slow or interrupting network connection.
* **Webhooks.** You can easily send all of the data to your server with Qonversion webhooks.
* **Customer support.** You can always reach out to our customer support and get the help required.

Convinced? Let's go!

## Documentation

Check the [full documentation](https://documentation.qonversion.io/docs/quickstart) to learn about implementation details and available features.

#### Help us improve the documentation

Whether you’re a core user or trying it out for the first time, you can make a valuable contribution to Qonversion by improving the documentation. Help us by:

* sending us feedback about something you thought was confusing or simply missing
* sending us a pull request via GitHub
* suggesting better wording or ways of explaining certain topics in the [Qonversion documentation](http://documentation.qonversion.io). Use `SUGGEST EDITS` button in the top right corner.

## Contributing

Contributions are what make the open source community such an amazing place to learn, inspire, and create. Any contributions you make are **greatly appreciated**.

1. Fork the Project
2. Create your Feature Branch (`git checkout -b feature/SuperFeature`)
3. Commit your Changes. Use small commits with separate logic. (`git commit -m 'Add some super feature'`)
4. Push to the Branch (`git push origin feature/SuperFeature`)
5. Open a Pull Request


## Have a question?

Contact us via [issues on GitHub](https://github.com/qonversion/qonversion-ios-sdk/issues) or [ask a question](https://documentation.qonversion.io/discuss-new) on the site.

## License

Qonversion SDK is available under the MIT license.
