import Accelerate
import Foundation
import NaturalLanguage

/// Generates L2-normalized dense sentence embeddings for hybrid semantic search.
protocol AssistantEmbedder: Sendable {
    var modelID: String { get }
    func embed(_ text: String) -> [Float]?
}

/// Tier-1 zero-download on-device embedder backed by Apple's NaturalLanguage framework.
/// Automatically detects the text's language and falls back gracefully when sentence embeddings are unavailable.
final class NaturalLanguageEmbedder: AssistantEmbedder, @unchecked Sendable {
    let modelID = "apple-nl-sentence-v1"
    private let lock = NSLock()
    private var cache: [NLLanguage: NLEmbedding?] = [:]

    func embed(_ text: String) -> [Float]? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let sample = String(cleaned.prefix(1500))
        let language = Self.detectLanguage(sample)
        guard let embedding = embeddingFor(language) ?? (language != .english ? embeddingFor(.english) : nil) else {
            return nil
        }
        guard let doubles = embedding.vector(for: sample), !doubles.isEmpty else { return nil }
        var floats = doubles.map(Float.init)
        return Self.l2Normalize(&floats) ? floats : nil
    }

    private func embeddingFor(_ language: NLLanguage) -> NLEmbedding? {
        lock.lock()
        if let existing = cache[language] {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let resolved = NLEmbedding.sentenceEmbedding(for: language)
        lock.lock()
        cache[language] = resolved
        lock.unlock()
        return resolved
    }

    private static func detectLanguage(_ text: String) -> NLLanguage {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return recognizer.dominantLanguage ?? .english
    }

    static func l2Normalize(_ vector: inout [Float]) -> Bool {
        guard !vector.isEmpty else { return false }
        var sumSq: Float = 0
        vDSP_dotpr(vector, 1, vector, 1, &sumSq, vDSP_Length(vector.count))
        let norm = sqrt(sumSq)
        guard norm.isFinite, norm > 1e-8 else { return false }
        var inv = 1.0 / norm
        vDSP_vsmul(vector, 1, &inv, &vector, 1, vDSP_Length(vector.count))
        return true
    }
}

