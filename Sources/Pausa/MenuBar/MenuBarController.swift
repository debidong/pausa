import AppKit
import CoreText
import Darwin
import SwiftUI
import PausaCore
import Combine
import os

/// Status item: countdown to the next break, text only.
/// Click opens a SwiftUI popover (MenuPopoverView); settings / pause / quit live in its gear menu.
@MainActor
final class MenuBarController: NSObject, NSPopoverDelegate, NSViewToolTipOwner {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let app: AppController
    private struct IconCacheKey: Equatable {
        let paused: Bool
        let warning: Bool
        let step: Int
        let theme: ThemeChoice
    }

    private let popover = NSPopover()
    private let model = PopoverModel()
    private var lastTitle = ""
    private var lastTitleSeconds: Int?
    private var lastIconKey: IconCacheKey?
    var settingsWindow: NSWindow?
    private var settingsCloseObserver: NSObjectProtocol?
    private var langSub: AnyCancellable?
    private var dockSub: AnyCancellable?
    private var themeSub: AnyCancellable?
    private var updateSub: AnyCancellable?

    var hasMountedPopoverContent: Bool { popover.contentViewController != nil }
    var popoverModelStateForTest: PopoverState { model.state }

    init(app: AppController) {
        self.app = app
        super.init()
        Self.shared = self
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.delegate = self
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.setAccessibilityLabel(appName)
        item.button?.addToolTip(NSRect(x: 0, y: 0, width: 1_000, height: 64), owner: self, userData: nil)
        app.onChange = { [weak self] in self?.refresh() }
        langSub = app.settings.$language.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            if self?.popover.isShown == true { self?.rebuildContent() }
            self?.refresh()
            self?.settingsTabs?.relabel()
            self?.settingsWindow?.title = appName
        }
        item.button?.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        themeSub = app.settings.$theme.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            if self?.popover.isShown == true { self?.rebuildContent() }   // popover takes the new accent at once
            DispatchQueue.main.async { self?.lastIconKey = nil; self?.refresh() }   // and the ring
        }
        dockSub = app.settings.$showInDock.receive(on: RunLoop.main).sink { [weak self] on in
            self?.applyDock(on)
        }
        updateSub = UpdateModel.shared.$phase.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            DispatchQueue.main.async { self?.refresh() }
        }
        refresh()
    }

    private var actions: PopoverActions {
        PopoverActions(
            breakNow: { [weak self] in self?.run { $0.app.breakNow($0.app.scheduler.next.kind) } },
            postpone: { [weak self] secs in self?.app.postpone(by: secs) },
            togglePause: { [weak self] in self?.run { $0.togglePause() } },
            settings: { [weak self] in self?.run { $0.openSettings() } },
            about: { [weak self] in self?.run { _ in Self.showAbout() } },
            installUpdate: { [weak self] in self?.run { _ in UpdateModel.shared.install() } },
            quit: { NSApp.terminate(nil) })
    }

    /// Close the popover first so an overlay or window doesn't fight it.
    private func run(_ f: @escaping (MenuBarController) -> Void) {
        popover.performClose(nil)
        DispatchQueue.main.async { [weak self] in if let s = self { f(s) } }
    }

    private func rebuildContent() {
        let host = NSHostingController(rootView: MenuPopoverView(model: model, actions: actions).pausaTheme(app.settings.theme))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
    }

    @objc func togglePopover() {
        guard let button = item.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        app.setPopoverOpen(true)
        var st = Self.state(of: app)
        st.remaining = max(0, st.remaining.rounded())
        st.longRemaining = st.longRemaining.map(PopoverCountdownCopy.roundedLongSeconds)
        if model.state != st { model.state = st }
        if popover.contentViewController == nil { rebuildContent() }
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func popoverDidClose(_ notification: Notification) {
        app.setPopoverOpen(false)
        popover.contentViewController = nil
        MenuPopoverView.releaseIconCache()
        malloc_zone_pressure_relief(nil, 0)
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        app.statusLine
    }

    /// Live switch between menu-bar-only (.accessory) and Dock app (.regular); no restart.
    private func applyDock(_ on: Bool) {
        let policy: NSApplication.ActivationPolicy = on ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        if on { app.settings.icon.apply() } else { NSApp.applicationIconImage = nil }   // the Dock tile shows the chosen icon
        if let w = settingsWindow, w.isVisible {
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                w.center()
                w.makeKeyAndOrderFront(nil)
            }
        }
    }

    /// First launch only: tells the user Pausa is running and when the next break is.
    /// Icon visible: a popover under it, arrow pointing at it. Icon hidden (notch, menu bar manager):
    /// the same text in a panel at the top right, just under the menu bar, no arrow. 8 s, click closes.
    /// An item pushed behind the notch still reports itself visible and on screen.
    static func underNotch(_ f: NSRect, on s: NSScreen) -> Bool {
        guard #available(macOS 12, *) else { return false }
        return underNotch(f, leftArea: s.auxiliaryTopLeftArea, rightArea: s.auxiliaryTopRightArea)
    }

    static func underNotch(_ f: NSRect, leftArea l: NSRect?, rightArea r: NSRect?) -> Bool {
        guard let l, let r else { return false }
        return f.maxX > l.maxX && f.minX < r.minX
    }

    static let hiddenHint = "menu.iconHidden"

    /// The icon can be seen: its window is visible, on a screen (menu bar managers move it off screen), and not behind the notch.
    var iconVisible: Bool {
        guard let w = item.button?.window, w.occlusionState.contains(.visible),
              let s = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: w.frame.midX, y: w.frame.midY)) })
        else { return false }
        return !Self.underNotch(w.frame, on: s)
    }

    func showWelcomeOnce() {
        let d = PausaDefaults.store
        guard !d.bool(forKey: DefaultsKey.didShowWelcome) else { return }
        d.set(true, forKey: DefaultsKey.didShowWelcome)
        let visible = iconVisible
        let text = visible ? L("menu.welcome", Self.welcomeDuration(app.scheduler.next.remaining))
                           : L(Self.hiddenHint)
        let label = Text(text)
            .environment(\.locale, AppLanguage.current.locale)
            .font(.callout)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .fixedSize()
        if visible, let button = item.button {
            let pop = NSPopover()
            pop.behavior = .transient   // any click closes it
            pop.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            pop.contentViewController = NSHostingController(rootView: label)
            pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { pop.performClose(nil) }
            return
        }
        guard let screen = NSScreen.main else { return }
        let host = NSHostingView(rootView: label
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous)))
        let size = host.fittingSize
        let vf = screen.visibleFrame   // top edge = bottom of the menu bar
        let panel = WelcomePanel(contentRect: NSRect(x: vf.maxX - size.width - 12, y: vf.maxY - size.height - 8,
                                                     width: size.width, height: size.height),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.level = .statusBar; panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .transient]
        panel.contentView = host
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
    }

    /// "20 minutes" / "20 分钟" in the app language (system formatter, never hand-built units).
    static func welcomeDuration(_ seconds: TimeInterval) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .full; f.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute]
        var cal = Calendar.current; cal.locale = AppLanguage.current.locale; f.calendar = cal
        return f.string(from: max(60, (seconds / 60).rounded() * 60)) ?? ""
    }

    /// The popover's values from the live app state.
    static func state(of app: AppController) -> PopoverState {
        let sch = app.scheduler
        let n = sch.next
        var onBreak = false
        if case .onBreak = sch.phase { onBreak = true }
        let auto = app.autoPauseStatus
        let held = app.isPaused || auto != nil || onBreak
        var st = PopoverState()
        st.kind = n.kind
        st.length = n.kind == .long ? sch.config.longLength : sch.config.shortLength
        st.remaining = n.remaining
        st.longRemaining = (!held && n.kind == .short) ? sch.remaining.long : nil
        st.held = held
        if held {
            st.status = app.statusLine
            if !app.manualPaused, let src = app.currentPauseSource, st.status == src.statusText {
                st.statusAppID = src.bundleID; st.statusAppName = src.displayName
            }
        }
        st.canBreak = !onBreak
        st.can5 = !held && sch.canPostpone(by: AppController.postponeShort)
        st.can15 = !held && sch.canPostpone(by: AppController.postponeLong)
        st.hardLine = !held && sch.atHardLine && !st.can5
        st.show15 = sch.postponeBudget(n.kind) >= AppController.postponeLong
        st.manualPaused = app.manualPaused
        st.autoPaused = app.isPaused && !app.manualPaused
        st.update = UpdateModel.shared.readyVersion
        let canInstall = !app.blocksRelaunch
        st.canInstall = canInstall
        if UpdateModel.shared.canInstall != canInstall { UpdateModel.shared.canInstall = canInstall }
        return st
    }

    private func refresh() {
        let canInstall = !app.blocksRelaunch
        if UpdateModel.shared.canInstall != canInstall { UpdateModel.shared.canInstall = canInstall }
        if popover.isShown {
            var st = Self.state(of: app)
            st.remaining = max(0, st.remaining.rounded())
            st.longRemaining = st.longRemaining.map(PopoverCountdownCopy.roundedLongSeconds)
            if model.state != st { model.state = st }
        }

        if app.settings.menuBarDisplay == .progressRing {
            // Original (pre-round-4) ring: pie fills toward the next break, dashed when paused.
            if !lastTitle.isEmpty { lastTitle = ""; lastTitleSeconds = nil; item.button?.title = "" }
            let paused = app.isPaused
            let warning: Bool = switch app.scheduler.effectiveMode {
            case .warning, .deferred: true
            default: false
            }
            let step = ringStep(fraction: app.scheduler.next.fraction, paused: paused)
            let key = IconCacheKey(paused: paused, warning: warning, step: step, theme: app.settings.theme)
            guard key != lastIconKey else { return }
            lastIconKey = key
            item.button?.image = Self.icon(fraction: Double(step) / 24, paused: paused, warning: warning)
            return
        }
        if lastIconKey != nil { lastIconKey = nil; item.button?.image = nil }
        let roundedSecs = max(0, Int(app.scheduler.next.remaining.rounded()))
        guard roundedSecs != lastTitleSeconds else { return }
        lastTitleSeconds = roundedSecs
        let title = Self.menuTitle(Double(roundedSecs))
        guard title != lastTitle else { return }
        lastTitle = title
        item.button?.title = title
    }

    static func icon(fraction: Double, paused: Bool, warning: Bool) -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let img = NSImage(size: size, flipped: false) { rect in
            let r = rect.insetBy(dx: 2, dy: 2)
            NSColor.black.setStroke()
            let ring = NSBezierPath(ovalIn: r)
            ring.lineWidth = 1.5
            if paused {
                let dash: [CGFloat] = [2, 2]
                ring.setLineDash(dash, count: 2, phase: 0)
            }
            ring.stroke()
            guard !paused, fraction > 0 else { return true }
            let c = NSPoint(x: r.midX, y: r.midY)
            let p = NSBezierPath()
            p.move(to: c)
            p.appendArc(withCenter: c, radius: r.width / 2 - 1.5, startAngle: 90, endAngle: 90 - 360 * fraction, clockwise: true)
            p.close()
            NSColor.black.setFill()
            p.fill()
            return true
        }
        // Template so it follows light/dark menu bar; warning uses the system accent color.
        img.isTemplate = !warning
        if warning {
            let tinted = NSImage(size: size, flipped: false) { rect in
                img.draw(in: rect)
                Settings.shared.theme.accentNS.set()   // the theme accent, the one colour source
                rect.fill(using: .sourceAtop)
                return true
            }
            return tinted
        }
        return img
    }

    static func menuTitle(_ remaining: Double) -> String { AppController.clock(remaining) }

    // MARK: actions

    private func togglePause() { app.manualPaused ? app.resume() : app.pause() }

    /// "关于 Pausa": the About page of the Settings window (no separate panel).
    static weak var shared: MenuBarController?
    static func showAbout() { shared?.showSettings(page: .about) }

    @objc func openSettings() { IconHint.shared.hidden = false; showSettings(page: nil) }

    /// Reopen (Dock click, launching Pausa again): Settings, with a note on top when the icon can't be seen.
    func reopen() {
        IconHint.shared.hidden = !iconVisible
        showSettings(page: nil)
    }

    func showSettings(page: SettingsPage?) {
        let target = page ?? SettingsNav.shared.page
        if settingsWindow == nil {
            if let p = page, SettingsNav.shared.page != p {
                SettingsNav.shared.page = p
            }
            if target == .stats {
                StatsModel.shared.open()   // load today's stats once before makeWindow fits height
            }
            let (w, tabs) = SettingsTabsController.makeWindow(settings: app.settings,
                                                              onPreview: { [weak app] in app?.previewLong() })
            settingsWindow = w
            settingsTabs = tabs
            if let existingObs = settingsCloseObserver {
                NotificationCenter.default.removeObserver(existingObs)
            }
            settingsCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: w, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.tearDownSettingsWindow() }
            }
        } else {
            if target == .stats {
                StatsModel.shared.showToday()
                StatsModel.shared.open()
            }
            if let p = page {
                settingsTabs?.select(p)
            } else {
                settingsTabs?.fitHeight(to: target)
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
        settingsTabs?.logFrame("open")
    }

    private func tearDownSettingsWindow() {
        if let obs = settingsCloseObserver {
            NotificationCenter.default.removeObserver(obs)
            settingsCloseObserver = nil
        }
        StatsModel.shared.onContentChange = nil
        settingsWindow?.contentViewController = nil
        settingsTabs = nil
        settingsWindow = nil
        IconChoice.releaseThumbnailCache()
        AboutCard.releaseImageCache()
        AppIconResolver.releaseCache()
        malloc_zone_pressure_relief(nil, 0)
    }

    private var settingsTabs: SettingsTabsController?
}

