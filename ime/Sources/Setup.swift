import Carbon
import Cocoa
import Security

/// API key 由输入法自己存在钥匙串里（服务名「Mixime OpenAI API Key」），读取时**绝不弹窗**：
/// 读不到就安静地暂停 AI 候选、提示去菜单里设置，不会反复弹窗抢键盘。
/// 终端里存的 OPENAI_API_KEY 那一条留给 Python 原型，输入法不碰它（读它要授权，会弹窗）。
///
/// 每条只有存它的那一版程序读得到：钥匙串按「分区」管读取，自签名证书没有团队编号，分区记的是程序的 cdhash，
/// 每次编译都变。所以升级时由旧版把 key 交给新版（exportForParent / Installer.carryKeys），新版再用自己的名义存一遍。
enum KeyStore {
    /// OpenAI 官方、Claude、自定义服务（公司网关等）的 key 分开存
    enum Kind: Hashable, CaseIterable {
        case openai, claude, custom
        var name: String { "\(self)" }  // 交接 key 时 JSON 里的名字
        var service: String {
            switch self {
            case .openai: return "Mixime OpenAI API Key"
            case .claude: return "Mixime Claude API Key"
            case .custom: return "Mixime Custom API Key"
            }
        }
        var label: String {
            switch self {
            case .openai: return "Mixime 输入法的 OpenAI API Key"
            case .claude: return "Mixime 输入法的 Claude API Key"
            case .custom: return "Mixime 输入法的自定义服务 API Key"
            }
        }
    }

    private static func base(_ kind: Kind) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: kind.service]
    }

    /// 关掉这个进程里所有钥匙串弹窗（输入法和安装窗口启动时调用）。
    /// 旧接口但仍然有效，是「绝不弹窗」的保证；每次查询也会再声明一次不许弹窗。
    static func disableKeychainUI() {
        SecKeychainSetUserInteractionAllowed(false)
    }

    /// 不弹窗地读 key。可能有好几条（签名变过后旧的读不出来，就新存了一条），从新到旧试，第一条读得出来的就用。
    static func read(_ kind: Kind = .openai) -> String? {
        var q = base(kind)
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        q[kSecReturnAttributes as String] = true
        q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let items = out as? [[String: Any]] else { return nil }
        let newestFirst = items.sorted {
            ($0[kSecAttrModificationDate as String] as? Date ?? .distantPast)
                > ($1[kSecAttrModificationDate as String] as? Date ?? .distantPast)
        }
        for item in newestFirst {
            guard let account = item[kSecAttrAccount as String] as? String else { continue }
            var dq = base(kind)
            dq[kSecAttrAccount as String] = account
            dq[kSecReturnData as String] = true
            dq[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
            var data: CFTypeRef?
            if SecItemCopyMatching(dq as CFDictionary, &data) == errSecSuccess, let d = data as? Data,
               let key = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                return key
            }
        }
        return nil
    }

    /// 保存：先更新自己名下那条；更新不了（签名变了，那条不归现在的程序管）就新加一条。全程不弹窗
    static func save(_ key: String, _ kind: Kind = .openai) -> OSStatus {
        let data = Data(key.utf8)
        var q = base(kind)
        q[kSecAttrAccount as String] = NSUserName()
        q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        // 钥匙串有时允许「改写」不归现在程序管的那条，却不允许「读取」，所以改完要读一遍验证
        if status != errSecSuccess || read(kind) != key {
            var add = base(kind)
            add[kSecAttrAccount as String] = status == errSecItemNotFound
                ? NSUserName() : "\(NSUserName())-\(Int(Date().timeIntervalSince1970))"
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = kind.label
            status = SecItemAdd(add as CFDictionary, nil)
        }
        Engine.shared.forgetKey()
        return status
    }

    /// 钥匙串里有没有这种 key 的条目，不管这一版读不读得到（只查属性、不读内容，不弹窗）
    static func exists(_ kind: Kind) -> Bool {
        var q = base(kind)
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        q[kSecReturnAttributes as String] = true
        q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess
    }

    /// 删掉自己名下读得到的那些（读不到的删不了也不弹窗）
    static func delete(_ kind: Kind = .openai) {
        var q = base(kind)
        q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        SecItemDelete(q as CFDictionary)
        Engine.shared.forgetKey()
    }

    /// 升级时旧版这一端（`--export-keys`）：把自己读得到的 key 以 JSON 写到标准输出，交给调用它的新版安装程序。
    /// 只交给同一签名要求（同一张证书、同一个程序标识）的 Mixime 父进程，别的程序这样调用拿不到
    static func exportForParent() -> Bool {
        guard parentIsSameSigner() else { return false }
        var out: [String: String] = [:]
        for kind in Kind.allCases { if let key = read(kind) { out[kind.name] = key } }
        guard let data = try? JSONSerialization.data(withJSONObject: out) else { return false }
        FileHandle.standardOutput.write(data)
        return true
    }

    /// 父进程是不是满足自己的签名要求（固定证书时是「程序标识 + 证书根」；临时签名时只认完全相同的程序，交接不了，升级后要重新粘贴 key）
    private static func parentIsSameSigner() -> Bool {
        var selfCode: SecCode?, selfStatic: SecStaticCode?, requirement: SecRequirement?, parent: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode,
              SecCodeCopyStaticCode(selfCode, [], &selfStatic) == errSecSuccess, let selfStatic,
              SecCodeCopyDesignatedRequirement(selfStatic, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: NSNumber(value: getppid())] as CFDictionary,
                                             [], &parent) == errSecSuccess, let parent
        else { return false }
        return SecCodeCheckValidity(parent, [], requirement) == errSecSuccess
    }

    /// 用 key 列一下模型（不花钱）来验证它能不能用
    static func validate(_ key: String, _ kind: Kind = .openai) async -> String? {
        var request: URLRequest
        if kind == .claude {
            request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models")!)
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue(Engine.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        } else {
            request = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 10
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200: return nil
            case 401: return "这个 key 无效，请检查是否复制完整"
            case 403: return "这个 key 没有权限，请换一个"
            case let code: return "验证失败（HTTP \(code)）"
            }
        } catch {
            return "网络不通，没能验证"
        }
    }
}

