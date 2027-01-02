#!/usr/bin/env bash
# require-deploy-values.sh
#
# RDV_NAMES lists environment variables, separated by white space. Fails when
# the list is empty, when an entry is not a name, or when a named variable is
# empty or unset. Prints names only, never a value.
set -euo pipefail
export LC_ALL=C # [A-Z] means A to Z only

read -r -d '' -a names <<<"${RDV_NAMES:-}" || true
if [ "${#names[@]}" -eq 0 ]; then
	echo "::error title=No deploy values named::The names input is empty, so nothing would be checked."
	exit 1
fi

# An entry that is not a name may be a value passed by mistake: give its
# position, not its text.
position=0
for name in "${names[@]}"; do
	position=$((position + 1))
	if ! [[ "$name" =~ ^[A-Z_][A-Z0-9_]*$ ]]; then
		echo "::error title=Bad deploy value name::Entry ${position} of the names input is not an environment variable name (A-Z, 0-9 and _, not starting with a digit)."
		exit 1
	fi
done

missing=0
for name in "${names[@]}"; do
	if [ -z "${!name:-}" ]; then
		echo "::error title=Missing deploy credential::${name} is empty or unreadable. Nothing was changed."
		missing=1
	fi
done
[ "$missing" = 0 ] || exit 1
echo "Every value the deploy needs is present."
