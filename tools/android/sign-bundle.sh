#!/bin/sh
# sign-bundle.sh <unsigned.aab> <signed.aab>: signs a bundle from `zig build android-bundle`
# with the app's upload key, then checks that the bundle carries exactly one signature, that it
# verifies, and that its certificate is the one pinned by fingerprint. It runs only jarsigner and
# keytool, never the build, so the key is present only here (docs/android.md).
#
# Environment:
#   ZIGUI_UPLOAD_KEYSTORE     the upload keystore (PKCS12 or JKS)
#   ZIGUI_UPLOAD_KEY_ALIAS    the key's alias in it
#   ZIGUI_UPLOAD_CERT_SHA256  the upload certificate's SHA-256 fingerprint, as Play Console
#                             shows it (colons and case do not matter)
#   ZIGUI_UPLOAD_STORE_PASS   the keystore password
#   ZIGUI_UPLOAD_KEY_PASS     the key password; defaults to the keystore's
#   JAVA_HOME                 optional: the JDK whose jarsigner and keytool to run
#
# The passwords reach jarsigner and keytool by variable name (-storepass:env), so they are never
# in an argument or a file. The script prints no password and no key material.
set -eu
# keytool and jarsigner print their labels (Owner:, SHA256:, Signer #, jar verified.) in the
# user's language; they run in English and the text tools in the C locale, so the checks below
# read the same words everywhere.
LC_ALL=C
export LC_ALL
JAVA_EN="-J-Duser.language=en -J-Duser.country=US"

die() {
	echo "sign-bundle: $*" >&2
	exit 1
}

