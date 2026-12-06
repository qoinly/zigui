#!/bin/sh
# ld-previous-check.sh <app binary> <Info.plist> <SDK path>
#
# The SDK's .tbd files carry $ld$previous entries: below some OS version a library, or one of
# its symbols, lives under another install name. ld64 applies them for the app's minimum OS;
# Zig's linker doesn't. This fails when the linked app loads a library, or imports a symbol,
# that such an entry moves for its MinimumOSVersion, so the app would fail to start there.
set -eu
fail() { echo "iosApp: ld-previous-check: $*" >&2; exit 1; }
for tool in otool nm plutil awk sed grep sort tail basename mktemp; do
    command -v "$tool" >/dev/null 2>&1 || fail "$tool not found (it comes with Xcode's command-line tools)"
done
[ $# -eq 3 ] || fail "usage: ld-previous-check.sh <app binary> <Info.plist> <SDK path>"
bin="$1"; plist="$2"; sdk="$3"
[ -f "$bin" ] || fail "no app binary at $bin"
[ -d "$sdk" ] || fail "no SDK at $sdk"
min="$(plutil -extract MinimumOSVersion raw -o - "$plist")" || fail "no MinimumOSVersion in $plist"
[ -n "$min" ] || fail "empty MinimumOSVersion in $plist"
work="$(mktemp -d)" || fail "mktemp failed"
trap 'rm -rf "$work"' EXIT
# Each tool writes to its own file first: in a pipeline sh would only see the last status.
otool -L "$bin" > "$work/otool" || fail "otool -L failed on $bin"
nm -m -u "$bin" > "$work/nm" || fail "nm failed on $bin"
tail -n +2 "$work/otool" | awk '{print $1}' > "$work/libs"
grep -q '/usr/lib/libSystem' "$work/libs" || fail "otool listed no libSystem for $bin"
# "(undefined) external _sym (from libswiftCore)" -> "libswiftCore _sym"
sed -n 's/^.* external \([^ ]*\).*(from \([^)]*\)).*$/\2 \1/p' "$work/nm" > "$work/imports"
[ -s "$work/imports" ] || fail "nm listed no imports for $bin"
status=0
while read -r lib; do
    case "$lib" in
    /usr/lib/*) tbd="$sdk${lib%.dylib}.tbd" ;;
    /System/Library/Frameworks/*) tbd="$sdk$lib.tbd" ;;
    *) continue ;;
    esac
    [ -f "$tbd" ] || continue
    short="$(basename "$lib" .dylib)"
    # $ld$previous$<install name>$<compat>$<platform>$<from>$<to>$<symbol>$; a Swift symbol
    # holds '$' itself, so the symbol is every field after <to> but the empty last one.
    grep -o '\$ld\$previous\$[^'"'"'" ,]*' "$tbd" > "$work/entries" || true
    sort -u "$work/entries" | awk -F'$' -v min="$min" -v lib="$short" '
        function ver(v,   p, n) { n = split(v, p, "."); return p[1] * 10000 + (n > 1 ? p[2] : 0) * 100 + (n > 2 ? p[3] : 0) }
        $6 != 2 && $6 != 7 { next }
        ver($7) <= ver(min) && ver(min) < ver($8) {
            sym = $9; for (i = 10; i < NF; i++) sym = sym "$" $i
            print (sym == "" ? "LIB" : "SYM"), lib, (sym == "" ? "-" : sym), $4, $7, $8
        }' >> "$work/moved"
done < "$work/libs"
[ -f "$work/moved" ] || exit 0
while read -r kind lib sym to from upto; do
    if [ "$kind" = LIB ]; then
        echo "iosApp: $lib is $to before iOS $upto, and MinimumOSVersion is $min" >&2
        status=1
    elif grep -qxF "$lib $sym" "$work/imports"; then
        echo "iosApp: $sym (from $lib) is in $to before iOS $upto, and MinimumOSVersion is $min" >&2
        status=1
    fi
done < "$work/moved"
[ "$status" = 0 ] || echo "iosApp: raise MinimumOSVersion, or don't use these in the app's Swift" >&2
exit "$status"
