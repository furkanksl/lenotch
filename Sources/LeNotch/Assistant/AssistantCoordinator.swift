import AppKit
import Foundation
import Observation
import OSLog

enum AssistantTab: String, CaseIterable, Identifiable, Sendable {
    case talk
    case brief
    case reminders
    case memory

    var id: String { rawValue }

    var title: String {
        switch self {
        case .talk: "Talk"
        case .brief: "Brief"
        case .reminders: "Reminders"
        case .memory: "Memory"
        }
    }
}

/// Central `@MainActor @Observable` coordinator for LeNotch Personal Assistant.
/// Coordinates Talk turns, voice capture, proposal approval + undo, Daily Brief, Reminders scheduler,
/// Memory graph/hybrid search, context captures, and Setup local-model downloads.
@MainActor @Observable
final class AssistantCoordinator {
    static weak var shared: AssistantCoordinator?
    private static let log = Logger(subsystem: "com.lenotch.app", category: "assistant")

    let preferences: AssistantPreferences
    let fileStore: AssistantFileStore
    let database: AssistantDatabase
    let store: AssistantGraphStore
    let scheduler: AssistantScheduler
    let commitEngine: AssistantCommitEngine
    let speech = SpeechCaptureSession()
    let localProvider: LocalMLXAssistantProvider
    @ObservationIgnored private(set) var toolRegistry: AssistantToolRegistry!

    // Navigation & Live State
    var activeTab: AssistantTab = .talk
    var draftText: String = ""
    /// The voice stage: the orb sits centered while it's your turn (idle, speaking) and while the first
    /// reply to a centered prompt is on its way, then docks top-left once there is an answer to read.
    private(set) var orbDocked = false
    /// What was last sent, shown under the centered orb while the reply is on its way.
    private(set) var lastPrompt: String = ""
    private(set) var pendingAttachments: [AssistantAttachment] = []
    private(set) var conversation: AssistantConversation
    private(set) var conversations: [AssistantConversation] = []
    private(set) var turns: [AssistantTurn] = []

    // Streaming Turn State
    private(set) var isStreaming = false
    private(set) var streamingStatus = ""
    private(set) var streamingText = ""
    private(set) var streamingBlocks: [AssistantUIBlock] = []
    private(set) var streamingToolSteps: [String] = []
    private(set) var streamingSources: [AssistantWebSource] = []
    private(set) var errorMessage: String?
    /// When the reply in progress started, for the elapsed time shown while it works.
    private(set) var streamingStartedAt: Date?
    /// The reply's last sign of life (a word, a tool, a status). Read on a one-second timer, not observed.
    @ObservationIgnored private(set) var lastProgressAt: Date?
    /// Replies that ended without a full answer, by turn ID, so the turn can say why and offer a retry.
    private(set) var turnIssues: [String: AssistantTurnIssue] = [:]

    // Proposals & Undo
    private(set) var proposalsByBatch: [String: [AssistantProposal]] = [:]
    private(set) var pendingProposalCount: Int = 0
    private(set) var undoRecord: AssistantCommitUndoRecord?
    @ObservationIgnored private var undoDismissTask: Task<Void, Never>?

    // Brief, Reminders & Memory Tabs
    private(set) var dailyBrief: DailyBriefSnapshot?
    private(set) var isSummarizingBrief = false
    private(set) var reminders: [AssistantReminder] = []
    private(set) var entities: [AssistantEntity] = []
    private(set) var memories: [AssistantMemory] = []
    private(set) var selectedEntityGraph: EntityGraphSnapshot?
    var memorySearchQuery: String = "" {
        didSet { scheduleMemorySearch() }
    }
    private(set) var memorySearchHits: [AssistantSearchHit] = []

    // Local Model Download Telemetry (for SetupAssistantPage)
    private(set) var isDownloadingLocalModel = false
    private(set) var localDownloadProgress: Double?
    private(set) var localModelStatusMessage: String = ""
    private(set) var localModelError: String?

    // Active Fired Reminder Activity State
    private(set) var activeAlertReminder: AssistantReminder?
    private(set) var activeAlertEntityNames: [String] = []

    // Wiring callbacks supplied by IslandDirector
    @ObservationIgnored var onOpenNotes: ((UUID?) -> Void)?
    @ObservationIgnored var onOpenTodo: (() -> Void)?
    @ObservationIgnored var onOpenSetup: (() -> Void)?
    @ObservationIgnored var onPresentReminder: ((AssistantReminder) -> Void)?
    @ObservationIgnored var onDismissReminderActivity: ((String) -> Void)?
    @ObservationIgnored var onOpenAssistantCard: (() -> Void)?
    @ObservationIgnored var isPrivacyBlocked: () -> Bool = { false }
    @ObservationIgnored var providerOverride: (@Sendable () -> any AssistantModelProvider)?

