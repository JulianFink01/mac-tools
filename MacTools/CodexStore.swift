import Foundation
import AppKit
import Combine
import SQLite3

/// Read the same persisted counters as Codex, without loading transcripts or modifying its database.
struct CodexLocalStats: Equatable {
    struct Model: Identifiable, Equatable {
        var name: String
        var chats: Int
        var id: String { name }
    }
    var totalTokens: Int64
    var chats: Int
    var chatsWithTokens: Int
    var models: [Model]
    var updatedAt: Date
    static var home: URL { URL(fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex", isDirectory: true) }
    static func database(_ prefix: String, home: URL) throws -> URL? {
        let candidates = try FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil).compactMap { url -> (URL, Int)? in
            let name = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "sqlite", name.hasPrefix(prefix), let version = Int(name.dropFirst(prefix.count)) else { return nil }
            return (url, version)
        }.sorted { $0.1 > $1.1 }
        return candidates.first?.0
    }

    // A separate app-server may report desktop threads as notLoaded. Use only
    // the latest turn per thread, never an older unfinished turn or its text.
    static func runningIDs(home: URL = home) -> Set<String> {
        guard let state = try? database("state_", home: home),
              let history = try? database("thread_history_", home: home) else { return [] }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(state.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return [] }
        var attach: OpaquePointer?
        defer { sqlite3_finalize(attach) }
        guard sqlite3_prepare_v2(db, "ATTACH DATABASE ? AS history", -1, &attach, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_text(attach, 1, history.absoluteString + "?mode=ro", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(attach) == SQLITE_DONE else { return [] }
        // Ignore abandoned sessions after a crash. A long turn can keep
        // running as long as its thread still receives updates.
        let sql = """
            SELECT id FROM threads
            WHERE archived = 0 AND updated_at >= unixepoch() - 1800
              AND (SELECT status FROM history.thread_turns WHERE thread_id = threads.id
                   ORDER BY rollout_ordinal DESC LIMIT 1) = 'inProgress'
            """
        var query: OpaquePointer?
        defer { sqlite3_finalize(query) }
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else { return [] }
        var result = Set<String>()
        while sqlite3_step(query) == SQLITE_ROW {
            if let id = sqlite3_column_text(query, 0) { result.insert(String(cString: id)) }
        }
        return result
    }

    static func read(home: URL = home) throws -> Self {
        guard let url = try database("state_", home: home) else { throw CodexFailure(message: "Keine lokale Codex-Nutzungsdatenbank gefunden.") }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw CodexFailure(message: "Die lokale Codex-Nutzungsdatenbank ist nicht lesbar.")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)
        guard sqlite3_exec(db, "PRAGMA query_only=ON; BEGIN;", nil, nil, nil) == SQLITE_OK else { throw CodexFailure(message: "Lokale Codex-Statistik ist gerade nicht verfügbar.") }
        defer { sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) }
        func query(_ sql: String, row: (OpaquePointer) -> Void) throws {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw CodexFailure(message: "Die lokale Codex-Datenbankversion unterstützt diese Statistik noch nicht.") }
            defer { sqlite3_finalize(statement) }
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW { row(statement); status = sqlite3_step(statement) }
            guard status == SQLITE_DONE else { throw CodexFailure(message: "Lokale Codex-Statistik konnte nicht vollständig gelesen werden.") }
        }
        var columns = Set<String>()
        try query("PRAGMA table_info(threads)") { statement in
            if let text = sqlite3_column_text(statement, 1) { columns.insert(String(cString: text)) }
        }
        guard columns.contains("tokens_used") else { throw CodexFailure(message: "Codex speichert hier noch keine Tokenzähler.") }
        var tokens: Int64 = 0, chats = 0, counted = 0, models: [Model] = []
        try query("SELECT COALESCE(SUM(MAX(tokens_used,0)),0), COUNT(*), SUM(CASE WHEN tokens_used>0 THEN 1 ELSE 0 END) FROM threads") { statement in
            tokens = sqlite3_column_int64(statement, 0); chats = Int(sqlite3_column_int64(statement, 1)); counted = Int(sqlite3_column_int64(statement, 2))
        }
        if columns.contains("model") {
            try query("SELECT COALESCE(NULLIF(TRIM(model),''),'Unbekannt'), COUNT(*) FROM threads GROUP BY 1 ORDER BY 2 DESC, 1") { statement in
                guard let text = sqlite3_column_text(statement, 0) else { return }
                models.append(Model(name: String(cString: text), chats: Int(sqlite3_column_int64(statement, 1))))
            }
        }
        return Self(totalTokens: tokens, chats: chats, chatsWithTokens: counted, models: models, updatedAt: Date())
    }
}

/// One outbox per conversation, shared by all windows. UI state and drafts stay local.
@MainActor final class CodexQueueRepository: ObservableObject {
    static let shared = CodexQueueRepository(defaults: .standard, migrateWindows: Bundle.main.bundleIdentifier == "com.julianfink.LiveWallpaper")
    @Published var messages: [String: [CodexQueuedMessage]] = [:] {
        didSet { defaults.set(try? JSONEncoder().encode(messages), forKey: "codexQueuedMessages") }
    }
    // Runtime belongs to the connection that started the turn, not to thread/list
    // on another app-server. Share only summaries, never complete transcripts.
    @Published private(set) var ownedChats: [String: CodexChat] = [:]
    private var chatOwners: [String: UUID] = [:]
    private var localWorkOwners = Set<UUID>()
    var hasLocalWork: Bool { !localWorkOwners.isEmpty }
    func setLocalWork(owner: UUID, active: Bool) {
        if active { localWorkOwners.insert(owner) } else { localWorkOwners.remove(owner) }
    }
    func publish(_ chat: CodexChat, owner: UUID) {
        guard chat.parentID == nil else { return }
        chatOwners[chat.id] = owner
        if ownedChats[chat.id] != chat { ownedChats[chat.id] = chat }
    }
    func releaseChats(owner: UUID) {
        localWorkOwners.remove(owner)
        for id in chatOwners.keys.filter({ chatOwners[$0] == owner }) {
            chatOwners.removeValue(forKey: id); ownedChats.removeValue(forKey: id)
        }
    }
    func removeChat(_ id: String) { chatOwners.removeValue(forKey: id); ownedChats.removeValue(forKey: id) }
    @Published var needsReview = Set<UUID>() { didSet { defaults.set(needsReview.map(\.uuidString), forKey: "codexQueueNeedsReview") } }
    var editing = Set<UUID>()
    var blocked = Set<String>()
    var ready = Set<String>()
    var epochs: [String: Int] = [:]
    private var runtime: [String: String] = [:]
    private var inFlight = Set<String>()
    private let defaults: UserDefaults
    init(defaults: UserDefaults, migrateWindows: Bool = false) {
        self.defaults = defaults
        needsReview = Set((defaults.stringArray(forKey: "codexQueueNeedsReview") ?? []).compactMap(UUID.init(uuidString:)))
        messages = defaults.data(forKey: "codexQueuedMessages").flatMap { try? JSONDecoder().decode([String: [CodexQueuedMessage]].self, from: $0) } ?? [:]
        if migrateWindows {
            let folder = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Preferences")
            for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where file.lastPathComponent.hasPrefix("com.julianfink.MacTools.ChatWindow.") && file.pathExtension == "plist" {
                let legacy = UserDefaults(suiteName: file.deletingPathExtension().lastPathComponent)!
                guard let data = legacy.data(forKey: "codexQueuedMessages"), let old = try? JSONDecoder().decode([String: [CodexQueuedMessage]].self, from: data) else { continue }
                for (id, items) in old {
                    let known = Set((messages[id] ?? []).map(\.id))
                    messages[id, default: []].append(contentsOf: items.filter { !known.contains($0.id) })
                }
                // Persist centrally before retiring the former per-window copy.
                defaults.set(try? JSONEncoder().encode(messages), forKey: "codexQueuedMessages")
                if defaults.synchronize() { legacy.removeObject(forKey: "codexQueuedMessages"); legacy.synchronize() }
            }
        }
    }
    func delivered(_ id: String, since epoch: Int) {
        if (epochs[id] ?? 0) == epoch { blocked.insert(id) }
        else if runtime[id] == "idle" { ready.insert(id) }
    }
    func claim(_ id: String) -> Bool { inFlight.insert(id).inserted }
    func release(_ id: String) { inFlight.remove(id) }
    func observe(_ id: String, active: Bool) {
        let value = active ? "active" : "idle"
        guard runtime[id] != value else { return }
        runtime[id] = value
        if active { ready.remove(id) }
        else { epochs[id, default: 0] += 1; blocked.remove(id); ready.insert(id) }
    }
}

struct CodexChat: Identifiable, Equatable {
    let id: String
    var title: String
    var preview: String
    var cwd: String
    var updatedAt: Date
    var status: String
    var flags: [String]
    var rolloutPath: String?
    var projectID: String?
    var parentID: String?
    var agentRole: String?
    var agentName: String?
    var isRecent: Bool { status == "active" || updatedAt >= Date().addingTimeInterval(-86400) }
    init?(_ json: [String: Any]) {
        guard let id = json["id"] as? String else { return nil }; self.id = id
        rolloutPath = json["path"] as? String
        projectID = json["projectId"] as? String
        parentID = json["parentThreadId"] as? String
            ?? (((json["source"] as? [String: Any])?["subAgent"] as? [String: Any])?["thread_spawn"] as? [String: Any])?["parent_thread_id"] as? String
        agentRole = json["agentRole"] as? String; agentName = json["agentNickname"] as? String
        preview = json["preview"] as? String ?? ""
        title = (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? String(preview.prefix(90))
        if title.isEmpty { title = "Neuer Chat" }
        cwd = json["cwd"] as? String ?? NSHomeDirectory()
        let recent = (json["recencyAt"] as? NSNumber)?.doubleValue ?? 0
        let timestamp = recent > 0 ? recent : (json["updatedAt"] as? NSNumber)?.doubleValue ?? 0
        updatedAt = Date(timeIntervalSince1970: timestamp > 10_000_000_000 ? timestamp / 1000 : timestamp)
        let state = json["status"] as? [String: Any] ?? [:]
        status = state["type"] as? String ?? "notLoaded"; flags = state["activeFlags"] as? [String] ?? []
    }
    var needsInput: Bool { flags.contains { ["waitingOnApproval", "waitingOnUserInput", "waitingOnElicitation"].contains($0) } }
    var statusLabel: String {
        if flags.contains("waitingOnApproval") { return "Freigabe nötig" }
        if flags.contains("waitingOnUserInput") { return "Antwort nötig" }
        if flags.contains("waitingOnElicitation") { return "Eingabe nötig" }
        switch status {
        case "active": return "Läuft"
        case "idle": return "Bereit"
        case "systemError": return "Fehler"
        default: return "Gespeichert"
        }
    }
}

struct CodexActivityPoint: Identifiable {
    let date: Date
    let running: Int
    let waiting: Int
    var id: Date { date }
}

enum CodexChatOrder {
    static func menu(_ chats: [CodexChat], now: Date = Date()) -> [CodexChat] {
        chats.filter { $0.status == "active" } + chats.filter { $0.status != "active" && $0.updatedAt >= now.addingTimeInterval(-3600) }
    }
    static func hour(_ date: Date) -> Int64 { Int64(floor(date.timeIntervalSince1970 / 3600)) }
    static func sorted(_ chats: [CodexChat], previous: [String]) -> [CodexChat] {
        let ranks = Dictionary(previous.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        return chats.sorted { a, b in
            let ah = hour(a.updatedAt), bh = hour(b.updatedAt)
            if ah != bh { return ah > bh }
            if let ar = ranks[a.id], let br = ranks[b.id] { return ar < br }
            if ranks[a.id] == nil && ranks[b.id] != nil { return false }
            if ranks[a.id] != nil && ranks[b.id] == nil { return true }
            return a.updatedAt == b.updatedAt ? a.id < b.id : a.updatedAt > b.updatedAt
        }
    }
}

struct CodexMessageImage: Identifiable, Equatable {
    let source: String
    var id: String { source }
    static func collect(_ item: [String: Any], text: String) -> [CodexMessageImage] {
        var sources: [String] = []
        let content = item["content"] as? [[String: Any]] ?? item["input"] as? [[String: Any]] ?? []
        let context = (item["restoreMessage"] as? [String: Any])?["context"] as? [String: Any] ?? [:]
        let attachments = (item["attachments"] as? [[String: Any]] ?? []) + (item["imageAttachments"] as? [[String: Any]] ?? []) + (context["imageAttachments"] as? [[String: Any]] ?? [])
        for part in content + attachments {
            let type = part["type"] as? String ?? ""
            if ["localImage", "image", "input_image"].contains(type) || (part["mimeType"] as? String ?? "").hasPrefix("image/") {
                if let source = part["path"] as? String ?? part["url"] as? String ?? part["image_url"] as? String ?? (part["image_url"] as? [String: Any])?["url"] as? String { sources.append(source) }
            } else if let path = part["path"] as? String, ["png", "jpg", "jpeg", "webp", "gif", "heic"].contains(URL(fileURLWithPath: path).pathExtension.lowercased()) { sources.append(path) }
        }
        for pattern in [#"<image\b[^>]*\bpath="([^"]+)""#, #"!\[[^\]]*\]\(([^)]+)\)"#] {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                    if let range = Range(match.range(at: 1), in: text) { sources.append(String(text[range])) }
                }
            }
        }
        var seen = Set<String>()
        return sources.filter { source in
            (source.hasPrefix("/") || source.hasPrefix("file://") || source.hasPrefix("data:image/") || source.hasPrefix("https://") || source.hasPrefix("http://")) && seen.insert(source).inserted
        }.map { CodexMessageImage(source: $0) }
    }
}