/// 把 App 自己装进 ~/Library/Input Methods，并加到系统的输入法列表里
enum Installer {
    static let bundleID = "local.mixime.inputmethod.Mixime"
    static var destination: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods/Mixime.app")
    }

    /// 当前运行的是不是已经装好的那一份
    static var runningInstalledCopy: Bool {
        Bundle.main.bundleURL.standardizedFileURL.path == destination.standardizedFileURL.path
    }

    /// 「输入法」文件夹里已经装了和自己同一个版本
    static var sameVersionInstalled: Bool {
        let key = "CFBundleVersion"
        guard let plist = NSDictionary(contentsOf: destination.appendingPathComponent("Contents/Info.plist")),
              let installed = plist[key] as? String else { return false }
        return installed == Bundle.main.object(forInfoDictionaryKey: key) as? String
    }

    private static let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    /// 系统按程序标识启动输入法时，可能挑中别处（下载、编译目录）的同一个 App。
    /// 装好后把来源那份撤掉登记，只留「输入法」文件夹里那份
    static func unregister(_ url: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: lsregister)
        p.arguments = ["-u", url.path]
        try? p.run()
        p.waitUntilExit()
    }

    /// 旧版存的 key 新版读不到（见 KeyStore 的说明）。趁旧版还在，让它把 key 交过来。
    /// 旧版要有 `--export-keys`（0.9.13 的 25 号版本起）；更早的版本不认这个参数，会当成输入法跑起来不退出，所以不调用
    static let firstVersionWithKeyExport = 25

    static func carryKeys() -> [KeyStore.Kind: String] {
        let plist = NSDictionary(contentsOf: destination.appendingPathComponent("Contents/Info.plist"))
        guard let version = (plist?["CFBundleVersion"] as? String).flatMap(Int.init),
              version >= firstVersionWithKeyExport else { return [:] }
        let p = Process()
        p.executableURL = destination.appendingPathComponent("Contents/MacOS/Mixime")
        p.arguments = ["--export-keys"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [:] }
        let deadline = Date().addingTimeInterval(5)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate(); return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] else { return [:] }
        var keys: [KeyStore.Kind: String] = [:]
        for kind in KeyStore.Kind.allCases { if let key = obj[kind.name], !key.isEmpty { keys[kind] = key } }
        return keys
    }

    /// 返回从旧版接过来的 key 有几个（0 表示没有旧版、旧版太老或者旧版也没存 key）。
    /// 这里只复制和注册，不「启用」：启用交给装好的那份（openInstalled 之后它在欢迎窗口里做），
    /// 系统弹的「允许启用」窗口挂在发起的进程上，安装程序马上就退出了，挂在它身上会点不动
    @discardableResult
    static func install(from source: URL = Bundle.main.bundleURL) throws -> Int {
        let fm = FileManager.default
        // 0. 先从旧版接过 key（要在覆盖旧版之前）
        let carried = carryKeys()
        // 1. 先把新版完整复制到暂存目录，在那里改好修改时间、去掉「从网上下载」标记。
        //    以前是先删掉装好的那份再复制，中间有几秒「输入法」文件夹里没有 Mixime：系统趁这时把它从菜单用的启用名单里拿掉，
        //    新版装好后偏好设置里还记着「已启用」，菜单却不刷新，要在系统设置里删了再加（2026-11-30 一台公司管理的
        //    macOS 15.6.1 从 0.9.17 升级 0.9.19 时出过）。现在装好的那份这个路径一刻都不消失
        let installing = source.standardizedFileURL.path != destination.standardizedFileURL.path
        var staged: URL?
        if installing {
            let dir = stagingDirectory
            try? fm.removeItem(at: dir)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let copy = dir.appendingPathComponent(destination.lastPathComponent)
            try fm.copyItem(at: source, to: copy)
            prepareCopy(copy)
            staged = copy
        } else {
            prepareCopy(destination)
        }
        // 2. 退出正在运行的旧版本（系统下次用到时会启动新版本）
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        where app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            app.forceTerminate()
        }
        // 3. 换上新版：和装好的那份一次对调，再删掉换下来的旧版
        if let staged {
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try replace(destination, with: staged)
            try? fm.removeItem(at: stagingDirectory)
        }
        // 4. 注册，等系统列得出来
        if source.standardizedFileURL.path != destination.standardizedFileURL.path { unregister(source) }
        registerAndWait()
        // 5. 词表：App 里带了一份示例，~/.mixime/terms 里没有才复制
        let terms = Paths.terms
        try? fm.createDirectory(at: terms, withIntermediateDirectories: true)
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("terms"),
           let files = try? fm.contentsOfDirectory(at: bundled, includingPropertiesForKeys: nil) {
            for file in files where !fm.fileExists(atPath: terms.appendingPathComponent(file.lastPathComponent).path) {
                try? fm.copyItem(at: file, to: terms.appendingPathComponent(file.lastPathComponent))
            }
        }
        // 6. 用新版的名义把接过来的 key 存一遍（新版读得到的就不用存）。新版和装好的那份是同一个程序，输入法也读得到
        for (kind, key) in carried where KeyStore.read(kind) != key { _ = KeyStore.save(key, kind) }
        Log.write("installed to \(destination.path)" + (carried.isEmpty ? "" : " (kept \(carried.count) api keys)"))
        return carried.count
    }

    /// 安装时的暂存目录：和「输入法」文件夹在同一块磁盘（都在 ~/Library 下），对调才能一步完成；不放在「输入法」文件夹里，免得被当成另一份输入法
    static var stagingDirectory: URL {
        destination.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Caches/\(bundleID)/install")
    }

    /// 把修改时间改成现在（复制会保留原来的时间，系统重新注册时发现 App 的修改时间不比它记得的新，就不重新读，
    /// 新版不会出现在输入法列表里，2026-11-29 出过），去掉「从网上下载」标记（否则系统不让这个没有苹果公证的输入法运行）
    private static func prepareCopy(_ app: URL) {
        for path in [app, app.appendingPathComponent("Contents"), app.appendingPathComponent("Contents/Info.plist")] {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
        }
        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-dr", "com.apple.quarantine", app.path]
        try? xattr.run()
        xattr.waitUntilExit()
    }

    /// 用 staged 换掉 destination，destination 这个路径一刻都不消失：已经有的话一次对调（renamex_np 交换模式），
    /// 换下来的旧版留在 staged 的位置、由调用方删掉；还没有的话直接移过去。对调不支持时退回「先删再移」，日志里记一条
    static func replace(_ destination: URL, with staged: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: destination.path) else {
            try fm.moveItem(at: staged, to: destination)
            return
        }
        if renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 {
            try? fm.removeItem(at: staged)  // 现在这里是换下来的旧版
            Log.write("install: swapped in the new copy")
            return
        }
        Log.write("install: swap failed (errno \(errno)), removing the old copy first")
        try fm.removeItem(at: destination)
        try fm.moveItem(at: staged, to: destination)
    }

    /// 系统里属于 Mixime 的输入源：输入法本身（不能直接选）和「简体中文」模式（菜单里选的就是它）
    static func sources() -> [TISInputSource] {
        let filter = [kTISPropertyBundleID as String: bundleID] as CFDictionary
        return TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource] ?? []
    }

    /// 注册后系统不一定马上列得出来（新电脑第一次装时，别的输入法开发者也遇到过刚注册完查到空列表），
    /// 所以最多等 10 秒；还是没有就再注册一次。每一步的结果都写进日志，装不上时看 ~/.mixime/ime.log 就知道卡在哪
    private static func registerAndWait() {
        let status = TISRegisterInputSource(destination as CFURL)
        Log.write("install: register status \(status)")
        var list = sources()
        var waited = 0.0
        while list.isEmpty && waited < 10 {
            usleep(500_000)
            waited += 0.5
            if waited == 5 { Log.write("install: register again, status \(TISRegisterInputSource(destination as CFURL))") }
            list = sources()
        }
        Log.write("install: \(list.count) input sources after \(waited)s" + list.map { "\n  " + describe($0) }.joined())
    }

    /// 装好的那份在欢迎窗口里调用：把还没启用的输入源启用（先输入法本身，再「简体中文」模式）。
    /// 有的系统会弹窗征求同意；有的（2026-11-29 一台 macOS 15.6.1、公司管理的电脑）返回成功却没有启用、也不弹窗，
    /// 那就只能让用户在系统设置里手动添加，欢迎窗口会教他
    static func enableIfNeeded() {
        let all = sources()
        let list = all.filter(isParent) + all.filter { !isParent($0) }
        for source in list where !isEnabled(source) {
            let result = TISEnableInputSource(source)
            Log.write("install: enable \(string(source, kTISPropertyInputSourceID)) status \(result), now enabled=\(isEnabled(source))")
        }
    }

    /// 日志用：编号、类型、能不能启用 / 选择、是否已启用、语言
    static func describe(_ source: TISInputSource) -> String {
        let langs = TISGetInputSourceProperty(source, kTISPropertyInputSourceLanguages)
            .map { Unmanaged<CFArray>.fromOpaque($0).takeUnretainedValue() as? [String] ?? [] } ?? []
        return "\(string(source, kTISPropertyInputSourceID)) type=\(string(source, kTISPropertyInputSourceType))"
            + " enableCapable=\(bool(source, kTISPropertyInputSourceIsEnableCapable))"
            + " selectCapable=\(bool(source, kTISPropertyInputSourceIsSelectCapable))"
            + " enabled=\(isEnabled(source)) lang=\(langs.joined(separator: ","))"
    }

    /// 已经加进输入法列表、能切过去：能选的那个（「简体中文」模式，没有模式的旧版是输入法本身）已启用，
    /// 有模式时输入法本身也已启用
    static func added() -> Bool {
        let all = sources()
        return all.filter { bool($0, kTISPropertyInputSourceIsSelectCapable) }.contains(where: isEnabled)
            && all.filter(isParent).allSatisfy(isEnabled)
    }

    private static func isEnabled(_ source: TISInputSource) -> Bool { bool(source, kTISPropertyInputSourceIsEnabled) }
    private static func isParent(_ source: TISInputSource) -> Bool {
        string(source, kTISPropertyInputSourceType) == kTISTypeKeyboardInputMethodModeEnabled as String
    }

    private static func bool(_ source: TISInputSource, _ key: CFString) -> Bool {
        guard let p = TISGetInputSourceProperty(source, key) else { return false }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(p).takeUnretainedValue())
    }

    private static func string(_ source: TISInputSource, _ key: CFString) -> String {
        guard let p = TISGetInputSourceProperty(source, key) else { return "-" }
        return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
    }

    /// 让装好的那一份先把词库准备好（新机器第一次大约几秒），免得第一次切到输入法时卡一下
    static func prepareDictionary() {
        let p = Process()
        p.executableURL = destination.appendingPathComponent("Contents/MacOS/Mixime")
        p.arguments = ["--deploy"]
        try? p.run()
        p.waitUntilExit()
    }

    /// 「简体中文」模式的编号（Info.plist 的 ComponentInputModeDict 里声明的），菜单里选的就是它
    static let modeID = "\(bundleID).Hans"

    /// 有沙盒的 App（微信、备忘录、系统设置的键盘页等）各自在 $(getconf DARWIN_USER_CACHE_DIR)<程序标识>/ 里存一份输入法名单
    /// （com.apple.IntlDataCache.le 和 .le.kbdx）。装新输入法不会让这些名单过期：名单里记着几个输入法文件夹的时间戳，
    /// 和系统那份对得上就继续用；系统只在登录时重新扫描、更新时间戳，注册输入法时不更新（2026-11-29 在这台电脑上对过：
    /// 当天重装了十几次，系统那份记的仍是前一天登录时的时间）。名单里没有 Mixime 的 App，
    /// 系统设置「+」里找不到它（一台新电脑上出过），微信里按 🌐 切过去会闪退（这台电脑上出过）。
    /// 这里删掉名单里没有 Mixime 的那些缓存文件，App 下次用到时自己重建。只删这两个缓存文件，不碰 App 的其他东西
    /// dryRun：只列出来不删（`Mixime --stale-caches`，排查用）
    @discardableResult
    static func clearStaleInputSourceCaches(dryRun: Bool = false) -> [String] {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(_CS_DARWIN_USER_CACHE_DIR, &buf, buf.count) > 0 else { return [] }
        let root = URL(fileURLWithPath: String(cString: buf), isDirectory: true)
        let fm = FileManager.default
        let marker = Data(modeID.utf8)
        var cleared: [String] = [], failed: [String] = []
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            let kbdx = dir.appendingPathComponent("com.apple.IntlDataCache.le.kbdx")
            guard let data = try? Data(contentsOf: kbdx, options: .alwaysMapped), data.range(of: marker) == nil else { continue }
            if dryRun { cleared.append(dir.lastPathComponent); continue }
            var ok = true
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasPrefix("com.apple.IntlDataCache.le") {
                do { try fm.removeItem(at: dir.appendingPathComponent(name)) } catch { ok = false }
            }
            if ok { cleared.append(dir.lastPathComponent) } else { failed.append(dir.lastPathComponent) }
        }
        if dryRun { return cleared }
        Log.write("caches: cleared \(cleared.count) stale input source caches" + (cleared.isEmpty ? "" : ": " + cleared.joined(separator: " "))
                  + (failed.isEmpty ? "" : "; could not delete: " + failed.joined(separator: " ")))
        return cleared
    }

    /// 装好的那份每个版本第一次启动时清一次（双击安装、命令行安装都会走到这里）
    static func clearStaleCachesOncePerVersion() {
        let stamp = Paths.dir.appendingPathComponent("caches-cleared-version")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        guard (try? String(contentsOf: stamp, encoding: .utf8)) != version else { return }
        clearStaleInputSourceCaches()
        try? version.write(to: stamp, atomically: true, encoding: .utf8)
    }

    static let showWelcomeNotification = Notification.Name("local.mixime.inputmethod.Mixime.showWelcome")

    /// 交给装好的那份：它在运行就让它显示欢迎窗口，没在运行就带 --welcome 启动它。
    /// 下载的那份（安装程序）自己不能一直开着：它和输入法是同一个程序标识，它开着的时候切到 Mixime，
    /// 系统不会去启动装好的那份，就打不了字（2026-11-29 一台新电脑上出过）
    static func openInstalled(completion: @escaping (Error?) -> Void) {
        // 安装时刚强制结束的旧版可能还在列表里一小会儿，要排除掉
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains {
            !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == destination.standardizedFileURL.path
        }
        if running {
            DistributedNotificationCenter.default().postNotificationName(showWelcomeNotification, object: nil,
                                                                         userInfo: nil, deliverImmediately: true)
            Log.write("handoff: asked the running installed copy to show its window")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { completion(nil) }
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.arguments = ["--welcome"]
        cfg.createsNewApplicationInstance = true  // 不然系统可能把正在运行的下载那份（同一个程序标识）当成它
        NSWorkspace.shared.openApplication(at: destination, configuration: cfg) { _, error in
            Log.write("handoff: started the installed copy" + (error.map { ", failed: \($0.localizedDescription)" } ?? ""))
            DispatchQueue.main.async { completion(error) }
        }
    }

    /// 欢迎窗口的「打开键盘设置」：系统设置开着就先让它退出（开着时用的是内存里的旧名单），清一遍过时的缓存，再打开键盘设置。
    /// 系统设置 3 秒内没退出就不打开（打开的还是旧名单），completion(false) 让窗口提示用户自己 ⌘Q
    static func openKeyboardSettings(completion: @escaping (Bool) -> Void) {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences")
        running.forEach { $0.terminate() }
        DispatchQueue.global().async {
            let deadline = Date().addingTimeInterval(3)
            while running.contains(where: { !$0.isTerminated }) && Date() < deadline { usleep(100_000) }
            clearStaleInputSourceCaches()
            let quit = !running.contains(where: { !$0.isTerminated })
            DispatchQueue.main.async {
                if quit { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!) }
                Log.write("install: " + (quit ? "opened keyboard settings" : "system settings did not quit"))
                completion(quit)
            }
        }
    }
}

