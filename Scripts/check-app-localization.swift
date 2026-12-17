#!/usr/bin/env swift
// Usage: swift Scripts/check-app-localization.swift build/EasyVolume.app
import Foundation

// Checks the packaged app the way it looks strings up: macOS picks de for a German user and en for an
// English one, both tables hold exactly the same keys, every value is filled in, and the panel's,
// menu's and Settings' key strings are there. Any gap exits 1.
let path = CommandLine.arguments.dropFirst().first ?? "build/EasyVolume.app"
guard let app = Bundle(url: URL(fileURLWithPath: path)) else {
    print("FAILED: no app bundle at \(path)")
    exit(1)
}
let required = ["Try anyway", "Open System Settings", "Ask again", "Quit EasyVolume", "EasyVolume Settings",
                "Edit", "Copy", "Paste"]
var tables: [String: [String: String]] = [:]
var failed = false
func fail(_ message: String) { print("FAILED:", message); failed = true }

for lang in ["de", "en"] {
    let pick = Bundle.preferredLocalizations(from: app.localizations, forPreferences: [lang])
    if pick.first != lang { fail("\(lang) user gets \(pick)") }
    guard let path = app.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: lang),
          let table = NSDictionary(contentsOfFile: path) as? [String: String] else { fail("no \(lang) table"); continue }
    guard let lproj = Bundle(path: (path as NSString).deletingLastPathComponent) else {
        fail("invalid \(lang) bundle")
        continue
    }
    for key in table.keys where lproj.localizedString(forKey: key, value: "\u{1}", table: nil) == "\u{1}" {
        fail("\(lang): \(key) does not resolve")
    }
    for (key, value) in table where value.trimmingCharacters(in: .whitespaces).isEmpty { fail("\(lang): \(key) is empty") }
    for key in required where table[key] == nil { fail("\(lang): \(key) is missing") }
    tables[lang] = table
    print(lang, "keys:", table.count, "| Try anyway =>", table["Try anyway"] ?? "MISSING")
}
if let de = tables["de"], let en = tables["en"] {
    for key in Set(en.keys).subtracting(de.keys).sorted() { fail("de lacks \(key)") }
    for key in Set(de.keys).subtracting(en.keys).sorted() { fail("en lacks \(key)") }
}
if failed { exit(1) }
print("OK: de and en complete")
