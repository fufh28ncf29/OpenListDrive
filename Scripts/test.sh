#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swiftc -module-cache-path "$PWD/build/cache" -target "$(uname -m)-apple-macos14.0" Shared/*.swift Provider/*.swift Tests/*.swift -o build/Probe
build/Probe
