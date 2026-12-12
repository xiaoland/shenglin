import SwiftUI

struct AudioAddressSheet: View {
    @ObservedObject var model: AppModel
    let peer: PeerDisplay
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var control = String(DirectAudioAddress.firstControlPort)
    @State private var microphone = String(DirectAudioAddress.firstPort)
    @State private var speaker = String(DirectAudioAddress.firstPort + 1)
    @State private var checking = false
    @State private var message = ""
    @State private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("Direct connection · %@", peer.name)).font(.title2.weight(.semibold))
            Text(peer.platform == .ipad
                 ? L("Allow direct connections from this Mac on your iPad. Leave the device port blank for audio only. Testing does not record or play audio.")
                 : L("Allow direct audio from this Mac on the other device, then enter its address and ports. Testing does not record or play audio."))
                .foregroundStyle(.secondary)
            Form {
                field(L("IP address or hostname"), $host, prompt: L("e.g. audio.example.com"))
                if peer.platform == .ipad {
                    field(L("Device port"), $control)
                }
                field(L("Microphone port"), $microphone)
                field(L("Speaker port"), $speaker)
            }
            .disabled(checking)
            .onChange(of: [host, control, microphone, speaker]) { _, _ in message = "" }
            if !message.isEmpty { Text(message).font(.callout).textSelection(.enabled) }
            HStack {
                NativeButton(checking ? L("Testing…") : L("Test Connection"), action: test).disabled(host.isEmpty || checking)
                if saved { NativeButton(L("Remove Address")) { save(remove: true) }.disabled(checking) }
                Spacer()
                NativeButton(L("Cancel"), key: "\u{1b}") { dismiss() }
                NativeButton(L("Save"), key: "\r") { save(remove: false) }.disabled(host.isEmpty || checking)
            }
        }
        .padding(24).frame(width: 544)
        .onAppear {
            do {
                if let address = try model.audioPeer(peer.id).audioAddress {
                    host = address.host
                    control = address.controlPort.map { String($0) } ?? ""
                    microphone = String(address.microphonePort)
                    speaker = String(address.speakerPort)
                    saved = true
                }
            } catch { message = error.localizedDescription }
        }
    }

    private func field(_ title: String, _ text: Binding<String>, prompt: String? = nil) -> some View {
        LabeledContent(title) {
            NativeField(label: title, text: text, prompt: prompt).frame(width: 274)
        }
    }

    private func address() throws -> DirectAudioAddress {
        try DirectAudioAddress(host: host, microphonePort: UInt16(microphone) ?? 0, speakerPort: UInt16(speaker) ?? 0,
                               controlPort: peer.platform == .ipad && !control.isEmpty ? UInt16(control) ?? 0 : nil)
    }

    private func save(remove: Bool) {
        do {
            try model.setDirectAddress(remove ? nil : address(), for: peer.id)
            dismiss()
        } catch { message = error.localizedDescription }
    }

    private func test() {
        do {
            var candidate = try model.audioPeer(peer.id)
            let proposed = try address()
            // Each paired Mac has one control slot. Reuse a verified session for this endpoint.
            let verified = model.peerDisplays.contains { $0.id == peer.id && $0.direct }
                && candidate.audioAddress?.host == proposed.host && candidate.audioAddress?.controlPort == proposed.controlPort
            candidate.audioAddress = proposed
            checking = true
            message = ""
            Task { [peer = candidate] in
                async let mic = Self.check(peer, kind: .microphone)
                async let speaker = Self.check(peer, kind: .speaker)
                async let control = Self.checkDevice(peer, verified: verified)
                message = await [control, mic, speaker].compactMap { $0 }.joined(separator: "\n")
                checking = false
            }
        } catch { message = error.localizedDescription }
    }

    nonisolated private static func checkDevice(_ peer: PairedPeer, verified: Bool) -> String? {
        guard peer.audioAddress?.controlPort != nil else { return nil }
        if verified { return L("Device verified") }
        let wire = PeerAudioConnection()
        defer { wire.cancel() }
        do {
            try wire.connectControl(peer)
            return L("Device verified")
        } catch { return L("Device not connected · %@", error.localizedDescription) }
    }

    nonisolated private static func check(_ peer: PairedPeer, kind: PeerAudioKind) async -> String {
        do {
            try PeerAudioConnection(kind: kind).probe(peer: peer)
            return L("%@ verified", kind.label)
        } catch { return L("%@ disconnected · %@", kind.label, error.localizedDescription) }
    }
}
