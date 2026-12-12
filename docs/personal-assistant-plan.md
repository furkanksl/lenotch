# LeNotch Personal Assistant — Architecture & Implementation Plan

## 1. Product Vision & Confirmed Decisions

LeNotch Personal Assistant is a voice-first, visual-output personal assistant built directly into the notch. You speak to it (or optionally type), and it responds exclusively with text and custom interactive SwiftUI components—no text-to-speech (TTS).

### Confirmed Decisions
1. **Dedicated Tray Tool & Global Hotkey**: Ships as its own `TrayTool.assistant` entry, `TrayModel.Page.assistant` card, and independently configurable `ToolShortcutTarget.assistant` hotkey (recommended default `⌥P`, customizable/clearable in Setup → Tools). Separate from Quick Ask (`Chat`) and `ChatGPTVoiceSession`.
2. **Dual Model Runtime (Cloud + On-Device)**:
   - **Connected ChatGPT Account**: Uses LeNotch's existing independent OAuth PKCE session (`ChatGPTAccount.shared`, never borrowing Codex CLI credentials) targeting `https://chatgpt.com/backend-api/codex/responses` with default model **`gpt-6-luna`** (user-overridable in Setup).
   - **Local On-Device Model**: Runs on Apple Silicon via existing `MLXLLM` / `MLXLMCommon` (`mlx-swift-lm` 3.32.3) within a **≤ 2.5 GB active memory budget**, with automatic idle unload and macOS memory-pressure eviction.
3. **LeNotch-Native Memory & Entity Graph**: Owns a local SQLite + file-backed knowledge graph connecting LeNotch's **Projects / Entities**, **Memories**, **Reminders / Scheduled Jobs**, **Notes** (`NotesStore`), **To-dos** (`TodoStore`), **Calendar events** (`MeetingWatcher`), and assistant files. No Apple Reminders or external app coupling required.

---

## 2. Core User Capabilities

| Capability | Behavior |
|---|---|
| **Voice Input, Visual Output** | Speak directly inside the Assistant card with live waveform + streaming partial transcript. Responses render as concise Markdown plus reusable native SwiftUI cards (zero TTS). |
| **Memory & Knowledge Graph** | Save facts, decisions, preferences, and references linked to first-class **Projects** and **Entities** (people, topics, areas, resources), bridged to existing `NotesStore` notes and `TodoStore` tasks. |
| **Hybrid Search** | Search across memories, projects/entities, reminders, notes, todos, and stored markdown artifacts using combined lexical (**SQLite FTS5 BM25**) and semantic (**SIMD cosine similarity**) ranking fused via Reciprocal Rank Fusion (RRF). |
| **In-App Reminders & Scheduler** | Custom LeNotch reminder and job scheduler (one-shot, recurring, snoozeable, proactive self-reminders & scheduled briefs) surfaced through a native notch `ActivityID.assistantReminder` banner/ear/ball without touching Apple Reminders. |
| **Thought Dump → Approval Workflow** | Brain-dumping unstructured speech stages a batch of structured **Proposals** (create reminder, add to-do, create/append note, save memory, link to project/entity). Nothing commits to stores until the user approves individual cards or clicks **Approve All** (with inline edit + post-commit undo). |
| **Daily Brief** | On-demand or morning-scheduled brief combining today's `MeetingWatcher` agenda, due/overdue reminders, open `TodoStore` items, and notes/memories linked via the entity graph to today's work. |
| **Web Search & Web Fetch** | Hosted `web_search` + citation cards in ChatGPT (`gpt-6-luna`) mode; privacy-guarded native `web_search` and SSRF-safe `web_fetch` + readable-text extractor in Local mode. Page content is strictly treated as untrusted data. |
| **Screen, Pointer & Selection Context** | On explicit user trigger, captures selected text (Accessibility), active app/window metadata (`ContextMonitor`), and either the window under the pointer or a focused crop around the cursor (`ScreenCaptureKit` + `Vision` OCR + optional multimodal image attachment for `gpt-6-luna`). |
| **Safe Mac Tools** | Risk-tiered tool registry allowing read-only inspection and confirmation-gated safe actions (open URL/app, reveal in Finder, copy to clipboard, start notch timer, run allowlisted macOS Shortcuts) while banning arbitrary shell execution and destructive filesystem operations. |

---

## 3. Codebase Integration Map

### 3.1 Tray Tool, Icon, Hotkey & Analytics
The new tool follows LeNotch's existing tool plumbing so it automatically supports Setup reordering, hiding, shortcut recording, and conflict detection:

