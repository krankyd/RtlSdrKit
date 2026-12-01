// RTL-SDR (RTL2832U + R820T/R820T2/R828D, including the RTL-SDR Blog V4) driver in Swift.
//
// Ported from webrtlsdr (https://github.com/jtarrio/webrtlsdr), src/rtlsdr/{rtlcom,rtl2832u,r8xx,r820t,r828d}.ts:
//   Copyright 2024 Jacobo Tarrio Barreiro. All rights reserved.
//   Copyright 2013 Google Inc. All rights reserved.
//   Licensed under the Apache License, Version 2.0 (http://www.apache.org/licenses/LICENSE-2.0).
// Changes: translated from TypeScript to Swift, made synchronous over an abstract USB transport, restructured
// into one tuner class. This file is licensed under the Apache License, Version 2.0 (see LICENSE and NOTICE);
// it is distributed "AS IS", without warranties or conditions of any kind.

import Foundation

/// The four USB operations the driver needs. Implemented on libusb for real dongles and by a mock in tests.
/// All control transfers are vendor requests to the device with bRequest 0.
public protocol RtlUsbTransport: AnyObject, Sendable {
    func controlOut(value: UInt16, index: UInt16, data: [UInt8]) throws
    func controlIn(value: UInt16, index: UInt16, length: Int) throws -> [UInt8]
    /// Reads up to `length` bytes from bulk endpoint 1 (IN).
    func bulkIn(length: Int) throws -> [UInt8]
    var manufacturer: String? { get }
    var product: String? { get }
    func close()
}

public enum RtlSdrError: LocalizedError {
    case usb(String)
    case unsupportedTuner
    case pllNotLocked
    public var errorDescription: String? {
        switch self {
        case .usb(let s): "RTL-SDR: \(s)"
        case .unsupportedTuner: "This RTL-SDR dongle has a tuner chip that isn't supported yet (R820T, R820T2 and R828D are supported)."
        case .pllNotLocked: "RTL-SDR: the tuner couldn't lock on that frequency."
        }
    }
}

/// Low-level register access on an RTL2832U-based dongle.
final class RtlCom {
    private static let writeFlag: UInt16 = 0x10
    let usb: RtlUsbTransport
    init(_ usb: RtlUsbTransport) { self.usb = usb }

    var isBlogV4: Bool { usb.manufacturer == "RTLSDRBlog" && usb.product == "Blog V4" }

    private func bytes(_ value: Int, _ length: Int, bigEndian: Bool = false) -> [UInt8] {
        let v = UInt32(truncatingIfNeeded: value)
        let le = (0..<length).map { UInt8((v >> (8 * UInt32($0))) & 0xFF) }
        return bigEndian ? le.reversed() : le
    }
    private func number(_ b: [UInt8]) -> Int { b.enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) } }

    func setUsbReg(_ address: Int, _ value: Int, _ length: Int) throws {
        try usb.controlOut(value: UInt16(address), index: 0x100 | Self.writeFlag, data: bytes(value, length))
    }
    func setSysReg(_ address: Int, _ value: Int) throws {
        try usb.controlOut(value: UInt16(address), index: 0x200 | Self.writeFlag, data: bytes(value, 1))
    }
    func getSysReg(_ address: Int) throws -> Int { number(try usb.controlIn(value: UInt16(address), index: 0x200, length: 1)) }

    /// Writes a demodulator register (big-endian value), then reads the status register as the chip expects.
    @discardableResult
    func setDemodReg(_ page: Int, _ addr: Int, _ value: Int, _ length: Int) throws -> Int {
        try usb.controlOut(value: UInt16((addr << 8) | 0x20), index: UInt16(page) | Self.writeFlag, data: bytes(value, length, bigEndian: true))
        return number(try usb.controlIn(value: 0x0120, index: 0x0a, length: 1))
    }

    func getI2CReg(_ addr: Int, _ reg: Int) throws -> Int {
        try usb.controlOut(value: UInt16(addr), index: 0x600 | Self.writeFlag, data: [UInt8(reg)])
        return number(try usb.controlIn(value: UInt16(addr), index: 0x600, length: 1))
    }
    func setI2CReg(_ addr: Int, _ reg: Int, _ value: Int) throws {
        try usb.controlOut(value: UInt16(addr), index: 0x600 | Self.writeFlag, data: [UInt8(reg), UInt8(truncatingIfNeeded: value)])
    }
    func getI2CRegBuffer(_ addr: Int, _ reg: Int, _ length: Int) throws -> [UInt8] {
        try usb.controlOut(value: UInt16(addr), index: 0x600 | Self.writeFlag, data: [UInt8(reg)])
        return try usb.controlIn(value: UInt16(addr), index: 0x600, length: length)
    }
    /// The I2C bridge takes at most 8 bytes per message: register number + up to 7 values.
    func setI2CRegBuffer(_ addr: Int, _ reg: Int, _ values: [UInt8]) throws {
        var i = 0
        while i < values.count {
            let chunk = Array(values[i..<min(values.count, i + 7)])
            try usb.controlOut(value: UInt16(addr), index: 0x600 | Self.writeFlag, data: [UInt8(reg + i)] + chunk)
            i += 7
        }
    }

    func setGpioOutput(_ gpio: Int) throws {
        let bit = 1 << gpio
        try setSysReg(0x3004, try getSysReg(0x3004) & ~bit)     // SYS_GPIO_DIR: clear = output
        try setSysReg(0x3003, try getSysReg(0x3003) | bit)      // SYS_GPIO_OUT_EN
    }
    func setGpioBit(_ gpio: Int, _ on: Bool) throws {
        let bit = 1 << gpio
        let r = try getSysReg(0x3001)                           // SYS_GPIO_OUT_VAL
        try setSysReg(0x3001, on ? r | bit : r & ~bit)
    }

    /// The tuner sits behind an I2C repeater that is normally closed to keep bus noise out of the signal.
    func openI2C() throws { try setDemodReg(1, 1, 0x18, 1) }
    func closeI2C() throws { try setDemodReg(1, 1, 0x10, 1) }
}

