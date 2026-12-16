import AVFoundation
import Foundation
import Speech

@MainActor
final class CompanionVoice {
    private enum VoiceError: LocalizedError {
        case speechPermission, microphonePermission, recognitionUnavailable, microphoneUnavailable, noSpeech

        var errorDescription: String? {
            switch self {
            case .speechPermission:
                return "Allow Speech Recognition in System Settings → Privacy & Security to use voice input."
            case .microphonePermission:
                return "Allow Microphone in System Settings → Privacy & Security to use voice input."
            case .recognitionUnavailable:
                return "On-device speech recognition is unavailable. You can type or use macOS Dictation in the message field."
            case .microphoneUnavailable:
                return "Connect a microphone or choose an input in System Settings → Sound."
            case .noSpeech:
                return "I didn’t catch anything. Try the microphone again when you’re ready."
            }
        }
    }

    private let synthesizer = AVSpeechSynthesizer()
    private var engine: AVAudioEngine?
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var timeout: Task<Void, Never>?
    private var sessionID: UUID?
    private var transcript = ""
    private var onFinish: ((Result<String, Error>) -> Void)?

    func start(
        onTranscript: @escaping (String) -> Void,
        onFinish: @escaping (Result<String, Error>) -> Void
    ) async throws {
        cancel()
        let sessionID = UUID()
        self.sessionID = sessionID

        do {
            try await authorize(sessionID: sessionID)
            try checkActive(sessionID: sessionID)
            let currentRecognizer = SFSpeechRecognizer()
            let englishRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
            guard let recognizer = [currentRecognizer, englishRecognizer].compactMap({ $0 }).first(where: {
                $0.supportsOnDeviceRecognition && $0.isAvailable
            }) else {
                throw VoiceError.recognitionUnavailable
            }

            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else {
                throw VoiceError.microphoneUnavailable
            }

            stopSpeaking()
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.taskHint = .dictation
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                request.append(buffer)
            }

            self.engine = engine
            self.recognizer = recognizer
            self.request = request
            self.onFinish = onFinish
            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                let value = result?.bestTranscription.formattedString
                let isFinal = result?.isFinal == true
                DispatchQueue.main.async {
                    guard let self, self.sessionID == sessionID else { return }
                    if let value, !value.isEmpty {
                        self.transcript = value
                        onTranscript(value)
                    }
                    guard self.sessionID == sessionID else { return }
                    if isFinal || error != nil {
                        self.complete(error: error)
                    }
                }
            }

            engine.prepare()
            try engine.start()
            timeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if !Task.isCancelled { self?.stop() }
            }
        } catch {
            if self.sessionID == sessionID { cancel() }
            throw error
        }
    }

    func stop() {
        guard engine != nil else { return }
        stopCapture()
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled { self?.complete() }
        }
    }

    func cancel() {
        sessionID = nil
        timeout?.cancel()
        timeout = nil
        stopCapture()
        recognitionTask?.cancel()
        recognitionTask = nil
        request = nil
        recognizer = nil
        onFinish = nil
        transcript = ""
    }

    func speak(_ text: String) {
        guard sessionID == nil else { return }
        let excerpt = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000))
        guard !excerpt.isEmpty else { return }
        stopSpeaking()
        synthesizer.speak(AVSpeechUtterance(string: excerpt))
    }

    func stopSpeaking() {
        synthesizer.stopSpeaking(at: .immediate)
    }

    private func checkActive(sessionID: UUID) throws {
        try Task.checkCancellation()
        guard self.sessionID == sessionID else { throw CancellationError() }
    }

    private func authorize(sessionID: UUID) async throws {
        var speechStatus = SFSpeechRecognizer.authorizationStatus()
        if speechStatus == .notDetermined {
            speechStatus = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in continuation.resume(returning: status) }
            }
        }
        try checkActive(sessionID: sessionID)
        guard speechStatus == .authorized else { throw VoiceError.speechPermission }

        let microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if microphoneStatus == .notDetermined {
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw VoiceError.microphonePermission }
        } else if microphoneStatus != .authorized {
            throw VoiceError.microphonePermission
        }
    }

    private func stopCapture() {
        guard let engine else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        self.engine = nil
        request?.endAudio()
    }

    private func complete(error: Error? = nil) {
        let callback = onFinish
        let spokenText = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        cancel()
        if spokenText.isEmpty {
            callback?(.failure(error ?? VoiceError.noSpeech))
        } else {
            callback?(.success(spokenText))
        }
    }
}
