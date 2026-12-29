import AppKit
import Combine
import Foundation

struct VSCodeFolderShortcut: Identifiable, Codable, Equatable {
    let id: UUID
    var path: String

    init(id: UUID = UUID(), path: String) {
        self.id = id
        self.path = path
    }
}

@MainActor
final class AppBootstrapper: ObservableObject {
    @Published var mediaControlsHoverDelay: Double {
        didSet {
            UserDefaults.standard.set(mediaControlsHoverDelay, forKey: Self.mediaControlsHoverDelayKey)
            (liveFeatures["media-controls"] as? MediaControlsFeature)?.hoverDelay = max(0, mediaControlsHoverDelay)
        }
    }

    @Published var cornerNotesOpenAppInstead: Bool {
        didSet {
            UserDefaults.standard.set(cornerNotesOpenAppInstead, forKey: Self.cornerNotesOpenAppInsteadKey)
            applyCornerNotesSettings()
        }
    }

    @Published var cornerNotesAppPath: String {
        didSet {
            UserDefaults.standard.set(cornerNotesAppPath, forKey: Self.cornerNotesAppPathKey)
            applyCornerNotesSettings()
        }
    }

    @Published var dockHoverPopupDelay: Double {
        didSet {
            UserDefaults.standard.set(dockHoverPopupDelay, forKey: Self.dockHoverPopupDelayKey)
            (liveFeatures["dock-window-hover"] as? DockWindowHoverFeature)?.popupDelay = max(0, dockHoverPopupDelay)
        }
    }

    @Published private(set) var availableFeatures: [FeatureDescriptor] = [
        FeatureDescriptor(
            id: "corner-notes",
            title: "Bottom Right Hot Corner",
            summary: "Moving the pointer to the bottom-right corner opens Quick Notes & Tasks or an app of your choice.",
            requiresAccessibilityAccess: false,
            isEnabled: false,
            systemImage: "rectangle.inset.bottomright.filled"
        ),
        FeatureDescriptor(
            id: "system-health",
            title: "System Health",
            summary: "Shows a menu bar health dot for CPU, memory, disk, battery, and swap usage.",
            requiresAccessibilityAccess: false,
            isEnabled: false,
            systemImage: "waveform.path.ecg"
        ),
        FeatureDescriptor(
            id: "media-controls",
            title: "Media Controls",
            summary: "Shows playback controls at the top center of notched and non-notched displays.",
            requiresAccessibilityAccess: false,
            isEnabled: false,
            systemImage: "playpause.fill"
        ),
        FeatureDescriptor(
            id: "pure-paste",
            title: "Pure Paste",
            summary: "Strips fonts, sizes, and colors from anything you copy, keeping line breaks and spacing; bullet points become hyphens. ⌥⌘C, or tapping ⌥ up to 2 seconds before copying, keeps formatting.",
            requiresAccessibilityAccess: false,
            isEnabled: true,
            systemImage: "doc.plaintext"
        ),
        FeatureDescriptor(
            id: "block-music-autolaunch",
            title: "Block Apple Music Auto-Launch",
            summary: "Stops the play/pause key from opening Apple Music when nothing else is playing. Opening Music yourself still works.",
            requiresAccessibilityAccess: false,
            isEnabled: true,
            systemImage: "speaker.slash"
        ),
        FeatureDescriptor(
            id: "dock-quit-button",
            title: "Dock Quit Button",
            summary: "Hovering a running app's Dock icon shows a round × on its corner; click it to quit the app.",
            requiresAccessibilityAccess: true,
            isEnabled: true,
            systemImage: "xmark.circle"
        ),
        FeatureDescriptor(
            id: "stay-awake-lid-closed",
            title: "Stay Awake With Lid Closed",
            summary: "While plugged in, keeps the Mac running with the lid closed so remote sessions stay reachable. Sleep works normally on battery. Asks for your admin password once.",
            requiresAccessibilityAccess: false,
            isEnabled: true,
            systemImage: "laptopcomputer"
        ),
        FeatureDescriptor(
            id: "phone-integration",
            title: "Phone",
            summary: "Pairs with Android phones over the local network for secure Toolkit integration.",
            requiresAccessibilityAccess: false,
            isEnabled: true,
            systemImage: "smartphone"
        ),
        FeatureDescriptor(
            id: "dock-window-hover",
            title: "App Windows",
            summary: "Shows a popup with open window titles when hovering app icons in the Dock.",
            requiresAccessibilityAccess: true,
            isEnabled: true,
            systemImage: "macwindow.on.rectangle"
        ),
        FeatureDescriptor(
            id: "writing-fix",
            title: "Rewritely",
            summary: "Type a trigger at the end of focused text to rewrite it with Apple Intelligence or Codex CLI.",
            requiresAccessibilityAccess: true,
            isEnabled: true,
            systemImage: "wand.and.sparkles"
        ),
        FeatureDescriptor(
            id: "text-expander",
            title: "Text Expander",
            summary: "Type a shortcut followed by a space to instantly expand it to the full text in any app.",
            requiresAccessibilityAccess: true,
            isEnabled: true,
            systemImage: "text.cursor"
        ),
        FeatureDescriptor(
            id: "clipboard-history",
            title: "Clipboard History",
            summary: "Saves every text and image you copy and shows them in a two-pane history window (⌥V).",
            requiresAccessibilityAccess: false,
            isEnabled: true,
            systemImage: "doc.on.clipboard"
        ),
        FeatureDescriptor(
            id: "screen-capture",
            title: "Screen Capture",
            summary: "⌘⇧2 captures a selected area to the clipboard; ⌘⇧3 records an area, a full screen, or an app to video.",
            requiresAccessibilityAccess: false,
            isEnabled: true,
            requiresScreenRecordingAccess: true,
            systemImage: "camera.viewfinder"
        ),
        FeatureDescriptor(
            id: "window-shortcuts",
            title: "Keyboard Shortcuts",
            summary: "Option+Left/Right snaps the focused window to the left/right half; Option+Up maximizes, Option+Down minimizes.",
            requiresAccessibilityAccess: true,
            isEnabled: true,
            systemImage: "command"
        ),
        FeatureDescriptor(
            id: "openlogi",
            title: "OpenLogi",
            summary: "Customize the front, back, middle, and scroll wheel buttons on your mouse.",
            requiresAccessibilityAccess: true,
            isEnabled: false,
            systemImage: "computermouse"
        ),
        FeatureDescriptor(
            id: "github-issues",
            title: "Quick Search Issues",
            summary: "A window that lists Quick Search issues and its latest release, and marks issues with new comments.",
            requiresAccessibilityAccess: false,
            isEnabled: true,
            systemImage: "checklist"
        ),
        FeatureDescriptor(
            id: "miscellaneous",
            title: "Miscellaneous",
            summary: "Small system tweaks and utility behaviors.",
            requiresAccessibilityAccess: false,
            isEnabled: true,
            systemImage: "slider.horizontal.3"
        )
    ]