struct CodexMessage: Identifiable, Equatable {
    let id: String
    let role: String
    var text: String
    var kind = "message"
    var images: [CodexMessageImage] = []
    var activity: CodexActivityDetails?
    /// Only recognize injected bootstrap envelopes, never XML examples in ordinary messages.
    static func setup(_ source: String, id: String) -> CodexMessage? {
        let text = source.trimmingCharacters(in:.whitespacesAndNewlines)
        let instructions = text.hasPrefix("# AGENTS.md instructions") || text.hasPrefix("<INSTRUCTIONS>")
        guard instructions || text.hasPrefix("<environment_context>") else { return nil }
        func content(_ tag: String) -> String? {
            guard let start = text.range(of:"<" + tag + ">"), let end = text.range(of:"</" + tag + ">", range:start.upperBound..<text.endIndex) else { return nil }
            return String(text[start.upperBound..<end.lowerBound]).trimmingCharacters(in:.whitespacesAndNewlines)
        }
        var sections: [String] = []
        if instructions, let body = content("INSTRUCTIONS"), !body.isEmpty { sections.append(body) }
        let fields = [("cwd","Arbeitsverzeichnis"),("shell","Shell"),("current_date","Datum"),("timezone","Zeitzone")]
        let environment = fields.compactMap { tag, label -> String? in
            guard let value = content(tag), !value.isEmpty else { return nil }
            return "**" + label + ":** " + value
        }
        if !environment.isEmpty { sections.append("### Arbeitsumgebung\n\n" + environment.joined(separator:"\n\n")) }
        guard !sections.isEmpty else { return nil }
        return CodexMessage(id:id,role:instructions ? "Standardanweisungen" : "Arbeitsumgebung",text:sections.joined(separator:"\n\n"),kind:"context")
    }
    static func from(_ item: [String: Any]) -> CodexMessage? {
        guard let id = item["id"] as? String, let type = item["type"] as? String else { return nil }
        if type == "agentMessage" {
            let text = item["text"] as? String ?? ""
            return CodexMessage(id: id, role: "Codex", text: text, images: CodexMessageImage.collect(item, text: text))
        }
        if type == "userMessage" || type == "steeringUserMessage" {
            let content = item["content"] as? [[String: Any]] ?? item["input"] as? [[String: Any]] ?? []
            var text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if text.isEmpty { text = (item["restoreMessage"] as? [String: Any])?["text"] as? String ?? item["text"] as? String ?? "" }
            let images = CodexMessageImage.collect(item, text: text)
            if let context = setup(text,id:id) { return context }
            if let marker = text.range(of: "## My request:") { text = String(text[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines) }
            return text.isEmpty && images.isEmpty ? nil : CodexMessage(id: id, role: "Du", text: text, images: images)
        }
        if type == "reasoning" { return nil }
        let descriptions = ["commandExecution": "Befehl", "fileChange": "Dateiänderung", "mcpToolCall": "Tool", "webSearch": "Websuche", "subAgentActivity": "Subagent", "collabAgentToolCall": "Subagent"]
        if let title = descriptions[type] {
            let detail = item["command"] as? String ?? item["tool"] as? String ?? item["query"] as? String ?? item["agentNickname"] as? String ?? ""
            return CodexMessage(id: id, role: "Codex", text: title + (detail.isEmpty ? "" : " · " + String(detail.prefix(500))), kind: "activity", activity: CodexActivityDetails.from(item))
        }
        return nil
    }
}

enum CodexTranscript {
    static func items(_ turn: [String: Any]) -> [[String: Any]] {
        let starts = turn["commandExecutionStartedAtMsById"] as? [String: Any] ?? [:]
        return (turn["items"] as? [[String: Any]] ?? []).map { item in
            var item = item
            if let id = item["id"] as? String, let time = starts[id] { item["mactoolsStartedAtMs"] = time }
            return item
        }
    }
    /// Only format the requested tail; historical tool arguments/output can be very large.
    static func window(_ state: [String: Any], limit: Int) -> (messages: [CodexMessage], hasMore: Bool, questions:[CodexAsyncQuestion]) {
        let ordered = turns(state)
        let textTypes: Set<String> = ["agentMessage", "userMessage", "steeringUserMessage"]
        let activityTypes: Set<String> = ["commandExecution", "fileChange", "mcpToolCall", "webSearch", "subAgentActivity", "collabAgentToolCall"]
        // Hidden reasoning/tool bookkeeping must not evict actual conversation rows.
        // Bound expensive tool formatting separately from user/assistant messages.
        var messagesLeft = max(1, limit), activitiesLeft = max(1, limit), omitted = false
        var selected: [[String: Any]] = []
        for turn in ordered.reversed() {
            var raw: [[String: Any]] = []
            for item in (turn["items"] as? [[String: Any]] ?? []).reversed() {
                let type = item["type"] as? String ?? ""
                if textTypes.contains(type) {
                    if messagesLeft > 0 { raw.append(item); messagesLeft -= 1 } else { omitted = true }
                } else if activityTypes.contains(type) {
                    if messagesLeft > 0 && activitiesLeft > 0 { raw.append(item); activitiesLeft -= 1 } else { omitted = true }
                }
            }
            raw.reverse()
            var slice = turn; slice["items"] = raw
            selected.insert(contentsOf: items(slice), at: 0)
        }
        return (selected.compactMap(CodexMessage.from), omitted || mayHaveOlder(state),CodexAsyncQuestion.pending(in:ordered))
    }
    static func mergingLiveWindow(_ existing: [CodexMessage], incoming: [CodexMessage]) -> [CodexMessage] {
        // The bounded snapshot omits older activities as the turn grows. Removing
        // those rows changes the height above a reader even if all text survives.
        // Retain already displayed rows and insert new rows before their next
        // known neighbour. Selection changes clear this per-conversation state.
        var result = existing.filter { !$0.id.hasPrefix("stored-") && $0.kind != "context" }
        var insertion = result.count
        for message in incoming.reversed() {
            if let index = result.firstIndex(where: { $0.id == message.id }) {
                result[index] = message; insertion = index
            } else { result.insert(message, at: insertion) }
        }
        return result
    }
    static func mayHaveOlder(_ state: [String:Any]) -> Bool {
        if let history = (state["turnHistory"] as? [String:Any])?["history"] as? [String:Any], history["isComplete"] as? Bool == false || (history["islands"] as? [Any] ?? []).count > 1 { return true }
        if (state["turnsPagination"] as? [String:Any])?["hasLoadedOldest"] as? Bool == false { return true }
        return turns(state).contains { ($0["itemsPagination"] as? [String:Any])?["hasLoadedOldest"] as? Bool == false }
    }
    /// The current live turn is separate from canonical persisted history.
    /// Merge by turn ID so a new user message remains visible before commit.
    static func turns(_ state: [String: Any]) -> [[String: Any]] {
        let live = state["turns"] as? [[String: Any]] ?? []
        guard let history = (state["turnHistory"] as? [String: Any])?["history"] as? [String: Any], let entities = history["entitiesByKey"] as? [String: Any] else { return live }
        var result = (history["islands"] as? [[String: Any]] ?? []).flatMap { $0["entries"] as? [[String: Any]] ?? [] }.compactMap { entry -> [String: Any]? in
            guard let key = entry["value"] as? String else { return nil }; return entities[key] as? [String: Any]
        }
        for turn in live {
            if let id = turn["turnId"] as? String ?? turn["id"] as? String, let index = result.firstIndex(where: { ($0["turnId"] as? String ?? $0["id"] as? String) == id }) {
                let oldItems = items(result[index]), newItems = items(turn)
                let updated = Dictionary(newItems.compactMap { item in (item["id"] as? String).map { ($0,item) } },uniquingKeysWith:{ _,last in last })
                let ids = Set(oldItems.compactMap { $0["id"] as? String })
                var merged = turn
                merged["items"] = oldItems.map { updated[$0["id"] as? String ?? ""] ?? $0 } + newItems.filter { !ids.contains($0["id"] as? String ?? "") }
                result[index] = merged
            }
            else { result.append(turn) }
        }
        return result
    }
}

struct CodexPrompt: Identifiable {
    var id = UUID()
    let requestID: Any
    let method: String
    let threadID: String
    let params: [String: Any]
    var desktop = false
    var supported: Bool { ["item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/tool/requestUserInput", "item/permissions/requestApproval", "mcpServer/elicitation/request"].contains(method) }
    /// Only approval forms whose affirmative response is unambiguous. Browser
    /// auth and verification have their own native flows and remain there.
    var elicitationAcceptance: [String:Any]? {
        guard method == "mcpServer/elicitation/request",params["mode"] as? String == "form",
              let schema = params["requestedSchema"] as? [String:Any],schema["type"] as? String == "object",
              let properties = schema["properties"] as? [String:[String:Any]] else { return nil }
        let kind = (params["_meta"] as? [String:Any])?["codex_approval_kind"] as? String
        guard kind != "browser_auth",kind != "browser_email_otp" else { return nil }
        var content: [String:Any] = [:]
        for (key,field) in properties {
            guard ["approved","confirmed","accepted","allow"].contains(key),field["type"] as? String == "boolean",
                  field["const"] == nil || field["const"] as? Bool == true else { return nil }
            if let choices = field["enum"] as? [Bool],!choices.contains(true) { return nil }
            content[key] = true
        }
        guard Set(schema["required"] as? [String] ?? []).isSubset(of:Set(properties.keys)) else { return nil }
        var response: [String:Any] = ["action":"accept","content":content]
        if elicitationPersistence.contains("session") { response["_meta"] = ["persist":"session"] }
        return response
    }
    var elicitationPersistence: [String] {
        let offered = (params["_meta"] as? [String:Any])?["persist"] as? [String] ?? []
        return offered.filter { ["session", "always"].contains($0) }
    }
    var persistentElicitationAcceptance: [String:Any]? {
        guard elicitationPersistence.contains("always"), var response = elicitationAcceptance else { return nil }
        response["_meta"] = ["persist":"always"]
        return response
    }
}

@MainActor
final class CodexStore: ObservableObject {
    static let shared = CodexStore(queue: .shared)
    struct Project: Identifiable, Equatable { let id: String; let name: String; let paths: [String] }
    @Published private(set) var projects: [Project] = []
    @Published var showingArchived = false
    private var projectsLoadedAt = Date.distantPast
    private var stableChatOrder: [String] = []
    private var stableFolderOrder: [String] = []
    private var nonArchivedChats: [CodexChat] = []
    @Published private(set) var chats: [CodexChat] = [] {
        didSet {
            publishManagedChats()
            recordActivity()
            if !showingArchived {
                nonArchivedChats = chats
                let ids = chats.map(\.id)
                if !ids.isEmpty, stableChatOrder != ids { stableChatOrder = ids; defaults.set(ids, forKey: "codexStableChatOrder") }
                let folders = orderedFolders(chats)
                if !folders.isEmpty, stableFolderOrder != folders { stableFolderOrder = folders; defaults.set(folders, forKey: "codexStableFolderOrder") }
            }
        }
    }
    var liveChats: [CodexChat] {
        let stored = showingArchived ? nonArchivedChats : chats
        let merged = stored.map { value -> CodexChat in
            guard let runtime = queue.ownedChats[value.id] else { return value }
            var chat = value; chat.status = runtime.status; chat.flags = runtime.flags
            chat.updatedAt = max(chat.updatedAt, runtime.updatedAt)
            chat.projectID = chat.projectID ?? runtime.projectID
            return chat
        }
        let ids = Set(stored.map(\.id))
        return CodexChatOrder.sorted(merged + queue.ownedChats.values.filter { !ids.contains($0.id) }, previous: stableChatOrder)
    }
    var listedChats: [CodexChat] { showingArchived ? chats : liveChats }
    private let runtimeOwner = UUID()
    private func publishManagedChats() {
        let localTurn = activeTurns.keys.contains { managedThreads.contains($0) && resumedThreads.contains($0) && !desktop.hasOwner($0) }
        let localSend = sending && (selectedID == nil || selectedID.map { managedThreads.contains($0) && resumedThreads.contains($0) && !desktop.hasOwner($0) } == true)
        queue.setLocalWork(owner: runtimeOwner, active: localTurn || localSend)
        for value in chats where managedThreads.contains(value.id) && resumedThreads.contains(value.id) {
            var chat = value
            if activeTurns[chat.id] != nil { chat.status = "active" }
            chat.flags.removeAll { ["waitingOnApproval", "waitingOnUserInput"].contains($0) }
            if prompts.contains(where: { $0.threadID == chat.id }) { chat.flags.append("waitingOnApproval") }
            if selectedID == chat.id, !asyncQuestions.isEmpty { chat.flags.append("waitingOnUserInput") }
            queue.publish(chat, owner: runtimeOwner)
        }
    }
    @Published private(set) var activityHistory: [CodexActivityPoint] = []
    var waitingChatIDs: Set<String> {
        var ids = Set(liveChats.filter { $0.needsInput }.map(\.id))
        ids.formUnion(prompts.map(\.threadID))
        if !asyncQuestions.isEmpty,let selectedID { ids.insert(selectedID) }
        return ids
    }
    var waitingCount: Int { waitingChatIDs.count }
    private func recordActivity() {
        let now = Date(), running = runningCount
        let waiting = waitingCount
        if let last = activityHistory.last, now.timeIntervalSince(last.date) < 10, last.running == running, last.waiting == waiting { return }
        activityHistory.removeAll { now.timeIntervalSince($0.date) > 3600 }
        activityHistory.append(CodexActivityPoint(date: now, running: running, waiting: waiting))
        if activityHistory.count > 720 { activityHistory.removeFirst(activityHistory.count - 720) }
    }
    @Published private(set) var subagents: [String: [CodexChat]] = [:]
    @Published private(set) var loadingAgentRoots = Set<String>()
    @Published private(set) var agentErrors: [String: String] = [:]
    var loadingAgents: Bool { !loadingAgentRoots.isEmpty }
    @Published private(set) var desktopConnected = false
    @Published var selectedID: String? { didSet { if oldValue != selectedID { selectedGoal = nil } } }
    @Published private(set) var selectedGoal: CodexGoal?
    @Published private(set) var messages: [CodexMessage] = []
    @Published private(set) var asyncQuestions: [CodexAsyncQuestion] = [] { didSet { publishManagedChats(); recordActivity() } }
    @Published private(set) var answeringAsyncQuestions = Set<String>()
    private var confirmedAsyncAnswers = Set<String>()
    func answerAsync(_ question:CodexAsyncQuestion, answer:String) async -> Bool {
        let answer = answer.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !answer.isEmpty,!answeringAsyncQuestions.contains(question.id),asyncQuestions.contains(question),let threadID = selectedID,
              let message = CodexQuestionReply.message([CodexQuestionReply(questionItemId:question.id,question:question.title,answer:answer)]) else { return false }
        answeringAsyncQuestions.insert(question.id);defer { answeringAsyncQuestions.remove(question.id) }
        guard await send(message),selectedID == threadID else { return false }
        confirmedAsyncAnswers.insert(question.id);asyncQuestions.removeAll { $0.id == question.id };return true
    }
    @Published private(set) var hasOlderNativeHistory = false
    private var nativeHistoryLimit = 80
    private var latestNativeTranscript: [String: Any]?
    private var nativeProjectionTask: Task<Void,Never>?
    private var nativeProjectionPending: (id: String, epoch: UUID, limit: Int, state: [String:Any])?
    private var nativeProjectionEpoch = UUID()
    @Published private(set) var connected = false
    @Published private(set) var connecting = false
    @Published private(set) var loadingHistory = false
    @Published private(set) var sending = false { didSet { publishManagedChats() } }
    @Published var error: String?
    @Published private(set) var activity = ""
    @Published private(set) var prompts: [CodexPrompt] = [] { didSet { publishManagedChats(); recordActivity() } }
    @Published private(set) var answeringPrompts = Set<UUID>()
    private var nativePromptPayloads: [String: Data] = [:]
    @Published private(set) var olderCursor: String?
    private var historyPagingInitialized = false
    @Published private(set) var listCursor: String?
    @Published var drafts: [String: String] = [:] { didSet { defaults.set(drafts, forKey: "codexChatDrafts") } }
    @Published private(set) var usageBuckets: [CodexUsageBucket] = []
    @Published private(set) var usageError: String?
    @Published private(set) var usageUpdatedAt: Date?
    @Published private(set) var localStats: CodexLocalStats?
    @Published private(set) var localStatsError: String?
    @Published private(set) var readingLocalStats = false
    @Published private(set) var localUsageHistory: CodexUsageHistory?
    @Published private(set) var localUsageHistoryError: String?
    @Published private(set) var readingUsageHistory = false
    private var usageHistoryAttemptAt = Date.distantPast
    func loadLocalUsageHistory(force: Bool = false) async {
        guard !readingUsageHistory, force || Date().timeIntervalSince(usageHistoryAttemptAt) >= 30 else { return }
        readingUsageHistory = true; usageHistoryAttemptAt = Date()
        defer { readingUsageHistory = false }
        do {
            localUsageHistory = try await Task.detached(priority: .utility) { try CodexUsageHistoryIndex.read(home: CodexLocalStats.home) }.value
            localUsageHistoryError = nil
        } catch { localUsageHistoryError = error.localizedDescription }
    }
    private var localStatsAttemptAt = Date.distantPast
    func loadLocalStats(force: Bool = false) async {
        guard !readingLocalStats, force || Date().timeIntervalSince(localStatsAttemptAt) >= 30 else { return }
        readingLocalStats = true; localStatsAttemptAt = Date()
        defer { readingLocalStats = false }
        do {
            localStats = try await Task.detached(priority: .utility) { try CodexLocalStats.read() }.value
            localStatsError = nil
        } catch { localStatsError = error.localizedDescription }
    }
    private var readingUsage = false
    @Published private(set) var models: [CodexModelChoice] = []
    @Published private(set) var availableReferences: [CodexReference] = []
    @Published private(set) var composerContextLoading = false
    @Published private(set) var composerContextError: String?
    @Published var presentationRevision = 0
    @Published private(set) var currentModel: String?
    @Published private(set) var currentEffort: String?
    @Published var options: [String: CodexTurnOptions] = [:] { didSet { defaults.set(try? JSONEncoder().encode(options), forKey: "codexTurnOptions") } }
    @Published var references: [String: [CodexReference]] = [:] { didSet { defaults.set(try? JSONEncoder().encode(references), forKey: "codexDraftReferences") } }
    var queuedMessages: [String: [CodexQueuedMessage]] { queue.messages }
    private let queue: CodexQueueRepository
    private var queueSubscription: AnyCancellable?
    @Published private(set) var nativeQueuedMessages: [String: [CodexNativeQueuedMessage]] = [:]
    private var serverQueues: [String: [CodexNativeQueuedMessage]] = [:]
    private var legacyQueues: [String: [CodexNativeQueuedMessage]] = [:]
    private var readingNativeQueues = Set<String>()
    private var nativeQueueTask: Task<Void, Never>?
    private var broadcastQueueIDs = Set<String>()
    /// Which chat the legacy queue was last read for, and the size and date the
    /// global-state file had then. Re-reading and parsing more than a megabyte of
    /// JSON every two seconds was constant work for a file that changes only when a
    /// queue actually changes.
    private var legacyStateStamp: (chat: String, size: Int, modified: Date)?
    func setQueueEditing(_ message: UUID, in id: String, editing: Bool) {
        if editing { queue.editing.insert(message) } else { queue.editing.remove(message); scheduleQueue(id) }
    }
    private var queueTasks: [String: Task<Void, Never>] = [:]
    private var desktopActivityDates: [String: Date] = [:]
    private var observedActiveAt: [String: Date] = [:]
    private var pendingOptionIDs = Set<String>()
    func setTurnOptions(_ value: CodexTurnOptions, for id: String) { pendingOptionIDs.insert(id); options[id] = value }
    private var composerContextKey = ""
    private var loadingComposer = false
    @Published var workingDirectory = NSHomeDirectory()
    @Published var newChatProjectID: String? { didSet { defaults.set(newChatProjectID, forKey: "codexNewChatProjectID") } }
    private var pendingProjects: [String: String] = [:] { didSet { defaults.set(pendingProjects, forKey: "codexPendingProjectAssignments") } }
    var newChatProject: Project? { projects.first { $0.id == newChatProjectID } }
    let connection: CodexConnection
    let desktop = CodexDesktopConnection()
    private let enableDesktop: Bool
    private let followAllChats: Bool
    private var checkingOwners = Set<String>()
    private let defaults: UserDefaults
    private let composerCatalog: CodexComposerCatalogCache
    private var poll: Task<Void, Never>?
    private var refreshing = false
    private var agentsLoadedAt: [String: Date] = [:]
    private var historyToken = UUID()
    private var selectionToken = UUID()
    private var activeTurns: [String: String] = [:]
    private var completedTurns = Set<String>()
    private var approvalItems: [String: [String: Any]] = [:]
    private var managedThreads = Set<String>() {
        didSet { defaults.set(Array(managedThreads), forKey: "macToolsCodexThreads") }
    }
    private var resumedThreads = Set<String>()
    // Keep submissions visible while a follower snapshot or persisted tail catches up.
    private struct SubmissionEcho {
        var message: CodexMessage
        var previousIDs: Set<String>
        var canonicalID: String?
    }
    private var submissionEchoes: [String: [SubmissionEcho]] = [:]
    private var setupMessages: [String: [CodexMessage]] = [:]
    private func beginEcho(_ id: String, input: [[String:Any]]) -> String {
        let key = "submission-" + UUID().uuidString
        if let message = CodexMessage.from(["id":key,"type":"userMessage","content":input]) {
            submissionEchoes[id,default:[]].append(.init(message:message,previousIDs:selectedID == id ? Set(messages.map(\.id)) : []))
            if selectedID == id { messages.append(message) }
        }
        return key
    }
    private func discardEcho(_ key: String, in id: String) {
        submissionEchoes[id]?.removeAll { $0.message.id == key }
        if selectedID == id { messages.removeAll { $0.id == key } }
    }
    private func preservingSubmissions(_ incoming: [CodexMessage], in id: String) -> [CodexMessage] {
        let setup = setupMessages[id] ?? []
        var result = setup.isEmpty ? incoming : setup + incoming.filter { $0.kind != "context" }
        var echoes = submissionEchoes[id] ?? []
        var claimed = Set<String>()
        for index in echoes.indices {
            let echo = echoes[index]
            let match = incoming.first { item in
                item.role == "Du" && !claimed.contains(item.id) &&
                (item.id == echo.canonicalID || (!echo.previousIDs.contains(item.id) && !item.id.hasPrefix("submission-") && item.text == echo.message.text && item.images == echo.message.images))
            }
            if let match { echoes[index].canonicalID = match.id; claimed.insert(match.id) }
            else if !result.contains(where: { $0.id == echo.message.id }) { result.append(echo.message) }
            // Once identified, the canonical row replaces the temporary echo even in merged history.
            if match != nil { result.removeAll { $0.id == echo.message.id } }
        }
        submissionEchoes[id] = echoes
        return result
    }
    var selected: CodexChat? { listedChats.first { $0.id == selectedID } ?? subagents.values.flatMap { $0 }.first { $0.id == selectedID } }
    var selectedRootID: String? {
        guard let id = selectedID else { return nil }
        return subagents.first(where: { $0.value.contains { $0.id == id } })?.key ?? id
    }
    var selectedIsDesktopOwned: Bool { selectedID.map(desktop.hasOwner) ?? false }
    var recentChats: [CodexChat] { let recent = liveChats.filter(\.isRecent); return recent.filter { $0.status == "active" } + recent.filter { $0.status != "active" } }
    @Published private var desktopRunningIDs = Set<String>()
    // Display fallback only. Never infer turn ownership or send permissions from SQLite.
    private var statusChats: [CodexChat] {
        liveChats.map { chat in
            guard chat.status == "notLoaded", desktopRunningIDs.contains(chat.id) else { return chat }
            var displayed = chat
            displayed.status = "active"
            return displayed
        }
    }
    var menuChats: [CodexChat] { CodexChatOrder.menu(statusChats) }
    var runningCount: Int { statusChats.filter { $0.status == "active" }.count }
    var externalChat: Bool { selectedID.map { !managedThreads.contains($0) } ?? false }
    var canSubmit: Bool { selectedID != nil || canSend }
    var canSend: Bool { connected && !sending }
    var sharedServer: Bool { connection.sharedServer }
    var currentTurn: String? { selectedID.flatMap { activeTurns[$0] } }
    var hasPendingWork: Bool { sending || !activeTurns.isEmpty || queuedMessages.values.contains { !$0.isEmpty } || chats.contains { managedThreads.contains($0.id) && $0.status == "active" } }

