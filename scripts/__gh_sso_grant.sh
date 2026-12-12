#!/usr/bin/env bash
# Check that the gh token is granted for each SAML SSO org, and open the grant
# page for any that is not.
#
# WHY: 12 Dec 2026, 20:53. A `gh auth refresh` run from the personal browser
# issued a new token that loft-sh and vClusterLabs-Experiments refused with
# HTTP 403 "Resource protected by organization SAML enforcement". Five user
# units and the GitHub notifications cron failed until Piotr granted the token,
# and one project-view run spun for 10 minutes. Every gh login or refresh
# issues a new token, and each needs its own grant per org. The zsh `gh`
# function runs this right after a successful `gh auth login` or `refresh`,
# so the grant pages open at once in the work browser profile.
#
# Usage: __gh_sso_grant.sh [--open]
#   --open  open each missing grant page in Chrome (GH_SSO_CHROME_PROFILE)
# Exit: 0 every org granted, 1 a grant is missing, 3 an org could not be checked.

set -eo pipefail

GH_SSO_ORGS="${GH_SSO_ORGS:-loft-sh vClusterLabs-Experiments}"
GH_SSO_CHROME_PROFILE="${GH_SSO_CHROME_PROFILE:-Profile 1}"

# Print the SSO grant URL the API names for an org, or nothing when access works.
# Returns 0 when access works, 1 when a grant is needed, 3 on any other failure.
grant_url_for() {
  local org="$1" out status url
  out=$(gh api -i "orgs/$org" 2>&1) || true
  status=$(printf '%s\n' "$out" | awk 'toupper($1) ~ /^HTTP\// {print $2; exit}')
  [[ "$status" == 200 ]] && return 0
  url=$(printf '%s\n' "$out" | sed -nE 's/^[Xx]-[Gg]ithub-[Ss][Ss][Oo]: *required; *url=([^[:space:]]+).*/\1/p' | head -1)
  if [[ -n "$url" ]]; then
    printf '%s\n' "$url"
    return 1
  fi
  return 3
}

# Open one URL in the work Chrome profile, detached from this shell.
open_grant() {
  local url="$1"
  if command -v google-chrome >/dev/null 2>&1; then
    nohup google-chrome --profile-directory="$GH_SSO_CHROME_PROFILE" "$url" >/dev/null 2>&1 &
  else
    echo "google-chrome not found; open this yourself: $url" >&2
  fi
}

main() {
  local open=0 rc=0 org url status
  [[ "${1:-}" == --open ]] && open=1
  for org in $GH_SSO_ORGS; do
    status=0
    url=$(grant_url_for "$org") || status=$?
    case "$status" in
      0) echo "gh sso: $org granted" ;;
      1)
        echo "gh sso: $org NOT granted for this token; click Continue on its page" >&2
        ((open)) && open_grant "$url"
        ((rc == 3)) || rc=1
        ;;
      *)
        echo "gh sso: $org could not be checked" >&2
        rc=3
        ;;
    esac
  done
  return "$rc"
}

main "$@"
