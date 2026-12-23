import XCTest
import Foundation
import Darwin
@testable import TerminalMac
import TerminalMacCore

final class SocketDirectoryTests: XCTestCase {
    @MainActor func testMaximumLengthMachineNameCanBindBothNetworkSockets() throws {
        let name = String(repeating: "n", count: 16) + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        try validateName(name)
        let vm = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/terminal-mac/machines")
            .appendingPathComponent(name)
        let root = try temporary()
        let directory = try UserNetwork.socketDirectory(for: vm, temporaryRoot: root)
        defer { if directory != vm { rmdir(directory.path) } }
        for filename in ["gvproxy.sock", "vm.sock"] {
            let path = directory.appendingPathComponent(filename).path
            XCTAssertLessThan(path.utf8.count, MemoryLayout.size(ofValue: sockaddr_un().sun_path))
            try bindSocket(path)
        }
    }

    @MainActor func testShortMachineDirectoryIsKept() throws {
        let vm = FileManager.default.temporaryDirectory.appendingPathComponent("net-short-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: vm, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: vm) }
        XCTAssertEqual(try UserNetwork.socketDirectory(for: vm), vm)
        try bindSocket(vm.appendingPathComponent("vm.sock").path)
    }

    @MainActor func testLongDirectoriesHaveIndependentPerLaunchSockets() throws {
        let root = try temporary()
        let vmRoot = root.appendingPathComponent(String(repeating: "é", count: 60))
        let name = "work-" + UUID().uuidString
        let sameNameA = vmRoot.appendingPathComponent("first").appendingPathComponent(name)
        let sameNameB = vmRoot.appendingPathComponent("second").appendingPathComponent(name)
        let first = try UserNetwork.socketDirectory(for: sameNameA, temporaryRoot: root)
        let second = try UserNetwork.socketDirectory(for: sameNameB, temporaryRoot: root)
        let restarted = try UserNetwork.socketDirectory(for: sameNameA, temporaryRoot: root)
        defer { for directory in Set([first, second, restarted]) { rmdir(directory.path) } }
        XCTAssertEqual(Set([first, second, restarted]).count, 3)
        for directory in [first, second, restarted] {
            var info = stat()
            XCTAssertEqual(stat(directory.path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o777, 0o700)
            try bindSocket(directory.appendingPathComponent("gvproxy.sock").path)
        }
    }


    @MainActor func testOversizedTemporaryRootFailsBeforeCreatingDirectories() throws {
        let root = try temporary()
        let tooLong = root.appendingPathComponent(String(repeating: "é", count: 60))
        XCTAssertThrowsError(try UserNetwork.socketDirectory(for: tooLong.appendingPathComponent("work"), temporaryRoot: tooLong))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    @MainActor func testFailedLaunchPreservesNormalMachineDirectory() throws {
        let root = try temporary()
        let vm = root.appendingPathComponent("vm")
        try FileManager.default.createDirectory(at: vm, withIntermediateDirectories: false)
        let executable = root.appendingPathComponent("bad-proxy")
        try Data("not an executable".utf8).write(to: executable)
        XCTAssertEqual(chmod(executable.path, 0o700), 0)
        XCTAssertThrowsError(try UserNetwork(directory: vm, executable: executable, temporaryRoot: root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: vm.path))
    }

    @MainActor func testProcessExitCleansOwnedFallbackButKeepsNormalDirectory() throws {
        let environment = ProcessInfo.processInfo.environment
        if let path = environment["TERMINAL_MAC_NETWORK_EXIT_ROOT"] {
            let root = URL(fileURLWithPath: path, isDirectory: true)
            let normal = environment["TERMINAL_MAC_NETWORK_EXIT_NORMAL"] == "1"
            let scratch = root.appendingPathComponent("sockets")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
            try Data("preserved".utf8).write(to: scratch.appendingPathComponent("keep.txt"))
            let vm = root.appendingPathComponent(normal ? "vm" : String(repeating: "v", count: 48))
            if normal { try FileManager.default.createDirectory(at: vm, withIntermediateDirectories: false) }
            let executable = try fixtureProxy(in: root)
            let network = try UserNetwork(directory: vm, executable: executable, temporaryRoot: scratch)
            try withExtendedLifetime(network) {
                try Data("attached".utf8).write(to: root.appendingPathComponent("ready"))
                // MachineRuntime calls exit() while retaining UserNetwork after normal guest shutdown.
                exit(0)
            }
        }
        for normal in [false, true] {
            let root = try temporary()
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            child.arguments = ["xctest", "-XCTest", "UserNetworkTests.SocketDirectoryTests/testProcessExitCleansOwnedFallbackButKeepsNormalDirectory",
                               Bundle(for: Self.self).bundlePath]
            child.environment = ["PATH": environment["PATH"] ?? "/usr/bin:/bin", "TMPDIR": FileManager.default.temporaryDirectory.path,
                                 "TERMINAL_MAC_NETWORK_EXIT_ROOT": root.path, "TERMINAL_MAC_NETWORK_EXIT_NORMAL": normal ? "1" : "0"]
            let log = root.appendingPathComponent("child.log")
            XCTAssertTrue(FileManager.default.createFile(atPath: log.path, contents: nil))
            let output = try FileHandle(forWritingTo: log)
            defer { try? output.close() }
            child.standardOutput = output; child.standardError = output
            let watchdog = DispatchWorkItem { if child.isRunning { child.terminate() } }
            try child.run()
            DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: watchdog)
            child.waitUntilExit(); watchdog.cancel()
            let childLog = String(decoding: try Data(contentsOf: log), as: UTF8.self)
            XCTAssertEqual(child.terminationStatus, 0, childLog)
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("ready").path))
            let scratch = root.appendingPathComponent("sockets")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), ["keep.txt"])
            XCTAssertEqual(try Data(contentsOf: scratch.appendingPathComponent("keep.txt")), Data("preserved".utf8))
            if normal {
                XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("vm").path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("vm/vm.sock").path))
            }
        }
    }

    @MainActor func testSuccessfulAttachmentRemovesOnlyItsOwnedDirectoryOnTeardown() throws {
        let root = try temporary()
        let scratch = root.appendingPathComponent("sockets")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        let unrelated = scratch.appendingPathComponent("keep.txt")
        try Data("preserved".utf8).write(to: unrelated)
        let executable = try fixtureProxy(in: root)
        var network: UserNetwork? = try UserNetwork(
            directory: root.appendingPathComponent(String(repeating: "v", count: 48)),
            executable: executable, temporaryRoot: scratch)
        try withExtendedLifetime(network) {
            let entries = try FileManager.default.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil)
            let directories = entries.filter { $0.lastPathComponent != "keep.txt" }
            XCTAssertEqual(directories.count, 1)
            let directory = try XCTUnwrap(directories.first)
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)), ["gvproxy.sock", "vm.sock"])
        }
        network = nil
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), ["keep.txt"])
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("preserved".utf8))
    }

    @MainActor func testFailedProcessLaunchRemovesItsTemporarySocketDirectory() throws {
        try checkFailedLaunch("missing")
    }

    @MainActor func testProxyExitBeforeListeningRemovesItsTemporarySocketDirectory() throws {
        try checkFailedLaunch("exits")
    }

    @MainActor func testFailedSocketAttachmentRemovesItsTemporarySocketDirectory() throws {
        try checkFailedLaunch("not-a-socket")
    }

    @MainActor private func checkFailedLaunch(_ mode: String) throws {
        let root = try temporary()
        let scratch = root.appendingPathComponent("sockets")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        let vm = root.appendingPathComponent(String(repeating: "v", count: 48))
        let executable = root.appendingPathComponent("fixture-proxy")
        if mode != "missing" {
            let script = mode == "exits" ? "#!/bin/sh\nexit 0\n" : "#!/bin/sh\nremote=${2#unixgram://}\n: > \"$remote\"\nexec /bin/sleep 5\n"
            try script.write(to: executable, atomically: false, encoding: .utf8)
            XCTAssertEqual(chmod(executable.path, 0o700), 0)
        } else {
            // The preflight passes, then Process.run fails with an invalid executable format.
            try Data("not an executable".utf8).write(to: executable)
            XCTAssertEqual(chmod(executable.path, 0o700), 0)
        }
        XCTAssertThrowsError(try UserNetwork(directory: vm, executable: executable, temporaryRoot: scratch)) { error in
            if mode == "not-a-socket" { XCTAssertTrue(error.localizedDescription.contains("Cannot connect to gvproxy")) }
            if mode == "exits" { XCTAssertTrue(error.localizedDescription.contains("gvproxy did not start")) }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), [])
    }

    private func fixtureProxy(in root: URL) throws -> URL {
        let executable = root.appendingPathComponent("fixture-proxy")
        let script = """
        #!/usr/bin/env python3
        import socket, sys
        endpoint = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        endpoint.bind(sys.argv[2].removeprefix("unixgram://"))
        while True:
            endpoint.recv(65536)
        """
        try script.write(to: executable, atomically: false, encoding: .utf8)
        XCTAssertEqual(chmod(executable.path, 0o700), 0)
        return executable
    }

    private func temporary() throws -> URL {
        var template = Array(FileManager.default.temporaryDirectory.appendingPathComponent("ns-XXXXXX").path.utf8CString)
        guard let path = mkdtemp(&template) else { throw Failure("Cannot create fixture directory") }
        let directory = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func bindSocket(_ path: String) throws {
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { throw Failure("Socket path is too long in regression fixture") }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &address.sun_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) { _ = strlcpy($0, path, capacity) }
        }
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw Failure("Cannot create fixture socket") }
        defer { close(fd) }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(status, 0, String(cString: strerror(errno)))
        if status == 0 { unlink(path) }
    }
}
