import Foundation

// Flashes an ESP32 over USB serial, reimplementing the parts of the esptool ROM-loader protocol we
// need (no stub, uncompressed): reset into the download bootloader via DTR/RTS, SLIP-framed commands,
// SYNC, SPI_ATTACH, FLASH_BEGIN/DATA/END, then a hard reset to run the new firmware. Constants and
// sequences mirror esptool 4.11 (esptool/loader.py, esptool/reset.py). Verified against hardware
// separately; the pure framing/checksum logic has unit tests.

public enum EspFlashError: Error, Equatable {
    case sync                      // the chip never answered in download mode
    case command(op: UInt8, reason: UInt8)
    case badResponse(String)
    case timeout(String)
    case firmwareMissing
}

public final class EspFlasher {
    public typealias ProgressHandler = (_ written: Int, _ total: Int) -> Void

    static let flashBlock = 0x400          // FLASH_WRITE_SIZE
    static let checksumSeed: UInt8 = 0xEF  // ESP_CHECKSUM_MAGIC

    private enum Op: UInt8 {
        case flashBegin = 0x02, flashData = 0x03, flashEnd = 0x04
        case sync = 0x08, spiAttach = 0x0D
    }

    private let port: SerialPort
    private var rx: [UInt8] = []

    public init(port: SerialPort) { self.port = port }

    // MARK: high-level flow

    /// Resets into the bootloader and syncs. Tries the tight reset first, then the classic one.
    public func connect() throws {
        for attempt in 0..<10 {
            resetIntoBootloader(tight: attempt % 2 == 0)
            drain()
            // After a single reset the ROM often misses the first SYNC or two; esptool resends SYNC
            // several times on the same connection (without re-resetting) before giving up and
            // resetting again. Doing only one SYNC per reset was why syncing failed on real hardware.
            for _ in 0..<7 {
                do { try sync(); return } catch { continue }
            }
        }
        throw EspFlashError.sync
    }

    /// Writes `image` at `offset` (the merged firmware goes at 0x0), then hard-resets to run it.
    public func flash(image: [UInt8], offset: UInt32 = 0, progress: ProgressHandler? = nil) throws {
        // Configure the SPI flash pins (ESP32 ROM needs this as an explicit command).
        _ = try checkCommand(.spiAttach, [0, 0, 0, 0, 0, 0, 0, 0], timeout: 3)

        let size = image.count
        let numBlocks = (size + Self.flashBlock - 1) / Self.flashBlock
        // FLASH_BEGIN: erase_size, num_blocks, block_size, offset. The original ESP32 ROM has
        // SUPPORTS_ENCRYPTED_FLASH = false, so (unlike S2/S3/C3…) it takes NO trailing "encrypted"
        // word — sending one makes the ROM reject the command with reason 5 (invalid params).
        var params = le32(UInt32(size)) + le32(UInt32(numBlocks))
            + le32(UInt32(Self.flashBlock)) + le32(offset)
        _ = try checkCommand(.flashBegin, params, timeout: 60)
        params.removeAll()

        var written = 0, seq = 0
        progress?(0, size)
        while written < size {
            let end = min(written + Self.flashBlock, size)
            var block = Array(image[written..<end])
            if block.count < Self.flashBlock {
                block += Array(repeating: 0xFF, count: Self.flashBlock - block.count)
            }
            let data = le32(UInt32(block.count)) + le32(UInt32(seq)) + le32(0) + le32(0) + block
            _ = try checkCommand(.flashData, data, chk: UInt32(Self.checksum(block)), timeout: 5)
            written = end
            seq += 1
            progress?(written, size)
        }

        // Each FLASH_DATA has already committed its block. We deliberately do NOT send FLASH_END:
        // on the ROM loader (no stub) it exits the bootloader and the ROM rejects it (reason 6), so
        // esptool skips it too and relies on a hard reset. Hard-reset via DTR/RTS to boot the firmware.
        reboot()
    }

    public func reboot() {
        port.setDTRandRTS(dtr: false, rts: false)
        port.setDTRandRTS(dtr: false, rts: true)  // EN low (reset), GPIO0 high
        Thread.sleep(forTimeInterval: 0.1)
        port.setDTRandRTS(dtr: false, rts: false) // EN high -> boot the app
    }

    // MARK: reset + sync

