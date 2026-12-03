import CoreGraphics
import Foundation

struct DisplayPreset: Identifiable, Hashable {
    let id: String
    let title: String
    let detail: String
    let pointWidth: Int
    let pointHeight: Int
    let pixelWidth: Int
    let pixelHeight: Int

    var pixelSize: CGSize { CGSize(width: pixelWidth, height: pixelHeight) }
    var aspectRatio: Double { Double(pointWidth) / Double(pointHeight) }

    static let all: [DisplayPreset] = [
        DisplayPreset(id: "1024", title: "1024 × 768",
                      detail: "Retina 缩放 · 字大清晰 · 推荐",
                      pointWidth: 1024, pointHeight: 768,
                      pixelWidth: 2048, pixelHeight: 1536),
        DisplayPreset(id: "1280", title: "1280 × 960",
                      detail: "标准缩放 · 折中",
                      pointWidth: 1280, pointHeight: 960,
                      pixelWidth: 1280, pixelHeight: 960),
        DisplayPreset(id: "1600", title: "1600 × 1200",
                      detail: "标准缩放 · 视野更大",
                      pointWidth: 1600, pointHeight: 1200,
                      pixelWidth: 1600, pixelHeight: 1200),
        DisplayPreset(id: "2048", title: "2048 × 1536",
                      detail: "1:1 像素 · 桌面最大 · 字最小",
                      pointWidth: 2048, pointHeight: 1536,
                      pixelWidth: 2048, pixelHeight: 1536)
    ]
}

enum VirtualDisplayError: LocalizedError {
    case privateAPIUnavailable
    case createFailed
    case modeUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .privateAPIUnavailable:
            return "当前系统不支持 CGVirtualDisplay 虚拟屏幕"
        case .createFailed:
            return "虚拟屏幕创建失败，请重试"
        case .modeUnavailable(let name):
            return "无法切换到 \(name) 分辨率"
        }
    }
}

private typealias FnAlloc = @convention(c) (AnyObject, Selector) -> AnyObject?
private typealias FnInitObject = @convention(c) (AnyObject, Selector, AnyObject) -> AnyObject?
private typealias FnInitMode = @convention(c) (AnyObject, Selector, UInt32, UInt32, Double) -> AnyObject?
private typealias FnApply = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
private typealias FnDisplayID = @convention(c) (AnyObject, Selector) -> UInt32

private func onlineDisplayIDs() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    CGGetOnlineDisplayList(0, nil, &count)
    let capacity = Int(count) + 4
    guard capacity > 4 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: capacity)
    CGGetOnlineDisplayList(UInt32(capacity), &ids, &count)
    return Array(ids.prefix(Int(count)))
}

/// 只记录内置屏。Mac mini 没有内置屏，这里是空的，后面就不会改任何现有显示器。
private struct BuiltinSnapshot {
    let id: CGDirectDisplayID
    let mode: CGDisplayMode
    let origin: CGPoint
    let size: CGSize

    static func capture() -> [BuiltinSnapshot] {
        onlineDisplayIDs().compactMap { id in
            guard CGDisplayIsBuiltin(id) != 0, CGDisplayMirrorsDisplay(id) == 0 else { return nil }
            guard let mode = CGDisplayCopyDisplayMode(id) else { return nil }
            let bounds = CGDisplayBounds(id)
            return BuiltinSnapshot(id: id, mode: mode, origin: bounds.origin, size: bounds.size)
        }
    }
}

final class VirtualDisplay {
    static let pixelWidth = 2048
    static let pixelHeight = 1536

    let displayID: CGDirectDisplayID
    private let display: AnyObject
    private let msgSend: UnsafeMutableRawPointer
    private let builtinSnapshots: [BuiltinSnapshot]
    /// 虚拟屏回调不走主线程。主线程睡着时，挂在主队列上的屏幕不会上线。
    private let publishQueue: DispatchQueue
    /// 显示器配置不在主线程完成。主线程里直接提交会和系统的重配置通知卡在一起。
    private let configQueue: DispatchQueue

