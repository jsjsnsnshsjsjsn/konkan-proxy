//
//  IPAWorkflowTemplate.swift
//  ApexAgent
//
//  The workflow that the agent commits into user repositories. Kept as a Swift
//  string (rather than a bundled resource) so the tool works even if resources
//  fail to copy, and so it can be diffed against this repo's canonical copy at
//  .github/workflows/build-ipa.yml (see ApexAgentTests).
//
//  Design constraints, because this runs in *someone else's* repository:
//    · it must work for any ordinary Swift/Xcode project (workspace or project,
//      any scheme name), not just ApexAgent's layout;
//    · it must never depend on a script that may not exist there;
//    · the produced .ipa must be installable without a paid developer account.
//

import Foundation

enum IPAWorkflowTemplate {

    static let fileName = ".github/workflows/build-ipa.yml"

    static let contents = """
    name: Build unsigned .ipa

    # Produces a sideloadable, UNSIGNED .ipa. Install with TrollStore, or re-sign
    # with AltStore / Sideloadly / ESign using a free Apple ID.

    on:
      workflow_dispatch:
        inputs:
          scheme:
            description: "Xcode scheme (blank = auto-detect)"
            required: false
            default: ""
          configuration:
            description: "Build configuration"
            required: false
            default: "Release"

    permissions:
      contents: read

    jobs:
      unsigned-ipa:
        runs-on: macos-15
        timeout-minutes: 45
        env:
          SCHEME_INPUT: ${{ github.event.inputs.scheme }}
          CONFIG: ${{ github.event.inputs.configuration || 'Release' }}
        steps:
          - uses: actions/checkout@v4

          - name: Select newest Xcode
            run: |
              set -euo pipefail
              latest=$(ls -d /Applications/Xcode*.app | sort -V | tail -n1)
              sudo xcode-select -s "$latest"
              xcodebuild -version

          - name: Detect container and scheme
            id: detect
            run: |
              set -euo pipefail
              if [ -d "ApexAgent.xcodeproj" ] || ls -d *.xcodeproj >/dev/null 2>&1; then
                FLAG="-project"; C=$(ls -d *.xcodeproj | head -n1)
              elif ls -d *.xcworkspace >/dev/null 2>&1; then
                FLAG="-workspace"; C=$(ls -d *.xcworkspace | head -n1)
              else
                # XcodeGen projects are not always committed.
                if [ -f project.yml ] && command -v xcodegen >/dev/null 2>&1; then
                  xcodegen generate --spec project.yml
                  FLAG="-project"; C=$(ls -d *.xcodeproj | head -n1)
                elif [ -f project.yml ]; then
                  brew install xcodegen && xcodegen generate --spec project.yml
                  FLAG="-project"; C=$(ls -d *.xcodeproj | head -n1)
                else
                  echo "::error::No Xcode project, workspace or project.yml found."
                  exit 1
                fi
              fi

              if [ -n "${SCHEME_INPUT:-}" ]; then
                S="$SCHEME_INPUT"
              else
                S=$(xcodebuild $FLAG "$C" -list -json \\
                  | python3 -c 'import json,sys;d=json.load(sys.stdin);c=d.get("project") or d.get("workspace") or {};print((c.get("schemes") or [""])[0])')
              fi
              if [ -z "$S" ]; then
                echo "::error::Could not determine a scheme. Re-run with the scheme input set."
                exit 1
              fi
              echo "flag=$FLAG" >> "$GITHUB_OUTPUT"
              echo "container=$C" >> "$GITHUB_OUTPUT"
              echo "scheme=$S" >> "$GITHUB_OUTPUT"

          - name: Archive without code signing
            run: |
              set -euo pipefail
              xcodebuild \\
                ${{ steps.detect.outputs.flag }} "${{ steps.detect.outputs.container }}" \\
                -scheme "${{ steps.detect.outputs.scheme }}" \\
                -configuration "$CONFIG" \\
                -sdk iphoneos -destination 'generic/platform=iOS' \\
                -derivedDataPath build -archivePath build/App.xcarchive \\
                CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \\
                CODE_SIGN_IDENTITY="" EXPANDED_CODE_SIGN_IDENTITY="" \\
                DEVELOPMENT_TEAM="" PROVISIONING_PROFILE_SPECIFIER="" \\
                archive 2>&1 | tee build.log

          - name: Package and verify .ipa
            run: |
              set -euo pipefail
              APP=$(find build/App.xcarchive/Products/Applications -maxdepth 1 -name '*.app' | head -n1)
              if [ -z "$APP" ]; then echo "::error::No .app bundle produced."; exit 1; fi
              NAME=$(basename "$APP" .app)

              rm -rf Payload dist && mkdir -p Payload dist
              cp -R "$APP" Payload/
              rm -rf "Payload/$NAME.app/_CodeSignature"

              # Some installers reject binary plists; normalise to XML.
              python3 - "$NAME" <<'PY'
              import os, plistlib, sys
              root = f"Payload/{sys.argv[1]}.app"
              for base, _dirs, files in os.walk(root):
                  for name in files:
                      if not name.endswith(".plist"):
                          continue
                      path = os.path.join(base, name)
                      with open(path, "rb") as handle:
                          raw = handle.read()
                      if raw.startswith(b"bplist00"):
                          with open(path, "wb") as handle:
                              handle.write(plistlib.dumps(
                                  plistlib.loads(raw), fmt=plistlib.FMT_XML))
              PY

              # A bundle whose binary is not executable fails to launch.
              BINARY=$(python3 -c "import plistlib;print(plistlib.load(open('Payload/$NAME.app/Info.plist','rb')).get('CFBundleExecutable',''))")
              if [ -n "$BINARY" ] && [ -f "Payload/$NAME.app/$BINARY" ]; then
                chmod +x "Payload/$NAME.app/$BINARY"
                lipo -info "Payload/$NAME.app/$BINARY" || true
              fi

              /usr/bin/zip -qry "dist/$NAME-unsigned.ipa" Payload

              # Verify the archive before it becomes an artifact.
              python3 - "dist/$NAME-unsigned.ipa" <<'PY'
              import plistlib, sys, zipfile
              ipa = sys.argv[1]
              with zipfile.ZipFile(ipa) as archive:
                  names = archive.namelist()
                  assert archive.testzip() is None, "corrupt archive"
                  tops = {n.split("/")[0] for n in names}
                  assert tops == {"Payload"}, f"unexpected top-level entries: {tops}"
                  apps = {"/".join(n.split("/")[:2]) for n in names if n.count("/") >= 2}
                  assert len(apps) == 1, f"expected one .app, found {apps}"
                  info = plistlib.loads(archive.read(next(iter(apps)) + "/Info.plist"))
                  for key in ("CFBundleIdentifier", "CFBundleExecutable", "MinimumOSVersion"):
                      assert key in info, f"Info.plist missing {key}"
              print("verified", ipa)
              PY

              ls -lh "dist/$NAME-unsigned.ipa"

          - uses: actions/upload-artifact@v4
            with:
              name: unsigned-ipa
              path: dist/*.ipa
              if-no-files-found: error
              retention-days: 30

          - uses: actions/upload-artifact@v4
            if: always()
            with:
              name: build-log
              path: build.log
              if-no-files-found: ignore
              retention-days: 7
    """
}
