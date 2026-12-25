import Foundation
import Darwin

// Visible-message formats follow Agent Notch's ConversationParser (Apache-2.0).
enum AgentConversationSource: String, Hashable, Sendable {
    case codex, claude, gemini, antigravity, doubao

    static func resolved(from raw: String?) -> AgentConversationSource? {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else { return nil }
        switch normalized {
        case "doubao", "doubao-desktop":
            return .doubao
        case "codex", "openai", "gpt":
            return .codex
        case "claude":
            return .claude
        case "gemini":
            return .gemini
        case "antigravity":
            return .antigravity
        default:
            return AgentConversationSource(rawValue: normalized)
        }
    }

    var directory: String {
        switch self {
        case .codex: ".codex/sessions"
        case .claude: ".claude/projects"
        case .gemini: ".gemini/tmp"
        case .antigravity: ".gemini/antigravity/brain"
        case .doubao: ""
        }
    }
    var appName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .gemini: "Gemini CLI"
        case .antigravity: "Antigravity"
        case .doubao: "豆包"
        }
    }


    var defaultDirectory: URL? {
        guard self != .doubao, let account = getpwuid(getuid()), let home = account.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home))
            .appending(path: directory, directoryHint: .isDirectory)
    }

    /// Antigravity ships two clients that write the same transcript format in
    /// different folders: the IDE under `antigravity/brain` and the CLI under
    /// `antigravity-cli/brain`. Hook state carries whichever one produced the
    /// turn, so both have to be searched or half the sessions look empty.
    var additionalDirectories: [URL] {
        guard self == .antigravity, let account = getpwuid(getuid()),
              let home = account.pointee.pw_dir else { return [] }
        return [URL(fileURLWithPath: String(cString: home))
            .appending(path: ".gemini/antigravity-cli/brain", directoryHint: .isDirectory)]
    }

    func matchesFile(_ name: String, id: UUID) -> Bool {
        let id = id.uuidString.lowercased()
        let name = name.lowercased()
        if self == .claude { return name == id + ".jsonl" }
        if self == .gemini {
            guard name.hasPrefix("session-"), name.hasSuffix(".jsonl") || name.hasSuffix(".json") else { return false }
            let stem = (name as NSString).deletingPathExtension
            return stem.hasSuffix("-" + id.prefix(8)) || stem.hasSuffix("-" + id)
        }
        guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") else { return false }
        return name.hasSuffix("-" + id + ".jsonl") || name.contains("-" + id + "_")
    }
}

struct AgentConversationMessage: Equatable, Identifiable, Sendable {
    var id: UInt64
    var role: String
    var text: String
}

struct AgentConversationPage: Sendable {
    var messages: [AgentConversationMessage]
    var before: UInt64?
}

/// Walk bounded transcript bytes lazily. No array of copied lines, and no
/// full-file UTF-8 decode just to find a newline. Slices may start above zero.
struct AgentJSONRecords: Sequence, IteratorProtocol {
    private let data: Data
    private var offset = 0
    private let single: Bool

    init(_ data: Data, single: Bool = false, skipFragment: Bool = false) {
        self.data = data
        self.single = single
        if skipFragment && !single { offset = endOfRecord() + 1 }
    }

    private func endOfRecord() -> Int {
        guard !single, offset < data.count else { return data.count }
        return data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress,
                  let end = memchr(base.advanced(by: offset), 10, bytes.count - offset)
            else { return bytes.count }
            return base.distance(to: UnsafeRawPointer(end))
        }
    }

    mutating func next() -> Data? {
        while offset < data.count {
            let start = offset
            let end = endOfRecord()
            offset = end + 1
            if end > start { return data[(data.startIndex + start)..<(data.startIndex + end)] }
        }
        return nil
    }
}

enum AgentConversationHistory {
    enum AccessError: Error, Equatable { case noAccess, noSession }

    static func read(
        bookmark: Data?, source: AgentConversationSource, id: UUID, before: UInt64?, knownFile: URL?, limit: Int = 6
    ) throws -> (file: URL, page: AgentConversationPage) {
        var roots: [URL] = []
        var scopedRoot: URL?
        if let bookmark {
            var stale = false
            let root = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                               relativeTo: nil, bookmarkDataIsStale: &stale)
            guard !stale, root.startAccessingSecurityScopedResource() else { throw AccessError.noAccess }
            roots = [root]
            scopedRoot = root
        } else {
            guard let directory = source.defaultDirectory else { throw AccessError.noAccess }
            roots = [directory] + source.additionalDirectories
        }
        defer { scopedRoot?.stopAccessingSecurityScopedResource() }

