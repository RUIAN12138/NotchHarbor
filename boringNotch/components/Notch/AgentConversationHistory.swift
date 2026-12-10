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

enum AgentConversationHistory {
    enum AccessError: Error, Equatable { case noAccess, noSession }

    static func read(
        bookmark: Data?, source: AgentConversationSource, id: UUID, before: UInt64?, knownFile: URL?, limit: Int = 6
    ) throws -> (file: URL, page: AgentConversationPage) {
        try Task.checkCancellation()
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
                // The detail view needs a logical page of messages. Keep one
                // file snapshot while crossing sparse stretches of tool output.
                return (file, try page(file: file, source: source, before: before, limit: limit, scanToStart: true))
            }
        }
        throw AccessError.noSession
    }

    static func find(in root: URL, source: AgentConversationSource, id: UUID) throws -> URL? {
        let resolved = root.resolvingSymlinksInPath().standardizedFileURL
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: resolved.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw AccessError.noAccess }
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw AccessError.noAccess
        }
        if source == .antigravity {
            let file = resolved.appendingPathComponent(id.uuidString.lowercased())
                .appendingPathComponent(".system_generated/logs/transcript.jsonl")
            return matches(file, within: resolved, source: source, id: id) ? file : nil
        }
        // Gemini also uses filenames containing just the first eight UUID characters.
        let needle = source == .gemini ? String(id.uuidString.prefix(8)) : id.uuidString
        guard let walk = FileManager.default.enumerator(at: resolved, includingPropertiesForKeys: [],
                                                         options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            throw AccessError.noAccess
        }
        var newest: (file: URL, modified: Date)?
        for case let candidate as NSURL in walk {
            try Task.checkCancellation()
            // Screen the enumerator's native path before bridging to URL and reading attributes.
            // A UUID in a parent directory still goes through the full identity and containment checks.
            guard strcasestr(candidate.fileSystemRepresentation, needle) != nil else { continue }
            let file = candidate as URL
            guard matches(file, within: resolved, source: source, id: id),
                  let info = try? file.resourceValues(forKeys: [.contentModificationDateKey]) else { continue }
            let modified = info.contentModificationDate ?? .distantPast
            if let newest, modified <= newest.modified { continue }
            newest = (file, modified)
        }
        return newest?.file
    }

    private static func matches(_ file: URL, within root: URL, source: AgentConversationSource, id: UUID) -> Bool {
        if source == .antigravity {
            let expected = root.appendingPathComponent(id.uuidString.lowercased())
                .appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard file.path == expected.path else { return false }
        } else if !source.matchesFile(file.lastPathComponent, id: id) {
            return false
        }
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              file.resolvingSymlinksInPath().path.hasPrefix(root.path + "/") else { return false }
        if source == .gemini {
            return file.deletingLastPathComponent().lastPathComponent == "chats" && matchesGeminiMetadata(file, id: id)
        }
        return source != .codex || matchesCodexMetadata(file, id: id)
    }

    private static func matchesCodexMetadata(_ file: URL, id: UUID) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 131_072) else { return false }
        for line in header.lazy.split(separator: 10).prefix(16) {
            guard let row = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  row["type"] as? String == "session_meta",
                  let payload = row["payload"] as? [String: Any],
                  let identity = payload["id"] as? String else { continue }
            return UUID(uuidString: identity) == id
        }
        return false
    }

    private static func matchesGeminiMetadata(_ file: URL, id: UUID) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 131_072) else { return false }
        if file.pathExtension == "jsonl",
           let first = data.lazy.split(separator: 10).first,
           let row = (try? JSONSerialization.jsonObject(with: Data(first))) as? [String: Any] {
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
        try handle.seek(toOffset: start)
        let data = (try handle.read(upToCount: Int(end - start))) ?? Data()
        var records: [[String: Any]] = []
        var positions: [String: Int] = [:]
        func reindex() {
            positions.removeAll(keepingCapacity: true)
            for (index, row) in records.enumerated() {
                if let id = row["id"] as? String { positions[id] = index }
            }
        }
        func apply(_ row: [String: Any]) {
            if let saved = row["messages"] as? [[String: Any]]
                ?? (row["$set"] as? [String: Any])?["messages"] as? [[String: Any]] {
                records = saved
                reindex()
            } else if let rewind = row["$rewindTo"] as? String, let index = positions[rewind] {
                records = Array(records.prefix(index + 1))
                reindex()
            } else if let patch = row["$patch"] as? [String: Any] {
                for update in (patch["updates"] as? [[String: Any]]) ?? [patch] {
                    guard let id = update["id"] as? String, let index = positions[id] else { continue }
                    if let content = update["content"] { records[index]["content"] = content }
                    if let content = update["displayContent"] { records[index]["displayContent"] = content }
                }
                if let removed = patch["removeIds"] as? [String], !removed.isEmpty {
                    let ids = Set(removed)
                    records.removeAll { row in (row["id"] as? String).map(ids.contains) ?? false }
                    reindex()
                }
                if let order = patch["orderIds"] as? [String], !order.isEmpty {
                    let ordered = order.compactMap { positions[$0].map { records[$0] } }
                    let known = Set(order)
                    records = ordered + records.filter { row in !((row["id"] as? String).map(known.contains) ?? false) }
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
        if file.pathExtension == "jsonl" {
            let lines = data.split(separator: 10)
            for line in start == 0 ? lines[...] : lines.dropFirst() {
                try Task.checkCancellation()
                if let row = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] { apply(row) }
            }
        } else if let row = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            apply(row)
        }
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
        try page(file: file, source: source, before: before, limit: limit, scanToStart: false)
    }

    private static func page(file: URL, source: AgentConversationSource, before: UInt64?, limit: Int,
                             scanToStart: Bool) throws -> AgentConversationPage {
        try Task.checkCancellation()
        guard limit > 0 else { return AgentConversationPage(messages: [], before: nil) }
        if source == .gemini { return try geminiPage(file: file, before: before, limit: limit) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        let pageEnd = min(before ?? end, end)
        let windowSize: UInt64 = 8 * 1024 * 1024
        let floor = scanToStart ? 0 : pageEnd - min(pageEnd, windowSize)
        var upper = pageEnd
        var lineEnd = pageEnd
        var latest: [AgentConversationMessage] = []
        let firstBlockSize: UInt64 = 8192
        var blockSize = firstBlockSize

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
            // Long single-line tool results often occupy entire blocks.
            // libc can rule those blocks out without a byte-by-byte Swift scan.
            let hasSeparator = bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                memchr(raw.baseAddress!, 10, raw.count) != nil
            }
            var scan = hasSeparator || start == 0 ? bytes.count : 0
            while scan > 0 {
                try Task.checkCancellation()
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
                // The bounded reader never decoded rows larger than its window.
                // Retain that memory bound even when scanning all the way back.
                if !skipFragment, lineStart < lineEnd, lineEnd - lineStart <= windowSize {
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
                        latest.append(row)
                        if latest.count == limit {
                            // An exclusive cursor lets the next request examine
                            // older bytes without decoding more tool results now.
                            var cursor: UInt64? = lineStart == 0 ? nil : lineStart
                            if start == 0, offset > 0, lineStart <= firstBlockSize {
                                // A small session often starts with one metadata
                                // row. If only that row remains, report EOF now.
                                let prefix = bytes[..<(offset - 1)]
                                if !prefix.contains(10), message(from: prefix, source: source, offset: 0) == nil {
                                    cursor = nil
                                }
                            }
                            return AgentConversationPage(messages: latest.reversed(), before: cursor)
                        }
                    }
                }
                skipFragment = false
                scan = separator ?? 0
                lineEnd = start + UInt64(scan)
            }
            upper = start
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
