import Foundation
import Testing
@testable import Ghostty

@Suite
struct TabSessionDetectorTests {
    private func makeProcArgs2Buffer(
        argc: Int32,
        execPath: String,
        args: [String],
        env: [String]
    ) -> [UInt8] {
        var data = [UInt8]()
        var count = argc
        withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
        data.append(contentsOf: execPath.utf8)
        data.append(0)
        // Add NUL padding as Darwin KERN_PROCARGS2 does.
        data.append(contentsOf: [0, 0, 0])
        for arg in args {
            data.append(contentsOf: arg.utf8)
            data.append(0)
        }
        for entry in env {
            data.append(contentsOf: entry.utf8)
            data.append(0)
        }
        data.append(0)
        return data
    }

    @Test func parseProcArgs2ExtractsArgumentsAndEnvironment() {
        let tabID = UUID()
        let buffer = makeProcArgs2Buffer(
            argc: 3,
            execPath: "/Users/dev/.local/bin/claude",
            args: ["claude", "--dangerously-skip-permissions", "--model=opus"],
            env: ["TERM=xterm-256color", "GHOSTTY_TAB_ID=\(tabID.uuidString)"]
        )

        let parsed = TabSessionDetector.parseProcArgs2(buffer)
        #expect(parsed?.executablePath == "/Users/dev/.local/bin/claude")
        #expect(parsed?.arguments == ["claude", "--dangerously-skip-permissions", "--model=opus"])
        #expect(parsed?.environment["GHOSTTY_TAB_ID"] == tabID.uuidString)
        #expect(parsed?.environment["TERM"] == "xterm-256color")
    }

    @Test func buildClaudeResumeCommandPreservesFlagsAndStripsOldResume() {
        let cmd = TabSessionDetector.buildClaudeResumeCommand(
            sessionId: "0686cb65-c1a0-4cc5-b0a1-b34998ea696b",
            originalArgs: [
                "claude",
                "--dangerously-skip-permissions",
                "--resume", "old-session-id",
                "--model", "claude-opus-4-6",
                "-c",
                "--effort=high",
            ]
        )

        #expect(cmd == "claude --dangerously-skip-permissions --model claude-opus-4-6 --effort=high --resume 0686cb65-c1a0-4cc5-b0a1-b34998ea696b")
        #expect(TabSessionDetector.buildClaudeResumeCommand(sessionId: "bad;id", originalArgs: ["claude"]) == nil)
    }

    @Test func detectClaudeSessionMatchesSurfaceUUID() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-sessions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetSurfaceID = UUID()
        let otherSurfaceID = UUID()

        let json1 = """
        {"pid": 1001, "sessionId": "11111111-1111-1111-1111-111111111111", "cwd": "/tmp/a", "name": "other"}
        """
        let json2 = """
        {"pid": 1002, "sessionId": "0686cb65-c1a0-4cc5-b0a1-b34998ea696b", "cwd": "/tmp/b", "name": "/escrever-12 em homolog"}
        """
        let jsonDead = """
        {"pid": 1003, "sessionId": "22222222-2222-2222-2222-222222222222", "cwd": "/tmp/c", "name": "dead"}
        """
        try json1.write(to: tempDir.appendingPathComponent("1001.json"), atomically: true, encoding: .utf8)
        try json2.write(to: tempDir.appendingPathComponent("1002.json"), atomically: true, encoding: .utf8)
        try jsonDead.write(to: tempDir.appendingPathComponent("1003.json"), atomically: true, encoding: .utf8)

        let detected = TabSessionDetector.detectClaudeSession(
            forSurfaceID: targetSurfaceID,
            sessionsDir: tempDir,
            procReader: { pid in
                switch pid {
                case 1001:
                    return .init(
                        executablePath: "/usr/local/bin/claude",
                        arguments: ["claude"],
                        environment: ["GHOSTTY_TAB_ID": otherSurfaceID.uuidString]
                    )
                case 1002:
                    return .init(
                        executablePath: "/usr/local/bin/claude",
                        arguments: ["claude", "--dangerously-skip-permissions"],
                        environment: ["GHOSTTY_TAB_ID": targetSurfaceID.uuidString]
                    )
                default:
                    return nil
                }
            },
            isProcessAlive: { pid in pid != 1003 }
        )

