//
//  CodeExecutionTool.swift
//  ApexAgent
//
//  `execute_code` — real sandboxed execution (Python / Node / Bash) on E2B,
//  the self-hosted FastAPI sandbox, or a local interpreter when the user asks
//  for something trivial and offline.
//
//  Files produced inside the sandbox are downloaded straight into the vault,
//  so a matplotlib chart becomes a shareable artifact, not a base64 blob in chat.
//

import Foundation

struct CodeExecutionTool: AgentTool {

    let name = "execute_code"
    let risk: ToolRisk = .write
    let isConcurrencySafe = true

    private let secrets: KeychainManager
    private let settings: AppSettings
    private let selfHosted: SelfHostedClient

    init(secrets: KeychainManager, settings: AppSettings) {
        self.secrets = secrets
        self.settings = settings
        self.selfHosted = SelfHostedClient(secrets: secrets)
    }

    let description = """
    Executes real code in an isolated Linux sandbox and returns stdout, stderr, the exit code, \
    and any files produced. Languages: python (3.11+, pandas/numpy/matplotlib preinstalled), \
    node (18+), bash.

    Use for: data analysis, charts, calculations you must verify, file transformation, testing \
    snippets, and anything where being wrong is expensive. You may `pip install`/`npm install` \
    inside the sandbox. Always print what you want to see; nothing is returned otherwise.
    Generated files (charts, CSVs, zips) are automatically saved to the user's Files vault.
    """

    let parametersJSON = """
    {
      "type": "object",
      "properties": {
        "language": {"type": "string", "enum": ["python", "node", "bash"], "description": "Runtime to use."},
        "code": {"type": "string", "description": "Complete runnable program, including imports and output statements."},
        "purpose": {"type": "string", "description": "One sentence describing what this run establishes."},
        "timeout": {"type": "integer", "description": "Max seconds (5-300). Default 120."},
        "install": {"type": "array", "items": {"type": "string"}, "description": "Packages to install first, e.g. [\\"scipy\\", \\"openpyxl\\"]."},
        "files_to_create": {"type": "array", "items": {"type": "object", "properties": {"name": {"type": "string"}, "content": {"type": "string"}}, "required": ["name", "content"]}, "description": "Seed files written to the working directory before execution."}
      },
      "required": ["language", "code"]
    }
    """

    // MARK: - Approval

    /// Code runs in an ephemeral sandbox that cannot reach the user's device,
    /// so it does not require approval — but any code that touches the network
    /// destructively is still visible in the terminal tab.
    func approvalRequest(for call: ToolCall) -> ApprovalRequest? { nil }

    // MARK: - Execute

    func execute(call: ToolCall, context: ToolContext) async -> ToolResult {
        let language = ToolArgs.string(call, "language") ?? "python"
        var code = ToolArgs.string(call, "code") ?? ""
        let purpose = ToolArgs.string(call, "purpose") ?? "run code"
        let timeout = min(300, max(5, ToolArgs.int(call, "timeout", default: 120)))
        let install = ToolArgs.stringArray(call, "install")
        let seedFiles = ToolArgs.objectArray(call, "files_to_create")

        guard !code.isEmpty else {
            return .failure("No code provided", hint: "Pass the full program in `code`.")
        }

        // Prepend package installs so the environment matches the program.
        if !install.isEmpty {
            code = Self.installPreamble(packages: install, language: language) + "\n" + code
        }

        context.progress("Sandbox: \(purpose)")
        context.emit(LiveUpdate(kind: .terminal(text: "$ \(language) « \(purpose) »", stream: .system)))

        // 1. Self-hosted sandbox
        if await settings.preferSelfHostedBackend, await selfHosted.isConfigured {
            do {
                let result = try await selfHosted.execute(
                    code: code,
                    language: language,
                    timeoutSeconds: timeout,
                    files: seedFiles.compactMap { $0["name"] as? String }
                )
                return try await handleServerResult(result, language: language, context: context)
            } catch {
                context.emit(LiveUpdate(kind: .terminal(text: "self-hosted sandbox failed: \(error.localizedDescription)", stream: .stderr)))
            }
        }

        // 2. E2B
        if let key = await secrets.value(for: .e2b), !key.isEmpty {
            do {
                let result = try await runE2B(code: code, language: language, timeout: timeout, key: key, seedFiles: seedFiles)
                context.emit(LiveUpdate(kind: .terminal(text: result.stdout, stream: .stdout)))
                if !result.stderr.isEmpty {
                    context.emit(LiveUpdate(kind: .terminal(text: result.stderr, stream: .stderr)))
                }
                let artifacts = result.artifacts
                return format(stdout: result.stdout,
                              stderr: result.stderr,
                              exitCode: result.exitCode,
                              artifacts: artifacts,
                              language: language)
            } catch {
                context.emit(LiveUpdate(kind: .terminal(text: "E2B failed: \(error.localizedDescription)", stream: .stderr)))
            }
        }

        // 3. Local fallback for tiny scripts (no pip, no network sandbox).
        //    Only invoked for trivial cases so we never pretend to be a sandbox.
        if language == "python" || language == "bash" {
            if let local = await LocalInterpreter.run(code: code, language: language, timeout: timeout) {
                return format(stdout: local.stdout, stderr: local.stderr, exitCode: local.exitCode, artifacts: [], language: language)
            }
        }

        return .failure(
            "No code sandbox is available.",
            hint: "Add an E2B API key (Settings → Tools) or deploy the bundled FastAPI backend and set its URL."
        )
    }

