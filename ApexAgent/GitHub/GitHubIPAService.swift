//
//  GitHubIPAService.swift
//  ApexAgent
//
//  GitHub REST v2022-11-28 client specialized for the .ipa pipeline:
//  repo inspection, atomic multi-file commits (Git Trees API), workflow
//  dispatch/polling/log streaming, and artifact download into the vault.
//
//  The commit implementation uses the low-level objects API (blob → tree →
//  commit → ref) so 40 files land in a single commit with no partial writes.
//

import Foundation

final actor GitHubIPAService {

    static let defaultArtifactName = "ApexAgent-unsigned-ipa"
    static let workflowPath = ".github/workflows/build-ipa.yml"
    static let apiBase = URL(string: "https://api.github.com")!

    private let secrets: KeychainManager
    private var cachedUser: GitHubUser?

    init(secrets: KeychainManager = .shared) {
        self.secrets = secrets
    }

    // MARK: - Models

    struct GitHubUser: Sendable {
        var login: String
        var name: String?
    }

    struct RepoSummary: Sendable, Identifiable {
        var id: Int
        var fullName: String
        var name: String
        var owner: String
        var defaultBranch: String
        var isPrivate: Bool
        var language: String?
        var description: String?
        var stars: Int
        var forks: Int
        var hasWorkflows: Bool
        var hasAppProject: Bool
        var appProjectPath: String?
        var updatedAt: Date?
    }

    struct Workflow: Sendable {
        var id: Int
        var name: String
        var path: String
        var state: String
    }

    struct RunDescriptor: Sendable {
        var id: Int
        var status: String
        var conclusion: String?
        var htmlURL: String
        var createdAt: Date?

        var description: String {
            "run #\(id) · \(status)\(conclusion.map { " · \($0)" } ?? "") · \(htmlURL)"
        }
    }

    struct BuildOutcome: Sendable {
        var runID: Int
        var status: String
        var conclusion: WorkflowConclusion?
        var summary: String
        var logTail: String
        var ipaURL: URL?
    }

    enum WorkflowConclusion: String, Sendable {
        case success, failure, cancelled, timedOut = "timed_out", skipped, neutral, actionRequired = "action_required", unknown
    }

    // MARK: - Auth helpers

    private func token() async throws -> String {
        guard let token = await secrets.value(for: .githubPAT), !token.isEmpty else {
            throw GitHubError.missingToken
        }
        return token
    }

    private func headers(_ token: String, accept: String = "application/vnd.github+json") -> [String: String] {
        [
            "Authorization": "Bearer \(token)",
            "Accept": accept,
            "X-GitHub-Api-Version": "2022-11-28",
            "Content-Type": "application/json",
            "User-Agent": "ApexAgent/1.0"
        ]
    }

    /// Builds an API URL from "path?query" without percent-encoding the `?`.
    private static func endpoint(_ path: String, query: [URLQueryItem] = []) -> URL {
        if path.hasPrefix("http"), let url = URL(string: path) { return url }

        var components = URLComponents(url: apiBase, resolvingAgainstBaseURL: false)!
        var cleanedPath = path
        var items = query

        if let questionMark = cleanedPath.firstIndex(of: "?") {
            let queryString = String(cleanedPath[cleanedPath.index(after: questionMark)...])
            cleanedPath = String(cleanedPath[..<questionMark])
            items.append(contentsOf: (URLComponents(string: "?\(queryString)")?.queryItems) ?? [])
        }

        components.path = "/" + cleanedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.queryItems = items.isEmpty ? nil : items
        return components.url ?? apiBase
    }

    private func request(_ path: String, method: HTTPMethod = .get, body: Data? = nil,
                         accept: String = "application/vnd.github+json") async throws -> (Any, HTTPURLResponse) {
        let token = try await token()
        let url = Self.endpoint(path)
        let request = HTTPRequest(url: url, method: method,
                                  headers: headers(token, accept: accept),
                                  body: body, timeout: 120)

        do {
            let object = try await HTTPClient.sendJSON(request)
            // Status is validated inside sendJSON; a 200-range response is
            // guaranteed here, so the placeholder response is never inspected.
            return (object, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        } catch let error as LLMError {
            if case .http(let status, let body, _) = error {
                throw GitHubError.from(status: status, body: body)
            }
            throw error
        }
    }

    /// Raw variant for binary/redirect-heavy endpoints (artifact ZIPs, logs).
    private func raw(_ url: URL, accept: String) async throws -> (Data, HTTPURLResponse) {
        let token = try await token()
        let (data, http) = try await HTTPClient.send(HTTPRequest(
            url: url, headers: headers(token, accept: accept), timeout: 300
        ))
        guard (200..<300).contains(http.statusCode) else {
            throw GitHubError.from(status: http.statusCode, body: String(data: data.prefix(500), encoding: .utf8) ?? "")
        }
        return (data, http)
    }

    // MARK: - Identity

    func authenticatedUser() async throws -> GitHubUser {
        if let cachedUser { return cachedUser }
        let (object, _) = try await request("user")
        guard let dict = object as? [String: Any], let login = dict["login"] as? String else {
            throw GitHubError.malformed("user")
        }
        let user = GitHubUser(login: login, name: dict["name"] as? String)
        cachedUser = user
        return user
    }

    func currentLogin() async -> String? {
        (try? await authenticatedUser())?.login
    }

    // MARK: - Repositories

    func listRepositories(limit: Int = 100) async throws -> [RepoSummary] {
        let (object, _) = try await request("user/repos?sort=updated&per_page=\(limit)")
        guard let array = object as? [[String: Any]] else { throw GitHubError.malformed("user/repos") }
        return array.compactMap { Self.parseRepo($0) }
    }

    func inspectRepository(owner: String?, repo: String) async throws -> RepoSummary {
        let owner = try await resolveOwner(owner)
        let (object, _) = try await request("repos/\(owner)/\(repo)")
        guard let dict = object as? [String: Any],
              var summary = Self.parseRepo(dict) else {
            throw GitHubError.malformed("repo")
        }

        // Detect an Xcode project so build_ipa can pick a scheme.
        let tree = (try? await listTree(owner: owner, repo: repo, ref: summary.defaultBranch, maxEntries: 400)) ?? []
        let projectPath = tree.first { $0.hasSuffix(".xcodeproj/") || $0.hasSuffix(".xcworkspace/") }
        let workflows = tree.contains { $0.hasPrefix(".github/workflows/") }

        summary.hasWorkflows = workflows
        summary.hasAppProject = projectPath != nil
        summary.appProjectPath = projectPath
        return summary
    }

    @discardableResult
    func createRepository(name: String, description: String, isPrivate: Bool, autoInit: Bool = true) async throws -> RepoSummary {
        let body = try JSONSerialization.data(withJSONObject: [
            "name": name,
            "description": String(description.prefix(350)),
            "private": isPrivate,
            "auto_init": autoInit,
            "has_issues": true,
            "has_wiki": false
        ])
        let (object, _) = try await request("user/repos", method: .post, body: body)
        guard let dict = object as? [String: Any], let repo = Self.parseRepo(dict) else {
            throw GitHubError.malformed("create repo")
        }
        return repo
    }

    func listTree(owner: String?, repo: String, ref: String?, path: String? = nil,
                  maxEntries: Int = 200) async throws -> [String] {
        let owner = try await resolveOwner(owner)

        if let path, !path.isEmpty {
            let (object, _) = try await request("repos/\(owner)/\(repo)/contents/\(path.addingPercentEncodingForGitHubPath)\(ref.map { "?ref=\($0)" } ?? "")")
            if let array = object as? [[String: Any]] {
                return array.compactMap { item -> String? in
                    guard let name = item["name"] as? String else { return nil }
                    let type = item["type"] as? String ?? "file"
                    return type == "dir" ? "\(name)/" : name
                }.sorted()
            }
            return []
        }

        let branch: String
        if let ref, !ref.isEmpty {
            branch = ref
        } else {
            branch = (try? await inspectRepository(owner: owner, repo: repo))?.defaultBranch ?? "main"
        }
        let (object, _) = try await request("repos/\(owner)/\(repo)/git/trees/\(branch)?recursive=1")
        guard let dict = object as? [String: Any], let tree = dict["tree"] as? [[String: Any]] else {
            return []
        }
        return tree.compactMap { item -> String? in
            guard let path = item["path"] as? String else { return nil }
            let type = item["type"] as? String ?? "blob"
            if type == "tree" { return path + "/" }
            return path
        }.prefix(maxEntries).map { $0 }
    }

    func readFile(owner: String?, repo: String, path: String, ref: String?) async throws -> String {
        let owner = try await resolveOwner(owner)
        let encodedPath = path.addingPercentEncodingForGitHubPath
        var url = "repos/\(owner)/\(repo)/contents/\(encodedPath)"
        if let ref { url += "?ref=\(ref.addingPercentEncodingForGitHubPath)" }

        let (object, _) = try await request(url)
        guard let dict = object as? [String: Any] else { throw GitHubError.malformed("contents") }

        if let content = dict["content"] as? String,
           let data = Data(base64Encoded: content.replacingOccurrences(of: "\n", with: "")) {
            return String(data: data, encoding: .utf8) ?? "(binary file, \(data.count) bytes)"
        }
        throw GitHubError.malformed("file content")
    }

    // MARK: - Branches & commits

    /// Returns the new commit SHA.
    @discardableResult
    func createBranch(owner: String?, repo: String, branch: String, from base: String) async throws -> String {
        let owner = try await resolveOwner(owner)
        let (refObject, _) = try await request("repos/\(owner)/\(repo)/git/ref/heads/\(base.addingPercentEncodingForGitHubPath)")
        guard let dict = refObject as? [String: Any],
              let object = dict["object"] as? [String: Any],
              let sha = object["sha"] as? String else {
            throw GitHubError.malformed("base ref")
        }

        _ = try? await request("repos/\(owner)/\(repo)/git/refs", method: .post, body: try JSONSerialization.data(withJSONObject: [
            "ref": "refs/heads/\(branch)",
            "sha": sha
        ]))
        return sha
    }

    struct CommitResult: Sendable {
        var sha: String
        var htmlURL: String
        /// Branch the commit landed on — callers report this to the model.
        var branch: String
    }

    /// Atomic multi-file commit via the Git Data API.
    func commitFiles(owner: String?, repo: String, branch: String, message: String,
                     files: [(path: String, content: String)]) async throws -> CommitResult {
        guard !files.isEmpty else { throw GitHubError.emptyCommit }
        let owner = try await resolveOwner(owner)

        // 1. Current head of the branch (fall back to repo default).
        var parentSHA: String?
        var baseTree: String?
        if let (refObject, _) = try? await request("repos/\(owner)/\(repo)/git/ref/heads/\(branch.addingPercentEncodingForGitHubPath)"),
           let dict = refObject as? [String: Any],
           let object = dict["object"] as? [String: Any],
           let sha = object["sha"] as? String {
            parentSHA = sha
            if let (commitObject, _) = try? await request("repos/\(owner)/\(repo)/git/commits/\(sha)"),
               let commitDict = commitObject as? [String: Any],
               let tree = commitDict["tree"] as? [String: Any],
               let treeSHA = tree["sha"] as? String {
                baseTree = treeSHA
            }
        }

        // 2. Blobs.
        var treeEntries: [[String: Any]] = []
        for file in files {
            let blobBody = try JSONSerialization.data(withJSONObject: [
                "content": file.content,
                "encoding": "utf-8"
            ])
            let (blobObject, _) = try await request("repos/\(owner)/\(repo)/git/blobs", method: .post, body: blobBody)
            guard let blobDict = blobObject as? [String: Any], let blobSHA = blobDict["sha"] as? String else {
                throw GitHubError.malformed("blob for \(file.path)")
            }
            treeEntries.append([
                "path": file.path,
                "mode": "100644",
                "type": "blob",
                "sha": blobSHA
            ])
        }

        // 3. Tree.
        var treePayload: [String: Any] = ["tree": treeEntries]
        if let baseTree { treePayload["base_tree"] = baseTree }
        let (treeObject, _) = try await request("repos/\(owner)/\(repo)/git/trees", method: .post,
                                                body: try JSONSerialization.data(withJSONObject: treePayload))
        guard let treeDict = treeObject as? [String: Any], let newTreeSHA = treeDict["sha"] as? String else {
            throw GitHubError.malformed("tree")
        }

        // 4. Commit.
        var commitPayload: [String: Any] = ["message": message, "tree": newTreeSHA]
        if let parentSHA { commitPayload["parents"] = [parentSHA] }
        let (commitObject, _) = try await request("repos/\(owner)/\(repo)/git/commits", method: .post,
                                                  body: try JSONSerialization.data(withJSONObject: commitPayload))
        guard let commitDict = commitObject as? [String: Any],
              let commitSHA = commitDict["sha"] as? String,
              let htmlURL = commitDict["html_url"] as? String else {
            throw GitHubError.malformed("commit")
        }

        // 5. Update (or create) the branch ref.
        if parentSHA != nil {
            _ = try await request("repos/\(owner)/\(repo)/git/refs/heads/\(branch.addingPercentEncodingForGitHubPath)",
                                  method: .patch,
                                  body: try JSONSerialization.data(withJSONObject: ["sha": commitSHA, "force": false]))
        } else {
            _ = try await request("repos/\(owner)/\(repo)/git/refs", method: .post,
                                  body: try JSONSerialization.data(withJSONObject: [
                                      "ref": "refs/heads/\(branch)",
                                      "sha": commitSHA
                                  ]))
        }

        return CommitResult(sha: commitSHA, htmlURL: htmlURL, branch: branch)
    }

    @discardableResult
    func installIPAWorkflow(owner: String?, repo: String, branch: String?) async throws -> CommitResult {
        let owner = try await resolveOwner(owner)
        let info = try await inspectRepository(owner: owner, repo: repo)
        let targetBranch = branch ?? info.defaultBranch

        return try await commitFiles(
            owner: owner,
            repo: repo,
            branch: targetBranch,
            message: "ci: add unsigned .ipa build workflow (ApexAgent)",
            files: [(Self.workflowPath, IPAWorkflowTemplate.contents)]
        )
    }

    struct PullRequest: Sendable {
        var number: Int
        var htmlURL: String
    }

    func openPullRequest(owner: String?, repo: String, head: String, base: String,
                         title: String, body: String) async throws -> PullRequest {
        let owner = try await resolveOwner(owner)
        let payload = try JSONSerialization.data(withJSONObject: [
            "title": title,
            "head": head,
            "base": base,
            "body": body,
            "maintainer_can_modify": true
        ])
        let (object, _) = try await request("repos/\(owner)/\(repo)/pulls", method: .post, body: payload)
        guard let dict = object as? [String: Any],
              let number = dict["number"] as? Int,
              let url = dict["html_url"] as? String else {
            throw GitHubError.malformed("pull request")
        }
        return PullRequest(number: number, htmlURL: url)
    }

    // MARK: - Workflows

    func listWorkflows(owner: String?, repo: String) async throws -> [Workflow] {
        let owner = try await resolveOwner(owner)
        let (object, _) = try await request("repos/\(owner)/\(repo)/actions/workflows")
        guard let dict = object as? [String: Any], let array = dict["workflows"] as? [[String: Any]] else {
            return []
        }
        return array.compactMap { item in
            guard let id = item["id"] as? Int, let name = item["name"] as? String, let path = item["path"] as? String else { return nil }
            return Workflow(id: id, name: name, path: path, state: item["state"] as? String ?? "active")
        }
    }

    /// Dispatches the workflow, polls until completion, streams log tails, and
    /// downloads the `.ipa` artifact into the vault.
    func buildIPA(owner: String?, repo: String, branch: String?, workflowFile: String,
                  scheme: String?, progress: @escaping @Sendable (String) -> Void,
                  shouldWait: Bool) async throws -> BuildOutcome {

        let owner = try await resolveOwner(owner)
        let info = try await inspectRepository(owner: owner, repo: repo)
        let targetBranch = branch ?? info.defaultBranch

        // Ensure the workflow exists; install it if missing.
        let workflow = try await listWorkflows(owner: owner, repo: repo)
            .first { $0.path.hasSuffix(workflowFile) }

        if workflow == nil {
            progress("Workflow missing — installing \(Self.workflowPath)")
            try await installIPAWorkflow(owner: owner, repo: repo, branch: targetBranch)
        }

        let startedAt = Date()
        progress("Dispatching workflow on \(targetBranch)…")

        let dispatchPayload: [String: Any] = [
            "ref": targetBranch,
            "inputs": [
                "scheme": scheme ?? "",
                "configuration": "Release",
                "upload_artifact": "true"
            ]
        ]
        let dispatchPath = "repos/\(owner)/\(repo)/actions/workflows/\(workflowFile)/dispatches"
        let token = try await token()
        let (data, http) = try await HTTPClient.send(HTTPRequest(
            url: Self.endpoint(dispatchPath),
            method: .post,
            headers: headers(token),
            body: try JSONSerialization.data(withJSONObject: dispatchPayload),
            timeout: 60
        ))
        guard (200..<300).contains(http.statusCode) || http.statusCode == 204 else {
            throw GitHubError.from(status: http.statusCode, body: String(data: data, encoding: .utf8) ?? "")
        }

        guard shouldWait else {
            return BuildOutcome(runID: 0, status: "dispatched", conclusion: nil,
                                summary: "Workflow dispatched on \(targetBranch). Poll with workflow_status.",
                                logTail: "", ipaURL: nil)
        }

        // Give Actions a moment to register the run.
        try await Task.sleep(nanoseconds: 6_000_000_000)
        progress("Waiting for the macOS runner…")

        var runID: Int?
        var lastStatus = "queued"
        var lastLog = ""

        for attempt in 0..<220 {   // up to ~22 minutes at 6 s
            if attempt % 4 == 0 {
                progress("Build \(lastStatus) · \(Int(Date().timeIntervalSince(startedAt)))s elapsed")
            }

            let runs = try await recentRuns(owner: owner, repo: repo, workflowFile: workflowFile)
            let run = runs.first { ($0.createdAt ?? .distantPast) >= startedAt.addingTimeInterval(-90) }
                ?? runs.first

            guard let run else {
                try await Task.sleep(nanoseconds: 6_000_000_000)
                continue
            }
            runID = run.id
            lastStatus = run.status

            if run.status == "completed" {
                let conclusion = Self.parseConclusion(run.conclusion)
                if let tail = try? await runLogTail(owner: owner, repo: repo, runID: run.id) {
                    lastLog = tail
                    progress("Build \(conclusion?.rawValue ?? "finished") — downloading artifact…")
                }

                var ipaURL: URL?
                if conclusion == .success {
                    ipaURL = try? await downloadArtifact(owner: owner, repo: repo, runID: run.id,
                                                         artifactName: Self.defaultArtifactName)
                }

                let summary = Self.summary(run: run, conclusion: conclusion, owner: owner, repo: repo, ipaURL: ipaURL)
                return BuildOutcome(runID: run.id,
                                    status: run.status,
                                    conclusion: conclusion,
                                    summary: summary,
                                    logTail: lastLog,
                                    ipaURL: ipaURL)
            }
            try await Task.sleep(nanoseconds: 6_000_000_000)
        }

        return BuildOutcome(
            runID: runID ?? 0,
            status: "timeout",
            conclusion: .timedOut,
            summary: "The build did not finish within ~22 minutes. Check \(Self.apiBase.absoluteString)/\(owner)/\(repo)/actions for the live run.",
            logTail: lastLog,
            ipaURL: nil
        )
    }

    func recentRuns(owner: String?, repo: String, workflowFile: String?) async throws -> [RunDescriptor] {
        let owner = try await resolveOwner(owner)
        let path = workflowFile.map { "repos/\(owner)/\(repo)/actions/workflows/\($0)/runs?per_page=10" }
            ?? "repos/\(owner)/\(repo)/actions/runs?per_page=10"
        let (object, _) = try await request(path)
        guard let dict = object as? [String: Any],
              let array = dict["workflow_runs"] as? [[String: Any]] else { return [] }

        let formatter = ISO8601DateFormatter()
        return array.compactMap { item in
            guard let id = item["id"] as? Int, let status = item["status"] as? String,
                  let url = item["html_url"] as? String else { return nil }
            return RunDescriptor(
                id: id,
                status: status,
                conclusion: item["conclusion"] as? String,
                htmlURL: url,
                createdAt: (item["created_at"] as? String).flatMap { formatter.date(from: $0) }
            )
        }
    }

    func workflowStatus(owner: String?, repo: String, runID: Int) async throws -> RunDescriptor {
        let owner = try await resolveOwner(owner)
        let (object, _) = try await request("repos/\(owner)/\(repo)/actions/runs/\(runID)")
        guard let dict = object as? [String: Any],
              let id = dict["id"] as? Int,
              let status = dict["status"] as? String,
              let url = dict["html_url"] as? String else {
            throw GitHubError.malformed("run")
        }
        let formatter = ISO8601DateFormatter()
        return RunDescriptor(
            id: id,
            status: status,
            conclusion: dict["conclusion"] as? String,
            htmlURL: url,
            createdAt: (dict["created_at"] as? String).flatMap { formatter.date(from: $0) }
        )
    }

    /// Streams the trailing log of the job (Actions logs are a zip of per-step
    /// files; we fetch, unzip the first, and take the tail).
    func runLogTail(owner: String?, repo: String, runID: Int, tailBytes: Int = 8_000) async throws -> String {
        let owner = try await resolveOwner(owner)
        let url = Self.endpoint("repos/\(owner)/\(repo)/actions/runs/\(runID)/logs")
        let (data, _) = try await raw(url, accept: "application/vnd.github+json")
        let text = Self.extractLogText(fromZip: data) ?? String(data: data.suffix(tailBytes), encoding: .utf8) ?? ""
        return String(text.suffix(tailBytes))
    }

    /// Downloads `ApexAgent-unsigned-ipa` (a zip containing Payload/App.app and
    /// the .ipa). The `.ipa` is extracted into the vault.
    func downloadArtifact(owner: String?, repo: String, runID: Int, artifactName: String) async throws -> URL {
        let owner = try await resolveOwner(owner)
        guard let vault = SharedConstants.artifactURL else { throw GitHubError.noVault }

        let (listObject, _) = try await request("repos/\(owner)/\(repo)/actions/runs/\(runID)/artifacts")
        guard let dict = listObject as? [String: Any],
              let artifacts = dict["artifacts"] as? [[String: Any]],
              let artifact = artifacts.first(where: { ($0["name"] as? String) == artifactName })
                ?? artifacts.first(where: { (($0["name"] as? String) ?? "").contains("ipa") }),
              let artifactID = artifact["id"] as? Int else {
            throw GitHubError.artifactMissing
        }

        let url = Self.endpoint("repos/\(owner)/\(repo)/actions/artifacts/\(artifactID)/zip")
        let (data, _) = try await raw(url, accept: "application/vnd.github+json")

        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let target = vault.appendingPathComponent("ApexAgent-run\(runID)-\(stamp).ipa")

        // The artifact zip either *is* the .ipa, or contains it. Detect PK magic
        // then inspect the first file name.
        if let ipaData = Self.firstIPA(inZip: data) {
            try ipaData.write(to: target, options: .atomic)
        } else if data.count > 4, data[0] == 0x50, data[1] == 0x4B {
            try data.write(to: target, options: .atomic)
        } else {
            throw GitHubError.artifactMissing
        }
        return target
    }

    // MARK: - ZIP inspection (no external deps)

    /// Returns the bytes of the first entry whose name ends in `.ipa`.
    private static func firstIPA(inZip data: Data) -> Data? {
        guard data.count > 22, data[0] == 0x50, data[1] == 0x4B else { return nil }
        var cursor = 0

        while cursor + 30 <= data.count {
            guard data[cursor] == 0x50, data[cursor + 1] == 0x4B,
                  data[cursor + 2] == 0x03, data[cursor + 3] == 0x04 else { break }

            func u16(_ offset: Int) -> UInt16 {
                UInt16(data[cursor + offset]) | (UInt16(data[cursor + offset + 1]) << 8)
            }
            func u32(_ offset: Int) -> UInt32 {
                UInt32(data[cursor + offset]) | (UInt32(data[cursor + offset + 1]) << 8)
                | (UInt32(data[cursor + offset + 2]) << 16) | (UInt32(data[cursor + offset + 3]) << 24)
            }

            let method = u16(8)
            let compressedSize = Int(u32(18))
            let nameLength = Int(u16(26))
            let extraLength = Int(u16(28))
            let nameStart = cursor + 30
            guard nameStart + nameLength <= data.count else { return nil }
            let name = String(data: data.subdata(in: nameStart..<(nameStart + nameLength)), encoding: .utf8) ?? ""

            let dataStart = nameStart + nameLength + extraLength
            guard dataStart + compressedSize <= data.count else { return nil }
            let payload = data.subdata(in: dataStart..<(dataStart + compressedSize))

            if name.lowercased().hasSuffix(".ipa") {
                return method == 0 ? payload : Compression.decompress(payload)
            }
            cursor = dataStart + compressedSize
        }
        return nil
    }

    /// Concatenates readable text from the log zip (Actions logs are plain text
    /// entries; deflate only).
    private static func extractLogText(fromZip data: Data) -> String? {
        guard data.count > 22, data[0] == 0x50, data[1] == 0x4B else { return nil }
        var cursor = 0
        var output = ""

        while cursor + 30 <= data.count, output.count < 200_000 {
            guard data[cursor] == 0x50, data[cursor + 1] == 0x4B,
                  data[cursor + 2] == 0x03, data[cursor + 3] == 0x04 else { break }

            func u16(_ offset: Int) -> UInt16 {
                UInt16(data[cursor + offset]) | (UInt16(data[cursor + offset + 1]) << 8)
            }
            func u32(_ offset: Int) -> UInt32 {
                UInt32(data[cursor + offset]) | (UInt32(data[cursor + offset + 1]) << 8)
                | (UInt32(data[cursor + offset + 2]) << 16) | (UInt32(data[cursor + offset + 3]) << 24)
            }

            let method = u16(8)
            let compressedSize = Int(u32(18))
            let nameLength = Int(u16(26))
            let extraLength = Int(u16(28))
            let nameStart = cursor + 30
            guard nameStart + nameLength <= data.count else { break }
            let name = String(data: data.subdata(in: nameStart..<(nameStart + nameLength)), encoding: .utf8) ?? ""

            let dataStart = nameStart + nameLength + extraLength
            guard dataStart + compressedSize <= data.count else { break }
            let payload = data.subdata(in: dataStart..<(dataStart + compressedSize))

            if name.hasSuffix(".txt"), !name.lowercased().contains("summary") {
                let content = method == 0 ? payload : (Compression.decompress(payload) ?? Data())
                if let text = String(data: content.suffix(12_000), encoding: .utf8) {
                    output += "── \(name) ──\n" + text + "\n"
                }
            }
            cursor = dataStart + compressedSize
        }
        return output.isEmpty ? nil : output
    }

    // MARK: - Helpers

    private func resolveOwner(_ owner: String?) async throws -> String {
        if let owner, !owner.isEmpty { return owner }
        return try await authenticatedUser().login
    }

    private static func parseRepo(_ dict: [String: Any]) -> RepoSummary? {
        guard let id = dict["id"] as? Int,
              let fullName = dict["full_name"] as? String,
              let name = dict["name"] as? String,
              let ownerDict = dict["owner"] as? [String: Any],
              let owner = ownerDict["login"] as? String else { return nil }

        let formatter = ISO8601DateFormatter()
        return RepoSummary(
            id: id,
            fullName: fullName,
            name: name,
            owner: owner,
            defaultBranch: dict["default_branch"] as? String ?? "main",
            isPrivate: dict["private"] as? Bool ?? false,
            language: dict["language"] as? String,
            description: dict["description"] as? String,
            stars: dict["stargazers_count"] as? Int ?? 0,
            forks: dict["forks_count"] as? Int ?? 0,
            hasWorkflows: false,
            hasAppProject: false,
            appProjectPath: nil,
            updatedAt: (dict["updated_at"] as? String).flatMap { formatter.date(from: $0) }
        )
    }

    private static func parseConclusion(_ raw: String?) -> WorkflowConclusion? {
        guard let raw else { return nil }
        return WorkflowConclusion(rawValue: raw) ?? .unknown
    }

    private static func summary(run: RunDescriptor, conclusion: WorkflowConclusion?,
                                owner: String, repo: String, ipaURL: URL?) -> String {
        var lines = [
            "WORKFLOW RUN #\(run.id) — \(conclusion?.rawValue.uppercased() ?? run.status)",
            "Repository: \(owner)/\(repo)",
            "Run URL: \(run.htmlURL)"
        ]
        switch conclusion {
        case .success:
            lines.append(ipaURL.map { "IPA downloaded to the Files vault: \($0.lastPathComponent)" }
                         ?? "Build succeeded but the artifact was empty.")
            lines.append("\nSideload with TrollStore (no signing) or AltStore/Sideloadly (free Apple ID, 7-day resign).")
        case .failure:
            lines.append("The build failed. Read the log tail below, fix the Xcode project, and re-run.")
        default:
            lines.append("Build did not complete successfully.")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Errors

enum GitHubError: LocalizedError {
    case missingToken
    case emptyCommit
    case artifactMissing
    case noVault
    case missingParameter(String)
    case unauthorized
    case rateLimited(reset: TimeInterval?)
    case notFound(String)
    case malformed(String)
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .missingToken:
            return "No GitHub token configured. Add a fine-grained PAT with repo + workflow scopes in Settings → Tools."
        case .emptyCommit:
            return "No files were supplied to commit."
        case .artifactMissing:
            return "The workflow finished but no .ipa artifact was found. Ensure build-ipa.yml uploaded \(GitHubIPAService.defaultArtifactName)."
        case .noVault:
            return "Files vault unavailable."
        case .missingParameter(let name):
            return "Missing required parameter “\(name)”."
        case .unauthorized:
            return "GitHub rejected the token (401). Check scopes: Contents, Workflows, Actions, Metadata (read)."
        case .rateLimited(let reset):
            return "GitHub rate limit hit\(reset.map { "; resets in \(Int($0))s" } ?? "")."
        case .notFound(let what):
            return "GitHub could not find \(what). Check the owner/repo name and your token's access."
        case .malformed(let what):
            return "Unexpected GitHub response while reading \(what)."
        case .http(let status, let body):
            return "GitHub HTTP \(status): \(body.prefix(300))"
        }
    }

    var recoveryHint: String? {
        switch self {
        case .missingToken:
            return "Create a fine-grained PAT at github.com/settings/tokens?type=beta with Contents: Read/Write, Actions: Read/Write, Workflows: Read/Write."
        case .unauthorized:
            return "Regenerate the PAT and paste it again in Settings."
        case .artifactMissing:
            return "Call list_workflows to confirm build-ipa.yml is present, then build_ipa again."
        case .notFound:
            return "Use list_repos to see the exact owner/repo strings the token can access."
        default:
            return nil
        }
    }

    static func from(status: Int, body: String) -> GitHubError {
        switch status {
        case 401: return .unauthorized
        case 403:
            if body.lowercased().contains("rate limit") { return .rateLimited(reset: nil) }
            return .http(status, body)
        case 404: return .notFound("the requested resource")
        case 422: return .http(422, body)
        default: return .http(status, body)
        }
    }
}

// MARK: - URL path helper

extension String {
    /// Percent-encodes a repository path while keeping `/` separators, so
    /// `My Folder/file.swift` works in the contents API.
    var addingPercentEncodingForGitHubPath: String {
        addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "#?"))) ?? self
    }
}
