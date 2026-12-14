import ObjectiveC
import UIKit

// 内屏旋转限制: the inner-screen rotation lock shared by the sidestore-source forks
// (sidestore-source docs/inner-screen-rotation.md; first made for LiLite). Keep the copies in
// PureTieba, DouDuo and hupuX identical.
//
// The unfolded iPhone Duo's inner screen (like an iPad) runs apps in a resizable scene. Such a
// scene ignores the supported directions and refuses requestGeometryUpdate (UISceneErrorDomain
// 101); only `prefersInterfaceOrientationLocked` (iOS 26) holds it still, and the system honours
// that only while the scene fills the screen. The getter is asked of the window's view
// controllers, which SwiftUI owns, so their classes get it patched, answering for the choice
// here. The outer screen is left to the app.

/// 设置 → 内屏自动旋转. Missing means the default, landscape only.
enum InnerRotationLimit: Int, CaseIterable, Identifiable {
    case free = 0, portrait = 1, landscape = 2
    static let key = "rotation.inner"
    static let defaultValue = InnerRotationLimit.landscape
    var id: Self { self }
    var title: String {
        switch self {
        case .free: "不限制"
        case .portrait: "仅竖屏"
        case .landscape: "仅横屏（左右）"
        }
    }
    var mask: UIInterfaceOrientationMask? {
        switch self {
        case .free: nil
        case .portrait: [.portrait, .portraitUpsideDown]
        case .landscape: .landscape
        }
    }
    static var current: Self {
        guard let raw = UserDefaults.standard.object(forKey: key) as? Int else { return defaultValue }
        return Self(rawValue: raw) ?? defaultValue
    }
    static let footer = "展开后的内屏只按所选方向显示，翻到其他方向时画面保持不动；横屏的左右两个方向之间会带旋转动画切换。"
        + "从后台切回时如果手机竖着拿，系统可能先按竖屏显示，把手机横过来一次即可恢复。"
}

