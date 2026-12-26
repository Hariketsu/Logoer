//
//  LogoerApp.swift
//  Logoer
//
//  Created by apple on 2024/7/18.
//

import SwiftUI
import Sparkle
import CoreGraphics
import IOKit.ps
import ScreenCaptureKit
import SDWebImageSwiftUI

let ud = UserDefaults.standard
var deviceType = "Mac"
var aboveSonoma = false
var aboveSequoia = false
var dataModel = DataModel()
var updaterController: SPUStandardUpdaterController!

@_silgen_name("CGSMainConnectionID")
private func CGSMainConnectionID() -> Int32

@_silgen_name("CGSCopyManagedDisplaySpaces")
private func CGSCopyManagedDisplaySpaces(_ cid: Int32) -> CFArray?

@MainActor
final class LogoCoordinator {
    static let shared = LogoCoordinator()

    private var logoWindows: [CGDirectDisplayID: (window: NSWindow, hasNotch: Bool)] = [:]
    private let iconCache = NSCache<NSString, NSImage>()
    private var batteryRunLoopSource: CFRunLoopSource?
    private var periodicMaskTimer: Timer?
    private var maskDebounceWorkItem: DispatchWorkItem?
    private var fullScreenFollowUpWorkItem: DispatchWorkItem?
    private var activeMaskTask: Task<Void, Never>?
    private var cachedDisplayMap: [CGDirectDisplayID: Any] = [:]

    private init() {
        iconCache.countLimit = 128
    }

    func start() {
        deviceType = getMacDeviceType()
        if #available(macOS 14, *) { aboveSonoma = true }
        if #available(macOS 15, *) { aboveSequoia = true }

        if let savedURL = ud.url(forKey: "userImage") {
            dataModel.loadCustomImage(from: savedURL)
        }
        dataModel.appIcon = cachedIcon(for: NSWorkspace.shared.frontmostApplication)
        dataModel.hasScreenCaptureAccess = CGPreflightScreenCaptureAccess()

        syncLogoWindows()
        updateFullScreenState()
        updateBatteryMonitoring()
        updatePeriodicMaskTimer()
        scheduleMaskRefresh(delay: 0.1)
    }

    func stop() {
        maskDebounceWorkItem?.cancel()
        fullScreenFollowUpWorkItem?.cancel()
        activeMaskTask?.cancel()
        periodicMaskTimer?.invalidate()
        periodicMaskTimer = nil
        stopBatteryMonitoring()
    }

    func invalidateDisplayCache() {
        cachedDisplayMap.removeAll()
    }

    func syncLogoWindows(noCache: Bool = false) {
        if noCache {
            SDImageCache.shared.clearMemory()
            SDImageCache.shared.clearDisk()
            if let savedURL = ud.url(forKey: "userImage") {
                dataModel.loadCustomImage(from: savedURL, forceReload: true)
            }
        }

        let screens = NSScreen.screens
        var activeIDs = Set<CGDirectDisplayID>()

        for screen in screens {
            guard let displayID = screen.displayID else { continue }
            activeIDs.insert(displayID)
            let hasNotch = screen.hasTopNotchDesign
            let origin = logoOrigin(for: screen)

            if let existing = logoWindows[displayID], existing.hasNotch == hasNotch {
                existing.window.setFrameOrigin(origin)
                existing.window.orderFrontRegardless()
            } else {
                existingWindowClose(displayID)
                let window = makeLogoWindow(displayID: displayID, hasNotch: hasNotch, origin: origin)
                logoWindows[displayID] = (window, hasNotch)
                window.orderFrontRegardless()
            }
        }

        for displayID in logoWindows.keys where !activeIDs.contains(displayID) {
            existingWindowClose(displayID)
        }
    }

    private func existingWindowClose(_ displayID: CGDirectDisplayID) {
        if let entry = logoWindows.removeValue(forKey: displayID) {
            entry.window.orderOut(nil)
            entry.window.close()
        }
    }

