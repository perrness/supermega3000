import AgentWorkspaceUpdate
import Foundation
import Testing

@testable import AgentWorkspace

struct UpdateClientTests {
    private func fixture(body: String, in folder: URL) throws -> UpdateClient {
        let gh = folder.appending(path: "gh")
        let script = """
            #!/bin/sh
            test "${GH_HOST}" = github.com && test "${GH_PROMPT_DISABLED}" = 1 || exit 11
            test -z "${GH_TOKEN+set}${GITHUB_TOKEN+set}${GH_REPO+set}" || exit 12
            test "$PWD" = / || exit 13
            \(body)
            """
        try Data(script.utf8).write(to: gh)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: gh.path)
        return UpdateClient(environment: [
            "PATH": folder.path + ":/usr/bin:/bin", "GH_TOKEN": "fixture", "GITHUB_TOKEN": "fixture",
            "GH_HOST": "other.example", "GH_REPO": "other/repo",
        ])
    }

    @Test func checksOnlyThePrivateRepositoryThroughStoredLogin() async throws {
        let directory = try UpdateBundle.privateDirectory(in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = try fixture(body: """
            test "$*" = 'api --hostname github.com repos/perrness/supermega3000/releases/latest' || exit 14
            cat <<'JSON'
            {"tag_name":"v0.2.0","draft":false,"prerelease":false,"body":"New **features**", "assets":[
              {"name":"AgentWorkspace-0.2.0-macOS.zip","size":16,"state":"uploaded"},
              {"name":"AgentWorkspace-0.2.0-macOS.zip.sig","size":88,"state":"uploaded"}
            ]}
            JSON
            """, in: directory)
        let installed = try #require(ReleaseVersion("0.1.0"))
        let latest = try #require(ReleaseVersion("0.2.0"))
        let offer = try await client.latest(after: installed)
        #expect(offer == UpdateOffer(version: latest, notes: "New **features**", archiveSize: 16, signatureSize: 88))
        #expect(try await client.latest(after: latest) == nil)
    }

    @Test(arguments: [true, false])
    func distinguishesEmptyReleaseHistoryFromAnInaccessibleRepository(_ accessible: Bool) async throws {
        let directory = try UpdateBundle.privateDirectory(in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let historyResponse = accessible ? "printf '[]'" : ##"printf '{"status":"404"}'; exit 1"##
        let client = try fixture(body: """
            case "$*" in
              'api --hostname github.com repos/perrness/supermega3000/releases/latest')
                printf '{"status":"404"}'
                exit 1;;
              'api --hostname github.com repos/perrness/supermega3000/releases?per_page=1')
                \(historyResponse);;
              *) exit 17;;
            esac
            """, in: directory)
        let installed = try #require(ReleaseVersion("0.0.1"))
        if accessible {
            #expect(try await client.latest(after: installed) == nil)
        } else {
            await #expect(throws: UpdateProblem.request) { try await client.latest(after: installed) }
        }
    }

    @Test(arguments: ["prerelease", "draft", "asset-name", "asset-state", "asset-size"])
    func rejectsInvalidReleaseMetadata(_ variation: String) async throws {
        let directory = try UpdateBundle.privateDirectory(in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = variation == "asset-name" ? "Wrong.zip" : "AgentWorkspace-0.2.0-macOS.zip"
        let state = variation == "asset-state" ? "new" : "uploaded"
        let size = variation == "asset-size" ? UpdateRelease.archiveLimit + 1 : 16
        let client = try fixture(body: """
            cat <<'JSON'
            {"tag_name":"v0.2.0","draft":\(variation == "draft"),"prerelease":\(variation == "prerelease"),"assets":[
              {"name":"\(name)","size":\(size),"state":"\(state)"},
              {"name":"AgentWorkspace-0.2.0-macOS.zip.sig","size":88,"state":"uploaded"}
            ]}
            JSON
            """, in: directory)
        let installed = try #require(ReleaseVersion("0.1.0"))
        await #expect(throws: UpdateProblem.metadata) { try await client.latest(after: installed) }
    }

    @Test func verifiesExactDownloadsBeforeExtraction() async throws {
        let directory = try UpdateBundle.privateDirectory(in: FileManager.default.temporaryDirectory, prefix: "update-test")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundle = directory.appending(path: UpdateRelease.bundleName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
        let client = try fixture(body: """
            case "$*" in
              'release download v0.2.0 --repo github.com/perrness/supermega3000 --pattern AgentWorkspace-0.2.0-macOS.zip --output -')
                printf 'not a ZIP';;
              'release download v0.2.0 --repo github.com/perrness/supermega3000 --pattern AgentWorkspace-0.2.0-macOS.zip.sig --output -')
                printf 'fake';;
              *) exit 19;;
            esac
            """, in: directory)
        let version = try #require(ReleaseVersion("0.2.0"))
        let validSizes = UpdateOffer(version: version, notes: "", archiveSize: 9, signatureSize: 4)
        await #expect(throws: UpdateProblem.verification) { try await client.prepare(validSizes, for: bundle) }
        let tooSmall = UpdateOffer(version: version, notes: "", archiveSize: 8, signatureSize: 4)
        await #expect(throws: UpdateProblem.download) { try await client.prepare(tooSmall, for: bundle) }
    }
}
