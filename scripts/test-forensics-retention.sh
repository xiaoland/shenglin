#!/bin/sh
set -eu

repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/stubs.swift" <<'SWIFT'
import CoreAudio
import Foundation

// Reject one deletion while still exercising real filesystem operations for the rest.
func unlinkat(_ fd: Int32, _ name: String, _ flags: Int32) -> Int32 {
    if name == "1-0-events.jsonl" { errno = EPERM; return -1 }
    return Darwin.unlinkat(fd, name, flags)
}
enum MacPreferences {
    static let defaults = UserDefaults(suiteName: "Shenglin.ForensicsRetentionTest.\(UUID())")!
}
struct DedicatedMicrophone: Equatable {
    let selector: String
    let uid: String
    let sourceUID: String?
    let outputSampleRate: Int
    let outputChannels: Int
}
struct CaptureDiagnostics {
    let sourceSampleRate: Double?
    let sourceChannels: Int?
    let directFormat: Bool
    let tappedFrames: Int64
    let busyDroppedFrames: Int64
    let conversionDroppedFrames: Int64
    let pushFailedFrames: Int64
    let pushedFrames: Int64
}
SWIFT
cat > "$work/main.swift" <<'SWIFT'
import Foundation

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let rolling = root.appendingPathComponent("test/rolling", isDirectory: true)
try FileManager.default.createDirectory(at: rolling, withIntermediateDirectories: true)
let recorder = AudioForensics.shared
func manifest(in rolling: URL) throws {
    let data = Data(#"{"version":1,"encoding":"interleaved Float32 little-endian","selector":"test"}"#.utf8)
    try data.write(to: rolling.deletingLastPathComponent().appendingPathComponent("manifest.json"))
}
func until(_ message: String, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(12)
    while Date() < deadline {
        recorder.poll([], ids: [:])
        if condition() { return }
        Thread.sleep(forTimeInterval: 0.05)
    }
    preconditionFailure(message)
}
func external(_ program: String, _ arguments: [String]) throws {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: program)
    child.arguments = arguments
    try child.run()
    child.waitUntilExit()
    precondition(child.terminationStatus == 0)
}
try manifest(in: rolling)
recorder.setLocation(root)
_ = recorder.location
let personal = root.appendingPathComponent("personal.json")
try Data("personal".utf8).write(to: personal)
let foreignFolder = root.appendingPathComponent("other/rolling", isDirectory: true)
try FileManager.default.createDirectory(at: foreignFolder, withIntermediateDirectories: true)
let foreignSegment = foreignFolder.appendingPathComponent("0-0-upstream.bin")
try Data([1]).write(to: foreignSegment)
let linkedSegment = rolling.appendingPathComponent("0-0-upstream.bin")
try FileManager.default.createSymbolicLink(at: linkedSegment, withDestinationURL: personal)
let directoryNamedBin = rolling.appendingPathComponent("0-1-upstream.bin", isDirectory: true)
try FileManager.default.createDirectory(at: directoryNamedBin, withIntermediateDirectories: true)
let privateNote = rolling.appendingPathComponent("notes.json")
try Data("secret".utf8).write(to: privateNote)
recorder.setLimitGB(1)
let now = Int(Date().timeIntervalSince1970 / 60)
func segment(_ minute: Int, _ bytes: UInt64, stream: String = "upstream.bin") throws -> URL {
    let url = rolling.appendingPathComponent("\(minute)-0-\(stream)")
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let file = try FileHandle(forWritingTo: url)
    try file.truncate(atOffset: bytes)
    try file.close()
    return url
}
let old = try segment(now - 20_000, 100)
precondition(FileManager.default.fileExists(atPath: old.path), "age alone must not delete evidence")
let archiveURL = root.appendingPathComponent("export.zip")
func exportContents() throws -> String {
    var exportError: Error?
    recorder.export(to: archiveURL) { exportError = $0 }
    _ = recorder.location
    if let exportError { throw exportError }
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    task.arguments = ["-tf", archiveURL.path]
    let pipe = Pipe()
    task.standardOutput = pipe
    try task.run()
    let result = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    precondition(task.terminationStatus == 0)
    return String(decoding: result, as: UTF8.self)
}
let entries = try exportContents()
precondition(entries.contains("test/manifest.json") && entries.contains(old.lastPathComponent))
for foreign in ["personal.json", "notes.json", "other/", "0-0-upstream.bin", "0-1-upstream.bin", "export.zip"] {
    precondition(!entries.contains("/" + foreign))
}
precondition(try! exportContents() == entries, "re-export must replace an existing archive")
// Legacy shard indices remain part of the export contract.
let shard = rolling.appendingPathComponent("\(now - 30)-12-events.jsonl")
try Data([10]).write(to: shard)
precondition(try! exportContents().contains(shard.lastPathComponent))
let overflow = try segment(Int.max - 1, 1)
precondition(try! !exportContents().contains(overflow.lastPathComponent), "unrepresentable timestamps are not recordings")
try FileManager.default.removeItem(at: overflow)
let newer = try segment(now - 10, 700_000_000)
let pastEvents = try segment(now - 9, 350_000_000, stream: "events.jsonl")
let newest = try segment(now - 5, 700_000_000)
let keptEvents = try segment(now - 6, 1, stream: "events.jsonl")
let unrelated = root.appendingPathComponent("unrelated.bin")
FileManager.default.createFile(atPath: unrelated.path, contents: Data([1]))
let sparse = try FileHandle(forWritingTo: unrelated)
try sparse.truncate(atOffset: 2_000_000_000)
try sparse.close()
until("cap must prune the oldest eligible evidence") {
    !FileManager.default.fileExists(atPath: old.path) && !FileManager.default.fileExists(atPath: newer.path)
        && !FileManager.default.fileExists(atPath: pastEvents.path)
        && !FileManager.default.fileExists(atPath: shard.path)
}
for preserved in [unrelated, personal, foreignSegment, privateNote, linkedSegment, directoryNamedBin, keptEvents] {
    precondition(FileManager.default.fileExists(atPath: preserved.path), "retention removed unrelated data")
}
precondition(FileManager.default.fileExists(atPath: newest.path), "newest evidence must survive cap pruning")
precondition(abs(recorder.status(for: "test").coverageSeconds - (Int(Date().timeIntervalSince1970) - (now - 5) * 60)) <= 1,
             "coverage must start at the oldest surviving audio minute")
