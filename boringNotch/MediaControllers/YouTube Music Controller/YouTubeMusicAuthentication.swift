//
//  YouTubeMusicAuthentication.swift
//  boringNotch
//
//  Created by Alexander on 2025-09-14.
//

import Foundation

// MARK: - Authentication Manager
actor YouTubeMusicAuthManager {
    private var accessToken: String?
    private var authenticationTask: Task<String, Error>?
    private final class AuthenticationFlight: Sendable {}
    private var authenticationFlight: AuthenticationFlight?
    private let httpClient: YouTubeMusicHTTPClient
    
    init(httpClient: YouTubeMusicHTTPClient) {
        self.httpClient = httpClient
    }
    
    var currentToken: String? {
        accessToken
    }
    
    func authenticate() async throws -> String {
        // Return existing token if valid
        if let token = accessToken {
            return token
        }
        
        // Wait for ongoing authentication if in progress
        if let task = authenticationTask {
            return try await task.value
        }
        
        // Start new authentication. Only this flight may publish its result
        // or clear its slot, even if an invalidated request finishes later.
        let flight = AuthenticationFlight()
        let task = Task<String, Error> {
            do {
                let token = try await httpClient.authenticate()
                try setToken(token, for: flight)
                return token
            } catch {
                // An obsolete authentication error is cancellation too.
                // Re-throwing its old 401 would invalidate a newer flight.
                guard authenticationFlight === flight else { throw CancellationError() }
                clearAuthenticationTask(for: flight)
                throw error
            }
        }

        authenticationFlight = flight
        authenticationTask = task
        return try await task.value
    }
    
    func invalidateToken() async {
        accessToken = nil
        authenticationFlight = nil
        authenticationTask?.cancel()
        authenticationTask = nil
    }

    private func setToken(_ token: String, for flight: AuthenticationFlight) throws {
        try Task.checkCancellation()
        guard authenticationFlight === flight else { throw CancellationError() }
        accessToken = token
        clearAuthenticationTask(for: flight)
    }

    private func clearAuthenticationTask(for flight: AuthenticationFlight) {
        guard authenticationFlight === flight else { return }
        authenticationFlight = nil
        authenticationTask = nil
    }
}

// MARK: - Authentication State
enum AuthenticationState: Sendable {
    case unauthenticated
    case authenticating
    case authenticated(String)
    case failed(Error)
    
    var isAuthenticated: Bool {
        if case .authenticated = self {
            return true
        }
        return false
    }
    
    var token: String? {
        if case .authenticated(let token) = self {
            return token
        }
        return nil
    }
}