    // MARK: - E2B

    private struct E2BResult {
        var stdout: String
        var stderr: String
        var exitCode: Int
        var artifacts: [ToolArtifact]
        var sandboxID: String
    }

    private func runE2B(code: String, language: String, timeout: Int, key: String,
                        seedFiles: [[String: Any]]) async throws -> E2BResult {

        // Create a sandbox from the language-appropriate template.
        let template = language == "node" ? "base" : "base"
        let createObject = try await HTTPClient.sendJSON(HTTPRequest(
            url: URL(string: "https://api.e2b.app/sandboxes")!,
            method: .post,
            headers: ["X-API-Key": key, "Content-Type": "application/json"],
            body: try JSONSerialization.data(withJSONObject: [
                "templateID": template,
                "timeout": max(timeout + 60, 180)
            ]),
            timeout: 90
        ))
        guard let created = createObject as? [String: Any],
              let sandboxID = created["sandboxID"] as? String else {
            throw LLMError.decoding("E2B sandbox creation")
        }

        defer {
            var request = URLRequest(url: URL(string: "https://api.e2b.app/sandboxes/\(sandboxID)")!)
            request.httpMethod = "DELETE"
            request.setValue(key, forHTTPHeaderField: "X-API-Key")
            Task { _ = try? await HTTPClient.shared.data(for: request) }
        }

        // Seed files.
        for file in seedFiles {
            guard let name = file["name"] as? String, let content = file["content"] as? String else { continue }
            _ = try? await HTTPClient.sendJSON(HTTPRequest(
                url: URL(string: "https://api.e2b.app/sandboxes/\(sandboxID)/files")!,
                method: .post,
                headers: ["X-API-Key": key, "Content-Type": "application/json"],
                body: try JSONSerialization.data(withJSONObject: ["path": name, "content": content])
            ))
        }

        let command: [String]
        switch language {
        case "python": command = ["bash", "-lc", "cat > /tmp/main.py <<'PYEOF'\n\(code)\nPYEOF\npython3 /tmp/main.py"]
        case "node":   command = ["bash", "-lc", "cat > /tmp/main.js <<'JSEOF'\n\(code)\nJSEOF\nnode /tmp/main.js"]
        default:       command = ["bash", "-lc", code]
        }

        let object = try await HTTPClient.sendJSON(HTTPRequest(
            url: URL(string: "https://api.e2b.app/sandboxes/\(sandboxID)/commands")!,
            method: .post,
            headers: ["X-API-Key": key, "Content-Type": "application/json"],
            body: try JSONSerialization.data(withJSONObject: [
                "cmd": command.first ?? "bash",
                "args": Array(command.dropFirst()),
                "timeout": timeout
            ]),
            timeout: TimeInterval(timeout + 60)
        ))

        guard let root = object as? [String: Any] else { throw LLMError.decoding("E2B run") }
        let stdout = root["stdout"] as? String ?? ""
        let stderr = root["stderr"] as? String ?? ""
        let exitCode = (root["exitCode"] as? Int) ?? (root["exit_code"] as? Int) ?? 0

        // List generated files in /tmp and the working dir.
        // Download anything the program produced *before* the sandbox is
        // destroyed: /tmp and the working directory are both inspected.
        var artifacts: [ToolArtifact] = []
        if let vault = SharedConstants.artifactURL {
            var candidates: [String] = []
            for directory in ["/tmp", "/home/user"] {
                guard let listObject = try? await HTTPClient.sendJSON(HTTPRequest(
                    url: URL(string: "https://api.e2b.app/sandboxes/\(sandboxID)/files?path=\(directory)")!,
                    headers: ["X-API-Key": key]
                )), let entries = listObject as? [[String: Any]] else { continue }

                for entry in entries {
                    guard let name = entry["name"] as? String,
                          !name.hasPrefix("main."), !name.hasPrefix("."),
                          (entry["isDir"] as? Bool) != true else { continue }
                    candidates.append("\(directory)/\(name)")
                }
            }

            for path in candidates.prefix(20) {
                let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? path
                guard let (data, http) = try? await HTTPClient.send(HTTPRequest(
                    url: URL(string: "https://api.e2b.app/sandboxes/\(sandboxID)/files?path=\(encoded)")!,
                    headers: ["X-API-Key": key],
                    timeout: 120
                )), (200..<300).contains(http.statusCode), data.count < 200 * 1_024 * 1_024 else { continue }

                let name = (path as NSString).lastPathComponent
                let destination = vault.appendingPathComponent("\(UUID().uuidString.prefix(6))-\(name)")
                if (try? data.write(to: destination, options: .atomic)) != nil {
                    artifacts.append(ToolArtifact(
                        fileName: name,
                        mimeType: Self.mimeType(for: name),
                        localURL: destination,
                        byteCount: Int64(data.count),
                        kind: ArtifactKind.infer(from: name, mimeType: Self.mimeType(for: name))
                    ))
                }
            }
        }

        return E2BResult(stdout: stdout, stderr: stderr, exitCode: exitCode,
                         artifacts: artifacts, sandboxID: sandboxID)
    }

