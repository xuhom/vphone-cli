import AppKit
import Foundation
import QuartzCore
import Virtualization
import VPhoneCoreKit

@MainActor
class VPhoneVirtualMachineWindowController: NSObject, NSWindowDelegate {
    private var windowController: NSWindowController?
    private weak var control: VPhoneGuestControl?
    private weak var virtualMachineView: VPhoneVirtualMachineView?
    private(set) var homePodDisplayView: VPhoneHomePodDisplayView?
    private var homePodGuest = false
    private var watchGuest = false
    private var usesTVOS = false
    private var guestOSName = "iOS"
    private var restoredVisionOSVersion: String?
    private(set) var touchIDMonitor: VPhoneTouchIDMonitor?
    private var homeButton: NSButton?
    private var deviceButtons: [NSButton] = []
    private var deviceMenuItems: [NSMenuItem] = []
    private var foldButton: NSButton?
    /// The Apple TV button and Watch crown also forward a held press.
    var homeButtonHoldsInGuest = false {
        didSet { applyHomeButtonHold() }
    }
    private var subtitleLabel: NSTextField?
    /// Set while `VPhoneVirtualMachine.pause()` holds the guest: the VM view
    /// takes no input and dims, and the subtitle says so first.
    var isGuestPaused = false {
        didSet {
            captureView?.isGuestPaused = isGuestPaused
            refreshSubtitle()
        }
    }
    private var timers: [Timer] = []
    /// A foldable guest persists its selected posture; the
    /// machine directory beside config.plist, from `sceneIdentifier`.
    private var foldableGuest = false
    private var machineDirectory: URL?
    private var keyStateObservers: [NSObjectProtocol] = []
    private var frameRateTimer: Timer?
    private var frameRateSampledAt: CFTimeInterval = 0
    /// The guest's frame rate over the last second; nil while the display is off.
    private var frameRate: Int?
    private let windowStateDefaults = UserDefaults(suiteName: "com.vphone.vm-window-state") ?? .standard
    private var windowStateScene: String?
    private var windowStateReady = false
    private var fullScreenTransition = false
    private var windowStateSave: DispatchWorkItem?
    private var lastWindowedFrame: NSRect?
    private var alwaysOnTop = false

    var captureView: VPhoneVirtualMachineView? {
        virtualMachineView
    }

    var displayWindow: NSWindow? { windowController?.window }

