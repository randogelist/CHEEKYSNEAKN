#!/usr/bin/env bash
set -euo pipefail

readonly owner_id=1888593
readonly creator='Suchan, Simon'
readonly api='https://zenodo.org/api/records'
readonly root='zenodo'
readonly page_size=25
readonly max_file_size=104857600
readonly user_agent='CHEEKYSNEAKN/2.0 (+https://github.com/randogelist/CHEEKYSNEAKN)'
readonly query="metadata.creators.person_or_org.name:\"$creator\""

stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
mkdir -p "$stage/search" "$stage/export"
: > "$stage/hits.jsonl"
: > "$stage/profile-records.jsonl"

fetch() {
  curl --fail --silent --show-error --location --compressed \
    --proto '=https' --proto-redir '=https' \
    --connect-timeout 20 --max-time 300 \
    --retry 5 --retry-delay 2 --retry-all-errors \
    --user-agent "$user_agent" \
    --output "$2" "$1"
}

matches() {
  local path=$1 expected_size=$2 expected_md5=$3 actual_size digest
  [[ -f "$path" ]] || return 1
  actual_size=$(stat -c %s -- "$path") || return 1
  [[ $actual_size == "$expected_size" ]] || return 1
  digest=$(md5sum -- "$path") || return 1
  [[ ${digest%% *} == "$expected_md5" ]]
}

urlencode() {
  jq -rn --arg value "$1" '$value | @uri'
}

encoded_query=$(urlencode "$query")
expected_total=''
page=1

