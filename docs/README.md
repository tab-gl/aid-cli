# Ace ID CLI — Drop-In Documentation Bundle (`v2.2.2`)

This folder contains framework-agnostic Markdown pages and machine-readable
indexes designed to be copied directly into an existing documentation site
(Fumadocs, Nextra, Docusaurus, VitePress, Astro Starlight, or custom MDX/Markdown
pipelines).

## Contents

| File | Purpose |
| --- | --- |
| `meta.json` | Ordered page slugs, titles, and sidebar navigation metadata |
| `commands.json` | Structured command catalog (`command`, `category`, `summary`, `usage`, `keywords`, `examples`) |
| `search-index.json` | Section-level search index (`id`, `slug`, `title`, `section`, `content`) for client or edge search |
| `index.md` | CLI overview and feature summary |
| `installation.md` | Per-platform installation (curl installer, apt, Homebrew, Scoop, Termux, 9-target standalone binaries) |
| `getting-started.md` | End-to-end walkthrough from login to verified project setup |
| `commands.md` | Categorized command reference, global flags, and JSON/error contracts |
| `profiles-and-projects.md` | Named configuration profiles and multi-project registry |
| `sdk.md` | `ace-id` SDK lifecycle, version pinning, and Android SHA-256 verification |
| `examples.md` | Copy-ready workflow recipes (dev, staging/prod, CI, channels, accessibility) |
| `migration.md` | Migrating from `ace-id-cli` (v1) and `ace-id-sdk` to `@tab-gl/aid-cli` and `ace-id` |
| `troubleshooting.md` | Diagnostic workflows linked to `aid doctor`, `aid network diagnose`, and error codes |
| `rollback.md` | Recovering from failed upgrades, interrupted setup, or corrupt local files |

## How to Integrate

1. Copy the `docs/` contents into your site's CLI docs directory (for example,
   `content/docs/cli/` in Fumadocs or `docs/cli/` in Docusaurus/VitePress).
2. Every `.md` file starts with standard YAML frontmatter (`title`,
   `description`, `sidebar_position`). Rename `.md` to `.mdx` if your site
   requires MDX extensions (all files avoid raw JSX so they parse cleanly in both).
3. Load `search-index.json` and `commands.json` if your site renders a custom
   command palette or instant search box.
