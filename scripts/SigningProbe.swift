import Foundation
import Security

@main enum Probe {
    static func main() {
        guard CommandLine.arguments.count == 3,
              let id = UUID(uuidString: CommandLine.arguments[2]) else { exit(1) }
        let operation = CommandLine.arguments[1]
        let account = id.uuidString
        let sample = Data("synthetic QA data".utf8)
        #if READER
        print("second build")
        #else
        print("first build")
        #endif
        func check(_ expected: OSStatus, _ operation: String, _ data: Data? = nil) {
            let result = KeychainBridge.call(operation, account: account, value: data)
            guard result.0 == expected, expected != 0 || operation != "read" || result.1 == sample else {
                print("FAIL \(operation) OSStatus=\(result.0)")
                exit(1)
            }
        }
        switch operation {
        case "write":
            check(errSecItemNotFound, "read")
            check(errSecSuccess, "save", Data("initial".utf8))
            check(errSecSuccess, "save", sample)
            check(errSecSuccess, "read")
        case "read":
            check(errSecSuccess, "read")
            check(errSecParam, "invalid")
        case "reject":
            let result = KeychainBridge.call("read", account: account)
            guard result.0 == errSecNotAvailable, result.1 == nil else { exit(1) }
        case "remove":
            check(errSecSuccess, "remove")
            check(errSecItemNotFound, "read")
        default: exit(1)
        }
        print("PASS \(operation)")
    }
}
