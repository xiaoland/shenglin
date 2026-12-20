import Foundation
import ShenglinCore

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.contains("--browser-native-host") { BrowserNativeHost.run() }
if arguments.contains("--output-validation") { ApplicationOutputValidation.run() }
guard let action = arguments.first else {
    print(L("Usage: shenglin control status|pair|enabled|exclude|mute|target ... | sources | exclude|mute ..."))
    print(L("Usage: shenglin language [system|en|zh-Hans|zh-Hant]"))
    exit(2)
}
let parts = Array(arguments.dropFirst())

func send(_ request: ControlRequest) -> Never {
    do {
        let response = try ControlIPC.exchange(request)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(response), as: UTF8.self))
        exit(response.ok ? 0 : 1)
    } catch {
        print(action == "microphone" ? L("Microphone operation failed: %@", error.localizedDescription)
                                     : L("Local control failed: %@", error.localizedDescription))
        exit(1)
    }
}

switch action {
case "language":
    let settings = LanguageSettings.shared
    if parts.count == 1, let choice = AppLanguage(rawValue: parts[0]) {
        settings.selection = choice
    } else if !parts.isEmpty {
        print(L("Usage: shenglin language [system|en|zh-Hans|zh-Hant]"))
        exit(2)
    }
    print(settings.selection.rawValue)

case "microphone":
    let request: ControlRequest
    if parts == ["peers"] || parts == ["mounts"] {
        request = ControlRequest(command: "microphone.remote." + parts[0])
    } else if parts.count == 2, ["sources", "unmount"].contains(parts[0]) {
        request = ControlRequest(command: "microphone.remote." + parts[0], value: parts[1])
    } else if parts.count == 3, parts[0] == "mount" {
        request = ControlRequest(command: "microphone.remote.mount", value: parts[1], sourceID: parts[2])
    } else if parts.count == 3, parts[0] == "gain", let gain = Float(parts[2]), MicrophoneGain.values.contains(gain) {
        request = ControlRequest(command: "microphone.remote.gain", value: parts[1], gain: gain)
    } else {
        print(L("Microphone operation failed: %@", L("Usage: microphone peers|mounts|sources <peer ID>|mount <peer ID> <input ID>|unmount <selector>|gain <selector> <1|2|4|8>")))
        exit(1)
    }
    send(request)

case "control":
    let commands = [["status"], ["driver", "install"], ["microphone", "agent", "stop"],
                    ["pair", "start"], ["pair", "cancel"], ["enabled", "on"], ["enabled", "off"]]
    let withValue = [["pair", "choose"], ["exclude", "add"], ["exclude", "remove"],
                     ["mute", "add"], ["mute", "remove"], ["microphone", "add"], ["microphone", "remove"]]
    let request: ControlRequest
    if commands.contains(parts) {
        request = ControlRequest(command: parts.joined(separator: "."))
    } else if parts == ["pair", "code"] {
        print(L("Enter the 6-digit code shown on iPad: "), terminator: "")
        fflush(stdout)
        request = ControlRequest(command: "pair.code", value: readLine())
    } else if parts.count == 3, withValue.contains(Array(parts.prefix(2))) {
        request = ControlRequest(command: parts.prefix(2).joined(separator: "."), value: parts[2])
    } else if parts.count == 3, parts[0] == "target" {
        request = ControlRequest(command: "target.set", value: "\(parts[1]):\(parts[2])")
    } else {
        print(L("Usage: shenglin control status | driver install | pair start|choose <UUID>|code|cancel | enabled on|off | exclude|mute|microphone add|remove <ID> | target <device ID> <0...0.5>"))
        exit(2)
    }
    send(request)

case "sources":
    do { try printSources() } catch { print(L("Could not list inputs: %@", error)); exit(1) }

case "exclude", "mute":
    let exclude = action == "exclude"
    do {
        switch parts.first {
        case "list":
            let values = try exclude ? ExclusionStore.load() : MicrophoneStore.load().muted
            let empty = exclude ? L("No exclusions. All active recording processes participate by default.") : L("No muted apps")
            print(values.isEmpty ? empty : values.sorted().joined(separator: "\n"))
        case "add", "remove":
            guard parts.count == 2, let selector = ExclusionStore.normalized(parts[1]) else {
                print(exclude ? L("Enter a bundle ID (e.g. nz.owo.koe) or path:/absolute/path/to/executable") : L("Enter a bundle ID or path:/absolute/path/to/executable"))
                exit(2)
            }
            let add = parts[0] == "add"
            if exclude { try ExclusionStore.change(selector, add: add) }
            else { try MicrophoneStore.update { $0.setMuted(selector, add) } }
            print(exclude ? L("Exclusions updated. Running apps will be checked again within 250 ms.")
                          : L("Mute settings updated. Running apps will be checked again within 250 ms."))
        default:
            print(exclude ? L("Usage: shenglin exclude list|add|remove [ID]") : L("Usage: shenglin mute list|add|remove [ID]"))
            exit(2)
        }
    } catch {
        print(exclude ? L("Could not update exclusions: %@", error) : L("Could not update muted apps: %@", error))
        exit(1)
    }

default:
    print(L("Unknown command: %@", action))
    exit(2)
}