- `Sources/LeNotch/Tray/TrayModel.swift` — add `.assistant` to `TrayModel.Page`.
- `Sources/LeNotch/Tray/ToolMenu.swift` — add `.assistant` to `TrayTool` (`title: "Assistant"`, `menuLabel: "Assistant"` [9 chars, within the 10-char grid limit], `icon: .assistant`, `page: .assistant`, `enabledByDefault: true`).
- `Sources/LeNotch/Tray/ToolIcon.swift` — add `.assistant` case to `ToolIcon` and 24×24 rounded-stroke vector path in `ToolIconShape` (distinct from `.ask` sparkles and `.dictation` mic).
- `Sources/LeNotch/Tray/ToolShortcuts.swift` — add `.assistant` to `ToolShortcutTarget` with default binding `⌥P` (`kVK_ANSI_P`, `optionKey`), non-conflicting with existing defaults (`⌥Space`, `⌥D`, `⌥A`, `⌥C`, `⌥T`, `⌥N`) and reserved `⌃⌥⌘A`.
- `Sources/LeNotch/Tray/TrayView.swift` — add `case .assistant` in `TrayPages` and `TrayGrid` (with optional badge count for pending proposals or due reminders).
- `Sources/LeNotch/App/Analytics.swift` — add `case assistant = "assistant"` to `AnalyticsFeature` and map `TrayModel.Page.assistant`.
- `Sources/LeNotch/Presentation/IslandDirector.swift`:
  - Add `case .assistant` card geometry in `presentationCard(player:)`: **`CardSize(width: 520, height: 364, radius: 36)`** (fits cleanly inside `NotchSurfaceController.panelSize` `760 × 420` with glow clearance, matching `notes` `460 × 348` and `dayCard` `620 × 318` proportions).
  - Hold card open (`holdsOpen` / pointer-leave guards) while Assistant is recording voice, streaming a turn, typing, or reviewing pending proposals so pointer departure never discards in-flight work.
  - Ensure `toggleToolShortcut(.assistant)` respects `locked` and `presenting` privacy gates identically to `todo` and `notes`.

### 3.2 Native Reminder Activity in `IslandCore`
- `Sources/IslandCore/Activity.swift`:
  - Add `ActivityID.assistantReminder` (`tier: .alert` or `.live` depending on urgency; `ear: 96`, `card: CardSize(width: 420, height: 184, radius: 36)`, `opens: true`, `colorHex: "#64D2FF"` or configurable accent).
  - Respects `DesktopContext`: never auto-opens while typing (nudges instead), hides details while `presenting` or `locked`, and yields to higher-priority alerts like incoming calls.
- `Sources/LeNotch/Content/ActivityViews.swift`:
  - Render compact ear indicator (bell/spark + due title) and interactive reminder card (`Done`, `Snooze 15m`, `Snooze 1h`, `Open in Assistant`).

### 3.3 Setup & Settings Integration
- `Sources/LeNotch/App/SetupWindow.swift` — add `SetupPage.assistant` (a dedicated **Assistant** page keeps local model downloads, model selection, daily brief schedule, memory/storage controls, and safety toggles focused and clean).
- Settings controls:
  - **Provider toggle**: `Connected ChatGPT` vs `On this Mac (Local MLX)`.
  - **ChatGPT Model selector**: Default `gpt-6-luna`, preset choices (`gpt-6-luna`, `gpt-6.1-sol`), plus custom model ID field.
  - **Local Model manager**: Download / verify / delete pinned HuggingFace MLX weights with progress bar, RAM budget cap indicator (`≤ 2.5 GB`), and idle unload timer (default 5 min).
  - **Daily Brief schedule**: Enable/disable proactive morning brief + delivery time (e.g., `09:00`, fires on next active unlock if Mac was asleep).
  - **Memory & Storage**: Inspect database/files size, export JSON/Markdown backup, clear cached screenshots, manage screenshot retention window (default 7 days).
  - **Permissions status**: Deep-links to `SetupPage.permissions` for Microphone, Accessibility (selected text), Screen Recording (pointer/window screenshot), and Calendar (agenda in daily brief).

---

## 4. Storage, Memory Graph & Search Architecture

### 4.1 App Data Directory Layout
All assistant state stays local inside `~/Library/Application Support/lenotch/assistant/`:

```text
~/Library/Application Support/lenotch/assistant/
├── assistant.sqlite              # Primary SQLite database (WAL mode, FK enforced)
├── assistant.sqlite-wal
├── assistant.sqlite-shm
├── blobs/
│   └── screenshots/              # Resized JPEG/HEIC context captures (auto-pruned by TTL)
│       └── 2026-12/<uuid>.jpg
├── files/                        # Assistant-managed Markdown artifacts & daily brief archives
│   ├── briefs/2026-12-08.md
│   └── research/<slug>.md
└── backups/                      # Pre-migration & recovery snapshots (mirrors NotesStore/TodoStore)
```

Existing stores remain the source of truth for their own UIs:
- `~/Library/Application Support/lenotch/notes.json` (`NotesStore`)
- `~/Library/Application Support/lenotch/todos.json` (`TodoStore`)

The Assistant indexes `NotesStore` and `TodoStore` via lightweight observer hooks into SQLite's search/link tables and commits approved note/todo proposals directly through `NotesStore` and `TodoStore` public APIs—never bypassing their atomic JSON persistence or undo semantics.

### 4.2 SQLite Schema (`SQLite3` C API — Zero External DB Dependencies)
LeNotch already links system `SQLite3` (`NotificationStore.swift`). Build a small, actor-isolated Swift wrapper `AssistantDatabase` (using a dedicated serial actor, `PRAGMA journal_mode = WAL`, `PRAGMA foreign_keys = ON`, `PRAGMA busy_timeout = 3000`, and `schema_migrations` version table).

#### Core Tables
1. **`entities`** — First-class nodes in LeNotch's knowledge graph:
   - `id TEXT PRIMARY KEY` (UUID)
   - `kind TEXT NOT NULL` (`project`, `person`, `topic`, `area`, `resource`)
   - `name TEXT NOT NULL`
   - `normalized_name TEXT NOT NULL` (lowercased/trimmed for deduplication)
   - `aliases_json TEXT NOT NULL DEFAULT '[]'`
   - `summary TEXT NOT NULL DEFAULT ''`
   - `status TEXT NOT NULL DEFAULT 'active'` (`active`, `archived`)
   - `color_hex TEXT`, `icon_name TEXT`
   - `created_at REAL NOT NULL`, `updated_at REAL NOT NULL`