/// 三种窗口：
///   install：双击下载的 Mixime.app，只有「安装」一步。装完交给装好的那份，自己退出
///   welcome：装好的那份带 --welcome 启动时（或再次双击下载的那份时）：加进输入法列表、API Key、窗口标题
///   settings：输入法菜单里的「设置…」：API Key、窗口标题、模型服务
final class SetupWindowController: NSObject, NSWindowDelegate {
    static let shared = SetupWindowController()

    enum Mode { case install, welcome, settings }

    /// 开发时画窗口截图（--show-setup）用：不启用输入法、不轮询。在 Claude Code 的命令行里调启用接口会把系统的输入法状态弄乱
    var previewOnly = false

    private var window: NSWindow?
    private var mode: Mode = .settings
    private var builtMode: Mode?
    // 欢迎窗口第 1 步：加进输入法列表
    private let listStatus = NSTextField(wrappingLabelWithString: "")
    private let listButton = NSButton(title: "打开键盘设置", target: nil, action: nil)
    private var listTimer: Timer?
    private var enableTriedAt: Date?
    private var loggedListState: Bool?
    private var askQuitSettings = false
    private var listCheckStarted = Date()
    private let installStatus = NSTextField(wrappingLabelWithString: "")
    private let installButton = NSButton(title: "安装", target: nil, action: nil)
    private let keyField = NSSecureTextField()
    private let keyStatus = NSTextField(wrappingLabelWithString: "")
    private let saveButton = NSButton(title: "验证并保存", target: nil, action: nil)
    private let deleteButton = NSButton(title: "删除已保存的 key", target: nil, action: nil)
    // Claude 的 key（用 Claude Opus 时）
    private let claudeKeyField = NSSecureTextField()
    private let claudeKeyStatus = NSTextField(wrappingLabelWithString: "")
    private let claudeSaveButton = NSButton(title: "验证并保存", target: nil, action: nil)
    private let claudeDeleteButton = NSButton(title: "删除已保存的 key", target: nil, action: nil)