    init(connection supplied: CodexConnection? = nil, defaults: UserDefaults = .standard, followAllChats: Bool = true, queue suppliedQueue: CodexQueueRepository? = nil) {
        let connection = supplied ?? CodexConnection()
        self.connection = connection; self.defaults = defaults; self.followAllChats = followAllChats;
        self.composerCatalog = supplied == nil ? .shared : CodexComposerCatalogCache(defaults:defaults)
        queue = suppliedQueue ?? CodexQueueRepository(defaults: defaults)
        stableChatOrder = defaults.stringArray(forKey: "codexStableChatOrder") ?? []
        stableFolderOrder = defaults.stringArray(forKey: "codexStableFolderOrder") ?? []; self.enableDesktop = supplied == nil
        drafts = defaults.dictionary(forKey: "codexChatDrafts") as? [String: String] ?? [:]
        if let data = defaults.data(forKey: "codexTurnOptions") { options = (try? JSONDecoder().decode([String: CodexTurnOptions].self, from: data)) ?? [:] }
        if let data = defaults.data(forKey: "codexDraftReferences") { references = (try? JSONDecoder().decode([String: [CodexReference]].self, from: data)) ?? [:] }
        managedThreads = Set(defaults.stringArray(forKey: "macToolsCodexThreads") ?? [])
        newChatProjectID = defaults.string(forKey: "codexNewChatProjectID")
        pendingProjects = defaults.dictionary(forKey: "codexPendingProjectAssignments") as? [String: String] ?? [:]
        queueSubscription = queue.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        desktop.onQueue = { [weak self] id, values in
            guard let self else { return }
            let messages = values.compactMap(CodexNativeQueuedMessage.init)
            guard messages.count == values.count else { return }
            self.broadcastQueueIDs.insert(id)
            self.legacyQueues[id] = messages; self.publishNativeQueue(id)
        }
        desktop.onState = { [weak self] id, state in self?.applyDesktopState(id, state) }
        desktop.onDisconnect = { [weak self] in self?.desktopConnected = false; self?.broadcastQueueIDs.removeAll(); self?.objectWillChange.send() }
        connection.onEvent = { [weak self] method, params in self?.event(method, params) }
        connection.onRequest = { [weak self] id, method, params in self?.serverRequest(id, method, params) }
        connection.onDisconnect = { [weak self] message in
            guard let self else { return }
            self.connected = false; self.error = message; self.activity = "Verbindung getrennt"
            self.activeTurns.removeAll(); self.resumedThreads.removeAll(); self.prompts.removeAll { !$0.desktop }; self.approvalItems.removeAll()
            self.queue.releaseChats(owner: self.runtimeOwner)
        }
    }
    private var liveConsumers = 0
    /// A menu-bar widget that only shows the usage limits is served by any cadence;
    /// the fast one belongs to a view that actually shows a chat and its queue. The
    /// store used to poll the app-server every two and ten seconds for the whole
    /// life of the app, whether or not anything displayed the result.
    private var nativeQueueInterval: UInt64 { liveConsumers > 0 ? 2_000_000_000 : 20_000_000_000 }
    private var pollInterval: UInt64 { liveConsumers > 0 ? 10_000_000_000 : 45_000_000_000 }

