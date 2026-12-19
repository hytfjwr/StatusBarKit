#!/bin/bash
# Fails when the public ABI of the library modules, or the packaging of the dynamic libraries,
# breaks against a release tag.
#
# Plugins link against libStatusBarKit.dylib, which is built with library evolution, so a change
# that keeps the source API but changes the ABI still breaks installed plugins. This runs
# swift-api-digester in ABI mode; `swift package diagnose-api-breaking-changes` compares only
# the source API and misses ABI-only breaks such as adding @frozen to a public type. The module
# comparison cannot see packaging, so the dynamic library products are compared separately: a
# static StatusBarKit keeps every declaration but ships no dylib for plugins to load.
#
# A HEAD whose StatusBarKitVersion.swift has a higher major version than the baseline is an
# intentional break: the differences are reported, but the script exits 0.
#
# Usage: scripts/check-abi.sh [<baseline tag>]   (default: the highest vX.Y.Z tag)
set -euo pipefail

release_tag='^v[0-9]+\.[0-9]+\.[0-9]+$'
if [ "$#" -gt 0 ]; then
  baseline="$1"
else
  # Only release tags: prereleases and other v* tags are not baselines plugins were built against.
  baseline=$(git tag -l --sort=-v:refname | grep -E "$release_tag" | head -n 1 || true)
  if [ -z "$baseline" ]; then
    echo "No release tags found, skipping the ABI check"
    exit 0
  fi
fi
if ! [[ "$baseline" =~ $release_tag ]]; then
  echo "::error::Baseline must be a release tag (vX.Y.Z): $baseline"
  exit 2
fi
if ! baseline_commit=$(git rev-parse --verify --quiet "refs/tags/$baseline^{commit}"); then
  echo "::error::Tag $baseline does not exist or does not point at a commit"
  exit 2
fi

version_file=Sources/StatusBarKit/StatusBarKitVersion.swift
head_version=$(sed -n 's/^public let statusBarKitVersion = "\(.*\)"/\1/p' "$version_file")
baseline_version="${baseline#v}"
major_bump=false
if [[ "$head_version" =~ ^[0-9]+\. ]] && [ "${head_version%%.*}" -gt "${baseline_version%%.*}" ]; then
  major_bump=true
fi

work=$(mktemp -d)
trap 'git worktree remove --force "$work/baseline" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
git worktree add --detach --quiet "$work/baseline" "$baseline_commit"

status=0

# Every dynamic library product of the baseline must still be a dynamic library with the same
# name, since the name is the dylib plugins link (lib<name>.dylib).
echo "Checking the dynamic library products against $baseline ($baseline_commit)"
swift package --package-path "$work/baseline" dump-package > "$work/baseline-package.json"
swift package dump-package > "$work/head-package.json"
packaging=$(jq -r --slurpfile head "$work/head-package.json" '
  .products[] | select(.type.library? == ["dynamic"]) | . as $base
  | ([$head[0].products[] | select(.name == $base.name)] | first) as $now
  | if $now == null then "product \($base.name) was a dynamic library and has been removed"
    elif $now.type != $base.type then "product \($base.name) was \($base.type | tojson) and is now \($now.type | tojson)"
    else empty end' "$work/baseline-package.json")
if [ -n "$packaging" ]; then
  while IFS= read -r line; do echo "error: packaging breakage: $line"; done <<< "$packaging"
  status=1
fi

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
modules=$(jq -r '.products[] | select(.type | has("library")) | .targets[]' "$work/baseline-package.json" | sort -u)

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

if [ "$status" -eq 0 ]; then
  echo "No ABI or packaging breaks against $baseline."
  exit 0
fi
if [ "$major_bump" = true ]; then
  echo "::warning::ABI or packaging breaks against $baseline are allowed: $version_file says $head_version, a new major version, so plugins must be rebuilt anyway."
  exit 0
fi
echo "::error::Public ABI or packaging breaks against $baseline. Plugins built against $baseline may fail to load or misbehave. If the break is intended, bump the major version in $version_file."
exit 1
