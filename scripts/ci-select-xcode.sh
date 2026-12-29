#!/bin/bash
# Print the path of the newest released Xcode of the wanted major version on
# a GitHub runner. Release candidates and betas are skipped: App Store builds
# must come from a released Xcode.
#
#   scripts/ci-select-xcode.sh 27     # -> /Applications/Xcode_27.2.app
set -euo pipefail

WANTED_MAJOR="${1:?usage: ci-select-xcode.sh <major>}"
APPLICATIONS_DIR="${XCODE_APPLICATIONS_DIR:-/Applications}"

BEST_PATH=""
BEST_VERSION=""
for CANDIDATE in "$APPLICATIONS_DIR"/Xcode*.app; do
    [ -d "$CANDIDATE" ] || continue
    REAL_PATH=$(cd "$CANDIDATE" && pwd -P)
    case "$REAL_PATH" in
        *Release_Candidate*|*[Bb]eta*) continue ;;
    esac
    VERSION=$("$REAL_PATH/Contents/Developer/usr/bin/xcodebuild" -version 2>/dev/null |
        awk '/^Xcode / { print $2 }')
    [ "${VERSION%%.*}" = "$WANTED_MAJOR" ] || continue
    NEWEST=$(printf '%s\n%s\n' "$BEST_VERSION" "$VERSION" | sort -V | tail -1)
    if [ "$NEWEST" != "$BEST_VERSION" ]; then
        BEST_VERSION="$VERSION"
        BEST_PATH="$REAL_PATH"
    fi
done

if [ -z "$BEST_PATH" ]; then
    echo "::error::No released Xcode $WANTED_MAJOR found in $APPLICATIONS_DIR" >&2
    ls -d "$APPLICATIONS_DIR"/Xcode*.app >&2 || true
    exit 1
fi
echo "Using: $BEST_PATH (Xcode $BEST_VERSION)" >&2
echo "$BEST_PATH"