/// Rafael Micro R820T / R820T2 / R828D tuners.
final class R8xxTuner {
    /// (from MHz, open drain, RF mux + tracking filter, tracking-filter corner settings)
    typealias MuxConfig = (Double, Int, Int, Int)
    static let standardMux: [MuxConfig] = [
        (0, 0b1000, 0b00000010, 0b11011111), (50, 0b1000, 0b00000010, 0b10111110), (55, 0b1000, 0b00000010, 0b10001011),
        (60, 0b1000, 0b00000010, 0b01111011), (65, 0b1000, 0b00000010, 0b01101001), (70, 0b1000, 0b00000010, 0b01011000),
        (75, 0b0000, 0b00000010, 0b01000100), (90, 0b0000, 0b00000010, 0b00110100), (110, 0b0000, 0b00000010, 0b00100100),
        (140, 0b0000, 0b00000010, 0b00010100), (180, 0b0000, 0b00000010, 0b00010011), (250, 0b0000, 0b00000010, 0b00010001),
        (280, 0b0000, 0b00000010, 0b00000000), (310, 0b0000, 0b01000001, 0b00000000), (588, 0b0000, 0b01000000, 0b00000000),
    ]
    /// RTL-SDR Blog V4: its three inputs (HF via upconverter, VHF, UHF) need different switch settings per band.
    static let blogV4Mux: [MuxConfig] = [
        (0, 0b0000, 0b00000010, 0b11011111), (2.2, 0b1000, 0b00000010, 0b11011111), (50, 0b1000, 0b00000010, 0b10111110),
        (55, 0b1000, 0b00000010, 0b10001011), (60, 0b1000, 0b00000010, 0b01111011), (65, 0b1000, 0b00000010, 0b01101001),
        (70, 0b1000, 0b00000010, 0b01011000), (75, 0b1000, 0b00000010, 0b01000100), (85, 0b0000, 0b00000010, 0b01000100),
        (90, 0b0000, 0b00000010, 0b00110100), (110, 0b0000, 0b00000010, 0b00100100), (112, 0b1000, 0b00000010, 0b00100100),
        (140, 0b1000, 0b00000010, 0b00010100), (172, 0b0000, 0b00000010, 0b00010100), (180, 0b0000, 0b00000010, 0b00010011),
        (242, 0b1000, 0b00000010, 0b00010011), (250, 0b1000, 0b00000010, 0b00010001), (280, 0b1000, 0b00000010, 0b00000000),
        (310, 0b1000, 0b01000001, 0b00000000), (588, 0b1000, 0b01000000, 0b00000000),
    ]
    static let xtal = 28_800_000
    /// The tuner's low intermediate frequency; the RTL2832U's digital down-converter removes it.
    static let ifFrequency = 3_570_000
    /// Initial values of registers 0x05...0x1f.
    static let initialRegisters: [UInt8] = [
        0b10000011, 0b00110010, 0b01110101, 0b11000000, 0b01000000, 0b11010110, 0b01101100, 0b11110101, 0b01100011,
        0b01110101, 0b01101000, 0b01100100, 0b10000011, 0b10000000, 0b00000000, 0b00001111, 0b00000000, 0b11000000,
        0b00110000, 0b01001000, 0b11001100, 0b01100000, 0b00000000, 0b01010100, 0b10101110, 0b01001010, 0b11000000,
    ]
    private static let bitReverse: [UInt8] = [0x0, 0x8, 0x4, 0xc, 0x2, 0xa, 0x6, 0xe, 0x1, 0x9, 0x5, 0xd, 0x3, 0xb, 0x7, 0xf]

