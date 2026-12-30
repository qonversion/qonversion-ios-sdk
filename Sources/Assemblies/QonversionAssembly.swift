//
//  QonversionAssembly.swift
//  Qonversion
//
//  Created by Suren Sarkisyan on 13.03.2024.
//

import Foundation

final class QonversionAssembly {
    
    let servicesAssembly: ServicesAssembly
    private let miscAssembly: MiscAssembly

    // The user gate is stateful (single-flight creation pipeline) — it must be
    // one instance SDK-wide, like InternalConfig.
    private var userManagerInstance: UserManagerInterface?

    // Holds the in-memory products and mapping caches consumed by the local
    // entitlements calculation — stateful, one instance SDK-wide.
    private var productsManagerInstance: ProductsManager?

    // Holds the in-memory per-context-key remote config cache — stateful,
    // one instance SDK-wide.
    private var remoteConfigManagerInstance: RemoteConfigManager?


    // Holds the transaction reports dedup gate and the update streams —
    // stateful, one instance SDK-wide.
    private var purchasesManagerInstance: PurchasesManager?

    // Owns the shared pending-properties storage: the remote config manager
    // flushes the same batch the facade fills — one instance SDK-wide.
    private var userPropertiesManagerInstance: UserPropertiesManagerInterface?

    // Consumed by both the facade and the purchases manager — one instance
    // SDK-wide, and a single user-change observer registration.
    private var entitlementsManagerInstance: EntitlementsManagerInterface?

    // A weakly held observer: a per-call instance would deregister itself the
    // moment the caller let go of it.
    private var deviceManagerInstance: DeviceManagerInterface?

    // The crash handler and the launch sender must read and write the same
    // bounded queue — one instance SDK-wide.
    private var crashReportsStorageInstance: CrashReportsStorage?
    
    convenience init(apiKey: String, userDefaults: UserDefaults?, launchMode: Qonversion.LaunchMode = .analytics, baseURL: String? = nil, entitlementsCacheLifetime: Qonversion.EntitlementsCacheLifetime = .month, logLevel: Qonversion.LogLevel = .verbose) {
        let sources = QonversionDefaults.migrationSources(
            hasCustomDefaults: userDefaults != nil, bundleIdentifier: Bundle.main.bundleIdentifier
        )
        let userDefaults: UserDefaults = QonversionDefaults.resolve(userDefaults)
        self.init(apiKey: apiKey, userDefaults: userDefaults, standard: sources.standard ? .standard : nil,
                  mirror: sources.mirror, launchMode: launchMode, baseURL: baseURL,
                  entitlementsCacheLifetime: entitlementsCacheLifetime, logLevel: logLevel)
    }

