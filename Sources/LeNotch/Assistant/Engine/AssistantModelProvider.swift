import Foundation

// MARK: - Sendable JSON Value for Tool Schemas & Arguments

enum AssistantJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case integer(Int)
    case bool(Bool)
    case array([AssistantJSONValue])
    case object([String: AssistantJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let v = try? container.decode(Bool.self) { self = .bool(v) }
        else if let v = try? container.decode(Int.self) { self = .integer(v) }
        else if let v = try? container.decode(Double.self) { self = .number(v) }
        else if let v = try? container.decode(String.self) { self = .string(v) }
        else if let v = try? container.decode([AssistantJSONValue].self) { self = .array(v) }
        else if let v = try? container.decode([String: AssistantJSONValue].self) { self = .object(v) }
        else { self = .null }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .number(let v): try container.encode(v)
        case .integer(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        case .null: try container.encodeNil()
        }
    }

    var anyValue: Any {
        switch self {
        case .string(let v): v
        case .number(let v): v
        case .integer(let v): v
        case .bool(let v): v
        case .array(let v): v.map(\.anyValue)
        case .object(let v): v.mapValues(\.anyValue)
        case .null: NSNull()
        }
    }

    var sendableAny: any Sendable {
        switch self {
        case .string(let v): v
        case .number(let v): v
        case .integer(let v): v
        case .bool(let v): v
        case .array(let v): v.map(\.sendableAny)
        case .object(let v): v.mapValues(\.sendableAny)
        case .null: ""
        }
    }

    static func from(any value: Any) -> AssistantJSONValue {
        switch value {
        case let v as String: return .string(v)
        case let v as Bool: return .bool(v)
        case let v as Int: return .integer(v)
        case let v as Double: return .number(v)
        case let v as NSNumber:
            if CFGetTypeID(v) == CFBooleanGetTypeID() { return .bool(v.boolValue) }
            if floor(v.doubleValue) == v.doubleValue { return .integer(v.intValue) }
            return .number(v.doubleValue)
        case let v as [Any]: return .array(v.map(Self.from(any:)))
        case let v as [String: Any]: return .object(v.mapValues(Self.from(any:)))
        default: return .null
        }
    }
}

// MARK: - Provider Protocol & Turn Types

struct AssistantToolDefinition: Equatable, Sendable {
    let name: String
    let description: String
    let parameters: [String: AssistantJSONValue]

    func openAIFunctionSchema() -> [String: Any] {
        [
            "type": "function",
            "name": name,
            "description": description,
            "parameters": parameters.mapValues(\.anyValue),
        ]
    }

    func mlxToolSpec() -> [String: any Sendable] {
        [
            "type": "function",
            "function": [
                "name": name,
                "description": description,
                "parameters": parameters.mapValues(\.sendableAny),
            ] as [String: any Sendable],
        ]
    }
}

struct AssistantToolCall: Equatable, Sendable {
    let id: String
    let name: String
    let argumentsJSON: String

    func parsedArguments() -> [String: Any] {
        guard let data = argumentsJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }
}

struct AssistantToolExecutionResult: Sendable {
    let toolCallID: String
    let toolName: String
    let outputJSON: String
    let summary: String
    let emittedBlocks: [AssistantUIBlock]
    let emittedSources: [AssistantWebSource]
    /// The accurate one-line confirmation for a change put on an approval card, for when the model's
    /// own reply gets it wrong ("Done!" before anything was approved).
    let confirmation: String?

    init(
        toolCallID: String,
        toolName: String,
        outputJSON: String,
        summary: String,
        emittedBlocks: [AssistantUIBlock] = [],
        emittedSources: [AssistantWebSource] = [],
        confirmation: String? = nil
    ) {
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.outputJSON = outputJSON
        self.summary = summary
        self.emittedBlocks = emittedBlocks
        self.emittedSources = emittedSources
        self.confirmation = confirmation
    }
}

enum AssistantMessageRole: String, Sendable {
    case system
    case user
    case assistant
    case tool
}

struct AssistantMessage: Equatable, Sendable {
    var role: AssistantMessageRole
    var text: String
    var toolCallID: String?
    var toolName: String?
    /// The message as it will appear in saved history, when `text` carries more for the model
    /// (per-turn context, attachments). Lets a provider recognise this turn in later history.
    var historyText: String?

    init(role: AssistantMessageRole, text: String, toolCallID: String? = nil, toolName: String? = nil, historyText: String? = nil) {
        self.role = role
        self.text = text
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.historyText = historyText
    }
}

enum AssistantStreamEvent: Sendable {
    case status(String)
    case textDelta(String)
    /// Replaces everything streamed so far, e.g. when text turned out to be a tool call written as prose.
    case replaceText(String)
    case toolStarted(name: String, label: String)
    case toolFinished(name: String, summary: String)
    case uiBlock(AssistantUIBlock)
    case webSources([AssistantWebSource])
}

struct AssistantTurnOutput: Sendable {
    var text: String
    var uiBlocks: [AssistantUIBlock]
    var webSources: [AssistantWebSource]
    var toolSteps: [String]
    var modelID: String
    var providerID: String
}

/// Unified streaming & tool-calling protocol implemented by both `ChatGPTAssistantProvider` and `LocalMLXAssistantProvider`.
protocol AssistantModelProvider: Sendable {
    var id: String { get }
    var modelID: String { get }
    var supportsVision: Bool { get }
    var supportsHostedWebSearch: Bool { get }

    func runTurn(
        systemPrompt: String,
        messages: [AssistantMessage],
        tools: [AssistantToolDefinition],
        attachments: [AssistantAttachment],
        executeTool: @escaping @Sendable (AssistantToolCall) async -> AssistantToolExecutionResult,
        onEvent: @escaping @MainActor @Sendable (AssistantStreamEvent) -> Void
    ) async throws -> AssistantTurnOutput
}
