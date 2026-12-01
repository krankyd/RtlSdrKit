// Copyright 2026 the RtlSdrKit authors. Licensed under the Apache License, Version 2.0 (see LICENSE).

import Foundation

/// A register-level model of an RTL2832U dongle with an R820T (I2C 0x34) or R828D (0x74) tuner.
public final class MockRtlDongle: RtlUsbTransport, @unchecked Sendable {
    public let tunerAddress: Int
    public let manufacturer: String?
    public let product: String?
    public var sys: [Int: Int] = [0x3001: 0xff, 0x3003: 0, 0x3004: 0xff]
    public var usbRegs: [Int: [UInt8]] = [:]
    public var demod: [String: [UInt8]] = [:]            // "page:addr" -> last bytes written
    public var demodLog: [(Int, Int, [UInt8])] = []
    public var tuner = [UInt8](repeating: 0, count: 0x20)
    public var i2cPointer = 0
    public var i2cOpen = false
    public var writesWhileClosed = 0
    public var closed = false
    public var vcoFineTune: UInt8

    public init(tunerAddress: Int, blogV4: Bool = false) {
        self.tunerAddress = tunerAddress
        manufacturer = blogV4 ? "RTLSDRBlog" : "Realtek"
        product = blogV4 ? "Blog V4" : "RTL2838UHIDIR"
        vcoFineTune = tunerAddress == 0x34 ? 2 : 1          // equal to each tuner's reference: no divider nudge
        tuner[0] = 0x96            // sent bit-reversed, so the driver sees the ID 0x69 on the wire
    }

    private static func reversed(_ b: UInt8) -> UInt8 {
        var v = b, r: UInt8 = 0
        for _ in 0..<8 { r = (r << 1) | (v & 1); v >>= 1 }
        return r
    }

    public func controlOut(value: UInt16, index: UInt16, data: [UInt8]) throws {
        let block = Int(index & ~0x10)
        switch block {
        case 0x100: usbRegs[Int(value)] = data
        case 0x200: sys[Int(value)] = Int(data[0])
        case 0x600:
            guard Int(value) == tunerAddress else { throw RtlSdrError.usb("no I2C device at \(value)") }
            if !i2cOpen { writesWhileClosed += 1 }
            i2cPointer = Int(data[0])
            for (k, v) in data.dropFirst().enumerated() where i2cPointer + k < tuner.count { tuner[i2cPointer + k] = v }
        default:
            let addr = Int(value >> 8)
            demod["\(block):\(addr)"] = data
            demodLog.append((block, addr, data))
            if block == 1 && addr == 1 { i2cOpen = data[0] & 0x08 != 0 }
        }
    }

    public func controlIn(value: UInt16, index: UInt16, length: Int) throws -> [UInt8] {
        switch Int(index) {
        case 0x200: return [UInt8(sys[Int(value)] ?? 0)]
        case 0x600:
            guard Int(value) == tunerAddress else { throw RtlSdrError.usb("no I2C device at \(value)") }
            // Status bytes: [2] bit 6 = PLL locked; [4] = VCO fine tune (bits 5:4) and filter calibration code (bits 3:0).
            var status = tuner
            status[2] = 0x40
            status[4] = (vcoFineTune << 4) | 0x05
            return (0..<length).map { Self.reversed(status[min(i2cPointer + $0, status.count - 1)]) }
        default: return [UInt8](repeating: 0, count: length)
        }
    }

    public func bulkIn(length: Int) throws -> [UInt8] { (0..<length).map { UInt8($0 % 256) } }
    public func close() { closed = true }
}