    init(apiKey: String, userDefaults: UserDefaults, standard: UserDefaults?, mirror: UserDefaults?,
         launchMode: Qonversion.LaunchMode = .analytics, baseURL: String? = nil,
         entitlementsCacheLifetime: Qonversion.EntitlementsCacheLifetime = .month, logLevel: Qonversion.LogLevel = .verbose) {
        let internalConfig = InternalConfig(userId: "", launchMode: launchMode, entitlementsCacheLifetime: entitlementsCacheLifetime, logLevel: logLevel)
        if let standard {
            QonversionDefaults.moveStandardValues(from: standard, to: userDefaults, apiKey: apiKey, internalConfig: internalConfig)
            QonversionDefaults.synchronizeStandardValues(
                from: standard, to: userDefaults,
                keys: QonversionDefaults.sourceOverrideKeys
            )
        }
        self.miscAssembly = MiscAssembly(apiKey: apiKey, userDefaults: userDefaults, internalConfig: internalConfig)
        self.servicesAssembly = ServicesAssembly(apiKey: apiKey, miscAssembly: miscAssembly, baseURL: baseURL, legacyDefaults: mirror)
        self.miscAssembly.servicesAssembly = self.servicesAssembly

        // Strictly before the uid seeding and the legacy migrations below: a
        // project switch must not be able to resurrect data those steps would
        // have just written.
        let apiKeyChangeCleaner = ApiKeyChangeCleaner(
            localStorage: miscAssembly.localStorage(),
            logger: miscAssembly.loggerWrapper()
        )
        if apiKeyChangeCleaner.run(apiKey: apiKey) {
            // The file mirror is the authoritative copy and survives the
            // defaults wipe, so the previous project's crashes would be sent
            // under the new project key.
            crashReportsStorage().clear()
        }

        // A refused UID copy leaves the preferred 6.x archives in the source.
        // Match its mirror against that UID before starting the StoreKit sweep.
        let pending = internalConfig.pendingLegacyAccount
        if let pending, pending.original != pending.uid {
            TransactionAccess(localStorage: miscAssembly.localStorage()).userDidChange()
        }

        // Version 6 mirrored each value into the host's configured defaults.
        // Matching copies can fill gaps in the preferred account's cache.
        let hostDefaults = pending == nil ? userDefaults : (standard ?? userDefaults)

        // A 6.x Analytics host may have finished a transaction before sending
        // its report. Keep archived purchase requests until reconciled.
        let legacyEntitlementsMigration = LegacyEntitlementsMigration(
            localStorage: miscAssembly.localStorage(),
            logger: miscAssembly.loggerWrapper(),
            legacyDefaults: mirror,
            hostDefaults: hostDefaults
        )
        legacyEntitlementsMigration.run(apiKey: apiKey)

        // Same launch, and before that sweep runs: the purchase context of an
        // unfinished transaction, and the flag that keeps syncHistoricalData()
        // from re-sending the whole history.
        let legacyPurchaseStateMigration = LegacyPurchaseStateMigration(
            localStorage: miscAssembly.localStorage(),
            logger: miscAssembly.loggerWrapper(),
            legacyDefaults: mirror,
            hostDefaults: hostDefaults
        )
        legacyPurchaseStateMigration.run(apiKey: apiKey)

        // Cache migrations compare both legacy uids before the user service
        // consumes them and adopts the preferred account into InternalConfig.
        _ = servicesAssembly.userService()
    }

    /// Registers every user-scoped cache with the user gate in a FIXED order,
    /// instead of letting it emerge from whichever manager happens to be built
    /// first. The order is the teardown order of a user switch: stop the
    /// outgoing queue, then the purchase bookkeeping, then the caches.
    func registerUserChangeObservers() {
        _ = miscAssembly.requestsStorage()
        _ = purchasesManager()
        _ = entitlementsManager()
        _ = productsManager()
        _ = remoteConfigManager()
        _ = deviceManager()
        _ = userPropertiesManager()
    }

