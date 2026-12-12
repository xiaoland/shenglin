import SwiftUI

struct RemoteMicrophonePanel: View {
    @ObservedObject var model: AppModel
    var initialPeer: String?
    @Environment(\.dismiss) private var dismiss
    @State private var peers = [PairedPeer]()
    @State private var selected = ""
    @State private var microphones = [PeerMicrophone]()
    @State private var loading = false
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("Mount Remote Microphone")).font(.title2)
            HStack {
                Text(L("Paired devices"))
                Spacer()
                NativePicker(label: L("Paired devices"), options: [""] + peers.map { MicrophoneProtocol.peerID($0) },
                             selection: $selected) { id in
                    guard let peer = peers.first(where: { MicrophoneProtocol.peerID($0) == id }) else {
                        return L("Select a device")
                    }
                    return peer.name + " · " + peer.platform.displayName
                }.frame(width: 276).disabled(loading)
            }
            NativeButton(loading ? L("Connecting…") : L("List Authorized Microphones"), action: loadSources)
                .disabled(loading || selected.isEmpty)
            if !microphones.isEmpty {
                List(microphones) { microphone in
                    HStack {
                        Text(microphone.name)
                        Spacer()
                        NativeButton(L("Mount")) {
                            do {
                                let device = try RemoteMicrophoneMount.add(peerID: selected, microphone: microphone)
                                model.refreshSources()
                                message = L("Mounted “%@”. Select this input in your recording app.", device.deviceName)
                            } catch { message = error.localizedDescription }
                        }
                    }
                }.frame(height: 140)
            }
            if !message.isEmpty {
                Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            HStack { Spacer(); NativeButton(L("Done"), key: "\r") { dismiss() } }
        }
        .padding(24).frame(width: 520)
        .task {
            do {
                peers = try MacCredentials.peers().filter { $0.platform != .mac }
                if let initialPeer { selected = MicrophoneProtocol.peerID(try model.audioPeer(initialPeer)) }
            } catch { message = error.localizedDescription }
        }
        .onChange(of: selected) { _, _ in
            microphones = []
            message = ""
        }
    }
    private func loadSources() {
        guard let peer = peers.first(where: { MicrophoneProtocol.peerID($0) == selected }) else { return }
        loading = true
        Task {
            do {
                let values = try await Task.detached { try MicrophoneProtocol.sources(peer: peer) }.value
                microphones = values
                message = values.isEmpty ? L("The other device has not shared any microphones with this Mac.") : ""
            } catch { message = error.localizedDescription }
            loading = false
        }
    }
}
