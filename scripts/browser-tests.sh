#!/usr/bin/env bash
# Run a T3 Code checkout's vitest browser suite (apps/web *.browser.test.ts[x])
# against the Nix-built Chrome headless shell, on NixOS.
#
#   nix run .#browser-tests -- <checkout> [vp test run args...]
#
# Needs on PATH (the flake app provides them): node (ICU >= 78, see below),
# pnpm, and $T3_CHROME_HEADLESS_SHELL pointing at the chrome-headless-shell package.
set -euo pipefail

checkout=${1:?usage: browser-tests <checkout> [vp test run args...]}
shift
cd "$checkout"

# Playwright looks for chromium_headless_shell-<revision>/chrome-headless-shell-linux64
# under PLAYWRIGHT_BROWSERS_PATH; a store-only directory of symlinks satisfies it
# without downloading a browser that cannot run on NixOS.
revision=$(node -e '
  const fs = require("fs"), path = require("path");
  const pnpm = path.resolve("node_modules/.pnpm");
  const dir = fs.readdirSync(pnpm).find((d) => d.startsWith("playwright-core@"));
  const json = path.join(pnpm, dir, "node_modules/playwright-core/browsers.json");
  const b = JSON.parse(fs.readFileSync(json, "utf8")).browsers;
  console.log(b.find((x) => x.name === "chromium-headless-shell").revision);
')
browsers=$(mktemp -d)
trap 'rm -rf "$browsers"' EXIT
mkdir "$browsers/chromium_headless_shell-$revision"
ln -s "$T3_CHROME_HEADLESS_SHELL" "$browsers/chromium_headless_shell-$revision/chrome-headless-shell-linux64"
touch "$browsers/chromium_headless_shell-$revision/INSTALLATION_COMPLETE"

export PLAYWRIGHT_BROWSERS_PATH=$browsers
export PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
export PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS=1
# The nixpkgs pnpm must not swap itself for the pinned packageManager version.
export npm_config_manage_package_manager_versions=false
[ -d node_modules/.pnpm ] || pnpm install --frozen-lockfile
export PATH="$PWD/node_modules/.bin:$PATH"

if [ "$#" -eq 0 ]; then
  set -- .browser.test.
fi
exec vp test run "$@"