enum SettingsPage: String, CaseIterable, Identifiable, Hashable {
    case breaks, general, stats, about
    var id: String { rawValue }
    /// Saved tab id -> page; the removed 外观 tab (round 7) now lives on 通用.
    init?(saved: String) {
        if saved == "appearance" { self = .general } else { self.init(rawValue: saved) }
    }
    var title: String {
        switch self {
        case .breaks: return L("settings.tab.breaks"); case .general: return L("settings.tab.general")
        case .stats: return L("settings.tab.stats"); case .about: return L("settings.tab.about")
        }
    }
    var symbol: String {
        switch self {
        case .breaks: return "cup.and.saucer"; case .general: return "gearshape"
        case .stats: return "chart.bar"; case .about: return "info.circle"
        }
    }
}

/// Set on reopen: the menu bar icon can't be seen, so Settings says why.
final class IconHint: ObservableObject {
    static let shared = IconHint()
    @Published var hidden = false
}

/// Last-viewed tab (DefaultsKey.settingsTab); the first tab on first open.
final class SettingsNav: ObservableObject {
    static let shared = SettingsNav()
    @Published var page: SettingsPage = SettingsPage(saved: PausaDefaults.store.string(forKey: DefaultsKey.settingsTab) ?? "") ?? .breaks {
        didSet { PausaDefaults.store.set(page.rawValue, forKey: DefaultsKey.settingsTab) }
    }
}

