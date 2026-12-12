#!/usr/bin/env bats

# __gh_sso_grant.sh checks each SAML SSO org against the gh token and opens
# the grant page the API names for any org that refuses it (12 Dec 2026: a gh
# refresh from the personal browser left loft-sh refusing the new token).
# gh and google-chrome are stubbed: no network, no browser.

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../../scripts/__gh_sso_grant.sh"
  BIN="${BATS_TEST_TMPDIR}/bin"
  OPENED="${BATS_TEST_TMPDIR}/opened"
  mkdir -p "$BIN"
  # The stub answers per org from STUB_<org> files: "ok", "sso" or "down".
  cat > "$BIN/gh" <<EOS
#!/usr/bin/env bash
org="\${3#orgs/}"
mode=\$(cat "${BATS_TEST_TMPDIR}/stub_\$org" 2>/dev/null || echo ok)
case "\$mode" in
  ok) printf 'HTTP/2.0 200 OK\nContent-Type: application/json\n\n{"login":"%s"}\n' "\$org" ;;
  sso) printf 'HTTP/2.0 403 Forbidden\nX-Github-Sso: required; url=https://github.com/orgs/%s/sso?authorization_request=REQ123\n\n{"message":"Resource protected by organization SAML enforcement."}\n' "\$org"; echo 'gh: Resource protected by organization SAML enforcement. (HTTP 403)' >&2; exit 1 ;;
  down) echo 'error connecting to api.github.com' >&2; exit 1 ;;
esac
EOS
  cat > "$BIN/google-chrome" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$OPENED"
EOS
  chmod +x "$BIN/gh" "$BIN/google-chrome"
  export PATH="$BIN:$PATH"
  export GH_SSO_ORGS="loft-sh vClusterLabs-Experiments"
}

stub() { printf '%s' "$2" > "${BATS_TEST_TMPDIR}/stub_$1"; }

@test "every org granted exits 0 and opens nothing" {
  run "$SCRIPT" --open
  [ "$status" -eq 0 ]
  [[ "$output" == *"loft-sh granted"* ]]
  [[ "$output" == *"vClusterLabs-Experiments granted"* ]]
  [ ! -e "$OPENED" ]
}

@test "an org refusing the token exits 1 and opens its grant page in the work profile" {
  stub loft-sh sso
  run "$SCRIPT" --open
  [ "$status" -eq 1 ]
  [[ "$output" == *"loft-sh NOT granted"* ]]
  sleep 0.2
  [ "$(cat "$OPENED")" = "--profile-directory=Profile 1 https://github.com/orgs/loft-sh/sso?authorization_request=REQ123" ]
}

@test "without --open a missing grant is reported but no page opens" {
  stub vClusterLabs-Experiments sso
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"vClusterLabs-Experiments NOT granted"* ]]
  [ ! -e "$OPENED" ]
}

@test "an org that cannot be checked exits 3, not a false grant" {
  stub loft-sh down
  stub vClusterLabs-Experiments sso
  run "$SCRIPT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"loft-sh could not be checked"* ]]
}