    enum Kind { case r820t, r828d }
    let kind: Kind
    let isBlogV4: Bool
    private let com: RtlCom
    private let i2c: Int
    private let mux: [MuxConfig]
    private let vcoPowerRef: Int
    private var xtalFreq = Double(R8xxTuner.xtal)
    private(set) var hasPllLock = false
    private(set) var shadow = R8xxTuner.initialRegisters
    private var input = -1

    var name: String { kind == .r820t ? "R820T" : (isBlogV4 ? "R828D (RTL-SDR Blog V4)" : "R828D") }
    var intermediateFrequency: Int { Self.ifFrequency }
    /// Below this, a plain dongle needs direct sampling; the Blog V4's upconverter covers it.
    var minimumFrequency: Double { kind == .r828d && isBlogV4 ? 0 : Double(Self.xtal) }

    /// The chip answers 0x69 at register 0.
    static func isPresent(_ com: RtlCom, i2c: Int) -> Bool {
        var found = false
        try? com.openI2C()
        if let v = try? com.getI2CReg(i2c, 0) { found = v == 0x69 }
        try? com.closeI2C()
        return found
    }

    /// Detects and starts whichever supported tuner is fitted.
    static func detect(_ com: RtlCom) throws -> R8xxTuner {
        let tuner: R8xxTuner
        if isPresent(com, i2c: 0x34) { tuner = R8xxTuner(com, kind: .r820t, blogV4: false) }
        else if isPresent(com, i2c: 0x74) { tuner = R8xxTuner(com, kind: .r828d, blogV4: com.isBlogV4) }
        else { throw RtlSdrError.unsupportedTuner }
        try tuner.open()
        return tuner
    }

    private init(_ com: RtlCom, kind: Kind, blogV4: Bool) {
        self.com = com
        self.kind = kind
        isBlogV4 = blogV4
        i2c = kind == .r820t ? 0x34 : 0x74
        mux = kind == .r828d && blogV4 ? Self.blogV4Mux : Self.standardMux
        vcoPowerRef = kind == .r820t ? 2 : 1
    }

    func setXtalFrequency(_ f: Double) { xtalFreq = f }

    func open() throws {
        try com.setDemodReg(1, 0xb1, 0b00011010, 1)     // low-IF input, DC and IQ estimation/compensation
        try com.setDemodReg(0, 0x08, 0b01001101, 1)     // tuner IF arrives on the Q ADC
        try com.setDemodReg(1, 0x15, 0b00000001, 1)     // inverted spectrum (lower-sideband mixing)
        try com.openI2C()
        shadow = Self.initialRegisters
        try com.setI2CRegBuffer(i2c, 5, shadow)
        Thread.sleep(forTimeInterval: 0.005)
        try initElectronics()
        try com.closeI2C()
        input = -1
    }

    func close() throws {
        try com.openI2C()
        for (reg, value) in [(0x06, 0b10110001), (0x05, 0b10110011), (0x07, 0b00111010), (0x08, 0b01000000), (0x09, 0b11000000),
                             (0x0a, 0b00111010), (0x0c, 0b00110101), (0x0f, 0b01101000), (0x11, 0b00000011), (0x17, 0b11110100),
                             (0x19, 0b00001100)] {
            try writeMask(reg, value, 0xff)
        }
        try com.closeI2C()
    }

