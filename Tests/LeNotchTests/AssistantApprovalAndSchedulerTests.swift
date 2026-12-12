import Foundation
import XCTest
@testable import Lenotch

@MainActor
final class AssistantApprovalAndSchedulerTests: XCTestCase {
    private func makeHarness(
        clock: @escaping @MainActor () -> Date
    ) throws -> (
        root: URL,
        suite: String,
        prefs: AssistantPreferences,
        fileStore: AssistantFileStore,
        store: AssistantGraphStore,
        notesStore: NotesStore,
        todoStore: TodoStore,
        scheduler: AssistantScheduler,
        commitEngine: AssistantCommitEngine,
        registry: AssistantToolRegistry
    ) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lenotch-assistant-approval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "lenotch.test.assistant.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let prefs = AssistantPreferences(defaults: defaults)
        let fileStore = AssistantFileStore(rootURL: root)
        let db = try AssistantDatabase(inMemory: true)
        let store = AssistantGraphStore(database: db, fileStore: fileStore)
        let notesStore = NotesStore(storageURL: root.appendingPathComponent("notes.json"))
        let todoStore = TodoStore(storageURL: root.appendingPathComponent("todos.json"))
        let scheduler = AssistantScheduler(store: store, preferences: prefs, now: clock, calendar: Calendar(identifier: .gregorian))
        let commitEngine = AssistantCommitEngine(store: store, notesStore: notesStore, todoStore: todoStore, scheduler: scheduler, now: clock)
        let registry = AssistantToolRegistry(environment: .init(
            store: store,
            notesStore: notesStore,
            todoStore: todoStore,
            preferences: prefs,
            agendaProvider: { [] },
            clipboardProvider: { [] },
            systemStatusProvider: { "Battery 95%" },
            startTimer: { _ in },
            captureContext: { _ in .unavailable("test") },
            now: clock
        ))
        return (root, suite, prefs, fileStore, store, notesStore, todoStore, scheduler, commitEngine, registry)
    }

    // MARK: - Staged Proposals -> Approve All -> Full Undo Rollback

    func testThoughtDumpProposalsHaveZeroSideEffectsUntilApprovedAndFullUndoRollback() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_750_000_000)
        let h = try makeHarness(clock: { fixedNow })
        defer {
            h.scheduler.stop()
            try? FileManager.default.removeItem(at: h.root)
            UserDefaults(suiteName: h.suite)?.removePersistentDomain(forName: h.suite)
        }

        let dueISO = ISO8601DateFormatter().string(from: fixedNow.addingTimeInterval(7200))
        let stageArgs: [String: Any] = [
            "batch_summary": "Acme Launch capture",
            "proposals": [
                [
                    "action_type": "create_reminder",
                    "title": "Follow up with Maya on pricing",
                    "body": "Confirm annual discount tier",
                    "due_at_iso": dueISO,
                    "linked_entities": ["Acme Launch"],
                ],
                [
                    "action_type": "save_memory",
                    "title": "Pricing constraint",
                    "body": "Enterprise tier starts at $49/seat.",
                    "memory_kind": "decision",
                    "importance": 2,
                    "linked_entities": ["Acme Launch"],
                ],
                [
                    "action_type": "create_note",
                    "title": "Acme Launch Notes",
                    "body": "Rollout checklist and launch copy.",
                    "linked_entities": ["Acme Launch"],
                ],
                [
                    "action_type": "create_todo",
                    "title": "Publish Acme launch blog post",
                    "todo_list": "Tasks",
                    "linked_entities": ["Acme Launch"],
                ],
                [
                    "action_type": "save_artifact_file",
                    "title": "Launch brief doc",
                    "file_path": "research/acme-launch.md",
                    "body": "# Acme Launch\nReady to ship.",
                    "linked_entities": ["Acme Launch"],
                ],
            ],
        ]
        let argsData = try JSONSerialization.data(withJSONObject: stageArgs)
        let call = AssistantToolCall(
            id: "call-stage-1",
            name: "stage_proposals",
            argumentsJSON: String(decoding: argsData, as: UTF8.self)
        )

        let result = await h.registry.execute(call, turnID: nil, rawUserInput: "Thought dump about Acme Launch")
        XCTAssertEqual(result.emittedBlocks.count, 1)
        guard case .proposalBatch(_, let batchID)? = result.emittedBlocks.first else {
            return XCTFail("Expected a .proposalBatch UI block")
        }

        // CRITICAL INVARIANT: ZERO side effects while proposals are pending!
        let pendingBefore = try await h.store.pendingProposalCount()
        XCTAssertEqual(pendingBefore, 5)
        XCTAssertTrue(h.notesStore.notes.isEmpty, "Pending note proposal must not mutate NotesStore")
        XCTAssertTrue(h.todoStore.lists.flatMap(\.items).isEmpty, "Pending to-do proposal must not mutate TodoStore")
        let memoriesBefore = try await h.store.listMemories()
        let remindersBefore = try await h.store.listReminders()
        let entitiesBefore = try await h.store.listEntities()
        XCTAssertTrue(memoriesBefore.isEmpty)
        XCTAssertTrue(remindersBefore.isEmpty)
        XCTAssertTrue(entitiesBefore.isEmpty)
        XCTAssertTrue(h.fileStore.listArtifacts().isEmpty)

        // Test inline edit + dismissing one item before Approve All on the rest.
        var staged = try await h.store.proposals(inBatch: batchID)
        XCTAssertEqual(staged.count, 5)
        staged[0].title = "Follow up with Maya (revised)"
        staged[0].payload.title = "Follow up with Maya (revised)"
        try await h.store.updateProposal(staged[0])

        let dismissedID = staged[3].id
        await h.commitEngine.dismiss(proposalIDs: [dismissedID])
        let dismissedCheck = try await h.store.proposal(id: dismissedID)
        XCTAssertEqual(dismissedCheck?.status, .dismissed)

        // Approve the remaining 4 items atomically (reminder, memory, note, artifact file).
        let toApprove = [staged[0].id, staged[1].id, staged[2].id, staged[4].id]
        let outcome = await h.commitEngine.approve(proposalIDs: toApprove)
        XCTAssertEqual(outcome.committedCount, 4)
        XCTAssertEqual(outcome.failedCount, 0)
        let undoRecord = try XCTUnwrap(outcome.undoRecord)

        // Verify all 4 items + auto-created linked entity were committed cleanly.
        let entities = try await h.store.listEntities()
        XCTAssertEqual(entities.map(\.name), ["Acme Launch"])
        let reminders = try await h.store.listReminders()
        XCTAssertEqual(reminders.map(\.title), ["Follow up with Maya (revised)"])
        let memories = try await h.store.listMemories()
        XCTAssertEqual(memories.map(\.title), ["Pricing constraint"])
        XCTAssertEqual(h.notesStore.notes.map(\.title), ["Acme Launch Notes"])
        XCTAssertEqual(try h.fileStore.readArtifact(relativePath: "research/acme-launch.md"), "# Acme Launch\nReady to ship.")
        XCTAssertTrue(h.todoStore.lists.flatMap(\.items).isEmpty, "Dismissed to-do must not be committed")
        let pendingAfterApprove = try await h.store.pendingProposalCount()
        XCTAssertEqual(pendingAfterApprove, 0)

        // Undo rolls back EVERYTHING cleanly and restores proposals back to `.pending`.
        await h.commitEngine.undo(undoRecord)
        let entitiesAfterUndo = try await h.store.listEntities()
        let remindersAfterUndo = try await h.store.listReminders()
        let memoriesAfterUndo = try await h.store.listMemories()
        XCTAssertTrue(entitiesAfterUndo.isEmpty, "Undo must remove auto-created entity")
        XCTAssertTrue(remindersAfterUndo.isEmpty, "Undo must remove committed reminder")
        XCTAssertTrue(memoriesAfterUndo.isEmpty, "Undo must remove committed memory")
        XCTAssertTrue(h.notesStore.notes.isEmpty, "Undo must remove committed note")
        XCTAssertTrue(h.fileStore.listArtifacts().isEmpty, "Undo must remove committed artifact file")
        let pendingAfterUndo = try await h.store.pendingProposalCount()
        XCTAssertEqual(pendingAfterUndo, 4, "Rolled-back proposals return to pending")
    }

    // MARK: - Deterministic Scheduler (Firing, Snooze, Recurrence, Lock Deferral & Morning Brief)

    func testSchedulerFiresSnoozesRecursAndDefersWhileLocked() async throws {
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        // Friday, 2026-06-05 08:30:00 UTC
        var currentTime = utcCal.date(from: DateComponents(year: 2026, month: 6, day: 5, hour: 8, minute: 30))!
        var locked = false

        let h = try makeHarness(clock: { currentTime })
        defer {
            h.scheduler.stop()
            try? FileManager.default.removeItem(at: h.root)
            UserDefaults(suiteName: h.suite)?.removePersistentDomain(forName: h.suite)
        }

        let scheduler = AssistantScheduler(store: h.store, preferences: h.prefs, now: { currentTime }, calendar: utcCal)
        scheduler.isSystemLocked = { locked }
        var firedIDs: [String] = []
        scheduler.onReminderFired = { firedIDs.append($0.id) }

        let oneShotDue = currentTime.addingTimeInterval(1800) // 09:00 UTC
        let oneShot = AssistantReminder(
            id: "rem-oneshot",
            title: "Standup prep",
            dueAt: oneShotDue,
            createdAt: currentTime
        )
        _ = try await h.store.saveReminder(oneShot)

        // Not due yet at 08:30.
        await scheduler.checkAndReschedule()
        XCTAssertTrue(firedIDs.isEmpty)
        XCTAssertEqual(scheduler.nextDueReminder?.id, "rem-oneshot")

        // Advance past 09:00 while Mac is locked -> deferred!
        locked = true
        currentTime = oneShotDue.addingTimeInterval(60)
        await scheduler.checkAndReschedule()
        XCTAssertTrue(firedIDs.isEmpty, "Locked screen must defer firing")

        // Unlock -> immediate catch-up!
        locked = false
        await scheduler.checkAndReschedule()
        XCTAssertEqual(firedIDs, ["rem-oneshot"])
        let afterFire = try await h.store.reminder(id: "rem-oneshot")
        XCTAssertEqual(afterFire?.status, .fired)
        XCTAssertEqual(scheduler.dueCount, 1)

        // Snooze 15 minutes -> status becomes .snoozed, fires again at +15m.
        await scheduler.snooze(reminderID: "rem-oneshot", minutes: 15)
        let snoozed = try await h.store.reminder(id: "rem-oneshot")
        XCTAssertEqual(snoozed?.status, .snoozed)
        XCTAssertEqual(snoozed?.snoozedUntil, currentTime.addingTimeInterval(15 * 60))

        currentTime = currentTime.addingTimeInterval(16 * 60)
        await scheduler.checkAndReschedule()
        XCTAssertEqual(firedIDs, ["rem-oneshot", "rem-oneshot"])

        // Snooze until tomorrow 9 AM.
        await scheduler.snoozeUntilTomorrowMorning(reminderID: "rem-oneshot", hour: 9)
        let tomorrowSnoozed = try await h.store.reminder(id: "rem-oneshot")
        let comps = utcCal.dateComponents([.day, .hour, .minute], from: try XCTUnwrap(tomorrowSnoozed?.snoozedUntil))
        XCTAssertEqual(comps.day, 6)
        XCTAssertEqual(comps.hour, 9)
        XCTAssertEqual(comps.minute, 0)

        // Recurring weekday reminder completed on Friday rolls over to Monday!
        let weekdayRem = AssistantReminder(
            id: "rem-weekday",
            title: "Daily review",
            dueAt: utcCal.date(from: DateComponents(year: 2026, month: 6, day: 5, hour: 9, minute: 0))!,
            recurrence: .weekdays,
            createdAt: currentTime
        )
        _ = try await h.store.saveReminder(weekdayRem)
        await scheduler.complete(reminderID: "rem-weekday")
        let fetchedWeekday = try await h.store.reminder(id: "rem-weekday")
        let nextWeekday = try XCTUnwrap(fetchedWeekday)
        XCTAssertEqual(nextWeekday.status, .scheduled)
        let nextComps = utcCal.dateComponents([.year, .month, .day, .weekday, .hour], from: nextWeekday.dueAt)
        XCTAssertEqual(nextComps.day, 8, "Friday weekday recurrence must skip Saturday & Sunday to Monday June 8")
        XCTAssertEqual(nextComps.weekday, 2) // Monday
        XCTAssertEqual(nextComps.hour, 9)

        // Test interval, weekly, monthly recurrence calculators.
        let baseDate = utcCal.date(from: DateComponents(year: 2026, month: 6, day: 5, hour: 10, minute: 0))!
        let intervalNext = ReminderRecurrence.intervalMinutes(45).nextDate(from: baseDate, after: baseDate.addingTimeInterval(600), calendar: utcCal)
        XCTAssertEqual(intervalNext, baseDate.addingTimeInterval(45 * 60))
        let monthlyNext = ReminderRecurrence.monthly(day: 15).nextDate(from: baseDate, after: baseDate, calendar: utcCal)
        XCTAssertEqual(utcCal.dateComponents([.month, .day], from: monthlyNext), DateComponents(month: 7, day: 15))
    }

    func testDailyBriefDeliveryTimePreservesDefaultAndSavedPreferences() throws {
        let suite = "lenotch.test.assistant.brief-time.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let calendar = AssistantPreferences.dailyBriefTimeCalendar
        let initial = AssistantPreferences(defaults: defaults)
        XCTAssertEqual(calendar.dateComponents([.hour, .minute], from: initial.dailyBriefTime), DateComponents(hour: 9, minute: 0))

        defaults.set(6, forKey: AssistantPreferences.Key.dailyBriefHour)
        defaults.set(45, forKey: AssistantPreferences.Key.dailyBriefMinute)
        let preferences = AssistantPreferences(defaults: defaults)
        XCTAssertEqual(calendar.dateComponents([.hour, .minute], from: preferences.dailyBriefTime), DateComponents(hour: 6, minute: 45))

        var scheduleChanges: [DateComponents] = []
        preferences.onSchedulePreferenceChange = { [weak preferences] in
            guard let preferences else { return }
            scheduleChanges.append(DateComponents(hour: preferences.dailyBriefHour, minute: preferences.dailyBriefMinute))
        }
        preferences.dailyBriefTime = Date(timeIntervalSinceReferenceDate: 7 * 60)
        preferences.dailyBriefTime = Date(timeIntervalSinceReferenceDate: 7 * 60 + 15)
        XCTAssertEqual(scheduleChanges, [DateComponents(hour: 0, minute: 7)])

        let reloaded = AssistantPreferences(defaults: defaults)
        XCTAssertEqual(calendar.dateComponents([.hour, .minute], from: reloaded.dailyBriefTime), DateComponents(hour: 0, minute: 7))
    }

    func testScheduledDailyBriefSyncsFiresAndArchivesMarkdown() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        var currentTime = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 23, minute: 55)))

        let h = try makeHarness(clock: { currentTime })
        defer {
            h.scheduler.stop()
            try? FileManager.default.removeItem(at: h.root)
            UserDefaults(suiteName: h.suite)?.removePersistentDomain(forName: h.suite)
        }
        h.prefs.dailyBriefEnabled = true

        let scheduler = AssistantScheduler(store: h.store, preferences: h.prefs, now: { currentTime }, calendar: calendar)
        var briefFiredCount = 0
        var archivePath: String?
        scheduler.onScheduledBriefDue = { _ in
            briefFiredCount += 1
            let snap = try! await DailyBriefAggregator.build(
                store: h.store,
                agenda: [],
                notes: h.notesStore.notes,
                todoLists: h.todoStore.lists,
                now: currentTime,
                calendar: calendar
            )
            archivePath = try? h.fileStore.saveDailyBriefMarkdown(DailyBriefAggregator.renderMarkdown(snap), for: currentTime)
        }

        await scheduler.syncDailyBriefSchedule()
        h.prefs.dailyBriefTime = Date(timeIntervalSinceReferenceDate: 23 * 3600 + 59 * 60)
        await scheduler.syncDailyBriefSchedule()
        let fetchedBrief = try await h.store.reminder(id: AssistantScheduler.systemDailyBriefID)
        let scheduled = try XCTUnwrap(fetchedBrief)
        let due = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 23, minute: 59)))
        XCTAssertEqual(scheduled.kind, .scheduledBrief)
        XCTAssertEqual(scheduled.dueAt, due)

        currentTime = due.addingTimeInterval(-1)
        await scheduler.checkAndReschedule()
        XCTAssertEqual(briefFiredCount, 0)

        currentTime = due
        await scheduler.checkAndReschedule()
        XCTAssertEqual(briefFiredCount, 1)

        let fetchedNextDay = try await h.store.reminder(id: AssistantScheduler.systemDailyBriefID)
        let nextDay = try XCTUnwrap(fetchedNextDay)
        XCTAssertEqual(calendar.dateComponents([.day, .hour, .minute], from: nextDay.dueAt), DateComponents(day: 11, hour: 23, minute: 59))
        let archived = try h.fileStore.readArtifact(relativePath: XCTUnwrap(archivePath))
        XCTAssertTrue(archived.contains("# Daily Brief"))
    }

    // MARK: - Deterministic Daily Brief Aggregator

    func testDailyBriefAggregatorLinksEntitiesSeparatesOverdueAndRendersMarkdown() async throws {
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = utcCal.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 10, minute: 0))!
        let h = try makeHarness(clock: { now })
        defer {
            h.scheduler.stop()
            try? FileManager.default.removeItem(at: h.root)
            UserDefaults(suiteName: h.suite)?.removePersistentDomain(forName: h.suite)
        }

        let project = try await h.store.upsertEntity(AssistantEntity(
            kind: .project,
            name: "Phoenix",
            aliases: ["PHX"],
            summary: "Next-gen sync engine",
            createdAt: now
        ))
        _ = try await h.store.saveReminder(AssistantReminder(
            title: "Overdue invoice check",
            dueAt: now.addingTimeInterval(-3600),
            createdAt: now
        ))
        _ = try await h.store.saveReminder(AssistantReminder(
            title: "Afternoon call",
            dueAt: now.addingTimeInterval(3600),
            createdAt: now
        ))
        let noteID = h.notesStore.createNote(title: "Phoenix spec", body: "Key details", select: false)
        let taskID = try XCTUnwrap(h.todoStore.addItem("Benchmark Phoenix queue"))
        try await h.store.addLink(AssistantLink(fromType: .note, fromID: noteID.uuidString, toType: .entity, toID: project.id, relation: .belongsTo))
        try await h.store.addLink(AssistantLink(fromType: .todo, fromID: taskID.uuidString, toType: .entity, toID: project.id, relation: .belongsTo))

        let agenda = [
            AgendaItem(
                id: "ev-1",
                title: "PHX Design Review",
                start: now.addingTimeInterval(1800),
                end: now.addingTimeInterval(5400),
                allDay: false,
                calendar: "Work",
                colorHex: "#64D2FF"
            ),
        ]

        let brief = try await DailyBriefAggregator.build(
            store: h.store,
            agenda: agenda,
            notes: h.notesStore.notes,
            todoLists: h.todoStore.lists,
            now: now,
            calendar: utcCal
        )
        XCTAssertEqual(brief.agenda.first?.relatedEntityNames, ["Phoenix"])
        XCTAssertEqual(brief.overdueReminders.map(\.title), ["Overdue invoice check"])
        XCTAssertEqual(brief.dueTodayReminders.map(\.title), ["Afternoon call"])
        XCTAssertEqual(brief.openTodos.count, 1)
        XCTAssertEqual(brief.projectGroups.first?.entity.name, "Phoenix")
        XCTAssertEqual(brief.projectGroups.first?.notes.count, 1)
        XCTAssertEqual(brief.projectGroups.first?.todos.count, 1)

        let md = DailyBriefAggregator.renderMarkdown(brief)
        XCTAssertTrue(md.contains("PHX Design Review"))
        XCTAssertTrue(md.contains("[OVERDUE] Overdue invoice check"))
        XCTAssertTrue(md.contains("### Phoenix"))
    }

    // MARK: - Completing an Existing To-do

    func testTargetResolverMatchesParaphrasedTitles() {
        let slack = AssistantTargetResolver.Candidate(id: UUID(), title: "Send Slack message to Miguel")
        let invoice = AssistantTargetResolver.Candidate(id: UUID(), title: "Pay the invoice")
        let email = AssistantTargetResolver.Candidate(id: UUID(), title: "Send email to Miguel")
        let all = [slack, invoice, email]

        XCTAssertEqual(AssistantTargetResolver.resolve(rawID: nil, hint: "send a Slack message to the Slack channel Miguel", in: all)?.id, slack.id)
        XCTAssertEqual(AssistantTargetResolver.resolve(rawID: nil, hint: "send slack message to miguel", in: all)?.id, slack.id)
        XCTAssertEqual(AssistantTargetResolver.resolve(rawID: nil, hint: "invoice", in: all)?.id, invoice.id)
        XCTAssertEqual(AssistantTargetResolver.resolve(rawID: email.id.uuidString, hint: "anything", in: all)?.id, email.id)
        XCTAssertNil(AssistantTargetResolver.resolve(rawID: nil, hint: "Message Miguel", in: all), "Ambiguous between Slack and email")
        XCTAssertNil(AssistantTargetResolver.resolve(rawID: nil, hint: "Book flights to Lisbon", in: all))
    }

    func testCompleteTodoWithParaphrasedTitleStagesRealItemAndApproves() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_750_000_000)
        let h = try makeHarness(clock: { fixedNow })
        defer {
            h.scheduler.stop()
            try? FileManager.default.removeItem(at: h.root)
            UserDefaults(suiteName: h.suite)?.removePersistentDomain(forName: h.suite)
        }
        let listID = h.todoStore.addList("Tasks")
        let itemID = try XCTUnwrap(h.todoStore.addItem("Send Slack message to Miguel", to: listID, now: fixedNow))

        // A bogus id (not a UUID) and a paraphrased title, as small models produce.
        let args: [String: Any] = ["proposals": [[
            "action_type": "complete_todo",
            "title": "send a Slack message to the Slack channel Miguel",
            "target_todo_id": "todo-1",
        ]]]
        let call = AssistantToolCall(
            id: "call-complete",
            name: "stage_proposals",
            argumentsJSON: String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        )
        let result = await h.registry.execute(call, turnID: nil, rawUserInput: "mark the slack one done")
        XCTAssertFalse(result.outputJSON.contains("batch_id"), "IDs shouldn't reach the model's reply")
        guard case .proposalBatch(_, let batchID)? = result.emittedBlocks.first else {
            return XCTFail("Expected a proposal card")
        }
        let staged = try await h.store.proposals(inBatch: batchID)
        XCTAssertEqual(staged.first?.title, "Send Slack message to Miguel")
        XCTAssertEqual(staged.first?.payload.targetTodoID, itemID.uuidString)

        let outcome = await h.commitEngine.approve(proposalIDs: staged.map(\.id))
        XCTAssertEqual(outcome.committedCount, 1)
        XCTAssertEqual(outcome.failedCount, 0)
        XCTAssertEqual(h.todoStore.lists.flatMap(\.items).first(where: { $0.id == itemID })?.isDone, true)
    }

    func testCompleteTodoThatMatchesNothingIsReturnedToTheModel() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_750_000_000)
        let h = try makeHarness(clock: { fixedNow })
        defer {
            h.scheduler.stop()
            try? FileManager.default.removeItem(at: h.root)
            UserDefaults(suiteName: h.suite)?.removePersistentDomain(forName: h.suite)
        }
        _ = h.todoStore.addItem("Pay the invoice", to: h.todoStore.addList("Tasks"), now: fixedNow)

        let args: [String: Any] = ["proposals": [["action_type": "complete_todo", "title": "Book flights to Lisbon"]]]
        let call = AssistantToolCall(
            id: "call-missing",
            name: "stage_proposals",
            argumentsJSON: String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        )
        let result = await h.registry.execute(call, turnID: nil, rawUserInput: "flights are booked")
        XCTAssertTrue(result.emittedBlocks.isEmpty, "No card for a change that can't be applied")
        XCTAssertTrue(result.outputJSON.contains("Pay the invoice"), "The model gets the open to-dos to pick from")
        let pending = try await h.store.pendingProposalCount()
        XCTAssertEqual(pending, 0)
    }
}