/// One settings page: a plain grouped Form (Steve), localized and themed.
struct SettingsView: View {
    @ObservedObject var settings: Settings
    let page: SettingsPage
    var onPreview: () -> Void = {}
    /// Debug renders only (`--render-settings … --theme ocean`): never persisted.
    static var themeOverride: ThemeChoice?
    /// Minimum content width (round 7c rev 2: the window starts 500 pt wide and can grow).
    nonisolated static let width: CGFloat = 500

    @ObservedObject private var hint = IconHint.shared

    var body: some View {
        VStack(spacing: 0) {
            if hint.hidden {
                Text(L(MenuBarController.hiddenHint))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.top, 12)
            }
            Group {
            switch page {
            case .breaks: BreaksPage(settings: settings)
            case .general: GeneralPage(settings: settings, onPreview: onPreview)
            case .stats: StatsPage()
            case .about: AboutPage(settings: settings)
            }
            }
        }
        .id(settings.language)
        .environment(\.locale, AppLanguage.current.locale)
        // Round 7c: every control colour comes from the selected theme (one source, set here).
        .pausaTheme(Self.themeOverride ?? settings.theme)
        // Fill the page area, top-aligned. No minHeight here: 420 is the window FRAME minimum, the page area
        // under the tab bar is ~340 pt, and a taller SwiftUI minimum overflowed and was centred, pushing the
        // first section title under the tab bar. The Form scrolls inside whatever height it gets.
        .frame(minWidth: Self.width, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// Height of the whole page content (Form without scrolling), measured offscreen.
    @MainActor static func contentHeight(_ settings: Settings, _ page: SettingsPage, width: CGFloat = width) -> CGFloat {
        let v = NSHostingView(rootView: SettingsView(settings: settings, page: page).scrollDisabled(true)
            .frame(width: max(width, Self.width)).fixedSize(horizontal: false, vertical: true))
        return ceil(v.fittingSize.height)
    }
}

/// Native preferences window (like Safari's settings): toolbar tabs with the label under each icon.
/// Round 7c rev 2: first open 500 x 809 pt (whole frame, capped at the visible height), centred. Resizable, minimum 500 x 420, no maximum.
/// Stats items 28/33 (Steve, 2026-10-19): each tab sets the window height to its content (grow and shrink,
/// animated, top edge fixed, width kept); pages scroll only when the screen is shorter. Position and width
/// are kept under the autosave key (the old one is never read). Title always "Pausa".
@MainActor
final class SettingsTabsController: NSTabViewController {
    /// Round 7c (j, rev 2): portrait golden ratio 500 × 809, capped at the screen's visible height.
    static let goldenSize = NSSize(width: 500, height: 809)
    static let minimumSize = NSSize(width: 500, height: 420)
    /// Steve (2026-10-19): the tallest a Settings window gets from a page; taller pages scroll inside.
    static let maxFittedHeight: CGFloat = 880
    static func initialSize(for screen: NSScreen?) -> NSSize {
        let h = screen?.visibleFrame.height ?? goldenSize.height
        return NSSize(width: goldenSize.width, height: max(minimumSize.height, min(goldenSize.height, h)))
    }
    nonisolated static let autosave = "PausaSettingsFrame.v3"
    static let legacyAutosaves = ["PausaSettingsWindow", "PausaSettingsFrame.v2"]
    private let settings: Settings
    private let onPreview: () -> Void
    private var isInitialLoadComplete = false
    private var heightCache: [HeightCacheKey: CGFloat] = [:]
    private var resizeObserver: Any?
    private var liveResizeObserver: Any?
    private var closeObserver: Any?

    private struct HeightCacheKey: Hashable {
        let page: SettingsPage
        let width: Int
        let language: AppLanguage
        let iconHidden: Bool
        let detailSig: Int
    }

    private func heightCacheKey(for page: SettingsPage, width: CGFloat) -> HeightCacheKey {
        var h = Hasher()
        switch page {
        case .general, .about:
            break
        case .breaks:
            h.combine(settings.pauseForCustomApps)
            h.combine(settings.customPauseApps.count)
            h.combine(settings.schedule.enabled)
            h.combine(settings.schedule.include.rules.count)
            h.combine(settings.schedule.exclude.rules.count)
            h.combine(settings.schedule.days.count)
        case .stats:
            let m = StatsModel.shared
            h.combine(m.hasData)
            h.combine(m.range)
            h.combine(m.selected.apps.count)
            h.combine(m.isToday)
        }
        return HeightCacheKey(
            page: page,
            width: Int(width.rounded()),
            language: settings.language,
            iconHidden: IconHint.shared.hidden,
            detailSig: h.finalize()
        )
    }

