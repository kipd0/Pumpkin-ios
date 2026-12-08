#!/usr/bin/env bash
# Keep the compatibility override local to the IPA build.
set -euo pipefail
cd "$(dirname "$0")/.."

cargo fetch --locked --target aarch64-apple-ios
cargo_home="${CARGO_HOME:-$HOME/.cargo}"
source_dir=$(find "$cargo_home/registry/src" -mindepth 2 -maxdepth 2 -type d -name nix-0.31.3 -print -quit)
test -n "$source_dir"
mkdir -p ios/Build
rm -rf ios/Build/nix
cp -R "$source_dir" ios/Build/nix
chmod -R u+w ios/Build/nix
patch -d ios/Build/nix -p1 < ios/patches/nix-ios.patch
cat > ios/Build/cargo-config.toml <<CONFIG
[patch.crates-io]
nix = { path = "$PWD/ios/Build/nix" }
CONFIG
cargo --config ios/Build/cargo-config.toml update --offline -p nix
