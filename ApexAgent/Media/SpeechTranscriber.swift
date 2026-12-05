//
//  SpeechTranscriber.swift
//  ApexAgent
//
//  On-device speech-to-text (Speech framework, Kurdish when the OS provides a
//  ckb model, otherwise English plus a note). Two uses:
//    • Voice input in the composer.
//    • Free audio transcription of attached videos (avoids paying for tokens).
//

import Foundation
import Speech
import AVFoundation
import Observation

@MainActor
@Observable
final class SpeechTranscriber {

    // MARK: Published

    private(set) var isRecording = false
    private(set) var liveTranscript = ""
    private(set) var authorizationStatus: SFSpeechRecognizerAuthorizationStatus = .notDetermined
    var lastError: String?

    // MARK: Private

    private var audioEngine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let recognizer: SFSpeechRecognizer?

    init(localeIdentifier: String = "ckb-IQ") {
        // Fall back gracefully: if the device has no Kurdish model, use English
        // so voice input still works rather than being unavailable.
        self.recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ckb-IQ"))
            ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    }

    // MARK: Permission

    func requestAuthorization() async -> Bool {
        let speechStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        authorizationStatus = speechStatus

        let micGranted = await AVAudioApplication.requestRecordPermission()
        guard micGranted else {
            lastError = "Microphone access is required for voice input."
            return false
        }
        guard speechStatus == .authorized else {
            lastError = "Speech recognition permission was denied. Enable it in Settings."
            return false
        }
        return true
    }

    // MARK: Live dictation

    func startDictation(onUpdate: @escaping (String) -> Void) async {
        guard !isRecording else { return }
        guard await requestAuthorization() else { return }
        guard let recognizer, recognizer.isAvailable else {
            lastError = "Speech recognizer is unavailable right now."
            return
        }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            lastError = "Could not start audio session: \(error.localizedDescription)"
            return
        }

        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = false

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1_024, format: format) { buffer, _ in
            request.append(buffer)
        }

        engine.prepare()
        do { try engine.start() } catch {
            lastError = "Audio engine failed: \(error.localizedDescription)"
            return
        }

        self.audioEngine = engine
        self.request = request
        self.isRecording = true
        self.liveTranscript = ""

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            Task { @MainActor in
                if let result {
                    self.liveTranscript = result.bestTranscription.formattedString
                    onUpdate(self.liveTranscript)
                    if result.isFinal { self.stopDictation() }
                }
                if let error {
                    self.lastError = error.localizedDescription
                    self.stopDictation()
                }
            }
        }
    }

    func stopDictation() {
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        audioEngine = nil
        request = nil
        task = nil
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: File transcription

    /// Transcribes an audio file (e.g. extracted from a video). Returns nil if
    /// the device cannot handle it; the caller then falls back to the model.
    func transcribeFile(_ url: URL) async -> String? {
        guard let recognizer else { return nil }
        let authorized = await requestAuthorization()
        guard authorized else { return nil }

        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = false

        return await withCheckedContinuation { continuation in
            var resumed = false
            recognizer.recognitionTask(with: request) { result, error in
                guard !resumed else { return }
                if let result, result.isFinal {
                    resumed = true
                    continuation.resume(returning: result.bestTranscription.formattedString)
                } else if error != nil {
                    resumed = true
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    // MARK: Audio playback (spoken replies)

    private var synthesizer: AVSpeechSynthesizer?

    func speak(_ text: String, language: String = "ckb-IQ") {
        let synthesizer = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: language)
            ?? AVSpeechSynthesisVoice(language: "en-US")
        utterance.rate = 0.48
        utterance.pitchMultiplier = 1.0
        synthesizer.speak(utterance)
        self.synthesizer = synthesizer
    }

    func stopSpeaking() {
        synthesizer?.stopSpeaking(at: .immediate)
        synthesizer = nil
    }
}
