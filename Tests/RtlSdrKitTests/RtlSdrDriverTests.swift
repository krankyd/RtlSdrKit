import Foundation
import Testing
@testable import RtlSdrKit

@Suite struct RtlSdrDriverTests {
    func demodValue(_ d: MockRtlDongle, _ page: Int, _ addr: Int) -> [UInt8] { d.demod["\(page):\(addr)"] ?? [] }

    @Test func findsR820TAndInitialises() throws {
        let dongle = MockRtlDongle(tunerAddress: 0x34)
        let rtl = try RTL2832U(transport: dongle)
        #expect(rtl.tunerName == "R820T")
        #expect(dongle.usbRegs[0x2158] == [0x00, 0x02])                    // 512-byte packets, little-endian
        #expect(demodValue(dongle, 0, 0x19) == [0x05])                      // SDR mode, digital AGC off
        #expect(demodValue(dongle, 1, 0x15) == [0x01])                      // spectrum inverted for the low-IF tuner
        #expect(dongle.writesWhileClosed == 0, "every tuner write must happen with the I2C repeater open")
        #expect(!dongle.i2cOpen, "the repeater must be closed again afterwards")
        // Automatic gain: LNA auto (0x05 bit 4 clear), mixer auto (0x07 bit 4 set).
        #expect(dongle.tuner[0x05] & 0x10 == 0)
        #expect(dongle.tuner[0x07] & 0x10 != 0)
    }

    @Test func sampleRateRegisters() throws {
        let dongle = MockRtlDongle(tunerAddress: 0x34)
        let rtl = try RTL2832U(transport: dongle)
        let real = try rtl.setSampleRate(2_048_000)
        // ratio = floor(28.8e6 * 2^22 / 2.048e6) & ~3 = 58,982,400 = 0x03840000
        #expect(demodValue(dongle, 1, 0x9f) == [0x03, 0x84])
        #expect(demodValue(dongle, 1, 0xa1) == [0x00, 0x00])
        #expect(real == 2_048_000)
    }

    @Test func pllForOneHundredMegahertz() throws {
        let dongle = MockRtlDongle(tunerAddress: 0x34)
        let rtl = try RTL2832U(transport: dongle)
        let actual = try rtl.setCenterFrequency(100_000_000)
        // LO = 100 MHz + 3.57 MHz IF = 103.57 MHz. Divider: floor(log2(1770/103.57)) = 4 -> /32, VCO 3314.24 MHz.
        // N = floor(3314.24 / 57.6) = 57 -> ni = 11, si = 0; fraction 31.04 MHz -> SDM = floor(32768 * 31.04 / 28.8) = 35316.
        #expect(dongle.tuner[0x10] >> 5 == 4)
        #expect(dongle.tuner[0x14] == 11)
        #expect(Int(dongle.tuner[0x15]) | Int(dongle.tuner[0x16]) << 8 == 35_316)
        #expect(abs(actual - 100_000_000) < 500, "tuned \(actual)")
        // The demodulator's down-converter removes the 3.57 MHz IF: multiplier = -floor(3.57e6 * 2^22 / 28.8e6).
        let m = -Int((3_570_000.0 * Double(1 << 22) / 28_800_000).rounded(.down))
        #expect(demodValue(dongle, 1, 0x19) == [UInt8((m >> 16) & 0x3f)])
        #expect(demodValue(dongle, 1, 0x1b) == [UInt8(m & 0xff)])
    }

    @Test(arguments: [24_000_000.0, 137_900_000, 433_920_000, 1_090_000_000, 1_700_000_000])
    func tunesAcrossTheRange(freq: Double) throws {
        let dongle = MockRtlDongle(tunerAddress: 0x34)
        let rtl = try RTL2832U(transport: dongle)
        rtl.directSamplingMethod = .off
        let actual = try rtl.setCenterFrequency(freq)
        #expect(abs(actual - freq) < 1_000, "asked \(freq), got \(actual)")
    }

    @Test func manualGainSteps() throws {
        let dongle = MockRtlDongle(tunerAddress: 0x34)
        let rtl = try RTL2832U(transport: dongle)
        try rtl.setGain(20)                       // 20 / 3.5 = 5 full steps, remainder 2.5 >= 2.3 -> LNA 6, mixer 5
        #expect(dongle.tuner[0x05] & 0x1f == 0x10 | 6)
        #expect(dongle.tuner[0x07] & 0x1f == 5)
        try rtl.setGain(nil)
        #expect(dongle.tuner[0x05] & 0x10 == 0)
    }

    @Test func blogV4SwitchesInputsAndUpconverter() throws {
        let dongle = MockRtlDongle(tunerAddress: 0x74, blogV4: true)
        let rtl = try RTL2832U(transport: dongle)
        #expect(rtl.isBlogV4)
        // HF: tuned through the 28.8 MHz upconverter, cable-2 input, GPIO 5 driven low (upconverter on).
        let hf = try rtl.setCenterFrequency(7_100_000)
        #expect(abs(hf - 7_100_000) < 500)
        #expect(dongle.tuner[0x06] & 0x08 != 0)
        #expect(dongle.tuner[0x05] & 0x60 == 0x20)
        #expect((dongle.sys[0x3001] ?? 0xff) & 0x20 == 0)
        #expect((dongle.sys[0x3004] ?? 0xff) & 0x20 == 0, "GPIO 5 must be an output")
        // VHF: cable-1 input, upconverter off.
        _ = try rtl.setCenterFrequency(145_800_000)
        #expect(dongle.tuner[0x06] & 0x08 == 0)
        #expect(dongle.tuner[0x05] & 0x60 == 0x60)
        #expect((dongle.sys[0x3001] ?? 0) & 0x20 != 0)
        // UHF: air input.
        _ = try rtl.setCenterFrequency(437_000_000)
        #expect(dongle.tuner[0x05] & 0x60 == 0x00)
    }

    @Test func plainDongleUsesDirectSamplingForHF() throws {
        let dongle = MockRtlDongle(tunerAddress: 0x34)
        let rtl = try RTL2832U(transport: dongle)
        _ = try rtl.setCenterFrequency(7_100_000)                           // below the tuner's range
        #expect(demodValue(dongle, 0, 0x06) == [0b10010000])                 // Q-branch direct sampling
        #expect(demodValue(dongle, 1, 0x15) == [0x00])                       // no spectrum inversion
        _ = try rtl.setCenterFrequency(100_000_000)                         // back on the tuner
        #expect(demodValue(dongle, 0, 0x06) == [0b10000000])
        #expect(demodValue(dongle, 1, 0x15) == [0x01])
    }

    @Test func biasTeeAndUnsupportedTuner() throws {
        let dongle = MockRtlDongle(tunerAddress: 0x34)
        let rtl = try RTL2832U(transport: dongle)
        try rtl.setBiasTee(true)
        #expect((dongle.sys[0x3001] ?? 0) & 0x01 != 0)
        #expect((dongle.sys[0x3004] ?? 0xff) & 0x01 == 0)
        #expect(throws: RtlSdrError.self) { _ = try RTL2832U(transport: MockRtlDongle(tunerAddress: 0x60)) }
    }
}

