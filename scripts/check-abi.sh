#!/bin/bash
# Fails when the public ABI of the library modules breaks against a release tag.
#
# Plugins link against libStatusBarKit.dylib, which is built with library evolution, so a change
# that keeps the source API but changes the ABI still breaks installed plugins. This runs
# swift-api-digester in ABI mode; `swift package diagnose-api-breaking-changes` compares only
# the source API and misses ABI-only breaks such as adding @frozen to a public type.
#
# Usage: scripts/check-abi.sh [<baseline tag>]   (default: the highest v* tag)
set -euo pipefail

baseline="${1:-$(git tag -l 'v*' --sort=-v:refname | head -1)}"
if [ -z "$baseline" ]; then
  echo "No version tags found, skipping the ABI check"
  exit 0
fi

work=$(mktemp -d)
trap 'git worktree remove --force "$work/baseline" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
git worktree add --detach --quiet "$work/baseline" "$baseline"

sdk=$(xcrun --sdk macosx --show-sdk-path)
target=$(swiftc -print-target-info | jq -r .target.triple)

# Release builds: a debug build enables testing, which puts internal declarations into the ABI
# dump, so making a public declaration internal would go unnoticed.
echo "Building the baseline ($baseline)"
swift build -c release --package-path "$work/baseline"
baseline_bin=$(swift build -c release --package-path "$work/baseline" --show-bin-path)
echo "Building HEAD"
swift build -c release
head_bin=$(swift build -c release --show-bin-path)

# Every module of a library product in the baseline. A module that HEAD no longer builds fails
# below because the digester cannot load it.
modules=$(swift package --package-path "$work/baseline" dump-package \
  | jq -r '.products[] | select(.type | has("library")) | .targets[]' | sort -u)

status=0
for module in $modules; do
  echo "Checking $module against $baseline"
  # Xcode 26 writes the modules to <bin>/Modules and Xcode 27 to <bin>, so search both.
  xcrun swift-api-digester -dump-sdk -abi -module "$module" \
    -I "$baseline_bin" -I "$baseline_bin/Modules" -sdk "$sdk" -target "$target" \
    -avoid-tool-args -avoid-location -o "$work/$module.json"
  if ! xcrun swift-api-digester -diagnose-sdk -abi -compiler-style-diags -error-on-abi-breakage \
    -baseline-path "$work/$module.json" -module "$module" \
    -I "$head_bin" -I "$head_bin/Modules" -sdk "$sdk" -target "$target"; then
    status=1
  fi
done

if [ "$status" -ne 0 ]; then
  echo "::error::Public ABI breaks against $baseline. Plugins built against $baseline may fail to load or misbehave."
fi
exit "$status"
