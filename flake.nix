{
  description = "Latest T3 Code nightly with its Android device tooling";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    t3code-source = {
      url = "github:PJalv/t3code/09921125241445a1fa24e98f0f9ab347097114b9";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, t3code-source }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        # Android SDK components use Google's unfree license; the SDK
        # composition below explicitly accepts that license.
        config.allowUnfree = true;
      };
      lib = pkgs.lib;
      source = lib.importJSON ./source.json;
      # The repo pins packageManager pnpm@12.26.0. nixpkgs stops at 12.9.0, which
      # rejects v0.1.16's lockfile (catalog overrides: ERR_PNPM_OUTDATED_LOCKFILE),
      # so use pnpm's official static musl release build. package-source.nix stops
      # pnpm from self-upgrading to the pinned version.
      pnpmPinned = pkgs.stdenvNoCC.mkDerivation {
        pname = "pnpm";
        version = "12.26.0";
        src = pkgs.fetchurl {
          url = "https://github.com/pnpm/pnpm/releases/download/v12.26.0/pnpm-linux-x64-musl.tar.gz";
          hash = "sha256-aaKQvF8QV0usYQhrlpyQL3PZecah2BBwYAupVAjKu+g=";
        };
        sourceRoot = ".";
        dontBuild = true;
        dontFixup = true;
        installPhase = ''
          mkdir -p "$out/lib/pnpm" "$out/bin"
          cp -r pnpm dist "$out/lib/pnpm/"
          ln -s "$out/lib/pnpm/pnpm" "$out/bin/pnpm"
          "$out/bin/pnpm" --version | grep -qx 12.26.0
        '';
        passthru = { inherit (pkgs.pnpm) nodejs-slim; };
      };
      spdxLicenseData = pkgs.fetchFromGitHub {
        owner = "spdx";
        repo = "license-list-data";
        rev = "c4a7237ec8f4654e867546f9f409749300f1bf4c";
        hash = "sha256-FbeeEBAg9ih6DkAsXdU6ruZwkC7A2u2zYBvblpl54q0=";
      };
      sourceAssets = pkgs.callPackage ./package-source.nix {
        src = t3code-source;
        inherit (source) version;
        pnpm_11 = pnpmPinned;
        inherit spdxLicenseData;
      };
      browserTests = pkgs.writeShellApplication {
        name = "browser-tests";
        runtimeInputs = [ pkgs.nodejs_24 pnpmPinned pkgs.git pkgs.coreutils pkgs.gnugrep ];
        text = ''
          export T3_CHROME_HEADLESS_SHELL=${chromeHeadlessShell}
          ${builtins.readFile ./scripts/browser-tests.sh}
        '';
      };
      scrcpyServer = pkgs.callPackage ./package-scrcpy-server.nix { };
      deviceHub = pkgs.callPackage ./package-device-hub.nix { inherit scrcpyServer; };
      seedDeviceHub = pkgs.writeShellScript "t3code-seed-device-hub"
        (import ./seed-device-hub.nix { inherit deviceHub; });
      # Read T3's pinned headless-browser build from its source so the Nix build
      # always matches what T3 would download.
      previewBrowserPin =
        let
          lines = lib.splitString "\n" (builtins.readFile "${t3code-source}/apps/server/src/preview/PreviewBrowser.ts");
          capture = pattern: lib.findFirst (m: m != null) null (map (builtins.match pattern) lines);
          linux64Index = lib.lists.findFirstIndex (line: builtins.match " *linux64: \\{" line != null) null lines;
          linux64 = if linux64Index == null then [ ] else lib.sublist (linux64Index + 1) 3 lines;
          version = capture ''.*const VERSION = "([0-9.]+)";'';
          sha256 = lib.findFirst (m: m != null) null (map (builtins.match "[ ]*sha256: \"([0-9a-f]{64})\",") linux64);
        in
        assert lib.assertMsg (version != null && sha256 != null)
          "Could not read the linux64 headless-browser pin from PreviewBrowser.ts; update the parser in flake.nix.";
        { version = builtins.head version; sha256 = builtins.head sha256; };
      chromeHeadlessShell = pkgs.callPackage ./package-chrome-headless-shell.nix {
        inherit (previewBrowserPin) version sha256;
      };
      seedChromeHeadlessShell = pkgs.writeShellScript "t3code-seed-chrome-headless-shell"
        (import ./seed-chrome-headless-shell.nix { inherit chromeHeadlessShell; });
      # Each launcher runs this before T3 starts, so neither falls back to an
      # npm or Chrome download at runtime.
      seedTools = pkgs.writeShellScript "t3code-seed-tools" ''
        ${seedDeviceHub}
        ${seedChromeHeadlessShell}
      '';
      androidComposition = (pkgs.androidenv.override { licenseAccepted = true; }).composeAndroidPackages {
        platformVersions = [ "35" ];
        includeEmulator = "if-supported";
        # An installed system image is required before `avdmanager create avd`
        # can build an AVD, and nixpkgs patches the google_apis images so the
        # emulator and avdmanager recognise their ABI. Pin this to a single
        # type/ABI: the upstream defaults expand to four types across four ABIs.
        includeSystemImages = true;
        systemImageTypes = [ "google_apis" ];
        abiVersions = [ "x86_64" ];
        includeSources = false;
        includeNDK = false;
        # T3 uses platform-tools, emulator and cmdline-tools/latest only. The
        # legacy `tools` package (with its own JDK 8) and CMake are dead weight.
        toolsVersion = null;
        includeCmake = false;
      };
      androidSdkBase = androidComposition.androidsdk;
      androidPlatformTools = androidComposition.platform-tools;
      androidEmulator = androidComposition.emulator;
      androidJdk = pkgs.jdk;
      # T3 checks cmdline-tools/latest explicitly. nixpkgs installs the tools
      # under their version number, so expose the conventional alias without
      # copying the SDK payload.
      androidSdk = pkgs.runCommand "t3code-android-sdk" { } ''
        mkdir -p "$out/libexec"
        cp -rs ${androidSdkBase}/libexec/android-sdk "$out/libexec/android-sdk"
        chmod u+w "$out/libexec/android-sdk/cmdline-tools"
        ln -s 22.0 "$out/libexec/android-sdk/cmdline-tools/latest"
      '';
      androidHome = "${androidSdk}/libexec/android-sdk";
      t3code = pkgs.callPackage ./package.nix {
        inherit sourceAssets seedTools androidSdk androidPlatformTools androidEmulator androidJdk;
      };
      server = pkgs.callPackage ./package-server.nix {
        inherit sourceAssets seedTools androidSdk androidPlatformTools androidEmulator androidJdk;
      };
    in
    {
      packages.${system} = {
        default = t3code;
        inherit t3code;
        inherit server;
        t3code-server = server;
        t3 = server;
        source-assets = sourceAssets;
        device-hub = deviceHub;
        scrcpy-server = scrcpyServer;
        chrome-headless-shell = chromeHeadlessShell;
      };

      apps.${system} = {
        default = self.apps.${system}.t3code;
        t3code = {
          type = "app";
          program = "${t3code}/bin/t3code";
          meta = t3code.meta;
        };
        server = {
          type = "app";
          program = "${server}/bin/t3code-server";
          meta = server.meta;
        };
        t3 = {
          type = "app";
          program = "${server}/bin/t3";
          meta = server.meta;
        };
        # nix run .#browser-tests -- <checkout> [vp test run args]
        # nodejs_24 links nixpkgs' ICU 78, where TextDecoder maps windows-1252
        # 0x80 to the euro sign as the suite expects (older ICU yields U+0080).
        browser-tests = {
          type = "app";
          program = "${browserTests}/bin/browser-tests";
          meta.description = "Run a T3 Code checkout's vitest browser suite with the Nix headless Chrome";
        };
      };

      checks.${system} = {
        inherit t3code;
        provider-path = pkgs.runCommand "t3code-provider-path" { } ''
          mkdir -p providers
          for provider in codex pi; do
            printf '#!${pkgs.runtimeShell}\nexit 0\n' > "providers/$provider"
            chmod +x "providers/$provider"
          done
          providerPath="$PWD/providers"
          for wrapper in \
            ${server}/bin/t3 \
            ${server}/bin/t3code-server \
            ${t3code}/bin/.t3code-wrapped
          do
            ! grep -q -e 'codex' -e 'pi-coding-agent' -e 't3code-pi-runtime' "$wrapper"
            grep -E '^(PATH=|export PATH$)' "$wrapper" > provider-path.sh
            test -s provider-path.sh
            PATH="$providerPath" ${pkgs.bash}/bin/bash -c \
              '. "$1"; test "$(command -v codex)" = "$2/codex"; test "$(command -v pi)" = "$2/pi"' \
              -- "$PWD/provider-path.sh" "$providerPath"
          done
          touch "$out"
        '';
        source-features = pkgs.runCommand "t3code-source-features" { } ''
          # Rollup picks which chunk a module lands in, so assert over the whole
          # server dist. Pinning a chunk name made this check fail when upstream
          # reshuffled the bundles.
          grep -a -R -q 'Pi started agent work outside an active T3 turn' ${sourceAssets}/apps/server/dist
          grep -a -R -q 'delegate_task' ${sourceAssets}/apps/server/dist
          grep -a -R -q 'T3_DISABLE_CHECKPOINTS' ${sourceAssets}/apps/server/dist
          grep -a -R -q 'T3_PREVIEW_FORCE_HEADLESS' ${sourceAssets}/apps/server/dist
          grep -q 'T3_DISABLE_CHECKPOINTS' ${server}/bin/t3code-server
          grep -q 'T3_DISABLE_CHECKPOINTS' ${t3code}/bin/.t3code-wrapped
          grep -q 'T3_PREVIEW_FORCE_HEADLESS' ${t3code}/bin/.t3code-wrapped
          grep -q 'preferredLanInterfaceName' ${sourceAssets}/apps/desktop/dist-electron/main.cjs
          grep -R -q 'Show diff' ${sourceAssets}/apps/server/dist/client/assets
          grep -a -R -q 'upload_gerrit' ${sourceAssets}/apps/server/dist
          # A marker that exists nowhere proves these greps can fail.
          ! grep -a -R -q 'T3CODE_SENTINEL_MUST_BE_ABSENT_ZZZ' ${sourceAssets}/apps
          touch "$out"
        '';
        server-help = pkgs.runCommand "t3code-server-help" { } ''
          ${server}/bin/t3code-server --help > "$out"
        '';
        android-tooling = pkgs.runCommand "t3code-android-tooling" { } ''
          # The Device panel shells out to these; a missing one shows up as an
          # unusable device panel rather than a build error.
          test -x ${androidPlatformTools}/libexec/android-sdk/platform-tools/adb
          test -x ${androidEmulator}/libexec/android-sdk/emulator/emulator
          test -x ${androidHome}/cmdline-tools/latest/bin/avdmanager
          find -L ${androidHome}/system-images -name system.img | grep -q .
          for variable in ANDROID_HOME ANDROID_SDK_ROOT JAVA_HOME; do
            grep -q "$variable" ${server}/bin/t3code-server
            grep -q "$variable" ${t3code}/bin/.t3code-wrapped
          done
          # Physical Android devices stream over scrcpy, which serve-emu
          # otherwise downloads from GitHub at runtime.
          test -f ${deviceHub}/lib/node_modules/expo-device-hub/vendor/serve-emu/vendor/scrcpy-server-v${scrcpyServer.version}
          test -f ${deviceHub}/lib/node_modules/expo-device-hub/dist/server/cli.mjs
          grep -q 't3code-seed-tools' ${server}/bin/t3code-server
          grep -q 't3code-seed-tools' ${t3code}/bin/.t3code-wrapped
          grep -q 't3code-seed-device-hub' ${seedTools}
          # A version-matched npm install must also be replaced: it has the
          # sentinel but lacks the bundled scrcpy entry and runtime deps.
          testHome="$(mktemp -d)"
          hubDir="$testHome/tools/expo-device-hub/${deviceHub.hubVersion}"
          mkdir -p "$hubDir"
          echo '${deviceHub.hubVersion}' > "$hubDir/.install-complete"
          T3CODE_HOME="$testHome" ${seedDeviceHub}
          test "$(cat "$hubDir/.t3-bundled-from")" = '${deviceHub}'
          test -f "$hubDir/node_modules/expo-device-hub/dist/server/cli-real.mjs"
          test -f "$hubDir/node_modules/expo-device-hub/vendor/serve-emu/vendor/scrcpy-server-v${scrcpyServer.version}"
          T3CODE_HOME="$testHome" ${seedDeviceHub}
          touch "$out"
        '';
        headless-browser = pkgs.runCommand "t3code-headless-browser" { } ''
          browser=${chromeHeadlessShell}/chrome-headless-shell
          # Every library resolves from the Nix store, not from an FHS path.
          ! ${pkgs.glibc.bin}/bin/ldd "$browser" | grep -q 'not found'
          "$browser" --version | grep -q '${previewBrowserPin.version}'
          # It renders a page (T3 launches it the same way, plus a sandbox).
          export HOME="$(mktemp -d)"
          "$browser" --headless=new --no-sandbox --disable-gpu --no-first-run \
            --user-data-dir="$HOME/profile" \
            --dump-dom 'data:text/html,<p id="t3">rendered</p>' > dom.html
          grep -q '<p id="t3">rendered</p>' dom.html
          # Seeding replaces an earlier unpatched download at T3's install path.
          grep -q 't3code-seed-chrome-headless-shell' ${seedTools}
          testHome="$(mktemp -d)"
          dir="$testHome/tools/chrome-headless-shell/linux64/${previewBrowserPin.version}"
          mkdir -p "$dir"
          touch "$dir/chrome-headless-shell"
          T3CODE_HOME="$testHome" ${seedChromeHeadlessShell}
          test "$(readlink "$dir")" = '${chromeHeadlessShell}'
          test -x "$dir/chrome-headless-shell"
          T3CODE_HOME="$testHome" ${seedChromeHeadlessShell}
          ! ls -A "$testHome/tools/chrome-headless-shell/linux64" | grep -q '^\.install-'
          touch "$out"
        '';
      };
    };
}