try external("/usr/bin/touch", ["-t", "200001010000", newest.path])
until("external changes must refresh coverage") {
    recorder.status(for: "test").coverageSeconds == 0
}
func newestRecording() throws -> URL {
    try FileManager.default.contentsOfDirectory(at: rolling, includingPropertiesForKeys: [.isRegularFileKey])
        .filter { $0.pathExtension == "bin" && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        .max { $0.lastPathComponent < $1.lastPathComponent }!
}
recorder.recordSource("test", sampleRate: 48_000, channels: 1, hostTime: 1, sampleTime: 0, pcm: Data(count: 4))
_ = recorder.location
precondition(abs(recorder.status(for: "test").coverageSeconds - (Int(Date().timeIntervalSince1970) - (now - 5) * 60)) <= 1,
             "successful audio writes must immediately restore coverage")
let firstBlock = try Data(contentsOf: newestRecording())
var expected = Data()
func append<T>(_ value: T) { withUnsafeBytes(of: value) { expected.append(contentsOf: $0) } }
append(UInt32(0x4e415452)); append(UInt32(1)); append(UInt64(0)); append(UInt32(1)); append(UInt32(0))
append(UInt64(0)); append(UInt64(1)); append(Int64(0)); append(UInt32(0)); append(UInt32(0))
append(UInt32(48_000)); append(UInt32(1)); append(UInt32(1)); append(UInt32(0)); append(Float(0))
precondition(firstBlock == expected, "upstream must retain the driver trace layout and PCM bytes")
let firstRecordedMinute = Int(try newestRecording().lastPathComponent.split(separator: "-")[0])!
Thread.sleep(forTimeInterval: 5.1)
precondition(recorder.status(for: "test").coverageSeconds == 0,
             "cached coverage must expire when recording pauses")
recorder.recordSource("test", sampleRate: 48_000, channels: 1, hostTime: 2, sampleTime: 1, pcm: Data(count: 4))
_ = recorder.location
try external("/bin/rm", [newest.path])
until("retention reconciliation must forget externally deleted audio") {
    abs(recorder.status(for: "test").coverageSeconds - (Int(Date().timeIntervalSince1970) - firstRecordedMinute * 60)) <= 1
}
recorder.recordSource("test", sampleRate: 48_000, channels: 1, hostTime: 3, sampleTime: 2, pcm: Data(count: 4))
_ = recorder.location
let openSegment = try newestRecording()
try external("/bin/rm", [openSegment.path])
until("coverage must forget a deleted segment even when its handle was open") {
    recorder.status(for: "test").coverageSeconds == 0
}
recorder.recordSource("test", sampleRate: 48_000, channels: 1, hostTime: 4, sampleTime: 3, pcm: Data(count: 4))
_ = recorder.location
precondition(try! FileManager.default.contentsOfDirectory(at: rolling, includingPropertiesForKeys: [.isRegularFileKey])
    .contains { $0.pathExtension == "bin" && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }, "the next write must be visible on disk")
let eventBucket = Int(Date().timeIntervalSince1970 / 60)
recorder.mark("test")
let device = DedicatedMicrophone(selector: "test", uid: "test", sourceUID: nil,
                                 outputSampleRate: 48_000, outputChannels: 1)
recorder.performance([device], capture: CaptureDiagnostics(sourceSampleRate: 48_000,
    sourceChannels: 1, directFormat: true, tappedFrames: 123, busyDroppedFrames: 0,
    conversionDroppedFrames: 0, pushFailedFrames: 0, pushedFrames: 123))
recorder.event("test", "large-event", ["payload": String(repeating: "x", count: 1_100_000)])
recorder.event("test", "after-large-event")
_ = recorder.location
let events = rolling.appendingPathComponent("\(eventBucket)-0-events.jsonl")
let content = try String(contentsOf: events, encoding: .utf8)
precondition(content.contains("incident-marked"), "manual mark must be recorded")
precondition(content.contains("capture-performance") && content.contains("\"tappedFrames\":123"),
             "capture counters must be retained as events")
precondition(content.contains("large-event") && content.contains("after-large-event"),
             "event history must not rotate at 1 MB")
precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("test/incidents").path),
             "mark must not duplicate retained audio")