    func showWindow(
        for vm: VZVirtualMachine,
        screenWidth: Int,
        screenHeight: Int,
        screenScale: Double,
        isPhoneGuest: Bool,
        isPadGuest: Bool,
        isWatchGuest: Bool,
        isDuoGuest: Bool,
        isDuoInnerDisplay: Bool,
        hardwareKeyboardEnabled: Bool,
        keySender: VPhoneVirtualMachineKeySender,
        control: VPhoneGuestControl,
        name: String,
        sceneIdentifier: String,
        homePodGuest: Bool = false,
        usesTVOS: Bool = false,
        visionOSGuest: Bool = false,
        restoredVisionOSVersion: String? = nil,
        foldableGuest: Bool = false,
    ) {
        self.control = control
        self.homePodGuest = homePodGuest
        watchGuest = isWatchGuest
        self.usesTVOS = usesTVOS
        guestOSName = visionOSGuest ? VPhoneGuestDevice.Family.vision.osName : (homePodGuest ? "HomePod" : (usesTVOS ? "tvOS" : "iOS"))
        self.restoredVisionOSVersion = restoredVisionOSVersion
        self.foldableGuest = foldableGuest
        windowStateReady = false
        windowStateScene = sceneIdentifier
        let savedState = VPhoneWindowState.load(scene: sceneIdentifier, defaults: windowStateDefaults)
        alwaysOnTop = savedState?.alwaysOnTop ?? false
        let initialOrientation = homePodGuest ? .portrait : savedState?.orientation ?? .portrait
        if !homePodGuest { control.startupOrientation = savedState?.orientation }
        machineDirectory = URL(fileURLWithPath: sceneIdentifier)
        homeButton = nil
        foldButton = nil

        let view = VPhoneVirtualMachineView()
        view.virtualMachine = vm
        view.hardwareKeyboardEnabled = hardwareKeyboardEnabled
        // Capture only after the display is key in an active application.
        view.capturesSystemKeys = false
        view.keySender = keySender
        view.control = control
        view.screenScale = CGFloat(screenScale)
        view.clipboardSync = VPhoneClipboardSync(control: control)
        virtualMachineView = view
        let scale = CGFloat(screenScale)
        let duoWindowScale = 1 / CGFloat(sqrt(Double(screenScale)))
        minimumDuoPanelSize = foldableGuest
            ? CGSize(
                width: CGFloat(VPhoneGuestDevice.iPhone19_4.screen.width) / scale * duoWindowScale,
                height: CGFloat(VPhoneGuestDevice.iPhone19_4.screen.height) / scale * duoWindowScale,
            )
            : nil
        let backingSize = homePodGuest ? VPhoneHomePodDisplayView.defaultContentSize : NSSize(
            width: CGFloat(screenWidth) / scale,
            height: CGFloat(screenHeight) / scale,
        )
        let windowSize = foldableGuest ? control.duoStartupPosture.panelSize : backingSize
        let restoresSamePanel = savedState.map { $0.panelSize == nil || $0.panelSize == windowSize } ?? false
        panelSize = windowSize
        let container: NSView
        if homePodGuest {
            let cap = VPhoneHomePodDisplayView()
            cap.onControlChange = { [weak self] event in
                guard let control = self?.control else { return }
                if event.down {
                    guard control.isConnected else { return }
                    control.sendHIDDown(page: 0x0C, usage: event.control.usage, longPress: event.longPress)
                } else {
                    control.sendHIDUp(page: 0x0C, usage: event.control.usage, minimumHold: event.minimumHold, longPress: event.longPress)
                }
            }
            // Keep the diagnostic framebuffer attached for host automation,
            // while the HomePod's visible output is its physical LED surface.
            view.frame = NSRect(origin: .zero, size: windowSize)
            view.isHidden = true
            cap.addSubview(view, positioned: .below, relativeTo: nil)
            homePodDisplayView = cap
            displayContainer = nil
            container = cap
        } else {
            let display = VPhoneDisplayContainerView(displayView: view)
            display.isPhoneGuest = isPhoneGuest
            display.isPadGuest = isPadGuest
            display.isWatchGuest = isWatchGuest
            display.isDuoGuest = isDuoGuest
            display.isDuoInnerDisplay = isDuoInnerDisplay
            display.isDuoCoverDisplay = !isDuoInnerDisplay && (!foldableGuest || control.duoStartupPosture == .closed)
            display.panelSize = windowSize
            display.backingPanelSize = backingSize
            display.stretchesBackingToPanel = foldableGuest
            displayContainer = display
            homePodDisplayView = nil
            container = display
        }

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: windowSize),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false,
        )

        window.isReleasedWhenClosed = false
        window.delegate = self
        window.level = alwaysOnTop ? .floating : .normal
        VPhoneAlert.hostWindow = window
        if displayContainer?.hasRoundedScreen != true {
            window.contentAspectRatio = initialOrientation.displayedSize(panel: windowSize)
        }
        window.title = name
        window.contentView = container
        if displayContainer?.hasRoundedScreen == true {
            window.isOpaque = false
            window.backgroundColor = .clear
        }

        // Read the old AppKit frame only as a migration. The new record keeps
        // the frame and rotation together, independent of the binary's path.
        let sceneName = "vphone-scene-\(sceneIdentifier)"
        window.identifier = NSUserInterfaceItemIdentifier(sceneName)
        let legacyFrameRestored = savedState == nil && window.setFrameUsingName(sceneName)
        setMinimumContentSize(for: initialOrientation, on: window)
        observeKeyState(of: window)
        // The titlebar accessory keeps device buttons visible while the title
        // truncates in a narrow window. HomePod uses its own display controls.
        let toolbar = NSToolbar(identifier: "vphone-toolbar")
        toolbar.displayMode = .iconOnly
        toolbar.allowsDisplayModeCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        var trailingInset: CGFloat = 0
        if !homePodGuest {
            let homeAccessory = makeHomeAccessory()
            window.addTitlebarAccessoryViewController(homeAccessory)
            window.contentMinSize.width = max(window.contentMinSize.width, homeAccessory.view.frame.width + 160)
            updateHomeButton(connected: false)
            trailingInset = homeAccessory.view.frame.width
        }
        pinWindowButtons(in: window)
        installTitle(name, in: window, trailingInset: trailingInset)

        // Restore after installing the toolbar: adding it changes the content
        // height. Starting in portrait here would destroy a saved sideways frame.
        if let savedState {
            window.setFrame(savedState.frame(visibleFrames: NSScreen.screens.map(\.visibleFrame)), display: false)
        } else if !legacyFrameRestored {
            window.center()
        }
        applyOrientation(initialOrientation, to: window, force: true, preservingFrame: restoresSamePanel)

        let controller = NSWindowController(window: window)
        controller.showWindow(nil)
        windowController = controller
        // AppKit constrains the initial frame when showing it. Fit the panel
        // after the toolbar and actual screen are known, including a wide TV
        // panel whose saved frame may otherwise be clamped out of proportion.
        if !homePodGuest {
            applyOrientation(initialOrientation, to: window, force: true, preservingFrame: restoresSamePanel)
        }
        windowStateReady = true
        lastWindowedFrame = window.frame
        scheduleWindowStateSave()

        keySender.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        placeWindowButtons()
        if let homePodDisplayView {
            homePodDisplayView.focusControls()
        } else {
            window.makeFirstResponder(view)
            let monitor = VPhoneTouchIDMonitor()
            monitor.start(control: control, window: window)
            touchIDMonitor = monitor
        }
        updateKeyboardCapture()

        // Poll vphoned status for the Home button and the subtitle
        timers.append(Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let control = self.control else { return }
                self.updateHomeButton(connected: control.isConnected)
                self.updateSubtitle(control: control)
                self.captureView?.clipboardSync?.connectionChanged(connected: control.isConnected)
            }
        })

        // The menu sets the orientation before the guest turns, and the poll
        // after; either way the window follows it.
        if !homePodGuest {
            control.observeInterfaceOrientation { [weak self, weak window, weak control] orientation in
                // A disconnect has no orientation. Keep the last frame and
                // rotation while the guest restarts or the VM shuts down.
                guard let self, let window, let orientation else { return }
                applyOrientation(orientation, to: window)
                if let control, !control.isRestoringDisplayState { control.startupOrientation = orientation }
                scheduleWindowStateSave()
            }
            // A foldable guest also folds by itself (Xcode DeviceHub), and its
            // panel shows sideways in the window until the poll catches up.
            timers.append(Timer.scheduledTimer(withTimeInterval: foldableGuest ? 0.25 : 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.pollOrientation() }
            })
            // A Duo guest shows its lit panel itself, so it takes no fold
            // chrome.
            control.observeFoldAngle { [weak self] angle, duration in
                guard let self, !self.foldableGuest, self.displayContainer?.isDuoInnerDisplay != true else { return }
                self.displayContainer?.setFold(angle: angle ?? 180, duration: duration)
            }
            if foldableGuest {
                control.observeFoldPosition { [weak self] position in
                    if let position { self?.followDynamicPanel(position) }
                    self?.updateFoldButton(position: position, connected: self?.control?.isConnected == true)
                    self?.persistFoldPosition(position)
                }
            }
        }
        setFrameRateDisplay(VPhoneFrameRateDisplay.isEnabled)
    }

    // MARK: - Fold Panel Persistence

    /// Records the fold's position for the next start; nil (a disconnect)
    /// leaves whatever is recorded alone — a reboot does not unfold the
    /// guest's own persisted pose either.
    private func persistFoldPosition(_ position: VPhoneFoldPosition?) {
        guard let position, let machineDirectory else { return }
        do {
            try position.save(in: machineDirectory)
            print("[fold] next start on the \(position.rawValue) panel")
        } catch {
            print("[fold] could not record the posture: \(error)")
        }
    }

    private func followDynamicPanel(_ position: VPhoneFoldPosition) {
        traceFoldFrame("received \(position.rawValue)")
        guard foldableGuest, let container = displayContainer else { return }
        guard panelSize != position.panelSize else {
            pendingDuoPanel = nil
            duoPanelFrame = nil
            container.isDuoCoverDisplay = position == .closed
            return
        }
        // The posture reply precedes the new interface orientation. Keep the
        // current canvas until the poll can apply both in one layout, with
        // the original right edge rather than an intermediate rotated frame.
        if duoPanelFrame == nil { duoPanelFrame = displayWindow?.frame }
        pendingDuoPanel = position
    }

    // MARK: - HomePod Display

    func updateHomePodDisplay(geometry: VPhoneHomePodDisplayGeometry, frame: VPhoneHomePodDisplayFrame) {
        homePodDisplayView?.update(geometry: geometry, frame: frame)
    }

    func clearHomePodDisplay() {
        homePodDisplayView?.clearDisplay()
    }

    // MARK: - Close

    func windowDidMove(_: Notification) {
        if NSApp.currentEvent?.type == .leftMouseDragged { settlingFoldRightEdge = nil }
        scheduleWindowStateSave()
    }

    func windowDidResize(_: Notification) {
        if displayWindow?.inLiveResize == true { settlingFoldRightEdge = nil }
        settleFoldAnchor()
        scheduleWindowStateSave()
    }

    func windowWillEnterFullScreen(_: Notification) {
        saveWindowState()
        fullScreenTransition = true
    }

    func windowDidEnterFullScreen(_: Notification) {
        fullScreenTransition = false
        displayContainer?.needsLayout = true
        scheduleWindowStateSave()
    }

    func windowWillExitFullScreen(_: Notification) { fullScreenTransition = true }

    func windowDidExitFullScreen(_: Notification) {
        fullScreenTransition = false
        displayWindow?.level = alwaysOnTop ? .floating : .normal
        displayContainer?.needsLayout = true
        windowController?.window?.invalidateShadow()
        scheduleWindowStateSave()
    }

    func windowDidEndLiveResize(_: Notification) {
        windowController?.window?.invalidateShadow()
        scheduleWindowStateSave()
    }

    private func scheduleWindowStateSave() {
        guard windowStateReady else { return }
        windowStateSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveWindowState() }
        windowStateSave = work
        // A turn animates both the frame and the view. Save its final frame,
        // and coalesce the many move/resize notifications from a drag.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func setAlwaysOnTop(_ enabled: Bool) {
        alwaysOnTop = enabled
        if let window = displayWindow, !window.styleMask.contains(.fullScreen) {
            window.level = enabled ? .floating : .normal
            if enabled { window.orderFront(nil) }
        }
        updateKeyboardCapture()
        saveWindowState()
    }

    func saveWindowState() {
        windowStateSave?.cancel()
        windowStateSave = nil
        guard windowStateReady, !fullScreenTransition,
              let scene = windowStateScene, let window = displayWindow
        else { return }
        settleFoldAnchor()
        settlingFoldRightEdge = nil
        // Full screen has no ordinary window placement. Keep the last
        // windowed frame, but still remember rotations made while full screen.
        let frame: NSRect
        if window.styleMask.contains(.fullScreen) || window.isMiniaturized {
            guard let lastWindowedFrame else { return }
            frame = lastWindowedFrame
        } else {
            frame = displayContainer?.destinationWindowFrame ?? window.frame
            lastWindowedFrame = frame
        }
        let state = VPhoneWindowState(
            frame: frame,
            orientation: displayContainer?.orientation ?? .portrait,
            panelSize: panelSize,
            alwaysOnTop: alwaysOnTop,
        )
        do {
            try state.save(scene: scene, defaults: windowStateDefaults)
        } catch {
            print("[window] could not record window state: \(error)")
        }
    }

    /// Shutdown can rotate SpringBoard or disconnect vphoned. Capture the
    /// user's last pose before that sequence and stop recording its cleanup.
    func saveWindowStateForStop() {
        saveWindowState()
        windowStateReady = false
    }

    /// A fixed transparent gap cannot be represented by contentAspectRatio:
    /// only the screen scales, while the space below the titlebar stays fixed.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard let container = displayContainer, container.hasRoundedScreen,
              !sender.styleMask.contains(.fullScreen)
        else { return frameSize }
        var proposed = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize))
        let current = sender.contentRect(forFrameRect: sender.frame)
        let panel = container.orientation.displayedSize(panel: panelSize)
        let gap = container.titlebarGap
        if abs(proposed.width - current.width) >= abs(proposed.height - current.height) {
            proposed.size.height = proposed.width * panel.height / panel.width + gap
        } else {
            proposed.size.width = max(1, proposed.height - gap) * panel.width / panel.height
        }
        return sender.frameRect(forContentRect: proposed).size
    }

    /// Closing the display window stops the VM, so the close button asks the
    /// same question as ⌘Q, with the window still up, instead of closing
    /// first. `closeForRestart` closes without asking.
    func windowShouldClose(_: NSWindow) -> Bool {
        homePodDisplayView?.releaseControls()
        NSApp.terminate(nil)
        return false
    }

    /// Disconnect the old display and input devices before rebuilding the VM.
    func closeForRestart() {
        saveWindowStateForStop()
        clearHomePodDisplay()
        timers.forEach { $0.invalidate() }
        timers.removeAll()
        frameRateTimer?.invalidate()
        frameRateTimer = nil
        keyStateObservers.forEach { NotificationCenter.default.removeObserver($0) }
        keyStateObservers.removeAll()
        NotificationCenter.default.removeObserver(self)
        touchIDMonitor?.stop()
        touchIDMonitor = nil
        captureView?.capturesSystemKeys = false
        captureView?.setMouseCaptured(false)
        captureView?.cancelScrollGestures()
        captureView?.virtualMachine = nil
        captureView?.keySender = nil
        captureView?.control = nil
        captureView?.clipboardSync = nil
        windowController?.close()
        windowController = nil
        homePodDisplayView = nil
        VPhoneHostHotKeys.shared.resume()
    }

    // MARK: - Orientation

    private weak var displayContainer: VPhoneDisplayContainerView?
    private var panelSize: NSSize = .zero
    /// The Duo's cover baseline after the host-window reduction. The inner
    /// panel can grow the window when it is active, but must not make the
    /// minimum larger than this compact physical-size baseline.
    private var minimumDuoPanelSize: CGSize?
    private var settlingFoldRightEdge: CGFloat?
    private var orientationPollInFlight = false
    private var lastPolledFoldAngle: Double?
    private var pendingDuoPanel: VPhoneFoldPosition?
    private var duoPanelFrame: NSRect?
    private var screenRevealWork: DispatchWorkItem?

    /// Covers a foldable guest's panel while its screen is off, and for a
    /// moment after it comes on: its display first shows the frame it showed
    /// before going off (after a fold made asleep, the other panel's picture,
    /// sideways), until the guest draws again.
    private func followGuestScreen(off: Bool) {
        guard let container = displayContainer else { return }
        if off {
            screenRevealWork?.cancel()
            screenRevealWork = nil
            container.isScreenDark = true
            return
        }
        guard container.isScreenDark, screenRevealWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.displayContainer?.isScreenDark = false
            self?.screenRevealWork = nil
        }
        screenRevealWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// Asks vphoned for the interface orientation once a second (a foldable
    /// guest four times a second), and with it the way the device is held,
    /// which the interface takes up by itself once the app in front allows
    /// it. Guests without `display.orientation` stay portrait. A read that
    /// overlaps a rotation the menu started is dropped: it may predate the
    /// turn.
    private func pollOrientation() {
        guard !orientationPollInFlight,
              let control, control.isConnected, !control.isChangingDisplayState,
              control.guestCapabilities.contains("display_orientation")
        else { return }
        orientationPollInFlight = true
        Task {
            defer { orientationPollInFlight = false }
            guard let result = try? await control.call("display.orientation") else { return }
            guard !control.isChangingDisplayState else { return }
            if let screenOff = result["screen_off"] as? Bool {
                followGuestScreen(off: screenOff)
            }
            // A foldable guest reports where its hinge is. DeviceHub's slider
            // moves it as it animates, so the window takes a fold once two
            // reads agree, rather than reshaping at each step of a sweep.
            if let foldAngle = (result["fold_angle"] as? NSNumber)?.doubleValue {
                guard result["fold_sweeping"] as? Bool != true else { return }
                if let panel = result["fold_panel"] as? String,
                   panel != (foldAngle < 5 ? "cover" : "inner") { return }
                let settled = foldAngle == lastPolledFoldAngle || foldAngle == control.foldAngle
                lastPolledFoldAngle = foldAngle
                // An external fold must settle before adopting its rotation,
                // or the old cover would turn around its center first.
                if foldableGuest, !settled { return }
                if settled { control.followGuestFold(angle: foldAngle) }
            }
            guard !control.isChangingOrientation else { return }
            control.followOrientation(result)
            guard let orientation = control.interfaceOrientation else { return }
            // A fold can change only the panel, leaving the same orientation
            // and therefore sending no orientation-observer notification.
            if pendingDuoPanel != nil, let window = displayWindow {
                applyOrientation(orientation, to: window, force: true)
            }
        }
    }

    /// Turns the VM view and gives the window the turned panel's aspect
    /// ratio, in one animation. A windowed VM reshapes around its center; a
    /// full-screen one keeps the screen and letterboxes the turned panel.
    private func applyOrientation(
        _ orientation: VPhoneDisplayOrientation, to window: NSWindow,
        force: Bool = false, preservingFrame: Bool = false,
    ) {
        guard let container = displayContainer,
              force || container.orientation != orientation || pendingDuoPanel != nil else { return }
        if pendingDuoPanel != nil { traceFoldFrame("layout \(orientation.rawValue)") }
        let panelFrame = duoPanelFrame
        let changesPanel = pendingDuoPanel != nil
        settlingFoldRightEdge = changesPanel
            ? panelFrame.map { min($0.maxX, window.screen?.visibleFrame.maxX ?? $0.maxX) }
            : nil
        if let position = pendingDuoPanel {
            panelSize = position.panelSize
            container.panelSize = panelSize
            container.isDuoCoverDisplay = position == .closed
        }
        pendingDuoPanel = nil
        duoPanelFrame = nil
        setMinimumContentSize(for: orientation, on: window)
        if !container.hasRoundedScreen {
            window.contentAspectRatio = orientation.displayedSize(panel: panelSize)
        }
        var frame: NSRect?
        // A restored frame already belongs to this panel and orientation.
        // AppKit's Zoom may have left letterboxing: preserve that size too.
        if !preservingFrame, !window.styleMask.contains(.fullScreen) {
            let current = window.contentRect(forFrameRect: panelFrame ?? window.frame)
            var screenRect = current
            var visible = window.screen.map { window.contentRect(forFrameRect: $0.visibleFrame) } ?? .zero
            let gap = container.titlebarGap
            screenRect.size.height = max(1, screenRect.height - gap)
            visible.size.height = max(0, visible.height - gap)
            var target = changesPanel
                ? orientation.rightAnchoredContentRect(from: screenRect, panel: panelSize, within: visible)
                : orientation.contentRect(from: screenRect, panel: panelSize, within: visible)
            target.size.height += gap
            var targetFrame = window.frameRect(forContentRect: target)
            if changesPanel {
                // AppKit rounds fractional window edges. Round the size once
                // around the anchor, so floating-point gap arithmetic cannot
                // add a point of height on every close/open cycle.
                let right = targetFrame.maxX.rounded()
                let top = targetFrame.maxY.rounded()
                // AppKit applies the titlebar's minimum after a frame change.
                // Include it before anchoring, or that later growth moves the
                // right edge (341 -> 349 pt on the compact cover).
                let minimum = window.frameRect(forContentRect: NSRect(origin: .zero, size: window.contentMinSize)).size
                targetFrame.size.width = max(targetFrame.width.rounded(), minimum.width.rounded(.up))
                targetFrame.size.height = max(targetFrame.height.rounded(), minimum.height.rounded(.up))
                targetFrame.origin = NSPoint(x: right - targetFrame.width, y: top - targetFrame.height)
            }
            if targetFrame != window.frame { frame = targetFrame }
        }
        container.turn(to: orientation, windowFrame: frame, animated: !force && !changesPanel)
        settleFoldAnchor()
        if changesPanel { scheduleWindowStateSave() }
        if changesPanel { traceFoldFrame("applied \(orientation.rawValue)") }
    }

    /// Keep a Duo window at least as large as the compact cover baseline. The
    /// minimum follows the displayed orientation because AppKit's content
    /// minimum is expressed in the window's current axes.
    private func setMinimumContentSize(for orientation: VPhoneDisplayOrientation, on window: NSWindow) {
        guard let minimumDuoPanelSize else { return }
        let minimum = orientation.displayedSize(panel: minimumDuoPanelSize)
        window.contentMinSize = minimum

        let current = window.contentRect(forFrameRect: window.frame)
        let target = CGSize(width: max(current.width, minimum.width), height: max(current.height, minimum.height))
        guard target != current.size else { return }
        let center = NSPoint(x: window.frame.midX, y: window.frame.midY)
        window.setContentSize(target)
        window.setFrameOrigin(NSPoint(
            x: center.x - window.frame.width / 2,
            y: center.y - window.frame.height / 2,
        ))
    }

    // MARK: - Mac Shortcuts

    /// A floating window can remain key while its application is inactive.
    /// Window focus alone must never leave the guest capturing the Mac's keys.
    private func observeKeyState(of window: NSWindow) {
        let center = NotificationCenter.default
        keyStateObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateKeyboardCapture() }
        })
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            keyStateObservers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.captureView?.capturesSystemKeys = false
                    self?.captureView?.setMouseCaptured(false)
                    self?.captureView?.cancelScrollGestures()
                    (NSApp as? VPhoneApplication)?.resetGuestKeyState()
                    VPhoneHostHotKeys.shared.resume()
                }
            })
        }
        keyStateObservers.append(center.addObserver(forName: NSApplication.willResignActiveNotification, object: NSApp, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.captureView?.capturesSystemKeys = false
                self?.captureView?.setMouseCaptured(false)
                self?.captureView?.cancelScrollGestures()
                (NSApp as? VPhoneApplication)?.resetGuestKeyState()
                VPhoneHostHotKeys.shared.resume()
            }
        })
        keyStateObservers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: NSApp, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateKeyboardCapture() }
        })
        updateKeyboardCapture()

        // A guest copy made while this window is key reaches the Mac when it
        // resigns key; see `VPhoneClipboardSync`.
        keyStateObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.captureView?.clipboardSync?.adoptGuestClipboard() }
        })
        keyStateObservers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.captureView?.clipboardSync?.bringGuestCopyToMac() }
        })
    }

    private func updateKeyboardCapture() {
        let focused = NSApp.isActive && displayWindow?.isKeyWindow == true
        // A pinned phone is an overlay on the Mac's other applications:
        // system shortcuts such as Command-Tab must remain with the host.
        let capture = focused && !alwaysOnTop && !homePodGuest &&
            captureView?.hardwareKeyboardEnabled == true
        captureView?.capturesSystemKeys = capture
        if capture {
            VPhoneHostHotKeys.shared.suspend()
        } else {
            VPhoneHostHotKeys.shared.resume()
        }
        if !focused {
            captureView?.setMouseCaptured(false)
            captureView?.cancelScrollGestures()
        }
    }

    // MARK: - Title

    /// The title bar uses one gap everywhere: before the close button, between
    /// the window buttons (AppKit's is 9 pt), after the zoom button and after
    /// the Home button.
    private static let titlebarSpacing: CGFloat = 12

    private weak var buttonWindow: NSWindow?
    private var observedButtons = Set<ObjectIdentifier>()
    private let deviceWindowMask = CAShapeLayer()

    /// AppKit insets the close button 19 pt, puts the buttons back there
    /// whenever it lays out the title bar, and may replace them when the
    /// window is shown. They are placed again after each of those.
    private func pinWindowButtons(in window: NSWindow) {
        buttonWindow = window
        let names: [Notification.Name] = [
            NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
            NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification, NSWindow.didBecomeMainNotification,
            NSWindow.didChangeScreenNotification, NSWindow.didUpdateNotification,
        ]
        for name in names {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowButtonMoved), name: name, object: window,
            )
        }
        placeWindowButtons()
    }

    @objc private func windowButtonMoved() {
        placeWindowButtons()
    }

    private func placeWindowButtons() {
        guard let window = buttonWindow else { return }
        updateTitlebarCorners(in: window)
        var x = Self.titlebarSpacing
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(kind) else { continue }
            if observedButtons.insert(ObjectIdentifier(button)).inserted {
                button.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self, selector: #selector(windowButtonMoved), name: NSView.frameDidChangeNotification,
                    object: button,
                )
            }
            if button.frame.minX != x {
                button.setFrameOrigin(NSPoint(x: x, y: button.frame.minY))
            }
            x = button.frame.maxX + Self.titlebarSpacing
        }
    }

    /// Clip the frame view as well as the titlebar's material and separator;
    /// rounding only the button container leaves the system background square.
    private func updateTitlebarCorners(in window: NSWindow) {
        guard displayContainer?.hasRoundedScreen == true,
              let content = window.contentView, let frame = content.superview
        else { return }
        frame.wantsLayer = true
        guard let layer = frame.layer else { return }
        if window.styleMask.contains(.fullScreen) {
            if layer.mask === deviceWindowMask { layer.mask = nil }
            return
        }
        let contentRect = content.convert(content.bounds, to: frame)
        let bounds = frame.bounds
        let titlebar = CGRect(x: bounds.minX, y: contentRect.maxY,
                              width: bounds.width, height: bounds.maxY - contentRect.maxY)
        guard titlebar.height > 0 else { return }
        let systemRadius: CGFloat
        if #available(macOS 26.0, *) { systemRadius = 26 } else { systemRadius = 10 }
        let radius = min(layer.cornerRadius > 0 ? layer.cornerRadius : systemRadius, titlebar.height / 2)
        let path = CGMutablePath()
        path.addRect(contentRect)
        path.addRoundedRect(in: titlebar, cornerWidth: radius, cornerHeight: radius)
        // Let AppKit retain the native upper corners, including its curve.
        path.addRect(CGRect(x: titlebar.minX, y: titlebar.midY,
                            width: titlebar.width, height: titlebar.height / 2))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        deviceWindowMask.frame = bounds
        deviceWindowMask.path = path
        layer.mask = deviceWindowMask
        CATransaction.commit()
    }

    /// The window's own title would sit AppKit's wider gap after the buttons,
    /// so the name and subtitle are drawn here. `window.title` and
    /// `window.subtitle` are still set for the Window menu and accessibility.
    private func installTitle(_ name: String, in window: NSWindow, trailingInset: CGFloat) {
        guard let zoom = window.standardWindowButton(.zoomButton),
              let titlebar = zoom.superview,
              let frame = window.contentView?.superview
        else { return }
        window.titleVisibility = .hidden

        let title = NSTextField(labelWithString: name)
        title.font = .systemFont(ofSize: NSFont.systemFontSize + 2, weight: .bold)
        let subtitle = NSTextField(labelWithString: "")
        subtitle.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        subtitle.textColor = .secondaryLabelColor
        subtitle.isHidden = true
        for label in [title, subtitle] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        subtitleLabel = subtitle

        let stack = NSStackView(views: [title, subtitle])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        titlebar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: zoom.trailingAnchor, constant: Self.titlebarSpacing),
            stack.trailingAnchor.constraint(
                lessThanOrEqualTo: frame.trailingAnchor, constant: -trailingInset - Self.titlebarSpacing,
            ),
            stack.centerYAnchor.constraint(equalTo: zoom.centerYAnchor),
        ])
    }

    /// At once, not at the next status poll: a captured mouse is said there.
    func refreshSubtitle() {
        if let control {
            updateSubtitle(control: control)
        }
    }

    /// OS version and address from vphoned's health report, which picks
    /// the IPv4 address first and falls back to IPv6; hidden until it connects.
    /// A paused guest comes first, then a captured mouse with the keys that
    /// release it: the Mac's cursor is hidden and held in the window until then.
    private func updateSubtitle(control: VPhoneGuestControl) {
        guard let window = windowController?.window else { return }
        var parts: [String] = []
        if isGuestPaused {
            parts.append(VPhoneLocalization.text("Paused"))
        }
        if captureView?.isMouseCaptured == true {
            parts.append(VPhoneLocalization.text("Mouse captured: Control–Option–M releases it"))
        }
        if control.isConnected {
            if let version = restoredVisionOSVersion ?? control.guestIOSVersion, !version.isEmpty {
                parts.append("\(guestOSName) \(version)")
            }
            if let address = control.guestIPAddress, !address.isEmpty {
                parts.append(address)
            }
        }
        if let frameRate {
            parts.append(VPhoneLocalization.format("%ld fps", frameRate))
        }
        let subtitle = parts.joined(separator: " - ")
        if window.subtitle != subtitle {
            window.subtitle = subtitle
            subtitleLabel?.stringValue = subtitle
            subtitleLabel?.isHidden = subtitle.isEmpty
        }
    }

    // MARK: - Frame Rate

    /// Shows the guest's frame rate in the subtitle, sampled once a second.
    func setFrameRateDisplay(_ enabled: Bool) {
        frameRateTimer?.invalidate()
        frameRateTimer = nil
        frameRate = nil
        if enabled, !homePodGuest, VPhoneFrameRateMeter.isAvailable {
            _ = VPhoneFrameRateMeter.takeFrameCount()
            frameRateSampledAt = CACurrentMediaTime()
            frameRate = 0
            frameRateTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.sampleFrameRate() }
            }
        }
        if let control {
            updateSubtitle(control: control)
        }
    }

    private func sampleFrameRate() {
        guard frameRate != nil, let control else { return }
        let now = CACurrentMediaTime()
        let elapsed = now - frameRateSampledAt
        guard elapsed > 0 else { return }
        frameRate = Int((Double(VPhoneFrameRateMeter.takeFrameCount()) / elapsed).rounded())
        frameRateSampledAt = now
        updateSubtitle(control: control)
    }

    // MARK: - Home Button

    /// Resize a copy so the shared Device menu symbols keep their original size.
    private static func titlebarImage(_ image: NSImage?) -> NSImage? {
        guard let image = image?.copy() as? NSImage else { return nil }
        image.size = NSSize(width: image.size.width * 1.8, height: image.size.height * 1.8)
        return image
    }

    private static let homeImage = NSImage(
        systemSymbolName: "circle.circle",
        accessibilityDescription: VPhoneLocalization.text("Home"),
    ) ?? NSImage()

    private static let crownImage = NSImage(
        systemSymbolName: "digitalcrown.horizontal.press",
        accessibilityDescription: VPhoneLocalization.text("Digital Crown"),
    ) ?? homeImage

    /// The panel the guest shows in this posture: the cover alone when
    /// closed, the inner panel otherwise.
    private static func foldImage(for position: VPhoneFoldPosition?) -> NSImage {
        NSImage(
            systemSymbolName: position == .closed ? "rectangle.portrait" : "rectangle.split.2x1",
            accessibilityDescription: VPhoneLocalization.text("Duo Fold Posture"),
        ) ?? NSImage()
    }

    /// Both title bar buttons draw their symbol at one weight and size, and
    /// sit in one square: a circle bezel otherwise grows to its symbol, so a
    /// wide symbol made the fold button larger than Home.
    private static let titlebarSymbol = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)

    private func configureTitlebarButton(_ button: NSButton) {
        if #available(macOS 26.0, *) {
            button.bezelStyle = .glass
            button.borderShape = .circle
        } else {
            button.bezelStyle = .toolbar
        }
        button.controlSize = .large
        button.imagePosition = .imageOnly
        button.symbolConfiguration = Self.titlebarSymbol
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    /// `circle.circle` with a slash drawn across it; SF Symbols has no
    /// `circle.circle.slash`. The slash cuts a gap in the circles like the
    /// system's own slashed symbols.
    private static let homeSlashImage: NSImage = {
        let base = homeImage
        let image = NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect)
            let slash = NSBezierPath()
            slash.move(to: NSPoint(x: rect.minX + 1, y: rect.maxY - 1))
            slash.line(to: NSPoint(x: rect.maxX - 1, y: rect.minY + 1))
            slash.lineCapStyle = .round
            NSGraphicsContext.current?.compositingOperation = .clear
            slash.lineWidth = 4
            slash.stroke()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.black.setStroke()
            slash.lineWidth = 1.5
            slash.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = base.accessibilityDescription
        return image
    }()

    private func makeHomeAccessory() -> NSTitlebarAccessoryViewController {
        let button = VPhoneHomeButton(image: watchGuest ? Self.crownImage : Self.homeImage, target: self, action: #selector(homePressed))
        button.toolTip = VPhoneLocalization.text(watchGuest ? "Digital Crown" : "Home Button")
        if watchGuest { button.setAccessibilityLabel(VPhoneLocalization.text("Digital Crown")) }
        homeButton = button
        applyHomeButtonHold()
        deviceButtons = (0..<(watchGuest ? 1 : 5)).map { _ in NSButton(image: NSImage(), target: nil, action: nil) }
        var buttons = deviceButtons + [button]
        if foldableGuest {
            let fold = NSButton(image: Self.titlebarImage(Self.foldImage(for: nil)) ?? NSImage(), target: self, action: #selector(foldPressed))
            fold.toolTip = VPhoneLocalization.text("Duo Fold Posture")
            fold.setAccessibilityLabel(VPhoneLocalization.text("Duo Fold Posture"))
            foldButton = fold
            buttons.append(fold)
        }
        for control in buttons {
            if #available(macOS 26.0, *) {
                control.bezelStyle = .glass
                control.borderShape = .circle
            } else {
                control.bezelStyle = .toolbar
            }
            control.controlSize = .large
            control.imageScaling = .scaleNone
            control.translatesAutoresizingMaskIntoConstraints = false
            control.isEnabled = false
        }

        // A titlebar accessory takes its width from the view's frame, so the
        // container is sized explicitly; otherwise the button collapses to 0.
        // The accessory clips to that frame, and the glass bezel's shadow and
        // press highlight reach past the button's frame, so the leading edge
        // keeps room for them.
        let leadingInset: CGFloat = 6
        let trailingInset = Self.titlebarSpacing
        // Approximately 3 mm between button hit areas, independent of VM scale.
        let spacing: CGFloat = 3 * 72 / 25.4
        let side = button.fittingSize.height * 1.2
        let container = NSView()
        let stack = NSStackView(views: buttons)
        stack.orientation = .horizontal
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        for control in buttons {
            NSLayoutConstraint.activate([
                control.widthAnchor.constraint(equalToConstant: side),
                control.heightAnchor.constraint(equalToConstant: side),
            ])
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: leadingInset),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -trailingInset),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        container.frame.size = NSSize(
            width: leadingInset + side * CGFloat(buttons.count) + spacing * CGFloat(buttons.count - 1) + trailingInset,
            height: side,
        )

        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = container
        accessory.layoutAttribute = .trailing
        return accessory
    }

    func connectDeviceButtons(to menu: VPhoneMenuController) {
        deviceMenuItems = watchGuest ? [menu.watchSideButtonItem].compactMap { $0 } : menu.titlebarDeviceItems
        for (index, pair) in zip(deviceButtons, deviceMenuItems).enumerated() {
            let (button, item) = pair
            button.image = Self.titlebarImage(item.image)
            button.target = item.target
            button.action = item.action
            let label = !watchGuest && index == 3 ? VPhoneLocalization.text("Lock") : item.title
            button.toolTip = label
            button.setAccessibilityLabel(label)
        }
        updateHomeButton(connected: control?.isConnected == true)
    }

    /// The button presses Home through vphoned, so it is disabled and slashed
    /// while vphoned is not connected.
    private func updateHomeButton(connected: Bool) {
        for (index, pair) in zip(deviceButtons, deviceMenuItems).enumerated() {
            let (button, item) = pair
            button.isEnabled = connected && item.isEnabled && (index != 2 || control?.isChangingDisplayState != true)
        }
        guard let homeButton else { return }
        homeButton.isEnabled = connected
        homeButton.image = Self.titlebarImage(watchGuest ? Self.crownImage : connected ? Self.homeImage : Self.homeSlashImage)
        updateFoldButton(position: control?.foldPosition, connected: connected)
    }

    private func updateFoldButton(position: VPhoneFoldPosition?, connected: Bool) {
        guard let foldButton else { return }
        foldButton.isEnabled = connected && control?.isChangingDisplayState != true
        foldButton.image = Self.titlebarImage(Self.foldImage(for: position))
        let title = position?.title ?? VPhoneLocalization.text("Duo Fold Posture")
        foldButton.toolTip = VPhoneLocalization.format("Duo Fold Posture: %@", title)
        foldButton.setAccessibilityValue(title)
    }

    // MARK: - Actions

    @objc private func homePressed() {
        // A held button already sent its press and release.
        guard (homeButton as? VPhoneHomeButton)?.isHoldingGuestButton != true else { return }
        control?.sendHIDPress(page: 0x0C, usage: 0x40)
    }

    @objc private func foldPressed() {
        guard let control, control.isConnected, !control.isChangingDisplayState, foldableGuest else { return }
        traceFoldFrame("pressed")
        // The product's two stable endpoints. The transitional book posture
        // stays reachable from the Fold panel; this button only toggles.
        let next: VPhoneFoldPosition = control.foldPosition == .closed ? .open : .closed
        // The guest can reconfigure its display while the RPC is pending.
        // Preserve the user's anchor before that asynchronous work begins.
        duoPanelFrame = displayWindow?.frame
        foldButton?.isEnabled = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.pendingDuoPanel == nil { self.duoPanelFrame = nil } }
            guard !control.isChangingDisplayState else { return }
            do {
                _ = try await control.setFoldPosition(next, duration: 0)
            } catch {
                VPhoneAlert.present(title: VPhoneLocalization.text("Duo Fold Posture"), message: error.localizedDescription, style: .warning)
            }
            // The posture can turn the interface; read it now rather than on
            // the next poll.
            self.pollOrientation()
            self.updateHomeButton(connected: control.isConnected)
        }
    }

    private func applyHomeButtonHold() {
        (homeButton as? VPhoneHomeButton)?.onHold = homeButtonHoldsInGuest
            ? { [weak self] down in
                if down {
                    self?.control?.sendHIDDown(page: 0x0C, usage: 0x40)
                } else {
                    self?.control?.sendHIDUp(page: 0x0C, usage: 0x40)
                }
            }
            : nil
    }

    private func traceFoldFrame(_ phase: String) {
        let current = displayWindow.map { NSStringFromRect($0.frame) } ?? "none"
        let anchor = duoPanelFrame.map(NSStringFromRect) ?? "none"
        FileHandle.standardError.write(Data("[fold-frame] \(phase): frame=\(current) anchor=\(anchor)\n".utf8))
    }

    /// The titlebar can widen a compact cover in a later AppKit layout pass.
    /// Keep its right edge through those resize notifications, then release
    /// the anchor when the existing debounced state save sees the final frame.
    private func settleFoldAnchor() {
        guard let right = settlingFoldRightEdge, let window = displayWindow,
              !window.styleMask.contains(.fullScreen), !window.inLiveResize else { return }
        var origin = window.frame.origin
        origin.x = right - window.frame.width
        if origin != window.frame.origin {
            window.setFrameOrigin(origin)
            traceFoldFrame("minimum layout settled")
        }
    }
}

// MARK: - Home Button

/// Reports the press and the release around AppKit's tracking loop, which
/// returns only when the mouse is released, inside the button or not.
private final class VPhoneHomeButton: NSButton {
    var onHold: ((Bool) -> Void)?
    private(set) var isHoldingGuestButton = false

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let onHold else {
            super.mouseDown(with: event)
            return
        }
        isHoldingGuestButton = true
        onHold(true)
        defer {
            onHold(false)
            isHoldingGuestButton = false
        }
        super.mouseDown(with: event)
    }
}
