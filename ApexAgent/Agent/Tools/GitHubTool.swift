//
//  GitHubTool.swift
//  ApexAgent
//
//  `github_ipa_factory` — the agent's hands on GitHub and the unsigned `.ipa`
//  build pipeline. Destructive operations (pushing to the default branch,
//  deleting repos, cancelling runs) are gated.
//

import Foundation

struct GitHubTool: AgentTool {

    let name = "github_ipa_factory"
    let risk: ToolRisk = .write
    /// GitHub operations are ordered by nature (create → commit → dispatch).
    let isConcurrencySafe = false

    private let service: GitHubIPAService
    private let settings: AppSettings

    init(service: GitHubIPAService, settings: AppSettings) {
        self.service = service
        self.settings = settings
    }

    let description = """
    Full GitHub automation with a Personal Access Token: inspect repos, read code, create repos, \
    create branches, commit many files atomically, open PRs, trigger workflows, and build a \
    sideloadable unsigned `.ipa` via a macOS runner.

    Actions:
    • list_repos · inspect_repo · read_file · list_tree
    • create_repo · create_branch · commit_files (multi-file, atomic) · open_pr
    • install_ipa_workflow (injects .github/workflows/build-ipa.yml for an unsigned build)
    • build_ipa (dispatches the workflow, polls it, downloads the artifact into the vault)
    • workflow_status · download_artifact · list_workflows

    Always call `inspect_repo` before committing to an existing repo. Never force-push. \
    Pushing to the default branch requires user approval.
    """

    let parametersJSON = """
    {
      "type": "object",
      "properties": {
        "action": {"type": "string", "enum": ["list_repos", "inspect_repo", "read_file", "list_tree", "create_repo", "create_branch", "commit_files", "open_pr", "install_ipa_workflow", "build_ipa", "workflow_status", "download_artifact", "list_workflows"]},
        "owner": {"type": "string", "description": "Repo owner. Defaults to the authenticated user."},
        "repo": {"type": "string"},
        "path": {"type": "string", "description": "File or directory path within the repo."},
        "ref": {"type": "string", "description": "Branch, tag, or SHA. Defaults to the default branch."},
        "branch": {"type": "string", "description": "Branch to create or commit to."},
        "from_branch": {"type": "string", "description": "Base branch for create_branch / open_pr."},
        "title": {"type": "string"},
        "body": {"type": "string"},
        "message": {"type": "string", "description": "Commit message."},
        "private": {"type": "boolean", "description": "Create the repo as private. Default true."},
        "description": {"type": "string"},
        "files": {"type": "array", "items": {"type": "object", "properties": {"path": {"type": "string"}, "content": {"type": "string"}}, "required": ["path", "content"]}, "description": "Files to write in commit_files."},
        "workflow_file": {"type": "string", "description": "Workflow file name for dispatches. Default build-ipa.yml."},
        "scheme": {"type": "string", "description": "Xcode scheme to build. Defaults to the repo's first scheme."},
        "run_id": {"type": "integer", "description": "Workflow run id for status / artifact download."},
        "artifact_name": {"type": "string", "description": "Artifact name to download. Default ApexAgent-unsigned-ipa."},
        "wait": {"type": "boolean", "description": "Wait for the build to finish (default true, up to ~25 min)."}
      },
      "required": ["action"]
    }
    """

    // MARK: - Approval

    func approvalRequest(for call: ToolCall) -> ApprovalRequest? {
        let action = ToolArgs.string(call, "action") ?? ""
        let owner = ToolArgs.string(call, "owner") ?? "(authenticated user)"
        let repo = ToolArgs.string(call, "repo") ?? ""
        let target = "\(owner)/\(repo)"

        switch action {
        case "create_repo":
            return ApprovalRequest(
                toolName: name,
                title: "Create a GitHub repository",
                summary: "Creates \(owner)/\(repo) on GitHub.",
                details: """
                Repository: \(target)
                Visibility: \(ToolArgs.bool(call, "private", default: true) ? "private" : "PUBLIC")
                Description: \(ToolArgs.string(call, "description") ?? "—")
                """,
                risk: .external,
                target: target
            )

        case "commit_files":
            let branch = ToolArgs.string(call, "branch") ?? "default"
            let fileCount = ToolArgs.objectArray(call, "files").count
            let isDefault = ["main", "master"].contains(branch)
            return ApprovalRequest(
                toolName: name,
                title: isDefault ? "Commit to the default branch" : "Commit \(fileCount) file(s)",
                summary: "Writes \(fileCount) file(s) to \(target)@\(branch).",
                details: """
                Repository: \(target)
                Branch: \(branch)\(isDefault ? "  ⚠️ default branch" : "")
                Message: \(ToolArgs.string(call, "message") ?? "(none)")
                Files:
                \(ToolArgs.objectArray(call, "files").compactMap { $0["path"] as? String }.map { "• \($0)" }.joined(separator: "\n"))
                """,
                risk: isDefault ? .destructive : .external,
                target: target
            )

        case "build_ipa":
            return ApprovalRequest(
                toolName: name,
                title: "Run the .ipa build",
                summary: "Dispatches a macOS GitHub Actions run (consumes Actions minutes).",
                details: """
                Repository: \(target)
                Workflow: \(ToolArgs.string(call, "workflow_file") ?? "build-ipa.yml")
                Scheme: \(ToolArgs.string(call, "scheme") ?? "auto")
                """,
                risk: .external,
                target: target,
                estimatedUSD: nil
            )

        case "create_branch":
            return nil   // additive and reversible

        default:
            return nil
        }
    }