2. **`memories`** — Atomic facts, preferences, decisions, and thought dumps:
   - `id TEXT PRIMARY KEY`
   - `kind TEXT NOT NULL` (`fact`, `preference`, `decision`, `thought_dump`, `meeting_note`, `web_clip`, `context_note`)
   - `title TEXT NOT NULL DEFAULT ''`
   - `content TEXT NOT NULL`
   - `source_turn_id TEXT` (links back to conversation turn)
   - `importance INTEGER NOT NULL DEFAULT 1` (`1` normal, `2` pinned/high)
   - `archived INTEGER NOT NULL DEFAULT 0`
   - `created_at REAL NOT NULL`, `updated_at REAL NOT NULL`

3. **`reminders`** — LeNotch-native reminders and scheduled autonomous jobs:
   - `id TEXT PRIMARY KEY`
   - `kind TEXT NOT NULL` (`reminder`, `scheduled_brief`, `scheduled_checkin`, `follow_up`)
   - `title TEXT NOT NULL`
   - `notes TEXT NOT NULL DEFAULT ''`
   - `due_at REAL NOT NULL` (next trigger timestamp)
   - `recurrence_json TEXT` (e.g., `daily`, `weekdays`, `weekly`, `monthly`, or `interval_minutes`)
   - `status TEXT NOT NULL` (`scheduled`, `snoozed`, `fired`, `completed`, `dismissed`)
   - `snoozed_until REAL`, `last_fired_at REAL`, `completed_at REAL`
   - `job_payload_json TEXT` (for autonomous jobs, e.g., brief scope or project check-in query)
   - `created_at REAL NOT NULL`, `updated_at REAL NOT NULL`

4. **`links`** — Typed directed graph edges connecting any two nodes (internal or bridged):
   - `id TEXT PRIMARY KEY`
   - `from_type TEXT NOT NULL` (`entity`, `memory`, `reminder`, `note`, `todo`, `todo_list`, `calendar_event`, `file`)
   - `from_id TEXT NOT NULL`
   - `to_type TEXT NOT NULL`
   - `to_id TEXT NOT NULL`
   - `relation TEXT NOT NULL` (`belongs_to`, `mentions`, `relates_to`, `derived_from`, `blocks`, `follow_up_for`, `references`)
   - `confidence REAL NOT NULL DEFAULT 1.0`
   - `created_at REAL NOT NULL`
   - Unique index on `(from_type, from_id, to_type, to_id, relation)`.

5. **`proposals` & `proposal_batches`** — Staging area for thought dumps and write suggestions:
   - `proposal_batches(id, turn_id, raw_input, summary, status, created_at)`
   - `proposals(id, batch_id, action_type, title, preview_text, payload_json, target_links_json, status, error_text, created_at, resolved_at)`
   - `action_type`: `create_reminder`, `create_scheduled_job`, `save_memory`, `create_entity`, `link_entities`, `create_note`, `append_note`, `create_todo`, `complete_todo`, `save_file`.
   - `status`: `pending`, `approved`, `dismissed`, `failed`.

6. **`conversations`, `turns` & `attachments`** — Session history & visual block replay:
   - `conversations(id, title, created_at, updated_at)`
   - `turns(id, conversation_id, role, transcript, response_text, ui_blocks_json, model_id, provider, created_at)`
   - `attachments(id, turn_id, kind, label, text_excerpt, blob_path, metadata_json, created_at)`

7. **`search_documents` & `search_fts` (FTS5)** — Unified lexical index:
   - `search_documents(doc_id PRIMARY KEY, source_type, source_id, title, body, entity_ids_json, updated_at)`
   - `CREATE VIRTUAL TABLE search_fts USING fts5(doc_id UNINDEXED, title, body, tokenize='porter unicode61 remove_diacritics 2');`

8. **`embeddings`** — Semantic vector store:
   - `embeddings(doc_id TEXT PRIMARY KEY, model_id TEXT NOT NULL, dimensions INTEGER NOT NULL, vector BLOB NOT NULL, norm REAL NOT NULL, updated_at REAL NOT NULL)`
   - Stores normalized `Float16` (or `Float32`) vectors per searchable chunk.

### 4.3 Hybrid Lexical + Semantic Search Engine
- **Index Sync**: Writes to `memories`, `entities`, `reminders`, `files`, and observed mutations in `NotesStore` / `TodoStore` upsert into `search_documents`, update `search_fts`, and enqueue background embedding generation.
- **Embedding Generation (Multilingual-Friendly & Low RAM)**:
  - **Tier 1 (Zero download, ~0 MB extra RAM)**: Apple `NaturalLanguage` `NLEmbedding.sentenceEmbedding(for:)` (detects language via `NLLanguageRecognizer`, supports English + graceful lexical fallback when sentence embedding is unavailable for a language).
  - **Tier 2 (Optional high-accuracy multilingual MLX embedding)**: Optional lightweight local model (~90–150 MB, e.g., `intfloat/multilingual-e5-small` or `BAAI/bge-small-en-v1.5` quantized) loaded briefly on background embed jobs and unloaded immediately, staying well within the 2.5 GB cap.
- **Vector Search Performance**:
  - Cache active `embeddings` in a contiguous `[Float]` matrix in memory (~1.5 MB per 1,000 chunks at 384-dim `Float32`, or ~750 KB at `Float16`).
  - Score queries using `Accelerate` (`vDSP_dotpr` / `vDSP_mmul`)—sub-2 ms for 10,000+ chunks with zero external vector database server.
