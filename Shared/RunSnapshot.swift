//
//  RunSnapshot.swift
//  Shared
//
//  The run-state contract between the app and the widget extension.
//
//  Lives in Shared/ (compiled into every target) because both sides need it:
//  `AgentEngine` writes it, the Live Activity, the status widget and the
//  background-resume path read it. It must stay dependency-free — Foundation
//  only — so the widget extension can link it under
//  APPLICATION_EXTENSION_API_ONLY.
//

import Foundation

/// A JSON snapshot of the active agent run, stored in the app group so the
/// widget can render progress without being able to talk to the engine.
struct RunSnapshot: Codable, Sendable, Equatable {

    var phase: String
    var iteration: Int
    var maxIterations: Int
    var currentTool: String
    var progress: Double
    var startedAt: Date
    var headline: String
    var isActive: Bool
    var artifacts: Int

    static let fileName = "run.json"

    init(
        phase: String,
        iteration: Int = 0,
        maxIterations: Int = 18,
        currentTool: String = "",
        progress: Double = 0,
        startedAt: Date = Date(),
        headline: String = "",
        isActive: Bool = false,
        artifacts: Int = 0
    ) {
        self.phase = phase
        self.iteration = iteration
        self.maxIterations = maxIterations
        self.currentTool = currentTool
        self.progress = progress
        self.startedAt = startedAt
        self.headline = headline
        self.isActive = isActive
        self.artifacts = artifacts
    }

    /// Builds and stores a snapshot in one step.
    @discardableResult
    static func publish(
        phase: String,
        iteration: Int,
        maxIterations: Int,
        currentTool: String = "",
        progress: Double = 0,
        headline: String = "",
        isActive: Bool,
        artifacts: Int = 0
    ) -> RunSnapshot {
        let snapshot = RunSnapshot(
            phase: phase,
            iteration: iteration,
            maxIterations: maxIterations,
            currentTool: currentTool,
            progress: min(1, max(0, progress)),
            headline: String(headline.prefix(160)),
            isActive: isActive,
            artifacts: artifacts
        )
        snapshot.write()
        return snapshot
    }

    // MARK: - Storage

    static func url() -> URL? {
        SharedConstants.liveStateURL?.appendingPathComponent(fileName)
    }

    static func read() -> RunSnapshot? {
        guard let url = url(), let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(RunSnapshot.self, from: data)
    }

    func write() {
        guard let url = Self.url() else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(self) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func clear() {
        guard let url = url() else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Presentation

    /// Human label for the Live Activity / widget, kept here so app and widget
    /// can never disagree about wording.
    var phaseLabel: String {
        switch phase {
        case "planning": return "Planning"
        case "running": return currentTool.isEmpty ? "Working" : currentTool
        case "awaitingApproval": return "Awaiting approval"
        case "finished": return "Done"
        case "failed": return "Failed"
        case "cancelled": return "Cancelled"
        default: return isActive ? "Working" : "Ready"
        }
    }

    var fraction: Double {
        maxIterations > 0 ? min(1, Double(iteration) / Double(maxIterations)) : 0
    }
}
