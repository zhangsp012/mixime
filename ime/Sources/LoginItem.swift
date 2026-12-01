import ServiceManagement

/// 登录时就把 Mixime 启动起来（「系统设置 → 通用 → 登录项」里能看到、能关）。
/// macOS 不会在登录时启动第三方输入法，要等第一次用到时才启动；刚登录时电脑很忙，
/// 曾经等了约 2 分钟才能打字（2026-11-28 注销登录后负载 250）。
/// 只在装在「输入法」文件夹里的那一份里登记，别处的副本不登记，免得登录时启动错的那份。
/// 设置 launch_at_login（菜单「登录时启动」）可以关；用户在系统设置里关掉的（需要批准）不再自动打开。
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func openSettings() { SMAppService.openSystemSettingsLoginItems() }

    static func sync() {
        guard Installer.runningInstalledCopy else { return }
        let service = SMAppService.mainApp
        let want = Engine.shared.settings.launchAtLogin
        do {
            switch (want, service.status) {
            case (true, .notRegistered), (true, .notFound):
                try service.register()
                Log.write("login item: registered, status \(service.status.rawValue)")
            case (false, .enabled), (false, .requiresApproval):
                try service.unregister()
                Log.write("login item: unregistered")
            default:
                break
            }
        } catch {
            Log.write("login item: \(error.localizedDescription)")
        }
    }
}
