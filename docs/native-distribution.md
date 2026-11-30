# Native distribution

Local builds, signed artifacts, store-installed tests and public submission are
separate gates. This guide does not authorize credential access, uploads, backend
activation or submission. Keep signing material, store credentials, device IDs,
raw logs and release receipts outside Git. Use the
[acceptance worksheet](native-release-validation.md) for exact-artifact evidence.

## Freeze the candidate

- Start from a clean, pinned full commit and frozen dependencies. Record the API
  revision, migrations/protocol, Xcode/SDK, JDK/Gradle/AGP, Rust, NDK/CMake and lockfile
  hashes. Use the [setup instructions](../CONTRIBUTING.md); do not silently update
  toolchains while signing a tested candidate.
- Confirm store/package ownership and signing custodians privately. Source bundle
  IDs, team IDs and association fingerprints are configuration, not proof of
  certificate custody or store ownership.
- Reserve an unused monotonic build number/version code with the store owner.
  iOS defaults live in `ios/App.xcconfig`; the app's Info.plist derives its versions
  from build settings. Android accepts `podcst.release.versionName` and
  `podcst.release.versionCode`; developer defaults are not a release allocation.
- Inspect the resulting artifact's version, minimum OS, device families, package
  identity, permissions and entitlements. iOS currently includes iPhone **and iPad**;
  retain both device gates unless the owner explicitly narrows targeting. Check
  current store toolchain/target-API eligibility rather than assuming repository
  settings comply. Do not add billing without a separately approved scope.

## iOS archive and export

On an authorized signing Mac, set `RELEASE_DIR` to a new owner-protected directory
outside the checkout. `VERSION`, `BUILD_NUMBER` and `TEAM_ID` must be approved
values. Install the reviewed distribution certificate/profile using the approved
custody process, not a key or password in a shell argument. Avoid automatic
provisioning changes unless separately authorized.

The App ID must have Associated Domains and Apple-approved CarPlay Audio enabled.
Development and distribution profiles must authorize
`com.apple.developer.carplay-audio=true`. Automatic signing can refresh profiles
when provisioning access is authorized; manual signing requires installing
regenerated profiles after capability changes.

```sh
umask 077
xcodebuild -project ios/Podcst.xcodeproj -scheme Podcst \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$RELEASE_DIR/derived" \
  -archivePath "$RELEASE_DIR/Podcst.xcarchive" \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  DEVELOPMENT_TEAM="$TEAM_ID" archive
```

Use Xcode's current App Store Connect export workflow to produce reviewed
`ExportOptions.plist` settings, kept privately. Verify the team, distribution
method (`app-store-connect` in current Xcode), provisioning/profile mapping and
`destination=export`. Set `manageAppVersionAndBuildNumber=false` to preserve the
reserved version. Do not accidentally select upload or development distribution.

```sh
xcodebuild -exportArchive -archivePath "$RELEASE_DIR/Podcst.xcarchive" \
  -exportOptionsPlist "$RELEASE_DIR/ExportOptions.plist" \
  -exportPath "$RELEASE_DIR/export"
shasum -a 256 "$RELEASE_DIR/export/Podcst.ipa"
```

Check the archive **and exported IPA** (export can re-sign): signature validity,
application identifier, team identifier, associated domains, and
`com.apple.developer.carplay-audio=true` in both the signed app's entitlements and
its embedded profile. Require `get-task-allow=false` on the exported distribution
app. Compare `dwarfdump --uuid` for the app and its dSYM. Release
builds generate dSYMs; retain the `.xcarchive`, exported IPA, dSYMs, export options,
checksums and sanitized toolchain/build receipt together. Missing or mismatched
symbols block distribution; do not regenerate them from a different build.

After separate upload approval, validate/upload through Xcode Organizer or
Transporter, then install the processed build through **TestFlight**. Record the
store build identity alongside the submitted IPA hash; Apple's processing means
the downloaded app is not necessarily byte-identical to that IPA. Prove both
clean install and update with retained pending work. A simulator or development
sideload does not establish this gate.

## Android AAB

### One-time signing setup

