#!/usr/bin/env bash
#
# guard-deploy-log.sh COMMAND [ARG...]
#
# Runs one deploy command and keeps secret-bearing AWS answers out of the
# Actions log. An `aws lambda` create or update call
# answers with the whole function configuration, environment variables
# included; Secrets Manager and SSM answer with secret values. The deploy
# scripts narrow every such call; this is the tripwire for the day one does
# not.
#
# Output is passed through line by line until a line carries one of these
# markers:
#   "Variables"      the Lambda environment in a function configuration
#   "SecretString"   a Secrets Manager value
#   "SecretBinary"   a Secrets Manager value
#   "SecureString"   an SSM SecureString parameter (its Type precedes its Value)
#   -----BEGIN ... PRIVATE KEY-----
# That line and everything after it are withheld, the step reports why, and
# the step fails even if the command itself succeeded, so the deploy counts as
# failed (and the workflow's rollback runs) instead of quietly passing.
# Otherwise it exits with the command's own status.

set -uo pipefail

if [ "$#" -eq 0 ]; then
	echo "usage: guard-deploy-log.sh COMMAND [ARG...]" >&2
	exit 2
fi

tripped="$(mktemp)"
trap 'rm -f "$tripped"' EXIT

"$@" 2>&1 | while IFS= read -r line || [ -n "$line" ]; do
	if [ -s "$tripped" ]; then
		continue
	fi
	case "$line" in
	*'"Variables"'* | *'"SecretString"'* | *'"SecretBinary"'* | *'"SecureString"'* | *'-----BEGIN '*'PRIVATE KEY-----'*)
		echo tripped >"$tripped"
		echo "::error title=Secret in the deploy output::A command printed a Lambda environment, a secret value or a private key. That output and everything after it were withheld from this log. Narrow the call that printed it with --query and --output text, or send its output to /dev/null."
		;;
	*)
		printf '%s\n' "$line"
		;;
	esac
done
status="${PIPESTATUS[0]}"

if [ -s "$tripped" ]; then
	exit 1
fi
exit "$status"
