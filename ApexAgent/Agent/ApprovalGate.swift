//
//  ApprovalGate.swift
//  ApexAgent
//
//  Suspends the agent loop until a human taps Approve or Deny.
//
//  Race-safety matters here: the UI can resolve a request before the engine
//  has registered its continuation (SwiftUI renders fast). Decisions are
//  therefore stored first and delivered on registration.
//

import Foundation

actor ApprovalGate {

    private var continuations: [String: CheckedContinuation<ApprovalDecision, Never>] = [:]
    private var earlyDecisions: [String: ApprovalDecision] = [:]
    private var queued: [ApprovalRequest] = []

    /// Suspends until resolved. If a decision already arrived, returns at once.
    func wait(for request: ApprovalRequest) async -> ApprovalDecision {
        if let decision = earlyDecisions.removeValue(forKey: request.id) {
            return decision
        }
        return await withCheckedContinuation { continuation in
            if let decision = earlyDecisions.removeValue(forKey: request.id) {
                continuation.resume(returning: decision)
                return
            }
            continuations[request.id] = continuation
            queued.append(request)
        }
    }

    func resolve(id: String, decision: ApprovalDecision) {
        if let continuation = continuations.removeValue(forKey: id) {
            queued.removeAll { $0.id == id }
            continuation.resume(returning: decision)
        } else {
            earlyDecisions[id] = decision
        }
    }

    /// Called when the user cancels the run: every waiter is denied.
    func cancelAll(reason: String = "Run cancelled") {
        let pending = continuations
        continuations.removeAll()
        queued.removeAll()
        for (_, continuation) in pending {
            continuation.resume(returning: .denied(reason: reason))
        }
    }

    func pendingRequests() -> [ApprovalRequest] { queued }
}
