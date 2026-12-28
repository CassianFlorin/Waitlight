import AppKit
import GhosttyKit

/// An NSView backed by one libghostty surface (one pty + renderer).
///
/// libghostty attaches its own CAMetalLayer to this view and renders on its
/// own thread; this class only forwards input, size, focus and IME state.
/// Key and IME handling is adapted from Ghostty's SurfaceView_AppKit.swift (MIT).
final class TerminalSurfaceView: NSView {
    private(set) var surface: ghostty_surface_t?

    /// Everything libghostty reports for this surface. Always on the main thread.
    var onEvent: ((TerminalEvent) -> Void)?

    /// Last directory reported by shell integration (OSC 7).
    private(set) var currentDirectory: String?

    /// Exported to the shell as WAITLIGHT_PANE, so agent hooks can say which
    /// pane they belong to.
    let paneID = UUID().uuidString

    /// Set for a pane whose shell is ssh'd into a server: copies a local file
    /// there and returns its path on the server, or why it couldn't.
    var uploadToServer: ((URL) async -> Result<String, SSH.ProbeError>)?
    /// Gate for `uploadToServer` (false once SSH exits back to a local shell).
    var canUploadToServer: () -> Bool = { true }

    /// Command waiting to be typed once the shell's prompt is up.
    ///
    /// Writing it via ghostty's `initial_input` races the shell's startup: the
    /// text lands while the tty is still in cooked mode, so the kernel echoes
    /// it once and the line editor draws it again. Instead we wait for the
    /// first OSC 7 (shell integration reports the cwd from precmd, i.e. the
    /// prompt is about to be drawn), give the line editor a moment, then type.
    private var pendingInput: String?

    private var markedText = NSMutableAttributedString()
    /// Non-nil only while inside keyDown; collects text committed by the IME.
    private var keyTextAccumulator: [String]?
    private var trackingArea: NSTrackingArea?
    private var contentSize: CGSize = .zero

    static func from(userdata: UnsafeMutableRawPointer?) -> TerminalSurfaceView? {
        guard let userdata else { return nil }
        return Unmanaged<TerminalSurfaceView>.fromOpaque(userdata).takeUnretainedValue()
    }

    /// - Parameters:
    ///   - workingDirectory: where the shell starts.
    ///   - initialInput: typed into the shell once it is up (e.g. "claude\n").
    ///     We start the user's login shell and *type* the agent command rather
    ///     than exec'ing the agent directly, so that when the agent exits you
    ///     land back in a normal shell with shell integration intact.
    init(workingDirectory: String?, initialInput: String?, env: [String: String] = [:]) {
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        currentDirectory = workingDirectory
        createSurface(workingDirectory: workingDirectory, env: env,
                      fontSize: nil, context: GHOSTTY_SURFACE_CONTEXT_WINDOW)
        commonInit()
        queueInitialInput(initialInput)
    }

    /// A new split next to `source`: same cwd and font size (incl. zoom level).
    /// `initialInput` is typed once the shell is up, as in the other initializer.
    init(splittingFrom source: TerminalSurfaceView, initialInput: String? = nil) {
        super.init(frame: source.bounds)
        var dir = source.currentDirectory
        var fontSize: Float?
        if let s = source.surface {
            let inherited = ghostty_surface_inherited_config(s, GHOSTTY_SURFACE_CONTEXT_SPLIT)
            if let wd = inherited.working_directory { dir = String(cString: wd) }
            if inherited.font_size > 0 { fontSize = inherited.font_size }
        }
        currentDirectory = dir
        createSurface(workingDirectory: dir, env: [:],
                      fontSize: fontSize, context: GHOSTTY_SURFACE_CONTEXT_SPLIT)
        commonInit()
        queueInitialInput(initialInput)
    }

    private func queueInitialInput(_ input: String?) {
        guard let input, !input.isEmpty else { return }
        pendingInput = input
        // Shells without shell integration never send OSC 7; don't wait forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.flushPendingInput() }
    }

