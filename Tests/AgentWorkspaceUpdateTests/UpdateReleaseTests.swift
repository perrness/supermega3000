import AgentWorkspaceUpdate
import CryptoKit
import Foundation
import Testing

@Test func releaseVersionUsesStrictNumericTriples() throws {
    let early = try #require(ReleaseVersion(tag: "v0.9.10"))
    let later = try #require(ReleaseVersion(tag: "v0.10.0"))
    #expect(early < later)
    #expect(later.archiveName == "supermega3000-0.10.0-macOS.zip")
    for tag in [
        "0.1.0", "v0.1", "v00.1.0", "v0.1.0-beta", "v0.1.0\n", "v0.+1.0", "v0.١.0", "v18446744073709551616.1.0",
    ] {
        #expect(ReleaseVersion(tag: tag) == nil)
    }
}

@Test func onlyReleaseBundlesWithMatchingVersionsAreEligible() {
    var info: [String: Any] = [
        "CFBundleIdentifier": UpdateRelease.identifier,
        "CFBundlePackageType": "APPL",
        "CFBundleExecutable": UpdateRelease.executableName,
        "CFBundleVersion": "0.1.0",
        "CFBundleShortVersionString": "0.1.0",
    ]
    #expect(UpdateRelease.version(in: info) == nil)
    info[UpdateRelease.marker] = 1
    #expect(UpdateRelease.version(in: info) == nil)
    info[UpdateRelease.marker] = true
    #expect(UpdateRelease.version(in: info) == ReleaseVersion("0.1.0"))
    info["CFBundleVersion"] = "0.1.1"
    #expect(UpdateRelease.version(in: info) == nil)
}

@Test func detachedSignatureAuthenticatesExactArchiveBytes() throws {
    let key = Curve25519.Signing.PrivateKey()
    let bytes = Data("fixture zip bytes".utf8)
    let signature = try key.signature(for: bytes).base64EncodedData()
    try UpdateRelease.verify(archive: bytes, signature: signature, publicKey: key.publicKey.rawRepresentation)
    #expect(throws: UpdateVerificationError.self) {
        try UpdateRelease.verify(
            archive: bytes + Data([0]), signature: signature, publicKey: key.publicKey.rawRepresentation)
    }
    #expect(throws: UpdateVerificationError.self) {
        try UpdateRelease.verify(archive: bytes, signature: signature)
    }
    #expect(throws: UpdateVerificationError.self) {
        try UpdateRelease.verify(
            archive: bytes, signature: Data("broken".utf8), publicKey: key.publicKey.rawRepresentation)
    }
}

@Test func verifiedArchivesStageOnTheDestinationVolumeAndExchangeWithoutLosingEitherBundle() throws {
    let root = try UpdateBundle.privateDirectory(in: FileManager.default.temporaryDirectory, prefix: "update-test")
    defer { try? FileManager.default.removeItem(at: root) }

    let installed = try makeSignedUpdateFixture(in: root, version: "0.1.0")
    let installedIdentity = try UpdateBundle.destination(installed)
    let input = root.appending(path: "input", directoryHint: .isDirectory)
    let candidate = try makeSignedUpdateFixture(in: input, version: "0.2.0")
    let archiveURL = root.appending(path: "fixture.zip")
    try fixtureCommand("/usr/bin/ditto", ["-c", "-k", "--keepParent", candidate.path, archiveURL.path])

    let archive = try UpdateBundle.readFile(archiveURL, limit: UpdateRelease.archiveLimit)
    let key = Curve25519.Signing.PrivateKey()
    let signature = try key.signature(for: archive).base64EncodedData()
    try UpdateRelease.verify(archive: archive, signature: signature, publicKey: key.publicKey.rawRepresentation)

    let stage = try UpdateBundle.privateDirectory(in: root, prefix: UpdateBundle.replacementPrefix)
    #expect(UpdateBundle.privateDirectoryIdentity(stage, in: root, prefix: UpdateBundle.replacementPrefix) != nil)
    let replacement = try UpdateBundle.extract(archiveURL, into: stage)
    try UpdateBundle.verifyCode(at: replacement)
    let replacementIdentity = try UpdateBundle.destination(replacement)
    #expect(installedIdentity.device == replacementIdentity.device)

    try UpdateBundle.exchange(installed, replacement)
    #expect(try UpdateBundle.version(at: installed) == ReleaseVersion("0.2.0"))
    #expect(try UpdateBundle.destination(installed) == replacementIdentity)
    #expect(try UpdateBundle.destination(replacement) == installedIdentity)

    try UpdateBundle.exchange(installed, replacement)
    #expect(try UpdateBundle.version(at: installed) == ReleaseVersion("0.1.0"))
    #expect(try UpdateBundle.destination(installed) == installedIdentity)
    #expect(try UpdateBundle.destination(replacement) == replacementIdentity)

    let linkParent = root.appending(path: "linked", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: linkParent, withIntermediateDirectories: false)
    let link = linkParent.appending(path: UpdateRelease.bundleName)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: installed)
    #expect(throws: UpdateVerificationError.self) { try UpdateBundle.destination(link) }
}

private func makeSignedUpdateFixture(in directory: URL, version: String) throws -> URL {
    let bundle = directory.appending(path: UpdateRelease.bundleName, directoryHint: .isDirectory)
    let macOS = bundle.appending(path: "Contents/MacOS", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
    for name in [UpdateRelease.executableName, UpdateRelease.installerName] {
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macOS.appending(path: name))
    }
    let plist: [String: Any] = [
        "CFBundleIdentifier": UpdateRelease.identifier, "CFBundlePackageType": "APPL",
        "CFBundleExecutable": UpdateRelease.executableName, "CFBundleVersion": version,
        "CFBundleShortVersionString": version, UpdateRelease.marker: true,
    ]
    let info = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try info.write(to: bundle.appending(path: "Contents/Info.plist"))
    try fixtureCommand(
        "/usr/bin/codesign",
        ["--force", "--sign", "-", macOS.appending(path: UpdateRelease.installerName).path])
    try fixtureCommand("/usr/bin/codesign", ["--force", "--sign", "-", bundle.path])
    return bundle
}

private func fixtureCommand(_ executable: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let result = try CommandOutput(process, timeout: 20)
    try #require(result.status == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
}
