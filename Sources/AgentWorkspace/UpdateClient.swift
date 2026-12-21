import AgentWorkspaceUpdate
import Foundation

struct UpdateOffer: Equatable, Sendable {
    let version: ReleaseVersion
    let notes: String
    let archiveSize: Int
    let signatureSize: Int

    var downloadSize: Int { archiveSize + signatureSize }
}

enum UpdatePreparationProgress: Equatable, Sendable {
    case downloading(received: Int, total: Int)
    case verifying
    case preparing

    func canAdvance(to next: Self) -> Bool {
        switch (self, next) {
        case let (.downloading(received, total), .downloading(nextReceived, nextTotal)):
            nextReceived > received && nextReceived <= total && nextTotal == total
        case (.downloading, .verifying), (.downloading, .preparing), (.verifying, .preparing):
            true
        default:
            false
        }
    }
}

enum UpdateProblem: LocalizedError {
    case request, metadata, download, verification, destination, restart

    var errorDescription: String? {
        switch self {
        case .request: "Couldn’t check GitHub. Check your connection and try again."
        case .metadata: "GitHub returned an invalid supermega3000 release. Try checking again later."
        case .download: "Couldn’t download the update. Check your connection and try again."
        case .verification: "The update could not be verified. Check again later or contact the release maintainer."
        case .destination: "Move supermega3000.app to a writable Applications folder, then reopen it and retry."
        case .restart: "supermega3000 couldn’t finish the restart. Try installing again from the app menu."
        }
    }
}

struct UpdateClient: Sendable {
    private static let releasesAPI = "https://api.github.com/repos/perrness/supermega3000/releases"
    private static let downloads = URL(string: "https://github.com/perrness/supermega3000/releases/download")!
    private static let metadataLimit = 512 * 1024

    private let protocolClasses: [AnyClass]?

    init(protocolClasses: [AnyClass]? = nil) {
        self.protocolClasses = protocolClasses
    }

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

    @concurrent
    func latest(after installed: ReleaseVersion) async throws -> UpdateOffer? {
        let result = try await metadata(at: URL(string: "\(Self.releasesAPI)/latest")!)
        if result.status == 404 {
            let history = try await metadata(at: URL(string: "\(Self.releasesAPI)?per_page=1")!)
            guard history.status == 200, let releases = try? JSONSerialization.jsonObject(with: history.body) as? [Any],
                releases.isEmpty
            else { throw UpdateProblem.request }
            return nil
        }
        guard result.status == 200 else { throw UpdateProblem.request }
        guard let metadata = try? JSONDecoder().decode(Metadata.self, from: result.body), !metadata.draft,
            !metadata.prerelease,
            let version = ReleaseVersion(tag: metadata.tag_name),
            metadata.assets.count == 2, metadata.assets.allSatisfy({ $0.state == "uploaded" }),
            let archive = metadata.assets.first(where: { $0.name == version.archiveName }),
            let signature = metadata.assets.first(where: { $0.name == version.signatureName }),
            (1...UpdateRelease.archiveLimit).contains(archive.size),
            (1...UpdateRelease.signatureLimit).contains(signature.size)
        else { throw UpdateProblem.metadata }
        guard version > installed else { return nil }
        return UpdateOffer(
            version: version, notes: metadata.body ?? "", archiveSize: archive.size,
            signatureSize: signature.size)
    }

    @concurrent
    func prepare(
        _ offer: UpdateOffer, for bundle: URL,
        progress: @escaping @Sendable (UpdatePreparationProgress) -> Void = { _ in }
    ) async throws -> PreparedUpdate {
        guard let destination = try? UpdateBundle.destination(bundle) else { throw UpdateProblem.destination }
        guard (1...UpdateRelease.archiveLimit).contains(offer.archiveSize),
            (1...UpdateRelease.signatureLimit).contains(offer.signatureSize)
        else { throw UpdateProblem.download }
        let total = offer.downloadSize
        let archive = try await download(offer.version.archiveName, version: offer.version, size: offer.archiveSize) {
            progress(.downloading(received: $0, total: total))
        }
        let signature = try await download(
            offer.version.signatureName, version: offer.version, size: offer.signatureSize
        ) {
            progress(.downloading(received: offer.archiveSize + $0, total: total))
        }
        try Task.checkCancellation()
        progress(.verifying)
        guard
            let stage = try? UpdateBundle.privateDirectory(
                in: FileManager.default.temporaryDirectory,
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
            progress(.preparing)
            try FileManager.default.removeItem(at: extracted)
            try Task.checkCancellation()
            return PreparedUpdate(directory: stage, identity: destination, version: offer.version)
        } catch {
            try? FileManager.default.removeItem(at: stage)
            try Task.checkCancellation()
            throw UpdateProblem.verification
        }
    }

