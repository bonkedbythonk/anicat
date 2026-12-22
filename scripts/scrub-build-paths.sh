#!/usr/bin/env bash
# Removes the build machine's home folder from a bundle that is about to be
# shipped. Run before codesign: it rewrites the binaries.
#
#   bash scripts/scrub-build-paths.sh path/to/App.app
#
# Released binaries carried thousands of such paths: debug-map entries (strip),
# and source locations that Rust panics and MPVKit's prebuilt libraries keep
# as plain strings, which no compiler flag here reaches (overwritten, same
# length, so offsets hold). Any user name, not only this machine's: the
# prebuilt libraries carry the one they were built under.
set -euo pipefail

APP="${1:?usage: scrub-build-paths.sh <app bundle>}"
LEAK='/Users/[A-Za-z0-9_.-]+/(\.cargo|Documents|work)/|/worktrees/'

while IFS= read -r -d '' f; do
    case "$(file -b "$f")" in Mach-O*) ;; *) continue ;; esac
    strip -S "$f" 2> >(grep -v -e 'invalidate the code signature' -e 'already stripped' >&2)
    perl -0777 -pi -e 's{/Users/\K(?!x+/)[\w.-]+(?=/(?:\.cargo|Documents|work)/)}{"x" x length $&}ge' "$f"
done < <(find "$APP" -type f -print0)

# A match inside a binary has to count, and the list decides, not the exit
# status: `find` reports failure when any one batch of files is clean.
LEFT="$(find "$APP" -type f -exec env LC_ALL=C grep -a -l -E -e "$LEAK" {} + || true)"
# The rewritten paths still match the pattern; only other names are leaks.
if [ -n "$LEFT" ]; then
    LEFT="$(while IFS= read -r f; do
        LC_ALL=C grep -a -o -E -e "$LEAK" "$f" | grep -q -v -E '^/Users/x+/' && echo "$f"
    done <<<"$LEFT" || true)"
fi
if [ -n "$LEFT" ]; then
    echo "scrub-build-paths: build paths are still in:" >&2
    echo "$LEFT" >&2
    exit 1
fi