    /// Builds the window without showing it (also used by the self-test with its own autosave key).
    static func makeWindow(settings: Settings, onPreview: @escaping () -> Void,
                           autosave: String = autosave) -> (NSWindow, SettingsTabsController) {
        for k in legacyAutosaves { NSWindow.removeFrame(usingName: k) }   // never restore old frames
        let tabs = SettingsTabsController(settings: settings, onPreview: onPreview)
        let w = NSWindow(contentViewController: tabs)
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.toolbarStyle = .preference
        w.title = appName
        w.isReleasedWhenClosed = false
        pinMinimum(w)
        w.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let restored = w.setFrameUsingName(autosave)
        if !restored {
            w.setFrame(NSRect(origin: w.frame.origin, size: initialSize(for: w.screen ?? NSScreen.main)), display: false)
        }
        tabs.adoptWindowSize()
        tabs.fitHeight(to: SettingsNav.shared.page)   // the selected tab's height (saved position: top edge kept)
        // While 统计 is the selected tab, its content height can change (empty -> data, 清除, refresh).
        StatsModel.shared.onContentChange = { [weak tabs] in
            guard let tabs, SettingsNav.shared.page == .stats, tabs.view.window != nil else { return }
            tabs.fitHeight(to: .stats)   // no-op unless the height really changed (no per-minute jitter)
        }
        if !restored { w.center() }
        w.setFrameAutosaveName(autosave)
        tabs.liveResizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didEndLiveResizeNotification,
                                                                         object: w, queue: .main) { [weak tabs] _ in
            MainActor.assumeIsolated { tabs?.logFrame("drag") }   // a user drag finished
        }
        tabs.resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: w,
                                                                     queue: .main) { [weak tabs] _ in
            MainActor.assumeIsolated { tabs?.adoptWindowSize() }
        }
        tabs.closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w,
                                                                    queue: .main) { _ in
            MainActor.assumeIsolated { StatsModel.shared.close() }
        }
        return (w, tabs)
    }

    init(settings: Settings, onPreview: @escaping () -> Void) {
        self.settings = settings
        self.onPreview = onPreview
        super.init(nibName: nil, bundle: nil)
        tabStyle = .toolbar
        transitionOptions = []   // no size change and no system crossfade; we fade the new page in
        canPropagateSelectedChildViewControllerTitle = false
        let initialPage = SettingsNav.shared.page
        for p in SettingsPage.allCases {
            // Each tab keeps a permanent lightweight container VC so NSTabViewController's child
            // hierarchy never mutates after init, while unselected tabs defer building their
            // SwiftUI NSHostingController until first selected.
            let holder = LazyTabHostController { [settings, onPreview] in
                NSHostingController(rootView: SettingsView(settings: settings, page: p, onPreview: onPreview))
            }
            if p == initialPage {
                holder.mountIfNeeded()
            }
            let item = NSTabViewItem(viewController: holder)
            item.identifier = p.rawValue
            item.label = p.title
            item.image = NSImage(systemSymbolName: p.symbol, accessibilityDescription: p.title)
            addTabViewItem(item)
        }
        selectedTabViewItemIndex = SettingsPage.allCases.firstIndex(of: initialPage) ?? 0
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        isInitialLoadComplete = true
    }

    private func mountTabIfNeeded(_ page: SettingsPage) {
        guard let idx = SettingsPage.allCases.firstIndex(of: page),
              idx < tabViewItems.count,
              let holder = tabViewItems[idx].viewController as? LazyTabHostController else { return }
        holder.mountIfNeeded()
    }

    func select(_ p: SettingsPage) {
        mountTabIfNeeded(p)
        selectedTabViewItemIndex = SettingsPage.allCases.firstIndex(of: p) ?? 0
    }

    func relabel() {
        for (item, p) in zip(tabViewItems, SettingsPage.allCases) { item.label = p.title }
        view.window?.title = appName
    }

    /// Every tab's preferred size = the window's current content size, so the tab controller never
    /// resizes the window on a switch.
    func adoptWindowSize() {
        guard let w = view.window, let cv = w.contentView else { return }
        _ = cv
        // Round 7c rev 2 root cause: setting each tab's preferredContentSize here made AppKit pin the page
        // views with REQUIRED width/height constraints, so a mouse drag could not resize the window
        // (setFrame still could). Tabs keep a zero preferredContentSize; tab switches restore the frame.
        for item in tabViewItems where item.viewController?.preferredContentSize != .zero {
            item.viewController?.preferredContentSize = .zero
        }
        Self.pinMinimum(w)
    }

    /// Minimum whole frame 500 × 420. Set as a content minimum (frame minus title bar and toolbar), because
    /// AppKit reads minSize against the content area under a preference toolbar and NSTabViewController
    /// rewrites it from preferredContentSize.
    static func pinMinimum(_ w: NSWindow) {
        let c = w.contentRect(forFrameRect: NSRect(origin: .zero, size: minimumSize)).size
        if w.contentMinSize != c { w.contentMinSize = c }
    }
    static func minimumFrame(_ w: NSWindow) -> NSSize {
        w.frameRect(forContentRect: NSRect(origin: .zero, size: w.contentMinSize)).size
    }

    #if DEBUG
    /// Self-test only: pretend the screen's visible frame is this tall (the short-screen case).
    static var visibleHeightOverride: CGFloat?
    #endif
    /// Stats spec items 28 / 33 (Steve): like macOS's own Settings windows, every tab sets the window's
    /// height to min(content, `maxFittedHeight`, screen visible height), growing AND shrinking, animated
    /// with the system default. Width is kept and the top edge stays put; a capped page scrolls.
    func fitHeight(to page: SettingsPage) {
        guard let w = view.window else { return }
        let key = heightCacheKey(for: page, width: w.contentLayoutRect.width)
        let measured: CGFloat
        if let hit = heightCache[key] {
            measured = hit
        } else {
            measured = SettingsView.contentHeight(settings, page, width: w.contentLayoutRect.width)
            if heightCache.count >= 24 { heightCache.removeAll(keepingCapacity: true) }
            heightCache[key] = measured
        }
        let content = measured + 1
        let chrome = w.frame.height - w.contentLayoutRect.height   // title bar + toolbar
        let screen = (w.screen ?? NSScreen.main)?.visibleFrame
        var capH = screen?.height ?? .greatestFiniteMagnitude, faked = false
        #if DEBUG
        if let o = Self.visibleHeightOverride { capH = o; faked = true }
        #endif
        var f = w.frame
        f.size.height = max(Self.minimumFrame(w).height, min(chrome + content, Self.maxFittedHeight, capH))
        f.origin.y = w.frame.maxY - f.height
        if let screen, !faked, f.minY < screen.minY { f.origin.y = screen.minY }   // only when the top can't stay
        guard abs(f.height - w.frame.height) > 0.5 || f.origin != w.frame.origin else { return }
        w.setFrame(f, display: true, animate: w.isVisible)   // a never-shown window resizes at once
    }

    private var frameBeforeSwitch: NSRect?
    override func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
        if isInitialLoadComplete,
           let id = tabViewItem?.identifier as? String,
           let p = SettingsPage(rawValue: id) {
            mountTabIfNeeded(p)
        }
        adoptWindowSize()
        frameBeforeSwitch = view.window?.frame
        super.tabView(tabView, willSelect: tabViewItem)
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        if let id = tabViewItem?.identifier as? String, let p = SettingsPage(rawValue: id) { SettingsNav.shared.page = p }
        if SettingsNav.shared.page != .stats {
            StatsModel.shared.close()
        } else if view.window?.isVisible == true {
            StatsModel.shared.open()
        }
        guard let w = view.window, let vc = tabViewItem?.viewController else { return }
        if let f = frameBeforeSwitch, f != w.frame { w.setFrame(f, display: true) }   // undo any AppKit resize first
        frameBeforeSwitch = nil
        fitHeight(to: SettingsNav.shared.page)
        w.title = appName
        Self.scrollToTop(vc.view)
        // Only the new page's content fades in (0.25 s).
        vc.view.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            vc.view.animator().alphaValue = 1
        }
        if w.isVisible { logFrame("tab") }
    }

    /// Every tab switch starts at the top of the page.
    static func scrollToTop(_ v: NSView) {
        if let sv = v as? NSScrollView, let doc = sv.documentView {
            let y = doc.isFlipped ? 0 : max(0, doc.bounds.height - sv.contentView.bounds.height)
            sv.contentView.scroll(to: NSPoint(x: 0, y: y))
            sv.reflectScrolledClipView(sv.contentView)
        }
        v.subviews.forEach(scrollToTop)
    }

    /// Diagnostics in debug builds only: emit tab/frame layout to unified logging (no unbounded disk files).
    func logFrame(_ event: String) {
        #if DEBUG
        guard let w = view.window, !Settings.dryRun else { return }
        let f = w.frame, c = w.contentView?.frame.size ?? .zero
        Logger(subsystem: "app.pausa", category: "settings").debug(
            "\(event, privacy: .public) tab=\(SettingsNav.shared.page.rawValue, privacy: .public) frame=\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height)) content=\(Int(c.width))x\(Int(c.height))"
        )
        #endif
    }
}

