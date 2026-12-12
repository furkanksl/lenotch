import AppKit
import Foundation
import IslandCore
import SwiftUI
import XCTest
@testable import Lenotch

/// Offline mock provider that exercises tool calling and proposal staging end-to-end through `AssistantCoordinator`.
private struct MockAssistantProvider: AssistantModelProvider {
    let id = "mock"
    let modelID = "mock-1"
    let supportsVision = true
    let supportsHostedWebSearch = true

    func runTurn(
        systemPrompt: String,
        messages: [AssistantMessage],
        tools: [AssistantToolDefinition],
        attachments: [AssistantAttachment],
        executeTool: @escaping @Sendable (AssistantToolCall) async -> AssistantToolExecutionResult,
        onEvent: @escaping @MainActor @Sendable (AssistantStreamEvent) -> Void
    ) async throws -> AssistantTurnOutput {
        let stageArgs = """
        {
          "batch_summary": "Quick follow-up",
          "proposals": [
            {
              "action_type": "create_todo",
              "title": "Send Q3 deck to Alex",
              "todo_list": "Tasks",
              "linked_entities": ["Q3 Planning"]
            }
          ]
        }
        """
        let call = AssistantToolCall(id: "mock-call-1", name: "stage_proposals", argumentsJSON: stageArgs)
        await onEvent(.toolStarted(name: call.name, label: "Staging proposals…"))
        let res = await executeTool(call)
        await onEvent(.toolFinished(name: call.name, summary: res.summary))
        for block in res.emittedBlocks {
            await onEvent(.uiBlock(block))
        }
        let source = AssistantWebSource(title: "Swift.org", url: URL(string: "https://swift.org")!)
        await onEvent(.webSources([source]))
        await onEvent(.textDelta("Staged a to-do for Q3 Planning."))
        return AssistantTurnOutput(
            text: "Staged a to-do for Q3 Planning.",
            uiBlocks: res.emittedBlocks,
            webSources: [source],
            toolSteps: [res.summary],
            modelID: modelID,
            providerID: id
        )
    }
}

@MainActor
final class AssistantPresentationTests: XCTestCase {
    private let player = CardSize(width: 372, height: 148, radius: 34)

    private func makeCoordinator(suite: String) throws -> AssistantCoordinator {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let prefs = AssistantPreferences(defaults: defaults)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lenotch-assistant-ui-\(UUID().uuidString)", isDirectory: true)
        return AssistantCoordinator(
            notesStore: NotesStore(storageURL: nil),
            todoStore: TodoStore(storageURL: nil),
            preferences: prefs,
            fileStore: AssistantFileStore(rootURL: root),
            inMemory: true
        )
    }

    func testDirectorCardGeometryHoldOpenAndReminderActivityWiring() throws {
        let suite = "lenotch.test.assistant.director.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let coordinator = try makeCoordinator(suite: suite)
        defer { coordinator.stop() }
        let director = IslandDirector(assistant: coordinator)

        director.showTool(.assistant)
        XCTAssertEqual(director.tray.page, .assistant)
        XCTAssertTrue(director.groups.tray)
        XCTAssertEqual(director.presentationCard(player: player), CardSize(width: 520, height: 364, radius: 36))

        // Draft text holds the card open when pointer leaves.
        coordinator.draftText = "Remember to renew passport"
        XCTAssertTrue(coordinator.holdsCardOpen)
        director.pointerMoved(hit: .card, corridor: false, buttonDown: false)
        director.pointerMoved(hit: nil, corridor: false, buttonDown: false)
        XCTAssertTrue(director.groups.tray, "Assistant card stays open while user has an active draft")

        // Presenting a due reminder displays ActivityID.assistantReminder with 420×184 geometry.
        let rem = AssistantReminder(title: "Call dentist", notes: "Confirm 3 PM slot", dueAt: Date())
        director.presentAssistantReminder(rem)
        let activeInstance = try XCTUnwrap(director.island.activity)
        XCTAssertEqual(activeInstance.id, .assistantReminder)
        XCTAssertEqual(director.assistantReminder(for: activeInstance)?.id, rem.id)
        XCTAssertEqual(director.presentationCard(player: player), CardSize(width: 420, height: 184, radius: 36))

        director.dismissAssistantReminder(id: rem.id)
        XCTAssertNil(director.island.activity)
    }

    func testCoordinatorEndToEndTurnStagesProposalsApprovesAndUndoes() async throws {
        let suite = "lenotch.test.assistant.e2e.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let coordinator = try makeCoordinator(suite: suite)
        defer { coordinator.stop() }
        coordinator.providerOverride = { MockAssistantProvider() }

        await coordinator.runTurn(userText: "Remind me to send Q3 deck to Alex")
        XCTAssertFalse(coordinator.isStreaming)
        XCTAssertNil(coordinator.errorMessage)
        XCTAssertEqual(coordinator.turns.count, 1)
        XCTAssertEqual(coordinator.turns[0].responseText, "Staged a to-do for Q3 Planning.")
        XCTAssertEqual(coordinator.pendingProposalCount, 1)

        guard let batchID = coordinator.proposalsByBatch.keys.first else {
            return XCTFail("Expected staged proposal batch in coordinator")
        }
        coordinator.approveAllInBatch(batchID)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(coordinator.pendingProposalCount, 0)
        XCTAssertNotNil(coordinator.undoRecord)

        coordinator.undoLastCommit()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(coordinator.undoRecord)
        XCTAssertEqual(coordinator.pendingProposalCount, 1)
    }