    /// Balanced by `releaseLiveUpdates`, called by the views showing chats.
    func retainLiveUpdates() {
        liveConsumers += 1
        guard liveConsumers == 1 else { return }
        // The running loops are still inside their slow sleep, so the view would
        // otherwise wait for it. Both measurements are taken right away instead.
        Task { [weak self] in
            await self?.refresh()
            await self?.refreshNativeQueue()
        }
    }
    func releaseLiveUpdates() {
        guard liveConsumers > 0 else { return }
        liveConsumers -= 1
    }

    func start() {
        guard poll == nil else { return }
        if enableDesktop { nativeQueueTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }; await self.refreshNativeQueue()
                let interval = self.nativeQueueInterval
                do { try await Task.sleep(nanoseconds: interval) } catch { return }
            }
        } }
        poll = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if !self.connected { await self.connect() }
                else {
                    await self.refresh()
                    self.recordActivity()
                    await self.loadUsage()
                    if self.selectedID != nil, !self.loadingHistory { await self.loadHistory() }
                    if self.selectedID != nil { await self.loadGoal() }
                    if let root = self.selectedRootID { await self.loadSubagents(root) }
                }
                let interval = self.pollInterval
                do { try await Task.sleep(nanoseconds: interval) } catch { return }
            }
        }
    }
    func stop() {
        nativeProjectionTask?.cancel(); nativeProjectionPending = nil; nativeProjectionEpoch = UUID()
        nativeQueueTask?.cancel(); nativeQueueTask = nil; queueTasks.values.forEach { $0.cancel() }; queueTasks.removeAll()
        poll?.cancel(); poll = nil; desktop.stop(); desktopConnected = false; connection.stop(); connected = false
        // These IDs belong to the terminated app-server process, never to the window's lifetime.
        resumedThreads.removeAll(); activeTurns.removeAll(); prompts.removeAll { !$0.desktop }; approvalItems.removeAll()
        queue.releaseChats(owner: runtimeOwner)
    }
    func connect() async {
        guard !connecting else { return }; connecting = true; defer { connecting = false }
        do {
            try await connection.connect(); connected = true; error = nil
            if enableDesktop { try? await desktop.connect(); desktopConnected = desktop.connected }
            await refresh()
            await loadUsage()
        } catch { self.error = error.localizedDescription; connected = false }
    }
    private var usageAttemptAt = Date.distantPast
    static func isUsageAuthenticationError(_ error: Error) -> Bool {
        let value = error.localizedDescription.lowercased()
        return ["token_expired","401 unauthorized","authentication token is expired","unauthenticated"].contains(where:value.contains)
    }
    func loadUsage(force: Bool = false) async {
        guard connected, !readingUsage, force || Date().timeIntervalSince(usageAttemptAt) >= 60 else { return }
        usageAttemptAt = Date(); readingUsage = true; defer { readingUsage = false }
        do {
            let response: [String:Any]
            do { response = try await connection.request("account/rateLimits/read") }
            catch {
                guard Self.isUsageAuthenticationError(error) else { throw error }
                // The app-server owns authentication and refreshes its own managed credential.
                _ = try await connection.request("account/read",["refreshToken":true])
                response = try await connection.request("account/rateLimits/read")
            }
            usageBuckets = CodexUsageBucket.parse(response); usageUpdatedAt = Date(); usageError = nil
        } catch {
            usageError = Self.isUsageAuthenticationError(error)
                ? "Die Codex-Anmeldung ist abgelaufen und konnte nicht automatisch erneuert werden. Bitte die Anmeldung im Codex-Desktop prüfen. Angezeigte frühere Werte sind nicht aktuell."
                : "Codex-Limits konnten nicht aktualisiert werden. Bitte erneut versuchen. Frühere Werte sind nicht aktuell."
        }
    }
    func reconnect() async {
        composerContextKey = ""; desktop.stop(); desktopConnected = false; connection.stop(); connected = false; resumedThreads.removeAll(); activeTurns.removeAll()
        await connect()
    }
    func refresh(older: Bool = false) async {
        guard connected, !refreshing else { return }; refreshing = true; defer { refreshing = false }
        do {
            if Date().timeIntervalSince(projectsLoadedAt) > 60 {
                if let response = try? await connection.request("project/list", ["limit": 100, "sortKey": "recencyAt", "sortDirection": "desc"]) {
                    let found = (response["data"] as? [[String: Any]] ?? []).compactMap { value -> Project? in
                        guard let id = value["id"] as? String, let name = value["name"] as? String else { return nil }
                        return Project(id: id, name: name, paths: (value["roots"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String })
                    }
                    if projects != found { projects = found }; projectsLoadedAt = Date()
                }
            }
            var params: [String: Any] = ["limit": 100, "sortKey": "updated_at", "sortDirection": "desc", "sourceKinds": ["cli", "vscode", "appServer"], "useStateDbOnly": true]
            params["archived"] = showingArchived
            var found: [CodexChat] = [], next: String? = older ? listCursor : nil
            let targetCount = older ? 0 : max(100, chats.count)
            repeat {
                if let next { params["cursor"] = next } else { params.removeValue(forKey: "cursor") }
                let result = try await connection.request("thread/list", params)
                found += (result["data"] as? [[String: Any]] ?? []).compactMap(CodexChat.init).filter { $0.parentID == nil }
                next = result["nextCursor"] as? String
            } while !older && found.count < targetCount && next != nil
            if enableDesktop && followAllChats {
                let active = await Task.detached(priority: .utility) { CodexLocalStats.runningIDs() }.value
                if active != desktopRunningIDs { desktopRunningIDs = active }
            }
            let runtime = Dictionary(chats.map { ($0.id, ($0.status, $0.flags)) }, uniquingKeysWith: { _, last in last })
            let incoming = found.map { chat -> CodexChat in
                var chat = chat
                if let status = desktop.runtimeStatus(chat.id) { chat.status = status["type"] as? String ?? chat.status; chat.flags = status["activeFlags"] as? [String] ?? [] }
                else if desktop.hasOwner(chat.id), let old = runtime[chat.id] { chat.status = old.0; chat.flags = old.1 }
                if let date = desktopActivityDates[chat.id] { chat.updatedAt = date }
                if let date = observedActiveAt[chat.id], date > chat.updatedAt { chat.updatedAt = date }
                return chat
            }
            let ids = Set(found.map(\.id))
            let locallyOwned = showingArchived ? [] : chats.filter { managedThreads.contains($0.id) && resumedThreads.contains($0.id) && !ids.contains($0.id) }
            let merged = older ? chats.filter { !ids.contains($0.id) } + incoming : incoming + locallyOwned
            let ordered = CodexChatOrder.sorted(merged, previous: stableChatOrder)
            if chats != ordered { chats = ordered }
            listCursor = next
            recordActivity()

            for id in Array(pendingProjects.keys) { await assignPendingProject(id) }
            if enableDesktop, !desktop.connected { try? await desktop.connect(); desktopConnected = desktop.connected }
            let followed = Self.followTargets(recent: recentChats, selectedID: selectedID, followAll: followAllChats, archived: showingArchived)
            for id in followed where enableDesktop && !checkingOwners.contains(id) && (connection.sharedServer || !resumedThreads.contains(id)) {
                checkingOwners.insert(id)
                Task { [weak self] in
                    guard let self else { return }
                    _ = await self.desktop.follow(id)
                    self.checkingOwners.remove(id); self.objectWillChange.send()
                }
            }
        } catch { self.error = error.localizedDescription }
    }
    static func followTargets(recent: [CodexChat], selectedID: String?, followAll: Bool, archived: Bool) -> [String] {
        // A selected archived, old or nested chat must reconnect even outside the recent-chat list.
        var result = selectedID.map { [$0] } ?? []
        if followAll && !archived { result += recent.map(\.id).filter { $0 != selectedID } }
        return result
    }
    func goal(_ operation: String, fields: [String: Any] = [:]) async throws -> [String: Any] {
        guard let id = selectedID, ["get", "set", "clear"].contains(operation) else { throw CodexFailure(message: "Wähle zuerst einen Chat.") }
        var params = fields; params["threadId"] = id
        if operation != "get" { params["origin"] = "user" }
        let response = try await connection.request("thread/goal/" + operation, params)
        if selectedID == id, operation == "get" || response["goal"] != nil || operation == "clear" {
            let value = CodexGoal(response["goal"] as? [String: Any]); if selectedGoal != value { selectedGoal = value }
        }
        return response
    }
    func loadGoal() async {
        guard let id = selectedID else { if selectedGoal != nil { selectedGoal = nil }; return }
        if desktop.hasOwner(id) { return }
        _ = try? await goal("get")
    }
    func project(for chat: CodexChat) -> Project? {
        if let id = chat.projectID { return projects.first { $0.id == id } }
        return projects.first { $0.paths.contains(chat.cwd) }
    }
    func folder(for chat: CodexChat) -> String { project(for: chat)?.paths.first ?? chat.cwd }
    func orderedFolders(_ values: [CodexChat]) -> [String] {
        var latest: [String: Int64] = [:]
        for chat in values { let path = folder(for: chat); latest[path] = max(latest[path] ?? Int64.min, CodexChatOrder.hour(chat.updatedAt)) }
        let ranks = Dictionary(stableFolderOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let firstAppearance = Dictionary(values.enumerated().map { (folder(for: $0.element), $0.offset) }, uniquingKeysWith: { first, _ in first })
        return latest.keys.sorted { a, b in
            if latest[a] != latest[b] { return (latest[a] ?? 0) > (latest[b] ?? 0) }
            if let ar = ranks[a], let br = ranks[b] { return ar < br }
            if ranks[a] == nil && ranks[b] != nil { return true }
            if ranks[a] != nil && ranks[b] == nil { return false }
            return (firstAppearance[a] ?? 0) < (firstAppearance[b] ?? 0)
        }
    }
    func folderName(_ path: String) -> String { projects.first { $0.paths.contains(path) }?.name ?? URL(fileURLWithPath: path).lastPathComponent }
    func showArchive(_ enabled: Bool) async {
        if enabled { nonArchivedChats = chats; showingArchived = true; chats = [] }
        else { let live = nonArchivedChats; showingArchived = false; chats = live }
        listCursor = nil; await refresh()
    }
    func archive(_ ids: [String], archived: Bool = true) async {
        do {
            for id in ids {
                if liveChats.first(where: { $0.id == id })?.status == "active" { throw CodexFailure(message: "Laufenden Chat zuerst beenden; er wurde nicht archiviert.") }
                _ = try await connection.request(archived ? "thread/archive" : "thread/unarchive", ["threadId": id])
                queue.removeChat(id)
                chats.removeAll { $0.id == id }
                if selectedID == id { newChat() }
            }
            await refresh()
        } catch { self.error = error.localizedDescription }
    }
    func move(_ ids: [String], to project: Project) async {
        do {
            for id in ids {
                _ = try await connection.request("thread/metadata/update", ["threadId": id, "projectId": project.id])
                let response = try await connection.request("thread/read", ["threadId": id, "includeTurns": false])
                guard (response["thread"] as? [String: Any])?["projectId"] as? String == project.id else { throw CodexFailure(message: "Die neue Projektzuordnung wurde von Codex nicht bestätigt.") }
                if let index = chats.firstIndex(where: { $0.id == id }) { chats[index].projectID = project.id }
            }
        } catch { self.error = error.localizedDescription }
    }
    func loadSubagents(_ root: String) async {
        guard !loadingAgentRoots.contains(root), Date().timeIntervalSince(agentsLoadedAt[root] ?? .distantPast) > 30 else { return }
        loadingAgentRoots.insert(root); agentErrors[root] = nil
        defer { loadingAgentRoots.remove(root) }
        do {
            var agents: [CodexChat] = []
            // Codex's stored spawn graph resolves all descendant depths, including
            // archived agents. Query each root independently so simultaneous
            // expansions cannot suppress one another.
            for archived in [false, true] {
                var cursor: String?
                repeat {
                    var params: [String: Any] = ["limit": 100, "ancestorThreadId": root, "archived": archived, "useStateDbOnly": true]
                    if let cursor { params["cursor"] = cursor }
                    let response = try await connection.request("thread/list", params)
                    agents += (response["data"] as? [[String: Any]] ?? []).compactMap(CodexChat.init)
                    cursor = response["nextCursor"] as? String
                } while cursor != nil
            }
            let descendants = Array(Dictionary(agents.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last }).values)
            subagents[root] = CodexChatOrder.sorted(descendants, previous: (subagents[root] ?? []).map(\.id))
            agentsLoadedAt[root] = Date()
            // Archived/idle descendants need no complete live transcript subscription.
            if enableDesktop {
                for agent in descendants where agent.status == "active" { Task { [weak self] in _ = await self?.desktop.follow(agent.id) } }
            }
        } catch { agentErrors[root] = "Subagenten konnten nicht geladen werden: " + error.localizedDescription }
    }
    func primeConversation(_ id: String, from source: CodexStore) {
        guard selectedID == id else { return }
        if chats.isEmpty, let chat = source.liveChats.first(where: { $0.id == id }) { chats = [chat] }
        if projects.isEmpty { projects = source.projects }
        if messages.isEmpty, source.selectedID == id {
            messages = source.messages; currentModel = source.currentModel; currentEffort = source.currentEffort
            if !messages.isEmpty { loadingHistory = false }
        }
        if serverQueues[id] == nil { serverQueues[id] = source.serverQueues[id] }
        if legacyQueues[id] == nil { legacyQueues[id] = source.legacyQueues[id] }
        publishNativeQueue(id)
    }
    @discardableResult func prepareSelection(_ id: String) -> Bool {
        guard !sending else { return false }
        selectionToken = UUID(); historyToken = UUID(); selectedID = id; currentModel = nil; currentEffort = nil; desktop.selectedID = id
        nativeProjectionEpoch = UUID(); nativeHistoryLimit = 80; latestNativeTranscript = nil; hasOlderNativeHistory = false;asyncQuestions = [];confirmedAsyncAnswers = []
        messages = []; olderCursor = nil; historyPagingInitialized = false; activity = ""; error = nil; loadingHistory = true
        return true
    }
    func finishSelection(_ id: String) async {
        guard selectedID == id else { return }
        let token = selectionToken
        async let setup = CodexTranscript.storedSetup(path:selected?.rolloutPath,threadID:id)
        if enableDesktop, connection.sharedServer || !resumedThreads.contains(id) { _ = await desktop.follow(id, resnapshot: true); objectWillChange.send() }
        guard selectedID == id, selectionToken == token else { return }
        if desktop.hasOwner(id) { loadingHistory = false } else { await loadHistory() }
        let initialSetup = await setup
        guard selectedID == id, selectionToken == token else { return }
        setupMessages[id] = initialSetup
        messages = preservingSubmissions(messages,in:id)
        if let root = selectedRootID { await loadSubagents(root) }
        await refreshNativeQueue()
    }
    func select(_ id: String) async {
        guard prepareSelection(id) else { return }
        await finishSelection(id)
    }
    func newChat(in project: Project? = nil) {
        guard !sending else { return }
        let target = project ?? selected.flatMap { self.project(for: $0) } ?? newChatProject
        workingDirectory = target?.paths.first ?? selected?.cwd ?? workingDirectory
        newChatProjectID = target?.id
        selectionToken = UUID(); nativeProjectionEpoch = UUID(); nativeHistoryLimit = 80; latestNativeTranscript = nil; hasOlderNativeHistory = false
        currentModel = nil; currentEffort = nil
        historyToken = UUID(); selectedID = nil; desktop.selectedID = nil; messages = [];asyncQuestions = [];confirmedAsyncAnswers = []; olderCursor = nil; historyPagingInitialized = false; loadingHistory = false; activity = ""; error = nil
    }
    func newChat(inFolder folder: String) {
        newChat(in: projects.first { $0.paths.contains(folder) })
        workingDirectory = folder
    }
    func selectNewChatProject(_ project: Project?) {
        guard selectedID == nil, !sending else { return }
        newChatProjectID = project?.id
        workingDirectory = project?.paths.first ?? NSHomeDirectory()
        composerContextKey = ""
    }
    private func assignPendingProject(_ id: String) async {
        guard let project = pendingProjects[id] else { return }
        do {
            _ = try await connection.request("thread/metadata/update", ["threadId": id, "projectId": project])
            let response = try await connection.request("thread/read", ["threadId": id, "includeTurns": false])
            guard (response["thread"] as? [String: Any])?["projectId"] as? String == project else { throw CodexFailure(message: "Projektzuordnung noch nicht bestätigt") }
            if let index = chats.firstIndex(where: { $0.id == id }) { chats[index].projectID = project }
            pendingProjects.removeValue(forKey: id)
            if selectedID == id, error?.hasPrefix("Die Nachricht wurde übergeben. Die Projektzuordnung") == true { self.error = nil }
        } catch {
            // A new rollout can still be empty immediately after turn/start.
            // The normal poll retries the metadata only; never resend the turn.
            if error.localizedDescription.contains("is empty") { return }
            if selectedID == id { self.error = "Die Nachricht wurde übergeben. Die Projektzuordnung wird erneut versucht." }
        }
    }
    func loadHistory(older: Bool = false) async {
        guard let id = selectedID, connected else { return }
        if !older, desktop.hasOwner(id), latestNativeTranscript != nil { return }
        let token = UUID(); historyToken = token; loadingHistory = true
        defer { if historyToken == token { loadingHistory = false } }
        do {
            var params: [String: Any] = ["threadId": id, "limit": 12, "itemsView": "full", "sortDirection": "desc"]
            if older, let olderCursor { params["cursor"] = olderCursor }
            let response: [String:Any]
            do { response = try await connection.request("thread/turns/list", params) }
            catch let error as CodexRPCFailure where !older && (error.message.contains("not supported") || error.code == -32601) {
                let stored = try await connection.request("thread/read",["threadId":id,"includeTurns":true])
                response = ["data":Array(((stored["thread"] as? [String:Any])?["turns"] as? [[String:Any]] ?? []).reversed())]
            }
            let turns = response["data"] as? [[String: Any]] ?? []
            let items = turns.reversed().flatMap(CodexTranscript.items).compactMap(CodexMessage.from)
            guard selectedID == id, historyToken == token else { return }
            // A persisted poll can finish after live streaming has already supplied
            // a newer timeline. Never append an older partial source over that view.
            if !older, desktop.hasOwner(id), latestNativeTranscript != nil { return }
            // Once canonical history is available, retire synthetic rollout rows instead
            // of merging raw prompt scaffolding and duplicates into the restored chat.
            messages.removeAll { $0.id.hasPrefix("stored-") }
            let existing = Set(items.map(\.id))
            if older { messages = items + messages.filter { !existing.contains($0.id) } }
            else {
                let incoming = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
                let known = Set(messages.map(\.id))
                messages = messages.map { incoming[$0.id] ?? $0 } + items.filter { !known.contains($0.id) }
            }
            messages = preservingSubmissions(messages,in:id)
            // Refreshing the recent tail must not rewind pagination already
            // advanced by the reader (including a confirmed end of history).
            if older || !historyPagingInitialized { olderCursor = response["nextCursor"] as? String }
            historyPagingInitialized = true
            if !older { asyncQuestions = CodexAsyncQuestion.pending(in:Array(turns.reversed())).filter { !confirmedAsyncAnswers.contains($0.id) } }
            if connection.sharedServer, let turn = turns.first, turn["status"] as? String == "inProgress", let turnID = turn["id"] as? String { activeTurns[id] = turnID }
        } catch {
            guard selectedID == id, historyToken == token else { return }
            if enableDesktop, let path = selected?.rolloutPath {
                let stored = await CodexTranscript.storedMessages(path: path)
                guard selectedID == id, historyToken == token else { return }
                if !stored.isEmpty && messages.isEmpty { messages = stored }
                if !messages.isEmpty { return }
            }
            self.error = error.localizedDescription
        }
    }
    private func publishNativeQueue(_ id: String) {
        let server = serverQueues[id] ?? []
        let known = Set(server.flatMap { [$0.id, $0.raw["clientUserMessageId"] as? String ?? $0.id] })
        let messages = server + (legacyQueues[id] ?? []).filter { !known.contains($0.id) }
        if nativeQueuedMessages[id] != messages { nativeQueuedMessages[id] = messages }
    }
    func refreshNativeQueue() async {
        guard let id = selectedID, connected, readingNativeQueues.insert(id).inserted else { return }
        defer { readingNativeQueues.remove(id) }
        // Current Codex stores queued submissions in its app-server, not in global-state JSON.
        do {
            var values: [[String: Any]] = [], cursor: String?
            repeat {
                var params: [String: Any] = ["threadId": id, "limit": 100]
                if let cursor { params["cursor"] = cursor }
                let result = try await connection.request("thread/queue/list", params)
                guard let page = result["data"] as? [[String: Any]], page.allSatisfy({ CodexNativeQueuedMessage($0) != nil }) else { throw CodexFailure(message: "Codex lieferte eine unvollständige Warteschlange.") }
                values += page; cursor = result["nextCursor"] as? String
            } while cursor != nil
            serverQueues[id] = values.compactMap(CodexNativeQueuedMessage.init)
        } catch { /* Keep the last confirmed server snapshot on transient errors. */ }
        if !broadcastQueueIDs.contains(id) {
            let home = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex"
            let url = URL(fileURLWithPath: home + "/.codex-global-state.json")
            // The same file and the same chat give the same queue, so an unchanged
            // file is skipped and only its size and date are read.
            let stamp = (try? FileManager.default.attributesOfItem(atPath: url.path)).flatMap { info -> (chat: String, size: Int, modified: Date)? in
                guard let size = (info[.size] as? NSNumber)?.intValue, let modified = info[.modificationDate] as? Date else { return nil }
                return (id, size, modified)
            }
            let unchanged = stamp.map { current in
                legacyStateStamp.map { $0 == current } == true
            } == true
            if !unchanged {
                let values = await Task.detached(priority: .utility) { () -> [[String: Any]]? in
                    guard let data = try? Data(contentsOf: url) else { return nil }
                    return Self.nativeQueueSnapshot(data, for: id)
                }.value
                if let values, !broadcastQueueIDs.contains(id) {
                    legacyQueues[id] = values.compactMap(CodexNativeQueuedMessage.init)
                    legacyStateStamp = stamp
                } else {
                    // A missing or malformed file must be read again next time.
                    legacyStateStamp = nil
                }
            }
        }
        publishNativeQueue(id)
    }
    func removeNativeQueued(_ message: String, in id: String) async {
        do {
            if nativeQueuedMessages[id]?.first(where: { $0.id == message })?.isServerQueue == true {
                let response = try await connection.request("thread/queue/delete", ["threadId": id, "queuedSubmissionId": message])
                guard response["deleted"] as? Bool == true else { await refreshNativeQueue(); return }
                serverQueues[id]?.removeAll { $0.id == message }
            } else {
                _ = await desktop.follow(id); try await desktop.removeQueued(message, in: id)
                broadcastQueueIDs.insert(id); legacyQueues[id]?.removeAll { $0.id == message }
            }
            publishNativeQueue(id)
        } catch { self.error = error.localizedDescription }
    }
    func editNativeQueued(_ message: CodexNativeQueuedMessage, in id: String, text: String) async -> Bool {
        guard message.isServerQueue else { openInCodex(id); return false }
        do {
            let input = try message.editedInput(text)
            let response = try await connection.request("thread/queue/update", ["threadId": id, "queuedSubmissionId": message.id, "input": input])
            guard let raw = response["queuedSubmission"] as? [String: Any], let confirmed = CodexNativeQueuedMessage(raw), confirmed.id == message.id else { throw CodexFailure(message: "Codex hat die Änderung nicht bestätigt. Bitte Warteschlange erneut prüfen.") }
            if let index = serverQueues[id]?.firstIndex(where: { $0.id == message.id }) { serverQueues[id]?[index] = confirmed }
            publishNativeQueue(id); return true
        } catch { self.error = error.localizedDescription; return false }
    }
    /// An unavailable or malformed snapshot is not an empty queue.
    nonisolated static func nativeQueueSnapshot(_ data: Data, for id: String) -> [[String: Any]]? {
        guard let state = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let queues = state["queued-follow-ups"] as? [String: Any] else { return nil }
        guard let value = queues[id] else { return [] }
        guard let values = value as? [[String: Any]], values.allSatisfy({ CodexNativeQueuedMessage($0) != nil }) else { return nil }
        return values
    }
    func submit(_ text: String, references: [CodexReference] = []) async -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !references.isEmpty else { return false }
        let sourceKey = selectedID ?? "new"
        if let id = selectedID, currentTurn != nil || selected?.status == "active" || !canSend {
            enqueue(text, references: references, in: id)
            clearAcceptedDraft(in: id, submittedText: text, references: references)
            return true
        }
        // The composer must clear on the send action, not after a slow IPC receipt.
        let cleared = clearAcceptedDraft(in: sourceKey, submittedText: text, references: references)
        let accepted = await send(text, references: references, clearDraftOnAcceptance: !cleared)
        if !accepted && cleared {
            let restoreKey = sourceKey == "new" ? (selectedID ?? sourceKey) : sourceKey
            if (drafts[restoreKey] ?? "").isEmpty && (self.references[restoreKey] ?? []).isEmpty {
                drafts[restoreKey] = text
                self.references[restoreKey] = references
            }
        }
        return accepted
    }
    func enqueue(_ text: String, references: [CodexReference] = [], in id: String) {
        let message = CodexQueuedMessage(id: UUID(), text: text, references: references, options: options[id] ?? CodexTurnOptions(), cwd: selected?.id == id ? selected!.cwd : workingDirectory, modelHint: currentModel ?? models.first?.id ?? "")
        queue.messages[id, default: []].append(message)
    }
    func editQueued(_ message: UUID, in id: String, text: String) {
        guard let index = queuedMessages[id]?.firstIndex(where: { $0.id == message }) else { return }
        queue.messages[id]?[index].text = text
    }
    func moveQueued(_ message: UUID, in id: String, before target: UUID) {
        guard !sending, message != target, var items = queuedMessages[id], let source = items.firstIndex(where: { $0.id == message }), items.contains(where: { $0.id == target }) else { return }
        let item = items.remove(at: source); items.insert(item, at: items.firstIndex(where: { $0.id == target })!); queue.messages[id] = items
    }
    func moveQueued(_ message: UUID, in id: String, offset: Int) {
        guard !sending, var items = queuedMessages[id], let index = items.firstIndex(where: { $0.id == message }), items.indices.contains(index + offset) else { return }
        items.swapAt(index, index + offset); queue.messages[id] = items
    }
    func forkCurrent() async {
        guard let id = selectedID, !sending else { return }
        do {
            let response = try await connection.request("thread/fork", ["threadId": id, "cwd": selected?.cwd ?? workingDirectory])
            guard let thread = response["thread"] as? [String: Any], let chat = CodexChat(thread) else { throw CodexFailure(message: "Codex hat den neuen Chat nicht bestätigt.") }
            managedThreads.insert(chat.id); if !chats.contains(where: { $0.id == chat.id }) { chats.insert(chat, at: 0) }
            await select(chat.id)
        } catch { self.error = error.localizedDescription }
    }
    func moveNativeQueued(_ message: String, in id: String, before target: String? = nil, offset: Int = 0) async {
        guard var items = serverQueues[id], let index = items.firstIndex(where: { $0.id == message }) else { return }
        if let target {
            guard target != message, items.contains(where: { $0.id == target }) else { return }
            let item = items.remove(at: index); items.insert(item, at: items.firstIndex(where: { $0.id == target })!)
        } else { guard items.indices.contains(index + offset) else { return }; items.swapAt(index, index + offset) }
        do {
            _ = try await connection.request("thread/queue/reorder", ["threadId": id, "queuedSubmissionIds": items.map(\.id)])
            await refreshNativeQueue()
        } catch { self.error = "Reihenfolge wurde nicht bestätigt. " + error.localizedDescription }
    }
    func queueNeedsReview(_ message: UUID) -> Bool { queue.needsReview.contains(message) }
    func removeQueued(_ message: UUID, in id: String) { queue.messages[id]?.removeAll { $0.id == message }; queue.needsReview.remove(message) }
    func deliverQueued(_ message: UUID, in id: String, steer: Bool) async -> Bool {
        guard !sending, connected, !queue.editing.contains(message), let item = queuedMessages[id]?.first(where: { $0.id == message }) else { return false }
        guard queue.claim(id) else { return false }
        sending = true; error = nil; queue.ready.remove(id)
        let epoch = queue.epochs[id] ?? 0
        defer { sending = false; queue.release(id) }
        let input: [[String: Any]] = (item.text.isEmpty ? [] : [["type": "text", "text": item.text]]) + item.references.map(\.input)
        let params = item.options.parameters(cwd: item.cwd, fallbackModel: item.modelHint)
        let echo = beginEcho(id,input:input)
        do {
            if enableDesktop, !managedThreads.contains(id) { _ = await desktop.recoverOwner(id) }
            if desktop.hasOwner(id) {
                try await desktop.send(item.text, to: id, active: steer, inputs: input, options: params)
            } else {
                try await resumeManagedThread(id)
                if steer, let turn = activeTurns[id] {
                    let result = try await connection.request("turn/steer", ["threadId": id, "expectedTurnId": turn, "input": input])
                    guard let acceptedTurn = result["turnId"] as? String, !acceptedTurn.isEmpty else { throw CodexFailure(message: "Codex hat die Steuerung nicht bestätigt. Die Nachricht bleibt erhalten.") }
                } else {
                    var request = params; request["threadId"] = id; request["input"] = input
                    let result = try await startManagedTurn(id, parameters: request)
                    guard let confirmed = result["turn"] as? [String: Any], let confirmedID = confirmed["id"] as? String, !confirmedID.isEmpty else { throw CodexFailure(message: "Codex hat den Start nicht bestätigt. Die Nachricht bleibt erhalten.") }
                    if let turn = result["turn"] as? [String: Any], let turnID = turn["id"] as? String, turn["status"] as? String == "inProgress", !completedTurns.contains(turnID) { activeTurns[id] = turnID }
                }
            }
            if options[id] == item.options { pendingOptionIDs.remove(id) }
            removeQueued(message, in: id)
            queue.delivered(id, since: epoch)
            return true
        } catch {
            discardEcho(echo,in:id)
            queue.needsReview.insert(message)
            self.error = error.localizedDescription + " Bitte vor erneutem Senden den Originalchat prüfen."
            return false
        }
    }
    private func queueCompleted(_ id: String) {
        queue.observe(id, active: false)
        scheduleQueue(id)
    }
    private func scheduleQueue(_ id: String) {
        guard connected, desktop.hasOwner(id) || managedThreads.contains(id), queueTasks[id] == nil, let first = queuedMessages[id]?.first, !queue.editing.contains(first.id), !queue.needsReview.contains(first.id), queue.ready.contains(id) else { return }
        queueTasks[id] = Task { [weak self] in
            guard let self else { return }
            while self.sending { do { try await Task.sleep(nanoseconds: 30_000_000) } catch { return } }
            if !Task.isCancelled, let first = self.queuedMessages[id]?.first, !self.queue.editing.contains(first.id), !self.queue.needsReview.contains(first.id), self.queue.ready.contains(id), !self.queue.blocked.contains(id) { if !(await self.deliverQueued(first.id, in: id, steer: false)) { self.queue.ready.remove(id) } }
            self.queueTasks[id] = nil
            if self.queue.ready.contains(id), !self.queue.blocked.contains(id), let next = self.queuedMessages[id]?.first, !self.queue.needsReview.contains(next.id) { self.scheduleQueue(id) }
        }
    }
    private func resumeManagedThread(_ id: String) async throws {
        guard !resumedThreads.contains(id) else { return }
        if !connection.sharedServer, queue.ownedChats[id]?.status == "active" || selectedID == id && selected?.status == "active" {
            throw CodexFailure(message: "Dieser Chat läuft bereits in einer anderen Verbindung. Warte auf den Abschluss oder sende im ausführenden Fenster. Der Entwurf bleibt erhalten.")
        }
        _ = try await connection.request("thread/resume", ["threadId": id, "excludeTurns": true])
        managedThreads.insert(id); resumedThreads.insert(id)
    }
    private func startManagedTurn(_ id: String, parameters: [String: Any]) async throws -> [String: Any] {
        do { return try await connection.request("turn/start", parameters) }
        catch let error as CodexRPCFailure where error.isMissingThread(id) && managedThreads.contains(id) {
            // The first start was explicitly rejected. Never retry timeouts, ambiguous receipts,
            // steering, or external-owner requests: they may already have executed.
            resumedThreads.remove(id); activeTurns.removeValue(forKey: id)
            try await resumeManagedThread(id)
            return try await connection.request("turn/start", parameters)
        }
    }
    func send(_ text: String, references: [CodexReference] = [], clearDraftOnAcceptance: Bool = true) async -> Bool {
        let submittedText = text
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!text.isEmpty || !references.isEmpty), canSend else { return false }
        sending = true; error = nil; defer { sending = false }
        let sendingThreadID = selectedID
        let key = selectedID ?? "new"
        let option = options[key] ?? CodexTurnOptions()
        let turnParameters = option.parameters(cwd: selected?.cwd ?? workingDirectory, fallbackModel: currentModel ?? models.first?.id ?? "")
        let input: [[String: Any]] = (text.isEmpty ? [] : [["type": "text", "text": text]]) + references.map(\.input)
        var echoThread = selectedID
        var echoKey = selectedID.map { beginEcho($0,input:input) }
        do {
            if let id = selectedID, !resumedThreads.contains(id), enableDesktop { _ = await desktop.recoverOwner(id) }
            guard selectedID == sendingThreadID else { throw CodexFailure(message:"Der Chat wurde während der Übergabe gewechselt. Der Entwurf bleibt erhalten.") }
            if let id = selectedID, desktop.hasOwner(id) {
                try await desktop.send(text, to: id, active: currentTurn != nil || selected?.status == "active", inputs: input, options: turnParameters)
                if clearDraftOnAcceptance { clearAcceptedDraft(in: id, submittedText: submittedText, references: references) }
                if options[id] == option { pendingOptionIDs.remove(id) }; activity = "An Codex übergeben"; return true
            }
            let id: String
            if let selectedID { id = selectedID }
            else {
                var start: [String: Any] = ["cwd": workingDirectory]
                if let project = newChatProjectID { start["projectId"] = project }
                let result = try await connection.request("thread/start", start)
                guard let json = result["thread"] as? [String: Any], let chat = CodexChat(json) else { throw CodexFailure(message: "Codex hat keine Chat-ID geliefert.") }
                id = chat.id; managedThreads.insert(id); resumedThreads.insert(id); selectedID = id
                if let project = newChatProjectID, chat.projectID != project { pendingProjects[id] = project }
                chats.removeAll { $0.id == id }; chats.insert(chat, at: 0)
                options[id] = option
                if clearDraftOnAcceptance { drafts[id] = text; self.references[id] = references }
                echoThread = id; echoKey = beginEcho(id,input:input)
            }
            try await resumeManagedThread(id)
            if let turnID = activeTurns[id] {
                let response = try await connection.request("turn/steer", ["threadId": id, "expectedTurnId": turnID, "input": input])
                guard let accepted = response["turnId"] as? String, !accepted.isEmpty else { throw CodexFailure(message:"Codex hat die Nachricht nicht bestätigt. Der Entwurf bleibt erhalten.") }
            } else {
                var params = turnParameters; params["threadId"] = id; params["input"] = input
                let result = try await startManagedTurn(id, parameters: params)
                guard let turn = result["turn"] as? [String: Any], let confirmedID = turn["id"] as? String, !confirmedID.isEmpty else { throw CodexFailure(message: "Codex hat den Start nicht bestätigt. Der Entwurf bleibt erhalten; bitte vor erneutem Senden den Chat prüfen.") }
                if let turn = result["turn"] as? [String: Any], let turnID = turn["id"] as? String, !completedTurns.contains(turnID), turn["status"] as? String == "inProgress" { activeTurns[id] = turnID }
            }
            // Clear both the original draft and its migrated chat copy as soon as
            // delivery is confirmed, before refresh can recreate the composer.
            if clearDraftOnAcceptance {
                clearAcceptedDraft(in: id, submittedText: submittedText, references: references)
                if key != id { clearAcceptedDraft(in: key, submittedText: submittedText, references: references) }
            }
            publishManagedChats()
            await assignPendingProject(id)
            if activeTurns[id] != nil { activity = "Codex arbeitet …" }; await refresh()
            let setup = await CodexTranscript.storedSetup(path:chats.first { $0.id == id }?.rolloutPath,threadID:id)
            if selectedID == id, !setup.isEmpty { setupMessages[id] = setup; messages = preservingSubmissions(messages,in:id) }
            return true
        } catch {
            if let echoThread, let echoKey { discardEcho(echoKey,in:echoThread) }
            self.error = error.localizedDescription; return false
        }
    }
    @discardableResult private func clearAcceptedDraft(in key: String, submittedText: String, references submittedReferences: [CodexReference]) -> Bool {
        let draft = drafts[key] ?? ""
        guard (draft == submittedText || draft == submittedText.trimmingCharacters(in: .whitespacesAndNewlines)),
              (references[key] ?? []) == submittedReferences else { return false }
        drafts[key] = ""
        references[key] = []
        return true
    }
    func interrupt() async {
        guard let id = selectedID, let turnID = activeTurns[id] else { return }
        do {
            if desktop.hasOwner(id) { try await desktop.interrupt(id, turnID: turnID) }
            else { _ = try await connection.request("turn/interrupt", ["threadId": id, "turnId": turnID]) }
        }
        catch { self.error = error.localizedDescription }
    }
    func canAnswer(_ prompt: CodexPrompt) -> Bool {
        let supported = ["item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/tool/requestUserInput", "item/permissions/requestApproval", "mcpServer/elicitation/request"]
        return !answeringPrompts.contains(prompt.id) && supported.contains(prompt.method) && (prompt.desktop ? desktop.connected && desktop.hasOwner(prompt.threadID) : connected)
    }
    func answer(_ prompt: CodexPrompt, result: [String: Any]) {
        guard canAnswer(prompt) else { return }
        if prompt.desktop {
            answeringPrompts.insert(prompt.id)
            Task {
                defer { answeringPrompts.remove(prompt.id) }
                do {
                    try await desktop.answer(prompt.requestID, method: prompt.method, in: prompt.threadID, result: result)
                    prompts.removeAll { $0.id == prompt.id }
                } catch { self.error = error.localizedDescription }
            }
        } else {
            do { try connection.reply(id: prompt.requestID, result: result); prompts.removeAll { $0.id == prompt.id } }
            catch { self.error = error.localizedDescription }
        }
    }
    private func syncNativePrompts(_ id: String, state: [String: Any]) {
        guard let requests = state["requests"] as? [[String: Any]] else { return }
        if requests.isEmpty {
            if prompts.contains(where: { $0.desktop && $0.threadID == id }) { prompts.removeAll { $0.desktop && $0.threadID == id } }
            nativePromptPayloads.removeValue(forKey: id); return
        }
        let items = CodexTranscript.turns(state).flatMap { $0["items"] as? [[String: Any]] ?? [] }
        let enriched = requests.compactMap { request -> [String: Any]? in
            guard request["completed"] as? Bool != true, let requestID = request["id"], let method = request["method"] as? String else { return nil }
            var params = request["params"] as? [String: Any] ?? [:]
            if let itemID = params["itemId"] as? String, let item = items.first(where: { $0["id"] as? String == itemID }) { for (key,value) in item where params[key] == nil { params[key] = value } }
            return ["id":requestID, "method":method, "params":params]
        }
        let payload = try? JSONSerialization.data(withJSONObject: enriched, options: .sortedKeys)
        guard payload != nativePromptPayloads[id] else { return }; nativePromptPayloads[id] = payload
        let old = prompts.filter { $0.desktop && $0.threadID == id }
        let incoming = enriched.map { request -> CodexPrompt in
            let requestID = request["id"]!, method = request["method"] as! String
            let existing = old.first { String(describing:$0.requestID) == String(describing:requestID) && $0.method == method }
            return CodexPrompt(id: existing?.id ?? UUID(), requestID:requestID, method:method, threadID:id, params:request["params"] as! [String:Any], desktop:true)
        }
        prompts = prompts.filter { !$0.desktop || $0.threadID != id } + incoming
    }
    func chooseDirectory() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.prompt = "Projekt wählen"; panel.directoryURL = URL(fileURLWithPath: workingDirectory)
        if panel.runModal() == .OK, let url = panel.url { newChatProjectID = projects.first { $0.paths.contains(url.path) }?.id; workingDirectory = url.path }
    }
    func chooseExecutable() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.canChooseFiles = true; panel.prompt = "Codex CLI wählen"
        if panel.runModal() == .OK, let url = panel.url {
            UserDefaults.standard.set(url.path, forKey: "codexExecutable")
            Task { await reconnect() }
        }
    }
    func openInCodex(_ id: String) {
        guard let url = URL(string: "codex://threads/" + id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!) else { return }
        NSWorkspace.shared.open(url)
    }
    private func applyDesktopState(_ id: String, _ state: [String: Any]) {
        guard connection.sharedServer || !resumedThreads.contains(id) else { return }
        if id == selectedID, error?.hasPrefix("Der ursprüngliche Codex-Chat ist gerade nicht erreichbar.") == true { error = nil }
        syncNativePrompts(id, state: state)
        if let runtime = state["threadRuntimeStatus"] as? [String: Any], let status = runtime["type"] as? String, ["active", "idle"].contains(status) {
            queue.observe(id, active: status == "active"); if status == "idle" { scheduleQueue(id) }
        }

        if showingArchived, let index = nonArchivedChats.firstIndex(where: { $0.id == id }), let status = state["threadRuntimeStatus"] as? [String: Any] {
            var chat = nonArchivedChats[index]; chat.status = status["type"] as? String ?? "notLoaded"; chat.flags = status["activeFlags"] as? [String] ?? []
            if chat != nonArchivedChats[index] { objectWillChange.send(); nonArchivedChats[index] = chat }
        }
        if let index = chats.firstIndex(where: { $0.id == id }), let status = state["threadRuntimeStatus"] as? [String: Any] {
            var updatedChat = chats[index]
            updatedChat.status = status["type"] as? String ?? "notLoaded"; updatedChat.flags = status["activeFlags"] as? [String] ?? []
            if let updated = state["recencyAt"] as? NSNumber, updated.doubleValue > 0 { let date = Date(timeIntervalSince1970: updated.doubleValue > 10_000_000_000 ? updated.doubleValue / 1000 : updated.doubleValue); updatedChat.updatedAt = date; desktopActivityDates[id] = date }
            if updatedChat.status == "active", Date().timeIntervalSince(observedActiveAt[id] ?? .distantPast) >= 60 {
                observedActiveAt[id] = Date()
            }
            if let date = observedActiveAt[id], date > updatedChat.updatedAt { updatedChat.updatedAt = date }
            if updatedChat != chats[index] {
                var updated = chats; updated[index] = updatedChat
                chats = CodexChatOrder.sorted(updated, previous: stableChatOrder)
            }
        }
        for root in Array(subagents.keys) {
            if let index = subagents[root]?.firstIndex(where: { $0.id == id }), let status = state["threadRuntimeStatus"] as? [String: Any] {
                subagents[root]?[index].status = status["type"] as? String ?? "notLoaded"
                subagents[root]?[index].flags = status["activeFlags"] as? [String] ?? []
            }
        }
        guard id == selectedID else { return }
        if state.keys.contains("threadGoal") { let value = CodexGoal(state["threadGoal"] as? [String: Any]); if selectedGoal != value { selectedGoal = value } }
        let liveSettings = CodexLiveSettings(state)
        if let model = liveSettings.model, currentModel != model { currentModel = model }
        if let effort = liveSettings.effort, currentEffort != effort { currentEffort = effort }
        if !pendingOptionIDs.contains(id) {
            var value = options[id] ?? CodexTurnOptions()
            if let model = liveSettings.model { value.model = model }
            if let effort = liveSettings.effort { value.effort = effort }
            if options[id] != value { options[id] = value }
        }
        let turns = CodexTranscript.turns(state)
        if !turns.isEmpty { latestNativeTranscript = state; projectNativeTranscript(state) }
        if let turn = turns.last, turn["status"] as? String == "inProgress", let turnID = turn["turnId"] as? String ?? turn["id"] as? String {
            activeTurns[id] = turnID; if activity != "Codex arbeitet …" { activity = "Codex arbeitet …" }
        } else if !turns.isEmpty { activeTurns.removeValue(forKey: id); if !activity.isEmpty { activity = "" } }
    }
    private func projectNativeTranscript(_ state: [String: Any]) {
        guard let id = selectedID else { return }
        nativeProjectionPending = (id, nativeProjectionEpoch, nativeHistoryLimit, state)
        guard nativeProjectionTask == nil else { return }
        nativeProjectionTask = Task { [weak self] in
            guard let self else { return }
            while let next = self.nativeProjectionPending, !Task.isCancelled {
                self.nativeProjectionPending = nil
                let projected = await Task.detached(priority: .userInitiated) { CodexTranscript.window(next.state, limit: next.limit) }.value
                guard !Task.isCancelled, self.selectedID == next.id, self.nativeProjectionEpoch == next.epoch, self.nativeHistoryLimit == next.limit else { continue }
                let old = Dictionary(self.messages.compactMap { message in message.activity.map { (message.id, $0) } }, uniquingKeysWith: { _, last in last })
                let native = projected.messages.map { self.preservingActivity($0, old: old[$0.id]) }
                let incoming = self.preservingSubmissions(CodexTranscript.mergingLiveWindow(self.messages, incoming: native),in:next.id)
                if self.messages != incoming { self.messages = incoming }
                let questions = projected.questions.filter { !self.confirmedAsyncAnswers.contains($0.id) }
                if self.asyncQuestions != questions { self.asyncQuestions = questions }
                if self.hasOlderNativeHistory != projected.hasMore { self.hasOlderNativeHistory = projected.hasMore }
                if self.loadingHistory { self.loadingHistory = false }
            }
            self.nativeProjectionTask = nil
        }
    }
    func loadOlderNativeHistory() async {
        guard let id = selectedID, let state = latestNativeTranscript, hasOlderNativeHistory else { return }
        let epoch = nativeProjectionEpoch
        let count = CodexTranscript.turns(state).reduce(0) { $0 + ($1["items"] as? [[String:Any]] ?? []).count }
        if nativeHistoryLimit >= count, CodexTranscript.mayHaveOlder(state) {
            do {
                try await desktop.loadCompleteHistory(id)
                for _ in 0..<200 where selectedID == id && nativeProjectionEpoch == epoch && latestNativeTranscript.map(CodexTranscript.mayHaveOlder) == true {
                    try await Task.sleep(nanoseconds:10_000_000)
                }
            } catch { self.error = "Älterer Verlauf konnte nicht geladen werden: " + error.localizedDescription; return }
        }
        guard selectedID == id, nativeProjectionEpoch == epoch, let current = latestNativeTranscript else { return }
        nativeHistoryLimit += 80; projectNativeTranscript(current)
        await nativeProjectionTask?.value
    }
    private func event(_ method: String, _ p: [String: Any]) {
        let id = p["threadId"] as? String
        switch method {
        case "thread/queue/changed":
            if id == selectedID { Task { await refreshNativeQueue() } }
        case "account/rateLimits/updated":
            let parsed = CodexUsageBucket.parse(p)
            if !parsed.isEmpty { usageBuckets = parsed; usageUpdatedAt = Date(); usageError = nil }
        case "thread/goal/updated":
            if id == selectedID { let value = CodexGoal(p["goal"] as? [String: Any]); if selectedGoal != value { selectedGoal = value } }
        case "thread/started":
            if let json = p["thread"] as? [String: Any], var chat = CodexChat(json) {
                if let status = desktop.runtimeStatus(chat.id) { chat.status = status["type"] as? String ?? chat.status; chat.flags = status["activeFlags"] as? [String] ?? [] }
                else if desktop.hasOwner(chat.id), let old = liveChats.first(where: { $0.id == chat.id }) { chat.status = old.status; chat.flags = old.flags }
                if let date = desktopActivityDates[chat.id] { chat.updatedAt = date }
                if let date = observedActiveAt[chat.id], date > chat.updatedAt { chat.updatedAt = date }
                let ordered = CodexChatOrder.sorted(liveChats.filter { $0.id != chat.id } + [chat], previous: stableChatOrder)
                if showingArchived { objectWillChange.send(); nonArchivedChats = ordered } else { chats = ordered }
            }
        case "thread/status/changed":
            if let id, desktop.hasOwner(id) { return }
            if let index = chats.firstIndex(where: { $0.id == id }), let status = p["status"] as? [String: Any] {
                chats[index].status = status["type"] as? String ?? "notLoaded"; chats[index].flags = status["activeFlags"] as? [String] ?? []
            }
        case "thread/archived", "thread/deleted":
            if let id { queue.removeChat(id) }
            chats.removeAll { $0.id == id }
            if selectedID == id { newChat() }
        case "thread/name/updated":
            if let index = chats.firstIndex(where: { $0.id == id }), let name = p["threadName"] as? String ?? p["name"] as? String { chats[index].title = name }
        case "turn/started":
            if let id, let turn = p["turn"] as? [String: Any], let turnID = turn["id"] as? String { activeTurns[id] = turnID; queue.observe(id, active: true); publishManagedChats() }
        case "turn/completed":
            if let turn = p["turn"] as? [String: Any], let turnID = turn["id"] as? String { completedTurns.insert(turnID) }
            if let id {
                activeTurns.removeValue(forKey: id)
                if let index = chats.firstIndex(where: { $0.id == id }) { chats[index].status = "idle"; chats[index].flags = [] }
                prompts.removeAll { !$0.desktop && $0.threadID == id }; queueCompleted(id)
            }
            if id == selectedID {
                let turn = p["turn"] as? [String: Any] ?? [:]
                let status = turn["status"] as? String ?? "unknown"
                activity = status == "completed" ? "Antwort abgeschlossen" : status == "interrupted" ? "Unterbrochen" : "Antwort fehlgeschlagen"
                if let err = turn["error"] as? [String: Any] { error = err["message"] as? String }
            }
            Task { await refresh() }
        case "item/started", "item/completed":
            if let id, let item = p["item"] as? [String: Any], let itemID = item["id"] as? String {
                let key = id + ":" + itemID
                if method == "item/started", ["commandExecution", "fileChange"].contains(item["type"] as? String ?? "") { approvalItems[key] = item }
                if method == "item/completed" { approvalItems.removeValue(forKey: key) }
            }
            guard let id, id == selectedID, let item = p["item"] as? [String: Any] else { return }
            if var message = CodexMessage.from(item) {
                message = preservingActivity(message)
                if method == "item/started", message.activity?.isRunning == true, message.activity?.startedAt == nil { message.activity?.startedAt = Date() }
                if let index = messages.firstIndex(where: { $0.id == message.id }) { messages[index] = message }
                else { messages.append(message) }
                messages = preservingSubmissions(messages,in:id)
            } else if method == "item/started" {
                switch item["type"] as? String {
                case "commandExecution": activity = "Befehl wird ausgeführt …"
                case "fileChange": activity = "Dateien werden bearbeitet …"
                case "mcpToolCall": activity = "Tool wird ausgeführt …"
                default: break
                }
            }
        case "item/agentMessage/delta":
            guard id == selectedID, let itemID = p["itemId"] as? String, let delta = p["delta"] as? String else { return }
            if let index = messages.firstIndex(where: { $0.id == itemID }) { messages[index].text += delta }
            else { messages.append(CodexMessage(id: itemID, role: "Codex", text: delta)) }
        case "item/commandExecution/outputDelta":
            guard id == selectedID, let itemID = p["itemId"] as? String, let delta = p["delta"] as? String, let index = messages.firstIndex(where: { $0.id == itemID }), var details = messages[index].activity else { return }
            let combined = details.output + delta; details.outputTruncated = details.outputTruncated || combined.count > 65_536; details.output = String(combined.suffix(65_536)); messages[index].activity = details
        case "serverRequest/resolved":
            if let requestID = p["requestId"] { prompts.removeAll { String(describing: $0.requestID) == String(describing: requestID) } }
        case "error":
            if id == selectedID, let e = p["error"] as? [String: Any] { error = e["message"] as? String }
        default: break
        }
    }
    private func preservingActivity(_ message: CodexMessage) -> CodexMessage {
        preservingActivity(message, old: messages.first(where: { $0.id == message.id })?.activity)
    }
    private func preservingActivity(_ message: CodexMessage, old: CodexActivityDetails?) -> CodexMessage {
        guard var details = message.activity, let old else { return message }
        if details.startedAt == nil { details.startedAt = old.startedAt; details.observedStart = old.observedStart }
        if details.output.isEmpty && !old.output.isEmpty { details.output = old.output; details.outputTruncated = old.outputTruncated }
        var result = message; result.activity = details; return result
    }
    private func serverRequest(_ id: Any, _ method: String, _ params: [String: Any]) {
        let supported = ["item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/tool/requestUserInput", "item/permissions/requestApproval", "mcpServer/elicitation/request"]
        guard supported.contains(method) else {
            try? connection.reject(id: id); error = "Codex benötigt eine in MacTools nicht unterstützte Anfrage: \(method)"; return
        }
        var details = params
        if let threadID = params["threadId"] as? String, let itemID = params["itemId"] as? String, let item = approvalItems[threadID + ":" + itemID] {
            for (key, value) in item where details[key] == nil { details[key] = value }
        }
        prompts.append(CodexPrompt(requestID: id, method: method, threadID: params["threadId"] as? String ?? "", params: details))
    }
    private func composerApps(progress: @MainActor ([CodexReference]) -> Void) async throws -> [CodexReference] {
        var result: [CodexReference] = [], cursor: String?, seen = Set<String>()
        repeat {
            var params: [String: Any] = ["limit": 500, "forceRefetch": false]
            if let cursor { params["cursor"] = cursor }
            let response = try await connection.request("app/list", params)
            guard let apps = response["data"] as? [[String: Any]] else { throw CodexFailure(message: "Ungültiger App-Katalog") }
            result += apps.compactMap { app in
                guard app["isAccessible"] as? Bool == true, app["isEnabled"] as? Bool != false, let id = app["id"] as? String, let name = app["name"] as? String else { return nil }
                return CodexReference(name: name, path: "app://" + id, kind: "app", detail: app["description"] as? String ?? "")
            }
            progress(result)
            cursor = response["nextCursor"] as? String
            if let cursor, !seen.insert(cursor).inserted { throw CodexFailure(message: "Der App-Katalog wiederholt eine Seite") }
        } while cursor != nil
        return result
    }
    func loadComposerContext(force: Bool = false) async {
        let cwd = selected?.cwd ?? workingDirectory
        let cached = composerCatalog.snapshot(cwd)
        if composerContextKey != cwd {
            availableReferences = cached?.references ?? []
            composerContextError = nil
        }
        guard connected, !loadingComposer else { return }
        if !force, let cached, Date().timeIntervalSince(cached.checkedAt) < 300 {
            composerContextKey = cwd
            if models.isEmpty { await loadComposerModels() }
            return
        }
        loadingComposer = true; composerContextLoading = true; composerContextKey = cwd
        defer {
            loadingComposer = false; composerContextLoading = false
            if cwd != (selected?.cwd ?? workingDirectory) { Task { await self.loadComposerContext() } }
        }
        var found: [CodexReference] = [], failures: [String] = [], appPages: [CodexReference] = []
        @MainActor func publish(_ extra: [CodexReference] = []) {
            guard cwd == (selected?.cwd ?? workingDirectory) else { return }
            let refs = found + extra + (cached?.references ?? [])
            let merged = Array(Dictionary(refs.map { ($0.id,$0) },uniquingKeysWith:{ first,_ in first }).values).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            if availableReferences != merged { availableReferences = merged }
        }
        // Render each completed source immediately, while all sources are requested in parallel.
        async let skillsResponse = try? connection.request("skills/list", ["cwds":[cwd],"forceReload":false])
        async let pluginsResponse = try? connection.request("plugin/list", ["cwds":[cwd],"forceRefetch":false])
        async let remotePluginsResponse = try? connection.request("plugin/list", ["cwds":[cwd],"forceRefetch":false,"marketplaceKinds":["created-by-me-remote","shared-with-me","workspace-directory"]])
        async let appsResponse = try? composerApps { page in appPages = page; publish(page) }
        if let response = await skillsResponse {
            for entry in response["data"] as? [[String:Any]] ?? [] {
                for skill in entry["skills"] as? [[String:Any]] ?? [] where skill["enabled"] as? Bool != false {
                    if let name = skill["name"] as? String, let path = skill["path"] as? String { found.append(CodexReference(name:name,path:path,kind:"skill",detail:skill["description"] as? String ?? "")) }
                }
            }
            publish()
        } else { failures.append("Skills") }
        for response in await [pluginsResponse,remotePluginsResponse] {
            if let response {
                if !(response["marketplaceLoadErrors"] as? [Any] ?? []).isEmpty { failures.append("Plugin-Kataloge") }
                for market in response["marketplaces"] as? [[String:Any]] ?? [] {
                    for plugin in market["plugins"] as? [[String:Any]] ?? [] where plugin["installed"] as? Bool == true && plugin["enabled"] as? Bool != false {
                        let interface = plugin["interface"] as? [String:Any] ?? [:]
                        if let id = plugin["id"] as? String, let name = interface["displayName"] as? String ?? plugin["name"] as? String { found.append(CodexReference(name:name,path:"plugin://"+id,kind:"plugin",detail:interface["shortDescription"] as? String ?? "")) }
                    }
                }
                publish()
            } else { failures.append("Plugins") }
        }
        if let apps = await appsResponse { found += apps } else { found += appPages; failures.append("Apps") }
        if !failures.isEmpty { found += cached?.references ?? [] }
        let result = Array(Dictionary(found.map { ($0.id,$0) },uniquingKeysWith:{ first,_ in first }).values).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if failures.isEmpty { composerCatalog.save(result,cwd:cwd) }
        if cwd == (selected?.cwd ?? workingDirectory) {
            if availableReferences != result { availableReferences = result }
            composerContextError = failures.isEmpty ? nil : failures.joined(separator:", ") + " konnten nicht vollständig geladen werden."
        }
        if models.isEmpty { await loadComposerModels() }
    }
    private func loadComposerModels() async {
        if let response = try? await connection.request("model/list",["limit":100]) {
            let data = response["data"] as? [[String:Any]] ?? []
            models = data.sorted { ($0["isDefault"] as? Bool ?? false) && !($1["isDefault"] as? Bool ?? false) }.filter { $0["hidden"] as? Bool != true }.compactMap(CodexModelChoice.init)
        }
    }
    func searchReferenceFiles(_ query: String) async -> [CodexReference] {
        guard connected, query.count >= 2, (selected?.cwd ?? workingDirectory) != NSHomeDirectory() else { return [] }
        guard let response = try? await connection.request("fuzzyFileSearch", ["query": query, "roots": [selected?.cwd ?? workingDirectory], "cancellationToken": "mactools-composer"]) else { return [] }
        return Array((response["files"] as? [[String: Any]] ?? []).prefix(15)).compactMap { file in
            guard let name = file["file_name"] as? String, let path = file["path"] as? String, let root = file["root"] as? String else { return nil }
            return CodexReference(name: name, path: path.hasPrefix("/") ? path : URL(fileURLWithPath: root).appendingPathComponent(path).path, kind: "file")
        }
    }

}

