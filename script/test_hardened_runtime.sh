#!/usr/bin/env bash
# Checks that a built app starts under Hardened Runtime and refuses injected code.
set -euo pipefail

APP="${1:?Usage: $0 /path/to/NotchFinder.app}"
BINARY="$APP/Contents/MacOS/NotchFinder"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/notchfinder-hardened.XXXXXXXX")"
trap 'rm -rf -- "$STAGE"' EXIT

fail() { printf '%s\n' "$1" >&2; exit 1; }

# Older builds have no agent command and would open the whole app instead of printing help.
/usr/bin/grep -aq 'Control the running Notch Finder app' "$BINARY" || fail "$APP has no agent command to test with."

/usr/bin/codesign --verify --deep --strict "$APP"
while IFS= read -r -d '' code; do
  # CodeDirectory flags include 0x10000 (runtime).
  [[ "$(/usr/bin/codesign -dv "$code" 2>&1)" =~ flags=0x[0-9a-f]+\([^\)]*runtime ]] || fail "Hardened Runtime is off: $code"
done < <(printf '%s\0' "$APP"; find "$APP/Contents/Frameworks/Sparkle.framework/Versions/Current/" \
  \( -name Autoupdate -o -name '*.app' -o -name '*.xpc' \) -prune -print0)
if /usr/bin/codesign -d --entitlements - --xml "$APP" 2>/dev/null |
  /usr/bin/grep -aqE 'allow-dyld-environment-variables|get-task-allow'; then
  fail 'The app is signed with an entitlement that lets other programs inject code.'
fi

cat > "$STAGE/inject.c" <<'C'
#include <fcntl.h>
#include <stdlib.h>
__attribute__((constructor)) static void run(void) { open(getenv("INJECTED_MARKER"), O_CREAT | O_WRONLY, 0600); }
C
xcrun clang -dynamiclib "$STAGE/inject.c" -o "$STAGE/inject.dylib"
printf 'int main(void) { return 0; }' > "$STAGE/control.c"
xcrun clang "$STAGE/control.c" -o "$STAGE/control"

export INJECTED_MARKER="$STAGE/marker"
DYLD_INSERT_LIBRARIES="$STAGE/inject.dylib" "$STAGE/control"
[[ -e "$INJECTED_MARKER" ]] || fail 'The injection check did not work against an unprotected program.'
rm "$INJECTED_MARKER"

# macOS does not enforce this everywhere, such as on CI runners without System Integrity Protection.
/usr/bin/codesign --force --sign - --options runtime "$STAGE/control" 2>/dev/null
DYLD_INSERT_LIBRARIES="$STAGE/inject.dylib" "$STAGE/control"
if [[ -e "$INJECTED_MARKER" ]]; then
  "$BINARY" agent help >/dev/null || fail 'The app could not start.'
  printf 'Hardened Runtime is on. Injection was not tested because this Mac does not enforce it. %s\n' "$(/usr/bin/csrutil status)"
  exit 0
fi

# Printing help also proves that the app can load Sparkle.
DYLD_INSERT_LIBRARIES="$STAGE/inject.dylib" "$BINARY" agent help >/dev/null || fail 'The app could not start.'
[[ ! -e "$INJECTED_MARKER" ]] || fail 'Another program can inject code into the app.'
printf 'Hardened Runtime is on, and injected code was refused.\n'
