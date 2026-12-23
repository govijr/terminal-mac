import XCTest
import Foundation
import Darwin
import CPhoneShim
import TerminalUI
@testable import TerminalMac

final class SharedMemoryTests: XCTestCase {
    func testClearReclaimsUnconsumedFramesAndAllowsAnotherFrame() throws {
        try capturingOutput { output in
            let writer = TerminalWriter()
            let renderer = makeRenderer(writer)
            var names: [String] = []
            defer { for name in names { _ = tp_shm_unlink(name) } }
            for frame in 1...2 {
                try submit(renderer, expecting: frame)
                writer.flush()
                let name = try transferNames(output).last.unwrap()
                names.append(name)
                XCTAssertEqual(tp_shm_exists(name), 1, "An active transfer must remain available to the receiver")
                _ = renderer.clear()
                XCTAssertEqual(tp_shm_exists(name), 0)
            }
            XCTAssertEqual(Set(names).count, 2)
        }
    }

    func testDestructionReclaimsAnUnconsumedFrame() throws {
        try capturingOutput { output in
            let writer = TerminalWriter()
            var renderer: DesktopRenderer? = makeRenderer(writer)
            try submit(try XCTUnwrap(renderer), expecting: 1)
            writer.flush()
            let name = try transferNames(output).last.unwrap()
            defer { _ = tp_shm_unlink(name) }
            XCTAssertEqual(tp_shm_exists(name), 1)
            renderer = nil
            // A queued render closure can hold the final reference until its drain returns.
            for _ in 0..<1000 where tp_shm_exists(name) != 0 { usleep(1000) }
            XCTAssertEqual(tp_shm_exists(name), 0)
        }
    }

    func testReceiverConsumptionAndRepeatedClearPreserveUnrelatedObjects() throws {
        try capturingOutput { output in
            let writer = TerminalWriter()
            let renderer = makeRenderer(writer)
            try submit(renderer, expecting: 1)
            writer.flush()
            let name = try transferNames(output).last.unwrap()
            defer { _ = tp_shm_unlink(name) }
            let other = uniqueName()
            let fd = tp_shm_create(other, 4)
            XCTAssertGreaterThanOrEqual(fd, 0)
            guard fd >= 0 else { return }
            defer { close(fd); _ = tp_shm_unlink(other) }
            XCTAssertEqual(tp_shm_exists(name), 1)
            XCTAssertEqual(tp_shm_unlink(name), 0) // The Kitty receiver's normal consume/unlink contract.
            _ = renderer.clear(); _ = renderer.clear()
            XCTAssertEqual(tp_shm_exists(name), 0)
            XCTAssertEqual(tp_shm_exists(other), 1)
        }
    }

    func testConsumedNamesArePrunedBeforeAnotherTransfer() throws {
        try capturingOutput { output in
            let writer = TerminalWriter()
            let renderer = makeRenderer(writer)
            try submit(renderer, expecting: 1)
            writer.flush()
            let consumed = try transferNames(output).last.unwrap()
            defer { _ = tp_shm_unlink(consumed) }
            XCTAssertEqual(tp_shm_unlink(consumed), 0)
            try submit(renderer, expecting: 2)
            writer.flush()
            let current = try transferNames(output).last.unwrap()
            defer { _ = tp_shm_unlink(current) }
            XCTAssertNotEqual(current, consumed)
            // The released name now belongs to a later allocation, not to the renderer.
            let replacement = tp_shm_create(consumed, 4)
            XCTAssertGreaterThanOrEqual(replacement, 0)
            guard replacement >= 0 else { return }
            defer { close(replacement) }
            _ = renderer.clear()
            XCTAssertEqual(tp_shm_exists(current), 0)
            XCTAssertEqual(tp_shm_exists(consumed), 1)
        }
    }

