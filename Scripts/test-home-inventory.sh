#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/SwiftModuleCache
xcrun swiftc -swift-version 5 -module-cache-path build/SwiftModuleCache \
  MacTools/HomeDashboard.swift Tests/HomeInventoryChecks.swift -o build/home-inventory-checks
build/home-inventory-checks
