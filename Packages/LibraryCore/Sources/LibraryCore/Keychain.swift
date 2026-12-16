// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

import Foundation
import Security

/// Secrets in the Keychain (this device only, readable after first unlock so background syncs work):
/// the sync session token and the person's own Hardcover and Gemini API keys.
public enum Keychain {
    public static var token: String? {
        get { read("session") }
        set { write("session", newValue) }
    }

    public static var hardcoverToken: String? {
        get { read("hardcover") }
        set { write("hardcover", newValue) }
    }

    public static var geminiKey: String? {
        get { read("gemini") }
        set { write("gemini", newValue) }
    }

    /// Bearer token the Mac app's local MCP server (AI agents) requires.
    public static var mcpToken: String? {
        get { read("mcp") }
        set { write("mcp", newValue) }
    }

    /// A fresh 32-byte random token (base64url), stored as `mcpToken`.
    @discardableResult public static func regenerateMCPToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
        let token = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        mcpToken = token
        return token
    }

    private static func query(_ account: String) -> [String: Any] {
        // Data-protection keychain: on the Mac this keeps the item to this app (no login-keychain prompt, and a
        // differently signed old build's token can't be picked up). iOS always uses it.
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "app.quire.sync",
         kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true]
    }

    private static func read(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func write(_ account: String, _ value: String?) {
        SecItemDelete(query(account) as CFDictionary)
        guard let value else { return }
        var q = query(account)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}
