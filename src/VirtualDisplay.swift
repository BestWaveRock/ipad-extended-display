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

enum ScreenArrangement: String, CaseIterable, Identifiable, Hashable {
    case right
    case left
    case above
    case below

    var id: String { rawValue }

    var title: String {
        switch self {
        case .right: return "主屏右侧"
        case .left: return "主屏左侧"
        case .above: return "主屏上方"
        case .below: return "主屏下方"
        }
    }

    var detail: String {
        switch self {
        case .right: return "iPad 在右边"
        case .left: return "iPad 在左边"
        case .above: return "iPad 在上边"
        case .below: return "iPad 在下边"
        }
    }

    init?(argument: String) {
        switch argument.lowercased() {
        case "right", "右": self = .right
        case "left", "左": self = .left
        case "above", "上": self = .above
        case "below", "下": self = .below
        default: return nil
        }
    }

    func origin(virtualSize: CGSize, main: CGRect) -> CGPoint {
        switch self {
        case .right:
            let y = main.minY + (main.height - virtualSize.height) / 2
            return CGPoint(x: main.maxX, y: y.rounded())
        case .left:
            let y = main.minY + (main.height - virtualSize.height) / 2
            return CGPoint(x: main.minX - virtualSize.width, y: y.rounded())
        case .above:
            let x = main.minX + (main.width - virtualSize.width) / 2
            return CGPoint(x: x.rounded(), y: main.minY - virtualSize.height)
        case .below:
            let x = main.minX + (main.width - virtualSize.width) / 2
            return CGPoint(x: x.rounded(), y: main.maxY)
        }
    }
}

enum VirtualDisplayError: LocalizedError {
    case privateAPIUnavailable
    case createFailed
    case modeUnavailable(String)
    case arrangementFailed

    var errorDescription: String? {
        switch self {
        case .privateAPIUnavailable:
            return "当前系统不支持 CGVirtualDisplay 虚拟屏幕"
        case .createFailed:
            return "虚拟屏幕创建失败，请重试"
        case .modeUnavailable(let name):
            return "无法切换到 \(name) 分辨率"
        case .arrangementFailed:
            return "无法调整虚拟屏幕的位置"
        }
    }
}

private typealias FnAlloc = @convention(c) (AnyObject, Selector) -> AnyObject?
private typealias FnInitObject = @convention(c) (AnyObject, Selector, AnyObject) -> AnyObject?
private typealias FnInitMode = @convention(c) (AnyObject, Selector, UInt32, UInt32, Double) -> AnyObject?
private typealias FnApply = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
private typealias FnDisplayID = @convention(c) (AnyObject, Selector) -> UInt32

private struct PhysicalDisplaySnapshot {
    let id: CGDirectDisplayID
    let mode: CGDisplayMode
    let origin: CGPoint
    let size: CGSize
    let isMain: Bool
    let isBuiltin: Bool

    static func capture(excluding excluded: CGDirectDisplayID?) -> [PhysicalDisplaySnapshot] {
        onlineDisplayIDs().compactMap { id in
            if let excluded, id == excluded { return nil }
            if CGDisplayMirrorsDisplay(id) != 0 { return nil }
            guard let mode = CGDisplayCopyDisplayMode(id) else { return nil }
            let bounds = CGDisplayBounds(id)
            return PhysicalDisplaySnapshot(id: id,
                                           mode: mode,
                                           origin: bounds.origin,
                                           size: bounds.size,
                                           isMain: CGDisplayIsMain(id) != 0,
                                           isBuiltin: CGDisplayIsBuiltin(id) != 0)
        }
    }
}

private func onlineDisplayIDs() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    CGGetOnlineDisplayList(0, nil, &count)
    let capacity = Int(count) + 4
    guard capacity > 4 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: capacity)
    CGGetOnlineDisplayList(UInt32(capacity), &ids, &count)
    return Array(ids.prefix(Int(count)))
}

