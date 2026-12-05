# Building the `.ipa`

Everything in this file is real, runnable, and verified by the repository's own
tooling. Nothing requires a paid Apple Developer account for the unsigned path.

---

## 1. How the artifact is produced

```
project.yml ──xcodegen──▶ ApexAgent.xcodeproj
                                  │
                                  ▼  xcodebuild archive, CODE_SIGNING_ALLOWED=NO
                        build/ApexAgent.xcarchive
                                  │
                                  ▼  deploy/ipa-shim.py
                Payload/ApexAgent.app ──▶ ApexAgent-unsigned.ipa
                                  │
                                  ▼  verify (layout, plists, execute bits)
                              upload-artifact
```

Three things make the difference between an `.ipa` that installs and one that
"installs but won't open":

| Problem | Fix applied by `ipa-shim.py` |
|---|---|
| Binary plists in the bundle | every `Info.plist` rewritten to XML |
| Mach-O lost its execute bit through the zip | restored to `0755` |
| Extra top-level entries | archive contains only `Payload/` |

It then re-opens the archive and asserts all of the above, so a broken `.ipa` never
reaches the artifact store.

---

## 2. GitHub Actions

```bash
gh repo create ApexAgent --private --source=. --push
gh workflow run build-ipa.yml
gh run watch
gh run download --name ApexAgent-unsigned-ipa
```

The workflow also runs automatically on pushes to `main` that touch Swift sources
or `project.yml`.

### Jobs

| Job | Runner | Purpose |
|---|---|---|
| `preflight` | ubuntu | `tools/parse_swift.py`, `tools/audit_swift.py`, `tools/verify_ooxml.py` |
| `unsigned-ipa` | macos-15 | generate project → archive → package → verify → upload |
| `signed-ipa` | macos-15 | optional, gated on `vars.ENABLE_SIGNED_BUILD` |

### Inputs

| Input | Default | Meaning |
|---|---|---|
| `scheme` | *(auto)* | first scheme in the project |
| `configuration` | `Release` | build configuration |

### Secrets for the signed job

Set the repository **variable** `ENABLE_SIGNED_BUILD=true`, then these **secrets**:

```
BUILD_CERTIFICATE_BASE64      base64 -i Certificate.p12 | pbcopy
P12_PASSWORD                  the .p12 password
PROVISIONING_PROFILE_BASE64   base64 -i profile.mobileprovision | pbcopy
TEAM_ID                       10-character Apple team id
KEYCHAIN_PASSWORD             any random string
```

The signed job imports the certificate into a temporary keychain, archives with
`-allowProvisioningUpdates`, writes `ExportOptions.plist` from Python (so the XML
declaration starts at byte 0), exports an `ad-hoc` `.ipa`, and verifies it with the
same script.

---

## 3. On your own Mac

```bash
./scripts/bootstrap.sh          # installs xcodegen if needed, generates, opens Xcode
```

Then either press ⌘B / Product → Archive in Xcode, or:

```bash
xcodebuild -project ApexAgent.xcodeproj -scheme ApexAgent \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  -archivePath build/App.xcarchive \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" EXPANDED_CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" PROVISIONING_PROFILE_SPECIFIER="" \
  archive

APP=$(find build/App.xcarchive/Products/Applications -maxdepth 1 -name '*.app' | head -n1)
python3 deploy/ipa-shim.py --app "$APP" --out dist/ApexAgent-unsigned.ipa
```

Expected output:

```
packaging
  bundle       com.apexagent.app  1.0.0 (1)
  architectures arm64
  normalised   0 plist(s), 3 executable file(s)
  wrote        dist/ApexAgent-unsigned.ipa  (48.2 MB)

verifying dist/ApexAgent-unsigned.ipa
  app bundle   Payload/ApexAgent.app/
  extensions   2 .appex
  entries      412
  size         48.2 MB

PASS — the archive is a well-formed unsigned .ipa
```

---

## 4. Installing

| Method | Account | Expiry | Live Activities |
|---|---|---|---|
| TrollStore | none | none | yes |
| AltStore / SideStore | free Apple ID | 7 days | unreliable |
| Sideloadly | free Apple ID | 7 days | unreliable |
| ESign / Feather | on-device cert | cert lifetime | depends on cert |
| Paid team (ad-hoc) | $99/yr | 1 year | yes |

**TrollStore** (supported iOS versions only) is the only method that installs the
unsigned `.ipa` as-is; every other tool re-signs it with your own certificate, which
is why the app does not care whether it is signed.

---

## 5. Verifying an `.ipa` before installing

```bash
python3 deploy/ipa-shim.py --verify ApexAgent-unsigned.ipa
```

Checks performed:

* the file is a readable ZIP with no corrupt entries;
* `Payload/` is the only top-level directory;
* exactly one `.app`, with an `Info.plist` that parses and contains
  `CFBundleIdentifier`, `CFBundleExecutable`, `MinimumOSVersion`;
* the bundle executable exists and carries an execute bit;
* every `.appex` under `PlugIns/` has its own `Info.plist`.

Exit code is non-zero on any problem, so it can gate a release script.

---

## 6. Common CI failures

| Log line | Cause | Fix |
|---|---|---|
| `No scheme found` | `.xcodeproj` missing | the workflow runs `xcodegen generate`; confirm `project.yml` is on the branch |
| `xcodegen: command not found` | Homebrew step skipped | re-run the job; the step installs it |
| `The archive produced no .app bundle` | the scheme builds a framework or test bundle | pass `scheme=ApexAgent` |
| `FAIL — n problem(s)` from the verifier | the `.app` is malformed | read the listed problems; they name the exact file |
| `Code signing is required for product type 'App'` | `CODE_SIGNING_ALLOWED` was dropped | keep the full flag list from the workflow |