    init(name: String) throws {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "objc_msgSend"),
              let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay"),
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") else {
            throw VirtualDisplayError.privateAPIUnavailable
        }
        msgSend = symbol
        publishQueue = DispatchQueue(label: "com.loop.ipadextendeddisplay.virtual-display")
        configQueue = DispatchQueue(label: "com.loop.ipadextendeddisplay.display-config")
        let builtins = BuiltinSnapshot.capture()

        let alloc = unsafeBitCast(symbol, to: FnAlloc.self)
        let initWithDescriptor = unsafeBitCast(symbol, to: FnInitObject.self)
        // 序列号 1 会被系统记成旧的镜像和分辨率。固定用 11，占用时再换一个，避免和残留虚拟屏撞号。
        let pid = UInt32(truncatingIfNeeded: getpid())
        var serials: [UInt32] = [11]
        if pid >= 2 && pid != 11 { serials.append(pid) }
        var created: AnyObject?
        for serial in serials {
            let descriptor = descriptorClass.init()
            descriptor.setValue(name, forKey: "name")
            descriptor.setValue(UInt32(VirtualDisplay.pixelWidth), forKey: "maxPixelsWide")
            descriptor.setValue(UInt32(VirtualDisplay.pixelHeight), forKey: "maxPixelsHigh")
            descriptor.setValue(NSSize(width: 197, height: 148), forKey: "sizeInMillimeters")
            descriptor.setValue(UInt32(0x1A2B), forKey: "vendorID")
            descriptor.setValue(UInt32(0x3C4D), forKey: "productID")
            descriptor.setValue(serial, forKey: "serialNum")
            descriptor.setValue(publishQueue, forKey: "queue")
            guard let allocated = alloc(displayClass, NSSelectorFromString("alloc")),
                  let object = initWithDescriptor(allocated,
                                                  NSSelectorFromString("initWithDescriptor:"),
                                                  descriptor) else { continue }
            created = object
            break
        }
        guard let created else { throw VirtualDisplayError.createFailed }
        display = created

        let initMode = unsafeBitCast(symbol, to: FnInitMode.self)
        var modes: [AnyObject] = []
        for preset in DisplayPreset.all {
            for refresh in [30.0, 60.0] {
                guard let modeAllocated = alloc(modeClass, NSSelectorFromString("alloc")),
                      let mode = initMode(modeAllocated,
                                          NSSelectorFromString("initWithWidth:height:refreshRate:"),
                                          UInt32(preset.pixelWidth),
                                          UInt32(preset.pixelHeight),
                                          refresh) else { continue }
                modes.append(mode)
            }
        }
        let settings = settingsClass.init()
        settings.setValue(modes, forKey: "modes")
        let applySettings = unsafeBitCast(symbol, to: FnApply.self)
        _ = applySettings(created, NSSelectorFromString("applySettings:"), settings)
        let readID = unsafeBitCast(symbol, to: FnDisplayID.self)
        displayID = readID(created, NSSelectorFromString("displayID"))
        builtinSnapshots = builtins
        guard displayID != 0 else {
            throw VirtualDisplayError.createFailed
        }
        let modeOptions = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        for _ in 0..<24 {
            let listed = onlineDisplayIDs().contains(displayID)
                && ((CGDisplayCopyAllDisplayModes(displayID, modeOptions) as? [CGDisplayMode])?.isEmpty == false)
            if listed { break }
            if Thread.isMainThread {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.25))
            } else {
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
        // 只在内置屏真的被卷进去时才改一次。外接屏保持不动，也不关掉 Mac 自己的屏幕。
        if builtinNeedsRestore() {
            _ = restoreBuiltins()
        }
        try? apply(DisplayPreset.all[0], refreshRate: 60)
    }

    func apply(_ preset: DisplayPreset, refreshRate: Double) throws {
        if builtinCoupled() {
            _ = restoreBuiltins()
        }
        // 内置屏仍是这块虚拟屏的镜像从屏时，改虚拟屏模式会把内置屏一起改掉。
        if builtinCoupled() {
            throw VirtualDisplayError.modeUnavailable(preset.title)
        }
        let target = try mode(for: preset, refreshRate: refreshRate)
        if let current = CGDisplayCopyDisplayMode(displayID),
           current.width == target.width,
           current.height == target.height,
           current.pixelWidth == target.pixelWidth,
           current.pixelHeight == target.pixelHeight,
           abs(current.refreshRate - target.refreshRate) < 1.5 {
            if builtinNeedsRestore() {
                _ = restoreBuiltins()
            }
            return
        }

        for attempt in 0..<3 {
            let result = completeOnConfigQueue { config in
                CGConfigureDisplayWithDisplayMode(config, self.displayID, target, nil)
            }
            Thread.sleep(forTimeInterval: 0.4)
            if result == .success || isCurrent(target) {
                if builtinNeedsRestore() {
                    _ = restoreBuiltins()
                }
                return
            }
            Thread.sleep(forTimeInterval: 0.5 + Double(attempt) * 0.5)
        }
        throw VirtualDisplayError.modeUnavailable(preset.title)
    }

    /// 内置屏被卷进这块虚拟屏的镜像，或点大小、像素大小、刷新率变了。
    private func builtinNeedsRestore() -> Bool {
        builtinCoupled() || builtinModeDrifted()
    }

    private func builtinCoupled() -> Bool {
        guard !builtinSnapshots.isEmpty else { return false }
        if builtinSnapshots.contains(where: { CGDisplayMirrorsDisplay($0.id) == displayID }) {
            return true
        }
        let master = CGDisplayMirrorsDisplay(displayID)
        if master != 0, builtinSnapshots.contains(where: { $0.id == master }) {
            return true
        }
        if CGDisplayIsInMirrorSet(displayID) != 0,
           builtinSnapshots.contains(where: { CGDisplayIsInMirrorSet($0.id) != 0 }) {
            return true
        }
        return false
    }

    private func builtinModeDrifted() -> Bool {
        for snap in builtinSnapshots {
            guard let current = CGDisplayCopyDisplayMode(snap.id) else { return true }
            if !sameMode(current, snap.mode) { return true }
            let bounds = CGDisplayBounds(snap.id)
            if abs(bounds.size.width - snap.size.width) > 1
                || abs(bounds.size.height - snap.size.height) > 1 {
                return true
            }
        }
        return false
    }

    /// 一笔会话配置，没有淡出。淡出或垂直居中会让这次配置返回 1006，镜像继续占着内置屏。
    /// 只钉内置屏的模式和位置，不改外接显示器。
    @discardableResult
    private func restoreBuiltins() -> CGError {
        guard let anchor = builtinSnapshots.first else { return .success }
        let parkedX = Int32((anchor.origin.x + anchor.size.width).rounded())
        let parkedY = Int32(anchor.origin.y.rounded())
        return completeOnConfigQueue { config in
            CGConfigureDisplayMirrorOfDisplay(config, self.displayID, kCGNullDirectDisplay)
            for id in onlineDisplayIDs() where id != self.displayID && CGDisplayMirrorsDisplay(id) == self.displayID {
                CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
            }
            CGConfigureDisplayOrigin(config, self.displayID, parkedX, parkedY)
            for snap in self.builtinSnapshots {
                CGConfigureDisplayWithDisplayMode(config, snap.id, snap.mode, nil)
                CGConfigureDisplayOrigin(config, snap.id,
                                         Int32(snap.origin.x.rounded()),
                                         Int32(snap.origin.y.rounded()))
            }
        }
    }

    private func completeOnConfigQueue(_ body: @escaping (CGDisplayConfigRef?) -> Void) -> CGError {
        configQueue.sync {
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success else { return .failure }
            body(config)
            return CGCompleteDisplayConfiguration(config, .forSession)
        }
    }

    private func sameMode(_ current: CGDisplayMode, _ saved: CGDisplayMode) -> Bool {
        guard current.width == saved.width,
              current.height == saved.height,
              current.pixelWidth == saved.pixelWidth,
              current.pixelHeight == saved.pixelHeight else { return false }
        if current.refreshRate <= 0 || saved.refreshRate <= 0 { return true }
        return abs(current.refreshRate - saved.refreshRate) < 1.5
    }

    private func isCurrent(_ mode: CGDisplayMode) -> Bool {
        guard let current = CGDisplayCopyDisplayMode(displayID) else { return false }
        guard current.width == mode.width,
              current.height == mode.height,
              current.pixelWidth == mode.pixelWidth,
              current.pixelHeight == mode.pixelHeight else { return false }
        if current.refreshRate <= 0 { return true }
        return abs(current.refreshRate - mode.refreshRate) < 1.5
    }

    private func mode(for preset: DisplayPreset, refreshRate: Double) throws -> CGDisplayMode {
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        for _ in 0..<8 {
            if let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] {
                if let exact = modes.first(where: {
                    $0.width == preset.pointWidth && $0.height == preset.pointHeight
                        && $0.pixelWidth == preset.pixelWidth && $0.pixelHeight == preset.pixelHeight
                        && abs($0.refreshRate - refreshRate) < 1.5
                }) { return exact }
                if let pixelMatch = modes.first(where: {
                    $0.pixelWidth == preset.pixelWidth && $0.pixelHeight == preset.pixelHeight
                        && abs($0.refreshRate - refreshRate) < 1.5
                }) { return pixelMatch }
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw VirtualDisplayError.modeUnavailable(preset.title)
    }

    var pixelSize: CGSize {
        guard let mode = CGDisplayCopyDisplayMode(displayID) else {
            return CGSize(width: CGDisplayPixelsWide(displayID), height: CGDisplayPixelsHigh(displayID))
        }
        return CGSize(width: mode.pixelWidth, height: mode.pixelHeight)
    }

    var pointSize: CGSize { CGDisplayBounds(displayID).size }
    var bounds: CGRect { CGDisplayBounds(displayID) }
}
