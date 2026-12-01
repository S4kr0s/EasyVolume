import EasyKit
import Foundation
import XCTest

/// The strings files are written by hand, so these tests catch a string the UI shows that has no
/// entry, a German entry that is missing, and a translation whose format specifiers don't match.
final class LocalizationTests: XCTestCase {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func table(_ language: String, _ name: String = "Localizable") throws -> [String: String] {
        let url = Self.root.appendingPathComponent("Resources/\(language).lproj/\(name).strings")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        return try XCTUnwrap(plist as? [String: String], "\(url.path) is not a strings table")
    }

    /// `%1$@` and `%@` are the same argument for this comparison; the order is what may differ.
    private func specifiers(_ text: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: "%(?:\\d+\\$)?([@dfs]|lld|ld)")
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).map { (text as NSString).substring(with: $0.range(at: 1)) }.sorted()
    }

    /// Every literal the UI passes to a localizing initializer, with interpolations as `%@`.
    static func sourceKeys() throws -> Set<String> {
        let sources = root.appendingPathComponent("Sources")
        let helpers = try localizingHelpers(in: sources).map { "\\b" + $0 + "|" }.joined()
        let pattern = #"(?:(?:"# + helpers + #"\bText|\bButton|\bToggle|\bLink|\bLabel|\bTextField|\bSecureField|\.help|\.accessibilityLabel|\.navigationTitle)\(|String\(localized:)\s*"((?:[^"\\]|\\.)*)""#
        let regex = try NSRegularExpression(pattern: pattern)
        var keys = Set<String>()
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                var key = (text as NSString).substring(with: match.range(at: 1))
                key = replacingInterpolations(key)
                key = key.replacingOccurrences(of: "\\\"", with: "\"")
                keys.insert(key)
            }
        }
        return keys
    }

    /// Names of the app's own functions whose first parameter is a `LocalizedStringKey`, such as
    /// a banner's `note(_:)`: their literals are localized too.
    static func localizingHelpers(in sources: URL) throws -> [String] {
        let regex = try NSRegularExpression(pattern: #"func (\w+)(?:<[^>]*>)?\(_ \w+: LocalizedStringKey"#)
        var names = Set<String>()
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                names.insert((text as NSString).substring(with: match.range(at: 1)))
            }
        }
        return names.sorted()
    }

    /// `\\(a(b))` becomes `%@`; parentheses inside the interpolation are balanced.
    static func replacingInterpolations(_ text: String) -> String {
        var out = "", chars = Array(text), i = 0
        while i < chars.count {
            if chars[i] == "\\", i + 1 < chars.count, chars[i + 1] == "(" {
                var depth = 1
                i += 2
                while i < chars.count, depth > 0 {
                    if chars[i] == "(" { depth += 1 } else if chars[i] == ")" { depth -= 1 }
                    i += 1
                }
                out += "%@"
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    func testInterpolationsBecomeSpecifiers() {
        XCTAssertEqual(Self.replacingInterpolations(#"Reset volume to \(MetricFormat.value(100, .percent))"#), "Reset volume to %@")
        XCTAssertEqual(Self.replacingInterpolations(#"Couldn't adjust \(a) on \(b)."#), "Couldn't adjust %@ on %@.")
    }

    func testAppKitStringsAreFound() throws {
        XCTAssertTrue(try Self.sourceKeys().contains("EasyVolume Settings"), "String(localized:) literals are checked too")
    }

    func testBannerHelperStringsAreFound() throws {
        XCTAssertTrue(try Self.sourceKeys().contains("Checking whether audio capture works. Play some audio in an app you adjusted."),
                      "literals passed to the app's own LocalizedStringKey helpers are checked too")
    }

    func testEveryUIStringHasAnEnglishEntry() throws {
        let english = try table("en")
        let keys = try Self.sourceKeys()
        XCTAssertGreaterThan(keys.count, 40, "the source scan found too few strings; is the pattern still right?")
        let missing = keys.subtracting(english.keys).sorted()
        XCTAssertEqual(missing, [], "add these to en.lproj/Localizable.strings (and de)")
    }

    func testGermanCoversEveryEnglishEntryWithTheSameSpecifiers() throws {
        let english = try table("en"), german = try table("de")
        XCTAssertEqual(Set(english.keys).subtracting(german.keys).sorted(), [], "missing German entries")
        XCTAssertEqual(Set(german.keys).subtracting(english.keys).sorted(), [], "German entries English lacks")
        for (key, value) in german {
            XCTAssertEqual(specifiers(value), specifiers(key), "specifiers differ for \"\(key)\"")
            XCTAssertFalse(value.isEmpty, "empty German text for \"\(key)\"")
        }
        for (key, value) in english {
            XCTAssertEqual(specifiers(value), specifiers(key), "specifiers differ in English for \"\(key)\"")
        }
    }

    func testInfoPlistStringsMatch() throws {
        let english = try table("en", "InfoPlist"), german = try table("de", "InfoPlist")
        XCTAssertEqual(Set(english.keys), Set(german.keys))
        XCTAssertNotNil(german["NSAudioCaptureUsageDescription"])
    }
}

/// Numbers follow the user's region, while the words follow the app's language.
final class NumberFormatTests: XCTestCase {
    private func decibels(_ language: String, _ region: String) -> String {
        let locale = MetricFormat.appLocale(language: language, regionOf: Locale(identifier: "\(language)_\(region)"))
        return MetricFormat.value(-9, .decibels, locale: locale)
    }

    private func decibels(language: String, regionOf base: String) -> String {
        MetricFormat.value(-9, .decibels, locale: MetricFormat.appLocale(language: language, regionOf: Locale(identifier: base)))
    }

    func testDecimalSeparatorFollowsTheRegion() {
        XCTAssertEqual(decibels("en", "US"), "-9.0 dB")
        XCTAssertEqual(decibels("de", "DE"), "-9,0 dB")
        // English UI on a German Mac: German separators.
        XCTAssertEqual(decibels(language: "en", regionOf: "de_DE"), "-9,0 dB")
        // A French or Japanese Mac falls back to the English UI but keeps its own number format.
        XCTAssertEqual(decibels(language: "en", regionOf: "fr_FR"),
                       MetricFormat.value(-9, .decibels, locale: Locale(identifier: "en_FR")))
        XCTAssertTrue(decibels(language: "en", regionOf: "fr_FR").contains(","))
        XCTAssertEqual(decibels(language: "en", regionOf: "ja_JP"), "-9.0 dB")
    }

    func testPercentHasNoDecimals() {
        let locale = MetricFormat.appLocale(language: "de", regionOf: Locale(identifier: "de_DE"))
        XCTAssertEqual(MetricFormat.value(100, .percent, locale: locale), "100 %")
    }
}
