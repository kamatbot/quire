// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import LibraryCore
import Observation
import SwiftUI

/// Gemini image calls (Nano Banana 3). Only maps and portraits use it; everything else stays on-device.
/// Only prompts written on the device (and the app's own map drawing) leave it, never book text.
enum Gemini {
    /// The person's own API key, entered in reading settings and kept in the Keychain; nil until they add one.
    /// Never built into the app.
    @MainActor static var key: String? { Saved.shared.key }

    @MainActor static func save(_ key: String?) { Saved.shared.key = key }

    /// Observable so the Cast, map and settings update the moment a key is saved or removed.
    @MainActor @Observable fileprivate final class Saved {
        static let shared = Saved()
        var key = Keychain.geminiKey { didSet { Keychain.geminiKey = key } }
    }

    /// Whether Google accepts `key` (lists the models it can use). False when offline too.
    @concurrent static func accepts(_ key: String) async -> Bool {
        var req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")!)
        req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        req.timeoutInterval = 20
        return (try? await URLSession.shared.data(for: req)).map { ($0.1 as? HTTPURLResponse)?.statusCode == 200 } ?? false
    }

    struct Failure: LocalizedError { let message: String; var errorDescription: String? { message } }

    /// One image for `prompt`, optionally redrawing `input` (PNG). `aspect` is Gemini's `"1:1"`, `"4:3"`, `"3:2"`….
    /// Returns the image bytes and their file extension.
    @concurrent static func image(_ prompt: String, aspect: String, input: Data? = nil, key: String) async throws -> (data: Data, ext: String) {
        var req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-nano-banana-3:generateContent")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 180
        req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var parts: [[String: Any]] = [["text": prompt]]
        if let input { parts.insert(["inlineData": ["mimeType": "image/png", "data": input.base64EncodedString()]], at: 0) }
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "contents": [["parts": parts]],
            "generationConfig": ["responseModalities": ["IMAGE"], "imageConfig": ["aspectRatio": aspect]]])
        let (data, response) = try await URLSession.shared.data(for: req)
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        guard let inline = reply?.candidates?.first?.content?.parts?.compactMap(\.inlineData).first,
              let image = Data(base64Encoded: inline.data) else {
            throw Failure(message: reply?.error?.message ?? reply?.candidates?.first?.finishReason
                          ?? "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        return (image, inline.mimeType == "image/png" ? "png" : "jpg")
    }

    private struct Reply: Decodable {
        struct Inline: Decodable { let mimeType: String; let data: String }
        struct Part: Decodable { let inlineData: Inline? }
        struct Content: Decodable { let parts: [Part]? }
        struct Candidate: Decodable { let content: Content?; let finishReason: String? }
        struct Failure: Decodable { let message: String }
        let candidates: [Candidate]?
        let error: Failure?
    }
}

/// The person's own Gemini API key (aistudio.google.com/apikey), checked with Google before it's saved. Kept in the
/// Keychain on this device; Quire never ships or stores a key of its own.
struct GeminiKeySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var checking = false
    @State private var problem: String?
    @State private var height: CGFloat = 320
    @State private var confirmRemove = false
    @State private var saves = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Gemini API Key").font(.headline).frame(maxWidth: .infinity)
            Text("The reading companion uses Google’s Gemini to paint character portraits and a map of the book’s world. Paste your own API key from Google AI Studio; Google bills you directly for what you use. The key stays in this device’s Keychain, and only image descriptions go to Google, never the book’s text.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Link("Get a Key at Google AI Studio", destination: URL(string: "https://aistudio.google.com/apikey")!)
            if let saved = Gemini.key { // say a key is there and which one, never show it
                Label("Key saved on this device ••••\(saved.suffix(4))", systemImage: "key.fill")
                    .monospacedDigit()
            }
            HStack {
                SecureField(Gemini.key != nil ? "Paste a new key to replace it" : "API key", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.password)
                    .autocorrectionDisabled()
                    .onSubmit { if !key.isEmpty { save() } }
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Spacer(minLength: 8)
            Button { save() } label: {
                Text(checking ? "Checking…" : "Save").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(checking || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            HStack {
                if Gemini.key != nil {
                    Button("Remove Key", role: .destructive) { confirmRemove = true }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .controlSize(.large)
        .padding(20)
        .frame(minWidth: 380)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .sensoryFeedback(.success, trigger: saves)
        .sensoryFeedback(.error, trigger: problem) { _, p in p != nil }
        .confirmationDialog("Remove your Gemini key?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove Key", role: .destructive) { Gemini.save(nil); dismiss() }
        } message: {
            Text("Portraits and maps already painted stay. New ones need a key.")
        }
    }

    private func save() {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        checking = true
        problem = nil
        Task {
            if await Gemini.accepts(key) {
                Gemini.save(key)
                saves += 1
                try? await Task.sleep(for: .milliseconds(250)) // let the success tap land before the sheet goes
                dismiss()
            } else {
                problem = "Google didn’t accept this key. Check you copied all of it, and that you’re online."
            }
            checking = false
        }
    }
}