let selected = root.appendingPathComponent("selected", isDirectory: true)
let disconnected = root.appendingPathComponent("disconnected", isDirectory: true)
let alias = root.appendingPathComponent("selected-link", isDirectory: true)
try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: selected)
recorder.setLocation(alias)
precondition(recorder.location == selected, "storage selection must resolve symlinks")
try FileManager.default.moveItem(at: selected, to: disconnected)
recorder.setLocation(alias)
_ = recorder.location
recorder.event("test", "after-disconnect")
recorder.recordSource("test", sampleRate: 48_000, channels: 1, hostTime: 3, sampleTime: 2, pcm: Data(count: 4))
_ = recorder.location
precondition(!FileManager.default.fileExists(atPath: selected.path),
             "disconnected storage must not be recreated on another volume")
precondition(recorder.status(for: "test").writeErrors > 0,
             "disconnected storage must raise a visible write error")
precondition(recorder.status(for: "test").coverageSeconds == 0,
             "failed audio writes must not create coverage")
var exportError: Error?
recorder.export(to: root.appendingPathComponent("unexpected.zip")) { exportError = $0 }
_ = recorder.location
precondition(exportError != nil, "disconnected storage must not export a substitute directory")
try FileManager.default.moveItem(at: disconnected, to: selected)
recorder.setLocation(selected)
let reselectedBucket = Int(Date().timeIntervalSince1970 / 60)
recorder.event("test", "after-reselect")
_ = recorder.location
precondition(FileManager.default.fileExists(atPath: selected.appendingPathComponent("test/rolling/\(reselectedBucket)-0-events.jsonl").path),
             "reselected storage must resume recording")