/// Permanent lightweight container VC for each Settings tab so NSTabViewController's child VC
/// hierarchy stays fixed while unselected tabs defer building their SwiftUI NSHostingController.
@MainActor
private final class LazyTabHostController: NSViewController {
    private var factory: (() -> NSHostingController<SettingsView>)?
    private var mountedHost: NSHostingController<SettingsView>?

    init(factory: @escaping () -> NSHostingController<SettingsView>) {
        self.factory = factory
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let container = NSView(frame: .zero)
        container.autoresizingMask = [.width, .height]
        self.view = container
    }

    func mountIfNeeded() {
        guard mountedHost == nil, let make = factory else { return }
        factory = nil
        let host = make()
        host.sizingOptions = []   // SwiftUI never sizes the window
        host.preferredContentSize = .zero
        addChild(host)
        let hostView = host.view
        hostView.translatesAutoresizingMaskIntoConstraints = true
        hostView.autoresizingMask = [.width, .height]
        hostView.frame = view.bounds
        view.addSubview(hostView)
        mountedHost = host
    }
}

/// Every Settings and popover control takes the theme accent from the root (.pausaTheme); no control sets its own.
/// Section footer on the shared left edge. macOS draws grouped-form footers trailing and at the
/// box edge; measured renders put row names and headers 10 pt further in, so the footer matches them.
struct FormFooter: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        // Steve: system default footer position, no custom padding (real-Mac check by Bowen).
        Text(text).multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}


/// 休息 = 休息节奏 + 提醒时段 + 自动暂停: when to break, then when not to.
struct BreaksPage: View {
    @ObservedObject var settings: Settings
    typealias S = Settings

    /// Changing the interval never leaves the count greyed out: it drops to the largest value
    /// Config.allows for the new interval (no alert). Same clamp as Settings uses on load.
    private var interval: Binding<Int> {
        Binding(get: { settings.shortEveryMin }, set: { v in
            settings.shortEveryMin = v
            settings.shortsBeforeLong = S.clampedCount(settings.shortsBeforeLong, everyMin: v, line: settings.hardLineMinutes)
        })
    }
    /// An interval is offered only if even the smallest count keeps the long break within the hard line.
    static func intervalDisabled(_ m: Int) -> Bool { !S.intervalAllowed(m, line: S.shared.hardLineMinutes) }

    var body: some View {
        // Steve: grouped Form, one control per row; the rhythm sentence is the one exception.
        Form {
            Section {
                Picker(L("breaks.preset"), selection: Binding(get: { settings.preset }, set: { settings.preset = $0 })) {
                    ForEach(S.Preset.allCases) { Text($0.title).tag($0).disabled(!settings.allows($0)) }
                }
                RhythmSentence(settings: settings, interval: interval)
                // 「长休息最晚间隔」: a line under interval × count is greyed; nothing else changes with it.
                Picker(L("breaks.hardLine"), selection: $settings.hardLineMinutes) {
                    ForEach(Config.hardLineOptions, id: \.self) { v in
                        Text(L("breaks.hardLineOption", v)).tag(v)
                            .disabled(!Config.allows(everyMin: settings.shortEveryMin, count: settings.shortsBeforeLong, line: v))
                    }
                }
            } header: {
                Text(L("breaks.rhythm"))
            }
            Section {
                Picker(L("breaks.shortLength"), selection: $settings.shortLengthSec) {
                    ForEach(S.shortLengthOptions, id: \.self) { v in Text(L("unit.seconds", v)).tag(v) }
                }
                Picker(L("breaks.longLength"), selection: $settings.longLengthMin) {
                    ForEach(S.longLengthOptions, id: \.self) { v in Text(L("unit.minutes", v)).tag(v) }
                }
                Picker(L("breaks.sound"), selection: $settings.breakSound) {
                    ForEach(BreakSound.allCases) { Text($0.title).tag($0) }
                }
            }
            Section {
                Toggle(L("prebreak.setting.card"), isOn: $settings.showPreBreakPanel)
                Toggle(L("prebreak.setting.pill"), isOn: $settings.showPreBreakPill)
            } header: {
                Text(L("prebreak.setting.header"))
            }
            AutoPauseSection(settings: settings)
            ScheduleSection(settings: settings)
        }
        .formStyle(.grouped)
    }
}