/// Unified lexical (SQLite FTS5 BM25) + semantic (Accelerate `vDSP_dotpr` cosine similarity) hybrid search index
/// fused via Reciprocal Rank Fusion (RRF) with entity-graph and recency boosts.
actor AssistantSearchIndex {
    struct IndexedDocument: Sendable {
        let docID: String
        let sourceType: NodeRefType
        let sourceID: String
        let title: String
        let body: String
        let entityIDs: [String]
        let updatedAt: Date
    }

    private struct VectorCache {
        var modelID: String = ""
        var dimensions: Int = 0
        var docIDs: [String] = []
        /// Contiguous row-major normalized Float32 matrix (`docIDs.count * dimensions`).
        var matrix: [Float] = []
        var loaded = false
    }

    private let db: AssistantDatabase
    private let embedder: any AssistantEmbedder
    private var vectors = VectorCache()

    static let rrfK: Double = 60.0

    init(database: AssistantDatabase, embedder: any AssistantEmbedder = NaturalLanguageEmbedder()) {
        self.db = database
        self.embedder = embedder
    }

    static func docID(type: NodeRefType, id: String) -> String {
        "\(type.rawValue):\(id)"
    }

    // MARK: - Indexing

    func upsertDocument(
        sourceType: NodeRefType,
        sourceID: String,
        title: String,
        body: String,
        entityIDs: [String] = [],
        updatedAt: Date = Date()
    ) async throws {
        let docID = Self.docID(type: sourceType, id: sourceID)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let entityJSON = (try? String(data: JSONEncoder().encode(Array(Set(entityIDs)).sorted()), encoding: .utf8)) ?? "[]"

        try await db.withTransaction { tx in
            try tx.execute(
                """
                INSERT INTO search_documents(doc_id, source_type, source_id, title, body, entity_ids_json, updated_at)
                VALUES(?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(doc_id) DO UPDATE SET
                    title = excluded.title,
                    body = excluded.body,
                    entity_ids_json = excluded.entity_ids_json,
                    updated_at = excluded.updated_at;
                """,
                bindings: [
                    .text(docID),
                    .text(sourceType.rawValue),
                    .text(sourceID),
                    .text(cleanTitle),
                    .text(cleanBody),
                    .text(entityJSON),
                    .double(updatedAt.timeIntervalSince1970),
                ]
            )
            try tx.execute("DELETE FROM search_fts WHERE doc_id = ?;", bindings: [.text(docID)])
            try tx.execute(
                "INSERT INTO search_fts(doc_id, title, body) VALUES(?, ?, ?);",
                bindings: [.text(docID), .text(cleanTitle), .text(cleanBody)]
            )
        }

        // Compute and store normalized embedding vector.
        let combined = [cleanTitle, cleanBody].filter { !$0.isEmpty }.joined(separator: "\n")
        if var vector = embedder.embed(combined), NaturalLanguageEmbedder.l2Normalize(&vector) {
            let blob = Self.packFloat32(vector)
            try await db.execute(
                """
                INSERT INTO embeddings(doc_id, model_id, dimensions, vector, norm, updated_at)
                VALUES(?, ?, ?, ?, ?, ?)
                ON CONFLICT(doc_id) DO UPDATE SET
                    model_id = excluded.model_id,
                    dimensions = excluded.dimensions,
                    vector = excluded.vector,
                    norm = excluded.norm,
                    updated_at = excluded.updated_at;
                """,
                bindings: [
                    .text(docID),
                    .text(embedder.modelID),
                    .integer(Int64(vector.count)),
                    .blob(blob),
                    .double(1.0),
                    .double(updatedAt.timeIntervalSince1970),
                ]
            )
            updateCachedVector(docID: docID, vector: vector, modelID: embedder.modelID)
        }
    }

    func removeDocument(sourceType: NodeRefType, sourceID: String) async throws {
        let docID = Self.docID(type: sourceType, id: sourceID)
        try await db.withTransaction { tx in
            try tx.execute("DELETE FROM search_documents WHERE doc_id = ?;", bindings: [.text(docID)])
            try tx.execute("DELETE FROM search_fts WHERE doc_id = ?;", bindings: [.text(docID)])
            try tx.execute("DELETE FROM embeddings WHERE doc_id = ?;", bindings: [.text(docID)])
        }
        removeCachedVector(docID: docID)
    }

    /// Removes indexed docs of `sourceType` whose `sourceID` is no longer in `validIDs` (used when syncing Notes/Todos).
    func pruneDocuments(sourceType: NodeRefType, keeping validIDs: Set<String>) async throws {
        let rows = try await db.query(
            "SELECT source_id FROM search_documents WHERE source_type = ?;",
            bindings: [.text(sourceType.rawValue)]
        )
        for row in rows {
            guard let id = row.string("source_id"), !validIDs.contains(id) else { continue }
            try await removeDocument(sourceType: sourceType, sourceID: id)
        }
    }

    // MARK: - Hybrid Search (FTS5 BM25 + vDSP Cosine RRF + Graph/Recency Boost)

    func search(
        query rawQuery: String,
        sourceTypes: Set<NodeRefType>? = nil,
        scopeEntityID: String? = nil,
        boostEntityIDs: Set<String> = [],
        entityNamesByID: [String: String] = [:],
        limit: Int = 12,
        now: Date = Date()
    ) async throws -> [AssistantSearchHit] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // 1. Lexical top-30 via FTS5 BM25.
        let ftsMatches = try await ftsSearch(query: trimmed, limit: 30)

        // 2. Semantic top-30 via Accelerate vDSP cosine similarity.
        let vecMatches = try await vectorSearch(query: trimmed, limit: 30)

        // 3. Collect candidate doc IDs (plus substring fallback for short CJK/partial queries).
        var ftsRankByDoc: [String: Int] = [:]
        for (index, docID) in ftsMatches.enumerated() { ftsRankByDoc[docID] = index + 1 }
        var vecRankByDoc: [String: Int] = [:]
        var vecSimByDoc: [String: Float] = [:]
        for (index, item) in vecMatches.enumerated() {
            vecRankByDoc[item.docID] = index + 1
            vecSimByDoc[item.docID] = item.similarity
        }

        var candidateIDs = Array(Set(ftsMatches).union(vecMatches.map(\.docID)))
        if candidateIDs.isEmpty {
            let fallback = try await substringFallbackSearch(query: trimmed, limit: 20)
            for (index, docID) in fallback.enumerated() { ftsRankByDoc[docID] = index + 1 }
            candidateIDs = fallback
        }
        guard !candidateIDs.isEmpty else { return [] }

        // 4. Load metadata for candidates and compute RRF + graph + recency scores.
        let placeholders = Array(repeating: "?", count: candidateIDs.count).joined(separator: ", ")
        let rows = try await db.query(
            """
            SELECT doc_id, source_type, source_id, title, body, entity_ids_json, updated_at
            FROM search_documents
            WHERE doc_id IN (\(placeholders));
            """,
            bindings: candidateIDs.map { .text($0) }
        )

        let normalizedQuery = AssistantEntity.normalize(trimmed)
        var effectiveBoostEntities = boostEntityIDs
        for (entityID, name) in entityNamesByID {
            let norm = AssistantEntity.normalize(name)
            if !norm.isEmpty && normalizedQuery.contains(norm) {
                effectiveBoostEntities.insert(entityID)
            }
        }
        if let scopeEntityID { effectiveBoostEntities.insert(scopeEntityID) }

        var hits: [AssistantSearchHit] = []
        for row in rows {
            guard let docID = row.string("doc_id"),
                  let typeRaw = row.string("source_type"),
                  let sourceType = NodeRefType(rawValue: typeRaw),
                  let sourceID = row.string("source_id") else { continue }

            if let sourceTypes, !sourceTypes.contains(sourceType) { continue }

            let title = row.string("title") ?? ""
            let body = row.string("body") ?? ""
            let updatedAt = row.date("updated_at") ?? now
            let entityIDs = Self.decodeStringArray(row.string("entity_ids_json"))

            if let scopeEntityID {
                let isTargetEntity = (sourceType == .entity && sourceID == scopeEntityID)
                if !isTargetEntity && !entityIDs.contains(scopeEntityID) { continue }
            }

            let ftsScore = ftsRankByDoc[docID].map { 1.0 / (Self.rrfK + Double($0)) } ?? 0
            let vecScore: Double
            if let rank = vecRankByDoc[docID], let sim = vecSimByDoc[docID], sim > 0.15 {
                vecScore = 1.0 / (Self.rrfK + Double(rank))
            } else {
                vecScore = 0
            }
            guard ftsScore > 0 || vecScore > 0 else { continue }

            var graphBoost = 0.0
            if !effectiveBoostEntities.isEmpty {
                let overlap = effectiveBoostEntities.intersection(entityIDs).count
                let directMatch = (sourceType == .entity && effectiveBoostEntities.contains(sourceID)) ? 1 : 0
                if overlap + directMatch > 0 {
                    graphBoost = 0.008 * Double(min(overlap + directMatch, 3))
                }
            }

            let ageDays = max(0, now.timeIntervalSince(updatedAt) / 86_400.0)
            let recencyBoost = 0.003 * exp(-ageDays / 30.0)
            let totalScore = ftsScore + vecScore + graphBoost + recencyBoost

            let snippet = Self.makeSnippet(body: body, title: title, query: trimmed)
            let names = entityIDs.compactMap { entityNamesByID[$0] }
            hits.append(AssistantSearchHit(
                docID: docID,
                sourceType: sourceType,
                sourceID: sourceID,
                title: title.isEmpty ? sourceType.rawValue.capitalized : title,
                snippet: snippet,
                score: totalScore,
                entityNames: names,
                updatedAt: updatedAt
            ))
        }

        hits.sort {
            if abs($0.score - $1.score) > 1e-9 { return $0.score > $1.score }
            return $0.updatedAt > $1.updatedAt
        }
        return Array(hits.prefix(max(1, limit)))
    }

    // MARK: - FTS5 & Vector Internals

    private func ftsSearch(query: String, limit: Int) async throws -> [String] {
        guard let ftsQuery = Self.buildFTS5Query(query) else { return [] }
        let rows = try await db.query(
            """
            SELECT doc_id, bm25(search_fts, 2.0, 1.0) AS rank
            FROM search_fts
            WHERE search_fts MATCH ?
            ORDER BY rank ASC
            LIMIT ?;
            """,
            bindings: [.text(ftsQuery), .integer(Int64(limit))]
        )
        return rows.compactMap { $0.string("doc_id") }
    }

    private func substringFallbackSearch(query: String, limit: Int) async throws -> [String] {
        let escaped = query.replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        let pattern = "%\(escaped)%"
        let rows = try await db.query(
            """
            SELECT doc_id FROM search_documents
            WHERE title LIKE ? ESCAPE '\\' OR body LIKE ? ESCAPE '\\'
            ORDER BY updated_at DESC
            LIMIT ?;
            """,
            bindings: [.text(pattern), .text(pattern), .integer(Int64(limit))]
        )
        return rows.compactMap { $0.string("doc_id") }
    }

    private func vectorSearch(query: String, limit: Int) async throws -> [(docID: String, similarity: Float)] {
        guard var queryVec = embedder.embed(query), NaturalLanguageEmbedder.l2Normalize(&queryVec) else {
            return []
        }
        try await ensureVectorCacheLoaded(expectedModelID: embedder.modelID, expectedDimensions: queryVec.count)
        guard vectors.dimensions == queryVec.count, !vectors.docIDs.isEmpty else { return [] }

        let dim = vectors.dimensions
        let count = vectors.docIDs.count
        var scored: [(docID: String, similarity: Float)] = []
        scored.reserveCapacity(count)

        vectors.matrix.withUnsafeBufferPointer { matPtr in
            queryVec.withUnsafeBufferPointer { qPtr in
                guard let mBase = matPtr.baseAddress, let qBase = qPtr.baseAddress else { return }
                for row in 0..<count {
                    var dot: Float = 0
                    vDSP_dotpr(mBase.advanced(by: row * dim), 1, qBase, 1, &dot, vDSP_Length(dim))
                    if dot.isFinite, dot > 0 {
                        scored.append((vectors.docIDs[row], dot))
                    }
                }
            }
        }

        scored.sort { $0.similarity > $1.similarity }
        return Array(scored.prefix(limit))
    }

    private func ensureVectorCacheLoaded(expectedModelID: String, expectedDimensions: Int) async throws {
        if vectors.loaded, vectors.modelID == expectedModelID,
           (vectors.dimensions == 0 || vectors.dimensions == expectedDimensions) {
            return
        }
        let rows = try await db.query(
            """
            SELECT doc_id, dimensions, vector FROM embeddings
            WHERE model_id = ? AND dimensions = ?;
            """,
            bindings: [.text(expectedModelID), .integer(Int64(expectedDimensions))]
        )
        var docIDs: [String] = []
        var matrix: [Float] = []
        docIDs.reserveCapacity(rows.count)
        matrix.reserveCapacity(rows.count * expectedDimensions)

        for row in rows {
            guard let docID = row.string("doc_id"),
                  let blob = row.blob("vector"),
                  let vec = Self.unpackFloat32(blob, expectedCount: expectedDimensions) else { continue }
            docIDs.append(docID)
            matrix.append(contentsOf: vec)
        }
        vectors = VectorCache(
            modelID: expectedModelID,
            dimensions: expectedDimensions,
            docIDs: docIDs,
            matrix: matrix,
            loaded: true
        )
    }

    private func updateCachedVector(docID: String, vector: [Float], modelID: String) {
        guard vectors.loaded, vectors.modelID == modelID else { return }
        if vectors.dimensions == 0 { vectors.dimensions = vector.count }
        guard vectors.dimensions == vector.count else { return }
        if let index = vectors.docIDs.firstIndex(of: docID) {
            let offset = index * vectors.dimensions
            vectors.matrix.replaceSubrange(offset..<(offset + vectors.dimensions), with: vector)
        } else {
            vectors.docIDs.append(docID)
            vectors.matrix.append(contentsOf: vector)
        }
    }

    private func removeCachedVector(docID: String) {
        guard vectors.loaded, let index = vectors.docIDs.firstIndex(of: docID), vectors.dimensions > 0 else { return }
        let offset = index * vectors.dimensions
        vectors.docIDs.remove(at: index)
        vectors.matrix.removeSubrange(offset..<(offset + vectors.dimensions))
    }

    // MARK: - Helpers

    /// Sanitizes free-form user queries into safe FTS5 prefix expressions so special characters never throw syntax errors.
    static func buildFTS5Query(_ raw: String) -> String? {
        let tokens = raw
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }
        let limited = Array(tokens.prefix(12))
        if limited.count == 1 {
            return "\"\(limited[0])\"*"
        }
        return limited.map { "\"\($0)\"*" }.joined(separator: " OR ")
    }

    static func makeSnippet(body: String, title: String, query: String) -> String {
        let source = body.isEmpty ? title : body
        let cleaned = source.replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard cleaned.count > 140 else { return cleaned }
        let terms = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let lower = cleaned.lowercased()
        for term in terms where term.count >= 2 {
            if let range = lower.range(of: term) {
                let offset = lower.distance(from: lower.startIndex, to: range.lowerBound)
                let startOffset = max(0, offset - 40)
                let startIdx = cleaned.index(cleaned.startIndex, offsetBy: startOffset)
                let endOffset = min(cleaned.count, startOffset + 140)
                let endIdx = cleaned.index(cleaned.startIndex, offsetBy: endOffset)
                let prefix = startOffset > 0 ? "…" : ""
                let suffix = endOffset < cleaned.count ? "…" : ""
                return prefix + String(cleaned[startIdx..<endIdx]) + suffix
            }
        }
        return String(cleaned.prefix(140)) + "…"
    }

    static func packFloat32(_ vector: [Float]) -> Data {
        vector.withUnsafeBytes { Data($0) }
    }

    static func unpackFloat32(_ data: Data, expectedCount: Int) -> [Float]? {
        guard data.count == expectedCount * MemoryLayout<Float>.stride else { return nil }
        var output = [Float](repeating: 0, count: expectedCount)
        _ = output.withUnsafeMutableBytes { dst in
            data.copyBytes(to: dst)
        }
        return output
    }

    private static func decodeStringArray(_ raw: String?) -> [String] {
        guard let raw, let data = raw.data(using: .utf8),
              let arr = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return arr
    }
}
