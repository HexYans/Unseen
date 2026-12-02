import AppKit
import Carbon.HIToolbox
import Foundation

/// A global shortcut: Carbon virtual key code + Carbon modifier mask.
struct HotKeyConfiguration: Hashable, Sendable {
    var keyCode: UInt32
    var modifiers: UInt32

    /// Matching actions follow the configured iShot profile. Unseen-only shortcuts
    /// keep their own combinations when those keys are available.
    static let `default` = HotKeyConfiguration(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(cmdKey))
    static let pinLastImage = HotKeyConfiguration(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(cmdKey | shiftKey))
    static let screenshot = option(kVK_ANSI_A)
    static let instantWindow = option(kVK_ANSI_S)
    static let capturePreset = option(kVK_ANSI_D)
    static let delayCapture = option(kVK_ANSI_F)
    static let record = option(kVK_ANSI_Q)
    static let ocr = option(kVK_ANSI_O)
    static let pinClipboard = option(kVK_ANSI_Z)
    static let togglePins = option(kVK_ANSI_C)
    static let openPins = option(kVK_ANSI_X)

    static let scroll = HotKeyConfiguration.unbound
    static let windowCapture = HotKeyConfiguration.unbound
    static let fullScreenCapture = option(kVK_ANSI_W)
    static let instantFullScreen = HotKeyConfiguration.unbound
    static let colorPicker = HotKeyConfiguration.unbound
    static let beautify = HotKeyConfiguration.unbound
    static let cameraOverlay = HotKeyConfiguration.unbound
    static let openSettings = HotKeyConfiguration.unbound
    static let multiWindowCapture = HotKeyConfiguration(
        keyCode: UInt32(kVK_ANSI_M), modifiers: UInt32(controlKey | optionKey | cmdKey)
    )

    private static func option(_ code: Int) -> Self {
        Self(keyCode: UInt32(code), modifiers: UInt32(optionKey))
    }

    static func annotationTool(_ tool: AnnotationTool) -> Self {
        func key(_ code: Int, _ modifiers: Int = 0) -> Self {
            Self(keyCode: UInt32(code), modifiers: UInt32(modifiers))
        }
        return switch tool {
        case .rectangle: key(kVK_ANSI_1)
        case .ellipse: key(kVK_ANSI_2)
        case .line: key(kVK_ANSI_3)
        case .arrow: key(kVK_ANSI_4)
        case .pencil: key(kVK_ANSI_5)
        case .mosaic: key(kVK_ANSI_6)
        case .text: key(kVK_ANSI_7)
        case .note: key(kVK_ANSI_8)
        case .highlighter: key(kVK_ANSI_9)
        case .move: key(kVK_ANSI_1, cmdKey)
        case .counter: key(kVK_ANSI_Minus, cmdKey)
        case .sticker: key(kVK_ANSI_Equal, cmdKey)
        }
    }

    /// Bare number keys are valid only in the annotation editor.
    var isBareDigit: Bool {
        guard modifiers == 0 else { return false }
        switch Int(keyCode) {
        case kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4,
             kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9: return true
        default: return false
        }
    }

    var isAnnotationShortcut: Bool { isBareDigit || KeyCodeFormatter.isUsableGlobalHotKey(modifiers) }

    /// No shortcut. `modifiers == 0` is the wire form: every usable global
    /// hotkey needs at least one of ⌘ / ⌥ / ⌃, so a zero mask can never be a
    /// real binding (key code 0 alone is just the A key).
    static let unbound = HotKeyConfiguration(keyCode: 0, modifiers: 0)

    /// `false` for the grey 「快捷键」 placeholder in the recorder.
    var isBound: Bool { modifiers != 0 }

    var displayString: String {
        KeyCodeFormatter.display(keyCode: keyCode, modifiers: modifiers)
    }
}

