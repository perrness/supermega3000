import Foundation
import Security

struct JiraAccount: Codable, Sendable {
    struct Access: Codable, Sendable {
        let cloudID: UUID
        let email: String
        let token: String
    }

    let site: String
    let accountID: String
    let access: Access
    let criteriaField: String

    var scope: String { "\(access.cloudID.uuidString.lowercased()):\(accountID)" }

    static func isValidSite(_ host: String) -> Bool {
        host.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.atlassian\.net/) != nil
    }
}

protocol JiraCredentialStore: Sendable {
    func load() async throws -> JiraAccount?
    func save(_ account: JiraAccount) async throws
    func remove(scope: String) async throws
}

// SecItem calls can block on the login keychain or a system prompt.
actor JiraKeychain: JiraCredentialStore {
    private let service: String

    init(service: String = "local.agentworkspace.app.jira-cloud.v1") {
        self.service = service
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
    }

    func load() throws -> JiraAccount? {
        var request = query
        request[kSecReturnAttributes as String] = true
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let item = result as? [String: Any],
            let data = item[kSecValueData as String] as? Data,
            let account = try? JSONDecoder().decode(JiraAccount.self, from: data),
            item[kSecAttrAccount as String] as? String == account.scope
        else { throw JiraError.keychain }
        return account
    }

    func save(_ account: JiraAccount) throws {
        var item = query
        item[kSecAttrAccount as String] = account.scope
        item[kSecValueData as String] = try JSONEncoder().encode(account)
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw JiraError.keychain }
    }

    func remove(scope: String) throws {
        var item = query
        item[kSecAttrAccount as String] = scope
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw JiraError.keychain }
    }
}