    @Published var textExpanderEntries: [TextExpanderEntry] {
        didSet {
            let safeEntries = Self.sanitizedEntries(textExpanderEntries)
            if textExpanderEntries != safeEntries {
                textExpanderEntries = safeEntries
                return
            }

            if let encoded = try? JSONEncoder().encode(safeEntries) {
                UserDefaults.standard.set(encoded, forKey: Self.textExpanderEntriesKey)
            }

            (liveFeatures["text-expander"] as? TextExpanderFeature)?.entries = safeEntries
        }
    }

    @Published var writingFixRules: [WritingFixRule] {
        didSet {
            let safeRules = Self.sanitizedRules(writingFixRules)
            if writingFixRules != safeRules {
                writingFixRules = safeRules
                return
            }

            if let encodedRules = try? JSONEncoder().encode(safeRules) {
                UserDefaults.standard.set(encodedRules, forKey: Self.writingFixRulesKey)
            }

            (liveFeatures["writing-fix"] as? WritingFixFeature)?.rules = safeRules
        }
    }

    @Published var writingFixSystemPrompt: String {
        didSet {
            let trimmedPrompt = writingFixSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if writingFixSystemPrompt != trimmedPrompt {
                writingFixSystemPrompt = trimmedPrompt
                return
            }

            UserDefaults.standard.set(trimmedPrompt, forKey: Self.writingFixSystemPromptKey)
            (liveFeatures["writing-fix"] as? WritingFixFeature)?.systemPrompt = trimmedPrompt
        }
    }