/// The shortcuts the app can own. Raw values feed the Carbon hot key id.
enum HotKeyAction: UInt32, CaseIterable {
    case openPanel = 1
    case pinLastImage = 2
    case screenshot = 3
    case ocr = 4
    case scroll = 5
    case record = 6
    case colorPicker = 7
    case beautify = 8
    case instantWindow = 9
    case instantFullScreen = 10
    case windowCapture = 11
    case fullScreenCapture = 12
    case keyDisplay = 13
    case capturePreset = 14
    case delayCapture = 15
    case multiWindowCapture = 16
    case cameraOverlay = 17
    case openSettings = 18
    /// Not a user binding. Bare Escape, registered only while a scrolling
    /// capture has handed the keyboard to the page (see `registerScrollCommands`).
    case scrollEscape = 19
    /// Not a user binding. Return, registered only while a scrolling capture
    /// has handed the keyboard to the page, so the finished long image can be
    /// confirmed without reaching for the viewfinder's 完成 button.
    case scrollReturn = 20
    case scrollSpace = 21
    case scrollOCR = 22
    case scrollEnter = 23
    case pinClipboard = 24
    case togglePins = 25
    case openPins = 26
}

/// Every row that owns a configurable shortcut, in the order the
/// 系统 → 快捷键 page draws it.
///
/// The twelve annotation tools are **overlay-local**: the capture overlay
/// matches their combination inside its own `keyDown`, so they never reach
/// Carbon and can never steal a key from another app. Every other row is a
/// real global hotkey and is registered by `AppDelegate`.
enum HotKeyBindingID: String, CaseIterable, Identifiable, Sendable {
    // 标注工具 — twelve tools, matched by the capture overlay.
    case toolMove
    case toolArrow
    case toolRectangle
    case toolEllipse
    case toolLine
    case toolPencil
    case toolHighlighter
    case toolMosaic
    case toolText
    case toolNote
    case toolCounter
    case toolSticker

    // 截图
    case region
    case window
    case capturePreset
    case fullScreen
    case instantWindow
    case instantFullScreen
    case scroll
    case beautify

    // 工具
    case ocr
    case colorPicker
    case keyDisplay
    case record

    // 应用
    case openPanel
    case pin
    case pinClipboard
    case togglePins
    case openPins
    case delayCapture
    case multiWindow
    case camera
    case openSettings

    var id: String { rawValue }

    /// The annotation tool this row selects, or `nil` for a global action.
    var annotationTool: AnnotationTool? {
        switch self {
        case .toolMove: .move
        case .toolArrow: .arrow
        case .toolRectangle: .rectangle
        case .toolEllipse: .ellipse
        case .toolLine: .line
        case .toolPencil: .pencil
        case .toolHighlighter: .highlighter
        case .toolMosaic: .mosaic
        case .toolText: .text
        case .toolNote: .note
        case .toolCounter: .counter
        case .toolSticker: .sticker
        default: nil
        }
    }

    /// `false` for the overlay-local rows: no Carbon registration at all.
    var isGlobal: Bool { annotationTool == nil }

    var title: String {
        switch self {
        case .toolMove: "移动"
        case .toolArrow: "箭头"
        case .toolRectangle: "矩形"
        case .toolEllipse: "椭圆"
        case .toolLine: "直线"
        case .toolPencil: "铅笔"
        case .toolHighlighter: "高亮"
        case .toolMosaic: "马赛克"
        case .toolText: "文字"
        case .toolNote: "步骤标注"
        case .toolCounter: "序号"
        case .toolSticker: "贴纸"
        case .region: "区域截图"
        case .window: "窗口截图"
        case .fullScreen: "全屏截图"
        case .instantWindow: "即时窗口"
        case .instantFullScreen: "即时全屏"
        case .scroll: "长截图"
        case .beautify: "套壳·美化"
        case .ocr: "OCR"
        case .colorPicker: "取色"
        case .keyDisplay: "按键显示"
        case .record: "录屏"
        case .openPanel: "打开面板"
        case .pin: "钉图"
        case .pinClipboard: "贴剪贴板图片"
        case .togglePins: "显示或隐藏所有钉图"
        case .openPins: "打开钉图库"
        case .capturePreset: "固定大小截图"
        case .delayCapture: "延时截图"
        case .multiWindow: "多窗口截图"
        case .camera: "摄像头画中画"
        case .openSettings: "打开设置"
        }
    }

