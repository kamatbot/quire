// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import AppKit
import LibraryCore
import SwiftUI

/// The Mac app's local MCP server for AI agents: off until the user turns it on from the MCP screen.
@MainActor @Observable final class AgentAccess {
    private let http: MCPHTTP
    private(set) var running = false
    private(set) var error: String?
    private(set) var token = Keychain.mcpToken ?? ""
    private static let key = "mcpEnabled"
    nonisolated static let url = "http://127.0.0.1:\(MCPHTTP.defaultPort)/mcp"

    init(library: Library) {
        http = MCPHTTP(server: MCPServer(library: library)) { Keychain.mcpToken }
        if UserDefaults.standard.bool(forKey: Self.key) { Task { await setEnabled(true) } }
    }

    func setEnabled(_ on: Bool) async {
        error = nil
        if on {
            if token.isEmpty { token = Keychain.regenerateMCPToken() }
            do { try await http.start(); running = true } catch {
                self.error = "Can’t listen on port \(MCPHTTP.defaultPort): \(error.localizedDescription)"
                running = false
            }
        } else {
            http.stop(); running = false
        }
        UserDefaults.standard.set(running, forKey: Self.key)
    }

    func regenerate() { token = Keychain.regenerateMCPToken() }
}

/// Where each client takes the server: a command or a JSON entry. `masked` swaps the key for dots on screen;
/// Copy always gets the real key.
enum AgentClient: String, CaseIterable, Identifiable {
    case claudeCode = "Claude Code", antigravity = "Antigravity", gemini = "Gemini CLI", other = "Cursor & others"
    var id: Self { self }

    var where_: String {
        switch self {
        case .claudeCode: "Run this in Terminal:"
        case .antigravity: "Add to ~/.gemini/config/mcp_config.json, inside \"mcpServers\":"
        case .gemini: "Add to ~/.gemini/settings.json, inside \"mcpServers\":"
        case .other: "Add to the app’s MCP config (for Cursor, ~/.cursor/mcp.json), inside \"mcpServers\":"
        }
    }

    func snippet(token: String) -> String {
        let auth = "Bearer \(token)"
        switch self {
        case .claudeCode:
            return #"claude mcp add --transport http quire \#(AgentAccess.url) --header "Authorization: \#(auth)""#
        case .antigravity, .gemini, .other:
            let field = self == .antigravity ? "serverUrl" : self == .gemini ? "httpUrl" : "url"
            return """
            "quire": {
              "\(field)": "\(AgentAccess.url)",
              "headers": { "Authorization": "\(auth)" }
            }
            """
        }
    }
}

