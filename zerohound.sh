#!/usr/bin/env bash
# bh_t0_match.sh - match a username wordlist against BloodHound collection data
# and print users that are privileged / Tier 0.
#
# Works on SharpHound/BloodHound (legacy + CE) JSON or ZIPs in a folder.
# Privileged = (recursive) member of a Tier 0-ish group, built-in RID 500/502,
#              system_tags admin_tier_0 (if present), or adminCount=1.
# Requires: jq, awk (unzip only if the folder contains zips)

set -euo pipefail

usage() {
  cat <<EOF
Usage: $0 -d <bloodhound_dir> -w <usernames.txt> [-a] [-o out.tsv]
  -d  folder with SharpHound/BloodHound .json and/or .zip files
  -w  wordlist of usernames (one per line, with or without @domain)
  -a  show ALL wordlist matches (non-privileged too), with a PRIV column
  -o  also save output to file
EOF
  exit 1
}

DIR="" WL="" ALL=0 OUT=""
while getopts "d:w:ao:h" o; do
  case $o in
    d) DIR=$OPTARG ;;
    w) WL=$OPTARG ;;
    a) ALL=1 ;;
    o) OUT=$OPTARG ;;
    *) usage ;;
  esac
done
[[ -d "$DIR" && -f "$WL" ]] || usage
command -v jq >/dev/null || { echo "[-] jq is required" >&2; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Unzip any zips, copy loose JSON, strip UTF-8 BOMs
n=0
while IFS= read -r -d '' z; do
  n=$((n+1)); mkdir -p "$TMP/z$n"
  unzip -oq "$z" -d "$TMP/z$n" || echo "[!] could not unzip $z" >&2
done < <(find "$DIR" -type f -iname '*.zip' -print0)

n=0
while IFS= read -r -d '' j; do
  n=$((n+1)); cp "$j" "$TMP/loose_${n}_$(basename "$j")"
done < <(find "$DIR" -type f -iname '*.json' -print0)

mapfile -d '' FILES < <(find "$TMP" -type f -iname '*.json' -print0)
[[ ${#FILES[@]} -gt 0 ]] || { echo "[-] no JSON found in $DIR" >&2; exit 1; }
for f in "${FILES[@]}"; do sed -i '1s/^\xEF\xBB\xBF//' "$f"; done

read -r -d '' JQPROG <<'EOF' || true
def expand($set; $groups):
  ([ $groups[] | select(.ObjectIdentifier | IN($set[]))
     | .Members[]? | select(.ObjectType=="Group") | .ObjectIdentifier ]) as $new
  | (($set + $new) | unique) as $n
  | if ($n|length) == ($set|length) then $set else expand($n; $groups) end;

[ .[] | select(.meta.type=="groups") | .data[] ] as $groups
| [ $groups[] | select(.ObjectIdentifier | test("-(512|518|519|544|548|549|550|551)$"))
    | .ObjectIdentifier ] as $seed
| expand($seed | unique; $groups) as $t0
| ( [ $groups[] | select(.ObjectIdentifier | IN($t0[]))
      | (.Properties.name // .ObjectIdentifier) as $gn
      | .Members[]? | select(.ObjectType=="User")
      | {sid: .ObjectIdentifier, grp: $gn} ]
    | group_by(.sid)
    | map({key: .[0].sid, value: (map(.grp) | unique | join(";"))})
    | from_entries ) as $map
| .[] | select(.meta.type=="users") | .data[]
| .ObjectIdentifier as $sid | .Properties as $p
| ($p.name // "") as $name
| ($map[$sid] // "") as $grps
| (if ($sid | test("-(500|502)$")) then "builtin-RID" else "" end) as $rid
| (if (($p.system_tags // "") | test("admin_tier_0")) then "tag:admin_tier_0" else "" end) as $tag
| (if (($p.pwdlastset // 0) > 0) then (($p.pwdlastset | floor) | todate | .[0:10]) else "n/a" end) as $pls
| [ ($name | split("@")[0] | ascii_downcase),
    $name,
    ($p.enabled // false),
    ($p.admincount // false),
    ($p.hasspn // false),
    ($p.pwdneverexpires // false),
    $pls,
    ([$grps, $rid, $tag] | map(select(. != "")) | join(";")) ]
| @tsv
EOF

run() {
  jq -s -r "$JQPROG" "${FILES[@]}" | awk -F'\t' -v all="$ALL" '
    BEGIN { OFS="\t"; print "USER","ENABLED","ADMINCOUNT","SPN","PWDNEVEREXP","PWDLASTSET","PRIV","REASON" }
    NR==FNR {
      gsub(/\r/, ""); sub(/@.*/, "")
      if ($0 != "") w[tolower($0)] = 1
      next
    }
    ($1 in w) {
      reason = $8
      priv = (reason != "") ? "T0" : (($4 == "true") ? "adminCount" : "")
      if (priv == "adminCount") reason = "adminCount=1, no T0 group found (orphaned?)"
      if (priv != "" || all == 1) print $2, $3, $4, $5, $6, $7, (priv == "" ? "-" : priv), reason
    }' "$WL" -
}

if command -v column >/dev/null; then
  if [[ -n "$OUT" ]]; then run | tee "$OUT" | column -t -s $'\t'; else run | column -t -s $'\t'; fi
else
  if [[ -n "$OUT" ]]; then run | tee "$OUT"; else run; fi
fi
