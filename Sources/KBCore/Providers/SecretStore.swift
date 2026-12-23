import Foundation
import KBProtocol
import Security
import Synchronization

/// 접속 정보를 macOS 키체인에 보관한다. 테스트에서는 `KBEAT_SECRETS=memory`로 메모리만 쓴다.
public final class SecretStore: Sendable {
    private let inMemory: Bool
    private let memory = Mutex<Data?>(nil)
    private let query: [String: String] = [
        kSecClass as String: kSecClassGenericPassword as String,
        kSecAttrService as String: "KernelBeat",
        kSecAttrAccount as String: "endpoint",
    ]

    public init() {
        inMemory = ProcessInfo.processInfo.environment["KBEAT_SECRETS"] == "memory"
    }

    public func save(_ endpoint: Endpoint) throws {
        let data = try JSONEncoder().encode(endpoint)
        if inMemory { memory.withLock { $0 = data }; return }
        SecItemDelete(query as CFDictionary)
        var item = query as [String: Any]
        item[kSecValueData as String] = data
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KBError(tr("Could not save to the keychain (\(status))", "키체인에 저장하지 못했습니다 (\(status))")) }
    }

    public func load() -> Endpoint? {
        if inMemory { return memory.withLock { $0 }.flatMap { try? JSONDecoder().decode(Endpoint.self, from: $0) } }
        var item = query as [String: Any]
        item[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Endpoint.self, from: data)
    }

    public func clear() {
        if inMemory { memory.withLock { $0 = nil } } else { SecItemDelete(query as CFDictionary) }
    }
}
