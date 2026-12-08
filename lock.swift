// lock.swift — Pomodoro screen locker living in the menu bar.
//
// How it works:
//   • Launch — a boxed bold "P" icon appears in the menu bar, nothing else.
//   • Click the icon — a 25:00 work timer starts (shown in the menu bar).
//   • When it hits zero, the screen is locked for 5 minutes
//     (black screen, countdown, mouse and keyboard blocked).
//   • After 5 minutes the screen unlocks and 25 minutes start again, forever.
//   • Click the menu bar item while the timer runs — stop, back to the "P" icon.
//   • Type the password on the lock screen — unlock early and stop the cycle.
//   • Right-click the menu bar item — "Quit".
//
// Build the app:  ./build.sh   → dist/Pomodoro-Lock.pkg (app bundle in build/)
//
// Settings (password, lock screen text) are asked on first launch and can be
// changed via right-click → "Settings…". They are stored in user defaults.
// Command-line arguments override them (handy for testing):
//   ./lock password ["lock screen text"]
//
// For testing, intervals can be shortened (in seconds):
//   LOCK_WORK_SEC=10 LOCK_BREAK_SEC=15 ./lock 1
//
// Password: latin letters/digits, typed blind by physical keys
// (keyboard layout does not matter).

import Cocoa
import QuartzCore

let args = CommandLine.arguments.filter { !$0.hasPrefix("-psn_") }
let defaults = UserDefaults.standard
let cliPassword: String? = args.count > 1 ? args[1].lowercased() : nil
var message = args.count > 2 ? args[2] : (defaults.string(forKey: "message") ?? "")

let env = ProcessInfo.processInfo.environment
let workSeconds: TimeInterval  = Double(env["LOCK_WORK_SEC"] ?? "") ?? 25 * 60
let breakSeconds: TimeInterval = Double(env["LOCK_BREAK_SEC"] ?? "") ?? 5 * 60
let requestedWarnSeconds: TimeInterval = Double(env["LOCK_WARN_SEC"] ?? "") ?? 30
let warnSeconds: TimeInterval  = min(requestedWarnSeconds, workSeconds)
let bwSeconds: TimeInterval    = min(10.0, warnSeconds >= 30 ? 10.0 : max(0.5, warnSeconds / 3.0))
let closeToBlackDuration: TimeInterval = 1.5

// Physical key codes (ANSI/US) for letters and digits.
let keyCodes: [Character: Int] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
    "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
    "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
]
/// Key codes for a password, or nil if it has unsupported characters.
func codes(for password: String) -> [Int]? {
    let p = password.lowercased()
    let c = p.compactMap { keyCodes[$0] }
    return (c.isEmpty || c.count != p.count) ? nil : c
}

var passwordCodes: [Int] = []
if let p = cliPassword {
    guard let c = codes(for: p) else {
        FileHandle.standardError.write("Password must contain only latin letters and digits.\n".data(using: .utf8)!)
        exit(1)
    }
    passwordCodes = c
} else if let p = defaults.string(forKey: "password"), let c = codes(for: p) {
    passwordCodes = c
}

// Diagnostic log: ~/Library/Logs/PomodoroLock.log
let logURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/PomodoroLock.log")
func log(_ text: String) {
    let line = "\(Date()) \(text)\n"
    if let h = try? FileHandle(forWritingTo: logURL) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.data(using: .utf8)!.write(to: logURL)
    }
}

func formatTime(_ seconds: TimeInterval) -> String {
    let left = max(0, Int(ceil(seconds)))
    let h = left / 3600, m = (left % 3600) / 60, s = left % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
}

// ---------- Input interception (requires Accessibility permission) ----------
var eventTap: CFMachPort?
var isLocked = false
var typed: [Int] = []
weak var controller: Controller?

func handleKey(_ code: Int) {
    guard isLocked else { return }
    typed.append(code)
    if typed.count > passwordCodes.count { typed.removeFirst(typed.count - passwordCodes.count) }
    if typed == passwordCodes { controller?.passwordEntered() }
}

let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if isLocked, let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    guard isLocked else { return Unmanaged.passUnretained(event) }
    if type == .keyDown {
        handleKey(Int(event.getIntegerValueField(.keyboardEventKeycode)))
    }
    return nil // while locked, the event is swallowed
}

