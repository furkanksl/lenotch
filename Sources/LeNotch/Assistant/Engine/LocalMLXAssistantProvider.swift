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

/// On-device Apple Silicon MLX provider (`mlx-swift-lm`).
///
/// Each conversation runs in one long-lived `ChatSession`, so the model keeps its KV cache across tool
/// hops and turns: a follow-up only prefills the new message, not the instructions, tool schemas and
/// history again. The model's own tool calls and their results stay in its transcript, so it knows
/// what it did. Thinking is off and sampling follows each model's published settings; malformed or
/// repeated tool calls get a nudge instead of a dead end; the conversation is rebuilt, compacted,
/// when it outgrows the model's context budget. Weights load ahead of need (`prewarm`), unload when
/// idle, and the KV cache is dropped first under memory pressure.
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

    static let maxToolHops = 5
    /// The most of one tool result a small model gets to read.
    static let maxToolOutputCharacters = 1_800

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
    private var liveSession: LiveSession?
    private var loadingTask: Task<ModelContainer, Error>?
    private var loadingOption: LocalMLXModelOption?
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
        option: LocalMLXModelOption = .recommended,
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
        liveSession = nil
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
            // Drop the conversation's KV cache and unused allocator buffers, keeping the weights.
            stateLock.lock()
            liveSession = nil
            stateLock.unlock()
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

    // MARK: - Prewarm

    /// Loads the selected model ahead of a turn (say, while the user is still talking), so the reply
    /// doesn't start with a multi-second load. The idle timer unloads it again if no turn follows.
    func prewarm() {
        #if arch(arm64)
        let option = currentOption
        guard isInstalled(option), cachedContainer(for: option) == nil else { return }
        _ = beginTurn()
        Task.detached(priority: .userInitiated) { [weak self] in
            defer { self?.finishTurn() }
            _ = try? await self?.ensureLoaded(option: option, onEvent: { _ in })
        }
        #endif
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
        guard let latest = messages.last, latest.role == .user else { throw LocalError.emptyResponse }

        let history = Array(messages.dropLast())
        let generation = activeOption.generation
        // One-off jobs (no tools, e.g. summarising the brief) get a throwaway session and leave the
        // conversation's cache alone.
        let isConversation = !tools.isEmpty
        let signature = Self.sessionSignature(systemPrompt: systemPrompt, tools: tools)
        let session: LiveSession
        if isConversation, let reusable = reusableSession(option: activeOption, signature: signature, history: history) {
            session = reusable
        } else {
            session = LiveSession(
                chat: Self.makeChatSession(
                    container: loadedContainer,
                    instructions: systemPrompt,
                    history: Self.compactHistory(history, budgetTokens: generation.contextBudget / 2),
                    tools: tools,
                    generation: generation
                ),
                option: activeOption,
                signature: signature,
                userTurns: Self.userTurns(in: history)
            )
            if isConversation { storeLiveSession(session) }
        }

        var succeeded = false
        defer {
            if !succeeded { session.needsRebuild = true }
        }

        let allowedToolNames = tools.map(\.name)
        var accumulatedText = ""
        var accumulatedBlocks: [AssistantUIBlock] = []
        var accumulatedSources: [AssistantWebSource] = []
        var toolSteps: [String] = []
        var previousResults: [String: String] = [:]
        var calledTools: Set<String> = []
        var confirmations: [String] = []
        var finalHopText = ""
        var nudged = false
        var pending: [Chat.Message] = [.user(latest.text)]

        hops: for hop in 0...Self.maxToolHops {
            try Task.checkCancellation()
            await onEvent(.status(hop == 0 ? "Thinking…" : "Reading results…"))

            var hopText = ""
            var calls: [PlannedCall] = []
            var rejections: [RejectedToolCall] = []
            var inThinkBlock = false
            var degenerated = false

            stream: for try await item in session.chat.streamDetails(to: pending) {
                try Task.checkCancellation()
                switch item {
                case .chunk(let chunk):
                    var visible = Self.filterVisibleChunk(chunk, inThinkBlock: &inThinkBlock)
                    if hopText.isEmpty { visible = String(visible.drop(while: \.isWhitespace)) }
                    guard !visible.isEmpty else {
                        if inThinkBlock { await onEvent(.status("Thinking…")) }
                        continue
                    }
                    if hopText.isEmpty, !accumulatedText.isEmpty { await onEvent(.textDelta("\n\n")) }
                    hopText += visible
                    await onEvent(.textDelta(visible))
                    // Small models can fall into a loop, repeating the same lines until the token limit.
                    if visible.contains("\n"), Self.isRepeating(hopText) {
                        degenerated = true
                        break stream
                    }
                case .toolCall(let call):
                    calls.append(PlannedCall(native: call))
                case .rejectedToolCall(let rejection):
                    rejections.append(rejection)
                case .info(let info):
                    session.contextTokens = info.totalPromptTokenCount + info.generationTokenCount
                    Self.log.debug("hop \(hop): prompt \(info.totalPromptTokenCount) (cached \(info.cachedPromptTokenCount)), generated \(info.generationTokenCount), prefill \(String(format: "%.2f", info.promptTime))s")
                }
            }

            if degenerated {
                hopText = Self.cuttingRepetition(hopText)
                await onEvent(.replaceText(accumulatedText + (accumulatedText.isEmpty ? "" : "\n\n") + hopText))
                // Stopping mid-reply leaves the session's transcript without this turn; start afresh next time.
                session.needsRebuild = true
            }

            // A small model sometimes writes the call as prose JSON; recover it and take the prose back.
            if calls.isEmpty, rejections.isEmpty {
                let recovered = Self.parseFallbackToolCalls(from: hopText, allowedTools: Set(allowedToolNames))
                if !recovered.isEmpty {
                    calls = recovered.map { PlannedCall(call: $0, nativeID: nil) }
                    hopText = ""
                    await onEvent(.replaceText(accumulatedText))
                }
            }

            // A broken call rolls the session back to before this request. Ask once more, saying
            // what went wrong, rather than ending the turn with nothing.
            if !rejections.isEmpty {
                if !nudged, hop < Self.maxToolHops {
                    nudged = true
                    if !hopText.isEmpty { await onEvent(.replaceText(accumulatedText)) }
                    pending = Self.nudged(pending, rejection: rejections[0], toolNames: allowedToolNames)
                    continue hops
                }
                calls = []
            }

            // A reply that claims a change, or answers about the user's data, without any tool behind
            // it is made up. Take it back and ask once more, this time to use a tool.
            if calls.isEmpty, !nudged, hop < Self.maxToolHops, !allowedToolNames.isEmpty,
               let nudge = Self.unbackedReplyNudge(
                   userText: latest.historyText ?? latest.text,
                   reply: hopText,
                   toolNames: allowedToolNames,
                   calledTools: calledTools
               ) ?? Self.continuationNudge(reply: hopText) {
                nudged = true
                await onEvent(.replaceText(accumulatedText))
                pending = [.user(nudge)]
                continue hops
            }

            Self.append(hopText, to: &accumulatedText)
            if calls.isEmpty || hop == Self.maxToolHops {
                finalHopText = hopText
                break hops
            }

            var results: [Chat.Message] = []
            for planned in calls {
                try Task.checkCancellation()
                let call = planned.call
                calledTools.insert(call.name)
                var output: String
                if let earlier = previousResults[planned.fingerprint] {
                    // Small models loop on the same call; hand back the answer they already have.
                    output = "You already ran this and got:\n\(earlier.prefix(600))\nDon't run it again. Answer the user now."
                } else {
                    await onEvent(.toolStarted(name: call.name, label: ChatGPTAssistantProvider.friendlyToolLabel(call.name)))
                    let result = await executeTool(call)
                    toolSteps.append(result.summary)
                    await onEvent(.toolFinished(name: call.name, summary: result.summary))
                    for block in result.emittedBlocks where !accumulatedBlocks.contains(where: { $0.id == block.id }) {
                        accumulatedBlocks.append(block)
                        await onEvent(.uiBlock(block))
                    }
                    for src in result.emittedSources where !accumulatedSources.contains(where: { $0.urlString == src.urlString }) {
                        accumulatedSources.append(src)
                    }
                    if !result.emittedSources.isEmpty { await onEvent(.webSources(accumulatedSources)) }
                    if let confirmation = result.confirmation { confirmations.append(confirmation) }
                    output = Self.compactToolOutput(result.outputJSON)
                    previousResults[planned.fingerprint] = output
                }
                if hop == Self.maxToolHops - 1 {
                    output += "\n\nThat was the last tool call for this request. Answer the user now."
                }
                results.append(.tool(output, id: planned.nativeID, name: call.name))
            }
            pending = results
        }

        if session.contextTokens > generation.contextBudget { session.needsRebuild = true }

        // After a change goes on a card, the reply has to say it's waiting for approval. Small models
        // say "Done!" or talk about "the user"; then the accurate confirmation stands in.
        if let corrected = Self.correctedConfirmation(reply: finalHopText, confirmations: confirmations) {
            let trimmedFinal = finalHopText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedFinal.isEmpty, accumulatedText.hasSuffix(trimmedFinal) {
                accumulatedText = String(accumulatedText.dropLast(trimmedFinal.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            Self.append(corrected, to: &accumulatedText)
            await onEvent(.replaceText(accumulatedText))
        }

        let final = accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        if final.isEmpty && accumulatedBlocks.isEmpty {
            throw LocalError.emptyResponse
        }
        session.userTurns.append(latest.historyText ?? latest.text)
        succeeded = true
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

    // MARK: - Sessions

    /// One conversation's live `ChatSession`, and what's needed to tell whether the next turn belongs to it.
    private final class LiveSession: @unchecked Sendable {
        let chat: ChatSession
        let option: LocalMLXModelOption
        let signature: String
        /// The saved user messages this conversation has had, oldest first.
        var userTurns: [String]
        /// Prompt plus generated tokens after the latest generation.
        var contextTokens = 0
        var needsRebuild = false

        init(chat: ChatSession, option: LocalMLXModelOption, signature: String, userTurns: [String]) {
            self.chat = chat
            self.option = option
            self.signature = signature
            self.userTurns = userTurns
        }
    }

    /// A tool call to run, from the model's native protocol or recovered from its prose.
    private struct PlannedCall {
        let call: AssistantToolCall
        let nativeID: String?

        init(call: AssistantToolCall, nativeID: String?) {
            self.call = call
            self.nativeID = nativeID
        }

        init(native: ToolCall) {
            let arguments = native.function.arguments.mapValues(\.anyValue)
            let json = (try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            self.call = AssistantToolCall(id: native.id ?? UUID().uuidString, name: native.function.name, argumentsJSON: json)
            self.nativeID = native.id
        }

        var fingerprint: String {
            let arguments = call.parsedArguments()
            let canonical = (try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? call.argumentsJSON
            return call.name + "|" + canonical
        }
    }

    private func reusableSession(option: LocalMLXModelOption, signature: String, history: [AssistantMessage]) -> LiveSession? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let session = liveSession,
              session.option == option,
              session.signature == signature,
              !session.needsRebuild,
              Self.continues(sessionTurns: session.userTurns, history: Self.userTurns(in: history)) else { return nil }
        return session
    }

    private func storeLiveSession(_ session: LiveSession) {
        stateLock.lock()
        liveSession = session
        stateLock.unlock()
    }

    /// Whether a turn whose saved history ends with `history` continues the session that has seen
    /// `sessionTurns`. The coordinator sends a sliding window, so only the tail has to match.
    static func continues(sessionTurns: [String], history: [String]) -> Bool {
        guard !history.isEmpty else { return sessionTurns.isEmpty }
        guard history.count <= sessionTurns.count else { return false }
        return Array(sessionTurns.suffix(history.count)) == history
    }

    static func userTurns(in history: [AssistantMessage]) -> [String] {
        history.filter { $0.role == .user }.map { $0.historyText ?? $0.text }
    }

    static func sessionSignature(systemPrompt: String, tools: [AssistantToolDefinition]) -> String {
        "\(systemPrompt.hashValue)|" + tools.map(\.name).joined(separator: ",")
    }

    private static func makeChatSession(
        container: ModelContainer,
        instructions: String,
        history: [AssistantMessage],
        tools: [AssistantToolDefinition],
        generation: LocalModelGeneration
    ) -> ChatSession {
        var parameters = GenerateParameters(
            maxTokens: generation.maxOutputTokens,
            temperature: generation.temperature,
            topP: generation.topP,
            topK: generation.topK,
            minP: 0,
            repetitionPenalty: generation.repetitionPenalty,
            presencePenalty: generation.presencePenalty
        )
        // Accept a call written in a neighbouring dialect, or missing its closing tag, rather than lose it.
        parameters.toolCallPolicy = ToolCallPolicy(recovery: .permissive, validation: .permissive)
        let chatHistory: [Chat.Message] = history.map { message in
            switch message.role {
            case .assistant: .assistant(message.text)
            case .system: .system(message.text)
            case .tool: .tool(message.text)
            case .user: .user(message.text)
            }
        }
        var context: [String: any Sendable] = [:]
        for (key, value) in generation.templateContext { context[key] = value }
        return ChatSession(
            container,
            instructions: instructions,
            history: chatHistory,
            generateParameters: parameters,
            additionalContext: context,
            tools: tools.isEmpty ? nil : tools.map { $0.mlxToolSpec() }
        )
    }

    // MARK: - Template

    static let preserveThinkingMarker = "lenotch: preserve thinking"

    /// Qwen 3.5's template drops the (empty) think block from an assistant turn once a newer user
    /// message follows, so the re-rendered history stops matching the tokens the model generated. Its
    /// recurrent layers can't rewind, so every new turn re-read the whole prompt (2–4 s). Rendering
    /// earlier turns exactly as generated, as Qwen 3.6's `preserve_thinking` does, keeps the cache valid.
    @discardableResult
    static func preserveThinkingInTemplate(at directory: URL) -> Bool {
        let url = directory.appendingPathComponent("chat_template.jinja")
        guard let template = try? String(contentsOf: url, encoding: .utf8) else { return false }
        guard let patched = preservingThinking(template) else { return false }
        return (try? patched.write(to: url, atomically: true, encoding: .utf8)) != nil
    }

    /// The template with history turns rendered like the latest one, or nil if it doesn't need it.
    static func preservingThinking(_ template: String) -> String? {
        guard !template.contains(preserveThinkingMarker) else { return nil }
        var lines = template.components(separatedBy: "\n")
        var changed = false
        for index in lines.indices.dropLast() where lines[index].trimmingCharacters(in: .whitespaces) == "{%- if loop.index0 > ns.last_query_index %}" {
            let next = lines[index + 1]
            guard next.contains("<think>"), next.contains("reasoning_content") else { continue }
            let indent = lines[index].prefix { $0 == " " }
            lines[index] = indent + "{%- if true %}{#- \(preserveThinkingMarker) #}"
            changed = true
        }
        return changed ? lines.joined(separator: "\n") : nil
    }

    // MARK: - Compaction, Nudges & Tool Output (Tested)

    /// The most recent exchanges that fit in `budgetTokens` (≈ 3.5 characters a token), starting on a
    /// user message. A reply that was only a card gets a stand-in so roles keep alternating.
    static func compactHistory(_ history: [AssistantMessage], budgetTokens: Int) -> [AssistantMessage] {
        let conversational = history.filter { $0.role == .user || $0.role == .assistant }
        var kept: [AssistantMessage] = []
        var used = 0
        for message in conversational.reversed() {
            let cost = message.text.count * 2 / 7 + 8
            if used + cost > budgetTokens, !kept.isEmpty { break }
            used += cost
            kept.insert(message, at: 0)
        }
        while let first = kept.first, first.role != .user { kept.removeFirst() }
        return kept.map { message in
            guard message.role == .assistant,
                  message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return message }
            var filled = message
            filled.text = "Done."
            return filled
        }
    }

    /// A correction for a reply that did or reported something with no tool call behind it, naming the
    /// tool to use, or nil when the reply is fine (small talk, general knowledge, a clarifying question).
    static func unbackedReplyNudge(userText: String, reply: String, toolNames: [String], calledTools: Set<String> = []) -> String? {
        let user = userText.lowercased()
        let answer = reply.lowercased()
        func matches(_ text: String, _ pattern: String) -> Bool {
            text.range(of: pattern, options: .regularExpression) != nil
        }
        // Which tool the request points at, most specific first.
        let routes: [(pattern: String, tool: String)] = [
            ("\\b(mark|check off|complete|finish|done with)\\b", "complete_todo"),
            ("\\bremind\\b", "remind"),
            ("\\b(remember|don'?t forget that)\\b", "remember"),
            ("\\b(add|put)\\b.*\\b(list|to-?dos?|tasks?)\\b|\\badd\\b", "add_todo"),
            ("\\b(note|write down)\\b", "add_note"),
            ("\\b(battery|storage|disk space|cpu|my mac)\\b", "mac_status"),
            ("\\b(my|the)\\s+(day|calendar|schedule|meetings?|events?|agenda)\\b|\\btoday\\b", "get_my_day"),
            ("\\b(my|the)\\s+(to-?dos?|list|tasks?|reminders?|notes?|projects?)\\b", "list"),
        ]
        guard let route = routes.first(where: { matches(user, $0.pattern) && toolNames.contains($0.tool) }) else { return nil }

        let writes: Set<String> = ["complete_todo", "remind", "remember", "add_todo", "add_note", "append_to_note"]
        if writes.contains(route.tool) {
            // Any write this turn counts: the model may have picked a neighbouring tool on purpose.
            guard calledTools.isDisjoint(with: writes), !answer.hasSuffix("?") else { return nil }
            // It looked something up but stopped short of making the change.
            if !calledTools.isEmpty { return "Please use \(route.tool) to do that." }
            let claimsChange = matches(
                answer,
                "\\b(i'?ve|i have|i'?ll|i will|i can|let me|i'?m going to|i'?m)\\s+(just\\s+)?(go ahead and\\s+)?(set|setting|added|adding|add|marked|marking|mark|saved|saving|save|created|creating|create|scheduled|scheduling|schedule|noted|note|updated|update|completed|complete|checking off|check off|check|remembered|remember)\\b|\\b(has|have) been (set|added|marked|saved|created|scheduled)\\b|\\b(marked|marking|mark) (it |them |those |these )?(all )?as (done|complete)|\\b(done|got it|sure)[.!]"
            )
            guard claimsChange, !answer.hasSuffix("?") else { return nil }
            return "Please use \(route.tool) to do that."
        }
        // A data question answered without looking: anything but a clarifying question.
        guard calledTools.isEmpty, !answer.hasSuffix("?") || answer.count > 160 else { return nil }
        return "Please use \(route.tool) to check."
    }

    /// The confirmation to use instead of `reply` after changes were staged, or nil if the reply is fine.
    static func correctedConfirmation(reply: String, confirmations: [String]) -> String? {
        guard !confirmations.isEmpty else { return nil }
        var unique: [String] = []
        for line in confirmations where !unique.contains(line) { unique.append(line) }
        let confirmation = unique.count == 1 ? unique[0] : "They're all ready. Just tap approve."
        let answer = reply.lowercased()
        let mentionsApproval = answer.contains("approv")
        let claimsDone = answer.range(
            of: "\\b(done|completed|marked as (done|complete)|(has|have) been (completed|added|set|marked|saved|created|checked off)|i'?ve (marked|added|set|completed|checked off|saved|created|noted|remembered|scheduled))\\b",
            options: .regularExpression
        ) != nil
        let talksAboutTheUser = answer.contains("the user")
        if answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return confirmation }
        if talksAboutTheUser || (claimsDone && !answer.contains("tap approve")) || !mentionsApproval { return confirmation }
        return nil
    }

    /// "Let me check again…" and then the turn ends: the model announced a step it never took.
    static func continuationNudge(reply: String) -> String? {
        let answer = reply.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty, !answer.hasSuffix("?") else { return nil }
        let lastSentence = answer.split(whereSeparator: { ".!\n".contains($0) }).last.map(String.init) ?? answer
        let announces = lastSentence.range(
            of: "\\b(let me|i'?ll|i will|i'?m going to|going to)\\s+(just\\s+)?(check|look|see|show|try|find|search|verify|get|pull|fetch|grab|take a look)\\b|\\b(one moment|hold on|give me a (sec|second|moment)|checking now|looking now)\\b",
            options: .regularExpression
        ) != nil
        return announces ? "Go ahead." : nil
    }

    /// The same request again, with a note on why the last attempt was thrown away.
    private static func nudged(_ pending: [Chat.Message], rejection: RejectedToolCall, toolNames: [String]) -> [Chat.Message] {
        guard var last = pending.last else { return pending }
        let reason: String
        switch rejection.reason {
        case .undeclaredTool:
            reason = "\(rejection.toolName.map { "“\($0)” is not a tool" } ?? "That tool doesn't exist"). The tools are: \(toolNames.joined(separator: ", "))."
        default:
            reason = "Your last tool call was malformed\(rejection.detail.map { " (\($0))" } ?? "")."
        }
        last.content += "\n\n(\(reason) Call a tool correctly, or just answer.)"
        return pending.dropLast() + [last]
    }

    /// Whether the text has started repeating itself: a substantial line seen three times.
    static func isRepeating(_ text: String) -> Bool {
        var counts: [String: Int] = [:]
        for line in text.split(separator: "\n") {
            let key = line.trimmingCharacters(in: .whitespaces)
            guard key.count >= 12 else { continue }
            counts[key, default: 0] += 1
            if counts[key]! >= 3 { return true }
        }
        return false
    }

    /// The text up to where it first repeats a substantial line.
    static func cuttingRepetition(_ text: String) -> String {
        var seen = Set<String>()
        var kept: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let key = line.trimmingCharacters(in: .whitespaces)
            if key.count >= 12, !seen.insert(key).inserted { break }
            kept.append(line)
        }
        var result = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        // A heading left dangling at the cut ("Your notes include:") goes too.
        while let last = result.split(separator: "\n").last, last.hasSuffix(":") {
            result = String(result.dropLast(last.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }

    static func compactToolOutput(_ output: String) -> String {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxToolOutputCharacters else { return trimmed }
        return String(trimmed.prefix(maxToolOutputCharacters)) + "…"
    }

    private static func append(_ text: String, to accumulated: inout String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !accumulated.isEmpty { accumulated += "\n\n" }
        accumulated += trimmed
    }

    // MARK: - Loading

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
        // A prewarm and a turn can ask at once; they share one load.
        let dir = modelDirectory(for: option)
        let task: Task<ModelContainer, Error> = stateLock.withLock {
            if let inFlight = loadingTask, loadingOption == option { return inFlight }
            let started = Task {
                Self.preserveThinkingInTemplate(at: dir)
                // Enforce the Metal allocator cache cap before loading weights.
                MLX.Memory.cacheLimit = AssistantPreferences.localGPUCacheLimitBytes
                return try await #huggingFaceLoadModelContainer(configuration: ModelConfiguration(directory: dir))
            }
            loadingTask = started
            loadingOption = option
            return started
        }
        defer {
            stateLock.withLock {
                if loadingOption == option {
                    loadingTask = nil
                    loadingOption = nil
                }
            }
        }
        let loaded = try await task.value
        storeLoadedContainer(loaded, for: option)
        return loaded
        #endif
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
