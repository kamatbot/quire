# Quire

Native ebook library + reader for Apple Silicon Macs. Licensed GPL-2.0-or-later (see LICENSE). Goals: instant with 10k+ books, great for AI agents (local MCP server), configurable reader.

## Stack (decided)

- **Client**: Swift 6, SwiftUI (+ AppKit where SwiftUI is too slow). arm64 only. macOS 26+.
- **Local DB**: SQLite via GRDB (WAL, FTS5). One DB file per library.
- **Sync and the Cloudflare service are not in this repo** (user decision 2026-12-11). Don't add networking to other devices or a server here.
- **Book storage**: original files kept untouched, content-addressed: `Books/<sha256[0..2]>/<sha256>.<ext>`. No custom book format — EPUB stays the source of truth. Speed comes from a per-book index built at import (metadata, spine, TOC, per-chapter lengths in SQLite; cover thumbnails on disk), so the library never opens a book file.
- **Reader**: WKWebView + `WKURLSchemeHandler` serving straight from the zip (phase 2). PDF via PDFKit.
- **Metadata**: Open Library + Google Books, called directly from the client.

## Layout

- `Packages/LibraryCore/` — Swift package: DB, EPUB/PDF/MOBI/CBZ import, queries, metadata lookup, MCP server. No UI.
- `Packages/ReaderKit/` — Swift package: the reader (`ReaderView(library:bookId:onClose:)`), depends on LibraryCore.
- `App/` — xcodegen project, one macOS target. Run `xcodegen` in `App/` after changing `project.yml`.

## UI rules

- Use stock SwiftUI/AppKit components and system materials, fonts and colors. No custom chrome where a system control exists.
- Fresh installs show a real empty state with an import call-to-action. Demo/seed data only behind an explicit DEBUG launch argument.

## Data model

- Book, readingState, annotation, collection and review rows carry `hlc` (hybrid logical clock: `<unix ms, 15 digits>-<counter, 4 hex>-<deviceId>`), `dirty` and `deleted`. Every mutation stamps a fresh HLC; deletes are tombstones, never row removal. Keep this even though sync is not in this repo: libraries must stay compatible with sync-enabled builds.

## Rules for all work here

- New source files start with the SPDX header: `// SPDX-License-Identifier: GPL-2.0-or-later` and `// Copyright (C) 2026 The Quire authors`.
- Minimum code that works. No speculative abstractions, no protocol with one implementation, no config for values that never change. Prefer stdlib / platform frameworks; add a dependency only when it replaces substantial code.
- Mark deliberate shortcuts with a `// ponytail: <ceiling>, <upgrade path>` comment.
- Non-trivial logic leaves one runnable test behind. Validate input at trust boundaries (server requests, imported files).
- Never print or commit secrets.
- Conventional commits, one task per commit. Subagents do not commit — the main session reviews the diff, runs the tests, then commits.
