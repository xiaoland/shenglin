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
            Text("音频直连 · \(peer.name)").font(.title2)
            Text("在对方设备允许这台 Mac 跨网使用音频后，填写可达的地址和端口。测试只验证身份和授权，不录音或播放。")
                .foregroundStyle(.secondary)
            Form {
                TextField("IP 或域名", text: $host, prompt: Text("例如 audio.example.com"))
                TextField("麦克风端口", text: $microphone)
                TextField("扬声器端口", text: $speaker)
            }
            .disabled(checking)
            .onChange(of: [host, microphone, speaker]) { _, _ in message = "" }
            if !message.isEmpty { Text(message).font(.callout).textSelection(.enabled) }
            HStack {
                Button(checking ? "正在测试…" : "测试连接", action: test).disabled(host.isEmpty || checking)
                if saved { Button("移除地址") { save(remove: true) }.disabled(checking) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save(remove: false) }.keyboardShortcut(.defaultAction).disabled(host.isEmpty || checking)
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
            return "\(kind.label)已认证"
        } catch { return "\(kind.label)未连接 · \(error.localizedDescription)" }
    }
}
