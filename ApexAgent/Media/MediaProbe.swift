//
//  MediaProbe.swift
//  ApexAgent
//
//  AVFoundation inspection + keyframe extraction. Reading metadata and pulling
//  a handful of frames never loads the video into memory; AVAssetImageGenerator
//  decodes one frame at a time and releases it.
//

import Foundation
import AVFoundation
import UIKit

enum MediaProbe {

    struct VideoInfo: Sendable {
        var durationSeconds: Double
        var width: Int
        var height: Int
        var hasAudio: Bool
        var nominalFrameRate: Double
    }

    static func inspectVideo(url: URL) async -> VideoInfo? {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        do {
            let duration = try await asset.load(.duration)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)

            var width = 0, height = 0
            var fps = 30.0
            if let track = tracks.first {
                let size = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let transformed = size.applying(transform)
                width = Int(abs(transformed.width))
                height = Int(abs(transformed.height))
                fps = Double(try await track.load(.nominalFrameRate))
            }
            return VideoInfo(
                durationSeconds: CMTimeGetSeconds(duration),
                width: width,
                height: height,
                hasAudio: !audioTracks.isEmpty,
                nominalFrameRate: fps > 0 ? fps : 30
            )
        } catch {
            return nil
        }
    }

    /// Extracts evenly spaced frames as JPEGs. `maxFrames` is deliberately
    /// small: the cost model (and context window) is dominated by frame count.
    static func keyframes(url: URL, maxFrames: Int = 8, maxEdge: CGFloat = 1024) async -> [Data] {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        generator.maximumSize = CGSize(width: maxEdge, height: maxEdge)

        guard let duration = try? await asset.load(.duration) else { return [] }
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else { return [] }

        let count = max(1, min(maxFrames, Int(ceil(seconds / 6.0)) + 2))
        var frames: [Data] = []

        for index in 0..<count {
            let fraction = (Double(index) + 0.5) / Double(count)
            let time = CMTime(seconds: seconds * fraction, preferredTimescale: 600)
            do {
                let (cgImage, _) = try await generator.image(at: time)
                let image = ImagePipeline.downscaled(cgImage, maxEdge: maxEdge)
                if let data = image.jpegData(compressionQuality: 0.78) {
                    frames.append(data)
                }
            } catch {
                // A single bad seek must not abort the whole batch.
                continue
            }
        }
        return frames
    }

    /// Extracts the audio track to a compressed m4a for on-device transcription.
    /// Uses an export session so memory stays flat regardless of video length.
    static func extractAudio(url: URL) async -> URL? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else { return nil }

        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else { return nil }

        do {
            let duration = try await asset.load(.duration)
            try compositionTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration),
                of: track,
                at: .zero
            )
        } catch {
            return nil
        }

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("audio-\(UUID().uuidString).m4a")

        guard let session = AVAssetExportSession(asset: composition,
                                                 presetName: AVAssetExportPresetAppleM4A) else {
            return nil
        }
        session.outputURL = outputURL
        session.outputFileType = .m4a

        // `export()` async is iOS 18+; use the completion form wrapped in a
        // continuation so the app also runs on iOS 17.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { continuation.resume() }
        }
        return session.status == .completed ? outputURL : nil
    }

    static func firstFrame(url: URL) async -> Data? {
        await keyframes(url: url, maxFrames: 1).first
    }
}
