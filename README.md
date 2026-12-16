# Quire

![Quire](docs/hero.webp)

A fast, native ebook library and reader for Apple Silicon Macs, built to be run by your AI as well as by you.

Quire opens a 10,000-book library instantly and reads EPUB, PDF, MOBI, AZW3 and CBZ. Your library lives on your Mac:
no account, no cloud.

Quire includes a local [Model Context Protocol](https://modelcontextprotocol.io) server. Turn it on from the MCP
button in the sidebar, copy the command for your agent, and ask in plain words:

- "What was the series where a boy gets whisked away by a wizard and his aunt?"
- "Some authors are written 'Last, First'. Fix them all, and show me the changes first."
- "Set the series and book numbers for everything by this author, in publication order."
- "Find the books without a cover and add one."
- "Make a collection of the Agatha Christie books I haven't read yet."

Agents can search titles, authors, series, tags and descriptions; read full book details and reading progress; edit
metadata and tags on up to 500 books at once (with a dry-run preview); manage collections; and set covers. They can't
delete books. The server listens on `127.0.0.1` only, refuses browser origins, and requires an access key that you
can replace at any time.

Works with Claude Code, Antigravity, Gemini CLI, Cursor and any other MCP client that speaks Streamable HTTP.

## What's in it

- **Library**: grid, shelf and list views; series, authors, collections and smart shelves; a watch folder that
  imports new books as they appear; one-step import of a whole calibre library.
- **Reader**: bundled reading fonts, paper textures and a page-turn animation; highlights and notes with export;
  search; Read Aloud; a comic reader for CBZ.
- **Companion**: catch up on the story so far, ask about a character or a passage, with nothing from past your page.
  Runs on Apple's on-device model; optional illustrated maps and portraits use your own Gemini key.
- **Reading life**: daily goal, streaks and stats, a year-in-review "Wrapped", and quote cards to share as images.

## Speed

Measured against calibre 6.11 on the same Mac (Mac Studio, M1 Max, 32 GB, macOS 27.2), each app using its own
isolated synthetic library. Times are medians of 5 to 11 runs after a warm-up.

![How many times faster Quire is than calibre](docs/benchmarks.svg)

| Operation | calibre | Quire | Quire is |
|---|---:|---:|---:|
| Import 300 EPUBs | 5.65 s | 0.204 s | **27.7× faster** |
| Copy in a 400-book calibre library | 3.50 s | 0.294 s | **11.9× faster** |
| Extract the text of 300 chapters | 326 ms | 11.05 ms | **29.5× faster** |
| Load a page of the library during an import | 12.57 ms | 1.08 ms | **11.6× faster** |
| Sort by recently read | 4.21 ms | 0.40 ms | **10.6× faster** |
| First page of a 10,000-book library | 0.415 ms | 0.304 ms | 1.36× faster |
| Jump to book 8,000 | 0.403 ms | 0.370 ms | 1.09× faster |
| A page deep into a series | 0.394 ms | 0.391 ms | the same |

How it was measured: Quire's numbers come from its library engine (`LibraryCore`, release build) without the UI;
calibre's from its own library APIs through `calibre-debug`. The two apps do some jobs differently (calibre reads
import metadata one book at a time, Quire in parallel; the calibre transfer is calibre's copy-between-libraries,
Quire's is its calibre importer), so these compare the workflows a user runs, not identical code paths. The libraries
are synthetic and small per book, so real collections will differ. calibre 6.11 is not the latest release.

## Repository layout

| Path | What |
|---|---|
| `App/` | The Mac app (SwiftUI), generated with [XcodeGen](https://github.com/yonaskolb/XcodeGen) from `project.yml` |
| `Packages/LibraryCore/` | Database, import (EPUB, PDF, MOBI/AZW3, CBZ), queries, metadata lookup, MCP server |
| `Packages/ReaderKit/` | The reader: WKWebView for reflowable books, PDFKit for PDFs |

`CLAUDE.md` holds the architecture decisions and project rules.

## Building

Requirements: an Apple Silicon Mac, macOS 26, Xcode 26, XcodeGen (`brew install xcodegen`).

```bash
cd App && xcodegen generate && open Quire.xcodeproj
```

Set your own development team in Xcode (or in `App/project.yml`) to sign and run it.

Tests:

```bash
cd Packages/LibraryCore && swift test
cd Packages/ReaderKit && swift test
```

## License

Quire is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as
published by the Free Software Foundation, either version 2 of the License, or (at your option) any later version.
See [LICENSE](LICENSE).