    private func makeLogoWindow(displayID: CGDirectDisplayID, hasNotch: Bool, origin: NSPoint) -> NSWindow {
        let logo = NSWindow(
            contentRect: NSRect(x: origin.x, y: origin.y, width: 24, height: 24),
            styleMask: [.fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        logo.contentView = NSHostingView(rootView: ContentView(model: dataModel, displayID: displayID, hasTopNotchDesign: hasNotch))
        logo.title = "logo".local
        logo.isOpaque = false
        logo.hasShadow = false
        logo.isRestorable = false
        logo.ignoresMouseEvents = true
        logo.isReleasedWhenClosed = false
        logo.level = .statusBar
        logo.backgroundColor = .clear
        logo.collectionBehavior = [.canJoinAllSpaces, .transient, .stationary, .ignoresCycle]
        logo.setFrameOrigin(origin)
        return logo
    }

    private func logoOrigin(for screen: NSScreen) -> NSPoint {
        let calculatedMenuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
        let appleMenuBarHeight: CGFloat
        if calculatedMenuBarHeight > 1 {
            appleMenuBarHeight = calculatedMenuBarHeight - 1
        } else if #available(macOS 12, *), screen.safeAreaInsets.top > 0 {
            appleMenuBarHeight = screen.safeAreaInsets.top - 1
        } else {
            appleMenuBarHeight = NSStatusBar.system.thickness
        }
        return NSPoint(
            x: 15 + screen.frame.minX,
            y: screen.frame.minY + screen.frame.height - appleMenuBarHeight / 2 - 12
        )
    }

    func handleActivatedApplication(_ app: NSRunningApplication?) {
        let style = ud.string(forKey: "logoStyle") ?? "rainbow"
        if style == "appicon" {
            dataModel.appIcon = cachedIcon(for: app)
        }
        updateFullScreenState()
        if ud.bool(forKey: "maskMode") {
            scheduleMaskRefresh(delay: 0.35)
        }
    }

    func handleStyleChanged() {
        let style = ud.string(forKey: "logoStyle") ?? "rainbow"
        if style == "appicon" {
            dataModel.appIcon = cachedIcon(for: NSWorkspace.shared.frontmostApplication)
        } else if style == "custom", let savedURL = ud.url(forKey: "userImage") {
            dataModel.loadCustomImage(from: savedURL)
        }
        updateBatteryMonitoring()
    }

    func handleMaskModeChanged(enabled: Bool) {
        if enabled {
            if !CGPreflightScreenCaptureAccess() {
                CGRequestScreenCaptureAccess()
            }
            dataModel.hasScreenCaptureAccess = CGPreflightScreenCaptureAccess()
            scheduleMaskRefresh(delay: 0.05)
        } else {
            maskDebounceWorkItem?.cancel()
            activeMaskTask?.cancel()
            dataModel.masks.removeAll()
        }
        updatePeriodicMaskTimer()
    }

    func refreshPermissionStatus() {
        let granted = CGPreflightScreenCaptureAccess()
        let changed = (granted != dataModel.hasScreenCaptureAccess)
        dataModel.hasScreenCaptureAccess = granted
        if granted && ud.bool(forKey: "maskMode") && (changed || dataModel.masks.isEmpty) {
            scheduleMaskRefresh(delay: 0.1)
        }
    }

    func updatePeriodicMaskTimer() {
        periodicMaskTimer?.invalidate()
        periodicMaskTimer = nil
        guard ud.bool(forKey: "maskMode"), ud.bool(forKey: "maskAutoRefresh") else { return }
        let rawInterval = ud.integer(forKey: "maskInterval")
        let interval = TimeInterval(max(5, rawInterval == 0 ? 30 : rawInterval))
        periodicMaskTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleMaskRefresh(delay: 0)
            }
        }
        periodicMaskTimer?.tolerance = min(5.0, interval * 0.2)
    }

    func updateBatteryMonitoring() {
        let style = ud.string(forKey: "logoStyle") ?? "rainbow"
        if style == "battery" {
            dataModel.battery = getPowerState()
            startBatteryMonitoring()
        } else {
            stopBatteryMonitoring()
        }
    }

    private func startBatteryMonitoring() {
        guard batteryRunLoopSource == nil else { return }
        let callback: IOPowerSourceCallbackType = { _ in
            DispatchQueue.main.async {
                if (ud.string(forKey: "logoStyle") ?? "rainbow") == "battery" {
                    dataModel.battery = getPowerState()
                }
            }
        }
        if let source = IOPSNotificationCreateRunLoopSource(callback, nil)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            batteryRunLoopSource = source
        }
    }

    private func stopBatteryMonitoring() {
        if let source = batteryRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
            batteryRunLoopSource = nil
        }
    }

    func updateFullScreenState(withFollowUp: Bool = false) {
        let previous = dataModel.fullScreenDisplayIDs
        let current = currentFullScreenDisplayIDs()
        if current != previous {
            dataModel.fullScreenDisplayIDs = current
            if current.count < previous.count && ud.bool(forKey: "maskMode") {
                scheduleMaskRefresh(delay: 0.5)
            }
        }
        if withFollowUp {
            fullScreenFollowUpWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.updateFullScreenState(withFollowUp: false)
            }
            fullScreenFollowUpWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
        }
    }

    private func currentFullScreenDisplayIDs() -> Set<CGDirectDisplayID> {
        var result = Set<CGDirectDisplayID>()
        guard let rawSpaces = CGSCopyManagedDisplaySpaces(CGSMainConnectionID()) as? [[String: Any]] else {
            return result
        }

        var displayIDByUUID: [String: CGDirectDisplayID] = [:]
        for screen in NSScreen.screens {
            guard let displayID = screen.displayID,
                  let uuidRef = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
                  let uuidString = CFUUIDCreateString(nil, uuidRef) as String? else {
                continue
            }
            displayIDByUUID[uuidString.uppercased()] = displayID
        }

        for displayInfo in rawSpaces {
            guard let currentSpace = displayInfo["Current Space"] as? [String: Any],
                  let spaceType = currentSpace["type"] as? Int,
                  spaceType == 4 else {
                continue
            }
            if let identifier = displayInfo["Display Identifier"] as? String {
                if let displayID = displayIDByUUID[identifier.uppercased()] {
                    result.insert(displayID)
                } else if identifier == "Main", let mainID = NSScreen.screens.first(where: { $0.isMainScreen })?.displayID {
                    result.insert(mainID)
                }
            }
        }
        return result
    }

    func scheduleMaskRefresh(delay: TimeInterval = 0.3) {
        guard ud.bool(forKey: "maskMode") else { return }
        maskDebounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.runMaskCapture()
        }
        maskDebounceWorkItem = work
        if delay <= 0 {
            DispatchQueue.main.async(execute: work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func runMaskCapture() {
        guard ud.bool(forKey: "maskMode") else { return }
        let granted = CGPreflightScreenCaptureAccess()
        dataModel.hasScreenCaptureAccess = granted
        guard granted else { return }

        guard #available(macOS 14.0, *) else { return }

        activeMaskTask?.cancel()
        activeMaskTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.captureMasksInProcess()
        }
    }

    @available(macOS 14.0, *)
    private func captureMasksInProcess() async {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }

        var scDisplays = cachedDisplayMap as? [CGDirectDisplayID: SCDisplay] ?? [:]
        let neededIDs = Set(screens.compactMap { $0.displayID })
        if !neededIDs.isSubset(of: scDisplays.keys) {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                scDisplays = Dictionary(uniqueKeysWithValues: content.displays.map { ($0.displayID, $0) })
                cachedDisplayMap = scDisplays
            } catch {
                return
            }
        }

        if Task.isCancelled { return }

        var updated = dataModel.masks
        var invalidatedOnce = false

        for screen in screens {
            if Task.isCancelled { return }
            guard let displayID = screen.displayID else { continue }
            if dataModel.fullScreenDisplayIDs.contains(displayID) { continue }
            guard let scDisplay = scDisplays[displayID] else { continue }

            if let image = await captureSingleDisplayMask(scDisplay: scDisplay, scaleFactor: screen.backingScaleFactor) {
                updated[displayID] = image
            } else if !invalidatedOnce {
                invalidatedOnce = true
                cachedDisplayMap.removeAll()
            }
        }

        if Task.isCancelled { return }
        for key in updated.keys where !neededIDs.contains(key) {
            updated.removeValue(forKey: key)
        }
        dataModel.masks = updated
    }

    @available(macOS 14.0, *)
    private func captureSingleDisplayMask(scDisplay: SCDisplay, scaleFactor: CGFloat) async -> NSImage? {
        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        if #available(macOS 14.2, *) {
            filter.includeMenuBar = true
        }
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: 4, y: 6, width: 4, height: 4)
        let scale = max(1, Int(scaleFactor.rounded()))
        config.width = 4 * scale
        config.height = 4 * scale
        config.showsCursor = false
        config.capturesAudio = false

        do {
            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            return NSImage(cgImage: cgImage, size: NSSize(width: 4, height: 4))
        } catch {
            return nil
        }
    }

    func cachedIcon(for app: NSRunningApplication?) -> NSImage {
        guard let app, let path = app.bundleURL?.path else {
            return NSImage.appiconBack
        }
        let key = path as NSString
        if let cached = iconCache.object(forKey: key) {
            return cached
        }
        let image = getIcon(app: app)
        iconCache.setObject(image, forKey: key)
        return image
    }
}