    /// Tunes to `freq` Hz; returns the frequency actually set. (I2C must be open.)
    func setFrequency(_ freq: Double) throws -> Double {
        guard kind == .r828d else { return try tune(freq) }
        var upconvert = 0.0
        if isBlogV4 && freq < 28_800_000 { upconvert = 28_800_000 }
        let actual = try tune(freq + upconvert)
        if isBlogV4 {
            // Blog V4 inputs: 2 = HF (upconverted, cable 2), 1 = VHF (cable 1), 0 = UHF (air).
            let wanted = freq < 28_800_000 ? 2 : (freq < 250_000_000 ? 1 : 0)
            if input != wanted {
                input = wanted
                switch wanted {
                case 0: try writeMask(0x06, 0x00, 0x08); try writeMask(0x05, 0x00, 0x60)
                case 1: try writeMask(0x06, 0x00, 0x08); try writeMask(0x05, 0x60, 0x60)
                default: try writeMask(0x06, 0x08, 0x08); try writeMask(0x05, 0x20, 0x60)
                }
                // GPIO 5 switches the HF upconverter (active low).
                try com.setGpioOutput(5)
                try com.setGpioBit(5, wanted != 2)
            }
        } else {
            let wanted = freq > 345_000_000 ? 0 : 1
            if input != wanted { input = wanted; try writeMask(0x05, wanted == 0 ? 0x00 : 0x60, 0x60) }
        }
        return actual - upconvert
    }

    private func tune(_ freq: Double) throws -> Double {
        try setMux(freq + Double(Self.ifFrequency))
        return try setPll(freq + Double(Self.ifFrequency)) - Double(Self.ifFrequency)
    }

    func setAutoGain() throws {
        try writeMask(0x05, 0b00000000, 0b00010000)     // LNA automatic
        try writeMask(0x07, 0b00010000, 0b00010000)     // mixer automatic
        try writeMask(0x0c, 0b00001011, 0b10011111)     // IF VGA fixed at 26.5 dB
    }

    /// Manual gain in dB (0 to about 50): LNA in ~2.3 dB steps, mixer in ~1.2 dB steps.
    func setManualGain(_ gain: Double) throws {
        var full = Int((gain / 3.5).rounded(.down))
        var half = gain - 3.5 * Double(full) >= 2.3 ? 1 : 0
        full = max(0, min(15, full))
        if full == 15 { half = 0 }
        try writeMask(0x05, 0b00010000, 0b00010000)     // LNA manual
        try writeMask(0x07, 0b00000000, 0b00010000)     // mixer manual
        try writeMask(0x0c, 0b00001000, 0b10011111)     // IF VGA fixed at 16 dB
        try writeMask(0x05, full + half, 0b00001111)
        try writeMask(0x07, full, 0b00001111)
    }

    private func calibrateFilter() throws -> Int {
        var firstTry = true
        while true {
            try writeMask(0x0b, 0b01100000, 0b01100000)
            try writeMask(0x0f, 0b00000100, 0b00000100)     // calibration clock on
            try writeMask(0x10, 0b00000000, 0b00000011)
            _ = try setPll(56_000_000)
            guard hasPllLock else { throw RtlSdrError.pllNotLocked }
            try writeMask(0x0b, 0b00010000, 0b00010000)     // start calibration
            try writeMask(0x0b, 0b00000000, 0b00010000)
            try writeMask(0x0f, 0b00000000, 0b00000100)     // calibration clock off
            var cap = Int(try readRegs(0x00, 5)[4] & 0x0f)
            if cap == 0x0f { cap = 0 }
            if cap == 0 || !firstTry { return cap }
            firstTry = false
        }
    }

    private func setMux(_ freq: Double) throws {
        let mhz = freq / 1e6
        var i = 0
        while i < mux.count - 1, mhz >= mux[i + 1].0 { i += 1 }
        let cfg = mux[i]
        try writeMask(0x17, cfg.1, 0b00001000)
        try writeMask(0x1a, cfg.2, 0b11000011)
        try writeMask(0x1b, cfg.3, 0b11111111)
        try writeMask(0x10, 0b00000000, 0b00001011)
        try writeMask(0x08, 0b00000000, 0b00111111)
        try writeMask(0x09, 0b00000000, 0b00111111)
    }