    var symbol: String {
        switch self {
        case .toolMove: "hand.raised"
        case .toolArrow: "arrow.up.right"
        case .toolRectangle: "rectangle"
        case .toolEllipse: "circle"
        case .toolLine: "line.diagonal"
        case .toolPencil: "scribble"
        case .toolHighlighter: "highlighter"
        case .toolMosaic: "squareshape.split.2x2"
        case .toolText: "text.cursor"
        case .toolNote: "note.text"
        case .toolCounter: "number.circle"
        case .toolSticker: "theatermasks"
        case .region: "rectangle.dashed"
        case .window: "macwindow"
        case .fullScreen: "rectangle.inset.filled"
        case .instantWindow: "macwindow.on.rectangle"
        case .instantFullScreen: "bolt.fill"
        case .scroll: "arrow.up.and.down.text.horizontal"
        case .beautify: "sparkles.rectangle.stack"
        case .ocr: "text.viewfinder"
        case .colorPicker: "eyedropper"
        case .keyDisplay: "keyboard"
        case .record: "record.circle"
        case .openPanel: "doc.on.clipboard"
        case .pin: "pin.fill"
        case .pinClipboard: "clipboard"
        case .togglePins: "eye"
        case .openPins: "photo.stack"
        case .capturePreset: "aspectratio"
        case .delayCapture: "timer"
        case .multiWindow: "rectangle.on.rectangle"
        case .camera: "video"
        case .openSettings: "gearshape"
        }
    }

    var detail: String {
        switch self {
        case .toolMove: "拖动选区 / 标注"
        case .toolArrow: "画箭头"
        case .toolRectangle: "画矩形"
        case .toolEllipse: "画椭圆"
        case .toolLine: "画直线"
        case .toolPencil: "自由绘制"
        case .toolHighlighter: "荧光笔高亮"
        case .toolMosaic: "马赛克遮挡"
        case .toolText: "点击输入文字"
        case .toolNote: "点击添加步骤标注"
        case .toolCounter: "点击放置序号"
        case .toolSticker: "选择表情贴纸"
        case .region: "拖拽框选区域"
        case .window: "悬停高亮，单击确认窗口"
        case .fullScreen: "直接截取鼠标所在屏幕"
        case .instantWindow: "无覆盖层，直接截光标下的窗口"
        case .instantFullScreen: "无覆盖层，直接截整屏"
        case .scroll: "滚动页面自动拼接成长图"
        case .beautify: "框选后调留白、圆角、阴影"
        case .ocr: "框选后直接识别文字"
        case .colorPicker: "放大镜取色并复制"
        case .keyDisplay: "在屏幕上显示按下的组合键"
        case .record: "开始 / 停止整屏录制"
        case .openPanel: "打开剪贴板历史面板"
        case .pin: "不用打开面板，直接钉住最近一张图片"
        case .pinClipboard: "将当前剪贴板中的图片钉到屏幕上"
        case .togglePins: "切换所有钉图的可见状态"
        case .openPins: "查看已保存的钉图"
        case .capturePreset: "按预设的宽 × 高截取"
        case .delayCapture: "倒计时后截取鼠标所在屏幕"
        case .multiWindow: "连续点选多个窗口，合成一张图"
        case .camera: "显示 / 隐藏摄像头画中画"
        case .openSettings: "打开设置窗口"
        }
    }
}

/// The four blocks the 快捷键 page is divided into.
///
/// The order here is the order the page draws, and together the blocks cover
/// `HotKeyBindingID.allCases` exactly once (the self test pins that).
enum HotKeyGroup: String, CaseIterable, Identifiable, Sendable {
    case annotationTools
    case capture
    case tools
    case application

    var id: String { rawValue }

    var title: String {
        switch self {
        case .annotationTools: "标注工具"
        case .capture: "截图"
        case .tools: "工具"
        case .application: "应用"
        }
    }

    var symbol: String {
        switch self {
        case .annotationTools: "pencil.tip"
        case .capture: "camera.viewfinder"
        case .tools: "wrench.and.screwdriver"
        case .application: "app.badge"
        }
    }

