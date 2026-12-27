#!/usr/bin/env bash
#
# check-deploy-logs.sh
#
# Static check that no script or workflow can print a secret into the Actions
# log. Run from the root of the repository to check, by the
# deploy-guards workflow on every pull request. It reports, with file and line:
#   - a mutating `aws lambda` call (create-function, update-function-code,
#     update-function-configuration) that neither narrows its answer with
#     --query or --output text nor sends it to /dev/null: the answer carries
#     the function's whole environment;
#   - a secret read (`secretsmanager get-secret-value`, `ssm get-parameter(s)`
#     or `get-parameters-by-path` with --with-decryption) whose answer is not
#     captured in $( ) or redirected;
#   - shell tracing (`set -x`, `set -o xtrace`, `bash -x`), which echoes
#     every expanded command, secrets included;
#   - a dump of the whole environment (`env` or `printenv` on its own,
#     `export -p`, `declare -x`) or of SST secrets (`sst secret list` whose
#     output is not captured in $( )).
# Comment lines are skipped. A line that must stay can end in
# `# deploy-log-ok: <reason>`.

set -euo pipefail

# Shell scripts, extensionless files under scripts/ (hooks and the like) and
# workflows. JavaScript, TypeScript and Python are left out: these patterns
# read shell.
# No mapfile: macOS still ships bash 3.2.
files=()
while IFS= read -r f; do files+=("$f"); done < <(git ls-files -- '*.sh' '*.bash' 'scripts/**' '.github/workflows/*.yml' '.github/workflows/*.yaml' |
	grep -Ev '\.(m?js|cjs|ts|mts|tsx|py|json|md|txt)$' |
	grep -v -e '\.test\.' -e '/__tests__/' -e '^scripts/check-deploy-logs\.sh$' -e '^scripts/deploy-guards/check-deploy-logs\.sh$' || true)
if [ "${#files[@]}" -eq 0 ]; then
	echo "No scripts or workflows to check."
	exit 0
fi

# Joins backslash-continued lines and multi-line bash array literals into
# one command, skips comment lines, and prints file:line:reason per finding.
hits="$(awk '
	FNR == 1 { buf = ""; array = 0 }
	{
		line = $0
		sub(/^[ \t]+/, "", line)
		if (buf == "" && line ~ /^#/) next
		if (buf == "") { buf = line; start = FNR } else { buf = buf " " line }
		if (line ~ /\\$/) next
		if (!array && line ~ /=\($/) { array = 1; next }
		if (array && line !~ /^\)/) next
		array = 0
		cmd = buf
		buf = ""
		if (cmd ~ /# deploy-log-ok:/) next
		# A message that names a command does not run it.
		msg = (cmd ~ /^(echo|printf)[ \t]/)
		if (cmd ~ /lambda[ \t]+(create-function|update-function-code|update-function-configuration)([^-a-zA-Z0-9]|$)/ &&
		    cmd !~ /--query|--output[ \t]+text|>[ \t]*\/dev\/null/)
			printf "%s:%d:lambda\n", FILENAME, start
		if ((cmd ~ /secretsmanager[ \t]+get-secret-value/ ||
		     (cmd ~ /ssm[ \t]+get-parameters?(-by-path)?([^-a-zA-Z0-9]|$)/ && cmd ~ /--with-decryption/)) &&
		    cmd !~ /\$\(/ && cmd !~ /`/ && cmd !~ />[ \t]*[^ \t&]/)
			printf "%s:%d:secret-read\n", FILENAME, start
		if (!msg && (cmd ~ /(^|[;&|( \t])set[ \t]+(-[a-zA-Z]*x[a-zA-Z]*|-o[ \t]+xtrace)([ \t;]|$)/ ||
		    cmd ~ /(^|[;&|( \t"])(ba)?sh[ \t]+-[a-zA-Z]*x[a-zA-Z]*([ \t]|$)/ ||
		    cmd ~ /shell:[ \t]*bash[ \t]+-[a-zA-Z]*x/))
			printf "%s:%d:xtrace\n", FILENAME, start
		if (!msg && (cmd ~ /(^|[;&|(][ \t]*|run:[ \t]+)(env|printenv)[ \t]*($|[|;>&])/ ||
		    cmd ~ /(^|[;&|( \t])printenv([ \t]|$)/ ||
		    cmd ~ /(^|[;&|( \t])(export[ \t]+-p|declare[ \t]+-[a-zA-Z]*x)([ \t;|]|$)/ ||
		    (cmd ~ /sst[ \t]+secret[ \t]+list/ && cmd !~ /\$\(/)))
			printf "%s:%d:env-dump\n", FILENAME, start
	}
' "${files[@]}")"

if [ -z "$hits" ]; then
	echo "None of ${#files[@]} scripts and workflows can print a secret into the log."
	exit 0
fi

while IFS=: read -r file line reason; do
	case "$reason" in
	lambda) msg="This call prints the function configuration, environment variables included. Add --query FunctionArn --output text, or send the output to /dev/null." ;;
	secret-read) msg="This call prints a secret value. Capture it in \$( ) with --query and --output text, or redirect it." ;;
	xtrace) msg="Shell tracing echoes every expanded command, secrets included. Remove it." ;;
	env-dump) msg="This prints the environment or SST secrets. Print the names you need instead." ;;
	esac
	echo "::error file=${file},line=${line},title=Secret could reach the deploy log::${msg} (A line that must stay can end in # deploy-log-ok: <reason>.)"
done <<<"$hits"
exit 1
