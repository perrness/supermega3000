import CoreFoundation
import CryptoKit
import Foundation

package struct ReleaseVersion: Comparable, CustomStringConvertible, Sendable {
    private let major: UInt64
    private let minor: UInt64
    private let patch: UInt64

    package init?(_ string: String) {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
            parts.allSatisfy({
                !$0.isEmpty && ($0.count == 1 || $0.first != "0")
                    && $0.utf8.allSatisfy { (48...57).contains($0) }
            }), let major = UInt64(parts[0]), let minor = UInt64(parts[1]), let patch = UInt64(parts[2])
        else { return nil }
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    package init?(tag: String) {
        guard tag.hasPrefix("v") else { return nil }
        self.init(String(tag.dropFirst()))
    }

    package var description: String { "\(major).\(minor).\(patch)" }
    package var tag: String { "v\(self)" }
    package var archiveName: String { "supermega3000-\(self)-macOS.zip" }
    package var signatureName: String { archiveName + ".sig" }

    package static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

package enum UpdateRelease {
    package static let identifier = "local.agentworkspace.app"
    package static let bundleName = "supermega3000.app"
    package static let executableName = "AgentWorkspace"
    package static let installerName = "AgentWorkspaceUpdateInstaller"
    package static let marker = "AgentWorkspaceReleaseBuild"
    package static let archiveLimit = 128 * 1024 * 1024
    package static let signatureLimit = 128
    package static let publicKey = Data(base64Encoded: "OWjdpQp2CAO6MmFtzM4H05nBLjdoUL7g2t28I2IsYqI=")!

    package static func version(in info: [String: Any]) -> ReleaseVersion? {
        guard info["CFBundleIdentifier"] as? String == identifier,
            info["CFBundlePackageType"] as? String == "APPL",
            info["CFBundleExecutable"] as? String == executableName,
            (info[marker] as? NSNumber).map({ CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue }) == true,
            let version = info["CFBundleShortVersionString"] as? String,
            info["CFBundleVersion"] as? String == version
        else { return nil }
        return ReleaseVersion(version)
    }

    package static func verify(archive: Data, signature: Data, publicKey: Data = publicKey) throws {
        guard !archive.isEmpty, archive.count <= archiveLimit,
            signature.count <= signatureLimit,
            let text = String(data: signature, encoding: .ascii)?.trimmingCharacters(in: .newlines),
            let bytes = Data(base64Encoded: text), bytes.count == 64, bytes.base64EncodedString() == text,
            let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
            key.isValidSignature(bytes, for: archive)
        else { throw UpdateVerificationError.signature }
    }
}

package enum UpdateVerificationError: Error {
    case signature, archive, bundle, destination
}
