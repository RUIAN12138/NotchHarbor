import Combine
import CoreServices
import Foundation

// MARK: - 原生纯 Swift Agent 实时步骤观察器（FSEvents 驱动 · 零轮询 · 隐私安全）
// 灵感来自 github.com/mishanefedov/agentwatch，原生支持 Claude Code / Codex / Gemini CLI 本地会话日志。

struct AgentWatchStep: Hashable, Sendable {
    let id: String
    let toolName: String
    let verb: String
    let safeTarget: String
    let durationMs: Int?
    let isCompleted: Bool
    let isError: Bool
    let timestamp: TimeInterval

    /// 供灵动岛展开态展示的紧凑单行文案（隐私安全，仅含动词、安全目标与耗时）
    var formattedLine: String {
        var core = safeTarget.isEmpty ? verb : "\(verb) \(safeTarget)"
        if isError {
            core = "失败 · \(core)"
        }
        if let ms = durationMs, ms >= 0 {
            let dur: String
            if ms >= 1000 {
                dur = String(format: "%.1fs", Double(ms) / 1000.0)
            } else {
                dur = "\(ms)ms"
            }
            return "\(core) · \(dur)"
        }
        if !isCompleted {
            return "正在\(core)"
        }
        return core
    }

    /// 用于循环检测的归一化签名
    var loopSignature: String {
        "\(toolName.lowercased())|\(safeTarget.lowercased())"
    }
}

struct AgentWatchTodoProgress: Hashable, Sendable {
    let completed: Int
    let total: Int
    let currentLabel: String?

    var formattedLine: String {
        if let label = currentLabel, !label.isEmpty {
            return "清单 \(completed)/\(total) · \(label)"
        }
        return "清单进度 \(completed)/\(total)"
    }
}

struct AgentWatchSessionSnapshot: Hashable, Sendable {
    let brand: NativeIslandAgentBrand
    let sessionID: String
    let filePath: String
    let updatedAt: TimeInterval
    let recentSteps: [AgentWatchStep]
    let totalStepCount: Int
    let todoProgress: AgentWatchTodoProgress?
    let activeSubagentCount: Int
    let isCompacting: Bool
    let stuckLoopWarning: String?
    let latestReasoningHeading: String?

    var latestStep: AgentWatchStep? {
        recentSteps.last
    }

    var latestToolSummary: String {
        let names = recentSteps.suffix(3).map(\.toolName).filter { !$0.isEmpty }
        var dedup: [String] = []
        for name in names where dedup.last != name {
            dedup.append(name)
        }
        return dedup.suffix(2).joined(separator: " → ")
    }
}

@MainActor
final class NativeAgentStepWatcher: ObservableObject {
    static let shared = NativeAgentStepWatcher()

    @Published private(set) var revision: UInt64 = 0

    private var snapshotsByKey: [String: AgentWatchSessionSnapshot] = [:]
    private var engine: AgentWatchFSEventsEngine?
    private var isRunning = false
    private var generation: UInt64 = 0

    private init() {}

    func start() {
        guard !isRunning else { return }
        isRunning = true
        generation &+= 1
        let activeGeneration = generation
        let newEngine = AgentWatchFSEventsEngine { [weak self] updatedSnapshots in
            Task { @MainActor [weak self] in
                guard self?.generation == activeGeneration else { return }
                self?.applySnapshots(updatedSnapshots)
            }
        }
        engine = newEngine
        newEngine.start()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        generation &+= 1
        engine?.stop()
        engine = nil
    }

    func snapshot(
        for brand: NativeIslandAgentBrand,
        sessionID: String?,
        conversationID: String?
    ) -> AgentWatchSessionSnapshot? {
        guard !snapshotsByKey.isEmpty else { return nil }
        let now = Date().timeIntervalSince1970
        let candidates = snapshotsByKey.values.filter { $0.brand == brand }
        guard !candidates.isEmpty else { return nil }

        let rawIDs = [sessionID, conversationID]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        if !rawIDs.isEmpty {
            // 1. 精确匹配 sessionID
            if let exact = candidates.first(where: { snap in
                let sid = snap.sessionID.lowercased()
                return rawIDs.contains(sid)
            }) {
                return exact
            }
            // 2. 包含匹配（兼容带前缀如 "claude:<uuid>" 或文件路径 stem）
            if let partial = candidates
                .filter({ snap in
                    let sid = snap.sessionID.lowercased()
                    guard sid.count >= 8 else { return false }
                    return rawIDs.contains(where: { $0.count >= 8 && ($0.contains(sid) || sid.contains($0)) })
                })
                .max(by: { $0.updatedAt < $1.updatedAt }) {
                return partial
            }
            // A known identifier that does not match is safer left unresolved than
            // showing another session's steps under the same brand.
            return nil
        }

        // 3. 兜底匹配：同品牌 2 分钟内最活跃的会话日志
        return candidates
            .filter { now - $0.updatedAt <= 120 }
            .max(by: { $0.updatedAt < $1.updatedAt })
    }

