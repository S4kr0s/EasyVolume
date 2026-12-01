import CryptoKit
import Foundation
import XCTest

/// Runs build.sh in a copy of the repository (in a folder with spaces) with fake codesign,
/// security, notarytool, stapler, spctl and generate_appcast, so the release path can be
/// checked without certificates, Apple's servers or Sparkle. The appcast check is real.
final class BuildScriptTests: XCTestCase {
    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private var root: URL!   // the copy, with spaces in its path
    private var fakes: URL!  // fake tools (NOTARYTOOL etc. are split on spaces, like "xcrun notarytool")
    private var log: URL!
    private let key = Curve25519.Signing.PrivateKey()
    private var publicKey: String { key.publicKey.rawRepresentation.base64EncodedString() }
    private var privateKey: String { key.rawRepresentation.base64EncodedString() }

    override func setUpWithError() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("EasyVolumeTests-\(UUID().uuidString)")
        root = base.appendingPathComponent("Easy Volume copy")
        fakes = base.appendingPathComponent("fakes")
        log = base.appendingPathComponent("tools.log")
        try fm.createDirectory(at: root.appendingPathComponent("Scripts"), withIntermediateDirectories: true)
        try fm.createDirectory(at: fakes, withIntermediateDirectories: true)
        for item in ["build.sh", "VERSION", "Resources", "Scripts/verify-appcast.swift", "LICENSE", "THIRD_PARTY_NOTICES.md"] {
            try fm.copyItem(at: Self.repo.appendingPathComponent(item), to: root.appendingPathComponent(item))
        }
        fm.createFile(atPath: log.path, contents: nil)
        // A stand-in for Sparkle.framework with the nested code build.sh signs.
        let framework = fakes.appendingPathComponent("Sparkle.framework/Versions/B")
        for dir in ["XPCServices/Installer.xpc", "XPCServices/Downloader.xpc", "Updater.app"] {
            try fm.createDirectory(at: framework.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        fm.createFile(atPath: framework.appendingPathComponent("Autoupdate").path, contents: Data())
        try fake("codesign", """
            print -r -- "codesign $*" >> "$FAKE_LOG"
            # Stands in for an app whose Info.plist ends up with another key (or none) than build.sh was given.
            if [[ -n ${FAKE_SHIPPED_KEY:-} && $* == *--sign* && ${@[-1]} == *EasyVolume.app ]]; then
                if [[ $FAKE_SHIPPED_KEY == none ]]; then plutil -remove SUPublicEDKey "${@[-1]}/Contents/Info.plist"
                else plutil -replace SUPublicEDKey -string "$FAKE_SHIPPED_KEY" "${@[-1]}/Contents/Info.plist"; fi
            fi
            [[ $1 == -dv ]] && print -u2 "CodeDirectory v=20500 size=1 flags=0x10000(runtime) hashes=1"
            # Remembers the app's entitlements at signing and prints them back (FAKE_ENTITLEMENTS: other ones).
            if [[ $* == *--sign* && ${@[-1]} == *EasyVolume.app && $* == *--entitlements* ]]; then
                cp "${@[$(( ${@[(i)--entitlements]} + 1 ))]}" "${FAKE_LOG}.entitlements"
            fi
            if [[ $1 == -d && $* == *--entitlements* ]]; then
                if [[ -n ${FAKE_NO_ENTITLEMENT_DUMP:-} ]]; then print -u2 "warning: invalid entitlements blob"
                elif [[ -n ${FAKE_ENTITLEMENTS:-} ]]; then print -r -- "$FAKE_ENTITLEMENTS"
                elif [[ -f ${FAKE_LOG}.entitlements ]]; then cat "${FAKE_LOG}.entitlements"; fi
            fi
            exit 0
            """)
        // The runtime search path for the embedded Sparkle.framework, remembered per binary.
        try fake("install_name_tool", """
            print -r -- "install_name_tool $*" >> "$FAKE_LOG"
            [[ -n ${FAKE_RPATH_FAILS:-} ]] && { print -u2 "install_name_tool: load commands do not fit"; exit 1 }
            [[ $1 == -add_rpath ]] && print -r -- "$2" >> "${FAKE_LOG}.rpath"
            exit 0
            """)
        try fake("otool", """
            [[ $1 == -l && -f ${FAKE_LOG}.rpath ]] && while read -r p; do print "          cmd LC_RPATH"; print "         path $p (offset 12)"; done < "${FAKE_LOG}.rpath"
            exit 0
            """)
        try fake("security", """
            i=0
            for id in ${(f)FAKE_IDENTITIES}; do i=$((i+1)); print "  $i) 0123456789ABCDEF \\"$id\\""; done
            print "     $i valid identities found"
            """)
        try fake("notarytool", """
            print -r -- "notarytool $*" >> "$FAKE_LOG"
            case $1 in
                submit)
                    case $FAKE_NOTARY in
                        fail) print -u2 "Error: HTTP status code: 401"; exit 1 ;;
                        invalid) print '{"id":"abc-123","status":"Invalid","message":"Processing complete"}' ;;
                        garbage) print 'Conducting pre-submission checks...' ;;
                        *) print '{"id":"abc-123","status":"Accepted","message":"Processing complete"}' ;;
                    esac ;;
                log) print "notarization log for $2" ;;
            esac
            """)
        try fake("stapler", #"print -r -- "stapler $*" >> "$FAKE_LOG""#)
        try fake("spctl", #"print -r -- "spctl $*" >> "$FAKE_LOG""#)
        try """
            import CryptoKit
            import Foundation
            let args = CommandLine.arguments
            let key = try! Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: args[1])!)
            print(try! key.signature(for: Data(contentsOf: URL(fileURLWithPath: args[2]))).base64EncodedString())
            """.write(to: fakes.appendingPathComponent("sign.swift"), atomically: true, encoding: .utf8)
        // Like Sparkle's tool: signs every archive in the folder with the key from stdin.
        try fake("generate_appcast", """
            print -r -- "generate_appcast $*" >> "$FAKE_LOG"
            key=$(cat)
            [[ -n ${FAKE_APPCAST_KEY:-} ]] && key=$FAKE_APPCAST_KEY
            prefix=$4 out=$6 dir=$7
            zip=$(ls "$dir"/*.zip | head -1)
            sig=$(swift "${0:h}/sign.swift" "$key" "$zip")
            print -r -- "<?xml version=\\"1.0\\"?><rss xmlns:sparkle=\\"http://www.andymatuschak.org/xml-namespaces/sparkle\\" version=\\"2.0\\"><channel><item><sparkle:version>42</sparkle:version><enclosure url=\\"$prefix${zip:t}\\" length=\\"$(stat -f %z "$zip")\\" sparkle:edSignature=\\"$sig\\" type=\\"application/octet-stream\\"/></item></channel></rss>" > "$out"
            """)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    private func fake(_ name: String, _ body: String) throws {
        let url = fakes.appendingPathComponent(name)
        try ("#!/bin/zsh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private struct Run { let status: Int32; let output: String; let tools: String }

    private func run(_ args: [String], _ extra: [String: String] = [:], release: Bool = true) throws -> Run {
        var env = ProcessInfo.processInfo.environment
        for name in ["CI", "GITHUB_ACTIONS", "SIGN_IDENTITY", "SPARKLE_PUBLIC_KEY", "SPARKLE_PRIVATE_KEY",
                     "NOTARY_PROFILE", "APPLE_API_KEY", "APPLE_API_ISSUER", "APPLE_API_KEY_PATH"] {
            env[name] = nil
        }
        env["EASYVOLUME_BIN"] = "/usr/bin/true"
        env["BUILD_NUMBER"] = "42"
        env["FAKE_LOG"] = log.path
        env["FAKE_IDENTITIES"] = "Developer ID Application: Test Person (TEAM123456)\nApple Development: test@example.com (DEV1234567)"
        env["CODESIGN"] = fakes.appendingPathComponent("codesign").path
        env["SECURITY"] = fakes.appendingPathComponent("security").path
        env["NOTARYTOOL"] = fakes.appendingPathComponent("notarytool").path
        env["STAPLER"] = fakes.appendingPathComponent("stapler").path
        env["SPCTL"] = fakes.appendingPathComponent("spctl").path
        env["INSTALL_NAME_TOOL"] = fakes.appendingPathComponent("install_name_tool").path
        env["OTOOL"] = fakes.appendingPathComponent("otool").path
        env["GENERATE_APPCAST"] = fakes.appendingPathComponent("generate_appcast").path
        env["SPARKLE_FRAMEWORK"] = fakes.appendingPathComponent("Sparkle.framework").path
        if release {
            env["SPARKLE_PUBLIC_KEY"] = publicKey
            env["SPARKLE_PRIVATE_KEY"] = privateKey
            env["NOTARY_PROFILE"] = "easyvolume-test"
        }
        env.merge(extra) { _, new in new }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [root.appendingPathComponent("build.sh").path] + args
        process.environment = env.filter { !$0.value.isEmpty }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Run(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self),
                   tools: (try? String(contentsOf: log, encoding: .utf8)) ?? "")
    }

    private var app: URL { root.appendingPathComponent("build/EasyVolume.app") }
    /// The repository's VERSION, so the tests keep passing after a version bump.
    private static let version = try! String(contentsOf: repo.appendingPathComponent("VERSION"), encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    private var version: String { Self.version }
    private var zip: URL { root.appendingPathComponent("build/release/EasyVolume-\(version).zip") }
    private var appcast: URL { root.appendingPathComponent("build/release/appcast.xml") }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    func testDevBuildStampsVersionAndCopiesResources() throws {
        let result = try run([], release: false)
        XCTAssertEqual(result.status, 0, result.output)
        let plist = try XCTUnwrap(NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")))
        XCTAssertEqual(plist["CFBundleShortVersionString"] as? String, version)
        XCTAssertEqual(plist["CFBundleVersion"] as? String, "42")
        XCTAssertEqual(plist["CFBundleIdentifier"] as? String, "de.sakros.EasyVolume")
        XCTAssertNil(plist["SUPublicEDKey"], "only release builds carry the update key")
        for file in ["AppIcon.icns", "de.lproj/Localizable.strings", "en.lproj/Localizable.strings", "de.lproj/InfoPlist.strings"] {
            XCTAssertTrue(exists(app.appendingPathComponent("Contents/Resources/\(file)")), file)
        }
        XCTAssertTrue(result.tools.contains("--options runtime --sign Apple Development: test@example.com"), result.tools)
        XCTAssertFalse(result.tools.contains("--timestamp"))
    }

    @discardableResult private func git(_ args: String...) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root.path, "-c", "user.name=t", "-c", "user.email=t@example.com",
                             "-c", "commit.gpgsign=false"] + args
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, "git \(args): \(out)")
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// CFBundleVersion is the commit count (Sparkle compares it), CFBundleShortVersionString is VERSION.
    func testBuildNumberIsTheCommitCount() throws {
        try git("init", "-q")
        for n in 1...3 { try git("commit", "-q", "--allow-empty", "-m", "c\(n)") }
        try "1.2.3\n".write(to: root.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
        let result = try run([], ["BUILD_NUMBER": ""], release: false)
        XCTAssertEqual(result.status, 0, result.output)
        let plist = try XCTUnwrap(NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")))
        XCTAssertEqual(plist["CFBundleShortVersionString"] as? String, "1.2.3")
        XCTAssertEqual(plist["CFBundleVersion"] as? String, "3")
    }

    /// A shallow clone counts only the commits it has, which would make the build number go backwards.
    func testShallowCheckoutIsRefused() throws {
        try git("init", "-q")
        for n in 1...3 { try git("commit", "-q", "--allow-empty", "-m", "c\(n)") }
        let first = try git("rev-list", "--max-parents=0", "HEAD")
        try "\(first)\n".write(to: root.appendingPathComponent(".git/shallow"), atomically: true, encoding: .utf8)
        let result = try run([], ["BUILD_NUMBER": ""], release: false)
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("shallow"), result.output)
    }

    func testOutsideAGitCheckoutNeedsBuildNumber() throws {
        let result = try run([], ["BUILD_NUMBER": ""], release: false)
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("BUILD_NUMBER"), result.output)
    }

    func testBuildNumberMustBePositive() throws {
        for bad in ["0", "007", "1.5", "abc"] {
            let result = try run([], ["BUILD_NUMBER": bad], release: false)
            XCTAssertNotEqual(result.status, 0, "BUILD_NUMBER=\(bad) accepted")
            XCTAssertTrue(result.output.contains("positive integer"), result.output)
        }
    }

    func testReleaseWithoutSparkleFails() throws {
        let result = try run(["--release"], ["SPARKLE_FRAMEWORK": root.appendingPathComponent("missing").path])
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("Sparkle.framework wasn't found"), result.output)
        XCTAssertFalse(exists(zip))
    }

    func testSparkleIsEmbeddedAndSignedInsideOut() throws {
        let result = try run(["--release"])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(exists(app.appendingPathComponent("Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate")))
        let signed = result.tools.split(separator: "\n").filter { $0.hasPrefix("codesign --force") }.map { line in
            String(line.split(separator: " ").last ?? "")
        }
        let order = ["Installer.xpc", "Downloader.xpc", "Autoupdate", "Updater.app", "Sparkle.framework", "EasyVolume.app"]
        XCTAssertEqual(signed.map { URL(fileURLWithPath: $0).lastPathComponent }, order, result.tools)
        XCTAssertTrue(result.tools.contains("--preserve-metadata=entitlements"), "Downloader.xpc keeps its entitlements")
    }

    /// The app is signed with Resources/EasyVolume.entitlements, and the signed (and zipped) app is
    /// checked to carry exactly those: an entitlement added or lost on the way fails the build.
    func testAppIsSignedWithExactlyTheShippedEntitlements() throws {
        let result = try run(["--release"])
        XCTAssertEqual(result.status, 0, result.output)
        let appSign = result.tools.split(separator: "\n").last { $0.hasPrefix("codesign --force") && $0.hasSuffix("EasyVolume.app") }
        XCTAssertTrue(appSign?.contains("Resources/EasyVolume.entitlements") == true, result.tools)
        let extra = """
            <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>\
            <key>com.apple.security.get-task-allow</key><true/></dict></plist>
            """
        let other = try run(["--release"], ["FAKE_ENTITLEMENTS": extra])
        XCTAssertNotEqual(other.status, 0)
        XCTAssertTrue(other.output.contains("entitlements"), other.output)
    }

    /// An entitlement dump codesign can't produce (an invalid blob, a failed call) is no proof the app
    /// carries none: the build stops instead of reading the empty output as "no entitlements".
    func testUnreadableEntitlementDumpFailsTheBuild() throws {
        let result = try run(["--release"], ["FAKE_NO_ENTITLEMENT_DUMP": "1"])
        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("entitlements"), result.output)
    }

    /// The app finds the embedded Sparkle.framework only through @executable_path/../Frameworks, so a
    /// failed install_name_tool (an executable without header room, say) stops the build.
    func testSparkleSearchPathIsAddedOrTheBuildFails() throws {
        let result = try run(["--release"])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.tools.contains("install_name_tool -add_rpath @executable_path/../Frameworks"), result.tools)
        try FileManager.default.removeItem(atPath: log.path + ".rpath")  // a fresh executable without the path
        let failed = try run(["--release"], ["FAKE_RPATH_FAILS": "1"])
        XCTAssertNotEqual(failed.status, 0, failed.output)
        XCTAssertTrue(failed.output.contains("search path"), failed.output)
    }

    /// Sparkle's MIT license asks for its notice in every copy, so the app carries the notices it ships.
    func testShippedAppCarriesLicenseAndSparkleNotice() throws {
        let result = try run(["--release"])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(exists(app.appendingPathComponent("Contents/Resources/LICENSE")))
        let notices = try String(contentsOf: app.appendingPathComponent("Contents/Resources/THIRD_PARTY_NOTICES.md"), encoding: .utf8)
        XCTAssertTrue(notices.contains("## Sparkle"), "THIRD_PARTY_NOTICES.md needs Sparkle's entry")
        XCTAssertTrue(notices.contains("Copyright (c) 2006-2013 Andy Matuschak."), "with Sparkle's copyright lines")
        XCTAssertTrue(notices.contains("Permission is hereby granted, free of charge"), "and its MIT permission notice")
    }

    func testReleaseWithoutPublicKeyFailsBeforeBuilding() throws {
        // Without the committed key file too (docs/RELEASING.md allows committing it).
        try? FileManager.default.removeItem(at: root.appendingPathComponent("Resources/sparkle-public-key.txt"))
        let result = try run(["--release"], ["SPARKLE_PUBLIC_KEY": ""])
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("SUPublicEDKey missing"), result.output)
        XCTAssertFalse(exists(app))
    }

    func testReleaseReadsTheCommittedPublicKeyFile() throws {
        try publicKey.write(to: root.appendingPathComponent("Resources/sparkle-public-key.txt"), atomically: true, encoding: .utf8)
        let result = try run(["--release"], ["SPARKLE_PUBLIC_KEY": ""])
        XCTAssertEqual(result.status, 0, result.output)
        let plist = try XCTUnwrap(NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")))
        XCTAssertEqual(plist["SUPublicEDKey"] as? String, publicKey)
    }

    func testReleaseWithoutNotaryCredentialsFails() throws {
        let result = try run(["--release"], ["NOTARY_PROFILE": ""])
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("notarization credentials missing"), result.output)
    }

    func testLocalReleaseIsRefusedInCI() throws {
        for variable in ["CI", "GITHUB_ACTIONS"] {
            let result = try run(["--release", "--local"], [variable: "true"])
            XCTAssertNotEqual(result.status, 0)
            XCTAssertTrue(result.output.contains("refused in CI"), result.output)
        }
    }

    func testReleaseNeedsExactlyOneDeveloperID() throws {
        let two = "Developer ID Application: A (AAAAAAAAAA)\nDeveloper ID Application: B (BBBBBBBBBB)"
        var result = try run(["--release"], ["FAKE_IDENTITIES": two])
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("exactly one Developer ID Application identity, found 2"), result.output)
        result = try run(["--release"], ["FAKE_IDENTITIES": "Apple Development: x (XXXXXXXXXX)"])
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("found 0"), result.output)
        result = try run(["--release"], ["SIGN_IDENTITY": "Apple Development: x (XXXXXXXXXX)"])
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("must be a Developer ID Application identity"), result.output)
    }

    func testFailedNotarizationPackagesNothing() throws {
        for (mode, message) in [("fail", "notarytool failed"), ("invalid", "status: Invalid"), ("garbage", "status: unreadable")] {
            let result = try run(["--release"], ["FAKE_NOTARY": mode])
            XCTAssertNotEqual(result.status, 0, mode)
            XCTAssertTrue(result.output.contains(message), "\(mode): \(result.output)")
            XCTAssertFalse(exists(zip), mode)
            XCTAssertFalse(result.tools.contains("stapler staple"), mode)
        }
        let invalid = try run(["--release"], ["FAKE_NOTARY": "invalid"])
        XCTAssertTrue(invalid.tools.contains("notarytool log abc-123"), "the log of a rejected submission is printed")
    }

    func testFullReleaseNotarizesStaplesAndSignsTheAppcast() throws {
        let result = try run(["--release"])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(exists(zip) && exists(appcast))
        let tools = result.tools
        XCTAssertTrue(tools.contains("--options runtime --sign Developer ID Application: Test Person (TEAM123456) --timestamp"), tools)
        XCTAssertTrue(tools.contains("notarytool submit") && tools.contains("--keychain-profile easyvolume-test"), tools)
        XCTAssertTrue(tools.contains("stapler staple"), tools)
        // The checks run on the app unpacked from the ZIP that ships, not on build/EasyVolume.app.
        let checked = tools.split(separator: "\n").filter { $0.hasPrefix("stapler validate") || $0.hasPrefix("spctl") }
        XCTAssertEqual(checked.count, 2, tools)
        XCTAssertTrue(checked.allSatisfy { !$0.contains("/build/EasyVolume.app") && $0.contains("/check/EasyVolume.app") }, tools)
        XCTAssertTrue(result.output.contains("appcast OK"), result.output)
        let xml = try String(contentsOf: appcast, encoding: .utf8)
        XCTAssertTrue(xml.contains("https://github.com/S4kr0s/EasyVolume/releases/download/v\(version)/EasyVolume-\(version).zip"), xml)
    }

    func testAppcastSignedWithAnotherKeyFailsTheRelease() throws {
        let other = Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString()
        let result = try run(["--release"], ["FAKE_APPCAST_KEY": other])
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("doesn't verify with SUPublicEDKey"), result.output)
    }

    /// The appcast is checked against the key the shipped app carries, not the one build.sh was given.
    func testAppcastIsCheckedAgainstTheShippedAppsKey() throws {
        let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        var result = try run(["--release"], ["FAKE_SHIPPED_KEY": other])
        XCTAssertNotEqual(result.status, 0, "an app with another key can't verify this appcast")
        XCTAssertFalse(result.output.contains("Release ready"), result.output)
        result = try run(["--release"], ["FAKE_SHIPPED_KEY": "none"])
        XCTAssertNotEqual(result.status, 0, "an app without a key can't verify updates")
        XCTAssertTrue(result.output.contains("SUPublicEDKey"), result.output)
    }

    func testLocalReleaseSkipsOnlyNotarization() throws {
        var result = try run(["--release", "--local"], ["NOTARY_PROFILE": "", "SPARKLE_PRIVATE_KEY": ""])
        XCTAssertNotEqual(result.status, 0, "--local still signs the appcast")
        result = try run(["--release", "--local"], ["NOTARY_PROFILE": ""])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("NOT NOTARIZED") && result.output.contains("notarization: untested"), result.output)
        XCTAssertFalse(result.tools.contains("notarytool"))
        XCTAssertTrue(result.tools.contains("--timestamp"), "a local release is still Developer ID signed")
        XCTAssertTrue(exists(zip) && exists(appcast))
    }

    /// A Sparkle tools folder with spaces in its path (GENERATE_APPCAST is one path, never split).
    func testAppcastToolPathMayContainSpaces() throws {
        let dir = fakes.deletingLastPathComponent().appendingPathComponent("Sparkle tools")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tool = dir.appendingPathComponent("generate_appcast")
        try "#!/bin/zsh\nexec \"\(fakes.appendingPathComponent("generate_appcast").path)\" \"$@\"\n"
            .write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let result = try run(["--release"], ["GENERATE_APPCAST": tool.path])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(exists(appcast))
    }

    /// The verifier on its own: a swapped archive or a wrong key must fail.
    func testVerifierRejectsSwappedArchiveAndWrongKey() throws {
        XCTAssertEqual(try run(["--release"]).status, 0)
        let verifier = root.appendingPathComponent("Scripts/verify-appcast.swift").path
        let prefix = "https://github.com/S4kr0s/EasyVolume/releases/download/v\(version)/"
        func verify(_ archive: URL, _ key: String, _ urlPrefix: String? = nil) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["swift", verifier, appcast.path, archive.path, key, urlPrefix ?? prefix]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        XCTAssertEqual(try verify(zip, publicKey), 0)
        XCTAssertNotEqual(try verify(zip, publicKey, "https://github.com/S4kr0s/EasyVolume/releases/download/v9.9.9/"), 0,
                          "an enclosure at another release's URL fails")
        XCTAssertNotEqual(try verify(zip, Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()), 0)
        // An enclosure outside its <item> is no update Sparkle can offer.
        let original = try String(contentsOf: appcast, encoding: .utf8)
        let tag = try XCTUnwrap(original.range(of: #"<enclosure[^>]*/>"#, options: .regularExpression))
        var moved = original
        moved.removeSubrange(tag)
        moved = moved.replacingOccurrences(of: "<channel>", with: "<channel>" + original[tag])
        XCTAssertNotEqual(moved, original)
        try moved.write(to: appcast, atomically: true, encoding: .utf8)
        XCTAssertNotEqual(try verify(zip, publicKey), 0, "an enclosure outside an <item> fails")
        // Sparkle can't compare an item without a build number, so it would never offer it.
        let unversioned = original.replacingOccurrences(of: #"<sparkle:version>[^<]*</sparkle:version>"#, with: "",
                                                        options: .regularExpression)
        XCTAssertNotEqual(unversioned, original)
        try unversioned.write(to: appcast, atomically: true, encoding: .utf8)
        XCTAssertNotEqual(try verify(zip, publicKey), 0, "an item without sparkle:version fails")
        // A build number other than the zipped app's: Sparkle would skip the update (or offer it forever).
        let stale = original.replacingOccurrences(of: "<sparkle:version>42</sparkle:version>", with: "<sparkle:version>1</sparkle:version>")
        XCTAssertNotEqual(stale, original)
        try stale.write(to: appcast, atomically: true, encoding: .utf8)
        XCTAssertNotEqual(try verify(zip, publicKey), 0, "an item whose build isn't the zipped app's CFBundleVersion fails")
        // Another, newer item in the same feed (at an asset the release never uploads) is what Sparkle offers.
        let extra = original.replacingOccurrences(of: "</channel>", with: "<item><sparkle:version>43</sparkle:version><enclosure url=\"https://example.com/EasyVolume-9.9.9.zip\" length=\"1\" sparkle:edSignature=\"AA==\"/></item></channel>")
        XCTAssertNotEqual(extra, original)
        try extra.write(to: appcast, atomically: true, encoding: .utf8)
        XCTAssertNotEqual(try verify(zip, publicKey), 0, "a feed with a second update item fails")
        // A second enclosure in the same item (another URL Sparkle might pick) is no clean update item.
        let doubled = original.replacingOccurrences(of: "<enclosure ", with: "<enclosure url=\"https://example.com/old.zip\" length=\"1\"/><enclosure ")
        XCTAssertNotEqual(doubled, original)
        try doubled.write(to: appcast, atomically: true, encoding: .utf8)
        XCTAssertNotEqual(try verify(zip, publicKey), 0, "an item with two enclosures fails")
        try original.write(to: appcast, atomically: true, encoding: .utf8)
        var bytes = try Data(contentsOf: zip)
        bytes[bytes.count / 2] ^= 0xFF
        try bytes.write(to: zip)
        XCTAssertNotEqual(try verify(zip, publicKey), 0)
    }
}

/// The release workflow is only exercised by a real tag push, so its invariants are checked here.
final class ReleaseWorkflowTests: XCTestCase {
    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func text(_ path: String) throws -> String {
        try String(contentsOf: Self.repo.appendingPathComponent(path), encoding: .utf8)
    }

    func testWorkflowInvariants() throws {
        let workflow = try text(".github/workflows/release.yml")
        XCTAssertTrue(workflow.contains("tags: [\"v*\"]"))
        XCTAssertTrue(workflow.contains("fetch-depth: 0"))
        XCTAssertTrue(workflow.contains("doesn't match VERSION"))
        XCTAssertTrue(workflow.contains("Scripts/release-ci.sh"))
        XCTAssertTrue(workflow.contains("environment: release"), "secrets come from the protected environment")
        XCTAssertFalse(workflow.contains("--draft"), "the feed only sees a published release")
        XCTAssertTrue(workflow.contains("--latest"))
        XCTAssertFalse(workflow.contains("--local"), "CI never skips notarization")
        // The release uploads the feed itself, not just mentions it.
        let publish = workflow.components(separatedBy: "gh release create").dropFirst().first?
            .components(separatedBy: "\n      - name:").first ?? ""
        XCTAssertTrue(publish.contains("build/release/appcast.xml"), "gh release create uploads appcast.xml")
        XCTAssertTrue(publish.contains("build/release/EasyVolume-$VERSION.zip"), "and the archive")
        XCTAssertTrue(workflow.contains("runs-on: macos-26"), "Liquid Glass (glassEffect) needs the macOS 26 SDK")
        // The keychain and key files go even when the job is cancelled mid-step, not only via the script's trap.
        XCTAssertTrue(workflow.contains("if: always()"))
        XCTAssertTrue(workflow.contains("easyvolume-release.*"))
        let script = try text("Scripts/release-ci.sh")
        XCTAssertTrue(script.contains("easyvolume-release.XXXXXX"), "the always() step finds the work folder by name")
    }

    func testEverySecretIsDocumented() throws {
        let workflow = try text(".github/workflows/release.yml")
        let releasing = try text("docs/RELEASING.md")
        let regex = try NSRegularExpression(pattern: #"secrets\.([A-Z0-9_]+)"#)
        let names = Set(regex.matches(in: workflow, range: NSRange(workflow.startIndex..., in: workflow))
            .map { (workflow as NSString).substring(with: $0.range(at: 1)) })
        XCTAssertGreaterThanOrEqual(names.count, 6)
        for name in names { XCTAssertTrue(releasing.contains(name), "docs/RELEASING.md doesn't mention \(name)") }
    }

    /// The release text is exactly the CHANGELOG section of the tagged version: not a pre-release with
    /// the same prefix (1.0.0-rc.1 for 1.0.0), and in either header style.
    func testReleaseNotesAreOnlyTheTaggedVersionsSection() throws {
        let workflow = try text(".github/workflows/release.yml")
        let line = try XCTUnwrap(workflow.split(separator: "\n").first { $0.contains("notes=$(") })
            .trimmingCharacters(in: .whitespaces)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("EasyVolumeNotes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func notes(_ changelog: String, _ version: String) throws -> String {
            try changelog.write(to: dir.appendingPathComponent("CHANGELOG.md"), atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", line + "\nprintf '%s' \"$notes\""]
            process.currentDirectoryURL = dir
            process.environment = ["VERSION": version, "PATH": "/usr/bin:/bin"]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            process.waitUntilExit()
            return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        let plain = "# Changelog\n\n## 1.0.0\n\nreal notes\n\n## 1.0.0-rc.1\n\nrc notes\n\n## 0.9.0\n\nold\n"
        XCTAssertEqual(try notes(plain, "1.0.0").trimmingCharacters(in: .whitespacesAndNewlines), "real notes")
        XCTAssertEqual(try notes(plain, "1.0.0-rc.1").trimmingCharacters(in: .whitespacesAndNewlines), "rc notes")
        let bracketed = "## [1.0.0-rc.1] - 2026-11-01\n\nrc notes\n\n## [1.0.0] - 2026-12-01\n\nreal notes\n"
        XCTAssertEqual(try notes(bracketed, "1.0.0").trimmingCharacters(in: .whitespacesAndNewlines), "real notes")
        XCTAssertEqual(try notes("## 1.0.10\n\nlater\n", "1.0.1"), "", "1.0.1 is not 1.0.10")
    }

    func testFeedURLMatchesTheReleaseAssets() throws {
        let plist = try XCTUnwrap(NSDictionary(contentsOf: Self.repo.appendingPathComponent("Resources/Info.plist")))
        XCTAssertEqual(plist["SUFeedURL"] as? String, "https://github.com/S4kr0s/EasyVolume/releases/latest/download/appcast.xml")
        XCTAssertEqual(plist["CFBundleIdentifier"] as? String, "de.sakros.EasyVolume")
    }
}

/// Scripts/check-update.sh deletes its temp folder on exit, so that folder must really be a new temp folder.
final class CheckUpdateScriptTests: XCTestCase {
    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// Paths (under TMPDIR, which may contain an apostrophe) are never spliced into `sh -c` code.
    func testNoPathIsSplicedIntoShellCode() throws {
        let script = try String(contentsOf: Self.repo.appendingPathComponent("Scripts/check-update.sh"), encoding: .utf8)
        XCTAssertFalse(script.contains("sh -c"), "use a function instead of sh -c with an interpolated path")
    }

    func testFailedTempFolderDeletesNothing() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("EasyVolumeTests-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("checkout")
        let tools = root.appendingPathComponent(".build/artifacts/sparkle/Sparkle/bin")
        try fm.createDirectory(at: root.appendingPathComponent("Scripts"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("build/EasyVolume.app/Contents"), withIntermediateDirectories: true)
        try fm.createDirectory(at: tools, withIntermediateDirectories: true)
        try fm.copyItem(at: Self.repo.appendingPathComponent("Scripts/check-update.sh"),
                        to: root.appendingPathComponent("Scripts/check-update.sh"))
        try "#!/bin/sh\nexit 1\n".write(to: tools.appendingPathComponent("sign_update"), atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tools.appendingPathComponent("sign_update").path)
        let marker = root.appendingPathComponent("keep-me")
        fm.createFile(atPath: marker.path, contents: Data("x".utf8))

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [root.appendingPathComponent("Scripts/check-update.sh").path, "--identity", "No Such Identity"]
        process.currentDirectoryURL = root
        var env = ProcessInfo.processInfo.environment
        env["TMPDIR"] = base.appendingPathComponent("no such folder").path   // mktemp fails
        process.environment = env
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertNotEqual(process.terminationStatus, 0)
        XCTAssertTrue(fm.fileExists(atPath: marker.path), "the checkout survives a failed mktemp")
    }
}