@MainActor enum InnerScreenRotation {
    /// Once, at launch.
    static func install() {
        guard !installed else { return }
        installed = true
        guard #available(iOS 26.0, *) else { return }
        let center = NotificationCenter.default
        for name in [UIScene.willEnterForegroundNotification, UIScene.didActivateNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { for scene in scenes { returned(scene) } }
            }
        }
        center.addObserver(forName: UIWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { for scene in scenes { updateLock(scene) } }
        }
        for scene in scenes { updateLock(scene) }
    }
    /// After the setting changes or the app moves between the outer and inner screens.
    static func refreshAll() {
        for scene in scenes { refresh(scene) }
    }

    private static var installed = false
    private static var scenes: [UIWindowScene] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    }
    static func isInner(_ scene: UIWindowScene) -> Bool {
        let size = scene.screen.bounds.size
        return min(size.width, size.height) >= 600
    }
    static func keyWindow(_ scene: UIWindowScene?) -> UIWindow? {
        scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
    }
    static var activeWindow: UIWindow? {
        keyWindow(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
    }
    /// The directions kept for the screen this window is on; nil leaves the app alone.
    static func limit(_ window: UIWindow?) -> UIInterfaceOrientationMask? {
        guard let scene = window?.windowScene, isInner(scene) else { return nil }
        return InnerRotationLimit.current.mask
    }
    private static func mask(_ o: UIInterfaceOrientation) -> UIInterfaceOrientationMask {
        UIInterfaceOrientationMask(rawValue: 1 << o.rawValue)
    }

    static func refresh(_ scene: UIWindowScene) {
        if #available(iOS 16.0, *), let limit = limit(keyWindow(scene)), limit.intersection(mask(scene.interfaceOrientation)).isEmpty {
            // Refused on the Duo's resizable inner scene; an iPad in full screen may follow.
            let id = ObjectIdentifier(scene)
            forcing.insert(id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { forcing.remove(id) }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: limit)) { _ in
                DispatchQueue.main.async { updateLock(scene) }
            }
        }
        updateLock(scene)
    }
    static func updateLock(_ scene: UIWindowScene) {
        guard #available(iOS 26.0, *) else { return }
        watchDevice()
        for window in scene.windows { refreshLock(window.rootViewController) }
    }
    /// Every controller in the window, children (pushed pages, hosted players) as well as covers.
    @available(iOS 26.0, *)
    private static func refreshLock(_ controller: UIViewController?) {
        guard let controller else { return }
        InnerScreenLockHook.patch(controller)
        controller.setNeedsUpdateOfPrefersInterfaceOrientationLocked()
        for child in controller.children { refreshLock(child) }
        refreshLock(controller.presentedViewController)
    }
    /// Lock the scene where it faces now, when that is a kept direction (a lock keeps the current
    /// direction). nil leaves the view controller's own answer.
    static func lockWish(_ window: UIWindow?) -> Bool? {
        guard let window, let scene = window.windowScene, let limit = limit(window) else { return nil }
        let id = ObjectIdentifier(scene)
        if turning[id] != nil { return false }
        // Between states (launch, back from the background) the scene faces no direction yet.
        guard scene.interfaceOrientation != .unknown else { return wishes[id] ?? false }
        // In the background or the app switcher the system lays the scene out upright for its
        // snapshot; that is not where the person holds it.
        if scene.activationState != .foregroundActive, let last = wishes[id] { return last }
        let wish = !limit.intersection(mask(scene.interfaceOrientation)).isEmpty
        wishes[id] = wish
        return wish
    }
    private static var wishes: [ObjectIdentifier: Bool] = [:]
    private static var returning: [ObjectIdentifier: Bool] = [:]
    private static func returned(_ scene: UIWindowScene) {
        let id = ObjectIdentifier(scene)
        returning[id] = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { returning[id] = nil }
        refresh(scene)
    }
    /// Scenes asked to turn by `refresh`: that turn is not the device's.
    private static var forcing = Set<ObjectIdentifier>()
    /// The window a view controller answers for. A cover, sheet or pushed page is asked while its
    /// view is still out of the window; without one it would answer "unlocked".
    static func window(for controller: UIViewController) -> UIWindow? {
        var current: UIViewController? = controller
        while let vc = current {
            if let window = vc.viewIfLoaded?.window { return window }
            current = vc.presentingViewController ?? vc.parent
        }
        return activeWindow
    }

    /// A lock holds the one direction the scene faces, so landscape left could not turn to
    /// landscape right. When the device itself turns toward another kept direction, the scene is
    /// let go until it has followed (`sceneTurned`), then locked again.
    private static var turning: [ObjectIdentifier: UIInterfaceOrientationMask] = [:]
    /// Quarter turns between how the device is held and how a scene on that screen then faces, by
    /// screen (outer / inner): the Duo's inner screen sits a quarter turn off the body the device
    /// reports its direction for. Learned only while the scene is free to follow the device.
    private static var offsets: [Bool: Int] = [:]
    private static var facing: [ObjectIdentifier: UIInterfaceOrientation] = [:]
    private static var watching = false
    private static var lastDevice: Int?
    private static var spins: [ObjectIdentifier: Double] = [:]
    private static func watchDevice() {
        guard !watching else { return }
        watching = true
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { deviceTurned() } }
        // A scene opens facing where the device is held: the one chance to learn how the two line
        // up when the lock holds from launch on. The first orientation report usually lands
        // before this and sets lastDevice; that must not skip the learning, or left and right
        // landscape never turn into each other.
        DispatchQueue.main.async {
            guard let device = turns(UIDevice.current.orientation) else { return }
            if lastDevice == nil { lastDevice = device }
            for scene in scenes where offsets[isInner(scene)] == nil && !forcing.contains(ObjectIdentifier(scene)) {
                learn(scene)
            }
        }
    }
    /// Clockwise quarter turns from portrait.
    private static func turns(_ device: UIDeviceOrientation) -> Int? {
        switch device {
        case .portrait: 0
        case .landscapeRight: 1
        case .portraitUpsideDown: 2
        case .landscapeLeft: 3
        default: nil
        }
    }
    private static let interfaceTurns: [UIInterfaceOrientation] = [.portrait, .landscapeLeft, .portraitUpsideDown, .landscapeRight]
    private static func turns(_ interface: UIInterfaceOrientation) -> Int? { interfaceTurns.firstIndex(of: interface) }
    private static func learn(_ scene: UIWindowScene) {
        guard let device = turns(UIDevice.current.orientation), let facing = turns(scene.interfaceOrientation) else { return }
        offsets[isInner(scene)] = (facing - device + 4) % 4
    }
    private static func deviceTurned() {
        guard #available(iOS 26.0, *), let device = turns(UIDevice.current.orientation) else { return }
        let step = lastDevice.map { (device - $0 + 4) % 4 }
        lastDevice = device
        for scene in scenes {
            // Away or just back: the report says where the device went meanwhile, not a turn.
            guard scene.activationState == .foregroundActive, !(returning[ObjectIdentifier(scene)] ?? false) else { continue }
            guard let offset = offsets[isInner(scene)] else {
                if lockWish(keyWindow(scene)) != true { learn(scene) }
                continue
            }
            guard let limit = limit(keyWindow(scene)) else { continue }
            let next = interfaceTurns[(device + offset) % 4]
            let target = mask(next)
            guard next != scene.interfaceOrientation, !limit.intersection(target).isEmpty else { continue }
            let id = ObjectIdentifier(scene)
            turning[id] = target
            // Only a half turn keeps the size, so only then can the windows be turned back and round.
            if let from = turns(scene.interfaceOrientation), let to = turns(next), (from - to + 4) % 4 == 2 {
                spins[id] = step == 3 ? -1 : 1
            }
            if spins[id] != nil { dip(scene) }
            updateLock(scene)
            // The jump comes about a tenth of a second later; if it does not, show the scene again.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak scene] in
                guard spins.removeValue(forKey: id) != nil, let scene else { return }
                reveal(scene, from: nil)
            }
            // In case the turn never comes (the system's rotation lock): hold still again.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak scene] in
                guard turning[id] == target else { return }
                turning[id] = nil
                spins[id] = nil
                if let scene { updateLock(scene) }
            }
        }
    }
    /// The root view controller is about to turn or resize: the first the app hears of a jump.
    fileprivate static func willTransition(_ window: UIWindow) {
        guard let scene = window.windowScene else { return }
        if let spin = spins.removeValue(forKey: ObjectIdentifier(scene)) { reveal(scene, from: .pi * spin) }
    }
    /// The scene changed direction or size: locks again once it faces where the device turned.
    fileprivate static func sceneTurned(_ scene: UIWindowScene) {
        let id = ObjectIdentifier(scene)
        let previous = facing[id]
        facing[id] = scene.interfaceOrientation
        // Turned with the device (not by request, not in the background): how the two line up.
        if let previous, scene.interfaceOrientation != previous, !forcing.contains(id),
            scene.activationState == .foregroundActive
        {
            learn(scene)
        }
        if let target = turning[id], !target.intersection(mask(scene.interfaceOrientation)).isEmpty {
            turning[id] = nil
            if let spin = spins.removeValue(forKey: id) { reveal(scene, from: .pi * spin) }
        }
        updateLock(scene)
    }
    /// Letting go, the scene jumps to the other direction of one kind with no turn of the
    /// system's. The windows dim first, the jump lands while they are dark, and they come back
    /// turned to where they were and brought round, as the system turns them.
    private static func dip(_ scene: UIWindowScene) {
        for window in scene.windows where !window.isHidden {
            let dim = CABasicAnimation(keyPath: "opacity")
            dim.fromValue = window.layer.presentation()?.opacity ?? 1
            dim.toValue = 0
            dim.duration = 0.08
            dim.fillMode = .forwards
            dim.isRemovedOnCompletion = false
            window.layer.add(dim, forKey: "innerRotation.dip")
        }
    }
    /// `angle` nil only brings the windows back (no jump came).
    private static func reveal(_ scene: UIWindowScene, from angle: Double?) {
        let motion = !UIAccessibility.isReduceMotionEnabled
        for window in scene.windows {
            let dimmed = window.layer.animation(forKey: "innerRotation.dip") != nil
            let shown = window.layer.presentation()?.opacity ?? 1
            window.layer.removeAnimation(forKey: "innerRotation.dip")
            guard !window.isHidden else { continue }
            if dimmed {
                let light = CABasicAnimation(keyPath: "opacity")
                light.fromValue = shown
                light.toValue = 1
                light.duration = 0.25
                light.timingFunction = CAMediaTimingFunction(name: .easeOut)
                window.layer.add(light, forKey: "innerRotation.light")
            }
            if motion, let angle {
                let turn = CABasicAnimation(keyPath: "transform.rotation.z")
                turn.fromValue = angle
                turn.toValue = 0
                turn.duration = 0.5
                turn.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0, 0.2, 1)
                window.layer.add(turn, forKey: "innerRotation.halfTurn")
            }
        }
    }
}

