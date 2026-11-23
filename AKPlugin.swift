//
//  AKPlugin.swift
//  AKInterface
//
//  Created by Isaac Marovitz on 13/09/2022.
//

import AppKit
import CoreGraphics
import Foundation

// Add a lightweight struct so we can decode only the flag we care about
private struct AKAppSettingsData: Codable {
    var hideTitleBar: Bool?
    var floatingWindow: Bool?
    var resolution: Int?
    var resizableAspectRatioWidth: Int?
    var resizableAspectRatioHeight: Int?
}

private struct SavedWindowState {
    var styleMask: NSWindow.StyleMask
    var frame: NSRect
    var level: NSWindow.Level
    var hasShadow: Bool
    var collectionBehavior: NSWindow.CollectionBehavior
    var titleVisibility: NSWindow.TitleVisibility
    var titlebarAppearsTransparent: Bool
    var isMovable: Bool
    var isMovableByWindowBackground: Bool
    var contentAspectRatio: NSSize
    var presentationOptions: NSApplication.PresentationOptions
}

class AKPlugin: NSObject, Plugin {
    private var directDisplayEnabled: Bool =
        ProcessInfo.processInfo.environment["PTMC_DIRECT_DISPLAY"] == "1"
    private var savedWindowState: SavedWindowState?
    private var hiddenTitlebarViews: [NSView] = []
    private var pendingBorderlessAfterSpaceExit = false

    private(set) var isBorderlessFullscreen: Bool = false

    required override init() {
        super.init()
        if let window = self.primaryWindow() {
            self.configureWindowChrome(window)
            self.applyDirectDisplay(to: window)
            NSWindow.allowsAutomaticWindowTabbing = true
        }

        // Apply the same appearance rules to any subsequent windows that may be created
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main) { [weak self] notif in
                guard let self = self, let win = notif.object as? NSWindow else { return }
                if !self.isBorderlessFullscreen {
                    self.configureWindowChrome(win)
                }
                self.applyDirectDisplay(to: win)
        }

        NotificationCenter.default.addObserver(
            forName: NSWindow.didEnterFullScreenNotification,
            object: nil,
            queue: .main) { [weak self] notif in
                guard let self = self, let win = notif.object as? NSWindow else { return }
                self.applyDirectDisplay(to: win)
        }

