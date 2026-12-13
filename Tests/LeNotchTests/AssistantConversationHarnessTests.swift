import Foundation
import XCTest
@testable import Lenotch

/// The conversational layer: a fixed persona, per-turn context, compact local tools that answer in
/// sentences, one approval card per turn, and replies scrubbed of internals.
@MainActor
final class AssistantConversationHarnessTests: XCTestCase {
    private struct Harness {
        let root: URL
        let suite: String
        let store: AssistantGraphStore
        let notesStore: NotesStore
        let todoStore: TodoStore
        let registry: AssistantToolRegistry
    }

    private func makeHarness(now: Date) throws -> Harness {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lenotch-assistant-harness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "lenotch.test.assistant.harness.\(UUID().uuidString)"
        let prefs = AssistantPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let fileStore = AssistantFileStore(rootURL: root)
        let store = AssistantGraphStore(database: try AssistantDatabase(inMemory: true), fileStore: fileStore)
        let notesStore = NotesStore(storageURL: root.appendingPathComponent("notes.json"))
        let todoStore = TodoStore(storageURL: root.appendingPathComponent("todos.json"))
        let registry = AssistantToolRegistry(environment: .init(
            store: store,
            notesStore: notesStore,
            todoStore: todoStore,
            preferences: prefs,
            agendaProvider: { [] },
            clipboardProvider: { [] },
            systemStatusProvider: { "Battery 80%, charging" },
            startTimer: { _ in },
            captureContext: { _ in .unavailable("test") },
            now: { now }
        ))
        return Harness(root: root, suite: suite, store: store, notesStore: notesStore, todoStore: todoStore, registry: registry)
    }

    private func cleanUp(_ h: Harness) {
        try? FileManager.default.removeItem(at: h.root)
        UserDefaults(suiteName: h.suite)?.removePersistentDomain(forName: h.suite)
    }

