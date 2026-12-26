// Hardware brightness via DDC/CI, Apple Silicon only.
// Transport selection adapted from waydabber/m1ddc (MIT), commit 04d9497.
// See THIRD_PARTY_NOTICES.md. Uses private IOKit/CoreDisplay APIs.
import CoreGraphics
import IOKit
import Darwin

// Resolve C ABI symbols dynamically; missing private APIs produce an explicit error.
final class DisplayAPI {
    typealias DisplayInfo = @convention(c) (UInt32) -> Unmanaged<CFDictionary>?
    typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    typealias Transfer = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> Int32
    let displayInfo: DisplayInfo
    let create: Create
    let read: Transfer
    let write: Transfer
    private let coreDisplay: UnsafeMutableRawPointer
    private let ioKit: UnsafeMutableRawPointer

    init() throws {
        guard let core = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY) else {
            throw BrightnessError("无法加载 CoreDisplay")
        }
        guard let io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else {
            dlclose(core)
            throw BrightnessError("无法加载 IOKit")
        }
        guard let info = dlsym(core, "CoreDisplay_DisplayCreateInfoDictionary"),
              let make = dlsym(io, "IOAVServiceCreateWithService"),
              let read = dlsym(io, "IOAVServiceReadI2C"),
              let write = dlsym(io, "IOAVServiceWriteI2C") else {
            dlclose(core); dlclose(io)
            throw BrightnessError("当前 macOS 缺少 DDC 所需接口")
        }
        coreDisplay = core; ioKit = io
        displayInfo = unsafeBitCast(info, to: DisplayInfo.self)
        create = unsafeBitCast(make, to: Create.self)
        self.read = unsafeBitCast(read, to: Transfer.self)
        self.write = unsafeBitCast(write, to: Transfer.self)
    }

    deinit { dlclose(coreDisplay); dlclose(ioKit) }
}

private func registryProperty(_ entry: io_registry_entry_t, _ key: String) -> CFTypeRef? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

final class DDCDisplay {
    private let api: DisplayAPI
    private let service: CFTypeRef
    private let address: UInt32

    init(displayID: CGDirectDisplayID, api: DisplayAPI) throws {
        self.api = api
        guard let info = api.displayInfo(displayID)?.takeRetainedValue() as? [String: Any],
              let location = info["IODisplayLocation"] as? String else {
            throw BrightnessError("无法定位显示器 DDC 服务")
        }
        let adapter = IORegistryEntryCopyFromPath(kIOMainPortDefault, location as CFString)
        guard adapter != 0 else { throw BrightnessError("显示器已断开") }
        defer { IOObjectRelease(adapter) }
        var adapterID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(adapter, &adapterID) == KERN_SUCCESS else {
            throw BrightnessError("无法读取显示器设备标识")
        }
        var iterator: io_iterator_t = 0
        guard IORegistryCreateIterator(kIOMainPortDefault, kIOServicePlane,
                                      IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else {
            throw BrightnessError("无法枚举显示器服务")
        }
        defer { IOObjectRelease(iterator) }
        var matches = false
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            if IOObjectConformsTo(entry, "IOMobileFramebuffer") != 0 {
                var entryID: UInt64 = 0
                matches = IORegistryEntryGetRegistryEntryID(entry, &entryID) == KERN_SUCCESS && entryID == adapterID
                continue
            }
            guard matches, IOObjectConformsTo(entry, "DCPAVServiceProxy") != 0,
                  registryProperty(entry, "Location") as? String == "External",
                  let service = api.create(kCFAllocatorDefault, entry)?.takeRetainedValue() else { continue }
            var parent: io_registry_entry_t = 0
            var isHDMIBridge = false
            if IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS {
                isHDMIBridge = registryProperty(parent, "EPICProviderClass") as? String == "AppleDCPMCDP29XX"
                IOObjectRelease(parent)
            }
            self.service = service
            // M1's built-in HDMI bridge routes DDC at 0xB7, ordinary DP uses 0x37.
            address = isHDMIBridge ? 0xb7 : 0x37
            return
        }
        throw BrightnessError("此连接没有可用的 DDC 通路")
    }

    private func send(_ packet: [UInt8]) throws {
        var packet = packet
        for _ in 0..<2 {
            usleep(10_000)
            let result = packet.withUnsafeMutableBytes {
                api.write(service, address, 0x51, $0.baseAddress!, UInt32($0.count))
            }
            guard result == 0 else { throw BrightnessError("DDC 写入失败：\(result)") }
        }
    }

    func brightness() throws -> Brightness {
        var lastError: Error = BrightnessError("DDC 读取失败")
        for _ in 0..<3 {
            do {
                try send(brightnessPacket(value: nil))
                usleep(50_000)
                var bytes = [UInt8](repeating: 0, count: 12)
                let result = bytes.withUnsafeMutableBytes {
                    api.read(service, address, 0x51, $0.baseAddress!, UInt32($0.count))
                }
                guard result == 0 else { throw BrightnessError("DDC 读取失败：\(result)") }
                return try decodeBrightness(bytes)
            } catch { lastError = error; usleep(30_000) }
        }
        throw lastError
    }

    @discardableResult
    func setBrightness(_ value: UInt16) throws -> Brightness {
        try send(brightnessPacket(value: value))
        usleep(50_000)
        let actual = try brightness()
        guard actual.current == value else {
            throw BrightnessError("亮度写入后读回不一致，请检查显示器模式是否允许调节亮度")
        }
        return actual
    }
}