[ $# -eq 2 ] || die "usage: sign-bundle.sh <unsigned.aab> <signed.aab>"
IN=$1
OUT=$2
[ -f "$IN" ] || die "no bundle at $IN"
[ "$IN" != "$OUT" ] || die "the signed bundle must be a new file"
command -v unzip >/dev/null || die "unzip is needed to look for an existing signature"
# A bundle that is signed already would come out with two signers.
if unzip -Z1 "$IN" | grep -Eiq '^META-INF/[^/]*[.](SF|RSA|EC|DSA)$'; then
	die "the input bundle carries a signature already; sign the unsigned bundle from the build"
fi

: "${ZIGUI_UPLOAD_KEYSTORE:?set ZIGUI_UPLOAD_KEYSTORE to the upload keystore}"
: "${ZIGUI_UPLOAD_KEY_ALIAS:?set ZIGUI_UPLOAD_KEY_ALIAS to the upload key alias}"
: "${ZIGUI_UPLOAD_CERT_SHA256:?set ZIGUI_UPLOAD_CERT_SHA256 to the upload certificate fingerprint}"
: "${ZIGUI_UPLOAD_STORE_PASS:?set ZIGUI_UPLOAD_STORE_PASS to the keystore password}"
[ -f "$ZIGUI_UPLOAD_KEYSTORE" ] || die "no keystore at ZIGUI_UPLOAD_KEYSTORE"
KEY_PASS_VAR=ZIGUI_UPLOAD_STORE_PASS
[ -n "${ZIGUI_UPLOAD_KEY_PASS:-}" ] && KEY_PASS_VAR=ZIGUI_UPLOAD_KEY_PASS

JARSIGNER=jarsigner
KEYTOOL=keytool
if [ -n "${JAVA_HOME:-}" ]; then
	JARSIGNER=$JAVA_HOME/bin/jarsigner
	KEYTOOL=$JAVA_HOME/bin/keytool
fi

# A fingerprint as 64 uppercase hex digits, without separators.
normalize() {
	printf '%s' "$1" | tr -d ': \t' | tr 'abcdef' 'ABCDEF'
}

EXPECTED=$(normalize "$ZIGUI_UPLOAD_CERT_SHA256")
printf '%s' "$EXPECTED" | grep -Eq '^[0-9A-F]{64}$' ||
	die "ZIGUI_UPLOAD_CERT_SHA256 is not a SHA-256 fingerprint (64 hex digits)"

# The Android debug key is public: a bundle signed with it would make that key the app's upload
# key. Refused by alias here and by certificate owner below, whatever the fingerprint says.
ALIAS_LOWER=$(printf '%s' "$ZIGUI_UPLOAD_KEY_ALIAS" | tr 'A-Z' 'a-z')
[ "$ALIAS_LOWER" != androiddebugkey ] ||
	die "refusing the Android debug key (alias androiddebugkey)"

# keytool's certificate listing for a key or a signed jar: the owners and SHA-256 fingerprints.
owners() { grep -E '^Owner: ' || true; }
fingerprints() { sed -n 's/^[[:space:]]*SHA256: *//p'; }

# shellcheck disable=SC2086 # JAVA_EN is two words on purpose
KEY_CERT=$("$KEYTOOL" $JAVA_EN -list -v -keystore "$ZIGUI_UPLOAD_KEYSTORE" \
	-alias "$ZIGUI_UPLOAD_KEY_ALIAS" -storepass:env ZIGUI_UPLOAD_STORE_PASS 2>/dev/null) ||
	die "cannot read the key $ZIGUI_UPLOAD_KEY_ALIAS from the keystore (alias or password wrong)"
if printf '%s\n' "$KEY_CERT" | owners | grep -q 'CN=Android Debug'; then
	die "refusing the Android debug key (certificate CN=Android Debug)"
fi
KEY_FP=$(normalize "$(printf '%s\n' "$KEY_CERT" | fingerprints | head -n 1)")
[ "$KEY_FP" = "$EXPECTED" ] ||
	die "the key's certificate is not the pinned upload certificate (fingerprint differs)"

# Signed into a temporary file beside the output, which replaces the output only once it checks.
TMP="$OUT.partial"
trap 'rm -f "$TMP"' EXIT
# A signal ends the script through exit, so the EXIT trap removes the partial file in every shell.
trap 'exit 1' INT TERM HUP
rm -f "$TMP"
cp "$IN" "$TMP"
chmod u+w "$TMP"
# shellcheck disable=SC2086
"$JARSIGNER" $JAVA_EN -keystore "$ZIGUI_UPLOAD_KEYSTORE" -storepass:env ZIGUI_UPLOAD_STORE_PASS \
	-keypass:env "$KEY_PASS_VAR" "$TMP" "$ZIGUI_UPLOAD_KEY_ALIAS" >/dev/null ||
	die "jarsigner could not sign the bundle"
# jarsigner -verify also exits 0 for a jar with no signature: its verdict is read from its output.
# shellcheck disable=SC2086
VERIFY=$("$JARSIGNER" $JAVA_EN -verify "$TMP" 2>&1) || die "the signed bundle does not verify"
printf '%s\n' "$VERIFY" | grep -q '^jar verified\.' || die "the signed bundle does not verify"

# shellcheck disable=SC2086
SIGNED_CERT=$("$KEYTOOL" $JAVA_EN -printcert -jarfile "$TMP" 2>/dev/null) ||
	die "cannot read the signed bundle's certificate"
SIGNERS=$(printf '%s\n' "$SIGNED_CERT" | grep -c '^Signer #' || true)
[ "$SIGNERS" -eq 1 ] ||
	die "the bundle has $SIGNERS signers, not one (was the input signed already?)"
if printf '%s\n' "$SIGNED_CERT" | owners | grep -q 'CN=Android Debug'; then
	die "refusing the Android debug key (certificate CN=Android Debug)"
fi
SIGNED_FP=$(normalize "$(printf '%s\n' "$SIGNED_CERT" | fingerprints | head -n 1)")
[ "$SIGNED_FP" = "$EXPECTED" ] ||
	die "the bundle is not signed with the pinned upload certificate (fingerprint differs)"

mv "$TMP" "$OUT"
trap - EXIT INT TERM HUP
echo "sign-bundle: signed $OUT with the pinned upload certificate"