extension CodexTranscript {
    static func storedSetup(path: String?, threadID: String? = nil) async -> [CodexMessage] {
        return await Task.detached(priority:.utility) {
            let home = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex"
            var sourcePath = path
            // Paginated thread/list responses may omit path, including while selection warms.
            if sourcePath == nil, let threadID {
                let files = (try? FileManager.default.contentsOfDirectory(at:URL(fileURLWithPath:home),includingPropertiesForKeys:nil)) ?? []
                let versions = files.compactMap { file -> (URL,Int)? in
                    guard file.pathExtension == "sqlite", file.lastPathComponent.hasPrefix("state_"), let version = Int(file.deletingPathExtension().lastPathComponent.dropFirst(6)) else { return nil }
                    return (file,version)
                }.sorted { $0.1 > $1.1 }
                if let database = versions.first?.0 {
                    var db: OpaquePointer?
                    if sqlite3_open_v2(database.path,&db,SQLITE_OPEN_READONLY,nil) == SQLITE_OK, let db {
                        defer { sqlite3_close(db) }
                        var query: OpaquePointer?
                        if sqlite3_prepare_v2(db,"SELECT rollout_path FROM threads WHERE id=?",-1,&query,nil) == SQLITE_OK, let query {
                            defer { sqlite3_finalize(query) }
                            sqlite3_bind_text(query,1,threadID,-1,unsafeBitCast(-1,to:sqlite3_destructor_type.self))
                            if sqlite3_step(query) == SQLITE_ROW, let value = sqlite3_column_text(query,0) { sourcePath = String(cString:value) }
                        }
                    } else if let db { sqlite3_close(db) }
                }
            }
            guard let sourcePath else { return [] }
            let url = URL(fileURLWithPath:sourcePath).standardizedFileURL.resolvingSymlinksInPath()
            let root = URL(fileURLWithPath:home).standardizedFileURL.resolvingSymlinksInPath().path + "/"
            guard url.path.hasPrefix(root), url.pathExtension == "jsonl", let handle = try? FileHandle(forReadingFrom:url) else { return [] }
            defer { try? handle.close() }
            // Startup instructions precede the first user turn; never scan large tool history.
            let data = (try? handle.read(upToCount:524_288)) ?? Data()
            var result: [CodexMessage] = []
            for (index,line) in data.split(separator:10).enumerated() {
                guard let value = (try? JSONSerialization.jsonObject(with:Data(line))) as? [String:Any], value["type"] as? String == "response_item",
                      let item = value["payload"] as? [String:Any], item["type"] as? String == "message", item["role"] as? String == "user" else { continue }
                let text = (item["content"] as? [[String:Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator:"\n")
                guard let message = CodexMessage.setup(text,id:"setup-" + String(index)) else { break }
                result.append(message)
            }
            return result
        }.value
    }
    static func storedMessages(path: String) async -> [CodexMessage] {
        await Task.detached(priority: .utility) {
            let home = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex"
            let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
            let root = URL(fileURLWithPath: home).standardizedFileURL.resolvingSymlinksInPath().path + "/"
            guard url.path.hasPrefix(root), url.pathExtension == "jsonl", let handle = try? FileHandle(forReadingFrom: url) else { return [] }
            defer { try? handle.close() }
            let size = (try? handle.seekToEnd()) ?? 0, offset = size > 8_388_608 ? size - 8_388_608 : 0
            try? handle.seek(toOffset: offset)
            var data = (try? handle.readToEnd()) ?? Data()
            if offset > 0, let newline = data.firstIndex(of: 10) { data = Data(data.suffix(from: data.index(after: newline))) }
            return data.split(separator: 10).enumerated().compactMap { index, line -> CodexMessage? in
                guard let value = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any], value["type"] as? String == "response_item", let payload = value["payload"] as? [String: Any], payload["type"] as? String == "message", let role = payload["role"] as? String, ["user", "assistant"].contains(role) else { return nil }
                let text = (payload["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
                guard !text.isEmpty else { return nil }
                if role == "user" { return CodexMessage.from(["id": "stored-\(offset)-\(index)", "type": "userMessage", "content": [["text": text]]]) }
                return CodexMessage(id: "stored-\(offset)-\(index)", role: "Codex", text: text)
            }
        }.value
    }
}