    /// esptool's UnixTightReset (tight) and ClassicReset (!tight). DTR->GPIO0, RTS->EN (both inverted
    /// by the board's auto-reset transistors, so asserting the line pulls the pin low).
    private func resetIntoBootloader(tight: Bool) {
        if tight {
            port.setDTRandRTS(dtr: false, rts: false)
            port.setDTRandRTS(dtr: true, rts: true)
            port.setDTRandRTS(dtr: false, rts: true)   // GPIO0 high, EN low -> in reset
            Thread.sleep(forTimeInterval: 0.1)
            port.setDTRandRTS(dtr: true, rts: false)   // GPIO0 low, EN high -> out of reset in download mode
            Thread.sleep(forTimeInterval: 0.05)
            port.setDTRandRTS(dtr: false, rts: false)  // GPIO0 high, done
        } else {
            port.setDTRandRTS(dtr: false, rts: true)   // EN low, chip in reset
            Thread.sleep(forTimeInterval: 0.1)
            port.setDTRandRTS(dtr: true, rts: false)   // GPIO0 low, out of reset
            Thread.sleep(forTimeInterval: 0.05)
            port.setDTRandRTS(dtr: false, rts: false)
        }
        Thread.sleep(forTimeInterval: 0.05)
    }

    private func sync() throws {
        let data: [UInt8] = [0x07, 0x07, 0x12, 0x20] + Array(repeating: 0x55, count: 32)
        _ = try command(.sync, data, timeout: 0.1)   // a matching response = the chip is in download mode
        for _ in 0..<7 { _ = try? readPacket(timeout: 0.05) } // drain the extra sync replies
    }

    private func drain() {
        rx.removeAll()
        for _ in 0..<4 where ((try? port.read(timeout: 0.05)) ?? []).isEmpty == false {}
    }

    // MARK: command layer

    @discardableResult
    private func checkCommand(_ op: Op, _ data: [UInt8], chk: UInt32 = 0,
                              timeout: TimeInterval) throws -> (value: UInt32, data: [UInt8]) {
        let r = try command(op, data, chk: chk, timeout: timeout)
        guard r.data.count >= 2 else { throw EspFlashError.badResponse("short status for op 0x\(String(op.rawValue, radix: 16))") }
        if r.data[0] != 0 { throw EspFlashError.command(op: op.rawValue, reason: r.data[1]) }
        return r
    }

    /// Sends one SLIP command and returns the first response whose op matches.
    private func command(_ op: Op, _ data: [UInt8], chk: UInt32 = 0,
                         timeout: TimeInterval) throws -> (value: UInt32, data: [UInt8]) {
        try port.write(Self.slipFrame(Self.commandPacket(op: op.rawValue, data: data, chk: chk)))
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let p = try readPacket(timeout: max(0.05, deadline.timeIntervalSinceNow))
            guard p.count >= 8, p[0] == 1 else { continue } // 1 = response direction
            if p[1] == op.rawValue {
                let value = UInt32(p[4]) | UInt32(p[5]) << 8 | UInt32(p[6]) << 16 | UInt32(p[7]) << 24
                return (value, Array(p[8...]))
            }
        }
    }

    // MARK: SLIP reader

    /// Reads one SLIP packet (payload, unescaped), buffering across serial reads.
    private func readPacket(timeout: TimeInterval) throws -> [UInt8] {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let frame = nextFrame(), !frame.isEmpty { return frame }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { throw EspFlashError.timeout("no SLIP packet") }
            let chunk = (try? port.read(timeout: min(remaining, 0.2))) ?? []
            rx += chunk
        }
    }

    /// Pulls one complete frame from `rx`. Returns nil if none yet, [] if an empty frame was consumed.
    private func nextFrame() -> [UInt8]? {
        guard let start = rx.firstIndex(of: 0xC0) else { rx.removeAll(); return nil }
        var out: [UInt8] = []
        var esc = false
        var i = start + 1
        while i < rx.count {
            let b = rx[i]
            if b == 0xC0 { rx.removeSubrange(0...i); return out }
            if esc { out.append(b == 0xDD ? 0xDB : (b == 0xDC ? 0xC0 : b)); esc = false }
            else if b == 0xDB { esc = true }
            else { out.append(b) }
            i += 1
        }
        if start > 0 { rx.removeSubrange(0..<start) } // drop leading noise, keep the partial frame
        return nil
    }

    // MARK: pure helpers (unit-tested)

    static func checksum(_ data: [UInt8]) -> UInt8 {
        var s = checksumSeed
        for b in data { s ^= b }
        return s
    }

    static func commandPacket(op: UInt8, data: [UInt8], chk: UInt32) -> [UInt8] {
        let len = UInt16(data.count)
        return [0x00, op, UInt8(len & 0xFF), UInt8(len >> 8)] + le32(chk) + data
    }

    static func slipFrame(_ packet: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0xC0]
        for b in packet {
            if b == 0xDB { out += [0xDB, 0xDD] }
            else if b == 0xC0 { out += [0xDB, 0xDC] }
            else { out.append(b) }
        }
        out.append(0xC0)
        return out
    }
}

func le32(_ v: UInt32) -> [UInt8] {
    [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24 & 0xFF)]
}