    @ObservationIgnored private let notesStore: NotesStore
    @ObservationIgnored private let todoStore: TodoStore
    @ObservationIgnored var agendaProvider: () -> [AgendaItem]
    @ObservationIgnored var clipboardProvider: () -> [TrayModel.Clip]
    @ObservationIgnored var systemStatusProvider: () -> String
    @ObservationIgnored var startTimerHandler: (Int) -> Void
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var notesObserverToken: UUID?
    @ObservationIgnored private var todoObserverToken: UUID?
    @ObservationIgnored private var activeTurnTask: Task<Void, Never>?
    /// The turn that owns the streaming state; a cancelled turn's late finish must not touch a newer one.
    private(set) var activeTurnID: String?
    /// The latest turn save. Saves run one after another, so an older version never lands last.
    @ObservationIgnored private var saveChain: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    /// Keeps the notch card open when pointer leaves while the user is speaking, streaming, typing, or reviewing proposals.
    var holdsCardOpen: Bool {
        speech.isActive || isStreaming || !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !pendingAttachments.isEmpty || pendingProposalCount > 0
    }

    var badgeCount: Int {
        pendingProposalCount + scheduler.dueCount
    }

    init(
        notesStore: NotesStore,
        todoStore: TodoStore,
        preferences: AssistantPreferences = .shared,
        fileStore: AssistantFileStore = AssistantFileStore(),
        inMemory: Bool = false,
        embedder: any AssistantEmbedder = NaturalLanguageEmbedder(),
        agendaProvider: @escaping () -> [AgendaItem] = { [] },
        clipboardProvider: @escaping () -> [TrayModel.Clip] = { [] },
        systemStatusProvider: @escaping () -> String = { "Mac running normally" },
        startTimer: @escaping (Int) -> Void = { _ in },
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.notesStore = notesStore
        self.todoStore = todoStore
        self.preferences = preferences
        self.fileStore = fileStore
        self.agendaProvider = agendaProvider
        self.clipboardProvider = clipboardProvider
        self.systemStatusProvider = systemStatusProvider
        self.startTimerHandler = startTimer
        self.now = now

        let db: AssistantDatabase
        if inMemory {
            db = try! AssistantDatabase(inMemory: true)
        } else {
            db = (try? AssistantDatabase(fileStore: fileStore)) ?? (try! AssistantDatabase(inMemory: true))
        }
        self.database = db
        let graphStore = AssistantGraphStore(database: db, fileStore: fileStore, embedder: embedder)
        self.store = graphStore
        let sched = AssistantScheduler(store: graphStore, preferences: preferences, now: now)
        self.scheduler = sched
        self.commitEngine = AssistantCommitEngine(
            store: graphStore,
            notesStore: notesStore,
            todoStore: todoStore,
            scheduler: sched,
            now: now
        )
        self.localProvider = LocalMLXAssistantProvider(
            option: preferences.localModel,
            idleTimeoutSeconds: TimeInterval(preferences.idleUnloadMinutes * 60)
        )
        self.conversation = AssistantConversation(createdAt: now(), updatedAt: now())

        self.toolRegistry = AssistantToolRegistry(environment: .init(
            store: graphStore,
            notesStore: notesStore,
            todoStore: todoStore,
            preferences: preferences,
            agendaProvider: { [weak self] in self?.agendaProvider() ?? [] },
            clipboardProvider: { [weak self] in self?.clipboardProvider() ?? [] },
            systemStatusProvider: { [weak self] in self?.systemStatusProvider() ?? "Mac running normally" },
            startTimer: { [weak self] mins in self?.startTimerHandler(mins) },
            captureContext: { [weak self] mode in
                await ContextCaptureService.capture(mode: mode, isBlockedByPrivacy: self?.isPrivacyBlocked() ?? false)
            },
            now: now
        ))

        wireSpeech()
        wireScheduler()
        wireStoreBridges()
    }

