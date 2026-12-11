import Foundation
if CommandLine.arguments.contains("--codex-approval") {
    DistributedNotificationCenter.default().postNotificationName(
        Notification.Name("local.boringnotch.codex-approval"), object: nil,
        userInfo: nil, deliverImmediately: true)
    exit(0)
}
// These exclusive UTF-8 limits match UnifiedActivities' two receivers.
let usage = CommandLine.arguments.contains("--usage")
let limit = usage ? 262_144 : 131_072
var data = Data()
do {
    while data.count < limit {
        guard let part = try FileHandle.standardInput.read(upToCount: limit - data.count), !part.isEmpty else { break }
        data.append(part)
    }
} catch {
    FileHandle.standardError.write(Data("Unreadable notification input.\n".utf8))
    exit(65)
}
guard data.count < limit, let payload = String(data: data, encoding: .utf8) else {
    FileHandle.standardError.write(Data("Invalid or oversized notification.\n".utf8))
    exit(65)
}
DistributedNotificationCenter.default().postNotificationName(
    Notification.Name(usage ? "local.boringnotch.agent-usage" : "local.boringnotch.agent-state"),
    object: payload, userInfo: nil, deliverImmediately: true)
