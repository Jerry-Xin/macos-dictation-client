import Foundation
import Security

@main final class KeychainService: NSObject, NSXPCListenerDelegate, KeychainProtocol {
    static func main() {
        #if SIGNING_PROBE
        guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { exit(1) }
        #endif
        let delegate = KeychainService()
        let listener = NSXPCListener.service()
        listener.delegate = delegate
        withExtendedLifetime(delegate) { listener.resume() }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let requirement = KeychainBridge.requirement(for: KeychainBridge.appID) else { return false }
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: KeychainProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func perform(_ operation: String, account: String, value: Data?, reply: @escaping (Int32, Data?) -> Void) {
        let (status, data) = ProviderKeychain.perform(operation, account: account, value: value)
        reply(status, data)
    }
}
