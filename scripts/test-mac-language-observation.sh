#!/bin/sh
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# The standalone executable has its own defaults domain, separate from the installed app.
cat > "$work/main.swift" <<'SWIFT'
import Foundation
import Observation

let language = LanguageSettings.shared
let previous = language.selection
defer { language.selection = previous }
let host = DispatchSemaphore(value: 0)
let label = DispatchSemaphore(value: 0)
withObservationTracking {
    _ = language.selection
} onChange: {
    host.signal()
}
for _ in 0..<1000 {
    withObservationTracking {
        _ = L("Language")
        _ = LocalizedStatus("Language").description
    } onChange: {
        label.signal()
    }
}
language.selection = previous == .english ? .simplified : .english
precondition(host.wait(timeout: .now()) == .success)
if label.wait(timeout: .now()) == .success {
    print("A transient label subscribed to language changes")
    exit(1)
}
print("Mac language changes invalidate the host without retaining label observers")
SWIFT
swiftc "$repo/Shared/Localization.swift" "$work/main.swift" -o "$work/language-test"
"$work/language-test"