    @Published var vscodeFolderShortcuts: [VSCodeFolderShortcut] {
        didSet {
            let safeShortcuts = Self.sanitizedVSCodeFolderShortcuts(vscodeFolderShortcuts)
            if vscodeFolderShortcuts != safeShortcuts {
                vscodeFolderShortcuts = safeShortcuts
                return
            }

            if let encodedShortcuts = try? JSONEncoder().encode(safeShortcuts) {
                UserDefaults.standard.set(encodedShortcuts, forKey: Self.vscodeFolderShortcutsKey)
            }

            (liveFeatures["dock-window-hover"] as? DockWindowHoverFeature)?.vscodeFolderShortcuts = safeShortcuts
        }
    }

    @Published var accessibilityFeaturesMasterEnabled: Bool {
        didSet {
            UserDefaults.standard.set(accessibilityFeaturesMasterEnabled, forKey: Self.accessibilityFeaturesMasterEnabledKey)
            updateFeatureLifecycle()
        }
    }

    @Published var monitorAutoBrightnessEnabled: Bool {
        didSet {
            UserDefaults.standard.set(monitorAutoBrightnessEnabled, forKey: Self.monitorAutoBrightnessEnabledKey)
            (liveFeatures["window-shortcuts"] as? WindowShortcutsFeature)?
                .isMonitorAutoBrightnessEnabled = monitorAutoBrightnessEnabled
        }
    }

    @Published var phoneClipboardSyncEnabled: Bool {
        didSet {
            UserDefaults.standard.set(phoneClipboardSyncEnabled, forKey: Self.phoneClipboardSyncEnabledKey)
            (liveFeatures["phone-integration"] as? PhoneIntegrationFeature)?
                .controller
                .setClipboardSyncEnabled(phoneClipboardSyncEnabled)
        }
    }

    @Published var openLogiButtonActions: [OpenLogiButton: MouseButtonAction] {
        didSet {
            for button in OpenLogiButton.allCases {
                let action = openLogiButtonActions[button] ?? .systemDefault
                UserDefaults.standard.set(action.rawValue, forKey: Self.openLogiButtonActionKey(for: button))
            }
            (liveFeatures["openlogi"] as? OpenLogiFeature)?.buttonActions = openLogiButtonActions
        }
    }

    @Published var openLogiDoubleClickActions: [OpenLogiButton: MouseButtonAction] {
        didSet {
            for button in OpenLogiButton.allCases {
                let action = openLogiDoubleClickActions[button] ?? .systemDefault
                UserDefaults.standard.set(action.rawValue, forKey: Self.openLogiDoubleClickActionKey(for: button))
            }
            (liveFeatures["openlogi"] as? OpenLogiFeature)?.doubleClickActions = openLogiDoubleClickActions
        }
    }

    /// Comma-separated labels; an issue needs one of them to show. Empty shows all.
    @Published var githubIssuesIncludeLabels: String {
        didSet {
            UserDefaults.standard.set(githubIssuesIncludeLabels, forKey: Self.githubIssuesIncludeLabelsKey)
            (liveFeatures["github-issues"] as? GitHubIssuesFeature)?.filter = githubIssuesFilter
        }
    }

    /// Comma-separated labels that hide an issue.
    @Published var githubIssuesExcludeLabels: String {
        didSet {
            UserDefaults.standard.set(githubIssuesExcludeLabels, forKey: Self.githubIssuesExcludeLabelsKey)
            (liveFeatures["github-issues"] as? GitHubIssuesFeature)?.filter = githubIssuesFilter
        }
    }

    /// The Gmail address shown in the issues window's Gmail side. The app password is in the keychain.
    @Published var gmailAddress: String {
        didSet {
            UserDefaults.standard.set(gmailAddress.trimmingCharacters(in: .whitespaces), forKey: GmailModel.addressKey)
            GitHubIssuesWindowController.existing?.gmail.credentialsChanged()
        }
    }

    @Published var gmailMoreSenders: String = "" {
        didSet {
            guard oldValue != gmailMoreSenders else { return }
            UserDefaults.standard.set(gmailMoreSenders, forKey: GmailModel.moreSendersKey)
            GitHubIssuesWindowController.existing?.gmail.moreSendersChanged()
        }
    }

