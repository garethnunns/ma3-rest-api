#!/usr/bin/env bash
# Builds the API docs for GitHub Pages into a folder (site/ unless given):
#
#   /           the latest release
#   /<version>/ each release, from its tag's docs/openapi.yaml
#   /main/      what's on main, not released yet
#
# Each is a Redoc page with its spec (openapi.yaml) and the logo as its
# favicon beside it, and its intro starts with which it is and links to the
# others. Every version is built each time, so the site is whole after each
# deploy. Needs git with the tags fetched, and npx.
#
#   scripts/build_docs.sh [site]
set -euo pipefail

out=${1:-site}
redocly=(npx --yes @redocly/cli@2)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Releases with a spec, newest first. (Those before 0.2.0 have none.)
releases=()
for tag in $(git tag -l 'v*' --sort=-v:refname); do
  if git cat-file -e "$tag:docs/openapi.yaml" 2>/dev/null; then releases+=("${tag#v}"); fi
done
latest=${releases[0]:-}

# main as GitHub has it, wherever this was run from (a tag's push checks out
# the tag); what's checked out if there's no origin/main.
main=HEAD
if git rev-parse --verify --quiet origin/main >/dev/null; then main=origin/main; fi

# The line that starts each page's intro: which version it is, and links to
# the others. $1 says which this is; $2 is the way up to the top ('' or '../').
versions() {
  local this=$1 up=$2 links=()
  if [ -n "$latest" ]; then links+=("[latest release](${up:-./})"); fi
  for version in "${releases[@]}"; do links+=("[${version}](${up}${version}/)"); done
  links+=("[main, not released yet](${up}main/)")
  local joined=${links[0]} link
  for link in "${links[@]:1}"; do joined="$joined · $link"; done
  printf '**%s** Versions: %s' "$this" "$joined"
}

# Builds one: $1 the git revision its spec is from, $2 the folder under $out
# ('' for the top), $3 its line, $4 the way up.
build() {
  local revision=$1 folder=$2 line=$3 up=$4
  local dir="$out${folder:+/$folder}"
  mkdir -p "$dir"
  git show "$revision:docs/openapi.yaml" > "$work/openapi.yaml"
  # The line goes first in info.description, a block that starts
  # `  description: |`.
  awk -v line="    $line" '{ print } /^  description: \|$/ && !done { print line; print ""; done = 1 }' \
    "$work/openapi.yaml" > "$work/page.yaml"
  grep -qF -- "$line" "$work/page.yaml" || { echo "No info.description in $revision's spec to put the versions in"; exit 1; }
  "${redocly[@]}" build-docs "$work/page.yaml" --output "$dir/index.html"
  cp "$work/openapi.yaml" "$dir/openapi.yaml"
  cp assets/logo.svg "$dir/favicon.svg"
  cp assets/logo.png "$dir/favicon.png"
  sed -i 's|<head>|<head><link rel="icon" type="image/svg+xml" href="favicon.svg"><link rel="icon" type="image/png" sizes="128x128" href="favicon.png"><link rel="apple-touch-icon" href="favicon.png">|' "$dir/index.html"
  grep -q 'rel="icon"' "$dir/index.html" || { echo "No <head> in $dir/index.html for the favicon"; exit 1; }
}

rm -rf "$out"
if [ -n "$latest" ]; then
  build "v$latest" '' "$(versions "The latest release, $latest." '')" ''
else
  build "$main" '' "$(versions 'main, not released yet.' '')" ''
fi
for version in "${releases[@]}"; do
  build "v$version" "$version" "$(versions "Version $version." '../')" '../'
done
build "$main" main "$(versions 'main, not released yet: what the next release will have.' '../')" '../'

echo "Built: latest (${latest:-main}), ${releases[*]:-no releases}, main"
