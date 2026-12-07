#!/usr/bin/env bash
# Runs ZiguiSecureStore against a device's real AndroidKeyStore (SecureStoreCheck.java here):
# what counts as a lost key, and that a reset keeps the old key's entry.
#   ANDROID_HOME=... tools/android/secure_store_check.sh [adb serial]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
jar="$ANDROID_HOME/platforms/android-36/android.jar"
d8="$(ls -d "$ANDROID_HOME"/build-tools/*/ | tail -1)d8"
javac="${JAVA_HOME:+$JAVA_HOME/bin/}javac"
out=$(mktemp -d)
trap 'rm -r "$out"' EXIT
mkdir "$out/cls" "$out/dex"
"$javac" -nowarn -cp "$jar" -d "$out/cls" \
    "$root/src/platform/android/java/io/qoinly/zigui/ZiguiSecureStore.java" \
    "$here/SecureStoreCheck.java"
"$d8" --lib "$jar" --min-api 26 --output "$out/dex" $(find "$out/cls" -name '*.class')
adb=(adb ${1:+-s "$1"})
"${adb[@]}" push "$out/dex/classes.dex" /data/local/tmp/zigui-secure-check.dex >/dev/null
"${adb[@]}" shell "mkdir -p /data/local/tmp/zigui-secure-check && \
    CLASSPATH=/data/local/tmp/zigui-secure-check.dex app_process /system/bin \
    io.qoinly.zigui.SecureStoreCheck /data/local/tmp/zigui-secure-check"
