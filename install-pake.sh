#!/bin/bash
#
# install-pake.sh — Install Pake (desktop app + pake CLI) into /usr
#
# Built entirely from source (Rust/Tauri + TypeScript). No package manager is
# used: only mkdir, install, cp, ln, rm. Run as root (or with sudo).
#
# Source layout this script expects (relative to the repo root):
#   src-tauri/target/release/pake                          built Rust binary
#   src-tauri/target/release/bundle/deb/Weekly_*.deb       built .deb (extracted for layout)
#   dist/cli.js                                            built pake CLI (Node script)
#   src-tauri/png/weekly_512.png                           app icon
#
# Installed files:
#   /usr/bin/pake                  desktop app binary
#   /usr/bin/pake-cli              pake CLI (Node), symlinked as `pake` is the app
#   /usr/share/applications/pake.desktop
#   /usr/share/icons/hicolor/512x512/apps/pake.png
#   /usr/lib/pake/                 CLI support dir (cli.js + package metadata)
#
# Note: the desktop app binary is named `pake` (the Tauri productName's binary).
# The CLI is installed as `pake-cli` so the two do not collide on PATH; the
# desktop file launches the app binary directly.

set -euo pipefail

# --- locate the repo root (directory containing this script) -----------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# --- preflight ---------------------------------------------------------------
# Require either root or a writable /usr (some systems allow the latter).
if [ "$(id -u)" -ne 0 ] && [ ! -w /usr ]; then
  echo "This script installs into /usr and must be run as root (try: sudo $0)" >&2
  echo "or run it as a user that can write to /usr." >&2
  exit 1
fi

APP_BIN="src-tauri/target/release/pake"
DEB_GLOB="src-tauri/target/release/bundle/deb/Weekly_*_amd64.deb"
CLI_JS="dist/cli.js"
ICON_PNG="src-tauri/png/weekly_512.png"

missing=0
for f in "$APP_BIN" "$CLI_JS" "$ICON_PNG"; do
  if [ ! -f "$f" ]; then
    echo "Missing built artifact: $f" >&2
    missing=1
  fi
done
if ! ls $DEB_GLOB >/dev/null 2>&1; then
  echo "Missing built .deb bundle: $DEB_GLOB" >&2
  missing=1
fi
if [ "$missing" -ne 0 ]; then
  cat >&2 <<EOF

Build the artifacts first, from the repo root:
  pnpm install
  pnpm run cli:build
  CARGO_PROFILE_RELEASE_PANIC=abort npx tauri build -b deb
EOF
  exit 1
fi

DEB_PATH="$(ls $DEB_GLOB | head -1)"

# --- extract the .deb to a temp dir to reuse its exact desktop file + icon ----
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT
dpkg-deb -x "$DEB_PATH" "$TMPDIR"

DESKTOP_SRC="$TMPDIR/usr/share/applications/Weekly.desktop"
ICON_SRC="$TMPDIR/usr/share/icons/hicolor/512x512/apps/pake.png"

if [ ! -f "$DESKTOP_SRC" ] || [ ! -f "$ICON_SRC" ]; then
  echo "Unexpected .deb layout (desktop file or icon not found in $TMPDIR)" >&2
  exit 1
fi

# --- install the desktop app binary ------------------------------------------
echo "==> Installing desktop app binary to /usr/bin/pake"
install -Dm755 "$APP_BIN" /usr/bin/pake

# --- install the icon --------------------------------------------------------
echo "==> Installing icon to /usr/share/icons/hicolor/512x512/apps/pake.png"
install -Dm644 "$ICON_SRC" /usr/share/icons/hicolor/512x512/apps/pake.png
# also drop the repo's source icon as a fallback (same path, harmless)
install -Dm644 "$ICON_PNG" /usr/share/icons/hicolor/512x512/apps/pake.png

# --- install the desktop file (renamed to pake.desktop, Exec points to app) --
echo "==> Installing desktop entry to /usr/share/applications/pake.desktop"
# Rewrite the .desktop: keep Tauri's fields but fix Name/Exec/Icon for /usr install.
sed -e 's/^Name=.*/Name=Pake/' \
    -e 's|^Exec=.*|Exec=/usr/bin/pake|' \
    "$DESKTOP_SRC" > /usr/share/applications/pake.desktop
chmod 644 /usr/share/applications/pake.desktop

# --- install the pake CLI ----------------------------------------------------
# The CLI (dist/cli.js) is a rollup bundle that keeps its runtime deps as bare
# imports (chalk, commander, execa, sharp, ...), and resolves paths relative to
# its own location: it expects a package layout with dist/cli.js, src-tauri/,
# node_modules/ and package.json all at one root. So install that whole tree
# under /usr/lib/pake and symlink /usr/bin/pake-cli -> /usr/lib/pake/dist/cli.js.
# No package manager is used: node_modules is copied verbatim from the build.
PAKE_LIB="/usr/lib/pake"
echo "==> Installing pake CLI package tree to $PAKE_LIB"
rm -rf "$PAKE_LIB"
mkdir -p "$PAKE_LIB"

# dist/cli.js (the bundled CLI)
mkdir -p "$PAKE_LIB/dist"
install -Dm755 "$CLI_JS" "$PAKE_LIB/dist/cli.js"

# package.json (read by update-notifier and option parsing)
install -Dm644 package.json "$PAKE_LIB/package.json"

# src-tauri/ template tree (pake.json, tauri configs, inject assets, icons).
# Exclude the cargo target dir (build cache, ~1.8G) and generated png/icons
# churn that the CLI regenerates per build.
mkdir -p "$PAKE_LIB/src-tauri"
cp -a src-tauri/. "$PAKE_LIB/src-tauri/"
rm -rf "$PAKE_LIB/src-tauri/target"

# node_modules runtime deps (pnpm virtual-store layout). Copied as-is so the
# CLI's bare imports resolve without npm/pnpm at runtime.
echo "    copying node_modules (this can take a moment)..."
mkdir -p "$PAKE_LIB/node_modules"
cp -a node_modules/. "$PAKE_LIB/node_modules/"

# expose the CLI on PATH. `pake` is the desktop app binary, so the CLI is `pake-cli`.
ln -sf "$PAKE_LIB/dist/cli.js" /usr/bin/pake-cli

# refresh the icon cache if gtk-update-icon-cache exists (optional, non-fatal)
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  echo "==> Refreshing icon cache"
  gtk-update-icon-cache -f /usr/share/icons/hicolor 2>/dev/null || true
fi
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications 2>/dev/null || true
fi

# --- summary -----------------------------------------------------------------
cat <<'EOF'

==> Pake installed to /usr

Desktop app:
  /usr/bin/pake                              (Tauri/WebKit app binary)
  /usr/share/applications/pake.desktop       (launcher entry)
  /usr/share/icons/hicolor/512x512/apps/pake.png

CLI:
  /usr/bin/pake-cli  -> /usr/lib/pake/dist/cli.js (Node CLI, run `pake-cli <url>`)
  /usr/lib/pake/                       (dist + src-tauri template + node_modules)

Run the app from your application menu (Name: Pake) or directly:
  /usr/bin/pake

Package a website with the CLI:
  pake-cli https://example.com

To uninstall:
  rm -f /usr/bin/pake /usr/bin/pake-cli /usr/share/applications/pake.desktop \
        /usr/share/icons/hicolor/512x512/apps/pake.png
  rm -rf /usr/lib/pake
EOF
