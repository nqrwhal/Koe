#!/bin/sh
# Exercise the packaged ZIP on a Mac without touching Applications, user preferences or the network.
set -eu
cd "$(dirname "$0")/.."
test -s dist/SHA256SUMS || { echo "Run ./package.sh first." >&2; exit 1; }
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
unset KOE_VERSION KOE_PRESET KOE_ANE_ONLY KOE_QWEN_ASR KOE_FUSER KOE_ZIP_URL
export KOE_INSTALL_DIR="$root/Applications" KOE_SKIP_MODELS=1
export PATH="$root:$PATH" KOE_TEST_ROOT="$root"

# Use the files intended for GitHub, including the real checksum manifest.
cat > "$root/curl" <<'SH'
#!/bin/sh
case "$1" in
    -fsSIL) exit 0 ;;
    -fsSL) test "$3" = -o || exit 1 ;;
    *) exit 1 ;;
esac
case "$2" in
    */Koe.zip) cp dist/Koe.zip "$4" ;;
    */SHA256SUMS) cp "${TEST_SUMS:-dist/SHA256SUMS}" "$4" ;;
    *) exit 1 ;;
esac
SH
cat > "$root/defaults" <<'SH'
#!/bin/sh
test "$2" = com.yufei.koe || exit 1
case "$1" in
    read) cat "$KOE_TEST_ROOT/$3" ;;
    write) echo "$5" > "$KOE_TEST_ROOT/$3" ;;
esac
SH
cat > "$root/mv" <<'SH'
#!/bin/sh
case "$1" in */payload/Koe.app) if [ "${TEST_INTERRUPT:-}" = 1 ]; then exit 1; fi ;; esac
exec /bin/mv "$@"
SH
chmod +x "$root/curl" "$root/defaults" "$root/mv"

contents="$KOE_INSTALL_DIR/Koe.app/Contents"
KOE_PRESET=quality sh install.sh > "$root/log"
cmp Info.plist "$contents/Info.plist"
cmp Resources/ReadAloud.md "$contents/Resources/ReadAloud.md"
test "$(cat "$root/koe.qwenASRVariant")" = 1.7b-8bit
test "$(cat "$root/koe.fuserModel")" = qwen3-4b
touch "$contents/previous"
echo "incorrect  Koe.zip" > "$root/bad"
if TEST_SUMS="$root/bad" sh install.sh > "$root/log" 2>&1; then exit 1; fi
grep -q 'checksum did not match' "$root/log"
test -f "$contents/previous"
if TEST_INTERRUPT=1 sh install.sh > "$root/log" 2>&1; then exit 1; fi
test -f "$contents/previous"
sh install.sh > "$root/log"
test ! -f "$contents/previous"
test "$(cat "$root/koe.fuserModel")" = qwen3-4b
KOE_PRESET=ane-solo sh install.sh > "$root/log"
test "$(cat "$root/koe.engineMode")" = ane-solo
test "$(cat "$root/koe.ctcVocabBoosting")" = true
test -z "$(find "$KOE_INSTALL_DIR" -name '.koe-install.*' -print)"
echo "Installer checks passed"
