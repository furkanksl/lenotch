import AVFoundation
import FluidAudio
import Foundation
import Observation
import OSLog

/// Reusable voice-to-text capture session for the Personal Assistant.
/// Reuses LeNotch's `DictationAudioRecorder`, `DictationSpeechModels`, and `ChatGPTDictation`,
/// streaming partial transcripts directly into Assistant UI without ever touching `NSPasteboard` or simulating `⌘V`.
@MainActor @Observable
final class SpeechCaptureSession {
    enum Phase: Equatable {
        case idle
        case preparing
        case listening
        case transcribing
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var meter: DictationMeter = .silent
    private(set) var liveTranscript: String = ""
    private(set) var statusText: String = ""

    var isActive: Bool {
        switch phase {
        case .preparing, .listening, .transcribing: true
        case .idle, .failed: false
        }
    }

    @ObservationIgnored var onPartialTranscript: ((String) -> Void)?
    @ObservationIgnored var onFinalTranscript: ((String) -> Void)?
    @ObservationIgnored var onFailure: ((String) -> Void)?

    @ObservationIgnored private let audio = DictationAudioRecorder()
    @ObservationIgnored private let speech = DictationSpeechModels()
    @ObservationIgnored private let logger = Logger(subsystem: "com.lenotch.app", category: "assistant-speech")
    @ObservationIgnored private var provider: DictationProvider = .local
    @ObservationIgnored private var model: DictationModel = .fluidSpeechPro
    @ObservationIgnored private var chatGPTConnection: ChatGPTDictation.Connection?
    @ObservationIgnored private var streamingTimer: Timer?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var pauseTask: Task<Void, Never>?
    @ObservationIgnored private var vadModelTask: Task<VadManager, Error>?
    @ObservationIgnored private var currentTask: Task<Void, Never>?
    @ObservationIgnored private var sessionSerial = 0
    @ObservationIgnored private var needsStreamingReplay = false
    @ObservationIgnored private var lastStreamedAt = Date.distantPast

    func toggle() {
        switch phase {
        case .idle, .failed:
            start()
        case .listening:
            stopAndTranscribe()
        case .preparing, .transcribing:
            cancel()
        }
    }

    func start(silenceDuration: Double? = nil) {
        guard !isActive else { return }
        // Mutual exclusion with global Dictation (⌥D) so two audio taps never collide.
        if DictationCoordinator.shared.running {
            let message = "Global Dictation is active. Finish or cancel Dictation first."
            phase = .failed(message)
            statusText = "Global Dictation is active"
            onFailure?(message)
            return
        }

        sessionSerial += 1
        let id = sessionSerial
        meter = .silent
        liveTranscript = ""
        phase = .preparing
        statusText = "Preparing microphone…"

        currentTask = Task { [weak self] in
            await self?.runStart(id: id, silenceDuration: silenceDuration)
        }
    }

    func stopAndTranscribe() {
        guard phase == .listening else { return }
        stopPauseDetection()
        streamingTimer?.invalidate()
        streamingTimer = nil

        let recording: (all: [Float], unread: [Float])
        do {
            recording = try audio.finish()
        } catch {
            fail(error.localizedDescription)
            return
        }

        meter = .silent
        phase = .transcribing
        statusText = provider == .local ? "Transcribing locally…" : "Transcribing with ChatGPT…"

        let activeID = sessionSerial
        let pendingStream = streamTask
        currentTask = Task { [weak self] in
            guard let self else { return }
            do {
                if let pendingStream { await pendingStream.value }
                guard activeID == self.sessionSerial, !Task.isCancelled else { return }

                let text: String
                if self.provider == .chatGPT {
                    guard let conn = self.chatGPTConnection else { throw ChatGPTAccountError.unavailable }
                    text = try await ChatGPTDictation.transcribe(recording.all, connection: conn) { partial in
                        if activeID == self.sessionSerial {
                            self.liveTranscript = partial
                            self.onPartialTranscript?(partial)
                        }
                    }
                } else {
                    if self.needsStreamingReplay { try await self.speech.beginStreaming() }
                    text = try await self.speech.finishStreaming(
                        unread: self.needsStreamingReplay ? recording.all : recording.unread,
                        all: recording.all
                    )
                }

                guard activeID == self.sessionSerial, !Task.isCancelled else { return }
                let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else {
                    self.fail("Didn't catch anything. Try speaking again.")
                    return
                }
                self.liveTranscript = cleaned
                self.phase = .idle
                self.statusText = ""
                self.onFinalTranscript?(cleaned)
            } catch is CancellationError {
                // Cancelled cleanly by caller.
            } catch {
                guard activeID == self.sessionSerial else { return }
                let fallback = self.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                if !fallback.isEmpty {
                    self.phase = .idle
                    self.statusText = ""
                    self.onFinalTranscript?(fallback)
                } else {
                    self.fail(error.localizedDescription)
                }
            }
        }
    }

    func cancel() {
        sessionSerial += 1
        stopPauseDetection()
        streamingTimer?.invalidate()
        streamingTimer = nil
        streamTask?.cancel()
        streamTask = nil
        currentTask?.cancel()
        currentTask = nil
        audio.cancel()
        speech.discardStreaming()
        meter = .silent
        liveTranscript = ""
        statusText = ""
        phase = .idle
    }