- **Reciprocal Rank Fusion (RRF)**:
  - Run top-30 FTS5 BM25 matches + top-30 cosine similarity matches.
  - Combine via `score = 1 / (60 + rank_fts) + 1 / (60 + rank_vec) + graph_boost + recency_boost`.
  - `graph_boost` elevates results linked to entities mentioned in the current query or active conversation.

---

## 5. Model Providers & Memory Management

### 5.1 Provider Abstraction (`AssistantModelProvider`)
Both backends implement a single Swift 6 `Sendable` streaming protocol:

```swift
protocol AssistantModelProvider: Sendable {
    var id: String { get }
    var supportsVision: Bool { get }
    var supportsHostedWebSearch: Bool { get }
    func runTurn(
        messages: [AssistantMessage],
        tools: [AssistantToolDefinition],
        attachments: [AssistantAttachment],
        onEvent: @MainActor @Sendable (AssistantStreamEvent) -> Void
    ) async throws -> AssistantTurnOutput
}
```

### 5.2 Connected ChatGPT Provider (`ChatGPTAssistantProvider`)
- **Auth**: `ChatGPTAccount.shared.validCredentials(forceRefresh:)` (retries once on HTTP `401` before any text/tool output is emitted, mirroring `ChatGPTChat.swift`).
- **Endpoint**: `https://chatgpt.com/backend-api/codex/responses` with `URLSession(configuration: .ephemeral, delegate: NoRedirects)`.
- **Model**: Configurable via `AssistantPreferences.chatGPTModel`, defaulting to **`gpt-6-luna`** (with fallback selector for `gpt-6.1-sol` or custom model ID).
- **Tools**:
  - Hosted `{"type": "web_search", "external_web_access": true}` for live web lookup + citations.
  - Function tools (`{"type": "function", "name": ..., "parameters": ...}`) for memory graph, proposals, daily brief, reminders, context capture, and safe Mac tools.
- **Multimodal Attachments**: Sends resized JPEG (`max 1280px`, `0.75` quality, `< 512 KB`) as `input_image` parts alongside OCR text and window metadata.
- **Agentic Loop**: Streams SSE via `ChatGPTSSEDecoder`; when the model emits `function_call` items, executes Tier-0 read tools and Tier-1 proposal-staging tools locally, sends `function_call_output` back in the continuation request (capped at 6 tool hops per turn), and streams the final text + UI block payloads.

### 5.3 Local On-Device Provider (`LocalMLXAssistantProvider`)
- **Engine**: Existing `MLXLLM`, `MLXLMCommon`, `MLXHuggingFace` (`Package.swift` already pins `mlx-swift-lm` `3.32.3`).
- **Apple Silicon Only**: Guarded with `#if arch(arm64)` (clear fallback prompt on Intel Macs to use Connected ChatGPT).
- **Recommended Models (≤ 2.5 GB Resident Memory Budget)**:
  - **Default**: `mlx-community/Qwen2.5-3B-Instruct-4bit` (or `Qwen3-4B-4bit` once verified with `mlx-swift-lm` 3.32.3 tool templates) — weights ~1.7–2.2 GB, total RSS kept **≤ 2.5 GB** via:
    - `MLX.GPU.set(cacheLimit: 256 * 1024 * 1024)` (256 MB Metal allocator cache cap)
    - Bounded context window (`maxKVSize = 4096`) and rolling conversation compaction (keep last 4 verbatim turns + structured summary)
    - `maxTokens = 768` per generation turn
  - **Compact Option (8 GB Macs)**: `mlx-community/Qwen2.5-1.5B-Instruct-4bit` (~1.0 GB RAM).
  - Exact HuggingFace repo IDs and commit SHAs are **pinned** with `.lenotch-complete` integrity markers (same pattern as `DictationCleanup.swift` & `DictationSpeechModels.swift`).
- **Tool Calling on Local Models**:
  - Uses `MLXLMCommon` `ToolSpec` / chat template tool definitions (supported natively in `mlx-swift-lm` 3.32.3 for Qwen2.5/Qwen3 templates) with a strict JSON-repair fallback parser for malformed tool calls.
  - Caps tool recursion at 4 hops per turn to keep local latency snappy.
- **Lifecycle & Memory Reclamation**:
  - Lazy load on first Assistant interaction (shows inline "Loading local model…" status chip).
  - Auto-unload the model after **5 minutes** idle (configurable) or immediately on critical macOS memory pressure. Memory warnings only clear unused MLX cache buffers.
  - Local screenshot context uses `Vision` (`VNRecognizeTextRequest` OCR) + Accessibility metadata by default so vision never pushes memory above 2.5 GB.

### 5.4 Shared Voice-to-Text Input Pipeline (No TTS)
Currently `DictationCoordinator` directly delivers transcripts via `DictationTextInserter` (clipboard + paste). Refactor speech capture into a reusable `SpeechCaptureSession`:
- Reuses `DictationAudioRecorder` (16 kHz PCM + live 4-band `DictationMeter` for waveform UI).
- Reuses `DictationSpeechModels` (`Fluid Speech Pro` / `Nemotron 3.5 Streaming`) or `ChatGPTDictation` based on the user's preferred speech provider.
- Streams partial transcripts directly into the Assistant's input field **without touching `NSPasteboard` or simulating `⌘V`**.
- Mutual exclusion: if global Dictation (`⌥D`) is active, Assistant mic waits/cancels cleanly so two audio taps never collide.

---

## 6. Agent Orchestrator, Tools & Approval Model

### 6.1 Risk-Tiered Tool Registry (`AssistantToolRegistry`)

