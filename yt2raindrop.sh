#!/usr/bin/env bash
# yt2raindrop.sh — Convert a Google Takeout YouTube playlists export into a
# Netscape-format HTML bookmarks file suitable for importing into Raindrop.io.
#
# Usage: ./yt2raindrop.sh <takeout.zip | takeout-dir | playlists-dir> [output.html]
#
# After running, import the HTML in Raindrop: Settings → Import → select file.
# Each CSV becomes its own collection; Raindrop auto-enriches titles/thumbnails.

set -euo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

html_escape() {
  printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g; s/'\''/\&#39;/g'
}

# Strip characters that would corrupt our cache TSV.
sanitize() { printf '%s' "$1" | tr -d '\t\r\n'; }

# Fetch "author<TAB>title" for a video ID via YouTube's oEmbed endpoint.
# Prints the tab-separated pair to stdout; returns non-zero if unavailable.
fetch_meta() {
  local vid=$1
  local resp
  resp=$(curl -fsSL --max-time 10 \
    "https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=${vid}&format=json" \
    2>/dev/null) || return 1
  local title author
  title=$(printf '%s' "$resp" | jq -r '.title // empty')
  author=$(printf '%s' "$resp" | jq -r '.author_name // empty')
  [ -n "$title" ] || return 1
  printf '%s\t%s' "$(sanitize "$author")" "$(sanitize "$title")"
}

[ $# -ge 1 ] || die "usage: $0 <takeout.zip | takeout-dir | playlists-dir> [output.html]"

command -v curl >/dev/null || die "curl not found on PATH"
command -v jq >/dev/null || die "jq not found on PATH (install with: brew install jq)"

input=$1
output=${2:-raindrop-import-$(date +%Y%m%dT%H%M%S).html}
cache_file=.yt2raindrop-cache.tsv
touch "$cache_file"

# Resolve input to a playlists directory.
playlists_dir=""
case "$input" in
  *.zip)
    [ -f "$input" ] || die "not a file: $input"
    command -v unzip >/dev/null || die "unzip not found on PATH"
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' EXIT
    unzip -q "$input" -d "$tmpdir"
    playlists_dir=$(find "$tmpdir" -type d -name playlists -path '*YouTube*' -print -quit)
    [ -n "$playlists_dir" ] || die "no 'YouTube*/playlists' directory inside $input"
    ;;
  *)
    [ -d "$input" ] || die "not a directory: $input"
    if [ -d "$input/playlists" ]; then
      playlists_dir="$input/playlists"
    elif ls "$input"/*.csv >/dev/null 2>&1; then
      playlists_dir="$input"
    else
      # Look a few levels down for a Takeout-style tree.
      playlists_dir=$(find "$input" -type d -name playlists -path '*YouTube*' -print -quit || true)
      [ -n "$playlists_dir" ] || die "no playlists directory or CSVs found under $input"
    fi
    ;;
esac

shopt -s nullglob
csvs=("$playlists_dir"/*.csv)
[ ${#csvs[@]} -gt 0 ] || die "no .csv files in $playlists_dir"

# Write output.
{
  printf '<!DOCTYPE NETSCAPE-Bookmark-file-1>\n'
  printf '<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">\n'
  printf '<TITLE>Bookmarks</TITLE>\n'
  printf '<H1>Bookmarks</H1>\n'
  printf '<DL><p>\n'
} > "$output"

total_videos=0
total_playlists=0

for csv in "${csvs[@]}"; do
  # Skip the Takeout metadata index (columns start with "Playlist ID,...").
  # Real playlist CSVs start with "Video ID,...".
  header=$(head -n 1 "$csv" | tr -d '\r')
  case "$header" in
    Video\ ID,*) ;;
    *) printf '  skipping non-playlist file: %s\n' "$(basename "$csv")" >&2; continue ;;
  esac

  name=$(basename "$csv" .csv)
  # Takeout suffixes playlist CSVs with "-videos"; strip it for the folder name.
  name=${name%-videos}
  escaped=$(html_escape "$name")

  {
    printf '    <DT><H3>%s</H3>\n' "$escaped"
    printf '    <DL><p>\n'
  } >> "$output"

  count=0
  # Skip header row, take first column (video id), strip CR, skip blanks.
  while IFS= read -r vid; do
    [ -n "$vid" ] || continue
    url="https://www.youtube.com/watch?v=${vid}"

    # Cache lookup: lines are "vid<TAB>author<TAB>title".
    cache_hit=$(awk -F'\t' -v v="$vid" '$1 == v { print; exit }' "$cache_file")
    if [ -n "$cache_hit" ]; then
      author=$(printf '%s' "$cache_hit" | awk -F'\t' '{ print $2 }')
      title=$(printf '%s' "$cache_hit" | awk -F'\t' '{ print $3 }')
    elif meta=$(fetch_meta "$vid"); then
      author=$(printf '%s' "$meta" | awk -F'\t' '{ print $1 }')
      title=$(printf '%s' "$meta" | awk -F'\t' '{ print $2 }')
      printf '%s\t%s\t%s\n' "$vid" "$author" "$title" >> "$cache_file"
    else
      author=""
      title=""
      printf '    (unavailable: %s)\n' "$vid" >&2
    fi

    if [ -n "$title" ] && [ -n "$author" ]; then
      label="${author} - ${title}"
    elif [ -n "$title" ]; then
      label="$title"
    else
      label="$url"
    fi

    printf '        <DT><A HREF="%s">%s</A>\n' "$url" "$(html_escape "$label")" >> "$output"
    count=$((count + 1))
  done < <(tail -n +2 "$csv" | tr -d '\r' | awk -F, '{ gsub(/^[ \t]+|[ \t]+$/, "", $1); if ($1 != "") print $1 }')

  printf '    </DL><p>\n' >> "$output"

  printf '  %s: %d\n' "$name" "$count" >&2
  total_videos=$((total_videos + count))
  total_playlists=$((total_playlists + 1))
done

printf '</DL><p>\n' >> "$output"

printf '\nWrote %s (%d playlists, %d videos)\n' "$output" "$total_playlists" "$total_videos" >&2
