---
layout: default
title: Overview
nav_order: 1
---

# swift-protect documentation

Build a protected copy of your Swift app, inspect the compiled binary and keep the mapping you need to decode production logs. Your original Xcode project stays untouched.

```sh
swift-protect protect MyApp.xcworkspace -o Releases
```

[Download swift-protect](https://github.com/Pear-sudo/swift-protect/releases) · [View the demo on GitHub](https://github.com/Pear-sudo/swift-protect/tree/main/Examples/Workspace)

## Start here

- [Getting started](getting-started.md) — Build the demo, protect an app and install it on a device.
- [How protection works](protection.md) — Find the protected workspace, archive and reports. Manage the build cache.
- [Migration guide](migration.md) — Upgrade from v0.3.0 and replace old comment directives.

## Choose what to protect

- [Swift macro reference](annotations.md) — Keep names that matter to saved data, protect string arguments and control caching.
- [Logging and diagnostics](logging.md) — Recover log messages and integrate custom logging macros.
- [Configuration](configuration.md) — Override Xcode discovery and supply project-specific settings.

## Review a release

- [Binary auditing](binary-audit.md) — Inspect an exported app and review what remains readable.
- [Command-line reference](cli-reference.md) — Choose a command, its inputs and where to write the results.
- [Architecture and limitations](architecture.md) — Follow the process from Swift compiler records to verified products.