    private func call(_ name: String, _ args: [String: Any], id: String = UUID().uuidString) throws -> AssistantToolCall {
        AssistantToolCall(id: id, name: name, argumentsJSON: String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self))
    }

    // MARK: - Prompt

    func testInstructionsAreStableAndContextCarriesTheClock() {
        // No clock or roster in the instructions, so a local model can keep them cached across turns.
        let compact = AssistantPromptBuilder.instructions(for: .compact)
        XCTAssertEqual(compact, AssistantPromptBuilder.instructions(for: .compact))
        XCTAssertFalse(compact.contains("Current local time"))
        XCTAssertTrue(compact.contains("talking to the user as \"you\""), "The persona talks with the user, not about them")
        XCTAssertLessThan(compact.count, 900, "A small model's brief stays short: longer briefs made it skip tools")

        let now = Date(timeIntervalSince1970: 1_765_530_000)
        let entity = AssistantEntity(kind: .project, name: "Acme Launch", createdAt: now, updatedAt: now)
        let context = AssistantPromptBuilder.turnContext(entities: [entity], now: now, timeZone: TimeZone(identifier: "Europe/Istanbul")!, profile: .compact)
        XCTAssertTrue(context.hasPrefix("<context>"))
        XCTAssertTrue(context.contains("+03:00"))
        XCTAssertTrue(context.contains("Acme Launch (project)"))

        let message = AssistantPromptBuilder.composeUserMessage(context: context, userText: "what's next?", attachments: [])
        XCTAssertTrue(message.hasPrefix("<context>"))
        XCTAssertTrue(message.hasSuffix("what's next?"), "The user's words come last, where small models attend most")
    }

    func testSanitizerRemovesInternalsButKeepsTheReply() {
        let leaked = """
        I've staged a proposal to mark your to-do as complete.

        Batch ID: CE5ACFC8-AD0E-4A25-A573-CCC47F8C68C4
        Status: pending_approval
        """
        XCTAssertEqual(AssistantReplySanitizer.clean(leaked), "I've staged a proposal to mark your to-do as complete.")
        XCTAssertEqual(
            AssistantReplySanitizer.clean("Done (id: 3F2504E0-4F89-11D3-9A0C-0305E82C3301).<tool_call>{}</tool_call>"),
            "Done."
        )
        let ordinary = "Status: the launch is on track for Friday."
        XCTAssertEqual(AssistantReplySanitizer.clean(ordinary), ordinary, "Ordinary status talk stays")
    }

    // MARK: - Session Continuity

    func testSessionContinuesOnlyForTheSameConversation() {
        XCTAssertTrue(LocalMLXAssistantProvider.continues(sessionTurns: [], history: []))
        XCTAssertTrue(LocalMLXAssistantProvider.continues(sessionTurns: ["a", "b", "c"], history: ["b", "c"]), "Sliding window")
        XCTAssertFalse(LocalMLXAssistantProvider.continues(sessionTurns: ["a", "b"], history: []), "New conversation")
        XCTAssertFalse(LocalMLXAssistantProvider.continues(sessionTurns: ["a", "b"], history: ["a"]), "A retried turn was removed")
        XCTAssertFalse(LocalMLXAssistantProvider.continues(sessionTurns: ["x"], history: ["a", "x"]))
    }

    func testModelProfilesTurnThinkingOffAndFollowPublishedSampling() {
        for option in LocalMLXModelOption.allCases {
            XCTAssertEqual(option.generation.templateContext["enable_thinking"], false)
            XCTAssertGreaterThan(option.generation.contextBudget, 2_000)
        }
        XCTAssertEqual(LocalMLXModelOption.qwen35_2B.generation.topK, 20)
        XCTAssertEqual(LocalMLXModelOption.qwen25_1_5B.generation.repetitionPenalty, 1.05)
        XCTAssertEqual(LocalMLXModelOption.recommended, .qwen35_2B)
    }

    // MARK: - Compact Tools

    func testCompactToolsAreFewAndShort() throws {
        let h = try makeHarness(now: Date())
        defer { cleanUp(h) }
        let tools = h.registry.toolDefinitions(profile: .compact, includeLocalWebSearch: false)
        XCTAssertLessThanOrEqual(tools.count, 12)
        XCTAssertFalse(tools.contains { $0.name == "stage_proposals" })
        for tool in tools {
            XCTAssertLessThanOrEqual(tool.description.count, 140, "\(tool.name)'s description should be one short line")
        }
    }

    func testRemindStagesACardAndAnswersInASentence() async throws {
        let now = Date(timeIntervalSince1970: 1_765_530_000)
        let h = try makeHarness(now: now)
        defer { cleanUp(h) }
        let when = ISO8601DateFormatter().string(from: now.addingTimeInterval(3_600))
        let result = await h.registry.execute(try call("remind", ["what": "Call mom", "when": when]), turnID: "turn-1", rawUserInput: "remind me")

        guard case .proposalBatch(_, let batchID)? = result.emittedBlocks.first else {
            return XCTFail("Expected an approval card, got: \(result.outputJSON)")
        }
        XCTAssertTrue(result.outputJSON.contains("tap approve"))
        XCTAssertTrue(result.outputJSON.contains("Call mom"))
        XCTAssertFalse(result.outputJSON.contains(batchID), "No IDs for the model to echo")
        let staged = try await h.store.proposals(inBatch: batchID)
        XCTAssertEqual(staged.first?.actionType, .createReminder)
        XCTAssertEqual(staged.first?.payload.dueAt?.timeIntervalSince1970 ?? 0, now.addingTimeInterval(3_600).timeIntervalSince1970, accuracy: 1)
    }

    func testChangesInOneTurnShareOneCard() async throws {
        let h = try makeHarness(now: Date())
        defer { cleanUp(h) }
        let first = await h.registry.execute(try call("add_todo", ["task": "Buy milk"]), turnID: "turn-1", rawUserInput: "")
        let second = await h.registry.execute(try call("remember", ["fact": "Prefers oat milk"]), turnID: "turn-1", rawUserInput: "")
        guard case .proposalBatch(_, let a)? = first.emittedBlocks.first,
              case .proposalBatch(_, let b)? = second.emittedBlocks.first else {
            return XCTFail("Expected two staged changes")
        }
        XCTAssertEqual(a, b)
        let staged = try await h.store.proposals(inBatch: a)
        XCTAssertEqual(staged.count, 2)

        let nextTurn = await h.registry.execute(try call("add_todo", ["task": "Water plants"]), turnID: "turn-2", rawUserInput: "")
        guard case .proposalBatch(_, let c)? = nextTurn.emittedBlocks.first else { return XCTFail() }
        XCTAssertNotEqual(a, c)
    }

    func testCompleteTodoMissListsWhatExists() async throws {
        let h = try makeHarness(now: Date())
        defer { cleanUp(h) }
        _ = h.todoStore.addItem("Pay the invoice", to: h.todoStore.addList("Tasks"))
        let result = await h.registry.execute(try call("complete_todo", ["task": "Book flights"]), turnID: "t", rawUserInput: "")
        XCTAssertTrue(result.emittedBlocks.isEmpty)
        XCTAssertTrue(result.outputJSON.contains("Pay the invoice"))
        XCTAssertTrue(result.outputJSON.contains("ask the user which one"))
    }

    func testListAnswersInPlainLinesWithoutIDs() async throws {
        let h = try makeHarness(now: Date())
        defer { cleanUp(h) }
        let list = h.todoStore.addList("Tasks")
        let itemID = try XCTUnwrap(h.todoStore.addItem("Send Slack message to Miguel", to: list))
        let result = await h.registry.execute(try call("list", ["kind": "todos"]), turnID: nil, rawUserInput: "")
        XCTAssertTrue(result.outputJSON.contains("1. Send Slack message to Miguel"))
        XCTAssertFalse(result.outputJSON.contains(itemID.uuidString))
    }

    func testRemindAcceptsSpokenTimesAndAsksForMissingOnes() async throws {
        let h = try makeHarness(now: Date())
        defer { cleanUp(h) }
        let spoken = await h.registry.execute(try call("remind", ["what": "Stretch", "when": "tomorrow at 4pm"]), turnID: "t1", rawUserInput: "")
        XCTAssertFalse(spoken.emittedBlocks.isEmpty, "Natural language times are understood: \(spoken.outputJSON)")

        let missing = await h.registry.execute(try call("remind", ["what": "Stretch", "when": "sometime"]), turnID: "t2", rawUserInput: "")
        XCTAssertTrue(missing.emittedBlocks.isEmpty)
        XCTAssertTrue(missing.outputJSON.contains("ask them"))
    }

    func testReminderTitlesLoseTheSpokenTime() {
        XCTAssertEqual(AssistantToolRegistry.strippingSpokenTime("Call mom tomorrow at 6pm"), "Call mom")
        XCTAssertEqual(AssistantToolRegistry.strippingSpokenTime("Stretch"), "Stretch")
        XCTAssertEqual(AssistantToolRegistry.strippingSpokenTime("Water the plants every Sunday at 10am"), "Water the plants")
        XCTAssertEqual(AssistantToolRegistry.spokenRecurrence(in: "remind me to water the plants every sunday at 10am"), "weekly")
        XCTAssertEqual(AssistantToolRegistry.spokenRecurrence(in: "stretch every morning"), "daily")
        XCTAssertNil(AssistantToolRegistry.spokenRecurrence(in: "call mom tomorrow at 6"))
        XCTAssertEqual(AssistantToolRegistry.cleanTodoTitle("Oat milk to list"), "Oat milk")
        XCTAssertEqual(AssistantToolRegistry.cleanTodoTitle("add buy bread to my to-do list"), "Buy bread")
        XCTAssertEqual(AssistantToolRegistry.cleanTodoTitle("Book dentist"), "Book dentist")
        XCTAssertTrue(AssistantToolRegistry.mentionsRepetition("remind me every morning"))
        XCTAssertFalse(AssistantToolRegistry.mentionsRepetition("remind me tomorrow at 6"))
    }

    func testQwen35TemplateKeepsHistoryTurnsAsGenerated() {
        let template = """
        {%- if loop.index0 > ns.last_query_index %}
            {{- '<|im_start|>' + message.role + '\\n<think>\\n' + reasoning_content + '\\n</think>\\n\\n' + content }}
        {%- else %}
        """
        let patched = LocalMLXAssistantProvider.preservingThinking(template)
        XCTAssertNotNil(patched)
        XCTAssertTrue(patched?.contains("{%- if true %}") == true)
        XCTAssertNil(LocalMLXAssistantProvider.preservingThinking(patched ?? ""), "Patching is idempotent")
        XCTAssertNil(LocalMLXAssistantProvider.preservingThinking("{{ messages }}"), "Other templates are left alone")
    }

    func testUnbackedRepliesGetANudge() {
        let tools = AssistantToolRegistry.compactToolNames
        XCTAssertEqual(
            LocalMLXAssistantProvider.unbackedReplyNudge(userText: "mark the slack one done", reply: "Got it! I'll mark the Slack task as done for you.", toolNames: tools),
            "Please use complete_todo to do that."
        )
        XCTAssertEqual(
            LocalMLXAssistantProvider.unbackedReplyNudge(userText: "how's my battery?", reply: "Your battery is at 80%, all good.", toolNames: tools),
            "Please use mac_status to check."
        )
        XCTAssertNil(LocalMLXAssistantProvider.unbackedReplyNudge(userText: "hey!", reply: "Hey! What can I do for you?", toolNames: tools))
        XCTAssertEqual(
            LocalMLXAssistantProvider.unbackedReplyNudge(userText: "mark as done numbers four, five and six", reply: "I can mark those as done now:\n4. Send message", toolNames: tools),
            "Please use complete_todo to do that."
        )
        XCTAssertEqual(
            LocalMLXAssistantProvider.unbackedReplyNudge(userText: "mark the slack one done", reply: "You have a task to message Miguel on Slack.", toolNames: tools, calledTools: ["find"]),
            "Please use complete_todo to do that.",
            "Looked it up but never made the change"
        )
        XCTAssertNil(LocalMLXAssistantProvider.unbackedReplyNudge(userText: "mark the slack one done", reply: "Ready to check off.", toolNames: tools, calledTools: ["find", "complete_todo"]))
        XCTAssertNil(LocalMLXAssistantProvider.unbackedReplyNudge(userText: "what's the capital of France?", reply: "Paris.", toolNames: tools))
        XCTAssertNil(
            LocalMLXAssistantProvider.unbackedReplyNudge(userText: "add something to my list", reply: "Sure, what should I add?", toolNames: tools),
            "A clarifying question is fine"
        )
    }

    func testSanitizerDropsTackedOnOffers() {
        XCTAssertEqual(
            AssistantReplySanitizer.clean("Your battery is at 76%. Is there anything else I can help you with today?"),
            "Your battery is at 76%."
        )
        XCTAssertEqual(AssistantReplySanitizer.clean("Anything else?"), "Anything else?", "Never empties a reply")
        XCTAssertEqual(AssistantReplySanitizer.clean("Your battery is at 76%. Let me know if you need anything else! 😊"), "Your battery is at 76%.")
    }

    func testRepetitionLoopsAreCut() {
        let looping = (1...4).map { _ in "Your notes include:\n- Note about the meeting with Jane\n- Note about the project" }.joined(separator: "\n\n")
        XCTAssertTrue(LocalMLXAssistantProvider.isRepeating(looping))
        XCTAssertEqual(LocalMLXAssistantProvider.cuttingRepetition(looping), "Your notes include:\n- Note about the meeting with Jane\n- Note about the project")
        XCTAssertFalse(LocalMLXAssistantProvider.isRepeating("- Buy milk\n- Buy bread\n- Call mom"))
    }

    func testMyDayKnowsWhatIsStillWaitingForApproval() async throws {
        let h = try makeHarness(now: Date())
        defer { cleanUp(h) }
        _ = h.todoStore.addItem("Send Slack message to Miguel", to: h.todoStore.addList("Tasks"))
        _ = await h.registry.execute(try call("complete_todo", ["task": "slack"]), turnID: "t1", rawUserInput: "mark the slack one done")
        let day = await h.registry.execute(try call("get_my_day", [:]), turnID: "t2", rawUserInput: "what's my day like?")
        XCTAssertTrue(day.outputJSON.contains("not done yet: Complete To-do “Send Slack message to Miguel”"), day.outputJSON)
        XCTAssertFalse(day.emittedBlocks.isEmpty)
    }

    // MARK: - Numbered References & Duplicates

    func testListPositionsReadNumbersButNotTitles() {
        XCTAssertEqual(AssistantToolRegistry.listPositions(in: "4"), [4])
        XCTAssertEqual(AssistantToolRegistry.listPositions(in: "numbers four, five and six"), [4, 5, 6])
        XCTAssertEqual(AssistantToolRegistry.listPositions(in: "4-6"), [4, 5, 6])
        XCTAssertEqual(AssistantToolRegistry.listPositions(in: "the 2nd"), [2])
        XCTAssertNil(AssistantToolRegistry.listPositions(in: "the slack one"))
        XCTAssertNil(AssistantToolRegistry.listPositions(in: "Send message to Slack channel"))
        XCTAssertEqual(AssistantToolRegistry.spokenPositions(in: "Okay, it seems you can mark as done numbers four, five and six."), [4, 5, 6])
    }

    func testCheckingOffByNumberStagesWhatTheUserSaw() async throws {
        let h = try makeHarness(now: Date())
        defer { cleanUp(h) }
        let work = h.todoStore.addList("Zodex")
        let miguel = h.todoStore.addList("Miguel")
        _ = h.todoStore.addItem("fix slowness of branch retrieval", to: work)
        let a = try XCTUnwrap(h.todoStore.addItem("Send message to Slack channel in LM studio", to: miguel))
        let b = try XCTUnwrap(h.todoStore.addItem("Send message to Slack's channel in LM studio", to: miguel))
        let c = try XCTUnwrap(h.todoStore.addItem("Send message to Slack channel in LM studio", to: miguel))

        let listed = await h.registry.execute(try call("list", ["kind": "todos"]), turnID: "t1", rawUserInput: "list my to-dos")
        XCTAssertTrue(listed.outputJSON.contains("2. Send message to Slack channel in LM studio — Miguel list"), listed.outputJSON)

        let result = await h.registry.execute(try call("complete_todo", ["task": "2, 3 and 4"]), turnID: "t2", rawUserInput: "mark 2, 3 and 4 done")
        guard case .proposalBatch(_, let batchID)? = result.emittedBlocks.first else { return XCTFail(result.outputJSON) }
        let staged = try await h.store.proposals(inBatch: batchID)
        XCTAssertEqual(Set(staged.compactMap(\.payload.targetTodoID)), Set([a, b, c].map(\.uuidString)))
        XCTAssertTrue(result.outputJSON.contains("those 3"))
    }

    func testIdenticalToDosResolveOneAfterAnother() async throws {
        let h = try makeHarness(now: Date())
        defer { cleanUp(h) }
        let list = h.todoStore.addList("Miguel")
        let first = try XCTUnwrap(h.todoStore.addItem("Send message to Slack channel", to: list))
        let second = try XCTUnwrap(h.todoStore.addItem("Send message to Slack channel", to: list))
        // The model copies the list label from the listing; both copies still get checked off.
        for _ in 0..<2 {
            _ = await h.registry.execute(try call("complete_todo", ["task": "Send message to Slack channel (Miguel)"]), turnID: "t", rawUserInput: "mark both done")
        }
        let pending = try await h.store.listPendingProposals()
        XCTAssertEqual(Set(pending.compactMap(\.payload.targetTodoID)), Set([first, second].map(\.uuidString)))
    }

    func testAnnouncedButUntakenStepsGetAGoAhead() {
        XCTAssertEqual(LocalMLXAssistantProvider.continuationNudge(reply: "Hmm, there seems to be some confusion with the exact titles. Let me check again to see what's available now."), "Go ahead.")
        XCTAssertNil(LocalMLXAssistantProvider.continuationNudge(reply: "Ready to check off those 3. Just tap approve."))
        XCTAssertNil(LocalMLXAssistantProvider.continuationNudge(reply: "Should I check your notes too?"))
    }

    func testConfirmationsStayTrueAfterStaging() {
        let ready = "Ready to check off those 3. Just tap approve."
        XCTAssertEqual(LocalMLXAssistantProvider.correctedConfirmation(reply: "Done! The three messages have been completed.", confirmations: [ready]), ready)
        XCTAssertEqual(LocalMLXAssistantProvider.correctedConfirmation(reply: "Just need the user's approval for each one.", confirmations: [ready]), ready)
        XCTAssertEqual(LocalMLXAssistantProvider.correctedConfirmation(reply: "Okay, I'll show you your to-dos now.", confirmations: [ready]), ready)
        XCTAssertNil(LocalMLXAssistantProvider.correctedConfirmation(reply: "You're ready to check off those three. Just tap approve.", confirmations: [ready]))
        XCTAssertNil(LocalMLXAssistantProvider.correctedConfirmation(reply: "Done!", confirmations: []), "Nothing staged, nothing to correct")
        XCTAssertEqual(AssistantReplySanitizer.clean("Ready to approve. Anything else on your day?"), "Ready to approve.")
    }
}
