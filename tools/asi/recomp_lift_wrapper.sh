#!/bin/bash
# macIV: the Liberty Pro Max Builder runs kit/bin/recomp_lift to translate
# GTAIV.exe. Installed in its place (the real one is recomp_lift.real), this
# also translates the ASI/DLL mods tools/asi/asi_prepare.py prepared, listed
# in kit/asi/lift.args, and adds their code to the kit's recipe.json.
here="$(cd "$(dirname "$0")" && pwd)"
kit="$(dirname "$here")"
real="$here/recomp_lift.real"
args_file="$kit/asi/lift.args"

if [ ! -s "$args_file" ]; then
	exec "$real" "$@"
fi

extra=()
while IFS= read -r line || [ -n "$line" ]; do
	[ -n "$line" ] && extra+=("$line")
done < "$args_file"

out="generated"
prev=""
for a in "$@"; do
	[ "$prev" = "--out" ] && out="$a"
	prev="$a"
done

echo "macIV: translating GTAIV.exe with $((${#extra[@]} / 4)) ASI/DLL mod module(s)"
"$real" "$@" "${extra[@]}" || exit $?
exec /usr/bin/python3 "$kit/asi/asi_recipe.py" --kit "$kit" --generated "$out"