final class VirtualDisplay {
    static let pixelWidth = 2048
    static let pixelHeight = 1536

    let displayID: CGDirectDisplayID
    let originalMainID: CGDirectDisplayID
    private(set) var initialProtectionNote: String?
    private let display: AnyObject

    init(name: String, preferred: DisplayPreset, refreshRate: Double) throws {
        let before = PhysicalDisplaySnapshot.capture(excluding: nil)
        let originalMainID = before.first(where: \.isMain)?.id ?? CGMainDisplayID()

        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "objc_msgSend"),
              let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay"),
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") else {
            throw VirtualDisplayError.privateAPIUnavailable
        }

        let descriptor = descriptorClass.init()
        descriptor.setValue(name, forKey: "name")
        descriptor.setValue(UInt32(VirtualDisplay.pixelWidth), forKey: "maxPixelsWide")
        descriptor.setValue(UInt32(VirtualDisplay.pixelHeight), forKey: "maxPixelsHigh")
        descriptor.setValue(NSSize(width: 197, height: 148), forKey: "sizeInMillimeters")
        descriptor.setValue(UInt32(0x1A2B), forKey: "vendorID")
        descriptor.setValue(UInt32(0x3C4D), forKey: "productID")
        descriptor.setValue(UInt32(1), forKey: "serialNum")
        descriptor.setValue(DispatchQueue.main, forKey: "queue")

        let alloc = unsafeBitCast(symbol, to: FnAlloc.self)
        let initWithDescriptor = unsafeBitCast(symbol, to: FnInitObject.self)
        guard let allocated = alloc(displayClass, NSSelectorFromString("alloc")),
              let created = initWithDescriptor(allocated,
                                               NSSelectorFromString("initWithDescriptor:"),
                                               descriptor) else {
            throw VirtualDisplayError.createFailed
        }
        display = created

        let initMode = unsafeBitCast(symbol, to: FnInitMode.self)
        var modes: [AnyObject] = []
        for preset in Self.orderedPresets(preferred) {
            for refresh in Self.orderedRates(refreshRate) {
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
        self.originalMainID = originalMainID
        guard displayID != 0,
              displayID != originalMainID,
              !before.contains(where: { $0.id == displayID }),
              CGDisplayIsBuiltin(displayID) == 0 else {
            throw VirtualDisplayError.createFailed
        }

        // 创建虚拟屏时 WindowServer 可能顺手改掉主屏模式，或把虚拟屏镜像进主屏。
        // 这里只把物理屏改回创建前的样子，不给虚拟屏指定模式。
        Thread.sleep(forTimeInterval: 0.8)
        var restored = separateAndRestore(before)
        Thread.sleep(forTimeInterval: 0.35)
        restored = separateAndRestore(before) || restored
        if restored {
            initialProtectionNote = protectionText(for: before)
        }
    }

    @discardableResult
    func apply(_ preset: DisplayPreset, refreshRate: Double) throws -> String? {
        try guardVirtualDisplay()
        let preDetach = PhysicalDisplaySnapshot.capture(excluding: displayID)
        var restored = separateAndRestore(preDetach)
        let target = try mode(for: preset, refreshRate: refreshRate)
        let snapshot = PhysicalDisplaySnapshot.capture(excluding: displayID)
        if isCurrent(target) {
            return restored ? protectionText(for: preDetach) : nil
        }

        for attempt in 0..<3 {
            let result = transaction { config in
                CGConfigureDisplayWithDisplayMode(config, self.displayID, target, nil)
            }
            restored = self.restoreIfDrifted(snapshot, virtualMode: target) || restored
            if result == .success || self.isCurrent(target) {
                guard self.isCurrent(target) else { continue }
                return restored ? self.protectionText(for: snapshot) : nil
            }
            Thread.sleep(forTimeInterval: 0.5 + Double(attempt) * 0.5)
        }
        _ = restoreIfDrifted(snapshot, virtualMode: nil)
        throw VirtualDisplayError.modeUnavailable(preset.title)
    }

    func place(_ arrangement: ScreenArrangement) throws {
        try guardVirtualDisplay()
        let preDetach = PhysicalDisplaySnapshot.capture(excluding: displayID)
        _ = separateAndRestore(preDetach)
        let snapshot = PhysicalDisplaySnapshot.capture(excluding: displayID)
        guard let anchor = anchorDisplay(in: snapshot) else {
            throw VirtualDisplayError.arrangementFailed
        }
        let size = pointSize
        guard size.width > 1, size.height > 1 else {
            throw VirtualDisplayError.arrangementFailed
        }
        let origin = arrangement.origin(virtualSize: size,
                                        main: CGRect(origin: anchor.origin, size: anchor.size))
        let mode = CGDisplayCopyDisplayMode(displayID)
        let result = move(to: origin, pinning: snapshot)
        _ = restoreIfDrifted(snapshot, virtualMode: mode)
        if !isNear(origin, tolerance: 8) {
            _ = move(to: origin, pinning: snapshot)
            _ = restoreIfDrifted(snapshot, virtualMode: mode)
        }
        if result != .success && !isNear(origin, tolerance: 24) {
            throw VirtualDisplayError.arrangementFailed
        }
    }

    var pixelSize: CGSize {
        guard let mode = CGDisplayCopyDisplayMode(displayID) else {
            return CGSize(width: CGDisplayPixelsWide(displayID), height: CGDisplayPixelsHigh(displayID))
        }
        return CGSize(width: mode.pixelWidth, height: mode.pixelHeight)
    }

    var pointSize: CGSize { CGDisplayBounds(displayID).size }
    var bounds: CGRect { CGDisplayBounds(displayID) }

    private func guardVirtualDisplay() throws {
        guard displayID != 0,
              displayID != originalMainID,
              CGDisplayIsBuiltin(displayID) == 0 else {
            throw VirtualDisplayError.createFailed
        }
    }

    private static func orderedPresets(_ preferred: DisplayPreset) -> [DisplayPreset] {
        var presets = DisplayPreset.all
        if let index = presets.firstIndex(where: { $0.id == preferred.id }) {
            presets.remove(at: index)
            presets.insert(preferred, at: 0)
        }
        return presets
    }

    private static func orderedRates(_ refreshRate: Double) -> [Double] {
        abs(refreshRate - 30) < 1 ? [30, 60] : [60, 30]
    }

    private func anchorDisplay(in snapshot: [PhysicalDisplaySnapshot]) -> PhysicalDisplaySnapshot? {
        if let fixed = snapshot.first(where: { $0.id == originalMainID }) { return fixed }
        if let main = snapshot.first(where: \.isMain) { return main }
        if let builtin = snapshot.first(where: \.isBuiltin) { return builtin }
        return snapshot.first
    }

    private func protectionText(for snapshot: [PhysicalDisplaySnapshot]) -> String {
        let anchor = snapshot.first(where: { $0.id == originalMainID })
            ?? snapshot.first(where: \.isMain)
            ?? snapshot.first(where: \.isBuiltin)
            ?? snapshot.first
        guard let anchor else { return "已保持本机主屏幕分辨率" }
        return "已保持本机主屏幕 \(anchor.mode.width)×\(anchor.mode.height)"
    }

    @discardableResult
    private func separateAndRestore(_ snapshot: [PhysicalDisplaySnapshot]) -> Bool {
        if isCoupledWithPhysicalDisplay() {
            _ = transaction { config in
                self.removeVirtualFromMirrorSet(config)
            }
        }
        return restoreIfDrifted(snapshot, virtualMode: nil)
    }

    private func isCoupledWithPhysicalDisplay() -> Bool {
        if CGDisplayIsInMirrorSet(displayID) != 0 { return true }
        return onlineDisplayIDs().contains { $0 != displayID && CGDisplayMirrorsDisplay($0) == displayID }
    }

    private func removeVirtualFromMirrorSet(_ config: CGDisplayConfigRef?) {
        CGConfigureDisplayMirrorOfDisplay(config, displayID, kCGNullDirectDisplay)
        for id in onlineDisplayIDs() where id != displayID && CGDisplayMirrorsDisplay(id) == displayID {
            CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
        }
    }

    private func move(to origin: CGPoint, pinning snapshot: [PhysicalDisplaySnapshot]) -> CGError {
        transaction { config in
            CGConfigureDisplayOrigin(config, self.displayID,
                                     Int32(origin.x.rounded()),
                                     Int32(origin.y.rounded()))
            for item in snapshot where item.id != self.displayID {
                CGConfigureDisplayOrigin(config, item.id,
                                         Int32(item.origin.x.rounded()),
                                         Int32(item.origin.y.rounded()))
            }
        }
    }

    private func isNear(_ origin: CGPoint, tolerance: CGFloat) -> Bool {
        let actual = bounds.origin
        return abs(actual.x - origin.x) <= tolerance && abs(actual.y - origin.y) <= tolerance
    }

    /// 只改虚拟屏。`.forSession` 不写入用户的显示器偏好。
    /// 物理屏的模式和位置若被同一笔配置带偏，再单独改回去，并且绝不把虚拟屏的模式套到主屏上。
    @discardableResult
    private func transaction(_ body: (CGDisplayConfigRef?) -> Void) -> CGError {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else {
            return .failure
        }
        CGConfigureDisplayFadeEffect(config, 0, 0, 0, 0, 0)
        body(config)
        let result = CGCompleteDisplayConfiguration(config, .forSession)
        Thread.sleep(forTimeInterval: 0.3)
        return result
    }

    private struct DisplayDrift {
        let item: PhysicalDisplaySnapshot
        let modeChanged: Bool
    }

    @discardableResult
    private func restoreIfDrifted(_ snapshot: [PhysicalDisplaySnapshot], virtualMode: CGDisplayMode?) -> Bool {
        guard !snapshot.isEmpty else { return false }
        var restored = false
        for _ in 0..<2 {
            let changed = drifted(snapshot)
            if changed.isEmpty { break }
            _ = transaction { config in
                self.reapply(changed, config: config)
            }
            restored = true
            guard let virtualMode, !isCurrent(virtualMode) else { break }
            _ = transaction { config in
                CGConfigureDisplayWithDisplayMode(config, self.displayID, virtualMode, nil)
            }
        }
        let changed = drifted(snapshot)
        if !changed.isEmpty {
            _ = transaction { config in
                self.reapply(changed, config: config)
            }
            restored = true
        }
        return restored
    }

    private func reapply(_ changed: [DisplayDrift], config: CGDisplayConfigRef?) {
        for drift in changed {
            if drift.modeChanged {
                CGConfigureDisplayWithDisplayMode(config, drift.item.id, drift.item.mode, nil)
            }
            CGConfigureDisplayOrigin(config, drift.item.id,
                                     Int32(drift.item.origin.x.rounded()),
                                     Int32(drift.item.origin.y.rounded()))
        }
    }

    private func drifted(_ snapshot: [PhysicalDisplaySnapshot]) -> [DisplayDrift] {
        snapshot.compactMap { item in
            guard item.id != displayID, item.id != 0 else { return nil }
            guard let current = CGDisplayCopyDisplayMode(item.id) else { return nil }
            let modeChanged = !sameMode(current, item.mode)
            let bounds = CGDisplayBounds(item.id)
            let originChanged = abs(bounds.origin.x - item.origin.x) > 1
                || abs(bounds.origin.y - item.origin.y) > 1
            guard modeChanged || originChanged else { return nil }
            return DisplayDrift(item: item, modeChanged: modeChanged)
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
        return sameMode(current, mode)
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
}
