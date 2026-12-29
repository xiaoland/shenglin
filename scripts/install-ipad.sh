#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/shenglin-install.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
swiftc -parse-as-library Shared/Localization.swift Mac/Preferences.swift \
    MacGUI/IPadInstaller.swift scripts/install-ipad.swift -o "$work/install-ipad"
"$work/install-ipad"
