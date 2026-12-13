import Foundation

/// Captures exact rollback operations for an approved proposal batch so the user can Undo within 6 seconds.
struct AssistantCommitUndoRecord: Identifiable, Sendable {
    enum RollbackStep: Sendable {
        case deleteEntity(id: String)
        case restoreEntity(AssistantEntity)
        case deleteMemory(id: String)
        case deleteReminder(id: String)
        case removeLink(fromType: NodeRefType, fromID: String, toType: NodeRefType, toID: String, relation: LinkRelation)
        case deleteNote(id: UUID)
        case restoreNoteBody(id: UUID, previousBody: String)
        case deleteTodo(id: UUID)
        case restoreTodoDone(id: UUID, wasDone: Bool)
        case deleteArtifactFile(relativePath: String)
        case restoreArtifactFile(relativePath: String, previousContent: String)
    }

    let id: UUID
    let summary: String
    let proposalIDs: [String]
    let steps: [RollbackStep]
}

struct AssistantCommitOutcome: Sendable {
    let committedCount: Int
    let failedCount: Int
    let undoRecord: AssistantCommitUndoRecord?
    let errors: [String]
}

/// Executes user-approved proposals atomically across `AssistantGraphStore`, `NotesStore`, `TodoStore`,
/// `AssistantFileStore`, and `AssistantScheduler`, returning a full rollback record for post-commit Undo.
@MainActor
final class AssistantCommitEngine {
    private let store: AssistantGraphStore
    private let notesStore: NotesStore
    private let todoStore: TodoStore
    private let scheduler: AssistantScheduler
    private let now: () -> Date

    init(
        store: AssistantGraphStore,
        notesStore: NotesStore,
        todoStore: TodoStore,
        scheduler: AssistantScheduler,
        now: @escaping () -> Date = { Date() }
    ) {
        self.store = store
        self.notesStore = notesStore
        self.todoStore = todoStore
        self.scheduler = scheduler
        self.now = now
    }

    func approve(proposalIDs: [String]) async -> AssistantCommitOutcome {
        var rollbackSteps: [AssistantCommitUndoRecord.RollbackStep] = []
        var committedIDs: [String] = []
        var errors: [String] = []
        var touchedReminders = false
        var touchedNotes = false
        var touchedTodos = false
        var touchedFiles = false

        for id in proposalIDs {
            guard var proposal = try? await store.proposal(id: id), proposal.status == .pending else {
                continue
            }
            do {
                let result = try await commitSingle(proposal)
                rollbackSteps.append(contentsOf: result.rollbackSteps)
                touchedReminders = touchedReminders || result.touchedReminders
                touchedNotes = touchedNotes || result.touchedNotes
                touchedTodos = touchedTodos || result.touchedTodos
                touchedFiles = touchedFiles || result.touchedFiles

                proposal.status = .approved
                proposal.errorText = nil
                proposal.resolvedAt = now()
                try await store.updateProposal(proposal)
                committedIDs.append(proposal.id)
            } catch {
                proposal.status = .failed
                proposal.errorText = error.localizedDescription
                proposal.resolvedAt = now()
                try? await store.updateProposal(proposal)
                errors.append("\(proposal.title): \(error.localizedDescription)")
            }
        }

        if touchedNotes { try? await store.syncNotes(notesStore.notes) }
        if touchedTodos { try? await store.syncTodos(todoStore.lists) }
        if touchedFiles { try? await store.syncArtifactFiles() }
        if touchedReminders { await scheduler.checkAndReschedule() }

        let undoRecord: AssistantCommitUndoRecord? = committedIDs.isEmpty ? nil : AssistantCommitUndoRecord(
            id: UUID(),
            summary: committedIDs.count == 1 ? "1 item saved" : "\(committedIDs.count) items saved",
            proposalIDs: committedIDs,
            steps: rollbackSteps
        )

        return AssistantCommitOutcome(
            committedCount: committedIDs.count,
            failedCount: errors.count,
            undoRecord: undoRecord,
            errors: errors
        )
    }

    func dismiss(proposalIDs: [String]) async {
        let timestamp = now()
        for id in proposalIDs {
            guard var proposal = try? await store.proposal(id: id), proposal.status == .pending else { continue }
            proposal.status = .dismissed
            proposal.resolvedAt = timestamp
            try? await store.updateProposal(proposal)
        }
    }

