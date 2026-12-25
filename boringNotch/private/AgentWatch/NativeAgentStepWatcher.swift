import Combine
import CoreServices
import Foundation

// MARK: - 原生纯 Swift Agent 实时步骤观察器（FSEvents 驱动 · 零轮询 · 隐私安全）
// 灵感来自 github.com/mishanefedov/agentwatch，原生支持 Claude Code / Codex / Gemini CLI 本地会话日志。

struct AgentWatchStep: Hashable, Sendable {
    let id: String
    let verb: String
    let safeTarget: String
    let durationMs: Int?
    let isCompleted: Bool
    let isError: Bool
    let timestamp: TimeInterval

    /// 供灵动岛展开态展示的紧凑单行文案（隐私安全，仅含动词、安全目标与耗时）
    var formattedLine: String {
        let core = IslandAgentProgress.label((verb, safeTarget), returned: isCompleted, failed: isError)
        if let ms = durationMs, ms >= 0 {
            let dur: String
            if ms >= 1000 {
                dur = String(format: "%.1fs", Double(ms) / 1000.0)
            } else {
                dur = "\(ms)ms"
            }
            return "\(core) · \(dur)"
        }
        return core
    }

    /// 用于循环检测的归一化签名
    var loopSignature: String {
        "\(verb)|\(safeTarget.lowercased())"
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
    var recentSteps: [AgentWatchStep]
    var totalStepCount: Int
    var todoProgress: AgentWatchTodoProgress?
    var activeSubagentCount: Int
    let isCompacting: Bool
    var stuckLoopWarning: String?
    var publicNote: String? = nil
    var noteAt: TimeInterval? = nil
    var turnStartedAt: TimeInterval? = nil
    var turnID: String? = nil

    func forTurn(startingAt start: TimeInterval?) -> Self? {
        guard let start, start.isFinite, start > 0 else { return self }
        guard (turnStartedAt ?? updatedAt) >= start - 0.5 else { return nil }
        var current = self
        current.recentSteps.removeAll { $0.timestamp < start - 0.5 }
        if let noteAt, noteAt < start - 0.5 { current.publicNote = nil }
        if current.recentSteps.count != recentSteps.count {
            current.totalStepCount = current.recentSteps.count
            current.stuckLoopWarning = nil
            current.todoProgress = nil
            current.activeSubagentCount = 0
        }
        return current
    }

    var latestStep: AgentWatchStep? {
        recentSteps.last(where: { !$0.isCompleted }) ?? recentSteps.last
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
    private struct BridgeSignal: Equatable {
        let observedAt: TimeInterval
        let latest: AgentToolStep?
        let lastTool: String?
    }
    private var lastSignals: [String: BridgeSignal] = [:]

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
        snapshotsByKey.removeAll()
        lastSignals.removeAll()
    }

    func snapshot(
        for brand: NativeIslandAgentBrand,
        sessionID: String?,
        conversationID: String?,
        progress: AgentProgress? = nil
    ) -> AgentWatchSessionSnapshot? {
        guard isRunning, [.codex, .claude, .gemini, .antigravity].contains(brand) else { return nil }
        // A brand alone never identifies a conversation. In particular, never
        // borrow another session's summary while two windows are active.
        let ids = [conversationID, sessionID].compactMap { value -> String? in
            guard let id = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !id.isEmpty else { return nil }
            if let uuid = id.split(whereSeparator: { !$0.isHexDigit && $0 != "-" })
                .first(where: { UUID(uuidString: String($0)) != nil }) { return String(uuid) }
            return id
        }
        guard let id = ids.first else { return nil }
        let match = ids.lazy.compactMap { self.snapshotsByKey["\(brand.rawValue)|\($0)"] }.first
        // Coalesced file notifications can be missing on sandboxed Macs. Let
        // actual bridge events refresh just the active path, never the animation clock.
        let key = "\(brand.rawValue)|\(id)"
        if let progress {
            let signal = BridgeSignal(observedAt: progress.observedAt, latest: progress.recentTools?.last,
                                      lastTool: progress.lastTool)
            if lastSignals[key] != signal {
                if lastSignals.count > 48 { lastSignals.removeAll(keepingCapacity: true) }
                lastSignals[key] = signal
                engine?.observe(brand: brand, id: id, knownPath: match?.filePath)
            }
        }
        return match?.forTurn(startingAt: progress?.turnStartedAt)
    }

    private func applySnapshots(_ updates: [AgentWatchSessionSnapshot]) {
        guard isRunning, !updates.isEmpty else { return }
        var changed = false
        let now = Date().timeIntervalSince1970
        for incoming in updates {
            var snap = incoming
            let key = "\(snap.brand.rawValue)|\(snap.sessionID.lowercased())"
            if let previous = snapshotsByKey[key] {
                guard snap.updatedAt >= previous.updatedAt || previous.filePath == snap.filePath else { continue }
                // A missing event timestamp falls back to file mtime. Keep its original
                // value for the same call so unrelated log writes do not restart the timer.
                let oldSteps = Dictionary(previous.recentSteps.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
                let stableSteps = snap.recentSteps.map { step -> AgentWatchStep in
                    guard let old = oldSteps[step.id], step.timestamp == snap.updatedAt else { return step }
                    return AgentWatchStep(id: step.id, verb: step.verb,
                                          safeTarget: step.safeTarget, durationMs: step.durationMs,
                                          isCompleted: step.isCompleted, isError: step.isError,
                                          timestamp: old.timestamp)
                }
                snap.recentSteps = stableSteps
                if previous.filePath != snap.filePath || previous.recentSteps != snap.recentSteps
                    || previous.totalStepCount != snap.totalStepCount || previous.todoProgress != snap.todoProgress
                    || previous.activeSubagentCount != snap.activeSubagentCount || previous.isCompacting != snap.isCompacting
                    || previous.stuckLoopWarning != snap.stuckLoopWarning
                    || previous.publicNote != snap.publicNote || previous.turnID != snap.turnID
                    || previous.turnStartedAt != snap.turnStartedAt {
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
            let recent = snapshotsByKey.filter { now - $0.value.updatedAt < 1800 }
                .sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(24)
            snapshotsByKey = Dictionary(uniqueKeysWithValues: recent.map { ($0.key, $0.value) })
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
        let inode: ino_t
    }

    private let queue = DispatchQueue(label: "com.notchharbor.agentwatch.fsevents", qos: .utility)
    private let onUpdate: @Sendable ([AgentWatchSessionSnapshot]) -> Void

    // Each watcher start creates a fresh engine. A stop request is terminal
    // for this one; make it visible immediately, not only after the serial
    // queue finishes a directory scan. No stream operations move off queue.
    private let stopLock = NSLock()
    private var stopped = false
    private var isStopped: Bool { stopLock.withLock { stopped } }

    private var streamRef: FSEventStreamRef?
    private var fingerprints: [String: FileFingerprint] = [:]
    private var pendingPaths: Set<String> = []
    private var lastLookups: [String: TimeInterval] = [:]
    private var codexCursors: [String: (offset: UInt64, snapshot: AgentWatchSessionSnapshot)] = [:]
    private var debounceWorkItem: DispatchWorkItem?

    private let claudeRoot: String
    private let codexRoot: String
    private let geminiRoot: String
    private let antigravityRoots: [String]

    private static let tailReadBytes = 128 * 1024
    private static let initialScanMaxAge: TimeInterval = 900

    init(
        roots: [AgentConversationSource: URL] = [:],
        onUpdate: @escaping @Sendable ([AgentWatchSessionSnapshot]) -> Void
    ) {
        self.onUpdate = onUpdate
        // FileManager.homeDirectoryForCurrentUser can be the sandbox container.
        // Reuse the same read-only locations as the conversation history page.
        func physicalPath(_ url: URL) -> String {
            // FSEvents and FileManager enumerators use the physical path. On macOS
            // URL.standardizedFileURL can shorten /private/var back to /var.
            guard let physical = realpath(url.path, nil) else { return url.standardizedFileURL.path }
            defer { free(physical) }
            return String(cString: physical)
        }
        func root(_ source: AgentConversationSource) -> String {
            let url = roots[source] ?? source.defaultDirectory
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(source.directory)
            return physicalPath(url)
        }
        self.claudeRoot = root(.claude)
        self.codexRoot = root(.codex)
        self.geminiRoot = root(.gemini)
        if let customAG = roots[.antigravity] {
            self.antigravityRoots = [physicalPath(customAG)]
        } else {
            var agURLs: [URL] = []
            if let primary = AgentConversationSource.antigravity.defaultDirectory {
                agURLs.append(primary)
            }
            agURLs.append(contentsOf: AgentConversationSource.antigravity.additionalDirectories)
            if agURLs.isEmpty {
                agURLs.append(
                    FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent(AgentConversationSource.antigravity.directory)
                )
            }
            var seen = Set<String>()
            self.antigravityRoots = agURLs.map(physicalPath).filter { seen.insert($0).inserted }
        }
    }

    func observe(brand: NativeIslandAgentBrand, id: String, knownPath: String?) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            if let knownPath, self.isWatchedLogFile(knownPath), FileManager.default.fileExists(atPath: knownPath) {
                self.enqueueChangedPaths([knownPath])
                return
            }
            guard let identity = UUID(uuidString: id),
                  let source = AgentConversationSource(rawValue: brand.rawValue) else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if let last = self.lastLookups[id], now - last < 15 { return }
            self.lastLookups = self.lastLookups.filter { now - $0.value < 15 }
            self.lastLookups[id] = now
            if source == .antigravity {
                let lower = identity.uuidString.lowercased()
                for agRoot in self.antigravityRoots {
                    guard !self.isStopped else { return }
                    let direct = "\(agRoot)/\(lower)/.system_generated/logs/transcript.jsonl"
                    if FileManager.default.fileExists(atPath: direct) {
                        self.enqueueChangedPaths([direct])
                        return
                    }
                }
                return
            }
            guard !self.isStopped else { return }
            let path = source == .codex ? self.codexRoot : (source == .claude ? self.claudeRoot : self.geminiRoot)
            if let url = try? AgentConversationHistory.find(in: URL(fileURLWithPath: path), source: source, id: identity,
                                                            shouldStop: { self.isStopped }) {
                self.enqueueChangedPaths([url.path])
            }
        }
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.startStreamOnQueue()
            guard !self.isStopped else { return }
            self.scanRecentFilesOnQueue()
        }
    }

    func stop() {
        let firstStop = stopLock.withLock {
            guard !stopped else { return false }
            stopped = true
            return true
        }
        guard firstStop else { return }
        // Keep retaining the engine until cleanup on its own queue: the
        // FSEvents stream's client context is an unretained engine pointer.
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
        guard !isStopped, streamRef == nil else { return }
        let fm = FileManager.default
        let roots = ([claudeRoot, codexRoot, geminiRoot] + antigravityRoots).filter { fm.fileExists(atPath: $0) }
        guard !isStopped, !roots.isEmpty else { return }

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
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return
        }
        streamRef = stream
    }

    private func enqueueChangedPaths(_ paths: [String]) {
        guard !isStopped else { return }
        var accepted = false
        for path in paths {
            if isWatchedLogFile(path) {
                pendingPaths.insert(path)
                accepted = true
            }
        }
        guard accepted, !isStopped else { return }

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
        guard !isStopped, !batch.isEmpty else { return }

        var snapshots: [AgentWatchSessionSnapshot] = []
        for path in batch {
            guard !isStopped else { return }
            if let snap = parseIfChanged(path: path) {
                snapshots.append(snap)
            }
        }
        if !isStopped, !snapshots.isEmpty {
            onUpdate(snapshots)
        }
    }

    private func scanRecentFilesOnQueue() {
        guard !isStopped else { return }
        let fm = FileManager.default
        let cutoff = Date().timeIntervalSince1970 - Self.initialScanMaxAge
        var candidates: [(path: String, mtime: TimeInterval)] = []

        for root in [claudeRoot, codexRoot, geminiRoot] {
            guard !isStopped else { return }
            guard fm.fileExists(atPath: root), let enumerator = fm.enumerator(
                at: URL(fileURLWithPath: root),
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for case let fileURL as URL in enumerator {
                guard !isStopped else { return }
                let path = fileURL.path
                guard isWatchedLogFile(path) else { continue }
                guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                      vals.isRegularFile == true,
                      let mtime = vals.contentModificationDate?.timeIntervalSince1970,
                      mtime >= cutoff else { continue }
                candidates.append((path: path, mtime: mtime))
            }
        }
        // Antigravity transcript lives inside hidden `.system_generated/logs/transcript.jsonl`,
        // so probe each conversation folder directly instead of descending hidden trees.
        for agRoot in antigravityRoots {
            guard !isStopped else { return }
            guard fm.fileExists(atPath: agRoot) else { continue }
            let rootURL = URL(fileURLWithPath: agRoot)
            guard let dirs = try? fm.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for dirURL in dirs {
                guard !isStopped else { return }
                let transcriptURL = dirURL
                    .appendingPathComponent(".system_generated", isDirectory: true)
                    .appendingPathComponent("logs", isDirectory: true)
                    .appendingPathComponent("transcript.jsonl", isDirectory: false)
                guard let vals = try? transcriptURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                      vals.isRegularFile == true,
                      let mtime = vals.contentModificationDate?.timeIntervalSince1970,
                      mtime >= cutoff else { continue }
                candidates.append((path: transcriptURL.path, mtime: mtime))
            }
        }

        guard !isStopped else { return }
        candidates.sort { $0.mtime > $1.mtime }
        var snapshots: [AgentWatchSessionSnapshot] = []
        for item in candidates.prefix(10) {
            guard !isStopped else { return }
            if let snap = parseIfChanged(path: item.path) {
                snapshots.append(snap)
            }
        }
        if !isStopped, !snapshots.isEmpty {
            onUpdate(snapshots)
        }
    }

    private func isWatchedLogFile(_ path: String) -> Bool {
        if path.hasPrefix(claudeRoot + "/") {
            return path.hasSuffix(".jsonl") && !path.contains("/subagents/")
        }
        if path.hasPrefix(codexRoot + "/") {
            let name = URL(fileURLWithPath: path).lastPathComponent
            return name.hasPrefix("rollout-") && name.hasSuffix(".jsonl")
        }
        if path.hasPrefix(geminiRoot + "/") {
            return path.contains("/chats/") && (path.hasSuffix(".json") || path.hasSuffix(".jsonl"))
        }
        if antigravityRoots.contains(where: { path.hasPrefix($0 + "/") }) {
            return path.hasSuffix("/.system_generated/logs/transcript.jsonl")
        }
        return false
    }

    private func parseIfChanged(path: String) -> AgentWatchSessionSnapshot? {
        guard !isStopped else { return nil }
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        // 拒绝符号链接，防止路径穿越
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else { return nil }

        let size = UInt64(max(0, st.st_size))
        let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        let fp = FileFingerprint(size: size, mtime: mtime, inode: st.st_ino)
        let previous = fingerprints[path]
        if previous == fp {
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
            codexCursors = codexCursors.filter { keep.contains($0.key) }
        }

        let isCodex = path.hasPrefix(codexRoot + "/")
        let cursor = isCodex && previous?.inode == fp.inode && size > (previous?.size ?? 0)
            ? codexCursors[path] : nil
        // A single tool result can exceed the ordinary tail. Read the delta
        // once to retain its call ID; never rescan a large transcript in full.
        let burstLimit = 2 * 1024 * 1024
        let skip = cursor.flatMap {
            $0.offset <= size && size - $0.offset <= UInt64(burstLimit) ? $0.offset : nil
        }
        let budget = path.hasSuffix(".json") || skip != nil ? burstLimit : Self.tailReadBytes
        guard !isStopped else { return nil }
        guard let data = readTailData(path: path, maxBytes: budget, startingAt: skip, expectedSize: size, inode: fp.inode),
              !data.isEmpty else {
            fingerprints.removeValue(forKey: path)
            return nil
        }

        if isCodex {
            // A flush can split a UTF-8 or JSON record. Parse only complete
            // records and resume at the last newline on the next file event.
            let boundary = data.lastIndex(of: 10).map { data.index(after: $0) } ?? data.startIndex
            let complete = data.last == 10 ? data : Data(data[..<boundary])
            let snap = AgentWatchParser.parseCodexJSONL(data: complete, filePath: path, mtime: mtime,
                                                        previous: skip == nil ? nil : cursor?.snapshot)
            if let snap {
                codexCursors[path] = (size - UInt64(data.count - complete.count), snap)
            } else {
                codexCursors.removeValue(forKey: path)
            }
            return snap
        }
        if path.hasPrefix(claudeRoot + "/") {
            return AgentWatchParser.parseClaudeJSONL(data: data, filePath: path, mtime: mtime)
        }
        if path.hasPrefix(geminiRoot + "/") {
            return AgentWatchParser.parseGeminiChatJSON(data: data, filePath: path, mtime: mtime)
        }
        if antigravityRoots.contains(where: { path.hasPrefix($0 + "/") }) {
            return AgentWatchParser.parseAntigravityTranscriptJSONL(data: data, filePath: path, mtime: mtime)
        }
        return nil
    }

    private func readTailData(path: String, maxBytes: Int, startingAt: UInt64?, expectedSize: UInt64, inode: ino_t) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid(), st.st_ino == inode,
              st.st_size >= 0, UInt64(st.st_size) >= expectedSize else { return nil }
        let fileSize = Int(expectedSize)
        guard fileSize > 0 else { return nil }

        let readSize = min(fileSize - Int(startingAt ?? 0), maxBytes)
        guard readSize > 0 else { return nil }
        let offset = off_t(fileSize - readSize)
        if offset > 0 {
            guard lseek(fd, offset, SEEK_SET) >= 0 else { return nil }
        }

        var buffer = Data(count: readSize)
        let bytesRead = buffer.withUnsafeMutableBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return -1 }
            return read(fd, base, readSize)
        }
        guard bytesRead == readSize else { return nil }

