#!/usr/bin/env python3
"""Generate Linux-compatible copies of the TVTVCore tests.

Linux's swift-corelibs-xctest discovers test methods by casting them to
`(Self) -> () throws -> ()`. A `@MainActor` method has a DIFFERENT type, so the
cast fails at runtime and the whole binary aborts with SIGABRT:

    Could not cast value of type '(X) -> @Swift.MainActor () throws -> ()'
                             to '(X) -> () throws -> ()'

`DataGridCoordinator` is `@MainActor`, so five test classes are annotated too.
The fix is to move isolation off the CLASS and into each method BODY:

  * drop `@MainActor` from the class declaration
  * wrap every `test*` / setUp / tearDown body in `MainActor.assumeIsolated { }`
  * leave non-`test*` helpers annotated -- XCTest never reflects over them
  * `async` tests keep `@MainActor`; they are dispatched differently and work

Sources are read from Packages/TVTVCore/Tests and written to linux/Tests, which
is gitignored -- the macOS tests remain the single source of truth.
"""
import os
import re
import shutil
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SRC = os.path.join(ROOT, "Packages", "TVTVCore", "Tests", "TVTVCoreTests")
DST = os.path.join(ROOT, "linux", "Tests", "TVTVCoreTests")

# Depend on the AppKit view layer, which linux/Package.swift excludes.
SKIP = {"RowContentViewRenderTests.swift", "GridTableHeaderViewTests.swift",
        "GridTableViewIntegrationTests.swift", "KeyboardNavigationTests.swift",
        "RowSelectionTests.swift", "ScrollExtentTests.swift"}

HELPERS = ("makeCoordinator", "expectedCells", "load", "spin")
WRAPPABLE = re.compile(r'^    (override )?func (test\w*|setUpWithError|tearDownWithError)\(\)( throws)? \{$')


def adapt(text):
    # 1. Isolation must not live on the class -- it breaks XCTest reflection.
    text = re.sub(r'(?m)^@MainActor\n(?=final class \w+: XCTestCase)', '', text)

    # 2. Wrap each synchronous test / setUp / tearDown body.
    lines, out, i, wrapped = text.split("\n"), [], 0, 0
    while i < len(lines):
        m = WRAPPABLE.match(lines[i])
        if not m:
            out.append(lines[i]); i += 1; continue
        j = i + 1
        while j < len(lines) and lines[j] != "    }":
            j += 1
        out.append(lines[i])
        out.append("        %sMainActor.assumeIsolated {" % ("try " if m.group(3) else ""))
        out.extend(("    " + b if b.strip() else b) for b in lines[i + 1:j])
        out.append("        }")
        out.append("    }")
        wrapped += 1
        i = j + 1
    text = "\n".join(out)

    # 3. Helpers are never reflected over, so annotate them directly.
    text = re.sub(r'(?m)^    private func (%s)\(' % "|".join(HELPERS),
                  r'    @MainActor private func \1(', text)

    # 4. async tests tolerate the annotation.
    text = re.sub(r'(?m)^    func (test\w+)\(\) async( throws)? \{',
                  r'    @MainActor func \1() async\2 {', text)
    return text, wrapped


def main():
    if not os.path.isdir(SRC):
        sys.exit("cannot find %s" % SRC)
    shutil.rmtree(DST, ignore_errors=True)
    os.makedirs(DST)
    total = 0
    for name in sorted(os.listdir(SRC)):
        if not name.endswith(".swift") or name in SKIP:
            continue
        text, wrapped = adapt(open(os.path.join(SRC, name)).read())
        open(os.path.join(DST, name), "w").write(text)
        total += wrapped
        print("  %-36s %2d methods isolated" % (name, wrapped))
    print("\ngenerated %s (%d methods)" % (os.path.relpath(DST, ROOT), total))


if __name__ == "__main__":
    main()
