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

# What search engines and link previews are told, the same on every page but
# for its title, address and version. The share picture is the README's.
DESCRIPTION="API docs for MA3 REST API, a free grandMA3 plugin that serves the show over plain HTTP and JSON: read sequences, cues, the patch, timecode shows, media and the pools, and, once allowed on the console, change them, run playback and send commands."
SHARE_ALT="The MA3 REST API plugin's window in grandMA3, running on port 8089"
REPO=https://github.com/garethnunns/ma3-rest-api

# The tags that go first in a page's <head>: $1 its title, $2 its address,
# $3 its canonical address, $4 its version ('' for main), $5 'noindex' to
# keep it out of search results.
head_tags() {
  local title=$1 url=$2 canonical=$3 version=$4 robots=${5:-index,follow}
  local json_version=''
  if [ -n "$version" ]; then json_version=",\"softwareVersion\":\"$version\""; fi
  cat <<EOF
<meta name="description" content="$DESCRIPTION">
<meta name="robots" content="$robots">
<link rel="canonical" href="$canonical">
<meta name="theme-color" content="#000000">
<meta property="og:type" content="website">
<meta property="og:site_name" content="MA3 REST API">
<meta property="og:title" content="$title">
<meta property="og:description" content="$DESCRIPTION">
<meta property="og:url" content="$url">
<meta property="og:image" content="${BASE}share.png">
<meta property="og:image:type" content="image/png">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<meta property="og:image:alt" content="$SHARE_ALT">
<meta property="og:locale" content="en_GB">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="$title">
<meta name="twitter:description" content="$DESCRIPTION">
<meta name="twitter:image" content="${BASE}share.png">
<meta name="twitter:image:alt" content="$SHARE_ALT">
<link rel="icon" type="image/svg+xml" href="favicon.svg">
<link rel="icon" type="image/png" sizes="128x128" href="favicon.png">
<link rel="apple-touch-icon" href="favicon.png">
<script type="application/ld+json">{"@context":"https://schema.org","@type":"SoftwareSourceCode","name":"MA3 REST API","description":"$DESCRIPTION","url":"$BASE","image":"${BASE}share.png","codeRepository":"$REPO","programmingLanguage":"Lua","runtimePlatform":"grandMA3","license":"$REPO/blob/main/LICENSE","author":{"@type":"Person","name":"Gareth Nunns","url":"https://github.com/garethnunns"}$json_version}</script>
EOF
}

# Builds one: $1 the git revision its spec is from, $2 the folder under $out
# ('' for the top), $3 its line, $4 the way up, $5 its title, $6 its
# canonical address, $7 its version, $8 'noindex' to keep it out of search.
build() {
  local revision=$1 folder=$2 line=$3 up=$4 title=$5 canonical=$6 version=$7 robots=${8:-}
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
  head_tags "$title" "$BASE$folder${folder:+/}" "$canonical" "$version" "$robots" > "$work/head.html"
  # The tags go straight after <head>, and the page's own title replaces Redoc's.
  awk -v head="$work/head.html" -v title="$title" '
    !done && /<head>/ { sub(/<head>/, ""); print "<head>"; while ((getline l < head) > 0) print l; done = 1 }
    /<title>[^<]*<\/title>/ { sub(/<title>[^<]*<\/title>/, "<title>" title "</title>") }
    { print }' "$dir/index.html" > "$work/index.html"
  mv "$work/index.html" "$dir/index.html"
  grep -q 'og:image' "$dir/index.html" || { echo "No <head> in $dir/index.html for its tags"; exit 1; }
}

BASE=${DOCS_URL:-https://garethnunns.github.io/ma3-rest-api/}
TAGLINE='grandMA3 over plain HTTP and JSON'

rm -rf "$out"
if [ -n "$latest" ]; then
  build "v$latest" '' "$(versions "The latest release, $latest." '')" '' "MA3 REST API docs - $TAGLINE" "$BASE" "$latest"
else
  build "$main" '' "$(versions 'main, not released yet.' '')" '' "MA3 REST API docs - $TAGLINE" "$BASE" ''
fi
for version in "${releases[@]}"; do
  # The latest's own folder is the same page as the top, so it points there.
  canonical="$BASE$version/"
  if [ "$version" = "$latest" ]; then canonical=$BASE; fi
  build "v$version" "$version" "$(versions "Version $version." '../')" '../' "MA3 REST API $version docs - $TAGLINE" "$canonical" "$version"
done
build "$main" main "$(versions 'main, not released yet: what the next release will have.' '../')" '../' \
  "MA3 REST API docs, not released yet - $TAGLINE" "${BASE}main/" '' 'noindex,follow'

# The picture link previews show, and a sitemap of what's to be found:
# the top and each release, not main.
cp docs/screenshots/share.png "$out/share.png"
{
  echo '<?xml version="1.0" encoding="UTF-8"?>'
  echo '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">'
  echo "  <url><loc>$BASE</loc></url>"
  for version in "${releases[@]}"; do
    if [ "$version" != "$latest" ]; then echo "  <url><loc>$BASE$version/</loc></url>"; fi
  done
  echo '</urlset>'
} > "$out/sitemap.xml"

echo "Built: latest (${latest:-main}), ${releases[*]:-no releases}, main"
