// wakepi (Mac に USB キーボードとして挿す Pi Zero W) が「疎通 OK」の間だけ、
// スリープ・ディスプレイオフ後の画面ロックを無効にする。Claude.ai から Pi 経由で Mac を起こしてすぐ computer use を使うため。
//
// 疎通の判定は Pi 側だけが知っている (Pi の /etc/wakepi/ready-check)。Pi は判定結果をベンダー定義の HID
// (8 バイトの入力レポート: [版=1, 状態 0=準備中 1=疎通OK 2=失敗, 番号, 起こした回数, 0...]) で 5 秒ごとに送り、
// このアプリはそれを読むだけで、ネットワークや Tailscale のことは知らない。
//
// sysadminctl -screenLock は変更のたびにログインパスワードを求める (root でも Touch ID でも通らない)。
// パスワードはこのアプリが作ったキーチェーン項目に置く。項目の ACL にはこのアプリしか入らないので、
// `security find-generic-password` など他のプログラムが読もうとするとユーザーに許可を求める。
// hardened runtime で署名し、デバッガでの読み取りも防ぐ。パスワードは sysadminctl の標準入力に渡し、引数に載せない。

import AppKit
import IOKit
import IOKit.hid
import IOKit.pwr_mgt
import IOKit.usb
import UserNotifications