    func undo(_ record: AssistantCommitUndoRecord) async {
        var touchedReminders = false
        var touchedNotes = false
        var touchedTodos = false
        var touchedFiles = false

        for step in record.steps.reversed() {
            switch step {
            case .deleteEntity(let id):
                try? await store.deleteEntity(id: id)
            case .restoreEntity(let entity):
                _ = try? await store.upsertEntity(entity)
            case .deleteMemory(let id):
                try? await store.deleteMemory(id: id)
            case .deleteReminder(let id):
                try? await store.deleteReminder(id: id)
                touchedReminders = true
            case .removeLink(let fromType, let fromID, let toType, let toID, let relation):
                try? await store.removeLink(fromType: fromType, fromID: fromID, toType: toType, toID: toID, relation: relation)
            case .deleteNote(let id):
                notesStore.removeNoteDirectly(id)
                touchedNotes = true
            case .restoreNoteBody(let id, let previousBody):
                notesStore.updateBody(id, to: previousBody, now: now())
                touchedNotes = true
            case .deleteTodo(let id):
                todoStore.removeItemDirectly(id)
                touchedTodos = true
            case .restoreTodoDone(let id, let wasDone):
                todoStore.setCompleted(id, isDone: wasDone, now: now())
                touchedTodos = true
            case .deleteArtifactFile(let relPath):
                try? store.fileStore.deleteArtifact(relativePath: relPath)
                touchedFiles = true
            case .restoreArtifactFile(let relPath, let previousContent):
                _ = try? store.fileStore.writeArtifact(relativePath: relPath, content: previousContent)
                touchedFiles = true
            }
        }

        for id in record.proposalIDs {
            if var proposal = try? await store.proposal(id: id) {
                proposal.status = .pending
                proposal.resolvedAt = nil
                proposal.errorText = nil
                try? await store.updateProposal(proposal)
            }
        }

        if touchedNotes { try? await store.syncNotes(notesStore.notes) }
        if touchedTodos { try? await store.syncTodos(todoStore.lists) }
        if touchedFiles { try? await store.syncArtifactFiles() }
        if touchedReminders { await scheduler.checkAndReschedule() }
    }

    // MARK: - Single Proposal Execution

    private struct SingleCommitResult {
        var rollbackSteps: [AssistantCommitUndoRecord.RollbackStep] = []
        var touchedReminders = false
        var touchedNotes = false
        var touchedTodos = false
        var touchedFiles = false
    }

    enum CommitError: LocalizedError {
        case missingField(String)
        case targetNotFound(String)

        var errorDescription: String? {
            switch self {
            case .missingField(let name): "Proposal is missing \(name)."
            case .targetNotFound(let desc): "Couldn't find that \(desc). It may have been changed or removed."
            }
        }
    }

