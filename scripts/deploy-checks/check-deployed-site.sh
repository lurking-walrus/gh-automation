#!/usr/bin/env bash
# check-deployed-site.sh
#
# Fails unless the deployed site serves / and one of its /_next/static assets
# with 2xx. The address is SITE_URL, else the url in .sst/outputs.json (in the
# working directory), else the last "url:" line of $RUNNER_TEMP/sst-deploy.txt.
# Writes url=<address> to $GITHUB_OUTPUT.
set -euo pipefail

url="${SITE_URL:-}"
if [ -z "$url" ]; then
	url="$(node -e 'try { process.stdout.write(String(require("./.sst/outputs.json").url || "")) } catch {}' || true)"
fi
if [ -z "$url" ]; then
	# `|| true`: no match must reach the error below, not end the script here.
	url="$(grep -oE '^[[:space:]]*url: https://[^[:space:]]+' "$RUNNER_TEMP/sst-deploy.txt" 2>/dev/null | tail -n 1 | sed -E 's/^[[:space:]]*url: //' || true)"
fi
url="${url%/}"
if [ -z "$url" ]; then
	echo "::error::sst deploy reported no url output, so the deployed site cannot be checked"
	exit 1
fi
# One http(s) address: anything else could become a curl option or a second output.
if ! [[ "$url" =~ ^https?://[^[:space:]]+$ ]]; then
	echo "::error::The address of the deployed site is not a single http or https URL, so it cannot be checked"
	exit 1
fi
echo "url=$url" >>"$GITHUB_OUTPUT"

page="$RUNNER_TEMP/home.html"
# `answered` stays empty only if a proxy refused every request (403 or 407 to
# the CONNECT), so the site was never asked. Anything else, a proxy that cannot
# reach the site included, is the site failing.
answered="" refused=""
# Sets `code` to the status of $1 (body in $2).
check() {
	local out
	out="$(curl -sS -L --max-time 30 -o "$2" -w '%{http_code} %{http_connect}' "$1" || true)"
	code="${out%% *}"
	case "${out#* }" in
	403 | 407) refused="${out#* }" ;;
	*) answered=true ;;
	esac
}

for i in 1 2 3 4 5 6; do
	rm -f "$page"
	check "$url/" "$page"
	page_code="$code"
	# No page, or a page with no asset, is a failed attempt.
	asset="$(grep -oE '/_next/static/[A-Za-z0-9._~%/-]+\.(js|css)' "$page" 2>/dev/null | head -n 1 || true)"
	asset_code=none
	if [ -n "$asset" ]; then
		check "$url$asset" /dev/null
		asset_code="$code"
	fi
	echo "attempt $i: $url/ answered ${page_code:-000}; ${asset:-no static asset referenced} answered $asset_code"
	if [[ "$page_code" == 2* ]] && [[ "$asset_code" == 2* ]]; then
		exit 0
	fi
	if [ "$i" -lt 6 ]; then sleep 20; fi
done

if [ -z "$answered" ]; then
	echo "::error title=Health check not run::This runner's proxy answered $refused to the connection to $url, so the deployed site was NOT checked. sst deploy itself succeeded. Check the site by hand, and add its host to the CI egress allowlist."
	exit 1
fi
echo "::error title=Health check failed::$url did not serve / and its static assets with 2xx after a deploy"
exit 1