@main
struct LogoerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    init() {
        updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    }
    
    var body: some Scene {
        Settings {
            SettingsView().fixedSize()
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    let NC = NSWorkspace.shared.notificationCenter
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            LogoCoordinator.shared.start()
        }
        CGDisplayRegisterReconfigurationCallback(displayReconfigurationCallback, nil)
        NC.addObserver(self, selector: #selector(onDisplayWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        NC.addObserver(self, selector: #selector(onActiveSpaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        NC.addObserver(self, selector: #selector(didActivateApplication(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(onScreenParametersChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(onAppDidBecomeActive), name: NSApplication.didBecomeActiveNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(onAppearanceChanged),
            name: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil
        )
        tips(id: "logoer.first-start.note", text: "When Logoer is running, you can run it again to bring up the settings panel.")
        tips(id: "logoer.full-screen.note", text: "Enabling \"Visible in Full Screen Mode\" will keep the logo visible in full screen mode.")
    }
    
    func applicationWillTerminate(_ aNotification: Notification) {
        Task { @MainActor in
            LogoCoordinator.shared.stop()
        }
        CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, nil)
        NC.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }
    
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        Task { @MainActor in
            LogoCoordinator.shared.syncLogoWindows()
            LogoCoordinator.shared.refreshPermissionStatus()
        }
        NSApp.activate(ignoringOtherApps: true)
        if #available(macOS 14, *) {
            NSApp.mainMenu?.items.first?.submenu?.item(at: 2)?.performAction()
        } else if #available(macOS 13, *) {
            NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        } else {
            NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            NSApp.windows.first(where: { $0.title != "logo".local })?.level = .floating
        }
        return true
    }
    
    @objc func onDisplayWake() {
        Task { @MainActor in
            LogoCoordinator.shared.invalidateDisplayCache()
            LogoCoordinator.shared.syncLogoWindows()
            LogoCoordinator.shared.updateFullScreenState(withFollowUp: true)
            LogoCoordinator.shared.scheduleMaskRefresh(delay: 0.4)
        }
    }

    @objc func onActiveSpaceChanged() {
        Task { @MainActor in
            LogoCoordinator.shared.updateFullScreenState(withFollowUp: true)
            LogoCoordinator.shared.scheduleMaskRefresh(delay: 0.35)
        }
    }

    @objc func onScreenParametersChanged() {
        Task { @MainActor in
            LogoCoordinator.shared.invalidateDisplayCache()
            LogoCoordinator.shared.syncLogoWindows()
            LogoCoordinator.shared.updateFullScreenState(withFollowUp: true)
            LogoCoordinator.shared.scheduleMaskRefresh(delay: 0.35)
        }
    }

    @objc func onAppearanceChanged() {
        Task { @MainActor in
            LogoCoordinator.shared.scheduleMaskRefresh(delay: 0.35)
        }
    }

    @objc func onAppDidBecomeActive() {
        Task { @MainActor in
            LogoCoordinator.shared.refreshPermissionStatus()
        }
    }
    
    @objc func didActivateApplication(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        Task { @MainActor in
            LogoCoordinator.shared.handleActivatedApplication(app)
        }
    }
}