/// The MCP screen: what agents can do with the library, how it stays safe, and how to connect one.
struct AgentsScreen: View {
    let access: AgentAccess
    @State private var client = AgentClient.claudeCode
    @State private var copied = false
    @State private var confirmRegenerate = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 56) {
                hero
                section("Connect an agent", nil) { connect }
                section("Just ask", "Plain words in, organised library out. A few things to try:") { examples }
                section("What agents can do", "Tools for searching and editing. Every change is made on your Mac and syncs to your other devices.") { capabilities }
                section("Safe by design", nil) { safety }
            }
            .padding(.horizontal, 48).padding(.vertical, 40)
            .frame(maxWidth: 1000, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(alignment: .top) {
            RadialGradient(colors: [Nocturne.gold.opacity(0.16), .clear], center: .top, startRadius: 0, endRadius: 620)
                .frame(height: 620).ignoresSafeArea()
        }
        .confirmationDialog("Make a new access key?", isPresented: $confirmRegenerate) {
            Button("New Key", role: .destructive) { access.regenerate() }
        } message: {
            Text("Every connected agent stops working until you give it the new command or config.")
        }
    }

    // MARK: Hero

    private var hero: some View {
        HStack(alignment: .center, spacing: 44) {
            VStack(alignment: .leading, spacing: 16) {
                Text("MCP · FOR AI AGENTS").font(.system(size: 11, weight: .semibold)).tracking(1.6).foregroundStyle(Nocturne.goldText)
                Text("Your library,\nin your AI’s hands.")
                    .font(.system(size: 40, weight: .semibold, design: .serif)).foregroundStyle(Nocturne.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Connect Claude, Gemini or any agent that speaks MCP. Find a book from a half-remembered plot, fix a thousand author names, sort a series, fill in missing covers. You ask, it does the boring part.")
                    .font(.system(size: 15)).foregroundStyle(Nocturne.textSecondary).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                power.padding(.top, 6)
                if let error = access.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: 460, alignment: .leading)
            Spacer(minLength: 0)
            ChatPreview().frame(width: 360)
        }
    }

    @ViewBuilder private var power: some View {
        if access.running {
            HStack(spacing: 14) {
                HStack(spacing: 8) {
                    Circle().fill(Nocturne.syncGreen).frame(width: 8, height: 8).shadow(color: Nocturne.syncGreen, radius: 4)
                    Text("On").fontWeight(.semibold)
                    Text("127.0.0.1:\(String(MCPHTTP.defaultPort))").font(.system(size: 12).monospaced()).foregroundStyle(Nocturne.textSecondary)
                }
                .font(.system(size: 13)).foregroundStyle(Nocturne.textPrimary)
                .padding(.horizontal, 14).frame(height: 36)
                .background(Nocturne.syncGreen.opacity(0.1), in: .capsule)
                .overlay(Capsule().strokeBorder(Nocturne.syncGreen.opacity(0.35), lineWidth: 1))
                Button("Turn Off") { Task { await access.setEnabled(false) } }
                    .buttonStyle(.plain).font(.system(size: 13, weight: .medium)).foregroundStyle(Nocturne.textSecondary)
            }
        } else {
            Button { Task { await access.setEnabled(true) } } label: {
                Label("Turn On MCP", systemImage: "power")
            }
            .buttonStyle(SilverPillStyle())
        }
    }

    // MARK: Sections

    private func section(_ title: String, _ subtitle: String?, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.system(size: 22, weight: .semibold, design: .serif)).foregroundStyle(Nocturne.textPrimary)
                if let subtitle { Text(subtitle).font(.system(size: 13)).foregroundStyle(Nocturne.textSecondary) }
            }
            content()
        }
    }

    private static let prompts: [(icon: String, title: String, prompt: String, tools: String)] = [
        ("magnifyingglass", "Find a half-remembered book", "What was the series where a boy gets whisked away by a wizard and his aunt?", "search_books · get_book"),
        ("person.2", "Clean up authors", "Some authors are written “Last, First”. Fix them all to “First Last”, and show me the changes first.", "list_authors · update_books"),
        ("books.vertical.circle", "Put a series in order", "Set the series name and book numbers for everything by this author, in publication order.", "search_books · update_books"),
        ("tag", "Tag in bulk", "Tag every unread fantasy book “TBR 2027”.", "search_books · update_books"),
        ("rectangle.stack", "Build a shelf", "Make a collection of the Agatha Christie books I haven’t read yet.", "create_collection · add_to_collection"),
        ("photo", "Fill in missing covers", "Find the books without a cover and add one. Works with an agent that can browse the web.", "search_books · set_cover"),
        ("sparkles", "Pick what’s next", "I loved the last series I finished. What in my library is closest to it that I haven’t started?", "search_books · get_book"),
        ("text.alignleft", "Fix the details", "Fill in the missing publishers and publication years for my non-fiction.", "search_books · update_books"),
        ("square.on.square", "Spot duplicates", "Find books that look like the same edition twice and tag them “Check duplicate” so I can review them.", "search_books · update_books"),
    ]

    private var examples: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 14)], spacing: 14) {
            ForEach(Self.prompts, id: \.title) { p in
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Image(systemName: p.icon).font(.system(size: 13, weight: .semibold)).foregroundStyle(Nocturne.goldText)
                            .frame(width: 28, height: 28).background(Nocturne.gold.opacity(0.14), in: .circle)
                        Text(p.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Nocturne.textPrimary)
                    }
                    Text("“\(p.prompt)”").font(.system(size: 14, design: .serif)).italic().foregroundStyle(Nocturne.textPrimary.opacity(0.88))
                        .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Text(p.tools).font(.system(size: 10.5).monospaced()).foregroundStyle(Nocturne.textTertiary)
                }
                .padding(16)
                .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
                .background(Nocturne.wash.opacity(0.035), in: .rect(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Nocturne.glassBorder, lineWidth: 1))
                .textSelection(.enabled)
            }
        }
    }

    private static let abilities: [(icon: String, title: String, detail: String)] = [
        ("magnifyingglass", "Search everything", "Titles, authors, series, tags and book descriptions, so it finds books by what they’re about. Filter by status, format, collection or missing cover."),
        ("book.pages", "Read your shelves", "Full details for any book: publisher, ISBN, reading progress, when you finished it, and your rating and notes."),
        ("square.and.pencil", "Edit up to 500 at once", "Titles, authors, series and numbers, publishers, languages, dates, ISBNs, descriptions and tags."),
        ("rectangle.stack", "Organise", "Create collections and add or remove books. Tags are created as they’re used."),
        ("photo.on.rectangle", "Set covers", "Replace or add a cover from any image the agent finds or makes."),
        ("arrow.triangle.2.circlepath", "Sync everywhere", "Edits show up in Quire straight away and sync to your iPad like your own changes."),
    ]

    private var capabilities: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 28, alignment: .top)], alignment: .leading, spacing: 22) {
            ForEach(Self.abilities, id: \.title) { a in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: a.icon).font(.system(size: 16)).foregroundStyle(Nocturne.goldText).frame(width: 24)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(a.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Nocturne.textPrimary)
                        Text(a.detail).font(.system(size: 13)).foregroundStyle(Nocturne.textSecondary).lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private static let promises: [(icon: String, title: String, detail: String)] = [
        ("trash.slash", "No deleting", "Agents can’t delete books. There’s no tool for it."),
        ("eye", "Preview first", "Bulk edits can run as a dry run that shows every before and after."),
        ("desktopcomputer", "Stays on this Mac", "Only apps on this Mac can connect. Web pages are refused."),
        ("key", "Your key", "Agents need your access key. Make a new one any time to cut them all off."),
    ]

    private var safety: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(Self.promises.enumerated()), id: \.offset) { i, p in
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: p.icon).font(.system(size: 17)).foregroundStyle(Nocturne.syncGreen)
                        .frame(height: 22, alignment: .bottomLeading)
                    Text(p.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Nocturne.textPrimary)
                    Text(p.detail).font(.system(size: 12)).foregroundStyle(Nocturne.textSecondary).lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(18).frame(maxWidth: .infinity, alignment: .topLeading)
                if i < Self.promises.count - 1 { Rectangle().fill(Nocturne.glassBorder).frame(width: 1) }
            }
        }
        .background(Nocturne.syncGreen.opacity(0.04), in: .rect(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Nocturne.glassBorder, lineWidth: 1))
    }

    // MARK: Connect

    @ViewBuilder private var connect: some View {
        if !access.running {
            HStack(spacing: 14) {
                Image(systemName: "power").font(.system(size: 16)).foregroundStyle(Nocturne.textTertiary)
                Text("Turn on MCP to get the command and config for your agent.").font(.system(size: 13)).foregroundStyle(Nocturne.textSecondary)
                Spacer()
                Button("Turn On") { Task { await access.setEnabled(true) } }.buttonStyle(GoldPillStyle())
            }
            .padding(18)
            .background(Nocturne.wash.opacity(0.035), in: .rect(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Nocturne.glassBorder, lineWidth: 1))
        } else {
            VStack(alignment: .leading, spacing: 14) {
                Picker("Agent", selection: $client) { ForEach(AgentClient.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 520)
                Text(client.where_).font(.system(size: 13)).foregroundStyle(Nocturne.textSecondary)
                HStack(alignment: .top, spacing: 12) {
                    Text(client.snippet(token: masked)).font(.system(size: 12.5).monospaced()).foregroundStyle(Nocturne.textPrimary)
                        .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 2)
                    Button { copy() } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(GoldPillStyle())
                }
                .padding(16)
                .background(Color(light: .black.opacity(0.05), dark: .black.opacity(0.35)), in: .rect(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Nocturne.glassBorder, lineWidth: 1))
                HStack(spacing: 6) {
                    Text("Then ask it something from below. The key is hidden here; Copy includes it.")
                    Spacer()
                    Button("New Access Key…") { confirmRegenerate = true }.buttonStyle(.plain).foregroundStyle(Nocturne.goldText)
                }
                .font(.system(size: 12)).foregroundStyle(Nocturne.textTertiary)
            }
            .onChange(of: client) { copied = false }
        }
    }

    private var masked: String { "••••••••" + access.token.suffix(4) }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(client.snippet(token: access.token), forType: .string)
        withAnimation { copied = true }
        Task { try? await Task.sleep(for: .seconds(2)); withAnimation { copied = false } }
    }
}

