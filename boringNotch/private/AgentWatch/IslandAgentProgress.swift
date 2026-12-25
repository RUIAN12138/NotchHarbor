import Foundation

/// The expanded island has room for one public explanation and one operation.
/// Only the final display strings leave the app. Never pass a tool body, a
/// command line, a tool result or a raw reasoning event to ActivityKit.
enum IslandAgentProgress {
    typealias Action = (verb: String, target: String)

    private static let privateText = try! NSRegularExpression(
        pattern: #"(?i)(?:sk-|gh[pousr]_|github_pat_|AKIA|AIza|eyJ[A-Za-z0-9_-]{10}|bearer\s|token[=:\s]|api[_ -]?key|secret|password|private[_ -]?key|authorization|密码|口令|密钥|验证码|[^\s]+@[\w.-]+|[a-z0-9_-]{29,}|\d{10,}|://|(?:^|[\s"'（(：:])(?:~/|/|\.\.?/|[A-Z]:\\)|[\x00-\x08\x0B-\x1F\x7F\u202A-\u202E\u2066-\u2069])"#
    )
    private static let placeholders: Set<String> = [
        "思考中", "正在思考", "执行中", "正在处理", "正在处理任务", "正在调用工具", "工具调用中", "执行命令",
        "正在整理上下文", "状态尚未更新", "本地会话", "最近会话", "project", "workspace", "exec", "functions.exec", "wait"
    ]

