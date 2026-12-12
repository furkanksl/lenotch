import Foundation

/// Owns CRUD, graph traversal, proposal persistence, search index synchronization, and `NotesStore`/`TodoStore` bridging
/// off the main actor so Metal notch rendering stays hitch-free.
actor AssistantGraphStore {
    let database: AssistantDatabase
    let fileStore: AssistantFileStore
    let searchIndex: AssistantSearchIndex

    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return enc
    }()

    private let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }()

    init(
        database: AssistantDatabase,
        fileStore: AssistantFileStore,
        embedder: any AssistantEmbedder = NaturalLanguageEmbedder()
    ) {
        self.database = database
        self.fileStore = fileStore
        self.searchIndex = AssistantSearchIndex(database: database, embedder: embedder)
    }

    // MARK: - Entities

    func listEntities(kind: EntityKind? = nil, includeArchived: Bool = false) async throws -> [AssistantEntity] {
        var clauses: [String] = []
        var bindings: [SQLiteValue] = []
        if let kind {
            clauses.append("kind = ?")
            bindings.append(.text(kind.rawValue))
        }
        if !includeArchived {
            clauses.append("status = 'active'")
        }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let rows = try await database.query(
            """
            SELECT id, kind, name, normalized_name, aliases_json, summary, status, color_hex, icon_name, created_at, updated_at
            FROM entities
            \(whereSQL)
            ORDER BY updated_at DESC, name ASC;
            """,
            bindings: bindings
        )
        return rows.compactMap(decodeEntity)
    }

    func entity(id: String) async throws -> AssistantEntity? {
        let rows = try await database.query(
            """
            SELECT id, kind, name, normalized_name, aliases_json, summary, status, color_hex, icon_name, created_at, updated_at
            FROM entities WHERE id = ? LIMIT 1;
            """,
            bindings: [.text(id)]
        )
        return rows.first.flatMap(decodeEntity)
    }

    func resolveEntity(nameOrID: String) async throws -> AssistantEntity? {
        let trimmed = nameOrID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = try await entity(id: trimmed) { return direct }
        let normalized = AssistantEntity.normalize(trimmed)
        let exact = try await database.query(
            """
            SELECT id, kind, name, normalized_name, aliases_json, summary, status, color_hex, icon_name, created_at, updated_at
            FROM entities WHERE normalized_name = ? LIMIT 1;
            """,
            bindings: [.text(normalized)]
        )
        if let found = exact.first.flatMap(decodeEntity) { return found }
        // Check aliases for deduplication.
        let all = try await listEntities(includeArchived: true)
        return all.first { entity in
            entity.aliases.contains { AssistantEntity.normalize($0) == normalized }
        }
    }

    /// Creates a new entity or returns/updates the existing matching entity by normalized name/alias.
    @discardableResult
    func upsertEntity(_ entity: AssistantEntity) async throws -> AssistantEntity {
        let now = Date()
        var target = entity
        target.normalizedName = AssistantEntity.normalize(entity.name)
        if let existing = try await resolveEntity(nameOrID: entity.name), existing.id != entity.id {
            target.id = existing.id
            target.createdAt = existing.createdAt
            if target.summary.isEmpty { target.summary = existing.summary }
            let mergedAliases = Array(Set(existing.aliases + entity.aliases)).sorted()
            target.aliases = mergedAliases
            target.colorHex = target.colorHex ?? existing.colorHex
            target.iconName = target.iconName ?? existing.iconName
        }
        target.updatedAt = now
        let aliasesJSON = encodeJSON(target.aliases) ?? "[]"
        try await database.execute(
            """
            INSERT INTO entities(id, kind, name, normalized_name, aliases_json, summary, status, color_hex, icon_name, created_at, updated_at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                kind = excluded.kind,
                name = excluded.name,
                normalized_name = excluded.normalized_name,
                aliases_json = excluded.aliases_json,
                summary = excluded.summary,
                status = excluded.status,
                color_hex = excluded.color_hex,
                icon_name = excluded.icon_name,
                updated_at = excluded.updated_at;
            """,
            bindings: [
                .text(target.id),
                .text(target.kind.rawValue),
                .text(target.name),
                .text(target.normalizedName),
                .text(aliasesJSON),
                .text(target.summary),
                .text(target.status.rawValue),
                target.colorHex.map(SQLiteValue.text) ?? .null,
                target.iconName.map(SQLiteValue.text) ?? .null,
                .double(target.createdAt.timeIntervalSince1970),
                .double(target.updatedAt.timeIntervalSince1970),
            ]
        )
        let body = ([target.summary] + target.aliases).filter { !$0.isEmpty }.joined(separator: "\n")
        try await searchIndex.upsertDocument(
            sourceType: .entity,
            sourceID: target.id,
            title: "\(target.kind.label): \(target.name)",
            body: body,
            entityIDs: [target.id],
            updatedAt: target.updatedAt
        )
        return target
    }

    func deleteEntity(id: String) async throws {
        try await database.withTransaction { tx in
            try tx.execute(
                "DELETE FROM links WHERE (from_type = 'entity' AND from_id = ?) OR (to_type = 'entity' AND to_id = ?);",
                bindings: [.text(id), .text(id)]
            )
            try tx.execute("DELETE FROM entities WHERE id = ?;", bindings: [.text(id)])
        }
        try await searchIndex.removeDocument(sourceType: .entity, sourceID: id)
    }

    // MARK: - Memories

    func listMemories(includeArchived: Bool = false, limit: Int = 100) async throws -> [AssistantMemory] {
        let whereSQL = includeArchived ? "" : "WHERE archived = 0"
        let rows = try await database.query(
            """
            SELECT id, kind, title, content, source_turn_id, importance, archived, created_at, updated_at
            FROM memories
            \(whereSQL)
            ORDER BY importance DESC, updated_at DESC
            LIMIT ?;
            """,
            bindings: [.integer(Int64(limit))]
        )
        return rows.compactMap(decodeMemory)
    }

    func memory(id: String) async throws -> AssistantMemory? {
        let rows = try await database.query(
            """
            SELECT id, kind, title, content, source_turn_id, importance, archived, created_at, updated_at
            FROM memories WHERE id = ? LIMIT 1;
            """,
            bindings: [.text(id)]
        )
        return rows.first.flatMap(decodeMemory)
    }

    @discardableResult
    func saveMemory(_ memory: AssistantMemory, linkedEntityIDs: [String] = []) async throws -> AssistantMemory {
        try await database.execute(
            """
            INSERT INTO memories(id, kind, title, content, source_turn_id, importance, archived, created_at, updated_at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                kind = excluded.kind,
                title = excluded.title,
                content = excluded.content,
                source_turn_id = excluded.source_turn_id,
                importance = excluded.importance,
                archived = excluded.archived,
                updated_at = excluded.updated_at;
            """,
            bindings: [
                .text(memory.id),
                .text(memory.kind.rawValue),
                .text(memory.title),
                .text(memory.content),
                memory.sourceTurnID.map(SQLiteValue.text) ?? .null,
                .integer(Int64(memory.importance)),
                .integer(memory.archived ? 1 : 0),
                .double(memory.createdAt.timeIntervalSince1970),
                .double(memory.updatedAt.timeIntervalSince1970),
            ]
        )
        for entityID in linkedEntityIDs {
            try await addLink(AssistantLink(
                fromType: .memory,
                fromID: memory.id,
                toType: .entity,
                toID: entityID,
                relation: .belongsTo
            ))
        }
        let allEntities = try await self.linkedEntityIDs(for: .memory, id: memory.id)
        try await searchIndex.upsertDocument(
            sourceType: .memory,
            sourceID: memory.id,
            title: memory.displayTitle,
            body: memory.content,
            entityIDs: allEntities,
            updatedAt: memory.updatedAt
        )
        return memory
    }

    func deleteMemory(id: String) async throws {
        try await database.withTransaction { tx in
            try tx.execute(
                "DELETE FROM links WHERE (from_type = 'memory' AND from_id = ?) OR (to_type = 'memory' AND to_id = ?);",
                bindings: [.text(id), .text(id)]
            )
            try tx.execute("DELETE FROM memories WHERE id = ?;", bindings: [.text(id)])
        }
        try await searchIndex.removeDocument(sourceType: .memory, sourceID: id)
    }

    // MARK: - Reminders & Scheduled Jobs

    func listReminders(
        statuses: Set<ReminderStatus>? = nil,
        kinds: Set<ReminderKind>? = nil,
        limit: Int = 200
    ) async throws -> [AssistantReminder] {
        var clauses: [String] = []
        var bindings: [SQLiteValue] = []
        if let statuses, !statuses.isEmpty {
            let ph = Array(repeating: "?", count: statuses.count).joined(separator: ", ")
            clauses.append("status IN (\(ph))")
            bindings.append(contentsOf: statuses.map { .text($0.rawValue) })
        }
        if let kinds, !kinds.isEmpty {
            let ph = Array(repeating: "?", count: kinds.count).joined(separator: ", ")
            clauses.append("kind IN (\(ph))")
            bindings.append(contentsOf: kinds.map { .text($0.rawValue) })
        }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        bindings.append(.integer(Int64(limit)))
        let rows = try await database.query(
            """
            SELECT id, kind, title, notes, due_at, recurrence_json, status, snoozed_until, last_fired_at, completed_at, job_payload_json, created_at, updated_at
            FROM reminders
            \(whereSQL)
            ORDER BY COALESCE(snoozed_until, due_at) ASC, created_at ASC
            LIMIT ?;
            """,
            bindings: bindings
        )
        return rows.compactMap(decodeReminder)
    }

    func reminder(id: String) async throws -> AssistantReminder? {
        let rows = try await database.query(
            """
            SELECT id, kind, title, notes, due_at, recurrence_json, status, snoozed_until, last_fired_at, completed_at, job_payload_json, created_at, updated_at
            FROM reminders WHERE id = ? LIMIT 1;
            """,
            bindings: [.text(id)]
        )
        return rows.first.flatMap(decodeReminder)
    }

    @discardableResult
    func saveReminder(_ reminder: AssistantReminder, linkedEntityIDs: [String] = []) async throws -> AssistantReminder {
        let recurrenceJSON = reminder.recurrence.flatMap { encodeJSON($0) }
        try await database.execute(
            """
            INSERT INTO reminders(id, kind, title, notes, due_at, recurrence_json, status, snoozed_until, last_fired_at, completed_at, job_payload_json, created_at, updated_at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                kind = excluded.kind,
                title = excluded.title,
                notes = excluded.notes,
                due_at = excluded.due_at,
                recurrence_json = excluded.recurrence_json,
                status = excluded.status,
                snoozed_until = excluded.snoozed_until,
                last_fired_at = excluded.last_fired_at,
                completed_at = excluded.completed_at,
                job_payload_json = excluded.job_payload_json,
                updated_at = excluded.updated_at;
            """,
            bindings: [
                .text(reminder.id),
                .text(reminder.kind.rawValue),
                .text(reminder.title),
                .text(reminder.notes),
                .double(reminder.dueAt.timeIntervalSince1970),
                recurrenceJSON.map(SQLiteValue.text) ?? .null,
                .text(reminder.status.rawValue),
                reminder.snoozedUntil.map { .double($0.timeIntervalSince1970) } ?? .null,
                reminder.lastFiredAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                reminder.completedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                reminder.jobPayloadJSON.map(SQLiteValue.text) ?? .null,
                .double(reminder.createdAt.timeIntervalSince1970),
                .double(reminder.updatedAt.timeIntervalSince1970),
            ]
        )
        for entityID in linkedEntityIDs {
            try await addLink(AssistantLink(
                fromType: .reminder,
                fromID: reminder.id,
                toType: .entity,
                toID: entityID,
                relation: .belongsTo
            ))
        }
        let allEntities = try await self.linkedEntityIDs(for: .reminder, id: reminder.id)
        try await searchIndex.upsertDocument(
            sourceType: .reminder,
            sourceID: reminder.id,
            title: reminder.title,
            body: reminder.notes,
            entityIDs: allEntities,
            updatedAt: reminder.updatedAt
        )
        return reminder
    }

    func deleteReminder(id: String) async throws {
        try await database.withTransaction { tx in
            try tx.execute(
                "DELETE FROM links WHERE (from_type = 'reminder' AND from_id = ?) OR (to_type = 'reminder' AND to_id = ?);",
                bindings: [.text(id), .text(id)]
            )
            try tx.execute("DELETE FROM reminders WHERE id = ?;", bindings: [.text(id)])
        }
        try await searchIndex.removeDocument(sourceType: .reminder, sourceID: id)
    }

    // MARK: - Links & Graph Traversal

    @discardableResult
    func addLink(_ link: AssistantLink) async throws -> AssistantLink {
        try await database.execute(
            """
            INSERT INTO links(id, from_type, from_id, to_type, to_id, relation, confidence, created_at)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(from_type, from_id, to_type, to_id, relation) DO UPDATE SET
                confidence = MAX(links.confidence, excluded.confidence);
            """,
            bindings: [
                .text(link.id),
                .text(link.fromType.rawValue),
                .text(link.fromID),
                .text(link.toType.rawValue),
                .text(link.toID),
                .text(link.relation.rawValue),
                .double(link.confidence),
                .double(link.createdAt.timeIntervalSince1970),
            ]
        )
        return link
    }

    func removeLink(fromType: NodeRefType, fromID: String, toType: NodeRefType, toID: String, relation: LinkRelation) async throws {
        try await database.execute(
            """
            DELETE FROM links
            WHERE from_type = ? AND from_id = ? AND to_type = ? AND to_id = ? AND relation = ?;
            """,
            bindings: [
                .text(fromType.rawValue),
                .text(fromID),
                .text(toType.rawValue),
                .text(toID),
                .text(relation.rawValue),
            ]
        )
    }

    func links(involving type: NodeRefType, id: String) async throws -> [AssistantLink] {
        let rows = try await database.query(
            """
            SELECT id, from_type, from_id, to_type, to_id, relation, confidence, created_at
            FROM links
            WHERE (from_type = ? AND from_id = ?) OR (to_type = ? AND to_id = ?)
            ORDER BY created_at DESC;
            """,
            bindings: [.text(type.rawValue), .text(id), .text(type.rawValue), .text(id)]
        )
        return rows.compactMap(decodeLink)
    }

    func linkedEntityIDs(for type: NodeRefType, id: String) async throws -> [String] {
        let all = try await links(involving: type, id: id)
        var ids: [String] = []
        for link in all {
            if link.fromType == .entity && !(type == .entity && link.fromID == id) {
                ids.append(link.fromID)
            }
            if link.toType == .entity && !(type == .entity && link.toID == id) {
                ids.append(link.toID)
            }
        }
        return Array(Set(ids)).sorted()
    }

    func entityNamesByID() async throws -> [String: String] {
        let rows = try await database.query("SELECT id, name FROM entities;")
        var map: [String: String] = [:]
        for row in rows {
            if let id = row.string("id"), let name = row.string("name") {
                map[id] = name
            }
        }
        return map
    }

    func entityGraph(
        nameOrID: String,
        notes: [NoteItem],
        todoLists: [TodoList]
    ) async throws -> EntityGraphSnapshot? {
        guard let entity = try await resolveEntity(nameOrID: nameOrID) else { return nil }
        let edges = try await links(involving: .entity, id: entity.id)

        var memoryIDs = Set<String>()
        var reminderIDs = Set<String>()
        var noteIDs = Set<String>()
        var todoIDs = Set<String>()
        var relatedEntityIDs = Set<String>()

        for edge in edges {
            let other: NodeRef = (edge.fromType == .entity && edge.fromID == entity.id)
                ? NodeRef(type: edge.toType, id: edge.toID)
                : NodeRef(type: edge.fromType, id: edge.fromID)
            switch other.type {
            case .memory: memoryIDs.insert(other.id)
            case .reminder: reminderIDs.insert(other.id)
            case .note: noteIDs.insert(other.id)
            case .todo: todoIDs.insert(other.id)
            case .entity where other.id != entity.id: relatedEntityIDs.insert(other.id)
            default: break
            }
        }

        var memories: [AssistantMemory] = []
        for id in memoryIDs {
            if let item = try await memory(id: id), !item.archived { memories.append(item) }
        }
        memories.sort { $0.updatedAt > $1.updatedAt }

        var reminders: [AssistantReminder] = []
        for id in reminderIDs {
            if let item = try await reminder(id: id) { reminders.append(item) }
        }
        reminders.sort { $0.effectiveTriggerDate < $1.effectiveTriggerDate }

        let linkedNotes = notes
            .filter { noteIDs.contains($0.id.uuidString) }
            .sorted { $0.updatedAt > $1.updatedAt }
            .map { EntityLinkedNote(id: $0.id.uuidString, title: $0.displayTitle, preview: $0.preview, updatedAt: $0.updatedAt) }

        var linkedTodos: [EntityLinkedTodo] = []
        for list in todoLists {
            for item in list.items where todoIDs.contains(item.id.uuidString) {
                linkedTodos.append(EntityLinkedTodo(
                    id: item.id.uuidString,
                    title: item.title,
                    listTitle: list.title,
                    isDone: item.isDone
                ))
            }
        }

        var related: [AssistantEntity] = []
        for id in relatedEntityIDs {
            if let other = try await self.entity(id: id) { related.append(other) }
        }
        related.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        return EntityGraphSnapshot(
            entity: entity,
            memories: memories,
            reminders: reminders,
            notes: linkedNotes,
            todos: linkedTodos,
            relatedEntities: related
        )
    }

    // MARK: - Proposal Batches & Proposals

    func saveProposalBatch(_ batch: AssistantProposalBatch, proposals: [AssistantProposal]) async throws {
        let encodedProposals: [(AssistantProposal, String, String)] = proposals.map { proposal in
            let payloadJSON = encodeJSON(proposal.payload) ?? "{}"
            let linksJSON = encodeJSON(proposal.targetEntityNames) ?? "[]"
            return (proposal, payloadJSON, linksJSON)
        }

        try await database.withTransaction { tx in
            try tx.execute(
                """
                INSERT INTO proposal_batches(id, turn_id, raw_input, summary, status, created_at)
                VALUES(?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    summary = excluded.summary,
                    status = excluded.status;
                """,
                bindings: [
                    .text(batch.id),
                    batch.turnID.map(SQLiteValue.text) ?? .null,
                    .text(batch.rawInput),
                    .text(batch.summary),
                    .text(batch.status.rawValue),
                    .double(batch.createdAt.timeIntervalSince1970),
                ]
            )
            for (proposal, payloadJSON, linksJSON) in encodedProposals {
                try tx.execute(
                    """
                    INSERT INTO proposals(id, batch_id, action_type, title, preview_text, payload_json, target_links_json, status, error_text, created_at, resolved_at)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        title = excluded.title,
                        preview_text = excluded.preview_text,
                        payload_json = excluded.payload_json,
                        target_links_json = excluded.target_links_json,
                        status = excluded.status,
                        error_text = excluded.error_text,
                        resolved_at = excluded.resolved_at;
                    """,
                    bindings: [
                        .text(proposal.id),
                        .text(proposal.batchID),
                        .text(proposal.actionType.rawValue),
                        .text(proposal.title),
                        .text(proposal.previewText),
                        .text(payloadJSON),
                        .text(linksJSON),
                        .text(proposal.status.rawValue),
                        proposal.errorText.map(SQLiteValue.text) ?? .null,
                        .double(proposal.createdAt.timeIntervalSince1970),
                        proposal.resolvedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                    ]
                )
            }
        }
    }

    func updateProposal(_ proposal: AssistantProposal) async throws {
        let payloadJSON = encodeJSON(proposal.payload) ?? "{}"
        let linksJSON = encodeJSON(proposal.targetEntityNames) ?? "[]"
        try await database.execute(
            """
            UPDATE proposals
            SET title = ?, preview_text = ?, payload_json = ?, target_links_json = ?, status = ?, error_text = ?, resolved_at = ?
            WHERE id = ?;
            """,
            bindings: [
                .text(proposal.title),
                .text(proposal.previewText),
                .text(payloadJSON),
                .text(linksJSON),
                .text(proposal.status.rawValue),
                proposal.errorText.map(SQLiteValue.text) ?? .null,
                proposal.resolvedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                .text(proposal.id),
            ]
        )
        try await refreshBatchStatus(batchID: proposal.batchID)
    }

    func proposals(inBatch batchID: String) async throws -> [AssistantProposal] {
        let rows = try await database.query(
            """
            SELECT id, batch_id, action_type, title, preview_text, payload_json, target_links_json, status, error_text, created_at, resolved_at
            FROM proposals
            WHERE batch_id = ?
            ORDER BY created_at ASC;
            """,
            bindings: [.text(batchID)]
        )
        return rows.compactMap(decodeProposal)
    }

    func proposal(id: String) async throws -> AssistantProposal? {
        let rows = try await database.query(
            """
            SELECT id, batch_id, action_type, title, preview_text, payload_json, target_links_json, status, error_text, created_at, resolved_at
            FROM proposals
            WHERE id = ? LIMIT 1;
            """,
            bindings: [.text(id)]
        )
        return rows.first.flatMap(decodeProposal)
    }

    func pendingProposalCount() async throws -> Int {
        let rows = try await database.query("SELECT COUNT(*) AS cnt FROM proposals WHERE status = 'pending';")
        return rows.first?.int("cnt") ?? 0
    }

    func listPendingProposals() async throws -> [AssistantProposal] {
        let rows = try await database.query(
            """
            SELECT id, batch_id, action_type, title, preview_text, payload_json, target_links_json, status, error_text, created_at, resolved_at
            FROM proposals
            WHERE status = 'pending'
            ORDER BY created_at DESC;
            """
        )
        return rows.compactMap(decodeProposal)
    }

    /// Every proposal staged during one turn, whatever happened to it since.
    func proposals(forTurn turnID: String) async throws -> [AssistantProposal] {
        let rows = try await database.query(
            """
            SELECT id, batch_id, action_type, title, preview_text, payload_json, target_links_json, status, error_text, created_at, resolved_at
            FROM proposals
            WHERE batch_id IN (SELECT id FROM proposal_batches WHERE turn_id = ?)
            ORDER BY created_at ASC;
            """,
            bindings: [.text(turnID)]
        )
        return rows.compactMap(decodeProposal)
    }

    private func refreshBatchStatus(batchID: String) async throws {
        let items = try await proposals(inBatch: batchID)
        guard !items.isEmpty else { return }
        let nextStatus: ProposalStatus
        if items.contains(where: { $0.status == .pending }) {
            nextStatus = .pending
        } else if items.contains(where: { $0.status == .approved }) {
            nextStatus = .approved
        } else if items.contains(where: { $0.status == .failed }) {
            nextStatus = .failed
        } else {
            nextStatus = .dismissed
        }
        try await database.execute(
            "UPDATE proposal_batches SET status = ? WHERE id = ?;",
            bindings: [.text(nextStatus.rawValue), .text(batchID)]
        )
    }

    // MARK: - Conversations, Turns & Attachments

    func saveConversation(_ conversation: AssistantConversation) async throws {
        try await database.execute(
            """
            INSERT INTO conversations(id, title, created_at, updated_at)
            VALUES(?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title,
                updated_at = excluded.updated_at;
            """,
            bindings: [
                .text(conversation.id),
                .text(conversation.title),
                .double(conversation.createdAt.timeIntervalSince1970),
                .double(conversation.updatedAt.timeIntervalSince1970),
            ]
        )
    }

    func listConversations(limit: Int = 30) async throws -> [AssistantConversation] {
        let rows = try await database.query(
            """
            SELECT id, title, created_at, updated_at FROM conversations
            WHERE EXISTS (SELECT 1 FROM turns WHERE turns.conversation_id = conversations.id)
            ORDER BY updated_at DESC
            LIMIT ?;
            """,
            bindings: [.integer(Int64(limit))]
        )
        return rows.compactMap { row in
            guard let id = row.string("id"), let title = row.string("title") else { return nil }
            return AssistantConversation(
                id: id,
                title: title,
                createdAt: row.date("created_at") ?? Date(),
                updatedAt: row.date("updated_at") ?? Date()
            )
        }
    }

    func saveTurn(_ turn: AssistantTurn, attachments: [AssistantAttachment] = []) async throws {
        let blocksJSON = encodeJSON(turn.uiBlocks) ?? "[]"
        let encodedAttachments: [(AssistantAttachment, String)] = attachments.map { att in
            let meta: [String: String] = [
                "appName": att.appName ?? "",
                "windowTitle": att.windowTitle ?? "",
            ]
            return (att, encodeJSON(meta) ?? "{}")
        }
        try await database.withTransaction { tx in
            try tx.execute(
                """
                INSERT INTO turns(id, conversation_id, role, transcript, response_text, ui_blocks_json, model_id, provider, created_at)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    transcript = excluded.transcript,
                    response_text = excluded.response_text,
                    ui_blocks_json = excluded.ui_blocks_json,
                    model_id = excluded.model_id,
                    provider = excluded.provider;
                """,
                bindings: [
                    .text(turn.id),
                    .text(turn.conversationID),
                    .text(turn.role),
                    .text(turn.transcript),
                    .text(turn.responseText),
                    .text(blocksJSON),
                    .text(turn.modelID),
                    .text(turn.provider),
                    .double(turn.createdAt.timeIntervalSince1970),
                ]
            )
            try tx.execute(
                "UPDATE conversations SET updated_at = ? WHERE id = ?;",
                bindings: [.double(turn.createdAt.timeIntervalSince1970), .text(turn.conversationID)]
            )
            for (att, metaJSON) in encodedAttachments {
                try tx.execute(
                    """
                    INSERT OR REPLACE INTO attachments(id, turn_id, kind, label, text_excerpt, blob_path, metadata_json, created_at)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?);
                    """,
                    bindings: [
                        .text(att.id),
                        .text(turn.id),
                        .text(att.kind.rawValue),
                        .text(att.label),
                        .text(att.textExcerpt),
                        att.blobPath.map(SQLiteValue.text) ?? .null,
                        .text(metaJSON),
                        .double(att.createdAt.timeIntervalSince1970),
                    ]
                )
            }
        }
    }

    func deleteTurn(id: String) async throws {
        try await database.withTransaction { tx in
            try tx.execute("DELETE FROM attachments WHERE turn_id = ?;", bindings: [.text(id)])
            try tx.execute("DELETE FROM turns WHERE id = ?;", bindings: [.text(id)])
        }
    }

    func turns(inConversation conversationID: String, limit: Int = 50) async throws -> [AssistantTurn] {
        let rows = try await database.query(
            """
            SELECT id, conversation_id, role, transcript, response_text, ui_blocks_json, model_id, provider, created_at
            FROM turns
            WHERE conversation_id = ?
            ORDER BY created_at ASC
            LIMIT ?;
            """,
            bindings: [.text(conversationID), .integer(Int64(limit))]
        )
        return rows.compactMap { row in
            guard let id = row.string("id"),
                  let convID = row.string("conversation_id"),
                  let role = row.string("role") else { return nil }
            let blocks: [AssistantUIBlock] = decodeJSON(row.string("ui_blocks_json")) ?? []
            return AssistantTurn(
                id: id,
                conversationID: convID,
                role: role,
                transcript: row.string("transcript") ?? "",
                responseText: row.string("response_text") ?? "",
                uiBlocks: blocks,
                modelID: row.string("model_id") ?? "",
                provider: row.string("provider") ?? "",
                createdAt: row.date("created_at") ?? Date()
            )
        }
    }

    // MARK: - Search & Bridges (NotesStore / TodoStore / Files)

    func search(
        query: String,
        sourceTypes: Set<NodeRefType>? = nil,
        scopeEntityNameOrID: String? = nil,
        boostEntityIDs: Set<String> = [],
        limit: Int = 12,
        now: Date = Date()
    ) async throws -> [AssistantSearchHit] {
        var scopeEntityID: String?
        if let scope = scopeEntityNameOrID, !scope.isEmpty {
            scopeEntityID = try await resolveEntity(nameOrID: scope)?.id
        }
        let namesByID = try await entityNamesByID()
        return try await searchIndex.search(
            query: query,
            sourceTypes: sourceTypes,
            scopeEntityID: scopeEntityID,
            boostEntityIDs: boostEntityIDs,
            entityNamesByID: namesByID,
            limit: limit,
            now: now
        )
    }

    func syncNotes(_ notes: [NoteItem]) async throws {
        var validIDs = Set<String>()
        for note in notes {
            let id = note.id.uuidString
            validIDs.insert(id)
            let entityIDs = try await linkedEntityIDs(for: .note, id: id)
            try await searchIndex.upsertDocument(
                sourceType: .note,
                sourceID: id,
                title: note.displayTitle,
                body: note.body,
                entityIDs: entityIDs,
                updatedAt: note.updatedAt
            )
        }
        try await searchIndex.pruneDocuments(sourceType: .note, keeping: validIDs)
    }

    func syncTodos(_ lists: [TodoList]) async throws {
        var validIDs = Set<String>()
        for list in lists {
            for item in list.items {
                let id = item.id.uuidString
                validIDs.insert(id)
                let entityIDs = try await linkedEntityIDs(for: .todo, id: id)
                let statusText = item.isDone ? "Completed to-do" : "Open to-do"
                try await searchIndex.upsertDocument(
                    sourceType: .todo,
                    sourceID: id,
                    title: item.title,
                    body: "\(statusText) in list \(list.title)",
                    entityIDs: entityIDs,
                    updatedAt: item.completedAt ?? item.createdAt
                )
            }
        }
        try await searchIndex.pruneDocuments(sourceType: .todo, keeping: validIDs)
    }

    func syncArtifactFiles() async throws {
        let artifacts = fileStore.listArtifacts()
        var validIDs = Set<String>()
        for file in artifacts {
            validIDs.insert(file.relativePath)
            let entityIDs = try await linkedEntityIDs(for: .file, id: file.relativePath)
            try await searchIndex.upsertDocument(
                sourceType: .file,
                sourceID: file.relativePath,
                title: file.title,
                body: file.content,
                entityIDs: entityIDs,
                updatedAt: file.updatedAt
            )
        }
        try await searchIndex.pruneDocuments(sourceType: .file, keeping: validIDs)
    }

    // MARK: - Export

    struct ExportArchive: Codable, Sendable {
        let exportedAt: Date
        let schemaVersion: Int64
        let entities: [AssistantEntity]
        let memories: [AssistantMemory]
        let reminders: [AssistantReminder]
        let links: [AssistantLink]
    }

    func exportBackup() async throws -> URL {
        let allEntities = try await listEntities(includeArchived: true)
        let allMemories = try await listMemories(includeArchived: true, limit: 10_000)
        let allReminders = try await listReminders(limit: 10_000)
        let linkRows = try await database.query(
            "SELECT id, from_type, from_id, to_type, to_id, relation, confidence, created_at FROM links;"
        )
        let allLinks = linkRows.compactMap(decodeLink)
        let archive = ExportArchive(
            exportedAt: Date(),
            schemaVersion: try await database.schemaVersion(),
            entities: allEntities,
            memories: allMemories,
            reminders: allReminders,
            links: allLinks
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(archive)
        return try fileStore.writeExportBackup(data: data)
    }

    // MARK: - Row Decoders

    private func decodeEntity(_ row: SQLiteRow) -> AssistantEntity? {
        guard let id = row.string("id"),
              let kindRaw = row.string("kind"),
              let kind = EntityKind(rawValue: kindRaw),
              let name = row.string("name") else { return nil }
        let aliases: [String] = decodeJSON(row.string("aliases_json")) ?? []
        let status = EntityStatus(rawValue: row.string("status") ?? "") ?? .active
        return AssistantEntity(
            id: id,
            kind: kind,
            name: name,
            aliases: aliases,
            summary: row.string("summary") ?? "",
            status: status,
            colorHex: row.string("color_hex"),
            iconName: row.string("icon_name"),
            createdAt: row.date("created_at") ?? Date(),
            updatedAt: row.date("updated_at") ?? Date()
        )
    }

    private func decodeMemory(_ row: SQLiteRow) -> AssistantMemory? {
        guard let id = row.string("id"),
              let kindRaw = row.string("kind"),
              let kind = MemoryKind(rawValue: kindRaw),
              let content = row.string("content") else { return nil }
        return AssistantMemory(
            id: id,
            kind: kind,
            title: row.string("title") ?? "",
            content: content,
            sourceTurnID: row.string("source_turn_id"),
            importance: row.int("importance") ?? 1,
            archived: row.bool("archived"),
            createdAt: row.date("created_at") ?? Date(),
            updatedAt: row.date("updated_at") ?? Date()
        )
    }

    private func decodeReminder(_ row: SQLiteRow) -> AssistantReminder? {
        guard let id = row.string("id"),
              let kindRaw = row.string("kind"),
              let kind = ReminderKind(rawValue: kindRaw),
              let title = row.string("title"),
              let dueAt = row.date("due_at"),
              let statusRaw = row.string("status"),
              let status = ReminderStatus(rawValue: statusRaw) else { return nil }
        let recurrence: ReminderRecurrence? = decodeJSON(row.string("recurrence_json"))
        return AssistantReminder(
            id: id,
            kind: kind,
            title: title,
            notes: row.string("notes") ?? "",
            dueAt: dueAt,
            recurrence: recurrence,
            status: status,
            snoozedUntil: row.date("snoozed_until"),
            lastFiredAt: row.date("last_fired_at"),
            completedAt: row.date("completed_at"),
            jobPayloadJSON: row.string("job_payload_json"),
            createdAt: row.date("created_at") ?? Date(),
            updatedAt: row.date("updated_at") ?? Date()
        )
    }

    private func decodeLink(_ row: SQLiteRow) -> AssistantLink? {
        guard let id = row.string("id"),
              let fromTypeRaw = row.string("from_type"),
              let fromType = NodeRefType(rawValue: fromTypeRaw),
              let fromID = row.string("from_id"),
              let toTypeRaw = row.string("to_type"),
              let toType = NodeRefType(rawValue: toTypeRaw),
              let toID = row.string("to_id"),
              let relRaw = row.string("relation"),
              let relation = LinkRelation(rawValue: relRaw) else { return nil }
        return AssistantLink(
            id: id,
            fromType: fromType,
            fromID: fromID,
            toType: toType,
            toID: toID,
            relation: relation,
            confidence: row.double("confidence") ?? 1.0,
            createdAt: row.date("created_at") ?? Date()
        )
    }

    private func decodeProposal(_ row: SQLiteRow) -> AssistantProposal? {
        guard let id = row.string("id"),
              let batchID = row.string("batch_id"),
              let actionRaw = row.string("action_type"),
              let actionType = ProposalActionType(rawValue: actionRaw),
              let title = row.string("title"),
              let statusRaw = row.string("status"),
              let status = ProposalStatus(rawValue: statusRaw) else { return nil }
        let payload: ProposalPayload = decodeJSON(row.string("payload_json")) ?? ProposalPayload()
        let links: [String] = decodeJSON(row.string("target_links_json")) ?? []
        return AssistantProposal(
            id: id,
            batchID: batchID,
            actionType: actionType,
            title: title,
            previewText: row.string("preview_text") ?? "",
            payload: payload,
            targetEntityNames: links,
            status: status,
            errorText: row.string("error_text"),
            createdAt: row.date("created_at") ?? Date(),
            resolvedAt: row.date("resolved_at")
        )
    }

    private func encodeJSON<T: Encodable>(_ value: T) -> String? {
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func decodeJSON<T: Decodable>(_ raw: String?) -> T? {
        guard let raw, let data = raw.data(using: .utf8) else { return nil }
        return try? decoder.decode(T.self, from: data)
    }
}
