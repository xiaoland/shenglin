import SwiftUI

struct AudioAddressSheet: View {
    @ObservedObject var model: AppModel
    let peer: PeerDisplay
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var microphone = String(DirectAudioAddress.firstPort)
    @State private var speaker = String(DirectAudioAddress.firstPort + 1)
    @State private var checking = false
    @State private var message = ""
    @State private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("Direct Audio · %@", peer.name)).font(.title2)
            Text(L("Allow cross-network audio for this Mac on the other device, then enter its address and ports. Testing verifies identity and access without recording or playing audio."))
                .foregroundStyle(.secondary)
            Form {
                TextField(L("IP address or hostname"), text: $host, prompt: Text(L("e.g. audio.example.com")))
                TextField(L("Microphone port"), text: $microphone)
                TextField(L("Speaker port"), text: $speaker)
            }
            .disabled(checking)
            .onChange(of: [host, microphone, speaker]) { _, _ in message = "" }
            if !message.isEmpty { Text(message).font(.callout).textSelection(.enabled) }
            HStack {
                Button(checking ? L("Testing…") : L("Test Connection"), action: test).disabled(host.isEmpty || checking)
                if saved { Button(L("Remove Address")) { save(remove: true) }.disabled(checking) }
                Spacer()
                Button(L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Save")) { save(remove: false) }.keyboardShortcut(.defaultAction).disabled(host.isEmpty || checking)
            }
        }
        .padding(24).frame(width: 480)
        .onAppear {
            do {
                if let address = try model.audioPeer(peer.id).audioAddress {
                    host = address.host
                    microphone = String(address.microphonePort)
                    speaker = String(address.speakerPort)
                    saved = true
                }
            } catch { message = error.localizedDescription }
        }
    }

    private func address() throws -> DirectAudioAddress {
        try DirectAudioAddress(host: host, microphonePort: UInt16(microphone) ?? 0, speakerPort: UInt16(speaker) ?? 0)
    }

    private func save(remove: Bool) {
        do {
            try MacCredentials.setAudioAddress(remove ? nil : address(), for: model.audioPeer(peer.id).key)
            dismiss()
        } catch { message = error.localizedDescription }
    }

    private func test() {
        do {
            var candidate = try model.audioPeer(peer.id)
            candidate.audioAddress = try address()
            checking = true
            message = ""
            Task { [peer = candidate] in
                async let mic = Self.check(peer, kind: .microphone)
                async let speaker = Self.check(peer, kind: .speaker)
                message = await [mic, speaker].joined(separator: "\n")
                checking = false
            }
        } catch { message = error.localizedDescription }
    }

    nonisolated private static func check(_ peer: PairedPeer, kind: PeerAudioKind) async -> String {
        do {
            try PeerAudioConnection(kind: kind).probe(peer: peer)
            return L("%@ verified", kind.label)
        } catch { return L("%@ disconnected · %@", kind.label, error.localizedDescription) }
    }
}
