//
//  StoreKitTestHostApp.swift
//  StoreKitTestHost
//
//  The application host of the QonversionStoreKitTests bundle (Xcode project
//  only; SwiftPM never sees this directory). StoreKitTest needs a real app
//  process the storekitagent accepts, which a plain `swift test` run does not
//  provide. The host does nothing itself: it does not configure Qonversion,
//  holds no API key and makes no network calls — the tests build their own
//  object graph with the HTTP boundary stubbed.
//

import SwiftUI

@main
struct StoreKitTestHostApp: App {

    var body: some Scene {
        WindowGroup {
            Text("Qonversion StoreKit test host")
        }
    }
}
