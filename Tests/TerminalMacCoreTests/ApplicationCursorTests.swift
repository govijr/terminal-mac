import XCTest
@testable import TerminalMacCore

final class ApplicationCursorTests: XCTestCase {
    private let keys: [(UInt8, String)] = [(65, "up"), (66, "down"), (67, "right"), (68, "left"), (72, "home"), (70, "end")]

    func testApplicationCursorKeys() {
        for (final, name) in keys {
            var parser = TerminalInput()
            XCTAssertEqual(parser.feed([27, 79, final]), [.key(name)], name)
        }
    }

    func testApplicationCursorKeysAcrossReadBoundaries() {
        for (final, name) in keys {
            let sequence: [UInt8] = [27, 79, final]
            for split in 1..<sequence.count {
                var parser = TerminalInput()
                XCTAssertEqual(parser.feed(Array(sequence.prefix(split))), [], "\(name) split \(split)")
                XCTAssertEqual(parser.feed(Array(sequence.dropFirst(split))), [.key(name)], "\(name) split \(split)")
            }
            var parser = TerminalInput()
            XCTAssertEqual(parser.feed([27]), [])
            XCTAssertEqual(parser.feed([79]), [])
            XCTAssertEqual(parser.feed([final]), [.key(name)])
        }
    }

    func testTimedOutApplicationPrefixStillProducesEscapeAndLiteralO() {
        var parser = TerminalInput()
        XCTAssertEqual(parser.feed([27, 79]), [])
        XCTAssertEqual(parser.feed([], flushEscape: true), [.key("escape"), .text("O")])
    }

    func testNormalModeAndLiteralInputRemainUnchanged() {
        for (final, name) in keys {
            var parser = TerminalInput()
            XCTAssertEqual(parser.feed([27, 91, final]), [.key(name)])
        }
        var parser = TerminalInput()
        XCTAssertEqual(parser.feed(Array("OA".utf8)), [.text("O"), .text("A")])
        XCTAssertEqual(parser.feed(Array("\u{1b}OP".utf8)), [.key("escape"), .text("O"), .text("P")])
    }
}