#### Tier 0 — Read-Only (Auto-Execute)
| Tool | Purpose |
|---|---|
| `search_memory` | Hybrid FTS5 + vector search over memories, entities, notes, todos, reminders, and files; supports entity/project scoping. |
| `get_entity_graph` | Returns a project/entity node, summary, and linked memories, reminders, notes, todos, and neighboring entities. |
| `list_entities` | Lists active projects, people, topics, and areas for disambiguation when linking. |
| `list_reminders` | Queries due, upcoming, overdue, or completed LeNotch reminders and scheduled jobs. |
| `list_notes` / `read_note` | Reads titles/previews or full body from `NotesStore`. |
| `list_todos` | Reads lists and open/completed tasks from `TodoStore`. |
| `get_daily_brief` | Deterministic aggregation of today's calendar (`MeetingWatcher.agenda`), due/overdue reminders, open todos, linked notes/memories, and unreviewed proposals. |
| `get_recent_clipboard` | Reads recent items from `TrayModel.clips` (explicitly opt-in / user-asked). |
| `get_system_status` | Reads battery (`PowerMonitor`), CPU/memory/storage (`SystemUsageSampler`). |
| `capture_context` | Requests explicit snapshot of selected text, frontmost window, or pointer/window screenshot (returns permission guidance if denied). |
| `web_search` | Hosted web search (ChatGPT mode) or privacy-guarded web search adapter (Local mode). |
| `web_fetch` | Fetches and extracts readable text from a public HTTP(S) URL (blocks localhost/RFC1918/link-local/metadata IPs, strips scripts, caps at 512 KB, wraps output as untrusted data). |

#### Tier 1 — Knowledge & Data Mutations (Staged as Proposals — Approval Required)
These tools **never write directly** to live stores; they create `pending` rows in `proposals` and render interactive **Proposal Cards** in the response:
- `stage_proposals(batch_summary, proposals: [...])`:
  - `create_reminder` (title, notes, due_at, recurrence, linked entity IDs/names)
  - `create_scheduled_job` (kind: `scheduled_brief` / `scheduled_checkin` / `follow_up`, schedule, query/scope)
  - `save_memory` (kind, title, content, importance, linked entities)
  - `create_entity` / `update_entity` (kind: `project`/`person`/`topic`/`area`, name, summary, aliases)
  - `link_items` (from_ref, to_ref, relation)
  - `create_note` / `append_note` (target `NotesStore`, optional link to project/entity)
  - `create_todo` / `complete_todo` (target `TodoStore`, optional link to project/entity)
  - `save_artifact_file` (writes Markdown file strictly inside `Application Support/lenotch/assistant/files/`, path-traversal checked)

#### Tier 2 — Safe Mac Actions (Explicit Per-Action Confirmation Card)
Each action renders a confirmation card showing exact target/parameters before execution:
- `open_url` (HTTP/HTTPS only; rejects `file://`, `javascript:`, custom schemes unless explicitly allowlisted)
- `open_app` / `reveal_in_finder` (opens existing app/path via `NSWorkspace`)
- `copy_to_clipboard` (copies structured snippet on click)
- `start_notch_timer` (starts LeNotch timer via `IslandDirector.startTimer`)
- `run_shortcut` (runs an existing named Shortcut via `ShortcutsCLI`, showing name + input text before running)

#### Explicitly Excluded (Hard Safety Boundary)
- No arbitrary shell/AppleScript execution (`Process` / `/bin/sh` / `osascript`).
- No deleting or modifying files outside `Application Support/lenotch/assistant/`.
- No reading Keychain items, browser cookies, `.env` files, or SSH keys.
- No sending emails, Slack messages, or iMessages autonomously.

### 6.2 Thought Dump → Entity Linking → Approval Commit Flow
1. User hits `⌥P` (or clicks **Assistant** in the tray) and speaks a brain dump:
   > *"Remind me tomorrow at 10 to benchmark MLX KV cache for LeNotch, also note that I want local memory capped at 2.5 gigs, and add a todo to wire the Option-P shortcut."*
2. `AssistantOrchestrator` runs `list_entities` + `search_memory` (Tier 0) to resolve existing nodes (`Project: LeNotch`, existing notes/todos).
3. Model calls `stage_proposals` (Tier 1) and returns a concise response + `ProposalStackBlock`.
4. User sees compact interactive cards in the notch:
   - **Reminder**: *Benchmark MLX KV cache* · Tomorrow 10:00 · `→ LeNotch`
   - **Memory**: *Local model memory budget ≤ 2.5 GB* · `→ LeNotch`
   - **To-do**: *Wire Option-P shortcut* · List: Tasks · `→ LeNotch`
5. User can **Edit** a date/title/link inline, **Dismiss** any card, **Approve** individually, or press **Approve All**.
6. `AssistantCommitEngine` executes approved items atomically:
   - Writes SQLite rows (`entities`, `memories`, `reminders`, `links`) in one transaction.
   - Applies bridged mutations to `NotesStore` / `TodoStore` and records their UUID links.
   - Reschedules `AssistantScheduler` for newly created reminders/jobs.
   - Enqueues FTS5 + vector embedding indexing.
   - Shows a 6-second **Undo** bar (matching `NotesViews` and `TodoViews`).

---

## 7. In-App Scheduler & Proactive Reminders (`AssistantScheduler`)

