#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
default_target="${TMPDIR:-/tmp}/opencode/diff-minimap-svn-fixture"
target=${1:-$default_target}
wc="$target/wc"

if [ ! -d "$wc/.svn" ]; then
    echo "Not a Subversion working copy: $wc" >&2
    echo "Run create.sh first, or pass the target used with create.sh." >&2
    exit 1
fi

svn revert -R "$wc"
svn cleanup "$wc" >/dev/null 2>&1 || true
svn update -q "$wc"

# Re-apply the demo working-copy state.
rm -f "$wc/src/new_feature.py"
cp -R "$script_dir/working/." "$wc/"
svn add --force -q "$wc/src/new_feature.py"
svn delete -q "$wc/src/obsolete.py"

echo "Working copy reset: $wc"
svn status "$wc"