func installEventTap(prompt: Bool) -> Bool {
    if eventTap != nil { return true }
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(opts)
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                      place: .headInsertEventTap,
                                      options: .defaultTap,
                                      eventsOfInterest: CGEventMask.max,
                                      callback: tapCallback,
                                      userInfo: nil) else { return false }
    eventTap = tap
    let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: false) // enabled only while locked
    return true
}

// ---------- Pre-lock warning overlay (30s B&W + radial vignette + blackout) ----------
func makeColorSaturateFilter() -> NSObject? {
    guard let cls = NSClassFromString("CAFilter") as? NSObject.Type else { return nil }
    let sel = NSSelectorFromString("filterWithType:")
    guard cls.responds(to: sel),
          let obj = cls.perform(sel, with: "colorSaturate")?.takeUnretainedValue() as? NSObject else {
        return nil
    }
    obj.setValue("colorSaturate", forKey: "name")
    obj.setValue(1.0, forKey: "inputAmount")
    return obj
}

final class VignetteOverlayView: NSView {
    private let backdrop: CALayer?
    private let grad = CAGradientLayer()
    private let blackout = CALayer()
    private var hasFilter = false

    override init(frame frameRect: NSRect) {
        if let bCls = NSClassFromString("CABackdropLayer") as? CALayer.Type {
            let b = bCls.init()
            b.setValue(true, forKey: "enabled")
            b.setValue(true, forKey: "windowServerAware")
            b.setValue(true, forKey: "usesGlobalGroupNamespace")
            b.setValue(1.0, forKey: "scale")
            if let f = makeColorSaturateFilter() {
                b.filters = [f]
                hasFilter = true
            }
            backdrop = b
        } else {
            backdrop = nil
        }

        super.init(frame: frameRect)
        wantsLayer = true

        if let b = backdrop {
            b.frame = bounds
            layer?.addSublayer(b)
        }

        grad.type = .radial
        grad.startPoint = CGPoint(x: 0.5, y: 0.5)
        let corner = 0.5 + 0.5 * sqrt(2.0)
        grad.endPoint = CGPoint(x: corner, y: corner)
        grad.frame = bounds
        layer?.addSublayer(grad)

        blackout.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        blackout.opacity = 0
        blackout.frame = bounds
        layer?.addSublayer(blackout)

        update(saturation: 1.0, vignetteProgress: 0.0, blackoutOpacity: 0.0)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdrop?.frame = bounds
        grad.frame = bounds
        blackout.frame = bounds
        CATransaction.commit()
    }

    func update(saturation: Double, vignetteProgress: Double, blackoutOpacity: Double) {
        let sat = max(0.0, min(1.0, saturation))
        let p = max(0.0, min(1.0, vignetteProgress))
        let eased = p * p * (3.0 - 2.0 * p)

        let inner = 1.05 - (1.05 - 0.14) * eased
        let outer = 1.45 - (1.45 - 0.84) * eased
        let maxDarkness = 0.70

        let steps = 8
        var colors: [CGColor] = []
        var locations: [NSNumber] = []
        for i in 0...steps {
            let u = Double(i) / Double(steps)
            let smooth = u * u * (3.0 - 2.0 * u)
            let loc = inner + (outer - inner) * u
            let alpha = maxDarkness * smooth * eased
            colors.append(CGColor(red: 0, green: 0, blue: 0, alpha: alpha))
            locations.append(NSNumber(value: loc))
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if hasFilter {
            backdrop?.setValue(sat, forKeyPath: "filters.colorSaturate.inputAmount")
        }
        grad.colors = colors
        grad.locations = locations
        blackout.opacity = Float(max(0.0, min(1.0, blackoutOpacity)))
        CATransaction.commit()
    }
}

// ---------- Lock window ----------
final class LockWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    // Fallback when the event tap is unavailable: keys arrive here.
    override func keyDown(with event: NSEvent) { handleKey(Int(event.keyCode)) }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleKey(Int(event.keyCode)); return true
    }
}

// ---------- Logic ----------
enum Phase { case idle, work, closing, rest }

