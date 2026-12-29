#!/usr/bin/env bash
# Shared notarization, sourced by release scripts.
#
#   NANYIN_NOTARY_PROFILE  notarytool Keychain profile (default: notarization)

# notarytool exits 0 even when Apple refuses the submission; read the status.
notarize() {
    local profile="${NANYIN_NOTARY_PROFILE:-notarization}" result id status
    result="$(xcrun notarytool submit "$1" --keychain-profile "$profile" --wait --output-format json)"
    id="$(plutil -extract id raw - <<<"$result")"
    status="$(plutil -extract status raw - <<<"$result")"
    echo "Notarization of $(basename "$1"): $status ($id)"
    if [[ "$status" != "Accepted" ]]; then
        xcrun notarytool log "$id" --keychain-profile "$profile" >&2
        exit 1
    fi
}