/// Replaces `prefersInterfaceOrientationLocked` on the app's view controller classes (see
/// `InnerScreenRotation.updateLock`).
@MainActor enum InnerScreenLockHook {
    private static var patched = Set<ObjectIdentifier>()
    static func patch(_ controller: UIViewController) {
        // The base class too, for covers and sheets presented later with classes not seen yet.
        patch(class: UIViewController.self)
        patch(class: type(of: controller))
        patchTransition(class: type(of: controller))
        patchJoins()
    }
    private static var joinsPatched = false
    /// Presented and child controllers (covers, sheets, pushed pages) of classes not seen yet are
    /// asked during their transition, before any `updateLock` reaches them: patch them as they join.
    private static func patchJoins() {
        guard !joinsPatched else { return }
        joinsPatched = true
        let base: AnyClass = UIViewController.self
        let present = #selector(UIViewController.present(_:animated:completion:))
        if let method = class_getInstanceMethod(base, present) {
            typealias Original = @convention(c) (AnyObject, Selector, UIViewController, Bool, (@convention(block) () -> Void)?) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
            let replacement: @convention(block) (UIViewController, UIViewController, Bool, (@convention(block) () -> Void)?) -> Void = {
                vc, presented, animated, completion in
                MainActor.assumeIsolated { patch(class: type(of: presented)) }
                original(vc, present, presented, animated, completion)
            }
            class_replaceMethod(base, present, imp_implementationWithBlock(replacement), method_getTypeEncoding(method))
        }
        let addChild = #selector(UIViewController.addChild(_:))
        if let method = class_getInstanceMethod(base, addChild) {
            typealias Original = @convention(c) (AnyObject, Selector, UIViewController) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
            let replacement: @convention(block) (UIViewController, UIViewController) -> Void = { vc, child in
                MainActor.assumeIsolated { patch(class: type(of: child)) }
                original(vc, addChild, child)
            }
            class_replaceMethod(base, addChild, imp_implementationWithBlock(replacement), method_getTypeEncoding(method))
        }
    }
    private static var transitionPatched = Set<ObjectIdentifier>()
    /// The root view controller hears of a turn or resize first, and its coordinator says when
    /// the scene has landed.
    private static func patchTransition(class cls: AnyClass) {
        guard transitionPatched.insert(ObjectIdentifier(cls)).inserted else { return }
        let selector = #selector(UIViewController.viewWillTransition(to:with:))
        guard let method = class_getInstanceMethod(cls, selector) else { return }
        typealias Original = @convention(c) (AnyObject, Selector, CGSize, AnyObject) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
        let replacement: @convention(block) (UIViewController, CGSize, AnyObject) -> Void = { vc, size, coordinator in
            MainActor.assumeIsolated {
                guard let window = vc.viewIfLoaded?.window, window.rootViewController === vc else { return }
                InnerScreenRotation.willTransition(window)
                (coordinator as? UIViewControllerTransitionCoordinator)?.animate(alongsideTransition: nil) {
                    [weak scene = window.windowScene] _ in
                    MainActor.assumeIsolated { if let scene { InnerScreenRotation.sceneTurned(scene) } }
                }
            }
            original(vc, selector, size, coordinator)
        }
        class_replaceMethod(cls, selector, imp_implementationWithBlock(replacement), method_getTypeEncoding(method))
    }
    private static func patch(class cls: AnyClass) {
        guard patched.insert(ObjectIdentifier(cls)).inserted else { return }
        let selector = NSSelectorFromString("prefersInterfaceOrientationLocked")
        guard let method = class_getInstanceMethod(cls, selector) else { return }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
        let replacement: @convention(block) (UIViewController) -> Bool = { vc in
            MainActor.assumeIsolated {
                InnerScreenRotation.lockWish(InnerScreenRotation.window(for: vc)) ?? original(vc, selector)
            }
        }
        class_replaceMethod(cls, selector, imp_implementationWithBlock(replacement), method_getTypeEncoding(method))
    }
}
