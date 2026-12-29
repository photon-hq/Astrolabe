#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --force-resolved-versions --build-tests
bin=$(swift build --show-bin-path)
developer=$(xcode-select -p)
helper="$developer/usr/libexec/swift/pm/swiftpm-testing-helper"
if [[ ! -x "$helper" || ! -d "$bin/AstrolabeTests.xctest" ]]; then
    exec swift test --force-resolved-versions
fi
test -x "$bin/StorageClientWriter"
export DYLD_FRAMEWORK_PATH="$developer/Library/Developer/Frameworks"
export DYLD_LIBRARY_PATH="$developer/usr/lib/swift/macosx:$developer/Library/Developer/usr/lib"
for suite in AstrolabeTests AstrolabeMacrosTests; do
    bundle="$bin/$suite.xctest/Contents/MacOS/$suite"
    (exec -a "$bin/swiftpm-testing-helper" "$helper" --test-bundle-path "$bundle" "$bundle" --testing-library swift-testing)
done
