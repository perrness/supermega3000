import AgentWorkspaceUpdate
import Foundation

struct UpdateOffer: Equatable, Sendable {
    let version: ReleaseVersion
    let notes: String
    let archiveSize: Int
    let signatureSize: Int
}

enum UpdateProblem: LocalizedError {
    case missingTool, request, metadata, download, verification, destination, restart

    var errorDescription: String? {
        switch self {
        case .missingTool: "Install the GitHub CLI (gh), then sign in to github.com with an account that can access the private Agent Workspace repository."
        case .request: "Couldn’t check GitHub. Check your connection and run gh auth status --hostname github.com in Terminal."
        case .metadata: "GitHub returned an invalid Agent Workspace release. Try checking again later."
        case .download: "Couldn’t download the update. Check your connection and your GitHub CLI login, then retry."
        case .verification: "The update could not be verified. Check again later or contact the release maintainer."
        case .destination: "Move Agent Workspace.app to a writable Applications folder, then reopen it and retry."
        case .restart: "Agent Workspace couldn’t finish the restart. Try installing again from the app menu."
        }
    }
}

struct UpdateClient: Sendable {
    static let repository = "github.com/perrness/supermega3000"
    var environment = ProcessInfo.processInfo.environment

    private struct Metadata: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int
            let state: String
        }

        let tag_name: String
        let body: String?
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    private struct APIError: Decodable {
        let status: String
    }

    @concurrent
    func latest(after installed: ReleaseVersion) async throws -> UpdateOffer? {
        let result = try command(["api", "--hostname", "github.com", "repos/perrness/supermega3000/releases/latest"],
            timeout: 20, limit: 512 * 1024, problem: .request)
        if result.status != 0 {
            // A private repository with no release and an inaccessible repository both return 404.
            guard (try? JSONDecoder().decode(APIError.self, from: result.stdout))?.status == "404" else {
                throw UpdateProblem.request
            }
            let history = try command(["api", "--hostname", "github.com", "repos/perrness/supermega3000/releases?per_page=1"],
                timeout: 20, limit: 512 * 1024, problem: .request)
            guard history.status == 0, let releases = try? JSONSerialization.jsonObject(with: history.stdout) as? [Any],
                releases.isEmpty
            else { throw UpdateProblem.request }
            return nil
        }
        guard let metadata = try? JSONDecoder().decode(Metadata.self, from: result.stdout), !metadata.draft, !metadata.prerelease,
            let version = ReleaseVersion(tag: metadata.tag_name),
            metadata.assets.count == 2, metadata.assets.allSatisfy({ $0.state == "uploaded" }),
            let archive = metadata.assets.first(where: { $0.name == version.archiveName }),
            let signature = metadata.assets.first(where: { $0.name == version.signatureName }),
            (1...UpdateRelease.archiveLimit).contains(archive.size),
            (1...UpdateRelease.signatureLimit).contains(signature.size)
        else { throw UpdateProblem.metadata }
        guard version > installed else { return nil }
        return UpdateOffer(version: version, notes: metadata.body ?? "", archiveSize: archive.size,
            signatureSize: signature.size)
    }

    @concurrent
    func prepare(_ offer: UpdateOffer, for bundle: URL) async throws -> PreparedUpdate {
        guard let destination = try? UpdateBundle.destination(bundle) else { throw UpdateProblem.destination }
        let archive = try download(offer.version.archiveName, version: offer.version, size: offer.archiveSize)
        let signature = try download(offer.version.signatureName, version: offer.version, size: offer.signatureSize)
        guard let stage = try? UpdateBundle.privateDirectory(in: FileManager.default.temporaryDirectory,
            prefix: UpdateBundle.downloadPrefix)
        else { throw UpdateProblem.destination }
        do {
            try UpdateRelease.verify(archive: archive, signature: signature)
            let zip = stage.appending(path: offer.version.archiveName)
            try archive.write(to: zip, options: [.atomic])
            try signature.write(to: stage.appending(path: offer.version.signatureName), options: [.atomic])
            let extracted = stage.appending(path: "verification", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: false)
            let app = try UpdateBundle.extract(zip, into: extracted)
            guard try UpdateBundle.version(at: app) == offer.version else { throw UpdateVerificationError.bundle }
            try UpdateBundle.verifyCode(at: app)
            try FileManager.default.removeItem(at: extracted)
            try Task.checkCancellation()
            return PreparedUpdate(directory: stage, identity: destination, version: offer.version)
        } catch {
            try? FileManager.default.removeItem(at: stage)
            throw UpdateProblem.verification
        }
    }

    private func download(_ name: String, version: ReleaseVersion, size: Int) throws -> Data {
        // Stream via the bounded command runner so an invalid asset cannot fill the disk.
        let result = try command(["release", "download", version.tag, "--repo", Self.repository,
            "--pattern", name, "--output", "-"], timeout: 180, limit: size, problem: .download)
        guard result.status == 0, result.stdout.count == size else { throw UpdateProblem.download }
        return result.stdout
    }

    private func command(
        _ arguments: [String], timeout: TimeInterval, limit: Int, problem: UpdateProblem
    ) throws -> CommandOutput {
        let path = (environment["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"
        guard let executable = TerminalLaunch.find("gh", in: path) else { throw UpdateProblem.missingTool }
        var env = environment.filter { ["HOME", "TMPDIR", "GH_CONFIG_DIR"].contains($0.key) }
        env["PATH"] = path
        env["GH_HOST"] = "github.com"
        env["GH_PROMPT_DISABLED"] = "1"
        env["GH_NO_UPDATE_NOTIFIER"] = "1"
        env["GH_NO_EXTENSION_UPDATE_NOTIFIER"] = "1"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.arguments = arguments
        process.environment = env
        try Task.checkCancellation()
        guard let result = try? CommandOutput(process, timeout: timeout, limit: limit) else { throw problem }
        try Task.checkCancellation()
        return result
    }
}

struct PreparedUpdate: Sendable {
    let directory: URL
    let identity: UpdateBundle.Identity
    let version: ReleaseVersion

    func discard() {
        try? FileManager.default.removeItem(at: directory)
    }

    func handOff(from bundle: URL, installed: ReleaseVersion) throws {
        guard version > installed, try UpdateBundle.destination(bundle) == identity,
            try UpdateBundle.version(at: bundle) == installed
        else { throw UpdateProblem.destination }
        let process = Process()
        process.executableURL = bundle.appending(path: "Contents/MacOS/\(UpdateRelease.installerName)")
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.arguments = [
            String(getpid()), installed.description, version.description, String(identity.device), String(identity.inode),
            directory.path,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}
