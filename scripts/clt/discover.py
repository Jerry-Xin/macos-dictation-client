"""Generate an async runner from the test modules the Swift compiler just built."""
from collections import Counter
import json
from pathlib import Path
import re
import sys

build = Path(sys.argv[1])
cases = []
print("import XCTest")
for directory in sorted(Path("Tests").glob("*Tests")):
    name = directory.name
    print(f"@testable import {name}")
    graph = json.loads((build / f"{name}.symbols.json").read_text())
    methods = []
    for symbol in graph["symbols"]:
        path = symbol["pathComponents"]
        if symbol["kind"]["identifier"] == "swift.method" and re.fullmatch(r"test\w*\(\)", path[-1]):
            methods.append((".".join(path[:-1]), path[-1][:-2]))

    # Fail closed on new formats, visibility mismatches or compiler changes.
    declared = Counter()
    for file in directory.rglob("*.swift"):
        source = file.read_text()
        if re.search(r"@Test\b", source):
            sys.exit(f"{file}: Swift Testing requires the full Xcode toolchain")
        declared.update(re.findall(r"\bfunc\s+`?(test\w*)`?\s*\(\s*\)", source))
    if not methods or Counter(method for _, method in methods) != declared:
        sys.exit(f"{name}: could not discover every test. Run swift test with Xcode.")
    cases.extend(sorted(methods))

print(r"""
@main @MainActor struct TestRunner {
    static func run(_ suite: XCTestCase, _ name: String, _ method: @MainActor () async throws -> Void) async {
        let before = failureCount
        suite.setUp()
        do { try await method() }
        catch { XCTFail("\(name) threw \(error)") }
        suite.tearDown()
        print("\(failureCount == before ? "PASS" : "FAIL") \(name)")
    }

    static func main() async {
""")
for suite, method in cases:
    print(f'        do {{ let s = {suite}(); await run(s, "{suite}.{method}", s.{method}) }}')
print(f'        print("Executed {len(cases)} tests with \\(failureCount) failures")')
print("""
        if failureCount != 0 { exit(1) }
    }
}
""")