    private func applySnapshots(_ updates: [AgentWatchSessionSnapshot]) {
        guard isRunning, !updates.isEmpty else { return }
        var changed = false
        let now = Date().timeIntervalSince1970
        for incoming in updates {
            var snap = incoming
            let key = "\(snap.brand.rawValue)|\(snap.sessionID.lowercased())"
            if let previous = snapshotsByKey[key] {
                // A missing event timestamp falls back to file mtime. Keep its original
                // value for the same call so unrelated log writes do not restart the timer.
                let oldSteps = Dictionary(previous.recentSteps.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
                let stableSteps = snap.recentSteps.map { step -> AgentWatchStep in
                    guard let old = oldSteps[step.id], step.timestamp == snap.updatedAt else { return step }
                    return AgentWatchStep(id: step.id, toolName: step.toolName, verb: step.verb,
                                          safeTarget: step.safeTarget, durationMs: step.durationMs,
                                          isCompleted: step.isCompleted, isError: step.isError,
                                          timestamp: old.timestamp)
                }
                snap = AgentWatchSessionSnapshot(
                    brand: snap.brand, sessionID: snap.sessionID, filePath: snap.filePath,
                    updatedAt: snap.updatedAt, recentSteps: stableSteps, totalStepCount: snap.totalStepCount,
                    todoProgress: snap.todoProgress, activeSubagentCount: snap.activeSubagentCount,
                    isCompacting: snap.isCompacting, stuckLoopWarning: snap.stuckLoopWarning,
                    latestReasoningHeading: snap.latestReasoningHeading
                )
                if previous.filePath != snap.filePath || previous.recentSteps != snap.recentSteps
                    || previous.totalStepCount != snap.totalStepCount || previous.todoProgress != snap.todoProgress
                    || previous.activeSubagentCount != snap.activeSubagentCount || previous.isCompacting != snap.isCompacting
                    || previous.stuckLoopWarning != snap.stuckLoopWarning
                    || previous.latestReasoningHeading != snap.latestReasoningHeading {
                    changed = true
                }
            } else {
                changed = true
            }
            // Refresh recency for session selection without publishing mtime-only writes.
            snapshotsByKey[key] = snap
        }
        // 清理超过 30 分钟未更新的旧快照，控制内存常驻极小
        if snapshotsByKey.count > 24 {
            snapshotsByKey = snapshotsByKey.filter { now - $0.value.updatedAt < 1800 }
        }
        if changed {
            revision &+= 1
        }
    }
}

// MARK: - 后台 FSEvents 监听与增量尾部解析引擎

private final class AgentWatchFSEventsEngine: @unchecked Sendable {
    private struct FileFingerprint: Equatable {
        let size: UInt64
        let mtime: TimeInterval
    }

    private let queue = DispatchQueue(label: "com.notchharbor.agentwatch.fsevents", qos: .utility)
    private let onUpdate: @Sendable ([AgentWatchSessionSnapshot]) -> Void

    private var streamRef: FSEventStreamRef?
    private var fingerprints: [String: FileFingerprint] = [:]
    private var pendingPaths: Set<String> = []
    private var debounceWorkItem: DispatchWorkItem?

    private let claudeRoot: String
    private let codexRoot: String
    private let geminiRoot: String

    private static let tailReadBytes = 128 * 1024
    private static let initialScanMaxAge: TimeInterval = 900

    init(onUpdate: @escaping @Sendable ([AgentWatchSessionSnapshot]) -> Void) {
        self.onUpdate = onUpdate
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        self.claudeRoot = "\(home)/.claude/projects"
        self.codexRoot = "\(home)/.codex/sessions"
        self.geminiRoot = "\(home)/.gemini/tmp"
    }

    func start() {
        queue.async { [weak self] in
            self?.startStreamOnQueue()
            self?.scanRecentFilesOnQueue()
        }
    }

