// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation

/// Minimal read-only DOM built with Foundation's `XMLParser` (XMLDocument is macOS-only).
/// Namespace prefixes are stripped from element and attribute names: `dc:title` → `title`, `opf:file-as` → `file-as`.
final class XMLNode {
    let name: String
    let attributes: [String: String]
    var children: [XMLNode] = []
    var text = ""       // own direct text
    fileprivate var span = 0..<0 // own + descendants' text in document order, as a byte range of `source`
    fileprivate var source: TextBuffer?

    init(name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }

    subscript(attribute: String) -> String? { attributes[attribute] }

    /// All descendants (depth-first, document order) with this local name.
    func all(_ name: String) -> [XMLNode] {
        var out: [XMLNode] = []
        for c in children {
            if c.name == name { out.append(c) }
            out += c.all(name)
        }
        return out
    }

    func first(_ name: String) -> XMLNode? {
        for c in children {
            if c.name == name { return c }
            if let hit = c.first(name) { return hit }
        }
        return nil
    }

    func child(_ name: String) -> XMLNode? { children.first { $0.name == name } }

    /// Text of this node and all descendants, whitespace-collapsed.
    var allText: String {
        guard let source else { return "" }
        return String(decoding: source.bytes[span], as: UTF8.self).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func parse(_ data: Data) throws -> XMLNode {
        let builder = Builder()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = builder
        guard parser.parse(), let root = builder.root else {
            throw EPUBError.malformedXML(parser.parserError?.localizedDescription ?? "empty document")
        }
        return root
    }

    private static func local(_ qname: String) -> String {
        guard let i = qname.lastIndex(of: ":") else { return qname }
        return String(qname[qname.index(after: i)...])
    }

    fileprivate final class TextBuffer { var bytes: [UInt8] = [] } // all text once, so a subtree's text is a slice

    private final class Builder: NSObject, XMLParserDelegate {
        var root: XMLNode?
        var stack: [XMLNode] = []
        let buffer = TextBuffer()

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            guard stack.count < 256 else { return parser.abortParsing() } // absurd nesting = hostile input
            var attrs: [String: String] = [:]
            for (k, v) in attributeDict { attrs[XMLNode.local(k)] = v }
            let node = XMLNode(name: XMLNode.local(elementName), attributes: attrs)
            stack.last?.children.append(node)
            if root == nil { root = node }
            node.source = buffer
            node.span = buffer.bytes.count..<buffer.bytes.count
            stack.append(node)
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if let node = stack.popLast() { node.span = node.span.lowerBound..<buffer.bytes.count }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard let node = stack.last else { return }
            node.text += string
            buffer.bytes.append(contentsOf: string.utf8)
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            self.parser(parser, foundCharacters: String(decoding: CDATABlock, as: UTF8.self))
        }
    }
}