    func testFailedCreationDoesNotClaimAnExistingName() throws {
        try capturingOutput { _ in
            let name = "/tmac.\(getpid()).1"
            let fd = tp_shm_create(name, 4)
            XCTAssertGreaterThanOrEqual(fd, 0)
            guard fd >= 0 else { return }
            defer { close(fd); _ = tp_shm_unlink(name) }
            let original: [UInt8] = [1, 2, 3, 4]
            let memory = try XCTUnwrap(mmap(nil, 4, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0))
            guard memory != MAP_FAILED else { XCTFail("Cannot map fixture object"); return }
            defer { munmap(memory, 4) }
            original.withUnsafeBytes { memory.copyMemory(from: $0.baseAddress!, byteCount: 4) }
            let renderer = makeRenderer(TerminalWriter())
            renderer.submit(try frame())
            _ = renderer.clear() // Queue barrier; O_EXCL creation failed, so no transfer was published.
            XCTAssertEqual(renderer.currentStats.frames, 0)
            XCTAssertEqual(tp_shm_exists(name), 1)
            let actual = Array(UnsafeBufferPointer(start: memory.assumingMemoryBound(to: UInt8.self), count: 4))
            XCTAssertEqual(actual, original)
        }
    }

    func testExistenceCheckOnlyDropsAbsentObjects() throws {
        let name = uniqueName()
        XCTAssertEqual(tp_shm_exists(name), 0)
        let fd = tp_shm_create(name, 4)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        defer { close(fd); _ = tp_shm_unlink(name) }
        XCTAssertEqual(tp_shm_exists(name), 1)
        errno = 0
        let retained = tp_shm_exists("/" + String(repeating: "x", count: 1000))
        let error = errno
        XCTAssertEqual(retained, 1, "Errors other than ENOENT must retain ownership bookkeeping")
        XCTAssertNotEqual(error, 0)
        XCTAssertNotEqual(error, ENOENT)
        XCTAssertEqual(tp_shm_unlink(name), 0)
        XCTAssertEqual(tp_shm_exists(name), 0)
    }

    private func makeRenderer(_ writer: TerminalWriter) -> DesktopRenderer {
        let renderer = DesktopRenderer(writer: writer, transport: .kittySharedMemory)
        renderer.configure(placement: DesktopPlacement(column: 1, row: 1, columns: 2, rows: 1,
            canvasWidth: 16, canvasHeight: 16, imageWidth: 16, imageHeight: 16, background: nil))
        return renderer
    }

    private func frame() throws -> DesktopFrame {
        let pixels = Data(repeating: 127, count: 16 * 16 * 4)
        return .pixels(try (pixels as NSData).compressed(using: .lz4) as Data,
                       width: 16, height: 16, bytesPerRow: 64)
    }

    private func submit(_ renderer: DesktopRenderer, expecting count: Int) throws {
        renderer.submit(try frame())
        for _ in 0..<3000 where renderer.currentStats.frames < count { usleep(1000) }
        XCTAssertEqual(renderer.currentStats.frames, count)
    }

    private func transferNames(_ output: URL) throws -> [String] {
        let text = String(decoding: try Data(contentsOf: output), as: UTF8.self)
        let expression = try NSRegularExpression(pattern: #"\x1b_G[^;]*t=s[^;]*;([A-Za-z0-9+/=]+)\x1b\\"#)
        return try expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            let range = try XCTUnwrap(Range(match.range(at: 1), in: text))
            let data = try XCTUnwrap(Data(base64Encoded: String(text[range])))
            return String(decoding: data, as: UTF8.self)
        }
    }

    private func uniqueName() -> String { "/tmac-test-" + String(UUID().uuidString.prefix(16)) }

    private func capturingOutput(_ body: (URL) throws -> Void) throws {
        var template = Array(FileManager.default.temporaryDirectory.appendingPathComponent("dr-XXXXXX").path.utf8CString)
        let path = try XCTUnwrap(mkdtemp(&template))
        let directory = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("output")
        XCTAssertTrue(FileManager.default.createFile(atPath: output.path, contents: nil))
        let file = try FileHandle(forWritingTo: output)
        defer { try? file.close() }
        let saved = dup(STDOUT_FILENO)
        XCTAssertGreaterThanOrEqual(saved, 0)
        guard saved >= 0 else { return }
        fflush(stdout)
        XCTAssertGreaterThanOrEqual(dup2(file.fileDescriptor, STDOUT_FILENO), 0)
        defer { fflush(stdout); _ = dup2(saved, STDOUT_FILENO); close(saved) }
        try body(output)
    }
}

private extension Optional {
    func unwrap(file: StaticString = #filePath, line: UInt = #line) throws -> Wrapped {
        try XCTUnwrap(self, file: file, line: line)
    }
}