    private func commonInit() {
        registerForDraggedTypes([.fileURL, .png, .tiff, .string])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    deinit {
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        if let surface { ghostty_surface_free(surface) }
    }

    private func createSurface(workingDirectory: String?, env: [String: String],
                               fontSize: Float?, context: ghostty_surface_context_e) {
        guard let app = GhosttyRuntime.shared.app else { return }

        var cfg = ghostty_surface_config_new()
        cfg.platform_tag = GHOSTTY_PLATFORM_MACOS
        cfg.platform = ghostty_platform_u(macos: ghostty_platform_macos_s(
            nsview: Unmanaged.passUnretained(self).toOpaque()))
        cfg.userdata = Unmanaged.passUnretained(self).toOpaque()
        cfg.scale_factor = Double(NSScreen.main?.backingScaleFactor ?? 2)
        cfg.context = context
        if let fontSize { cfg.font_size = fontSize }

        // C strings must outlive ghostty_surface_new; free them right after.
        var owned: [UnsafeMutablePointer<CChar>] = []
        func c(_ s: String) -> UnsafeMutablePointer<CChar> {
            let p = strdup(s)!
            owned.append(p)
            return p
        }
        defer { owned.forEach { free($0) } }

        if let workingDirectory { cfg.working_directory = UnsafePointer(c(workingDirectory)) }

        var fullEnv = env
        fullEnv[AgentHook.paneEnv] = paneID
        fullEnv["WAITLIGHT"] = "1"
        // The app was called AgentDeck before; shell configs may still check this.
        fullEnv["AGENTDECK"] = "1"
        var envVars = fullEnv.map { ghostty_env_var_s(key: UnsafePointer(c($0.key)), value: UnsafePointer(c($0.value))) }
        envVars.withUnsafeMutableBufferPointer { buf in
            cfg.env_vars = buf.baseAddress
            cfg.env_var_count = buf.count
            surface = ghostty_surface_new(app, &cfg)
        }
        if surface == nil { NSLog("Waitlight: ghostty_surface_new failed") }
    }

    // MARK: - Lifecycle / layout

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let surface {
            ghostty_surface_set_focus(surface, window?.isKeyWindow ?? false)
            onEvent?(.focused)
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok, let surface { ghostty_surface_set_focus(surface, false) }
        return ok
    }

    /// Watches this view's window for occlusion, display changes, and key status.
    private var windowObservers: [NSObjectProtocol] = []

    /// Tell the renderer whether anyone can see it. Hidden, it stops drawing
    /// and gives back its GPU buffers (most of a surface's memory); they are
    /// rebuilt on the next frame once it shows again.
    private func syncOcclusion() {
        guard let surface else { return }
        ghostty_surface_set_occlusion(surface, window?.occlusionState.contains(.visible) ?? false)
    }

    private func syncDisplayID() {
        guard let surface, let window,
              let id = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return }
        ghostty_surface_set_display_id(surface, id.uint32Value)
    }