    /// Resends requests that failed on transport in previous sessions —
    /// called once per initialization by the facade, after the graph is built.
    @discardableResult
    func replayStoredRequests() -> Task<Void, Never>? {
        let processor = servicesAssembly.requestProcessor()
        let migration = LegacyPurchaseReportMigration(
            host: miscAssembly.userDefaults, mirror: servicesAssembly.legacyDefaults,
            apiKey: miscAssembly.apiKey, userId: miscAssembly.internalConfig.userId,
            originalUserId: miscAssembly.userDefaults.string(forKey: UserServiceStorageKeys.originalUserIdKey.rawValue)
                ?? miscAssembly.internalConfig.pendingLegacyAccount?.original
        )
        guard migration.hasArchives else { return processor.processStoredRequests() }

        let store = servicesAssembly.storeKitFacade()
        let service = servicesAssembly.purchasesService()
        let queue = miscAssembly.requestsStorage()
        let access = TransactionAccess(localStorage: miscAssembly.localStorage())
        // Only a queued payment represents the archived payment. History and
        // restore can have the same UID and transaction ID but different outcomes.
        // A logout during history also resets the in-memory reports gate.
        // Publish only validated archive candidates before the unfinished sweep
        // starts. Neither the sweep nor a live handoff has to wait for history.
        let gate = miscAssembly.transactionReportsGate()
        let pending = migration.pendingPayments(queuedPayments: queue.fetchRequests(), access: access, gate: gate)
        gate.registerLegacyPayments(pending.compactMapValues { $0.count == 1 ? $0.first : nil })
        let replay = processor.processStoredRequests()

        // A second full pass would immediately retry failed purchases and
        // auxiliary requests. Restrict reads to the new reports, but keep
        // all acknowledgement and retry writes on the original queue.
        struct MigratedReports: RequestsStorageInterface {
            let queue: RequestsStorageInterface
            let owners: [String: Set<String>]

            func fetchRequests() -> [StoredRequest] {
                queue.fetchRequests().filter {
                    guard $0.operation == .payment, let id = $0.transactionId, let user = $0.purchaseUserId else { return false }
                    return owners[id]?.contains(user) == true
                }
            }

            var cleanGeneration: Int { queue.cleanGeneration }
            func clean() { queue.clean() }
            func remove(_ request: StoredRequest) { queue.remove(request) }
            func append(_ request: StoredRequest, ifGenerationIs generation: Int) {
                queue.append(request, ifGenerationIs: generation)
            }
            func replace(_ request: StoredRequest, with replacement: StoredRequest, ifGenerationIs generation: Int) {
                queue.replace(request, with: replacement, ifGenerationIs: generation)
            }
            func removeAll(ifGenerationIs generation: Int, where shouldRemove: @Sendable (StoredRequest) -> Bool) {
                queue.removeAll(ifGenerationIs: generation, where: shouldRemove)
            }
        }

        let provider = miscAssembly.internalConfig
        return Task {
            let added = await migration.stage(store: store, service: service, queue: queue, access: access, gate: gate, prepared: pending) { uid, id in
                // Logout can make the original owner active during the StoreKit
                // read. Only count live acknowledgements from that UID's session.
                let session = gate.currentSession
                return provider.getUserId() == uid && gate.wasPaymentReported(id) && gate.currentSession == session
            }
            if !added.isEmpty, let base = processor as? RequestProcessor {
                let reports = MigratedReports(queue: queue, owners: added)
                let followUp = RequestProcessor(
                    baseURL: base.baseURL, networkProvider: base.networkProvider, headersBuilder: base.headersBuilder,
                    errorHandler: base.errorHandler, decoder: base.decoder, retriableRequestKinds: base.retriableRequestKinds,
                    requestsStorage: reports, rateLimiter: base.rateLimiter, reportsGate: base.reportsGate,
                    criticalErrorLatch: base.criticalErrorLatch, userIdProvider: provider, transactionAccess: access
                )
                await followUp.processStoredRequests()?.value
            }
            await replay?.value
        }
    }

    /// Starts capturing uncaught exceptions raised inside the SDK, chaining to
    /// whatever handler the host already installed.
    ///
    /// Not installed in DEBUG: an uncaught-exception handler swallows the
    /// debugger's own break on `@throw`.
    func startCrashReporting() {
        #if !DEBUG
        CrashReporter.shared.install(storage: crashReportsStorage())
        #endif
    }

    /// Ships the reports the previous launch left behind. Fails soft, and goes
    /// to the sdk-logs host rather than the API — see ``CrashReportsTransport``.
    func sendStoredCrashReports() async {
        let sender = CrashReportsSender(
            storage: crashReportsStorage(),
            transport: servicesAssembly.crashReportsTransport(),
            userIdProvider: miscAssembly.internalConfig,
            userManager: userManager(),
            device: servicesAssembly.sdkLogDevice()
        )

        await sender.sendStoredReports()
    }