Use the approved **upload key**, not the debug key or Play's app-signing key.
For an existing Play app, reuse its registered upload key; do not generate a
replacement unless following Play's upload-key reset process. For a new app with
no upload key, create one outside Git (the command prompts for passwords):

```sh
umask 077
mkdir -p "$HOME/.android/keys"
keytool -genkeypair -keystore "$HOME/.android/keys/podcst-upload.p12" \
  -storetype PKCS12 -alias upload -keyalg RSA -keysize 3072 -validity 10000
```

Back up the keystore and passwords through your private custody process. Configure
these properties in `$GRADLE_USER_HOME/gradle.properties` (normally
`~/.gradle/gradle.properties`), with mode `600`. Replace the placeholders privately;
use an absolute keystore path, not `~`. Java properties escaping applies to
passwords, including backslashes. Never commit this file or put real passwords in
commands, build logs or CI artifacts.

```properties
podcst.release.storeFile=/absolute/private/path/podcst-upload.p12
podcst.release.storePassword=REPLACE_PRIVATELY
podcst.release.keyAlias=upload
podcst.release.keyPassword=REPLACE_PRIVATELY
```

Export the public upload certificate once. Substitute your actual keystore and
alias; this command prompts for the store password:

```sh
keytool -exportcert -rfc -keystore "$HOME/.android/keys/podcst-upload.p12" \
  -alias upload -file "$HOME/.android/keys/podcst-upload.pem"
export ANDROID_UPLOAD_CERTIFICATE="$HOME/.android/keys/podcst-upload.pem"
keytool -printcert -file "$ANDROID_UPLOAD_CERTIFICATE"
```

Compare its SHA-256 fingerprint with the **upload certificate** in Play Console,
not the app-signing certificate. For the first upload, this is the certificate
you intend to register. Save `ANDROID_UPLOAD_CERTIFICATE` in your shell setup;
the certificate is public and contains no private key.

### Build the upload bundle

