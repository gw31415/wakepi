// wakepi (Mac に USB キーボードとして挿す Pi Zero W) が「疎通 OK」の間だけ、
// スリープ・ディスプレイオフ後の画面ロックを無効にする。Claude.ai から Pi 経由で Mac を起こしてすぐ computer use を使うため。
//
// 疎通の判定は Pi 側だけが知っている (Pi の /etc/wakepi/ready-check)。Pi は判定結果をベンダー定義の HID
// (8 バイトの入力レポート: [版=1, 状態 0=準備中 1=疎通OK 2=失敗, 番号, 0...]) で 5 秒ごとに送り、
// このアプリはそれを読むだけで、ネットワークや Tailscale のことは知らない。
//
// sysadminctl -screenLock は変更のたびにログインパスワードを求める (root でも Touch ID でも通らない)。
// パスワードはこのアプリが作ったキーチェーン項目に置く。項目の ACL にはこのアプリしか入らないので、
// `security find-generic-password` など他のプログラムが読もうとするとユーザーに許可を求める。
// hardened runtime で署名し、デバッガでの読み取りも防ぐ。パスワードは sysadminctl の標準入力に渡し、引数に載せない。

import AppKit
import IOKit
import IOKit.hid
import IOKit.usb
import UserNotifications

// 調整値は defaults で上書きできる (例: defaults write dev.mise.wakepi-screenlock restoreGrace -int 120)
let settings = UserDefaults.standard
func seconds(_ key: String, _ fallback: TimeInterval) -> TimeInterval {
    settings.object(forKey: key) == nil ? fallback : settings.double(forKey: key)
}
let keychainService = "dev.mise.wakepi-screenlock"
let keychainAccount = NSUserName()
// wakepi の USB ガジェット (Pi の /usr/local/sbin/hidgadget.sh)
let vendorID = 0x1d6b
let productID = 0x0104
let productName = "wakepi keyboard"
let statusUsagePage = 0xFF00
// 状態のレポートがこれより長く届かなければ、届いていないものとして扱う (Pi は 5 秒ごとに送る)
let statusStale = seconds("statusStale", 20)
// 疎通 OK でない状態がこれだけ続いたらロックを戻す。Pi の再起動 (キーボードとして現れるまで約 35 秒) や
// ネットワークの一時的な切断では戻さない
let restoreGrace = seconds("restoreGrace", 60)
// ロックを外す直前の設定 ("immediate" か秒数)。戻すときに使う。覚えていなければ 300 秒
var restoreTarget: String {
    get { settings.string(forKey: "restoreTarget") ?? "300" }
    set { settings.set(newValue, forKey: "restoreTarget") }
}

func log(_ message: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    print("\(f.string(from: Date())) \(message)")
    fflush(stdout)
}

// MARK: - 通知

// UserNotifications はバンドル (.app) から動かしたときだけ使える。ビルドタスクが .app に包む
func notify(_ title: String, _ body: String) {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    UNUserNotificationCenter.current().add(
        UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
}

// MARK: - キーチェーン

func loadPassword() -> String? {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: keychainService,
        kSecAttrAccount as String: keychainAccount,
        kSecReturnData as String: true,
    ]
    var out: AnyObject?
    guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
          let data = out as? Data else { return nil }
    return String(data: data, encoding: .utf8)
}

func savePassword(_ password: String) {
    deletePassword()
    let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: keychainService,
        kSecAttrAccount as String: keychainAccount,
        kSecAttrLabel as String: "wakepi-screenlock (macOS login password)",
        kSecValueData as String: Data(password.utf8),
    ]
    let status = SecItemAdd(item as CFDictionary, nil)
    if status != errSecSuccess { log("keychain: save failed (\(status))") }
}

func deletePassword() {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: keychainService,
        kSecAttrAccount as String: keychainAccount,
    ]
    SecItemDelete(query as CFDictionary)
}

func askPassword(_ message: String) -> String? {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "wakepi"
    alert.informativeText = message
    alert.addButton(withTitle: "OK")
    alert.addButton(withTitle: "キャンセル")
    let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return nil }
    return field.stringValue
}

// MARK: - sysadminctl

func sysadminctl(_ args: [String], stdin: String? = nil) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/sysadminctl")
    p.arguments = args
    let outPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = outPipe
    let inPipe = Pipe()
    p.standardInput = inPipe
    do { try p.run() } catch { return "" }
    if let stdin { inPipe.fileHandleForWriting.write(Data((stdin + "\n").utf8)) }
    try? inPipe.fileHandleForWriting.close()
    let out = outPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: out, encoding: .utf8) ?? ""
}

/// 今の設定: "off"、"immediate"、秒数のどれか
func currentLockSetting() -> String {
    let out = sysadminctl(["-screenLock", "status"])
    if out.contains("screenLock is off") { return "off" }
    if out.contains("delay is immediate") { return "immediate" }
    if let r = out.range(of: #"delay is (\d+) seconds"#, options: .regularExpression) {
        return out[r].split(separator: " ")[2].description
    }
    return "300"
}

