// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import ImageIO
import UniformTypeIdentifiers
import LibraryCore
import Observation
import SwiftUI

/// Gemini image calls (Nano Banana 3). Only maps, portraits, and explicitly consented scenes use it;
/// everything else stays on-device. Only prompts written on the device (and the app's own map/reference drawing)
/// leave it, never book text. API keys and raw outgoing prompts are never logged.
enum Gemini {
    static let providerName = "Google Gemini (Nano Banana 3)"
    static let chargesAndPrivacyNotice =
        "Google may charge your AI Studio account for each request. Gemini receives the prompt below and any reference image you select. Leave private notes and book passages out of the prompt."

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
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")!)
        req.setValue(trimmed, forHTTPHeaderField: "x-goog-api-key")
        req.timeoutInterval = 20
        return (try? await URLSession.shared.data(for: req)).map { ($0.1 as? HTTPURLResponse)?.statusCode == 200 } ?? false
    }

    enum FailureKind: Sendable, Equatable {
        case missingKey
        case declinedConsent
        case offline
        case unsupportedLanguage
        case refusal
        case quotaExceeded
        case cancelled
        case other
    }

    struct Failure: LocalizedError, Sendable, Equatable {
        let kind: FailureKind
        let message: String
        var errorDescription: String? { message }

        init(kind: FailureKind = .other, message: String) {
            self.kind = kind
            self.message = message
        }
    }

    /// One image for `prompt`, optionally redrawing `input` (PNG). `aspect` is Gemini's `"1:1"`, `"4:3"`, `"3:2"`, `"9:16"`….
    /// Returns the image bytes and their file extension. Never logs `key` or `prompt`.
    @concurrent static func image(
        _ prompt: String,
        aspect: String,
        input: Data? = nil,
        key: String,
        session: URLSession = .shared
    ) async throws -> (data: Data, ext: String) {
        try Task.checkCancellation()
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw Failure(kind: .missingKey, message: "Add a Google AI Studio Gemini API key before generating.")
        }

        var req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-nano-banana-3:generateContent")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 180
        req.setValue(trimmedKey, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var parts: [[String: Any]] = [["text": prompt]]
        if let input {
            guard let source = CGImageSourceCreateWithData(input as CFData, nil),
                  let type = CGImageSourceGetType(source),
                  let mime = UTType(type as String)?.preferredMIMEType else {
                throw Failure(kind: .other, message: "Choose a readable reference image or remove it.")
            }
            parts.insert(["inlineData": ["mimeType": mime, "data": input.base64EncodedString()]], at: 0)
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "contents": [["parts": parts]],
            "generationConfig": ["responseModalities": ["IMAGE"], "imageConfig": ["aspectRatio": aspect]]])

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError {
            if urlError.code == .cancelled {
                throw CancellationError()
            }
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .dataNotAllowed, .internationalRoamingOff:
                throw Failure(
                    kind: .offline,
                    message: "You appear to be offline or Google Gemini couldn’t be reached. Check your connection and try again."
                )
            default:
                throw Failure(kind: .other, message: urlError.localizedDescription)
            }
        }

        try Task.checkCancellation()
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        if let inline = reply?.candidates?.first?.content?.parts?.compactMap(\.inlineData).first,
           let image = Data(base64Encoded: inline.data), !image.isEmpty {
            return (image, inline.mimeType == "image/png" ? "png" : "jpg")
        }

        throw classifyFailure(statusCode: statusCode, reply: reply)
    }

    static func classifyFailure(statusCode: Int, reply: Reply?) -> Failure {
        let errorMessage = reply?.error?.message
        let finishReason = reply?.candidates?.first?.finishReason
        let blockReason = reply?.promptFeedback?.blockReason
        let combined = [errorMessage, finishReason, blockReason]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        let lower = combined.lowercased()

        if statusCode == 429 || lower.contains("quota") || lower.contains("rate limit") || lower.contains("resource_exhausted") || lower.contains("billing") {
            return Failure(
                kind: .quotaExceeded,
                message: errorMessage ?? "Google Gemini quota or rate limit was reached. Check your Google AI Studio billing/quota or try again later."
            )
        }
        if blockReason != nil
            || ["safety", "prohibited", "block", "recitation", "spii"].contains(where: { lower.contains($0) })
            || lower.contains("refused") {
            return Failure(
                kind: .refusal,
                message: errorMessage ?? "Google Gemini declined to generate this scene (\(finishReason ?? blockReason ?? "safety policy")). Try adjusting your synopsis."
            )
        }
        if lower.contains("unsupported language") || lower.contains("language") && lower.contains("support") || lower.contains("locale") {
            return Failure(
                kind: .unsupportedLanguage,
                message: errorMessage ?? "Google Gemini reported an unsupported prompt language. Try rewriting your scene synopsis in English."
            )
        }
        if statusCode == 401 || (statusCode == 403 && lower.contains("api key")) || lower.contains("api_key_invalid") {
            return Failure(
                kind: .missingKey,
                message: errorMessage ?? "Google Gemini rejected your API key. Update or replace it in Gemini settings."
            )
        }
        return Failure(
            kind: .other,
            message: combined.isEmpty ? "HTTP \(statusCode)" : combined
        )
    }

    struct Reply: Decodable {
        struct Inline: Decodable { let mimeType: String; let data: String }
        struct Part: Decodable { let inlineData: Inline? }
        struct Content: Decodable { let parts: [Part]? }
        struct Candidate: Decodable { let content: Content?; let finishReason: String? }
        struct PromptFeedback: Decodable { let blockReason: String? }
        struct Failure: Decodable { let message: String }
        let candidates: [Candidate]?
        let promptFeedback: PromptFeedback?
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
            if let saved = Gemini.key { // like FitOdds Breathe: say a key is there and which one, never show it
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