        NotificationCenter.default.addObserver(
            forName: NSWindow.didExitFullScreenNotification,
            object: nil,
            queue: .main) { [weak self] notif in
                guard let self = self, let win = notif.object as? NSWindow else { return }
                self.restoreTitlebarViewsIfNeeded()
                self.applyDirectDisplay(to: win)
                if self.pendingBorderlessAfterSpaceExit {
                    self.pendingBorderlessAfterSpaceExit = false
                    DispatchQueue.main.async {
                        self.enterBorderlessFullscreen(win)
                    }
                }
        }
    }

    private func primaryWindow() -> NSWindow? {
        if let key = NSApplication.shared.keyWindow {
            return key
        }
        if let main = NSApplication.shared.mainWindow {
            return main
        }
        return NSApplication.shared.windows.first { $0.canBecomeMain || $0.styleMask.contains(.resizable) }
            ?? NSApplication.shared.windows.first
    }

    private func configureWindowChrome(_ window: NSWindow) {
        window.styleMask.insert([.resizable])
        window.collectionBehavior = [.fullScreenPrimary, .managed, .participatesInCycle]
        window.isMovable = true
        window.isMovableByWindowBackground = true

        if self.hideTitleBarSetting == true {
            window.styleMask.insert([.fullSizeContentView])
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.toolbar = nil
            window.title = ""
        }

        if self.floatingWindowSetting == true {
            window.level = .floating
        }

        if let aspectRatio = self.aspectRatioSetting {
            window.contentAspectRatio = aspectRatio
        }
    }

    private func applyDirectDisplay(to window: NSWindow) {
        let isSpaceFS = window.styleMask.contains(.fullScreen)
        let shouldFlatten = self.directDisplayEnabled || self.isBorderlessFullscreen

        if shouldFlatten {
            window.isOpaque = true
            window.backgroundColor = .black
            window.hasShadow = (isSpaceFS || self.isBorderlessFullscreen) ? false : window.hasShadow
            self.flattenLayerTree(for: window)
        }

        if isSpaceFS && (self.hideTitleBarSetting || self.directDisplayEnabled) {
            self.hideTitlebarViews(in: window)
        } else if !self.isBorderlessFullscreen && !isSpaceFS {
            self.restoreTitlebarViewsIfNeeded()
        }
    }

    private func flattenLayerTree(for window: NSWindow) {
        let roots = [window.contentView, window.contentView?.superview].compactMap { $0 }
        for view in roots {
            view.wantsLayer = true
            if let layer = view.layer {
                layer.isOpaque = true
                layer.cornerRadius = 0
                layer.masksToBounds = false
                layer.shadowOpacity = 0
                layer.opacity = 1.0
                layer.backgroundColor = NSColor.black.cgColor
            }
        }
    }

    private func hideTitlebarViews(in window: NSWindow) {
        guard let themeFrame = window.contentView?.superview else { return }
        for subview in themeFrame.subviews where subview != window.contentView {
            let className = NSStringFromClass(type(of: subview))
            if className.contains("Titlebar") && !subview.isHidden {
                subview.isHidden = true
                if !self.hiddenTitlebarViews.contains(subview) {
                    self.hiddenTitlebarViews.append(subview)
                }
            }
        }
    }

    private func restoreTitlebarViewsIfNeeded() {
        for view in self.hiddenTitlebarViews {
            view.isHidden = false
        }
        self.hiddenTitlebarViews.removeAll()
    }

    func refreshDirectDisplayWindow(_ enabled: Bool) {
        DispatchQueue.main.async {
            self.directDisplayEnabled = enabled
            if let win = self.primaryWindow() {
                self.applyDirectDisplay(to: win)
            }
        }
    }

    @discardableResult
    func toggleBorderlessFullscreen() -> Bool {
        let next = !self.isBorderlessFullscreen
        self.setBorderlessFullscreen(next)
        return next
    }

    func setBorderlessFullscreen(_ enabled: Bool) {
        DispatchQueue.main.async {
            guard let win = self.primaryWindow() else { return }
            if enabled {
                if win.styleMask.contains(.fullScreen) {
                    self.pendingBorderlessAfterSpaceExit = true
                    win.toggleFullScreen(nil)
                } else if !self.isBorderlessFullscreen {
                    self.enterBorderlessFullscreen(win)
                }
            } else {
                self.pendingBorderlessAfterSpaceExit = false
                if self.isBorderlessFullscreen {
                    self.exitBorderlessFullscreen(win)
                }
            }
        }
    }

    private func enterBorderlessFullscreen(_ window: NSWindow) {
        guard let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        if self.savedWindowState == nil {
            self.savedWindowState = SavedWindowState(
                styleMask: window.styleMask,
                frame: window.frame,
                level: window.level,
                hasShadow: window.hasShadow,
                collectionBehavior: window.collectionBehavior,
                titleVisibility: window.titleVisibility,
                titlebarAppearsTransparent: window.titlebarAppearsTransparent,
                isMovable: window.isMovable,
                isMovableByWindowBackground: window.isMovableByWindowBackground,
                contentAspectRatio: window.contentAspectRatio,
                presentationOptions: NSApplication.shared.presentationOptions
            )
        }

        self.isBorderlessFullscreen = true
        NSApplication.shared.presentationOptions = [.hideDock, .hideMenuBar]
        window.contentAspectRatio = NSSize(width: 0, height: 0)
        window.styleMask = [.borderless]
        window.level = .normal
        window.isOpaque = true
        window.hasShadow = false
        window.backgroundColor = .black
        window.isMovable = false
        window.isMovableByWindowBackground = false
        self.hideTitlebarViews(in: window)
        self.flattenLayerTree(for: window)
        window.setFrame(screen.frame, display: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func exitBorderlessFullscreen(_ window: NSWindow) {
        self.isBorderlessFullscreen = false
        self.restoreTitlebarViewsIfNeeded()
        guard let saved = self.savedWindowState else {
            NSApplication.shared.presentationOptions = []
            return
        }
        self.savedWindowState = nil
        NSApplication.shared.presentationOptions = saved.presentationOptions
        window.styleMask = saved.styleMask
        window.collectionBehavior = saved.collectionBehavior
        window.titleVisibility = saved.titleVisibility
        window.titlebarAppearsTransparent = saved.titlebarAppearsTransparent
        window.level = saved.level
        window.hasShadow = saved.hasShadow
        window.isMovable = saved.isMovable
        window.isMovableByWindowBackground = saved.isMovableByWindowBackground
        window.contentAspectRatio = saved.contentAspectRatio
        window.setFrame(saved.frame, display: true)
        self.applyDirectDisplay(to: window)
        window.makeKeyAndOrderFront(nil)
    }

    func directDisplayWindowDiagnostics() -> [String: Any] {
        guard let window = self.primaryWindow() else {
            return [
                "windowMode": "windowed",
                "windowCoversScreen": false,
                "isScaledDisplay": false,
                "safeAreaTop": 0
            ]
        }

        let isSpaceFS = window.styleMask.contains(.fullScreen)
        let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first
        let screenFrame = screen?.frame ?? .zero
        let coversScreen = abs(window.frame.width - screenFrame.width) <= 1.0 &&
            abs(window.frame.height - screenFrame.height) <= 1.0
        let safeTop = Int((screen?.safeAreaInsets.top ?? 0).rounded())

        var isScaledDisplay = false
        let displayKey = NSDeviceDescriptionKey("NSScreenNumber")
        if let displayID = (screen?.deviceDescription[displayKey] as? NSNumber)?.uint32Value,
           let curMode = CGDisplayCopyDisplayMode(displayID) {
            let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
            if let allModes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode] {
                let nativeFlag: UInt32 = 0x2000000
                let hasNativeFlag = allModes.contains { ($0.ioFlags & nativeFlag) != 0 }
                if hasNativeFlag {
                    isScaledDisplay = (curMode.ioFlags & nativeFlag) == 0
                }
            }
        }

        let winMode: String
        if self.isBorderlessFullscreen {
            winMode = "borderless_fs"
        } else if isSpaceFS {
            winMode = "space_fs"
        } else {
            winMode = "windowed"
        }

        return [
            "windowMode": winMode,
            "windowWidth": Int(window.frame.width.rounded()),
            "windowHeight": Int(window.frame.height.rounded()),
            "screenWidth": Int(screenFrame.width.rounded()),
            "screenHeight": Int(screenFrame.height.rounded()),
            "safeAreaTop": safeTop,
            "windowCoversScreen": coversScreen,
            "isScaledDisplay": isScaledDisplay,
            "hasShadow": window.hasShadow,
            "isOpaque": window.isOpaque,
            "backingScaleFactor": Double(window.backingScaleFactor)
        ]
    }

    var screenCount: Int {
        NSScreen.screens.count
    }

    var mousePoint: CGPoint {
        primaryWindow()?.mouseLocationOutsideOfEventStream ?? CGPoint()
    }

    var windowFrame: CGRect {
        primaryWindow()?.frame ?? CGRect()
    }

    var isMainScreenEqualToFirst: Bool {
        return NSScreen.main == NSScreen.screens.first
    }

    var mainScreenFrame: CGRect {
        return (NSScreen.main ?? NSScreen.screens.first)?.frame ?? CGRect()
    }

    var isFullscreen: Bool {
        if self.isBorderlessFullscreen {
            return true
        }
        return primaryWindow()?.styleMask.contains(.fullScreen) ?? false
    }

    var cmdPressed: Bool = false
    var cursorHideLevel = 0
    func hideCursor() {
        NSCursor.hide()
        cursorHideLevel += 1
        CGAssociateMouseAndMouseCursorPosition(0)
        warpCursor()
    }

    func hideCursorMove() {
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    func warpCursor() {
        guard let firstScreen = NSScreen.screens.first else { return }
        let frame = windowFrame
        // Convert from NS coordinates to CG coordinates
        CGWarpMouseCursorPosition(CGPoint(x: frame.midX, y: firstScreen.frame.height - frame.midY))
    }

    func unhideCursor() {
        NSCursor.unhide()
        cursorHideLevel -= 1
        if cursorHideLevel <= 0 {
            CGAssociateMouseAndMouseCursorPosition(1)
        }
    }

    func terminateApplication() {
        NSApplication.shared.terminate(self)
    }

    private var modifierFlag: UInt = 0

    // swiftlint:disable:next function_body_length
    func setupKeyboard(keyboard: @escaping (UInt16, Bool, Bool, Bool) -> Bool,
                       swapMode: @escaping () -> Bool) {
        func checkCmd(modifier: NSEvent.ModifierFlags) -> Bool {
            if modifier.contains(.command) {
                self.cmdPressed = true
                return true
            } else if self.cmdPressed {
                self.cmdPressed = false
            }
            return false
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            if checkCmd(modifier: event.modifierFlags) {
                return event
            }
            let consumed = keyboard(event.keyCode, true, event.isARepeat,
                                    event.modifierFlags.contains(.control))
            if consumed {
                return nil
            }
            return event
        })
        NSEvent.addLocalMonitorForEvents(matching: .keyUp, handler: { event in
            if checkCmd(modifier: event.modifierFlags) {
                return event
            }
            let consumed = keyboard(event.keyCode, false, false,
                                    event.modifierFlags.contains(.control))
            if consumed {
                return nil
            }
            return event
        })
        NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { event in
            if checkCmd(modifier: event.modifierFlags) {
                return event
            }
            let pressed = self.modifierFlag < event.modifierFlags.rawValue
            let changed = self.modifierFlag ^ event.modifierFlags.rawValue
            self.modifierFlag = event.modifierFlags.rawValue
            let changedFlags = NSEvent.ModifierFlags(rawValue: changed)
            if pressed && changedFlags.contains(.option) {
                if swapMode() {
                    return nil
                }
                return event
            }
            let consumed = keyboard(event.keyCode, pressed, false,
                                    event.modifierFlags.contains(.control))
            if consumed {
                return nil
            }
            return event
        })
    }

    func setupMouseMoved(_ mouseMoved: @escaping (CGFloat, CGFloat) -> Bool) {
        let mask: NSEvent.EventTypeMask = [.leftMouseDragged, .otherMouseDragged, .rightMouseDragged]
        NSEvent.addLocalMonitorForEvents(matching: mask, handler: { event in
            let consumed = mouseMoved(event.deltaX, event.deltaY)
            if consumed {
                return nil
            }
            return event
        })
        // transpass mouse moved event when no button pressed, for traffic light button to light up
        NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { event in
            _ = mouseMoved(event.deltaX, event.deltaY)
            return event
        })
    }

    func setupMouseButton(left: Bool, right: Bool, _ consumed: @escaping (Int, Bool) -> Bool) {
        let downType: NSEvent.EventTypeMask = left ? .leftMouseDown : right ? .rightMouseDown : .otherMouseDown
        let upType: NSEvent.EventTypeMask = left ? .leftMouseUp : right ? .rightMouseUp : .otherMouseUp

        // Helper to detect whether the event is inside any of the window "traffic-light" buttons
        func isInTrafficLightArea(_ event: NSEvent) -> Bool {
            if self.hideTitleBarSetting == false {
                return false
            }
            guard let win = event.window else { return false }
            let pointInWindow = event.locationInWindow
            let buttonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton, .fullScreenButton]
            for type in buttonTypes {
                if let button = win.standardWindowButton(type) {
                    let localPoint = button.convert(pointInWindow, from: nil) // convert from window coords
                    if button.bounds.contains(localPoint) {
                        return true
                    }
                }
            }
            return false
        }

        NSEvent.addLocalMonitorForEvents(matching: downType, handler: { event in
            // Always allow clicks on the window traffic-light buttons to pass through
            if isInTrafficLightArea(event) {
                return event
            }

            // Detect double-clicks on the title-bar area (respecting system preference)

            if left && event.clickCount == 2, self.hideTitleBarSetting, let win = event.window {
                let contentRect = win.contentLayoutRect
                // Title-bar area is the region above contentLayoutRect
                if event.locationInWindow.y > contentRect.maxY {
                    win.performZoom(nil)
                    return nil
                }
            }

            // For traffic light buttons when fullscreen
            if event.window != self.primaryWindow() {
                return event
            }
            if consumed(event.buttonNumber, true) {
                return nil
            }
            return event
        })
        NSEvent.addLocalMonitorForEvents(matching: upType, handler: { event in
            // Always allow releases on the traffic-light buttons to pass through
            if isInTrafficLightArea(event) {
                return event
            }
            if consumed(event.buttonNumber, false) {
                return nil
            }
            return event
        })
    }

    func setupScrollWheel(_ onMoved: @escaping (CGFloat, CGFloat) -> Bool) {
        NSEvent.addLocalMonitorForEvents(matching: NSEvent.EventTypeMask.scrollWheel, handler: { event in
            var deltaX = event.scrollingDeltaX, deltaY = event.scrollingDeltaY
            if !event.hasPreciseScrollingDeltas {
                deltaX *= 16
                deltaY *= 16
            }
            let consumed = onMoved(deltaX, deltaY)
            if consumed {
                return nil
            }
            return event
        })
    }

    func urlForApplicationWithBundleIdentifier(_ value: String) -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: value)
    }

    func setMenuBarVisible(_ visible: Bool) {
        NSMenu.setMenuBarVisible(visible)
    }

    /// Convenience instance property that exposes the cached static preference.
    private var hideTitleBarSetting: Bool { Self.akAppSettingsData?.hideTitleBar ?? false }
    private var floatingWindowSetting: Bool { Self.akAppSettingsData?.floatingWindow ?? false }
    private var aspectRatioSetting: NSSize? {
        guard Self.akAppSettingsData?.resolution == 6 else {
            return nil
        }
        let width = Self.akAppSettingsData?.resizableAspectRatioWidth ?? 0
        let height = Self.akAppSettingsData?.resizableAspectRatioHeight ?? 0
        guard width > 0 && height > 0 else {
            return nil
        }
        return NSSize(width: width, height: height)
    }

    fileprivate static var akAppSettingsData: AKAppSettingsData? = {
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? ""
        let settingsURL = URL(fileURLWithPath: "/Users/\(NSUserName())/Library/Containers/io.playcover.PlayCover")
            .appendingPathComponent("App Settings")
            .appendingPathComponent("\(bundleIdentifier).plist")
        guard let data = try? Data(contentsOf: settingsURL),
              let decoded = try? PropertyListDecoder().decode(AKAppSettingsData.self, from: data) else {
            return nil
        }
        return decoded
    }()
}
