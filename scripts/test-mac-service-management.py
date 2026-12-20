#!/usr/bin/env python3
"""在隔离的 AppKit 进程里阻塞登录项或麦克风服务，验证真实 AppModel 仍能退出。"""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
local = root / "local"
swift = r'''
import AppKit

// 只替换系统服务，不暂停本机 smd，也不注册真实的登录项或后台服务。
final class SMAppService {
    enum Status { case enabled, notRegistered }
    static let mainApp = SMAppService()
    static func agent(plistName: String) -> SMAppService { SMAppService() }
    private var enabled = false
    private var name: String { self === Self.mainApp ? "login" : "agent" }
    private func stall(_ operation: String) {
        guard CommandLine.arguments[1] == operation else { return }
        fputs("等待 \(operation) 回复\n", stderr)
        DispatchQueue.main.async {
            // 服务仍未返回，启动已经可以完成，主线程也能处理事件。
            precondition(NSApp.isRunning)
            if operation == "agent-register" { Check.model.quit() }
            else { NSApp.terminate(nil) }
        }
        DispatchSemaphore(value: 0).wait()
    }
    var status: Status {
        if name == "agent", CommandLine.arguments[1] == "agent-poll" {
            // 启动时已启用，但没有心跳。阻塞下一轮定时查询。
            if enabled { stall("agent-poll") }
            enabled = true
        }
        stall(name)
        return enabled ? .enabled : .notRegistered
    }
    func register() throws { stall(name + "-register"); enabled = true }
    func unregister() throws { enabled = false }
}

@main struct Check {
    @MainActor static let model = AppModel()
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        precondition(ExclusionStore.url.path.hasPrefix(CommandLine.arguments[2] + "/"))
        MacPreferences.defaults.set(false, forKey: "coordinationEnabled")
        model.start()
        _ = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
            object: app, queue: nil) { _ in print("willTerminate") }
        app.run()
    }
}
'''

with tempfile.TemporaryDirectory() as directory:
    work = Path(directory)
    mac = root / "Mac"
    sources = sorted(p for p in mac.glob("*.swift") if p.name not in ("main.swift", "Preferences.swift", "Selection.swift"))
    # 数据目录、单例锁、偏好与配对都和用户实例隔离。
    (work / "Selection.swift").write_text((mac / "Selection.swift").read_text().replace(
        "FileManager.default.homeDirectoryForCurrentUser", 'URL(fileURLWithPath: CommandLine.arguments[2])')
        .replace("Library/Application Support/Shenglin/exclusions.json", "exclusions.json"))
    (work / "Preferences.swift").write_text((mac / "Preferences.swift").read_text().replace(
        'UserDefaults(suiteName: "local.shenglin.preferences")!', 'UserDefaults.standard'))
    shared = root / "Shared"
    (work / "PairingStore.swift").write_text((shared / "PairingStore.swift").read_text().replace(
        'let service = "local.shenglin.mac"', 'let service = UUID().uuidString'))
    (work / "Check.swift").write_text(swift)
    bindings = local / "rust-bindings/swift"
    subprocess.run(["swiftc", "-parse-as-library", "-I", bindings, bindings / "ShenglinRust.swift",
                    local / "rust-target/aarch64-apple-darwin/release/libshenglin_core.a", "-lc++",
                    *sorted(p for p in shared.glob("*.swift") if p.name != "PairingStore.swift"), *sources, *sorted(work.glob("*.swift")),
                    root / "MacGUI/AppModel.swift", root / "MacGUI/IPadInstallation.swift",
                    root / "MacGUI/IPadInstaller.swift", "-o", work / "check"], check=True)
    for service in ("login", "agent", "agent-register", "agent-poll"):
        result = subprocess.run([work / "check", service, work], timeout=6, check=True,
                                env={**os.environ, "CFFIXED_USER_HOME": str(work)}, text=True, stdout=subprocess.PIPE)
        assert "willTerminate" in result.stdout, service
        print(f"{service} 无响应时，AppKit 正常退出")
