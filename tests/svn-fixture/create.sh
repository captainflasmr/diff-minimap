#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
default_target="${TMPDIR:-/tmp}/opencode/diff-minimap-svn-fixture"

usage() {
    cat <<EOF
Usage: $0 [--force] [TARGET]

Create a local Subversion repository and working copy for testing
diff-minimap.  TARGET defaults to:
  $default_target

The working copy is left with uncommitted demo changes.  Use
reset.sh TARGET to restore them after testing.
EOF
}

force=0
if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    usage
    exit 0
fi
if [ "${1:-}" = "-f" ] || [ "${1:-}" = "--force" ]; then
    force=1
    shift
fi

target=${1:-$default_target}
if [ -z "$target" ] || [ "$target" = "/" ]; then
    echo "Refusing to use unsafe target: $target" >&2
    exit 1
fi

if ! command -v svn >/dev/null 2>&1 || ! command -v svnadmin >/dev/null 2>&1; then
    echo "This script needs both svn and svnadmin on PATH." >&2
    exit 1
fi

if [ -e "$target" ]; then
    if [ "$force" -eq 1 ]; then
        rm -rf -- "$target"
    else
        echo "Target already exists: $target" >&2
        echo "Use --force to replace it, or run reset.sh to reapply the demo changes." >&2
        exit 1
    fi
fi

mkdir -p "$target"
svnadmin create "$target/repo"
svn checkout -q "file://$target/repo" "$target/wc"
cp -R "$script_dir/baseline/." "$target/wc/"

(
    cd "$target/wc"
    svn add -q src docs whitespace.txt
    svn commit -q -m "Baseline fixture for diff-minimap SVN tests"
)
svn update -q "$target/wc"

"$script_dir/reset.sh" "$target"

echo
echo "SVN fixture ready:"
echo "  repository: file://$target/repo"
echo "  working copy: $target/wc"