        // 若从文件中间截断读取，丢弃第一条不完整行（仅对 JSONL 生效）
        if startingAt == nil, offset > 0, path.hasSuffix(".jsonl") {
            var lastByte: UInt8 = 0
            if pread(fd, &lastByte, 1, offset - 1) == 1, lastByte == 10 { return buffer }
            guard let firstNL = buffer.firstIndex(of: 0x0A) else { return nil }
            let nextIdx = buffer.index(after: firstNL)
            buffer = Data(buffer[nextIdx...])
        }
        return buffer
    }
}

// MARK: - 隐私安全日志解析器（Claude Code / Codex / Gemini CLI）

private enum AgentWatchParser {
    private static let fractionalTime = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let wholeTime = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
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
        guard !data.isEmpty else { return nil }

        var sessionID = URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent
        var steps: [AgentWatchStep] = []
        var stepIndexByCallID: [String: Int] = [:]
        var callsWithTimestamp: Set<String> = []
        var activeSubagentIDs: Set<String> = []
        var todoProgress: AgentWatchTodoProgress?
        var isCompacting = false
        var totalStepCount = 0
        var turnStart: TimeInterval?

        for line in AgentJSONRecords(data) {
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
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

            if obj["type"] as? String == "user", let msg = obj["message"] as? [String: Any],
               (msg["content"] is String || (msg["content"] as? [[String: Any]])?.contains(where: { $0["type"] as? String == "text" }) == true),
               obj["isMeta"] as? Bool != true {
                turnStart = ts
                steps.removeAll()
                stepIndexByCallID.removeAll()
                callsWithTimestamp.removeAll()
                activeSubagentIDs.removeAll()
                todoProgress = nil
                totalStepCount = 0
                isCompacting = false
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

                    let (verb, safeTarget) = IslandAgentProgress.describe(toolName, args: input)
                    let step = AgentWatchStep(
                        id: callID,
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
        guard !recentSteps.isEmpty || todoProgress != nil || isCompacting || turnStart != nil else { return nil }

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
            stuckLoopWarning: detectStuckLoop(in: recentSteps), turnStartedAt: turnStart
        )
    }

    // MARK: Codex (~/.codex/sessions/**/rollout-*.jsonl)

    static func parseCodexJSONL(
        data: Data, filePath: String, mtime: TimeInterval, previous: AgentWatchSessionSnapshot? = nil
    ) -> AgentWatchSessionSnapshot? {
        let fileID = previous == nil ? extractUUIDFromFilename(filePath) : previous?.sessionID
        var sessionID = previous?.sessionID ?? fileID ?? URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent
        var steps = previous?.recentSteps ?? []
        var indices = Dictionary(steps.indices.map { (steps[$0].id, $0) }, uniquingKeysWith: { _, last in last })
        var total = previous?.totalStepCount ?? 0
        var plan = previous?.todoProgress
        var compacting = previous?.isCompacting ?? false
        var note = previous?.publicNote
        var noteAt = previous?.noteAt
        var turnStart = previous?.turnStartedAt
        var turnID = previous?.turnID
        var receivedEvent = false

        func reset(_ id: String?, at ts: TimeInterval) {
            steps.removeAll(keepingCapacity: true)
            indices.removeAll(keepingCapacity: true)
            total = 0
            plan = nil
            compacting = false
            note = nil
            noteAt = nil
            turnStart = ts
            turnID = id
        }

        func publish(_ text: String?, as kind: String, at ts: TimeInterval) {
            guard let value = IslandAgentProgress.text(text) else { return }
            note = "\(kind) · \(value)"
            noteAt = ts
            compacting = false
        }

        for line in AgentJSONRecords(data) {
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let type = obj["type"] as? String, let payload = obj["payload"] as? [String: Any] else { continue }
            let timestamp = parseTimestamp(obj["timestamp"])
            let ts = timestamp ?? mtime
            let kind = payload["type"] as? String ?? ""
            let id = payload["turn_id"] as? String
            if let root = payload["root_turn_id"] as? String, let id, !root.isEmpty, !id.isEmpty, root != id { continue }
            if type == "session_meta", let sid = payload["id"] as? String, !sid.isEmpty {
                if let fileID, fileID.lowercased() != sid.lowercased() { return nil }
                sessionID = sid
                continue
            }
            if type == "turn_context", let id {
                if let turnID, id != turnID {
                    reset(id, at: ts)
                    receivedEvent = true
                }
                turnID = id
                continue
            }
            if type == "event_msg", kind == "task_started" || kind == "turn_started" {
                if turnID == nil || id != turnID || turnStart == nil { reset(id, at: ts) }
                receivedEvent = true
                continue
            }
            if let turnID, let id, id != turnID { continue }

            if type == "event_msg" {
                switch kind {
                case "task_complete", "turn_complete", "turn_aborted", "turn_completed":
                    reset(nil, at: ts)
                case "turn_truncated", "context_compacted":
                    compacting = true
                case "agent_message" where payload["phase"] as? String == "commentary":
                    publish(payload["message"] as? String, as: "进度", at: ts)
                default: continue
                }
                receivedEvent = true
                continue
            }
            guard type == "response_item" else { continue }
            switch kind {
            case "message" where payload["role"] as? String == "assistant" && payload["phase"] as? String == "commentary":
                let blocks = payload["content"] as? [[String: Any]]
                let explanation = blocks?.first { $0["type"] as? String == "output_text" }
                publish(explanation?["text"] as? String, as: "进度", at: ts)
            case "reasoning":
                // Only provider-published summaries. Raw and encrypted fields are out of scope.
                let summary = (payload["summary"] as? [[String: Any]])?.last { $0["type"] as? String == "summary_text" }
                guard let summary else { continue }
                publish(summary["text"] as? String, as: "摘要", at: ts)
            case "function_call", "custom_tool_call":
                guard let name = payload["name"] as? String, !name.isEmpty else { continue }
                let call = (payload["call_id"] as? String) ?? "\(name)-\(total)"
                guard indices[call] == nil else { continue }
                let args = parseArgumentsDict(payload["arguments"] ?? payload["input"])
                if name.split(separator: ".").last == "update_plan", let currentPlan = parseCodexPlan(args) {
                    plan = currentPlan
                    note = nil
                    noteAt = nil
                }
                let action = IslandAgentProgress.describe(name, args: args, input: payload["input"] as? String)
                compacting = false
                indices[call] = steps.count
                total += 1
                steps.append(AgentWatchStep(id: call, verb: action.verb,
                                            safeTarget: action.target, durationMs: nil, isCompleted: false,
                                            isError: false, timestamp: ts))
            case "function_call_output", "custom_tool_call_output":
                guard let call = payload["call_id"] as? String, let index = indices[call] else { continue }
                let old = steps[index]
                guard !old.isCompleted else { continue }
                let header = String((payload["output"] as? String ?? "").prefix(256))
                let failed = payload["is_error"] as? Bool == true
                    || header.range(of: #"(?m)^Process exited with code (?:[1-9]\d*|-\d+)\b"#, options: .regularExpression) != nil
                let ms = timestamp != nil && ts >= old.timestamp && ts - old.timestamp < 86400
                    ? Int(((ts - old.timestamp) * 1000).rounded()) : nil
                steps[index] = AgentWatchStep(id: old.id, verb: old.verb,
                                              safeTarget: old.safeTarget, durationMs: ms, isCompleted: true,
                                              isError: failed, timestamp: old.timestamp)
            default: continue
            }
            receivedEvent = true
        }
        guard receivedEvent || previous != nil else { return nil }
        let recent = Array(steps.suffix(8))
        return AgentWatchSessionSnapshot(
            brand: .codex, sessionID: sessionID, filePath: filePath, updatedAt: mtime,
            recentSteps: recent, totalStepCount: total, todoProgress: plan,
            activeSubagentCount: recent.filter { !$0.isCompleted && $0.verb == "启动子任务" }.count,
            isCompacting: compacting, stuckLoopWarning: detectStuckLoop(in: recent),
            publicNote: note, noteAt: noteAt, turnStartedAt: turnStart, turnID: turnID
        )
    }

    // MARK: Gemini CLI (~/.gemini/tmp/**/chats/*.json or *.jsonl)

    static func parseGeminiChatJSON(data: Data, filePath: String, mtime: TimeInterval) -> AgentWatchSessionSnapshot? {
        guard let parsed = try? AgentConversationHistory.geminiRecords(data, single: !filePath.hasSuffix(".jsonl")),
              !parsed.messages.isEmpty else { return nil }
        let sessionID = parsed.sessionID ?? extractUUIDFromFilename(filePath)
            ?? URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent
        let start = parsed.messages.lastIndex { $0["type"] as? String == "user" } ?? 0
        let messages = parsed.messages[start...]

        var steps: [AgentWatchStep] = []
        var totalStepCount = 0

        for msg in messages.suffix(12) where msg["type"] as? String != "user" {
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
                let (verb, safeTarget) = IslandAgentProgress.describe(toolName, args: args)
                steps.append(
                    AgentWatchStep(
                        id: (tc["id"] as? String) ?? "\(toolName)-\(totalStepCount)",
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
        guard !recentSteps.isEmpty || messages.first?["type"] as? String == "user" else { return nil }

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
            stuckLoopWarning: detectStuckLoop(in: recentSteps)
        )
    }

    // MARK: Antigravity (~/.gemini/antigravity*/brain/<uuid>/.system_generated/logs/transcript.jsonl)

    static func parseAntigravityTranscriptJSONL(data: Data, filePath: String, mtime: TimeInterval) -> AgentWatchSessionSnapshot? {
        let components = URL(fileURLWithPath: filePath).pathComponents
        let sessionID: String = {
            if let genIdx = components.lastIndex(of: ".system_generated"), genIdx > 0 {
                let candidate = components[genIdx - 1]
                if !candidate.isEmpty { return candidate.lowercased() }
            }
            return extractUUIDFromFilename(filePath)
                ?? URL(fileURLWithPath: filePath).deletingLastPathComponent().lastPathComponent
        }()

        var steps: [AgentWatchStep] = []
        var total = 0
        var plan: AgentWatchTodoProgress?
        var note: String?
        var noteAt: TimeInterval?
        var turnStart: TimeInterval?
        var receivedEvent = false

        func unwrapJSONValue(_ raw: Any) -> Any {
            guard let str = raw as? String else { return raw }
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = trimmed.first, first == "\"" || first == "[" || first == "{",
                  let data = trimmed.data(using: .utf8),
                  let decoded = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else {
                return raw
            }
            return decoded
        }

        func unwrapAntigravityArgs(_ raw: Any?) -> [String: Any] {
            let dict = parseArgumentsDict(raw)
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = unwrapJSONValue(v)
            }
            return out
        }

        func parseAntigravitySteps(_ args: [String: Any]) -> AgentWatchTodoProgress? {
            guard let list = args["steps"] as? [[String: Any]], !list.isEmpty else { return nil }
            var done = 0
            var activeLabel: String?
            for item in list {
                let status = ((item["status"] as? String) ?? "").lowercased()
                if status == "done" || status == "completed" {
                    done += 1
                } else if status == "in_progress" && activeLabel == nil {
                    activeLabel = item["title"] as? String
                }
            }
            return AgentWatchTodoProgress(
                completed: done,
                total: list.count,
                currentLabel: IslandAgentProgress.text(activeLabel)?.islandClipped(22)
            )
        }

        for line in AgentJSONRecords(data) {
            guard let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let type = row["type"] as? String else { continue }
            let timestamp = parseTimestamp(row["created_at"] ?? row["timestamp"] ?? row["createdAt"])
            let ts = timestamp ?? mtime

            switch type {
            case "USER_INPUT":
                steps.removeAll(keepingCapacity: true)
                total = 0
                plan = nil
                note = nil
                noteAt = nil
                turnStart = ts
                receivedEvent = true

            case "PLANNER_RESPONSE":
                var focusNote: String?
                if let toolCalls = row["tool_calls"] as? [[String: Any]] {
                    for (idx, tc) in toolCalls.enumerated() {
                        let fn = (tc["function"] as? [String: Any]) ?? tc
                        guard let name = (fn["name"] as? String) ?? (tc["name"] as? String),
                              !name.isEmpty else { continue }
                        let shortName = name.lowercased().split(separator: ".").last.map(String.init) ?? name.lowercased()
                        let args = unwrapAntigravityArgs(fn["args"] ?? fn["arguments"] ?? tc["args"])
                        if shortName == "update_focus" {
                            if let focus = IslandAgentProgress.text(args["focus"] as? String) {
                                focusNote = "进度 · \(focus)"
                            }
                            continue
                        }
                        if shortName == "update_steps" {
                            if let parsed = parseAntigravitySteps(args) {
                                plan = parsed
                            }
                            continue
                        }
                        let action = IslandAgentProgress.describe(name, args: args)
                        let stepID = (tc["id"] as? String) ?? "\(row["step_index"] ?? total)-\(idx)-\(shortName)"
                        total += 1
                        steps.append(AgentWatchStep(
                            id: stepID,
                            verb: action.verb,
                            safeTarget: action.target,
                            durationMs: nil,
                            isCompleted: false,
                            isError: false,
                            timestamp: ts
                        ))
                    }
                }
                if let thinking = row["thinking"] as? String,
                   let reasoning = IslandAgentProgress.reasoningSummary(thinking) {
                    note = "推理 · \(reasoning)"
                    noteAt = ts
                } else if let focusNote {
                    note = focusNote
                    noteAt = ts
                }
                receivedEvent = true

            case "GENERIC":
                let status = ((row["status"] as? String) ?? "").uppercased()
                let content = (row["content"] as? String) ?? ""
                let failed = status == "ERROR" || status == "FAILED"
                    || content.range(of: #"(?m)^Command exited with code (?:[1-9]\d*|-\d+)\b"#, options: .regularExpression) != nil
                if let openIdx = steps.firstIndex(where: { !$0.isCompleted }) {
                    let old = steps[openIdx]
                    let ms = timestamp != nil && ts >= old.timestamp && ts - old.timestamp < 86400
                        ? Int(((ts - old.timestamp) * 1000).rounded()) : nil
                    steps[openIdx] = AgentWatchStep(
                        id: old.id,
                        verb: old.verb,
                        safeTarget: old.safeTarget,
                        durationMs: ms,
                        isCompleted: true,
                        isError: failed,
                        timestamp: old.timestamp
                    )
                }
                receivedEvent = true

            default:
                continue
            }
        }

        guard receivedEvent, !steps.isEmpty || note != nil || plan != nil else { return nil }
        let recent = Array(steps.suffix(8))
        return AgentWatchSessionSnapshot(
            brand: .antigravity,
            sessionID: sessionID,
            filePath: filePath,
            updatedAt: mtime,
            recentSteps: recent,
            totalStepCount: total,
            todoProgress: plan,
            activeSubagentCount: recent.filter { !$0.isCompleted && $0.verb == "启动子任务" }.count,
            isCompacting: false,
            stuckLoopWarning: detectStuckLoop(in: recent),
            publicNote: note,
            noteAt: noteAt,
            turnStartedAt: turnStart
        )
    }

    // MARK: - 隐私安全目标提取与循环检测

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
            currentLabel: IslandAgentProgress.text(activeLabel)?.islandClipped(22)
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
            currentLabel: IslandAgentProgress.text(activeLabel)?.islandClipped(22)
        )
    }

    /// Repetition alone (e.g. repeated exec or wait) says nothing about failure.
    private static func detectStuckLoop(in steps: [AgentWatchStep]) -> String? {
        let failures = steps.suffix(3)
        guard failures.count == 3, let last = failures.last,
              failures.allSatisfy({ $0.isError && $0.loopSignature == last.loopSignature }) else { return nil }
        return "连续 3 次失败 · \(last.verb)"
    }

    private static func parseArgumentsDict(_ raw: Any?) -> [String: Any] {
        if let dict = raw as? [String: Any] { return dict }
        if let str = raw as? String,
           str.drop(while: { $0.isWhitespace }).first == "{",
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
            let style = str.utf8.contains(46) ? fractionalTime : wholeTime
            if let d = (try? style.parse(str)) ?? isoFormatterWithFractional.date(from: str) ?? isoFormatterStandard.date(from: str) {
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
}