    // MARK: - Execute

    func execute(call: ToolCall, context: ToolContext) async -> ToolResult {
        let action = ToolArgs.string(call, "action") ?? ""
        let owner = ToolArgs.string(call, "owner")
        let repo = ToolArgs.string(call, "repo")
        let path = ToolArgs.string(call, "path")
        let ref = ToolArgs.string(call, "ref")
        let branch = ToolArgs.string(call, "branch")
        let title = ToolArgs.string(call, "title")
        let body = ToolArgs.string(call, "body")
        let message = ToolArgs.string(call, "message") ?? "ApexAgent: update"
        let files = ToolArgs.objectArray(call, "files")

        context.progress("GitHub: \(action)")

        do {
            switch action {
            case "list_repos":
                let repos = try await service.listRepositories()
                guard !repos.isEmpty else { return ToolResult(content: "No repositories visible to this token.", displaySummary: "0 repos") }
                let lines = repos.prefix(60).map { repo in
                    "• \(repo.fullName) — \(repo.isPrivate ? "private" : "public") · \(repo.defaultBranch) · \(repo.language ?? "—")\(repo.description.map { " — \($0)" } ?? "")"
                }
                return ToolResult(content: "Repositories (\(repos.count)):\n" + lines.joined(separator: "\n"),
                                  displaySummary: "\(repos.count) repositories")

            case "inspect_repo":
                let info = try await service.inspectRepository(owner: owner, repo: try require(repo, "repo"))
                let tree = try await service.listTree(owner: owner, repo: info.name, ref: ref ?? info.defaultBranch, maxEntries: 120)
                var text = """
                REPO: \(info.fullName)
                Default branch: \(info.defaultBranch)
                Visibility: \(info.isPrivate ? "private" : "public")
                Language: \(info.language ?? "—")
                Stars: \(info.stars) · Forks: \(info.forks)
                Description: \(info.description ?? "—")
                Workflows: \(info.hasWorkflows ? "present" : "none")

                Tree:
                \(tree.joined(separator: "\n"))
                """
                if info.hasAppProject {
                    text += "\n\nXcode project detected: \(info.appProjectPath ?? "yes")"
                }
                return ToolResult(content: text, displaySummary: info.fullName)

            case "read_file":
                guard let path else { return .failure("Missing path") }
                let content = try await service.readFile(owner: owner, repo: try require(repo, "repo"), path: path, ref: ref)
                return ToolResult(content: "FILE: \(path)\n\n\(String(content.prefix(60_000)))",
                                  displaySummary: path)

            case "list_tree":
                let tree = try await service.listTree(owner: owner, repo: try require(repo, "repo"),
                                                     ref: ref, path: path, maxEntries: 300)
                return ToolResult(content: tree.joined(separator: "\n"), displaySummary: "\(tree.count) entries")

            case "create_repo":
                let name = try require(repo, "repo")
                let created = try await service.createRepository(
                    name: name,
                    description: ToolArgs.string(call, "description") ?? "Built with ApexAgent",
                    isPrivate: ToolArgs.bool(call, "private", default: true)
                )
                return ToolResult(content: "Created \(created.fullName) (\(created.isPrivate ? "private" : "public")). Default branch: \(created.defaultBranch).",
                                  displaySummary: "Created \(created.fullName)")

            case "create_branch":
                let newBranch = try require(branch, "branch")
                let info = try? await service.inspectRepository(owner: owner, repo: try require(repo, "repo"))
                let base = ToolArgs.string(call, "from_branch") ?? info?.defaultBranch ?? "main"
                let sha = try await service.createBranch(owner: owner, repo: try require(repo, "repo"),
                                                         branch: newBranch, from: base)
                return ToolResult(content: "Branch \(newBranch) created at \(sha.prefix(10)) from \(base).",
                                  displaySummary: "Branch \(newBranch)")

            case "commit_files":
                guard !files.isEmpty else { return .failure("No files to commit") }
                let payload = files.compactMap { item -> (String, String)? in
                    guard let path = item["path"] as? String, let content = item["content"] as? String else { return nil }
                    return (path, content)
                }
                let targetBranch = try require(branch, "branch")
                let result = try await service.commitFiles(
                    owner: owner,
                    repo: try require(repo, "repo"),
                    branch: targetBranch,
                    message: message,
                    files: payload
                )
                return ToolResult(
                    content: "Committed \(payload.count) file(s) to \(targetBranch) as \(result.sha.prefix(10)).\n\(result.htmlURL)",
                    displaySummary: "\(payload.count) files → \(targetBranch)"
                )

            case "open_pr":
                let pr = try await service.openPullRequest(
                    owner: owner,
                    repo: try require(repo, "repo"),
                    head: try require(branch, "branch"),
                    base: ToolArgs.string(call, "from_branch") ?? "main",
                    title: title ?? "ApexAgent changes",
                    body: body ?? "Generated by ApexAgent."
                )
                return ToolResult(content: "PR #\(pr.number) opened: \(pr.htmlURL)", displaySummary: "PR #\(pr.number)")

            case "install_ipa_workflow":
                let target = try await service.installIPAWorkflow(
                    owner: owner,
                    repo: try require(repo, "repo"),
                    branch: branch
                )
                return ToolResult(
                    content: "Installed `.github/workflows/build-ipa.yml` on \(target.branch) (commit \(target.sha.prefix(10))).\nRun `build_ipa` to produce an unsigned .ipa artifact.",
                    displaySummary: "IPA workflow installed"
                )

            case "build_ipa":
                context.progress("Dispatching .ipa build…")
                let build = try await service.buildIPA(
                    owner: owner,
                    repo: try require(repo, "repo"),
                    branch: branch,
                    workflowFile: ToolArgs.string(call, "workflow_file") ?? "build-ipa.yml",
                    scheme: ToolArgs.string(call, "scheme"),
                    progress: { message in context.progress(message) },
                    shouldWait: ToolArgs.bool(call, "wait", default: true)
                )
                context.emit(LiveUpdate(kind: .terminal(text: build.logTail, stream: .stdout)))

                var artifacts: [ToolArtifact] = []
                if let ipa = build.ipaURL {
                    artifacts = [ToolArtifact(
                        fileName: ipa.lastPathComponent,
                        mimeType: "application/octet-stream",
                        localURL: ipa,
                        byteCount: (try? FileManager.default.attributesOfItem(atPath: ipa.path)[.size] as? Int64).flatMap { $0 } ?? 0,
                        kind: .ipa
                    )]
                }
                return ToolResult(
                    content: build.summary,
                    isError: build.conclusion == GitHubIPAService.WorkflowConclusion.failure,
                    artifacts: artifacts,
                    displaySummary: "Build \(build.conclusion?.rawValue ?? build.status)"
                )

            case "workflow_status":
                let runID = ToolArgs.int(call, "run_id", default: 0)
                let status = try await service.workflowStatus(owner: owner, repo: try require(repo, "repo"), runID: runID)
                // RunDescriptor.conclusion is a raw GitHub string, not the enum.
                return ToolResult(content: status.description,
                                  displaySummary: status.conclusion ?? status.status)

            case "download_artifact":
                let runID = ToolArgs.int(call, "run_id", default: 0)
                let file = try await service.downloadArtifact(
                    owner: owner,
                    repo: try require(repo, "repo"),
                    runID: runID,
                    artifactName: ToolArgs.string(call, "artifact_name") ?? GitHubIPAService.defaultArtifactName
                )
                let artifact = ToolArtifact(
                    fileName: file.lastPathComponent,
                    mimeType: "application/octet-stream",
                    localURL: file,
                    byteCount: (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64).flatMap { $0 } ?? 0,
                    kind: file.pathExtension == "ipa" ? .ipa : .zip
                )
                return ToolResult(content: "Downloaded \(file.lastPathComponent) into the Files vault.", artifacts: [artifact], displaySummary: "Artifact downloaded")

            case "list_workflows":
                let workflows = try await service.listWorkflows(owner: owner, repo: try require(repo, "repo"))
                let lines = workflows.map { "• \($0.name) — \($0.path) (\($0.state))" }
                return ToolResult(content: lines.isEmpty ? "No workflows." : lines.joined(separator: "\n"),
                                  displaySummary: "\(workflows.count) workflows")

            default:
                return .failure("Unknown action “\(action)”",
                                hint: "Use one of: list_repos, inspect_repo, read_file, list_tree, create_repo, create_branch, commit_files, open_pr, install_ipa_workflow, build_ipa, workflow_status, download_artifact, list_workflows.")
            }
        } catch let error as GitHubError {
            return .failure(error.localizedDescription, hint: error.recoveryHint)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    private func require(_ value: String?, _ name: String) throws -> String {
        guard let value, !value.isEmpty else {
            throw GitHubError.missingParameter(name)
        }
        return value
    }
}
