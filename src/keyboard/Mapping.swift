import Foundation
import IOKit.hid
import IOKit.hidsystem

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

typealias Mapping = [String: UInt64]
let srcKey = kIOHIDKeyboardModifierMappingSrcKey
let dstKey = kIOHIDKeyboardModifierMappingDstKey
let caps: UInt64 = 0x700000039
let f18: UInt64 = 0x70000006d
let layerMap: Mapping = [srcKey: caps, dstKey: f18]

struct Device {
    let id: UInt64
    let name: String
    let transport: String
    let isVirtual: Bool
    let read: () throws -> [Mapping]
    let write: ([Mapping]) throws -> Void

    var physical: Bool {
        !isVirtual && ["SPI", "FIFO", "USB", "Bluetooth", "Bluetooth Low Energy", "I2C"].contains(transport)
    }
}

func keyboards() throws -> [Device] {
    let client = IOHIDEventSystemClientCreateSimpleClient(nil)
    guard let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient]
    else { throw Failure("无法枚举键盘服务") }
    return try services.compactMap { service in
        guard IOHIDServiceClientConformsTo(service, 1, 6) != 0 else { return nil }
        guard let id = IOHIDServiceClientGetRegistryID(service) as? NSNumber
        else { throw Failure("键盘服务缺少 ID") }
        let name = IOHIDServiceClientCopyProperty(service, "Product" as CFString) as? String ?? "Keyboard"
        let transport = IOHIDServiceClientCopyProperty(service, "Transport" as CFString) as? String ?? "-"
        let isVirtual = IOHIDServiceClientCopyProperty(service, kIOHIDVirtualHIDevice as CFString) as? Bool ?? false
        let key = kIOHIDUserKeyUsageMapKey as CFString
        return Device(id: id.uint64Value, name: name, transport: transport, isVirtual: isVirtual, read: { [client] in
            // Service handles depend on the client, including after keyboards() returns.
            defer { withExtendedLifetime(client) {} }
            guard let value = IOHIDServiceClientCopyProperty(service, key) else { return [] }
            guard let mappings = value as? [Mapping],
                  mappings.allSatisfy({ $0[srcKey] != nil && $0[dstKey] != nil })
            else { throw Failure("\(name) 的 UserKeyMapping 格式未知，保留原状") }
            return mappings
        }, write: { [client] mappings in
            defer { withExtendedLifetime(client) {} }
            guard IOHIDServiceClientSetProperty(service, key, mappings as CFArray)
            else { throw Failure("\(name) 写入映射失败，请检查输入监控权限") }
        })
    }
}

// Record ownership before writing. IDs are valid only within a single system boot.
// Keep unrelated entries, including ones added by other software during this session.
final class MappingSession {
    struct Record: Codable {
        let boot: String
        var devices: Set<UInt64>
    }
    private let url: URL
    private var record: Record

    init(url: URL, boot: String) throws {
        self.url = url
        record = Record(boot: boot, devices: [])
        if FileManager.default.fileExists(atPath: url.path) {
            let previous = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
            if previous.boot == boot { record = previous }
        }
    }

    private func save() throws {
        try JSONEncoder().encode(record).write(to: url, options: .atomic)
    }

    func apply(_ devices: [Device]) throws {
        let targets = devices.filter(\.physical)
        guard !targets.isEmpty else { throw Failure("未发现可用的物理键盘") }
        for device in targets {
            let current = try device.read()
            // Exempt exactly one owned entry. Other mappings can change between polls.
            let owned = record.devices.contains(device.id) ? current.firstIndex(of: layerMap) : nil
            for index in current.indices where index != owned {
                let values = current[index].values
                if values.contains(caps) || values.contains(f18) {
                    throw Failure("\(device.name) 已有 CapsLock 或 F18 映射，停止以避免冲突")
                }
            }
            if owned != nil { continue }
            if record.devices.insert(device.id).inserted { try save() }
            try device.write(current + [layerMap])
            guard try device.read() == current + [layerMap] else {
                throw Failure("\(device.name) 的映射读回不一致，请检查权限")
            }
        }
    }

    func restore(_ devices: [Device]) throws {
        var errors = [String]()
        for device in devices where record.devices.contains(device.id) {
            do {
                var current = try device.read()
                if let i = current.firstIndex(of: layerMap) {
                    current.remove(at: i)
                    try device.write(current)
                    guard try device.read() == current else { throw Failure("\(device.name) 恢复检查失败") }
                }
                record.devices.remove(device.id)
            } catch { errors.append(String(describing: error)) }
        }
        // An absent service has lost its mapping. Keep failed devices for a recovery attempt.
        record.devices.formIntersection(devices.map(\.id))
        if record.devices.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        } else { try save() }
        if !errors.isEmpty { throw Failure(errors.joined(separator: "，")) }
    }
}

func toggleCapsLock() throws {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
    guard service != 0 else { throw Failure("找不到 IOHIDSystem") }
    defer { IOObjectRelease(service) }
    var connection: io_connect_t = 0
    guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connection) == KERN_SUCCESS
    else { throw Failure("无法打开 IOHIDSystem") }
    defer { IOServiceClose(connection) }
    let selector = Int32(kIOHIDCapsLockState)
    var old = false
    var actual = false
    guard IOHIDGetModifierLockState(connection, selector, &old) == KERN_SUCCESS,
          IOHIDSetModifierLockState(connection, selector, !old) == KERN_SUCCESS,
          IOHIDGetModifierLockState(connection, selector, &actual) == KERN_SUCCESS, actual != old
    else { throw Failure("切换大写锁定失败") }
    print("大写锁定已\(actual ? "开启" : "关闭")")
}