    var members: [HotKeyBindingID] {
        switch self {
        case .annotationTools:
            [
                .toolMove, .toolArrow, .toolRectangle, .toolEllipse,
                .toolLine, .toolPencil, .toolHighlighter, .toolMosaic,
                .toolText, .toolNote, .toolCounter, .toolSticker
            ]
        case .capture:
            [
                .region, .window, .capturePreset, .fullScreen,
                .instantWindow, .instantFullScreen, .scroll, .beautify
            ]
        case .tools: [.ocr, .colorPicker, .keyDisplay, .record]
        case .application:
            [.openPanel, .pin, .pinClipboard, .togglePins, .openPins, .delayCapture, .multiWindow, .camera, .openSettings]
        }
    }

    /// The group that owns `id`.
    static func group(of id: HotKeyBindingID) -> HotKeyGroup {
        allCases.first { $0.members.contains(id) } ?? .application
    }
}

/// One row's current binding, as the conflict detector sees it.
struct HotKeyBinding: Identifiable, Equatable {
    let id: String
    let title: String
    let configuration: HotKeyConfiguration
    let isEnabled: Bool

    /// Only an enabled, actually-bound row can collide: an unbound row has no
    /// key to press, and a disabled feature is never registered.
    var isActive: Bool {
        guard isEnabled else { return false }
        return HotKeyBindingID(rawValue: id)?.annotationTool == nil ? configuration.isBound : configuration.isAnnotationShortcut
    }
}

/// Resolves the message shown by an individual shortcut recorder.
enum HotKeyConflicts {
    static func warning(
        for id: HotKeyBindingID,
        among bindings: [HotKeyBinding],
        registrationErrors: [HotKeyConfiguration: String]
    ) -> String? {
        if let duplicate = duplicateLabel(for: id.rawValue, among: bindings) { return duplicate }
        guard id.isGlobal, let binding = bindings.first(where: { $0.id == id.rawValue }),
              binding.isActive else { return nil }
        return registrationErrors[binding.configuration]
    }

    /// The label of the first *other* active row that uses the same combo.
    static func duplicateLabel(for id: String, among bindings: [HotKeyBinding]) -> String? {
        guard let binding = bindings.first(where: { $0.id == id }), binding.isActive else {
            return nil
        }
        guard let other = bindings.first(where: {
            $0.id != id && $0.isActive && $0.configuration == binding.configuration
        }) else { return nil }
        return "与「\(other.title)」重复"
    }

    static func conflictingIDs(in bindings: [HotKeyBinding]) -> Set<String> {
        let active = bindings.filter(\.isActive)
        var result: Set<String> = []
        for binding in active where active.contains(where: {
            $0.id != binding.id && $0.configuration == binding.configuration
        }) {
            result.insert(binding.id)
        }
        return result
    }
}

/// Nonisolated constant so the C event callback can compare against it.
private enum HotKeyIdentity {
    static let signature: OSType = 0x484D4342  // 'HMCB'
}

/// Registers system-wide hotkeys through the Carbon Hot Key API.
///
/// This deliberately avoids `NSEvent.addGlobalMonitorForEvents`, which would
/// require the user to grant Accessibility / Input Monitoring access.
/// `RegisterEventHotKey` needs no permission at all.
@MainActor
final class GlobalHotKeyCenter {
    static let shared = GlobalHotKeyCenter()

    private var references: [HotKeyAction: EventHotKeyRef] = [:]
    private var handlers: [HotKeyAction: () -> Void] = [:]
    private var eventHandlerRef: EventHandlerRef?
    private(set) var lastErrors: [HotKeyAction: String] = [:]

    private init() {}

    /// Register (or replace) the shortcut for one action.
    /// Returns `false` when the combo is already taken by someone else.
    @discardableResult
    func set(
        _ action: HotKeyAction,
        configuration: HotKeyConfiguration?,
        handler: @escaping () -> Void
    ) -> Bool {
        unregister(action)
        installEventHandlerIfNeeded()

        guard let configuration, configuration.isBound else {
            handlers[action] = nil
            lastErrors[action] = nil
            return true
        }

        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            configuration.keyCode,
            configuration.modifiers,
            EventHotKeyID(signature: HotKeyIdentity.signature, id: action.rawValue),
            GetApplicationEventTarget(),
            0,
            &reference
        )