    private func commitSingle(_ proposal: AssistantProposal) async throws -> SingleCommitResult {
        var out = SingleCommitResult()
        let timestamp = now()
        let payload = proposal.payload
        let entityNames = Array(Set((payload.linkedEntityNames ?? []) + proposal.targetEntityNames))
        let explicitEntityIDs = payload.linkedEntityIDs ?? []

        // Resolve (or create) target entities referenced by this proposal.
        var resolvedEntityIDs: [String] = []
        for id in explicitEntityIDs {
            if let existing = try await store.entity(id: id) {
                resolvedEntityIDs.append(existing.id)
            }
        }
        for rawName in entityNames {
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            if let existing = try await store.resolveEntity(nameOrID: name) {
                if !resolvedEntityIDs.contains(existing.id) {
                    resolvedEntityIDs.append(existing.id)
                }
            } else {
                let created = try await store.upsertEntity(AssistantEntity(kind: .project, name: name, createdAt: timestamp, updatedAt: timestamp))
                resolvedEntityIDs.append(created.id)
                out.rollbackSteps.append(.deleteEntity(id: created.id))
            }
        }

        switch proposal.actionType {
        case .createReminder, .createScheduledJob:
            let title = (payload.title ?? proposal.title).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { throw CommitError.missingField("reminder title") }
            let dueAt = payload.dueAt ?? timestamp.addingTimeInterval(3600)
            let kind: ReminderKind = proposal.actionType == .createScheduledJob
                ? (payload.reminderKind ?? .scheduledCheckin)
                : (payload.reminderKind ?? .reminder)
            let reminder = AssistantReminder(
                kind: kind,
                title: title,
                notes: payload.notes ?? payload.body ?? "",
                dueAt: dueAt,
                recurrence: payload.recurrence,
                status: .scheduled,
                jobPayloadJSON: payload.jobQuery,
                createdAt: timestamp,
                updatedAt: timestamp
            )
            _ = try await store.saveReminder(reminder, linkedEntityIDs: resolvedEntityIDs)
            out.rollbackSteps.append(.deleteReminder(id: reminder.id))
            out.touchedReminders = true

        case .saveMemory:
            let content = (payload.body ?? payload.notes ?? proposal.previewText).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { throw CommitError.missingField("memory content") }
            let memory = AssistantMemory(
                kind: payload.memoryKind ?? .fact,
                title: payload.title ?? proposal.title,
                content: content,
                importance: payload.importance ?? 1,
                createdAt: timestamp,
                updatedAt: timestamp
            )
            _ = try await store.saveMemory(memory, linkedEntityIDs: resolvedEntityIDs)
            out.rollbackSteps.append(.deleteMemory(id: memory.id))

        case .createEntity:
            let name = (payload.entityName ?? payload.title ?? proposal.title).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw CommitError.missingField("entity name") }
            let existing = try await store.resolveEntity(nameOrID: name)
            let entity = AssistantEntity(
                id: existing?.id ?? UUID().uuidString,
                kind: payload.entityKind ?? existing?.kind ?? .project,
                name: name,
                aliases: payload.aliases ?? existing?.aliases ?? [],
                summary: payload.summary ?? payload.body ?? existing?.summary ?? "",
                createdAt: existing?.createdAt ?? timestamp,
                updatedAt: timestamp
            )
            let saved = try await store.upsertEntity(entity)
            if let existing {
                out.rollbackSteps.append(.restoreEntity(existing))
            } else {
                out.rollbackSteps.append(.deleteEntity(id: saved.id))
            }

        case .updateEntity:
            let lookup = payload.entityID ?? payload.entityName ?? proposal.title
            guard let existing = try await store.resolveEntity(nameOrID: lookup) else {
                throw CommitError.targetNotFound("entity '\(lookup)'")
            }
            var updated = existing
            if let newName = payload.entityName, !newName.isEmpty { updated.name = newName }
            if let newKind = payload.entityKind { updated.kind = newKind }
            if let newSummary = payload.summary ?? payload.body, !newSummary.isEmpty { updated.summary = newSummary }
            if let aliases = payload.aliases, !aliases.isEmpty {
                updated.aliases = Array(Set(existing.aliases + aliases)).sorted()
            }
            updated.updatedAt = timestamp
            _ = try await store.upsertEntity(updated)
            out.rollbackSteps.append(.restoreEntity(existing))

        case .linkItems:
            guard let fromRef = payload.fromRef, let toRef = payload.toRef else {
                throw CommitError.missingField("link endpoints")
            }
            let relation = payload.relation ?? .relatesTo
            let link = AssistantLink(
                fromType: fromRef.type,
                fromID: fromRef.id,
                toType: toRef.type,
                toID: toRef.id,
                relation: relation,
                createdAt: timestamp
            )
            _ = try await store.addLink(link)
            out.rollbackSteps.append(.removeLink(
                fromType: fromRef.type,
                fromID: fromRef.id,
                toType: toRef.type,
                toID: toRef.id,
                relation: relation
            ))

        case .createNote:
            let title = (payload.title ?? proposal.title).trimmingCharacters(in: .whitespacesAndNewlines)
            let body = payload.body ?? payload.notes ?? proposal.previewText
            let noteID = notesStore.createNote(title: title, body: body, now: timestamp, select: false)
            out.rollbackSteps.append(.deleteNote(id: noteID))
            for entityID in resolvedEntityIDs {
                let link = AssistantLink(
                    fromType: .note,
                    fromID: noteID.uuidString,
                    toType: .entity,
                    toID: entityID,
                    relation: .belongsTo,
                    createdAt: timestamp
                )
                _ = try await store.addLink(link)
                out.rollbackSteps.append(.removeLink(
                    fromType: .note,
                    fromID: noteID.uuidString,
                    toType: .entity,
                    toID: entityID,
                    relation: .belongsTo
                ))
            }
            out.touchedNotes = true

        case .appendNote:
            let textToAppend = (payload.body ?? payload.notes ?? proposal.previewText).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !textToAppend.isEmpty else { throw CommitError.missingField("note text") }
            let target = AssistantTargetResolver.resolve(
                rawID: payload.targetNoteID,
                hint: payload.title ?? proposal.title,
                in: notesStore.resolverCandidates
            )
            guard let noteID = target?.id,
                  let previousBody = notesStore.appendBody(noteID, text: textToAppend, now: timestamp) else {
                throw CommitError.targetNotFound("note")
            }
            out.rollbackSteps.append(.restoreNoteBody(id: noteID, previousBody: previousBody))
            for entityID in resolvedEntityIDs {
                let link = AssistantLink(
                    fromType: .note,
                    fromID: noteID.uuidString,
                    toType: .entity,
                    toID: entityID,
                    relation: .belongsTo,
                    createdAt: timestamp
                )
                _ = try await store.addLink(link)
                out.rollbackSteps.append(.removeLink(
                    fromType: .note,
                    fromID: noteID.uuidString,
                    toType: .entity,
                    toID: entityID,
                    relation: .belongsTo
                ))
            }
            out.touchedNotes = true

        case .createTodo:
            let title = (payload.title ?? proposal.title).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { throw CommitError.missingField("to-do title") }
            var listID = todoStore.listID(named: payload.todoListTitle)
            if listID == nil {
                listID = todoStore.addList(payload.todoListTitle ?? TodoStore.starterListTitle)
            }
            guard let itemID = todoStore.addItem(title, to: listID, now: timestamp) else {
                throw CommitError.targetNotFound("to-do list")
            }
            out.rollbackSteps.append(.deleteTodo(id: itemID))
            for entityID in resolvedEntityIDs {
                let link = AssistantLink(
                    fromType: .todo,
                    fromID: itemID.uuidString,
                    toType: .entity,
                    toID: entityID,
                    relation: .belongsTo,
                    createdAt: timestamp
                )
                _ = try await store.addLink(link)
                out.rollbackSteps.append(.removeLink(
                    fromType: .todo,
                    fromID: itemID.uuidString,
                    toType: .entity,
                    toID: entityID,
                    relation: .belongsTo
                ))
            }
            out.touchedTodos = true

        case .completeTodo:
            let target = AssistantTargetResolver.resolve(
                rawID: payload.targetTodoID,
                hint: payload.title ?? proposal.title,
                in: todoStore.resolverCandidates
            )
            guard let itemID = target?.id,
                  let current = todoStore.lists.flatMap(\.items).first(where: { $0.id == itemID }) else {
                throw CommitError.targetNotFound("to-do")
            }
            let previousDone = current.isDone
            todoStore.setCompleted(itemID, isDone: true, now: timestamp)
            out.rollbackSteps.append(.restoreTodoDone(id: itemID, wasDone: previousDone))
            out.touchedTodos = true

        case .saveArtifactFile:
            let relPath = (payload.fileRelativePath ?? "research/\(Self.slugify(payload.title ?? proposal.title)).md")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let content = payload.body ?? payload.notes ?? proposal.previewText
            let previous = try? store.fileStore.readArtifact(relativePath: relPath)
            _ = try store.fileStore.writeArtifact(relativePath: relPath, content: content)
            if let previous {
                out.rollbackSteps.append(.restoreArtifactFile(relativePath: relPath, previousContent: previous))
            } else {
                out.rollbackSteps.append(.deleteArtifactFile(relativePath: relPath))
            }
            for entityID in resolvedEntityIDs {
                let link = AssistantLink(
                    fromType: .file,
                    fromID: relPath,
                    toType: .entity,
                    toID: entityID,
                    relation: .belongsTo,
                    createdAt: timestamp
                )
                _ = try await store.addLink(link)
                out.rollbackSteps.append(.removeLink(
                    fromType: .file,
                    fromID: relPath,
                    toType: .entity,
                    toID: entityID,
                    relation: .belongsTo
                ))
            }
            out.touchedFiles = true
        }