final class Controller: NSObject, NSApplicationDelegate, NSWindowDelegate {
    func applicationDidFinishLaunching(_ note: Notification) { setup() }

    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var phase: Phase = .idle
    var endDate = Date()
    var closeStartDate = Date()
    var ticker: Timer?
    var warningTimer: Timer?
    var warningWindows: [NSWindow] = []
    var warningViews: [VignetteOverlayView] = []
    var windows: [LockWindow] = []
    var timerLabels: [NSTextField] = []
    var cursorHidden = false
    var lastStatusText = ""

    var settingsWindow: NSWindow?
    var passField: NSSecureTextField?
    var textField: NSTextField?
    var hintLabel: NSTextField?

    func setup() {
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        updateStatus()

        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        ticker = t

        if env["LOCK_AUTOSTART"] == "1" { startWork() }   // testing aid
        if env["LOCK_OPEN_SETTINGS"] == "1" { showSettings(firstRun: false) }   // testing aid

        if passwordCodes.isEmpty {
            showSettings(firstRun: true)   // event tap is requested after Save
        } else {
            requestPermission()
        }
    }

    func requestPermission() {
        if installEventTap(prompt: true) {
            print("Ready. Click the P icon in the menu bar to start. The password unlocks the screen.")
        } else {
            print("WARNING: no Accessibility permission, the lock will be partial.")
        }
    }