/// 「每 [20 分钟] 休息一次，」 / 「短休息 [1] 次后进行一次长休息。」: always two lines (break at the comma),
/// no row label, two compact inline pickers. A line that doesn't fit may break only before its picker;
/// the picker and the words after it stay together.
struct RhythmSentence: View {
    @ObservedObject var settings: Settings
    let interval: Binding<Int>
    typealias S = Settings

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            line(L("rhythm.line1"), Picker("", selection: interval) {
                ForEach(S.shortEveryOptions, id: \.self) { v in Text(L("unit.minutes", v)).tag(v).disabled(BreaksPage.intervalDisabled(v)) }
            })
            line(Plural.pick("rhythm.line2", settings.shortsBeforeLong), Picker("", selection: $settings.shortsBeforeLong) {
                ForEach(S.shortsBeforeLongOptions, id: \.self) { n in
                    Text(verbatim: "\(n)").tag(n).disabled(!Config.allows(everyMin: settings.shortEveryMin, count: n, line: settings.hardLineMinutes))
                }
            })
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// template "prefix {1} suffix": [prefix] then [picker + suffix] as one unbreakable unit.
    private func line<P: View>(_ template: String, _ picker: P) -> some View {
        let parts = template.components(separatedBy: "{1}")
        let pre = parts.first ?? "", post = parts.count > 1 ? parts[1] : ""
        // Steve: strings carry no spaces around the picker; a uniform 6 pt gap on both sides.
        let unit = HStack(spacing: 6) {
            picker.labelsHidden().pickerStyle(.menu).fixedSize()
            if !post.isEmpty { Text(post).fixedSize() }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { if !pre.isEmpty { Text(pre).fixedSize() }; unit }
            VStack(alignment: .leading, spacing: 4) { if !pre.isEmpty { Text(pre) }; unit }
        }
    }
}

struct GeneralPage: View {
    @ObservedObject var settings: Settings
    var onPreview: () -> Void = {}
    var body: some View {
        Form {
            Section {
                Toggle(L("general.openAtLogin"), isOn: Binding(get: { settings.launchAtLogin }, set: { settings.launchAtLogin = $0 }).animation())
                Picker(selection: $settings.language) {
                    ForEach(AppLanguage.allCases) { Text($0.nativeName).tag($0) }
                } label: {
                    // Globe after the word so every row's label starts at the same x.
                    HStack(spacing: 5) {
                        Text(L("general.language"))
                        Image(systemName: "globe").foregroundStyle(.secondary)
                    }
                }
            }
            AppearanceSection(settings: settings, onPreview: onPreview)
        }
        .formStyle(.grouped)
    }
}

/// The former 外观 tab (round 7): same rows, same order, its own group on 通用.
struct AppearanceSection: View {
    @ObservedObject var settings: Settings
    var onPreview: () -> Void
    var body: some View {
            Section {
                Picker(L("general.menuBarShows"), selection: $settings.menuBarDisplay) {
                    ForEach(MenuBarDisplay.allCases) { Text($0.title).tag($0) }
                }
                IconChooser(selection: $settings.icon)
                Toggle(L("general.showInDock"), isOn: $settings.showInDock.animation())
                Picker(L("appearance.mode"), selection: $settings.appearance) {
                    ForEach(AppearanceMode.allCases) { Text($0.title).tag($0) }
                }
                // 我的照片… never sets the theme itself: it opens the panel (also when already chosen),
                // and only a successful import sets it (PhotoBackground.choose, spec §3.1).
                LabeledContent(L("appearance.theme")) {
                    ThemePopUp(selection: settings.theme) { new in
                        if new == .photo {
                            PhotoBackground.choose(in: NSApp.keyWindow)
                        } else if new == .systemWallpaper {
                            SystemWallpaper.selectFromMenu(in: NSApp.keyWindow, settings: settings)
                        } else {
                            settings.theme = new
                        }
                    }.fixedSize()
                }
                LabeledContent(L("appearance.previewBreak")) {
                    Button(L("common.preview"), action: onPreview)
                }
            } header: {
                Text(L("appearance.title"))
            }
    }
}

struct AboutPage: View {
    @ObservedObject var settings: Settings
    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0" }
    var body: some View {
        // The card is its section's row background, so it takes exactly the grouped section's frame
        // (same width as the version box); quiet Website & GitHub icon links sit trailing below the update box.
        Form {
            Section {
                // The grouped row keeps a 10 pt content inset even with zero listRowInsets; bleed
                // the card over it so it fills the section box exactly (= the version box width).
                AboutCard()
                    .padding(-10)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            Section {
                UpdateRow(model: .shared, version: version)
            } footer: {
                AboutLinksRow()
            }
        }
        .formStyle(.grouped)
    }
}

/// About top card: cool botanical sage card synced with the official website, centered interactive
/// porcelain-to-watercolor lotus (click to bloom from the tap point), Satisfy "Pausa" wordmark, and tagline.
struct AboutCard: View {
    @Environment(\.colorScheme) private var scheme
    static let height: CGFloat = 220
    static let lotusSize = CGSize(width: 158, height: 107)
    static let websiteURL = URL(string: "https://debidong.github.io/pausa/")!
    static let githubURL = URL(string: "https://github.com/debidong/pausa")!

