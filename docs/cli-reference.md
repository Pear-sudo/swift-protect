---
layout: default
title: CLI reference
nav_order: 8
---

# Command-line reference

For command help, run `.build/release/swift-protect -h` or `.build/release/swift-protect protect -h`. The examples below assume that `swift-protect` is on your `PATH`. In zsh, run `source <(swift-protect completions zsh)` after `compinit` to enable completion.

## Inspect and protect

```sh
swift-protect inspect MyApp.xcworkspace
swift-protect protect MyApp.xcworkspace -o Releases
```

Both accept an Xcode project or workspace. Use `--scheme`, `--configuration`, `--platform` or `--destination` to select a build. See [configuration](configuration.md) for dependency and source paths.

`protect` uses the project’s signing settings unless you pass `--no-sign`.

`-o` selects a parent directory. The default is the current directory. Each run creates `Release-YYYYMMDD-HHMMSS` and adds a numeric suffix on collision. To choose a fixed path for a candidate build, use `--release-dir`.

```sh
swift-protect protect MyApp.xcworkspace --release-dir ../Protected/Candidate
```

Adding `-f` to `--release-dir` replaces a marked protector directory after successful verification. **Replacement discards the previous mapping.** Keep a separate directory for every distributed version.

## Audit and decode

```sh
swift-protect audit MyApp.ipa --release ../Protected/Candidate -o export-audit.json
swift-protect decode-log --release ../Protected/Candidate device.log
```

Both `audit` and `decode-log` accept `--mapping path/to/mapping.json` in place of `--release`. The decoder reads a UTF-8 file or standard input. To convert a legacy encrypted mapping once, run `swift-protect import-mapping old.aesgcm --key-file old-base64-key -o mapping.json`.

For review options see [binary auditing](binary-audit.md).