func getIcon(app: NSRunningApplication?) -> NSImage {
    if let app = app, let path = app.bundleURL?.path {
        if let rep = NSWorkspace.shared.icon(forFile: path)
            .bestRepresentation(for: NSRect(x: 0, y: 0, width: 128, height: 128), context: nil, hints: nil) {
            let icon = NSImage(size: rep.size)
            icon.addRepresentation(rep)
            return icon
        } else {
            return NSWorkspace.shared.icon(forFile: path)
        }
    }
    return NSImage.appiconBack
}

func displayReconfigurationCallback(display: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags, userInfo: UnsafeMutableRawPointer?) {
    if flags.contains(.beginConfigurationFlag) { return }
    DispatchQueue.main.async {
        LogoCoordinator.shared.invalidateDisplayCache()
        LogoCoordinator.shared.syncLogoWindows()
        LogoCoordinator.shared.updateFullScreenState(withFollowUp: true)
        LogoCoordinator.shared.scheduleMaskRefresh(delay: 0.35)
    }
}

func createLogo(noCache: Bool = false) {
    Task { @MainActor in
        LogoCoordinator.shared.syncLogoWindows(noCache: noCache)
    }
}

func tips(id: String, text: String) {
    let never = UserDefaults.standard.object(forKey: "neverRemindMe") as? [String] ?? []
    if !never.contains(id) {
        let alert = createAlert(title: "Logoer Tips".local, message: text.local, button1: "Don't remind me again", button2: "OK")
        if alert.runModal() == .alertFirstButtonReturn { UserDefaults.standard.setValue(never + [id], forKey: "neverRemindMe") }
    }
}

func createAlert(level: NSAlert.Style = .warning, title: String, message: String, button1: String, button2: String = "") -> NSAlert {
    let alert = NSAlert()
    alert.messageText = title.local
    alert.informativeText = message.local
    alert.addButton(withTitle: button1.local)
    if button2 != "" { alert.addButton(withTitle: button2.local) }
    alert.alertStyle = level
    return alert
}

func getMacDeviceType() -> String {
    var size = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    guard size > 0 else { return "Mac" }
    var model = [CChar](repeating: 0, count: size)
    guard sysctlbyname("hw.model", &model, &size, nil, 0) == 0 else { return "Mac" }
    return String(cString: model)
}

extension String {
    var local: String { return NSLocalizedString(self, comment: "") }
    var deletingPathExtension: String { return (self as NSString).deletingPathExtension }
}

