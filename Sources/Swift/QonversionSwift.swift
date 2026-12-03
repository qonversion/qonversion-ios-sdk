//
//  QonversionSwift.swift
//  
//
//  Created by Suren Sarkisyan on 27.04.2023.
//

import Foundation
@_exported import Qonversion

public class QonversionSwift {
  static public let shared = QonversionSwift()
  
  private var storeKitService: StoreKit2ServiceInterface?
  
  init() {
    if #available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *) {
      self.storeKitService = StoreKit2Service()
    }
  }
  
  /// Call this function to sync purchases if you are using StoreKit2.
  public func syncStoreKit2Purchases() {
    if #available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, visionOS 1.0, *) {
      Task.init {
        await reportStoreKit2Error { try await $0.syncTransactions() }
      }
    }
  }
  
  /// Call this function to sync purchases if you are using StoreKit2.
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, visionOS 1.0, *)
  public func syncStoreKit2Transactions() async {
    await reportStoreKit2Error { try await $0.syncTransactions() }
  }
  
  /// Call this function to sync StoreKit2 transaction with Qonversion.
  /// - Parameters:
  ///   - transaction: StoreKit2 transaction
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, visionOS 1.0, *)
  public func handleTransaction(_ transaction: Transaction) async {
    await reportStoreKit2Error { try await $0.handleTransaction(transaction) }
  }
  
  /// Call this function to sync StoreKit2 transactions with Qonversion.
  /// - Parameters:
  ///   - transactions: an array of StoreKit2 transactions
  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, visionOS 1.0, *)
  public func handleTransactions(_ transactions: [Transaction]) async {
    await reportStoreKit2Error { try await $0.handleTransactions(transactions) }
  }

  @available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, visionOS 1.0, *)
  private func reportStoreKit2Error(_ submit: (StoreKit2ServiceInterface) async throws -> Void) async {
    guard let service = storeKitService else { return }
    do {
      try await submit(service)
    } catch StoreKit2MetadataError.incompleteTransactions(let identifiers) {
      NSLog("Qonversion StoreKit 2 sync is missing product metadata for %ld transaction(s)", identifiers.count)
    } catch {
      NSLog("Qonversion StoreKit 2 sync failed")
    }
  }
}