/// The hero's illustration: one bulk edit as it plays out in a chat. Fixed copy, no library data.
private struct ChatPreview: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            bubble("Tag every unread fantasy book “TBR 2027”.", user: true)
            tool("search_books", "status: unread · tag: Fantasy")
            bubble("Found 42 unread fantasy books. Here’s the change: 42 books get the tag “TBR 2027”. Go ahead?", user: false)
            bubble("Yes.", user: true)
            tool("update_books", "42 books · add_tags")
            bubble("Done. They’re in Quire now, and on your iPad after the next sync.", user: false)
        }
        .padding(18)
        .background(Nocturne.panel.opacity(0.8), in: .rect(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Nocturne.glassBorder, lineWidth: 1))
        .shadow(color: Color(light: .black.opacity(0.12), dark: .black.opacity(0.4)), radius: 30, y: 14)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Example: an agent tags 42 unread fantasy books after you approve a preview.")
    }

    private func bubble(_ text: String, user: Bool) -> some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(user ? Nocturne.silverInk : Nocturne.textPrimary)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background {
                if user { RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Nocturne.silver) }
                else { RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Nocturne.wash.opacity(0.07)) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 280, alignment: user ? .trailing : .leading)
            .frame(maxWidth: .infinity, alignment: user ? .trailing : .leading)
    }

    private func tool(_ name: String, _ detail: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "wrench.and.screwdriver").font(.system(size: 9))
            Text(name).fontWeight(.semibold)
            Text(detail).foregroundStyle(Nocturne.textTertiary)
        }
        .font(.system(size: 10.5).monospaced()).foregroundStyle(Nocturne.goldText)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(Nocturne.gold.opacity(0.08), in: .capsule)
    }
}