    /// 某种 key 对应的输入框、状态、保存和删除按钮
    private func controls(_ kind: KeyStore.Kind) -> (field: NSSecureTextField, status: NSTextField, save: NSButton, delete: NSButton) {
        kind == .claude ? (claudeKeyField, claudeKeyStatus, claudeSaveButton, claudeDeleteButton)
                        : (keyField, keyStatus, saveButton, deleteButton)
    }
    // 自定义模型服务（公司内部网关等 OpenAI 兼容接口）
    private let baseField = NSTextField()
    private let stylePopup = NSPopUpButton()
    private let modelField = NSTextField()
    private let customKeyField = NSSecureTextField()
    private let customStatus = NSTextField(wrappingLabelWithString: "")
    private let testButton = NSButton(title: "测试并使用", target: nil, action: nil)
    private let officialButton = NSButton(title: "改回官方服务", target: nil, action: nil)
    // 窗口标题（辅助功能权限）
    private let titleButton = NSButton(title: "允许…", target: nil, action: nil)
    private let titleStatus = NSTextField(wrappingLabelWithString: "")

    func show(_ mode: Mode) {
        if window != nil && builtMode != mode {
            listTimer?.invalidate()
            window?.orderOut(nil)
            window = nil
        }
        self.mode = mode
        if window == nil {
            window = makeWindow()
            builtMode = mode
        }
        refreshKeyStatus()
        refreshTitleStatus()
        if mode == .welcome { startListCheck() }
        NSApp.activate(ignoringOtherApps: true)
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(mode == .install ? installButton : keyField)
    }

