#!/usr/bin/env python3
"""用可变的 Core Audio 和进程身份替身验证一次刷新中的决策、来源列表和输出保护。"""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]

def section(file, first, last):
    text = (root / file).read_text()
    start = text.index(first)
    return text[start:text.index(last, start)]

source = r"""import AppKit
import CoreAudio
typealias Inputs = [pid_t: Set<AudioObjectID>]
var reads = 0
var resolutions = [pid_t]()
var devices: Inputs? = [41: [101], 42: [102]]
func activeInputDevices() -> Inputs? { reads += 1; return devices }
var names: [pid_t: Set<String>] = [41: ["bundle:a"], 42: ["bundle:b"]]
func sourceIdentities(pid: pid_t) -> Set<String> { resolutions.append(pid); return names[pid] ?? [] }
func isBrowser(_ ids: Set<String>) -> Bool { ids.contains("bundle:web") }
func executablePath(pid: pid_t) -> String? { nil }
func outerApplicationBundleID(path: String) -> String? { nil }
func L(_ key: String, _ args: Any...) -> String { key }
struct DedicatedMicrophone: Equatable {
    let selector: String
    let uid: String
    var name: String { selector }
    var deviceName: String { selector }
}
enum VirtualMicrophone { static func deviceID(uid: String) -> AudioObjectID? { UInt32(uid) } }
struct MicrophoneStore: Equatable {
    static var settings = Self()
    var muted = Set<String>()
    let devices = [DedicatedMicrophone(selector: "bundle:a", uid: "101"), DedicatedMicrophone(selector: "bundle:b", uid: "102")]
    static func load() throws -> Self { settings }
}
enum ExclusionStore {
    static var excluded = Set<String>()
    static func load() throws -> Set<String> { excluded }
}
"""
source += section("Shared/Protocol.swift", "public enum InputExclusionPolicy", "public enum InputExclusionStore")
source += section("Shared/Protocol.swift", "public enum DedicatedInputPolicy", "func wireText")
source += section("Mac/InputActivity.swift", "struct InputSnapshot", "/// Feeds only")
source += section("Mac/Selection.swift", "struct SourceCandidate", "func printSources")
source += section("Mac/BrowserAdapter.swift", "struct BrowserPage", "enum BrowserNativeHost")
source += """@MainActor final class Model {
    var input: InputSnapshot?
    let browser = BrowserAdapter()
"""
source += section("MacGUI/AppModel.swift", "    var inputCount:", "    var coordinationStatus:").replace("private var recording", "var recording")
source += r"""
}
@MainActor func check() throws {
    let model = Model()
    let first = try InputSnapshot()
    model.input = first
    devices = nil
    names = [:]
    let rows = first.availableSources().filter { $0.microphone != nil }
    precondition(rows.count == 2 && rows.allSatisfy { $0.isActive && $0.usage == .inUse })
    precondition(model.inputCount == 2 && model.recording == true && model.localInputActive)
    precondition(first.outputKnown && first.protectedIdentities == ["bundle:a", "bundle:b"])
    precondition(reads == 1 && resolutions.sorted() == [41, 42])

    let unknown = try InputSnapshot()
    model.input = unknown
    precondition(!unknown.outputKnown && unknown.activeMicrophones == nil && model.recording == nil)
    let unavailable = unknown.availableSources().filter { $0.microphone != nil }
    precondition(unavailable.count == 2 && unavailable.allSatisfy { $0.usage == .unknown })
    precondition(!model.localInputActive && unknown.protectedIdentities.isEmpty)

    names = [41: ["bundle:a"], 42: ["bundle:b"], 43: ["bundle:web"]]
    devices = [41: [101], 42: [102], 43: [103]]
    MicrophoneStore.settings.muted = ["bundle:a"]
    ExclusionStore.excluded = ["bundle:b"]
    let silent = try InputSnapshot()
    model.input = silent
    precondition(model.recording == false && model.localInputActive && silent.localRecording)
    precondition(silent.protectedIdentities.count == 3 && silent.native.count == 2)
    devices = [41: [101], 43: [103]]
    model.input = try InputSnapshot()
    precondition(!model.localInputActive && model.recording == false)
    devices = [41: [101], 44: [104]]
    model.input = try InputSnapshot()
    precondition(model.recording == nil && model.input?.outputKnown == false)
    devices?[41]?.insert(105)
    model.input = try InputSnapshot()
    precondition(model.recording == true && model.inputCount == 1 && model.input?.outputKnown == false)

    devices = [:]
    model.input = try InputSnapshot()
    precondition(model.recording == false && model.input?.outputKnown == true)
    let client = UUID().uuidString
    for state in ["unknown", "active", "idle"] {
        try model.browser.accept(.init(connection: client, pages: [.init(id: "tab", role: "conversation", input: state, controllable: false)]))
        precondition(model.recording == (state == "unknown" ? nil : state == "active"))
        precondition(model.localInputActive == (state == "active"))
    }
}
try await check()
"""
with tempfile.TemporaryDirectory() as work:
    main = Path(work) / "main.swift"
    main.write_text(source)
    subprocess.run(["swift", str(main)], check=True)