    /// Programs the fractional-N PLL; returns the frequency achieved (0 if out of range).
    private func setPll(_ freq: Double) throws -> Double {
        let pllRef = xtalFreq.rounded(.down)
        try writeMask(0x10, 0b00000000, 0b00010000)     // reference divider 1:1
        try writeMask(0x1a, 0b00000000, 0b00001100)     // fast auto-tune while the VCO settles
        try writeMask(0x12, 0b10000000, 0b11100000)     // VCO current: mid
        var divNum = max(0, min(6, Int((log(1_770_000_000 / freq) / log(2)).rounded(.down))))
        let mixDiv = Double(1 << (divNum + 1))
        let fineTune = Int((try readRegs(0x00, 5)[4] & 0x30) >> 4)
        if fineTune > vcoPowerRef { divNum = max(0, divNum - 1) } else if fineTune < vcoPowerRef { divNum = min(6, divNum + 1) }
        let vcoFreq = freq * mixDiv
        let nint = Int((vcoFreq / (2 * pllRef)).rounded(.down))
        let vcoFra = vcoFreq.truncatingRemainder(dividingBy: 2 * pllRef)
        guard nint <= 63 else { hasPllLock = false; return 0 }
        let ni = (nint - 13) / 4, si = (nint - 13) % 4
        let sdm = min(65_535, Int((32_768 * vcoFra / pllRef).rounded(.down)))
        setMask(0x10, divNum << 5, 0b11100000)
        setMask(0x12, vcoFra == 0 ? 0b1000 : 0b0000, 0b00001000)
        setMask(0x14, ni + (si << 6), 0b11111111)
        setMask(0x15, sdm & 0xff, 0b11111111)
        setMask(0x16, sdm >> 8, 0b11111111)
        try com.setI2CRegBuffer(i2c, 0x10, Array(shadow[(0x10 - 5)..<(0x10 - 5 + 7)]))
        try waitForPllLock()
        try writeMask(0x1a, 0b00001000, 0b00001000)     // slow auto-tune once settled
        return 2 * pllRef * (Double(nint) + Double(sdm) / 65_536) / mixDiv
    }

    private func waitForPllLock() throws {
        var firstTry = true
        while true {
            for i in 1...4 {
                if try readRegs(0x00, 3)[2] & 0b01000000 != 0 { hasPllLock = true; return }
                Thread.sleep(forTimeInterval: Double(i) * 0.005)
            }
            if !firstTry { hasPllLock = false; return }
            try writeMask(0x12, 0b01100000, 0b11100000)   // more VCO current, then one more round
            firstTry = false
        }
    }

    private func initElectronics() throws {
        try writeMask(0x0c, 0b00000000, 0b00001111)
        try writeMask(0x13, 0b00110001, 0b00111111)
        try writeMask(0x1d, 0b00000000, 0b00111000)
        let filterCap = try calibrateFilter()
        let steps: [(Int, Int, Int)] = [
            (0x0a, 0b00010000 | filterCap, 0b00011111), (0x0b, 0b01101011, 0b11101111), (0x07, 0b00000000, 0b10000000),
            (0x06, 0b00010000, 0b00110000), (0x1e, 0b01000000, 0b01100000), (0x05, 0b00000000, 0b10000000),
            (0x1f, 0b00000000, 0b10000000), (0x0f, 0b00000000, 0b10000000), (0x19, 0b01100000, 0b01100000),
            (0x1d, 0b11100101, 0b11000111), (0x1c, 0b00100100, 0b11111000), (0x0d, 0b01010011, 0b11111111),
            (0x0e, 0b01110101, 0b11111111), (0x05, 0b00000000, 0b01100000), (0x06, 0b00000000, 0b00001000),
            (0x11, 0b00111000, 0b00001000), (0x17, 0b00110000, 0b00110000), (0x0a, 0b01000000, 0b01100000),
            (0x1d, 0b00000000, 0b00111000), (0x1c, 0b00000000, 0b00000100), (0x06, 0b00000000, 0b01000000),
            (0x1a, 0b00110000, 0b00110000), (0x1d, 0b00011000, 0b00111000), (0x1c, 0b00100100, 0b00000100),
            (0x1e, 0b00001101, 0b00011111), (0x1a, 0b00100000, 0b00110000),
        ]
        for (reg, value, mask) in steps { try writeMask(reg, value, mask) }
    }

    /// The tuner sends its registers bit-reversed.
    private func readRegs(_ addr: Int, _ length: Int) throws -> [UInt8] {
        try com.getI2CRegBuffer(i2c, addr, length).map { (Self.bitReverse[Int($0 & 0xf)] << 4) | Self.bitReverse[Int($0 >> 4)] }
    }
    private func setMask(_ addr: Int, _ value: Int, _ mask: Int) {
        shadow[addr - 5] = UInt8(truncatingIfNeeded: (Int(shadow[addr - 5]) & ~mask) | (value & mask))
    }
    private func writeMask(_ addr: Int, _ value: Int, _ mask: Int) throws {
        setMask(addr, value, mask)
        try com.setI2CReg(i2c, addr, Int(shadow[addr - 5]))
    }
}

