struct BrightnessError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

struct Brightness: Equatable, Codable {
    let current: UInt16
    let maximum: UInt16

    var percentage: Int {
        guard maximum > 0 else { return 0 }
        return min(100, max(0, Int((Double(current) / Double(maximum) * 100).rounded())))
    }

    func adjusted(direction: Int) -> UInt16 {
        let step = max(1, Int((Double(maximum) * 0.05).rounded()))
        return UInt16(min(Int(maximum), max(0, Int(current) + direction * step)))
    }
}

func decodeBrightness(_ bytes: [UInt8]) throws -> Brightness {
    guard bytes.count >= 11,
          bytes[0] == 0x6e, bytes[1] == 0x88, bytes[2] == 0x02,
          bytes[3] == 0, bytes[4] == 0x10,
          bytes.prefix(11).reduce(UInt8(0x50), ^) == 0 else {
        throw BrightnessError("显示器没有返回有效的 DDC 亮度响应，请检查 DDC/CI 设置")
    }
    let maximum = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
    let current = UInt16(bytes[8]) << 8 | UInt16(bytes[9])
    guard maximum > 0, current <= maximum else {
        throw BrightnessError("显示器返回的亮度范围无效")
    }
    return Brightness(current: current, maximum: maximum)
}

func brightnessPacket(value: UInt16?) -> [UInt8] {
    var bytes: [UInt8]
    // Both Get VCP and Set VCP checksums include destination (0x6e) and source (0x51).
    let seed: UInt8 = 0x6e ^ 0x51
    if let value {
        bytes = [0x84, 0x03, 0x10, UInt8(value >> 8), UInt8(value & 0xff)]
    } else {
        bytes = [0x82, 0x01, 0x10]
    }
    bytes.append(bytes.reduce(seed, ^))
    return bytes
}
