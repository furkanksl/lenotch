import Foundation
import XCTest
@testable import Lenotch

/// Lets a test hold a scripted provider mid-turn and release it later.
private actor Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// Emits `before`, waits on the gate, then emits `after` and finishes with all of it as the answer.
private struct GatedProvider: AssistantModelProvider {
    let id = "gated"
    let modelID = "gated-1"
    let supportsVision = false
    let supportsHostedWebSearch = true
    let gate: Gate
    var before = ""
    var after = ""

    func runTurn(
        systemPrompt: String,
        messages: [AssistantMessage],
        tools: [AssistantToolDefinition],
        attachments: [AssistantAttachment],
        executeTool: @escaping @Sendable (AssistantToolCall) async -> AssistantToolExecutionResult,
        onEvent: @escaping @MainActor @Sendable (AssistantStreamEvent) -> Void
    ) async throws -> AssistantTurnOutput {
        if !before.isEmpty { await onEvent(.textDelta(before)) }
        await gate.wait()
        if !after.isEmpty { await onEvent(.textDelta(after)) }
        return AssistantTurnOutput(text: before + after, uiBlocks: [], webSources: [], toolSteps: [], modelID: modelID, providerID: id)
    }
}

/// Reports a finished tool, waits, writes a word, waits, then answers.
private struct SteppedProvider: AssistantModelProvider {
    let id = "stepped"
    let modelID = "stepped-1"
    let supportsVision = false
    let supportsHostedWebSearch = true
    let afterTool: Gate
    let afterWord: Gate

    func runTurn(
        systemPrompt: String,
        messages: [AssistantMessage],
        tools: [AssistantToolDefinition],
        attachments: [AssistantAttachment],
        executeTool: @escaping @Sendable (AssistantToolCall) async -> AssistantToolExecutionResult,
        onEvent: @escaping @MainActor @Sendable (AssistantStreamEvent) -> Void
    ) async throws -> AssistantTurnOutput {
        await onEvent(.toolStarted(name: "get_daily_brief", label: "Checking your day…"))
        await onEvent(.toolFinished(name: "get_daily_brief", summary: "Checked your day"))
        await afterTool.wait()
        await onEvent(.textDelta("Hi"))
        await afterWord.wait()
        return AssistantTurnOutput(text: "Hi", uiBlocks: [], webSources: [], toolSteps: ["Checked your day"], modelID: modelID, providerID: id)
    }
}

/// Stages the same to-do twice in one answer, worded slightly differently, as small models do.
private struct DoubleStagingProvider: AssistantModelProvider {
    let id = "double"
    let modelID = "double-1"
    let supportsVision = false
    let supportsHostedWebSearch = true

    func runTurn(
        systemPrompt: String,
        messages: [AssistantMessage],
        tools: [AssistantToolDefinition],
        attachments: [AssistantAttachment],
        executeTool: @escaping @Sendable (AssistantToolCall) async -> AssistantToolExecutionResult,
        onEvent: @escaping @MainActor @Sendable (AssistantStreamEvent) -> Void
    ) async throws -> AssistantTurnOutput {
        let first = await executeTool(AssistantToolCall(
            id: "a", name: "stage_proposals",
            argumentsJSON: #"{"proposals":[{"action_type":"create_todo","title":"Send message to Slack's channel in LM studio"}]}"#
        ))
        let second = await executeTool(AssistantToolCall(
            id: "b", name: "stage_proposals",
            argumentsJSON: #"{"proposals":[{"action_type":"create_todo","title":"Send message to Slack channel in LM Studio"}]}"#
        ))
        return AssistantTurnOutput(
            text: "Staged it.",
            uiBlocks: first.emittedBlocks + second.emittedBlocks,
            webSources: [],
            toolSteps: [first.summary, second.summary],
            modelID: modelID,
            providerID: id
        )
    }
}

/// Writes a word, then fails.
private struct FailingProvider: AssistantModelProvider {
    let id = "failing"
    let modelID = "failing-1"
    let supportsVision = false
    let supportsHostedWebSearch = true

    func runTurn(
        systemPrompt: String,
        messages: [AssistantMessage],
        tools: [AssistantToolDefinition],
        attachments: [AssistantAttachment],
        executeTool: @escaping @Sendable (AssistantToolCall) async -> AssistantToolExecutionResult,
        onEvent: @escaping @MainActor @Sendable (AssistantStreamEvent) -> Void
    ) async throws -> AssistantTurnOutput {
        await onEvent(.textDelta("Half"))
        throw URLError(.timedOut)
    }
}

