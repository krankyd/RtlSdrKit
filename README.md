# RtlSdrKit

A Swift driver for RTL-SDR dongles: the RTL2832U with R820T, R820T2 or R828D tuners, including the RTL-SDR Blog V3
and V4 (HF upconverter and input switching). No `librtlsdr` and no `rtl_tcp`: it talks to the dongle directly.

Ported from [webrtlsdr](https://github.com/jtarrio/webrtlsdr) (Apache 2.0). See `NOTICE`.

**Status:** the driver logic is tested against a register-level mock dongle. It has not yet been confirmed on real
hardware; reports are welcome.

```swift
import RtlSdrKit

let rtl = try RTL2832U(transport: LibUSBRtlTransport())   // first dongle found
let rate = try rtl.setSampleRate(2_048_000)
try rtl.setCenterFrequency(100_000_000)
try rtl.setGain(nil)                                        // nil = automatic; or a value in dB
try rtl.resetBuffer()
let bytes = try rtl.readSamples(bytes: 65_536)              // interleaved unsigned 8-bit I/Q
rtl.close()
```

- `RtlUsbTransport` is the four-call USB interface the driver needs; implement it to use another USB stack.
- `LibUSBRtlTransport` implements it on libusb-1.0, loaded at run time (`brew install libusb`, or bundle the dylib).
- `MockRtlDongle` models the chip's registers for tests.

## Licence

Apache License 2.0 (`LICENSE`). libusb, if you use `LibUSBRtlTransport`, is LGPL 2.1 and is loaded dynamically.