    func start() {
        scheduler.isSystemLocked = { [weak self] in self?.isPrivacyBlocked() ?? false }
        scheduler.start()
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = self.fileStore.pruneScreenshots(olderThanDays: self.preferences.screenshotRetentionDays, now: self.now())
            await self.syncBridgedStores()
            await self.reloadAll()
        }
    }

    func stop() {
        speech.cancel()
        activeTurnTask?.cancel()
        activeTurnTask = nil
        scheduler.stop()
        localProvider.unload(reason: .unloadedManual)
        if let token = notesObserverToken { notesStore.removeObserver(token) }
        if let token = todoObserverToken { todoStore.removeObserver(token) }
    }

    // MARK: - Wiring

    private func wireSpeech() {
        speech.onPartialTranscript = { [weak self] partial in
            self?.draftText = partial
        }
        speech.onFinalTranscript = { [weak self] final in
            guard let self else { return }
            self.draftText = final
            // Voice-first flow: automatically submit once speech finishes cleanly.
            self.submitDraft()
        }
        speech.onFailure = { [weak self] message in
            guard let self else { return }
            self.draftText = ""
            self.errorMessage = message
            // A failed follow-up returns to the answer it interrupted.
            if !self.turns.isEmpty { self.orbDocked = true }
        }
    }

    private func wireScheduler() {
        scheduler.onReminderFired = { [weak self] reminder in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let ids = (try? await self.store.linkedEntityIDs(for: .reminder, id: reminder.id)) ?? []
                let namesMap = (try? await self.store.entityNamesByID()) ?? [:]
                self.activeAlertReminder = reminder
                self.activeAlertEntityNames = ids.compactMap { namesMap[$0] }
                self.onPresentReminder?(reminder)
                await self.refreshReminders()
            }
        }
        scheduler.onScheduledBriefDue = { [weak self] reminder in
            guard let self else { return }
            await self.executeScheduledMorningBrief(reminder: reminder)
        }
        scheduler.onRemindersChanged = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.refreshReminders()
            }
        }
    }

    private func wireStoreBridges() {
        notesObserverToken = notesStore.addObserver { [weak self] in
            guard let self else { return }
            let snapshot = self.notesStore.notes
            Task { [store = self.store] in
                try? await store.syncNotes(snapshot)
            }
        }
        todoObserverToken = todoStore.addObserver { [weak self] in
            guard let self else { return }
            let snapshot = self.todoStore.lists
            Task { [store = self.store] in
                try? await store.syncTodos(snapshot)
            }
        }
    }

    func syncBridgedStores() async {
        try? await store.syncNotes(notesStore.notes)
        try? await store.syncTodos(todoStore.lists)
        try? await store.syncArtifactFiles()
    }

    func reloadAll() async {
        await refreshReminders()
        await refreshMemoryBrowser()
        await refreshDailyBrief()
        await refreshConversations()
        await refreshPendingProposals()
    }

    // MARK: - Voice Stage

    /// The orb's single action: start talking, finish talking (send), or back out of a capture that
    /// hasn't started listening yet. Talking over a reply that's still arriving interrupts it.
    func toggleListening() {
        switch speech.phase {
        case .idle, .failed:
            if isStreaming { cancelCurrentTurn() }
            errorMessage = nil
            activeTab = .talk
            orbDocked = false
            speech.start(silenceDuration: preferences.sendAfterPause ? preferences.silenceDuration : nil)
            // While they talk, get the model ready to answer.
            prewarmModel()
        case .listening:
            speech.stopAndTranscribe()
        case .preparing, .transcribing:
            cancelListening()
        }
    }

    /// Loads the local model ahead of a turn, so the reply doesn't wait on the weights.
    func prewarmModel() {
        guard providerOverride == nil, preferences.provider == .localMLX else { return }
        localProvider.configure(option: preferences.localModel, idleUnloadMinutes: preferences.idleUnloadMinutes)
        localProvider.prewarm()
    }

    func cancelListening() {
        speech.cancel()
        draftText = ""
        orbDocked = !turns.isEmpty
    }

    // MARK: - Talk / Turn Orchestration

    func startNewConversation() {
        cancelCurrentTurn()
        speech.cancel()
        orbDocked = false
        lastPrompt = ""
        conversation = AssistantConversation(createdAt: now(), updatedAt: now())
        turns = []
        turnIssues = [:]
        streamingText = ""
        streamingBlocks = []
        streamingToolSteps = []
        streamingSources = []
        errorMessage = nil
        draftText = ""
        pendingAttachments = []
    }

    func selectConversation(_ conv: AssistantConversation) {
        cancelCurrentTurn()
        conversation = conv
        errorMessage = nil
        turnIssues = [:]
        activeTab = .talk
        Task { @MainActor [weak self] in
            guard let self else { return }
            let loaded = (try? await self.store.turns(inConversation: conv.id)) ?? []
            // Another pick, or a new conversation, may have landed while this one loaded.
            guard self.conversation.id == conv.id else { return }
            self.turns = loaded
            // Dock only when there's something to read; a conversation without messages starts at the orb.
            self.orbDocked = !loaded.isEmpty && !self.speech.isActive
            // Preload any proposal batches referenced by replayed turns.
            for turn in loaded {
                for block in turn.uiBlocks {
                    if case .proposalBatch(_, let batchID) = block {
                        await self.loadProposals(batchID: batchID)
                    }
                }
            }
        }
    }

    func cancelCurrentTurn() {
        let wasStreaming = isStreaming
        activeTurnTask?.cancel()
        activeTurnTask = nil
        // Stopping keeps whatever had already arrived.
        if wasStreaming, let id = activeTurnID, let idx = turns.firstIndex(where: { $0.id == id }) {
            if turns[idx].responseText.isEmpty { turns[idx].responseText = streamingText }
            if turns[idx].uiBlocks.isEmpty { turns[idx].uiBlocks = partialBlocks(turnID: id) }
            turnIssues[id] = .stopped
            persist(turns[idx])
        }
        activeTurnID = nil
        isStreaming = false
        streamingStartedAt = nil
        lastProgressAt = nil
        streamingStatus = ""
        streamingText = ""
        streamingBlocks = []
        streamingToolSteps = []
        streamingSources = []
        if wasStreaming { orbDocked = !turns.isEmpty }
    }

    func submitDraft() {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !pendingAttachments.isEmpty else { return }
        guard !isStreaming else { return }

        let attachmentsToSend = pendingAttachments
        draftText = ""
        pendingAttachments = []
        activeTab = .talk
        // Streaming starts now, not when the task first runs, so the stage never flashes idle in between.
        beginStreaming(prompt: text.isEmpty ? (attachmentsToSend.first?.label ?? "") : text)

        activeTurnTask = Task { @MainActor [weak self] in
            await self?.performTurn(userText: text, attachments: attachmentsToSend)
        }
    }

    func runTurn(userText: String, attachments: [AssistantAttachment] = []) async {
        guard !isStreaming else { return }
        beginStreaming(prompt: userText.isEmpty ? (attachments.first?.label ?? "") : userText)
        await performTurn(userText: userText, attachments: attachments)
    }

    private func beginStreaming(prompt: String) {
        streamingStartedAt = Date()
        lastProgressAt = Date()
        isStreaming = true
        streamingStatus = "Thinking…"
        streamingText = ""
        streamingBlocks = []
        streamingToolSteps = []
        streamingSources = []
        errorMessage = nil
        lastPrompt = prompt
    }

    private func performTurn(userText: String, attachments: [AssistantAttachment]) async {
        let turnID = UUID().uuidString
        let timestamp = now()
        activeTurnID = turnID

        // Persist conversation title from first utterance.
        if turns.isEmpty {
            let titleSource = userText.isEmpty ? (attachments.first?.label ?? "Assistant") : userText
            let cleanTitle = titleSource.replacingOccurrences(of: "\n", with: " ")
            conversation.title = cleanTitle.count > 36 ? String(cleanTitle.prefix(34)) + "…" : cleanTitle
            conversation.updatedAt = timestamp
            try? await store.saveConversation(conversation)
        }
        guard activeTurnID == turnID else { return }

        // Persist screenshot blobs only once the user actually sends the turn.
        var persistedAttachments: [AssistantAttachment] = []
        for var att in attachments {
            att.turnID = turnID
            if let jpeg = att.ephemeralImageData, att.blobPath == nil {
                att.blobPath = try? fileStore.saveScreenshot(jpeg, now: timestamp)
            }
            persistedAttachments.append(att)
        }

        var historyMessages: [AssistantMessage] = []
        for past in turns.suffix(12) {
            if !past.transcript.isEmpty {
                historyMessages.append(AssistantMessage(role: .user, text: past.transcript))
            }
            if !past.responseText.isEmpty {
                historyMessages.append(AssistantMessage(role: .assistant, text: past.responseText))
            }
        }

        // Optimistically add user turn card to UI while response streams.
        let pendingTurn = AssistantTurn(
            id: turnID,
            conversationID: conversation.id,
            role: "turn",
            transcript: userText.isEmpty ? (persistedAttachments.first?.label ?? "Context capture") : userText,
            responseText: "",
            uiBlocks: [],
            modelID: "",
            provider: preferences.provider.rawValue,
            createdAt: timestamp
        )
        turns.append(pendingTurn)
        // Saved now, so your words survive a stop, a failure, or quitting before the reply finishes.
        persist(pendingTurn, attachments: persistedAttachments)

        let provider = makeActiveProvider()
        // Local models get a compact brief and a few single-purpose tools; the connected model the full set.
        let profile: AssistantToolProfile = provider.id == "local_mlx" ? .compact : .full
        let activeEntities = (try? await store.listEntities(includeArchived: false)) ?? []
        let systemPrompt = AssistantPromptBuilder.instructions(for: profile)
        let tools = toolRegistry.toolDefinitions(profile: profile, includeLocalWebSearch: !provider.supportsHostedWebSearch)
        let context = AssistantPromptBuilder.turnContext(entities: activeEntities, now: timestamp, profile: profile)
        historyMessages.append(AssistantMessage(
            role: .user,
            text: AssistantPromptBuilder.composeUserMessage(context: context, userText: userText, attachments: persistedAttachments),
            historyText: pendingTurn.transcript
        ))

        do {
            let output = try await provider.runTurn(
                systemPrompt: systemPrompt,
                messages: historyMessages,
                tools: tools,
                attachments: persistedAttachments,
                executeTool: { [weak self] call in
                    guard let self else {
                        return AssistantToolExecutionResult(toolCallID: call.id, toolName: call.name, outputJSON: "{}", summary: "Cancelled")
                    }
                    return await MainActor.run {
                        self
                    }.executeToolOnMain(call, turnID: turnID, rawInput: userText)
                },
                onEvent: { [weak self] event in
                    // Late events from a stopped turn must not move the stage (e.g. while you're talking again).
                    guard let self, self.activeTurnID == turnID else { return }
                    self.handleStreamEvent(event)
                }
            )

            guard activeTurnID == turnID else { return }
            var finalBlocks = output.uiBlocks
            if !output.webSources.isEmpty && !finalBlocks.contains(where: { if case .webSources = $0 { return true }; return false }) {
                finalBlocks.append(.webSources(id: "sources-\(turnID)", sources: output.webSources))
            }
            if !output.toolSteps.isEmpty {
                finalBlocks.insert(.toolTrace(
                    id: "trace-\(turnID)",
                    summary: output.toolSteps.count == 1 ? output.toolSteps[0] : "Used \(output.toolSteps.count) tools",
                    steps: output.toolSteps
                ), at: 0)
            }

            var seenBlockIDs = Set<String>()
            finalBlocks = finalBlocks.filter { seenBlockIDs.insert($0.id).inserted }
            let completedTurn = AssistantTurn(
                id: turnID,
                conversationID: conversation.id,
                role: "turn",
                transcript: pendingTurn.transcript,
                responseText: AssistantReplySanitizer.clean(output.text),
                uiBlocks: finalBlocks,
                modelID: output.modelID,
                provider: output.providerID,
                createdAt: timestamp
            )
            if let idx = turns.firstIndex(where: { $0.id == turnID }) {
                turns[idx] = completedTurn
            }
            if completedTurn.responseText.isEmpty,
               !finalBlocks.contains(where: { !$0.isToolTrace }) {
                turnIssues[turnID] = .empty
            }
            await persist(completedTurn).value
            await refreshConversations()
            await refreshPendingProposals()

            // Preload any newly staged proposal batches for instant rendering.
            for block in finalBlocks {
                if case .proposalBatch(_, let batchID) = block {
                    await loadProposals(batchID: batchID)
                }
            }
        } catch is CancellationError {
            // Cancelled cleanly.
        } catch {
            guard activeTurnID == turnID else { return }
            // The turn itself says what went wrong, and keeps whatever arrived before it did.
            if let idx = turns.firstIndex(where: { $0.id == turnID }) {
                turns[idx].responseText = streamingText
                turns[idx].uiBlocks = partialBlocks(turnID: turnID)
                persist(turns[idx])
            }
            turnIssues[turnID] = .failed(error.localizedDescription)
        }

        // A cancelled turn (stopped, interrupted, or replaced by a new conversation) leaves the stage alone.
        guard activeTurnID == turnID else { return }
        activeTurnID = nil
        if !speech.isActive { orbDocked = true }
        isStreaming = false
        streamingStartedAt = nil
        lastProgressAt = nil
        streamingStatus = ""
        streamingText = ""
        streamingBlocks = []
        streamingToolSteps = []
        streamingSources = []
        activeTurnTask = nil
    }

    private func executeToolOnMain(_ call: AssistantToolCall, turnID: String, rawInput: String) async -> AssistantToolExecutionResult {
        let result = await toolRegistry.execute(call, turnID: turnID, rawUserInput: rawInput)
        for block in result.emittedBlocks {
            if case .proposalBatch(_, let batchID) = block {
                await loadProposals(batchID: batchID)
                await refreshPendingProposals()
            }
        }
        return result
    }

    private func handleStreamEvent(_ event: AssistantStreamEvent) {
        lastProgressAt = Date()
        switch event {
        case .status(let msg):
            setStatus(msg)
        case .textDelta(let delta):
            setStatus("Writing…")
            streamingText += delta
            if !orbDocked { orbDocked = true }
        case .replaceText(let text):
            streamingText = text
        case .toolStarted(_, let label):
            setStatus(label)
        case .toolFinished(_, let summary):
            streamingToolSteps.append(summary)
            // The tool is done; the model has the floor again.
            setStatus("Thinking…")
        case .uiBlock(let block):
            if !streamingBlocks.contains(where: { $0.id == block.id }) {
                streamingBlocks.append(block)
            }
            orbDocked = true
        case .webSources(let sources):
            streamingSources = sources
        }
    }

    /// Writes only on change: a local model repeats its status on every token while it works silently.
    private func setStatus(_ status: String) {
        if streamingStatus != status { streamingStatus = status }
    }

    /// What a reply had shown before it stopped or failed, with the steps it took.
    private func partialBlocks(turnID: String) -> [AssistantUIBlock] {
        var blocks = streamingBlocks
        if !streamingSources.isEmpty, !blocks.contains(where: { if case .webSources = $0 { return true }; return false }) {
            blocks.append(.webSources(id: "sources-\(turnID)", sources: streamingSources))
        }
        if !streamingToolSteps.isEmpty {
            blocks.insert(.toolTrace(
                id: "trace-\(turnID)",
                summary: streamingToolSteps.count == 1 ? streamingToolSteps[0] : "Used \(streamingToolSteps.count) tools",
                steps: streamingToolSteps
            ), at: 0)
        }
        return blocks
    }

    /// Asks the same thing again in place of a reply that failed, stopped, or came back empty.
    func retryTurn(_ turnID: String) {
        guard !isStreaming, let idx = turns.firstIndex(where: { $0.id == turnID }) else { return }
        let prompt = turns[idx].transcript
        turns.remove(at: idx)
        turnIssues[turnID] = nil
        activeTab = .talk
        beginStreaming(prompt: prompt)
        let pendingSaves = saveChain
        activeTurnTask = Task { @MainActor [weak self] in
            // The old turn was saved; once that lands, the retry takes its place in history too.
            await pendingSaves?.value
            try? await self?.store.deleteTurn(id: turnID)
            await self?.performTurn(userText: prompt, attachments: [])
        }
    }

    /// Saves a turn after any save still in flight, so a stop's partial answer can't be overwritten
    /// by an earlier, emptier version of the same turn.
    @discardableResult
    private func persist(_ turn: AssistantTurn, attachments: [AssistantAttachment] = []) -> Task<Void, Never> {
        let previous = saveChain
        let store = store
        let task = Task { @MainActor in
            await previous?.value
            do {
                try await store.saveTurn(turn, attachments: attachments)
            } catch {
                Self.log.error("assistant turn save failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        saveChain = task
        return task
    }

    private func makeActiveProvider() -> any AssistantModelProvider {
        if let providerOverride { return providerOverride() }
        switch preferences.provider {
        case .chatGPT:
            return ChatGPTAssistantProvider(
                modelID: preferences.chatGPTModel,
                sessionID: conversation.id
            )
        case .localMLX:
            localProvider.configure(
                option: preferences.localModel,
                idleUnloadMinutes: preferences.idleUnloadMinutes
            )
            return localProvider
        }
    }

    // MARK: - Context Capture Pills

    func captureContext(_ mode: ContextCaptureMode) {
        errorMessage = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await ContextCaptureService.capture(mode: mode, isBlockedByPrivacy: self.isPrivacyBlocked())
            switch outcome {
            case .captured(let attachment):
                self.pendingAttachments.removeAll { $0.kind == attachment.kind }
                self.pendingAttachments.append(attachment)
            case .permissionRequired(let message):
                self.errorMessage = message
            case .unavailable(let reason):
                self.errorMessage = reason
            }
        }
    }

    func removeAttachment(id: String) {
        pendingAttachments.removeAll { $0.id == id }
    }

    // MARK: - Proposal Editing, Approval, Dismissal & Undo

    func loadProposals(batchID: String) async {
        if let items = try? await store.proposals(inBatch: batchID) {
            proposalsByBatch[batchID] = items
        }
    }

    func updateProposal(_ proposal: AssistantProposal) {
        if var list = proposalsByBatch[proposal.batchID],
           let idx = list.firstIndex(where: { $0.id == proposal.id }) {
            list[idx] = proposal
            proposalsByBatch[proposal.batchID] = list
        }
        Task { @MainActor [weak self] in
            try? await self?.store.updateProposal(proposal)
        }
    }

    func approveProposal(_ proposal: AssistantProposal) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.commitEngine.approve(proposalIDs: [proposal.id])
            await self.handleCommitOutcome(outcome, batchID: proposal.batchID)
        }
    }

    func approveAllInBatch(_ batchID: String) {
        let pendingIDs = (proposalsByBatch[batchID] ?? []).filter { $0.status == .pending }.map(\.id)
        guard !pendingIDs.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.commitEngine.approve(proposalIDs: pendingIDs)
            await self.handleCommitOutcome(outcome, batchID: batchID)
        }
    }

    /// Keyboard shortcut `⌘↩` approves all pending proposals in the latest visible batch.
    func approveLatestPendingBatch() {
        for turn in turns.reversed() {
            for block in turn.uiBlocks.reversed() {
                if case .proposalBatch(_, let batchID) = block,
                   let items = proposalsByBatch[batchID],
                   items.contains(where: { $0.status == .pending }) {
                    approveAllInBatch(batchID)
                    return
                }
            }
        }
    }

    func dismissProposal(_ proposal: AssistantProposal) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.commitEngine.dismiss(proposalIDs: [proposal.id])
            await self.loadProposals(batchID: proposal.batchID)
            await self.refreshPendingProposals()
        }
    }

    func undoLastCommit() {
        guard let record = undoRecord else { return }
        undoDismissTask?.cancel()
        undoDismissTask = nil
        undoRecord = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.commitEngine.undo(record)
            for batchID in Array(self.proposalsByBatch.keys) {
                await self.loadProposals(batchID: batchID)
            }
            await self.refreshAllData()
        }
    }

    func dismissUndo() {
        undoDismissTask?.cancel()
        undoDismissTask = nil
        undoRecord = nil
    }

    func clearError() {
        errorMessage = nil
    }

    private func handleCommitOutcome(_ outcome: AssistantCommitOutcome, batchID: String) async {
        await loadProposals(batchID: batchID)
        await refreshAllData()
        if let firstError = outcome.errors.first {
            errorMessage = firstError
        }
        if let record = outcome.undoRecord {
            showUndo(record)
        }
    }

    private func showUndo(_ record: AssistantCommitUndoRecord) {
        undoDismissTask?.cancel()
        undoRecord = record
        undoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, self?.undoRecord?.id == record.id else { return }
            self?.undoRecord = nil
        }
    }

    // MARK: - Tier-2 Mac Actions Confirmation

    func confirmMacAction(turnID: String?, blockID: String, action: PendingMacAction) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.toolRegistry.executeConfirmedMacAction(action)
            var updated = action
            switch result {
            case .success(let msg):
                updated.status = .executed
                updated.resultMessage = msg
            case .failure(let err):
                updated.status = .failed
                updated.resultMessage = err.localizedDescription
            }
            self.updateActionBlock(turnID: turnID, blockID: blockID, updatedAction: updated)
        }
    }

    func cancelMacAction(turnID: String?, blockID: String, action: PendingMacAction) {
        var updated = action
        updated.status = .cancelled
        updated.resultMessage = "Cancelled"
        updateActionBlock(turnID: turnID, blockID: blockID, updatedAction: updated)
    }

    private func updateActionBlock(turnID: String?, blockID: String, updatedAction: PendingMacAction) {
        for idx in turns.indices where turnID == nil || turns[idx].id == turnID {
            for bIdx in turns[idx].uiBlocks.indices where turns[idx].uiBlocks[bIdx].id == blockID {
                turns[idx].uiBlocks[bIdx] = .actionConfirm(id: blockID, action: updatedAction)
                let savedTurn = turns[idx]
                Task { [store = self.store] in
                    try? await store.saveTurn(savedTurn)
                }
                return
            }
        }
    }

    // MARK: - Daily Brief Tab & Morning Scheduled Brief

    func refreshDailyBrief() async {
        if let snapshot = try? await DailyBriefAggregator.build(
            store: store,
            agenda: agendaProvider(),
            notes: notesStore.notes,
            todoLists: todoStore.lists,
            now: now()
        ) {
            var merged = snapshot
            merged.aiSummary = dailyBrief?.aiSummary
            dailyBrief = merged
        }
    }

    func summarizeDailyBriefWithAI() {
        guard !isSummarizingBrief else { return }
        isSummarizingBrief = true
        errorMessage = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isSummarizingBrief = false }
            await self.refreshDailyBrief()
            guard let brief = self.dailyBrief else { return }
            let markdown = DailyBriefAggregator.renderMarkdown(brief)
            let provider = self.makeActiveProvider()
            do {
                let output = try await provider.runTurn(
                    systemPrompt: "Summarize this Daily Brief in 3 concise bullet points highlighting the top priorities, schedule conflicts, and urgent reminders. Plain Markdown, no preamble.",
                    messages: [AssistantMessage(role: .user, text: markdown)],
                    tools: [],
                    attachments: [],
                    executeTool: { call in
                        AssistantToolExecutionResult(toolCallID: call.id, toolName: call.name, outputJSON: "{}", summary: "")
                    },
                    onEvent: { _ in }
                )
                self.dailyBrief?.aiSummary = output.text
                if let updated = self.dailyBrief {
                    let archived = DailyBriefAggregator.renderMarkdown(updated)
                    _ = try? self.fileStore.saveDailyBriefMarkdown(archived, for: self.now())
                    try? await self.store.syncArtifactFiles()
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func executeScheduledMorningBrief(reminder: AssistantReminder) async {
        await refreshDailyBrief()
        guard let brief = dailyBrief else { return }
        let markdown = DailyBriefAggregator.renderMarkdown(brief)
        _ = try? fileStore.saveDailyBriefMarkdown(markdown, for: now())
        try? await store.syncArtifactFiles()

        var noticeReminder = reminder
        let eventCount = brief.agenda.count
        let taskCount = brief.openTodos.count
        let remCount = brief.overdueReminders.count + brief.dueTodayReminders.count
        noticeReminder.title = "Your daily brief is ready"
        noticeReminder.notes = "\(eventCount) events · \(remCount) reminders · \(taskCount) open to-dos"
        activeAlertReminder = noticeReminder
        activeAlertEntityNames = []
        onPresentReminder?(noticeReminder)
    }

    // MARK: - Reminders Tab CRUD & Activity Actions

    func createQuickReminder(title: String, dueAt: Date, notes: String = "", recurrence: ReminderRecurrence? = nil, entityName: String? = nil) {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            var entityIDs: [String] = []
            if let name = entityName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                if let existing = try? await self.store.resolveEntity(nameOrID: name) {
                    entityIDs.append(existing.id)
                } else if let created = try? await self.store.upsertEntity(AssistantEntity(kind: .project, name: name)) {
                    entityIDs.append(created.id)
                }
            }
            let item = AssistantReminder(
                kind: .reminder,
                title: cleanTitle,
                notes: notes,
                dueAt: dueAt,
                recurrence: recurrence,
                status: .scheduled,
                createdAt: self.now(),
                updatedAt: self.now()
            )
            _ = try? await self.store.saveReminder(item, linkedEntityIDs: entityIDs)
            await self.scheduler.checkAndReschedule()
            await self.refreshAllData()
        }
    }

    func completeReminder(_ id: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.scheduler.complete(reminderID: id)
            if self.activeAlertReminder?.id == id {
                self.activeAlertReminder = nil
                self.onDismissReminderActivity?(id)
            }
            await self.refreshAllData()
        }
    }

    func snoozeReminder(_ id: String, minutes: Int) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.scheduler.snooze(reminderID: id, minutes: minutes)
            if self.activeAlertReminder?.id == id {
                self.activeAlertReminder = nil
                self.onDismissReminderActivity?(id)
            }
            await self.refreshAllData()
        }
    }

    func snoozeReminderTomorrow(_ id: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.scheduler.snoozeUntilTomorrowMorning(reminderID: id)
            if self.activeAlertReminder?.id == id {
                self.activeAlertReminder = nil
                self.onDismissReminderActivity?(id)
            }
            await self.refreshAllData()
        }
    }

    func deleteReminder(_ id: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.store.deleteReminder(id: id)
            if self.activeAlertReminder?.id == id {
                self.activeAlertReminder = nil
                self.onDismissReminderActivity?(id)
            }
            await self.scheduler.checkAndReschedule()
            await self.refreshAllData()
        }
    }

    /// Opens the Assistant card pre-loaded with the fired reminder's linked entity graph (or Daily Brief).
    func openFiredReminderInAssistant(_ reminder: AssistantReminder) {
        onDismissReminderActivity?(reminder.id)
        activeAlertReminder = nil
        if reminder.kind == .scheduledBrief {
            activeTab = .brief
            onOpenAssistantCard?()
            Task { @MainActor [weak self] in await self?.refreshDailyBrief() }
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let entityIDs = (try? await self.store.linkedEntityIDs(for: .reminder, id: reminder.id)) ?? []
            if let firstID = entityIDs.first,
               let graph = try? await self.store.entityGraph(nameOrID: firstID, notes: self.notesStore.notes, todoLists: self.todoStore.lists) {
                self.selectedEntityGraph = graph
                self.activeTab = .memory
            } else {
                self.activeTab = .reminders
            }
            self.onOpenAssistantCard?()
        }
    }

    // MARK: - Memory & Entity Graph Tab

    func openEntityGraph(id: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.selectedEntityGraph = try? await self.store.entityGraph(
                nameOrID: id,
                notes: self.notesStore.notes,
                todoLists: self.todoStore.lists
            )
        }
    }

    func closeEntityGraph() {
        selectedEntityGraph = nil
    }

    func createQuickEntity(kind: EntityKind, name: String, summary: String = "") {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.store.upsertEntity(AssistantEntity(kind: kind, name: trimmed, summary: summary, createdAt: self.now()))
            await self.refreshMemoryBrowser()
        }
    }

    func deleteEntity(_ id: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.store.deleteEntity(id: id)
            if self.selectedEntityGraph?.entity.id == id { self.selectedEntityGraph = nil }
            await self.refreshAllData()
        }
    }

    func deleteMemory(_ id: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.store.deleteMemory(id: id)
            if let currentID = self.selectedEntityGraph?.entity.id {
                self.selectedEntityGraph = try? await self.store.entityGraph(
                    nameOrID: currentID,
                    notes: self.notesStore.notes,
                    todoLists: self.todoStore.lists
                )
            }
            await self.refreshAllData()
        }
    }

    private func scheduleMemorySearch() {
        searchTask?.cancel()
        let query = memorySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            memorySearchHits = []
            return
        }
        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard let self, !Task.isCancelled else { return }
            let hits = (try? await self.store.search(query: query, limit: 15, now: self.now())) ?? []
            if !Task.isCancelled {
                self.memorySearchHits = hits
            }
        }
    }

    // MARK: - Local Model Setup Actions

    func downloadSelectedLocalModel() {
        guard !isDownloadingLocalModel else { return }
        let option = preferences.localModel
        isDownloadingLocalModel = true
        localDownloadProgress = 0
        localModelError = nil
        localModelStatusMessage = "Downloading \(option.displayName)…"

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isDownloadingLocalModel = false }
            do {
                try await self.localProvider.downloadModel(option) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self, fraction.isFinite else { return }
                        self.localDownloadProgress = max(self.localDownloadProgress ?? 0, min(1, max(0, fraction)))
                    }
                }
                self.localDownloadProgress = nil
                self.localModelStatusMessage = "\(option.displayName) is ready on this Mac."
            } catch {
                self.localDownloadProgress = nil
                self.localModelError = error.localizedDescription
                self.localModelStatusMessage = ""
            }
        }
    }

    func deleteLocalModel(_ option: LocalMLXModelOption) {
        do {
            try localProvider.deleteModel(option)
            localModelStatusMessage = "Removed \(option.displayName)."
            localModelError = nil
        } catch {
            localModelError = error.localizedDescription
        }
    }

    func unloadLocalModelNow() {
        localProvider.unload(reason: .unloadedManual)
        localModelStatusMessage = "Unloaded local model from memory."
    }

    func exportBackupAndReveal() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let url = try await self.store.exportBackup()
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Internal Refresh Helpers

    private func refreshAllData() async {
        await refreshReminders()
        await refreshMemoryBrowser()
        await refreshDailyBrief()
        await refreshPendingProposals()
    }

    func refreshReminders() async {
        let all = (try? await store.listReminders(limit: 200)) ?? []
        reminders = all.filter { $0.kind != .scheduledBrief }
    }

    func refreshMemoryBrowser() async {
        entities = (try? await store.listEntities(includeArchived: false)) ?? []
        memories = (try? await store.listMemories(includeArchived: false, limit: 100)) ?? []
        if !memorySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            memorySearchHits = (try? await store.search(query: memorySearchQuery, limit: 15, now: now())) ?? []
        }
    }

    private func refreshConversations() async {
        conversations = (try? await store.listConversations(limit: 25)) ?? []
    }

    private func refreshPendingProposals() async {
        pendingProposalCount = (try? await store.pendingProposalCount()) ?? 0
    }
}


/// Why a reply ended without a full answer. Kept in memory so the turn itself can say so.
enum AssistantTurnIssue: Equatable, Sendable {
    case failed(String)
    case stopped
    case empty
}

extension AssistantUIBlock {
    var isToolTrace: Bool {
        if case .toolTrace = self { return true }
        return false
    }
}
