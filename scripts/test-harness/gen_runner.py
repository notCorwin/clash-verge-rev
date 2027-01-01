#!/usr/bin/env python3
"""Generate an executable test runner for the XCTest shim.

Usage: gen_runner.py <tests-directory> <output-file>
"""
import glob
import os
import re
import sys

if len(sys.argv) != 3:
    print("usage: gen_runner.py <tests-directory> <output-file>", file=sys.stderr)
    sys.exit(2)

tests_dir = sys.argv[1]
output = sys.argv[2]

classes = []  # (name, is_main_actor)
tests = []    # (class_name, method, is_async, is_throws)
current = None

for path in sorted(glob.glob(os.path.join(tests_dir, "*.swift"))):
    if os.path.abspath(path) == os.path.abspath(output):
        continue
    pending_main_actor = False
    for line in open(path, encoding="utf-8"):
        stripped = line.strip()
        if stripped.startswith("//"):
            continue
        if stripped.startswith("@MainActor"):
            pending_main_actor = True
        m = re.match(r"\s*(?:@MainActor\s+)?(?:final\s+|public\s+|private\s+|internal\s+)*class\s+(\w+)\s*:\s*XCTestCase\b", line)
        if m:
            current = (m.group(1), pending_main_actor or "@MainActor" in line)
            classes.append(current)
            pending_main_actor = False
            continue
        if current is not None and line.startswith("}"):
            current = None
            continue
        if current is None:
            if not stripped.startswith("@") and stripped != "":
                pending_main_actor = False
            continue
        m = re.match(r"\s*(?:@MainActor\s+)?func\s+(test\w+)\s*\(\s*\)\s*(async\b\s*)?(throws\b\s*)?", line)
        if not m:
            continue
        method = m.group(1)
        is_async = bool(m.group(2))
        is_throws = bool(m.group(3))
        tests.append((current[0], method, is_async, is_throws))

header = r'''import Foundation
import XCTest
import ClashVergeCore

@main
struct TestRunner {
    static func parseFilters() -> [NSRegularExpression] {
        var filters: [NSRegularExpression] = []
        let args = Array(CommandLine.arguments.dropFirst())
        var index = 0
        while index < args.count {
            let arg = args[index]
            var pattern: String?
            if arg == "--filter" {
                if index + 1 >= args.count {
                    FileHandle.standardError.write(Data("error: --filter requires a pattern\n".utf8))
                    exit(2)
                }
                index += 1
                pattern = args[index]
            } else if arg.hasPrefix("--filter=") {
                pattern = String(arg.dropFirst("--filter=".count))
            } else {
                FileHandle.standardError.write(Data("error: unsupported argument for standalone test harness: \(arg)\n".utf8))
                exit(2)
            }
            guard let pattern, !pattern.isEmpty else {
                FileHandle.standardError.write(Data("error: --filter requires a non-empty pattern\n".utf8))
                exit(2)
            }
            do {
                filters.append(try NSRegularExpression(pattern: pattern))
            } catch {
                FileHandle.standardError.write(Data("error: invalid --filter regular expression '\(pattern)': \(error)\n".utf8))
                exit(2)
            }
            index += 1
        }
        return filters
    }

    static func matches(_ className: String, _ method: String, filters: [NSRegularExpression]) -> Bool {
        if filters.isEmpty { return true }
        let names = [
            "ClashVergeCoreTests.\(className)/\(method)",
            "\(className)/\(method)",
            "\(className).\(method)",
        ]
        for name in names {
            let range = NSRange(name.startIndex..<name.endIndex, in: name)
            if filters.contains(where: { $0.firstMatch(in: name, options: [], range: range) != nil }) {
                return true
            }
        }
        return false
    }

    /// Gives unstructured Tasks/expectations a short chance to settle so late
    /// failures are attributed before the summary line. Bounded to ~500 ms.
    static func drainPendingAsyncFailures() async {
        // Wait the full bounded window so failures reported by detached Tasks or
        // expectations after an individual test returns are still attributed.
        for _ in 0..<25 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @MainActor static func main() async {
        let filters = parseFilters()
        var total = 0
        var failed = 0
        var skipped = 0
        var attributedFailures = 0
        func runOne(_ name: String, _ body: @MainActor () async -> Void) async {
            let before = testFailureCount()
            let skipBefore = FailureRecorder.shared.skipTotal
            await body()
            let after = testFailureCount()
            let skipAfter = FailureRecorder.shared.skipTotal
            total += 1
            if after > before {
                failed += 1
                attributedFailures += after - before
                print("  FAIL \(name) (\(after - before) failure(s))")
            } else if skipAfter > skipBefore {
                skipped += 1
                print("  SKIP \(name)")
            } else {
                print("  PASS \(name)")
            }
        }
'''

