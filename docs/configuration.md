---
layout: default
title: Configuration
nav_order: 7
---

# Configuration

Most projects can use the defaults. Start with `swift-protect inspect MyApp.xcworkspace` to see which targets Xcode discovered.

Use `--configuration AppStore` for a custom build configuration. Override the inferred platform with `--platform` or `--destination`. Use `--source-root` when dependencies extend beyond the inferred common directory. Use `--package-cache` only to override automatic caching with an already resolved Xcode `SourcePackages` directory. This asks Xcode to honor the lockfile and skip routine package updates. Missing dependencies can still require network access. Avoid sharing a writable override with another build.

For persistent exceptions, place `.swift-protect.json` beside the project or workspace, or supply `--config path.json`. This example adds a build script input, selects a scheme, preserves a name across modules and blocks a staging hostname.

```json
{
  "additionalInputs": ["BuildSupport"],
  "schemeOverrides": {"MyApp": "MyApp Distribution"},
  "preserve": ["LegacyDocument"],
  "semanticAudit": {"forbiddenText": ["private-staging.example"]}
}
```

Staged inputs and `nonProductDirectories` use paths relative to the source root. Only unused development sources can be listed as non-product directories. Additional overrides include `sourceTextMacros`, `macroGeneratedNames`, `protectedLogging` and `protectedStrings`. Unknown settings fail the command. See [architecture and limitations](architecture.md) for details of each check.
