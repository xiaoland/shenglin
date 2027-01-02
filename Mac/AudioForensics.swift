import AudioToolbox
import CoreAudio
import CoreServices
import Darwin
import Foundation
#if canImport(ShenglinCore)
import ShenglinCore
#endif

struct ForensicStatus: Codable, Equatable {
    let coverageSeconds: Int
    let droppedSourceBlocks: Int64
    let droppedDriverBlocks: UInt64
    let writeErrors: Int
    let warning: String?
}

/// Local recordings of the samples sent to HAL and returned to clients.
final class AudioForensics {
    static let shared = AudioForensics()
    private let queue = DispatchQueue(label: "Shenglin.AudioForensics", qos: .utility)
    private let inventoryQueue = DispatchQueue(label: "Shenglin.ForensicInventory", qos: .utility)
    private let sourceSlots = DispatchSemaphore(value: 64)
    private let pollSlot = DispatchSemaphore(value: 1)
    private let dropLock = NSLock()
    private var pendingSourceDrops = [String: Int64]()
    private var directory: URL
    private var storageVolumeID: String?
    private var handles = [Recording: FileHandle]()
    private var openMinute: Int?
    private var known = [String: DedicatedMicrophone]()
    private var lostSource = [String: Int64]()
    private var lostDriver = [String: UInt64]()
    private var writeErrors = [String: Int]()
    private var warnings = [String: String]()
    private var writeWarnings = [String: String]()
    private var previousMetrics = [String: [UInt64]]()
    private var previousClients = [String: [UInt64: [UInt64]]]()
    private typealias Coverage = [String: (firstBucket: Int, latestWrite: Date)]
    private var coverage = Coverage()
    private struct Entry {
        let bytes: Int64
        let modified: Date
    }
    private enum Stream: String {
        case upstream = "upstream.bin", output = "hal-output.bin", events = "events.jsonl"
    }
    private struct Recording: Hashable {
        let folder: String
        let minute: Int?  // Only manifests are outside the rolling history.
        let name: String
        var path: String { minute == nil ? "\(folder)/manifest.json" : "\(folder)/rolling/\(name)" }
        static func event(folder: String, minute: Int) -> Self {
            Self(folder: folder, minute: minute, name: "\(minute)-0-events.jsonl")
        }
        var eventSlot: Int? {
            guard let minute, name == Self.event(folder: folder, minute: minute).name else { return nil }
            return minute % 60
        }
        var audio: Bool { name.hasSuffix(".bin") }
        var hour: Int? { minute.map { $0 / 60 } }
    }

    // The scanner hands ownership to the recording queue. Group minutes by hour to avoid
    // a separate dictionary for every file in a long, mostly idle recording history.
    private final class Inventory {
        private var sizes = [Int?: [Recording: Int64]]()
        // Idle history is one event log per minute per device. Store just its byte
        // count, reconstructing the canonical name only when pruning. -1 means absent.
        private var events = [Int: [String: [Int64]]]()
        private var hours = IndexSet()
        private var audio = [Recording: Date]()
        private(set) var bytes: Int64 = 0

        init(scanning directory: URL) throws {
            try AudioForensics.scan(in: directory) { update($0, $1) }
        }

        var coverage: Coverage {
            var result = Coverage()
            for (file, modified) in audio {
                guard let minute = file.minute else { continue }
                let previous = result[file.folder]
                result[file.folder] = (min(previous?.firstBucket ?? minute, minute),
                    max(previous?.latestWrite ?? modified, modified))
            }
            return result
        }

        func size(_ file: Recording) -> Int64? {
            if let hour = file.hour, let slot = file.eventSlot {
                guard let size = events[hour]?[file.folder]?[slot], size >= 0 else { return nil }
                return size
            }
            return sizes[file.hour]?[file]
        }

        func update(_ file: Recording, _ entry: Entry?) {
            let previous = size(file)
            bytes += (entry?.bytes ?? 0) - (previous ?? 0)
            if let hour = file.hour, let slot = file.eventSlot {
                events[hour, default: [:]][file.folder, default: Array(repeating: -1, count: 60)][slot] = entry?.bytes ?? -1
                if entry == nil, events[hour]?[file.folder]?.allSatisfy({ $0 < 0 }) == true {
                    events[hour]?[file.folder] = nil
                    if events[hour]?.isEmpty == true { events[hour] = nil }
                }
            } else {
                sizes[file.hour, default: [:]][file] = entry?.bytes
            }
            guard let hour = file.hour else { return }
            if file.audio { audio[file] = entry.flatMap { $0.bytes > 0 ? $0.modified : nil } }
            if events[hour] == nil && sizes[hour]?.isEmpty != false {
                sizes[hour] = nil
                hours.remove(hour)
            } else if previous == nil {
                hours.insert(hour)
            }
        }

