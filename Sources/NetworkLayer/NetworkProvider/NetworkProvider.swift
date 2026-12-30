//
//  NetworkProvider.swift
//  Qonversion
//
//  Created by Suren Sarkisyan on 02.02.2024.
//

import Foundation

// @unchecked: URLSession is thread-safe; no mutable state.
final class NetworkProvider: NetworkProviderInterface, @unchecked Sendable {
    let session: URLSession
    
    init(session: URLSession) {
        self.session = session
    }
    
    func send(request: URLRequest) async throws -> (Data, URLResponse) {
        // URLRequest's timeout resets when more bytes arrive. A slow transfer
        // must also fit within the time left after earlier attempts.
        return try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask { try await self.session.data(for: request) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(request.timeoutInterval * 1_000_000_000))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let response = try await group.next() else { throw CancellationError() }
            return response
        }
    }
}
