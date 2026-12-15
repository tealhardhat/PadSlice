#!/bin/bash
# Local iPad build of Polyform Slicer, following docs/release/BUILD.md with this Mac's workarounds.
#
# Usage: local/build.sh device|simulator
#
# Workarounds (see local/README.md):
#  - Engine checkouts are pre-fetched with no time limit (native-build.py allows git fetch 600 s).
#  - git uses HTTP/1.1 (much faster to GitHub from this network).
#  - Dependency archives are pre-downloaded with retries and hash checks (CMake does not retry).
#  - CMake 4.0.3 from build/tools (Boost 1.84's Boost.Locale fails to configure under CMake 4.5).
#  - The release's source archive, bundled into the app, is downloaded from the GitHub release.
set -euo pipefail
PLATFORM=${1:?usage: local/build.sh device|simulator}
REPO=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO"
N="$REPO/build/native"
URL=https://github.com/bambulab/BambuStudio.git
P=python3.12
S=scripts/native-build.py
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.version GIT_CONFIG_VALUE_0=HTTP/1.1
stage() { echo; echo "== $1  ($(date +%H:%M:%S))"; }

stage "tools"
if [ ! -x build/tools/bin/cmake ] || ! build/tools/bin/cmake --version | grep -q "4.0.3"; then
  $P -m venv build/tools && build/tools/bin/pip -q install "cmake==4.0.3"
fi
export PATH="$REPO/build/tools/bin:$PATH"
cmake --version | head -1

get() { # name commit
  [ -d "$N/$1" ] && { echo "   $1 present"; return; }
  local d="$N/$1.tmp"; rm -rf "$d"; mkdir -p "$N"; git init -q "$d"
  git -C "$d" fetch --no-tags --depth=1 "$URL" "$2"
  git -C "$d" checkout -q --detach FETCH_HEAD
  [ "$(git -C "$d" rev-parse HEAD)" = "$2" ] || { echo "revision mismatch for $1"; exit 1; }
  mv "$d" "$N/$1"
}
UPSTREAM=$(sed -n 's/^UPSTREAM_COMMIT = "\(.*\)"/\1/p' scripts/native_inputs.py)
RECIPES=$(sed -n 's/^DEPENDENCY_RECIPES_COMMIT = "\(.*\)"/\1/p' scripts/native-build.py)
stage "prefetch engine sources";   get upstream "$UPSTREAM"; get dependency-recipes "$RECIPES"
stage fetch;                       $P $S fetch
stage openssl
if [ -d Packages/PrinterFileTransfer/Binary/PrinterOpenSSL.xcframework ]; then echo "   already built"
else $P scripts/build-printer-openssl.py --jobs 2; fi
stage "configure-deps";            $P $S configure-deps --platform "$PLATFORM" --jobs 2
stage "prefetch archives";         $P -I local/prefetch-deps.py "build/native/deps-$PLATFORM"
stage deps;                        $P $S deps --platform "$PLATFORM" --jobs 2
stage core;                        $P $S core --platform "$PLATFORM" --jobs 2
stage export;                      $P $S export --platform "$PLATFORM"
stage runtime-link
rm -rf "build/runtime/$PLATFORM-beta"
$P scripts/studio-runtime-link.py prepare --platform "$PLATFORM" --output "build/runtime/$PLATFORM-beta"
stage "source archive"
ARCHIVE=$(sed -n 's/^ *- path: \.\.\/\(Polyform-Slicer-iOS-.*-source\.tar\.gz\)$/\1/p' Studio/project.yml)
TAG=$(git describe --tags --abbrev=0 --match 'v*-beta.*' 2>/dev/null || true)
if [ -n "$ARCHIVE" ] && [ ! -f "$ARCHIVE" ]; then
  curl -fL --retry 8 --retry-all-errors -o "$ARCHIVE" \
    "https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/$TAG/$ARCHIVE"
  curl -fsL "https://github.com/jassimalmaadadi-dotcom/PolyformSlicer/releases/download/$TAG/SHA256SUMS.txt" \
    | grep " $ARCHIVE\$" | shasum -a 256 -c -
fi
stage app;                         $P $S app --platform "$PLATFORM" --configuration Release --overlay "build/runtime/$PLATFORM-beta/StudioRuntimeLink.xcconfig"
stage DONE