        for root in roots {
            let resolved = root.resolvingSymlinksInPath().standardizedFileURL
            let verifiedHint = knownFile.flatMap { candidate in
                matches(candidate, within: resolved, source: source, id: id) ? candidate : nil
            }
            if let file = try verifiedHint ?? find(in: resolved, source: source, id: id) {
                var cursor = before
                while true {
                    try Task.checkCancellation()
                    let window = try page(file: file, source: source, before: cursor, limit: limit)
                    // A bounded window can contain only tool output. Keep moving
                    // toward the beginning before reporting an empty conversation.
                    guard window.messages.isEmpty, let next = window.before,
                          cursor.map({ next < $0 }) ?? true else { return (file, window) }
                    cursor = next
                }
            }
        }
        throw AccessError.noSession
    }

    static func find(in root: URL, source: AgentConversationSource, id: UUID,
                     shouldStop: (() -> Bool)? = nil) throws -> URL? {
        // The native watcher runs on a serial DispatchQueue, not a Swift
        // Task, so Task.checkCancellation alone cannot stop its directory walk.
        // Keep ordinary history callers on their existing cancellation path.
        func checkStop() throws {
            if shouldStop?() == true { throw CancellationError() }
        }

        try checkStop()
        let resolved = root.resolvingSymlinksInPath().standardizedFileURL
        try checkStop()
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: resolved.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw AccessError.noAccess }
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            try checkStop()
            return nil
        } catch {
            try checkStop()
            throw AccessError.noAccess
        }
        try checkStop()
        if source == .antigravity {
            let file = resolved.appendingPathComponent(id.uuidString.lowercased())
                .appendingPathComponent(".system_generated/logs/transcript.jsonl")
            let found = matches(file, within: resolved, source: source, id: id, shouldStop: shouldStop)
            try checkStop()
            return found ? file : nil
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let walk = FileManager.default.enumerator(at: resolved, includingPropertiesForKeys: Array(keys),
                                                         options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            try checkStop()
            throw AccessError.noAccess
        }
        var newest: (file: URL, modified: Date)?
        for case let file as URL in walk {
            try checkStop()
            try Task.checkCancellation()
            let matched = matches(file, within: resolved, source: source, id: id, shouldStop: shouldStop)
            try checkStop()
            guard matched, let info = try? file.resourceValues(forKeys: keys) else { continue }
            let modified = info.contentModificationDate ?? .distantPast
            if let newest, modified <= newest.modified { continue }
            newest = (file, modified)
        }
        try checkStop()
        return newest?.file
    }

    private static func matches(_ file: URL, within root: URL, source: AgentConversationSource, id: UUID,
                                shouldStop: (() -> Bool)? = nil) -> Bool {
        guard shouldStop?() != true else { return false }
        if source == .antigravity {
            let expected = root.appendingPathComponent(id.uuidString.lowercased())
                .appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard file.path == expected.path else { return false }
        } else if !source.matchesFile(file.lastPathComponent, id: id) {
            return false
        }
        guard shouldStop?() != true,
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              shouldStop?() != true,
              file.resolvingSymlinksInPath().path.hasPrefix(root.path + "/"),
              shouldStop?() != true else { return false }
        if source == .gemini {
            return file.deletingLastPathComponent().lastPathComponent == "chats"
                && matchesGeminiMetadata(file, id: id, shouldStop: shouldStop)
        }
        return source != .codex || matchesCodexMetadata(file, id: id, shouldStop: shouldStop)
    }

    private static func matchesCodexMetadata(_ file: URL, id: UUID,
                                             shouldStop: (() -> Bool)? = nil) -> Bool {
        guard shouldStop?() != true,
              let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard shouldStop?() != true,
              let header = try? handle.read(upToCount: 131_072),
              shouldStop?() != true else { return false }
        for line in AgentJSONRecords(header).prefix(16) {
            guard let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  row["type"] as? String == "session_meta",
                  let payload = row["payload"] as? [String: Any],
                  let identity = payload["id"] as? String else { continue }
            return UUID(uuidString: identity) == id
        }
        return false
    }

    private static func matchesGeminiMetadata(_ file: URL, id: UUID,
                                              shouldStop: (() -> Bool)? = nil) -> Bool {
        guard shouldStop?() != true,
              let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard shouldStop?() != true,
              let data = try? handle.read(upToCount: 131_072),
              shouldStop?() != true else { return false }
        if file.pathExtension == "jsonl",
           let first = AgentJSONRecords(data).first(where: { _ in true }),
           let row = (try? JSONSerialization.jsonObject(with: first)) as? [String: Any] {
            return (row["sessionId"] as? String).flatMap(UUID.init(uuidString:)) == id
        }
        // The legacy JSON header puts the UUID before the message array.
        let header = String(decoding: data, as: UTF8.self)
        let boundary = header.range(of: #""messages"\s*:"# , options: .regularExpression)?.lowerBound ?? header.endIndex
        guard let match = header[..<boundary].range(of: #""sessionId"\s*:\s*"[0-9a-fA-F-]{36}""#,
                                                    options: .regularExpression) else { return false }
        return UUID(uuidString: String(header[match].dropLast().suffix(36))) == id
    }

    /// Gemini CLI uses append-only records in newer versions and whole-history
    /// checkpoints in older ones. Only user/model message text is displayed.
    private static func geminiPage(file: URL, before: UInt64?, limit: Int) throws -> AgentConversationPage {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        let maxRead: UInt64 = 16 * 1024 * 1024
        let start = end > maxRead && file.pathExtension == "jsonl" ? end - maxRead : 0
        guard end - start <= maxRead else { throw AccessError.noAccess }
        var skipFragment = false
        if start > 0 {
            try handle.seek(toOffset: start - 1)
            skipFragment = try handle.read(upToCount: 1)?.first != 10
        }
        try handle.seek(toOffset: start)
        let data = (try handle.read(upToCount: Int(end - start))) ?? Data()
        let records = try geminiRecords(data, single: file.pathExtension != "jsonl",
                                        skipFragment: skipFragment).messages

        let endIndex = Int(min(before ?? .max, UInt64(records.count)))
        var latest: [AgentConversationMessage] = []
        for index in (0..<endIndex).reversed() {
            guard let message = geminiMessage(records[index], offset: UInt64(index)) else { continue }
            if latest.count == limit {
                return AgentConversationPage(messages: latest.reversed(), before: latest.last?.id)
            }
            latest.append(message)
        }
        return AgentConversationPage(messages: latest.reversed(), before: nil)
    }

    /// Both the step watcher and history must replay the same journal:
    /// a rewind deletes its pivot, while orderIds names a suffix.
    static func geminiRecords(_ data: Data, single: Bool, skipFragment: Bool = false) throws
        -> (sessionID: String?, messages: [[String: Any]]) {
        var sessionID: String?
        var records: [[String: Any]] = []
        var positions: [String: Int] = [:]
        func reindex() {
            positions.removeAll(keepingCapacity: true)
            for (index, row) in records.enumerated() {
                if let id = row["id"] as? String { positions[id] = index }
            }
        }
        func update(_ patch: [String: Any]) {
            guard let id = patch["id"] as? String, let index = positions[id] else { return }
            if let content = patch["content"] { records[index]["content"] = content }
            if let display = patch["displayContent"] { records[index]["displayContent"] = display }
            if let changes = patch["toolCalls"] as? [[String: Any]],
               var calls = records[index]["toolCalls"] as? [[String: Any]] {
                for delta in changes {
                    guard let call = delta["id"] as? String,
                          let i = calls.firstIndex(where: { $0["id"] as? String == call }) else { continue }
                    if let result = delta["result"] { calls[i]["result"] = result }
                    if let status = delta["status"] { calls[i]["status"] = status }
                }
                records[index]["toolCalls"] = calls
            }
        }
        func apply(_ row: [String: Any]) {
            if let id = row["sessionId"] as? String { sessionID = id }
            if let saved = row["messages"] as? [[String: Any]]
                ?? (row["$set"] as? [String: Any])?["messages"] as? [[String: Any]] {
                records = saved
                reindex()
            } else if let rewind = row["$rewindTo"] as? String {
                records.removeSubrange((positions[rewind] ?? 0)..<records.count)
                reindex()
            } else if let patch = row["$patch"] as? [String: Any] {
                update(patch)
                for item in (patch["updates"] as? [[String: Any]]) ?? [] { update(item) }
                if let removed = patch["removeIds"] as? [String], !removed.isEmpty {
                    let ids = Set(removed)
                    records.removeAll { row in (row["id"] as? String).map(ids.contains) ?? false }
                    reindex()
                }
                if let order = patch["orderIds"] as? [String], !order.isEmpty {
                    var known = Set<String>()
                    let ordered = order.compactMap { id -> [String: Any]? in
                        guard known.insert(id).inserted, let index = positions[id] else { return nil }
                        return records[index]
                    }
                    records.removeAll { row in (row["id"] as? String).map(known.contains) ?? false }
                    records.append(contentsOf: ordered)
                    reindex()
                }
            } else if row["type"] as? String == "user" || row["type"] as? String == "gemini" {
                if let id = row["id"] as? String {
                    if let old = positions[id] { records[old] = row; return }
                    positions[id] = records.count
                }
                records.append(row)
            }
        }
        for line in AgentJSONRecords(data, single: single, skipFragment: skipFragment) {
            try Task.checkCancellation()
            if let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] { apply(row) }
        }
        return (sessionID, records)
    }

    private static func geminiMessage(_ row: [String: Any], offset: UInt64) -> AgentConversationMessage? {
        guard let type = row["type"] as? String, type == "user" || type == "gemini" else { return nil }
        func textParts(_ value: Any?) -> String {
            if let string = value as? String { return string }
            if let parts = value as? [Any] {
                return parts.compactMap { part -> String? in
                    if let string = part as? String { return string }
                    guard let block = part as? [String: Any], block["thought"] as? Bool != true else { return nil }
                    return block["text"] as? String
                }.joined(separator: "\n")
            }
            return ""
        }
        let preferred = textParts(row["displayContent"])
        let body = (preferred.isEmpty ? textParts(row["content"]) : preferred).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        return AgentConversationMessage(id: offset, role: type == "user" ? "user" : "assistant", text: body)
    }

    static func page(file: URL, source: AgentConversationSource, before: UInt64?, limit: Int = 6) throws -> AgentConversationPage {
        guard limit > 0 else { return AgentConversationPage(messages: [], before: nil) }
        if source == .gemini { return try geminiPage(file: file, before: before, limit: limit) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        let pageEnd = min(before ?? end, end)
        let floor = pageEnd - min(pageEnd, 8 * 1024 * 1024)
        var upper = pageEnd
        var lineEnd = pageEnd
        var latest: [AgentConversationMessage] = []
        var blockSize: UInt64 = 8192

        // The normal cursor is a record start. If the bounded scan cut through
        // an oversized row, discard its fragment on the next page.
        var skipFragment = false
        if pageEnd > 0, pageEnd < end {
            try handle.seek(toOffset: pageEnd - 1)
            skipFragment = try handle.read(upToCount: 1)?.first != 10
        }

        while upper > floor {
            try Task.checkCancellation()
            let start = upper - min(upper - floor, blockSize)
            try handle.seek(toOffset: start)
            let bytes = try handle.read(upToCount: Int(upper - start)) ?? Data()
            guard bytes.count == Int(upper - start) else { throw CocoaError(.fileReadUnknown) }
            var scan = bytes.count
            while scan > 0 {
                let separator = bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int? in
                    var index = scan
                    while index > 0 {
                        index -= 1
                        if raw[index] == 10 { return index }
                    }
                    return nil
                }
                guard separator != nil || start == 0 else { break }
                let offset = (separator ?? -1) + 1
                let lineStart = start + UInt64(offset)
                if !skipFragment, lineStart < lineEnd {
                    let line: Data
                    if lineEnd <= upper {
                        line = bytes[offset..<Int(lineEnd - start)]
                    } else {
                        // A row can span blocks. Read it once, after finding
                        // its real beginning, to preserve its ID and content.
                        try handle.seek(toOffset: lineStart)
                        line = try handle.read(upToCount: Int(lineEnd - lineStart)) ?? Data()
                    }
                    if let row = message(from: line, source: source, offset: lineStart) {
                        if latest.count == limit {
                            return AgentConversationPage(messages: latest.reversed(), before: latest.last?.id)
                        }
                        latest.append(row)
                    }
                }
                skipFragment = false
                scan = separator ?? 0
                lineEnd = start + UInt64(scan)
            }
            upper = start
            // The page is already full. An older block might have more visible
            // messages, but checking it can wait until the user pages back.
            if upper > 0, latest.count == limit {
                return AgentConversationPage(messages: latest.reversed(), before: latest.last?.id)
            }
            blockSize = min(blockSize * 2, 262_144)
        }
        // Resume at a whole record if possible. Always make progress past
        // a single record that exceeds the entire page budget.
        let resume = lineEnd + 1 < pageEnd ? lineEnd + 1 : upper
        return AgentConversationPage(messages: latest.reversed(), before: upper > 0 ? resume : nil)
    }

    static func message(from data: Data, source: AgentConversationSource, offset: UInt64) -> AgentConversationMessage? {
        guard let row = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = row["type"] as? String else { return nil }
        let role: String
        let text: String
        switch source {
        case .codex:
            guard type == "event_msg", let payload = row["payload"] as? [String: Any],
                  let event = payload["type"] as? String else { return nil }
            if event == "item_completed" {
                guard let item = payload["item"] as? [String: Any],
                      let itemType = item["type"] as? String, visiblePhase(item["phase"]),
                      let blocks = item["content"] as? [[String: Any]] else { return nil }
                switch itemType {
                case "UserMessage": role = "user"
                case "AgentMessage": role = "assistant"
                default: return nil
                }
                text = plainText(blocks)
            } else {
                guard visiblePhase(payload["phase"]), let body = payload["message"] as? String else { return nil }
                switch event {
                case "user_message": role = "user"
                case "agent_message": role = "assistant"
                default: return nil
                }
                text = body
            }
        case .claude:
            guard ["user", "assistant"].contains(type), row["isMeta"] as? Bool != true,
                  row["isSidechain"] as? Bool != true, let message = row["message"] as? [String: Any] else { return nil }
            role = type
            if let body = message["content"] as? String { text = body }
            else { text = plainText(message["content"] as? [[String: Any]] ?? []) }
        case .doubao:
            return nil
        case .gemini:
            return geminiMessage(row, offset: offset)
        case .antigravity:
            guard let body = row["content"] as? String, row["status"] as? String == "DONE" else { return nil }
            switch (type, row["source"] as? String) {
            case ("USER_INPUT", "USER_EXPLICIT"):
                role = "user"
                text = antigravityUserText(body)
            case ("GENERIC", "MODEL"):
                // In desktop transcripts this type also stores tool execution receipts.
                guard body.range(of: #"^\s*Created At:\s*\d{4}-\d{2}-\d{2}T[^\r\n]+\r?\n\s*Completed At:\s*\d{4}-\d{2}-\d{2}T"#,
                                 options: .regularExpression) == nil else { return nil }
                role = "assistant"
                text = body
            case ("PLANNER_RESPONSE", "MODEL"):
                // Text-only replies also use this record type. Tool turns and
                // the separate thinking field do not belong in the transcript.
                guard row["tool_calls"] == nil || (row["tool_calls"] as? [Any])?.isEmpty == true else { return nil }
                role = "assistant"
                text = body
            default: return nil
            }
        }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.hasPrefix("<codex_internal_context"),
              !clean.hasPrefix("<environment_context"), !clean.hasPrefix("<command-name>"),
              !clean.hasPrefix("<local-command"), !clean.hasPrefix("Caveat:") else { return nil }
        return AgentConversationMessage(id: offset, role: role, text: clean)
    }

    private static func antigravityUserText(_ body: String) -> String {
        let clean = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let opening = "<USER_REQUEST>"
        guard clean.hasPrefix(opening) else { return clean }
        let request = clean.dropFirst(opening.count)
        let closing = request.range(of: #"</USER_REQUEST>\s*(?:<ADDITIONAL_METADATA>|<USER_SETTINGS_CHANGE>|$)"#,
                                    options: .regularExpression)
        let end = closing?.lowerBound ?? request.range(of: "<ADDITIONAL_METADATA>")?.lowerBound
        return String(request[..<(end ?? request.endIndex)])
    }

    private static func visiblePhase(_ value: Any?) -> Bool {
        guard let phase = value as? String else { return value == nil || value is NSNull }
        return ["commentary", "final_answer"].contains(phase)
    }

    private static func plainText(_ blocks: [[String: Any]]) -> String {
        blocks.compactMap { block in
            guard let kind = block["type"] as? String, ["text", "Text"].contains(kind) else { return nil }
            return block["text"] as? String
        }.joined(separator: "\n")
    }
}