    private func crashReportsStorage() -> CrashReportsStorage {
        if let crashReportsStorageInstance {
            return crashReportsStorageInstance
        }

        let fileStore = CrashReportsFileStore(
            directory: CrashReportsFileStore.defaultDirectory(),
            encoder: miscAssembly.encoder(),
            decoder: miscAssembly.jsonDecoder()
        )
        let storage = CrashReportsStorage(localStorage: miscAssembly.localStorage(), fileStore: fileStore)
        crashReportsStorageInstance = storage

        return storage
    }
    
    func userManager() -> UserManagerInterface {
        if let userManagerInstance {
            return userManagerInstance
        }

        let userService: UserServiceInterface = servicesAssembly.userService()
        let localStorage: LocalStorageInterface = miscAssembly.localStorage()
        let userChangesNotifier: UserChangesNotifier = miscAssembly.userChangesNotifier()
        let logger: LoggerWrapper = miscAssembly.loggerWrapper()
        let userManager = UserManager(userService: userService, localStorage: localStorage, internalConfig: miscAssembly.internalConfig, userChangesNotifier: userChangesNotifier, logger: logger)
        userManagerInstance = userManager

        return userManager
    }

    func userPropertiesManager() -> UserPropertiesManagerInterface {
        if let userPropertiesManagerInstance {
            return userPropertiesManagerInstance
        }

        let requestProcessor: RequestProcessorInterface = servicesAssembly.requestProcessor()
        let delayCalculator: IncrementalDelayCalculator = miscAssembly.delayCalculator()
        let propertiesStorage: PropertiesStorage = miscAssembly.userPropertiesStorage()
        let logger: LoggerWrapper = miscAssembly.loggerWrapper()
        let userManager: UserManagerInterface = userManager()
        let deviceInfoCollector: DeviceInfoCollectorInterface = servicesAssembly.deviceInfoCollector()
        let integrationsInfoCollector = IntegrationsInfoCollector(deviceInfoCollector: deviceInfoCollector)
        let userPropertiesManager = UserPropertiesManager(requestProcessor: requestProcessor, propertiesStorage: propertiesStorage, delayCalculator: delayCalculator, userIdProvider: miscAssembly.internalConfig, userManager: userManager, integrationsInfoCollector: integrationsInfoCollector, logger: logger)
        userPropertiesManagerInstance = userPropertiesManager
        miscAssembly.userChangesNotifier().add(observer: userPropertiesManager)

        return userPropertiesManager
    }
    
    func deviceManager() -> DeviceManagerInterface {
        if let deviceManagerInstance {
            return deviceManagerInstance
        }

        let deviceInfoCollector: DeviceInfoCollectorInterface = servicesAssembly.deviceInfoCollector()
        let deviceService: DeviceServiceInterface = servicesAssembly.deviceService()
        let logger: LoggerWrapper = miscAssembly.loggerWrapper()
        let deviceManager = DeviceManager(deviceInfoCollector: deviceInfoCollector, deviceService: deviceService, logger: logger)
        deviceManagerInstance = deviceManager
        miscAssembly.userChangesNotifier().add(observer: deviceManager)

        return deviceManager
    }
    
    func productsManager() -> ProductsManagerInterface {
        return sharedProductsManager()
    }

    private func sharedProductsManager() -> ProductsManager {
        if let productsManagerInstance {
            return productsManagerInstance
        }

        let productsService: ProductsServiceInterface = servicesAssembly.productsService()
        let storeKitFacade: StoreKitFacade = servicesAssembly.storeKitFacade()
        let localStorage: LocalStorageInterface = miscAssembly.localStorage()
        let logger: LoggerWrapper = miscAssembly.loggerWrapper()
        let productsManager = ProductsManager(apiKey: miscAssembly.apiKey, productsService: productsService, storeKitFacade: storeKitFacade, localStorage: localStorage, fallbackService: servicesAssembly.fallbackService(), logger: logger)
        
        let userChangesNotifier: UserChangesNotifier = miscAssembly.userChangesNotifier()

        productsManagerInstance = productsManager
        userChangesNotifier.add(observer: productsManager)

        return productsManager
    }
    
