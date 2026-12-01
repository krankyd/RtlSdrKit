// Copyright 2026 the RtlSdrKit authors. Licensed under the Apache License, Version 2.0 (see LICENSE).

import Foundation

/// libusb-1.0 (LGPL-2.1), loaded at runtime like libhackrf: bundled in the app for release builds, or from Homebrew
/// during development. Only the handful of calls the RTL-SDR driver needs.
final class LibUSB: @unchecked Sendable {
    static var searchPaths: [String] {
        var p: [String] = []
        if let fw = Bundle.main.privateFrameworksPath { p.append(fw + "/libusb-1.0.0.dylib") }
        p += ["/opt/homebrew/lib/libusb-1.0.0.dylib", "/opt/homebrew/lib/libusb-1.0.dylib", "/usr/local/lib/libusb-1.0.0.dylib", "/usr/local/lib/libusb-1.0.dylib"]
        return p
    }
    static var isInstalled: Bool { searchPaths.contains { FileManager.default.fileExists(atPath: $0) } }
    static let shared = Result { try LibUSB() }

    typealias Handle = OpaquePointer
    let initialise: @convention(c) (UnsafeMutablePointer<OpaquePointer?>?) -> Int32
    let openDevice: @convention(c) (OpaquePointer?, UInt16, UInt16) -> OpaquePointer?
    let claimInterface: @convention(c) (OpaquePointer?, Int32) -> Int32
    let releaseInterface: @convention(c) (OpaquePointer?, Int32) -> Int32
    let closeDevice: @convention(c) (OpaquePointer?) -> Void
    let controlTransfer: @convention(c) (OpaquePointer?, UInt8, UInt8, UInt16, UInt16, UnsafeMutablePointer<UInt8>?, UInt16, UInt32) -> Int32
    let bulkTransfer: @convention(c) (OpaquePointer?, UInt8, UnsafeMutablePointer<UInt8>?, Int32, UnsafeMutablePointer<Int32>?, UInt32) -> Int32
    let getDevice: @convention(c) (OpaquePointer?) -> OpaquePointer?
    let getDeviceDescriptor: @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> Int32
    let getStringASCII: @convention(c) (OpaquePointer?, UInt8, UnsafeMutablePointer<UInt8>?, Int32) -> Int32
    let clearHalt: @convention(c) (OpaquePointer?, UInt8) -> Int32
    private(set) var context: OpaquePointer?

    private init() throws {
        guard let h = Self.searchPaths.lazy.compactMap({ dlopen($0, RTLD_NOW | RTLD_LOCAL) }).first else {
            throw RtlSdrError.usb("the USB library (libusb) wasn't found. It is bundled with release builds; for a development build run: brew install libusb")
        }
        func sym<T>(_ name: String, _: T.Type) throws -> T {
            guard let p = dlsym(h, name) else { throw RtlSdrError.usb("libusb is missing \(name)") }
            return unsafeBitCast(p, to: T.self)
        }
        initialise = try sym("libusb_init", (@convention(c) (UnsafeMutablePointer<OpaquePointer?>?) -> Int32).self)
        openDevice = try sym("libusb_open_device_with_vid_pid", (@convention(c) (OpaquePointer?, UInt16, UInt16) -> OpaquePointer?).self)
        claimInterface = try sym("libusb_claim_interface", (@convention(c) (OpaquePointer?, Int32) -> Int32).self)
        releaseInterface = try sym("libusb_release_interface", (@convention(c) (OpaquePointer?, Int32) -> Int32).self)
        closeDevice = try sym("libusb_close", (@convention(c) (OpaquePointer?) -> Void).self)
        controlTransfer = try sym("libusb_control_transfer", (@convention(c) (OpaquePointer?, UInt8, UInt8, UInt16, UInt16, UnsafeMutablePointer<UInt8>?, UInt16, UInt32) -> Int32).self)
        bulkTransfer = try sym("libusb_bulk_transfer", (@convention(c) (OpaquePointer?, UInt8, UnsafeMutablePointer<UInt8>?, Int32, UnsafeMutablePointer<Int32>?, UInt32) -> Int32).self)
        getDevice = try sym("libusb_get_device", (@convention(c) (OpaquePointer?) -> OpaquePointer?).self)
        getDeviceDescriptor = try sym("libusb_get_device_descriptor", (@convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> Int32).self)
        getStringASCII = try sym("libusb_get_string_descriptor_ascii", (@convention(c) (OpaquePointer?, UInt8, UnsafeMutablePointer<UInt8>?, Int32) -> Int32).self)
        clearHalt = try sym("libusb_clear_halt", (@convention(c) (OpaquePointer?, UInt8) -> Int32).self)
        var ctx: OpaquePointer?
        guard initialise(&ctx) == 0 else { throw RtlSdrError.usb("libusb couldn't start") }
        context = ctx
    }
}

