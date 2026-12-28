---
layout: default
title: How protection works
nav_order: 3
---

# How protection works

The CLI builds your original project to learn which declarations each reference uses. It rewrites a separate copy, builds the protected products and inspects their binaries. The original project stays in place.

## What changes

- Each release gets new identifiers and filenames. A declaration and its callers can change together across targets.
- The protector uses the compiler’s view of the selected build. If a name needs to stay stable outside that build, [preserve it in source](annotations.md#preserve-a-name).
- Selected strings are reconstructed at runtime. Supported logging calls use [event IDs](logging.md) that you can decode with the release mapping.
- The CLI checks the protected products and writes a [binary audit](binary-audit.md). A successful build cannot establish that a database upgrade or a runtime lookup still works.

## Understand the output

A successful run writes `verified.json` after the build and verification checks pass. A failed run can leave a partial directory for diagnosis. The release contains sensitive data, including the original names and logging templates in the mapping. Distribute only the signed app produced from the protected sources.

| Path | Purpose |
| --- | --- |
| `source/` | The rewritten checkout to open in Xcode. |
| `<App>.xcarchive/` | Protected app in `Products/Applications/` and private debug symbols in `dSYMs/`. |
| `VerifiedBuild/Build/Products/` | Standalone products for tools and simulator builds. Omitted for archive-only releases. |
| `mapping.json` | Original names, source locations and log templates for this release. Stored locally as plaintext with owner-only permissions. |
| `verified.json` | Verified schemes and products, relative paths to archives and apps, and counts of renamed declarations and edited tokens. |
| `semantic-audit.json` | Readable information found in the products, its location and which findings need review. |
| `discovery.json` | The modules, source membership, products and dependencies discovered for this build. |
| `coverage.json`, `exclusions.json`, `retained-names.json` | Rename coverage and the reasons individual names stayed unchanged. |
| `logging.json`, `strings.json` | Log arguments left unchanged and selection decisions for string literals. |
| `inspection.json`, `diagnostics.json` | Checks for original compiler identities, source filenames and log messages. |

For a summary of retained names, run `python3 Scripts/review-retained-names.py ../Protected/Candidate --summary`.

## Reuse build work

Repeat the same `protect` command with the same output parent. The first run populates `.swift-protect-cache/<workspace-id>/` beside your releases. Subsequent runs share its package checkouts and Xcode build data. Each workspace path has its own cache, separate from the one Xcode uses for development. Only one release can use a given cache at a time.

Swift identifiers and protected filenames are randomized again on every run. Xcode can reuse unchanged work in the original build. Expect the protected sources to recompile. See [cache reuse](architecture.md#cache-reuse) for when the protector starts a fresh index.

The cache contains original source and build products. Keep it private. To reclaim space, delete the cache directory when no release is running. The next run rebuilds it. Deleting a release leaves the cache intact. Keep each distributed release for its unique mapping and symbols.