    func testAssistantCardAndReminderActivityRenderCrisplyAcrossAllTabs() async throws {
        let suite = "lenotch.test.assistant.render.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let coordinator = try makeCoordinator(suite: suite)
        defer { coordinator.stop() }
        let director = IslandDirector(assistant: coordinator)
        coordinator.providerOverride = { MockAssistantProvider() }

        // Seed realistic state across all 4 tabs.
        let project = try await coordinator.store.upsertEntity(
            AssistantEntity(kind: .project, name: "LeNotch", summary: "Personal assistant inside the notch")
        )
        _ = try await coordinator.store.saveMemory(
            AssistantMemory(kind: .decision, title: "Voice first", content: "No TTS; voice-in and visual-out only."),
            linkedEntityIDs: [project.id]
        )
        _ = try await coordinator.store.saveReminder(
            AssistantReminder(title: "Review PRs", notes: "Check CI", dueAt: Date().addingTimeInterval(1800)),
            linkedEntityIDs: [project.id]
        )
        await coordinator.runTurn(userText: "Add Q3 deck task")
        await coordinator.reloadAll()

        // Render every AssistantTab inside the exact 520 × 364 notch card geometry. A real hosting view is
        // used because ImageRenderer can't draw AppKit-backed pieces (scroll views, text fields), which hold
        // the answer and every panel's content.
        func render(_ label: String) throws -> CGImage {
            let view = AssistantPage(tray: director.tray, director: director, coordinator: coordinator)
                .padding(20)
                .frame(width: 520, height: 364)
                .background(.black)
                .environment(\.islandMotion, IslandMotion(reduce: true, stills: true))
            let host = NSHostingView(rootView: view)
            host.frame = CGRect(x: 0, y: 0, width: 520, height: 364)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            // ARC owns the window; AppKit's release-on-close would free it a second time.
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer {
                window.contentView = nil
                window.close()
            }
            for _ in 0..<4 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 1040, pixelsHigh: 728, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32
            ), "\(label) failed to allocate")
            rep.size = host.bounds.size
            host.cacheDisplay(in: host.bounds, to: rep)
            return try XCTUnwrap(rep.cgImage, "\(label) failed to render")
        }

        for tab in AssistantTab.allCases {
            coordinator.activeTab = tab
            let image = try render("Tab \(tab.rawValue)")
            XCTAssertEqual(image.width, 1040)
            XCTAssertEqual(image.height, 728)
            XCTAssertGreaterThan(nonBlackPixelCount(in: image), 2000, "Tab \(tab.rawValue) rendered blank")
        }

        // The centered voice stage: idle, then listening with live words under the orb.
        coordinator.activeTab = .talk
        coordinator.startNewConversation()
        XCTAssertGreaterThan(nonBlackPixelCount(in: try render("Idle stage")), 2000, "Idle stage rendered blank")
        coordinator.speech.stagePreview(.listening, transcript: "remind me to call the dentist", level: 0.6)
        XCTAssertGreaterThan(nonBlackPixelCount(in: try render("Listening stage")), 2000, "Listening stage rendered blank")
        coordinator.speech.stagePreview(.idle)

        // Render AssistantReminderActivityCard in normal and privacy-presenting modes at 420 × 184.
        let rem = AssistantReminder(title: "Team Standup", notes: "Share demo link", dueAt: Date(), recurrence: .weekdays)
        for presenting in [false, true] {
            let card = AssistantReminderActivityCard(
                reminder: rem,
                linkedEntityNames: ["LeNotch"],
                onDone: {},
                onSnooze15m: {},
                onSnooze1h: {},
                onOpenInAssistant: {}
            )
            .padding(20)
            .frame(width: 420, height: 184)
            .background(.black)
            .environment(\.presenting, presenting)
            let renderer = ImageRenderer(content: card)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(image.width, 840)
            XCTAssertEqual(image.height, 368)
            XCTAssertGreaterThan(nonBlackPixelCount(in: image), 1000)
        }
    }

    private func nonBlackPixelCount(in image: CGImage) -> Int {
        guard let data = image.dataProvider?.data, let ptr = CFDataGetBytePtr(data) else { return 0 }
        let length = CFDataGetLength(data)
        let bpp = max(1, image.bitsPerPixel / 8)
        var count = 0
        var offset = 0
        while offset + 2 < length {
            if ptr[offset] > 18 || ptr[offset + 1] > 18 || ptr[offset + 2] > 18 {
                count += 1
            }
            offset += bpp * 4
        }
        return count
    }
}