    /// 开发用（--show-setup --png）：把窗口内容画成 PNG，不需要屏幕录制权限
    func snapshot(to url: URL) -> Bool {
        guard let view = window?.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        return (try? rep.representation(using: .png, properties: [:])?.write(to: url)) != nil
    }

    private func label(_ text: String, bold: Bool = false, size: CGFloat = 13, secondary: Bool = false) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
        if secondary { l.textColor = .secondaryLabelColor }
        l.preferredMaxLayoutWidth = 440
        return l
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 200),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = mode == .install ? "安装 Mixime 输入法" : "Mixime 设置"
        w.isReleasedWhenClosed = false
        w.delegate = self

        var rows: [NSView] = []
        if mode == .install {
            rows.append(label("安装 Mixime 输入法", bold: true, size: 15))
            rows.append(label("把 Mixime 装到你的「输入法」文件夹。只影响当前用户，不需要管理员密码。"
                              + "装好后这个窗口会换成设置窗口，在那里把它加进输入法列表、设置 API Key。", secondary: true))
            installButton.target = self
            installButton.action = #selector(install)
            installButton.bezelStyle = .rounded
            installButton.keyEquivalent = "\r"
            installStatus.textColor = .secondaryLabelColor
            installStatus.preferredMaxLayoutWidth = 360
            rows.append(row([installButton, installStatus]))
            return finishWindow(w, rows)
        }
        let welcome = mode == .welcome
        if welcome {
            rows.append(label("第 1 步：加进输入法列表", bold: true, size: 15))
            // 先放最长的那句，窗口按它定高度，之后换成短的也不会挡住下面的内容
            listStatus.stringValue = Self.listManualText
            listStatus.preferredMaxLayoutWidth = 440
            rows.append(listStatus)
            listButton.target = self
            listButton.action = #selector(openKeyboardSettings)
            listButton.bezelStyle = .rounded
            rows.append(listButton)
            rows.append(spacer(10))
        }
        rows.append(label(welcome ? "第 2 步：设置 API Key" : "API Key", bold: true, size: 15))
        rows.append(label("Mixime 用它请求大模型来优化第 1 个候选。OpenAI 和 Claude 有一个就行，key 只保存在这台 Mac 的钥匙串里。"
                          + "没有 key 也能用，只是没有 AI 候选。", secondary: true))
        let sections: [(KeyStore.Kind, String, String, Selector, Selector, Selector)] = [
            (.openai, "OpenAI（luna、terra、自动）", "粘贴 sk- 开头的 key",
             #selector(openKeysPage), #selector(saveKey), #selector(deleteKey)),
            (.claude, "Claude（Claude Opus）", "粘贴 sk-ant- 开头的 key",
             #selector(openClaudeKeysPage), #selector(saveClaudeKey), #selector(deleteClaudeKey)),
        ]
        for (kind, title, placeholder, open, save, delete) in sections {
            let link = NSButton(title: kind == .claude ? "去 Claude Console 创建 key ↗" : "去 OpenAI 创建 key ↗",
                                target: self, action: open)
            link.bezelStyle = .inline
            rows.append(row([label(title, bold: true), link]))
            let c = controls(kind)
            c.field.placeholderString = placeholder
            c.field.translatesAutoresizingMaskIntoConstraints = false
            c.field.widthAnchor.constraint(equalToConstant: 440).isActive = true
            rows.append(c.field)
            c.save.target = self
            c.save.action = save
            c.save.bezelStyle = .rounded
            c.delete.target = self
            c.delete.action = delete
            c.delete.bezelStyle = .rounded
            rows.append(row([c.save, c.delete]))
            c.status.textColor = .secondaryLabelColor
            c.status.preferredMaxLayoutWidth = 440
            rows.append(c.status)
        }
        if !welcome { saveButton.keyEquivalent = "\r" }
        rows.append(label("建议每台电脑单独建一个 key：在后台能分开看用量，不用时也能单独作废。"
                          + "Claude 的 key 在 Claude Console 里你的组织下「API Keys」页面新建。", size: 11, secondary: true))

        // 窗口标题（辅助功能权限）
        rows.append(spacer(10))
        rows.append(label(welcome ? "第 3 步（可选）：允许读取窗口标题" : "窗口标题", bold: true, size: 15))
        rows.append(label("允许后，Mixime 会把当前窗口的标题（比如聊天的会话名、正在编辑的文件名）一起发给模型，帮它判断语境。"
                          + "只读标题，不读窗口里的其他内容，也不截屏。需要在系统设置里给 Mixime 打开「辅助功能」；不允许也能正常打字。"
                          + "输入法菜单里的「读取窗口标题」可以随时关掉。", secondary: true))
        titleButton.target = self
        titleButton.action = #selector(allowWindowTitle)
        titleButton.bezelStyle = .rounded
        titleStatus.textColor = .secondaryLabelColor
        rows.append(row([titleButton, titleStatus]))

        // 自定义模型服务：欢迎窗口里不放（窗口太高，小屏幕上下半截被 Dock 挡住），在菜单的「设置…」里有
        if !welcome { addCustomServiceRows(&rows) }
        return finishWindow(w, rows)
    }

    private func addCustomServiceRows(_ rows: inout [NSView]) {
        rows.append(spacer(10))
        rows.append(label("模型服务（可选）", bold: true, size: 15))
        rows.append(label("如果你们公司通过内部网关接入模型，或者想用其他 OpenAI 兼容的服务，在这里填。测试通过后就会改用它；在输入法菜单里可以随时切回 luna / terra / Claude Opus。",
                          secondary: true))
        let s = Engine.shared.settings
        for (field, placeholder, value) in [(baseField, "接口地址，例如 https://gateway.example.com/v1", s.customBaseURL),
                                           (modelField, "模型名，例如 gpt-6-luna", s.customModel)] {
            field.placeholderString = placeholder
            field.stringValue = value
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 440).isActive = true
            rows.append(field)
        }
        stylePopup.addItems(withTitles: ["接口类型：Chat Completions（最通用）", "接口类型：OpenAI Responses"])
        stylePopup.selectItem(at: s.customAPIStyle == "responses" ? 1 : 0)
        rows.append(stylePopup)
        customKeyField.placeholderString = KeyStore.read(.custom) == nil ? "这个服务的 API Key" : "已保存过 key；留空就用原来的"
        customKeyField.translatesAutoresizingMaskIntoConstraints = false
        customKeyField.widthAnchor.constraint(equalToConstant: 440).isActive = true
        rows.append(customKeyField)
        testButton.target = self
        testButton.action = #selector(testCustom)
        testButton.bezelStyle = .rounded
        officialButton.target = self
        officialButton.action = #selector(useOfficial)
        officialButton.bezelStyle = .rounded
        rows.append(row([testButton, officialButton]))
        customStatus.textColor = .secondaryLabelColor
        customStatus.preferredMaxLayoutWidth = 440
        customStatus.stringValue = s.provider == "custom" ? "当前用的是自定义服务：\(s.customModel)（\(s.endpoint.host)）" : "当前用的是官方服务（菜单里选的模型）。"
        rows.append(customStatus)
    }

    /// 从上往下排的内容视图（滚动时从顶上开始显示）
    private final class FlippedView: NSView { override var isFlipped: Bool { true } }

    /// 内容放进可以上下滚动的视图里；窗口最高是屏幕可用高度（去掉菜单栏和 Dock）减去标题栏，放不下就滚动
    private func finishWindow(_ w: NSWindow, _ rows: [NSView]) -> NSWindow {
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = doc
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        w.contentView = scroll
        let fit = stack.fittingSize
        // 开发时模拟小屏幕：MIXIME_SCREEN_HEIGHT=700
        let screenHeight = ProcessInfo.processInfo.environment["MIXIME_SCREEN_HEIGHT"].flatMap(Double.init).map { CGFloat($0) }
            ?? NSScreen.main?.visibleFrame.height ?? 800
        let maxHeight = screenHeight - 40  // 标题栏
        let scrolls = fit.height > maxHeight
        let scrollerWidth = scrolls ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: NSScroller.preferredScrollerStyle) : 0
        w.setContentSize(NSSize(width: fit.width + scrollerWidth, height: min(fit.height, maxHeight)))
        return w
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let r = NSStackView(views: views)
        r.orientation = .horizontal
        r.spacing = 10
        return r
    }

    private func spacer(_ h: CGFloat) -> NSView {
        let v = NSView()
        v.heightAnchor.constraint(equalToConstant: h).isActive = true
        return v
    }

    private func refreshKeyStatus() {
        for kind in [KeyStore.Kind.openai, .claude] {
            let c = controls(kind)
            let has = KeyStore.read(kind) != nil
            c.status.textColor = .secondaryLabelColor
            c.status.stringValue = has ? "当前：已经保存了一个 key。粘贴新的会替换它。"
                // 钥匙串里有，但这一版读不到：旧版删掉后再装，没有旧版把 key 交过来（见 KeyStore 的说明）
                : KeyStore.exists(kind) ? "当前：以前存过 key，但这一版读不到，请重新粘贴一次。"
                : "当前：还没有设置 key。"
            c.delete.isEnabled = has
        }
    }

    private func refreshTitleStatus() {
        let trusted = WindowTitle.trusted
        titleStatus.stringValue = trusted
            ? (Engine.shared.settings.readWindowTitle ? "已允许 ✓" : "已允许，但在输入法菜单里关掉了")
            : "还没允许。点「允许…」，在打开的系统设置里打开 Mixime 的开关，再回到这里。"
        titleButton.isEnabled = !trusted
    }

    @objc private func allowWindowTitle() {
        if !Engine.shared.settings.readWindowTitle { Engine.shared.updateConfig(["read_window_title": true]) }
        WindowTitle.requestPermission()
        refreshTitleStatus()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refreshTitleStatus()  // 从系统设置开完权限回来时更新
    }

    /// 开发用（`open Mixime.app --args --click-install`）：和用户点「安装」走同一段代码。电脑操控工具点不到 Mixime 的窗口
    func clickInstall() { install() }

    @objc private func install() {
        installButton.isEnabled = false
        installStatus.textColor = .secondaryLabelColor
        installStatus.stringValue = "正在安装…"
        do {
            try Installer.install()
        } catch {
            installStatus.textColor = .systemRed
            installStatus.stringValue = "安装失败：\(error.localizedDescription)"
            installButton.isEnabled = true
            return
        }
        installStatus.stringValue = "正在准备词库（第一次大约几秒）…"
        DispatchQueue.global().async {
            Installer.prepareDictionary()
            DispatchQueue.main.async {
                // 交给装好的那份显示设置窗口，自己退出（自己开着会挡住系统启动装好的那份）
                Installer.openInstalled { error in
                    guard let error else { NSApp.terminate(nil); return }
                    self.installStatus.textColor = .systemOrange
                    self.installStatus.stringValue = "已装好，但没能启动它（\(error.localizedDescription)）。"
                        + "请关掉这个窗口，在「系统设置 → 键盘 → 输入法」里添加「Mixime 混输」。"
                }
            }
        }
    }

    static let listManualText = "还要手动加一下：点下面的「打开键盘设置」，在「输入法」那一行点「编辑…」，"
        + "再点左下角的「+」，在「简体中文」里选「Mixime 混输」，点「添加」。"

    /// 欢迎窗口：还没加进输入法列表就试着启用一次，之后每秒看一次状态，直到加好
    private func startListCheck() {
        listCheckStarted = Date()
        tryEnableOnce()
        refreshListStatus()
        listTimer?.invalidate()
        guard !previewOnly else { return }
        listTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refreshListStatus() }
    }

    /// 还没加进列表、系统已经列得出 Mixime 时，启用一次（刚注册完可能还列不出来，那就等列出来再试）
    private func tryEnableOnce() {
        guard !previewOnly && enableTriedAt == nil && !Installer.added() && !Installer.sources().isEmpty else { return }
        enableTriedAt = Date()
        Installer.enableIfNeeded()
    }

    private func refreshListStatus() {
        tryEnableOnce()
        let added = Installer.added()
        if added {
            listStatus.textColor = .systemGreen
            listStatus.stringValue = "✓ 已加进输入法列表。按 🌐 键或点菜单栏的输入法图标，就能切换到「Mixime 混输」。"
            listButton.isEnabled = false
            listTimer?.invalidate()
        } else if !previewOnly && (enableTriedAt.map { Date().timeIntervalSince($0) < 30 }
                                   ?? (Date().timeIntervalSince(listCheckStarted) < 15)) {
            listStatus.textColor = .secondaryLabelColor
            listStatus.stringValue = "正在加进输入法列表…系统弹窗问是否允许时，请点「允许」。"
            listButton.isEnabled = false
            return
        } else {
            listStatus.textColor = .systemOrange
            listStatus.stringValue = askQuitSettings
                ? "「系统设置」没有退出。请先在系统设置里按 ⌘Q 完全退出，再点一次「打开键盘设置」。" : Self.listManualText
            listButton.isEnabled = true
        }
        // 状态变了才记日志：加没加进去、没加进去时各个输入源的样子
        if !previewOnly && loggedListState != added {
            loggedListState = added
            Log.write(added ? "install: in the input source list"
                            : "install: not in the input source list yet" + Installer.sources().map { "\n  " + Installer.describe($0) }.joined())
        }
    }

    @objc private func openKeyboardSettings() {
        askQuitSettings = false
        listButton.isEnabled = false
        Installer.openKeyboardSettings { [weak self] opened in
            self?.askQuitSettings = !opened
            self?.refreshListStatus()
        }
    }

    @objc private func openKeysPage() {
        NSWorkspace.shared.open(URL(string: "https://platform.openai.com/api-keys")!)
    }

    @objc private func openClaudeKeysPage() {
        NSWorkspace.shared.open(URL(string: "https://platform.claude.com/")!)
    }

    @objc private func saveKey() { save(.openai) }
    @objc private func saveClaudeKey() { save(.claude) }

    private func save(_ kind: KeyStore.Kind) {
        let c = controls(kind)
        let key = c.field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            c.status.textColor = .systemRed
            c.status.stringValue = "请先粘贴 key。"
            return
        }
        c.save.isEnabled = false
        c.status.textColor = .secondaryLabelColor
        c.status.stringValue = "正在验证…"
        Task { @MainActor in
            let problem = await KeyStore.validate(key, kind)
            c.save.isEnabled = true
            if let problem, problem != "网络不通，没能验证" {
                c.status.textColor = .systemRed
                c.status.stringValue = problem
                return
            }
            let status = KeyStore.save(key, kind)
            guard status == errSecSuccess else {
                c.status.textColor = .systemRed
                c.status.stringValue = "存进钥匙串失败（\(status)）"
                return
            }
            c.field.stringValue = ""
            c.delete.isEnabled = true
            // 当前用的不是这种 key 的模型时，告诉用户去菜单里切
            let inUse = Engine.shared.settings.endpoint.keyKind == kind
            c.status.textColor = problem == nil ? .systemGreen : .systemOrange
            c.status.stringValue = problem == nil
                ? (inUse ? "✓ key 可以用，已保存。现在打字停顿一下，第 1 个候选就会出现 AI 结果。"
                         : "✓ key 可以用，已保存。在输入法菜单里选「\(kind == .claude ? "Claude Opus" : "luna / terra")」就会用它。")
                : "网络不通，没能验证，先保存了。联网后打字试试有没有 AI 候选。"
            Log.write(kind == .claude ? "claude api key saved" : "api key saved")
        }
    }

    @objc private func testCustom() {
        let base = baseField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = modelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let typedKey = customKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard base.hasPrefix("http"), !model.isEmpty else {
            customStatus.textColor = .systemRed
            customStatus.stringValue = "请填接口地址（http 开头）和模型名。"
            return
        }
        guard let key = typedKey.isEmpty ? KeyStore.read(.custom) : typedKey else {
            customStatus.textColor = .systemRed
            customStatus.stringValue = "请填这个服务的 API Key。"
            return
        }
        let style = stylePopup.indexOfSelectedItem == 1 ? "responses" : "chat"
        let ep = Endpoint(baseURL: base, style: style, model: model, effort: Engine.shared.settings.customEffort,
                          authHeader: Engine.shared.settings.customAuthHeader, keyKind: .custom)
        testButton.isEnabled = false
        customStatus.textColor = .secondaryLabelColor
        customStatus.stringValue = "正在测试：让它转换一句 nihao …"
        Task { @MainActor in
            defer { testButton.isEnabled = true }
            do {
                let r = try await Engine.shared.convert(raw: "nihao", ctx: InputContext(app: "", history: "", beforeCursor: ""),
                                                        endpoint: ep, key: key)
                if !typedKey.isEmpty { _ = KeyStore.save(typedKey, .custom) }
                Engine.shared.updateConfig(["provider": "custom", "custom_base_url": base,
                                            "custom_api_style": style, "custom_model": model])
                customKeyField.stringValue = ""
                customStatus.textColor = .systemGreen
                customStatus.stringValue = "✓ 连接成功：nihao →「\(r.text)」（\(Int(r.latencyMs)) 毫秒）。现在改用这个服务了。"
                Log.write("custom endpoint saved (\(style))")
            } catch {
                customStatus.textColor = .systemRed
                customStatus.stringValue = "没连上：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
            }
        }
    }

    @objc private func useOfficial() {
        Engine.shared.updateConfig(["provider": "openai"])
        customStatus.textColor = .secondaryLabelColor
        customStatus.stringValue = "已改回官方服务（\(Engine.shared.settings.model)）。"
    }

    @objc private func deleteKey() { deleteSaved(.openai) }
    @objc private func deleteClaudeKey() { deleteSaved(.claude) }

    private func deleteSaved(_ kind: KeyStore.Kind) {
        KeyStore.delete(kind)
        refreshKeyStatus()
        controls(kind).status.stringValue = "已删除。用这种 key 的模型不会再有 AI 候选，只有 Rime 的候选。"
    }

    func windowWillClose(_ notification: Notification) {
        listTimer?.invalidate()
        // 双击打开的安装程序，关窗就退出；装好的那份（输入法）打开的窗口，关掉就行
        if mode == .install && !Installer.runningInstalledCopy { NSApp.terminate(nil) }
    }
}