    private var githubIssuesFilter: GitHubIssuesFilter {
        GitHubIssuesFilter(include: githubIssuesIncludeLabels, exclude: githubIssuesExcludeLabels)
    }

    let accessibilityPermissionManager = AccessibilityPermissionManager()
    let screenRecordingPermissionManager = ScreenRecordingPermissionManager()

    private static let textExpanderEntriesKey = "textExpanderEntries"
    private static let mediaControlsHoverDelayKey = "mediaControlsHoverDelay"
    private static let dockHoverPopupDelayKey = "dockHoverPopupDelay"
    private static let cornerNotesOpenAppInsteadKey = "cornerNotesOpenAppInstead"
    private static let cornerNotesAppPathKey = "cornerNotesAppPath"
    private static let defaultMediaControlsHoverDelay = 0.0
    private static let defaultDockHoverPopupDelay = 2.0
    private static let legacyDockHoverPopupDelay = 0.25
    private static let writingFixRulesKey = "writingFixRules"
    private static let writingFixSystemPromptKey = "writingFixSystemPrompt"
    private static let writingFixTriggerKey = "writingFixTrigger"
    private static let vscodeFolderShortcutsKey = "vscodeFolderShortcuts"
    private static let accessibilityFeaturesMasterEnabledKey = "accessibilityFeaturesMasterEnabled"
    private static let phoneClipboardSyncEnabledKey = "phoneClipboardSyncEnabled"
    private static let monitorAutoBrightnessEnabledKey = "monitorAutoBrightnessEnabled"
    private static let githubIssuesIncludeLabelsKey = "githubIssuesIncludeLabels"
    private static let githubIssuesExcludeLabelsKey = "githubIssuesExcludeLabels"
    private static let featureEnabledKeyPrefix = "featureEnabled."
    private static let defaultWritingFixPrompt = GrammarTypoCorrector.defaultPromptTemplate

    private var liveFeatures: [String: AppFeature] = [:]
    private var permissionRefreshTimer: Timer?
    private var cancellables: Set<AnyCancellable> = []

    init() {
        mediaControlsHoverDelay = UserDefaults.standard.object(forKey: Self.mediaControlsHoverDelayKey) as? Double ?? Self.defaultMediaControlsHoverDelay
        cornerNotesOpenAppInstead = UserDefaults.standard.bool(forKey: Self.cornerNotesOpenAppInsteadKey)
        cornerNotesAppPath = UserDefaults.standard.string(forKey: Self.cornerNotesAppPathKey) ?? ""
        let savedDelay = UserDefaults.standard.object(forKey: Self.dockHoverPopupDelayKey) as? Double
        let resolvedDelay: Double
        if let savedDelay, abs(savedDelay - Self.legacyDockHoverPopupDelay) < 0.001 {
            resolvedDelay = Self.defaultDockHoverPopupDelay
        } else {
            resolvedDelay = savedDelay ?? Self.defaultDockHoverPopupDelay
        }
        dockHoverPopupDelay = resolvedDelay
        textExpanderEntries = Self.loadTextExpanderEntries()
        writingFixRules = Self.loadWritingFixRules()
        writingFixSystemPrompt = UserDefaults.standard.string(forKey: Self.writingFixSystemPromptKey)
            ?? ""
        WritingFixAPIKeyStore.deleteLegacyKey()
        vscodeFolderShortcuts = Self.loadVSCodeFolderShortcuts()
        accessibilityFeaturesMasterEnabled = UserDefaults.standard.object(forKey: Self.accessibilityFeaturesMasterEnabledKey) as? Bool ?? true
        phoneClipboardSyncEnabled = UserDefaults.standard.object(forKey: Self.phoneClipboardSyncEnabledKey) as? Bool ?? true
        monitorAutoBrightnessEnabled = UserDefaults.standard.object(forKey: Self.monitorAutoBrightnessEnabledKey) as? Bool ?? true
        openLogiButtonActions = Self.loadOpenLogiActions(key: Self.openLogiButtonActionKey(for:))
        openLogiDoubleClickActions = Self.loadOpenLogiActions(key: Self.openLogiDoubleClickActionKey(for:))
        githubIssuesIncludeLabels = UserDefaults.standard.string(forKey: Self.githubIssuesIncludeLabelsKey) ?? ""
        githubIssuesExcludeLabels = UserDefaults.standard.string(forKey: Self.githubIssuesExcludeLabelsKey) ?? ""
        gmailAddress = UserDefaults.standard.string(forKey: GmailModel.addressKey) ?? ""
        gmailMoreSenders = UserDefaults.standard.string(forKey: GmailModel.moreSendersKey) ?? ""
        restoreFeatureEnabledStates()
        if resolvedDelay != savedDelay {
            UserDefaults.standard.set(resolvedDelay, forKey: Self.dockHoverPopupDelayKey)
        }
        Self.ensureDefaultShortcut(for: writingFixRules)
        accessibilityPermissionManager.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        screenRecordingPermissionManager.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        accessibilityPermissionManager.refreshStatus()
        screenRecordingPermissionManager.refreshStatus()
        updateFeatureLifecycle()
        startPermissionWatchdog()
        promptForAccessibilityOnLaunchIfNeeded()
    }