    private func syncWindowFocus() {
        guard let surface else { return }
        ghostty_surface_set_focus(surface, (window?.isKeyWindow ?? false) && window?.firstResponder === self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers.removeAll()
        if let window {
            let nc = NotificationCenter.default
            windowObservers.append(nc.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in self?.syncOcclusion() })
            windowObservers.append(nc.addObserver(
                forName: NSWindow.didChangeScreenNotification, object: window, queue: .main
            ) { [weak self] _ in self?.syncDisplayID() })
            windowObservers.append(nc.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
            ) { [weak self] _ in self?.syncWindowFocus() })
            windowObservers.append(nc.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in self?.syncWindowFocus() })
        }
        // Not in a window: another session is selected, so let the renderer idle.
        syncOcclusion()
        guard surface != nil else { return }
        if let window {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contentsScale = window.backingScaleFactor
            CATransaction.commit()
            syncDisplayID()
            updateScale()
            sizeDidChange(frame.size)
            syncWindowFocus()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        sizeDidChange(newSize)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let window {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contentsScale = window.backingScaleFactor
            CATransaction.commit()
        }
        syncDisplayID()
        updateScale()
        sizeDidChange(contentSize)
    }

    private func updateScale() {
        guard window != nil, let surface, frame.width > 0, frame.height > 0 else { return }
        let fb = convertToBacking(frame)
        ghostty_surface_set_content_scale(surface, fb.width / frame.width, fb.height / frame.height)
    }

    private func sizeDidChange(_ size: CGSize) {
        contentSize = size
        guard window != nil, let surface, size.width > 0, size.height > 0 else { return }
        let px = convertToBacking(size)
        let w = UInt32(px.width.rounded())
        let h = UInt32(px.height.rounded())
        guard w > 0, h > 0 else { return }
        ghostty_surface_set_size(surface, w, h)
    }

    private var cellSize: CGSize {
        guard let surface else { return CGSize(width: 8, height: 16) }
        let s = ghostty_surface_size(surface)
        let scale = window?.backingScaleFactor ?? 2
        return CGSize(width: CGFloat(s.cell_width_px) / scale, height: CGFloat(s.cell_height_px) / scale)
    }

    // MARK: - Mouse

    override func updateTrackingAreas() {
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .inVisibleRect, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
        super.updateTrackingAreas()
    }

    func setMouseShape(_ shape: ghostty_action_mouse_shape_e) {
        guard let window, !isHiddenOrHasHiddenAncestor else { return }
        let loc = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(loc) else { return }
        let cursor: NSCursor
        switch shape {
        case GHOSTTY_MOUSE_SHAPE_POINTER: cursor = .pointingHand
        case GHOSTTY_MOUSE_SHAPE_TEXT: cursor = .iBeam
        case GHOSTTY_MOUSE_SHAPE_CROSSHAIR: cursor = .crosshair
        case GHOSTTY_MOUSE_SHAPE_GRAB: cursor = .openHand
        case GHOSTTY_MOUSE_SHAPE_GRABBING: cursor = .closedHand
        case GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED, GHOSTTY_MOUSE_SHAPE_NO_DROP: cursor = .operationNotAllowed
        case GHOSTTY_MOUSE_SHAPE_EW_RESIZE, GHOSTTY_MOUSE_SHAPE_COL_RESIZE: cursor = .resizeLeftRight
        case GHOSTTY_MOUSE_SHAPE_NS_RESIZE, GHOSTTY_MOUSE_SHAPE_ROW_RESIZE: cursor = .resizeUpDown
        default: cursor = .arrow
        }
        cursor.set()
    }

    private func sendMousePos(_ event: NSEvent) {
        guard let surface else { return }
        let p = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(surface, p.x, frame.height - p.y, Self.mods(event.modifierFlags))
    }

    private func mouseButton(_ event: NSEvent, _ state: ghostty_input_mouse_state_e, _ button: ghostty_input_mouse_button_e) {
        guard let surface else { return }
        sendMousePos(event)
        _ = ghostty_surface_mouse_button(surface, state, button, Self.mods(event.modifierFlags))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        mouseButton(event, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT)
    }
    override func mouseUp(with event: NSEvent) {
        mouseButton(event, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT)
        if let surface { ghostty_surface_mouse_pressure(surface, 0, 0) }
    }
    override func rightMouseDown(with event: NSEvent) { mouseButton(event, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT) }
    override func rightMouseUp(with event: NSEvent) { mouseButton(event, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_RIGHT) }
    override func otherMouseDown(with event: NSEvent) { mouseButton(event, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_MIDDLE) }
    override func otherMouseUp(with event: NSEvent) { mouseButton(event, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_MIDDLE) }
    override func mouseMoved(with event: NSEvent) { sendMousePos(event) }
    override func mouseDragged(with event: NSEvent) { sendMousePos(event) }
    override func rightMouseDragged(with event: NSEvent) { sendMousePos(event) }
    override func otherMouseDragged(with event: NSEvent) { sendMousePos(event) }
    override func mouseExited(with event: NSEvent) {
        // Tell Ghostty the cursor left so hover links reset.
        guard let surface else { return }
        ghostty_surface_mouse_pos(surface, -1, -1, Self.mods(event.modifierFlags))
    }

    override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        var x = event.scrollingDeltaX
        var y = event.scrollingDeltaY
        let precise = event.hasPreciseScrollingDeltas
        if precise { x *= 2; y *= 2 }

        // Packed struct, see src/input/mouse.zig: bit 0 precision, bits 1-3 momentum.
        let momentum: Int32
        switch event.momentumPhase {
        case .began: momentum = 1
        case .stationary: momentum = 2
        case .changed: momentum = 3
        case .ended: momentum = 4
        case .cancelled: momentum = 5
        case .mayBegin: momentum = 6
        default: momentum = 0
        }
        let mods: ghostty_input_scroll_mods_t = (precise ? 1 : 0) | (momentum << 1)
        ghostty_surface_mouse_scroll(surface, x, y, mods)
    }

    override func pressureChange(with event: NSEvent) {
        guard let surface else { return }
        ghostty_surface_mouse_pressure(surface, UInt32(event.stage), Double(event.pressure))
    }

    // MARK: - Keyboard

    static func mods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var m = GHOSTTY_MODS_NONE.rawValue
        if flags.contains(.shift) { m |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { m |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option) { m |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { m |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { m |= GHOSTTY_MODS_CAPS.rawValue }
        let raw = flags.rawValue
        if raw & UInt(NX_DEVICERSHIFTKEYMASK) != 0 { m |= GHOSTTY_MODS_SHIFT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCTLKEYMASK) != 0 { m |= GHOSTTY_MODS_CTRL_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERALTKEYMASK) != 0 { m |= GHOSTTY_MODS_ALT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCMDKEYMASK) != 0 { m |= GHOSTTY_MODS_SUPER_RIGHT.rawValue }
        return ghostty_input_mods_e(m)
    }

    private static func flags(_ mods: ghostty_input_mods_e) -> NSEvent.ModifierFlags {
        var f = NSEvent.ModifierFlags()
        if mods.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0 { f.insert(.shift) }
        if mods.rawValue & GHOSTTY_MODS_CTRL.rawValue != 0 { f.insert(.control) }
        if mods.rawValue & GHOSTTY_MODS_ALT.rawValue != 0 { f.insert(.option) }
        if mods.rawValue & GHOSTTY_MODS_SUPER.rawValue != 0 { f.insert(.command) }
        return f
    }

    private func keyEvent(_ event: NSEvent, _ action: ghostty_input_action_e,
                          translationMods: NSEvent.ModifierFlags? = nil) -> ghostty_input_key_s {
        var k = ghostty_input_key_s()
        k.action = action
        k.keycode = UInt32(event.keyCode)
        k.text = nil
        k.composing = false
        k.mods = Self.mods(event.modifierFlags)
        // Heuristic from Ghostty: ctrl and cmd never contribute to text translation.
        k.consumed_mods = Self.mods((translationMods ?? event.modifierFlags).subtracting([.control, .command]))
        k.unshifted_codepoint = 0
        if event.type == .keyDown || event.type == .keyUp,
           let chars = event.characters(byApplyingModifiers: []),
           let cp = chars.unicodeScalars.first {
            k.unshifted_codepoint = cp.value
        }
        return k
    }

    /// Text for a key event, minus control chars / function-key PUA codepoints
    /// (libghostty encodes those itself).
    private static func ghosttyCharacters(_ event: NSEvent) -> String? {
        guard let chars = event.characters else { return nil }
        if chars.count == 1, let s = chars.unicodeScalars.first {
            if s.value < 0x20 { return event.characters(byApplyingModifiers: event.modifierFlags.subtracting(.control)) }
            if s.value >= 0xF700 && s.value <= 0xF8FF { return nil }
        }
        return chars
    }

    @discardableResult
    private func keyAction(_ action: ghostty_input_action_e, event: NSEvent,
                           translationEvent: NSEvent? = nil, text: String? = nil,
                           composing: Bool = false) -> Bool {
        guard let surface else { return false }
        var k = keyEvent(event, action, translationMods: translationEvent?.modifierFlags)
        k.composing = composing
        if let text, !text.isEmpty, let first = text.utf8.first, first >= 0x20 {
            return text.withCString { ptr in
                k.text = ptr
                return ghostty_surface_key(surface, k)
            }
        }
        return ghostty_surface_key(surface, k)
    }

    /// Text committed by an IME, sent as a key event (never as a paste).
    @discardableResult
    private func committedText(_ text: String) -> Bool {
        guard let surface else { return false }
        var k = ghostty_input_key_s()
        k.action = GHOSTTY_ACTION_PRESS
        k.mods = GHOSTTY_MODS_NONE
        k.consumed_mods = GHOSTTY_MODS_NONE
        return text.withCString { ptr in
            k.text = ptr
            return ghostty_surface_key(surface, k)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let surface else {
            interpretKeyEvents([event])
            return
        }

        // Respect option-as-alt etc. from the user's Ghostty config.
        let translated = Self.flags(ghostty_surface_key_translation_mods(surface, Self.mods(event.modifierFlags)))
        var translationMods = event.modifierFlags
        for f in [NSEvent.ModifierFlags.shift, .control, .option, .command] {
            if translated.contains(f) { translationMods.insert(f) } else { translationMods.remove(f) }
        }
        // Must reuse the original event when unchanged, or Korean IME breaks.
        let translationEvent: NSEvent
        if translationMods == event.modifierFlags {
            translationEvent = event
        } else {
            translationEvent = NSEvent.keyEvent(
                with: event.type, location: event.locationInWindow, modifierFlags: translationMods,
                timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
                characters: event.characters(byApplyingModifiers: translationMods) ?? "",
                charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                isARepeat: event.isARepeat, keyCode: event.keyCode) ?? event
        }

        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        let hadMarkedText = markedText.length > 0

        keyTextAccumulator = []
        defer { keyTextAccumulator = nil }
        interpretKeyEvents([translationEvent])

        syncPreedit(clearIfNeeded: hadMarkedText)
        let composing = markedText.length > 0 || hadMarkedText

        if let list = keyTextAccumulator, !list.isEmpty {
            // IME committed text (e.g. pinyin candidate chosen).
            for text in list {
                if hadMarkedText {
                    committedText(text)
                } else {
                    keyAction(action, event: event, translationEvent: translationEvent, text: text)
                }
            }
        } else {
            // While composing, keys belong to the IME, not the terminal.
            if composing { return }
            keyAction(action, event: event, translationEvent: translationEvent,
                      text: Self.ghosttyCharacters(translationEvent), composing: composing)
            // Plain Return (not Shift-Return newlines, not an IME commit):
            // the user just submitted something, e.g. a prompt to an agent.
            if (event.keyCode == 36 || event.keyCode == 76), !event.isARepeat,
               event.modifierFlags.isDisjoint(with: [.shift, .option, .command, .control]) {
                onEvent?(.userSubmitted)
            }
        }
    }

    override func keyUp(with event: NSEvent) {
        keyAction(GHOSTTY_ACTION_RELEASE, event: event)
    }

    override func flagsChanged(with event: NSEvent) {
        if hasMarkedText() { return }
        let raw = event.modifierFlags.rawValue
        let pressed: Bool
        switch event.keyCode {
        case 0x39: pressed = event.modifierFlags.contains(.capsLock)
        case 0x38: pressed = raw & UInt(NX_DEVICELSHIFTKEYMASK) != 0
        case 0x3C: pressed = raw & UInt(NX_DEVICERSHIFTKEYMASK) != 0
        case 0x3B: pressed = raw & UInt(NX_DEVICELCTLKEYMASK) != 0
        case 0x3E: pressed = raw & UInt(NX_DEVICERCTLKEYMASK) != 0
        case 0x3A: pressed = raw & UInt(NX_DEVICELALTKEYMASK) != 0
        case 0x3D: pressed = raw & UInt(NX_DEVICERALTKEYMASK) != 0
        case 0x37: pressed = raw & UInt(NX_DEVICELCMDKEYMASK) != 0
        case 0x36: pressed = raw & UInt(NX_DEVICERCMDKEYMASK) != 0
        default: return
        }
        keyAction(pressed ? GHOSTTY_ACTION_PRESS : GHOSTTY_ACTION_RELEASE, event: event)
    }

    /// AppKit offers cmd/ctrl combos here before keyDown. If the combo is a
    /// Ghostty keybinding (cmd+c, cmd+v, cmd+t, ...) we take it; otherwise it
    /// falls through to the menu bar.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, let surface, window?.firstResponder === self, !hasMarkedText() else { return false }

        var k = keyEvent(event, GHOSTTY_ACTION_PRESS)
        var flags = ghostty_binding_flags_e(0)
        let isBinding = (event.characters ?? "").withCString { ptr -> Bool in
            k.text = ptr
            return ghostty_surface_key_is_binding(surface, k, &flags)
        }
        if isBinding {
            keyDown(with: event)
            return true
        }

        // ctrl+<key> (without cmd) should reach the terminal, e.g. ctrl+/ ctrl+enter.
        if event.modifierFlags.contains(.control) && !event.modifierFlags.contains(.command) {
            keyDown(with: event)
            return true
        }
        return false
    }

    override func doCommand(by selector: Selector) {
        // Swallow so unhandled selectors don't NSBeep.
    }

    private func syncPreedit(clearIfNeeded: Bool = true) {
        guard let surface else { return }
        if markedText.length > 0 {
            let s = markedText.string
            s.withCString { ptr in ghostty_surface_preedit(surface, ptr, UInt(s.utf8.count)) }
        } else if clearIfNeeded {
            ghostty_surface_preedit(surface, nil, 0)
        }
    }
}

// MARK: - Commands, events, drag & drop

extension TerminalSurfaceView {
    /// Run a Ghostty keybinding action by name, e.g. "new_split:right",
    /// "search:foo", "scroll_to_top". See `ghostty +list-actions`.
    @discardableResult
    func performBindingAction(_ action: String) -> Bool {
        guard let surface else { return false }
        return action.withCString { ptr in
            ghostty_surface_binding_action(surface, ptr, UInt(action.utf8.count))
        }
    }

    /// Called by the runtime; keeps local state in sync, then forwards.
    func deliver(_ event: TerminalEvent) {
        if case .pwd(let pwd) = event {
            if let url = URL(string: pwd), url.isFileURL { currentDirectory = url.path } else { currentDirectory = pwd }
            if pendingInput != nil {
                // precmd just ran; let zle/readline switch the tty to raw mode first.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.flushPendingInput() }
            }
        }
        onEvent?(event)
    }

    /// The text currently visible in the viewport (for tests and future features
    /// like "send this output to an agent").
    func visibleText() -> String {
        guard let surface else { return "" }
        var text = ghostty_text_s()
        let sel = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false)
        guard ghostty_surface_read_text(surface, sel, &text) else { return "" }
        defer { ghostty_surface_free_text(surface, &text) }
        return String(cString: text.text)
    }

    private func flushPendingInput() {
        guard let text = pendingInput else { return }
        pendingInput = nil
        // "\n" at the end of initial input means "press Return".
        typeText(text.hasSuffix("\n") ? String(text.dropLast()) + "\r" : text)
    }

    /// Send `files` to the server, then paste their paths there.
    func pasteOnServer(_ files: [URL]) {
        guard let upload = uploadToServer, canUploadToServer() else { return }
        let cacheDir = AppPaths.cache.appendingPathComponent("pastes", isDirectory: true).standardizedFileURL.path + "/"
        let tempFiles = files.filter { $0.standardizedFileURL.path.hasPrefix(cacheDir) }
        Task { @MainActor [weak self] in
            defer {
                for f in tempFiles { try? FileManager.default.removeItem(at: f) }
            }
            var paths: [String] = []
            for file in files {
                switch await upload(file) {
                case .success(let path):
                    paths.append(PasteboardText.shellEscape(path))
                case .failure(let error):
                    guard self != nil else { return }
                    NSSound.beep()
                    let alert = NSAlert()
                    alert.messageText = "没能把\(file.pathExtension.lowercased() == "png" ? "图片" : "文件")传到服务器上"
                    alert.informativeText = String(error.message.prefix(600))
                    alert.runModal()
                    return
                }
            }
            self?.insertPasteText(paths.joined(separator: " "))
        }
    }

    /// Insert text as if pasted (bracketed paste aware).
    func insertPasteText(_ text: String) {
        guard let surface, !text.isEmpty else { return }
        text.withCString { ptr in ghostty_surface_text(surface, ptr, UInt(text.utf8.count)) }
    }

    func focus() {
        window?.makeFirstResponder(self)
    }

    /// Send text as typed input (not a paste). "\r" acts as Return.
    func typeText(_ text: String) {
        committedText(text)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if uploadToServer != nil, canUploadToServer(), let files = PasteboardText.filesToUpload(sender.draggingPasteboard) {
            pasteOnServer(files)
            focus()
            return true
        }
        guard let text = PasteboardText.read(sender.draggingPasteboard) else { return false }
        insertPasteText(text)
        focus()
        return true
    }
}