        guard status == noErr, let reference else {
            lastErrors[action] = "无法注册 \(configuration.displayString)（错误码 \(status)），可能已被其他 App 占用。"
            handlers[action] = nil
            return false
        }

        references[action] = reference
        handlers[action] = handler
        lastErrors[action] = nil
        DebugLog.log("registered \(action) hotkey as \(configuration.displayString)")
        return true
    }

    func unregister(_ action: HotKeyAction) {
        if let reference = references.removeValue(forKey: action) {
            UnregisterEventHotKey(reference)
        }
        handlers[action] = nil
    }

    /// Own bare Escape for the lifetime of a scrolling session.
    ///
    /// A running scroll capture is mouse-transparent **and** hands activation
    /// to the page it is sampling, so the overlay never receives `keyDown`:
    /// the page's app owns the keyboard. Carbon hot keys are the app's
    /// existing, permission-free transport, and a zero-modifier binding is
    /// deliberately unavailable to users (`HotKeyConfiguration.isBound`), so
    /// this can only ever be the internal escape hatch for that session.
    ///
    /// Register the same unmodified keys as the in-app editor while the page
    /// owns keyboard focus. End the lease as soon as a panel takes focus.
    func registerScrollCommands(_ handler: @escaping (UInt16) -> Void) -> Set<HotKeyAction> {
        installEventHandlerIfNeeded()
        let bindings: [(HotKeyAction, Int)] = [
            (.scrollEscape, kVK_Escape), (.scrollReturn, kVK_Return),
            (.scrollEnter, kVK_ANSI_KeypadEnter), (.scrollSpace, kVK_Space), (.scrollOCR, kVK_ANSI_O)
        ]
        var registered = Set<HotKeyAction>()
        for (action, key) in bindings {
            unregister(action)
            let id = EventHotKeyID(signature: HotKeyIdentity.signature, id: action.rawValue)
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(key), 0, id, GetApplicationEventTarget(), 0, &reference)
            guard status == noErr, let reference else {
                DebugLog.log("scroll: unable to register key \(key): \(status)")
                continue
            }
            references[action] = reference
            handlers[action] = { handler(UInt16(key)) }
            registered.insert(action)
        }
        return registered
    }

    fileprivate func fire(_ action: HotKeyAction) {
        handlers[action]?()
    }

    /// Test/support hook: invoke a registered handler as if its Carbon hotkey
    /// fired. Used by the `UNSEEN_FIRE_HOTKEY` probe so an automated check can
    /// drive a real code path (e.g. open the panel) without synthesising
    /// keyboard events, which needs Accessibility permission of its own.
    func fireForTesting(_ action: HotKeyAction) -> Bool {
        guard let handler = handlers[action] else { return false }
        handler()
        return true
    }

    private func installEventHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var specification = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ -> OSStatus in
                guard let event else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &identifier
                )
                guard status == noErr,
                      identifier.signature == HotKeyIdentity.signature,
                      let action = HotKeyAction(rawValue: identifier.id) else {
                    return OSStatus(eventNotHandledErr)
                }
                // Carbon delivers hot key events on the main run loop.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { GlobalHotKeyCenter.shared.fire(action) }
                }
                return noErr
            },
            1,
            &specification,
            nil,
            &eventHandlerRef
        )
    }

    // MARK: - Testing hook

    /// Posts the same Carbon event the window server would send, so the handler
    /// chain can be verified without actually pressing keys.
    static func postSyntheticHotKeyForDebugging(_ action: HotKeyAction = .openPanel) {
        var event: EventRef?
        guard CreateEvent(
            nil,
            OSType(kEventClassKeyboard),
            UInt32(kEventHotKeyPressed),
            GetCurrentEventTime(),
            EventAttributes(kEventAttributeNone),
            &event
        ) == noErr, let event else { return }

        var identifier = EventHotKeyID(signature: HotKeyIdentity.signature, id: action.rawValue)
        SetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            MemoryLayout<EventHotKeyID>.size,
            &identifier
        )
        SendEventToEventTarget(event, GetApplicationEventTarget())
        ReleaseEvent(event)
    }
}
