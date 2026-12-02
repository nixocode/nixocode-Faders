# Contributing

Bug reports, ideas and pull requests are all welcome.

- **Bugs and ideas:** open an [issue](https://github.com/nixocode/nixocode-Faders/issues/new/choose). For a bug, say your macOS version, your output device (for example AirPods or the built-in speakers) and which app was affected.
- **Security problems:** please don't open an issue; see [SECURITY.md](SECURITY.md).

## Building and testing

You need macOS with Apple's Command Line Tools or Xcode 26 or newer.

```sh
swift test               # runs the tests
./scripts/build-app.sh   # builds build/Faders.app and build/Faders.zip
./scripts/install.sh     # builds, installs in Applications and opens it
```

## Pull requests

- Keep each pull request to one change, and say how you tested it: which Mac, macOS version and output device.
- The `build` check (tests plus a full app build) must pass before a pull request can be merged.
- Merging into `main` publishes a release only when it changes the version in `Support/Info.plist`. Bump `CFBundleShortVersionString` and `CFBundleVersion` only when you mean to release.
- The real-time audio code must never allocate, lock or log on the audio thread. The comments in `TapRenderer.swift` explain why.
