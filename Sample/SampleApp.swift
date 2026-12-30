//
//  SampleApp.swift
//  Sample
//
//  Copyright © 2026 Qonversion Inc. All rights reserved.
//

import AppTrackingTransparency
import SwiftUI
import Qonversion

@main
struct SampleApp: App {

    @StateObject private var appState = AppState()

    init() {
        SampleApp.initializeQonversion()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appState)
                .task {
                    await appState.startObservingSDKStreams()
                }
        }
    }

    private static func initializeQonversion() {
        let projectKey: String = ConfigurationManager.getProjectKey()
        let proxyURL: String? = ConfigurationManager.getApiUrl()

        let configuration = Qonversion.Configuration(
            projectKey: projectKey,
            launchMode: ConfigurationManager.isAnalytics ? .analytics : .subscriptionManagement,
            environment: ConfigurationManager.isSandbox ? .sandbox : .production,
            proxyURL: proxyURL,
            entitlementsCacheLifetime: ConfigurationManager.options.lifetime,
            logLevel: Qonversion.LogLevel(rawValue: ConfigurationManager.options.logLevel) ?? .verbose,
            userDefaults: ConfigurationManager.options.separateStorage
                ? UserDefaults(suiteName: "io.qonversion.sample.isolated") : nil
        )
        Qonversion.initialize(with: configuration)

        if ConfigurationManager.options.collectIDFA, ATTrackingManager.trackingAuthorizationStatus == .authorized {
            Qonversion.shared.collectAdvertisingId()
        }
    }
}
