import AVFoundation
import Combine
import Speech

/// One microphone session per tap. Partial results are preview-only. Invalidate
/// the token before cancelling so late authorization and recognition callbacks
/// cannot type into a different field.
@MainActor
final class Dictation: ObservableObject {
    enum Phase { case idle, authorizing, listening, finishing }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var message = ""

    private var token = UUID()
    private var engine: AVAudioEngine?
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var timeout: Task<Void, Never>?
    private var interruption: NSObjectProtocol?
    private var submit = false
    private var completion: ((String, Bool) -> Void)?

    func start(completion: @escaping (String, Bool) -> Void) {
        guard phase == .idle else { return }
        cancel()
        self.completion = completion
        phase = .authorizing
        message = "Preparing microphone…"
        let id = token
        Task { [weak self] in
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard let self, token == id else { return }
            guard allowed else { return fail("Allow microphone access in Settings.") }
            let status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard token == id else { return }
            guard status == .authorized else { return fail("Allow Speech Recognition in Settings.") }
            guard let speech = SFSpeechRecognizer(locale: .current), speech.supportsOnDeviceRecognition,
                  speech.isAvailable else {
                return fail("On-device speech is unavailable for this language. Try the keyboard.")
            }
            do {
                try listen(speech, id: id)
            } catch {
                fail("Microphone unavailable. Check your audio input and try again.")
            }
        }
    }

    private func listen(_ speech: SFSpeechRecognizer, id: UUID) throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.record, mode: .measurement)
        try audio.setActive(true)
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            try? audio.setActive(false)
            return fail("No microphone available.")
        }
        self.engine = engine
        recognizer = speech
        let request = SFSpeechAudioBufferRecognitionRequest()
        self.request = request
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        Self.installTap(input, format: format, request: request)
        interruption = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                                              object: audio, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.token == id else { return }
                self.fail("Dictation interrupted. Tap the mic to retry.")
            }
        }
        engine.prepare()
        try engine.start()
        phase = .listening
        message = "Listening…"
        task = speech.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            let final = result?.isFinal == true
            DispatchQueue.main.async {
                guard let self, self.token == id else { return }
                if final, let text, !text.isEmpty {
                    let finish = self.completion
                    let submit = self.submit
                    self.cancel()
                    finish?(text, submit)
                } else if error != nil || final {
                    self.fail("No transcription. Try again or use the keyboard.")
                } else if let text, !text.isEmpty, self.phase == .listening {
                    self.message = text
                }
            }
        }
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(50))
            guard !Task.isCancelled, self?.token == id else { return }
            self?.finish(submit: false)
        }
    }

    // The tap runs on the audio thread, never on the UI actor.
    nonisolated private static func installTap(_ input: AVAudioInputNode, format: AVAudioFormat,
                                               request: SFSpeechAudioBufferRecognitionRequest) {
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
    }

    func finish(submit: Bool) {
        guard phase == .listening else { return }
        self.submit = submit
        phase = .finishing
        message = "Transcribing…"
        stopAudio()
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.fail("Dictation timed out. Please try again.")
        }
    }

    private func stopAudio() {
        guard let engine else { return }
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
        interruption = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        self.engine = nil
        request?.endAudio()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func cancel() {
        token = UUID()
        timeout?.cancel()
        timeout = nil
        stopAudio()
        task?.cancel()
        task = nil
        request = nil
        recognizer = nil
        completion = nil
        submit = false
        phase = .idle
        message = ""
    }

    private func fail(_ reason: String) {
        cancel()
        message = reason
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.message = ""
        }
    }
}