while :; do
  page_json="$stage/search/page-$page.json"
  search_url="$api?q=$encoded_query&size=$page_size&page=$page&all_versions=false&sort=mostrecent"
  fetch "$search_url" "$page_json"

  jq -e '(.hits.hits | type == "array") and
    ((.hits.total | if type == "object" then .value else . end) | type == "number")' \
    "$page_json" > /dev/null

  total=$(jq -er '.hits.total | if type == "object" then .value else . end
    | select(. >= 0 and . == floor)' "$page_json")
  if [[ -z $expected_total ]]; then
    expected_total=$total
  elif [[ $total != "$expected_total" ]]; then
    echo "Zenodo search changed while it was being paginated ($expected_total -> $total records)." >&2
    exit 1
  fi

  jq -c '.hits.hits[]?' "$page_json" >> "$stage/hits.jsonl"
  seen=$(wc -l < "$stage/hits.jsonl")
  seen=${seen//[[:space:]]/}
  if (( seen >= expected_total )); then
    break
  fi

  page_count=$(jq -r '.hits.hits | length' "$page_json")
  if (( page_count == 0 )); then
    echo "Zenodo pagination ended after $seen of $expected_total records." >&2
    exit 1
  fi
  ((page += 1))
  if (( page > 1000 )); then
    echo 'Refusing to paginate more than 1000 Zenodo result pages.' >&2
    exit 1
  fi
done

if (( expected_total == 0 )); then
  echo "No Zenodo records matched creator $creator." >&2
  exit 1
fi

jq -sc 'sort_by(.id | tonumber) | unique_by(.id | tostring)' \
  "$stage/hits.jsonl" > "$stage/hits.json"
unique_total=$(jq -r 'length' "$stage/hits.json")
if (( unique_total != expected_total )); then
  echo "Zenodo returned $expected_total hits but only $unique_total unique record IDs." >&2
  exit 1
fi

matched=0
while IFS= read -r hit; do
  id=$(jq -er '.id | tostring | select(test("^[0-9]+$"))' <<< "$hit")
  raw="$stage/record-$id.json"
  printf '%s\n' "$hit" > "$raw"

  if ! jq -e '.owners | type == "array"' "$raw" > /dev/null 2>&1; then
    fetch "$api/$id" "$raw"
  fi

  jq -e --arg id "$id" '(.id | tostring) == $id' "$raw" > /dev/null

  if ! jq -e --arg owner "$owner_id" '
      ((.owners // []) | any(.[]; (.id | tostring) == $owner))
    ' "$raw" > /dev/null; then
    echo "Skipping record $id: it is not owned by Zenodo profile $owner_id."
    continue
  fi

  if ! jq -e --arg creator "$creator" '
      ((.metadata.creators // [])
        | any(.[]; ((.name // .person_or_org.name // "") == $creator)))
    ' "$raw" > /dev/null; then
    echo "Skipping record $id: the exact creator name is not present."
    continue
  fi

  resource_type=$(jq -r '.metadata.resource_type.type // .metadata.upload_type // ""' "$raw")
  if [[ $resource_type != publication ]]; then
    echo "Skipping non-publication record $id ($resource_type)."
    continue
  fi

  access=$(jq -r '.metadata.access_right // .access.files // .access.status // "unknown"' "$raw")
  case "$access" in
    open|public) ;;
    *)
      echo "Publication $id is not openly downloadable (access: $access)." >&2
      exit 1
      ;;
  esac

  record_dir="$stage/export/$id"
  mkdir -p "$record_dir/files"
  jq 'del(.stats)' "$raw" > "$record_dir/record.json"

  entries="$stage/entries-$id.jsonl"
  jq -ce '
      .files
      | if type == "array" then .
        elif type == "object" and (.entries | type == "object") then [.entries[]]
        else error("Unsupported Zenodo files representation")
        end
      | if length == 0 then error("No downloadable files") else .[] end
    ' "$raw" > "$entries"

  while IFS= read -r entry; do
    name=$(jq -er '.key | select(type == "string" and length > 0 and
      (. == "." or . == ".." or (ascii_downcase | startswith(".git")) or
       test("[/\\\\[:cntrl:]]")) == false)' <<< "$entry")
    size=$(jq -er '.size | select(type == "number" and . >= 0 and . == floor)' <<< "$entry")
    if (( size > max_file_size )); then
      echo "Exceeds GitHub's single-file Git limit: $name ($size bytes)" >&2
      exit 1
    fi
    checksum=$(jq -er '.checksum
      | select(type == "string" and test("^md5:[0-9a-fA-F]{32}$"))
      | ascii_downcase' <<< "$entry")
    encoded_name=$(urlencode "$name")
    file="$record_dir/files/$name"

    if matches "$root/$id/files/$name" "$size" "${checksum#md5:}"; then
      cp -- "$root/$id/files/$name" "$file"
    else
      fetch "$api/$id/files/$encoded_name/content" "$file"
      if ! matches "$file" "$size" "${checksum#md5:}"; then
        echo "Zenodo size or checksum mismatch: record $id, file $name" >&2
        exit 1
      fi
    fi
    printf 'Verified %s/%s (%s bytes, %s)\n' "$id" "$name" "$size" "$checksum"
  done < "$entries"

  jq -c '
      def file_entries:
        .files | if type == "array" then . else [.entries[]?] end;
      {
        id: (.id | tostring),
        doi: (.doi // .pids.doi.identifier // .metadata.doi // null),
        title: (.metadata.title // .title),
        modified: (.modified // .updated // null),
        resource_type: (.metadata.resource_type.subtype // .metadata.resource_type.type // null),
        files: ([file_entries[] | {key, size, checksum}] | sort_by(.key))
      }
    ' "$raw" >> "$stage/profile-records.jsonl"
  ((matched += 1))
done < <(jq -c '.[]' "$stage/hits.json")

if (( matched == 0 )); then
  echo "The creator search returned no owned publication records for profile $owner_id." >&2
  exit 1
fi

jq -s --arg owner "$owner_id" --arg creator "$creator" --arg query "$query" '
    sort_by(.id | tonumber) as $records
    | {
        schema_version: 1,
        zenodo_owner_id: ($owner | tonumber),
        creator: $creator,
        search_query: $query,
        all_versions: false,
        record_count: ($records | length),
        records: $records
      }
  ' "$stage/profile-records.jsonl" > "$stage/export/profile.json"

rm -rf -- "$root"
mv -- "$stage/export" "$root"
printf 'Staged %s verified Zenodo publication records in %s/.\n' "$matched" "$root"