- Runs inside LeNotch as a lightweight `@MainActor` coordinator backed by the `reminders` table in SQLite.
- **Scheduling Strategy**:
  - Queries the earliest `due_at` among `status IN ('scheduled', 'snoozed')` and arms a single `DispatchSourceTimer` / `Timer` (with 1-second tolerance; no wasteful 1-second polling).
  - Observes `NSWorkspace.didWakeNotification`, `.NSCalendarDayChanged`, and `com.apple.screenIsUnlocked` so reminders or morning briefs due during sleep/lock fire reliably once the Mac wakes and unlocks.
- **Reminder Delivery**:
  - Emits `IslandDirector.presentAssistantReminder(_:)` → triggers `ActivityID.assistantReminder` in the notch.
  - Supports **Snooze** (`15m`, `1h`, `Tomorrow 9:00`), **Mark Done**, **Dismiss**, and **Open in Assistant** (opens Assistant card pre-loaded with the reminder's linked notes, todos, and project context).
  - Recurring reminders advance `due_at` automatically upon completion/firing using `recurrence_json`.
- **Scheduled Autonomous Jobs**:
  - **Morning Daily Brief**: Aggregates today's schedule/tasks/reminders/linked notes, optionally generates a crisp brief summary (using selected model if available, or deterministic local template offline/when model unloaded), archives to `files/briefs/YYYY-MM-DD.md`, and raises a subtle notch card ("Your daily brief is ready").
  - **Self-Reminders / Follow-Up Check-ins**: Assistant can propose follow-up jobs (e.g., *"Check in on Friday at 4pm on open LeNotch tasks"*), which gather fresh state at fire time and present an interactive card.

---

## 8. Screen, Pointer & Selection Context Capture (`ContextCaptureService`)

Designed to be strictly **explicit, transparent, and privacy-respecting**:

1. **Selected Text Capture** (`AXSelectedTextCapture`):
   - Requires Accessibility (`AXIsProcessTrusted()`).
   - Queries `AXUIElementCreateSystemWide()` → `kAXFocusedUIElementAttribute` → `kAXSelectedTextAttribute` (with `0.2s` AX timeout, capped at 16,000 chars).
   - Captures active app name & window title from `ContextMonitor`.
2. **Pointer / Window Screenshot Capture** (`ScreenContextCapture`):
   - Requires Screen Recording (`CGPreflightScreenCaptureAccess()`, reusing Setup's existing permission row).
   - Uses `ScreenCaptureKit` (`SCShareableContent` + `SCScreenshotManager.captureImage` on macOS 15):
     - **Point at target**: Reads `NSEvent.mouseLocation` (converted to top-left display coordinates), finds the `SCWindow` directly under the cursor, and captures either a **640×480 focus crop centered on the cursor** (with a subtle marker showing exact pointer position) or the **full window under cursor**.
     - **Active window**: Captures frontmost non-LeNotch window.
   - Runs `Vision` `VNRecognizeTextRequest` (fast/accurate OCR) asynchronously off the main thread so both Local and ChatGPT modes get exact text immediately.
   - Saves compressed JPEG to `blobs/screenshots/` only if the user sends the turn (or attaches it to a saved memory); otherwise discarded on dismiss.
3. **UX Triggers**:
   - **Quick capture pills** right beside the mic button in the Assistant card: `Pointer`, `Window`, `Selection`.
   - **Point-and-press flow**: Tap a capture action (or trigger pointer capture while hovering a target) → attaches a visible thumbnail/text chip with a `×` remove button before or during the turn.
   - Blocked automatically when `DesktopContext.presenting == true` or `locked == true`.

---

## 9. UI / UX Design (Polished Notch-Native Components)

### 9.1 Design Language Alignment
Matches LeNotch's dark liquid notch system (`NotchContentView`, `NotesViews`, `TodoViews`, `AgentViews`):
- Card size: **`520 × 364`**, corner radius **`36`**, inner padding `20 pt` (fits comfortably inside `760 × 420` panel).
- Typography & colors: `IslandType.title`, `IslandType.body`, `IslandColor.secondary`, `.white.opacity(0.075)` elevated cards (`cornerRadius: 13`), `RoundButton`, `PressScaleStyle`, `.scrollIndicators(.never)`.
- Full native text selection (`⌘A`, `⌘C`) via `NotchPanel.performKeyEquivalent`.
- Respects `islandMotion.reduce` (Reduce Motion disables springs/waveform motion cleanly).

### 9.2 Navigation & Layout Inside `AssistantPage`
```text
+-------------------------------------------------------------------+
| [<]  Assistant    [Talk] [Brief] [Reminders] [Memory]   [⚙ / +]   | <- 28 pt header bar
+-------------------------------------------------------------------+
|                                                                   |
|   Scrollable Canvas (rich structured SwiftUI components):         |
|   • Streamed Markdown answers (selectable)                        |
|   • ProposalStackBlock (Approve / Edit / Dismiss / Approve All)   |
|   • DailyBriefBlock (Agenda + Due Reminders + Linked Notes/Todos) |
|   • ReminderCardBlock / EntityGraphBlock / WebSourcesBlock        |
|   • ActionConfirmationBlock (Tier-2 Mac tools)                    |
|                                                                   |
+-------------------------------------------------------------------+
|  [Selection (140c) ×] [Pointer crop ×]          (when attached)   | <- Context strip
|  [Mic / Live waveform]  [Type or edit...]  [Ptr] [Win] [Send]     | <- Voice-first bar
+-------------------------------------------------------------------+
```

### 9.3 Custom Reusable UI Component Kit (`Sources/LeNotch/Assistant/UI/`)
Responses consist of typed `AssistantUIBlock` items rendered by dedicated SwiftUI components:
1. **`AssistantTextBlock`**: Compact Markdown text with native selection and copy button.
2. **`ProposalStackBlock`**: Interactive staging cards grouped by batch, displaying action badge (Reminder / Memory / Note / To-do / Link), target Project/Entity pills, inline quick-edit popover/row, single-card `Approve` / `Dismiss`, and batch `Approve All` footer.
3. **`DailyBriefBlock`**: Structured daily overview with sections for **Next Up (Calendar)**, **Due & Overdue Reminders**, **Linked Focus Tasks & Notes** (grouped by Project), and **Pending Proposals**—every item clickable to complete, snooze, or jump directly to `tray.go(.notes)` / `tray.go(.todo)`.
4. **`ReminderRowCard`**: Due/countdown pill, recurrence tag, linked project chips, one-tap `Done` and `Snooze` menu.
5. **`EntityGraphCard`**: Shows a Project/Entity header, summary, counts, and clickable tabs/chips for linked Notes, To-dos, Reminders, Memories, and related Entities.
6. **`MemorySearchResultsBlock`**: Highlighted snippet rows with match source badge (Memory / Note / To-do / File), linked entity pills, and quick open/copy actions.
7. **`WebSourcesBlock`**: Validated HTTP(S) citation pills (`WebSource`) showing domain + title; clicking opens in default browser (never auto-opened).
8. **`ActionConfirmBlock`**: Tier-2 confirmation card showing exact Shortcut / URL / Timer / App target with `Run` / `Cancel`.

### 9.4 Four Lightweight Tabs
- **Talk**: Default view when opening via `⌥P`—voice-first interaction, live transcript, response stream, and inline proposal/tool UI blocks. Includes a quick **New session** (`+`) and **History** picker.
- **Brief**: Instant access to today's Daily Brief (refreshes deterministically in < 50 ms even before invoking any LLM, plus a **"Summarize with AI"** button).
- **Reminders**: Upcoming, overdue, recurring jobs, and completed LeNotch reminders with quick `+` creation and snooze controls.
- **Memory**: Instant hybrid search bar (`FTS5 + semantic`) plus **Projects & Entities** graph browser so the user can inspect, edit, or delete anything the assistant remembers.

---

## 10. Module & File Structure

```text
Sources/IslandCore/
  Activity.swift                          # Add ActivityID.assistantReminder

Sources/LeNotch/Assistant/
  AssistantPreferences.swift              # Provider, model (gpt-6-luna / local), brief time, RAM budget
  AssistantCoordinator.swift              # @MainActor @Observable state machine & turn orchestrator
  Storage/
    AssistantDatabase.swift               # Actor-isolated SQLite3 wrapper + WAL + migrations
    AssistantModels.swift                 # Entity, Memory, Reminder, Link, Proposal, UIBlock types
    AssistantFileStore.swift              # App Support/lenotch/assistant/{files,blobs,backups}
    AssistantGraphStore.swift             # CRUD + graph traversal + NotesStore/TodoStore bridge
    AssistantSearchIndex.swift            # FTS5 + NLEmbedding/MLX embeddings + Accelerate vDSP RRF
  Engine/
    AssistantModelProvider.swift          # Unified streaming + tool-calling protocol
    ChatGPTAssistantProvider.swift        # Connected ChatGPT Responses API (default: gpt-6-luna)
    LocalMLXAssistantProvider.swift       # MLXLLM runner, <=2.5GB budget, idle/pressure unload
    AssistantPromptBuilder.swift          # System prompt, entity roster injection, untrusted-data framing
    AssistantToolRegistry.swift           # Tier 0 / Tier 1 / Tier 2 tool schemas & execution
    AssistantCommitEngine.swift           # Transactional approval commit + undo snapshot
    AssistantWebTools.swift               # Local web_search + SSRF-safe web_fetch & HTML->text
  Scheduler/
    AssistantScheduler.swift              # In-app reminder/job daemon + wake/day-change recovery
    DailyBriefAggregator.swift            # Deterministic brief builder (Calendar+Reminders+Todos+Notes+Graph)
  Context/
    SpeechCaptureSession.swift            # Shared voice->text capture (reuses Dictation audio/ASR, no paste)
    ContextCaptureService.swift           # AX selected text + ScreenCaptureKit window/pointer + Vision OCR
  UI/
    AssistantPage.swift                   # Main notch card (Talk / Brief / Reminders / Memory tabs)
    AssistantVoiceBar.swift               # Mic button, live DictationMeter bars, attachment chips, text input
    AssistantBlocksView.swift             # Custom reusable UI block renderers (Proposal, Brief, Graph, Web, etc.)
    AssistantReminderActivityView.swift   # Notch ears + alert card for fired reminders
    SetupAssistantPage.swift              # Setup window page for provider, gpt-6-luna, local MLX download, schedule
```

---

## 11. Phased Implementation Roadmap

### Phase 1 — Foundation: Tray Tool, Hotkey, SQLite Graph & Search
- Add `.assistant` across `TrayTool`, `TrayModel.Page`, `ToolShortcutTarget` (`⌥P`), `ToolIcon`, `TrayView`, `IslandDirector`, `AnalyticsFeature`.
- Update existing exhaustive tray/shortcut tests (`ToolMenuTests`, `ToolMenuOrderTests`, `ToolShortcutTests`, `ToolShortcutRoutingTests`, `ToolIconTests`, `AnalyticsTests`).
- Implement `AssistantDatabase` (WAL, migrations), `AssistantFileStore`, `AssistantGraphStore` (entities, memories, links, Notes/Todos bridge), and `AssistantSearchIndex` (FTS5 + `NLEmbedding` + `Accelerate` `vDSP` RRF).
- Ship initial `AssistantPage` shell with **Memory** tab (instant hybrid search + project/entity browser) and **Reminders** tab CRUD.

### Phase 2 — In-App Reminders, Scheduler & Daily Brief
- Add `ActivityID.assistantReminder` to `IslandCore` and `AssistantReminderActivityView`.
- Implement `AssistantScheduler` (next-due timer, snooze, recurrence, wake/unlock catch-up).
- Implement `DailyBriefAggregator` combining `MeetingWatcher.agenda`, `reminders`, `TodoStore`, `NotesStore`, and entity links.
- Build `DailyBriefBlock` and **Brief** tab inside `AssistantPage`.

### Phase 3 — Connected ChatGPT Engine (`gpt-6-luna`), Voice Input & Proposal Approvals
- Extract reusable `SpeechCaptureSession` from `DictationAudioRecorder` / `DictationSpeechModels` / `ChatGPTDictation` (keeping `DictationCoordinator` behavior unchanged and regression-tested).
- Implement `ChatGPTAssistantProvider` using `ChatGPTAccount.shared` with default model `gpt-6-luna`, SSE streaming, hosted `web_search` citations, and multi-hop function calling.
- Implement `AssistantToolRegistry` (Tier 0 read tools + Tier 1 `stage_proposals`) and `AssistantCommitEngine` with transactional commit + Undo.
- Build **Talk** tab, `AssistantVoiceBar`, `ProposalStackBlock` (inline edit / approve / dismiss / approve all), `WebSourcesBlock`, and `EntityGraphCard`.

### Phase 4 — Local On-Device MLX Model (≤ 2.5 GB Budget) & Local Web Tools
- Implement `LocalMLXAssistantProvider` using `MLXLLM` / `MLXLMCommon` (`mlx-swift-lm` 3.32.3) with pinned HuggingFace snapshot downloads, 256 MB GPU cache cap, bounded KV cache, idle unload timer, and memory-pressure listener.
- Implement `AssistantWebTools` (`web_search` adapter + SSRF-hardened `web_fetch` with HTML-to-Markdown cleanup) for local mode.
- Build `SetupAssistantPage` with provider switch, `gpt-6-luna` / custom model config, local model download/delete + memory telemetry, and daily brief schedule.

### Phase 5 — Screen, Pointer & Selection Context + Tier-2 Safe Mac Tools
- Implement `ContextCaptureService`:
  - Accessibility selected text capture (`AXSelectedTextAttribute`).
  - `ScreenCaptureKit` active-window and pointer-centered crop capture + `Vision` OCR + multimodal attachment for `gpt-6-luna`.
- Add context attachment chips (`Pointer`, `Window`, `Selection`) to `AssistantVoiceBar`.
- Implement Tier-2 confirmation-gated safe tools (`open_url`, `open_app`, `reveal_in_finder`, `copy_to_clipboard`, `start_notch_timer`, allowlisted `run_shortcut` via `ShortcutsCLI`) and `ActionConfirmBlock`.

### Phase 6 — Polish, Scheduled Autonomous Briefs & Reliability Hardening
- Add scheduled morning Daily Brief & follow-up check-in job execution.
- Add keyboard navigation inside Assistant card (`Return` submit, `⌘↩` approve all proposals, `Esc` cancel recording / close card, `⌥P` toggle).
- Verify memory ceiling (`≤ 2.5 GB` RSS under active local generation + return to baseline after idle unload) and zero UI hitching on Metal notch animations (`FrameClock`).

---

## 12. Verification & Testing Strategy

Every layer will ship with deterministic, offline unit tests in `Tests/LeNotchTests/` and `Tests/IslandCoreTests/`:
- **Database & Graph Tests**: Schema migrations, backup-on-corruption recovery, CRUD, link deduplication, cascading deletes, and `NotesStore` / `TodoStore` bridge synchronization.
- **Hybrid Search Tests**: FTS5 lexical ranking, `vDSP` cosine similarity accuracy, RRF score fusion, entity graph boost, and Unicode/diacritic/multilingual tokenization.
- **Approval & Commit Tests**: Verify thought dumps stage `pending` proposals with zero side effects on `NotesStore`, `TodoStore`, or `reminders` until approved; verify partial approve, dismiss, inline edit, atomic commit, and undo rollback.
- **Scheduler Tests**: Inject deterministic clock to test one-shot firing, snooze, daily/weekly recurrence rollovers, sleep/wake catch-up, and `IslandCore` priority rules (`presenting`, `locked`, `typing` nudge).
- **Provider & Safety Tests**:
  - `ChatGPTAssistantProvider`: SSE framing, `gpt-6-luna` payload shape, `401` single-refresh retry, function-call continuation loop, `WebSource` URL sanitization.
  - `AssistantWebTools`: SSRF blocking (`127.0.0.1`, `::1`, `169.254.169.254`, RFC1918), redirect blocking, body size caps, HTML stripping.
  - `LocalMLXAssistantProvider`: Memory-pressure eviction hook, idle timer unload, malformed tool-call JSON recovery.
- **Tray & Shortcut Regression Tests**: Update and expand `ToolMenuTests`, `ToolMenuOrderTests`, `ToolShortcutTests`, `ToolShortcutRoutingTests`, and `ToolIconTests` for `.assistant` and `⌥P`.
- **UI Snapshot / Layout Tests**: Render `AssistantPage` states (listening, proposal batch, daily brief, entity graph, reminder card) inside `520 × 364` card bounds to ensure zero clipping or overflow.
