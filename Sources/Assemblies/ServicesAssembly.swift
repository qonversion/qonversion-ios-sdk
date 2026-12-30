//
//  ServicesAssembly.swift
//  Qonversion
//
//  Created by Suren Sarkisyan on 13.03.2024.
//

import Foundation

fileprivate enum StringConstants: String {
    case baseURL = "https://api2.qonversion.io/"
}

final class ServicesAssembly {
    
    private let apiKey: String
    let miscAssembly: MiscAssembly
    let legacyDefaults: UserDefaults?
    private let baseURL: String

    /// The host's proxy, or nil when the SDK talks to Qonversion directly.
    /// Kept apart from `baseURL` because the crash transport's own default is a
    /// different host, and only a configured proxy may displace it.
    private let proxyBaseURL: String?

    private var deviceInfoCollectorInstance: DeviceInfoCollector?

    // Holds the loaded store products cache and the transaction updates task —
    // stateful, one instance SDK-wide.
    private var storeKitFacadeInstance: StoreKitFacade?

    // Test seams: integration tests stub the two process boundaries (HTTP and
    // StoreKit) while every other component stays real.
    var networkProviderOverride: NetworkProviderInterface?
    var storeKitWrapperOverride: StoreKitWrapperInterface?
    
    init(apiKey: String, miscAssembly: MiscAssembly, baseURL: String? = nil,
         legacyDefaults: UserDefaults? = UserDefaults(suiteName: LegacyDefaults.suiteName)) {
        self.legacyDefaults = legacyDefaults
        self.apiKey = apiKey
        self.miscAssembly = miscAssembly
        self.baseURL = baseURL ?? StringConstants.baseURL.rawValue
        self.proxyBaseURL = baseURL
    }
    
    func userService() -> UserServiceInterface {
        let requestProcessor: RequestProcessorInterface = requestProcessor()
        let localStorage: LocalStorageInterface = miscAssembly.localStorage()
        let userService = UserService(requestProcessor: requestProcessor, localStorage: localStorage,
                                      internalConfig: miscAssembly.internalConfig, legacyDefaults: legacyDefaults)
        
        return userService
    }
    
    func productsService() -> ProductsServiceInterface {
        let requestProcessor: RequestProcessorInterface = requestProcessor()
        let productsService = ProductsService(requestProcessor: requestProcessor, internalConfig: miscAssembly.internalConfig)
        
        return productsService
    }
    
    func fallbackService() -> FallbackServiceInterface {
        let decoder: JSONDecoder = miscAssembly.jsonDecoder()
        let fallbackService = FallbackService(bundle: .main, decoder: decoder)

        return fallbackService
    }

    func storeKitMapper() -> StoreKitMapperInterface {
        let mapper = StoreKitMapper()
        
        return mapper
    }
    
    func storeKitFacade() -> StoreKitFacade {
        if let storeKitFacadeInstance {
            return storeKitFacadeInstance
        }
        let facade: StoreKitFacade = makeStoreKitFacade()
        storeKitFacadeInstance = facade

        return facade
    }

    private func makeStoreKitFacade() -> StoreKitFacade {
        let mapper = StoreKitMapper()
        let logger: LoggerWrapper = miscAssemblyLogger()
        if let storeKitWrapperOverride {
            let overriddenFacade = StoreKitFacade(storeKitWrapper: storeKitWrapperOverride, storeKitMapper: mapper, logger: logger)
            #if !os(watchOS) && !os(tvOS) && !os(visionOS)
            // Same wiring as the production branch: without the delegate the
            // facade never receives promo purchase intents.
            storeKitWrapperOverride.delegate = overriddenFacade
            #endif

            return overriddenFacade
        }

        let wrapper = StoreKitWrapper(mapper: mapper)
        let storeKitFacade = StoreKitFacade(storeKitWrapper: wrapper, storeKitMapper: mapper, logger: logger)
        // Every observation path accounts for a rejected transaction through
        // the facade's single counter.
        wrapper.unverifiedReporter = storeKitFacade
        #if !os(watchOS) && !os(tvOS) && !os(visionOS)
        wrapper.delegate = storeKitFacade
        #endif

        return storeKitFacade
    }
    
    func deviceService() -> DeviceServiceInterface {
        let requestProcessor: RequestProcessorInterface = requestProcessor()
        let localStorage: LocalStorageInterface = miscAssembly.localStorage()
        let encoder: JSONEncoder = miscAssembly.encoder()
        let deviceService = DeviceService(requestProcessor: requestProcessor, localStorage: localStorage, userIdProvider: miscAssembly.internalConfig, encoder: encoder)
        
        return deviceService
    }
    
