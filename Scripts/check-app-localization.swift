#!/usr/bin/env swift
import Foundation

let path = CommandLine.arguments.dropFirst().first ?? "build/EasyVolume.app"
guard let app = Bundle(url: URL(fileURLWithPath: path)) else { print("FAILED: no app bundle at \(path)"); exit(1) }
let required = ["Try anyway", "Open System Settings", "Ask again", "Quit EasyVolume", "EasyVolume Settings", "Edit", "Copy", "Paste"]
var tables: [String: [String: String]] = [:], failed = false
func fail(_ msg: String) { print("FAILED:", msg); failed = true }

for lang in ["de", "en"] {
    let pick = Bundle.preferredLocalizations(from: app.localizations, forPreferences: [lang])
    if pick.first != lang { fail("\(lang) user gets \(pick)") }
    guard let p = app.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: lang),
          let table = NSDictionary(contentsOfFile: p) as? [String: String] else { fail("no \(lang) table"); continue }
    guard let lproj = Bundle(path: (p as NSString).deletingLastPathComponent) else { fail("invalid \(lang) bundle"); continue }
    for k in table.keys where lproj.localizedString(forKey: k, value: "\u{1}", table: nil) == "\u{1}" { fail("\(lang): \(k) does not resolve") }
    for (k, v) in table where v.trimmingCharacters(in: .whitespaces).isEmpty { fail("\(lang): \(k) is empty") }
    for k in required where table[k] == nil { fail("\(lang): \(k) is missing") }
    tables[lang] = table
    print(lang, "keys:", table.count, "| Try anyway =>", table["Try anyway"] ?? "MISSING")
}
if let de = tables["de"], let en = tables["en"] {
    for k in Set(en.keys).subtracting(de.keys).sorted() { fail("de lacks \(k)") }
    for k in Set(de.keys).subtracting(en.keys).sorted() { fail("en lacks \(k)") }
}
if failed { exit(1) }
print("OK: de and en complete")