From a clean commit, with the [Android toolchain](../CONTRIBUTING.md#android)
installed and JDK `keytool`/`jarsigner`, `unzip` and `shasum` on `PATH`:

```sh
mkdir -p "$HOME/Releases/podcst"
yarn android:release "$VERSION" "$BUILD_NUMBER" \
  "$HOME/Releases/podcst/android-$BUILD_NUMBER"
```

Supply an explicit version name and an unused Play version code (1–2100000000).
The script cannot check Play's allocation; reserve a code higher than previous
uploads. The destination must not exist, its parent must exist outside Git, and
no other build or source edit should run concurrently in this checkout.

The script requires signing configuration, builds `:app:bundleRelease`, and uses
strict JAR verification against a temporary truststore containing only your
approved upload certificate. Unsigned/partly signed bundles, a different signer,
and Android debug certificates fail. Private keys/passwords remain in Gradle;
the release invocation disables configuration caching. Failure removes the newly
created output directory, never an existing release.

The protected output directory contains:

- `app-release.aab` — the only file to upload to Google Play.
- `mapping.txt` and `native-debug-symbols/` — diagnostics from this build; the
  bundle also embeds the native symbols. Every shipped ABI must include Podcst
  JNI and its FULL symbols.
- `upload-certificate.pem`, `upload-certificate.txt`, `signature.txt`,
  `release.txt` (commit/version) and `SHA256SUMS` — local verification records.

Verify retained files with `shasum -a 256 -c SHA256SUMS` inside that directory.
Nothing is uploaded, installed, or submitted by the script. Direct Gradle builds
without the script can still produce unsigned bundles for development/CI.

### GitHub Actions internal releases

The **Android** workflow can build a signed release after its JVM and device jobs
pass. Use **Run workflow** on `main` with `upload_to_play` disabled to retain an
`android-release-<version-code>` artifact for the first manual Play Console upload.
The artifact contains the verified AAB, mapping, embedded native symbols and
checksums. Download it within its 30-day retention period.

Create a GitHub environment named `play-internal`, restricted to `main`, with these
secrets. Reuse the existing upload keystore and its signing values:

- `ANDROID_UPLOAD_KEYSTORE_BASE64`: base64-encoded keystore bytes.
- `ANDROID_UPLOAD_STORE_PASSWORD`, `ANDROID_UPLOAD_KEY_ALIAS`,
  `ANDROID_UPLOAD_KEY_PASSWORD`: the values used by the local release build.
- `ANDROID_UPLOAD_CERTIFICATE_PEM`: the exported public upload certificate.
- `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON`: the Play publisher service-account key;
  needed only when uploading, not for an artifact-only run.

CI passes the keystore path as `ANDROID_UPLOAD_STORE_FILE` and the signing values
as same-named environment variables. Existing `podcst.release.*` Gradle properties
take precedence for local builds. CI credentials stay outside the checkout and
release artifacts; the signing step does not write passwords to Gradle properties.

Create the app and upload/roll out its first signed AAB in Play Console before
enabling API publishing. Grant the service account app-scoped read access and
**Release apps to testing tracks**, and enable the Google Play Android Developer
API in its Cloud project. The workflow publishes only `app.podcst.android` to
`internal`; it sends the mapping file and the bundle's embedded native symbols.

Set repository variable `PLAY_INTERNAL_ENABLED=true` after that setup to publish
automatically on successful `main` Android CI runs. Pull requests and forks never
enter the signing job. Manual runs can explicitly enable `upload_to_play`.
Publishing is serialized, and an older candidate is retained as an artifact but
not uploaded if newer Android-related changes exist on `main` by upload time.
Unrelated web/documentation commits do not suppress an Android release.

Version name comes from `ANDROID_VERSION_NAME` (default `1.0`); version code is
the Android workflow run number plus `ANDROID_VERSION_CODE_OFFSET` (default `0`).
Set the offset so the next code exceeds every previous Play upload, including
other tracks. A rerun uses the same code: if Play already received the bundle,
start a new workflow run instead. First-time publication and ongoing tester-group
membership remain configured in Play Console.

### Remaining artifact and store checks

Validate the bundle and inspect its manifest with the pinned `bundletool` version.
Verify package `app.podcst.android`, version, minimum/target SDK, permissions and
non-debuggable status. Retain unstripped JNI libraries and the full toolchain
receipt alongside the script's outputs before rebuilding. If producing APKs,
inspect `app/build/outputs/native-debug-symbols/release/native-debug-symbols.zip`.
App packaging and the engine share the pinned NDK and ABI list: do not ship an
ABI containing only a dependency's native code but no Podcst JNI library. Require
matching Podcst symbols for every shipped ABI. Pre-stripped third-party libraries
cannot regain debug information through this setting; obtain vendor symbols or
record the reviewed diagnostic limitation. A configuration flag is not proof.

Verify both ELF segment and APK ZIP alignment for **every** packaged native
library using the current [16 KB guidance](https://developer.android.com/guide/practices/page-sizes).
Check `bundletool dump config --bundle=...` for page alignment, inspect generated
and Play-delivered APKs with the selected SDK's `zipalign -c -P 16 4`, and run on a
16 KB environment. NDK/AGP version numbers alone are not evidence.

After separate upload approval, use **Play internal testing**, record its release
and artifact identity, and install from Play. Prove clean install and update.
Internal app sharing and local sideloading are not substitutes for the intended
internal-testing artifact. Under Play App Signing the installed APK uses the
**app-signing certificate**, not normally the upload certificate. Verify the
actual installed signer against Play Console, including any rotation lineage.

## Retiring a build

Every native request names its build: `User-Agent` follows `client.userAgent` in
[`contracts/playback/rules.json`](../contracts/playback/rules.json), for example
`Podcst/1.0 (+https://www.podcst.app; iOS; build 38)`. The build is the store
build number (iOS `CFBundleVersion`, Android `versionCode`), not the marketing
version, which stays `1.0` across Android CI builds. It must be a plain positive
integer on both platforms; a dotted iOS build string does not parse and counts as
below any minimum.

Two optional settings retire builds, read by the proxy on every `/api/*` request:

| Setting | Value |
| --- | --- |
| `NATIVE_MINIMUM_BUILD_IOS` | Lowest iOS build still served, a positive integer |
| `NATIVE_MINIMUM_BUILD_ANDROID` | Lowest Android version code still served, a positive integer |

A native request below its platform's minimum receives 426 `update_required` and
the app shows an update prompt linking to its store. Unset, empty or malformed
settings refuse nothing, so a missing setting cannot take the API down; it also
means a mistyped value silently retires nothing. Once either is set, a native
request that does not state a build is refused. Browsers are never affected.
Deletion status checks and sign-out stay open to retired builds. The full rule is
in the [API contract](../contracts/api/README.md#conventions).

Vercel and Fly are separate origins with separate settings; set both, then
redeploy each, because neither applies a changed setting to a running deployment.
Before raising a minimum, confirm the replacement build is live in that store for
every user, not merely uploaded: a retired build can do nothing but update. Local
and CI debug builds report build `1` and are refused by any minimum above it.
Afterwards, check each origin with a request that carries `X-Podcst-Client: native`
and a retired `User-Agent` (expect 426), the minimum itself (expect 200), and no
marker at all (expect 200). To undo, lower or remove the setting and redeploy;
running apps retry after the refusal's `Retry-After` (five minutes) and drop the
prompt once the refused request succeeds.

## Associations and authentication

Compare verified distribution identities with
[`native-apps.ts`](../src/server/auth/native-apps.ts), native entitlements and the
manifest. Coordinate changes with both authentication and link-routing behavior:
replacing fingerprints can break passkeys as well as links.

Before association activation, deploy and verify the public lookup and anonymous
web fallback. Both supported hosts must serve AASA and assetlinks as HTTPS 200 JSON
without redirects; preserve credential relations and the restricted link paths.
Test cold/warm links from external apps, both hosts, installed/uninstalled fallback,
guest/offline/error paths, superseded links and passkey registration/sign-in on
store-installed physical devices. Cached OS association state requires actual
device evidence, not just successful HTTP requests.

## Privacy and submission review

The app's bundled `PrivacyInfo.xcprivacy` declares these source-observed required
reason uses, checked against Apple's
[reason definitions](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitypereasons):

| Category / reason | App use |
| --- | --- |
| User defaults / `CA92.1` | App-owned library and API cache settings |
| File timestamp/metadata / `C617.1` | Metadata of downloaded/cache files within the app container |
| System boot time / `35F9.1` | Elapsed playback calculations, not off-device boot-time reporting |
| Disk space / `85F4.1` | User-visible download storage/free-space display, not remote reporting |

This is **not** a completed collection/tracking disclosure or a dependency audit.
Generate Xcode's privacy report from the final archive, inspect all embedded SDK
manifests and native dependencies, and review the actual network/data flows.
Reconcile account/email data, private feed locators, listening/library state,
caches, diagnostics and backup retention with the privacy policy and store forms.
Do not assert no data collection because playback can be anonymous.

Before public submission, record reviewer/date/current official requirements and
owner acceptance for:

- [Apple review guidelines](https://developer.apple.com/app-store/review/guidelines/),
  [account deletion](https://developer.apple.com/support/offering-account-deletion-in-your-app/),
  [privacy manifests](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files)
  and [App Privacy details](https://developer.apple.com/app-store/app-privacy-details/).
- [Google user-data/deletion policy](https://support.google.com/googleplay/android-developer/answer/10144311),
  [testing eligibility](https://support.google.com/googleplay/android-developer/answer/14151465),
  [target API requirements](https://support.google.com/googleplay/android-developer/answer/11926878),
  [app signing](https://developer.android.com/studio/publish/app-signing),
  [foreground-service types](https://developer.android.com/develop/background-work/services/fgs/service-types)
  and native page sizes.
- Accurate screenshots/features, age/audience declarations, support contact and
  escalation, accessible deletion entry points and truthful retention/remote-device
  limits. Provide reproducible review access without an authentication bypass or
  credentials in public docs.
- Final physical accessibility/audio/state evidence and deletion/recovery gates.
  Unimplemented, untested or owner-undecided behavior stays blocked; internal store
  acceptance or green CI does not approve public submission.
