---
layout: default
title: Getting started
nav_order: 2
---

# Getting started

Download the macOS executable for your architecture from [GitHub Releases](https://github.com/Pear-sudo/swift-protect/releases) or build it from source. Both paths require full Xcode. Check your setup with `xcodebuild -version` and `swift --version`.

To follow the demo from source, start with a local copy of this repository.

```sh
git clone https://github.com/Pear-sudo/swift-protect.git
cd swift-protect
```

## Try the included workspace

Build the CLI on macOS 14 or later with full Xcode selected and Swift 6.2 or later. The first build may download the dependencies pinned in `Package.resolved`. Only process trusted projects, since Xcode and SwiftPM can execute their scripts, plug-ins and manifests.

Run these commands from the repository root.

```sh
swift build -c release --product swift-protect
.build/release/swift-protect inspect Examples/Workspace/Demo.xcworkspace
.build/release/swift-protect protect Examples/Workspace/Demo.xcworkspace -o Releases
```

The example has two frameworks and a command-line client. `inspect` prints the target and product plan. `protect` builds the three products, creates a directory under `Releases/` and prints the path to the rewritten workspace. The test target is excluded.

To use the locally built command for the rest of this guide, run this from the repository root in your current shell.

```sh
export PATH="$PWD/.build/release:$PATH"
```

## Protect an app

```sh
swift-protect protect MyApp.xcworkspace -o ../Protected
```

Pass the `.xcodeproj` instead if your app builds directly from a project. Xcode supplies the target graph and build settings. The default configuration is `Release`. Each run uses fresh random names.

By default the protector follows each application's dependencies, including embedded extensions and build-time macros. It skips unrelated tools and sample clients. Workspaces without apps keep all non-test root products. Use `--scheme <name>` with `inspect` or `protect` to select a specific product. Check `discovery.json` for the selected modules and excluded targets.

The protected build uses each target's Xcode signing settings. If a target requires signing, make sure the necessary certificates and provisioning profiles are available on the build machine. To verify the transformation without signing, add `--no-sign` to `protect`.

1. **Before the build**, check which names your app depends on at runtime. Public names can change when consumers are rebuilt together. Preserve names used by external callers, database migrations, serialized data, reflection and string lookups. See [source contracts](annotations.md).
2. **After verification**, use the printed app path to install the development-signed app on a device covered by its profile. Exercise the app, including upgrades from existing installations.
3. **For distribution**, open the printed `.xcarchive` in Xcode Organizer or pass it to `xcodebuild -exportArchive`. You can use the same archive for TestFlight and App Store Connect without recompiling. Keep the archive, mapping and reports private for debugging and log decoding.

`-o` selects a parent directory. The default is the current directory. Each run creates `Release-YYYYMMDD-HHMMSS` and adds a numeric suffix on collision. To choose a fixed path for a candidate build, use `--release-dir`.

```sh
swift-protect protect MyApp.xcworkspace --release-dir ../Protected/Candidate
xcrun devicectl device install app --device YOUR_DEVICE_UDID \
  ../Protected/Candidate/MyApp.xcarchive/Products/Applications/MyApp.app
swift-protect audit ../Protected/Candidate/MyApp.xcarchive --release ../Protected/Candidate -o archive-audit.json
swift-protect decode-log --release ../Protected/Candidate device.log
```

Adding `-f` to `--release-dir` replaces a marked protector directory after successful verification. **Replacement discards the previous mapping.** Keep a separate directory for every distributed version.

Next, [review the output](protection.md#understand-the-output) and [check the audit](binary-audit.md).
