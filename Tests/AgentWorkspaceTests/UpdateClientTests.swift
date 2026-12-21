import AgentWorkspaceUpdate
import Foundation
import Testing
import os

@testable import AgentWorkspace

@Suite(.serialized)
struct UpdateClientTests {
    private let latestURL = "https://api.github.com/repos/perrness/supermega3000/releases/latest"
    private let historyURL = "https://api.github.com/repos/perrness/supermega3000/releases?per_page=1"
    private let archiveURL =
        "https://github.com/perrness/supermega3000/releases/download/v0.2.0/supermega3000-0.2.0-macOS.zip"

    private func fixture(_ handler: @escaping HTTPFixture.Handler) -> UpdateClient {
        HTTPFixture.handler.withLock { $0 = handler }
        return UpdateClient(protocolClasses: [HTTPFixture.self])
    }

    private func metadata(_ variation: String = "") -> String {
        let name = variation == "asset-name" ? "Wrong.zip" : "supermega3000-0.2.0-macOS.zip"
        let state = variation == "asset-state" ? "new" : "uploaded"
        let size = variation == "asset-size" ? UpdateRelease.archiveLimit + 1 : 9
        let tag = variation == "tag" ? "v0.2.0/extra" : "v0.2.0"
        return """
            {"tag_name":"\(tag)","draft":\(variation == "draft"),"prerelease":\(variation == "prerelease"),"body":"New **features**","assets":[
              {"name":"\(name)","size":\(size),"state":"\(state)"},
              {"name":"supermega3000-0.2.0-macOS.zip.sig","size":4,"state":"uploaded"}
            ]}
            """
    }

    @Test func checksOnlyThePublicRepositoryAnonymously() async throws {
        let body = metadata()
        let client = fixture { request in
            #expect(request.url?.absoluteString == latestURL)
            #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
            return .body(200, body, headers: ["Set-Cookie": "session=fixture; Secure; Path=/"])
        }
        let installed = try #require(ReleaseVersion("0.1.0"))
        let latest = try #require(ReleaseVersion("0.2.0"))
        let offer = try await client.latest(after: installed)
        #expect(offer == UpdateOffer(version: latest, notes: "New **features**", archiveSize: 9, signatureSize: 4))
        #expect(try await client.latest(after: latest) == nil)
    }

    @Test(arguments: ["empty", "unavailable", "nonempty", "malformed"])
    func latest404RequiresAnEmptyPublicReleaseHistory(_ history: String) async throws {
        let client = fixture { request in
            if request.url?.absoluteString == latestURL { return .body(404, "") }
            #expect(request.url?.absoluteString == historyURL)
            switch history {
            case "empty": return .body(200, "[]")
            case "unavailable": return .body(404, "")
            case "nonempty": return .body(200, "[{}]")
            default: return .body(200, "{}")
            }
        }
        let installed = try #require(ReleaseVersion("0.1.0"))
        if history == "empty" {
            #expect(try await client.latest(after: installed) == nil)
        } else {
            await #expect(throws: UpdateProblem.request) { try await client.latest(after: installed) }
        }
    }

