#!/usr/bin/env bash
# Sync local Blurt feature branch with upstream (AGIHunt/blurt), run tests, build a self-contained
# Blurt.app (without Sparkle auto-update so official pushes never overwrite local features), sign with
# an Apple Development certificate (else the self-signed "Blurt Local", else fixed bundle-id ad-hoc signing)
# so macOS TCC permissions survive every rebuild, and install to /Applications/Blurt.app.
# Only a certificate from Apple carries a team: the keychain then lets every build read the app's keys. For any
# other signature it allows one exact build at a time, and asks for the password again after each install.
#
# Environment:
#   BLURT_LOCAL_SIGN_IDENTITY  Code signing identity name or SHA-1 (default: "Apple Development: …", else "Blurt Local");
#                              "-" signs ad-hoc
#
# Usage:
#   scripts/sync-and-build-local.sh                  # fetch upstream, rebase current branch, test, build & install
#   scripts/sync-and-build-local.sh --check          # check upstream/main for new releases/commits only
#   scripts/sync-and-build-local.sh --build-only     # skip git fetch/rebase, build & install current workspace
#   scripts/sync-and-build-local.sh --no-install     # build & sign to ~/Library/Caches/blurt-local-build/out/Blurt.app without touching /Applications
#   scripts/sync-and-build-local.sh --skip-tests     # skip swift test during build
set -euo pipefail

export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

ROOT=$(cd "$(dirname "$0")/.." && pwd)
MAC="$ROOT/skills/blurt/recorder/macos"
UPSTREAM_REMOTE=${BLURT_UPSTREAM_REMOTE:-upstream}
UPSTREAM_BRANCH=${BLURT_UPSTREAM_BRANCH:-main}
INSTALL_APP="/Applications/Blurt.app"
BACKUP_DIR="$HOME/.blurt/backups"
CACHE_HOME="${XDG_CACHE_HOME:-$HOME/Library/Caches}/blurt-local-build"
OUT_DIR="$CACHE_HOME/out"

MODE="sync"
INSTALL=1
RUN_TESTS=1
while [ $# -gt 0 ]; do
  case "$1" in
    --check) MODE="check" ;;
    --build-only) MODE="build" ;;
    --no-install) INSTALL=0 ;;
    --skip-tests) RUN_TESTS=0 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