// MARK: - NSTextInputClient (IME: 中文 / 日本語 / 한국어)

extension TerminalSurfaceView: NSTextInputClient {
    func hasMarkedText() -> Bool { markedText.length > 0 }

    func markedRange() -> NSRange {
        markedText.length > 0 ? NSRange(location: 0, length: markedText.length) : NSRange(location: NSNotFound, length: 0)
    }

    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        switch string {
        case let v as NSAttributedString: markedText = NSMutableAttributedString(attributedString: v)
        case let v as String: markedText = NSMutableAttributedString(string: v)
        default: return
        }
        // Outside keyDown (e.g. layout switch mid-composition) sync right away.
        if keyTextAccumulator == nil { syncPreedit() }
    }

    func unmarkText() {
        if markedText.length > 0 {
            markedText.mutableString.setString("")
            syncPreedit()
        }
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }

    func characterIndex(for point: NSPoint) -> Int { 0 }

    /// Where the IME candidate window goes: at the terminal cursor.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface else { return .zero }
        var x = 0.0, y = 0.0
        var w = Double(cellSize.width), h = Double(cellSize.height)
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        let viewRect = NSRect(x: x, y: frame.height - y, width: range.length == 0 ? 0 : w,
                              height: max(h, Double(cellSize.height)))
        let winRect = convert(viewRect, to: nil)
        return window?.convertToScreen(winRect) ?? winRect
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let chars: String
        switch string {
        case let v as NSAttributedString: chars = v.string
        case let v as String: chars = v
        default: return
        }
        unmarkText()
        if keyTextAccumulator != nil {
            keyTextAccumulator?.append(chars)
            return
        }
        if !chars.isEmpty { committedText(chars) }
    }
}
