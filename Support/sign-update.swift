import CryptoKit
import Foundation

@main
enum SignUpdate {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        do {
            switch arguments.count {
            case 1:
                try sign(URL(fileURLWithPath: arguments[0]))
            case 2 where arguments[0] == "--verify":
                try verify(URL(fileURLWithPath: arguments[1]))
                print("Update archive signature is valid.")
            default:
                throw UpdateVerificationError.signature
            }
        } catch {
            FileHandle.standardError.write(Data("Could not sign or verify the update archive.\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func sign(_ archive: URL) throws {
        guard let raw = ProcessInfo.processInfo.environment["AGENT_WORKSPACE_UPDATE_PRIVATE_KEY"],
            let keyData = Data(base64Encoded: raw), keyData.count == 32,
            let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: keyData),
            key.publicKey.rawRepresentation == UpdateRelease.publicKey
        else { throw UpdateVerificationError.signature }
        let data = try UpdateBundle.readFile(archive, limit: UpdateRelease.archiveLimit)
        let signature = try key.signature(for: data).base64EncodedData()
        try UpdateRelease.verify(archive: data, signature: signature)
        try signature.write(to: archive.appendingPathExtension("sig"), options: [.atomic])
    }

    private static func verify(_ archive: URL) throws {
        let data = try UpdateBundle.readFile(archive, limit: UpdateRelease.archiveLimit)
        let signature = try UpdateBundle.readFile(
            archive.appendingPathExtension("sig"), limit: UpdateRelease.signatureLimit)
        try UpdateRelease.verify(archive: data, signature: signature)
    }
}
