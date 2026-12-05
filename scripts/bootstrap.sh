#!/usr/bin/env bash
# ApexAgent bootstrap — regenerates the Xcode project and opens it.
#
#   ./scripts/bootstrap.sh             # generate + open
#   ./scripts/bootstrap.sh --no-open   # generate only (for CI)
#
# Requires: macOS with Xcode 16+. XcodeGen is installed via Homebrew if missing.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

BOLD=$'\033[1m'; DIM=$'\033[2m'; BRASS=$'\033[33m'; GREEN=$'\033[32m'; RESET=$'\033[0m'
say()  { printf "%s▸%s %s\n" "$BRASS" "$RESET" "$1"; }
ok()   { printf "%s✓%s %s\n" "$GREEN" "$RESET" "$1"; }
die()  { printf "\033[31m✗ %s\033[0m\n" "$1" >&2; exit 1; }

[ "$(uname)" = "Darwin" ] || die "Xcode builds require macOS."

command -v xcodebuild >/dev/null 2>&1 || die "Xcode is not installed (xcodebuild missing)."
ok "Xcode $(xcodebuild -version | head -1 | awk '{print $2}') detected"

if ! command -v xcodegen >/dev/null 2>&1; then
  say "XcodeGen not found — installing with Homebrew…"
  command -v brew >/dev/null 2>&1 || die "Homebrew missing. Install it, or open ApexAgent.xcodeproj directly."
  brew install xcodegen
fi
ok "XcodeGen $(xcodegen --version | awk '{print $2}')"

say "Generating ApexAgent.xcodeproj from project.yml…"
xcodegen generate --spec project.yml --quiet
ok "Project generated"

# Sanity: the three targets and the App Group membership must exist.
grep -q "group.com.apexagent.app" ApexAgent/Resources/ApexAgent.entitlements \
  || die "App Group entitlement missing from the app target."
ok "App Group entitlement present in all targets"

if [ "${1:-}" != "--no-open" ]; then
  say "Opening Xcode…"
  open ApexAgent.xcodeproj
  cat <<'TIP'

Next steps in Xcode
───────────────────
 1. Select ApexAgent, ApexAgentShare and ApexAgentWidget targets.
 2. Signing & Capabilities → choose your Team (a free Apple ID works
    for on-device testing; a paid team enables push + Live Activities).
 3. Pick your device and press ⌘R.
 4. In the app: Settings → AI Providers → paste your key → Save & verify.

Build the .ipa:  gh workflow run build-ipa.yml  (see README §4)
TIP
fi
