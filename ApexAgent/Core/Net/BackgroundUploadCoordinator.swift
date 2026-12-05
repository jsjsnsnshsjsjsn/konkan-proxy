//
//  BackgroundUploadCoordinator.swift
//  ApexAgent
//
//  Owns the background URLSession used for large uploads (2 GB video → Gemini
//  File API, .ipa artifacts). Uploads continue while the app is suspended, and
//  the completion handler handed to us by the system is released exactly once
//  after the last event for that session.
//

import Foundation
import UIKit

final class BackgroundUploadCoordinator: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate, @unchecked Sendable {

    static let shared = BackgroundUploadCoordinator()

    private var completionHandlers: [String: () -> Void] = [:]
    private var sessions: [String: URLSession] = [:]
    private let lock = NSLock()

    private override init() {
        super.init()
    }

    // MARK: Hand-off from AppDelegate

    func storeCompletionHandler(_ handler: @escaping () -> Void, for identifier: String) {
        lock.lock()
        completionHandlers[identifier] = handler
        lock.unlock()
        // Reattach a session so pending events are delivered.
        _ = session(for: identifier)
    }

    func session(for identifier: String) -> URLSession {
        lock.lock()
        defer { lock.unlock() }
        if let existing = sessions[identifier] { return existing }

        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.timeoutIntervalForResource = 86_400
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 3

        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        sessions[identifier] = session
        return session
    }

    // MARK: Upload helpers

    struct UploadOutcome: Sendable {
        var data: Data
        var statusCode: Int
        var responseHeaders: [String: String]
    }

    /// Streams a file from disk. Peak memory is one URLSession buffer, never
    /// the file itself — this is what makes multi-gigabyte uploads safe.
    func upload(fileURL: URL,
                to endpoint: URL,
                method: String = "POST",
                headers: [String: String],
                sessionIdentifier: String = "com.apexagent.upload") async throws -> UploadOutcome {

        var request = URLRequest(url: endpoint)
        request.httpMethod = method
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }

        let session = session(for: sessionIdentifier)
        let (data, response) = try await session.upload(for: request, fromFile: fileURL)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        var responseHeaders: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            responseHeaders[String(describing: key).lowercased()] = String(describing: value)
        }
        return UploadOutcome(data: data, statusCode: http.statusCode, responseHeaders: responseHeaders)
    }

    // MARK: URLSessionDelegate

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = completionHandlers.removeValue(forKey: session.configuration.identifier ?? "")
        lock.unlock()

        if let handler {
            DispatchQueue.main.async { handler() }
        }
    }
}
