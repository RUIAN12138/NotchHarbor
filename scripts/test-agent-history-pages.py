"""Verify recent-six pagination and visible text after multi-megabyte tool tails."""
from pathlib import Path
import subprocess, tempfile
root = Path(__file__).resolve().parents[1]
check = r'''
import Foundation
@main struct Check {
 static func main() async throws {
  let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
  defer { try? FileManager.default.removeItem(at: file) }
  func visible(_ i: Int) throws -> Data {
   let row: [String: Any] = ["type":"event_msg", "payload":["type": i % 2 == 0 ? "user_message":"agent_message", "message":"visible-\(i)"]]
   return try JSONSerialization.data(withJSONObject: row) + Data([10])
  }
  var data = Data()
  for i in 0..<16 { data.append(try visible(i)) }
  let tool: [String: Any] = ["type":"response_item", "payload":["type":"function_call_output", "output":String(repeating:"x", count:70000)]]
  let toolLine = try JSONSerialization.data(withJSONObject:tool) + Data([10])
  for _ in 0..<32 { data.append(toolLine) }
  try data.write(to:file)
  let recent = try AgentConversationHistory.page(file:file,source:.codex,before:nil)
  precondition(recent.messages.map(\.text) == (10..<16).map { "visible-\($0)" })
  precondition(recent.before != nil)
  let older = try AgentConversationHistory.page(file:file,source:.codex,before:recent.before)
  precondition(older.messages.map(\.text) == (4..<10).map { "visible-\($0)" })
  precondition(Set(recent.messages.map(\.id)).isDisjoint(with:Set(older.messages.map(\.id))))
  let first = try AgentConversationHistory.page(file:file,source:.codex,before:older.before)
  precondition(first.messages.map(\.text) == (0..<4).map { "visible-\($0)" } && first.before == nil)
  // A multi-block user message, CRLF and an unterminated final message.
  let longBody = String(repeating: "海", count: 110_000)
  let wide = try JSONSerialization.data(withJSONObject: ["type":"event_msg", "payload":["type":"agent_message", "message": longBody]])
  var mixed = try visible(1)
  let wideID = UInt64(mixed.count)
  mixed.append(wide + Data([13, 10]))
  mixed.append(toolLine)
  mixed.append(try visible(2).dropLast())
  try mixed.write(to: file)
  let newest = try AgentConversationHistory.page(file: file, source: .codex, before: nil, limit: 2)
  precondition(newest.messages.map(\.text) == [longBody, "visible-2"])
  precondition(newest.before == wideID)
  let oldest = try AgentConversationHistory.page(file: file, source: .codex, before: newest.before, limit: 2)
  precondition(oldest.messages.map(\.text) == ["visible-1"] && oldest.before == nil)
  // No cursor may loop inside a single tool record larger than the scan budget.
  var oversized = try visible(3)
  oversized.append(Data(repeating: 120, count: 8 * 1024 * 1024 + 500))
  oversized.append(10)
  try oversized.write(to: file)
  let gap = try AgentConversationHistory.page(file: file, source: .codex, before: nil)
  precondition(gap.messages.isEmpty && gap.before != nil && gap.before! < UInt64(oversized.count))
  let resumed = try AgentConversationHistory.page(file: file, source: .codex, before: gap.before)
  precondition(resumed.messages.map(\.text) == ["visible-3"] && resumed.before == nil)
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let chats = root.appendingPathComponent("test-project/chats")
  try FileManager.default.createDirectory(at: chats, withIntermediateDirectories: true)
  let identity = UUID()
  let codexFile = root.appendingPathComponent("rollout-test-" + identity.uuidString.lowercased() + ".jsonl")
  let header = try JSONSerialization.data(withJSONObject: ["type":"session_meta", "payload":["id":identity.uuidString]]) + Data([10])
  let bookmark = try root.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])
  let jumboTool = try JSONSerialization.data(withJSONObject: ["type":"response_item", "payload":["type":"function_call_output", "output":String(repeating:"x", count:8 * 1024 * 1024 + 17)]]) + Data([13, 10])
  var hidden = header
  hidden.append(try visible(42))
  hidden.append(jumboTool)
  hidden.append(jumboTool)
  try hidden.write(to: codexFile)
  let recovered = try AgentConversationHistory.read(bookmark: bookmark, source: .codex, id: identity, before: nil, knownFile: codexFile, limit: 10).page
  precondition(recovered.messages.map(\.text) == ["visible-42"] && recovered.before == nil)
  // A full recent page need not scan the distant tool-only gap. Following
  // its cursor must still recover the single older visible record.
  let recentStart = UInt64(hidden.count)
  for i in 50..<60 { hidden.append(try visible(i)) }
  try hidden.write(to: codexFile)
  let full = try AgentConversationHistory.read(bookmark: bookmark, source: .codex, id: identity, before: nil, knownFile: codexFile, limit: 10).page
  precondition(full.messages.map(\.text) == (50..<60).map { "visible-\($0)" } && full.before == recentStart)
  let back = try AgentConversationHistory.read(bookmark: bookmark, source: .codex, id: identity, before: full.before, knownFile: codexFile, limit: 10).page
  precondition(back.messages == recovered.messages && back.before == nil)
  // The detail entry point promises up to 'limit' visible messages even if
  // one byte window ends after only part of the page. Use two gaps and verify
  // the actual fallback lookup, chronology, cursor, and the following page.
  var sparse = header
  var offsets: [UInt64] = []
  for i in 0..<8 {
   if i == 5 || i == 6 { sparse.append(jumboTool) }
   offsets.append(UInt64(sparse.count))
   sparse.append(try visible(i))
  }
  try sparse.write(to: codexFile)
  let detail = try AgentConversationHistory.read(bookmark: bookmark, source: .codex, id: identity, before: nil, knownFile: nil, limit: 5).page
  precondition(detail.messages.map(\.text) == (3..<8).map { "visible-\($0)" })
  precondition(detail.messages.map(\.id) == Array(offsets[3..<8]) && detail.before == offsets[3])
  let earlier = try AgentConversationHistory.read(bookmark: bookmark, source: .codex, id: identity, before: detail.before, knownFile: codexFile, limit: 5).page
  precondition(earlier.messages.map(\.id) == Array(offsets[..<3]) && earlier.before == nil)
  // A short file with exactly enough messages and one metadata row is exhausted.
  var exact = header
  for i in 0..<5 { exact.append(try visible(i)) }
  try exact.write(to: codexFile)
  let atStart = try AgentConversationHistory.read(bookmark: bookmark, source: .codex, id: identity, before: nil, knownFile: codexFile, limit: 5).page
  precondition(atStart.messages.map(\.text) == (0..<5).map { "visible-\($0)" } && atStart.before == nil)
  // An existing same-name hint outside the selected directory cannot override
  // the approved root. Resolve the in-root session and retain its messages.
  let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: outside) }
  let outsideFile = outside.appendingPathComponent(codexFile.lastPathComponent)
  try (header + visible(999)).write(to: outsideFile)
  let checkedHint = try AgentConversationHistory.read(bookmark: bookmark, source: .codex, id: identity, before: nil, knownFile: outsideFile, limit: 5)
  precondition(checkedHint.file.resolvingSymlinksInPath() == codexFile.resolvingSymlinksInPath() && checkedHint.page.messages == atStart.messages)
  print("PASS: detail fills partial pages across 2 long tool rows, preserves IDs and EOF, rejects out-of-root hints")
  var empty = header
  empty.append(jumboTool)
  empty.append(jumboTool)
  try empty.write(to: codexFile)
  let none = try AgentConversationHistory.read(bookmark: bookmark, source: .codex, id: identity, before: nil, knownFile: codexFile, limit: 3).page
  precondition(none.messages.isEmpty && none.before == nil)
  let cancelled = Task.detached {
    withUnsafeCurrentTask { $0?.cancel() }
    return try AgentConversationHistory.read(bookmark: bookmark, source: .codex, id: identity, before: nil, knownFile: codexFile, limit: 3)
  }
  do { _ = try await cancelled.value; preconditionFailure("Cancelled history read completed") }
  catch is CancellationError { }
  print("PASS: public history read crosses empty windows, stops at EOF, respects cancellation and defers work after a full page")
  let short = identity.uuidString.lowercased().prefix(8)
  let log = chats.appendingPathComponent("session-2026-11-18-" + short + ".jsonl")
  let legacy = chats.appendingPathComponent("session-2026-11-17-" + short + ".json")
  let other = chats.appendingPathComponent("session-wrong-" + short + ".jsonl")
  func row(_ id: String, _ role: String, _ value: String) -> [String: Any] {
    ["id": id, "type": role, "content": [["text": value], ["text": "PRIVATE_THOUGHT", "thought": true]]]
  }
  func writeRows(_ rows: [[String: Any]], _ file: URL) throws {
    let data = try rows.reduce(into: Data()) { $0.append(try JSONSerialization.data(withJSONObject: $1) + Data([10])) }
    try data.write(to: file)
  }
  try writeRows([["sessionId": UUID().uuidString], row("oops", "user", "wrong-thread")], other)
  let checkpoint = (0..<8).map { row("old-\($0)", $0 % 2 == 0 ? "user" : "gemini", "old-\($0)") }
  try writeRows([["sessionId": identity.uuidString], ["$set": ["messages": checkpoint]],
      row("new", "gemini", "draft"),
      ["$patch": ["id": "new", "content": [["text": "final reply"]]]],
      ["type": "info", "content": "PRIVATE_INTERNAL"]], log)
  let found = try AgentConversationHistory.find(in: root, source: .gemini, id: identity)
  precondition(found?.lastPathComponent == log.lastPathComponent)
  let gemini = try AgentConversationHistory.page(file: log, source: .gemini, before: nil)
  precondition(gemini.messages.count == 6 && gemini.messages.last?.text == "final reply")
  let firstGemini = try AgentConversationHistory.page(file: log, source: .gemini, before: gemini.before)
  precondition(firstGemini.messages.count == 3 && firstGemini.messages.first?.role == "user")
  let json = try JSONSerialization.data(withJSONObject: ["messages": [row("legacy", "user", "legacy text")]])
  let prior = "{\"sessionId\":\"\(identity.uuidString)\"," + String(decoding: json.dropFirst(), as: UTF8.self)
  try Data(prior.utf8).write(to: legacy)
  try FileManager.default.removeItem(at: log)
  let foundLegacy = try AgentConversationHistory.find(in: root, source: .gemini, id: identity)
  precondition(foundLegacy?.lastPathComponent == legacy.lastPathComponent)
  let legacyPage = try AgentConversationHistory.page(file: legacy, source: .gemini, before: nil)
  precondition(legacyPage.messages.map(\.text) == ["legacy text"])
  let brain = root.appendingPathComponent(identity.uuidString.lowercased())
      .appendingPathComponent(".system_generated/logs")
  try FileManager.default.createDirectory(at: brain, withIntermediateDirectories: true)
  let transcript = brain.appendingPathComponent("transcript.jsonl")
  try writeRows([
      ["type": "USER_INPUT", "source": "USER_EXPLICIT", "status": "DONE", "content": "<USER_REQUEST>\nquestion\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nlocal clock\n</ADDITIONAL_METADATA>"],
      ["type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "tool narration", "tool_calls": [["name": "read"]]],
      ["type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "thinking": "hidden thought"],
      ["type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "content": "answer", "thinking": "hidden thought"],
      ["type": "GENERIC", "source": "MODEL", "status": "DONE", "content": "Created At: 2026-11-21T18:15:14+08:00\nCompleted At: 2026-11-21T18:15:18+08:00\nCreated At: 2026-11-21T18:15:14+08:00"],
      ["type": "GENERIC", "source": "MODEL", "status": "DONE", "content": "An older-format reply"],
      ["type": "USER_INPUT", "source": "USER_EXPLICIT", "status": "DONE", "content": "<USER_REQUEST>\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nlocal clock\n</ADDITIONAL_METADATA>"],
      ["type": "GENERIC", "source": "MODEL", "status": "RUNNING", "content": "draft"]
  ], transcript)
  let antigravity = try AgentConversationHistory.find(in: root, source: .antigravity, id: identity)
  precondition(antigravity == transcript.resolvingSymlinksInPath())
  let antigravityPage = try AgentConversationHistory.page(file: transcript, source: .antigravity, before: nil)
  precondition(antigravityPage.messages.map(\.text) == ["question", "answer", "An older-format reply"])
  precondition(antigravityPage.messages.map(\.role) == ["user", "assistant", "assistant"])
  print("PASS: Antigravity user question and text reply; tool calls and thinking skipped")
  print("PASS: Gemini full UUID lookup, JSONL checkpoint and append, patches, paging, thought filtering, legacy JSON")
  print("PASS: six visible messages, older pagination, no duplicates, 2 MB tool tail does not hide conversation")
 }
}
'''
with tempfile.TemporaryDirectory(prefix='notch-history-pages-') as folder:
    folder=Path(folder);(folder/'Check.swift').write_text(check)
    subprocess.run(['xcrun','swiftc','-parse-as-library',str(root/'boringNotch/components/Notch/AgentConversationHistory.swift'),str(folder/'Check.swift'),'-o',str(folder/'check')],check=True)
    subprocess.run([str(folder/'check')],check=True)