    private func metadata(at url: URL) async throws -> UpdateTransfer.Response {
        try await fetch(url, timeout: 20, limit: Self.metadataLimit, problem: .request)
    }

    private func download(
        _ name: String, version: ReleaseVersion, size: Int, progress: @escaping @Sendable (Int) -> Void
    ) async throws -> Data {
        let url = Self.downloads.appending(path: version.tag).appending(path: name)
        let result = try await fetch(url, timeout: 180, limit: size, problem: .download, progress: progress)
        guard result.status == 200, result.body.count == size else { throw UpdateProblem.download }
        return result.body
    }

    private func fetch(
        _ url: URL, timeout: TimeInterval, limit: Int, problem: UpdateProblem,
        progress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> UpdateTransfer.Response {
        try Task.checkCancellation()
        let transfer = UpdateTransfer(limit: limit, problem: problem, progress: progress)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        session.dataTask(with: transfer.request(to: url)).resume()
        do {
            var responses = transfer.responses.makeAsyncIterator()
            let response = try await responses.next()
            try Task.checkCancellation()
            guard let response else { throw problem }
            return response
        } catch {
            try Task.checkCancellation()
            throw problem
        }
    }
}

// URLSession supplies a serial delegate queue. Only its callbacks mutate the response state.
private final class UpdateTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Response: Sendable {
        let status: Int
        let body: Data
    }

    let responses: AsyncThrowingStream<Response, Error>
    private let completion: AsyncThrowingStream<Response, Error>.Continuation
    private let limit: Int
    private let problem: UpdateProblem
    private let progress: (@Sendable (Int) -> Void)?
    private var status: Int?
    private var body = Data()
    private var lastProgress: ContinuousClock.Instant?
    private var exceededLimit = false

    init(limit: Int, problem: UpdateProblem, progress: (@Sendable (Int) -> Void)?) {
        (responses, completion) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(1))
        self.limit = limit
        self.problem = problem
        self.progress = progress
    }

    func request(to url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue(
            problem == .request ? "application/vnd.github+json" : "application/octet-stream",
            forHTTPHeaderField: "Accept")
        return request
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard problem == .download, let url = newRequest.url, Self.isReleaseAssetURL(url) else {
            completion.finish(throwing: problem)
            completionHandler(nil)
            return
        }
        completionHandler(request(to: url))
    }

    static func isReleaseAssetURL(_ url: URL) -> Bool {
        url.scheme == "https" && (url.port == nil || url.port == 443)
            && url.user == nil && url.password == nil
            && (url.host == "release-assets.githubusercontent.com" || url.host == "objects.githubusercontent.com")
    }

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        respond(to: challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        respond(to: challenge, completionHandler: completionHandler)
    }

    private func respond(
        to challenge: URLAuthenticationChallenge,
        completionHandler: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let isServerTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(isServerTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let response = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        if response.statusCode != 200 {
            completion.yield(Response(status: response.statusCode, body: Data()))
            completion.finish()
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= limit else {
            completionHandler(.cancel)
            return
        }
        status = response.statusCode
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard status != nil, !exceededLimit, !data.isEmpty else { return }
        guard data.count <= limit - body.count else {
            exceededLimit = true
            completion.finish(throwing: problem)
            dataTask.cancel()
            return
        }
        body.append(data)
        guard let progress else { return }
        let now = ContinuousClock.now
        if let lastProgress, body.count < limit, lastProgress.duration(to: now) < .milliseconds(100) { return }
        lastProgress = now
        progress(body.count)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard error == nil, !exceededLimit, let status else {
            completion.finish(throwing: problem)
            return
        }
        completion.yield(Response(status: status, body: body))
        completion.finish()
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
            String(getpid()), installed.description, version.description, String(identity.device),
            String(identity.inode),
            directory.path,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}