        func oldest(before now: Int, limit: Int) -> [Recording] {
            var batch = [Recording]()
            for hour in hours {
                guard hour <= now / 60 else { break }
                var files = Array((sizes[hour] ?? [:]).keys)
                for (folder, slots) in events[hour] ?? [:] {
                    for slot in slots.indices where slots[slot] >= 0 {
                        files.append(.event(folder: folder, minute: hour * 60 + slot))
                    }
                }
                let closed = files.filter { ($0.minute ?? now) < now }.sorted {
                    $0.minute == $1.minute ? $0.path < $1.path : ($0.minute ?? now) < ($1.minute ?? now)
                }
                batch.append(contentsOf: closed.prefix(limit - batch.count))
                if batch.count == limit { break }
            }
            return batch
        }
    }
    private var inventory: Inventory?
    private var inventoryGeneration = 0
    private var writesDuringScan: Set<Recording>?
    private var needsScan = true
    private var lastScan = Date.distantPast
    private var lastPrune = Date.distantPast
    private var lastLimitGB: Int?
    private var directoryEvents: FSEventStreamRef?
    private var lastPerformance = [String: Date]()
    private var lastDriverPerformance = [String: Date]()

    private init() {
        let fallback = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Shenglin/Diagnostics", isDirectory: true)
        let configured = MacPreferences.defaults.string(forKey: "diagnosticsDirectory")
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        if configured == nil { try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true) }
        directory = (configured ?? fallback).resolvingSymlinksInPath()
        if let saved = MacPreferences.defaults.string(forKey: "diagnosticsVolumeUUID") {
            storageVolumeID = saved.isEmpty ? nil : saved
        } else {
            storageVolumeID = Self.volumeID(at: directory)
            if configured != nil {
                MacPreferences.defaults.set(storageVolumeID ?? "", forKey: "diagnosticsVolumeUUID")
            }
        }
    }

    var location: URL { queue.sync { directory } }
    var limitGB: Int { max(1, MacPreferences.defaults.integer(forKey: "diagnosticsLimitGB") == 0
        ? 40 : MacPreferences.defaults.integer(forKey: "diagnosticsLimitGB")) }

    func setLocation(_ url: URL) {
        let resolved = url.resolvingSymlinksInPath()
        MacPreferences.defaults.set(resolved.path, forKey: "diagnosticsDirectory")
        let volumeID = Self.volumeID(at: resolved)
        MacPreferences.defaults.set(volumeID ?? "", forKey: "diagnosticsVolumeUUID")
        queue.async { self.useLocation(resolved, volumeID: volumeID) }
    }

    private func useLocation(_ url: URL, volumeID: String?) {
        closeHandles()
        stopWatching()
        directory = url
        storageVolumeID = volumeID
        previousMetrics.removeAll()
        previousClients.removeAll()
        lastPerformance.removeAll()
        lastDriverPerformance.removeAll()
        coverage.removeAll()
        inventory = nil
        inventoryGeneration += 1
        writesDuringScan = nil
        needsScan = true
        lastScan = .distantPast
        lastPrune = .distantPast
        if volumeID != nil {
            writeWarnings.removeAll()
        }
        for device in known.values { writeManifest(device) }
    }

    func setLimitGB(_ value: Int) {
        MacPreferences.defaults.set(max(1, value), forKey: "diagnosticsLimitGB")
    }

    func status(for selector: String) -> ForensicStatus {
        queue.sync {
            let now = Date()
            let retained = coverage[deviceDirectory(selector).lastPathComponent]
            let seconds = retained.map { now.timeIntervalSince($0.latestWrite) < 5
                ? max(0, Int(now.timeIntervalSince1970) - $0.firstBucket * 60) : 0 } ?? 0
            dropLock.lock()
            let pending = pendingSourceDrops[selector] ?? 0
            dropLock.unlock()
            return ForensicStatus(coverageSeconds: seconds,
                droppedSourceBlocks: (lostSource[selector] ?? 0) + pending,
                droppedDriverBlocks: lostDriver[selector] ?? 0,
                writeErrors: writeErrors[selector] ?? 0,
                warning: writeWarnings[selector] ?? warnings[selector])
        }
    }

    func recordSource(_ selector: String, sampleRate: Int, channels: Int,
                      hostTime: UInt64, sampleTime: Int64, pcm: Data) {
        guard sourceSlots.wait(timeout: .now()) == .success else {
            dropLock.lock()
            pendingSourceDrops[selector, default: 0] += 1
            dropLock.unlock()
            return
        }
        queue.async {
            defer { self.sourceSlots.signal() }
            self.dropLock.lock()
            let dropped = self.pendingSourceDrops.removeValue(forKey: selector) ?? 0
            self.dropLock.unlock()
            if dropped > 0 {
                self.lostSource[selector, default: 0] += dropped
                self.warnings[selector] = L("Dropped audio in the source history queue")
                self.writeEvent(selector, "source-trace-drop", ["blocks": dropped])
            }
            // TraceBatchHeader followed by one TraceBlockHeader (Driver.cpp). Unused fields are zero.
            var batch = Data(count: 24 + 48)
            batch.withUnsafeMutableBytes { bytes in
                bytes.storeBytes(of: UInt32(0x4e415452), toByteOffset: 0, as: UInt32.self)
                bytes.storeBytes(of: UInt32(1), toByteOffset: 4, as: UInt32.self)
                bytes.storeBytes(of: UInt32(1), toByteOffset: 16, as: UInt32.self)
                bytes.storeBytes(of: hostTime, toByteOffset: 32, as: UInt64.self)
                bytes.storeBytes(of: sampleTime, toByteOffset: 40, as: Int64.self)
                bytes.storeBytes(of: UInt32(sampleRate), toByteOffset: 56, as: UInt32.self)
                bytes.storeBytes(of: UInt32(channels), toByteOffset: 60, as: UInt32.self)
                bytes.storeBytes(of: UInt32(pcm.count / MemoryLayout<Float>.size / channels), toByteOffset: 64, as: UInt32.self)
            }
            batch.append(pcm)
            self.write(batch, selector: selector, stream: .upstream)
        }
    }

    func poll(_ devices: [DedicatedMicrophone], ids: [String: AudioObjectID]) {
        guard pollSlot.wait(timeout: .now()) == .success else { return }
        queue.async {
            defer { self.pollSlot.signal() }
            let defaults = MacPreferences.defaults
            if let path = defaults.string(forKey: "diagnosticsDirectory") {
                let volumeID = defaults.string(forKey: "diagnosticsVolumeUUID").flatMap { $0.isEmpty ? nil : $0 }
                if path != self.directory.path || volumeID != self.storageVolumeID {
                    self.useLocation(URL(fileURLWithPath: path, isDirectory: true), volumeID: volumeID)
                }
            }
            self.observeConfiguration(devices)
            for device in devices {
                guard let id = ids[device.selector] else { continue }
                self.drain(id, device: device)
            }
            self.maintainInventory()
        }
    }

    func performance(_ devices: [DedicatedMicrophone], capture: CaptureDiagnostics) {
        queue.async {
            for device in devices {
                guard Date().timeIntervalSince(self.lastPerformance[device.selector] ?? .distantPast) >= 5 else { continue }
                self.lastPerformance[device.selector] = Date()
                self.writeEvent(device.selector, "capture-performance", [
                    "sourceSampleRate": capture.sourceSampleRate ?? 0,
                    "sourceChannels": capture.sourceChannels ?? 0,
                    "directFormat": capture.directFormat,
                    "tappedFrames": capture.tappedFrames,
                    "busyDroppedFrames": capture.busyDroppedFrames,
                    "conversionDroppedFrames": capture.conversionDroppedFrames,
                    "pushFailedFrames": capture.pushFailedFrames,
                    "pushedFrames": capture.pushedFrames])
            }
        }
    }

    func event(_ selector: String, _ kind: String, _ details: [String: Any] = [:]) {
        queue.async { self.writeEvent(selector, kind, details) }
    }

    func mark(_ selector: String) { event(selector, "incident-marked") }

    func export(to destination: URL, completion: @escaping (Error?) -> Void) {
        queue.async {
            self.closeHandles()
            let manager = FileManager.default
            do {
                try self.requireStorage()
                var files = [String]()
                try Self.scan(in: self.directory) { file, _ in files.append(file.path) }
                guard !files.isEmpty else {
                    throw NSError(domain: "Shenglin", code: 7,
                        userInfo: [NSLocalizedDescriptionKey: L("No Shenglin recordings to export in this folder")])
                }
                let work = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                    appropriateFor: destination, create: true)
                defer { try? manager.removeItem(at: work) }
                let archive = work.appendingPathComponent("evidence.zip")
                let list = work.appendingPathComponent("files")
                let parent = self.directory.deletingLastPathComponent()
                let prefix = self.directory.path == "/" ? "./" : "./\(self.directory.lastPathComponent)/"
                var names = Data()
                for relativePath in files.sorted() {
                    names.append(contentsOf: (prefix + relativePath).utf8)
                    names.append(0)
                }
                try names.write(to: list)
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                process.currentDirectoryURL = parent
                process.arguments = ["--format", "zip", "-cf", archive.path, "--no-recursion", "--null", "-T", list.path]
                try process.run()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    throw NSError(domain: "Shenglin", code: Int(process.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: L("Could not compress diagnostics")])
                }
                if manager.fileExists(atPath: destination.path) {
                    _ = try manager.replaceItemAt(destination, withItemAt: archive)
                } else {
                    try manager.moveItem(at: archive, to: destination)
                }
                completion(nil)
            } catch { completion(error) }
        }
    }

    private func observeConfiguration(_ devices: [DedicatedMicrophone]) {
        let current = Dictionary(uniqueKeysWithValues: devices.map { ($0.selector, $0) })
        for (selector, old) in known where current[selector] == nil {
            writeEvent(selector, "device-removed", ["sourceUID": old.sourceUID ?? "system-default"])
        }
        for (selector, device) in current {
            if known[selector] != device {
                writeEvent(selector, known[selector] == nil ? "device-created" : "device-changed",
                    ["sourceUID": device.sourceUID ?? "system-default", "sampleRate": device.outputSampleRate,
                     "channels": device.outputChannels])
                writeManifest(device)
            }
        }
        known = current
    }

    private func drain(_ id: AudioObjectID, device: DedicatedMicrophone) {
        let snapshot = Date().timeIntervalSince(lastDriverPerformance[device.selector] ?? .distantPast) >= 5
        func read(_ selector: AudioObjectPropertySelector) -> Data? {
            var address = AudioObjectPropertyAddress(mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var value: Unmanaged<CFData>?
            var size = UInt32(MemoryLayout.size(ofValue: value))
            guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
            return value?.takeRetainedValue() as Data?
        }
        guard let data = read(0x4e414d41), data.count >= 24 else { // NAMA
            warnings[device.selector] = L("Could not read driver audio history")
            return
        }
        let magic = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        guard magic == 0x4e415452 else {
            warnings[device.selector] = L("Incompatible driver audio history format")
            return
        }
        let lost = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self) }
        let blocks = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self) }
        if lost > 0 {
            lostDriver[device.selector, default: 0] += lost
            warnings[device.selector] = L("Driver history blocks overwritten: %@", lostDriver[device.selector] ?? 0)
            writeEvent(device.selector, "driver-trace-overrun", ["blocks": lost])
        }
        let expected = data.withUnsafeBytes { bytes -> Int? in
            var offset = 24
            for _ in 0..<blocks {
                guard offset + 48 <= bytes.count else { return nil }
                let channels = Int(bytes.loadUnaligned(fromByteOffset: offset + 36, as: UInt32.self))
                let frames = Int(bytes.loadUnaligned(fromByteOffset: offset + 40, as: UInt32.self))
                guard (1...2).contains(channels), (1...2048).contains(frames) else { return nil }
                offset += 48 + frames * channels * MemoryLayout<Float>.size
            }
            return offset
        }
        if expected == data.count {
            if blocks > 0 { write(data, selector: device.selector, stream: .output) }
        } else {
            warnings[device.selector] = L("Incomplete driver history")
            writeEvent(device.selector, "driver-trace-invalid", [:])
        }
        if let metrics = read(0x4e414d54), metrics.count >= 40 { // NAMT
            let numbers = metrics.withUnsafeBytes { bytes in
                (0..<5).map { bytes.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self) }
            }
            func report(_ kind: String, _ counts: [UInt64]) {
                writeEvent(device.selector, kind, ["staleFrames": counts[0], "primingFrames": counts[1],
                    "aheadFrames": counts[2], "maxGapFrames": numbers[3], "realignments": counts[4]])
            }
            if let old = previousMetrics.updateValue(numbers, forKey: device.selector) {
                let delta = zip(numbers, old).map { $0.0 >= $0.1 ? $0.0 - $0.1 : 0 }
                if [0, 1, 2, 4].contains(where: { delta[$0] > 0 }) { report("driver-gap", delta) }
            }
            if snapshot { report("driver-performance", numbers) }
        }
        if let clients = read(0x4e414d43), clients.count % 56 == 0 { // NAMC
            var current = [UInt64: [UInt64]]()
            var snapshotClients = [[String: Any]]()
            for offset in stride(from: 0, to: clients.count, by: 56) {
                let fields = clients.withUnsafeBytes { bytes in
                    (0..<7).map { bytes.loadUnaligned(fromByteOffset: offset + $0 * 8, as: UInt64.self) }
                }
                let key = fields[0]
                guard key != 0 else { continue }
                let numbers = Array(fields.dropFirst())
                current[key] = numbers
                if snapshot {
                    snapshotClients.append(["pid": UInt32(truncatingIfNeeded: (key >> 32) &- 1),
                        "clientID": UInt32(truncatingIfNeeded: key),
                        "readFrames": numbers[0], "aheadFrames": numbers[1],
                        "staleFrames": numbers[2], "primingFrames": numbers[3],
                        "blockedFrames": numbers[4], "timestampSkips": numbers[5]])
                }
                if let previous = previousClients[device.selector]?[key] {
                    let delta = zip(numbers, previous).map { $0.0 >= $0.1 ? $0.0 - $0.1 : 0 }
                    if max(delta[4], delta[5]) > 0 {
                        writeEvent(device.selector, "client-read-anomaly", ["pid": UInt32(truncatingIfNeeded: (key >> 32) &- 1),
                            "clientID": UInt32(truncatingIfNeeded: key), "blockedFrames": delta[4],
                            "timestampSkips": delta[5]])
                    }
                }
            }
            previousClients[device.selector] = current
            if snapshot { writeEvent(device.selector, "client-performance", ["clients": snapshotClients]) }
        }
        if snapshot { lastDriverPerformance[device.selector] = Date() }
    }

    private func writeManifest(_ device: DedicatedMicrophone) {
        let folder = deviceDirectory(device.selector)
        do {
            try requireStorage()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var timebase = mach_timebase_info_data_t()
            mach_timebase_info(&timebase)
            let info: [String: Any] = ["version": 1, "selector": device.selector,
                "sourceUID": device.sourceUID ?? "system-default", "sampleRate": device.outputSampleRate,
                "channels": device.outputChannels, "encoding": "interleaved Float32 little-endian",
                "hostTimeClock": "mach_absolute_time", "hostTimeNumer": timebase.numer,
                "hostTimeDenom": timebase.denom,
                "streams": ["upstream": "AVAudioEngine tap after conversion, before HAL push",
                            "hal-output": "bytes returned by OnReadClientInput, with client PID"]]
            let data = try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys])
            let manifest = folder.appendingPathComponent("manifest.json")
            try data.write(to: manifest, options: .atomic)
            noteWrite(Recording(folder: folder.lastPathComponent, minute: nil, name: "manifest.json"), size: Int64(data.count))
        } catch { recordError(device.selector, error) }
    }

    private func write(_ data: Data, selector: String, stream: Stream) {
        let minute = Int(Date().timeIntervalSince1970 / 60)
        let file = Recording(folder: deviceDirectory(selector).lastPathComponent, minute: minute,
                             name: "\(minute)-0-\(stream.rawValue)")
        do {
            try requireStorage()
            if minute != openMinute {
                closeHandles()
                openMinute = minute
            }
            let handle: FileHandle
            if let open = handles[file] { handle = open }
            else {
                let url = directory.appendingPathComponent(file.path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK, 0o600)
                guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                handles[file] = handle
            }
            try handle.write(contentsOf: data)
            noteWrite(file, size: Int64(try handle.offset()))
            if file.audio {
                coverage[file.folder] = (min(coverage[file.folder]?.firstBucket ?? minute, minute), Date())
            }
        } catch { recordError(selector, error) }
    }

    private func writeEvent(_ selector: String, _ kind: String, _ details: [String: Any]) {
        do {
            let event: [String: Any] = ["wallTime": ISO8601DateFormatter().string(from: Date()),
                "hostTime": mach_absolute_time(), "kind": kind, "details": details]
            var data = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])
            data.append(0x0a)
            write(data, selector: selector, stream: .events)
        } catch { recordError(selector, error) }
    }

    private func recordError(_ selector: String, _ error: Error) {
        writeErrors[selector, default: 0] += 1
        writeWarnings[selector] = L("Could not write diagnostics: %@", error.localizedDescription)
    }

    private func deviceDirectory(_ selector: String) -> URL {
        directory.appendingPathComponent(selector.replacingOccurrences(of: ":", with: "-"), isDirectory: true)
    }

    private static func volumeID(at url: URL) -> String? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes?[.type] as? FileAttributeType == .typeDirectory else { return nil }
        let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeIdentifierKey, .volumeURLKey])
        if url.path.hasPrefix("/Volumes/"), values?.volume?.path.hasPrefix("/Volumes/") != true { return nil }
        if let uuid = values?.volumeUUIDString { return "uuid:\(uuid)" }
        if let identifier = values?.volumeIdentifier as? Data { return "id:\(identifier.base64EncodedString())" }
        return nil
    }

    private func requireStorage() throws {
        guard let expected = storageVolumeID, Self.volumeID(at: directory) == expected else {
            throw NSError(domain: "Shenglin", code: 6,
                userInfo: [NSLocalizedDescriptionKey: L("Diagnostics disk missing or replaced. Choose the folder again.")])
        }
    }

    private func closeHandles() {
        for handle in handles.values { try? handle.close() }
        handles.removeAll()
    }

    private static func segment(_ name: String, folder: String) -> Recording? {
        let parts = name.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let minute = Int(parts[0]), (0...(Int.max / 60)).contains(minute),
              let index = Int(parts[1]), index >= 0, Stream(rawValue: String(parts[2])) != nil else { return nil }
        return Recording(folder: folder, minute: minute, name: name)
    }

    private static func entry(at url: URL) -> Entry? {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        return Entry(bytes: metadata.st_size, modified: Date(timeIntervalSince1970:
            Double(metadata.st_mtimespec.tv_sec) + Double(metadata.st_mtimespec.tv_nsec) / 1_000_000_000))
    }

    private static func scan(in directory: URL, visit: (Recording, Entry) -> Void) throws {
        let manager = FileManager.default
        let folderKeys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let folders = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(folderKeys),
                                                      options: [.skipsHiddenFiles])
        for folder in folders {
            let properties = try folder.resourceValues(forKeys: folderKeys)
            guard properties.isDirectory == true, properties.isSymbolicLink == false else { continue }
            let name = folder.lastPathComponent
            let manifest = folder.appendingPathComponent("manifest.json")
            guard let metadata = entry(at: manifest), metadata.bytes <= 64 * 1024,
                  let data = try? Data(contentsOf: manifest),
                  let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  info["version"] as? Int == 1, info["encoding"] as? String == "interleaved Float32 little-endian",
                  let selector = info["selector"] as? String,
                  selector.replacingOccurrences(of: ":", with: "-") == name else { continue }
            visit(Recording(folder: name, minute: nil, name: "manifest.json"), metadata)
            let rolling = folder.appendingPathComponent("rolling", isDirectory: true)
            guard let properties = try? rolling.resourceValues(forKeys: folderKeys),
                  properties.isDirectory == true, properties.isSymbolicLink == false else { continue }
            var failure: Error?
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
            let walk = manager.enumerator(at: rolling, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) { _, error in
                failure = error
                return false
            }
            while autoreleasepool(invoking: {
                guard let file = walk?.nextObject() as? URL else { return false }
                let filename = file.lastPathComponent
                if let segment = segment(filename, folder: name), let info = try? file.resourceValues(forKeys: keys),
                   info.isRegularFile == true, let size = info.fileSize, let modified = info.contentModificationDate {
                    visit(segment, Entry(bytes: Int64(size), modified: modified))
                }
                return true
            }) {}
            if let failure { throw failure }
        }
    }

    private func noteWrite(_ file: Recording, size: Int64) {
        writesDuringScan?.insert(file)
        inventory?.update(file, Entry(bytes: size, modified: Date()))
    }

    private func startWatching() {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil)
        let options = FSEventStreamCreateFlags(kFSEventStreamCreateFlagIgnoreSelf | kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreate(nil, { _, context, _, _, _, _ in
            guard let context else { return }
            let recorder = Unmanaged<AudioForensics>.fromOpaque(context).takeUnretainedValue()
            recorder.needsScan = true
            // A deleted or replaced segment can still be open. Reopen by name on the next write.
            recorder.closeHandles()
        }, &context, [directory.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1, options) else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        if FSEventStreamStart(stream) { directoryEvents = stream }
        else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    private func stopWatching() {
        guard let directoryEvents else { return }
        FSEventStreamStop(directoryEvents)
        FSEventStreamInvalidate(directoryEvents)
        FSEventStreamRelease(directoryEvents)
        self.directoryEvents = nil
    }

    private func maintainInventory() {
        let now = Date()
        if directoryEvents == nil && now.timeIntervalSince(lastScan) >= 60 {
            needsScan = true
        }
        if needsScan {
            guard writesDuringScan == nil, now.timeIntervalSince(lastScan) >= 2 else { return }
            lastScan = now
            guard (try? requireStorage()) != nil else { return }
            if directoryEvents == nil { startWatching() }
            needsScan = false
            writesDuringScan = []
            let generation = inventoryGeneration
            let directory = directory
            inventoryQueue.async {
                let entries = try? Inventory(scanning: directory)
                let coverage = entries?.coverage ?? [:]
                self.queue.async { self.acceptInventory(entries, coverage: coverage, generation: generation) }
            }
            return
        }
        let limit = limitGB
        if lastLimitGB != limit {
            lastLimitGB = limit
            lastPrune = .distantPast
        }
        let maximum = Int64(limit) * 1_000_000_000
        guard writesDuringScan == nil, let inventory, inventory.bytes > maximum,
              now.timeIntervalSince(lastPrune) >= 60, (try? requireStorage()) != nil else { return }
        lastPrune = now
        prune(inventory, to: maximum)
    }

    private func acceptInventory(_ entries: Inventory?, coverage: Coverage, generation: Int) {
        guard generation == inventoryGeneration, let writes = writesDuringScan else { return }
        writesDuringScan = nil
        guard let entries, (try? requireStorage()) != nil else {
            needsScan = true
            return
        }
        for file in writes { entries.update(file, Self.entry(at: directory.appendingPathComponent(file.path))) }
        inventory = entries
        // Writes to event logs or manifests cannot change audio coverage.
        self.coverage = writes.contains(where: \.audio) ? entries.coverage : coverage
    }

    private func prune(_ inventory: Inventory, to maximum: Int64) {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard root >= 0 else { return }
        defer { close(root) }
        let current = Int(Date().timeIntervalSince1970 / 60)
        let limit = 256
        let batch = inventory.oldest(before: current, limit: limit)
        var removed = false
        var removedAudio = false
        defer { if removedAudio { coverage = inventory.coverage } }
        for file in batch {
            guard inventory.bytes > maximum else { return }
            let device = openat(root, file.folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard device >= 0 else { needsScan = true; return }
            let folder = openat(device, "rolling", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            close(device)
            guard folder >= 0 else { needsScan = true; return }
            defer { close(folder) }
            var metadata = stat()
            guard fstatat(folder, file.name, &metadata, AT_SYMLINK_NOFOLLOW) == 0,
                  metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size == inventory.size(file) else {
                needsScan = true
                return
            }
            guard unlinkat(folder, file.name, 0) == 0 || errno == ENOENT else {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                for selector in known.keys { recordError(selector, error) }
                continue
            }
            inventory.update(file, nil)
            removed = true
            if file.audio { removedAudio = true }
        }
        if batch.count == limit && removed {
            lastPrune = .distantPast  // Yield to recording between batches.
        } else if inventory.bytes > maximum {
            for selector in known.keys { warnings[selector] = L("Diagnostics storage full. Export or choose another location.") }
        }
    }
}
