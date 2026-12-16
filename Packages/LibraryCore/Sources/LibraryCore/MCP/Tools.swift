// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation

/// Tool definitions for `tools/list`: the descriptions are what the agent reads, so they say how to use each tool.
enum Tools {
    typealias Obj = [String: Any]

    private static func str(_ d: String) -> Obj { ["type": "string", "description": d] }
    private static func strs(_ d: String) -> Obj { ["type": "array", "items": ["type": "string"], "description": d] }
    private static func schema(_ props: Obj, required: [String] = []) -> Obj {
        ["type": "object", "properties": props, "required": required, "additionalProperties": false]
    }
    private static func tool(_ name: String, _ description: String, _ input: Obj) -> Obj {
        ["name": name, "description": description, "inputSchema": input]
    }

    nonisolated(unsafe) static let all: [Obj] = [ // immutable after init
        tool("search_books", """
            Search the user's ebook library. Returns one page of books (id, title, authors, series, series_index, tags, format, \
            has_cover, progress 0-1, status, rating) plus `total` matches. `query` is free text matched against title, authors, \
            series, tags AND the book description, so it finds books by what they are about. Matching is an AND of word prefixes: \
            every word must match somewhere ("wiz" matches "wizard"), so long sentences usually return nothing. If nothing matches, \
            try fewer or different keywords (for "a series where a boy is whisked away by a wizard and his aunt", search `wizard`, \
            then read the descriptions with include_description=true). The other filters narrow the results (including `has_cover`) \
            and combine with `query`. Page with `offset`. Use the returned ids with get_book, update_books and set_cover.
            """, schema([
            "query": str("Free text; each word is prefix-matched against title, authors, series, tags and description."),
            "author": str("Exact author name, as returned by list_authors."),
            "series": str("Exact series name, as returned by list_series."),
            "tag": str("Exact tag name, as returned by list_tags."),
            "collection_id": str("Collection id, from list_collections."),
            "status": ["type": "string", "enum": ["unread", "reading", "finished"]],
            "format": ["type": "string", "enum": ["epub", "pdf", "mobi", "azw3", "cbz"]],
            "has_cover": ["type": "boolean", "description": "Filter by whether the book has a cover image (false finds books missing a cover)."],
            "sort": ["type": "string", "enum": ["title", "author", "dateAdded", "recentlyRead", "series", "published"],
                     "description": "Default title. dateAdded, recentlyRead and published are newest first."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 200, "default": 25],
            "offset": ["type": "integer", "minimum": 0, "default": 0],
            "include_description": ["type": "boolean", "default": false,
                                    "description": "Add each book's description (can be long; use a small limit)."],
        ])),
        tool("get_book", """
            Full metadata of one book by id: title, authors (with sort names), series and index, publisher, language, published \
            date, isbn, description, tags, collections (id and name), format, has_cover, date added, reading progress and status, \
            and the user's review rating and note.
            """, schema(["id": str("Book id from search_books.")], required: ["id"])),
        tool("list_authors", "List every author in the library with the number of books, in sort-name order. Use the names with search_books `author`.", schema([:])),
        tool("list_series", "List every series with its number of books. Use the names with search_books `series`.", schema([:])),
        tool("list_tags", "List every tag with its number of books. Use the names with search_books `tag`, update_books add_tags / remove_tags.", schema([:])),
        tool("list_collections", "List the user's collections (id, name, number of books). Use the ids with search_books, add_to_collection and remove_from_collection.", schema([:])),
        tool("update_books", """
            Edit metadata and tags of up to 500 books at once. `set` replaces the given fields on every listed book (title, \
            authors as a list of names, series, series_index, publisher, language, published_date, isbn, description; null \
            clears a field; setting series to null also clears series_index). add_tags / remove_tags change tags. Returns per \
            book the changed fields as `before` and `after`; books that would not change are left out and unknown ids are \
            listed. For bulk edits call it first with dry_run=true, check the result, then repeat with dry_run=false. Changes \
            sync to the user's other devices and show in the app immediately. There is no delete.
            """, schema([
            "ids": strs("Book ids (1 to 500)."),
            "set": schema([
                "title": str("New title."),
                "authors": strs("Replaces all authors, in order."),
                "series": ["type": ["string", "null"]],
                "series_index": ["type": ["number", "null"]],
                "publisher": ["type": ["string", "null"]],
                "language": ["type": ["string", "null"], "description": "Language code such as en."],
                "published_date": ["type": ["string", "null"], "description": "As ISO date text, e.g. 1997-06-26 or 1997."],
                "isbn": ["type": ["string", "null"]],
                "description": ["type": ["string", "null"]],
            ]),
            "add_tags": strs("Tags to add (created if new)."),
            "remove_tags": strs("Tags to remove."),
            "dry_run": ["type": "boolean", "default": false, "description": "Report what would change without writing."],
        ], required: ["ids"])),
        tool("create_collection", "Create an empty collection (a named shelf). Returns its id.", schema(["name": str("Collection name.")], required: ["name"])),
        tool("add_to_collection", "Add books to a collection (1 to 500 ids). Books already in it are left alone; unknown ids are listed.",
             schema(["collection_id": str("From list_collections or create_collection."), "book_ids": strs("Book ids.")],
                    required: ["collection_id", "book_ids"])),
        tool("remove_from_collection", "Remove books from a collection (1 to 500 ids). The books stay in the library.",
             schema(["collection_id": str("From list_collections."), "book_ids": strs("Book ids.")],
                    required: ["collection_id", "book_ids"])),
        tool("set_cover", """
            Set or replace a book's cover image from base64-encoded PNG, JPEG, HEIC, or WebP image bytes (optional data: URL \
            prefix accepted). Updates thumbnails, syncs to other devices, and refreshes the app immediately.
            """, schema([
            "id": str("Book id from search_books."),
            "image_base64": str("Base64-encoded image bytes (PNG, JPEG, HEIC, or WebP; optional data:image/...;base64, prefix)."),
        ], required: ["id", "image_base64"])),
    ]

    static let names = Set(all.map { $0["name"] as! String })
}
