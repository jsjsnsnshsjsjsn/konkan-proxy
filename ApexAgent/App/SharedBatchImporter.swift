//
//  SharedBatchImporter.swift
//  ApexAgent
//
//  Pulls envelopes staged by the Share Extension out of the app group and turns
//  them into `ConversationAttachment`s. This runs on launch and on every
//  foreground transition, so a share completes even if the app was killed.
//

import Foundation
import UIKit
import Observation

@MainActor
@Observable
final class SharedBatchImporter {

    private(set) var pendingCount: Int = 0
    private(set) var lastImported: [ConversationAttachment] = []

    /// Set by ChatView so imports route into the visible conversation.
    var onImport: (([ConversationAttachment]) -> Void)?

    private let settings: AppSettings
    private let importer = MediaImporter()

    init(settings: AppSettings) {
        self.settings = settings
    }

    func importPending() async {
        let envelopes = SharedInbox.pendingEnvelopes()
        pendingCount = envelopes.count
        guard !envelopes.isEmpty else { return }

        var imported: [ConversationAttachment] = []

        for envelope in envelopes {
            var items: [ConversationAttachment] = []
            for descriptor in envelope.attachments {
                guard let url = descriptor.resolvedURL(),
                      FileManager.default.fileExists(atPath: url.path) else { continue }
                var attachment = ConversationAttachment(
                    id: descriptor.id,
                    displayName: descriptor.displayName,
                    kind: descriptor.kind,
                    contentType: descriptor.contentType,
                    byteCount: descriptor.byteCount,
                    fileURL: url
                )

                if descriptor.kind == .image {
                    attachment.thumbnail = ImagePipeline.thumbnail(url: url, maxEdge: 220)
                    if let size = ImagePipeline.pixelSize(url: url) {
                        attachment.pixelWidth = size.width
                        attachment.pixelHeight = size.height
                    }
                } else if descriptor.kind == .video {
                    if let info = await MediaProbe.inspectVideo(url: url) {
                        attachment.durationSeconds = info.durationSeconds
                        attachment.pixelWidth = info.width
                        attachment.pixelHeight = info.height
                    }
                    attachment.thumbnail = await MediaProbe.firstFrame(url: url)
                }
                items.append(attachment)
            }

            imported.append(contentsOf: items)

            // The envelope has been consumed; remove the manifest but keep the
            // files (they now belong to the conversation until it is deleted).
            SharedInbox.remove(envelope, deleteFiles: false)
        }

        lastImported = imported
        pendingCount = 0
        if !imported.isEmpty {
            Haptics.success()
            onImport?(imported)
        }
    }
}
