// iAP2Loc — 原生 macOS 外壳
//
// 职责：
//   1. 启动内置的 iap2loc 后端进程（serve 模式，监听 127.0.0.1:8737）
//   2. 自动用内置 MFi 身份建好会话，等到 auth=True（"打开即连"）
//   3. 把控制页面装进一个真正的 Mac 窗口（WKWebView）
//   4. 记住上次的坐标，启动后自动恢复
//   5. 关窗 / Cmd+Q → 杀掉后端进程，一切归零
//
// 设计原则：后端进程的生命周期严格由本 app 的生命周期决定，
// 绝不留下"关了窗口但服务还在跑"的残留。

import AppKit
import IOBluetooth
import WebKit

// MARK: - 常量

let kPort = 8737
let kDefaultMac = "C8:D0:83:94:1E:CD"
let kAppDefaultPoint: (Double, Double) = (31.2304, 121.4737)   // iap2loc 内置默认点

func supportDir() -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let dir = base.appendingPathComponent("iAP2Loc", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

func log(_ message: String) {
    let line = "\(Date().formatted(date: .omitted, time: .standard)) \(message)\n"
    let url = supportDir().appendingPathComponent("shell.log")
    if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
       let size = attrs[.size] as? Int, size > 512 * 1024 {
        try? "".write(to: url, atomically: true, encoding: .utf8)
    }
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(line.data(using: .utf8)!)
        try? handle.close()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - HTTP 小工具

enum Http {
    static func request(_ path: String, method: String = "GET", body: [String: Any]? = nil,
                        timeout: TimeInterval = 5) -> [String: Any]? {
        guard let url = URL(string: "http://127.0.0.1:\(kPort)\(path)") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let body, let data = try? JSONSerialization.data(withJSONObject: body) {
            req.httpBody = data
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let sem = DispatchSemaphore(value: 0)
        var result: [String: Any]?
        URLSession.shared.dataTask(with: req) { data, _, _ in
            if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                result = obj
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 2)
        return result
    }

    static func state() -> [String: Any]? { request("/api/state") }

    static func alive() -> Bool { state() != nil }
}

// MARK: - 坐标持久化

enum TargetStore {
    static var fileURL: URL { supportDir().appendingPathComponent("last-target.json") }

    static func load() -> [String: Any]? {
        guard let data = try? Data(contentsOf: fileURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["mode"] as? String) == "point" else { return nil }
        return obj
    }

    static func save(_ target: [String: Any]) {
        guard (target["mode"] as? String) == "point",
              let lat = target["latitude"] as? Double,
              let lon = target["longitude"] as? Double else { return }

        // 不要把 app 内置默认点当用户设置存下来
        if abs(lat - kAppDefaultPoint.0) < 1e-6, abs(lon - kAppDefaultPoint.1) < 1e-6,
           let saved = load(),
           let slat = saved["latitude"] as? Double, let slon = saved["longitude"] as? Double,
           abs(slat - lat) > 1e-9 || abs(slon - lon) > 1e-9 {
            return
        }

        let keys = ["mode", "latitude", "longitude", "altitude", "accuracy", "jitterMeters",
                    "jitterAccuracy", "accuracyMin", "accuracyMax", "jitterAltitude",
                    "altitudeMin", "altitudeMax", "quality", "satellites"]
        var snap: [String: Any] = [:]
        for key in keys { if let v = target[key] { snap[key] = v } }
        if let data = try? JSONSerialization.data(withJSONObject: snap, options: [.prettyPrinted]) {
            try? data.write(to: fileURL)
        }
    }

    static func restore(into current: [String: Any]) -> Bool {
        guard let saved = load(),
              let slat = saved["latitude"] as? Double, let slon = saved["longitude"] as? Double,
              let clat = current["latitude"] as? Double, let clon = current["longitude"] as? Double else { return false }
        if abs(slat - clat) < 1e-9, abs(slon - clon) < 1e-9 { return false }
        var payload = saved
        payload["rate"] = 250
        if let r = Http.request("/api/target", method: "POST", body: payload, timeout: 8),
           (r["ok"] as? Bool) == true {
            log("已恢复上次坐标 \(slat), \(slon)")
            return true
        }
        return false
    }
}

// MARK: - 后端进程

final class Backend {
    private var process: Process?
    private(set) var pid: Int32 = 0

    var binaryURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/iap2loc-backend") }
    var identityDir: URL { Bundle.main.resourceURL!.appendingPathComponent("identity") }
    var mac: String {
        UserDefaults.standard.string(forKey: "targetMac") ?? kDefaultMac
    }

    /// 清理可能残留的同名进程与旧版 app，保证端口归本实例独占。
    private func killStrays() {
        for pattern in ["MacOS/iap2loc-backend", "/Applications/iap2loc.app/Contents/MacOS/iap2loc"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            p.arguments = ["-f", pattern]
            try? p.run()
            p.waitUntilExit()
        }
    }

    func start() throws {
        killStrays()

        guard FileManager.default.isExecutableFile(atPath: binaryURL.path) else {
            throw NSError(domain: "iAP2Loc", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "内置后端缺失：\(binaryURL.path)"])
        }

        let p = Process()
        p.executableURL = binaryURL
        p.arguments = [
            "serve",
            "--port", String(kPort),
            "--fixed-identity",   // 不轮换配件身份
            "--fixed-adapter",    // 绝不改动蓝牙地址
        ]
        p.currentDirectoryURL = supportDir()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice

        // 后端如果在启动时就死了，这里能看出来
        var env = ProcessInfo.processInfo.environment
        env["IAP2LOC_NO_BROWSER"] = "1"
        p.environment = env

        try p.run()
        process = p
        pid = p.processIdentifier
        log("后端已启动 pid=\(pid)")
    }

    func waitUntilReady(timeout: TimeInterval = 25) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let p = process, !p.isRunning { return false }
            if Http.alive() { return true }
            Thread.sleep(forTimeInterval: 0.4)
        }
        return false
    }

    /// 建会话并等认证通过
    func ensureSession() -> Bool {
        guard let state = Http.state() else { return false }
        let sessions = state["sessions"] as? [[String: Any]] ?? []
        let mine = sessions.filter { (($0["address"] as? String) ?? "").uppercased() == mac.uppercased() }

        if mine.contains(where: { ($0["authenticated"] as? Bool) == true }) {
            log("会话已存在且已认证")
            return true
        }

        for s in mine {
            if let id = s["id"] as? String {
                _ = Http.request("/api/sessions/remove", method: "POST", body: ["id": id], timeout: 10)
            }
        }
        Thread.sleep(forTimeInterval: 0.6)

        let payload: [String: Any] = [
            "transport": "bt",
            "mac": mac,
            "identity": identityDir.path,
            "rate": 250,
        ]
        let rsp = Http.request("/api/sessions", method: "POST", body: payload, timeout: 30)
        if (rsp?["ok"] as? Bool) != true {
            let err = (rsp?["error"] as? String) ?? "无响应"
            log("建会话失败：\(err)")
            return false
        }

        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.4)
            guard let st = Http.state() else { continue }
            let list = st["sessions"] as? [[String: Any]] ?? []
            if list.contains(where: {
                ((($0["address"] as? String) ?? "").uppercased() == mac.uppercased())
                && ($0["authenticated"] as? Bool) == true
            }) {
                log("会话已认证")
                return true
            }
        }
        log("会话未在 12 秒内认证完成")
        return false
    }

    func stop() {
        if let p = process, p.isRunning {
            p.terminate()
            let deadline = Date().addingTimeInterval(3)
            while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        process = nil
        pid = 0
        // 兜底：确保没有残留
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-f", "MacOS/iap2loc-backend"]
        try? p.run()
        p.waitUntilExit()
        log("后端已停止")
    }
}

