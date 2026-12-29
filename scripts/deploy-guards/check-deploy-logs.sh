#!/usr/bin/env bash
#
# check-deploy-logs.sh
#
# Static check that no script or workflow can print a secret into the Actions
# log. Run from the root of the repository to check, by the
# deploy-guards workflow on every pull request. It reports, with file and line:
#   - a mutating `aws lambda` call (create-function, update-function-code,
#     update-function-configuration) that neither narrows its answer with a
#     literal --query that leaves out the environment nor sends it to
#     /dev/null: the answer carries the function's whole environment. This rule
#     also reads every other file under .github/ and scripts/;
#   - a secret read (`secretsmanager get-secret-value`, `ssm get-parameter(s)`
#     or `get-parameters-by-path` with --with-decryption) whose answer is not
#     captured in $( ) or redirected;
#   - shell tracing (`set -x`, `set -o xtrace`, `bash -x`), which echoes
#     every expanded command, secrets included;
#   - a dump of the whole environment (`env` or `printenv` on its own,
#     `export -p`, `declare -x`) or of SST secrets (`sst secret list` whose
#     output is not captured in $( )).
# Comment lines are skipped. A line that must stay can end in
# `# deploy-log-ok: <reason>`, except a Lambda call: no comment keeps the
# environment out of the log.

set -euo pipefail

# Every rule reads shell scripts, Makefiles, extensionless files under scripts/
# (hooks and the like) and the workflows, actions and scripts under .github/.
# Those patterns read shell, so JavaScript, TypeScript, Python and documents are
# left out of them; the Lambda rule reads those too when they are under .github/
# or scripts/.
# No mapfile: macOS still ships bash 3.2.
listed="$(git -c core.quotePath=false ls-files -- '*.sh' '*.bash' 'scripts/**' '.github/**' \
	':(glob)**/Makefile' ':(glob)**/makefile' ':(glob)**/GNUmakefile' '*.mk' |
	grep -v -e '^scripts/check-deploy-logs\.sh$' -e '^scripts/deploy-guards/check-deploy-logs\.sh$' || true)"
files=()
others=()
not_shell='\.(m?js|cjs|ts|mts|tsx|py|json|md|txt)$|\.test\.|/__tests__/'
while IFS= read -r f; do
	[ -n "$f" ] || continue
	if [[ "$f" =~ $not_shell ]]; then
		others+=("$f")
	else
		files+=("$f")
	fi
