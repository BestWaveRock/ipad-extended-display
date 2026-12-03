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
private typealias FnSetUInt = @convention(c) (AnyObject, Selector, UInt32) -> Void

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
    // 不超过 2048×1536。再大时系统会把主屏硬件镜像到虚拟屏上，并且拒绝解开。
    static let maxPixelsWide = 2048
    static let maxPixelsHigh = 1536
    private static let vendorID: UInt32 = 0x1A2B
    private static let productID: UInt32 = 0x3C4D

    let displayID: CGDirectDisplayID
    let originalMainID: CGDirectDisplayID
    private(set) var initialProtectionNote: String?
    private let display: AnyObject
    private var arrangement: ScreenArrangement

    init(name: String, preferred: DisplayPreset, refreshRate: Double, arrangement: ScreenArrangement) throws {
        self.arrangement = arrangement
        let before = PhysicalDisplaySnapshot.capture(excluding: nil)
        let originalMainID = before.first(where: \.isMain)?.id ?? CGMainDisplayID()
        self.originalMainID = originalMainID

        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "objc_msgSend"),
              let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay"),
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") else {
            throw VirtualDisplayError.privateAPIUnavailable
        }

        let alloc = unsafeBitCast(symbol, to: FnAlloc.self)
        let initWithDescriptor = unsafeBitCast(symbol, to: FnInitObject.self)
        var created: AnyObject?
        for serial in Self.candidateSerials() {
            let descriptor = descriptorClass.init()
            descriptor.setValue(name, forKey: "name")
            descriptor.setValue(UInt32(Self.maxPixelsWide), forKey: "maxPixelsWide")
            descriptor.setValue(UInt32(Self.maxPixelsHigh), forKey: "maxPixelsHigh")
            descriptor.setValue(NSSize(width: 197, height: 148), forKey: "sizeInMillimeters")
            descriptor.setValue(Self.vendorID, forKey: "vendorID")
            descriptor.setValue(Self.productID, forKey: "productID")
            descriptor.setValue(serial, forKey: "serialNum")
            descriptor.setValue(DispatchQueue.main, forKey: "queue")
            descriptor.setValue(NSValue(point: NSPoint(x: 0.680, y: 0.320)), forKey: "redPrimary")
            descriptor.setValue(NSValue(point: NSPoint(x: 0.265, y: 0.690)), forKey: "greenPrimary")
            descriptor.setValue(NSValue(point: NSPoint(x: 0.150, y: 0.060)), forKey: "bluePrimary")
            descriptor.setValue(NSValue(point: NSPoint(x: 0.3127, y: 0.3290)), forKey: "whitePoint")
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
        let settings = settingsClass.init()
        let modes = Self.modeList(preferred: preferred, refreshRate: refreshRate) { width, height, refresh in
            guard let modeAllocated = alloc(modeClass, NSSelectorFromString("alloc")) else { return nil }
            return initMode(modeAllocated,
                            NSSelectorFromString("initWithWidth:height:refreshRate:"),
                            UInt32(width), UInt32(height), refresh)
        }
        settings.setValue(modes, forKey: "modes")
        settings.setValue(UInt32(Self.useHiDPI(preferred) ? 1 : 0), forKey: "hiDPI")
        let applySettings = unsafeBitCast(symbol, to: FnApply.self)
        _ = applySettings(created, NSSelectorFromString("applySettings:"), settings)
        let readID = unsafeBitCast(symbol, to: FnDisplayID.self)
        var resolved = readID(created, NSSelectorFromString("displayID"))
        if resolved == 0 {
            let known = Set(before.map(\.id))
            for _ in 0..<10 {
                Thread.sleep(forTimeInterval: 0.1)
                resolved = readID(created, NSSelectorFromString("displayID"))
                if resolved != 0 { break }
                if let appeared = onlineDisplayIDs().first(where: { !known.contains($0) && CGDisplayIsBuiltin($0) == 0 }) {
                    resolved = appeared
                    break
                }
            }
        }
        displayID = resolved
        guard displayID != 0,
              displayID != originalMainID,
              !before.contains(where: { $0.id == displayID }),
              CGDisplayIsBuiltin(displayID) == 0 else {
            throw VirtualDisplayError.createFailed
        }

        // 系统会把新虚拟屏镜像到主屏上，只解除镜像不会生效。
        // 必须在同一笔配置里解开镜像、把虚拟屏挪开，并钉住主屏原来的模式和位置。
        Thread.sleep(forTimeInterval: 0.2)
        var separated = extend(beside: arrangement, snapshot: before, preset: preferred)
        if !separated {
            Thread.sleep(forTimeInterval: 0.3)
            separated = extend(beside: arrangement, snapshot: before, preset: preferred)
        }
        if !separated {
            _ = pinPhysicalDisplays(before)
            separated = CGDisplayMirrorsDisplay(displayID) == 0 && CGDisplayIsInMirrorSet(displayID) == 0
        }
        if mainModeMatches(before) {
            initialProtectionNote = protectionText(for: before)
        }
        if !separated {
            throw VirtualDisplayError.createFailed
        }
    }

    deinit {
        detachWithoutSleep()
    }

    private static func candidateSerials() -> [UInt32] {
        var serials: [UInt32] = []
        // 厂商、产品和序列号会被系统记住。序列号 1 的记录是“主屏镜像虚拟屏”，
        // 用过的序列号还会把分辨率钉死。每次启动优先换新序列号，模式表才能按当前预设生效。
        var pool: [UInt32] = []
        let pid = UInt32(truncatingIfNeeded: getpid())
        if pid >= 2 { pool.append(pid) }
        pool.append(contentsOf: [8, 4, 5, 6, 3])
        for serial in pool where serial != 1 && !serials.contains(serial) && !Self.identityTaken(serial) {
            serials.append(serial)
        }
        if serials.isEmpty { serials = [UInt32(8)] }
        return serials
    }

    private static func identityTaken(_ serial: UInt32) -> Bool {
        onlineDisplayIDs().contains {
            CGDisplayVendorNumber($0) == vendorID
                && CGDisplayModelNumber($0) == productID
                && CGDisplaySerialNumber($0) == serial
        }
    }

    @discardableResult
    func apply(_ preset: DisplayPreset, refreshRate: Double) throws -> String? {
        try guardVirtualDisplay()
        let preDetach = PhysicalDisplaySnapshot.capture(excluding: displayID)
        var restored = separateAndRestore(preDetach)
        if modeMatches(preset, refreshRate: refreshRate) {
            return restored ? protectionText(for: preDetach) : nil
        }
        let snapshot = PhysicalDisplaySnapshot.capture(excluding: displayID)
        guard let previous = CGDisplayCopyDisplayMode(displayID) else {
            throw VirtualDisplayError.modeUnavailable(preset.title)
        }
        // 先换模式表。显示配置事务会把虚拟屏打回系统记住的旧模式，所以确认换好之前不要挪位置。
        if pushModes(preferred: preset, refreshRate: refreshRate),
           waitUntilMode(preset, refreshRate: refreshRate) {
            restored = extend(beside: arrangement, snapshot: snapshot, preset: preset) || restored
            if modeMatches(preset, refreshRate: refreshRate) {
                return restored ? protectionText(for: snapshot) : nil
            }
        }
        if let target = try? mode(for: preset, refreshRate: refreshRate) {
            for attempt in 0..<3 {
                let result = transaction { config in
                    CGConfigureDisplayWithDisplayMode(config, self.displayID, target, nil)
                }
                restored = self.restoreIfDrifted(snapshot, virtualMode: target) || restored
                if modeMatches(preset, refreshRate: refreshRate) {
                    restored = extend(beside: arrangement, snapshot: snapshot, preset: preset) || restored
                    return restored ? self.protectionText(for: snapshot) : nil
                }
                if result != .success {
                    Thread.sleep(forTimeInterval: 0.4 + Double(attempt) * 0.3)
                }
            }
        }
        _ = pushSize(width: previous.width,
                     height: previous.height,
                     hiDPI: previous.pixelWidth > previous.width,
                     refreshRate: previous.refreshRate > 1 ? previous.refreshRate : refreshRate)
        _ = restoreIfDrifted(snapshot, virtualMode: nil)
        throw VirtualDisplayError.modeUnavailable(preset.title)
    }

    private func waitUntilMode(_ preset: DisplayPreset, refreshRate: Double) -> Bool {
        for _ in 0..<8 {
            if modeMatches(preset, refreshRate: refreshRate) { return true }
            Thread.sleep(forTimeInterval: 0.12)
        }
        return modeMatches(preset, refreshRate: refreshRate)
    }

    func place(_ arrangement: ScreenArrangement) throws {
        try guardVirtualDisplay()
        self.arrangement = arrangement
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

    @discardableResult
    private func pushModes(preferred: DisplayPreset, refreshRate: Double) -> Bool {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "objc_msgSend"),
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") else { return false }
        let alloc = unsafeBitCast(symbol, to: FnAlloc.self)
        let initMode = unsafeBitCast(symbol, to: FnInitMode.self)
        let settings = settingsClass.init()
        let modes = Self.modeList(preferred: preferred, refreshRate: refreshRate) { width, height, refresh in
            guard let modeAllocated = alloc(modeClass, NSSelectorFromString("alloc")) else { return nil }
            return initMode(modeAllocated,
                            NSSelectorFromString("initWithWidth:height:refreshRate:"),
                            UInt32(width), UInt32(height), refresh)
        }
        settings.setValue(modes, forKey: "modes")
        let hidpi = Self.useHiDPI(preferred)
        settings.setValue(UInt32(hidpi ? 1 : 0), forKey: "hiDPI")
        if (display as? NSObject)?.responds(to: NSSelectorFromString("setHiDPI:")) == true {
            let setHiDPI = unsafeBitCast(symbol, to: FnSetUInt.self)
            setHiDPI(display, NSSelectorFromString("setHiDPI:"), UInt32(hidpi ? 1 : 0))
        }
        let applySettings = unsafeBitCast(symbol, to: FnApply.self)
        return applySettings(display, NSSelectorFromString("applySettings:"), settings)
    }

    @discardableResult
    private func pushSize(width: Int, height: Int, hiDPI: Bool, refreshRate: Double) -> Bool {
        guard width > 0, height > 0,
              let symbol = dlsym(dlopen(nil, RTLD_NOW), "objc_msgSend"),
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") else { return false }
        let alloc = unsafeBitCast(symbol, to: FnAlloc.self)
        let initMode = unsafeBitCast(symbol, to: FnInitMode.self)
        guard let modeAllocated = alloc(modeClass, NSSelectorFromString("alloc")),
              let mode = initMode(modeAllocated,
                                  NSSelectorFromString("initWithWidth:height:refreshRate:"),
                                  UInt32(width), UInt32(height), refreshRate) else { return false }
        let settings = settingsClass.init()
        settings.setValue([mode], forKey: "modes")
        settings.setValue(UInt32(hiDPI ? 1 : 0), forKey: "hiDPI")
        let applySettings = unsafeBitCast(symbol, to: FnApply.self)
        return applySettings(display, NSSelectorFromString("applySettings:"), settings)
    }

    /// HiDPI 下宽高是点大小，系统还会提供 2× 帧缓冲。2× 超过 2048×1536 时主屏会被硬件镜像锁住。
    private static func useHiDPI(_ preset: DisplayPreset) -> Bool {
        preset.pixelWidth == preset.pointWidth * 2
            && preset.pixelHeight == preset.pointHeight * 2
            && preset.pixelWidth <= maxPixelsWide
            && preset.pixelHeight <= maxPixelsHigh
    }

    private static func modeList(preferred: DisplayPreset,
                                 refreshRate: Double,
                                 make: (Int, Int, Double) -> AnyObject?) -> [AnyObject] {
        let hidpi = useHiDPI(preferred)
        guard preferred.pixelWidth <= maxPixelsWide, preferred.pixelHeight <= maxPixelsHigh else { return [] }
        let width = hidpi ? preferred.pointWidth : preferred.pixelWidth
        let height = hidpi ? preferred.pointHeight : preferred.pixelHeight
        // 只登记当前这一档。把更大的点尺寸留在列表里时，系统会继续用旧模式，切换不生效。
        return orderedRates(refreshRate).compactMap { make(width, height, $0) }
    }

    private func modeMatches(_ preset: DisplayPreset, refreshRate: Double) -> Bool {
        guard let current = CGDisplayCopyDisplayMode(displayID) else { return false }
        let pointMatch = current.width == preset.pointWidth && current.height == preset.pointHeight
        let pixelMatch = current.pixelWidth == preset.pixelWidth && current.pixelHeight == preset.pixelHeight
        let retinaMatch = current.pixelWidth == preset.pointWidth * 2 && current.pixelHeight == preset.pointHeight * 2
        guard pointMatch && (pixelMatch || retinaMatch) else { return false }
        if current.refreshRate <= 0 { return true }
        return abs(current.refreshRate - refreshRate) < 1.5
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
            self.removeVirtualFromMirrorSet(config)
            CGConfigureDisplayOrigin(config, self.displayID,
                                     Int32(origin.x.rounded()),
                                     Int32(origin.y.rounded()))
            for item in snapshot where item.id != self.displayID {
                CGConfigureDisplayWithDisplayMode(config, item.id, item.mode, nil)
                CGConfigureDisplayOrigin(config, item.id,
                                         Int32(item.origin.x.rounded()),
                                         Int32(item.origin.y.rounded()))
            }
        }
    }

    /// 解开硬件镜像，并把虚拟屏放到主屏旁边。解开的那一笔不能淡出，也不能同时垂直居中。
    private func extend(beside arrangement: ScreenArrangement,
                        snapshot: [PhysicalDisplaySnapshot],
                        preset: DisplayPreset) -> Bool {
        guard let anchor = anchorDisplay(in: snapshot) else { return false }
        let size = CGSize(width: preset.pointWidth, height: preset.pointHeight)
        let origin = arrangement.origin(virtualSize: size,
                                        main: CGRect(origin: anchor.origin, size: anchor.size))
        // 虚拟屏刚创建时是主屏的硬件镜像主屏。这一笔里如果同时做淡出或垂直居中，
        // CGCompleteDisplayConfiguration 会返回 1006，整笔配置被丢弃，镜像继续占着主屏。
        // 先贴着主屏原边缘解开，成功后再单独挪到用户选的排列位置。
        let parked = CGPoint(x: anchor.origin.x + anchor.size.width, y: anchor.origin.y)
        let broke = complete(fade: false) { config in
            self.removeVirtualFromMirrorSet(config)
            CGConfigureDisplayOrigin(config, self.displayID,
                                     Int32(parked.x.rounded()),
                                     Int32(parked.y.rounded()))
            self.pin(snapshot, config: config)
        }
        guard broke == .success,
              CGDisplayMirrorsDisplay(displayID) == 0,
              CGDisplayIsInMirrorSet(displayID) == 0 else {
            return false
        }
        if abs(origin.x - parked.x) > 1 || abs(origin.y - parked.y) > 1 {
            _ = complete(fade: false) { config in
                CGConfigureDisplayOrigin(config, self.displayID,
                                         Int32(origin.x.rounded()),
                                         Int32(origin.y.rounded()))
                self.pin(snapshot, config: config)
            }
            if CGDisplayMirrorsDisplay(displayID) != 0 || CGDisplayIsInMirrorSet(displayID) != 0 {
                _ = complete(fade: false) { config in
                    self.removeVirtualFromMirrorSet(config)
                    CGConfigureDisplayOrigin(config, self.displayID,
                                             Int32(parked.x.rounded()),
                                             Int32(parked.y.rounded()))
                    self.pin(snapshot, config: config)
                }
            }
        }
        return CGDisplayMirrorsDisplay(displayID) == 0 && CGDisplayIsInMirrorSet(displayID) == 0
    }

    private func pin(_ snapshot: [PhysicalDisplaySnapshot], config: CGDisplayConfigRef?) {
        for item in snapshot where item.id != displayID {
            CGConfigureDisplayWithDisplayMode(config, item.id, item.mode, nil)
            CGConfigureDisplayOrigin(config, item.id,
                                     Int32(item.origin.x.rounded()),
                                     Int32(item.origin.y.rounded()))
        }
    }

    private func pinPhysicalDisplays(_ snapshot: [PhysicalDisplaySnapshot]) -> CGError {
        transaction { config in
            for item in snapshot where item.id != self.displayID {
                CGConfigureDisplayWithDisplayMode(config, item.id, item.mode, nil)
                CGConfigureDisplayOrigin(config, item.id,
                                         Int32(item.origin.x.rounded()),
                                         Int32(item.origin.y.rounded()))
            }
        }
    }

    private func mainModeMatches(_ snapshot: [PhysicalDisplaySnapshot]) -> Bool {
        guard let anchor = anchorDisplay(in: snapshot),
              let current = CGDisplayCopyDisplayMode(anchor.id) else { return false }
        return sameMode(current, anchor.mode)
    }

    private func detachWithoutSleep() {
        guard displayID != 0, isCoupledWithPhysicalDisplay() else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayFadeEffect(config, 0, 0, 0, 0, 0)
        removeVirtualFromMirrorSet(config)
        _ = CGCompleteDisplayConfiguration(config, .forSession)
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

    private func complete(fade: Bool, _ body: (CGDisplayConfigRef?) -> Void) -> CGError {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else {
            return .failure
        }
        if fade {
            CGConfigureDisplayFadeEffect(config, 0, 0, 0, 0, 0)
        }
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
                        && ($0.pixelWidth == preset.pixelWidth || $0.pixelWidth == preset.pointWidth * 2)
                        && ($0.pixelHeight == preset.pixelHeight || $0.pixelHeight == preset.pointHeight * 2)
                        && abs($0.refreshRate - refreshRate) < 1.5
                }) { return exact }
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw VirtualDisplayError.modeUnavailable(preset.title)
    }
}
