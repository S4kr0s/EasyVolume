#!/usr/bin/env swift
import CryptoKit
import Foundation

func fail(_ m: String) -> Never { FileHandle.standardError.write(Data("verify-appcast: \(m)\n".utf8)); exit(1) }
let args = CommandLine.arguments
guard args.count == 5 else { fail("usage: verify-appcast.swift <appcast.xml> <archive.zip> <public key> <download URL prefix>") }
let appcastURL = URL(fileURLWithPath: args[1]), archiveURL = URL(fileURLWithPath: args[2])

final class Enclosures: NSObject, XMLParserDelegate {
    var found: [[String: String]] = []
    private var path: [String] = [], itemEnc: [[String: String]] = [], itemVer: String?, text = ""
    func parser(_ p: XMLParser, didStartElement n: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
        path.append(n); text = ""
        if path == ["rss", "channel", "item"] { itemEnc = []; itemVer = nil }
        if path == ["rss", "channel", "item", "enclosure"] { itemEnc.append(a) }
    }
    func parser(_ p: XMLParser, foundCharacters s: String) { text += s }
    func parser(_ p: XMLParser, didEndElement n: String, namespaceURI: String?, qualifiedName: String?) {
        if path == ["rss", "channel", "item", "sparkle:version"] { itemVer = text.trimmingCharacters(in: .whitespacesAndNewlines) }
        if path == ["rss", "channel", "item"] {
            found += itemEnc.map { var e = $0; e["sparkle:version"] = e["sparkle:version"] ?? itemVer; e["item enclosures"] = String(itemEnc.count); return e }
        }
        path.removeLast()
    }
}

guard let xml = try? Data(contentsOf: appcastURL) else { fail("can't read \(appcastURL.path)") }
guard let archive = try? Data(contentsOf: archiveURL) else { fail("can't read \(archiveURL.path)") }
guard let keyData = Data(base64Encoded: args[3]), let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else { fail("invalid Ed25519 key") }
let parser = XMLParser(data: xml), enclosures = Enclosures(); parser.delegate = enclosures
guard parser.parse() else { fail("invalid XML: \(parser.parserError?.localizedDescription ?? "?")") }
let name = archiveURL.lastPathComponent, expected = args[4] + name, matching = enclosures.found.filter { $0["url"] == expected }
guard enclosures.found.count == 1, matching.count == 1, let item = matching.first else { fail("expected one update at \(expected)") }
guard item["item enclosures"] == "1" else { fail("item has \(item["item enclosures"] ?? "?") enclosures") }
guard let build = item["sparkle:version"], !build.isEmpty else { fail("missing sparkle:version") }

let unzip = Process(), pipe = Pipe()
unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip"); unzip.arguments = ["-p", archiveURL.path, "EasyVolume.app/Contents/Info.plist"]
unzip.standardOutput = pipe; unzip.standardError = FileHandle.nullDevice
guard (try? unzip.run()) != nil else { fail("can't run unzip") }
let plistData = pipe.fileHandleForReading.readDataToEndOfFile(); unzip.waitUntilExit()
guard unzip.terminationStatus == 0, let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
      let archiveBuild = plist["CFBundleVersion"] as? String else { fail("can't read CFBundleVersion") }
guard build == archiveBuild else { fail("sparkle:version \(build) != CFBundleVersion \(archiveBuild)") }
guard let sigText = item["sparkle:edSignature"], let sig = Data(base64Encoded: sigText) else { fail("missing sparkle:edSignature") }
guard item["length"] == String(archive.count) else { fail("length mismatch") }
guard publicKey.isValidSignature(sig, for: archive) else { fail("the signature doesn't verify with SUPublicEDKey") }
print("appcast OK: \(name), build \(build), \(archive.count) bytes, signature matches SUPublicEDKey")
