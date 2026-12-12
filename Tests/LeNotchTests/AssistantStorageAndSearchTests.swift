import Foundation
import XCTest
@testable import Lenotch

/// Deterministic offline embedder assigning orthogonal unit basis vectors to semantic clusters
/// so hybrid lexical + semantic RRF tests remain 100% reproducible without ML model downloads.
private struct DeterministicTestEmbedder: AssistantEmbedder {
    let modelID = "test-basis-v1"

    func embed(_ text: String) -> [Float]? {
        let lower = text.lowercased()
        // 4 semantic clusters:
        // [0] finance / billing / taxes / invoices
        // [1] travel / flights / airport / passport
        // [2] engineering / swift / metal / architecture
        // [3] health / dentist / workout / running
        var v: [Float] = [0.01, 0.01, 0.01, 0.01]
        if lower.contains("tax") || lower.contains("invoice") || lower.contains("billing") || lower.contains("quarterly") || lower.contains("accountant") {
            v[0] += 1.0
        }
        if lower.contains("flight") || lower.contains("airport") || lower.contains("tokyo") || lower.contains("itinerary") || lower.contains("passport") {
            v[1] += 1.0
        }
        if lower.contains("swift") || lower.contains("metal") || lower.contains("shader") || lower.contains("sqlite") || lower.contains("architecture") {
            v[2] += 1.0
        }
        if lower.contains("dentist") || lower.contains("run") || lower.contains("marathon") || lower.contains("clinic") {
            v[3] += 1.0
        }
        var normalized = v
        return NaturalLanguageEmbedder.l2Normalize(&normalized) ? normalized : nil
    }
}

final class AssistantStorageAndSearchTests: XCTestCase {
    private func makeTempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lenotch-assistant-storage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - SQLite Migrations, WAL, Foreign Keys & Corruption Recovery

    func testDatabaseMigratesEnablesWALAndCascadesForeignKeys() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let fileStore = AssistantFileStore(rootURL: root)
        let db = try AssistantDatabase(fileStore: fileStore)

        let version = try await db.query("PRAGMA user_version;").first?.int64("user_version")
        XCTAssertEqual(version, AssistantDatabase.currentSchemaVersion)

        let journalMode = try await db.query("PRAGMA journal_mode;").first?.string("journal_mode")?.lowercased()
        XCTAssertEqual(journalMode, "wal")

        let fk = try await db.query("PRAGMA foreign_keys;").first?.int64("foreign_keys")
        XCTAssertEqual(fk, 1)

        let store = AssistantGraphStore(database: db, fileStore: fileStore, embedder: DeterministicTestEmbedder())
        let batch = AssistantProposalBatch(id: "batch-1", rawInput: "test dump", summary: "Summary")
        let proposal = AssistantProposal(
            id: "prop-1",
            batchID: "batch-1",
            actionType: .saveMemory,
            title: "Remember X",
            previewText: "Detail X",
            payload: ProposalPayload(title: "Remember X", body: "Detail X")
        )
        try await store.saveProposalBatch(batch, proposals: [proposal])
        let before = try await store.proposals(inBatch: "batch-1")
        XCTAssertEqual(before.count, 1)