/// The RTL2832U demodulator used as a raw IQ sampler, with its tuner.
public final class RTL2832U {
    public enum DirectSampling: Sendable { case off, i, q }
    static let xtal = 28_800_000.0

    let com: RtlCom
    let tuner: R8xxTuner
    public private(set) var centerFrequency = 0.0
    public private(set) var ppm = 0
    public private(set) var gain: Double?                 // nil = automatic
    public private(set) var sampleRate = 0.0
    /// Method used below the tuner's range on dongles without an upconverter (the RTL-SDR Blog V3 uses Q).
    public var directSamplingMethod = DirectSampling.q
    private var directSampling = DirectSampling.off
    public var tunerName: String { tuner.name }
    public var isBlogV4: Bool { tuner.isBlogV4 }

    public init(transport: RtlUsbTransport) throws {
        com = RtlCom(transport)
        try Self.initialise(com)
        tuner = try R8xxTuner.detect(com)
        try setGain(nil)
        try setFrequencyCorrection(0)
    }

    private static func initialise(_ com: RtlCom) throws {
        try com.setUsbReg(0x2000, 0b00001001, 1)             // USB_SYSCTL: DMA, full packet mode
        try com.setUsbReg(0x2158, 0x0200, 2)                 // USB_EPA_MAXPKT: 512 bytes
        try com.setUsbReg(0x2148, 0b0000001000010000, 2)     // USB_EPA_CTL: stall + FIFO reset
        try com.setSysReg(0x300b, 0b00100010)                // demodulator analogue power and clock
        try com.setSysReg(0x3000, 0b11101000)                // PLL, both ADCs, release reset
        try com.setDemodReg(1, 0x01, 0b00010100, 1)          // soft reset on...
        try com.setDemodReg(1, 0x01, 0b00010000, 1)          // ...and off
        try com.setDemodReg(1, 0x15, 0, 1)                   // no spectrum inversion yet
        for reg in 0x16...0x1b { try com.setDemodReg(1, reg, 0, 1) }     // carrier offset and IF = 0
        // 16-tap decimation FIR (8 8-bit taps + 8 12-bit taps packed into 20 bytes)
        let fir: [Int] = [0xca, 0xdc, 0xd7, 0xd8, 0xe0, 0xf2, 0x0e, 0x35, 0x06, 0x50, 0x9c, 0x0d, 0x71, 0x11, 0x14, 0x71, 0x74, 0x19, 0x41, 0xa5]
        for (k, v) in fir.enumerated() { try com.setDemodReg(1, 0x1c + k, v, 1) }
        try com.setDemodReg(0, 0x19, 0b00000101, 1)          // SDR mode, digital AGC off
        try com.setDemodReg(1, 0x93, 0b11110000, 1)
        try com.setDemodReg(1, 0x94, 0b00001111, 1)
        try com.setDemodReg(1, 0x11, 0, 1)                   // DAGC off
        try com.setDemodReg(1, 0x04, 0, 1)                   // hardware AGC loop off
        try com.setDemodReg(0, 0x61, 0b01100000, 1)          // pass everything: no PID filter
        try com.setDemodReg(0, 0x06, 0b10000000, 1)          // default ADC datapath
        try com.setDemodReg(1, 0xb1, 0b00011011, 1)          // zero-IF input, DC/IQ estimation
        try com.setDemodReg(0, 0x0d, 0b10000011, 1)          // 4.096 MHz test clock off (it interferes)
    }

    private var xtalFrequency: Double { (Self.xtal * (1 + Double(ppm) / 1_000_000)).rounded(.down) }

    /// Sets the sample rate; returns the rate actually achieved.
    @discardableResult
    public func setSampleRate(_ rate: Double) throws -> Double {
        sampleRate = rate
        var ratio = Int((xtalFrequency * Double(1 << 22) / rate).rounded(.down))
        ratio &= 0x0ffffffc
        let real = (xtalFrequency * Double(1 << 22) / Double(ratio)).rounded(.down)
        try com.setDemodReg(1, 0x9f, (ratio >> 16) & 0xffff, 2)
        try com.setDemodReg(1, 0xa1, ratio & 0xffff, 2)
        try resetDemodulator()
        return real
    }