// evaluate() が 2 秒ごとに見るので、sysadminctl を毎回起動しないよう 30 秒だけ覚える。切り替えたら読み直す
var lockCache: (off: Bool, at: Date)?
func lockIsOff(fresh: Bool = false) -> Bool {
    if !fresh, let c = lockCache, Date().timeIntervalSince(c.at) < 30 { return c.off }
    let setting = currentLockSetting()
    if setting != "off" { restoreTarget = setting }
    lockCache = (setting == "off", Date())
    return setting == "off"
}

/// target: "off" か秒数。成功したら true
func setLock(_ target: String, password: String) -> Bool {
    _ = sysadminctl(["-screenLock", target, "-password", "-"], stdin: password)
    return lockIsOff(fresh: true) == (target == "off")
}

func describe(_ target: String) -> String { target == "immediate" ? "すぐ" : "\(target) 秒後" }

func notifyApplied(_ target: String) {
    if target == "off" {
        notify("wakepi 疎通 OK", "スリープ後に画面をロックしない設定にしました。")
    } else {
        notify("wakepi 待機解除", "画面ロック (\(describe(target))) を元に戻しました。")
    }
}

/// lockOff: ロックを外すか。キャンセルしたら false を返し、呼び出し側は次の状態変化まで聞き直さない
@discardableResult
func applyLock(off lockOff: Bool, reason: String) -> Bool {
    let target = lockOff ? "off" : restoreTarget
    if lockIsOff() == lockOff { return true }
    if let saved = loadPassword() {
        if setLock(target, password: saved) { log("screenLock -> \(target)"); notifyApplied(target); return true }
        log("saved password rejected; asking again")
        deletePassword()
    }
    var message = "\(reason)ログインパスワードを入力してください (キーチェーンに保存し、次からは聞きません)。"
    for _ in 0..<3 {
        guard let pw = askPassword(message) else {
            log("canceled (\(target))")
            notify("wakepi", "画面ロックの切り替えをキャンセルしました。次に状態が変わるまで変えません。")
            return false
        }
        if setLock(target, password: pw) {
            savePassword(pw)
            log("screenLock -> \(target) (password saved)")
            notifyApplied(target)
            return true
        }
        message = "パスワードが違います。もう一度入力してください。"
    }
    log("gave up (\(target))")
    notify("wakepi", "パスワードが通らず、画面ロックを切り替えられませんでした。")
    return false
}

// MARK: - 状態

enum PiState: Equatable {
    case absent // USB に無い
    case preparing
    case ready
    case failed

    var label: String {
        switch self {
        case .absent: return "未接続"
        case .preparing: return "準備中"
        case .ready: return "疎通 OK"
        case .failed: return "疎通失敗"
        }
    }

    var symbol: String {
        switch self {
        case .absent, .preparing: return "hourglass"
        case .ready: return "checkmark.circle"
        case .failed: return "exclamationmark.triangle"
        }
    }
}

final class StatusBar: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let stateLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let lockLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    override init() {
        super.init()
        // Dimble などのメニューバー管理アプリは、アプリと説明文 (と autosaveName) でアイコンを見分ける。
        // どちらも状態によらず固定し、状態はツールチップとメニューで示す
        item.autosaveName = "wakepi"
        item.button?.setAccessibilityLabel("wakepi")
        let menu = NSMenu()
        menu.addItem(stateLine)
        menu.addItem(lockLine)
        menu.addItem(.separator())
        let forget = NSMenuItem(title: "保存したパスワードを削除", action: #selector(forgetPassword), keyEquivalent: "")
        forget.target = self
        menu.addItem(forget)
        item.menu = menu
        show(.absent)
    }

    // 隠すときも isVisible は使わない (アイコンの実体が作り直され、管理アプリが配置を見失う)。幅を 0 にする
    func show(_ state: PiState) {
        item.length = state == .absent ? 0 : NSStatusItem.squareLength
        item.button?.image = state == .absent ? nil : NSImage(systemSymbolName: state.symbol, accessibilityDescription: "wakepi")
        item.button?.toolTip = "wakepi: \(state.label)"
        stateLine.title = "wakepi: \(state.label)"
        lockLine.title = lockIsOff() ? "画面ロック: しない" : "画面ロック: \(describe(restoreTarget))"
    }

    @objc private func forgetPassword() {
        deletePassword()
        log("password deleted from menu")
        notify("wakepi", "保存したパスワードを削除しました。次の切り替えで聞き直します。")
    }
}