// MARK: - 应用

final class AppDelegate: NSObject, NSApplicationDelegate, NSToolbarDelegate {
    private var window: NSWindow!
    private var webView: WKWebView!
    private var backend = Backend()
    private var statusLabel: NSTextField?
    private var wizardRunning = false

    private var monitor: DispatchSourceTimer?
    private let monitorQueue = DispatchQueue(label: "iAP2Loc.monitor")
    private var attempting = false
    private var lastAttempt = Date.distantPast

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        buildWindow()
        NSApp.activate(ignoringOtherApps: true)

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try self.backend.start()
            } catch {
                DispatchQueue.main.async { self.fail(error.localizedDescription) }
                return
            }

            guard self.backend.waitUntilReady() else {
                DispatchQueue.main.async { self.fail("控制服务没能在 25 秒内就绪") }
                return
            }
            _ = self.backend.ensureSession()

            // 恢复上次坐标
            if let st = Http.state(), let target = st["target"] as? [String: Any] {
                _ = TargetStore.restore(into: target)
            }

            DispatchQueue.main.async {
                self.loadPage()
                self.startMonitor()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor?.cancel()
        monitor = nil
        backend.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    // MARK: UI

    private func buildMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 iAP2Loc",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 iAP2Loc", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        let connectItem = NSMenuItem(title: "连接 iPhone（引导）", action: #selector(guidedConnect), keyEquivalent: "r")
        connectItem.target = self
        appMenu.addItem(connectItem)
        let discoItem = NSMenuItem(title: "断开所有会话", action: #selector(disconnectAll), keyEquivalent: "d")
        discoItem.keyEquivalentModifierMask = NSEvent.ModifierFlags([.command, .shift])
        discoItem.target = self
        appMenu.addItem(discoItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 iAP2Loc", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        NSApp.mainMenu = mainMenu
    }

    private func buildWindow() {
        let rect = NSRect(x: 0, y: 0, width: 1180, height: 820)
        window = NSWindow(contentRect: rect,
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.delegate = self
        window.title = "iAP2 定位控制台"
        window.isReleasedWhenClosed = false

        let config = WKWebViewConfiguration()
        webView = WKWebView(frame: NSRect(origin: .zero, size: rect.size), configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.navigationDelegate = self
        webView.loadHTMLString(placeholderHTML, baseURL: nil)

        window.contentView = webView

        // 显式定位到主屏可视区域中央。不要用 setFrameAutosaveName：
        // 恢复的旧 frame 可能落在屏幕外（实测 Y=-1003，窗口完全看不见）。
        centreOnScreen(rect.size)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        buildToolbar()
    }

    // MARK: 工具栏

    private func buildToolbar() {
        let tb = NSToolbar(identifier: "main")
        tb.delegate = self
        tb.displayMode = .iconAndLabel
        tb.allowsUserCustomization = false
        window.toolbar = tb
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.statusItem, .flexibleSpace]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, .statusItem]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case .statusItem:
            let item = NSToolbarItem(itemIdentifier: id)
            let label = NSTextField(labelWithString: "未连接")
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            label.alignment = .right
            item.view = label
            item.label = "状态"
            statusLabel = label
            return item
        default:
            return nil
        }
    }

    private func setStatus(_ text: String) {
        DispatchQueue.main.async {
            self.statusLabel?.stringValue = text
        }
    }

    private func centreOnScreen(_ size: NSSize) {
        guard let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let origin = NSPoint(x: visible.midX - size.width / 2,
                            y: visible.midY - size.height / 2)
        window.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    private func loadPage() {
        guard let url = URL(string: "http://127.0.0.1:\(kPort)/") else { return }
        webView.load(URLRequest(url: url))
        window.title = "iAP2 定位控制台 — \(backend.mac)"
    }

    private func startMonitor() {
        let t = DispatchSource.makeTimerSource(queue: monitorQueue)
        t.schedule(deadline: .now() + 4, repeating: 4)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        monitor = t
    }

    /// 每 4 秒只做一件事：把当前坐标存盘。
    /// 不自动重连——会话建不起来就等你手动（菜单「连接 iPhone」⌘R，或界面里点连接）。
    private func tick() {
        guard let st = Http.state() else { return }
        if let target = st["target"] as? [String: Any] {
            TargetStore.save(target)
        }

        // 状态栏同步（不自动重连，只反映现状）
        // 不限定固定 MAC：你在下拉框里连另一台手机也照样识别
        let sessions = st["sessions"] as? [[String: Any]] ?? []
        let mine = sessions.first {
            ($0["authenticated"] as? Bool) == true && ($0["link"] as? String) == "Normal"
        }
        if !attempting {
            if let s = mine {
                let sub = (s["subscribed"] as? Bool) == true
                let who = (s["label"] as? String) ?? (s["address"] as? String) ?? "设备"
                setStatus(who + (sub ? " · 推帧中" : " · 等手机请求定位"))
            } else {
                setStatus("未连接")
            }
        }
    }

    // MARK: 两步连接向导

    /// ⌘R / 工具栏按钮：①先拉起系统蓝牙链路　②再建 iAP2 会话
    @objc private func guidedConnect() {
        guard !wizardRunning else { return }
        wizardRunning = true
        attempting = true
        setStatus("检查配对状态…")

        DispatchQueue.global(qos: .userInitiated).async {
            defer { self.wizardRunning = false; self.attempting = false }
            let mac = self.backend.mac

            // ── 步骤 0：设备是否已配对
            guard let device = IOBluetoothDevice(addressString: mac) else {
                self.setStatus("找不到该设备")
                DispatchQueue.main.async {
                    self.alert("未找到 iPhone",
                               "系统里没有 \(mac) 这台设备的记录。\n\n"
                               + "请先在「设置 → 蓝牙」里完成一次配对（需要输入确认码）。")
                    self.openBluetoothSettings()
                }
                return
            }

            guard device.isPaired() else {
                log("设备未配对")
                self.setStatus("未配对")
                DispatchQueue.main.async {
                    let a = NSAlert()
                    a.messageText = "第一步：先配对 iPhone"
                    a.informativeText = "这台 Mac 还没有和 iPhone 配对，无法建立 iAP2 链路。\n\n"
                        + "我帮你打开蓝牙设置：找到你的 iPhone → 点「连接」，"
                        + "手机上确认配对码。完成后回到这里按 ⌘R 继续。"
                    a.alertStyle = .informational
                    a.addButton(withTitle: "打开蓝牙设置")
                    a.addButton(withTitle: "取消")
                    if a.runModal() == .alertFirstButtonReturn {
                        self.openBluetoothSettings()
                    }
                }
                return
            }

            // ── 步骤 1：系统层面建立蓝牙链路
            if !device.isConnected() {
                log("步骤 1：发起蓝牙连接 \(mac)")
                self.setStatus("步骤 1/2：连接蓝牙…")
                _ = device.openConnection()

                var waited = 0.0
                while !device.isConnected() && waited < 20 {
                    Thread.sleep(forTimeInterval: 0.5)
                    waited += 0.5
                }
                if !device.isConnected() {
                    log("蓝牙连接超时")
                    self.setStatus("蓝牙未连上")
                    DispatchQueue.main.async {
                        self.alert("第一步失败：蓝牙没连上",
                                   "已配对，但 20 秒内没能建立蓝牙连接。\n\n"
                                   + "· 确认手机蓝牙开着、在 10 米内\n"
                                   + "· 手机亮屏解锁后再试\n"
                                   + "· 必要时在「设置 → 蓝牙」里手动点一次连接\n\n"
                                   + "然后按 ⌘R 重试。")
                    }
                    return
                }
                log("蓝牙链路已建立")
            } else {
                log("蓝牙已连接，跳过步骤 1")
            }

            // ── 步骤 2：iAP2 会话 + MFi 认证
            self.setStatus("步骤 2/2：建立会话…")
            let ok = self.backend.ensureSession()
            if ok {
                self.setStatus("已连接")
                log("向导完成：会话已认证")
                DispatchQueue.main.async { self.syncFormWithServer() }
            } else {
                self.setStatus("会话建立失败")
                DispatchQueue.main.async {
                    self.alert("第二步失败：会话没建起来",
                               "蓝牙链路已通，但 iAP2 会话未完成认证。\n\n"
                               + "· 确认手机已解锁过一次\n"
                               + "· 如仍失败，退出 app 重开再试\n\n"
                               + "按 ⌘R 重试。")
                }
            }
        }
    }

    private func openBluetoothSettings() {
        let urls = ["x-apple.systempreferences:com.apple.Bluetooth-settings.extension",
                    "x-apple.systempreferences:com.apple.Bluetooth"]
        for s in urls {
            if let url = URL(string: s), NSWorkspace.shared.open(url) { return }
        }
    }

    @objc private func disconnectAll() {
        DispatchQueue.global(qos: .utility).async {
            _ = Http.request("/api/stop-all", method: "POST", body: [:], timeout: 15)
            log("已停止所有会话")
        }
    }

    private func alert(_ title: String, _ body: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = body
        a.alertStyle = .warning
        a.addButton(withTitle: "好")
        a.runModal()
    }

    /// 页面加载后做两件事：
    /// 1. 把包内 MFi 身份路径预填进「MFi 密钥」，这样网页里点「连接」也会自动带身份
    /// 2. 把服务端真实坐标对齐到表单（内置表单写死的是 31.2304/121.4737）
    private func syncFormWithServer() {
        let identity = backend.identityDir.path
        var lat = "null", lon = "null"
        if let st = Http.state(), let t = st["target"] as? [String: Any],
           let la = t["latitude"] as? Double, let lo = t["longitude"] as? Double {
            lat = "\(la)"
            lon = "\(lo)"
        }

        let js = """
        (function(){
          var out=[];
          try {
            var id=document.getElementById('identity');
            if(id && !id.value){ id.value='\(identity)'; out.push('identity'); }
          } catch(e) {}
          try {
            var LA=\(lat), LO=\(lon);
            var la=document.getElementById('lat'), lo=document.getElementById('lon');
            if(LA!==null && la && lo){
              if(Math.abs(parseFloat(la.value)-LA)<1e-9 && Math.abs(parseFloat(lo.value)-LO)<1e-9){
                out.push('same');
              } else {
                la.value=LA; lo.value=LO;
                var b=document.getElementById('apply');
                if(b){ b.disabled=false; b.click(); out.push('applied'); } else out.push('set-only');
                try {
                  if (typeof map !== 'undefined' && map && map.setView) {
                    var g = (typeof S !== 'undefined' && S.datum === 'gcj' && typeof wgs2gcj === 'function')
                            ? wgs2gcj(LA, LO) : [LA, LO];
                    map.setView(g, 14);
                  }
                } catch(e) {}
              }
            }
          } catch(e) { out.push('coord-err'); }
          return out.join(',') || 'nothing';
        })();
        """
        webView.evaluateJavaScript(js) { result, error in
            log("页面初始化：\(result ?? "nil") \(error.map { "\($0)" } ?? "")")
        }
    }

    private func fail(_ message: String) {
        log("启动失败：\(message)")
        let alert = NSAlert()
        alert.messageText = "iAP2Loc 启动失败"
        alert.informativeText = message + "\n\n详细信息见：\(supportDir().appendingPathComponent("shell.log").path)"
        alert.alertStyle = .critical
        alert.addButton(withTitle: "退出")
        alert.runModal()
        NSApp.terminate(nil)
    }

    private let placeholderHTML = """
    <html><head><meta charset="utf-8"><style>
    body{background:#1c1c1e;color:#e5e5e7;font:14px -apple-system;display:flex;
         align-items:center;justify-content:center;height:100vh;margin:0}
    .box{text-align:center}
    .dot{display:inline-block;width:9px;height:9px;border-radius:50%;background:#ff9f0a;
         margin-right:8px;animation:pulse 1.2s infinite}
    @keyframes pulse{0%,100%{opacity:.3}50%{opacity:1}}
    </style></head><body><div class="box">
    <p><span class="dot"></span>正在启动定位服务…</p>
    <p style="color:#8e8e93;font-size:12px">首次启动需要几秒建立蓝牙会话</p>
    </div></body></html>
    """
}

extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        monitor?.cancel()
        monitor = nil
        NSApp.terminate(nil)
    }
}

extension AppDelegate: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        syncFormWithServer()
    }
}

extension NSToolbarItem.Identifier {
    static let statusItem = NSToolbarItem.Identifier("statusItem")
}

// MARK: - 入口

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
