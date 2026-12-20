import AppKit
import Combine
import SwiftUI

@MainActor final class StatusItemController: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private var observation: AnyCancellable?
    private let model: AppModel
    private var lastSymbol = ""
    private var lastLabel = ""

    init(model: AppModel, showMainWindow: @escaping () -> Void) {
        self.model = model
        super.init()
        item.button?.target = self
        item.button?.action = #selector(toggle)
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView:
            QuickPanel(model: model, showMainWindow: showMainWindow, close: { [weak self] in
                self?.popover.performClose(nil)
            }).frame(width: 346)
                .modifier(InterfaceLanguage { [weak self] in self?.refresh() }))
        observation = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refresh()
        }
        refresh()
    }

    private func refresh() {
        guard let button = item.button else { return }
        let symbol = model.iconName
        if lastSymbol != symbol {
            let icon = symbol == "waveform" ? Bundle.main.image(forResource: "MenuBarIcon") : nil
            icon?.size = NSSize(width: 18, height: 18)
            icon?.isTemplate = true
            button.image = icon ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            lastSymbol = symbol
        }
        let label = L("Shenglin") + " · " + model.coordinationStatus
        if lastLabel != label {
            button.toolTip = label
            button.setAccessibilityLabel(label)
            lastLabel = label
        }
    }

    @objc private func toggle() {
        guard let button = item.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        model.refreshSources()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }
}

extension PeerPlatform {
    var symbol: String {
        switch self {
        case .ipad: "ipad"
        case .mac: "macbook"
        case .android: "iphone"
        case .windows: "desktopcomputer"
        }
    }
}

struct QuickPanel: View {
    @ObservedObject var model: AppModel
    let showMainWindow: () -> Void
    var close: () -> Void = {}
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let peers = model.peerDisplays
        let mics = model.sources.filter { $0.microphone != nil }
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Image(systemName: "waveform").font(.title2).foregroundStyle(.teal)
                Text(L("Shenglin")).font(.headline)
                Spacer()
                Text(model.localInputActive ? L("Recording on this device") : L("Connected: %@", peers.filter(\.connected).count))
                    .foregroundStyle(.secondary)
            }
            Divider()
            SwitchRow(L("Auto Coordination"), isOn: Binding(get: { model.enabled }, set: model.setEnabled))
            SwitchRow(L("Lower background apps on this Mac"), isOn: Binding(
                get: { model.localDuckingEnabled }, set: model.setLocalDuckingEnabled))
                .disabled(!model.enabled)
                .help(model.enabled ? L("Keep recording apps at their normal volume") : L("Turn on automatic coordination to use this setting"))
            if let error = model.inputError { Text(error).font(.callout).foregroundStyle(.red) }
            if !peers.isEmpty {
                Divider()
                ForEach(peers.prefix(4)) { peer in
                    HStack(spacing: 8) {
                        Image(systemName: peer.platform.symbol).frame(width: 18)
                            .foregroundStyle(peer.connected ? Color.teal : .secondary)
                        Text(peer.name).lineLimit(1).help(peer.name)
                        Spacer(minLength: 3)
                        Text(peer.connected ? peer.route + " · " + peer.activity(enabled: model.enabled) : peer.route)
                            .font(.callout).foregroundStyle(.secondary).fixedSize()
                    }
                }
                if peers.count > 4 { Text(L("%@ more devices", peers.count - 4)).foregroundStyle(.secondary) }
            }
            if !mics.isEmpty {
                Divider()
                Text(L("Mute microphones")).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                let rows = VStack(spacing: 9) {
                    ForEach(mics) { source in
                        HStack(spacing: 9) {
                            Image(systemName: source.isMuted ? "mic.slash" : "mic")
                                .foregroundStyle(source.isMuted ? Color.orange : .secondary).frame(width: 18)
                            Text(source.name).lineLimit(1).truncationMode(.middle).help(source.name)
                            Spacer(minLength: 4)
                            NativeSwitch(L("Mute %@", source.name), isOn: Binding(
                                get: { source.isMuted }, set: { model.editMicrophone(source.selector, .mute($0)) })).fixedSize()
                        }.frame(height: 21)
                    }
                }
                if mics.count > 5 { ScrollView { rows }.frame(height: 144) }
                else { rows }
            }
            if !model.errorMessage.isEmpty {
                Text(model.errorMessage).font(.callout).foregroundStyle(.red).lineLimit(3).help(model.errorMessage)
            }
            Divider()
            HStack(spacing: 12) {
                NativeButton(L("Devices…"), symbol: "laptopcomputer.and.ipad", flat: true) { close(); showMainWindow() }
                NativeButton(L("Settings…"), symbol: "gearshape", flat: true) { close(); openSettings() }
                Spacer()
                NativeButton(L("Quit"), flat: true) { close(); model.quit() }
            }
        }.padding(16)
    }
}
