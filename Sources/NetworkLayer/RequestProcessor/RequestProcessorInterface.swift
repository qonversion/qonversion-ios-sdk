//
//  RequestProcessorInterface.swift
//  Qonversion
//
//  Created by Suren Sarkisyan on 07.02.2024.
//

protocol RequestProcessorInterface {
    @discardableResult
    func process<T>(request: Request, responseType: T.Type, trigger: RequestTrigger?) async throws -> T where T : Decodable

    func enqueueForUserCreation(_ request: Request, trigger: RequestTrigger)

    /// Resends requests that failed on transport in previous sessions.
    @discardableResult
    func processStoredRequests() -> Task<Void, Never>?
}

extension RequestProcessorInterface {

    @discardableResult
    func process<T>(request: Request, responseType: T.Type) async throws -> T where T : Decodable {
        try await process(request: request, responseType: responseType, trigger: nil)
    }
}
