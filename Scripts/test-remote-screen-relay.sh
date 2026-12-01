#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/SwiftModuleCache
xcrun swiftc -swift-version 5 -module-cache-path build/SwiftModuleCache \
  MacTools/RemoteScreenRelay.swift Tests/RemoteScreenRelayChecks.swift -o build/remote-screen-relay-checks
build/remote-screen-relay-checks
