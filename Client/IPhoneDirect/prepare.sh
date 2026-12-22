#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
rev=49e95846aede47a819177fcd51fcfbf92f1087a1
url=https://github.com/jkcoxson/idevice
patch="$PWD/patches/idevice.patch"
dest=vendor/idevice
mkdir -p vendor
stage="$(mktemp -d vendor/.prepare.XXXXXXXX)"
trap 'rm -rf "$stage"' EXIT

# Keep the repository separate so an existing vendor tree can be checked in full.
repo=vendor/.idevice.git
if [[ ! -d "$repo" ]]; then
    git init --bare -q "$repo"
fi
export GIT_NO_REPLACE_OBJECTS=1
if ! git --git-dir="$repo" cat-file -e "$rev^{commit}" 2>/dev/null; then
    git --git-dir="$repo" fetch --no-tags --depth=1 "$url" "$rev"
    [[ "$(git --git-dir="$repo" rev-parse FETCH_HEAD)" == "$rev" ]]
fi
[[ "$(git --git-dir="$repo" rev-parse --verify "$rev^{commit}")" == "$rev" ]]
mkdir "$stage/src"
git -c core.autocrlf=false --git-dir="$repo" archive "$rev" | tar -x -C "$stage/src"
matches() {
    [[ -d "$dest" && ! -L "$dest" ]] &&
        git -c core.autocrlf=false diff --no-index --no-ext-diff --exit-code \
            --ignore-cr-at-eol -- "$stage/src" "$dest" >/dev/null
}
apply_patch() (
    cd "$1"
    # Stop Git from finding the enclosing application worktree.
    export GIT_CEILING_DIRECTORIES="$(cd .. && pwd -P)"
    git apply --check "$patch"
    git apply "$patch"
)
if [[ ! -e "$dest" && ! -L "$dest" ]]; then
    apply_patch "$stage/src"
    mv "$stage/src" "$dest"
elif matches; then
    apply_patch "$dest"
else
    apply_patch "$stage/src"
    matches || {
        echo "Unexpected vendor/idevice contents. Refusing to overwrite local changes." >&2
        exit 1
    }
fi