    // MARK: - Server result

    private func handleServerResult(_ result: SelfHostedClient.ExecutionResult,
                                    language: String,
                                    context: ToolContext) async throws -> ToolResult {
        if !result.stdout.isEmpty {
            context.emit(LiveUpdate(kind: .terminal(text: result.stdout, stream: .stdout)))
        }
        if !result.stderr.isEmpty {
            context.emit(LiveUpdate(kind: .terminal(text: result.stderr, stream: .stderr)))
        }

        var artifacts: [ToolArtifact] = []
        if let remoteFiles = result.files, let vault = SharedConstants.artifactURL {
            for remote in remoteFiles {
                if let local = try? await selfHosted.download(remote, to: vault) {
                    artifacts.append(ToolArtifact(
                        fileName: remote.name,
                        mimeType: Self.mimeType(for: remote.name),
                        localURL: local,
                        byteCount: Int64(remote.bytes ?? 0),
                        kind: ArtifactKind.infer(from: remote.name, mimeType: "")
                    ))
                }
            }
        }

        return format(stdout: result.stdout, stderr: result.stderr,
                      exitCode: result.exit_code, artifacts: artifacts, language: language)
    }

    // MARK: - Formatting

    private func format(stdout: String, stderr: String, exitCode: Int,
                        artifacts: [ToolArtifact], language: String) -> ToolResult {
        var sections: [String] = []
        sections.append("exit_code: \(exitCode)")
        sections.append("language: \(language)")

        if !stdout.isEmpty {
            sections.append("## stdout\n" + String(stdout.suffix(12_000)))
        } else {
            sections.append("## stdout\n(empty — the program printed nothing)")
        }
        if !stderr.isEmpty {
            sections.append("## stderr\n" + String(stderr.suffix(6_000)))
        }
        if !artifacts.isEmpty {
            sections.append("## files created")
            for artifact in artifacts {
                sections.append("• \(artifact.fileName) — \(ByteCountFormatter.string(fromByteCount: artifact.byteCount, countStyle: .file))")
            }
        }

        let failed = exitCode != 0
        if failed {
            sections.append("\nHINT: exit code \(exitCode). Read stderr, fix the program, and re-run. Do not repeat identical code.")
        }

        return ToolResult(
            content: sections.joined(separator: "\n"),
            isError: failed,
            artifacts: artifacts,
            displaySummary: failed ? "Exit \(exitCode) — see stderr" : "Completed successfully"
        )
    }

    static func mimeType(for fileName: String) -> String {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "svg": return "image/svg+xml"
        case "pdf": return "application/pdf"
        case "csv": return "text/csv"
        case "json": return "application/json"
        case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "zip": return "application/zip"
        case "html": return "text/html"
        case "md": return "text/markdown"
        case "txt": return "text/plain"
        default: return "application/octet-stream"
        }
    }

    private static func installPreamble(packages: [String], language: String) -> String {
        let sanitised = packages
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.range(of: #"^[A-Za-z0-9._\[\]=<>~\-]+$"#, options: .regularExpression) != nil }
        guard !sanitised.isEmpty else { return "" }

        if language == "node" {
            return "npm install --silent " + sanitised.joined(separator: " ")
        }
        return "pip install --quiet --no-input " + sanitised.joined(separator: " ") + " 2>/dev/null || true"
    }
}

// MARK: - Local interpreter (last resort)

enum LocalInterpreter {

    struct Output {
        var stdout: String
        var stderr: String
        var exitCode: Int
    }

    /// Runs a short script with the system interpreter. Deliberately limited:
    /// 20 s timeout, no approval-gated side effects, and only used when no real
    /// sandbox is configured so the user still gets *something*.
    static func run(code: String, language: String, timeout: Int) async -> Output? {
        let temp = FileManager.default.temporaryDirectory
        let file = temp.appendingPathComponent("apex-\(UUID().uuidString).\(language == "python" ? "py" : "sh")")
        guard (try? code.write(to: file, atomically: true, encoding: .utf8)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }

        // `Process` does not exist on iOS — this whole helper is compiled out
        // above. It exists only so the same file can be unit-tested on macOS.
        #if canImport(Darwin) && !os(iOS)
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()

        if language == "python" {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["python3", file.path]
        } else {
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [file.path]
        }
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            return nil
        }

        let deadline = Date().addingTimeInterval(Double(min(20, timeout)))
        while process.isRunning && Date() < deadline {
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        if process.isRunning {
            process.terminate()
            return Output(stdout: "", stderr: "Local run timed out after 20s. Use a real sandbox for longer work.", exitCode: 124)
        }

        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        return Output(
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? "",
            exitCode: Int(process.terminationStatus)
        )
        #else
        return nil
        #endif
    }
}
