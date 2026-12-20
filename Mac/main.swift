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

if action == "language" {
    let settings = LanguageSettings.shared
    if arguments.count == 2, let choice = AppLanguage(rawValue: arguments[1]) {
        settings.selection = choice
    } else if arguments.count != 1 {
        print(L("Usage: shenglin language [system|en|zh-Hans|zh-Hant]"))
        exit(2)
    }
    print(settings.selection.rawValue)
    exit(0)
}

if action == "microphone" {
    do {
        let parts = Array(arguments.dropFirst())
        let request: ControlRequest
        if parts == ["peers"] || parts == ["mounts"] {
            request = ControlRequest(command: "microphone.remote." + parts[0])
        } else if parts.count == 2, ["sources", "unmount"].contains(parts[0]) {
            request = ControlRequest(command: "microphone.remote." + parts[0], value: parts[1])
        } else if parts.count == 3, parts[0] == "mount" {
            request = ControlRequest(command: "microphone.remote.mount", value: parts[1], sourceID: parts[2])
        } else if parts.count == 3, parts[0] == "gain", let gain = Float(parts[2]), MicrophoneGain.values.contains(gain) {
            request = ControlRequest(command: "microphone.remote.gain", value: parts[1], gain: gain)
        } else { throw MicrophoneProtocol.failure(L("Usage: microphone peers|mounts|sources <peer ID>|mount <peer ID> <input ID>|unmount <selector>|gain <selector> <1|2|4|8>")) }
        let response = try ControlIPC.exchange(request)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(response), as: UTF8.self))
        exit(response.ok ? 0 : 1)
    } catch { print(L("Microphone operation failed: %@", error.localizedDescription)); exit(1) }
}

if action == "control" {
    let parts = Array(arguments.dropFirst())
    let request: ControlRequest
    if parts == ["status"] { request = ControlRequest(command: "status") }
    else if parts == ["driver", "install"] { request = ControlRequest(command: "driver.install") }
    else if parts == ["microphone", "agent", "stop"] { request = ControlRequest(command: "microphone.agent.stop") }
    else if parts == ["pair", "start"] { request = ControlRequest(command: "pair.start") }
    else if parts == ["pair", "cancel"] { request = ControlRequest(command: "pair.cancel") }
    else if parts == ["pair", "code"] {
        print(L("Enter the 6-digit code shown on iPad: "), terminator: "")
        fflush(stdout)
        request = ControlRequest(command: "pair.code", value: readLine())
    }
    else if parts.count == 3, parts[0...1] == ["pair", "choose"] {
        request = ControlRequest(command: "pair.choose", value: parts[2])
    } else if parts == ["enabled", "on"] { request = ControlRequest(command: "enabled.on") }
    else if parts == ["enabled", "off"] { request = ControlRequest(command: "enabled.off") }
    else if parts.count == 3, parts[0...1] == ["exclude", "add"] {
        request = ControlRequest(command: "exclude.add", value: parts[2])
    } else if parts.count == 3, parts[0...1] == ["exclude", "remove"] {
        request = ControlRequest(command: "exclude.remove", value: parts[2])
    } else if parts.count == 3, parts[0...1] == ["mute", "add"] {
        request = ControlRequest(command: "mute.add", value: parts[2])
    } else if parts.count == 3, parts[0...1] == ["mute", "remove"] {
        request = ControlRequest(command: "mute.remove", value: parts[2])
    } else if parts.count == 3, parts[0] == "microphone", ["add", "remove"].contains(parts[1]) {
        request = ControlRequest(command: "microphone." + parts[1], value: parts[2])
    } else if parts.count == 3, parts[0] == "target" {
        request = ControlRequest(command: "target.set", value: "\(parts[1]):\(parts[2])")
    } else {
        print(L("Usage: shenglin control status | driver install | pair start|choose <UUID>|code|cancel | enabled on|off | exclude|mute|microphone add|remove <ID> | target <device ID> <0...0.5>"))
        exit(2)
    }
    do {
        let response = try ControlIPC.exchange(request)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(response), as: UTF8.self))
        exit(response.ok ? 0 : 1)
    } catch {
        print(L("Local control failed: %@", error.localizedDescription))
        exit(1)
    }
}

if action == "sources" {
    do { try printSources() } catch { print(L("Could not list inputs: %@", error)); exit(1) }
    exit(0)
}

if action == "exclude" {
    do {
        switch arguments.dropFirst().first {
        case "list":
            let excluded = try ExclusionStore.load()
            print(excluded.isEmpty ? L("No exclusions. All active recording processes participate by default.") : excluded.sorted().joined(separator: "\n"))
        case "add", "remove":
            guard arguments.count == 3, let selector = ExclusionStore.normalized(arguments[2]) else {
                print(L("Enter a bundle ID (e.g. nz.owo.koe) or path:/absolute/path/to/executable"))
                exit(2)
            }
            try ExclusionStore.change(selector, add: arguments[1] == "add")
            print(L("Exclusions updated. Running apps will be checked again within 250 ms."))
        default:
            print(L("Usage: shenglin exclude list|add|remove [ID]"))
            exit(2)
        }
    } catch { print(L("Could not update exclusions: %@", error)); exit(1) }
    exit(0)
}

if action == "mute" {
    do {
        switch arguments.dropFirst().first {
        case "list":
            let muted = try MuteStore.load()
            print(muted.isEmpty ? L("No muted apps") : muted.sorted().joined(separator: "\n"))
        case "add", "remove":
            guard arguments.count == 3, let selector = ExclusionStore.normalized(arguments[2]) else {
                print(L("Enter a bundle ID or path:/absolute/path/to/executable"))
                exit(2)
            }
            try MuteStore.change(selector, add: arguments[1] == "add")
            print(L("Mute settings updated. Running apps will be checked again within 250 ms."))
        default:
            print(L("Usage: shenglin mute list|add|remove [ID]"))
            exit(2)
        }
    } catch { print(L("Could not update muted apps: %@", error)); exit(1) }
    exit(0)
}

print(L("Unknown command: %@", action))
exit(2)
