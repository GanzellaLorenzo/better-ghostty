import Darwin
import Foundation

/// Detects active AI CLI sessions (`claude`, `agy`, `codex`, `opencode`) running inside
/// a Ghostty surface so tab hibernation can shut them down gracefully (letting hooks
/// finish cleanly) and auto-resume the exact session on wake.
enum TabSessionDetector {
    struct DetectedSession: Equatable {
        let pid: pid_t?
        let resumeCommand: String
        let label: String
    }

    struct ProcessArgsAndEnv: Equatable {
        let executablePath: String
        let arguments: [String]
        let environment: [String: String]
    }

    private struct ClaudeSessionFile: Decodable {
        let pid: pid_t
        let sessionId: String
        let cwd: String?
        let name: String?
    }

    private struct AgyHistoryEntry: Decodable {
        let workspace: String?
        let conversationId: String?
    }

    private struct OpenCodeTabsState: Decodable {
        struct TabEntry: Decodable {
            let sessionID: String
            let title: String?
        }
        struct TabBucket: Decodable {
            let tabs: [TabEntry]?
        }
        let global: TabBucket?
        let cwd: [String: TabBucket]?
    }

    private static let claudeValueFlags: Set<String> = [
        "--model", "--permission-mode", "--effort", "--add-dir",
        "--agent", "--worktree", "-w", "--settings", "--mcp-config"
    ]
    private static let claudeBoolFlags: Set<String> = [
        "--dangerously-skip-permissions", "--verbose", "--chrome",
        "--allow-dangerously-skip-permissions"
    ]
    private static let claudeSkipValueFlags: Set<String> = [
        "--resume", "-r", "--session-id"
    ]

    private static let agyValueFlags: Set<String> = [
        "--add-dir", "--agent", "--effort", "--mode",
        "--model", "--project", "--settings"
    ]
    private static let agyBoolFlags: Set<String> = [
        "--dangerously-skip-permissions", "--remote-agent",
        "--sandbox", "--new-project"
    ]
    private static let agySkipValueFlags: Set<String> = [
        "--conversation", "-r", "--resume", "--prompt", "-p", "--print", "-i", "--prompt-interactive"
    ]
    private static let agyNonInteractiveSubcommands: Set<String> = [
        "acp", "agent", "agents", "changelog", "conversations", "help",
        "install", "login", "logout", "mcp", "mic-serve", "models", "plugin", "plugins"
    ]

    private static let opencodeValueFlags: Set<String> = ["--server"]
    private static let opencodeBoolFlags: Set<String> = ["--standalone", "--auto"]
    private static let opencodeSkipValueFlags: Set<String> = ["--session", "-s", "--prompt", "-p"]
    private static let opencodeNonInteractiveSubcommands: Set<String> = [
        "serve", "service", "acp", "api", "debug", "auth", "mcp", "plugin",
        "models", "stats", "run", "session", "reload", "machine", "pair",
        "upgrade", "update", "uninstall", "help"
    ]

    private static let codexNonInteractiveSubcommands: Set<String> = [
        "app-server", "exec", "mcp", "login", "logout", "completion", "help"
    ]