    /// Asks for Accessibility as soon as the app has launched. The system prompt is dropped if it's
    /// requested before AppKit finishes launching, so wait for that first, then use the same
    /// reset + prompt flow as the "Grant" button (a stale entry from a previous build blocks the prompt).
    private func promptForAccessibilityOnLaunchIfNeeded() {
        guard !accessibilityPermissionManager.isTrusted else { return }

        let request: () -> Void = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let self, !self.accessibilityPermissionManager.isTrusted else { return }
                self.requestAccessibilityAccess()
            }
        }

        if ToolkitAppDelegate.hasFinishedLaunching {
            request()
            return
        }

        var observer: NSObjectProtocol?
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification,
            object: nil,
            queue: .main
        ) { _ in
            if let observer { NotificationCenter.default.removeObserver(observer) }
            request()
        }
    }

    func requestAccessibilityAccess() {
        accessibilityPermissionManager.resetAccessibilityPermission()
        accessibilityPermissionManager.requestAccessIfNeeded()
        updateFeatureLifecycle()
    }

    func requestScreenRecordingAccess() {
        screenRecordingPermissionManager.requestAccess()
        updateFeatureLifecycle()
    }

    func toggleFeature(id: String) {
        guard let index = availableFeatures.firstIndex(where: { $0.id == id }) else { return }
        availableFeatures[index].isEnabled.toggle()
        let isEnabled = availableFeatures[index].isEnabled
        UserDefaults.standard.set(isEnabled, forKey: Self.featureEnabledKey(for: id))
        if isEnabled && canRun(availableFeatures[index]) {
            liveFeatures[id]?.start()
        } else {
            liveFeatures[id]?.stop()
        }
    }

    func setDockWindowHoverSuspended(_ isSuspended: Bool) {
        (liveFeatures["dock-window-hover"] as? DockWindowHoverFeature)?.isSuspended = isSuspended
    }

    func showClipboardHistory() {
        (liveFeatures["clipboard-history"] as? ClipboardHistoryFeature)?.showPanel()
    }

    func showGitHubIssues() {
        (liveFeatures["github-issues"] as? GitHubIssuesFeature)?.showWindow()
    }

    /// `toolkit://open/<feature>` from other apps, such as a launcher.
    func handleOpenRoute(_ route: String) {
        switch route {
        case "github-issues":
            showGitHubIssues()
        default:
            break
        }
    }

    func phoneIntegrationController() -> PhoneBridgeController {
        ensureFeatureExists(PhoneIntegrationFeature())
        return (liveFeatures["phone-integration"] as? PhoneIntegrationFeature)?.controller ?? PhoneBridgeController()
    }

    func handleSharedFiles(_ urls: [URL]) {
        let controller = phoneIntegrationController()
        if liveFeatures["phone-integration"] == nil {
            ensureFeatureExists(PhoneIntegrationFeature())
        }
        controller.start()
        controller.queueFilesForRemoteShare(urls)
    }

    private func startPermissionWatchdog() {
        permissionRefreshTimer?.invalidate()
        permissionRefreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                let accessibilityChanged = self.accessibilityPermissionManager.refreshStatus()
                let screenRecordingChanged = self.screenRecordingPermissionManager.refreshStatus()
                if accessibilityChanged || screenRecordingChanged {
                    self.updateFeatureLifecycle()
                }
            }
        }

        if let permissionRefreshTimer {
            permissionRefreshTimer.tolerance = 0.1
            RunLoop.main.add(permissionRefreshTimer, forMode: .common)
        }
    }

    private func updateFeatureLifecycle() {
        ensureFeatureExists(CornerNotesFeature())
        applyCornerNotesSettings()
        ensureFeatureExists(SystemHealthFeature())
        let mediaControlsFeature = MediaControlsFeature()
        mediaControlsFeature.hoverDelay = max(0, mediaControlsHoverDelay)
        ensureFeatureExists(mediaControlsFeature)
        ensureFeatureExists(PhoneIntegrationFeature())
        ensureFeatureExists(MiscellaneousFeature())
        ensureFeatureExists(PurePasteFeature())
        ensureFeatureExists(BlockMusicAutoLaunchFeature())
        ensureFeatureExists(StayAwakeLidClosedFeature())
        ensureFeatureExists(ClipboardHistoryFeature())
        ensureFeatureExists(ScreenCaptureFeature())
        ensureFeatureExists(GitHubIssuesFeature())

        if accessibilityPermissionManager.isTrusted {
            let feature = DockWindowHoverFeature()
            feature.popupDelay = max(0, dockHoverPopupDelay)
            feature.vscodeFolderShortcuts = vscodeFolderShortcuts
            feature.onVSCodeFolderShortcutsChanged = { [weak self] shortcuts in
                self?.vscodeFolderShortcuts = shortcuts
            }
            feature.onCopyLatestPhoneMedia = { [weak self] in
                self?.phoneIntegrationController().copyLatestMedia()
            }
            feature.onCopyPhoneScreenshot = { [weak self] in
                guard let self else { return }
                PhoneScreenshot.copyToPasteboard(bridge: self.phoneIntegrationController())
            }
            ensureFeatureExists(feature)
            ensureFeatureExists(WritingFixFeature())
            ensureFeatureExists(TextExpanderFeature())
            ensureFeatureExists(OpenLogiFeature { [weak self] in
                (self?.liveFeatures["screen-capture"] as? ScreenCaptureFeature)?.captureSelection()
            } onCopyLatestPhoneMedia: { [weak self] in
                self?.phoneIntegrationController().copyLatestMedia()
            } onCopyPhoneScreenshot: { [weak self] in
                guard let self else { return }
                PhoneScreenshot.copyToPasteboard(bridge: self.phoneIntegrationController())
            })
            let windowShortcutsFeature = WindowShortcutsFeature()
            windowShortcutsFeature.isMonitorAutoBrightnessEnabled = monitorAutoBrightnessEnabled
            ensureFeatureExists(windowShortcutsFeature)
            ensureFeatureExists(DockQuitButtonFeature())
        } else {
            if let feature = liveFeatures.removeValue(forKey: "dock-window-hover") {
                feature.stop()
            }
            if let writingFixFeature = liveFeatures.removeValue(forKey: "writing-fix") {
                writingFixFeature.stop()
            }
            if let textExpanderFeature = liveFeatures.removeValue(forKey: "text-expander") {
                textExpanderFeature.stop()
            }
            if let openLogiFeature = liveFeatures.removeValue(forKey: "openlogi") {
                openLogiFeature.stop()
            }
            if let windowShortcutsFeature = liveFeatures.removeValue(forKey: "window-shortcuts") {
                windowShortcutsFeature.stop()
            }
            if let dockQuitButtonFeature = liveFeatures.removeValue(forKey: "dock-quit-button") {
                dockQuitButtonFeature.stop()
            }
        }

        for descriptor in availableFeatures {
            guard let feature = liveFeatures[descriptor.id] else { continue }
            if descriptor.isEnabled && canRun(descriptor) {
                feature.start()
            } else {
                feature.stop()
            }
        }
    }

    private func canRun(_ descriptor: FeatureDescriptor) -> Bool {
        if descriptor.requiresAccessibilityAccess && !accessibilityFeaturesMasterEnabled {
            return false
        }
        if descriptor.requiresScreenRecordingAccess && !screenRecordingPermissionManager.isGranted {
            return false
        }
        return true
    }

    private func applyCornerNotesSettings() {
        guard let feature = liveFeatures["corner-notes"] as? CornerNotesFeature else { return }
        feature.openAppURL = cornerNotesOpenAppInstead && !cornerNotesAppPath.isEmpty
            ? URL(fileURLWithPath: cornerNotesAppPath)
            : nil
    }

    private func ensureFeatureExists(_ feature: AppFeature) {
        guard liveFeatures[feature.id] == nil else {
            if let dockFeature = liveFeatures[feature.id] as? DockWindowHoverFeature {
                dockFeature.popupDelay = max(0, dockHoverPopupDelay)
                dockFeature.vscodeFolderShortcuts = vscodeFolderShortcuts
                dockFeature.onVSCodeFolderShortcutsChanged = { [weak self] shortcuts in
                    self?.vscodeFolderShortcuts = shortcuts
                }
            }
            if let mediaControlsFeature = liveFeatures[feature.id] as? MediaControlsFeature {
                mediaControlsFeature.hoverDelay = max(0, mediaControlsHoverDelay)
            }
            if let writingFixFeature = liveFeatures[feature.id] as? WritingFixFeature {
                writingFixFeature.rules = writingFixRules
                writingFixFeature.systemPrompt = writingFixSystemPrompt
            }
            if let textExpanderFeature = liveFeatures[feature.id] as? TextExpanderFeature {
                textExpanderFeature.entries = textExpanderEntries
            }
            if let phoneIntegrationFeature = liveFeatures[feature.id] as? PhoneIntegrationFeature {
                phoneIntegrationFeature.controller.setClipboardSyncEnabled(phoneClipboardSyncEnabled)
            }
            if let openLogiFeature = liveFeatures[feature.id] as? OpenLogiFeature {
                openLogiFeature.buttonActions = openLogiButtonActions
                openLogiFeature.doubleClickActions = openLogiDoubleClickActions
            }
            if let gitHubIssuesFeature = liveFeatures[feature.id] as? GitHubIssuesFeature {
                gitHubIssuesFeature.filter = githubIssuesFilter
            }
            return
        }

        if let dockFeature = feature as? DockWindowHoverFeature {
            dockFeature.popupDelay = max(0, dockHoverPopupDelay)
            dockFeature.vscodeFolderShortcuts = vscodeFolderShortcuts
            dockFeature.onVSCodeFolderShortcutsChanged = { [weak self] shortcuts in
                self?.vscodeFolderShortcuts = shortcuts
            }
        }
        if let mediaControlsFeature = feature as? MediaControlsFeature {
            mediaControlsFeature.hoverDelay = max(0, mediaControlsHoverDelay)
        }
        if let writingFixFeature = feature as? WritingFixFeature {
            writingFixFeature.rules = writingFixRules
            writingFixFeature.systemPrompt = writingFixSystemPrompt
        }
        if let textExpanderFeature = feature as? TextExpanderFeature {
            textExpanderFeature.entries = textExpanderEntries
        }
        if let phoneIntegrationFeature = feature as? PhoneIntegrationFeature {
            phoneIntegrationFeature.controller.setClipboardSyncEnabled(phoneClipboardSyncEnabled)
        }
        if let openLogiFeature = feature as? OpenLogiFeature {
            openLogiFeature.buttonActions = openLogiButtonActions
            openLogiFeature.doubleClickActions = openLogiDoubleClickActions
        }
        if let gitHubIssuesFeature = feature as? GitHubIssuesFeature {
            gitHubIssuesFeature.filter = githubIssuesFilter
        }
        liveFeatures[feature.id] = feature
    }

    private func restoreFeatureEnabledStates() {
        for index in availableFeatures.indices {
            let key = Self.featureEnabledKey(for: availableFeatures[index].id)
            if let isEnabled = UserDefaults.standard.object(forKey: key) as? Bool {
                availableFeatures[index].isEnabled = isEnabled
            }
        }
    }

    private static func openLogiButtonActionKey(for button: OpenLogiButton) -> String {
        switch button {
        case .front: return "openLogiForwardButtonAction"
        case .back: return "openLogiBackButtonAction"
        // Keys predate the naming swap; kept so existing settings carry over.
        case .scrollWheel: return "openLogiMiddleButtonAction"
        case .middle: return "openLogiScrollWheelButtonAction"
        }
    }

    private static func openLogiDoubleClickActionKey(for button: OpenLogiButton) -> String {
        "openLogiDoubleClickAction.\(button.rawValue)"
    }

    private static func loadOpenLogiActions(
        key: (OpenLogiButton) -> String
    ) -> [OpenLogiButton: MouseButtonAction] {
        var actions: [OpenLogiButton: MouseButtonAction] = [:]
        for button in OpenLogiButton.allCases {
            actions[button] = UserDefaults.standard.string(forKey: key(button))
                .flatMap(MouseButtonAction.init(rawValue:)) ?? .systemDefault
        }
        return actions
    }

    private static func featureEnabledKey(for id: String) -> String {
        featureEnabledKeyPrefix + id
    }

    private static func loadTextExpanderEntries() -> [TextExpanderEntry] {
        if let data = UserDefaults.standard.data(forKey: textExpanderEntriesKey),
           let decoded = try? JSONDecoder().decode([TextExpanderEntry].self, from: data) {
            return sanitizedEntries(decoded)
        }
        return []
    }

    private static func sanitizedEntries(_ entries: [TextExpanderEntry]) -> [TextExpanderEntry] {
        var seen: Set<String> = []
        return entries.compactMap { entry in
            let shortcut = entry.shortcut.trimmingCharacters(in: .whitespacesAndNewlines)
            let expansion = entry.expansion.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !shortcut.isEmpty, !expansion.isEmpty else { return nil }
            guard !seen.contains(shortcut) else { return nil }
            seen.insert(shortcut)
            return TextExpanderEntry(id: entry.id, shortcut: shortcut, expansion: expansion)
        }
    }

    private static func ensureDefaultShortcut(for rules: [WritingFixRule]) {
        guard let firstRule = rules.first,
              KeyboardShortcuts.getShortcut(for: firstRule.shortcutName) == nil
        else { return }
        KeyboardShortcuts.setShortcut(.init(.g, modifiers: [.command, .shift]), for: firstRule.shortcutName)
    }

    private static func loadWritingFixRules() -> [WritingFixRule] {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: writingFixRulesKey),
           let decodedRules = try? JSONDecoder().decode([WritingFixRule].self, from: data) {
            return sanitizedRules(decodedRules)
        }

        guard let savedTrigger = defaults.string(forKey: writingFixTriggerKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !savedTrigger.isEmpty else {
            return []
        }

        return sanitizedRules([
            WritingFixRule(trigger: savedTrigger, prompt: defaultWritingFixPrompt)
        ])
    }

    private static func loadVSCodeFolderShortcuts() -> [VSCodeFolderShortcut] {
        guard let data = UserDefaults.standard.data(forKey: vscodeFolderShortcutsKey),
              let decoded = try? JSONDecoder().decode([VSCodeFolderShortcut].self, from: data) else {
            return []
        }
        return sanitizedVSCodeFolderShortcuts(decoded)
    }

    private static func sanitizedVSCodeFolderShortcuts(
        _ shortcuts: [VSCodeFolderShortcut]
    ) -> [VSCodeFolderShortcut] {
        var seenPaths: Set<String> = []
        return shortcuts.compactMap { shortcut in
            let trimmedPath = shortcut.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPath.isEmpty else { return nil }

            let expandedPath = (trimmedPath as NSString).expandingTildeInPath
            let standardizedPath = URL(fileURLWithPath: expandedPath).standardizedFileURL.path
            guard !standardizedPath.isEmpty else { return nil }
            guard !seenPaths.contains(standardizedPath) else { return nil }
            seenPaths.insert(standardizedPath)
            return VSCodeFolderShortcut(id: shortcut.id, path: standardizedPath)
        }
    }

    private static func sanitizedRules(_ rules: [WritingFixRule]) -> [WritingFixRule] {
        var deduplicatedRules: [WritingFixRule] = []
        var seenTriggers: Set<String> = []

        for rule in rules {
            let trigger = rule.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = rule.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasShortcut = KeyboardShortcuts.getShortcut(for: rule.shortcutName) != nil
            guard !trigger.isEmpty || hasShortcut, !prompt.isEmpty else { continue }

            if !trigger.isEmpty {
                guard !seenTriggers.contains(trigger) else { continue }
                seenTriggers.insert(trigger)
            }
            deduplicatedRules.append(
                WritingFixRule(
                    id: rule.id,
                    trigger: trigger,
                    prompt: prompt,
                    provider: rule.provider
                )
            )
        }

        return deduplicatedRules
    }
}
