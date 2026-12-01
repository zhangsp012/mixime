#!/bin/bash
# Read-only diagnostics for "Mixime does not show up / cannot be enabled".
# It only READS system state. It never enables, disables, selects or registers
# input sources, and never changes any setting. Run it in Terminal.app
# (not inside a sandboxed shell: sandboxed processes can see a different TIS state).
set -u
APP="$HOME/Library/Input Methods/Mixime.app"
ID=local.mixime.inputmethod.Mixime
echo "== time: $(date '+%F %T %z')"
echo "== macOS: $(sw_vers -productVersion) ($(sw_vers -buildVersion)) $(uname -m)"
echo "== installed copy:"
if [ -d "$APP" ]; then
  /usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' -c 'Print CFBundleVersion' "$APP/Contents/Info.plist" | paste -sd' ' -
  stat -f 'modified %Sm' "$APP"
  echo "-- xattr:"; xattr "$APP"
  echo "-- signature:"; codesign -dv "$APP" 2>&1 | grep -E '^(Identifier|Authority|TeamIdentifier|Signature)'
  codesign --verify --deep --strict "$APP" 2>&1 && echo "codesign verify: ok"
  echo "-- gatekeeper (expected to be rejected, self-signed):"; spctl -a -t exec -vv "$APP" 2>&1 | head -3
else
  echo "not installed at $APP"
fi
echo "== LaunchServices copies of $ID:"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -dump 2>/dev/null \
  | awk -v id="$ID" '/^path:/ {p=$0} $0 ~ id {print p}' | sort -u
echo "== running Mixime processes:"; P=$(pgrep -x Mixime); if [ -n "$P" ]; then for p in $P; do echo "   $p $(ps -o command= -p $p)"; done; else echo "   none"; fi
echo "== enabled-input-source preferences:"
echo "-- com.apple.HIToolbox AppleEnabledInputSources:"
defaults read com.apple.HIToolbox AppleEnabledInputSources 2>&1 | grep -E 'Bundle ID|Input Mode|KeyboardLayout Name|InputSourceKind' | sed 's/^ */   /'
echo "-- com.apple.inputsources AppleEnabledThirdPartyInputSources:"
defaults read com.apple.inputsources AppleEnabledThirdPartyInputSources 2>&1 | grep -E 'Bundle ID|Input Mode|InputSourceKind' | sed 's/^ */   /'
echo "== input source caches (modified time, lists the Mixime mode ${ID}.Hans?):"
C=$(getconf DARWIN_USER_CACHE_DIR)
for f in "${C}com.apple.IntlDataCache.le.kbdx" "${C}com.apple.Keyboard-Settings.extension/com.apple.IntlDataCache.le.kbdx" "${C}com.apple.systempreferences/com.apple.IntlDataCache.le.kbdx"; do
  if [ -f "$f" ]; then
    if grep -qaF "${ID}.Hans" "$f"; then m=yes; else m=NO; fi
    echo "   $(stat -f '%Sm' -t '%F %T' "$f")  mode=$m  ${f#$C}"
  else
    echo "   (missing) ${f#$C}"
  fi
done
echo "== TIS (third-party input sources, as this process sees them):"
T=$(mktemp -d)
cat > "$T/tis.c" <<'CEOF'
#include <Carbon/Carbon.h>
#include <stdio.h>
static void s(CFStringRef v, char *b, size_t n) { if (!v || !CFStringGetCString(v, b, n, kCFStringEncodingUTF8)) snprintf(b, n, "-"); }
static int t(TISInputSourceRef x, CFStringRef k) { CFBooleanRef v = TISGetInputSourceProperty(x, k); return v ? CFBooleanGetValue(v) : -1; }
int main(void) {
  CFArrayRef all = TISCreateInputSourceList(NULL, true);
  CFArrayRef on = TISCreateInputSourceList(NULL, false);
  for (CFIndex i = 0; i < CFArrayGetCount(all); i++) {
    TISInputSourceRef x = (TISInputSourceRef)CFArrayGetValueAtIndex(all, i);
    char id[256], bid[256], type[128], name[256], lang[64];
    s(TISGetInputSourceProperty(x, kTISPropertyInputSourceID), id, sizeof id);
    s(TISGetInputSourceProperty(x, kTISPropertyBundleID), bid, sizeof bid);
    if (strncmp(bid, "com.apple.", 10) == 0 || strcmp(bid, "-") == 0) continue;
    s(TISGetInputSourceProperty(x, kTISPropertyInputSourceType), type, sizeof type);
    s(TISGetInputSourceProperty(x, kTISPropertyLocalizedName), name, sizeof name);
    CFArrayRef langs = TISGetInputSourceProperty(x, kTISPropertyInputSourceLanguages);
    s(langs && CFArrayGetCount(langs) ? CFArrayGetValueAtIndex(langs, 0) : NULL, lang, sizeof lang);
    printf("   %s\n     type=%s name=%s lang=%s enableCapable=%d selectCapable=%d enabled=%d selected=%d inEnabledList=%d\n",
           id, type, name, lang, t(x, kTISPropertyInputSourceIsEnableCapable), t(x, kTISPropertyInputSourceIsSelectCapable),
           t(x, kTISPropertyInputSourceIsEnabled), t(x, kTISPropertyInputSourceIsSelected),
           (int)CFArrayContainsValue(on, CFRangeMake(0, CFArrayGetCount(on)), x));
  }
  return 0;
}
CEOF
if clang -w -o "$T/tis" "$T/tis.c" -framework Carbon -framework CoreFoundation 2>"$T/err"; then "$T/tis"; else echo "   (could not compile: $(head -1 "$T/err"))"; fi
rm -rf "$T"
n=0; for f in "${C}"*/com.apple.IntlDataCache.le.kbdx; do grep -qaF "${ID}.Hans" "$f" || n=$((n+1)); done
echo "   per-app caches that do not list the Mixime mode: $n (Mixime deletes them on its first start of each version)"
echo "== last 30 lines of ~/.mixime/ime.log:"
tail -30 "$HOME/.mixime/ime.log" 2>/dev/null || echo "   (no log)"
