import Foundation

/// Connected ChatGPT provider targeting `https://chatgpt.com/backend-api/codex/responses` using LeNotch's
/// independent `ChatGPTAccount` OAuth session, defaulting to `gpt-6-luna` with hosted `web_search`,
/// multimodal `input_image` attachments, and multi-hop function calling (capped at 6 hops).
final class ChatGPTAssistantProvider: AssistantModelProvider, @unchecked Sendable {
    typealias CredentialsLoader = @Sendable (_ forceRefresh: Bool) async throws -> ChatGPTCredentials
    typealias ByteStreamTransport = @Sendable (URLRequest) async throws -> (AsyncThrowingStream<UInt8, Error>, HTTPURLResponse)

    enum ProviderError: LocalizedError, Equatable {
        case unauthorized
        case http(Int, String)
        case empty
        case tooLong
        case incomplete

        var errorDescription: String? {
            switch self {
            case .unauthorized: "ChatGPT sign-in expired. Reconnect in Setup → AI & Agents."
            case .http(let code, let detail): detail.isEmpty ? "ChatGPT returned HTTP \(code)." : detail
            case .empty: "ChatGPT returned an empty reply. Try again."
            case .tooLong: "Response exceeded maximum assistant length."
            case .incomplete: "ChatGPT disconnected before finishing. Try again."
            }
        }
    }

    static let endpoint = URL(string: "https://chatgpt.com/backend-api/codex/responses")!
    static let maxToolHops = 6
    static let maxImageBytes = 512 * 1024

    let id = "chatgpt"
    let modelID: String
    let supportsVision = true
    let supportsHostedWebSearch = true

    private let sessionID: String
    private let loadCredentials: CredentialsLoader
    private let transport: ByteStreamTransport
    private let urlSession: URLSession