        #expect(detected == TabSessionDetector.DetectedSession(
            pid: 1002,
            resumeCommand: "claude --dangerously-skip-permissions --resume 0686cb65-c1a0-4cc5-b0a1-b34998ea696b",
            label: "Claude: /escrever-12 em homolog"
        ))
    }

    @Test func agyDetectionUsesHistoryWorkspaceOrExplicitArg() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let historyURL = tempDir.appendingPathComponent("history.jsonl")
        let lines = """
        {"workspace":"/Users/dev/other","conversationId":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"}
        {"workspace":"/Users/dev/project/","conversationId":"11111111-1111-1111-1111-111111111111"}
        {"workspace":"/Users/dev/project","conversationId":"8a9ac316-c7af-4b85-a1d8-575373ade2da"}
        """
        try lines.write(to: historyURL, atomically: true, encoding: .utf8)

        let tabID = UUID()
        let proc = TabSessionDetector.ProcessArgsAndEnv(
            executablePath: "/Users/dev/.local/bin/agy",
            arguments: ["agy", "--model", "gemini-4", "--mode", "auto"],
            environment: ["GHOSTTY_TAB_ID": tabID.uuidString]
        )

        let detected = TabSessionDetector.detectAgySession(
            matchingProcesses: [(pid: 4242, proc: proc)],
            pwd: "/Users/dev/project",
            historyURL: historyURL
        )

        #expect(detected == TabSessionDetector.DetectedSession(
            pid: 4242,
            resumeCommand: "agy --model gemini-4 --mode auto --resume 8a9ac316-c7af-4b85-a1d8-575373ade2da",
            label: "AGY"
        ))
    }

    @Test func screenFallbackDetectsLatestResumeCommand() {
        let claudeScreen = """
        Resume this session with:
        claude --resume 11111111-1111-1111-1111-111111111111
        later...
        Resume this session with:
        claude --resume 0686cb65-c1a0-4cc5-b0a1-b34998ea696b
        SessionEnd hook [node "${CLAUDE_PLUGIN_ROOT}/scripts/session-lifecycle-hook.mjs" SessionEnd] failed: Hook cancelled
        """
        #expect(TabSessionDetector.detectResumeCommandFromScreen(claudeScreen)?.resumeCommand
                == "claude --resume 0686cb65-c1a0-4cc5-b0a1-b34998ea696b")

        let agyScreen = "agy --resume 8a9ac316-c7af-4b85-a1d8-575373ade2da"
        #expect(TabSessionDetector.detectResumeCommandFromScreen(agyScreen)?.resumeCommand
                == "agy --resume 8a9ac316-c7af-4b85-a1d8-575373ade2da")

        let codexScreen = "codex resume 12345678-1234-1234-1234-123456789abc"
        #expect(TabSessionDetector.detectResumeCommandFromScreen(codexScreen)?.resumeCommand
                == "codex resume 12345678-1234-1234-1234-123456789abc")

        let opencodeScreen = "opencode -s ses_abc123"
        #expect(TabSessionDetector.detectResumeCommandFromScreen(opencodeScreen)?.resumeCommand
                == "opencode -s ses_abc123")
    }

    @Test func openCodeDetectionIgnoresBackgroundServiceAndResolvesTabsJson() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencode-tabs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tabsURL = tempDir.appendingPathComponent("tabs.json")
        let json = """
        {
          "global": {
            "tabs": [
              {"sessionID": "ses_global123", "title": "Global task"}
            ]
          },
          "cwd": {
            "/Users/dev/project": {
              "tabs": [
                {"sessionID": "ses_first111", "title": "First task"},
                {"sessionID": "ses_second222", "title": "Refactor auth"}
              ]
            }
          }
        }
        """
        try json.write(to: tabsURL, atomically: true, encoding: .utf8)

        let serviceProc = TabSessionDetector.ProcessArgsAndEnv(
            executablePath: "/opt/homebrew/bin/opencode",
            arguments: ["/opt/homebrew/bin/opencode", "serve", "--service"],
            environment: [:]
        )
        #expect(TabSessionDetector.detectOpenCodeSession(
            matchingProcesses: [(pid: 100, proc: serviceProc)],
            pwd: "/Users/dev/project",
            tabsURL: tabsURL
        ) == nil)

        let tuiProc = TabSessionDetector.ProcessArgsAndEnv(
            executablePath: "/opt/homebrew/bin/opencode",
            arguments: ["opencode", "--auto"],
            environment: [:]
        )
        let matchedByTitle = TabSessionDetector.detectOpenCodeSession(
            matchingProcesses: [(pid: 100, proc: serviceProc), (pid: 200, proc: tuiProc)],
            pwd: "/Users/dev/project/",
            surfaceTitle: "OC | Refactor auth",
            tabsURL: tabsURL
        )
        #expect(matchedByTitle == TabSessionDetector.DetectedSession(
            pid: 200,
            resumeCommand: "opencode --auto -s ses_second222",
            label: "OpenCode: Refactor auth"
        ))

        let fallbackContinue = TabSessionDetector.detectOpenCodeSession(
            matchingProcesses: [(pid: 200, proc: tuiProc)],
            pwd: "/Users/dev/project",
            tabsURL: tempDir.appendingPathComponent("missing.json")
        )
        #expect(fallbackContinue == TabSessionDetector.DetectedSession(
            pid: 200,
            resumeCommand: "opencode --auto --continue",
            label: "OpenCode"
        ))

        let explicitProc = TabSessionDetector.ProcessArgsAndEnv(
            executablePath: "/opt/homebrew/bin/opencode",
            arguments: ["opencode", "-s", "ses_explicit999"],
            environment: [:]
        )
        let explicitResult = TabSessionDetector.detectOpenCodeSession(
            matchingProcesses: [(pid: 201, proc: explicitProc)],
            pwd: "/Users/dev/project",
            tabsURL: tabsURL
        )
        #expect(explicitResult?.resumeCommand == "opencode -s ses_explicit999")
    }

    @Test func codexDetectionIgnoresAppServerAndSupportsPlainLaunch() {
        let appServer = TabSessionDetector.ProcessArgsAndEnv(
            executablePath: "/opt/homebrew/bin/codex",
            arguments: ["codex", "app-server", "--listen", "unix://"],
            environment: [:]
        )
        #expect(TabSessionDetector.detectCodexSession(
            matchingProcesses: [(pid: 300, proc: appServer)],
            screenText: ""
        ) == nil)

        let plainCodex = TabSessionDetector.ProcessArgsAndEnv(
            executablePath: "/opt/homebrew/bin/codex",
            arguments: ["codex"],
            environment: [:]
        )
        #expect(TabSessionDetector.detectCodexSession(
            matchingProcesses: [(pid: 301, proc: plainCodex)],
            screenText: ""
        ) == TabSessionDetector.DetectedSession(
            pid: 301,
            resumeCommand: "codex resume --last",
            label: "Codex"
        ))

        let explicitCodex = TabSessionDetector.ProcessArgsAndEnv(
            executablePath: "/opt/homebrew/bin/codex",
            arguments: ["codex", "resume", "12345678-1234-1234-1234-123456789abc"],
            environment: [:]
        )
        #expect(TabSessionDetector.detectCodexSession(
            matchingProcesses: [(pid: 302, proc: explicitCodex)],
            screenText: ""
        ) == TabSessionDetector.DetectedSession(
            pid: 302,
            resumeCommand: "codex resume 12345678-1234-1234-1234-123456789abc",
            label: "Codex"
        ))
    }
}
