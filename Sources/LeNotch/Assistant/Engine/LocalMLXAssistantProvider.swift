import Darwin
import Foundation
import Hub
import HuggingFace
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import OSLog
import Tokenizers

/// On-device Apple Silicon MLX provider (`mlx-swift-lm` 3.32.3) operating within a strict <= 2.5 GB active memory budget:
/// - 256 MB Metal allocator cache cap (`MLX.Memory.cacheLimit`)
/// - Bounded KV cache (`maxKVSize = 4096`) and `maxTokens = 768`
/// - Rolling conversation compaction (keeps last 4 verbatim turns)
/// - Native `MLXLMCommon` tool-calling + strict JSON-repair fallback parser (capped at 4 tool hops)
/// - Automatic idle unload, cache cleanup on memory warnings, and eviction on critical memory pressure
final class LocalMLXAssistantProvider: AssistantModelProvider, @unchecked Sendable {
    enum LocalError: LocalizedError, Equatable {
        case unsupportedHardware
        case notDownloaded(String)
        case emptyResponse

        var errorDescription: String? {
            switch self {
            case .unsupportedHardware:
                "On-device local models require an Apple Silicon Mac. Switch to Connected ChatGPT in Setup → Assistant."
            case .notDownloaded(let name):
                "Download \(name) in Setup → Assistant before using Local mode."
            case .emptyResponse:
                "The local model returned an empty reply. Try rephrasing your request."
            }
        }
    }

    enum LifecycleEvent: Equatable, Sendable {
        case unloadedIdle
        case unloadedMemoryPressure
        case unloadedManual
    }

    static let maxToolHops = 4
    static let maxKVSize = 4096
    static let maxOutputTokens = 768

    let id = "local_mlx"
    let supportsVision = false
    let supportsHostedWebSearch = false

    private static let log = Logger(subsystem: "com.lenotch.app", category: "assistant-mlx")
    private let stateLock = NSLock()
    private var option: LocalMLXModelOption
    private var idleTimeoutSeconds: TimeInterval
    private var container: ModelContainer?
    private var loadedOption: LocalMLXModelOption?
    #if DEBUG
    private var simulatedLoaded = false
    #endif
    private var activeTurnCount = 0
    private var idleTimer: DispatchSourceTimer?
    private var idleTimerGeneration: UInt64 = 0
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var onLifecycleChange: (@Sendable (LifecycleEvent) -> Void)?
    private let modelsBaseDirectory: URL