done <<<"$listed"
total=$((${#files[@]} + ${#others[@]}))
if [ "$total" -eq 0 ]; then
	echo "No scripts or workflows to check."
	exit 0
fi

# Joins backslash-continued lines and multi-line bash array literals into
# one command, skips comment lines, and prints file:line:reason per finding.
# An array element that starts a command of its own is judged on its own by
# the Lambda rule, so another command's --query does not narrow a call.
# shellcheck disable=SC2016
program='
	# A query that cannot return the environment.
	function safe(value) {
		gsub(/\[\*\]/, "[]", value)
		return value != "" && value !~ /[$@*`]/ && tolower(value) !~ /environment/
	}
	# Remembers variables that only ever hold such a query, written out in this
	# file, so that --query "$NAME" can be read. Any other assignment to the
	# name rules it out.
	function assigned(cmd,    rest, name, value, quote, whole) {
		rest = cmd
		whole = 1
		sub(/^(readonly|local|export)[ \t]+/, "", rest)
		while (match(rest, /(^|[ \t;&|(])[A-Za-z_][A-Za-z0-9_]*[+]?=/)) {
			name = substr(rest, RSTART, RLENGTH - 1)
			sub(/^[ \t;&|(]/, "", name)
			value = substr(rest, RSTART + RLENGTH)
			quote = substr(value, 1, 1)
			if (whole && RSTART == 1 && (quote == sq || quote == "\"") &&
			    index(substr(value, 2), quote) == length(value) - 1 &&
			    safe(substr(value, 2, length(value) - 2)))
				literal[name] = 1
			else
				other[name] = 1
			whole = 0
			rest = value
		}
	}
	# True when every --query is one that cannot return the environment.
	function narrowed(cmd,    rest, value, quote, end, seen, name) {
		rest = cmd
		seen = 0
		while (match(rest, /--query([ \t]+|=)/)) {
			rest = substr(rest, RSTART + RLENGTH)
			quote = substr(rest, 1, 1)
			if (quote == "\"" || quote == sq) {
				end = index(substr(rest, 2), quote)
				if (end == 0) return 0
				value = substr(rest, 2, end - 1)
			} else {
				value = rest
				sub(/[ \t;|&<>].*$/, "", value)
				sub(/[)"`,]+$/, "", value)
			}
			name = value
			gsub(/^[$][{]?|[}]$/, "", name)
			if (!safe(value) && !((value == "$" name || value == "${" name "}") &&
			    name in literal && !(name in other))) return 0
			seen = 1
		}
		return seen
	}
	# Standard output, not only standard error, goes to /dev/null.
	function discarded(cmd) {
		return cmd ~ /(^|[^0-9&>])1?>>?[ \t]*\/dev\/null/ || cmd ~ /(&>>?|>&)[ \t]*\/dev\/null/
	}
	# How many parentheses the line leaves open, outside quotes and comments.
	function opened(text) {
		gsub("\\\\.|\"([^\"\\\\]|\\\\.)*\"|" sq "[^" sq "]*" sq, "", text)
		sub(/(^|[ \t])#.*$/, "", text)
		return gsub(/\(/, "", text) - gsub(/\)/, "", text)
	}
	# True when an array element is a command line of its own.
	function starts_command(text) {
		sub(/^\[[^]]*\]=/, "", text)
		sub("^[\"" sq "]", "", text)
		sub(/^\$\([ \t]*/, "", text)
		return text ~ /^(aws|"?\$[{]?[A-Za-z_][A-Za-z0-9_]*(\[@\])?[}]?"?)[ \t]+[a-z]/
	}
	function judge(cmd, at,    part, n, i, whole) {
		n = split(cmd, part, "\034")
		whole = cmd
		gsub(/\034/, " ", whole)
		assigned(whole)
		for (i = 1; i <= n; i++)
			if (part[i] ~ /lambda[ \t]+(create-function|update-function-code|update-function-configuration)([^-a-zA-Z0-9]|$)/ &&
			    !narrowed(part[i]) && !discarded(part[i])) {
				printf "%s:%d:lambda\n", file, at
				break
			}
		if (lambda_only || whole ~ /# deploy-log-ok:/) return
		others(whole, at)
	}
	# An array that never closed was not an array: judge its lines one by one.
	function unclosed(    i) {
		if (array) for (i = 1; i <= held; i++) judge(text_of[i], line_of[i])
		buf = ""
		array = 0
	}
	FNR == 1 { unclosed(); file = FILENAME; split("", literal); split("", other) }
	END { unclosed() }
	{
		line = $0
		sub(/^[ \t]+/, "", line)
		if ((buf == "" || array) && line ~ /^#/) next
		if (buf == "" && FILENAME ~ /\.(m?js|cjs|ts|mts|tsx)$/) {
			# Code after a block comment is still code.
			while (line ~ /^\/\*/ && (end = index(substr(line, 3), "*/"))) {
				line = substr(line, end + 4)
				sub(/^[ \t]+/, "", line)
				if (line == "") next
			}
			if (line ~ /^(\/\/|\/\*|\*)/) next
		}
		if (buf == "") { buf = line; start = FNR }
		else { buf = buf (array && starts_command(line) ? "\034" : " ") line }
		if (array) {
			text_of[++held] = line
			line_of[held] = FNR
			depth += opened(line)
			if (depth > 0 && line !~ /^\)/) next
		} else {
			if (line ~ /\\$/) next
			if (line ~ /=\($/) {
				array = 1
				depth = 1
				held = 1
				text_of[1] = line
				line_of[1] = FNR
				next
			}
		}
		if (line ~ /\\$/) { array = 0; next }
		array = 0
		cmd = buf
		buf = ""
		judge(cmd, start)
	}
	function others(cmd, at,    msg) {
		# A message that names a command does not run it.
		msg = (cmd ~ /^(echo|printf)[ \t]/)
		if ((cmd ~ /secretsmanager[ \t]+get-secret-value/ ||
		     (cmd ~ /ssm[ \t]+get-parameters?(-by-path)?([^-a-zA-Z0-9]|$)/ && cmd ~ /--with-decryption/)) &&
		    cmd !~ /\$\(/ && cmd !~ /`/ && cmd !~ />[ \t]*[^ \t&]/)
			printf "%s:%d:secret-read\n", file, at
		if (!msg && (cmd ~ /(^|[;&|( \t])set[ \t]+(-[a-zA-Z]*x[a-zA-Z]*|-o[ \t]+xtrace)([ \t;]|$)/ ||
		    cmd ~ /(^|[;&|( \t"])(ba)?sh[ \t]+-[a-zA-Z]*x[a-zA-Z]*([ \t]|$)/ ||
		    cmd ~ /shell:[ \t]*bash[ \t]+-[a-zA-Z]*x/))
			printf "%s:%d:xtrace\n", file, at
		if (!msg && (cmd ~ /(^|[;&|(][ \t]*|run:[ \t]+)(env|printenv)[ \t]*($|[|;>&])/ ||
		    cmd ~ /(^|[;&|( \t])printenv([ \t]|$)/ ||
		    cmd ~ /(^|[;&|( \t])(export[ \t]+-p|declare[ \t]+-[a-zA-Z]*x)([ \t;|]|$)/ ||
		    (cmd ~ /sst[ \t]+secret[ \t]+list/ && cmd !~ /\$\(/)))
			printf "%s:%d:env-dump\n", file, at
	}
'
# A failing awk must fail the check, so each run is its own assignment.
hits=""
if [ "${#files[@]}" -gt 0 ]; then
	hits="$(LC_ALL=C awk -v sq="'" -v lambda_only=0 "$program" "${files[@]}")"
fi
if [ "${#others[@]}" -gt 0 ]; then
	more="$(LC_ALL=C awk -v sq="'" -v lambda_only=1 "$program" "${others[@]}")"
	hits="$hits${hits:+${more:+
}}$more"
fi

if [ -z "$hits" ]; then
	echo "None of ${total} scripts and workflows can print a secret into the log."
	exit 0
fi

while IFS=: read -r file line reason; do
	case "$reason" in
	lambda) msg="This call prints the function configuration, environment variables included. Add --query FunctionArn --output text (a literal query without the environment), or send the output to /dev/null." ;;
	secret-read) msg="This call prints a secret value. Capture it in \$( ) with --query and --output text, or redirect it." ;;
	xtrace) msg="Shell tracing echoes every expanded command, secrets included. Remove it." ;;
	env-dump) msg="This prints the environment or SST secrets. Print the names you need instead." ;;
	esac
	[ "$reason" = lambda ] || msg="$msg (A line that must stay can end in # deploy-log-ok: <reason>.)"
	echo "::error file=${file},line=${line},title=Secret could reach the deploy log::${msg}"
done <<<"$hits"
exit 1