    private func runStart(id: Int, silenceDuration: Double?) async {
        guard id == sessionSerial, !Task.isCancelled else { return }

        // Prefer user's chosen dictation provider; fall back to local if ChatGPT is disconnected, or ChatGPT if local model isn't installed.
        let selectedDictationModel = DictationModel(rawValue: UserDefaults.standard.string(forKey: "lenotch.dictation.model") ?? "") ?? .fluidSpeechPro
        let preferredProvider = DictationProvider.selected()
        if preferredProvider == .chatGPT && ChatGPTAccount.shared.isConnected {
            provider = .chatGPT
        } else if speech.isInstalled(selectedDictationModel) {
            provider = .local
            model = selectedDictationModel
        } else if ChatGPTAccount.shared.isConnected {
            provider = .chatGPT
        } else {
            provider = .local
            model = selectedDictationModel
        }

        statusText = provider == .local ? "Loading \(model.name)…" : "Connecting to ChatGPT speech…"
        do {
            if provider == .local {
                try await speech.prepare(model, allowDownload: false)
            } else {
                chatGPTConnection = try await ChatGPTDictation.connection()
            }
            guard id == sessionSerial, !Task.isCancelled else { return }

            let access = AVCaptureDevice.authorizationStatus(for: .audio)
            let allowed: Bool
            if access == .notDetermined {
                allowed = await AVCaptureDevice.requestAccess(for: .audio)
            } else {
                allowed = access == .authorized
            }
            guard id == sessionSerial, !Task.isCancelled else { return }
            guard allowed else {
                fail("Allow Microphone access in Setup → Permissions to speak to Assistant.")
                return
            }

            if provider == .local {
                try await speech.beginStreaming()
            }
            guard id == sessionSerial, !Task.isCancelled else { return }

            needsStreamingReplay = false
            lastStreamedAt = .distantPast
            try audio.start { [weak self] reading in
                guard let self, self.phase == .listening else { return }
                self.meter = reading
            }

            phase = .listening
            statusText = "Listening…"
            if let silenceDuration { startPauseDetection(id: id, duration: silenceDuration) }

            if provider == .local {
                streamingTimer = Timer.scheduledTimer(withTimeInterval: 0.30, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, id == self.sessionSerial else { return }
                        self.pollStreaming()
                    }
                }
            }
        } catch {
            guard id == sessionSerial else { return }
            fail(error.localizedDescription)
        }
    }

    private func startPauseDetection(id: Int, duration: Double) {
        let modelTask = loadVADModel()
        pauseTask = Task { [weak self] in
            defer { if self?.sessionSerial == id { self?.pauseTask = nil } }
            do {
                let vad = try await modelTask.value
                var modelState = VadStreamState.initial()
                var pause = AssistantPauseDetector(duration: duration, sampleRate: VadManager.sampleRate)
                var offset = 0

                while !Task.isCancelled {
                    guard let self, self.sessionSerial == id, self.phase == .listening else { return }
                    if let chunk = self.audio.readSamples(at: offset, count: VadManager.chunkSize) {
                        let result = try await vad.processStreamingChunk(chunk, state: modelState)
                        modelState = result.state
                        offset += chunk.count
                        pause.observe(probability: result.probability, sampleCount: chunk.count)
                    } else if pause.hasElapsed {
                        // Drain complete queued frames first, so a model-loading delay or
                        // inference backlog can't stop us on a pause the user already ended.
                        self.pauseTask = nil
                        self.stopAndTranscribe()
                        return
                    } else {
                        try await Task.sleep(for: .milliseconds(64))
                    }
                }
            } catch {
                guard let self, self.sessionSerial == id, self.phase == .listening, !Task.isCancelled else { return }
                self.logger.notice("Assistant pause detection unavailable; manual stop is still available.")
            }
        }
    }

    private func loadVADModel() -> Task<VadManager, Error> {
        if let vadModelTask { return vadModelTask }
        // First use may fetch the model. Let it finish independently of the recording,
        // and reuse it across takes so the microphone never waits for a download.
        let task = Task { [weak self] in
            do {
                return try await VadManager()
            } catch {
                self?.vadModelTask = nil
                throw error
            }
        }
        vadModelTask = task
        return task
    }

    private func stopPauseDetection() {
        pauseTask?.cancel()
        pauseTask = nil
    }

    private func pollStreaming() {
        guard phase == .listening, streamTask == nil, !needsStreamingReplay else { return }
        if model == .fluidSpeechPro, Date().timeIntervalSince(lastStreamedAt) < DictationCoordinator.previewInterval { return }
        let samples = audio.readNewSamples()
        guard !samples.isEmpty else { return }
        lastStreamedAt = Date()
        let activeID = sessionSerial
        streamTask = Task { [weak self] in
            guard let self else { return }
            defer { if activeID == self.sessionSerial { self.streamTask = nil } }
            do {
                let partial = try await self.speech.stream(samples)
                if activeID == self.sessionSerial, let partial, !partial.isEmpty {
                    self.liveTranscript = partial
                    self.onPartialTranscript?(partial)
                }
            } catch is CancellationError {
                // Cancelled cleanly.
            } catch {
                guard activeID == self.sessionSerial else { return }
                self.needsStreamingReplay = true
                self.logger.notice("Assistant live speech preview stopped; full recording continues.")
            }
        }
    }

    #if DEBUG
    /// Tests and snapshots: shows a capture phase without touching the microphone.
    func stagePreview(_ phase: Phase, transcript: String = "", level: Float = 0) {
        self.phase = phase
        liveTranscript = transcript
        meter = DictationMeter(level: level, bands: DictationMeter.silent.bands)
    }
    #endif

    private func fail(_ message: String) {
        stopPauseDetection()
        streamingTimer?.invalidate()
        streamingTimer = nil
        audio.cancel()
        meter = .silent
        phase = .failed(message)
        statusText = message
        onFailure?(message)
    }
}