@MainActor
final class AssistantStageTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        suites.forEach { UserDefaults(suiteName: $0)?.removePersistentDomain(forName: $0) }
        suites = []
        super.tearDown()
    }

    private func makeCoordinator() throws -> AssistantCoordinator {
        let suite = "lenotch.test.assistant.stage.\(UUID().uuidString)"
        suites.append(suite)
        let prefs = AssistantPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lenotch-assistant-stage-\(UUID().uuidString)", isDirectory: true)
        return AssistantCoordinator(
            notesStore: NotesStore(storageURL: nil),
            todoStore: TodoStore(storageURL: nil),
            preferences: prefs,
            fileStore: AssistantFileStore(rootURL: root),
            inMemory: true
        )
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), "Timed out waiting for condition", file: file, line: line)
    }

    func testOrbStaysCenteredUntilTheFirstWordsThenDocks() async throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.stop() }
        let gate = Gate()
        coordinator.providerOverride = { GatedProvider(gate: gate, after: "Here's your day.") }

        XCTAssertFalse(coordinator.orbDocked, "A fresh conversation starts with the orb centered")

        coordinator.draftText = "What does my day look like?"
        coordinator.submitDraft()
        // Streaming begins synchronously so the stage never flashes idle before the task runs.
        XCTAssertTrue(coordinator.isStreaming)
        XCTAssertEqual(coordinator.lastPrompt, "What does my day look like?")
        XCTAssertFalse(coordinator.orbDocked, "Thinking happens under the centered orb")

        await gate.open()
        await waitUntil { !coordinator.isStreaming }
        XCTAssertTrue(coordinator.orbDocked, "The orb docks once there is an answer to read")
        XCTAssertEqual(coordinator.turns.last?.responseText, "Here's your day.")

        coordinator.startNewConversation()
        XCTAssertFalse(coordinator.orbDocked)
        XCTAssertTrue(coordinator.turns.isEmpty)
        XCTAssertEqual(coordinator.lastPrompt, "")
    }

    func testStoppingKeepsWhatAlreadyArrived() async throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.stop() }
        let gate = Gate()
        coordinator.providerOverride = { GatedProvider(gate: gate, before: "Partial answer", after: " that never comes") }

        coordinator.draftText = "Tell me something"
        coordinator.submitDraft()
        await waitUntil { coordinator.streamingText == "Partial answer" }
        XCTAssertTrue(coordinator.orbDocked, "First words dock the orb")

        let stoppedID = try XCTUnwrap(coordinator.turns.last?.id)
        coordinator.cancelCurrentTurn()
        XCTAssertFalse(coordinator.isStreaming)
        XCTAssertNil(coordinator.activeTurnID)
        XCTAssertEqual(coordinator.turnIssues[stoppedID], .stopped)
        XCTAssertNil(coordinator.streamingStartedAt)
        XCTAssertEqual(coordinator.turns.last?.responseText, "Partial answer")
        XCTAssertTrue(coordinator.orbDocked)

        // The stopped turn's provider finishing later must not overwrite the kept text.
        await gate.open()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(coordinator.turns.last?.responseText, "Partial answer")
        XCTAssertEqual(coordinator.streamingText, "")
    }

    func testLateEventsFromAStoppedTurnDoNotMoveTheStage() async throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.stop() }
        let gate = Gate()
        coordinator.providerOverride = { GatedProvider(gate: gate, after: "Too late") }

        coordinator.draftText = "Hello"
        coordinator.submitDraft()
        await waitUntil { coordinator.activeTurnID != nil && !coordinator.turns.isEmpty }

        coordinator.startNewConversation()
        XCTAssertFalse(coordinator.orbDocked)

        await gate.open()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(coordinator.orbDocked, "A stopped turn's late text must not dock the orb")
        XCTAssertFalse(coordinator.isStreaming)
        XCTAssertEqual(coordinator.streamingText, "")
        XCTAssertTrue(coordinator.turns.isEmpty)
    }

    func testCancellingCaptureReturnsToTheAnswerItInterrupted() async throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.stop() }
        let gate = Gate()
        await gate.open()
        coordinator.providerOverride = { GatedProvider(gate: gate, after: "Done.") }
        await coordinator.runTurn(userText: "First")
        XCTAssertTrue(coordinator.orbDocked)

        // Cancelling with no capture in flight still restores the reading stage.
        coordinator.draftText = "half a thought"
        coordinator.cancelListening()
        XCTAssertTrue(coordinator.orbDocked)
        XCTAssertEqual(coordinator.draftText, "")

        coordinator.startNewConversation()
        coordinator.cancelListening()
        XCTAssertFalse(coordinator.orbDocked, "With nothing to read, the orb stays centered")
    }

    func testStatusSaysWhatTheReplyIsDoing() async throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.stop() }
        let afterTool = Gate()
        let afterWord = Gate()
        coordinator.providerOverride = { SteppedProvider(afterTool: afterTool, afterWord: afterWord) }

        coordinator.draftText = "How's my day?"
        coordinator.submitDraft()
        XCTAssertEqual(coordinator.streamingStatus, "Thinking…")
        XCTAssertNotNil(coordinator.streamingStartedAt)

        await waitUntil { coordinator.streamingToolSteps == ["Checked your day"] }
        XCTAssertEqual(coordinator.streamingStatus, "Thinking…", "A finished tool hands back to the model, not a stale tool label")
        XCTAssertNotNil(coordinator.lastProgressAt)

        await afterTool.open()
        await waitUntil { coordinator.streamingText == "Hi" }
        XCTAssertEqual(coordinator.streamingStatus, "Writing…")

        await afterWord.open()
        await waitUntil { !coordinator.isStreaming }
        XCTAssertNil(coordinator.streamingStartedAt)
        XCTAssertNil(coordinator.lastProgressAt)
        XCTAssertTrue(coordinator.turnIssues.isEmpty)
        guard case .toolTrace(_, _, let steps)? = coordinator.turns.last?.uiBlocks.first else {
            return XCTFail("The finished turn keeps its steps")
        }
        XCTAssertEqual(steps, ["Checked your day"])
    }

    func testAFailedReplySaysWhyOnItsTurnAndCanBeRetried() async throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.stop() }
        coordinator.providerOverride = { FailingProvider() }

        await coordinator.runTurn(userText: "Plan my week")
        let failedID = try XCTUnwrap(coordinator.turns.last?.id)
        XCTAssertEqual(coordinator.turns.last?.responseText, "Half", "What arrived before the failure stays")
        guard case .failed(let reason)? = coordinator.turnIssues[failedID] else {
            return XCTFail("The turn records why it failed")
        }
        XCTAssertFalse(reason.isEmpty)
        XCTAssertNil(coordinator.errorMessage, "The failure shows on its turn, not as a separate banner")
        XCTAssertTrue(coordinator.orbDocked)

        let gate = Gate()
        await gate.open()
        coordinator.providerOverride = { GatedProvider(gate: gate, after: "Here's your week.") }
        coordinator.retryTurn(failedID)
        XCTAssertTrue(coordinator.isStreaming)
        XCTAssertFalse(coordinator.turns.contains { $0.id == failedID }, "A retry replaces the failed turn")
        await waitUntil { !coordinator.isStreaming }
        XCTAssertEqual(coordinator.turns.count, 1)
        XCTAssertEqual(coordinator.turns.last?.transcript, "Plan my week")
        XCTAssertEqual(coordinator.turns.last?.responseText, "Here's your week.")
        XCTAssertNil(coordinator.turnIssues[failedID])
    }

    func testAnEmptyReplyIsCalledOut() async throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.stop() }
        let gate = Gate()
        await gate.open()
        coordinator.providerOverride = { GatedProvider(gate: gate) }

        await coordinator.runTurn(userText: "Hello?")
        let id = try XCTUnwrap(coordinator.turns.last?.id)
        XCTAssertEqual(coordinator.turnIssues[id], .empty)
    }

    func testTheLocalModelNamesItsSilentWork() {
        XCTAssertEqual(LocalMLXAssistantProvider.silentPhaseLabel(rawHopText: "<think>Let me see"), "Thinking…")
        XCTAssertEqual(LocalMLXAssistantProvider.silentPhaseLabel(rawHopText: "<tool_call>{\"name\""), "Planning…")
    }

    func testActivityClockFormatsElapsedTime() {
        XCTAssertEqual(AssistantActivityClock.format(8.9), "8s")
        XCTAssertEqual(AssistantActivityClock.format(65), "1m 05s")
        XCTAssertEqual(AssistantActivityClock.format(-3), "0s")
    }

    func testProposalKeysIgnoreCasePunctuationAndPossessives() {
        let key = AssistantToolRegistry.proposalKey(.createTodo, "Send message to Slack's channel in LM studio")
        XCTAssertEqual(key, AssistantToolRegistry.proposalKey(.createTodo, "send message to Slack channel in LM Studio."))
        XCTAssertNotEqual(key, AssistantToolRegistry.proposalKey(.createReminder, "Send message to Slack channel in LM studio"))
        XCTAssertNotEqual(key, AssistantToolRegistry.proposalKey(.createTodo, "Send message to Slack channel in Zodex"))
    }

    func testTheSameChangeIsStagedOncePerAnswer() async throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.stop() }
        coordinator.providerOverride = { DoubleStagingProvider() }

        await coordinator.runTurn(userText: "Add a to-do to message the LM Studio Slack channel")
        XCTAssertEqual(coordinator.pendingProposalCount, 1, "The second, reworded copy is skipped")
        let batches = coordinator.turns.last?.uiBlocks.filter {
            if case .proposalBatch = $0 { return true }
            return false
        }
        XCTAssertEqual(batches?.count, 1)
    }

    func testStoppedAndFailedRepliesStayInHistory() async throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.stop() }

        // Stopped mid-answer: what arrived is saved with the conversation.
        let gate = Gate()
        coordinator.providerOverride = { GatedProvider(gate: gate, before: "Partial answer", after: " never shown") }
        coordinator.draftText = "Stop me"
        coordinator.submitDraft()
        await waitUntil { coordinator.streamingText == "Partial answer" }
        let conversationID = coordinator.conversation.id
        coordinator.cancelCurrentTurn()
        await gate.open()
        var saved: [AssistantTurn] = []
        for _ in 0..<200 {
            saved = try await coordinator.store.turns(inConversation: conversationID)
            if saved.first?.responseText == "Partial answer" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(saved.map(\.transcript), ["Stop me"])
        XCTAssertEqual(saved.first?.responseText, "Partial answer")

        // Failed: the message and what arrived before the failure are saved too.
        coordinator.providerOverride = { FailingProvider() }
        await coordinator.runTurn(userText: "Fail me")
        for _ in 0..<200 {
            saved = try await coordinator.store.turns(inConversation: conversationID)
            if saved.count == 2, saved.last?.responseText == "Half" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(saved.map(\.transcript), ["Stop me", "Fail me"])
        XCTAssertEqual(saved.last?.responseText, "Half")
    }

    func testAConversationWithoutMessagesIsHiddenAndOpensAtTheOrb() async throws {
        let coordinator = try makeCoordinator()
        defer { coordinator.stop() }
        let empty = AssistantConversation(title: "Lost")
        try await coordinator.store.saveConversation(empty)

        let gate = Gate()
        await gate.open()
        coordinator.providerOverride = { GatedProvider(gate: gate, after: "Hello.") }
        await coordinator.runTurn(userText: "Hi")
        let full = coordinator.conversation
        await coordinator.reloadAll()
        XCTAssertEqual(coordinator.conversations.map(\.id), [full.id], "Recent leaves out conversations with no messages")

        coordinator.selectConversation(empty)
        await waitUntil { !coordinator.orbDocked && coordinator.turns.isEmpty }
        XCTAssertEqual(coordinator.conversation.id, empty.id)

        coordinator.selectConversation(full)
        await waitUntil { coordinator.orbDocked && coordinator.turns.map(\.transcript) == ["Hi"] }
    }

    func testFriendlyReminderDates() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 8)))
        let today = try XCTUnwrap(calendar.date(byAdding: .hour, value: 2, to: now))
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: now))
        let later = try XCTUnwrap(calendar.date(byAdding: .day, value: 5, to: now))

        XCTAssertTrue(ReminderRowCard.friendly(today, now: now, calendar: calendar).hasPrefix("Today, "))
        XCTAssertTrue(ReminderRowCard.friendly(tomorrow, now: now, calendar: calendar).hasPrefix("Tomorrow, "))
        let far = ReminderRowCard.friendly(later, now: now, calendar: calendar)
        XCTAssertFalse(far.hasPrefix("Today") || far.hasPrefix("Tomorrow"))
        XCTAssertFalse(far.contains("2026"), "Dates this year leave the year out")
    }
}