    func stop() {
        queue.async { [self] in
            self.debounceWorkItem?.cancel()
            self.debounceWorkItem = nil
            self.pendingPaths.removeAll()
            if let stream = self.streamRef {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                self.streamRef = nil
            }
        }
    }

    private func startStreamOnQueue() {
        guard streamRef == nil else { return }
        let fm = FileManager.default
        let roots = [claudeRoot, codexRoot, geminiRoot].filter { fm.fileExists(atPath: $0) }
        guard !roots.isEmpty else { return }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, clientInfo, numEvents, eventPaths, _, _ in
            guard let clientInfo, numEvents > 0 else { return }
            let engine = Unmanaged<AgentWatchFSEventsEngine>.fromOpaque(clientInfo).takeUnretainedValue()
            let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            engine.enqueueChangedPaths(paths)
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
        )
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            roots as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.35,
            flags
        ) else {
            return
        }

        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        streamRef = stream
    }

    private func enqueueChangedPaths(_ paths: [String]) {
        var accepted = false
        for path in paths {
            if isWatchedLogFile(path) {
                pendingPaths.insert(path)
                accepted = true
            }
        }
        guard accepted else { return }

        // Coalesce bursts in a bounded window: continually arriving writes must not
        // postpone the next visible update indefinitely.
        guard debounceWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.flushPendingPathsOnQueue()
        }
        debounceWorkItem = work
        queue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func flushPendingPathsOnQueue() {
        debounceWorkItem = nil
        let batch = pendingPaths
        pendingPaths.removeAll()
        guard !batch.isEmpty else { return }

        var snapshots: [AgentWatchSessionSnapshot] = []
        for path in batch {
            if let snap = parseIfChanged(path: path) {
                snapshots.append(snap)
            }
        }
        if !snapshots.isEmpty {
            onUpdate(snapshots)
        }
    }

    private func scanRecentFilesOnQueue() {
        let fm = FileManager.default
        let cutoff = Date().timeIntervalSince1970 - Self.initialScanMaxAge
        var candidates: [(path: String, mtime: TimeInterval)] = []

        for root in [claudeRoot, codexRoot, geminiRoot] where fm.fileExists(atPath: root) {
            guard let enumerator = fm.enumerator(
                at: URL(fileURLWithPath: root),
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for case let fileURL as URL in enumerator {
                let path = fileURL.path
                guard isWatchedLogFile(path) else { continue }
                guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                      vals.isRegularFile == true,
                      let mtime = vals.contentModificationDate?.timeIntervalSince1970,
                      mtime >= cutoff else { continue }
                candidates.append((path: path, mtime: mtime))
            }
        }

        candidates.sort { $0.mtime > $1.mtime }
        var snapshots: [AgentWatchSessionSnapshot] = []
        for item in candidates.prefix(10) {
            if let snap = parseIfChanged(path: item.path) {
                snapshots.append(snap)
            }
        }
        if !snapshots.isEmpty {
            onUpdate(snapshots)
        }
    }

    private func isWatchedLogFile(_ path: String) -> Bool {
        if path.hasPrefix(claudeRoot) {
            return path.hasSuffix(".jsonl") && !path.contains("/subagents/")
        }
        if path.hasPrefix(codexRoot) {
            let name = URL(fileURLWithPath: path).lastPathComponent
            return name.hasPrefix("rollout-") && name.hasSuffix(".jsonl")
        }
        if path.hasPrefix(geminiRoot) {
            return path.contains("/chats/") && path.hasSuffix(".json")
        }
        return false
    }

    private func parseIfChanged(path: String) -> AgentWatchSessionSnapshot? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        // 拒绝符号链接，防止路径穿越
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }

        let size = UInt64(max(0, st.st_size))
        let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        let fp = FileFingerprint(size: size, mtime: mtime)
        if fingerprints[path] == fp {
            return nil
        }
        fingerprints[path] = fp
        if fingerprints.count > 64 {
            let recentKeys = fingerprints
                .sorted { $0.value.mtime > $1.value.mtime }
                .prefix(48)
                .map(\.key)
            let keep = Set(recentKeys)
            fingerprints = fingerprints.filter { keep.contains($0.key) }
        }

        guard let data = readTailData(path: path, maxBytes: Self.tailReadBytes), !data.isEmpty else {
            return nil
        }

        if path.hasPrefix(claudeRoot) {
            return AgentWatchParser.parseClaudeJSONL(data: data, filePath: path, mtime: mtime)
        } else if path.hasPrefix(codexRoot) {
            return AgentWatchParser.parseCodexJSONL(data: data, filePath: path, mtime: mtime)
        } else if path.hasPrefix(geminiRoot) {
            return AgentWatchParser.parseGeminiChatJSON(data: data, filePath: path, mtime: mtime)
        }
        return nil
    }

    private func readTailData(path: String, maxBytes: Int) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        let fileSize = Int(st.st_size)
        guard fileSize > 0 else { return nil }

        let readSize = min(fileSize, maxBytes)
        let offset = off_t(fileSize - readSize)
        if offset > 0 {
            guard lseek(fd, offset, SEEK_SET) >= 0 else { return nil }
        }

        var buffer = Data(count: readSize)
        let bytesRead = buffer.withUnsafeMutableBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return -1 }
            return read(fd, base, readSize)
        }
        guard bytesRead > 0 else { return nil }
        if bytesRead < readSize {
            buffer.removeSubrange(bytesRead..<readSize)
        }

        // 若从文件中间截断读取，丢弃第一条不完整行（仅对 JSONL 生效）
        if offset > 0, path.hasSuffix(".jsonl"), let firstNL = buffer.firstIndex(of: 0x0A) {
            let nextIdx = buffer.index(after: firstNL)
            if nextIdx < buffer.endIndex {
                buffer = Data(buffer[nextIdx...])
            }
        }
        return buffer
    }
}

