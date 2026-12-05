import XCTest
@testable import NoBorder

/// The log is kept so an issue can be looked into later (decision 2026-12-05): a new file each day
/// and past `LogFile.limit`, the finished one named by its start, gzip-compressed, and deleted
/// after `LogFile.retention`. Before this the log grew unbounded (5.7 MB in seven weeks).
final class LogFileTests: XCTestCase {
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("test.log") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: dir)
    }

    private func text(_ file: URL) throws -> String { try String(contentsOf: file, encoding: .utf8) }

    private func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    }

    /// What `zcat` would print.
    private func unzipped(_ file: URL) throws -> String {
        let gzip = Process()
        gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gzip.arguments = ["-dc", file.path]
        let pipe = Pipe()
        gzip.standardOutput = pipe
        try gzip.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        gzip.waitUntilExit()
        XCTAssertEqual(gzip.terminationStatus, 0)
        return String(decoding: data, as: UTF8.self)
    }

    private func date(_ day: Int, _ hour: Int, _ minute: Int, _ second: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: day,
                                                   hour: hour, minute: minute, second: second))!
    }

    private func age(_ name: String, days: Double) throws {
        let file = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: file.path, contents: Data("x".utf8))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-days * 86_400)],
                                              ofItemAtPath: file.path)
    }

    func testALineIsTimestampedToTheMillisecondAndAppended() throws {
        try "old\n".write(to: url, atomically: true, encoding: .utf8)
        let log = try XCTUnwrap(LogFile(url: url))
        XCTAssertTrue(log.write("new"))
        log.settle()
        let lines = try text(url).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "old")
        XCTAssertNotNil(lines.last?.range(of: #"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d{3} new$"#,
                                          options: .regularExpression), "\(lines)")
        XCTAssertEqual(try names(), ["test.log"], "nothing finished, nothing moved")
    }

    func testAFullLogAtLaunchIsKeptCompressed() throws {
        let full = String(repeating: "x", count: Int(LogFile.limit))
        try full.write(to: url, atomically: true, encoding: .utf8)
        let log = try XCTUnwrap(LogFile(url: url))
        XCTAssertTrue(log.write("first"))
        log.settle()
        let kept = try names().filter { $0 != "test.log" }
        XCTAssertEqual(kept.count, 1)
        let archive = try XCTUnwrap(kept.first)
        XCTAssertTrue(archive.hasPrefix("test.") && archive.hasSuffix(".log.gz"), archive)
        XCTAssertEqual(try unzipped(dir.appendingPathComponent(archive)), full)
        XCTAssertTrue(try text(url).hasSuffix(" first\n"))
        XCTAssertEqual(try text(url).filter { $0 == "\n" }.count, 1, "the new file holds one line")
    }

    func testTheLineAfterTheLogFillsStartsANewFile() throws {
        let log = try XCTUnwrap(LogFile(url: url))
        let big = String(repeating: "y", count: Int(LogFile.limit))
        XCTAssertTrue(log.write(big))
        XCTAssertTrue(log.write("after"))
        log.settle()
        let archive = try XCTUnwrap(try names().first { $0.hasSuffix(".log.gz") })
        XCTAssertTrue(try unzipped(dir.appendingPathComponent(archive)).hasSuffix(" \(big)\n"))
        XCTAssertTrue(try text(url).hasSuffix(" after\n"))
        XCTAssertFalse(try text(url).contains(big))
    }

    func testANewDayStartsANewFileNamedByWhenTheLastOneStarted() throws {
        var now = date(4, 23, 59, 58)
        let log = try XCTUnwrap(LogFile(url: url, now: { now }))
        XCTAssertTrue(log.write("late"))
        now = date(5, 0, 0, 1)
        XCTAssertTrue(log.write("early"))
        log.settle()
        XCTAssertEqual(try names(), ["test.2026-12-04-235958.log.gz", "test.log"])
        XCTAssertTrue(try unzipped(dir.appendingPathComponent("test.2026-12-04-235958.log.gz"))
            .hasSuffix(" late\n"))
        XCTAssertTrue(try text(url).hasPrefix("2026-12-05 00:00:01.000 early"))
    }

    func testFinishedLogsPastRetentionAreDeletedAndTheRestKept() throws {
        try age("test.2026-10-01-000000.log.gz", days: 31)
        try age("test.2026-11-10-000000.log.gz", days: 29)
        try age("other.2026-10-01-000000.log.gz", days: 31)   // not ours
        let log = try XCTUnwrap(LogFile(url: url))
        log.settle()
        XCTAssertEqual(try names(), ["other.2026-10-01-000000.log.gz", "test.2026-11-10-000000.log.gz", "test.log"])
    }

    func testAQuitMidCompressionIsFinishedAtTheNextLaunch() throws {
        try "line\n".write(to: dir.appendingPathComponent("test.2026-12-01-000000.log"), atomically: true, encoding: .utf8)
        try "half".write(to: dir.appendingPathComponent("test.2026-12-02-000000.log.gz-partial"),
                         atomically: true, encoding: .utf8)
        let log = try XCTUnwrap(LogFile(url: url))
        log.settle()
        XCTAssertEqual(try names(), ["test.2026-12-01-000000.log.gz", "test.log"])
        XCTAssertEqual(try unzipped(dir.appendingPathComponent("test.2026-12-01-000000.log.gz")), "line\n")
    }

    func testLinesFromManyThreadsAreEachWrittenWhole() throws {
        let log = try XCTUnwrap(LogFile(url: url))
        DispatchQueue.concurrentPerform(iterations: 200) { XCTAssertTrue(log.write("line \($0)")) }
        let lines = try text(url).split(separator: "\n")
        XCTAssertEqual(lines.count, 200)
        XCTAssertEqual(Set(lines.map { $0.split(separator: " ").last! }).count, 200)
    }
}