        return out
    }

    private static func slugify(_ raw: String) -> String {
        let lower = raw.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return lower.isEmpty ? "note-\(UUID().uuidString.prefix(6).lowercased())" : String(lower.prefix(48))
    }
}

// MARK: - Target Resolution

/// Finds the to-do or note a proposal means. Models rarely quote a title exactly ("send a Slack
/// message to the Slack channel Miguel" for "Send Slack message to Miguel"), so an exact or contained
/// match is tried first, then the candidate whose meaningful words the hint covers best.
enum AssistantTargetResolver {
    struct Candidate {
        let id: UUID
        let title: String
    }

    static func resolve(rawID: String?, hint: String?, in candidates: [Candidate]) -> Candidate? {
        if let rawID, let parsed = UUID(uuidString: rawID.trimmingCharacters(in: .whitespacesAndNewlines)),
           let byID = candidates.first(where: { $0.id == parsed }) {
            return byID
        }
        guard let hint = hint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty else { return nil }
        let wanted = normalized(hint)
        guard !wanted.isEmpty else { return nil }

        if let exact = candidates.first(where: { normalized($0.title) == wanted }) { return exact }

        let contained = candidates.filter {
            let title = normalized($0.title)
            return !title.isEmpty && (title.contains(wanted) || wanted.contains(title))
        }
        // Several copies of the same to-do are interchangeable: take the first.
        if let first = contained.first, contained.allSatisfy({ normalized($0.title) == normalized(first.title) }) {
            return first
        }
        // Otherwise prefer the longest contained title, if it's the only one that long ("Send message
        // to Slack channel" over "Send message").
        if contained.count > 1 {
            let longest = contained.map { normalized($0.title).count }.max() ?? 0
            let top = contained.filter { normalized($0.title).count == longest }
            if let first = top.first, top.allSatisfy({ normalized($0.title) == normalized(first.title) }), wanted.contains(normalized(first.title)) {
                return first
            }
        }

        let hintWords = words(hint)
        guard !hintWords.isEmpty else { return nil }
        var best: (candidate: Candidate, score: Double)?
        var tied = false
        var tiedWith: [Candidate] = []
        for candidate in candidates {
            let titleWords = words(candidate.title)
            guard !titleWords.isEmpty else { continue }
            let shared = titleWords.intersection(hintWords).count
            guard shared >= min(2, titleWords.count) else { continue }
            // How much of the to-do the hint covers, lightly penalised for words the hint adds.
            let coverage = Double(shared) / Double(titleWords.count)
            let precision = Double(shared) / Double(hintWords.count)
            let score = coverage * 0.75 + precision * 0.25
            guard coverage >= 0.6 else { continue }
            if let current = best {
                if score > current.score + 0.001 {
                    best = (candidate, score)
                    tied = false
                    tiedWith = []
                } else if abs(score - current.score) <= 0.001 {
                    tied = true
                    tiedWith.append(candidate)
                }
            } else {
                best = (candidate, score)
            }
        }
        if let best, !tied { return best.candidate }
        if let best, tiedWith.allSatisfy({ normalized($0.title) == normalized(best.candidate.title) }) {
            return best.candidate
        }

        // "the slack one": a single distinctive word that only one candidate shares is enough.
        let sharing = candidates.filter { !words($0.title).intersection(hintWords).isEmpty }
        return sharing.count == 1 ? sharing[0] : nil
    }

    private static let stopWords: Set<String> = [
        "a", "an", "the", "to", "for", "of", "on", "in", "at", "and", "or", "my", "me", "with",
        "about", "from", "by", "is", "it", "this", "that", "todo", "to-do", "task",
        "one", "done", "mark", "finished", "finish", "complete", "completed", "check", "off", "as", "please",
    ]

    private static func normalized(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func words(_ text: String) -> Set<String> {
        Set(normalized(text).split(separator: " ").map(String.init).filter { !stopWords.contains($0) })
    }
}

extension TodoStore {
    /// Open to-dos first, so a title that also matches a finished item picks the one still to do.
    var resolverCandidates: [AssistantTargetResolver.Candidate] {
        let items = lists.flatMap(\.items)
        return (items.filter { !$0.isDone } + items.filter(\.isDone)).map { .init(id: $0.id, title: $0.title) }
    }
}

extension NotesStore {
    var resolverCandidates: [AssistantTargetResolver.Candidate] {
        notes.map { .init(id: $0.id, title: $0.displayTitle) }
    }
}