test_template = r'''        if matches("__CLASS__", "__METHOD__", filters: filters) {
            await runOne("__CLASS__.__METHOD__") {
                let t = __CLASS__()
                var setUpSucceeded = true
                do {
                    try await t.xctRunSetUp()
                } catch is XCTSkip {
                    FailureRecorder.shared.recordSkip("skipped in setUp")
                    setUpSucceeded = false
                } catch {
                    recordTestFailure("Uncaught error in setUp: \(error)")
                    setUpSucceeded = false
                }
                __CALL_BLOCK__
                let teardownErrors = await t.xctRunTearDown()
                for tearDownError in teardownErrors {
                    if tearDownError is XCTSkip {
                        FailureRecorder.shared.recordSkip("skipped in tearDown")
                    } else {
                        recordTestFailure("Uncaught error in tearDown: \(tearDownError)")
                    }
                }
            }
        }
'''

footer = r'''        if total == 0 {
            print("error: no tests matched the requested filter")
            exit(1)
        }
        await drainPendingAsyncFailures()
        let globalFailures = testFailureCount()
        let lateFailures = max(0, globalFailures - attributedFailures)
        if lateFailures > 0 {
            print("\n\(lateFailures) failure(s) were recorded outside test completion (asynchronous work)")
        }
        print("\n\(total - failed - skipped)/\(total) tests passed\(skipped > 0 ? " (\(skipped) skipped)" : "") (\(globalFailures) failure(s))")
        let finalFailures = testFailureCount()
        if failed > 0 || finalFailures > 0 {
            exit(1)
        }
        exit(0)
    }
}

// Touch referenced classes so the compiler never warns about unused types.
let _allTestClasses: [AnyClass] = [__CLASS_LIST__]
'''

chunks = [header]
for cls, method, is_async, is_throws in tests:
    prefix = ""
    if is_throws:
        prefix += "try "
    if is_async:
        prefix += "await "
    call = f"{prefix}t.{method}()"
    if is_throws:
        call_block = (
            "if setUpSucceeded {\n"
            "                    do {\n"
            f"                        {call}\n"
            "                    } catch is XCTSkip {\n"
            "                        FailureRecorder.shared.recordSkip(\"skipped\")\n"
            "                    } catch {\n"
            "                        recordTestFailure(\"Uncaught error in \\(error)\")\n"
            "                    }\n"
            "                }"
        )
    else:
        call_block = (
            "if setUpSucceeded {\n"
            f"                    {call}\n"
            "                }"
        )
    block = (
        test_template.replace("__CLASS__", cls)
        .replace("__METHOD__", method)
        .replace("__CALL_BLOCK__", call_block)
    )
    chunks.append(block)

class_list = ", ".join(f"{c[0]}.self" for c in classes)
chunks.append(footer.replace("__CLASS_LIST__", class_list))

with open(output, "w", encoding="utf-8") as handle:
    handle.write("".join(chunks))

print(f"Generated runner with {len(tests)} tests in {len(classes)} classes")
