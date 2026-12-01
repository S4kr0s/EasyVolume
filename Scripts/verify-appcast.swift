#!/usr/bin/env swift
// Checks that appcast.xml's update item is the given ZIP, with its app's build number, signed with
// the key the app trusts.
//
//   swift Scripts/verify-appcast.swift <appcast.xml> <archive.zip> <SUPublicEDKey (base64)> <download URL prefix>
//
// Sparkle refuses an update whose EdDSA signature doesn't match the public key in the
// installed app's Info.plist, so a release signed with the wrong private key (or an appcast
// pointing at a different file) would silently strand every user on the old version.
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("verify-appcast: \(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 5 else { fail("usage: verify-appcast.swift <appcast.xml> <archive.zip> <public key> <download URL prefix>") }
let appcastURL = URL(fileURLWithPath: args[1]), archiveURL = URL(fileURLWithPath: args[2])

final class Enclosures: NSObject, XMLParserDelegate {
    /// Each update item's enclosure attributes, plus its build number as "sparkle:version" when the item
    /// carries one as an element (Sparkle 2) and the enclosure doesn't already have it as an attribute.
    var found: [[String: String]] = []
    private var path: [String] = []
    private var itemEnclosures: [[String: String]] = []
    private var itemVersion: String?
    private var text = ""
    // Only an enclosure of an update item counts: rss > channel > item > enclosure.
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        path.append(name)
        text = ""
        if path == ["rss", "channel", "item"] { itemEnclosures = []; itemVersion = nil }
        if path == ["rss", "channel", "item", "enclosure"] { itemEnclosures.append(attributes) }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if path == ["rss", "channel", "item", "sparkle:version"] { itemVersion = text.trimmingCharacters(in: .whitespacesAndNewlines) }
        if path == ["rss", "channel", "item"] {
            found += itemEnclosures.map { enclosure in
                var enclosure = enclosure
                if enclosure["sparkle:version"] == nil { enclosure["sparkle:version"] = itemVersion }
                enclosure["item enclosures"] = String(itemEnclosures.count)
                return enclosure
            }
        }
        path.removeLast()
    }
}

guard let xml = try? Data(contentsOf: appcastURL) else { fail("can't read \(appcastURL.path)") }
guard let archive = try? Data(contentsOf: archiveURL) else { fail("can't read \(archiveURL.path)") }
guard let keyData = Data(base64Encoded: args[3]), let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData)
else { fail("the public key isn't a base64 Ed25519 key") }

let parser = XMLParser(data: xml)
let enclosures = Enclosures()
parser.delegate = enclosures
guard parser.parse() else { fail("appcast.xml isn't valid XML: \(parser.parserError?.localizedDescription ?? "?")") }

let name = archiveURL.lastPathComponent
let expected = args[4] + name   // the exact release asset URL, not just the file name
let matching = enclosures.found.filter { $0["url"] == expected }
// The feed is this release alone: another item (say, a newer build at an asset nobody uploads) is
// what Sparkle would offer instead.
guard enclosures.found.count == 1, matching.count == 1, let item = matching.first else {
    fail("expected one update, at \(expected); found \(matching.count) there and \(enclosures.found.count) in all")
}
guard item["item enclosures"] == "1" else { fail("the update item has \(item["item enclosures"] ?? "?") enclosures; Sparkle could pick another one") }
guard let build = item["sparkle:version"], !build.isEmpty else {
    fail("the item has no sparkle:version, so Sparkle can't tell it is newer")
}
// Sparkle offers the item only when its build number is newer than the installed CFBundleVersion, so it
// must be the build number of the app in this very archive.
let unzip = Process(), plistPipe = Pipe()
unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
unzip.arguments = ["-p", archiveURL.path, "EasyVolume.app/Contents/Info.plist"]
unzip.standardOutput = plistPipe
unzip.standardError = FileHandle.nullDevice
guard (try? unzip.run()) != nil else { fail("can't run unzip") }
let plistData = plistPipe.fileHandleForReading.readDataToEndOfFile()
unzip.waitUntilExit()
guard unzip.terminationStatus == 0,
      let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
      let archiveBuild = plist["CFBundleVersion"] as? String
else { fail("can't read CFBundleVersion from EasyVolume.app in the archive") }
guard build == archiveBuild else {
    fail("the item's sparkle:version is \(build), the zipped app's CFBundleVersion is \(archiveBuild)")
}
guard let signatureText = item["sparkle:edSignature"], let signature = Data(base64Encoded: signatureText) else {
    fail("the enclosure has no sparkle:edSignature")
}
guard item["length"] == String(archive.count) else {
    fail("length is \(item["length"] ?? "missing"), the archive has \(archive.count) bytes")
}
guard publicKey.isValidSignature(signature, for: archive) else {
    fail("the signature doesn't verify with SUPublicEDKey: wrong private key, or the archive changed after signing")
}
print("appcast OK: \(name), build \(build), \(archive.count) bytes, signature matches SUPublicEDKey")