    private static let validIDRegex = try! NSRegularExpression(pattern: "^[A-Za-z0-9._-]+$")
    private static let screenPatterns: [(regex: NSRegularExpression, label: String, prefix: String)] = [
        (
            try! NSRegularExpression(pattern: #"\bclaude(?:\s+[^\r\n]*?)?\s+--resume\s+([0-9a-fA-F-]{36})\b"#),
            "Claude",
            "claude --resume "
        ),
        (
            try! NSRegularExpression(pattern: #"\bagy(?:\s+[^\r\n]*?)?\s+(?:--resume|--conversation|-r)\s+([0-9a-fA-F-]{36})\b"#),
            "AGY",
            "agy --resume "
        ),
        (
            try! NSRegularExpression(pattern: #"\bcodex\s+resume\s+([0-9a-fA-F-]{36})\b"#),
            "Codex",
            "codex resume "
        ),
        (
            try! NSRegularExpression(pattern: #"\bopencode\s+(?:-s|--session)\s+([A-Za-z0-9_-]+)"#),
            "OpenCode",
            "opencode -s "
        ),
    ]

    // MARK: - Unified Entry Point

    @MainActor
    static func detectSession(for surfaceView: Ghostty.SurfaceView) -> DetectedSession? {
        if let claude = detectClaudeSession(forSurfaceID: surfaceView.id) {
            return claude
        }

        let liveProcesses = findLiveProcesses(matchingTabID: surfaceView.id)
        if let agy = detectAgySession(matchingProcesses: liveProcesses, pwd: surfaceView.pwd) {
            return agy
        }
        if let openCode = detectOpenCodeSession(
            matchingProcesses: liveProcesses,
            pwd: surfaceView.pwd,
            surfaceTitle: surfaceView.title
        ) {
            return openCode
        }

        let screenText = surfaceView.cachedScreenContents.get()
        if let codex = detectCodexSession(matchingProcesses: liveProcesses, screenText: screenText) {
            return codex
        }

        if let fromScreen = detectResumeCommandFromScreen(screenText) {
            if let matchingPID = liveProcesses.first(where: { isAgentBinary($0.proc) })?.pid {
                return DetectedSession(
                    pid: matchingPID,
                    resumeCommand: fromScreen.resumeCommand,
                    label: fromScreen.label
                )
            }
            return fromScreen
        }

        return nil
    }

    // MARK: - Claude Code Detection

    static func detectClaudeSession(
        forSurfaceID surfaceID: UUID,
        sessionsDir: URL? = nil,
        procReader: ((pid_t) -> ProcessArgsAndEnv?)? = nil,
        isProcessAlive: ((pid_t) -> Bool)? = nil
    ) -> DetectedSession? {
        let dir = sessionsDir ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/sessions", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let readProc = procReader ?? { readProcessArgsAndEnv(pid: $0) }
        let checkAlive = isProcessAlive ?? { kill($0, 0) == 0 }
        let targetTabID = surfaceID.uuidString

        let jsonFiles = files.filter { $0.pathExtension == "json" }
        for fileURL in jsonFiles {
            guard let data = try? Data(contentsOf: fileURL),
                  let session = try? JSONDecoder().decode(ClaudeSessionFile.self, from: data),
                  session.pid > 0,
                  checkAlive(session.pid),
                  let proc = readProc(session.pid),
                  let procTabID = proc.environment["GHOSTTY_TAB_ID"],
                  procTabID.caseInsensitiveCompare(targetTabID) == .orderedSame,
                  let command = buildClaudeResumeCommand(
                    sessionId: session.sessionId,
                    originalArgs: proc.arguments
                  ) else {
                continue
            }

            let label: String
            if let name = session.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                label = "Claude: \(name)"
            } else {
                label = "Claude"
            }
            return DetectedSession(pid: session.pid, resumeCommand: command, label: label)
        }

        return nil
    }

    static func buildClaudeResumeCommand(sessionId: String, originalArgs: [String]) -> String? {
        guard isValidIdentifier(sessionId) else { return nil }
        let preserved = preserveFlags(
            from: originalArgs.dropFirst(),
            valueFlags: claudeValueFlags,
            boolFlags: claudeBoolFlags,
            skipValueFlags: claudeSkipValueFlags
        )
        let parts = ["claude"] + preserved + ["--resume", sessionId]
        return parts.joined(separator: " ")
    }

    // MARK: - Antigravity (agy) Detection

    static func detectAgySession(
        matchingProcesses: [(pid: pid_t, proc: ProcessArgsAndEnv)],
        pwd: String?,
        historyURL: URL? = nil
    ) -> DetectedSession? {
        guard let match = matchingProcesses.first(where: {
            isInteractiveBinary("agy", in: $0.proc, nonInteractiveSubcommands: agyNonInteractiveSubcommands, valueFlags: agyValueFlags)
        }) else {
            return nil
        }

        let explicitID = extractFlagValue(
            from: match.proc.arguments.dropFirst(),
            names: ["--resume", "--conversation", "-r"]
        )
        let conversationID: String?
        if let explicitID, isValidIdentifier(explicitID) {
            conversationID = explicitID
        } else if let pwd, !pwd.isEmpty {
            conversationID = latestAgyConversationID(forWorkspace: pwd, historyURL: historyURL)
        } else {
            conversationID = nil
        }

        let command = buildAgyResumeCommand(
            conversationId: conversationID,
            originalArgs: match.proc.arguments
        )
        return DetectedSession(pid: match.pid, resumeCommand: command, label: "AGY")
    }

    static func buildAgyResumeCommand(conversationId: String?, originalArgs: [String]) -> String {
        let preserved = preserveFlags(
            from: originalArgs.dropFirst(),
            valueFlags: agyValueFlags,
            boolFlags: agyBoolFlags,
            skipValueFlags: agySkipValueFlags
        )
        var parts = ["agy"] + preserved
        if let conversationId, isValidIdentifier(conversationId) {
            parts.append(contentsOf: ["--resume", conversationId])
        } else {
            parts.append("--continue")
        }
        return parts.joined(separator: " ")
    }

    static func latestAgyConversationID(forWorkspace pwd: String, historyURL: URL? = nil) -> String? {
        let url = historyURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/history.jsonl")
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        let tailLimit: UInt64 = 262_144
        let endOffset = (try? handle.seekToEnd()) ?? 0
        let startOffset = endOffset > tailLimit ? endOffset - tailLimit : 0
        try? handle.seek(toOffset: startOffset)
        guard let data = try? handle.readToEnd(),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }

        let targetWorkspace = normalizePath(pwd)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        if startOffset > 0 && !lines.isEmpty {
            // Drop partial first line when reading from mid-file offset.
            lines.removeFirst()
        }

        let decoder = JSONDecoder()
        for rawLine in lines.reversed() {
            guard let lineData = rawLine.data(using: .utf8),
                  let entry = try? decoder.decode(AgyHistoryEntry.self, from: lineData),
                  let workspace = entry.workspace,
                  let conversationId = entry.conversationId,
                  isValidIdentifier(conversationId),
                  normalizePath(workspace) == targetWorkspace else {
                continue
            }
            return conversationId
        }
        return nil
    }

    // MARK: - OpenCode & Codex Detection

    static func isInteractiveOpenCode(_ proc: ProcessArgsAndEnv) -> Bool {
        guard !proc.arguments.contains("--service") else { return false }
        return isInteractiveBinary(
            "opencode",
            in: proc,
            nonInteractiveSubcommands: opencodeNonInteractiveSubcommands,
            valueFlags: opencodeValueFlags
        )
    }

    static func detectOpenCodeSession(
        matchingProcesses: [(pid: pid_t, proc: ProcessArgsAndEnv)],
        pwd: String?,
        surfaceTitle: String? = nil,
        tabsURL: URL? = nil
    ) -> DetectedSession? {
        guard let match = matchingProcesses.first(where: { isInteractiveOpenCode($0.proc) }) else {
            return nil
        }

        let explicitID = extractFlagValue(
            from: match.proc.arguments.dropFirst(),
            names: ["-s", "--session"]
        )
        let sessionID: String?
        let title: String?
        if let explicitID, isValidIdentifier(explicitID) {
            sessionID = explicitID
            title = nil
        } else if let tab = latestOpenCodeTab(forWorkspace: pwd, surfaceTitle: surfaceTitle, tabsURL: tabsURL) {
            sessionID = tab.sessionID
            title = tab.title
        } else {
            sessionID = nil
            title = nil
        }

        let command = buildOpenCodeResumeCommand(
            sessionId: sessionID,
            originalArgs: match.proc.arguments
        )
        let label = title.flatMap { $0.isEmpty ? nil : "OpenCode: \($0)" } ?? "OpenCode"
        return DetectedSession(pid: match.pid, resumeCommand: command, label: label)
    }

    static func buildOpenCodeResumeCommand(sessionId: String?, originalArgs: [String]) -> String {
        let preserved = preserveFlags(
            from: originalArgs.dropFirst(),
            valueFlags: opencodeValueFlags,
            boolFlags: opencodeBoolFlags,
            skipValueFlags: opencodeSkipValueFlags
        )
        var parts = ["opencode"]
        if firstPositionalArg(in: originalArgs.dropFirst(), valueFlags: opencodeValueFlags) == "mini" {
            parts.append("mini")
        }
        parts.append(contentsOf: preserved)
        if let sessionId, isValidIdentifier(sessionId) {
            parts.append(contentsOf: ["-s", sessionId])
        } else {
            parts.append("--continue")
        }
        return parts.joined(separator: " ")
    }

    static func latestOpenCodeTab(
        forWorkspace pwd: String?,
        surfaceTitle: String? = nil,
        tabsURL: URL? = nil
    ) -> (sessionID: String, title: String?)? {
        let url = tabsURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/state/opencode/latest/tui/tabs.json")
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(OpenCodeTabsState.self, from: data) else {
            return nil
        }

        let cwdEntries: [OpenCodeTabsState.TabEntry]
        if let pwd, !pwd.isEmpty, let cwdMap = state.cwd {
            let normalizedPWD = normalizePath(pwd)
            cwdEntries = cwdMap.first(where: { normalizePath($0.key) == normalizedPWD })?.value.tabs ?? []
        } else {
            cwdEntries = []
        }
        let globalEntries = state.global?.tabs ?? []
        let candidates = cwdEntries + globalEntries

        if let surfaceTitle, !surfaceTitle.isEmpty {
            let cleanedTitle = surfaceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if let exactMatch = candidates.first(where: { entry in
                guard isValidIdentifier(entry.sessionID),
                      let entryTitle = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !entryTitle.isEmpty else {
                    return false
                }
                return cleanedTitle.localizedCaseInsensitiveContains(entryTitle)
                    || entryTitle.localizedCaseInsensitiveContains(cleanedTitle)
            }) {
                return (exactMatch.sessionID, exactMatch.title)
            }
        }

        if let firstValid = candidates.first(where: { isValidIdentifier($0.sessionID) }) {
            return (firstValid.sessionID, firstValid.title)
        }
        return nil
    }

    static func detectCodexSession(
        matchingProcesses: [(pid: pid_t, proc: ProcessArgsAndEnv)],
        screenText: String
    ) -> DetectedSession? {
        guard let match = matchingProcesses.first(where: {
            isInteractiveBinary("codex", in: $0.proc, nonInteractiveSubcommands: codexNonInteractiveSubcommands, valueFlags: [])
        }) else {
            return nil
        }

        if let idx = match.proc.arguments.firstIndex(of: "resume"),
           idx + 1 < match.proc.arguments.count {
            let id = match.proc.arguments[idx + 1]
            if isValidIdentifier(id) {
                return DetectedSession(pid: match.pid, resumeCommand: "codex resume \(id)", label: "Codex")
            }
        }

        if let fromScreen = detectResumeCommandFromScreen(screenText),
           fromScreen.resumeCommand.hasPrefix("codex resume ") {
            return DetectedSession(pid: match.pid, resumeCommand: fromScreen.resumeCommand, label: "Codex")
        }

        return DetectedSession(pid: match.pid, resumeCommand: "codex resume --last", label: "Codex")
    }

    static func detectResumeCommandFromScreen(_ screenText: String) -> DetectedSession? {
        guard !screenText.isEmpty else { return nil }
        let nsRange = NSRange(screenText.startIndex..<screenText.endIndex, in: screenText)

        var bestMatch: (location: Int, session: DetectedSession)?
        for (regex, label, prefix) in screenPatterns {
            let matches = regex.matches(in: screenText, range: nsRange)
            guard let last = matches.last,
                  last.numberOfRanges >= 2,
                  let idRange = Range(last.range(at: 1), in: screenText) else {
                continue
            }
            let id = String(screenText[idRange])
            guard isValidIdentifier(id) else { continue }
            let cmd = prefix + id
            let loc = last.range.location
            if bestMatch == nil || loc > bestMatch!.location {
                bestMatch = (loc, DetectedSession(pid: nil, resumeCommand: cmd, label: label))
            }
        }

        return bestMatch?.session
    }

    // MARK: - Native Darwin Process Inspection (KERN_PROCARGS2)

    static func findLiveProcesses(matchingTabID tabID: UUID) -> [(pid: pid_t, proc: ProcessArgsAndEnv)] {
        let byteCount = proc_listallpids(nil, 0)
        guard byteCount > 0 else { return [] }

        let capacity = Int(byteCount) / MemoryLayout<pid_t>.size + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualBytes = pids.withUnsafeMutableBytes { buf -> Int32 in
            guard let base = buf.baseAddress else { return 0 }
            return proc_listallpids(base, Int32(buf.count))
        }
        guard actualBytes > 0 else { return [] }

        let count = Int(actualBytes) / MemoryLayout<pid_t>.size
        let target = tabID.uuidString
        var results: [(pid: pid_t, proc: ProcessArgsAndEnv)] = []

        for pid in pids.prefix(count) where pid > 0 {
            guard let proc = readProcessArgsAndEnv(pid: pid),
                  let envTabID = proc.environment["GHOSTTY_TAB_ID"],
                  envTabID.caseInsensitiveCompare(target) == .orderedSame else {
                continue
            }
            results.append((pid, proc))
        }
        return results
    }

    static func readProcessArgsAndEnv(pid: pid_t) -> ProcessArgsAndEnv? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: size_t = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else {
            return nil
        }

        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0, size > 4 else {
            return nil
        }
        return parseProcArgs2(Array(buffer.prefix(size)))
    }

    /// Parses Darwin's `KERN_PROCARGS2` layout:
    /// `[Int32 argc][exec_path\0][padding \0...][argc x argv\0][KEY=VAL\0...]`
    static func parseProcArgs2(_ buffer: [UInt8]) -> ProcessArgsAndEnv? {
        guard buffer.count > MemoryLayout<Int32>.size else { return nil }

        let argc: Int32 = buffer.withUnsafeBytes { raw in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc >= 0, argc < 4096 else { return nil }

        var idx = MemoryLayout<Int32>.size
        guard let execPath = readCString(in: buffer, from: &idx) else { return nil }

        // Skip alignment NUL bytes between exec_path and argv[0].
        while idx < buffer.count && buffer[idx] == 0 {
            idx += 1
        }

        var arguments: [String] = []
        arguments.reserveCapacity(Int(argc))
        for _ in 0..<argc {
            guard let arg = readCString(in: buffer, from: &idx) else { break }
            arguments.append(arg)
        }

        var environment: [String: String] = [:]
        while idx < buffer.count {
            if buffer[idx] == 0 {
                idx += 1
                continue
            }
            guard let entry = readCString(in: buffer, from: &idx), !entry.isEmpty else { break }
            if let eq = entry.firstIndex(of: "=") {
                let key = String(entry[..<eq])
                let value = String(entry[entry.index(after: eq)...])
                environment[key] = value
            }
        }

        return ProcessArgsAndEnv(
            executablePath: execPath,
            arguments: arguments,
            environment: environment
        )
    }

    // MARK: - Helpers

    private static func readCString(in buffer: [UInt8], from idx: inout Int) -> String? {
        guard idx < buffer.count else { return nil }
        let start = idx
        while idx < buffer.count && buffer[idx] != 0 {
            idx += 1
        }
        let str = String(decoding: buffer[start..<idx], as: UTF8.self)
        if idx < buffer.count && buffer[idx] == 0 {
            idx += 1
        }
        return str
    }

    private static func preserveFlags(
        from args: ArraySlice<String>,
        valueFlags: Set<String>,
        boolFlags: Set<String>,
        skipValueFlags: Set<String>
    ) -> [String] {
        var result: [String] = []
        var i = args.startIndex
        while i < args.endIndex {
            let arg = args[i]
            if Ghostty.Shell.containsControlCharacters(arg) {
                i = args.index(after: i)
                continue
            }

            if skipValueFlags.contains(arg) {
                let next = args.index(after: i)
                i = next < args.endIndex && !args[next].hasPrefix("-") ? args.index(after: next) : next
                continue
            }

            if let eq = arg.firstIndex(of: "=") {
                let flag = String(arg[..<eq])
                let val = String(arg[arg.index(after: eq)...])
                if valueFlags.contains(flag), !Ghostty.Shell.containsControlCharacters(val) {
                    result.append("\(flag)=\(Ghostty.Shell.quote(val))")
                }
                i = args.index(after: i)
                continue
            }

            if valueFlags.contains(arg) {
                let next = args.index(after: i)
                if next < args.endIndex, !Ghostty.Shell.containsControlCharacters(args[next]) {
                    result.append(arg)
                    result.append(Ghostty.Shell.quote(args[next]))
                    i = args.index(after: next)
                    continue
                }
            } else if boolFlags.contains(arg) {
                result.append(arg)
            }

            i = args.index(after: i)
        }
        return result
    }

    private static func extractFlagValue(from args: ArraySlice<String>, names: [String]) -> String? {
        var i = args.startIndex
        while i < args.endIndex {
            let arg = args[i]
            for name in names {
                if arg == name {
                    let next = args.index(after: i)
                    return next < args.endIndex ? args[next] : nil
                }
                if arg.hasPrefix("\(name)=") {
                    return String(arg.dropFirst(name.count + 1))
                }
            }
            i = args.index(after: i)
        }
        return nil
    }

    private static func firstPositionalArg(
        in args: ArraySlice<String>,
        valueFlags: Set<String>
    ) -> String? {
        var i = args.startIndex
        while i < args.endIndex {
            let arg = args[i]
            if arg.hasPrefix("-") {
                if !arg.contains("="), valueFlags.contains(arg) {
                    let next = args.index(after: i)
                    i = next < args.endIndex ? args.index(after: next) : next
                } else {
                    i = args.index(after: i)
                }
                continue
            }
            return arg
        }
        return nil
    }

    private static func isInteractiveBinary(
        _ name: String,
        in proc: ProcessArgsAndEnv,
        nonInteractiveSubcommands: Set<String>,
        valueFlags: Set<String>
    ) -> Bool {
        guard isBinary(name, in: proc) else { return false }
        if let firstPos = firstPositionalArg(in: proc.arguments.dropFirst(), valueFlags: valueFlags),
           nonInteractiveSubcommands.contains(firstPos) {
            return false
        }
        return true
    }

    private static func isBinary(_ name: String, in proc: ProcessArgsAndEnv) -> Bool {
        let execName = (proc.executablePath as NSString).lastPathComponent
        let arg0Name = (proc.arguments.first.map { ($0 as NSString).lastPathComponent }) ?? ""
        return execName == name || arg0Name == name
    }

    private static func isAgentBinary(_ proc: ProcessArgsAndEnv) -> Bool {
        isBinary("claude", in: proc)
            || isInteractiveBinary("agy", in: proc, nonInteractiveSubcommands: agyNonInteractiveSubcommands, valueFlags: agyValueFlags)
            || isInteractiveOpenCode(proc)
            || isInteractiveBinary("codex", in: proc, nonInteractiveSubcommands: codexNonInteractiveSubcommands, valueFlags: [])
    }

    private static func isValidIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty,
              !Ghostty.Shell.containsControlCharacters(value) else { return false }
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return validIDRegex.firstMatch(in: value, range: range) != nil
    }

    private static func normalizePath(_ path: String) -> String {
        (path as NSString).standardizingPath
    }
}
