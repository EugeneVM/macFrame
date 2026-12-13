import AppKit
import Foundation
import CoreGraphics
import CoreImage
import ScreenCaptureKit
import ApplicationServices

enum UILanguage: String {
    case ru
    case en
}

class TrayController: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    var menu: NSMenu
    var enabled = true
    var borderWidth: Float = 6.0
    var glowing = true
    var contrastMode = false
    var activeColor: UInt32 = 0xffe1e3e4
    var contrastColor: UInt32 = 0xffffffff
    var colorSubMenu: NSMenu?
    var widthSlider: NSSlider?
    var widthLabelItem: NSMenuItem?
    var colorPanel: NSColorPanel?
    var wallpaperTimer: Timer?
    var lastWallpaperSignature: String?
    var contrastRefreshInFlight = false
    var screenCaptureAccessRequested = false
    var lastScreenCaptureAccess: Bool?
    var lastWallpaperReadable: Bool?
    var aboutWindow: NSWindow?
    var lastWallpaperAverage: (r: Int, g: Int, b: Int)?
    var lastContrastColorForAverage: UInt32?
    // Default on first launch: Russian only for a Russian system locale,
    // English for every other locale. Once the user picks a language in
    // the menu it is stored in UserDefaults and always wins.
    var language: UILanguage = (Locale.preferredLanguages.first?.hasPrefix("ru") == true) ? .ru : .en

    func L(_ ru: String, _ en: String) -> String {
        language == .en ? en : ru
    }
    
    let defaults = UserDefaults.standard
    
    override init() {
        self.menu = NSMenu()
        super.init()
        loadSettings()
    }

    // The border daemon runs inside this same executable (spawned with
    // --swiftborders-daemon) so Accessibility/Screen Recording trust,
    // which macOS grants per code identity, covers both processes
    // through the app bundle identity.
    func bordersTask(arguments args: [String]) -> Process {
        let task = Process()
        task.executableURL = Bundle.main.executableURL
        task.arguments = ["--swiftborders-daemon"] + args
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        return task
    }
    
    func loadSettings() {
        if defaults.object(forKey: "enabled") != nil {
            enabled = defaults.bool(forKey: "enabled")
        }
        if defaults.object(forKey: "borderWidth") != nil {
            borderWidth = defaults.float(forKey: "borderWidth")
        }
        if defaults.object(forKey: "glowing") != nil {
            glowing = defaults.bool(forKey: "glowing")
        }
        if defaults.object(forKey: "contrastMode") != nil {
            contrastMode = defaults.bool(forKey: "contrastMode")
        }
        if let saved = defaults.string(forKey: "language"), let lang = UILanguage(rawValue: saved) {
            language = lang
        }
        if defaults.object(forKey: "activeColor") != nil {
            activeColor = UInt32(defaults.integer(forKey: "activeColor"))
        }

    }
    
    func saveSettings() {
        defaults.set(enabled, forKey: "enabled")
        defaults.set(borderWidth, forKey: "borderWidth")
        defaults.set(glowing, forKey: "glowing")
        defaults.set(contrastMode, forKey: "contrastMode")
        defaults.set(language.rawValue, forKey: "language")
        defaults.set(Int(activeColor), forKey: "activeColor")
    }
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        
        checkAccessibility()
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.applySettingsToBorders()
        }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.setupTray()
            self?.setupWallpaperObserver()
        }
    }
    
    func checkAccessibility() {
        let trusted = AXIsProcessTrusted()
        if !trusted {
            let hasAskedBefore = defaults.bool(forKey: "hasAskedAccessibility")
            if !hasAskedBefore {
                let alert = NSAlert()
                alert.messageText = L("Требуется доступ к специальным возможностям", "Accessibility access required")
                alert.informativeText = L("Для работы рамок приложению нужен доступ к специальным возможностям в системных настройках.", "Borders need Accessibility access in System Settings to work.")
                alert.alertStyle = .warning
                alert.addButton(withTitle: L("Открыть настройки", "Open Settings"))
                alert.addButton(withTitle: L("Больше не показывать", "Don’t ask again"))
                
                if alert.runModal() == .alertFirstButtonReturn {
                    let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
                    NSWorkspace.shared.open(url)
                } else {
                    defaults.set(true, forKey: "hasAskedAccessibility")
                }
            }
        }
    }
    
    func activeColorArgument() -> String {
        if contrastMode {
            let hex = String(format: "%08x", contrastColor)
            return glowing ? "active_color=glow(0x\(hex))" : "active_color=0x\(hex)"
        }
        let hex = String(format: "%08x", activeColor)
        return glowing ? "active_color=glow(0x\(hex))" : "active_color=0x\(hex)"
    }

    func applySettingsToBorders() {
        var args: [String] = []
        if enabled {
            args.append("enabled=on")
        } else {
            args.append("enabled=off")
        }
        args.append(String(format: "width=%d", Int(borderWidth)))

        args.append(activeColorArgument())

        let task = bordersTask(arguments: args)
        try? task.run()

        // Recalculate from the current wallpaper (file read is fast, the
        // ScreenCaptureKit fallback is async).
        if contrastMode {
            refreshContrastColorAndApply()
        }
    }

    // Path + mtime + appearance: the same file can be overwritten in place
    // (e.g. by a wallpaper rotator app) and dynamic wallpapers change their
    // rendition with Light/Dark mode without the path changing at all.
    func currentWallpaperSignature() -> String {
        let path = NSScreen.main
            .flatMap { NSWorkspace.shared.desktopImageURL(for: $0) }?
            .path ?? "none"
        let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return "\(path)|\(modified?.timeIntervalSince1970 ?? 0)|dark=\(dark)"
    }

    func currentWallpaperReadable() -> Bool {
        guard let screen = NSScreen.main,
              let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return false }
        return FileManager.default.isReadableFile(atPath: url.path)
    }

    func setupWallpaperObserver() {
        lastWallpaperSignature = currentWallpaperSignature()
        lastScreenCaptureAccess = CGPreflightScreenCaptureAccess()
        lastWallpaperReadable = currentWallpaperReadable()

        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let signature = self.currentWallpaperSignature()
            if signature != self.lastWallpaperSignature {
                self.lastWallpaperSignature = signature
                self.lastScreenCaptureAccess = CGPreflightScreenCaptureAccess()
                self.lastWallpaperReadable = self.currentWallpaperReadable()
                guard self.contrastMode else { return }
                self.refreshContrastColorAndApply()
                return
            }
            // Wallpaper itself is unchanged, but a permission may have been
            // granted in System Settings meanwhile (Screen Recording for the
            // capture fallback, or Full Disk Access making the file readable).
            // Without this the appearance fallback would stick until the
            // next wallpaper change.
            let hasAccess = CGPreflightScreenCaptureAccess()
            let readable = self.currentWallpaperReadable()
            let accessGrantedNow = hasAccess && !(self.lastScreenCaptureAccess ?? false)
            let becameReadable = readable && !(self.lastWallpaperReadable ?? false)
            self.lastScreenCaptureAccess = hasAccess
            self.lastWallpaperReadable = readable
            guard self.contrastMode, accessGrantedNow || becameReadable else { return }
            self.refreshContrastColorAndApply()
        }
        // .common so the timer also fires while a menu is open
        // (default-mode timers pause during event tracking).
        RunLoop.main.add(timer, forMode: .common)
        wallpaperTimer = timer
    }
    
    func startBorders() {
        let task = bordersTask(arguments: ["active_color=glow(0xffe1e3e4)", "width=6"])
        try? task.run()
    }

    func sendCommand(_ args: [String]) {
        let task = bordersTask(arguments: args)

        let semaphore = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in semaphore.signal() }
        do {
            try task.run()
        } catch {
            logContrast("Failed to run borders daemon \(args): \(error)")
            return
        }
        // NOT waitUntilExit(): on cold start the just-spawned borders server
        // may not have registered its Mach port yet, so this client proceeds
        // to become a (duplicate) server itself and never exits -- waiting
        // for it hangs the tray's main thread forever (observed at startup).
        // Normal clients exit in well under a second; on timeout just leave
        // the process running.
        if semaphore.wait(timeout: .now() + 0.6) == .timedOut {
            logContrast("borders daemon client did not exit within 0.6s for \(args); leaving it running")
            task.terminationHandler = nil
        }
    }
    
    func setupTray() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        
        if let button = statusItem?.button {
            button.image = createBorderIcon()
            button.title = ""
        }
        
        buildMenu()
        statusItem?.menu = menu
    }
    
    func createBorderIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size)
        image.lockFocus()
        
        let outerRect = NSRect(x: 2, y: 2, width: 14, height: 14)
        let outerPath = NSBezierPath(roundedRect: outerRect, xRadius: 2, yRadius: 2)
        outerPath.lineWidth = 2.0
        NSColor.black.setStroke()
        outerPath.stroke()
        
        let innerRect = NSRect(x: 5, y: 5, width: 8, height: 8)
        let innerPath = NSBezierPath(roundedRect: innerRect, xRadius: 1, yRadius: 1)
        innerPath.lineWidth = 1.5
        NSColor.gray.setStroke()
        innerPath.stroke()
        
        image.unlockFocus()
        image.isTemplate = true
        return image
    }
    
    func buildMenu() {
        menu.removeAllItems()
        
        // Включить/Выключить
        let toggleItem = NSMenuItem(title: enabled ? L("✓ Включено", "✓ Enabled") : L("✗ Выключено", "✗ Disabled"), action: #selector(toggleBorders), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)
        
        menu.addItem(NSMenuItem.separator())
        
        // Толщина - слайдер
        let widthLabel = NSMenuItem(title: String(format: L("Толщина: %d px.", "Width: %d px."), Int(borderWidth)), action: nil, keyEquivalent: "")
        widthLabelItem = widthLabel
        menu.addItem(widthLabel)
        
        // Create slider view with integer values (2-12)
        let sliderView = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        let slider = NSSlider(value: Double(borderWidth), minValue: 2.0, maxValue: 12.0, target: self, action: #selector(widthSliderChanged(_:)))
        slider.frame = NSRect(x: 10, y: 5, width: 180, height: 20)
        slider.isContinuous = false
        slider.target = self
        slider.action = #selector(widthSliderEnded(_:))
        sliderView.addSubview(slider)
        self.widthSlider = slider
        
        let sliderItem = NSMenuItem()
        sliderItem.view = sliderView
        menu.addItem(sliderItem)
        
        menu.addItem(NSMenuItem.separator())
        
        // Подменю цветов
        let colorMenu = NSMenu()
        
        let colors: [(name: String, color: UInt32)] = [
            (L("Белый", "White"), 0xffffffff),
            (L("Чёрный", "Black"), 0xff000000),
            (L("Красный", "Red"), 0xffff0000),
            (L("Зелёный", "Green"), 0xff00ff00),
            (L("Синий", "Blue"), 0xff0000ff),
            (L("Жёлтый", "Yellow"), 0xffffff00),
            (L("Голубой", "Cyan"), 0xff00ffff),
            (L("Пурпурный", "Magenta"), 0xffff00ff),
            (L("Оранжевый", "Orange"), 0xffffa500),
            (L("Фиолетовый", "Purple"), 0xff800080)
        ]
        
        for (name, color) in colors {
            let item = NSMenuItem(title: name, action: #selector(selectPresetColor(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(color)
            if color == activeColor && !contrastMode {
                item.state = .on
            }
            colorMenu.addItem(item)
        }
        
        colorMenu.addItem(NSMenuItem.separator())

        let pickerItem = NSMenuItem(title: L("Выбрать цвет...", "Choose color..."), action: #selector(showColorPicker), keyEquivalent: "")
        pickerItem.target = self
        colorMenu.addItem(pickerItem)
        
        let colorItem = NSMenuItem(title: L("Цвет рамки", "Frame color"), action: nil, keyEquivalent: "")
        colorItem.submenu = colorMenu
        menu.addItem(colorItem)
        self.colorSubMenu = colorMenu
        
        // Свечение
        let glowItem = NSMenuItem(title: L("Эффект свечения", "Glow effect"), action: #selector(toggleGlow), keyEquivalent: "")
        glowItem.target = self
        glowItem.state = glowing ? .on : .off
        menu.addItem(glowItem)
        
        menu.addItem(NSMenuItem.separator())
        
        // Авто-контраст
        let contrastItem = NSMenuItem(title: L("Авто-контраст (обои)", "Auto-contrast (wallpaper)"), action: #selector(toggleContrast), keyEquivalent: "")
        contrastItem.target = self
        contrastItem.state = contrastMode ? .on : .off
        menu.addItem(contrastItem)
        
        menu.addItem(NSMenuItem(title: L(contrastMode ? "Режим: Контраст" : "Режим: Обычный", contrastMode ? "Mode: Contrast" : "Mode: Normal"), action: nil, keyEquivalent: ""))

        // Язык интерфейса
        let languageMenu = NSMenu()
        let ruItem = NSMenuItem(title: "Русский", action: #selector(selectLanguageRU), keyEquivalent: "")
        ruItem.target = self
        ruItem.state = language == .ru ? .on : .off
        languageMenu.addItem(ruItem)
        let enItem = NSMenuItem(title: "English", action: #selector(selectLanguageEN), keyEquivalent: "")
        enItem.target = self
        enItem.state = language == .en ? .on : .off
        languageMenu.addItem(enItem)
        let languageItem = NSMenuItem(title: L("Язык", "Language"), action: nil, keyEquivalent: "")
        languageItem.submenu = languageMenu
        menu.addItem(languageItem)

        let aboutItem = NSMenuItem(title: L("О программе", "About"), action: #selector(showAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        menu.addItem(NSMenuItem.separator())
        
        // Выход
        let quitItem = NSMenuItem(title: L("Выйти", "Quit"), action: #selector(quitBorders), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }
    
    @objc func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = aboutWindow {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 440),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = L("О программе macFrame", "About macFrame")
        window.isReleasedWhenClosed = false
        window.center()
        aboutWindow = window

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 440))
        window.contentView = content

        let iconView = NSImageView(image: NSApp.applicationIconImage)
        iconView.frame = NSRect(x: 52, y: 164, width: 256, height: 256)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        content.addSubview(iconView)

        func centeredLabel(_ text: String, y: CGFloat, font: NSFont, color: NSColor = .labelColor) -> NSTextField {
            let label = NSTextField(labelWithString: text)
            label.font = font
            label.textColor = color
            label.alignment = .center
            label.frame = NSRect(x: 16, y: y, width: 328, height: 24)
            content.addSubview(label)
            return label
        }

        centeredLabel("macFrame", y: 128, font: .boldSystemFont(ofSize: 20))
        centeredLabel(L("Версия 1.0", "Version 1.0"), y: 106, font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
        centeredLabel(L("На основе JankyBorders (Felix Kratz), GPLv3", "Based on JankyBorders (Felix Kratz), GPLv3"), y: 40, font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
        centeredLabel("Copyright © 2026 EugeneVM", y: 18, font: .systemFont(ofSize: 11), color: .secondaryLabelColor)

        window.makeKeyAndOrderFront(nil)
    }

    @objc func selectLanguageRU() {
        language = .ru
        saveSettings()
        buildMenu()
    }

    @objc func selectLanguageEN() {
        language = .en
        saveSettings()
        buildMenu()
    }

    @objc func toggleBorders() {
        enabled.toggle()
        if enabled {
            sendCommand(["enabled=on"])
            sendCommand([String(format: "width=%d", Int(borderWidth))])
            applyCurrentColor()
        } else {
            sendCommand(["enabled=off"])
        }
        buildMenu()
        saveSettings()
    }
    
    func applyCurrentColor() {
        sendCommand([activeColorArgument()])
        saveSettings()
    }
    
    @objc func widthSliderChanged(_ sender: NSSlider) {
        borderWidth = Float(Int(sender.doubleValue))
        widthLabelItem?.title = String(format: L("Толщина: %d px.", "Width: %d px."), Int(borderWidth))
    }
    
    @objc func widthSliderEnded(_ sender: NSSlider) {
        borderWidth = Float(Int(sender.doubleValue))
        widthLabelItem?.title = String(format: L("Толщина: %d px.", "Width: %d px."), Int(borderWidth))
        sendCommand([String(format: "width=%d", Int(borderWidth))])
        saveSettings()
    }
    
    @objc func showColorPicker() {
        presentColorPicker()
    }

    func presentColorPicker() {
        NSApp.activate(ignoringOtherApps: true)
        
        if colorPanel == nil {
            let panel = NSColorPanel.shared
            panel.setTarget(self)
            panel.setAction(#selector(colorPanelChanged(_:)))
            panel.showsAlpha = false
            colorPanel = panel
        }
        
        if let panel = colorPanel {
            let shown = activeColor
            panel.color = NSColor(
                red: CGFloat((shown >> 16) & 0xFF) / 255.0,
                green: CGFloat((shown >> 8) & 0xFF) / 255.0,
                blue: CGFloat(shown & 0xFF) / 255.0,
                alpha: CGFloat((shown >> 24) & 0xFF) / 255.0
            )
            
            panel.orderFront(nil)
        }
    }
    
    @objc func colorPanelChanged(_ sender: NSColorPanel) {
        let color = sender.color
        let rgbColor = color.usingColorSpace(.deviceRGB) ?? color
        
        let r = UInt8(rgbColor.redComponent * 255)
        let g = UInt8(rgbColor.greenComponent * 255)
        let b = UInt8(rgbColor.blueComponent * 255)
        let a = UInt8(rgbColor.alphaComponent * 255)
        let picked = (UInt32(a) << 24) | (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
        activeColor = picked
        contrastMode = false
        applyCurrentColor()
        buildMenu()
    }
    
    @objc func selectPresetColor(_ sender: NSMenuItem) {
        let color = UInt32(sender.tag)
        activeColor = color
        contrastMode = false
        applyCurrentColor()
        buildMenu()
    }

    @objc func pickCustomColor() {
        NSApp.activate(ignoringOtherApps: true)
        
        let colorPanel = NSColorPanel.shared
        colorPanel.setTarget(self)
        colorPanel.setAction(#selector(applyCustomColor(_:)))
        
        let currentColor = NSColor(
            red: CGFloat((self.activeColor >> 16) & 0xFF) / 255.0,
            green: CGFloat((self.activeColor >> 8) & 0xFF) / 255.0,
            blue: CGFloat(self.activeColor & 0xFF) / 255.0,
            alpha: CGFloat((self.activeColor >> 24) & 0xFF) / 255.0
        )
        colorPanel.color = currentColor
        colorPanel.orderFront(nil)
    }
    
    @objc func applyCustomColor(_ sender: NSColorPanel) {
        let color = sender.color
        let rgbColor = color.usingColorSpace(.deviceRGB) ?? color
        
        let r = UInt8(rgbColor.redComponent * 255)
        let g = UInt8(rgbColor.greenComponent * 255)
        let b = UInt8(rgbColor.blueComponent * 255)
        let a = UInt8(rgbColor.alphaComponent * 255)
        activeColor = (UInt32(a) << 24) | (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
        contrastMode = false
        
        applyCurrentColor()
        buildMenu()
    }
    
    @objc func toggleGlow() {
        glowing.toggle()
        applyCurrentColor()
        buildMenu()
    }
    
    @objc func toggleContrast() {
        contrastMode.toggle()

        applyCurrentColor()
        if contrastMode {
            refreshContrastColorAndApply()
        }
        
        DispatchQueue.main.async { [weak self] in
            self?.buildMenu()
            self?.saveSettings()
        }
    }
    
    func logContrast(_ message: String) {
        // NSLog (unlike print) is visible in Console.app for a bundled app.
        // Also append to a file: NSLog from this app does not reliably reach
        // the unified log, and a file is the only channel that works for
        // diagnosing TCC/capture failures of the bundled app.
        NSLog("[Contrast] %@", message)
        let url = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Logs/macFrame-contrast.log")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: url), let data = "[\(Date())] \(message)\n".data(using: .utf8) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(data)
        }
    }

    static func relativeLuminance(r: Int, g: Int, b: Int) -> Double {
        func linearize(_ c: Int) -> Double {
            let s = Double(max(0, min(255, c))) / 255.0
            return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
    }

    // The inverted colour only when it actually contrasts with the wallpaper
    // average: for mid-tone wallpapers 255-avg lands almost on top of avg and
    // the border becomes invisible. Otherwise pure black or white, whichever
    // contrasts more (they cross over at relative luminance ~= 0.179).
    static func contrastColor(forAverageR r: Int, g: Int, b: Int) -> UInt32 {
        let avgLum = relativeLuminance(r: r, g: g, b: b)
        let invLum = relativeLuminance(r: 255 - r, g: 255 - g, b: 255 - b)
        let ratio = (max(avgLum, invLum) + 0.05) / (min(avgLum, invLum) + 0.05)
        if ratio >= 2.0 {
            return 0xff000000 | (UInt32(255 - r) << 16) | (UInt32(255 - g) << 8) | UInt32(255 - b)
        }
        return avgLum > 0.179 ? 0xff000000 : 0xffffffff
    }

    func averageColor(of cgImage: CGImage) -> (r: Int, g: Int, b: Int)? {
        let size = 128
        guard let context = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            logContrast("Context failed")
            return nil
        }

        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        guard let data = context.data else {
            logContrast("No pixel data")
            return nil
        }

        let pixelData = data.bindMemory(to: UInt8.self, capacity: size * size * 4)
        var totalR = 0, totalG = 0, totalB = 0
        for i in 0..<(size * size) {
            let offset = i * 4
            totalR += Int(pixelData[offset])
            totalG += Int(pixelData[offset + 1])
            totalB += Int(pixelData[offset + 2])
        }

        let count = size * size
        return (totalR / count, totalG / count, totalB / count)
    }

    // Primary path: decode the wallpaper file itself. Needs no Screen
    // Recording permission and is not fooled by windows covering the desktop.
    func averageWallpaperColorFromFile() -> (r: Int, g: Int, b: Int)? {
        guard let screen = NSScreen.main else {
            logContrast("No main screen")
            return nil
        }
        guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else {
            logContrast("No wallpaper URL")
            return nil
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            // E.g. the file lives in another app's container (wallpaper
            // rotators like Irvue) and TCC blocks the read, or it is a
            // video wallpaper.
            logContrast("Could not read wallpaper file \(url.path); falling back to screen capture")
            return nil
        }

        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 128
        ] as CFDictionary
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            logContrast("Could not decode wallpaper \(url.path) (video wallpaper?)")
            return nil
        }
        return averageColor(of: thumbnail)
    }

    // Average of a captured display image over only the pixels not covered
    // by any on-screen window (window frames mapped onto the capture grid;
    // SCWindow frames are top-left-origin, CGContext pixels bottom-up).
    func averageColor(of cgImage: CGImage, uncoveredBy windows: [SCWindow], inDisplay display: SCDisplay) -> (r: Int, g: Int, b: Int)? {
        let width = cgImage.width
        let height = cgImage.height
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        let pixelData = data.bindMemory(to: UInt8.self, capacity: width * height * 4)

        var covered = [Bool](repeating: false, count: width * height)
        let frame = display.frame
        for window in windows where window.isOnScreen {
            let rect = window.frame.intersection(frame)
            if rect.isNull || rect.isEmpty { continue }
            let x0 = max(0, Int((rect.minX - frame.minX) / frame.width * Double(width)))
            let x1 = min(width, Int(ceil((rect.maxX - frame.minX) / frame.width * Double(width))))
            let yTop0 = max(0, Int((rect.minY - frame.minY) / frame.height * Double(height)))
            let yTop1 = min(height, Int(ceil((rect.maxY - frame.minY) / frame.height * Double(height))))
            for yTop in yTop0..<yTop1 {
                let y = height - 1 - yTop
                for x in x0..<x1 {
                    covered[y * width + x] = true
                }
            }
        }

        var totalR = 0, totalG = 0, totalB = 0, count = 0
        for i in 0..<(width * height) where !covered[i] {
            totalR += Int(pixelData[i * 4])
            totalG += Int(pixelData[i * 4 + 1])
            totalB += Int(pixelData[i * 4 + 2])
            count += 1
        }
        logContrast("Uncovered pixels: \(count)/\(width * height)")
        guard count >= (width * height) / 20 else { return nil }
        return (totalR / count, totalG / count, totalB / count)
    }

    // Fallback for wallpapers that cannot be read as a file: capture the
    // display via ScreenCaptureKit and sample only the wallpaper.
    // Excluding *every* window does not work: the desktop picture itself is
    // a desktop-level window, so the result is a fully black image
    // (verified in ~/Library/Logs/macFrame-contrast.log). Hence: exclude
    // all windows except desktop-level ones, or capture everything and
    // average only pixels not covered by any window.
    func averageWallpaperColorFromScreenCapture() async -> (r: Int, g: Int, b: Int)? {
        if ProcessInfo.processInfo.environment["MACFRAME_SKIP_SCREEN_CAPTURE"] != nil {
            logContrast("Screen capture fallback disabled by MACFRAME_SKIP_SCREEN_CAPTURE")
            return nil
        }
        guard #available(macOS 15.0, *) else { return nil }

        if !CGPreflightScreenCaptureAccess() {
            guard !screenCaptureAccessRequested else {
                logContrast("Screen Recording permission denied; grant it to macFrame in System Settings > Privacy & Security > Screen Recording")
                return nil
            }
            screenCaptureAccessRequested = true
            guard CGRequestScreenCaptureAccess() else {
                logContrast("Screen Recording permission denied; grant it to macFrame in System Settings > Privacy & Security > Screen Recording")
                return nil
            }
        }
        logContrast("Screen Recording granted, attempting capture")

        do {
            let content = try await SCShareableContent.current
            let screenNumber = NSScreen.main?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            let display = content.displays.first {
                $0.displayID == CGDirectDisplayID(screenNumber?.uint32Value ?? 0)
            } ?? content.displays.first
            guard let display = display else {
                logContrast("ScreenCaptureKit: no displays in shareable content")
                return nil
            }
            logContrast("ScreenCaptureKit: \(content.displays.count) display(s), \(content.windows.count) window(s), capturing display \(display.displayID)")

            let configuration = SCStreamConfiguration()
            configuration.width = 160
            configuration.height = 90
            configuration.showsCursor = false

            // Desktop-level windows (negative layer) carry the wallpaper
            // picture itself; excluding them yields a black image.
            let desktopWindows = content.windows.filter { $0.windowLayer < 0 }
            logContrast("ScreenCaptureKit: desktop-level windows: \(desktopWindows.map { "layer=\($0.windowLayer) frame=\($0.frame) owner=\($0.owningApplication?.bundleIdentifier ?? "?") title=\($0.title ?? "")" })")
            // Desktop widgets (Notification Center gadgets sitting on the
            // desktop) are desktop-level too, but they are not wallpaper.
            let excluded = content.windows.filter {
                $0.windowLayer >= 0 || $0.owningApplication?.bundleIdentifier == "com.apple.notificationcenterui"
            }
            do {
                let filter = SCContentFilter(display: display, excludingWindows: excluded)
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                if let avg = averageColor(of: image), avg.r + avg.g + avg.b > 12 {
                    logContrast("ScreenCaptureKit: captured excluding non-desktop windows (\(excluded.count)), \(image.width)x\(image.height), avg \(avg)")
                    return avg
                }
                logContrast("ScreenCaptureKit: exclusion capture was (near-)black, falling back to uncovered-pixel sampling")
            } catch {
                logContrast("ScreenCaptureKit exclusion capture failed: \(error), falling back to uncovered-pixel sampling")
            }

            do {
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                logContrast("ScreenCaptureKit: captured full display, \(image.width)x\(image.height)")
                return averageColor(of: image, uncoveredBy: content.windows, inDisplay: display)
            } catch {
                logContrast("ScreenCaptureKit full-display capture failed: \(error)")
                return nil
            }
        } catch {
            logContrast("ScreenCaptureKit shareable content failed: \(error)")
            return nil
        }
    }

    // Captured averages fluctuate a few units between captures of the same
    // wallpaper (menu bar, desktop widgets, capture timing); near the
    // black/white crossover luminance that flips the border black<->white
    // for no visible reason. Keep the previous colour while the average
    // stays within noise of the previous one.
    func contrastColor(forAverage avg: (r: Int, g: Int, b: Int)) -> UInt32 {
        if let last = lastWallpaperAverage, let color = lastContrastColorForAverage,
           abs(avg.r - last.r) <= 12, abs(avg.g - last.g) <= 12, abs(avg.b - last.b) <= 12 {
            return color
        }
        let color = Self.contrastColor(forAverageR: avg.r, g: avg.g, b: avg.b)
        lastWallpaperAverage = avg
        lastContrastColorForAverage = color
        return color
    }

    func refreshContrastColor() async -> (color: UInt32, isFallback: Bool) {
        if let avg = averageWallpaperColorFromFile() {
            let color = contrastColor(forAverage: avg)
            logContrast(String(format: "Wallpaper avg R=%d G=%d B=%d -> contrast 0x%08x", avg.r, avg.g, avg.b, color))
            return (color, false)
        }
        if let avg = await averageWallpaperColorFromScreenCapture() {
            let color = contrastColor(forAverage: avg)
            logContrast(String(format: "Captured wallpaper avg R=%d G=%d B=%d -> contrast 0x%08x", avg.r, avg.g, avg.b, color))
            return (color, false)
        }
        let dark = await MainActor.run {
            NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        logContrast("Could not sample wallpaper; falling back to appearance (\(dark ? "dark -> white" : "light -> black"))")
        return (dark ? 0xffffffff : 0xff000000, true)
    }

    // The appearance fallback above is indistinguishable from "working" for
    // the user (white frame in dark mode, black in light mode), so tell them
    // how to unlock real wallpaper sampling instead of failing silently.
    // Happens when the wallpaper file lives in another app's protected
    // container (e.g. a wallpaper rotator) and Screen Recording is denied:
    // CGRequestScreenCaptureAccess alone never re-prompts after a denial.
    func maybeShowScreenRecordingAlertIfNeeded() {
        guard contrastMode else { return }
        guard ProcessInfo.processInfo.environment["MACFRAME_SKIP_SCREEN_CAPTURE"] == nil else { return }
        guard !CGPreflightScreenCaptureAccess() else { return }
        guard !defaults.bool(forKey: "hasAskedScreenRecording") else { return }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = L("Авто-контраст не может прочитать файл обоев", "Auto-contrast cannot read the wallpaper file")
        alert.informativeText = L("Файл обоев хранится в защищённом контейнере другого приложения (например, ротатора обоев), и macOS не даёт его прочитать. Разрешите macFrame доступ к записи экрана (Screen Recording) в настройках — тогда приложение снимет сами обои. Без разрешения рамка подбирается только по тёмной или светлой теме.", "The wallpaper file is stored in another app's protected container (e.g. a wallpaper rotator) and macOS will not let us read it. Allow macFrame Screen Recording access in Settings — the app will then capture the wallpaper itself. Without permission, the frame is picked by dark/light appearance only.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("Открыть настройки", "Open Settings"))
        alert.addButton(withTitle: L("Больше не показывать", "Don’t ask again"))

        if alert.runModal() == .alertFirstButtonReturn {
            let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
            NSWorkspace.shared.open(url)
        } else {
            defaults.set(true, forKey: "hasAskedScreenRecording")
        }
    }

    func refreshContrastColorAndApply() {
        guard contrastMode, !contrastRefreshInFlight else { return }
        contrastRefreshInFlight = true
        let signature = currentWallpaperSignature()
        Task { [weak self] in
            guard let self = self else { return }
            let result = await self.refreshContrastColor()
            await MainActor.run {
                self.contrastRefreshInFlight = false
                // Wallpaper changed again (or the mode was toggled off) while
                // capturing: drop the stale result; the observer will re-run.
                guard self.contrastMode, self.currentWallpaperSignature() == signature else { return }
                self.contrastColor = result.color
                self.applyCurrentColor()
                if result.isFallback {
                    self.maybeShowScreenRecordingAlertIfNeeded()
                }
            }
        }
    }

    @objc func quitBorders() {
        // Ask the daemon (same executable, daemon mode) to exit via its
        // socket; spawning a fresh daemon-mode process with __quit
        // forwards the request if a daemon is running.
        let task = bordersTask(arguments: ["__quit"])
        try? task.run()
        task.waitUntilExit()
        NSApp.terminate(nil)
    }
}

@main
struct MacFrameMain {
    static func main() {
        // Diagnostic: capture the full display (including windows) to a
        // PNG in the temp directory and exit. Used to visually verify
        // border alignment at screen edges.
        if CommandLine.arguments.contains("--debug-screenshot") {
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.accessory)
            Task {
                guard #available(macOS 15.0, *) else { print("unsupported"); exit(1) }
                do {
                    let content = try await SCShareableContent.current
                    guard let display = content.displays.first else { print("no display"); exit(1) }
                    let filter = SCContentFilter(display: display, excludingWindows: [])
                    let configuration = SCStreamConfiguration()
                    configuration.width = display.width
                    configuration.height = display.height
                    configuration.showsCursor = false
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                    let rep = NSBitmapImageRep(cgImage: image)
                    guard let data = rep.representation(using: .png, properties: [:]) else { print("encode failed"); exit(1) }
                    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("macframe-debug.png")
                    try data.write(to: url)
                    print(url.path)
                    exit(0)
                } catch {
                    print("capture failed: \(error)")
                    exit(1)
                }
            }
            dispatchMain()
        }
// Daemon mode: the tray spawns this same executable with
// --swiftborders-daemon to run the border daemon (see SwiftBorders.swift).
if CommandLine.arguments.contains("--swiftborders-daemon") {
    let daemonArgs = Array(CommandLine.arguments.dropFirst().filter { $0 != "--swiftborders-daemon" })
    SwiftBordersMain.run(arguments: daemonArgs)
}

// Diagnostic mode: `macFrame --contrast-test` prints the autocontrast colour
// for the current wallpaper (and the reason if sampling fails) and exits,
// without starting the tray or the borders process.
if CommandLine.arguments.contains("--contrast-test") {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    let testController = TrayController()
    Task {
        let result = await testController.refreshContrastColor()
        print(String(format: "[Contrast] result=0x%08x fallback=%d", result.color, result.isFallback ? 1 : 0))
        exit(0)
    }
    // Service the main actor/queue (refreshContrastColor hops to it for
    // NSApp.effectiveAppearance) instead of blocking the main thread.
    dispatchMain()
}

let app = NSApplication.shared
let controller = TrayController()
app.delegate = controller
app.setActivationPolicy(.accessory)
app.activate(ignoringOtherApps: true)
app.run()

    }
}