        try await db.execute("DELETE FROM proposal_batches WHERE id = ?;", bindings: [.text("batch-1")])
        let after = try await store.proposals(inBatch: "batch-1")
        XCTAssertTrue(after.isEmpty, "Deleting a proposal_batch must cascade-delete its child proposals")
    }

    func testCorruptedDatabaseIsBackedUpAndRecoveredCleanly() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let fileStore = AssistantFileStore(rootURL: root)
        try fileStore.ensureDirectories()
        try Data("NOT A VALID SQLITE DATABASE HEADER CORRUPT BYTES!!!".utf8)
            .write(to: fileStore.databaseURL, options: .atomic)

        let db = try AssistantDatabase(fileStore: fileStore)
        let backupURL = await db.recoveredBackupURL
        XCTAssertNotNil(backupURL, "Corrupted DB should be preserved under backups/")
        if let backupURL {
            XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))
            XCTAssertTrue(backupURL.path.hasPrefix(fileStore.backupsDirectory.path))
        }

        // Fresh DB is immediately usable.
        let version = try await db.query("PRAGMA user_version;").first?.int64("user_version")
        XCTAssertEqual(version, AssistantDatabase.currentSchemaVersion)
    }

    // MARK: - Sandboxed File Store & Screenshot TTL

    func testFileStoreEnforcesSandboxAndPrunesExpiredScreenshots() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AssistantFileStore(rootURL: root)
        let saved = try store.writeArtifact(relativePath: "research/swift-concurrency.md", content: "# Notes\nActors rock.")
        XCTAssertTrue(saved.path.hasPrefix(store.filesDirectory.resolvingSymlinksInPath().path))
        XCTAssertEqual(try store.readArtifact(relativePath: "research/swift-concurrency.md"), "# Notes\nActors rock.")

        // Path traversal & absolute paths must be rejected.
        for illegal in [
            "../outside.md",
            "research/../../outside.md",
            "/etc/passwd",
            "~/secret.txt",
            "bad\0name.md",
            "./dot.md",
            "",
        ] {
            XCTAssertThrowsError(try store.resolveArtifactURL(relativePath: illegal), "Must reject illegal path: \(illegal)")
        }

        // Oversized artifact (>2 MB) must be rejected.
        let huge = String(repeating: "a", count: AssistantFileStore.maxArtifactBytes + 16)
        XCTAssertThrowsError(try store.writeArtifact(relativePath: "research/huge.md", content: huge))

        // Screenshot retention pruning.
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let oldRel = try store.saveScreenshot(Data([0xFF, 0xD8, 0xFF, 0xD9]), now: now.addingTimeInterval(-10 * 86_400))
        let freshRel = try store.saveScreenshot(Data([0xFF, 0xD8, 0xFF, 0xD9]), now: now)
        if let oldURL = store.screenshotURL(relativePath: oldRel) {
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-10 * 86_400)], ofItemAtPath: oldURL.path)
        }
        let pruned = store.pruneScreenshots(olderThanDays: 7, now: now)
        XCTAssertEqual(pruned, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.screenshotURL(relativePath: oldRel)!.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.screenshotURL(relativePath: freshRel)!.path))
    }

    // MARK: - Knowledge Graph Deduplication & Notes/Todo Bridge

    @MainActor
    func testEntityDeduplicationLinksAndNotesTodoBridge() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let fileStore = AssistantFileStore(rootURL: root)
        let db = try AssistantDatabase(inMemory: true)
        let store = AssistantGraphStore(database: db, fileStore: fileStore, embedder: DeterministicTestEmbedder())

        let first = try await store.upsertEntity(AssistantEntity(
            kind: .project,
            name: "LeNotch",
            aliases: ["Liquid Notch"],
            summary: "macOS notch assistant"
        ))
        let dup = try await store.upsertEntity(AssistantEntity(
            kind: .project,
            name: "  lenotch  ",
            aliases: ["LN"],
            summary: ""
        ))
        XCTAssertEqual(first.id, dup.id, "Normalized-name collision must deduplicate into the existing entity")
        XCTAssertEqual(Set(dup.aliases), Set(["Liquid Notch", "LN"]))
        XCTAssertEqual(dup.summary, "macOS notch assistant")

        let resolvedByAlias = try await store.resolveEntity(nameOrID: "liquid notch")
        XCTAssertEqual(resolvedByAlias?.id, first.id)

        // NotesStore & TodoStore observer bridge + entityGraph aggregation.
        let notesDir = root.appendingPathComponent("notes", isDirectory: true)
        let todoDir = root.appendingPathComponent("todos", isDirectory: true)
        let notesStore = NotesStore(storageURL: notesDir.appendingPathComponent("notes.json"))
        let todoStore = TodoStore(storageURL: todoDir.appendingPathComponent("todos.json"))

        var notesObserverFired = 0
        let noteToken = notesStore.addObserver { notesObserverFired += 1 }
        defer { notesStore.removeObserver(noteToken) }

        let noteID = notesStore.createNote(title: "LeNotch Architecture", body: "SQLite WAL + hybrid search", select: false)
        XCTAssertGreaterThanOrEqual(notesObserverFired, 1)

        var todoObserverFired = 0
        let todoToken = todoStore.addObserver { todoObserverFired += 1 }
        defer { todoStore.removeObserver(todoToken) }

        let taskID = try XCTUnwrap(todoStore.addItem("Ship LeNotch v2 release"))
        XCTAssertGreaterThanOrEqual(todoObserverFired, 1)

        try await store.syncNotes(notesStore.notes)
        try await store.syncTodos(todoStore.lists)

        try await store.addLink(AssistantLink(fromType: .note, fromID: noteID.uuidString, toType: .entity, toID: first.id, relation: .belongsTo))
        // Duplicate link must be deduplicated cleanly.
        try await store.addLink(AssistantLink(fromType: .note, fromID: noteID.uuidString, toType: .entity, toID: first.id, relation: .belongsTo))
        try await store.addLink(AssistantLink(fromType: .todo, fromID: taskID.uuidString, toType: .entity, toID: first.id, relation: .belongsTo))

        let mem = try await store.saveMemory(
            AssistantMemory(kind: .decision, title: "SQLite choice", content: "Use system sqlite3 with zero third-party DB deps."),
            linkedEntityIDs: [first.id]
        )

        let graph = try await store.entityGraph(nameOrID: "LeNotch", notes: notesStore.notes, todoLists: todoStore.lists)
        XCTAssertEqual(graph?.entity.id, first.id)
        XCTAssertEqual(graph?.notes.map(\.id), [noteID.uuidString])
        XCTAssertEqual(graph?.todos.map(\.id), [taskID.uuidString])
        XCTAssertEqual(graph?.memories.map(\.id), [mem.id])

        // Deleting entity cleans up its links cleanly.
        try await store.deleteEntity(id: first.id)
        let remainingLinks = try await store.links(involving: .entity, id: first.id)
        XCTAssertTrue(remainingLinks.isEmpty)
    }

    // MARK: - Hybrid Search (FTS5 BM25 + vDSP Cosine RRF + Graph/Recency Boost + Injection Safety)

    func testHybridSearchCombinesLexicalSemanticGraphBoostAndRecencySafely() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let fileStore = AssistantFileStore(rootURL: root)
        let db = try AssistantDatabase(inMemory: true)
        let store = AssistantGraphStore(database: db, fileStore: fileStore, embedder: DeterministicTestEmbedder())
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        let taxEntity = try await store.upsertEntity(AssistantEntity(kind: .area, name: "Finance", createdAt: now))

        // Doc A: pure semantic match for "accountant" (no exact word "accountant", shares finance embedding cluster).
        let semanticOnly = try await store.saveMemory(
            AssistantMemory(
                id: "mem-semantic",
                kind: .fact,
                title: "Quarterly billing checklist",
                content: "Send Q3 invoices and receipts for tax filing.",
                createdAt: now.addingTimeInterval(-3600),
                updatedAt: now.addingTimeInterval(-3600)
            ),
            linkedEntityIDs: [taxEntity.id]
        )

        // Doc B: lexical + semantic match for "accountant" AND linked to Finance entity.
        let bothSignals = try await store.saveMemory(
            AssistantMemory(
                id: "mem-both",
                kind: .fact,
                title: "Accountant contact",
                content: "Email our accountant about quarterly tax invoice review.",
                createdAt: now,
                updatedAt: now
            ),
            linkedEntityIDs: [taxEntity.id]
        )

        // Doc C: unrelated travel doc.
        _ = try await store.saveMemory(
            AssistantMemory(
                id: "mem-travel",
                kind: .fact,
                title: "Tokyo flight itinerary",
                content: "Renew passport before airport departure.",
                createdAt: now,
                updatedAt: now
            )
        )

        let hits = try await store.search(query: "accountant", limit: 10)
        XCTAssertEqual(hits.first?.sourceID, bothSignals.id, "Doc matching both FTS5 + vDSP cosine must rank #1 via RRF")
        XCTAssertTrue(hits.contains(where: { $0.sourceID == semanticOnly.id }),
                      "Semantic-only finance doc must still be retrieved via vDSP cosine similarity even without exact lexical token")
        XCTAssertFalse(hits.prefix(2).contains(where: { $0.sourceID == "mem-travel" }))

        // Recency tie-breaker on identical text content.
        try await store.searchIndex.upsertDocument(
            sourceType: .note,
            sourceID: "older-doc",
            title: "Metal shader notes",
            body: "Swift Metal architecture notes",
            updatedAt: now.addingTimeInterval(-90 * 86_400)
        )
        try await store.searchIndex.upsertDocument(
            sourceType: .note,
            sourceID: "newer-doc",
            title: "Metal shader notes",
            body: "Swift Metal architecture notes",
            updatedAt: now
        )
        let recencyHits = try await store.searchIndex.search(query: "Metal shader", sourceTypes: [.note], limit: 5, now: now)
        XCTAssertEqual(recencyHits.first?.sourceID, "newer-doc", "Newer document wins recency boost tie-breaker")

        // Entity scope filtering.
        let scoped = try await store.search(query: "invoice", scopeEntityNameOrID: "Finance", limit: 10)
        XCTAssertFalse(scoped.isEmpty)
        XCTAssertTrue(scoped.allSatisfy { $0.sourceID == semanticOnly.id || $0.sourceID == bothSignals.id || $0.sourceID == taxEntity.id })

        // FTS5 special operators & diacritics must NEVER throw SQLite syntax errors.
        for nastyQuery in [
            "\"unterminated quote OR (foo)* NEAR/3",
            "café résumé naïve — *** :::",
            "NOT AND OR () ^ $",
        ] {
            _ = try await store.search(query: nastyQuery, limit: 5)
        }
    }
}
