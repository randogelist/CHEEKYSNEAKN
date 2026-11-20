#!/usr/bin/env bash
set -euo pipefail

id=23820713
api="https://zenodo.org/api/records/$id"
dest="zenodo/$id"
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT

fetch() {
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --connect-timeout 20 --max-time 300 \
    --user-agent 'CHEEKYSNEAKN/1.0 (+https://github.com/randogelist/CHEEKYSNEAKN)' \
    --output "$2" "$1"
}

matches() {
  local path=$1 expected_size=$2 expected_md5=$3 digest
  [[ -f "$path" && $(stat -c %s -- "$path") == "$expected_size" ]] || return 1
  digest=$(md5sum < "$path") || return 1
  [[ ${digest%% *} == "$expected_md5" ]]
}

fetch "$api" "$stage/record.json"
# Zenodo serves both its legacy file array and the InvenioRDM entries format.
jq -ce --arg id "$id" '
  if (.id | tostring) != $id then error("Unexpected Zenodo record ID") else . end
  | .files | if type == "array" then . else [.entries[]?] end
  | if length == 0 then error("No downloadable files in this record") else .[] end
' "$stage/record.json" > "$stage/entries"

mkdir "$stage/files"
while IFS= read -r entry; do
  name=$(jq -er '.key | select(type == "string" and length > 0 and
    (. == "." or . == ".." or (ascii_downcase | startswith(".git")) or test("[/[:cntrl:]]")) == false)' <<< "$entry")
  size=$(jq -er '.size | select(type == "number" and . >= 0 and . == floor)' <<< "$entry")
  if (( size > 104857600 )); then
    echo "Exceeds GitHub's single-file Git limit: $name ($size bytes)" >&2
    exit 1
  fi
  checksum=$(jq -er '.checksum | select(test("^md5:[0-9a-fA-F]{32}$")) | ascii_downcase' <<< "$entry")
  encoded=$(jq -nr --arg key "$name" '$key | @uri')
  file="$stage/files/$name"
  if matches "$dest/files/$name" "$size" "${checksum#md5:}"; then
    cp -- "$dest/files/$name" "$file"
  else
    fetch "$api/files/$encoded/content" "$file"
    if ! matches "$file" "$size" "${checksum#md5:}"; then
      echo "Zenodo size or checksum mismatch: $name" >&2
      exit 1
    fi
  fi
  printf 'Verified %s (%s bytes, %s)\n' "$name" "$size" "$checksum"
done < "$stage/entries"

mkdir -p "$dest"
cp -R -- "$stage/files" "$stage/record.json" "$dest/"
