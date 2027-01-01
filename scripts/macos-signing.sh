#!/usr/bin/env bash
# Developer ID signing and notarization for the macOS builds.
# docs/MACOS_SIGNING.md explains the setup.
#
#   sheet  <env file> <cert.p12> <AuthKey_XXXX.p8>   add the credentials to the secrets sheet
#   setup  <env file>                                CI: load them before packaging
#   finish <output dir>                              CI: notarize the DMG, check every artifact
set -euo pipefail

NAMES="APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_API_KEY APPLE_API_ISSUER APPLE_API_KEY_P8"
MANIFEST=crates/sigvault-app/Cargo.toml

die() { echo "::error::$*" >&2; exit 1; }

value_of() {
  local line
  line=$(grep -m1 "^$2=" "$1" || true)
  line=${line#*=}
  line=${line%\"}
  printf '%s' "${line#\"}"
}

sheet() {
  local env_file=$1 p12=$2 p8=$3 password issuer key_id name tmp
  [[ -f "$env_file" && -f "$p12" && -f "$p8" ]] || die "file not found"
  key_id=$(basename "$p8" .p8)
  [[ "$key_id" == AuthKey_* ]] || die "expected the key's original name, AuthKey_<key id>.p8"
  key_id=${key_id#AuthKey_}
  for name in $NAMES; do
    [[ -z "$(value_of "$env_file" "$name")" ]] || die "$name is already set in $env_file"
  done
  read -rsp "Password of $(basename "$p12"): " password; echo
  read -rp "Issuer ID (App Store Connect > Integrations): " issuer
  [[ -n "$password" && -n "$issuer" ]] || die "both are required"
  [[ "$password" != *[\"\\\$\`]* ]] || die "export the certificate with a password without quotes, backslashes, \$ or backticks"
  tmp=$(mktemp -d)
  security create-keychain -p check "$tmp/check.keychain-db"
  if ! security import "$p12" -k "$tmp/check.keychain-db" -P "$password" >/dev/null 2>&1; then
    security delete-keychain "$tmp/check.keychain-db"
    die "the password does not open $p12"
  fi
  if ! security find-identity -p codesigning "$tmp/check.keychain-db" | grep -q "Developer ID Application"; then
    security delete-keychain "$tmp/check.keychain-db"
    die "$p12 has no 'Developer ID Application' certificate with its private key"
  fi
  security delete-keychain "$tmp/check.keychain-db"
  {
    echo
    echo "APPLE_CERTIFICATE=\"$(base64 < "$p12" | tr -d '\n')\""
    echo "APPLE_CERTIFICATE_PASSWORD=\"$password\""
    echo "APPLE_API_KEY=\"$key_id\""
    echo "APPLE_API_ISSUER=\"$issuer\""
    echo "APPLE_API_KEY_P8=\"$(base64 < "$p8" | tr -d '\n')\""
  } >> "$env_file"
  echo "Added to $env_file. Commit and push sigvault-secrets to sync it."
}

setup() {
  local env_file=$1 dir=$RUNNER_TEMP/apple name value missing="" keychain password identity
  umask 077
  mkdir -p "$dir"
  for name in $NAMES; do
    value=$(value_of "$env_file" "$name")
    if [[ -z "$value" ]]; then missing="$missing $name"; continue; fi
    echo "::add-mask::$value"
    printf -v "$name" '%s' "$value"
  done
  if [[ -n "$missing" ]]; then
    if [[ "${DRY_RUN:-false}" == true && "$missing" == " $NAMES" ]]; then
      echo "::warning::No Apple credentials; this dry run packages an ad-hoc signed app."
      return
    fi
    die "Missing from ENV_VARS_DESKTOP:$missing. See docs/MACOS_SIGNING.md."
  fi

  keychain=$dir/signing.keychain-db
  password=$(uuidgen)
  echo "::add-mask::$password"
  printf '%s' "$APPLE_CERTIFICATE" | base64 --decode > "$dir/cert.p12"
  printf '%s' "$APPLE_API_KEY_P8" | base64 --decode > "$dir/AuthKey.p8"
  security create-keychain -p "$password" "$keychain"
  security set-keychain-settings -lut 21600 "$keychain"
  security unlock-keychain -p "$password" "$keychain"
  security import "$dir/cert.p12" -k "$keychain" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign > /dev/null
  rm "$dir/cert.p12"
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" > /dev/null
  security list-keychains -d user | tr -d '"' | xargs security list-keychains -d user -s "$keychain"

  identity=$(security find-identity -v -p codesigning "$keychain" \
    | sed -n 's/.*"\(Developer ID Application: .*\)"$/\1/p' | head -1)
  [[ -n "$identity" ]] || die "No valid 'Developer ID Application' identity in APPLE_CERTIFICATE (expired, revoked, or exported without its private key?)."
  grep -q '^signing-identity = "-"$' "$MANIFEST" || die "signing-identity not found in $MANIFEST"
  IDENTITY=$identity perl -pi -e 's/^signing-identity = "-"$/signing-identity = "$ENV{IDENTITY}"/' "$MANIFEST"
  echo "Signing as $identity"
  {
    echo "APPLE_SIGNING_IDENTITY=$identity"
    echo "APPLE_API_KEY=$APPLE_API_KEY"
    echo "APPLE_API_ISSUER=$APPLE_API_ISSUER"
    echo "APPLE_API_KEY_PATH=$dir/AuthKey.p8"
  } >> "$GITHUB_ENV"
}

notarize() {
  local auth=(--key "$APPLE_API_KEY_PATH" --key-id "$APPLE_API_KEY" --issuer "$APPLE_API_ISSUER") result id
  result=$(xcrun notarytool submit "$1" "${auth[@]}" --wait --timeout 30m --output-format json)
  echo "$result"
  if [[ "$(plutil -extract status raw -o - - <<< "$result")" != Accepted ]]; then
    id=$(plutil -extract id raw -o - - <<< "$result")
    xcrun notarytool log "$id" "${auth[@]}" || true
    die "Apple did not accept $1"
  fi
  xcrun stapler staple "$1"
}

check_app() {
  local info
  codesign --verify --deep --strict --verbose=2 "$1"
  info=$(codesign -d --verbose=4 "$1" 2>&1)
  grep -qF "Authority=$APPLE_SIGNING_IDENTITY" <<< "$info" || die "$1 is not signed by $APPLE_SIGNING_IDENTITY"
  grep -q "flags=.*runtime" <<< "$info" || die "$1 has no hardened runtime"
  xcrun stapler validate "$1" || die "$1 has no notarization ticket"
  spctl --assess --type execute --verbose=2 "$1" || die "Gatekeeper rejects $1"
}

finish() {
  local out=$1 file tmp
  if [[ -z "${APPLE_SIGNING_IDENTITY:-}" ]]; then
    echo "Ad-hoc signed dry run; nothing to notarize."
    return
  fi
  for file in "$out"/*.dmg; do
    notarize "$file"
    xcrun stapler validate "$file"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$file" || die "Gatekeeper rejects $file"
  done
  for file in "$out"/*.app; do check_app "$file"; done
  # What installed copies download to update themselves.
  for file in "$out"/*.app.tar.gz; do
    tmp=$(mktemp -d)
    tar -xzf "$file" -C "$tmp"
    check_app "$(find "$tmp" -maxdepth 2 -name '*.app' | head -1)"
  done
}

command=${1:-}
[[ $# -gt 0 ]] && shift
case "$command:$#" in
  sheet:3) sheet "$@" ;;
  setup:1) setup "$@" ;;
  finish:1) finish "$@" ;;
  *) sed -n '2,8s/^# \{0,1\}//p' "$0"; exit 2 ;;
esac
