#!/usr/bin/env bash
# Check out the commit named in a pin file and refuse a pin that is not on
# the named remote branch. The pin file holds one 40-character SHA and nothing else.
# Usage: checkout-pinned-commit.sh [--fetched] SHA_FILE DEST_DIR REMOTE_URL REMOTE_BRANCH
# --fetched skips the clone. The caller has already fetched REMOTE_BRANCH.
set -euo pipefail

fetched=0
if [[ "${1:-}" == "--fetched" ]]; then
    fetched=1
    shift
fi

if [[ $# -ne 4 ]]; then
    echo "usage: checkout-pinned-commit.sh [--fetched] SHA_FILE DEST_DIR REMOTE_URL REMOTE_BRANCH" >&2
    exit 2
fi

sha_file=$1
dest=$2
url=$3
remote_branch=$4

sha=$(tr -d '[:space:]' < "$sha_file")
if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    echo "::error file=${sha_file}::${sha_file} must hold one full 40-character commit SHA" >&2
    exit 1
fi

# actions/checkout stores the job token as a local http extraheader on this
# repository. A new clone does not read that config, so a private pin asks
# for a username. Hand the header to git through the environment for this
# clone and its fetch. The pin checkout's own git config stays without it.
# A caller that already fetched the branch (--fetched) has authenticated
# that fetch itself and then cleared its credential.
if [[ "$fetched" -eq 0 ]]; then
    if header=$(git config --local --get 'http.https://github.com/.extraheader' 2>/dev/null) && [[ -n "$header" ]]; then
        export GIT_CONFIG_COUNT=1
        export GIT_CONFIG_KEY_0='http.https://github.com/.extraheader'
        export GIT_CONFIG_VALUE_0="$header"
    fi
    unset header

    rm -rf "$dest"
    git clone --filter=blob:none --no-checkout "$url" "$dest"
    git -C "$dest" fetch origin "$remote_branch"
fi
origin=$(git -C "$dest" remote get-url origin)
case "$origin" in
    "$url"|"$url"/) ;;
    *x-access-token*|*@*)
        echo "::error file=${sha_file}::pin remote keeps a credential" >&2
        exit 1
        ;;
    *)
        echo "::error file=${sha_file}::pin remote is not ${url}" >&2
        exit 1
        ;;
esac
if ! git -C "$dest" merge-base --is-ancestor "$sha" "origin/${remote_branch}"; then
    echo "::error file=${sha_file}::${sha} is not on ${remote_branch}" >&2
    exit 1
fi
git -C "$dest" checkout --detach "$sha"