    init(
        modelID: String = AssistantPreferences.defaultChatGPTModel,
        sessionID: String = UUID().uuidString,
        loadCredentials: CredentialsLoader? = nil,
        transport: ByteStreamTransport? = nil
    ) {
        self.modelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? AssistantPreferences.defaultChatGPTModel
            : modelID
        self.sessionID = sessionID
        self.loadCredentials = loadCredentials ?? { forceRefresh in
            try await MainActor.run { ChatGPTAccount.shared }.validCredentials(forceRefresh: forceRefresh)
        }
        let session = URLSession(
            configuration: .ephemeral,
            delegate: ChatGPTAssistantNoRedirects(),
            delegateQueue: nil
        )
        self.urlSession = session
        self.transport = transport ?? { request in
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw ProviderError.incomplete
            }
            let stream = AsyncThrowingStream<UInt8, Error> { continuation in
                let task = Task {
                    do {
                        for try await byte in bytes {
                            try Task.checkCancellation()
                            continuation.yield(byte)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
            return (stream, http)
        }
    }

    func runTurn(
        systemPrompt: String,
        messages: [AssistantMessage],
        tools: [AssistantToolDefinition],
        attachments: [AssistantAttachment],
        executeTool: @escaping @Sendable (AssistantToolCall) async -> AssistantToolExecutionResult,
        onEvent: @escaping @MainActor @Sendable (AssistantStreamEvent) -> Void
    ) async throws -> AssistantTurnOutput {
        var inputItems = Self.buildInitialInput(messages: messages, attachments: attachments)
        var accumulatedText = ""
        var accumulatedBlocks: [AssistantUIBlock] = []
        var accumulatedSources: [AssistantWebSource] = []
        var toolSteps: [String] = []
        var emittedAnyOutput = false

        var credentials = try await loadCredentials(false)

        for hop in 0...Self.maxToolHops {
            try Task.checkCancellation()
            let request = try Self.makeRequest(
                model: modelID,
                instructions: systemPrompt,
                input: inputItems,
                tools: tools,
                sessionID: sessionID,
                credentials: credentials
            )

            let hopResult: HopOutcome
            do {
                hopResult = try await executeHop(request: request, emittedAnyOutput: &emittedAnyOutput, onEvent: onEvent)
            } catch ProviderError.unauthorized where !emittedAnyOutput {
                // Retry once with refreshed credentials only if nothing has been emitted yet.
                credentials = try await loadCredentials(true)
                let retriedRequest = try Self.makeRequest(
                    model: modelID,
                    instructions: systemPrompt,
                    input: inputItems,
                    tools: tools,
                    sessionID: sessionID,
                    credentials: credentials
                )
                hopResult = try await executeHop(request: retriedRequest, emittedAnyOutput: &emittedAnyOutput, onEvent: onEvent)
            }

            if !hopResult.text.isEmpty {
                if !accumulatedText.isEmpty { accumulatedText += "\n\n" }
                accumulatedText += hopResult.text
            }
            for source in hopResult.sources where !accumulatedSources.contains(where: { $0.urlString == source.urlString }) {
                accumulatedSources.append(source)
            }
            if !hopResult.sources.isEmpty {
                await onEvent(.webSources(accumulatedSources))
            }

            // If no function calls were requested, the turn is complete!
            if hopResult.functionCalls.isEmpty || hop == Self.maxToolHops {
                break
            }

            // Execute local tools and append `function_call` + `function_call_output` to continuation input.
            for call in hopResult.functionCalls {
                try Task.checkCancellation()
                emittedAnyOutput = true
                await onEvent(.toolStarted(name: call.name, label: Self.friendlyToolLabel(call.name)))
                let result = await executeTool(call)
                toolSteps.append(result.summary)
                await onEvent(.toolFinished(name: call.name, summary: result.summary))

                for block in result.emittedBlocks {
                    accumulatedBlocks.append(block)
                    await onEvent(.uiBlock(block))
                }
                for source in result.emittedSources where !accumulatedSources.contains(where: { $0.urlString == source.urlString }) {
                    accumulatedSources.append(source)
                }

                inputItems.append([
                    "type": "function_call",
                    "call_id": call.id,
                    "name": call.name,
                    "arguments": call.argumentsJSON,
                ])
                inputItems.append([
                    "type": "function_call_output",
                    "call_id": call.id,
                    "output": result.outputJSON,
                ])
            }
        }

        let trimmed = accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty && accumulatedBlocks.isEmpty {
            throw ProviderError.empty
        }
        return AssistantTurnOutput(
            text: trimmed,
            uiBlocks: accumulatedBlocks,
            webSources: accumulatedSources,
            toolSteps: toolSteps,
            modelID: modelID,
            providerID: id
        )
    }

    // MARK: - Single Hop SSE Execution

    private struct HopOutcome {
        var text: String
        var functionCalls: [AssistantToolCall]
        var sources: [AssistantWebSource]
    }

    private func executeHop(
        request: URLRequest,
        emittedAnyOutput: inout Bool,
        onEvent: @escaping @MainActor @Sendable (AssistantStreamEvent) -> Void
    ) async throws -> HopOutcome {
        let (stream, response) = try await transport(request)
        if response.statusCode == 401 {
            throw ProviderError.unauthorized
        }
        guard (200..<300).contains(response.statusCode) else {
            var errorData = Data()
            for try await byte in stream {
                errorData.append(byte)
                if errorData.count >= 4096 { break }
            }
            let message = ChatGPTChat.errorMessage(from: errorData)
            throw ProviderError.http(response.statusCode, message)
        }

        var decoder = ChatGPTSSEDecoder()
        var text = ""
        var lastMessageText = ""
        var completed = false
        var sources: [AssistantWebSource] = []
        var functionCalls: [AssistantToolCall] = []
        var seenCallIDs = Set<String>()

        func consume(_ payload: String) async throws {
            let parsed = Self.parseSSEEvent(payload)
            switch parsed {
            case .textDelta(let delta):
                text += delta
                if text.utf8.count > 128_000 { throw ProviderError.tooLong }
                emittedAnyOutput = true
                await onEvent(.textDelta(delta))

            case .webSearchStarted(let label):
                emittedAnyOutput = true
                await onEvent(.toolStarted(name: "web_search", label: label))

            case .functionCallStarted(let name):
                emittedAnyOutput = true
                await onEvent(.toolStarted(name: name, label: Self.friendlyToolLabel(name)))

            case .functionCallDone(let call):
                if seenCallIDs.insert(call.id).inserted {
                    functionCalls.append(call)
                }

            case .messageDone(let fullText):
                lastMessageText = fullText

            case .completed(let fullText, let calls):
                if text.isEmpty, let candidate = fullText ?? (lastMessageText.isEmpty ? nil : lastMessageText) {
                    text = candidate
                    emittedAnyOutput = true
                    await onEvent(.textDelta(candidate))
                }
                for call in calls where seenCallIDs.insert(call.id).inserted {
                    functionCalls.append(call)
                }
                completed = true

            case .finished:
                if text.isEmpty && !lastMessageText.isEmpty {
                    text = lastMessageText
                    emittedAnyOutput = true
                    await onEvent(.textDelta(lastMessageText))
                }
                completed = !text.isEmpty || !functionCalls.isEmpty

            case .failed(let message):
                throw ProviderError.http(200, message)

            case .ignored:
                break
            }

            for src in Self.extractSources(from: payload) where !sources.contains(where: { $0.urlString == src.urlString }) {
                if sources.count < 8 { sources.append(src) }
            }
        }

        for try await byte in stream {
            try Task.checkCancellation()
            if let event = try decoder.push(byte) {
                try await consume(event)
            }
            if completed { break }
        }
        if !completed, let tail = try decoder.finish() {
            try await consume(tail)
        }
        try Task.checkCancellation()
        guard completed || !text.isEmpty || !functionCalls.isEmpty else {
            throw ProviderError.incomplete
        }
        return HopOutcome(text: text, functionCalls: functionCalls, sources: sources)
    }

    // MARK: - Request & SSE Parsing (Tested)

    static func makeRequest(
        model: String,
        instructions: String,
        input: [[String: Any]],
        tools: [AssistantToolDefinition],
        sessionID: String,
        credentials: ChatGPTCredentials
    ) throws -> URLRequest {
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(credentials.accountID, forHTTPHeaderField: "ChatGPT-Account-ID")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("lenotch", forHTTPHeaderField: "originator")
        request.setValue(sessionID, forHTTPHeaderField: "session_id")
        request.timeoutInterval = 120
        request.httpBody = try requestBody(
            model: model,
            instructions: instructions,
            input: input,
            tools: tools,
            sessionID: sessionID
        )
        return request
    }

    static func requestBody(
        model: String,
        instructions: String,
        input: [[String: Any]],
        tools: [AssistantToolDefinition],
        sessionID: String
    ) throws -> Data {
        var toolArray: [[String: Any]] = [
            ["type": "web_search", "external_web_access": true],
        ]
        // Exclude local web_search when hosted web_search is enabled.
        for tool in tools where tool.name != "web_search" {
            toolArray.append(tool.openAIFunctionSchema())
        }
        let body: [String: Any] = [
            "model": model,
            "instructions": instructions,
            "input": input,
            "stream": true,
            "store": false,
            "reasoning": ["effort": "low", "summary": "auto"],
            "include": ["reasoning.encrypted_content"],
            "prompt_cache_key": sessionID,
            "tools": toolArray,
            "tool_choice": "auto",
            "parallel_tool_calls": true,
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    static func buildInitialInput(
        messages: [AssistantMessage],
        attachments: [AssistantAttachment]
    ) -> [[String: Any]] {
        var items: [[String: Any]] = []
        let recent = Array(messages.suffix(12))
        let lastUserIndex = recent.lastIndex(where: { $0.role == .user })

        for (index, message) in recent.enumerated() {
            switch message.role {
            case .user:
                var contentParts: [[String: Any]] = [
                    ["type": "input_text", "text": message.text],
                ]
                if index == lastUserIndex {
                    for attachment in attachments {
                        if let jpeg = attachment.ephemeralImageData, !jpeg.isEmpty, jpeg.count <= maxImageBytes {
                            let b64 = jpeg.base64EncodedString()
                            contentParts.append([
                                "type": "input_image",
                                "image_url": "data:image/jpeg;base64,\(b64)",
                            ])
                        }
                    }
                }
                items.append(["role": "user", "content": contentParts])
            case .assistant:
                items.append([
                    "type": "message",
                    "role": "assistant",
                    "content": [["type": "output_text", "text": message.text]],
                ])
            case .system, .tool:
                break
            }
        }
        return items
    }

    enum ParsedSSEEvent: Equatable {
        case textDelta(String)
        case webSearchStarted(String)
        case functionCallStarted(String)
        case functionCallDone(AssistantToolCall)
        case messageDone(String)
        case completed(text: String?, calls: [AssistantToolCall])
        case finished
        case failed(String)
        case ignored
    }

    static func parseSSEEvent(_ payload: String) -> ParsedSSEEvent {
        if payload == "[DONE]" { return .finished }
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return .ignored }

        switch type {
        case "response.output_text.delta":
            guard let delta = object["delta"] as? String else { return .ignored }
            return .textDelta(delta)

        case "response.output_item.added":
            guard let item = object["item"] as? [String: Any],
                  let itemType = item["type"] as? String else { return .ignored }
            if itemType == "web_search_call" {
                let action = (item["action"] as? [String: Any])?["type"] as? String
                let label = action == "open_page" ? "Reading page…" : "Searching the web…"
                return .webSearchStarted(label)
            }
            if itemType == "function_call", let name = item["name"] as? String {
                return .functionCallStarted(name)
            }
            return .ignored

        case "response.output_item.done":
            guard let item = object["item"] as? [String: Any],
                  let itemType = item["type"] as? String else { return .ignored }
            if itemType == "function_call", let call = parseFunctionCallItem(item) {
                return .functionCallDone(call)
            }
            if itemType == "message" {
                let text = extractMessageText(item)
                return text.isEmpty ? .ignored : .messageDone(text)
            }
            return .ignored

        case "response.completed":
            let output = (object["response"] as? [String: Any])?["output"] as? [[String: Any]] ?? []
            var textParts: [String] = []
            var calls: [AssistantToolCall] = []
            for item in output {
                let itemType = item["type"] as? String
                if itemType == "message" {
                    let msgText = extractMessageText(item)
                    if !msgText.isEmpty { textParts.append(msgText) }
                } else if itemType == "function_call", let call = parseFunctionCallItem(item) {
                    calls.append(call)
                }
            }
            let joined = textParts.joined(separator: "\n\n")
            return .completed(text: joined.isEmpty ? nil : joined, calls: calls)

        case "response.incomplete":
            let reason = ((object["response"] as? [String: Any])?["incomplete_details"] as? [String: Any])?["reason"] as? String
            return .failed("ChatGPT stopped early (\(reason ?? "unknown reason")).")

        case "response.failed", "error":
            let message = ChatGPTChat.errorMessage(from: data)
            return .failed(message.isEmpty ? "ChatGPT couldn't finish that reply." : message)

        default:
            return .ignored
        }
    }

    static func extractSources(from payload: String) -> [AssistantWebSource] {
        ChatGPTChat.sources(from: payload).map { AssistantWebSource(title: $0.title, url: $0.url) }
    }

    private static func extractMessageText(_ item: [String: Any]) -> String {
        (item["content"] as? [[String: Any]] ?? [])
            .filter { $0["type"] as? String == "output_text" }
            .compactMap { $0["text"] as? String }
            .joined(separator: "\n\n")
    }

    private static func parseFunctionCallItem(_ item: [String: Any]) -> AssistantToolCall? {
        guard let name = item["name"] as? String, !name.isEmpty else { return nil }
        let callID = (item["call_id"] as? String) ?? (item["id"] as? String) ?? UUID().uuidString
        let arguments: String
        if let str = item["arguments"] as? String {
            arguments = str
        } else if let dict = item["arguments"] as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: dict),
                  let str = String(data: data, encoding: .utf8) {
            arguments = str
        } else {
            arguments = "{}"
        }
        return AssistantToolCall(id: callID, name: name, argumentsJSON: arguments)
    }

    static func friendlyToolLabel(_ name: String) -> String {
        switch name {
        case "search_memory", "find": "Searching memory…"
        case "get_my_day": "Checking your day…"
        case "list": "Looking that up…"
        case "remind", "add_todo", "complete_todo", "remember", "add_note", "append_to_note": "Preparing changes…"
        case "mac_action": "Preparing Mac action…"
        case "mac_status": "Checking your Mac…"
        case "get_entity_graph": "Looking at the project…"
        case "list_entities": "Checking projects…"
        case "list_reminders": "Checking reminders…"
        case "list_notes", "read_note": "Reading notes…"
        case "list_todos": "Checking to-dos…"
        case "get_daily_brief": "Checking your day…"
        case "get_recent_clipboard": "Reading clipboard…"
        case "get_system_status": "Checking your Mac…"
        case "capture_context": "Looking at your screen…"
        case "web_search": "Searching the web…"
        case "web_fetch": "Reading a web page…"
        case "stage_proposals": "Preparing changes…"
        case "propose_mac_action": "Preparing Mac action…"
        default: "Running \(name)…"
        }
    }
}

private final class ChatGPTAssistantNoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