    func purchasesManager() -> PurchasesManagerInterface {
        if let purchasesManagerInstance {
            return purchasesManagerInstance
        }

        let purchasesService: PurchasesServiceInterface = servicesAssembly.purchasesService()
        let storeKitFacade: StoreKitFacade = servicesAssembly.storeKitFacade()
        let localStorage: LocalStorageInterface = miscAssembly.localStorage()
        let purchaseAssociationsStorage = PurchaseAssociationsStorage(localStorage: localStorage)
        let userManager: UserManagerInterface = userManager()
        let entitlementsManager: EntitlementsManagerInterface = entitlementsManager()
        let logger: LoggerWrapper = miscAssembly.loggerWrapper()
        let purchasesManager = PurchasesManager(
            purchasesService: purchasesService,
            storeKitFacade: storeKitFacade,
            userManager: userManager,
            entitlementsManager: entitlementsManager,
            userIdProvider: miscAssembly.internalConfig,
            launchModeProvider: miscAssembly.internalConfig,
            purchaseAssociationsStorage: purchaseAssociationsStorage,
            localStorage: localStorage,
            reportsGate: miscAssembly.transactionReportsGate(),
            logger: logger
        )

        // Observed out-of-band transactions and promo intents flow into the
        // purchases manager.
        storeKitFacade.delegate = purchasesManager
        purchasesManagerInstance = purchasesManager
        miscAssembly.userChangesNotifier().add(observer: purchasesManager)

        return purchasesManager
    }

    func entitlementsManager() -> EntitlementsManagerInterface {
        if let entitlementsManagerInstance {
            return entitlementsManagerInstance
        }

        let entitlementsService: EntitlementsServiceInterface = servicesAssembly.entitlementsService()
        let storeKitFacade: StoreKitFacadeInterface = servicesAssembly.storeKitFacade()
        let productsDataSource: ProductsDataSource = sharedProductsManager()
        let userManager: UserManagerInterface = userManager()
        let localStorage: LocalStorageInterface = miscAssembly.localStorage()
        let cacheLifetime: TimeInterval = miscAssembly.internalConfig.entitlementsCacheLifetime.seconds
        let logger: LoggerWrapper = miscAssembly.loggerWrapper()
        let entitlementsManager = EntitlementsManager(
            entitlementsService: entitlementsService,
            storeKitFacade: storeKitFacade,
            productsDataSource: productsDataSource,
            userManager: userManager,
            userIdProvider: miscAssembly.internalConfig,
            localStorage: localStorage,
            cacheLifetime: cacheLifetime,
            logger: logger
        )

        let userChangesNotifier: UserChangesNotifier = miscAssembly.userChangesNotifier()
        entitlementsManagerInstance = entitlementsManager
        userChangesNotifier.add(observer: entitlementsManager)

        return entitlementsManager
    }

    func remoteConfigManager() -> RemoteConfigManagerInterface {
        if let remoteConfigManagerInstance {
            return remoteConfigManagerInstance
        }

        let remoteConfigService: RemoteConfigServiceInterface = servicesAssembly.remoteConfigService()
        let logger: LoggerWrapper = miscAssembly.loggerWrapper()
        let userManager: UserManagerInterface = userManager()
        let userPropertiesManager: UserPropertiesManagerInterface = userPropertiesManager()
        let fallbackService: FallbackServiceInterface = servicesAssembly.fallbackService()
        let remoteConfigManager = RemoteConfigManager(remoteConfigService: remoteConfigService, userManager: userManager, userPropertiesManager: userPropertiesManager, fallbackService: fallbackService, logger: logger)

        let userChangesNotifier: UserChangesNotifier = miscAssembly.userChangesNotifier()

        remoteConfigManagerInstance = remoteConfigManager
        userChangesNotifier.add(observer: remoteConfigManager)

        return remoteConfigManager
    }
}
