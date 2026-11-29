import Foundation
import Testing

@Suite("UAT target installer", .serialized)
struct UATInstallTests {
    @Test func rejectsAnOlderBuildBeforeQuittingTheInstalledApp() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let installed = try fixture.stageInstalledApp(build: 37)
        let older = try fixture.package(build: 35)

        let result = try fixture.install(older)

        #expect(result.status != 0, Comment(rawValue: result.output))
        #expect(result.output.contains("build 35"))
        #expect(result.output.contains("installed build 37"))
        #expect(try fixture.installedBuild() == "37")
        #expect(try fixture.installedCommit() == installed)
        #expect(try fixture.processEvents() == [])
    }

    @Test func installsAndReusesTheSamePackage() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        _ = try fixture.stageInstalledApp(build: 37)
        let newer = try fixture.package(build: 38)

        let upgrade = try fixture.install(newer)
        try #require(upgrade.status == 0, Comment(rawValue: upgrade.output))
        #expect(try fixture.processEvents() == ["quit", "launch 38"])

        let reuse = try fixture.install(newer)
        try #require(reuse.status == 0, Comment(rawValue: reuse.output))
        #expect(try fixture.processEvents() == ["quit", "launch 38"])
        #expect(try fixture.installedVersion() == "0.18.0")
        #expect(try fixture.installedBuild() == "38")
        #expect(try fixture.installedCommit() == newer.commit)

        let otherTarget = try Fixture()
        defer { otherTarget.cleanUp() }
        _ = try otherTarget.stageInstalledApp(build: 37)
        let reusedElsewhere = try otherTarget.install(newer)
        try #require(reusedElsewhere.status == 0, Comment(rawValue: reusedElsewhere.output))
        #expect(try otherTarget.installedVersion() == "0.18.0")
        #expect(try otherTarget.installedBuild() == "38")
        #expect(try otherTarget.installedCommit() == newer.commit)
    }

    @Test func siblingPreviewsKeepSeparateRollbackPackages() throws {
        let first = try Fixture(appName: "First Preview.app")
        defer { first.cleanUp() }
        let second = try Fixture(appName: "Second Preview.app", applicationsDirectory: first.applicationsDirectory)
        defer { second.cleanUp() }
        let previousFirst = try first.stageInstalledApp(build: 37)
        let previousSecond = try second.stageInstalledApp(build: 36)
        let newer = try first.package(build: 38)
        for target in [first, second] {
            let upgrade = try target.install(newer)
            try #require(upgrade.status == 0, Comment(rawValue: upgrade.output))
        }

        let firstRollback = try first.rollback()
        try #require(firstRollback.status == 0, Comment(rawValue: firstRollback.output))
        #expect(try first.installedCommit() == previousFirst)
        #expect(try second.installedCommit() == newer.commit)

        let secondRollback = try second.rollback()
        try #require(secondRollback.status == 0, Comment(rawValue: secondRollback.output))
        #expect(try second.installedCommit() == previousSecond)
    }

    @Test(arguments: [false, true])
    func explicitRollbackRestoresTheBackupAndRecoversIfItCannotLaunch(legacyBackup: Bool) throws {
        let fixture = try Fixture(appName: "Previous.app")
        defer { fixture.cleanUp() }
        let previousCommit = try fixture.stageInstalledApp(build: 37)
        let newer = try fixture.package(build: 38)
        let upgrade = try fixture.install(newer)
        try #require(upgrade.status == 0, Comment(rawValue: upgrade.output))

        if legacyBackup { try fixture.moveBackupToLegacyLocation() }
        let failedRollback = try fixture.rollback(failingLaunchOf: 37)
        #expect(failedRollback.status != 0, Comment(rawValue: failedRollback.output))
        #expect(try fixture.installedBuild() == "38")
        #expect(try fixture.installedCommit() == newer.commit)
        #expect(try fixture.processEvents() == ["quit", "launch 38", "quit", "launch 37", "launch 38"])

        let rollback = try fixture.rollback()
        try #require(rollback.status == 0, Comment(rawValue: rollback.output))
        #expect(try fixture.installedVersion() == "0.18.0")
        #expect(try fixture.installedBuild() == "37")
        #expect(try fixture.installedCommit() == previousCommit)
        #expect(try fixture.processEvents().suffix(2) == ["quit", "launch 37"])
    }

    private struct Fixture {
        struct Package {
            let archive: URL
            let digest: String
            let commit: String
        }

        struct Result {
            let status: Int32
            let output: String
        }

        private let root: URL
        private let app: URL
        private let tools: URL
        private let executable: URL
        private let script: URL

        var applicationsDirectory: URL { app.deletingLastPathComponent() }

        init(appName: String = "StandLock UAT.app", applicationsDirectory: URL? = nil) throws {
            let manager = FileManager.default
            root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            app = (applicationsDirectory ?? root.appendingPathComponent("Applications")).appendingPathComponent(appName)
            tools = root.appendingPathComponent("bin")
            executable = root.appendingPathComponent("StandLock")
            script = root.appendingPathComponent("target.sh")
            try manager.createDirectory(at: tools, withIntermediateDirectories: true)
            do {
                let source = root.appendingPathComponent("main.c")
                try Data("int main(void) { return 0; }\n".utf8).write(to: source)
                try Self.checkedRun("/usr/bin/clang", ["-arch", "arm64", source.path, "-o", executable.path])

                var scripts = URL(fileURLWithPath: #filePath)
                for _ in 0..<4 { scripts.deleteLastPathComponent() }
                scripts.appendPathComponent("scripts")
                var target = try Data(contentsOf: scripts.appendingPathComponent("uat-release-common.sh"))
                target.append(try Data(contentsOf: scripts.appendingPathComponent("uat-install-target.sh")))
                try target.write(to: script)
                try installProcessTools()
            } catch {
                cleanUp()
                throw error
            }
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: root)
        }

        func stageInstalledApp(build: Int) throws -> String {
            let commit = try makeApp(at: app, build: build)
            try Data().write(to: root.appendingPathComponent("running"))
            return commit
        }

        func package(build: Int) throws -> Package {
            let source = root.appendingPathComponent("export/StandLock.app")
            let archive = root.appendingPathComponent("StandLock-\(build).zip")
            let commit = try makeApp(at: source, build: build)
            try Self.checkedRun("/usr/bin/ditto", [
                "-c", "-k", "--keepParent", "--rsrc", "--sequesterRsrc", source.path, archive.path,
            ])
            try FileManager.default.removeItem(at: source)
            let checksum = try Self.run("/usr/bin/shasum", ["-a", "256", archive.path])
            try #require(checksum.status == 0, Comment(rawValue: checksum.output))
            let digest = try #require(checksum.output.split(separator: " ").first)
            return Package(archive: archive, digest: String(digest), commit: commit)
        }

        func install(_ package: Package) throws -> Result {
            try invoke([package.archive.path, package.digest, package.commit, app.path])
        }

        func moveBackupToLegacyLocation() throws {
            let state = applicationsDirectory.appendingPathComponent(".standlock-uat")
            try FileManager.default.moveItem(
                at: state.appendingPathComponent("\(app.lastPathComponent).previous.zip"),
                to: state.appendingPathComponent("Previous.zip")
            )
        }

        func rollback(failingLaunchOf build: Int? = nil) throws -> Result {
            try invoke(["", "", "", app.path, "rollback"], failingLaunchOf: build)
        }

        private func invoke(_ arguments: [String], failingLaunchOf build: Int? = nil) throws -> Result {
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = "\(tools.path):/usr/bin:/bin:/usr/sbin:/sbin"
            environment["UAT_TEST_ROOT"] = root.path
            environment["UAT_TEST_FAIL_BUILD"] = build.map(String.init)
            return try Self.run("/bin/bash", [script.path] + arguments, environment: environment)
        }

        func installedVersion() throws -> String {
            try installedValue("CFBundleShortVersionString")
        }

        func installedBuild() throws -> String {
            try installedValue("CFBundleVersion")
        }

        func installedCommit() throws -> String {
            try installedValue("StandLockPreviewCommit")
        }

        func processEvents() throws -> [String] {
            let log = root.appendingPathComponent("events")
            guard FileManager.default.fileExists(atPath: log.path) else { return [] }
            return try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
        }

        private func installedValue(_ key: String) throws -> String {
            let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String]
            return try #require(plist?[key])
        }

        private func makeApp(at bundle: URL, build: Int) throws -> String {
            let manager = FileManager.default
            let contents = bundle.appendingPathComponent("Contents")
            let binary = contents.appendingPathComponent("MacOS/StandLock")
            let commit = String(repeating: "0", count: 38) + String(build)
            try manager.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.copyItem(at: executable, to: binary)
            let plist = [
                "CFBundleIdentifier": "com.yagizdokumaci.standlock.debug",
                "CFBundleExecutable": "StandLock",
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "0.18.0",
                "CFBundleVersion": String(build),
                "StandLockPreviewCommit": commit,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            try Self.checkedRun("/usr/bin/codesign", ["--force", "--sign", "-", bundle.path])
            return commit
        }

        private func installProcessTools() throws {
            let commands = [
                "sysctl": "printf '1\\n'",
                "stat": "printf '%s\\n' \"$UID\"",
                "sleep": ":",
                "pgrep": """
                [[ -f "$UAT_TEST_ROOT/running" ]] && printf '123\\n'
                """,
                "osascript": """
                cat >/dev/null
                printf 'quit\\n' >> "$UAT_TEST_ROOT/events"
                rm "$UAT_TEST_ROOT/running"
                """,
                "open": """
                build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$2/Contents/Info.plist") || exit 1
                printf 'launch %s\\n' "$build" >> "$UAT_TEST_ROOT/events"
                [[ "$build" != "${UAT_TEST_FAIL_BUILD:-}" ]] || exit 1
                touch "$UAT_TEST_ROOT/running"
                """,
            ]
            for (name, body) in commands {
                let url = tools.appendingPathComponent(name)
                try Data("#!/bin/bash\n\(body)\n".utf8).write(to: url)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        }

        private static func checkedRun(_ executable: String, _ arguments: [String]) throws {
            let result = try run(executable, arguments)
            try #require(result.status == 0, Comment(rawValue: result.output))
        }

        private static func run(
            _ executable: String, _ arguments: [String], environment: [String: String]? = nil
        ) throws -> Result {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = environment
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return Result(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
        }
    }
}