// 調整値は defaults で上書きできる (例: defaults write dev.mise.wakepi-screenlock restoreGrace -int 120)
let settings = UserDefaults.standard
func seconds(_ key: String, _ fallback: TimeInterval) -> TimeInterval {
    settings.object(forKey: key) == nil ? fallback : settings.double(forKey: key)
}
let keychainService = "dev.mise.wakepi-screenlock"
let keychainAccount = NSUserName()
// wakepi の USB ガジェット。Pi の /etc/wakepi/wakepi.conf (USB_VENDOR_ID など) と揃える
// (例: defaults write dev.mise.wakepi-screenlock usbProductID -int 260)
let vendorID = settings.object(forKey: "usbVendorID") as? Int ?? 0x1d6b
let productID = settings.object(forKey: "usbProductID") as? Int ?? 0x0104
let productName = settings.string(forKey: "usbProductName") ?? "wakepi keyboard"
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
// メニュー (メイン) と applyLock (lockQueue) の両方から読むので、lockCacheLock で守る。restoreTarget は UserDefaults なのでそのまま
var lockCache: (off: Bool, at: Date)?
let lockCacheLock = NSLock()
func lockIsOff(fresh: Bool = false) -> Bool {
    if !fresh, let c = lockCacheLock.withLock({ lockCache }), Date().timeIntervalSince(c.at) < 30 { return c.off }
    let setting = currentLockSetting()
    if setting != "off" { restoreTarget = setting }
    lockCacheLock.withLock { lockCache = (setting == "off", Date()) }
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
/// lockQueue で動かす (キーチェーンの許可待ちや sysadminctl で、暗くする・画面の状態を送る処理を止めないため)。
/// 動いている間は Controller.lockBusy が立ち、次の切り替えは始めない
let lockQueue = DispatchQueue(label: "dev.mise.wakepi-screenlock.lock")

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
        let msg = message
        guard let pw = DispatchQueue.main.sync(execute: { askPassword(msg) }) else {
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

// MARK: - 画面を暗くする (wakepi が起こしたときだけ)

// 遠隔で起こしたときは誰も見ていないので、液晶もバックライトも消す。computer use のスクリーンショットには影響しない。
// - 液晶: ガンマテーブルをほぼ 0 にする。このプロセスが終わる (落ちる) と OS が自動で元に戻す
// - バックライト: 輝度 0 (DisplayServices)。これは残るので、元の輝度を defaults に置いて起動時にも戻す
// 人が来たら両方を戻す。入力監視の許可は使わず、macOS の電源アサーションで見分ける: 物理的な入力装置を触ると
// WindowServer の UserIsActive アサーションが「…serviceID:<IORegistry の ID> …」に更新されるが、computer use
// などの合成イベントは「…nxevent … process:<名前>」になり serviceID を持たない。物理装置のうち wakepi
// (USB の VendorID/ProductID が一致するもの) は除く。
// 予備として、輝度が 0 から変わったとき (輝度キーを押したとき) も戻す。
// `wakepi-screenlock darken` で、遠隔で起こしたとき以外にも同じやり方で消せる (下の「外からの指示」)。
let darkenOnRemoteWake = settings.object(forKey: "darkenOnRemoteWake") == nil || settings.bool(forKey: "darkenOnRemoteWake")

final class Darkener {
    private typealias GetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private let getBrightness: GetBrightness?
    private let setBrightness: SetBrightness?
    private var watch: Timer?
    private let savedKey = "savedBrightness"

    var isDark: Bool { settings.object(forKey: savedKey) != nil }

    init() {
        let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
        getBrightness = dlsym(h, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: GetBrightness.self) }
        setBrightness = dlsym(h, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: SetBrightness.self) }
        // 暗くしたまま落ちていたら、輝度を戻す (ガンマは OS が戻している)
        if isDark { restore("left dark by a previous run") }
    }

    /// 画面が見えていないか。暗くしている、内蔵の画面がスリープしている、のどちらか。
    /// 内蔵の画面がスリープすると一覧から消え、代わりに仮想の画面 (ほかのアプリが作るもの) だけが残ることがあるので、
    /// 内蔵が無いときは、仮想でない画面がどれも眠っていれば消えているとみなす (蓋を閉じて外部の画面を使うときは見えている)
    var screenOff: Bool {
        if isDark { return true }
        if let d = builtinDisplay() { return CGDisplayIsAsleep(d) != 0 }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        return ids.prefix(Int(n)).allSatisfy { d in
            let virtual = CGDisplayVendorNumber(d) == 0x756e_6b6e && CGDisplayModelNumber(d) == 0x7669_7274 // "unkn" / "virt"
            return virtual || CGDisplayIsAsleep(d) != 0
        }
    }

    private func builtinDisplay() -> CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        return ids.prefix(Int(n)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    private func brightness(_ d: CGDirectDisplayID) -> Float? {
        var b: Float = -1
        guard let getBrightness, getBrightness(d, &b) == 0 else { return nil }
        return b
    }

    /// 物理的な入力装置による直近の操作 (アサーション名と更新時刻)。合成イベントや wakepi の操作なら nil
    private func lastHumanActivity() -> (name: String, at: Date)? {
        var out: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&out) == kIOReturnSuccess, let byPid = out?.takeRetainedValue() as? [AnyHashable: [[String: Any]]] else { return nil }
        for list in byPid.values {
            for a in list where a["AssertType"] as? String == "UserIsActive" {
                guard let name = a["AssertName"] as? String, let id = serviceID(in: name), !isWakepi(id),
                      let at = a["AssertTimeoutUpdateTime"] as? Date ?? a["AssertStartWhen"] as? Date else { continue }
                return (name, at)
            }
        }
        return nil
    }

    private func serviceID(in name: String) -> UInt64? {
        guard let r = name.range(of: #"serviceID:([0-9a-fA-F]+)"#, options: .regularExpression) else { return nil }
        return UInt64(name[r].dropFirst("serviceID:".count), radix: 16)
    }

    /// IORegistry の ID から装置をたどり、USB の VendorID/ProductID が wakepi のものか見る
    private func isWakepi(_ id: UInt64) -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        func number(_ key: String) -> Int? {
            IORegistryEntrySearchCFProperty(service, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                                            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? Int
        }
        let v = number(kIOHIDVendorIDKey) ?? number("idVendor")
        let p = number(kIOHIDProductIDKey) ?? number("idProduct")
        return v == vendorID && p == productID
    }

    /// 何で暗くしたか。遠隔で起こしたときの分だけ、wakepi の状態 (疎通失敗・人が起こした) でも戻す
    enum Cause { case remoteWake, request }
    private(set) var cause: Cause?

    /// 暗くできたら nil、できなければ理由
    @discardableResult
    func darken(_ cause: Cause) -> String? {
        if isDark { return nil }
        if cause == .remoteWake, !darkenOnRemoteWake { return "darkenOnRemoteWake is false" }
        guard let d = builtinDisplay() else { return "no built-in display" }
        guard let setBrightness, let b = brightness(d) else { return "brightness unavailable" }
        settings.set(b, forKey: savedKey)
        self.cause = cause
        // 全部 0 のテーブルは適用されないことがあるので、ほぼ 0 にする
        let n = 256
        let t = (0..<n).map { CGGammaValue($0) / CGGammaValue(n - 1) / 1024 }
        CGSetDisplayTransferByTable(d, UInt32(n), t, t, t)
        _ = setBrightness(d, 0)
        log("darkened (\(cause == .remoteWake ? "remote wake" : "requested")); saved brightness \(b)")
        // 手で打って呼んだときは Return を離した操作などが少し遅れて届くので、最初の 1 秒は基準を取り直す
        let settle = Date().addingTimeInterval(cause == .request ? 1 : 0)
        var baseline = lastHumanActivity()
        watch = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let h = self.lastHumanActivity()
            if Date() < settle {
                baseline = h
            } else if let h, h.name != baseline?.name || h.at != baseline?.at {
                self.restore("touched: \(h.name)")
            } else if let b = self.brightness(d), b > 0.001 {
                self.restore("brightness changed to \(b)")
            }
        }
        return nil
    }

    func restore(_ reason: String) {
        guard isDark else { return }
        watch?.invalidate(); watch = nil
        cause = nil
        CGDisplayRestoreColorSyncSettings()
        let saved = settings.float(forKey: savedKey)
        if let d = builtinDisplay(), let setBrightness { _ = setBrightness(d, saved) }
        settings.removeObject(forKey: savedKey)
        log("restored screen (\(reason)); brightness \(saved)")
    }

    /// 遠隔で起こして暗くしたときだけ戻す。頼まれて暗くしたものは、人の操作か restore の指示まで残す
    func restoreRemoteWake(_ reason: String) {
        if cause == .remoteWake { restore(reason) }
    }
}

