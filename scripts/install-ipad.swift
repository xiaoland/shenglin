import Foundation

@main
struct InstallIPad {
    static func main() {
        let team = MacPreferences.defaults.string(forKey: "iPadInstallationTeam")?
            .trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        guard !team.isEmpty else {
            fail("请先在 Mac 声邻的「安装到 iPad」中填写签名团队 ID。")
        }
        do {
            let devices = try IPadInstaller.devices()
            guard let device = devices.first else {
                fail("未找到已配对的 iPad。请确认 Xcode 可通过 USB 或网络连接设备。")
            }
            guard devices.count == 1 else {
                fail("发现多台 iPad，请在 Mac 声邻的「安装到 iPad」中选择目标设备。")
            }
            print("正在为 \(device.name) 构建、签名并安装声邻…")
            try IPadInstaller.install(repository: URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
                                      deviceID: device.id, teamID: team)
            print("声邻已安装到 \(device.name)。")
        } catch {
            fail("安装未完成：\(error.localizedDescription)")
        }
    }

    private static func fail(_ message: String) -> Never {
        fputs(message + "\n", stderr)
        exit(1)
    }
}