// MARK: - 隐私安全日志解析器（Claude Code / Codex / Gemini CLI）

private enum AgentWatchParser {
    private static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoFormatterStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    // MARK: Claude Code (~/.claude/projects/**/*.jsonl)

    static func parseClaudeJSONL(data: Data, filePath: String, mtime: TimeInterval) -> AgentWatchSessionSnapshot? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard !lines.isEmpty else { return nil }

        var sessionID = URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent
        var steps: [AgentWatchStep] = []
        var stepIndexByCallID: [String: Int] = [:]
        var callsWithTimestamp: Set<String> = []
        var activeSubagentIDs: Set<String> = []
        var todoProgress: AgentWatchTodoProgress?
        var isCompacting = false
        var totalStepCount = 0

        for rawLine in lines {
            guard let lineData = rawLine.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                continue
            }

            if let sid = obj["sessionId"] as? String, !sid.isEmpty {
                sessionID = sid
            }

            let eventTimestamp = parseTimestamp(obj["timestamp"])
            let ts = eventTimestamp ?? mtime

            if (obj["isCompactSummary"] as? Bool) == true
                || (obj["subtype"] as? String) == "compact_boundary" {
                isCompacting = true
                continue
            }

            guard let message = obj["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else {
                continue
            }

            for block in content {
                guard let blockType = block["type"] as? String else { continue }
                if blockType == "tool_use" {
                    let toolName = (block["name"] as? String) ?? ""
                    guard !toolName.isEmpty else { continue }
                    let callID = (block["id"] as? String) ?? "\(toolName)-\(totalStepCount)"
                    let input = block["input"] as? [String: Any] ?? [:]

                    isCompacting = false
                    if stepIndexByCallID[callID] != nil { continue }
                    totalStepCount += 1
                    if eventTimestamp != nil { callsWithTimestamp.insert(callID) }

                    if toolName == "TodoWrite", let parsedTodo = parseClaudeTodoWrite(input) {
                        todoProgress = parsedTodo
                    }
                    if toolName == "Task" || toolName == "Agent" {
                        activeSubagentIDs.insert(callID)
                    }

                    let (verb, safeTarget) = classifyTool(name: toolName, args: input)
                    let step = AgentWatchStep(
                        id: callID,
                        toolName: shortToolDisplay(toolName),
                        verb: verb,
                        safeTarget: safeTarget,
                        durationMs: nil,
                        isCompleted: false,
                        isError: false,
                        timestamp: ts
                    )
                    stepIndexByCallID[callID] = steps.count
                    steps.append(step)
                } else if blockType == "tool_result" {
                    let callID = (block["tool_use_id"] as? String) ?? ""
                    let isError = (block["is_error"] as? Bool) == true
                    activeSubagentIDs.remove(callID)
                    if let idx = stepIndexByCallID[callID], idx < steps.count {
                        let old = steps[idx]
                        let deltaMs: Int? = eventTimestamp != nil && callsWithTimestamp.contains(callID) && ts >= old.timestamp
                            ? Int(min((ts - old.timestamp) * 1000.0, Double(Int.max / 2)).rounded())
                            : nil
                        steps[idx] = AgentWatchStep(
                            id: old.id,
                            toolName: old.toolName,
                            verb: old.verb,
                            safeTarget: old.safeTarget,
                            durationMs: deltaMs,
                            isCompleted: true,
                            isError: isError,
                            timestamp: old.timestamp
                        )
                    }
                }
            }
        }

        let recentSteps = Array(steps.suffix(8))
        guard !recentSteps.isEmpty || todoProgress != nil || isCompacting else { return nil }

        return AgentWatchSessionSnapshot(
            brand: .claude,
            sessionID: sessionID,
            filePath: filePath,
            updatedAt: mtime,
            recentSteps: recentSteps,
            totalStepCount: totalStepCount,
            todoProgress: todoProgress,
            activeSubagentCount: activeSubagentIDs.count,
            isCompacting: isCompacting,
            stuckLoopWarning: detectStuckLoop(in: recentSteps),
            latestReasoningHeading: nil
        )
    }

    // MARK: Codex (~/.codex/sessions/**/rollout-*.jsonl)

    static func parseCodexJSONL(data: Data, filePath: String, mtime: TimeInterval) -> AgentWatchSessionSnapshot? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard !lines.isEmpty else { return nil }

        var sessionID = extractUUIDFromFilename(filePath)
            ?? URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent
        var steps: [AgentWatchStep] = []
        var stepIndexByCallID: [String: Int] = [:]
        var callsWithTimestamp: Set<String> = []
        var activeSubagentIDs: Set<String> = []
        var todoProgress: AgentWatchTodoProgress?
        var isCompacting = false
        var latestReasoningHeading: String?
        var totalStepCount = 0

        for rawLine in lines {
            guard let lineData = rawLine.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                continue
            }

            let entryType = (obj["type"] as? String) ?? ""
            let eventTimestamp = parseTimestamp(obj["timestamp"])
            let ts = eventTimestamp ?? mtime
            let payload = obj["payload"] as? [String: Any] ?? [:]

            if entryType == "session_meta" {
                if let sid = payload["id"] as? String, !sid.isEmpty {
                    sessionID = sid
                }
                continue
            }

            if entryType == "event_msg" {
                let pType = (payload["type"] as? String) ?? ""
                if pType == "turn_truncated" || pType == "context_compacted" {
                    isCompacting = true
                } else if pType == "agent_reasoning", let rawText = payload["text"] as? String {
                    if let heading = extractMarkdownHeading(rawText) {
                        latestReasoningHeading = heading
                    }
                }
                continue
            }

            guard entryType == "response_item" else { continue }
            let pType = (payload["type"] as? String) ?? ""

            if pType == "function_call" || pType == "custom_tool_call" {
                let toolName = (payload["name"] as? String) ?? ""
                guard !toolName.isEmpty else { continue }
                let callID = (payload["call_id"] as? String) ?? "\(toolName)-\(totalStepCount)"

                isCompacting = false
                if stepIndexByCallID[callID] != nil { continue }
                totalStepCount += 1
                if eventTimestamp != nil { callsWithTimestamp.insert(callID) }

                let argsDict = parseArgumentsDict(payload["arguments"] ?? payload["input"])

                if toolName == "update_plan", let parsedPlan = parseCodexPlan(argsDict) {
                    todoProgress = parsedPlan
                }
                if toolName.contains("spawn_agent") || toolName.contains("subagent") {
                    activeSubagentIDs.insert(callID)
                }

                let rawPatch = (payload["input"] as? String) ?? (argsDict["patch"] as? String) ?? (argsDict["input"] as? String)
                let (verb, safeTarget): (String, String) = {
                    if toolName == "apply_patch", let rawPatch, let patchTarget = extractApplyPatchTarget(rawPatch) {
                        return ("修改", patchTarget)
                    }
                    return classifyTool(name: toolName, args: argsDict)
                }()

                let step = AgentWatchStep(
                    id: callID,
                    toolName: shortToolDisplay(toolName),
                    verb: verb,
                    safeTarget: safeTarget,
                    durationMs: nil,
                    isCompleted: false,
                    isError: false,
                    timestamp: ts
                )
                stepIndexByCallID[callID] = steps.count
                steps.append(step)
            } else if pType == "function_call_output" || pType == "custom_tool_call_output" {
                let callID = (payload["call_id"] as? String) ?? ""
                activeSubagentIDs.remove(callID)
                let outputStr = (payload["output"] as? String) ?? ""
                let isError = outputStr.contains("Process exited with code ")
                    && !outputStr.contains("Process exited with code 0")
                if let idx = stepIndexByCallID[callID], idx < steps.count {
                    let old = steps[idx]
                    let deltaMs: Int? = eventTimestamp != nil && callsWithTimestamp.contains(callID) && ts >= old.timestamp
                        ? Int(min((ts - old.timestamp) * 1000.0, Double(Int.max / 2)).rounded())
                        : nil
                    steps[idx] = AgentWatchStep(
                        id: old.id,
                        toolName: old.toolName,
                        verb: old.verb,
                        safeTarget: old.safeTarget,
                        durationMs: deltaMs,
                        isCompleted: true,
                        isError: isError,
                        timestamp: old.timestamp
                    )
                }
            }
        }

        let recentSteps = Array(steps.suffix(8))
        guard !recentSteps.isEmpty || todoProgress != nil || isCompacting else { return nil }

        return AgentWatchSessionSnapshot(
            brand: .codex,
            sessionID: sessionID,
            filePath: filePath,
            updatedAt: mtime,
            recentSteps: recentSteps,
            totalStepCount: totalStepCount,
            todoProgress: todoProgress,
            activeSubagentCount: activeSubagentIDs.count,
            isCompacting: isCompacting,
            stuckLoopWarning: detectStuckLoop(in: recentSteps),
            latestReasoningHeading: latestReasoningHeading
        )
    }

    // MARK: Gemini CLI (~/.gemini/tmp/**/chats/*.json)

    static func parseGeminiChatJSON(data: Data, filePath: String, mtime: TimeInterval) -> AgentWatchSessionSnapshot? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let sessionID = (root["sessionId"] as? String)
            ?? URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent
        let messages = root["messages"] as? [[String: Any]] ?? []
        guard !messages.isEmpty else { return nil }

        var steps: [AgentWatchStep] = []
        var totalStepCount = 0

        for msg in messages.suffix(12) {
            let msgTs = parseTimestamp(msg["timestamp"]) ?? mtime
            let toolCalls = msg["toolCalls"] as? [[String: Any]] ?? []
            for tc in toolCalls {
                let toolName = (tc["name"] as? String) ?? ""
                guard !toolName.isEmpty else { continue }
                totalStepCount += 1
                let args = tc["args"] as? [String: Any] ?? [:]
                let status = ((tc["status"] as? String) ?? "").lowercased()
                let isCompleted = status == "success" || status == "error" || tc["result"] != nil
                let isError = status == "error"
                let (verb, safeTarget) = classifyTool(name: toolName, args: args)
                steps.append(
                    AgentWatchStep(
                        id: (tc["id"] as? String) ?? "\(toolName)-\(totalStepCount)",
                        toolName: shortToolDisplay(toolName),
                        verb: verb,
                        safeTarget: safeTarget,
                        durationMs: nil,
                        isCompleted: isCompleted,
                        isError: isError,
                        timestamp: msgTs
                    )
                )
            }
        }

        let recentSteps = Array(steps.suffix(8))
        guard !recentSteps.isEmpty else { return nil }

        return AgentWatchSessionSnapshot(
            brand: .gemini,
            sessionID: sessionID,
            filePath: filePath,
            updatedAt: mtime,
            recentSteps: recentSteps,
            totalStepCount: totalStepCount,
            todoProgress: nil,
            activeSubagentCount: 0,
            isCompacting: false,
            stuckLoopWarning: detectStuckLoop(in: recentSteps),
            latestReasoningHeading: nil
        )
    }

    // MARK: - 隐私安全目标提取与循环检测

    private static func classifyTool(name rawName: String, args: [String: Any]) -> (verb: String, safeTarget: String) {
        let lower = rawName.lowercased()

        // 文件编辑
        if lower == "edit" || lower == "write" || lower == "multiedit" || lower == "notebookedit"
            || lower.contains("apply_patch") || lower.contains("replace_file") || lower.contains("write_to_file")
            || lower.contains("str_replace") || lower.contains("edit_file") {
            let target = extractSafeBasename(from: args)
            return ("编辑", target)
        }

        // 文件读取
        if lower == "read" || lower.contains("read_file") || lower.contains("view_file") || lower.contains("open_file") {
            let target = extractSafeBasename(from: args)
            return ("读取", target)
        }

        // 终端命令
        if lower == "bash" || lower == "shell" || lower.contains("exec_command") || lower.contains("run_command")
            || lower.contains("shell_command") || lower.contains("terminal") {
            let cmdRaw = (args["command"] as? String)
                ?? (args["cmd"] as? String)
                ?? (args["CommandLine"] as? String)
                ?? ""
            return ("执行", sanitizeShellCommandHead(cmdRaw))
        }

        // 代码检索
        if lower == "grep" || lower == "glob" || lower == "rg"
            || lower.contains("grep_search") || lower.contains("find_by_name") || lower.contains("search_files") {
            let pattern = (args["pattern"] as? String)
                ?? (args["query"] as? String)
                ?? (args["Query"] as? String)
                ?? (args["Pattern"] as? String)
                ?? ""
            return ("检索", sanitizeQueryToken(pattern))
        }

        // 目录浏览
        if lower == "ls" || lower.contains("list_dir") {
            let target = extractSafeBasename(from: args)
            return ("浏览", target)
        }

        // 网页检索 / 访问
        if lower.contains("websearch") || lower.contains("web_search") || lower == "google_web_search" {
            let q = (args["query"] as? String) ?? ""
            return ("搜索", sanitizeQueryToken(q))
        }
        if lower.contains("webfetch") || lower.contains("browse") || lower.contains("fetch") {
            let urlStr = (args["url"] as? String) ?? ""
            let host = URL(string: urlStr)?.host ?? ""
            return ("抓取", host.islandClipped(22))
        }

        // 计划清单
        if lower == "todowrite" || lower == "update_plan" {
            return ("更新清单", "")
        }

        // 子 Agent
        if lower == "task" || lower == "agent" || lower.contains("spawn_agent") || lower.contains("invoke_subagent") {
            let desc = (args["description"] as? String) ?? (args["role"] as? String) ?? ""
            return ("子任务", sanitizeQueryToken(desc))
        }

        return ("调用", shortToolDisplay(rawName))
    }

    private static func extractSafeBasename(from args: [String: Any]) -> String {
        let keys = [
            "file_path", "path", "TargetFile", "AbsolutePath",
            "filePath", "filename", "notebook_path", "DirectoryPath"
        ]
        for key in keys {
            if let raw = args[key] as? String {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let base = URL(fileURLWithPath: trimmed).lastPathComponent
                if !base.isEmpty && base != "/" {
                    return base.islandClipped(26)
                }
            }
        }
        return ""
    }

    private static func extractApplyPatchTarget(_ patch: String) -> String? {
        for line in patch.split(separator: "\n") {
            for prefix in ["*** Update File: ", "*** Add File: ", "*** Delete File: "] {
                if line.hasPrefix(prefix) {
                    let path = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    let base = URL(fileURLWithPath: path).lastPathComponent
                    if !base.isEmpty { return base.islandClipped(26) }
                }
            }
        }
        return nil
    }

    /// Only executable names and explicitly known subcommands are displayed.
    /// Command arguments and environment values can contain credentials or private text.
    private static func sanitizeShellCommandHead(_ raw: String) -> String {
        let tokens = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let executable = tokens.first(where: { !$0.contains("=") }) else { return "" }
        let name = URL(fileURLWithPath: executable).lastPathComponent.lowercased()
        let allowedCommands: Set<String> = [
            "git", "swift", "swiftc", "xcrun", "xcodebuild", "rg", "grep", "find", "ls", "cat",
            "sed", "awk", "python", "python3", "node", "npm", "pnpm", "yarn", "cargo", "go",
            "make", "cmake", "curl", "mkdir", "cp", "mv", "rm", "open", "gh", "brew", "pytest"
        ]
        guard allowedCommands.contains(name) else { return "命令" }
        let allowedSubcommands: [String: Set<String>] = [
            "git": ["status", "diff", "log", "show", "branch", "fetch", "pull", "push", "add", "commit", "switch", "checkout"],
            "swift": ["build", "test", "run", "package"],
            "npm": ["test", "run", "install", "ci", "build"],
            "pnpm": ["test", "run", "install", "build"],
            "yarn": ["test", "run", "install", "build"],
            "cargo": ["build", "test", "check", "run"],
            "go": ["build", "test", "run", "fmt", "vet"],
            "gh": ["pr", "issue", "repo"],
            "brew": ["list", "info", "install", "update"]
        ]
        guard let index = tokens.firstIndex(of: executable), tokens.indices.contains(index + 1),
              let commands = allowedSubcommands[name], commands.contains(tokens[index + 1]) else { return name }
        return "\(name) \(tokens[index + 1])"
    }

    private static func sanitizeQueryToken(_ raw: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        if lower.contains("sk-") || lower.contains("bearer ") || lower.contains("ghp_") || lower.contains("aiza") {
            return "***"
        }
        return trimmed.islandClipped(22)
    }

    private static func shortToolDisplay(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix("mcp__") {
            let parts = name.split(separator: "_", maxSplits: 3, omittingEmptySubsequences: true)
            if parts.count >= 3 {
                name = parts.dropFirst(2).joined(separator: "_")
            }
        }
        return name.islandClipped(18)
    }

    private static func parseClaudeTodoWrite(_ args: [String: Any]) -> AgentWatchTodoProgress? {
        guard let todos = args["todos"] as? [[String: Any]], !todos.isEmpty else { return nil }
        var done = 0
        var activeLabel: String?
        for item in todos {
            let status = ((item["status"] as? String) ?? "").lowercased()
            if status == "completed" {
                done += 1
            } else if status == "in_progress" && activeLabel == nil {
                activeLabel = (item["activeForm"] as? String) ?? (item["content"] as? String)
            }
        }
        return AgentWatchTodoProgress(
            completed: done,
            total: todos.count,
            currentLabel: activeLabel?.islandClipped(22)
        )
    }

    private static func parseCodexPlan(_ args: [String: Any]) -> AgentWatchTodoProgress? {
        guard let plan = args["plan"] as? [[String: Any]], !plan.isEmpty else { return nil }
        var done = 0
        var activeLabel: String?
        for item in plan {
            let status = ((item["status"] as? String) ?? "").lowercased()
            if status == "completed" {
                done += 1
            } else if status == "in_progress" && activeLabel == nil {
                activeLabel = item["step"] as? String
            }
        }
        return AgentWatchTodoProgress(
            completed: done,
            total: plan.count,
            currentLabel: activeLabel?.islandClipped(22)
        )
    }

    /// 轻量循环检测：检测最近步骤中周期为 1~3 的重复调用（连续重复 3 次单步，或周期 2/3 重复 2 轮）
    private static func detectStuckLoop(in steps: [AgentWatchStep]) -> String? {
        let sigs = steps.map(\.loopSignature)
        let n = sigs.count
        guard n >= 3 else { return nil }

        // 周期 1：连续 3 次完全相同的工具+目标
        if sigs[n - 1] == sigs[n - 2] && sigs[n - 2] == sigs[n - 3] {
            let label = steps[n - 1].toolName
            return "疑似循环重试 · \(label)"
        }
        // 周期 2：A-B-A-B-A-B（连续 6 步）
        if n >= 6 {
            let p2 = Array(sigs[(n - 6)..<n])
            if p2[0] == p2[2] && p2[2] == p2[4] && p2[1] == p2[3] && p2[3] == p2[5] {
                return "疑似循环重试 · \(steps[n - 1].toolName)"
            }
        }
        // 周期 3：A-B-C-A-B-C（连续 6 步）
        if n >= 6 {
            let p3 = Array(sigs[(n - 6)..<n])
            if p3[0] == p3[3] && p3[1] == p3[4] && p3[2] == p3[5] {
                return "疑似循环重试 · \(steps[n - 1].toolName)"
            }
        }
        return nil
    }

    private static func parseArgumentsDict(_ raw: Any?) -> [String: Any] {
        if let dict = raw as? [String: Any] { return dict }
        if let str = raw as? String,
           let data = str.data(using: .utf8),
           let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            return dict
        }
        return [:]
    }

    private static func parseTimestamp(_ value: Any?) -> TimeInterval? {
        if let num = value as? Double, num.isFinite, num > 1_000_000_000 {
            return num > 1_000_000_000_000 ? num / 1000.0 : num
        }
        if let str = value as? String, !str.isEmpty {
            if let d = isoFormatterWithFractional.date(from: str) ?? isoFormatterStandard.date(from: str) {
                return d.timeIntervalSince1970
            }
        }
        return nil
    }

    private static func extractUUIDFromFilename(_ path: String) -> String? {
        let stem = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        let pattern = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
        guard let range = stem.range(of: pattern, options: .regularExpression) else { return nil }
        return String(stem[range])
    }

    private static func extractMarkdownHeading(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("**") else { return nil }
        let rest = trimmed.dropFirst(2)
        guard let end = rest.range(of: "**") else { return nil }
        let title = String(rest[..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title.islandClipped(28)
    }
}
