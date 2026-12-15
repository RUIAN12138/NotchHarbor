"""Offline regression checks for the two live action lines in the native island."""
import subprocess
import tempfile
from pathlib import Path
root=Path(__file__).resolve().parents[1]
nd=root/'boringNotch/components/Notch'
ad=root/'boringNotch/private/AgentWatch'
attrs=(nd/'NativeIslandAttributes.swift').read_text()
unified=(nd/'UnifiedActivities.swift').read_text()
def section(s,start,end):
    return s[s.index(start):s.index(end,s.index(start))]
support= ('import Foundation\nimport SwiftUI\n'+section(attrs, 'extension String {','enum NativeIslandKind:')+
          section(attrs,'enum NativeIslandAgentBrand:', 'struct NativeIslandBrandGroup:')+
          section(unified,'struct AgentChildProgress:','    func morphGlyph(')+'}\n'+
          section(unified,'struct AgentProgress:', 'struct CodexApprovalRequest:'))

checks = r'''
@main struct StepChecks {
    static func main() throws {
        typealias JSON = [String: Any]
        typealias Display = IslandAgentProgress
        let id = UUID().uuidString.lowercased()
        let path = "/test/rollout-2026-12-13-\(id).jsonl"
        let now: Double = 1800000000
        func row(_ kind: String, _ fields: JSON = [:], type: String = "response_item", t: Double = 1) -> Data {
            let obj: JSON = ["type":type, "timestamp":now+t, "payload":fields.merging(["type":kind]) { _, b in b }]
            return try! JSONSerialization.data(withJSONObject: obj) + Data([10])
        }
        func parse(_ data: Data, _ prev: AgentWatchSessionSnapshot? = nil) -> AgentWatchSessionSnapshot? {
            AgentWatchParser.parseCodexJSONL(data: data, filePath: path, mtime: now + 15, previous: prev)
        }
        func lines(_ snap: AgentWatchSessionSnapshot?, _ p: AgentProgress? = nil, _ u: NativeIslandUrgency = .runningTool) -> [String] {
            Display.lines(snapshot: snap, progress: p, urgency: u)
        }
        func commentary(_ text: String) -> Data {
            row("message", ["role":"assistant", "phase":"commentary", "content":[["type":"output_text","text":text]]])
        }
        func call(_ id: String, _ js: String, t: Double = 2) -> Data {
            row("custom_tool_call", ["name":"exec","call_id":id,"input":js], t: t)
        }
        let start = row("task_started", ["turn_id":"one"],type:"event_msg",t:0)
        let publicLine = commentary("先核对实验表格，再填写报告。第二句话")
        let operation = call("op", #"text(await tools.exec_command({cmd:"cd /tmp/ignore && git diff --stat"}))"#)
        let done = row("custom_tool_call_output", ["call_id":"op","output":"Process exited with code 0\nPRIVATE"], t: 3.25)
        let live = parse(start + publicLine + operation)!
        precondition(live.sessionID == id && live.totalStepCount == 1)
        precondition(lines(live) == ["进度 · 先核对实验表格，再填写报告","正在对比代码改动"], "\(lines(live))")
        precondition(lines(parse(publicLine)) == ["进度 · 先核对实验表格，再填写报告"])
        let returned = parse(done, live)!
        precondition(lines(returned).last == "已对比代码改动 · 1.2s" || lines(returned).last == "已对比代码改动 · 1.3s")
        precondition(returned.totalStepCount == 1 && returned.latestStep?.isCompleted == true)
        let summary = row("reasoning", ["summary":[["type":"summary_text","text":"**校验结果**"]],
            "content":[["type":"reasoning_text","text":"PRIVATE"]], "encrypted_content":"PRIVATE"])
        precondition(lines(parse(summary,returned)).first == "摘要 · 校验结果")
        let note = row("agent_message", ["phase":"commentary","message":"在核对测试范围"],type:"event_msg")
        precondition(lines(parse(note)).first == "进度 · 在核对测试范围")
        let privateLines = [
            row("reasoning", ["summary":[],"content":"PRIVATE","encrypted_content":"PRIVATE"]),
            row("agent_reasoning", ["text":"**PRIVATE**"],type:"event_msg"),
            row("agent_reasoning_raw_content", ["text":"PRIVATE"],type:"event_msg"),
            row("message", ["phase":"commentary","role":"user","content":[["type":"output_text","text":"PRIVATE"]]]),
            row("message", ["phase":"final_answer","role":"assistant","content":[["type":"output_text","text":"PRIVATE"]]]),
            row("agent_message", ["phase":"final_answer","message":"PRIVATE"],type:"event_msg")
        ].reduce(Data(),+)
        precondition(parse(privateLines) == nil)
        precondition(lines(parse(privateLines,live)) == lines(live))
        for unsafe in ["new-chat-3", "project", "正在执行 exec", "ghp_testing", "sk-test", "id@sample.com", "/Users/example/abc", "key = password", "请求 https://example.com/abc", "提交 --secret 123"] {
            precondition(Display.text(unsafe) == nil)
        }
        precondition(Display.text("查看 [配置说明](https://example.org/secret?q=x)") == "查看 配置说明")
        precondition(Display.basename("/tmp/.env").isEmpty && Display.basename("/tmp/auth.json").isEmpty)
        print("PASS: commentary, provider summary, redaction, tool lifecycle and elapsed time")
        for (command,expected) in [
            ("swift test","运行测试"), ("git status --short","检查 Git 工作区"),
            ("cat /tmp/实验报告.md","读取文件 实验报告.md"), ("python3 scripts/test-agent-progress.py","运行测试 test-agent-progress.py"),
            ("pandoc /tmp/report.md -o final.docx","转换文档"), ("xcodebuild build","构建项目")
        ] {
            let snap = parse(call("c", "await tools.exec_command({cmd: '\(command)'})"))
            precondition(lines(snap).last == "正在\(expected)", "\(lines(snap))")
        }
        let word = "await tools.exec_command({cmd:String.raw" + String(UnicodeScalar(96))
            + "python3 - <<'PY'\nfrom docx import Document\nreport.save('ignored.docx')\nPY"
            + String(UnicodeScalar(96)) + "})"
        precondition(lines(parse(call("doc",word))) == ["正在生成 Word 文档"])
        let ordinary = row("function_call", ["name":"exec_command", "call_id":"sheet",
            "arguments":["cmd":"python3 - <<'PY'\nfrom openpyxl import load_workbook\nPY"]])
        precondition(lines(parse(ordinary)) == ["正在读取 Excel 表格"])
        let fallback = call("op", "await eval(load('helper'))(args)")
        precondition(lines(parse(publicLine + fallback + done)) == ["进度 · 先核对实验表格，再填写报告"])
        let patch = row("custom_tool_call", ["name":"apply_patch","call_id":"p","input":"*** Begin Patch\n*** Update File: /tmp/work/Report.swift\n+PRIVATE"])
        precondition(lines(parse(patch)) == ["正在修改 Report.swift"])
        let failed = row("custom_tool_call_output", ["call_id":"op","output":"Process exited with code 10\nPRIVATE"], t: 4)
        precondition(lines(parse(failed, live)).last?.hasPrefix("失败 · 对比代码改动") == true)
        let plan = row("function_call", ["name":"update_plan","call_id":"p","arguments":#"{"plan":[{"step":"检查","status":"completed"},{"step":"整理结论","status":"in_progress"}]}"#])
        precondition(lines(parse(plan + operation)).first == "清单 1/2 · 整理结论")
        let repeated = ["a","b","c"].map { call($0,"await runOperation()") }.reduce(Data(),+)
        precondition(parse(repeated)?.stuckLoopWarning == nil)
        let child = row("task_complete", ["turn_id":"sub","root_turn_id":"one"],type:"event_msg")
        precondition(lines(parse(child,live)) == lines(live))
        let next = row("task_started", ["turn_id":"other"],type:"event_msg",t:9)
        let fresh = parse(next,live)!
        precondition(fresh.publicNote == nil && fresh.recentSteps.isEmpty && fresh.totalStepCount == 0)
        precondition(live.forTurn(startingAt:now+8) == nil)
        precondition(parse(row("turn_aborted", ["turn_id":"one"],type:"event_msg"),live)?.publicNote == nil)
        precondition(parse(row("session_meta", ["id":UUID().uuidString], type:"session_meta") + operation) == nil)
        for u in [NativeIslandUrgency.approval, .done, .idle, .attention] { precondition(lines(live,nil,u).isEmpty) }
        var p = AgentProgress(phase:"running_tool", observedAt:now+9,children:[],lastTool:"functions.exec",statusText:"new-chat-3")
        precondition(lines(nil,p) == ["正在执行工具操作"])
        p.recentTools = [AgentToolStep(id:"n",tool:"read_file",returned:false,startedAt:now+8)]
        precondition(lines(live,p).last == "正在读取文件")
        print("PASS: command families, plan, independent turns, priorities and fallback")
        let gem = try JSONSerialization.data(withJSONObject:["sessionId":id]) + Data([10]) +
            (try JSONSerialization.data(withJSONObject:["type":"gemini","toolCalls":[["name":"read_file","args":["file_path":"/tmp/notes.md"]]]] as JSON))
        let gemini = AgentWatchParser.parseGeminiChatJSON(data:gem,filePath:"session.jsonl",mtime:now)
        precondition(lines(gemini) == ["正在读取文件 notes.md"])
        let gemRow = try JSONSerialization.data(withJSONObject: ["id":"m1","type":"gemini","toolCalls":[
            ["id":"t1","name":"read_file","status":"pending","args":["file_path":"safe.txt"]]
        ]] as JSON) + Data([13,10])
        let gemPatch = try JSONSerialization.data(withJSONObject: ["$patch":["updates":[
            ["id":"m1","toolCalls":[["id":"t1","result":"COMPLETE"]]]
        ]]] as JSON)
        let patched = AgentWatchParser.parseGeminiChatJSON(data:gemRow+gemPatch,filePath:"x.jsonl",mtime:now)
        precondition(patched?.latestStep?.isCompleted == true && patched?.totalStepCount == 1)
        let rewind = try JSONSerialization.data(withJSONObject:["$rewindTo":"m1"])
        precondition(AgentWatchParser.parseGeminiChatJSON(data:gemRow+rewind,filePath:"x.jsonl",mtime:now) == nil)
        let combined = Data("discard\n".utf8) + gemRow + gemPatch
        precondition(AgentWatchParser.parseGeminiChatJSON(data:combined.dropFirst(8),filePath:"x.jsonl",mtime:now)?.latestStep == patched?.latestStep)
        print("PASS: real Gemini tool result patch, non-zero data slices and rewind")
        let claude = try JSONSerialization.data(withJSONObject:["type":"assistant","sessionId":id,"message":["content":[["type":"tool_use","id":"1","name":"Read","input":["file_path":"/tmp/data.csv"]]]]] as JSON)
        let claudeSnap = AgentWatchParser.parseClaudeJSONL(data:claude,filePath:"session.jsonl",mtime:now)
        precondition(lines(claudeSnap) == ["正在读取文件 data.csv"])
        let agyPath = "/test/\(id)/.system_generated/logs/transcript.jsonl"
        let agyUser = try JSONSerialization.data(withJSONObject:["type":"USER_INPUT","created_at":"2026-12-15T05:00:00Z","content":"check"]) + Data([10])
        let agyPlan = try JSONSerialization.data(withJSONObject:[
            "type":"PLANNER_RESPONSE",
            "created_at":"2026-12-15T05:00:02Z",
            "thinking":"先定位会员卡透视裁剪原因，再修改渲染结构。secret sk-1234567890",
            "tool_calls":[
                ["name":"update_focus","args":["focus":"\"正在定位会员卡渲染问题\""]],
                ["name":"update_steps","args":["steps":"[{\"status\":\"done\",\"title\":\"排查根因\"},{\"status\":\"in_progress\",\"title\":\"修复代码\"}]"]],
                ["name":"read_file","args":["Path":"\"/Users/apple/project/NotchHarbor/AgentUsageMenu.swift\""]]
            ]
        ] as JSON) + Data([10])
        let agySnap = AgentWatchParser.parseAntigravityTranscriptJSONL(data: agyUser + agyPlan, filePath: agyPath, mtime: now)
        precondition(agySnap?.brand == .antigravity && agySnap?.sessionID == id)
        precondition(agySnap?.todoProgress?.completed == 1 && agySnap?.todoProgress?.total == 2)
        precondition(lines(agySnap) == ["推理 · 先定位会员卡透视裁剪原因，再修改渲染结构", "正在读取文件 AgentUsageMenu.swift"], "\(lines(agySnap))")
        let agySecretOnly = try JSONSerialization.data(withJSONObject:[
            "type":"PLANNER_RESPONSE",
            "created_at":"2026-12-15T05:00:05Z",
            "thinking":"token = sk-secret1234567890",
            "tool_calls":[["name":"update_focus","args":["focus":"\"修复热力图对齐\""]]]
        ] as JSON) + Data([10])
        let agyRedacted = AgentWatchParser.parseAntigravityTranscriptJSONL(data: agyUser + agySecretOnly, filePath: agyPath, mtime: now)
        precondition(lines(agyRedacted) == ["进度 · 修复热力图对齐"], "\(lines(agyRedacted))")
        print("PASS: Gemini JSONL, Claude tool actions, and Antigravity reasoning/steps with redaction")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("island-fixture-"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let roots: [AgentConversationSource:URL] = [.codex:folder.appendingPathComponent("codex"), .claude:folder.appendingPathComponent("claude"), .gemini:folder.appendingPathComponent("gemini")]
        for root in roots.values { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        let file = roots[.codex]!.appendingPathComponent((path as NSString).lastPathComponent)
        try (start + publicLine + operation).write(to:file)
        let started = DispatchSemaphore(value:0), paired = DispatchSemaphore(value:0)
        let oversized = DispatchSemaphore(value:0), switched = DispatchSemaphore(value:0)
        let engine = AgentWatchFSEventsEngine(roots:roots) { batch in
            for snap in batch where snap.sessionID == id {
                if snap.publicNote != nil, snap.latestStep?.isCompleted == true { paired.signal() }
                if snap.publicNote != nil, snap.latestStep?.isCompleted == false { started.signal() }
                if snap.publicNote != nil, snap.latestStep?.id == "big", snap.latestStep?.isCompleted == true,
                   snap.totalStepCount == 2 { oversized.signal() }
                if snap.turnID == "other", snap.publicNote == nil, snap.totalStepCount == 1,
                    snap.latestStep?.id == "doc" { switched.signal() }
            }
        }
        engine.start()
        defer { engine.stop() }
        precondition(started.wait(timeout:.now()+4) == .success,"initial scan")
        let f = try FileHandle(forWritingTo:file)
        try f.seekToEnd()
        try f.write(contentsOf:done)
        try f.close()
        precondition(paired.wait(timeout:.now()+5) == .success, "incremental FSEvents update")
        func append(_ data: Data) throws {
            let handle = try FileHandle(forWritingTo:file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf:data)
        }
        let big = call("big", "await tools.view_image(args)") +
            row("custom_tool_call_output",["call_id":"big", "output":String(repeating:"x",count:195000)],t:7)
        try append(big)
        precondition(oversized.wait(timeout:.now()+5) == .success, "large tool output lost its invocation")
        let update = next + call("doc",word,t:10)
        try append(Data(update.dropLast(14)))
        try append(Data(update.suffix(14)))
        precondition(switched.wait(timeout:.now()+5) == .success, "turn reset or partial write")
        print("PASS: actual macOS file events, incremental call/result pairing, 195 KB result and new turn")
    }
}
'''
with tempfile.TemporaryDirectory(prefix="harbor-steps-") as temp:
    folder = Path(temp)
    main = folder / 'IslandStepChecks.swift'
    main.write_text(support + (ad/'NativeAgentStepWatcher.swift').read_text() + checks)
    binary = folder / 'island-steps'
    subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-swift-version', '5', str(main),
                    str(nd/'AgentConversationHistory.swift'), str(ad/'IslandAgentProgress.swift'),
                    '-o', str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=20)