    private static let fontReady: Bool = {
        if let url = Bundle.main.url(forResource: "Satisfy-Regular", withExtension: "ttf")
            ?? URL(fileURLWithPath: "App/about/Satisfy-Regular.ttf") as URL?,
           FileManager.default.fileExists(atPath: url.path) {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
        return true
    }()

    @MainActor private static var imageCache: [String: NSImage] = [:]

    @MainActor static func releaseImageCache() {
        imageCache.removeAll()
    }

    @MainActor private static var lotusMonoImage: NSImage? { cachedImage("about-lotus-mono") }
    @MainActor private static var lotusColorImage: NSImage? { cachedImage("about-lotus-color") }

    @MainActor private static func cachedImage(_ name: String) -> NSImage? {
        if let hit = imageCache[name] { return hit }
        let loaded = Bundle.main.url(forResource: name, withExtension: "png").flatMap(NSImage.init(contentsOf:))
            ?? NSImage(contentsOfFile: "App/about/\(name).png")
        if let loaded { imageCache[name] = loaded }
        return loaded
    }

    @State private var bloomed = true
    @State private var bloomOrigin = CGPoint(x: lotusSize.width / 2, y: lotusSize.height / 2)
    @State private var lotusHover = false

    var body: some View {
        let _ = Self.fontReady
        let dark = scheme == .dark
        let wordmarkColor = dark
            ? Color(red: 0xDC / 255, green: 0xEB / 255, blue: 0xE2 / 255)   // #DCEBE2
            : Color(red: 0x26 / 255, green: 0x4D / 255, blue: 0x3D / 255)   // #264D3D
        let taglineColor = dark
            ? Color(red: 0xD6 / 255, green: 0xE8 / 255, blue: 0xDE / 255).opacity(0.54)
            : Color(red: 0x26 / 255, green: 0x4D / 255, blue: 0x3D / 255).opacity(0.62)

        ZStack {
            cardBackdrop(dark: dark)

            VStack(spacing: 0) {
                lotusView(dark: dark)
                    .padding(.bottom, 2)

                Text("Pausa")
                    .font(.custom("Satisfy-Regular", fixedSize: 35))
                    .foregroundStyle(wordmarkColor.opacity(0.92))
                    .padding(.horizontal, 6)
                    // Satisfy has a 17.1 pt descender metric at 35 pt; "Pausa" sits on the baseline.
                    .padding(.top, -2)
                    .padding(.bottom, -10)

                Text(L("about.tagline"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(taglineColor)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    dark
                        ? Color.white.opacity(0.09)
                        : Color(red: 0x2A / 255, green: 0x59 / 255, blue: 0x46 / 255).opacity(0.12),
                    lineWidth: 0.5
                )
        )
    }

    @ViewBuilder
    private func cardBackdrop(dark: Bool) -> some View {
        if dark {
            ZStack {
                Color(red: 0x15 / 255, green: 0x1E / 255, blue: 0x1A / 255)
                RadialGradient(
                    colors: [
                        Color(red: 0x2D / 255, green: 0x46 / 255, blue: 0x3A / 255).opacity(0.42),
                        Color(red: 0x18 / 255, green: 0x22 / 255, blue: 0x1D / 255).opacity(0.95),
                        Color(red: 0x15 / 255, green: 0x1E / 255, blue: 0x1A / 255),
                    ],
                    center: UnitPoint(x: 0.5, y: 0.42),
                    startRadius: 10,
                    endRadius: 230
                )
                RadialGradient(
                    colors: [
                        Color(red: 0xA4 / 255, green: 0xCE / 255, blue: 0xB8 / 255).opacity(0.14),
                        Color.clear,
                    ],
                    center: UnitPoint(x: 0.5, y: 0.34),
                    startRadius: 6,
                    endRadius: 120
                )
            }
        } else {
            ZStack {
                Color(red: 0xE8 / 255, green: 0xF0 / 255, blue: 0xEB / 255)
                RadialGradient(
                    colors: [
                        Color.white.opacity(0.94),
                        Color(red: 0xEF / 255, green: 0xF5 / 255, blue: 0xF1 / 255).opacity(0.86),
                        Color(red: 0xE8 / 255, green: 0xF0 / 255, blue: 0xEB / 255),
                    ],
                    center: UnitPoint(x: 0.5, y: 0.42),
                    startRadius: 8,
                    endRadius: 230
                )
            }
        }
    }

    private func lotusView(dark: Bool) -> some View {
        ZStack {
            if let mono = Self.lotusMonoImage {
                Image(nsImage: mono)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .brightness(dark ? -0.04 : 0)
                    .opacity(dark ? 0.68 : 0.88)
                    .shadow(
                        color: dark
                            ? Color.black.opacity(0.38)
                            : Color(red: 0x18 / 255, green: 0x34 / 255, blue: 0x28 / 255).opacity(0.10),
                        radius: dark ? 8 : 6,
                        y: dark ? 5 : 4
                    )
            }
            if let color = Self.lotusColorImage {
                Image(nsImage: color)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .brightness(dark ? -0.08 : 0)
                    .contrast(dark ? 1.05 : 1.0)
                    .saturation(dark ? 0.92 : 1.0)
                    .opacity(bloomed ? 1 : 0)
                    .mask(
                        RadialRevealMask(center: bloomOrigin, radius: bloomed ? 200 : 0)
                    )
                    .shadow(
                        color: dark
                            ? Color.black.opacity(0.42)
                            : Color(red: 0x18 / 255, green: 0x34 / 255, blue: 0x28 / 255).opacity(0.11),
                        radius: dark ? 9 : 7,
                        y: dark ? 6 : 5
                    )
            }
        }
        .frame(width: Self.lotusSize.width, height: Self.lotusSize.height)
        .scaleEffect(lotusHover ? 1.018 : 1.0)
        .offset(y: lotusHover ? -1.5 : 0)
        .animation(.easeOut(duration: 0.22), value: lotusHover)
        .contentShape(Rectangle())
        .gesture(
            SpatialTapGesture(coordinateSpace: .local)
                .onEnded { value in
                    let x = min(max(value.location.x, 0), Self.lotusSize.width)
                    let y = min(max(value.location.y, 0), Self.lotusSize.height)
                    bloomOrigin = CGPoint(x: x, y: y)
                    withAnimation(.easeOut(duration: 0.62)) {
                        bloomed.toggle()
                    }
                }
        )
        .pointingHandCursor { lotusHover = $0 }
        .accessibilityHidden(true)
    }
}

private struct RadialRevealMask: Shape {
    var center: CGPoint
    var radius: CGFloat
    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let r = max(0, radius)
        p.addEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
        return p
    }
}

/// Quiet icon-only links trailing below the version box: globe (official website) on the left, GitHub beside it.
private struct AboutLinksRow: View {
    var body: some View {
        HStack(spacing: 4) {
            AboutIconLink(url: AboutCard.websiteURL, label: L("about.website")) {
                Image(systemName: "globe")
                    .font(.system(size: 14.5, weight: .regular))
            }
            AboutIconLink(url: AboutCard.githubURL, label: "GitHub") {
                GitHubMarkShape()
                    .frame(width: 14.5, height: 14.5)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.top, 4)
    }
}

private struct AboutIconLink<Icon: View>: View {
    let url: URL
    let label: String
    @ViewBuilder let icon: () -> Icon
    @Environment(\.colorScheme) private var scheme
    @State private var hover = false

    var body: some View {
        let dark = scheme == .dark
        let idleColor = dark ? Color.white.opacity(0.46) : Color.black.opacity(0.42)
        let hoverColor = dark
            ? Color(red: 0x8C / 255, green: 0xC9 / 255, blue: 0xAD / 255)   // #8CC9AD
            : Color(red: 0x2A / 255, green: 0x59 / 255, blue: 0x46 / 255)   // #2A5946
        let hoverFill = dark ? Color.white.opacity(0.09) : Color.black.opacity(0.06)

        Link(destination: url) {
            icon()
                .foregroundStyle(hover ? hoverColor : idleColor)
                .frame(width: 30, height: 30)
                .background(
                    Circle()
                        .fill(hover ? hoverFill : Color.clear)
                )
                .contentShape(Circle())
                .animation(.easeOut(duration: 0.16), value: hover)
        }
        .buttonStyle(.plain)
        .pointingHandCursor { hover = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Official GitHub Octicons 24×24 mark path normalized to any target rect.
private struct GitHubMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let scale = side / 24.0
        let ox = rect.minX + (rect.width - side) / 2.0
        let oy = rect.minY + (rect.height - side) / 2.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * scale, y: oy + y * scale)
        }
        var p = Path()
        p.move(to: pt(12.000, 1.000))
        p.addCurve(to: pt(1.000, 12.000), control1: pt(5.923, 1.000), control2: pt(1.000, 5.923))
        p.addCurve(to: pt(8.521, 22.436), control1: pt(1.000, 16.867), control2: pt(4.149, 20.979))
        p.addCurve(to: pt(9.277, 21.914), control1: pt(9.071, 22.532), control2: pt(9.277, 22.203))
        p.addCurve(to: pt(9.264, 19.865), control1: pt(9.277, 21.652), control2: pt(9.264, 20.786))
        p.addCurve(to: pt(5.565, 18.573), control1: pt(6.500, 20.374), control2: pt(5.785, 19.191))
        p.addCurve(to: pt(4.438, 17.019), control1: pt(5.441, 18.256), control2: pt(4.905, 17.280))
        p.addCurve(to: pt(4.424, 16.290), control1: pt(4.053, 16.812), control2: pt(3.502, 16.304))
        p.addCurve(to: pt(6.115, 17.418), control1: pt(5.290, 16.276), control2: pt(5.909, 17.087))
        p.addCurve(to: pt(9.319, 18.325), control1: pt(7.105, 19.081), control2: pt(8.686, 18.614))
        p.addCurve(to: pt(10.020, 16.854), control1: pt(9.415, 17.610), control2: pt(9.704, 17.129))
        p.addCurve(to: pt(5.015, 11.422), control1: pt(7.572, 16.579), control2: pt(5.015, 15.630))
        p.addCurve(to: pt(6.143, 8.466), control1: pt(5.015, 10.226), control2: pt(5.441, 9.236))
        p.addCurve(to: pt(6.253, 5.551), control1: pt(6.032, 8.191), control2: pt(5.647, 7.064))
        p.addCurve(to: pt(9.277, 6.679), control1: pt(6.253, 5.551), control2: pt(7.174, 5.263))
        p.addCurve(to: pt(12.027, 6.308), control1: pt(10.172, 6.431), control2: pt(11.098, 6.306))
        p.addCurve(to: pt(14.777, 6.679), control1: pt(12.963, 6.308), control2: pt(13.898, 6.431))
        p.addCurve(to: pt(17.802, 5.551), control1: pt(16.881, 5.249), control2: pt(17.802, 5.551))
        p.addCurve(to: pt(17.913, 8.466), control1: pt(18.407, 7.064), control2: pt(18.023, 8.191))
        p.addCurve(to: pt(19.040, 11.422), control1: pt(18.614, 9.236), control2: pt(19.040, 10.213))
        p.addCurve(to: pt(14.021, 16.854), control1: pt(19.040, 15.644), control2: pt(16.469, 16.579))
        p.addCurve(to: pt(14.764, 18.889), control1: pt(14.420, 17.198), control2: pt(14.764, 17.858))
        p.addCurve(to: pt(14.750, 21.914), control1: pt(14.764, 20.360), control2: pt(14.750, 21.543))
        p.addCurve(to: pt(15.506, 22.436), control1: pt(14.750, 22.203), control2: pt(14.956, 22.546))
        p.addCurve(to: pt(23.000, 12.000), control1: pt(19.851, 20.979), control2: pt(23.000, 16.854))
        p.addCurve(to: pt(12.000, 1.000), control1: pt(23.000, 5.923), control2: pt(18.078, 1.000))
        p.closeSubpath()
        return p
    }
}

private struct PointingHandModifier: ViewModifier {
    var onHoverChange: ((Bool) -> Void)?
    @State private var pushedCursor = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                onHoverChange?(hovering)
                if hovering && !pushedCursor {
                    NSCursor.pointingHand.push()
                    pushedCursor = true
                } else if !hovering && pushedCursor {
                    NSCursor.pop()
                    pushedCursor = false
                }
            }
            .onDisappear {
                if pushedCursor {
                    NSCursor.pop()
                    pushedCursor = false
                }
            }
    }
}

private extension View {
    func pointingHandCursor(onHover: ((Bool) -> Void)? = nil) -> some View {
        modifier(PointingHandModifier(onHoverChange: onHover))
    }
}

/// System Settings "Appearance"-style chooser: label, then one tile per icon with its name below
/// (round 3b chooser, restored in round 7c). One click switches; the Dock tile follows at once.
struct IconChooser: View {
    @Binding var selection: IconChoice
    @Environment(\.pausaAccent) private var accent
    var body: some View {
        HStack(alignment: .top) {
            Text(L("appearance.icon"))
            Spacer()
            HStack(spacing: 14) {
                ForEach(IconChoice.allCases) { c in
                    let on = c == selection
                    Button { selection = c } label: {
                        VStack(spacing: 5) {
                            Group {
                                if let img = c.thumbnail() {
                                    // The PNG is an Apple-template icon: 824/1024 tile with transparent margins.
                                    // Scale so the visible tile itself is 64 pt and the ring hugs it.
                                    Image(nsImage: img).resizable().interpolation(.high).antialiased(true)
                                        .frame(width: 64 * 1024 / 824, height: 64 * 1024 / 824)
                                } else {
                                    RoundedRectangle(cornerRadius: 12).fill(.quaternary)
                                }
                            }
                            .frame(width: 64, height: 64)
                            .padding(4)
                            .overlay(RoundedRectangle(cornerRadius: 64 * 185 / 824 + 4)
                                .strokeBorder(on ? accent : .clear, lineWidth: 3))
                            Text(c.title)
                                .font(.callout)
                                .foregroundStyle(on ? .primary : .secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(c.title)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
    }
}

private struct PausaAccentKey: EnvironmentKey { static let defaultValue: Color = Theme.accent }
extension EnvironmentValues {
    /// The theme accent for views that draw their own shapes (selection frames). Set only by pausaTheme.
    var pausaAccent: Color {
        get { self[PausaAccentKey.self] }
        set { self[PausaAccentKey.self] = newValue }
    }
}
extension View {
    /// The ONE place a control colour is set: the selected theme's accent, as tint (switches,
    /// buttons, pickers) and as pausaAccent (custom selection frames).
    func pausaTheme(_ theme: ThemeChoice) -> some View {
        tint(theme.accent).environment(\.pausaAccent, theme.accent)
    }
}

/// Hidden-icon welcome bubble: closes on click.
private final class WelcomePanel: NSPanel {
    override func mouseDown(with event: NSEvent) { close() }
}