/// A real RTL-SDR dongle on USB (Realtek 0bda:2832 / 0bda:2838).
public final class LibUSBRtlTransport: RtlUsbTransport, @unchecked Sendable {
    private static let productIDs: [UInt16] = [0x2838, 0x2832]
    private static let errorPipe: Int32 = -9, errorTimeout: Int32 = -7
    private let usb: LibUSB
    private var handle: OpaquePointer?
    public let manufacturer: String?
    public let product: String?
    /// Whether libusb can be found (bundled with the app, or installed with Homebrew).
    public static var libraryInstalled: Bool { LibUSB.isInstalled }

    /// Opens the first RTL-SDR dongle found (Realtek 0bda:2838 or 0bda:2832) and claims its interface.
    public init() throws {
        usb = try LibUSB.shared.get()
        var h: OpaquePointer?
        for pid in Self.productIDs { h = usb.openDevice(usb.context, 0x0bda, pid); if h != nil { break } }
        guard let h else { throw RtlSdrError.usb("no RTL-SDR dongle found. Is it plugged in?") }
        let claimed = usb.claimInterface(h, 0)
        guard claimed == 0 else {
            usb.closeDevice(h)
            throw RtlSdrError.usb("the dongle is in use by another program (code \(claimed))")
        }
        handle = h
        // Device descriptor: iManufacturer at byte 14, iProduct at byte 15.
        var desc = [UInt8](repeating: 0, count: 18)
        var names: [String?] = [nil, nil]
        if usb.getDeviceDescriptor(usb.getDevice(h), &desc) == 0 {
            for (k, index) in [desc[14], desc[15]].enumerated() where index != 0 {
                var buf = [UInt8](repeating: 0, count: 128)
                let n = usb.getStringASCII(h, index, &buf, 127)
                if n > 0 { names[k] = String(decoding: buf.prefix(Int(n)), as: UTF8.self) }
            }
        }
        manufacturer = names[0]
        product = names[1]
    }

    /// Stalls are retried a few times with a growing pause, as the reference driver does.
    private func retrying(_ body: () -> Int32) -> Int32 {
        var r = body()
        var attempt = 1
        while r == Self.errorPipe && attempt <= 5 {
            Thread.sleep(forTimeInterval: Double(attempt) * 0.005)
            r = body()
            attempt += 1
        }
        return r
    }

    public func controlOut(value: UInt16, index: UInt16, data: [UInt8]) throws {
        var d = data
        let n = UInt16(d.count)
        let r = retrying { usb.controlTransfer(handle, 0x40, 0, value, index, &d, n, 300) }
        guard r >= 0 else { throw RtlSdrError.usb(String(format: "write failed (value 0x%04x, index 0x%04x, code %d)", value, index, r)) }
    }

    public func controlIn(value: UInt16, index: UInt16, length: Int) throws -> [UInt8] {
        var d = [UInt8](repeating: 0, count: max(8, length))
        let n = UInt16(d.count)
        let r = retrying { usb.controlTransfer(handle, 0xC0, 0, value, index, &d, n, 300) }
        guard r >= 0 else { throw RtlSdrError.usb(String(format: "read failed (value 0x%04x, index 0x%04x, code %d)", value, index, r)) }
        return Array(d.prefix(length))
    }

    public func bulkIn(length: Int) throws -> [UInt8] {
        var d = [UInt8](repeating: 0, count: length)
        var got: Int32 = 0
        let r = usb.bulkTransfer(handle, 0x81, &d, Int32(length), &got, 1_000)
        if r == Self.errorPipe { _ = usb.clearHalt(handle, 0x81); return [] }
        guard r == 0 || r == Self.errorTimeout else { throw RtlSdrError.usb("sample stream failed (code \(r)): was the dongle unplugged?") }
        return got == Int32(length) ? d : Array(d.prefix(Int(got)))
    }

    public func close() {
        guard let h = handle else { return }
        handle = nil
        _ = usb.releaseInterface(h, 0)
        usb.closeDevice(h)
    }
}