final class Controller {
    private let statusBar = StatusBar()
    private var port: IONotificationPortRef?
    private var added: io_iterator_t = 0
    private var removed: io_iterator_t = 0
    private let hid = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private let reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)

    private var usbPresent = false
    private var lastReport: (state: UInt8, at: Date)?
    private var shown: PiState = .absent
    private var notReadySince: Date?
    // キャンセルされた向き。次に状態が変わるまで聞き直さない
    private var declined: Bool?

    // MARK: USB の挿し抜き (キーボードのデバイスで見る)

    private func usbMatching() -> CFDictionary {
        let d = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
        d["idVendor"] = vendorID
        d["idProduct"] = productID
        d["USB Product Name"] = productName
        return d
    }

    @discardableResult
    private func drain(_ it: io_iterator_t) -> Int {
        var n = 0
        while case let s = IOIteratorNext(it), s != 0 { IOObjectRelease(s); n += 1 }
        return n
    }

    private func usbConnectedNow() -> Bool {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, usbMatching(), &it) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(it) }
        return drain(it) > 0
    }

    func start() {
        port = IONotificationPortCreate(kIOMainPortDefault)
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .defaultMode)
        let me = Unmanaged.passUnretained(self).toOpaque()
        IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, usbMatching(), { ctx, it in
            let c = Unmanaged<Controller>.fromOpaque(ctx!).takeUnretainedValue()
            if c.drain(it) > 0 { c.usbChanged(true) }
        }, me, &added)
        IOServiceAddMatchingNotification(port, kIOTerminatedNotification, usbMatching(), { ctx, it in
            let c = Unmanaged<Controller>.fromOpaque(ctx!).takeUnretainedValue()
            if c.drain(it) > 0 { c.usbChanged(false) }
        }, me, &removed)
        drain(added)
        drain(removed)
        usbPresent = usbConnectedNow()
        log(usbPresent ? "wakepi connected" : "wakepi not connected")

        // 状態の口 (ベンダー定義 HID) の入力レポートを読む
        IOHIDManagerSetDeviceMatching(hid, [
            kIOHIDVendorIDKey: vendorID,
            kIOHIDProductIDKey: productID,
            kIOHIDPrimaryUsagePageKey: statusUsagePage,
        ] as CFDictionary)
        IOHIDManagerRegisterDeviceMatchingCallback(hid, { ctx, _, _, device in
            let c = Unmanaged<Controller>.fromOpaque(ctx!).takeUnretainedValue()
            c.attach(device)
        }, me)
        IOHIDManagerScheduleWithRunLoop(hid, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let r = IOHIDManagerOpen(hid, IOOptionBits(kIOHIDOptionsTypeNone))
        if r != kIOReturnSuccess { log("IOHIDManagerOpen failed: \(r)") }

        // スリープ中は Pi の状態を読めない。起きた直後に「20 秒以上届いていない」と判定して一瞬「疎通失敗」に
        // ならないよう、最後の状態を起きた時刻に受け取ったことにする (Pi は 5 秒ごとに送るので、すぐ上書きされる)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, let r = self.lastReport else { return }
            log("system woke; restarting the status timeout")
            self.lastReport = (r.state, Date())
            self.evaluate()
        }

        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.evaluate() }
        evaluate()
    }

    private func attach(_ device: IOHIDDevice) {
        log("status channel attached")
        let me = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, reportBuffer, 64, { ctx, _, _, _, _, report, length in
            guard length >= 3, report[0] == 1 else { return }
            let c = Unmanaged<Controller>.fromOpaque(ctx!).takeUnretainedValue()
            c.lastReport = (report[1], Date())
            c.evaluate()
        }, me)
    }

    private func usbChanged(_ present: Bool) {
        usbPresent = present
        log(present ? "wakepi connected" : "wakepi disconnected")
        if !present { lastReport = nil }
        evaluate()
    }

    // MARK: 判定

    private func currentState() -> PiState {
        guard usbPresent else { return .absent }
        guard let r = lastReport else { return .preparing }
        if Date().timeIntervalSince(r.at) > statusStale { return .failed }
        switch r.state {
        case 1: return .ready
        case 2: return .failed
        default: return .preparing
        }
    }

    private func evaluate() {
        let state = currentState()
        if state != shown {
            log("state \(shown.label) -> \(state.label)")
            shown = state
            declined = nil
        }
        statusBar.show(state)

        if state == .ready {
            notReadySince = nil
            if declined != true, !applyLock(off: true, reason: "wakepi の疎通を確認しました。スリープ後に画面をロックしない設定にします。") {
                declined = true
            }
            statusBar.show(state)
            return
        }
        let since = notReadySince ?? Date()
        notReadySince = since
        guard Date().timeIntervalSince(since) >= restoreGrace, lockIsOff(), declined != false else { return }
        let reason = state == .absent
            ? "wakepi が外れました。画面ロック (\(describe(restoreTarget))) を元に戻します。"
            : "wakepi の疎通が取れません (\(state.label))。画面ロック (\(describe(restoreTarget))) を元に戻します。"
        if !applyLock(off: false, reason: reason) { declined = false }
        statusBar.show(state)
    }
}

if CommandLine.arguments.dropFirst().first == "forget" {
    deletePassword()
    print("deleted the saved password")
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
    if !granted { log("notifications not authorized") }
}
let controller = Controller()
controller.start()
app.run()