    @Test(arguments: [401, 403, 429, 500])
    func otherHTTPFailuresDoNotCheckHistory(_ status: Int) async throws {
        let client = fixture { request in
            #expect(request.url?.absoluteString == latestURL)
            return .body(status, #"{"status":"404"}"#)
        }
        let installed = try #require(ReleaseVersion("0.1.0"))
        await #expect(throws: UpdateProblem.request) { try await client.latest(after: installed) }
    }

    @Test(arguments: ["prerelease", "draft", "asset-name", "asset-state", "asset-size", "tag"])
    func rejectsInvalidReleaseMetadata(_ variation: String) async throws {
        let body = metadata(variation)
        let client = fixture { _ in .body(200, body) }
        let installed = try #require(ReleaseVersion("0.1.0"))
        await #expect(throws: UpdateProblem.metadata) { try await client.latest(after: installed) }
    }

    @Test(arguments: [true, false])
    func boundsMetadataWithOrWithoutContentLength(_ declared: Bool) async throws {
        let body = metadata()
        let client = fixture { _ in
            let padding = Data(repeating: 32, count: 512 * 1024)
            let headers = declared ? ["Content-Length": String(padding.count + body.utf8.count)] : [:]
            return .chunks(200, [Data(body.utf8), padding], headers)
        }
        let installed = try #require(ReleaseVersion("0.1.0"))
        await #expect(throws: UpdateProblem.request) { try await client.latest(after: installed) }
    }

    @Test func metadataDoesNotFollowRedirects() async throws {
        let client = fixture { request in
            #expect(request.url?.absoluteString == latestURL)
            return .redirect("https://release-assets.githubusercontent.com/asset")
        }
        let installed = try #require(ReleaseVersion("0.1.0"))
        await #expect(throws: UpdateProblem.request) { try await client.latest(after: installed) }
    }

    @Test(arguments: [
        "https://release-assets.githubusercontent.com/asset?fixture=signed",
        "https://objects.githubusercontent.com/asset",
        "http://release-assets.githubusercontent.com/asset",
        "https://release-assets.githubusercontent.com.evil.example/asset",
        "https://release-assets.githubusercontent.com:8443/asset",
        "https://user:password@release-assets.githubusercontent.com/asset",
        "https://github.com/other/repo/releases/download/v0.2.0/asset",
    ])
    func assetRedirectsRequireGitHubHTTPS(_ target: String) async throws {
        let allowed =
            target == "https://release-assets.githubusercontent.com/asset?fixture=signed"
            || target == "https://objects.githubusercontent.com/asset"
        let client = fixture { request in
            switch request.url?.absoluteString {
            case archiveURL: return .redirect(target)
            case target:
                #expect(allowed)
                return .body(200, "not a ZIP")
            case archiveURL + ".sig":
                #expect(allowed)
                return .body(200, "fake")
            default:
                Issue.record("Unexpected URL")
                return .body(500, "")
            }
        }
        try await assertPrepare(client, failsWith: allowed ? .verification : .download)
    }

    @Test(arguments: ["not a ZI", "not a ZIP!", "not a ZIP"])
    func requiresExactAssetSizesBeforeSignatureVerification(_ body: String) async throws {
        let client = fixture { request in
            if request.url?.absoluteString == archiveURL {
                return .chunks(200, [Data(body.prefix(4).utf8), Data(body.dropFirst(4).utf8)], [:])
            }
            #expect(request.url?.absoluteString == archiveURL + ".sig")
            #expect(body == "not a ZIP")
            return .body(200, "fake")
        }
        let progress = OSAllocatedUnfairLock(initialState: [UpdatePreparationProgress]())
        try await assertPrepare(client, failsWith: body == "not a ZIP" ? .verification : .download) { event in
            progress.withLock { $0.append(event) }
        }
        let events = progress.withLock { $0 }
        let bytes = events.compactMap { event -> Int? in
            guard case let .downloading(received, total) = event else { return nil }
            #expect(total == 13)
            return received
        }
        #expect(bytes == Array(Set(bytes)).sorted())
        if body == "not a ZIP" {
            #expect(bytes.suffix(2).elementsEqual([9, 13]))
            #expect(events.last == .verifying)
        } else {
            #expect(bytes.allSatisfy { $0 < 9 })
            #expect(!events.contains(.verifying))
        }
    }

    @Test func cancellationStopsTheRequest() async throws {
        let started = AsyncStream.makeStream(of: Void.self)
        let stopped = AsyncStream.makeStream(of: Void.self)
        let installed = try #require(ReleaseVersion("0.1.0"))
        let client = fixture { _ in .pending(started.continuation, stopped.continuation) }
        let task = Task { try await client.latest(after: installed) }
        defer { task.cancel() }
        try #require(await receivedEvent(from: started.stream))
        task.cancel()
        try #require(await receivedEvent(from: stopped.stream))
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    private func receivedEvent(from stream: AsyncStream<Void>) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                var events = stream.makeAsyncIterator()
                return await events.next() != nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    private func assertPrepare(
        _ client: UpdateClient, failsWith problem: UpdateProblem,
        progress: @escaping @Sendable (UpdatePreparationProgress) -> Void = { _ in }
    ) async throws {
        let folder = try UpdateBundle.privateDirectory(
            in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: folder) }
        let bundle = folder.appending(path: UpdateRelease.bundleName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
        let version = try #require(ReleaseVersion("0.2.0"))
        let offer = UpdateOffer(version: version, notes: "", archiveSize: 9, signatureSize: 4)
        await #expect(throws: problem) { try await client.prepare(offer, for: bundle, progress: progress) }
    }
}

private final class HTTPFixture: URLProtocol, @unchecked Sendable {
    enum Response {
        case chunks(Int, [Data], [String: String])
        case redirect(String)
        case pending(AsyncStream<Void>.Continuation, AsyncStream<Void>.Continuation)

        static func body(_ status: Int, _ text: String, headers: [String: String] = [:]) -> Self {
            .chunks(status, [Data(text.utf8)], headers)
        }
    }

    typealias Handler = @Sendable (URLRequest) -> Response
    static let handler = OSAllocatedUnfairLock<Handler>(initialState: { _ in .body(500, "") })
    private let stopped = OSAllocatedUnfairLock<AsyncStream<Void>.Continuation?>(initialState: nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Proxy-Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)

        let handler = Self.handler.withLock { $0 }
        switch handler(request) {
        case .chunks(let status, let chunks, let headers):
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
            for chunk in chunks { client.urlProtocol(self, didLoad: chunk) }
            client.urlProtocolDidFinishLoading(self)
        case .redirect(let target):
            let response = HTTPURLResponse(
                url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                headerFields: ["Location": target])!
            var redirect = URLRequest(url: URL(string: target)!)
            redirect.setValue("fixture", forHTTPHeaderField: "Authorization")
            redirect.setValue("secret=fixture", forHTTPHeaderField: "Cookie")
            client.urlProtocol(self, wasRedirectedTo: redirect, redirectResponse: response)
        case .pending(let started, let continuation):
            stopped.withLock { $0 = continuation }
            started.yield()
            started.finish()
        }
    }

    override func stopLoading() {
        stopped.withLock { continuation in
            continuation?.yield()
            continuation?.finish()
            continuation = nil
        }
    }
}
