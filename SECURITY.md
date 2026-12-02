# Security

## Reporting a problem

Please report security problems privately, not in a public issue. Use **[Report a vulnerability](https://github.com/nixocode/nixocode-Faders/security/advisories/new)** on this repository's Security tab, and include:

- what you found and how to reproduce it
- your Faders version and macOS version
- your output device, if it matters (for example AirPods or a USB headset)

Faders is maintained by one person in their spare time, so replies may take a few days. Fixes ship in a new release, and you'll be credited unless you'd rather not be.

## Supported versions

Only the [latest release](https://github.com/nixocode/nixocode-Faders/releases/latest) gets security fixes. If you built Faders from source, update with `git pull && ./scripts/install.sh`.

## What Faders does with your audio

- It has no networking code and never connects to the internet.
- It asks for macOS's audio recording permission only so it can change other apps' volume. Audio passes through memory on its way to your speakers; nothing is recorded or saved.
- Release builds are made by GitHub Actions from this public source, and a published release can't be changed afterwards. To check a download, compare its SHA-256 with the one on the release page, or run `gh attestation verify Faders.zip -R nixocode/nixocode-Faders`.
