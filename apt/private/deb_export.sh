#!/usr/bin/env bash
set -o pipefail -o errexit -o nounset

readonly bsdtar="$1"
readonly coreutils="$2"
readonly archive="$3"
readonly output_dir="$4"
readonly patterns_file="$5"
readonly output_members_file="$6"

# Stage the selected files and their hardlink targets together, then move
# just the declared outputs. The other targets can have arbitrary paths.
staging=$("$coreutils" mktemp -d "$output_dir/.deb-export.XXXXXXXXXX")
trap '"$coreutils" rm -rf -- "$staging"' EXIT

"$bsdtar" -xf "$archive" -C "$staging" --null -T "$patterns_file"
while IFS= read -r -d '' member; do
    "$coreutils" mv -fT -- "$staging/$member" "$output_dir/$member"
done < "$output_members_file"