extension NSScreen {
    var hasTopNotchDesign: Bool {
        guard #available(macOS 12, *) else { return false }
        return safeAreaInsets.top != 0
    }
    var displayID: CGDirectDisplayID? {
        return deviceDescription[NSDeviceDescriptionKey(rawValue: "NSScreenNumber")] as? CGDirectDisplayID
    }
    var isMainScreen: Bool {
        guard let id = self.displayID else { return false }
        return (CGDisplayIsMain(id) == 1)
    }
}

extension NSMenuItem {
    func performAction() {
        guard let menu else { return }
        menu.performActionForItem(at: menu.index(of: self))
    }
}

func randomEmoji(full: Bool = false) -> String {
    let characters = Array(full ? "😀😃😄😁😆😅😂🤣🥲🥹☺️😊😇🙂🙃😉😌😍🥰😘😗😙😚😋😛😝😜🤪🤨🧐🤓😎🥸🤩🥳🙂‍↕️😏😒🙂‍↔️😞😔😟😕🙁☹️😣😖😫😩🥺😢😭😮‍💨😤😠😡🤬🤯😳🥵🥶😱😨😰😥😓🫣🤗🫡🤔🫢🤭🤫🤥😶😶‍🌫️😐😑😬🫨🫠🙄😯😦😧😮😲🥱😴🤤😪😵😵‍💫🫥🤐🥴🤢🤮🤧😷🤒🤕🤑🤠😈👿👹👺🤡💩👻💀☠️👽👾🤖🎃😺😸😹😻😼😽🙀😿😾👋🤚🖐✋🖖👌🤌🤏✌️🤞🫰🤟🤘🤙🫵🫱🫲🫸🫷🫳🫴👈👉👆🖕👇☝️👍👎✊👊🤛🤜👏🫶🙌👐🤲🤝🙏✍️💅🤳💪🦾🦵🦿🦶👣👂🦻👃🫀🫁🧠🦷🦴👀👁👅👄🫦💋🩸👶👧🧒👦👩🧑👨👩‍🦱🧑‍🦱👨‍🦱👩‍🦰🧑‍🦰👨‍🦰👱‍♀️👱👱‍♂️👩‍🦳🧑‍🦳👨‍🦳👩‍🦲🧑‍🦲👨‍🦲🧔‍♀️🧔🧔‍♂️👵🧓👴👲👳‍♀️👳👳‍♂️🧕👮‍♀️👮👮‍♂️👷‍♀️👷👷‍♂️💂‍♀️💂💂‍♂️🕵️‍♀️🕵️🕵️‍♂️👩‍⚕️🧑‍⚕️👨‍⚕️👩‍🌾🧑‍🌾👨‍🌾👩‍🍳🧑‍🍳👨‍🍳👩‍🎓🧑‍🎓👨‍🎓👩‍🎤🧑‍🎤👨‍🎤👩‍🏫🧑‍🏫👨‍🏫👩‍🏭🧑‍🏭👨‍🏭👩‍💻🧑‍💻👨‍💻👩‍💼🧑‍💼👨‍💼👩‍🔧🧑‍🔧👨‍🔧👩‍🔬🧑‍🔬👨‍🔬👩‍🎨🧑‍🎨👨‍🎨👩‍🚒🧑‍🚒👨‍🚒👩‍✈️🧑‍✈️👨‍✈️👩‍🚀🧑‍🚀👨‍🚀👩‍⚖️🧑‍⚖️👨‍⚖️👰‍♀️👰👰‍♂️🤵‍♀️🤵🤵‍♂️👸🫅🤴🥷🦸‍♀️🦸🦸‍♂️🦹‍♀️🦹🦹‍♂️🤶🧑‍🎄🎅🧙‍♀️🧙🧙‍♂️🧝‍♀️🧝🧝‍♂️🧛‍♀️🧛🧛‍♂️🧟‍♀️🧟🧟‍♂️🧞‍♀️🧞🧞‍♂️🧜‍♀️🧜🧜‍♂️🧚‍♀️🧚🧚‍♂️🧌👼🤰🫄🫃🤱👩‍🍼🧑‍🍼👨‍🍼🙇‍♀️🙇🙇‍♂️💁‍♀️💁💁‍♂️🙅‍♀️🙅🙅‍♂️🙆‍♀️🙆🙆‍♂️🙋‍♀️🙋🙋‍♂️🧏‍♀️🧏🧏‍♂️🤦‍♀️🤦🤦‍♂️🤷‍♀️🤷🤷‍♂️🙎‍♀️🙎🙎‍♂️🙍‍♀️🙍🙍‍♂️💇‍♀️💇💇‍♂️💆‍♀️💆💆‍♂️🧖‍♀️🧖🧖‍♂️💅🤳💃🕺👯‍♀️👯👯‍♂️🕴👩‍🦽👩‍🦽‍➡️🧑‍🦽🧑‍🦽‍➡️👨‍🦽👨‍🦽‍➡️👩‍🦼👩‍🦼‍➡️🧑‍🦼🧑‍🦼‍➡️👨‍🦼👨‍🦼‍➡️🚶‍♀️🚶‍♀️‍➡️🚶🚶‍➡️🚶‍♂️🚶‍♂️‍➡️👩‍🦯👩‍🦯‍➡️🧑‍🦯🧑‍🦯‍➡️👨‍🦯👨‍🦯‍➡️🧎‍♀️🧎‍♀️‍➡️🧎🧎‍➡️🧎‍♂️🧎‍♂️‍➡️🏃‍♀️🏃‍♀️‍➡️🏃🏃‍➡️🏃‍♂️🏃‍♂️‍➡️🧍‍♀️🧍🧍‍♂️👭🧑‍🤝‍🧑👬👫👩‍❤️‍👩💑👨‍❤️‍👨👩‍❤️‍👨👩‍❤️‍💋‍👩💏👨‍❤️‍💋‍👨👩‍❤️‍💋‍👨👪👨‍👩‍👦👨‍👩‍👧👨‍👩‍👧‍👦👨‍👩‍👦‍👦👨‍👩‍👧‍👧👨‍👨‍👦👨‍👨‍👧👨‍👨‍👧‍👦👨‍👨‍👦‍👦👨‍👨‍👧‍👧👩‍👩‍👦👩‍👩‍👧👩‍👩‍👧‍👦👩‍👩‍👦‍👦👩‍👩‍👧‍👧👨‍👦👨‍👦‍👦👨‍👧👨‍👧‍👦👨‍👧‍👧👩‍👦👩‍👦‍👦👩‍👧👩‍👧‍👦👩‍👧‍👧🧑‍🧑‍🧒🧑‍🧑‍🧒‍🧒🧑‍🧒🧑‍🧒‍🧒🗣👤👥🫂🧳🌂☂️🧵🪡🪢🪭🧶👓🕶🥽🥼🦺👔👕👖🧣🧤🧥🧦👗👘🥻🩴🩱🩲🩳👙👚👛👜👝🎒👞👟🥾🥿👠👡🩰👢👑👒🎩🎓🧢⛑🪖💄💍💼🐶🐱🐭🐹🐰🦊🐻🐼🐻‍❄️🐨🐯🦁🐮🐷🐽🐸🐵🙈🙉🙊🐒🐔🐧🐦🐦‍⬛🐤🐣🐥🦆🦅🦉🦇🐺🐗🐴🦄🐝🪱🐛🦋🐌🐞🐜🪰🪲🪳🦟🦗🕷🕸🦂🐢🐍🦎🦖🦕🐙🦑🦐🦞🦀🪼🪸🐡🐠🐟🐬🐳🐋🦈🐊🐅🐆🦓🫏🦍🦧🦣🐘🦛🦏🐪🐫🦒🦘🦬🐃🐂🐄🐎🐖🐏🐑🦙🐐🦌🫎🐕🐩🦮🐕‍🦺🐈🐈‍⬛🪽🪶🐓🦃🦤🦚🦜🦢🪿🦩🕊🐇🦝🦨🦡🦫🦦🦥🐁🐀🐿🦔🐾🐉🐲🐦‍🔥🌵🎄🌲🌳🌴🪹🪺🪵🌱🌿☘️🍀🎍🪴🎋🍃🍂🍁🍄🍄‍🟫🐚🪨🌾💐🌷🪷🌹🥀🌺🌸🪻🌼🌻🌞🌝🌛🌜🌚🌕🌖🌗🌘🌑🌒🌓🌔🌙🌎🌍🌏🪐💫⭐️🌟✨⚡️☄️💥🔥🌪🌈☀️🌤⛅️🌥☁️🌦🌧⛈🌩🌨❄️☃️⛄️🌬💨💧💦🫧☔️☂️🌊🍏🍎🍐🍊🍋🍋‍🟩🍌🍉🍇🍓🫐🍈🍒🍑🥭🍍🥥🥝🍅🍆🥑🥦🫛🥬🥒🌶🫑🌽🥕🫒🧄🧅🫚🥔🍠🫘🥐🥯🍞🥖🥨🧀🥚🍳🧈🥞🧇🥓🥩🍗🍖🦴🌭🍔🍟🍕🫓🥪🥙🧆🌮🌯🫔🥗🥘🫕🥫🍝🍜🍲🍛🍣🍱🥟🦪🍤🍙🍚🍘🍥🥠🥮🍢🍡🍧🍨🍦🥧🧁🍰🎂🍮🍭🍬🍫🍿🍩🍪🌰🥜🍯🥛🍼🫖☕️🍵🧃🥤🧋🫙🍶🍺🍻🥂🍷🫗🥃🍸🍹🧉🍾🧊🥄🍴🍽🥣🥡🥢🧂⚽️🏀🏈⚾️🥎🎾🏐🏉🥏🎱🪀🏓🏸🏒🏑🥍🏏🪃🥅⛳️🪁🏹🎣🤿🥊🥋🎽🛹🛼🛷⛸🥌🎿⛷🏂🪂🏋️‍♀️🏋️🏋️‍♂️🤼‍♀️🤼🤼‍♂️🤸‍♀️🤸🤸‍♂️⛹️‍♀️⛹️⛹️‍♂️🤺🤾‍♀️🤾🤾‍♂️🏌️‍♀️🏌️🏌️‍♂️🏇🧘‍♀️🧘🧘‍♂️🏄‍♀️🏄🏄‍♂️🏊‍♀️🏊🏊‍♂️🤽‍♀️🤽🤽‍♂️🚣‍♀️🚣🚣‍♂️🧗‍♀️🧗🧗‍♂️🚵‍♀️🚵🚵‍♂️🚴‍♀️🚴🚴‍♂️🏆🥇🥈🥉🏅🎖🏵🎗🎫🎟🎪🤹🤹‍♂️🤹‍♀️🎭🩰🎨🎬🎤🎧🎼🎹🥁🪘🪇🎷🎺🪗🎸🪕🎻🪈🎲♟🎯🎳🎮🎰🧩🚗🚕🚙🚌🚎🏎🚓🚑🚒🚐🛻🚚🚛🚜🦯🦽🦼🛴🚲🛵🏍🛺🚨🚔🚍🚘🚖🛞🚡🚠🚟🚃🚋🚞🚝🚄🚅🚈🚂🚆🚇🚊🚉✈️🛫🛬🛩💺🛰🚀🛸🚁🛶⛵️🚤🛥🛳⛴🚢⚓️🛟🪝⛽️🚧🚦🚥🚏🗺🗿🗽🗼🏰🏯🏟🎡🎢🛝🎠⛲️⛱🏖🏝🏜🌋⛰🏔🗻🏕⛺️🛖🏠🏡🏘🏚🏗🏭🏢🏬🏣🏤🏥🏦🏨🏪🏫🏩💒🏛⛪️🕌🕍🛕🕋⛩🛤🛣🗾🎑🏞🌅🌄🌠🎇🎆🌇🌆🏙🌃🌌🌉🌁⌚️📱📲💻⌨️🖥🖨🖱🖲🕹🗜💽💾💿📀📼📷📸📹🎥📽🎞📞☎️📟📠📺📻🎙🎚🎛🧭⏱⏲⏰🕰⌛️⏳📡🔋🪫🔌💡🔦🕯🪔🧯🛢🛍️💸💵💴💶💷🪙💰💳💎⚖️🪮🪜🧰🪛🔧🔨⚒🛠⛏🪚🔩⚙️🪤🧱⛓⛓️‍💥🧲🔫💣🧨🪓🔪🗡⚔️🛡🚬⚰️🪦⚱️🏺🔮📿🧿🪬💈⚗️🔭🔬🕳🩹🩺🩻🩼💊💉🩸🧬🦠🧫🧪🌡🧹🪠🧺🧻🚽🚰🚿🛁🛀🧼🪥🪒🧽🪣🧴🛎🔑🗝🚪🪑🛋🛏🛌🧸🪆🖼🪞🪟🛍🛒🎁🎈🎏🎀🪄🪅🎊🎉🪩🎎🏮🎐🧧✉️📩📨📧💌📥📤📦🏷🪧📪📫📬📭📮📯📜📃📄📑🧾📊📈📉🗒🗓📆📅🗑🪪📇🗃🗳🗄📋📁📂🗂🗞📰📓📔📒📕📗📘📙📚📖🔖🧷🔗📎🖇📐📏🧮📌📍✂️🖊🖋✒️🖌🖍📝✏️🔍🔎🔏🔐🔒🔓❤️🩷🧡💛💚💙🩵💜🖤🩶🤍🤎❤️‍🔥❤️‍🩹💔❣️💕💞💓💗💖💘💝💟☮️✝️☪️🪯🕉☸️✡️🔯🕎☯️☦️🛐⛎♈️♉️♊️♋️♌️♍️♎️♏️♐️♑️♒️♓️🆔⚛️🉑☢️☣️📴📳🈶🈚️🈸🈺🈷️✴️🆚💮🉐㊙️㊗️🈴🈵🈹🈲🅰️🅱️🆎🆑🅾️🆘❌⭕️🛑⛔️📛🚫💯💢♨️🚷🚯🚳🚱🔞📵🚭❗️❕❓❔‼️⁉️🔅🔆〽️⚠️🚸🔱⚜️🔰♻️✅🈯️💹❇️✳️❎🌐💠Ⓜ️🌀💤🏧🚾♿️🅿️🛗🈳🈂️🛂🛃🛄🛅🚹🚺🚼⚧🚻🚮🎦🛜📶🈁🔣ℹ️🔤🔡🔠🆖🆗🆙🆒🆕🆓0️⃣1️⃣2️⃣3️⃣4️⃣5️⃣6️⃣7️⃣8️⃣9️⃣🔟🔢#️⃣*️⃣⏏️▶️◀️🔼🔽➡️⬅️⬆️⬇️↗️↘️↙️↖️↕️↔️↪️↩️⤴️⤵️🔀🔁🔂🔄🔃🎵🎶➕➖➗✖️🟰♾💲💱™️©️®️〰️➰➿🔚🔙🔛🔝🔜✔️☑️🔘🔴🟠🟡🟢🔵🟣⚫️⚪️🟤🔺🔻🔸🔹🔶🔷🔳🔲▪️▫️◾️◽️◼️◻️🟥🟧🟨🟩🟦🟪⬛️⬜️🟫🔈🔇🔉🔊🔔🔕📣📢👁‍🗨💬💭🗯♠️♣️♥️♦️🃏🎴🀄️🕐🕑🕒🕓🕔🕕🕖🕗🕘🕙🕚🕛🕜🕝🕞🕟🕠🕡🕢🕣🕤🕥🕦🕧" : "😀😃😄😁😆😅😂🤣🥲🥹☺️😊😇🙂🙃😉😌😍🥰😘😗😙😚😋😛😝😜🤪🤨🧐🤓😎🥸🤩🥳🙂‍↕️😏😒🙂‍↔️😞😔😟😕🙁☹️😣😖😫😩🥺😢😭😮‍💨😤😠😡🤬🤯😳🥵🥶😱😨😰😥😓🫣🤗🤔🫢🤭🤫🤥😶😶‍🌫️😐😑😬🫨🫠🙄😯😦😧😮😲🥱😴🤤😪😵😵‍💫🤐🥴🤢🤮🤧😷🤒🤕🤑🤠😈👿🤡👽🤖🎃👹🌞🌝🌚🌕🌖🌗🌘🌑🌒🌓🌔🌎🌍🌏🌼🌺🌸🐵🦧🪨🍏🍎🍑🫑🍞🍔🍟🍚🍘🍥🧁🍱🍩🍪🌰🥡⚽️🏀🏈⚾️🥎🎾🏐🎱🎲🏵🎹🎰🚌🚑🚛🚞🚨🚔🚍🚖🚆🗺🗾🎑🏞🌅🌄🌠🎇🎆🌇🌆🏙🌃🌌🌉🌁🏨🏪🏩🏛🏠🏚🏢🏬🏣🏤🏥🏦⌚️💻🖲💽💾💿📀🎛🧭📺📟☎️⏰🕰🩻🔮🧿🪙🛎🖼🎁📦🪩📜📄📑🧾📊📈📉🗒🗓📆📅🗄📋📰📓📔📒📕📗📘📙📚📝💟☮️✝️☪️🪯🕉☸️✡️🔯🕎☯️☦️🛐⛎♈️♉️♊️♋️♌️♍️♎️♏️♐️♑️♒️♓️🆔⚛️🉑☢️☣️📴📳🈶🈚️🈸🈺🈷️✴️🆚💮🉐㊙️㊗️🈴🈵🈹🈲🅰️🅱️🆎🆑🅾️🆘🛑⛔️🚷🚯🚳🚱🔞📵🚭✅🈯️💹❇️✳️❎🌐Ⓜ️🏧🚾♿️🅿️🛗🈳🈂️🛂🛃🛄🛅🚹🚺🚼🚻🚮🎦🛜📶🈁🔣ℹ️🔤🔡🔠🆖🆗🆙🆒🆕🆓0️⃣1️⃣2️⃣3️⃣4️⃣5️⃣6️⃣7️⃣8️⃣9️⃣🔟🔢#️⃣*️⃣⏏️▶️⏩⏪⏫⏬◀️🔼🔽➡️⬅️⬆️⬇️↗️↘️↙️↖️↕️↔️↪️↩️⤴️⤵️🔀🔁🔂🔄🔃☑️🔘🔴🟠🟡🟢🔵🟣⚫️⚪️🟤🔳🔲🟥🟧🟨🟩🟦🟪⬛️⬜️🟫🕐🕑🕒🕓🕔🕕🕖🕗🕘🕙🕚🕛🕜🕝🕞🕟🕠🕡🕢🕣🕤🕥🕦🕧")
    if let randomString = characters.shuffled().first { return String(randomString) }
    return "🍎"
}