    static func text(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        var line = String(raw.prefix(768)).trimmingCharacters(in: .whitespacesAndNewlines)
        // Keep the label of a Markdown link, never its destination or code spans.
        line = line.replacingOccurrences(of: #"\[([^\]\n]+)\]\([^\n)]*\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\x60[^\x60]*\x60"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "#* \t\n\r"))
        guard let head = line.split(maxSplits: 1, whereSeparator: { $0.isNewline || "。！？".contains($0) }).first else { return nil }
        line = head.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !line.isEmpty, !placeholders.contains(line.lowercased()),
              line.range(of: #"(?i)^(?:git|bash|zsh|python3?|curl|cat|sudo|exec|node|ssh|npm|chmod|cp|mv|rm)\s|\b(?:pwd|pass|apikey|authorization|token|secret|user)\s*[:=]"#, options: .regularExpression) == nil,
              line.range(of: #"(?i)^(?:new[-_ ]chat|project|workspace)(?:[-_ ]\d+)?$|^(?:正在执行|正在运行|已完成|正在调用)\s*(?:functions\.)?(?:exec|wait)\b|(?:\x60|&&|\$\(|--\w|[/\\]|\{)"#, options: .regularExpression) == nil,
              privateText.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) == nil else { return nil }
        return line.islandClipped(42)
    }

    /// 从推理文本中逐句筛选第一条隐私安全的摘要，屏蔽路径、命令与密钥片段。
    static func reasoningSummary(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let sample = String(raw.prefix(1536))
        let normalized = sample.replacingOccurrences(of: ". ", with: "\n")
        for chunk in normalized.split(whereSeparator: { $0.isNewline || "。！？".contains($0) }).prefix(8) {
            if let clean = text(String(chunk)) {
                return clean
            }
        }
        return nil
    }

    static func basename(_ path: String?) -> String {
        guard let path else { return "" }
        let base = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).lastPathComponent
        guard !base.hasPrefix("."), !base.isEmpty, base.count <= 96,
              base.range(of: #"^[\p{L}\p{N}_. ()-]+$"#, options: .regularExpression) != nil,
              base.range(of: #"(?i)(?:^credentials|secret|keychain|token|id_rsa|auth\.json|\.pem$|\.key$)"#, options: .regularExpression) == nil,
              let clean = text(base) else { return "" }
        return clean.islandClipped(26)
    }

    // Parse only a bounded, literal cmd property of an observed exec_command.
    // The JS wrapper is never evaluated. Variables and unrecognised calls stay generic.
    private static let commandLiteral = try! NSRegularExpression(
        pattern: #"(?:^|\b(?:tools\.)?exec_command\s*\(\s*)\{[^{}]{0,512}?(?:\b|["'])cmd["']?\s*:\s*(?:String\.raw)?(["'\x60])([\s\S]{1,4096}?)\1"#
    )

    static func describe(_ rawName: String, args: [String: Any] = [:], input: String? = nil) -> Action {
        let name = rawName.lowercased().split(separator: ".").last.map(String.init) ?? ""
        if name == "exec" || name == "exec_command" || name == "bash" || name == "shell"
            || name.contains("run_command") || name.contains("shell_command") || name.contains("terminal") {
            if let cmd = (args["cmd"] ?? args["command"] ?? args["CommandLine"]) as? String {
                let classified = shell(cmd)
                if classified.verb == "执行终端命令",
                   let summary = text(args["toolSummary"] as? String) {
                    return (summary, "")
                }
                return classified
            }
            if let summary = text(args["toolSummary"] as? String) {
                return (summary, "")
            }
            if let argv = args["command"] as? [String], !argv.isEmpty {
                return shell(argv.count > 2 && argv[1].contains("c") && argv[1].hasPrefix("-")
                             ? argv[2] : argv.prefix(4).joined(separator: " "))
            }
            if name != "exec" { return ("执行终端命令", "") }
            let code = String((input ?? "").prefix(8192))
            if code.contains("tools.apply_patch(") { return patch(code) }
            if let match = commandLiteral.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)),
               let range = Range(match.range(at: 2), in: code) { return shell(String(code[range])) }
            if code.contains("tools.web__run(") { return ("查阅网页资料", "") }
            if code.contains("tools.view_image(") { return ("查看图片", "") }
            if code.contains("tools.write_stdin(") { return ("查看命令进度", "") }
            if code.contains("tools.image_gen__") { return ("生成图片", "") }
            if code.contains("tools.mcp__codex_apps__github__") { return ("访问 GitHub", "") }
            if code.contains("tools.exec_command(") { return ("执行终端命令", "") }
            if code.contains("tools.mcp__") { return ("调用 MCP 工具", "") }
            if code.contains("eval(load(") || code.contains("await ") || code.contains("text(") {
                return ("运行 JavaScript 脚本", "")
            }
            return ("执行工具操作", "")
        }
        if name == "wait" || name == "write_stdin" || name == "command_status" { return ("查看执行进度", "") }
        if name == "apply_patch", let patchBody = input ?? args["patch"] as? String ?? args["input"] as? String {
            return patch(patchBody)
        }
        func file() -> String {
            for key in ["file_path", "path", "Path", "TargetFile", "AbsolutePath", "filePath", "filename", "notebook_path", "DirectoryPath"] {
                if let path = args[key] as? String { return basename(path) }
            }
            return ""
        }
        if ["edit", "write", "multiedit", "notebookedit", "replace"].contains(name)
            || ["apply_patch", "replace_file", "write_to_file", "write_file", "str_replace", "edit_file"].contains(where: name.contains) {
            return ("编辑文件", file())
        }
        if name == "read" || ["read_file", "view_file", "open_file"].contains(where: name.contains) { return ("读取文件", file()) }
        if name == "ls" || name.contains("list_dir") { return ("浏览目录", file()) }
        if ["rg", "glob", "grep"].contains(name) || ["grep_search", "find_by_name", "search_files", "search_file"].contains(where: name.contains) {
            return ("检索代码与文件", "")
        }
        if name == "todowrite" || name == "update_plan" || name == "update_steps" { return ("更新任务清单", "") }
        if name == "update_focus" { return ("更新任务焦点", "") }
        if name == "task" || name == "agent" || name.contains("spawn_agent") || name.contains("invoke_subagent") { return ("启动子任务", "") }
        if name.contains("wait_agent") { return ("等待子任务", "") }
        if name.contains("github") { return ("访问 GitHub", "") }
        if ["web", "browser", "browse", "fetch", "search"].contains(where: name.contains) { return ("查阅网页资料", "") }
        if name == "view_image" { return ("查看图片", file()) }
        return ("执行工具操作", "")
    }

    private static func patch(_ input: String) -> Action {
        let body = String(input.prefix(8192)).replacingOccurrences(of: #"\n"#, with: "\n")
        for (marker, verb) in [("*** Update File: ", "修改"), ("*** Add File: ", "新建"), ("*** Delete File: ", "删除")] {
            if let r = body.range(of: marker) {
                let target = basename(String(body[r.upperBound...].prefix(while: { !$0.isNewline })))
                if !target.isEmpty { return (verb, target) }
            }
        }
        return ("修改文件", "")
    }

    private static func shell(_ raw: String) -> Action {
        let cmd = String(raw.prefix(4096)).replacingOccurrences(of: "&&", with: ";")
            .replacingOccurrences(of: #"\n"#, with: "\n")
        for part in cmd.split(whereSeparator: { $0 == ";" || $0.isNewline }).prefix(6) {
            var words = part.split(whereSeparator: \.isWhitespace)[...]
            while let w = words.first, w.contains("=") || w == "env" { words = words.dropFirst() }
            guard let head = words.first else { continue }
            let name = (String(head) as NSString).lastPathComponent.lowercased()
            let arg = String(words.dropFirst().first ?? "")
            switch name {
            case "cd", "set", "export": continue
            case "git":
                switch arg {
                case "status": return ("检查 Git 工作区", "")
                case "diff": return ("对比代码改动", "")
                case "log", "show": return ("查看提交记录", "")
                case "push": return ("推送 Git 提交", "")
                case "commit": return ("提交代码", "")
                default: return ("执行 Git 操作", "")
                }
            case "rg", "grep", "find", "ag": return ("检索代码与文件", "")
            case "ls", "tree", "pwd": return ("检查工作目录", "")
            case "cat", "sed", "head", "tail", "less", "wc":
                let last = String(words.prefix(while: { !$0.hasPrefix("|") }).last ?? "")
                let file = last.contains(".") && !last.hasPrefix("-") ? basename(last) : ""
                return ("读取文件", file)
            case "swift", "cargo", "go", "npm", "pnpm", "yarn", "make", "xcodebuild", "gradle":
                if arg == "test" || words.contains("test") { return ("运行测试", "") }
                if arg == "build" || words.contains("build") || name == "xcodebuild" { return ("构建项目", "") }
                if arg == "install" || arg == "ci" { return ("安装依赖", "") }
                return ("运行", name)
            case "python", "python3", "node", "ruby", "bash", "zsh", "sh":
                let file = basename(arg)
                if name.hasPrefix("python") && cmd.contains("<<") {
                    if cmd.contains("from docx import") || cmd.contains("import docx") {
                        return (cmd.contains(".save(") ? "生成 Word 文档" : "读取 Word 文档", "")
                    }
                    if cmd.contains("import openpyxl") || cmd.contains("from openpyxl import") {
                        return (cmd.contains(".save(") ? "写入 Excel 表格" : "读取 Excel 表格", "")
                    }
                }
                if file.hasPrefix("test-") || file.hasPrefix("test_") || words.contains("pytest") || words.contains("unittest") {
                    return ("运行测试", file.hasPrefix("test") ? file : "")
                }
                return ("运行脚本", file.contains(".") ? file : name)
            case "pytest", "xctest": return ("运行测试", "")
            case "build-local.sh", "swiftc", "cmake": return ("编译项目", "")
            case "soffice", "libreoffice", "pandoc", "textutil": return ("转换文档", "")
            case "pdftotext", "pdfinfo", "pdftoppm": return ("检查 PDF 文档", "")
            case "sips", "magick": return ("处理图片", "")
            case "ffmpeg": return ("处理音视频", "")
            case "curl", "wget": return ("请求网络资源", "")
            case "gh": return ("访问 GitHub", "")
            default: return ("执行终端命令", "")
            }
        }
        return ("执行终端命令", "")
    }

    static func label(_ action: Action, returned: Bool, failed: Bool = false) -> String {
        let phrase = action.target.isEmpty ? action.verb : "\(action.verb) \(action.target)"
        if failed { return "失败 · \(phrase)" }
        return (returned ? "已" : "正在") + phrase
    }

    /// The bridge can arrive before the transcript. Don't replace a newer hook
    /// with a completed operation from an older snapshot, or show cached rows
    /// while attention, approval or completion owns the card.
    static func lines(
        snapshot: AgentWatchSessionSnapshot?, progress: AgentProgress?, urgency: NativeIslandUrgency
    ) -> [String] {
        guard urgency.isBusy else { return [] }
        let start = progress?.turnStartedAt ?? 0
        let tools = (progress?.recentTools ?? []).filter { ($0.startedAt ?? start) >= start - 0.5 }
        let hook = tools.last
        let children = max(snapshot?.activeSubagentCount ?? 0, progress?.children.filter(\.active).count ?? 0)
        let step = snapshot?.latestStep
        let note = snapshot?.publicNote ?? text(progress?.statusText)
        let plan = snapshot?.todoProgress?.formattedLine
        let context = note ?? plan ?? (children > 0 ? "\(children) 个子任务并行" : nil)

        var action: String?
        if let warning = snapshot?.stuckLoopWarning {
            action = warning
        } else if snapshot?.isCompacting == true || progress?.islandPhase == .compacting {
            action = "正在整理上下文"
        } else if let step, (hook?.startedAt ?? 0) <= step.timestamp + 0.25 {
            action = step.formattedLine
        } else if let hook {
            action = label(describe(hook.tool), returned: hook.returned)
        } else if let tool = progress?.lastTool, urgency == .runningTool {
            action = label(describe(tool), returned: false)
        }
        // A generic, completed wrapper adds no information to a real update.
        if context != nil, let step, step.isCompleted, !step.isError,
           ["执行工具操作", "运行 JavaScript 脚本", "查看执行进度", "更新任务焦点"].contains(step.verb),
           action == step.formattedLine {
            action = nil
        }
        var result: [String] = []
        if let context { result.append(context) }
        if result.isEmpty, let action, let prior = snapshot?.recentSteps.dropLast().last,
           prior.loopSignature != step?.loopSignature, prior.isCompleted,
           prior.formattedLine != action {
            result.append(prior.formattedLine)
        }
        if let action, !result.contains(action) { result.append(action) }
        if result.isEmpty { result.append(urgency == .runningTool ? "正在执行工具操作" : "正在处理任务") }
        return result.map { $0.islandClipped(46) }
    }
}