    // Double-clicking the app in Finder while it already runs opens Settings,
    // so the app is always reachable even if the menu bar icon is hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if phase != .rest { showSettings(firstRun: false) }
        return false
    }

    // --- menu bar ---
    @objc func statusClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: "")
            settings.target = self
            menu.addItem(settings)
            menu.addItem(.separator())
            let item = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
            return
        }
        switch phase {
        case .idle: startWork()
        case .work, .closing: stop()
        case .rest: break
        }
    }

    @objc func quit() { NSApp.terminate(nil) }

    @objc func openSettings() { showSettings(firstRun: false) }

    // --- settings window ---
    // A regular (non-modal) window. While it is open the app temporarily
    // becomes a normal foreground app (Dock icon), so macOS always shows it.
    func showSettings(firstRun: Bool) {
        NSApp.setActivationPolicy(.regular)

        if settingsWindow == nil { buildSettingsWindow() }

        passField?.stringValue = ""
        passField?.placeholderString = passwordCodes.isEmpty ? "Required" : "Leave empty to keep the current one"
        textField?.stringValue = message
        resetPasswordHelp()

        // macOS may refuse to give focus to an app at launch, which would leave
        // the window hidden behind other apps. A floating window ordered front
        // "regardless" is always visible; then we ask for focus as well.
        settingsWindow?.level = .floating
        settingsWindow?.center()
        settingsWindow?.orderFrontRegardless()
        settingsWindow?.makeKeyAndOrderFront(nil)
        settingsWindow?.makeFirstResponder(passField)
        NSApp.activate(ignoringOtherApps: true)
        if #available(macOS 14.0, *) { NSApp.activate() }
    }

    static let passwordHelp = "Type it on the lock screen to unlock early. Latin letters and digits only."

    func resetPasswordHelp() {
        hintLabel?.stringValue = Controller.passwordHelp
        hintLabel?.textColor = .secondaryLabelColor
    }

    // Settings window, laid out after the macOS settings conventions:
    // header with icon, right-aligned labels in a form grid, large rounded
    // fields with secondary help text, Cancel on the left, Save on the right.
    func buildSettingsWindow() {
        let fieldWidth: CGFloat = 300

        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 300),
                         styleMask: [.titled, .closable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "Pomodoro Lock"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.delegate = self

        // Header
        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 64),
                                     icon.heightAnchor.constraint(equalToConstant: 64)])
        let title = NSTextField(labelWithString: "Pomodoro Lock")
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        let subtitle = NSTextField(wrappingLabelWithString:
            "25 minutes of focus, then the screen locks for 5 minutes. " +
            "Click P in the menu bar to start or stop.")
        subtitle.font = .systemFont(ofSize: 13)
        subtitle.textColor = .secondaryLabelColor
        subtitle.preferredMaxLayoutWidth = 340
        let titles = NSStackView(views: [title, subtitle])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 4
        let header = NSStackView(views: [icon, titles])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 16

        // Form
        func label(_ s: String) -> NSTextField {
            let l = NSTextField(labelWithString: s)
            l.font = .systemFont(ofSize: 13)
            return l
        }
        func help(_ s: String) -> NSTextField {
            let l = NSTextField(wrappingLabelWithString: s)
            l.font = .systemFont(ofSize: 11)
            l.textColor = .secondaryLabelColor
            l.preferredMaxLayoutWidth = fieldWidth
            return l
        }
        func style(_ f: NSTextField) {
            f.bezelStyle = .roundedBezel
            f.controlSize = .large
            f.font = .systemFont(ofSize: 13)
            f.translatesAutoresizingMaskIntoConstraints = false
            f.widthAnchor.constraint(equalToConstant: fieldWidth).isActive = true
        }
        let pass = NSSecureTextField()
        style(pass)
        let text = NSTextField()
        style(text)
        text.placeholderString = "Break time — stand up and stretch"
        let passHelp = help(Controller.passwordHelp)
        let textHelp = help("Shown under the timer. Optional.")

        let grid = NSGridView(views: [
            [label("Password:"), pass],
            [NSGridCell.emptyContentView, passHelp],
            [label("Lock screen text:"), text],
            [NSGridCell.emptyContentView, textHelp],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.columnSpacing = 10
        grid.rowSpacing = 0
        grid.row(at: 1).topPadding = 6
        grid.row(at: 2).topPadding = 18
        grid.row(at: 3).topPadding = 6

        // Buttons: Cancel left, Save right
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelSettings))
        cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "Save", target: self, action: #selector(saveSettings))
        save.keyEquivalent = "\r"
        for b in [cancel, save] {
            b.bezelStyle = .rounded
            b.controlSize = .large
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [cancel, spacer, save])
        buttons.orientation = .horizontal

        let root = NSStackView(views: [header, grid, buttons])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 0
        root.setCustomSpacing(28, after: header)
        root.setCustomSpacing(28, after: grid)
        root.edgeInsets = NSEdgeInsets(top: 40, left: 28, bottom: 24, right: 28)
        root.translatesAutoresizingMaskIntoConstraints = false

        let content = w.contentView!
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            buttons.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -56),
            grid.centerXAnchor.constraint(equalTo: root.centerXAnchor),
        ])
        w.setContentSize(root.fittingSize)

        settingsWindow = w
        passField = pass; textField = text; hintLabel = passHelp
    }

    @objc func saveSettings() {
        let p = passField?.stringValue ?? ""
        if p.isEmpty && !passwordCodes.isEmpty {
            // keep the current password
        } else if let c = codes(for: p) {
            passwordCodes = c
            defaults.set(p.lowercased(), forKey: "password")
        } else {
            hintLabel?.stringValue = p.isEmpty
                ? "Enter a password to continue."
                : "Use only latin letters (a–z) and digits (0–9)."
            hintLabel?.textColor = .systemRed
            settingsWindow?.makeFirstResponder(passField)
            return
        }
        message = textField?.stringValue ?? ""
        defaults.set(message, forKey: "message")
        closeSettings()
        requestPermission()
    }

    @objc func cancelSettings() { settingsWindow?.close() }

    func closeSettings() {
        settingsWindow?.delegate = nil
        settingsWindow?.close()
        settingsWindow?.delegate = self
        NSApp.setActivationPolicy(.accessory)
    }

    // Closing the window without a saved password quits (nothing to unlock with).
    func windowWillClose(_ notification: Notification) {
        if passwordCodes.isEmpty { NSApp.terminate(nil); return }
        NSApp.setActivationPolicy(.accessory)
    }

    // Bold "P" inside a bold rounded square. Template image, so it adapts
    // to light/dark menu bar automatically.
    let idleIcon: NSImage = {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            let line: CGFloat = 2
            let box = NSBezierPath(roundedRect: rect.insetBy(dx: line / 2 + 0.5, dy: line / 2 + 0.5),
                                   xRadius: 3.5, yRadius: 3.5)
            box.lineWidth = line
            NSColor.black.setStroke()
            box.stroke()

            let font = NSFont.systemFont(ofSize: 12, weight: .black)
            let str = NSAttributedString(string: "P", attributes: [.font: font, .foregroundColor: NSColor.black])
            let glyph = str.boundingRect(with: rect.size, options: [.usesDeviceMetrics])
            // Center the actual glyph ink, not the line box.
            let x = (rect.width - glyph.width) / 2 - glyph.minX
            let y = (rect.height - glyph.height) / 2 - glyph.minY
            str.draw(with: NSRect(x: x, y: y, width: rect.width, height: rect.height),
                     options: [])
            return true
        }
        img.isTemplate = true
        return img
    }()

    func updateStatus() {
        guard let button = statusItem.button else { return }
        switch phase {
        case .idle:
            if lastStatusText != "P" {
                lastStatusText = "P"
                button.attributedTitle = NSAttributedString(string: "")
                button.image = idleIcon
                button.imagePosition = .imageOnly
            }
        case .work, .closing, .rest:
            let text = phase == .closing ? formatTime(0) : formatTime(endDate.timeIntervalSinceNow)
            if text != lastStatusText {
                lastStatusText = text
                button.image = nil
                button.imagePosition = .noImage
                button.attributedTitle = NSAttributedString(string: text, attributes:
                    [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)])
            }
        }
    }

    // --- phases ---
    func startWork() {
        closeWarningOverlay()
        phase = .work
        endDate = Date().addingTimeInterval(workSeconds)
        updateStatus()
    }

    func stop() {
        closeWarningOverlay()
        if phase == .rest { unlockScreen() }
        phase = .idle
        updateStatus()
    }

    func startClosing() {
        ensureWarningOverlay()
        phase = .closing
        closeStartDate = Date()
        updateWarningOverlay()
        updateStatus()
    }

    func startRest() {
        guard phase == .closing else { return }
        phase = .rest
        endDate = Date().addingTimeInterval(breakSeconds)
        lockScreen()
        closeWarningOverlay()
        updateStatus()
    }

    func passwordEntered() { stop() }

    func tick() {
        switch phase {
        case .idle: return
        case .work:
            let remaining = endDate.timeIntervalSinceNow
            if remaining <= 0 {
                startClosing()
            } else {
                if remaining <= warnSeconds { ensureWarningOverlay() }
                updateStatus()
            }
        case .closing:
            if Date().timeIntervalSince(closeStartDate) >= closeToBlackDuration {
                startRest()
            }
        case .rest:
            if Date() >= endDate {
                unlockScreen()
                startWork()
            } else {
                let t = formatTime(endDate.timeIntervalSinceNow)
                timerLabels.forEach { if $0.stringValue != t { $0.stringValue = t } }
                updateStatus()
                // keep windows on top of everything
                NSApp.activate(ignoringOtherApps: true)
                windows.forEach { $0.orderFrontRegardless() }
            }
        }
    }

    // --- pre-lock warning overlay ---
    func ensureWarningOverlay() {
        if warningWindows.isEmpty {
            for screen in NSScreen.screens {
                let w = NSWindow(contentRect: screen.frame, styleMask: .borderless,
                                 backing: .buffered, defer: false)
                w.isReleasedWhenClosed = false
                w.isOpaque = false
                w.backgroundColor = .clear
                w.hasShadow = false
                w.ignoresMouseEvents = true
                w.hidesOnDeactivate = false
                w.canHide = false
                w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) - 1)
                w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
                w.setFrame(screen.frame, display: true)

                let view = VignetteOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
                view.autoresizingMask = [.width, .height]
                w.contentView = view
                w.orderFrontRegardless()
                warningWindows.append(w)
                warningViews.append(view)
            }
        }
        if warningTimer == nil {
            let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                self?.updateWarningOverlay()
            }
            RunLoop.main.add(t, forMode: .common)
            warningTimer = t
            updateWarningOverlay()
        }
    }

    func updateWarningOverlay() {
        switch phase {
        case .work:
            let remaining = max(0.0, endDate.timeIntervalSinceNow)
            let elapsed = max(0.0, warnSeconds - remaining)
            let sat = 1.0 - min(1.0, elapsed / bwSeconds)
            let vig = min(1.0, elapsed / max(0.1, warnSeconds))
            warningViews.forEach { $0.update(saturation: sat, vignetteProgress: vig, blackoutOpacity: 0.0) }
        case .closing:
            let elapsed = Date().timeIntervalSince(closeStartDate)
            let k = max(0.0, min(1.0, elapsed / closeToBlackDuration))
            let eased = k * k * (3.0 - 2.0 * k)
            warningViews.forEach { $0.update(saturation: 0.0, vignetteProgress: 1.0, blackoutOpacity: eased) }
            if k >= 1.0 { startRest() }
        case .idle, .rest:
            closeWarningOverlay()
        }
    }

    func closeWarningOverlay() {
        warningTimer?.invalidate()
        warningTimer = nil
        warningWindows.forEach { $0.orderOut(nil); $0.close() }
        warningWindows = []
        warningViews = []
    }

    // --- screen lock ---
    func lockScreen() {
        _ = installEventTap(prompt: false) // permission may have been granted since launch
        typed = []
        isLocked = true
        // Stay an agent (menu bar) app: only agent apps' windows may cover
        // other apps' full-screen spaces, and they don't need focus to show.
        log("lock: macOS \(ProcessInfo.processInfo.operatingSystemVersionString), screens=\(NSScreen.screens.count), tap=\(eventTap != nil)")

        for screen in NSScreen.screens {
            let w = LockWindow(contentRect: screen.frame, styleMask: .borderless,
                               backing: .buffered, defer: false, screen: screen)
            w.isReleasedWhenClosed = false
            w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            w.backgroundColor = .black
            w.isOpaque = true
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            w.setFrame(screen.frame, display: true)

            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .centerX
            stack.spacing = 24
            stack.translatesAutoresizingMaskIntoConstraints = false

            let timer = NSTextField(labelWithString: formatTime(breakSeconds))
            timer.font = .monospacedDigitSystemFont(ofSize: 180, weight: .light)
            timer.textColor = .white
            timer.alignment = .center
            stack.addArrangedSubview(timer)
            timerLabels.append(timer)

            if !message.isEmpty {
                let label = NSTextField(wrappingLabelWithString: message)
                label.font = .systemFont(ofSize: 40, weight: .semibold)
                label.textColor = NSColor(white: 1, alpha: 0.7)
                label.alignment = .center
                stack.addArrangedSubview(label)
                label.widthAnchor.constraint(lessThanOrEqualToConstant: screen.frame.width * 0.85).isActive = true
            }

            let content = w.contentView!
            stack.alphaValue = 0
            content.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            ])
            w.hidesOnDeactivate = false
            w.canHide = false
            w.orderFrontRegardless()   // show even if macOS denies us focus
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.35
                stack.animator().alphaValue = 1
            }
            windows.append(w)
        }
        windows.first?.makeKeyAndOrderFront(nil)

        NSApp.activate(ignoringOtherApps: true)
        if #available(macOS 14.0, *) { NSApp.activate() }
        NSApp.presentationOptions = [.hideDock, .hideMenuBar, .disableProcessSwitching,
                                     .disableForceQuit, .disableSessionTermination,
                                     .disableHideApplication, .disableAppleMenu]
        if !cursorHidden { NSCursor.hide(); cursorHidden = true }
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, isLocked else { return }
            for (i, w) in self.windows.enumerated() {
                log("lock window \(i): visible=\(w.isVisible) onActiveSpace=\(w.isOnActiveSpace) occluded=\(!w.occlusionState.contains(.visible)) frame=\(w.frame) level=\(w.level.rawValue)")
            }
            log("app active=\(NSApp.isActive)")
        }
    }

    func unlockScreen() {
        isLocked = false
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
        NSApp.presentationOptions = []
        windows.forEach { $0.orderOut(nil); $0.close() }
        windows = []
        timerLabels = []
        if cursorHidden { NSCursor.unhide(); cursorHidden = false }
        NSApp.hide(nil) // give focus back to the previous app
        log("unlock")
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory) // no Dock icon
let ctrl = Controller()
controller = ctrl
app.delegate = ctrl
app.run()