    var modelID: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return option.rawValue
    }

    var currentOption: LocalMLXModelOption {
        stateLock.lock()
        defer { stateLock.unlock() }
        return option
    }

    var isLoaded: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return hasLoadedModelLocked
    }

    private var hasLoadedModelLocked: Bool {
        #if DEBUG
        return container != nil || simulatedLoaded
        #else
        return container != nil
        #endif
    }

    static func defaultModelsDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LeNotch", isDirectory: true)
            .appendingPathComponent("AssistantModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    init(
        option: LocalMLXModelOption = .qwen25_3B,
        idleTimeoutSeconds: TimeInterval = 300,
        modelsBaseDirectory: URL = LocalMLXAssistantProvider.defaultModelsDirectory(),
        onLifecycleChange: (@Sendable (LifecycleEvent) -> Void)? = nil
    ) {
        self.option = option
        self.idleTimeoutSeconds = max(1, idleTimeoutSeconds)
        self.modelsBaseDirectory = modelsBaseDirectory
        self.onLifecycleChange = onLifecycleChange
        installMemoryPressureListener()
    }

    deinit {
        idleTimer?.cancel()
        memoryPressureSource?.cancel()
    }

    func configure(option: LocalMLXModelOption, idleUnloadMinutes: Int) {
        let shouldUnload: Bool
        stateLock.lock()
        shouldUnload = loadedOption != nil && loadedOption != option
        self.option = option
        self.idleTimeoutSeconds = TimeInterval(min(max(idleUnloadMinutes, 1), 60) * 60)
        stateLock.unlock()
        if shouldUnload {
            unload(reason: .unloadedManual)
        }
    }

    // MARK: - Model Installation, Download & Deletion

    func modelDirectory(for opt: LocalMLXModelOption) -> URL {
        modelsBaseDirectory.appendingPathComponent("models/\(opt.repository)", isDirectory: true)
    }

    private func markerURL(for opt: LocalMLXModelOption) -> URL {
        modelDirectory(for: opt).appendingPathComponent(".lenotch-complete")
    }

    func isInstalled(_ opt: LocalMLXModelOption? = nil) -> Bool {
        let target = opt ?? currentOption
        guard let version = try? String(contentsOf: markerURL(for: target), encoding: .utf8),
              version == target.revision else { return false }
        return FileManager.default.fileExists(atPath: modelDirectory(for: target).appendingPathComponent("config.json").path)
    }

    func installedDiskBytes(for opt: LocalMLXModelOption) -> Int64 {
        let dir = modelDirectory(for: opt)
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        ) else { return 0 }
        var total: Int64 = 0
        while let url = enumerator.nextObject() as? URL {
            if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true, let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    func downloadModel(
        _ opt: LocalMLXModelOption,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        #if !arch(arm64)
        throw LocalError.unsupportedHardware
        #else
        try FileManager.default.createDirectory(at: modelsBaseDirectory, withIntermediateDirectories: true)
        if isInstalled(opt) {
            onProgress(1.0)
            return
        }
        let hub = HubApi(downloadBase: modelsBaseDirectory)
        let dir = try await hub.snapshot(from: HubApi.Repo(id: opt.repository), revision: opt.revision) { @Sendable progress in
            onProgress(progress.fractionCompleted)
        }
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("config.json").path) else {
            throw LocalError.notDownloaded(opt.displayName)
        }
        try opt.revision.write(to: markerURL(for: opt), atomically: true, encoding: .utf8)
        onProgress(1.0)
        #endif
    }

    func deleteModel(_ opt: LocalMLXModelOption) throws {
        stateLock.lock()
        let matchesLoaded = loadedOption == opt
        stateLock.unlock()
        if matchesLoaded {
            unload(reason: .unloadedManual)
        }
        let dir = modelDirectory(for: opt)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    // MARK: - Memory Lifecycle

    func unload(reason: LifecycleEvent = .unloadedManual) {
        unload(reason: reason, idleGeneration: nil)
    }

    private func unload(reason: LifecycleEvent, idleGeneration: UInt64?) {
        let callback: (@Sendable (LifecycleEvent) -> Void)?
        let hadLoaded: Bool
        stateLock.lock()
        if let idleGeneration, idleGeneration != idleTimerGeneration || activeTurnCount != 0 {
            stateLock.unlock()
            return
        }
        cancelIdleTimerLocked()
        hadLoaded = hasLoadedModelLocked
        #if DEBUG
        simulatedLoaded = false
        #endif
        container = nil
        loadedOption = nil
        callback = onLifecycleChange
        stateLock.unlock()

        #if arch(arm64)
        MLX.Memory.clearCache()
        #endif
        if hadLoaded {
            Self.log.notice("Unloaded local MLX model (\(String(describing: reason), privacy: .public))")
            callback?(reason)
        }
    }

    func handleMemoryPressure(_ event: DispatchSource.MemoryPressureEvent) {
        if event.contains(.critical) {
            unload(reason: .unloadedMemoryPressure)
        } else if event.contains(.warning), isLoaded {
            // Free unused allocator buffers without discarding the live model weights.
            #if arch(arm64)
            MLX.Memory.clearCache()
            #endif
        }
    }

    #if DEBUG
    func markLoadedForTesting() {
        stateLock.lock()
        simulatedLoaded = true
        loadedOption = option
        stateLock.unlock()
    }
    #endif

    func beginTurn() -> LocalMLXModelOption {
        stateLock.lock()
        defer { stateLock.unlock() }
        activeTurnCount += 1
        cancelIdleTimerLocked()
        return option
    }

    func finishTurn() {
        stateLock.lock()
        defer { stateLock.unlock() }
        activeTurnCount -= 1
        guard activeTurnCount == 0, hasLoadedModelLocked else { return }

        let generation = idleTimerGeneration
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + idleTimeoutSeconds, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            self?.unload(reason: .unloadedIdle, idleGeneration: generation)
        }
        idleTimer = timer
        timer.resume()
    }

    private func cancelIdleTimerLocked() {
        // A dispatched handler can still run after cancel(). Invalidate it under the same lock as eviction.
        idleTimerGeneration &+= 1
        idleTimer?.cancel()
        idleTimer = nil
    }

    private func installMemoryPressureListener() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in
            guard let self, let event = self.memoryPressureSource?.data else { return }
            self.handleMemoryPressure(event)
        }
        memoryPressureSource = source
        source.resume()
    }

    /// Reports current process physical memory footprint in MB (`task_vm_info.phys_footprint`).
    static func currentResidentMemoryMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.phys_footprint / (1024 * 1024))
    }

    // MARK: - Turn Execution

    func runTurn(
        systemPrompt: String,
        messages: [AssistantMessage],
        tools: [AssistantToolDefinition],
        attachments: [AssistantAttachment],
        executeTool: @escaping @Sendable (AssistantToolCall) async -> AssistantToolExecutionResult,
        onEvent: @escaping @MainActor @Sendable (AssistantStreamEvent) -> Void
    ) async throws -> AssistantTurnOutput {
        #if !arch(arm64)
        throw LocalError.unsupportedHardware
        #else
        let activeOption = beginTurn()
        defer { finishTurn() }
        let loadedContainer = try await ensureLoaded(option: activeOption, onEvent: onEvent)

        var historyEntries = Self.buildCompactedHistoryEntries(
            systemPrompt: systemPrompt,
            messages: messages
        )
        let allowedToolNames = Set(tools.map(\.name))

        var accumulatedText = ""
        var accumulatedBlocks: [AssistantUIBlock] = []
        var accumulatedSources: [AssistantWebSource] = []
        var toolSteps: [String] = []

        var params = GenerateParameters(
            maxTokens: Self.maxOutputTokens,
            maxKVSize: Self.maxKVSize,
            temperature: 0.25,
            topP: 0.9
        )
        params.repetitionPenalty = 1.05

        for hop in 0...Self.maxToolHops {
            try Task.checkCancellation()
            if hop > 0 { await onEvent(.status("Reading results…")) }
            let hopToolSpecs: [[String: any Sendable]]? = tools.isEmpty ? nil : tools.map { $0.mlxToolSpec() }
            let prepared = try await loadedContainer.prepare(
                input: Self.makeUserInput(entries: historyEntries, tools: tools)
            )
            let stream = try await loadedContainer.generate(
                input: prepared,
                parameters: params,
                tools: hopToolSpecs
            )

            var rawHopText = ""
            var emittedHopText = ""
            var inThinkBlock = false
            var nativeToolCalls: [AssistantToolCall] = []

            for await event in stream {
                try Task.checkCancellation()
                switch event {
                case .chunk(let chunk):
                    rawHopText += chunk
                    // Filter out Qwen3 <think>...</think> reasoning tokens from user-visible stream.
                    let visible = Self.filterVisibleChunk(chunk, inThinkBlock: &inThinkBlock)
                    if !visible.isEmpty, !rawHopText.contains("<tool_call>") {
                        emittedHopText += visible
                        await onEvent(.textDelta(visible))
                    } else {
                        // Reasoning and tool calls stay hidden, but say what's happening so it never looks stuck.
                        await onEvent(.status(Self.silentPhaseLabel(rawHopText: rawHopText)))
                    }
                case .toolCall(let call):
                    let argsObj = call.function.arguments.mapValues(\.anyValue)
                    let argsJSON = (try? JSONSerialization.data(withJSONObject: argsObj))
                        .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                    nativeToolCalls.append(AssistantToolCall(
                        id: call.id ?? UUID().uuidString,
                        name: call.function.name,
                        argumentsJSON: argsJSON
                    ))
                case .rejectedToolCall:
                    break
                case .info:
                    break
                }
            }

            // Fallback JSON-repair parser if the small local model emitted a tool call inside text.
            var resolvedCalls = nativeToolCalls
            if resolvedCalls.isEmpty {
                let recovered = Self.parseFallbackToolCalls(from: rawHopText, allowedTools: allowedToolNames)
                if !recovered.isEmpty {
                    resolvedCalls = recovered
                }
            }

            let cleanedText = Self.stripControlTags(emittedHopText.isEmpty ? rawHopText : emittedHopText)
            if resolvedCalls.isEmpty || hop == Self.maxToolHops {
                if !cleanedText.isEmpty {
                    if !accumulatedText.isEmpty { accumulatedText += "\n\n" }
                    accumulatedText += cleanedText
                    if emittedHopText.isEmpty {
                        await onEvent(.textDelta(cleanedText))
                    }
                }
                break
            }

            historyEntries.append((.assistant, cleanedText))
            for call in resolvedCalls {
                try Task.checkCancellation()
                await onEvent(.toolStarted(name: call.name, label: ChatGPTAssistantProvider.friendlyToolLabel(call.name)))
                let result = await executeTool(call)
                toolSteps.append(result.summary)
                await onEvent(.toolFinished(name: call.name, summary: result.summary))

                for block in result.emittedBlocks {
                    accumulatedBlocks.append(block)
                    await onEvent(.uiBlock(block))
                }
                for src in result.emittedSources where !accumulatedSources.contains(where: { $0.urlString == src.urlString }) {
                    accumulatedSources.append(src)
                }
                if !accumulatedSources.isEmpty {
                    await onEvent(.webSources(accumulatedSources))
                }

                // Append compact tool output for local KV efficiency.
                let compactOutput = String(result.outputJSON.prefix(3500))
                historyEntries.append((.tool, "Tool \(call.name) result:\n\(compactOutput)"))
            }
        }

        let final = accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        if final.isEmpty && accumulatedBlocks.isEmpty {
            throw LocalError.emptyResponse
        }
        return AssistantTurnOutput(
            text: final,
            uiBlocks: accumulatedBlocks,
            webSources: accumulatedSources,
            toolSteps: toolSteps,
            modelID: activeOption.rawValue,
            providerID: id
        )
        #endif
    }

    private func cachedContainer(for option: LocalMLXModelOption) -> ModelContainer? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return loadedOption == option ? container : nil
    }

    private func storeLoadedContainer(_ loaded: ModelContainer, for option: LocalMLXModelOption) {
        stateLock.lock()
        container = loaded
        loadedOption = option
        stateLock.unlock()
    }

    private func ensureLoaded(
        option: LocalMLXModelOption,
        onEvent: @escaping @MainActor @Sendable (AssistantStreamEvent) -> Void
    ) async throws -> ModelContainer {
        #if !arch(arm64)
        throw LocalError.unsupportedHardware
        #else
        if let existing = cachedContainer(for: option) {
            return existing
        }

        guard isInstalled(option) else {
            throw LocalError.notDownloaded(option.displayName)
        }

        await onEvent(.status("Loading \(option.displayName)…"))
        // Enforce 256 MB Metal allocator cache cap before loading weights.
        MLX.Memory.cacheLimit = AssistantPreferences.localGPUCacheLimitBytes
        let dir = modelDirectory(for: option)
        let loaded = try await #huggingFaceLoadModelContainer(configuration: ModelConfiguration(directory: dir))

        storeLoadedContainer(loaded, for: option)
        return loaded
        #endif
    }

    // MARK: - Compaction & Malformed Tool-Call Recovery (Tested)

    static func buildCompactedHistoryEntries(
        systemPrompt: String,
        messages: [AssistantMessage]
    ) -> [(role: AssistantMessageRole, text: String)] {
        var result: [(AssistantMessageRole, String)] = [(.system, systemPrompt)]
        let conversational = messages.filter { $0.role == .user || $0.role == .assistant }
        if conversational.count > 8 {
            let older = conversational.dropLast(8)
            let summaryLines = older.suffix(6).map { msg in
                "\(msg.role == .user ? "User" : "Assistant"): \(String(msg.text.prefix(120)))"
            }
            result.append((.system, "Earlier conversation summary:\n" + summaryLines.joined(separator: "\n")))
        }
        for msg in conversational.suffix(8) {
            result.append((msg.role, msg.text))
        }
        return result
    }

    private static func makeUserInput(
        entries: [(role: AssistantMessageRole, text: String)],
        tools: [AssistantToolDefinition]
    ) -> sending UserInput {
        let chat: [Chat.Message] = entries.map { entry in
            switch entry.role {
            case .system: .system(entry.text)
            case .user: .user(entry.text)
            case .assistant: .assistant(entry.text)
            case .tool: .tool(entry.text)
            }
        }
        let specs: [[String: any Sendable]]? = tools.isEmpty ? nil : tools.map { $0.mlxToolSpec() }
        return UserInput(chat: chat, tools: specs)
    }

    /// Keeps system prompt + compact summary of older turns + last 4 verbatim turns to stay strictly within `maxKVSize`.
    static func buildCompactedChatMessages(
        systemPrompt: String,
        messages: [AssistantMessage]
    ) -> [Chat.Message] {
        buildCompactedHistoryEntries(systemPrompt: systemPrompt, messages: messages).map { entry in
            switch entry.role {
            case .system: .system(entry.text)
            case .user: .user(entry.text)
            case .assistant: .assistant(entry.text)
            case .tool: .tool(entry.text)
            }
        }
    }

    /// Recovers tool calls from `<tool_call>{...}</tool_call>`, fenced JSON blocks, or slightly malformed JSON emitted by small local models.
    static func parseFallbackToolCalls(from text: String, allowedTools: Set<String>) -> [AssistantToolCall] {
        var candidates: [String] = []

        // 1. Extract `<tool_call> ... </tool_call>` blocks.
        if let tagRegex = try? NSRegularExpression(pattern: "<tool_call>(.*?)</tool_call>", options: [.dotMatchesLineSeparators]) {
            let matches = tagRegex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
            for m in matches {
                if let r = Range(m.range(at: 1), in: text) {
                    candidates.append(String(text[r]))
                }
            }
        }

        // 2. Extract ```json ... ``` blocks if no explicit tag matched (allow truncated JSON missing closing braces).
        if candidates.isEmpty,
           let fenceRegex = try? NSRegularExpression(pattern: "```(?:json)?\\s*(\\{.*?)\\s*```", options: [.dotMatchesLineSeparators]) {
            let matches = fenceRegex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
            for m in matches {
                if let r = Range(m.range(at: 1), in: text) {
                    candidates.append(String(text[r]))
                }
            }
        }

        // 3. Fallback: bare JSON object containing `"name"` if the whole message looks like a tool JSON payload.
        if candidates.isEmpty {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{"), trimmed.contains("\"name\"") {
                candidates.append(trimmed)
            }
        }

        var calls: [AssistantToolCall] = []
        for raw in candidates {
            guard let parsed = decodePossiblyMalformedJSON(raw) else { continue }
            guard let name = (parsed["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  allowedTools.contains(name) else { continue }
            let argsObj = parsed["arguments"] ?? parsed["parameters"] ?? [:]
            let argsJSON: String
            if let str = argsObj as? String {
                argsJSON = str
            } else if JSONSerialization.isValidJSONObject(argsObj),
                      let data = try? JSONSerialization.data(withJSONObject: argsObj),
                      let str = String(data: data, encoding: .utf8) {
                argsJSON = str
            } else {
                argsJSON = "{}"
            }
            calls.append(AssistantToolCall(id: UUID().uuidString, name: name, argumentsJSON: argsJSON))
        }
        return calls
    }

    static func decodePossiblyMalformedJSON(_ raw: String) -> [String: Any]? {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = candidate.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return dict
        }
        // Repair 1: remove trailing commas before `}` or `]`.
        if let trailingComma = try? NSRegularExpression(pattern: ",\\s*([}\\]])") {
            candidate = trailingComma.stringByReplacingMatches(
                in: candidate,
                range: NSRange(candidate.startIndex..<candidate.endIndex, in: candidate),
                withTemplate: "$1"
            )
        }
        // Repair 2: balance missing closing braces if truncated near maxTokens.
        let opens = candidate.filter { $0 == "{" }.count
        let closes = candidate.filter { $0 == "}" }.count
        if opens > closes && opens - closes <= 3 {
            candidate += String(repeating: "}", count: opens - closes)
        }
        if let data = candidate.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return dict
        }
        return nil
    }

    /// What to show while the model writes something the user doesn't see.
    static func silentPhaseLabel(rawHopText: String) -> String {
        rawHopText.contains("<tool_call>") ? "Planning…" : "Thinking…"
    }

    static func filterVisibleChunk(_ chunk: String, inThinkBlock: inout Bool) -> String {
        var remaining = chunk
        var out = ""
        while !remaining.isEmpty {
            if inThinkBlock {
                if let endRange = remaining.range(of: "</think>") {
                    remaining = String(remaining[endRange.upperBound...])
                    inThinkBlock = false
                } else {
                    return out
                }
            } else {
                if let startRange = remaining.range(of: "<think>") {
                    out += String(remaining[..<startRange.lowerBound])
                    remaining = String(remaining[startRange.upperBound...])
                    inThinkBlock = true
                } else {
                    out += remaining
                    break
                }
            }
        }
        return out
    }

    static func stripControlTags(_ text: String) -> String {
        var cleaned = text
        for pattern in [
            "<think>.*?</think>",
            "<tool_call>.*?</tool_call>",
        ] {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) {
                cleaned = regex.stringByReplacingMatches(
                    in: cleaned,
                    range: NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned),
                    withTemplate: ""
                )
            }
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