    public func setFrequencyCorrection(_ ppm: Int) throws {
        self.ppm = ppm
        let offset = -1 * Int((Double(ppm) * Double(1 << 24) / 1_000_000).rounded(.down))
        try com.setDemodReg(1, 0x3e, (offset >> 8) & 0x3f, 1)
        try com.setDemodReg(1, 0x3f, offset & 0xff, 1)
        tuner.setXtalFrequency(xtalFrequency)
        if tuner.intermediateFrequency != 0 { try setIfFrequency(Double(tuner.intermediateFrequency)) }
        if centerFrequency != 0 { try setCenterFrequency(centerFrequency) }
        if sampleRate != 0 { try setSampleRate(sampleRate) }
    }

    @discardableResult
    private func setIfFrequency(_ ifFreq: Double) throws -> Double {
        let multiplier = -1 * Int((ifFreq * Double(1 << 22) / xtalFrequency).rounded(.down))
        try com.setDemodReg(1, 0x19, (multiplier >> 16) & 0x3f, 1)
        try com.setDemodReg(1, 0x1a, (multiplier >> 8) & 0xff, 1)
        try com.setDemodReg(1, 0x1b, multiplier & 0xff, 1)
        return (-1 * Double(multiplier) * xtalFrequency / Double(1 << 22)).rounded(.down)
    }

    /// Gain in dB, or nil for the tuner's automatic gain.
    public func setGain(_ gain: Double?) throws {
        self.gain = gain
        if directSampling != .off {
            try enableRtlAgc(gain == nil)
        } else {
            try com.openI2C()
            if let gain { try tuner.setManualGain(gain) } else { try tuner.setAutoGain() }
            try com.closeI2C()
        }
    }

    /// Powers an LNA through the antenna socket (RTL-SDR Blog dongles). Only use with powered LNAs.
    public func setBiasTee(_ on: Bool) throws {
        try com.setGpioOutput(0)
        try com.setGpioBit(0, on)
    }

    private func enableRtlAgc(_ on: Bool) throws { try com.setDemodReg(0, 0x19, on ? 0x25 : 0x05, 1) }
    private func resetDemodulator() throws {
        try com.setDemodReg(1, 0x01, 0b00010100, 1)
        try com.setDemodReg(1, 0x01, 0b00010000, 1)
    }

    /// Tunes to `freq` Hz; returns the frequency actually set.
    @discardableResult
    public func setCenterFrequency(_ freq: Double) throws -> Double {
        try maybeSetDirectSampling(freq)
        let actual: Double
        if directSampling != .off {
            actual = try setIfFrequency(freq)
        } else {
            try com.openI2C()
            actual = try tuner.setFrequency(freq)
            try com.closeI2C()
        }
        centerFrequency = freq
        return actual
    }

    /// Below the tuner's range, a dongle without an upconverter samples the antenna directly with the ADC.
    private func maybeSetDirectSampling(_ frequency: Double) throws {
        let method: DirectSampling = frequency < tuner.minimumFrequency ? directSamplingMethod : .off
        guard directSampling != method else { return }
        let tunerWasOn = directSampling == .off
        directSampling = method
        if method != .off {
            if tunerWasOn { try tuner.close() }
            try com.setDemodReg(1, 0xb1, 0b00011010, 1)
            try com.setDemodReg(1, 0x15, 0, 1)
            try com.setDemodReg(0, 0x06, method == .i ? 0b10000000 : 0b10010000, 1)
            try enableRtlAgc(gain == nil)
        } else {
            try tuner.open()
            if tuner.intermediateFrequency != 0 { try setIfFrequency(Double(tuner.intermediateFrequency)) }
            try com.setDemodReg(1, 0x15, 0b00000001, 1)
            try com.setDemodReg(0, 0x06, 0b10000000, 1)
            try enableRtlAgc(false)
            try setGain(gain)
        }
    }

    /// Clears the sample FIFO; call before reading.
    public func resetBuffer() throws {
        try com.setUsbReg(0x2148, 0b0000001000010000, 2)
        try com.setUsbReg(0x2148, 0x0000, 2)
    }

    public func readSamples(bytes: Int) throws -> [UInt8] { try com.usb.bulkIn(length: bytes) }

    public func close() {
        try? tuner.close()
        com.usb.close()
    }
}
