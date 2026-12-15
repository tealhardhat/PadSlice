# Local iPad builds

This folder is ours, not the developer's. It holds the scripts for building Polyform Slicer on this Mac and installing it on the iPad. Everything else in the repo tracks the official releases. Our own changes are separate commits on top, so they can be dropped one at a time.

## Build and install

```sh
local/build.sh device          # about 35 min from scratch, about 6 min when only Swift changed
local/sign-install.sh          # re-sign with the free Personal Team and install on the iPad
```

`local/build.sh simulator` builds for the iPad simulator instead.

Requirements: Homebrew `xcodegen ninja autoconf automake libtool pkg-config python@3.12`, Xcode 27.x, and the iPad connected with Developer Mode on.

## Why the build differs from docs/release/BUILD.md

| Problem | Workaround |
|---|---|
| `native-build.py fetch` gives git 600 s, and the engine checkout takes about 20 min here | `build.sh` fetches both pinned engine checkouts first, with no time limit. The script then finds them in place and skips them. |
| git over HTTP/2 to GitHub is slow (about 175 KB/s) | `build.sh` makes git use HTTP/1.1, which runs about 4× faster. |
| CMake's dependency downloads don't retry, and long transfers get reset | `prefetch-deps.py` downloads every archive with retries and checks its hash. |
| Boost 1.84's Boost.Locale fails to configure on CMake 4.5 | `build.sh` installs CMake 4.0.3 into `build/tools` and uses it. |
| The release pins the iOS 27.0 SDK exactly, and this Mac has 27.2 | Commit "build: accept any iOS 27.x SDK". Drop it once the developer moves to 27.2. |
| The app bundles the release's source archive, which isn't in git | `build.sh` downloads it from the GitHub release and checks its SHA-256. |

## Signing

The free Personal Team can't use `org.polyform.Studio` or push notifications. The build is therefore signed as `<your bundle ID>`, with no push entitlement. The signature lasts 7 days, so to renew it, run `sign-install.sh` again.

`sign-install.sh` uses the newest Xcode-managed profile for that bundle ID. If the profile has expired, Xcode has to make a new one. Build any app with that bundle ID for the iPad using `-allowProvisioningUpdates`, then run `sign-install.sh` again.

## Our commits

- **build: accept any iOS 27.x SDK.** A build-only change.
- **Add local diagnostic logging.** Writes `PFDIAG` lines to stderr. To view them, run `xcrun devicectl device process launch --console --device <iPad> <your bundle ID>`. Drop this commit for a clean build.
- **Fix AMS filament matching for P2S (and P1S) in LAN mode.** Drop it if the developer ships his own fix that covers these printers.

## Taking a new release

```sh
git fetch upstream --tags
git rebase --onto <new-tag> <old-tag> <branch>   # or merge the new tag
```

Then run `local/build.sh device`. If the developer changed `core/patches`, delete `build/native/patched-upstream*` first.