    func purchasesService() -> PurchasesServiceInterface {
        let requestProcessor: RequestProcessorInterface = requestProcessor()
        let appBundleId: String = Bundle.main.bundleIdentifier ?? ""
        let purchasesService = PurchasesService(requestProcessor: requestProcessor, appBundleId: appBundleId)

        return purchasesService
    }

    func entitlementsService() -> EntitlementsServiceInterface {
        let requestProcessor: RequestProcessorInterface = requestProcessor()
        let entitlementsService = EntitlementsService(requestProcessor: requestProcessor)

        return entitlementsService
    }

    func remoteConfigService() -> RemoteConfigServiceInterface {
        let requestProcessor: RequestProcessorInterface = requestProcessor()
        let logger: LoggerWrapper = miscAssembly.loggerWrapper()
        let remoteConfigService = RemoteConfigService(requestProcessor: requestProcessor, userIdProvider: miscAssembly.internalConfig, logger: logger)

        return remoteConfigService
    }
    
    func requestProcessor() -> RequestProcessorInterface {
        let networkProvider: NetworkProviderInterface = networkProvider()
        let headersBuilder: HeadersBuilderInterface = miscAssembly.headersBuilder()
        let errorHandler: NetworkErrorHandlerInterface = miscAssembly.errorHandler()
        let decoder: ResponseDecoderInterface = miscAssembly.responseDecoder()
        let requestsStorage: RequestsStorageInterface = miscAssembly.requestsStorage()
        let rateLimiter: RateLimiterInterface = miscAssembly.rateLimiter()
        
        // Data-delivery requests whose loss hurts analytics; GETs and
        // interactive flows are excluded — their callers handle failures.
        let retriableRequestKinds: [Request.Kind] = [.createUser, .createPurchase, .createDevice, .updateDevice, .appleSearchAds]
        
        let reportsGate: TransactionReportsGate = miscAssembly.transactionReportsGate()
        // Shared SDK-wide, unlike the processor itself.
        let criticalErrorLatch: CriticalErrorLatch = miscAssembly.criticalErrorLatch()

        let processor = RequestProcessor(baseURL: baseURL, networkProvider: networkProvider, headersBuilder: headersBuilder, errorHandler: errorHandler, decoder: decoder, retriableRequestKinds: retriableRequestKinds, requestsStorage: requestsStorage, rateLimiter: rateLimiter, delayCalculator: miscAssembly.delayCalculator(), reportsGate: reportsGate, criticalErrorLatch: criticalErrorLatch, userIdProvider: miscAssembly.userIdProvider(), transactionAccess: TransactionAccess(localStorage: miscAssembly.localStorage()))
        
        return processor
    }
    
    /// Crash reports go to a different host than everything else, with none of
    /// the API processor's machinery — see ``CrashReportsTransport``.
    ///
    /// A configured proxy still wins: `proxyURL` is documented as redirecting
    /// all of the SDK's traffic, and hosts adopt it precisely where the
    /// Qonversion domains are unreachable or disallowed.
    func crashReportsTransport() -> CrashReportsTransportInterface {
        let baseURL: String = proxyBaseURL ?? CrashReportsTransport.defaultBaseURL

        return CrashReportsTransport(networkProvider: networkProvider(), baseURL: baseURL)
    }

    func sdkLogDevice() -> SdkLogDevice {
        let deviceInfo: HeaderDeviceInfo = deviceInfoCollector().headerDeviceInfo()

        return SdkLogDevice.make(
            deviceInfo: deviceInfo,
            projectKey: apiKey,
            sdkVersion: SDKVersion.current,
            userDefaults: miscAssembly.userDefaults
        )
    }

    func miscAssemblyLogger() -> LoggerWrapper {
        return miscAssembly.loggerWrapper()
    }

    func deviceInfoCollector() -> DeviceInfoCollectorInterface {
        if let deviceInfoCollectorInstance {
            return deviceInfoCollectorInstance
        }
        
        let deviceInfoCollector = DeviceInfoCollector(userDefaults: miscAssembly.userDefaults)
        deviceInfoCollectorInstance = deviceInfoCollector
        
        return deviceInfoCollector
    }
    
    func networkProvider() -> NetworkProviderInterface {
        let session: URLSession = urlSession()
        let networkProvider: NetworkProviderInterface = networkProviderOverride ?? NetworkProvider(session: session)
        
        return networkProvider
    }
    
    private static let sdkSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForResource = RequestProcessor.transportBudget
        return URLSession(configuration: config)
    }()

    func urlSession() -> URLSession {
        return Self.sdkSession
    }
}
