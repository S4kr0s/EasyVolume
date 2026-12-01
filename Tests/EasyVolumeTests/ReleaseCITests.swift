import Foundation
import XCTest

/// Runs Scripts/release-ci.sh in a copy of the repository with a fake `security` and a fake
/// build.sh, so the CI wrapper's checks, environment and cleanup are exercised without secrets.
final class ReleaseCITests: XCTestCase {
    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private var root: URL!
    private var log: URL!
    private let version = try! String(contentsOf: ReleaseCITests.repo.appendingPathComponent("VERSION"), encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)

    override func setUpWithError() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("EasyVolumeCI-\(UUID().uuidString)")
        root = base.appendingPathComponent("repo copy")
        log = base.appendingPathComponent("tools.log")
        try fm.createDirectory(at: root.appendingPathComponent("Scripts"), withIntermediateDirectories: true)
        for item in ["Scripts/release-ci.sh", "VERSION"] {
            try fm.copyItem(at: Self.repo.appendingPathComponent(item), to: root.appendingPathComponent(item))
        }
        fm.createFile(atPath: log.path, contents: nil)
        try script(base.appendingPathComponent("security"), """
            print -r -- "security $1 ${@[-1]}" >> "$FAKE_LOG"
            [[ $1 == list-keychains && $# == 3 ]] && print '    "/Users/test/Library/Keychains/login.keychain-db"'
            exit 0
            """)
        // Records what build.sh was given and, unless told not to, writes the release assets.
        try script(root.appendingPathComponent("build.sh"), """
            print -r -- "build.sh $* key=${APPLE_API_KEY_PATH:-} profile=${NOTARY_PROFILE:-none} p8=$(cat "$APPLE_API_KEY_PATH")" >> "$FAKE_LOG"
            [[ -n ${FAKE_NO_ASSETS:-} ]] && exit 0
            mkdir -p build/release
            [[ ${FAKE_NO_ASSETS_ZIP:-} == 1 ]] || print zip > build/release/EasyVolume-$(cat VERSION).zip
            print appcast > build/release/appcast.xml
            """)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    private func script(_ url: URL, _ body: String) throws {
        try ("#!/bin/zsh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private var secrets: [String: String] {
        ["APPLE_CERTIFICATE": Data("p12".utf8).base64EncodedString(), "APPLE_CERTIFICATE_PASSWORD": "pw",
         "APPLE_API_KEY": "KEY123", "APPLE_API_ISSUER": "issuer", "APPLE_API_KEY_P8": "-----P8-----",
         "SPARKLE_PRIVATE_KEY": "private", "GITHUB_REF_NAME": "v\(version)"]
    }

    private func run(_ env: [String: String]) throws -> (status: Int32, output: String, tools: String) {
        var full = ProcessInfo.processInfo.environment
        for name in secrets.keys { full[name] = nil }
        full["NOTARY_PROFILE"] = "should-be-dropped"
        full["FAKE_LOG"] = log.path
        full["SECURITY"] = root.deletingLastPathComponent().appendingPathComponent("security").path
        full.merge(env) { _, new in new }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = [root.appendingPathComponent("Scripts/release-ci.sh").path]
        process.environment = full.filter { !$0.value.isEmpty }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self),
                (try? String(contentsOf: log, encoding: .utf8)) ?? "")
    }

    func testMissingSecretsAreListedAndNothingRuns() throws {
        var env = secrets
        env["APPLE_API_KEY_P8"] = ""
        env["SPARKLE_PRIVATE_KEY"] = ""
        let result = try run(env)
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("missing secrets: APPLE_API_KEY_P8, SPARKLE_PRIVATE_KEY"), result.output)
        XCTAssertEqual(result.tools, "")
    }

    func testTagThatDoesNotMatchVersionFails() throws {
        var env = secrets
        env["GITHUB_REF_NAME"] = "v9.9.9"
        let result = try run(env)
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("doesn't match VERSION"), result.output)
        XCTAssertEqual(result.tools, "", "nothing is set up for a wrong tag")
    }

    func testReleaseUsesAThrowawayKeychainAndTheAPIKeyThenCleansUp() throws {
        let result = try run(secrets)
        XCTAssertEqual(result.status, 0, result.output)
        let lines = result.tools.split(separator: "\n").map(String.init)
        let build = try XCTUnwrap(lines.first { $0.hasPrefix("build.sh") })
        XCTAssertTrue(build.hasPrefix("build.sh --release key="), build)
        XCTAssertTrue(build.contains("profile=none"), "the API key replaces any notarytool profile")
        XCTAssertTrue(build.contains("p8=-----P8-----"))
        XCTAssertTrue(lines.contains { $0.hasPrefix("security import") }, result.tools)
        XCTAssertTrue(lines.last?.hasPrefix("security delete-keychain") == true, "the keychain goes last: \(result.tools)")
        let keyPath = String(build.split(separator: " ")[2].dropFirst("key=".count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: keyPath), "the .p8 is removed")
    }

    func testMissingReleaseAssetsFailTheStep() throws {
        var env = secrets
        env["FAKE_NO_ASSETS_ZIP"] = "1"
        let result = try run(env)
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.output.contains("EasyVolume-\(version).zip"), result.output)
    }
}