precondition(recorder.status(for: "test").warning == nil,
             "a successful reselect must clear the active storage warning")
// Use an isolated archive to compare the old directory-based status algorithm
// with repeated reads of the production cache, without touching user evidence.
let archive = root.appendingPathComponent("status-benchmark", isDirectory: true)
let archiveRolling = archive.appendingPathComponent("test/rolling", isDirectory: true)
try FileManager.default.createDirectory(at: archiveRolling, withIntermediateDirectories: true)
for index in 0..<10_000 {
    try Data([0]).write(to: archiveRolling.appendingPathComponent("\(now - index)-0-upstream.bin"))
}
try FileManager.default.setAttributes([.modificationDate: Date()],
    ofItemAtPath: archiveRolling.appendingPathComponent("\(now)-0-upstream.bin").path)
try manifest(in: archiveRolling)
recorder.setLocation(archive)
_ = recorder.location
let coldStart = DispatchTime.now().uptimeNanoseconds
until("initial inventory must discover existing audio") {
    recorder.status(for: "test").coverageSeconds >= 9_999 * 60
}
let coldMS = Double(DispatchTime.now().uptimeNanoseconds - coldStart) / 1_000_000
func measure(_ iterations: Int, _ body: () throws -> Void) rethrows -> Double {
    let start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<iterations { try body() }
    return Double(DispatchTime.now().uptimeNanoseconds - start) / Double(iterations) / 1_000_000
}
let iterations = 20
let scanMS = try measure(iterations) {
    let files = try FileManager.default.contentsOfDirectory(at: archiveRolling,
        includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles)
        .filter { $0.pathExtension == "bin" }
    _ = files.compactMap { Int($0.lastPathComponent.split(separator: "-").first ?? "") }.min()
    _ = files.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }.max()
}
let cachedMS = measure(iterations) { _ = recorder.status(for: "test") }
print(String(format: "forensics status (10000 files; %d reads each): old scan %.3f ms/read; warm cached %.3f ms/read; cold discovery %.3f ms", iterations, scanMS, cachedMS, coldMS))
let limitTest = root.appendingPathComponent("limit", isDirectory: true)
let closed = limitTest.appendingPathComponent("test/rolling", isDirectory: true)
try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: true)
try manifest(in: closed)
let bucket = Int(Date().timeIntervalSince1970 / 60)
let denied = closed.appendingPathComponent("1-0-events.jsonl")
try Data([0]).write(to: denied)
for n in 0..<300 {
    try Data().write(to: closed.appendingPathComponent("\(bucket - 1)-\(n)-events.jsonl"))
}
let active = closed.appendingPathComponent("\(bucket)-0-upstream.bin")
try Data().write(to: active)
let live = try FileHandle(forWritingTo: active)
try live.truncate(atOffset: 1_100_000_000)
try live.close()
recorder.setLocation(limitTest)
until("a failed deletion must not block later batches, including zero-byte files, or drop the active file") {
    (try? FileManager.default.contentsOfDirectory(atPath: closed.path).sorted()) == [denied.lastPathComponent, active.lastPathComponent]
}
let empty = root.appendingPathComponent("empty", isDirectory: true)
try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
recorder.setLocation(empty)
_ = recorder.location
precondition(recorder.status(for: "test").coverageSeconds == 0,
             "directory changes must not retain coverage from the previous archive")
print("forensics retention: passed")
SWIFT
swiftc "$repo/Shared/Localization.swift" "$repo/Mac/AudioForensics.swift" "$work/stubs.swift" "$work/main.swift" -o "$work/test-forensics"
"$work/test-forensics" "$work/evidence"