say() { printf '\033[1m==> %s\033[0m\n' "$*" >&2; }
warn() { printf '\033[33mwarning:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

require_cmd git
require_cmd swift
require_cmd codesign
require_cmd ditto
require_cmd rsync

cd "$ROOT"
BRANCH=$(git rev-parse --abbrev-ref HEAD)

# ------------------------------------------------------------------ --check
if [ "$MODE" = "check" ]; then
  git remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1 || die "remote '$UPSTREAM_REMOTE' not found"
  say "Fetching $UPSTREAM_REMOTE/$UPSTREAM_BRANCH"
  git fetch "$UPSTREAM_REMOTE" --tags --quiet
  BASE=$(git merge-base HEAD "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH")
  BEHIND=$(git rev-list --count "$BASE..$UPSTREAM_REMOTE/$UPSTREAM_BRANCH")
  AHEAD=$(git rev-list --count "$BASE..HEAD")
  LATEST_TAG=$(git describe --tags --abbrev=0 "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH" 2>/dev/null || echo "unknown")
  echo "Current branch: $BRANCH (ahead $AHEAD, behind $BEHIND of $UPSTREAM_REMOTE/$UPSTREAM_BRANCH @ $LATEST_TAG)"
  if [ "$BEHIND" -eq 0 ]; then
    echo "Already up to date with $UPSTREAM_REMOTE/$UPSTREAM_BRANCH ($LATEST_TAG)."
  else
    echo "New upstream commits:"
    git log --oneline "$BASE..$UPSTREAM_REMOTE/$UPSTREAM_BRANCH" | head -n 30
  fi
  exit 0
fi

# ------------------------------------------------------------------ git sync + rebase
if [ "$MODE" = "sync" ]; then
  git remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1 || die "remote '$UPSTREAM_REMOTE' not found"
  if [ "$BRANCH" = "main" ] || [ "$BRANCH" = "HEAD" ]; then
    die "refusing to rebase while on '$BRANCH'; checkout your feature branch (e.g. feat/in-place-translate) first"
  fi
  if ! git diff --quiet || ! git diff --cached --quiet; then
    die "working tree has uncommitted changes; commit or stash them before syncing (or use --build-only)"
  fi

  say "Fetching $UPSTREAM_REMOTE/$UPSTREAM_BRANCH"
  git fetch "$UPSTREAM_REMOTE" --tags
  BEHIND=$(git rev-list --count "HEAD..$UPSTREAM_REMOTE/$UPSTREAM_BRANCH")
  if [ "$BEHIND" -eq 0 ]; then
    say "$BRANCH is already based on the latest $UPSTREAM_REMOTE/$UPSTREAM_BRANCH"
  else
    say "Rebasing $BRANCH onto $UPSTREAM_REMOTE/$UPSTREAM_BRANCH ($BEHIND new upstream commits)"
    if ! git rebase "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH"; then
      CONFLICTS=$(git diff --name-only --diff-filter=U || true)
      git rebase --abort || true
      echo "" >&2
      warn "Rebase hit a conflict and was cleanly aborted — your workspace was left untouched."
      if [ -n "$CONFLICTS" ]; then
        echo "Conflicting files:" >&2
        printf '%s\n' "$CONFLICTS" | sed 's/^/  - /' >&2
      fi
      echo "To resolve manually: git rebase $UPSTREAM_REMOTE/$UPSTREAM_BRANCH" >&2
      echo "Then re-run: scripts/sync-and-build-local.sh --build-only" >&2
      exit 1
    fi
  fi
fi

# ------------------------------------------------------------------ tests
if [ "$RUN_TESTS" -eq 1 ]; then
  PLATFORM_PATH=$(xcrun --show-sdk-platform-path 2>/dev/null || true)
  if [ -n "$PLATFORM_PATH" ] && [ -d "$PLATFORM_PATH/Developer/Library/Frameworks/XCTest.framework" ]; then
    say "Running ScreenTextInPlace / ScreenTextHistory / DictationTranslate / SettingsCatalog tests"
    swift test --package-path "$MAC" --filter "ScreenTextInPlace|ScreenTextHistory|DictationTranslate|SettingsCatalog"
  else
    warn "Xcode XCTest is not installed (Command Line Tools only) — skipping swift test; running copy & typography checks"
  fi
  if command -v python3 >/dev/null 2>&1 && [ -f "$ROOT/tests/test_ui_copy.py" ]; then
    say "Running UI copy & typography checks"
    python3 -m unittest "$ROOT/tests/test_ui_copy.py" "$ROOT/tests/test_l10n_typography.py" -q
  fi
fi

# ------------------------------------------------------------------ build Release .app
require_cmd uv

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$MAC/Info.plist")
BUILD=$(git rev-list --count HEAD 2>/dev/null || date +%Y%m%d%H%M)
SHORT_SHA=$(git rev-parse --short HEAD)

say "Building local Blurt.app $VERSION ($BUILD, $SHORT_SHA, no Sparkle)"
mkdir -p "$CACHE_HOME/home" "$CACHE_HOME/ws" "$OUT_DIR"
printf '{"record": {"install_app": false}}\n' > "$CACHE_HOME/home/config.json"
# Clear stale assembled bundle (SwiftPM's .build scratch cache stays warm) so a failed build can never redeploy an old binary.
rm -rf "$CACHE_HOME/home/Blurt.app"

BUILD_JSON=$(
  BLURT_HOME="$CACHE_HOME/home" \
  BLURT_WORKSPACE="$CACHE_HOME/ws" \
  BLURT_SPARKLE="" \
  BLURT_UNIVERSAL="" \
  BLURT_TEST_HOOKS="" \
    uv run -q "$ROOT/skills/blurt/scripts/record.py" build
)
[ -x "$CACHE_HOME/home/Blurt.app/Contents/MacOS/blurt-recorder" ] || die "record.py build failed: $BUILD_JSON"

APP="$OUT_DIR/Blurt.app"
rm -rf "$APP"
ditto "$CACHE_HOME/home/Blurt.app" "$APP"
rm -f "$APP/Contents/Resources/source.sha"

# Bundle the skill scripts so the installed app is completely self-contained
say "Bundling skill resources"
SK="$APP/Contents/Resources/skill"
mkdir -p "$SK"
git -C "$ROOT/skills/blurt" ls-files -z -- . ':!recorder' \
  | rsync -a --from0 --files-from=- "$ROOT/skills/blurt/" "$SK/"
# The app refreshes ~/.blurt/skill only when this stamp changes: with the files' own sum in it, a build of uncommitted
# changes counts as new too.
SKILL_SUM=$(cd "$SK" && find . -type f ! -name .version -print0 | LC_ALL=C sort -z | xargs -0 shasum | shasum | cut -c1-8)
printf '%s (%s) %s-local-%s\n' "$VERSION" "$BUILD" "$SHORT_SHA" "$SKILL_SUM" > "$SK/.version"
[ -f "$SK/scripts/_common.py" ] && [ -f "$SK/SKILL.md" ] || die "bundled skill is incomplete: $SK"

/usr/libexec/PlistBuddy \
  -c "Set :CFBundleShortVersionString $VERSION" \
  -c "Set :CFBundleVersion $BUILD" \
  "$APP/Contents/Info.plist"

# ------------------------------------------------------------------ sign (prefer trusted local certificate for TCC persistence)
ENT=$(mktemp "${TMPDIR:-/tmp}/blurt-local-ent.XXXXXX.plist")
STAGE=""
cleanup() {
  rm -f "$ENT"
  if [ -n "$STAGE" ] && [ -e "$STAGE" ]; then
    rm -rf "$STAGE"
  fi
}
trap cleanup EXIT
cat > "$ENT" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.device.audio-input</key><true/>
</dict></plist>
PLIST

WANT_SIGN=${BLURT_LOCAL_SIGN_IDENTITY:-}
SIGN_HASH=""
IDENTITIES=$(security find-identity -v -p codesigning 2>/dev/null || true)
if [ -z "$WANT_SIGN" ]; then
  WANT_SIGN="Apple Development"
  SIGN_HASH=$(awk '$2 ~ /^[0-9A-Fa-f]{40}$/ && index($0, "\"Apple Development: ") > 0 { print $2; exit }' <<<"$IDENTITIES")
  if [ -z "$SIGN_HASH" ]; then
    WANT_SIGN="Blurt Local"
    warn "No Apple Development certificate — the keychain will ask for the password again after each install, and macOS permissions given to a build signed with one need granting again"
  fi
fi
if [ -z "$SIGN_HASH" ] && [ "$WANT_SIGN" != "-" ]; then
  SIGN_HASH=$(awk -v target="$WANT_SIGN" '$2 ~ /^[0-9A-Fa-f]{40}$/ && ($2 == target || index($0, "\"" target "\"") > 0) { print $2; exit }' <<<"$IDENTITIES")
fi

if [ -n "$SIGN_HASH" ]; then
  say "Signing Blurt.app with certificate '$WANT_SIGN' ($SIGN_HASH)"
  codesign --force --sign "$SIGN_HASH" --entitlements "$ENT" --identifier dev.blurt.recorder "$APP"
else
  warn "Trusted code signing identity '$WANT_SIGN' not found — falling back to ad-hoc signing (macOS permissions may need re-granting across rebuilds)"
  say "Signing Blurt.app (ad-hoc, identifier dev.blurt.recorder)"
  codesign --force --sign - --entitlements "$ENT" --identifier dev.blurt.recorder \
    -r='designated => identifier "dev.blurt.recorder"' "$APP"
fi
codesign --verify --deep --strict "$APP"

if [ "$INSTALL" -eq 0 ]; then
  say "Build complete (--no-install): $APP"
  exit 0
fi

# ------------------------------------------------------------------ backup official app once & install
if [ -d "$INSTALL_APP" ]; then
  if codesign -dvv "$INSTALL_APP" 2>&1 | grep -q "TeamIdentifier=3SWR56LPUZ"; then
    OLD_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$INSTALL_APP/Contents/Info.plist" 2>/dev/null || echo "official")
    mkdir -p "$BACKUP_DIR"
    BACKUP_ZIP="$BACKUP_DIR/Blurt-official-$OLD_VER.zip"
    if [ ! -f "$BACKUP_ZIP" ]; then
      say "Backing up official Blurt.app ($OLD_VER) to $BACKUP_ZIP"
      ditto -c -k --sequesterRsrc --keepParent "$INSTALL_APP" "$BACKUP_ZIP"
    fi
  fi
fi

say "Stopping running Blurt (if any)"
osascript -e 'tell application id "dev.blurt.recorder" to quit' >/dev/null 2>&1 || true
for _ in $(seq 1 25); do
  pgrep -x blurt-recorder >/dev/null 2>&1 || break
  sleep 0.2
done
if pgrep -x blurt-recorder >/dev/null 2>&1; then
  warn "Blurt did not exit within 5s; sending SIGTERM"
  pkill -TERM -x blurt-recorder >/dev/null 2>&1 || true
  for _ in $(seq 1 15); do
    pgrep -x blurt-recorder >/dev/null 2>&1 || break
    sleep 0.2
  done
fi

say "Installing to $INSTALL_APP"
STAGE="$INSTALL_APP.new.$$"
OLD="$INSTALL_APP.old.$$"
rm -rf "$STAGE" "$OLD"
ditto "$APP" "$STAGE"
if [ -d "$INSTALL_APP" ]; then
  mv "$INSTALL_APP" "$OLD"
fi
if ! mv "$STAGE" "$INSTALL_APP"; then
  [ -d "$OLD" ] && mv "$OLD" "$INSTALL_APP" || true
  rm -rf "$STAGE"
  die "failed to move new Blurt.app into $INSTALL_APP"
fi
rm -rf "$OLD"
codesign --verify --deep --strict "$INSTALL_APP"

say "Launching Blurt $VERSION ($BUILD, $SHORT_SHA)"
# Wait briefly so LaunchServices clears the replaced bundle's previous process record (avoids -600 procNotFound).
sleep 0.5
launched=0
for _ in 1 2 3; do
  if open "$INSTALL_APP" 2>/dev/null; then
    launched=1
    break
  fi
  sleep 1
done
[ "$launched" -eq 1 ] || open "$INSTALL_APP"
say "Done!"