// MARK: - 外からの指示 (wakepi-screenlock darken / restore / status)

// 常駐しているプロセスに分散通知で頼む。ガンマはそれを設定したプロセスが終わると OS が戻すので、
// 呼んだコマンド自身ではなく常駐側が暗くする。指示: object = "<コマンド> <id>"、返事: object = "<id> <結果>"
let commandNotification = Notification.Name("dev.mise.wakepi-screenlock.command")
let replyNotification = Notification.Name("dev.mise.wakepi-screenlock.reply")

/// コマンドとして呼ばれたとき: 常駐側に頼み、返事を表示して終わる
func sendCommand(_ command: String) -> Never {
    let center = DistributedNotificationCenter.default()
    let id = UUID().uuidString
    var answer: String?
    center.addObserver(forName: replyNotification, object: nil, queue: .main) { n in
        guard let o = n.object as? String, o.hasPrefix(id + " ") else { return }
        answer = String(o.dropFirst(id.count + 1))
    }
    center.postNotificationName(commandNotification, object: "\(command) \(id)", userInfo: nil, deliverImmediately: true)
    let deadline = Date().addingTimeInterval(3)
    while answer == nil, Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
    guard let answer else {
        FileHandle.standardError.write(Data("wakepi-screenlock: no answer (is the launchd agent dev.mise.wakepi-screenlock running?)\n".utf8))
        exit(2)
    }
    if answer.hasPrefix("error: ") {
        FileHandle.standardError.write(Data("wakepi-screenlock: \(answer.dropFirst(7))\n".utf8))
        exit(1)
    }
    print(answer)
    exit(0)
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

final class Controller: NSObject {
    private let statusBar = StatusBar()
    private var port: IONotificationPortRef?
    private var added: io_iterator_t = 0
    private var removed: io_iterator_t = 0
    private let hid = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private let reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)

    private var usbPresent = false
    private var lastReport: (state: UInt8, at: Date)?
    private let darkener = Darkener()
    // 状態レポートの 4 バイト目 (wakepi が起こした回数)。スリープ前の値と比べて、起きた理由を見分ける
    private var lastWakeCount: UInt8?
    private var wakeCountAtSleep: UInt8?
    private var wakeCheckDeadline: Date?
    private var shown: PiState = .absent
    // 状態の口。Mac → Pi の出力レポートで画面の状態を知らせる ([版=1, 画面 1=つく 2=消えている, 0...])
    private var statusDevice: IOHIDDevice?
    private var screenSent: UInt8?
    private var screenSendFailed = false
    private var notReadySince: Date?
    // キャンセルされた向き。次に状態が変わるまで聞き直さない
    private var declined: Bool?
    /// lockQueue で applyLock が動いている。その間は画面ロックの判断を飛ばす
    private var lockBusy = false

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
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.wakeCountAtSleep = self?.lastWakeCount
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            // 起きた直後のレポートで起こした回数が増えていれば wakepi が起こした。Pi は増えたらすぐ送るので 10 秒待てば足りる
            self.wakeCheckDeadline = Date().addingTimeInterval(10)
            guard let r = self.lastReport else { return }
            log("system woke; restarting the status timeout")
            self.lastReport = (r.state, Date())
            self.evaluate()
        }

        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.sendScreen()
            }
        }

        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(commandReceived(_:)), name: commandNotification, object: nil,
            suspensionBehavior: .deliverImmediately)

        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.evaluate() }
        evaluate()
    }

    @objc private func commandReceived(_ n: Notification) {
        guard let parts = (n.object as? String)?.split(separator: " "), parts.count == 2 else { return }
        let (command, id) = (String(parts[0]), String(parts[1]))
        var result: String
        switch command {
        case "darken":
            if let why = darkener.darken(.request) { result = "error: cannot darken (\(why))" } else { result = "dark" }
        case "restore":
            darkener.restore("requested")
            result = "restored"
        case "status":
            switch darkener.cause {
            case .remoteWake?: result = "dark (remote wake)"
            case .request?: result = "dark (requested)"
            case nil: result = darkener.isDark ? "dark" : "not dark"
            }
        default:
            result = "error: unknown command \(command)"
        }
        log("command \(command) -> \(result)")
        DistributedNotificationCenter.default().postNotificationName(
            replyNotification, object: "\(id) \(result)", userInfo: nil, deliverImmediately: true)
    }

    /// Pi から届いた画面の指示 ([2, 指示, …])。1 = 戻す (消えているディスプレイもつける)、2 = 消す。
    /// darken・restore のコマンドと同じことをする
    fileprivate func screenCommand(_ command: UInt8) {
        switch command {
        case 1:
            if darkener.isDark { darkener.restore("requested by wakepi") }
            // ディスプレイがスリープしていたらつける (人の操作としては数えない: serviceID を持たない)
            var id: IOPMAssertionID = 0
            if IOPMAssertionDeclareUserActivity("wakepi screen on" as CFString, kIOPMUserActiveLocal, &id) == kIOReturnSuccess {
                IOPMAssertionRelease(id)
            }
            log("screen command from wakepi: on")
        case 2:
            if darkener.screenOff {
                log("screen command from wakepi: off (already off)")
            } else if let why = darkener.darken(.request) {
                log("screen command from wakepi: off -> cannot darken (\(why))")
            } else {
                log("screen command from wakepi: off")
            }
        default:
            log("screen command from wakepi: unknown \(command)")
        }
        sendScreen(force: true)
    }

    /// 画面の状態を Pi に送る。force でなければ変わったときだけ。Pi は mac.json に書き、HomeKit がそれを見せる
    private func sendScreen(force: Bool = false) {
        guard let dev = statusDevice else { return }
        let dark = darkener.screenOff
        let screen: UInt8 = dark ? 2 : 1
        if !force, screen == screenSent { return }
        var report: [UInt8] = [1, screen, 0, 0, 0, 0, 0, 0]
        let r = IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0, &report, report.count)
        if r == kIOReturnSuccess {
            if screen != screenSent { log("screen -> \(dark ? "off" : "on") (sent to wakepi)") }
            screenSent = screen
            screenSendFailed = false
        } else if !screenSendFailed {
            // 古い Pi (出力レポートの無い記述子) など。次に通るまで黙る
            log("could not send the screen state to wakepi: \(r)")
            screenSendFailed = true
        }
    }

    private func attach(_ device: IOHIDDevice) {
        log("status channel attached")
        statusDevice = device
        screenSent = nil
        let me = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, reportBuffer, 64, { ctx, _, _, _, _, report, length in
            if length >= 2, report[0] == 2 { // 画面の指示 (ホームの「Mac の画面」スイッチなど)
                Unmanaged<Controller>.fromOpaque(ctx!).takeUnretainedValue().screenCommand(report[1])
                return
            }
            guard length >= 3, report[0] == 1 else { return }
            let c = Unmanaged<Controller>.fromOpaque(ctx!).takeUnretainedValue()
            c.lastReport = (report[1], Date())
            if length >= 4 { c.wakeCountReceived(report[3]) }
            c.evaluate()
            c.sendScreen(force: true) // Pi は 15 秒届かなければ分からないものとして扱うので、受けるたびに送る
        }, me)
    }

    private func wakeCountReceived(_ count: UInt8) {
        lastWakeCount = count
        guard let deadline = wakeCheckDeadline else { return }
        if Date() > deadline {
            wakeCheckDeadline = nil
        } else if let before = wakeCountAtSleep, count != before {
            wakeCheckDeadline = nil
            darkener.darken(.remoteWake)
        }
    }

    private func usbChanged(_ present: Bool) {
        usbPresent = present
        log(present ? "wakepi connected" : "wakepi disconnected")
        if !present { lastReport = nil; statusDevice = nil }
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
        defer { sendScreen() } // 暗くした・戻したなどを 2 秒以内に知らせる
        let state = currentState()
        if let deadline = wakeCheckDeadline, Date() > deadline {
            // 回数が増えないまま締め切った: 人が起こした
            wakeCheckDeadline = nil
            darkener.restoreRemoteWake("woke without wakepi")
        }
        if state != .ready { darkener.restoreRemoteWake("wakepi \(state.label)") }
        if state != shown {
            log("state \(shown.label) -> \(state.label)")
            shown = state
            declined = nil
        }
        statusBar.show(state)

        if state == .ready {
            notReadySince = nil
            if declined != true {
                applyLockInBackground(off: true, reason: "wakepi の疎通を確認しました。スリープ後に画面をロックしない設定にします。", state: state)
            }
            return
        }
        let since = notReadySince ?? Date()
        notReadySince = since
        guard !lockBusy, Date().timeIntervalSince(since) >= restoreGrace, lockIsOff(), declined != false else { return }
        let reason = state == .absent
            ? "wakepi が外れました。画面ロック (\(describe(restoreTarget))) を元に戻します。"
            : "wakepi の疎通が取れません (\(state.label))。画面ロック (\(describe(restoreTarget))) を元に戻します。"
        applyLockInBackground(off: false, reason: reason, state: state)
    }

    /// 断られたら、その状態のあいだは聞き直さない (ロックを外すときは true、戻すときは false を declined に置く)
    private func applyLockInBackground(off: Bool, reason: String, state: PiState) {
        guard !lockBusy else { return }
        lockBusy = true
        lockQueue.async {
            let ok = applyLock(off: off, reason: reason)
            DispatchQueue.main.async {
                self.lockBusy = false
                if !ok, self.shown == state { self.declined = off }
                self.statusBar.show(self.shown)
            }
        }
    }
}

switch CommandLine.arguments.dropFirst().first {
case "forget":
    deletePassword()
    print("deleted the saved password")
    exit(0)
case let c? where ["darken", "restore", "status"].contains(c):
    sendCommand(c)
case let c?:
    FileHandle.standardError.write(Data("usage: wakepi-screenlock [darken | restore | status | forget] (got \(c))\n".utf8))
    exit(64)
case nil:
    break
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
    if !granted { log("notifications not authorized") }
}
let controller = Controller()
controller.start()
app.run()
