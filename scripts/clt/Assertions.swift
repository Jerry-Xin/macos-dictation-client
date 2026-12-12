// Minimal XCTest subset for Command Line Tools installations without XCTest.
// Compile the actual test sources. Any unsupported assertions fail to build.
@_exported import Foundation

open class XCTestCase {
    public init() {}
    open func setUp() {}
    open func tearDown() {}
}

private let lock = NSLock()
private var errors = 0
public var failureCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return errors
}

public func XCTFail(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    lock.lock()
    defer { lock.unlock() }
    errors += 1
    print("\(file):\(line): error: \(message)")
}

public func XCTAssertEqual<T: Equatable>(
    _ lhs: @autoclosure () throws -> T, _ rhs: @autoclosure () throws -> T,
    _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line
) {
    do {
        let actual = try lhs(), expected = try rhs()
        if actual != expected {
            XCTFail("Expected \(expected), got \(actual). \(message())", file: file, line: line)
        }
    } catch { XCTFail("Unexpected error \(error)", file: file, line: line) }
}

public func XCTAssertTrue(_ value: @autoclosure () throws -> Bool,
                          _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(try value(), true, message(), file: file, line: line)
}

public func XCTAssertFalse(_ value: @autoclosure () throws -> Bool,
                           _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(try value(), false, message(), file: file, line: line)
}

public func XCTAssertNil<T>(_ value: @autoclosure () throws -> T?,
                            _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(try value() == nil, true, message(), file: file, line: line)
}

public func XCTAssertNotNil<T>(_ value: @autoclosure () throws -> T?,
                               _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(try value() != nil, true, message(), file: file, line: line)
}

private enum UnwrapFailure: Error { case missingValue }

public func XCTUnwrap<T>(_ value: @autoclosure () throws -> T?,
                         _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) throws -> T {
    guard let result = try value() else {
        XCTFail("Expected a non-nil value. \(message())", file: file, line: line)
        throw UnwrapFailure.missingValue
    }
    return result
}
