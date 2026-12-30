import Foundation
import IOKit
import IOUSBHost

// Talks PTP, the standard camera protocol, straight over USB. Apple's ImageCaptureCore
// works too, but it reads part of every photo before it will show anything: 45 s for
// 1,000 photos, against about 3 s here. Only read commands are defined, so nothing on
// the camera can be changed or deleted. Every call blocks; use from one queue only.

struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct CameraFile { let handle: UInt32, name: String, size: Int64, date: Date }

final class PTP {
    private enum Op: UInt16 {
        case openSession = 0x1002, closeSession = 0x1003, handles = 0x1007, objectInfo = 0x1008
        case object = 0x1009, thumb = 0x100A, partialObject = 0x101B
        case largeThumb = 0x90C4      // Nikon's own
        case propList = 0x9805        // one property for every file at once
    }

    private let interface: IOUSBHostInterface
    private let input: IOUSBHostPipe, output: IOUSBHostPipe
    private var transaction: UInt32 = 0
    private let buffer = NSMutableData(length: 1 << 20)!

    /// The USB service and name of a connected Nikon, without opening it.
    static func find() -> (service: io_service_t, name: String)? {
        let match = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary
        match["idVendor"] = 0x04b0; match["idProduct"] = "*"
        match["bInterfaceClass"] = 6; match["bInterfaceSubClass"] = 1; match["bInterfaceProtocol"] = 1
        match["bConfigurationValue"] = "*"; match["bInterfaceNumber"] = "*"
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        let service = IOIteratorNext(it)
        guard service != 0 else { return nil }
        let raw = IORegistryEntrySearchCFProperty(service, kIOServicePlane, "USB Product Name" as CFString, nil,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? String
        let name = (raw ?? "camera").replacingOccurrences(of: "NIKON DSC ", with: "").replacingOccurrences(of: "_2", with: "II")
        return (service, "Nikon " + name)
    }

    init(service: io_service_t) throws {
        do { interface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil) }
        catch { throw Failure(message: "Another app is using the camera. Quit Photos or Image Capture, then replug it. (\(error.localizedDescription))") }
        // Bulk endpoints: one in, one out.
        var ins: UInt8?, outs: UInt8?
        let config = interface.configurationDescriptor, desc = interface.interfaceDescriptor
        var cur: UnsafePointer<IOUSBDescriptorHeader>?
        while let ep = IOUSBGetNextEndpointDescriptor(config, desc, cur) {
            if ep.pointee.bmAttributes & 3 == 2 {
                if ep.pointee.bEndpointAddress & 0x80 != 0 { ins = ep.pointee.bEndpointAddress } else { outs = ep.pointee.bEndpointAddress }
            }
            cur = UnsafeRawPointer(ep).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
        }
        guard let ins, let outs else { throw Failure(message: "This camera has no photo transfer connection") }
        input = try interface.copyPipe(withAddress: Int(ins))
        output = try interface.copyPipe(withAddress: Int(outs))
        let code: UInt16
        do { code = try command(.openSession, [1], timeout: 4) }
        catch { try recover(); code = try command(.openSession, [1]) }
        guard code == 0x2001 || code == 0x201E else { throw Self.refused(code) }   // 201E: already open
    }

    /// Unsticks the camera after a transfer was cut off, say by a crash or force quit.
    private func recover() throws {
        let number = UInt16(interface.interfaceDescriptor.pointee.bInterfaceNumber)
        var n = 0
        try? interface.__send(IOUSBDeviceRequest(bmRequestType: 0x21, bRequest: 0x66, wValue: 0, wIndex: number, wLength: 0),
                              data: nil, bytesTransferred: &n, completionTimeout: 5)      // PTP device reset
        try? input.clearStall(); try? output.clearStall()
        for _ in 0..<50 {        // wait for "OK" (2001) from the PTP status request
            let status = NSMutableData(length: 32)!
            try? interface.__send(IOUSBDeviceRequest(bmRequestType: 0xA1, bRequest: 0x67, wValue: 0, wIndex: number, wLength: 32),
                                  data: status, bytesTransferred: &n, completionTimeout: 2)
            if n >= 4, (status as Data).u16(2) == 0x2001 { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        while let old = try? read(timeout: 0.3), !old.isEmpty {}      // throw away leftovers
        try? input.clearStall()
    }

    func close() {
        _ = try? command(.closeSession)
        interface.destroy()
    }

    private static func refused(_ code: UInt16) -> Failure {
        Failure(message: "The camera refused the request (\(String(code, radix: 16)))")
    }

    private func read(timeout: TimeInterval) throws -> Data {
        var n = 0
        try input.__sendIORequest(with: buffer, bytesTransferred: &n, completionTimeout: timeout)
        return Data(bytes: buffer.bytes, count: n)
    }

    /// Sends a command, passes any data back in chunks, and returns the camera's response code.
    private func command(_ op: Op, _ params: [UInt32] = [], timeout: TimeInterval = 20,
                         onData: (Data) throws -> Void = { _ in }) throws -> UInt16 {
        transaction = op == .openSession ? 0 : transaction + 1
        var out = Data()
        out.add(UInt32(12 + 4 * params.count)); out.add(UInt16(1)); out.add(op.rawValue); out.add(transaction)
        params.forEach { out.add($0) }
        var sent = 0
        try output.__sendIORequest(with: NSMutableData(data: out), bytesTransferred: &sent, completionTimeout: timeout)
        var writeError: Error?     // keep reading after a disk error so the camera stays in step
        while true {
            let first = try read(timeout: timeout)
            if first.isEmpty { continue }        // zero-length packet after a full one
            guard first.count >= 12 else { throw Failure(message: "The camera sent a garbled reply") }
            let kind = first.u16(4), id = first.u32(8)
            if kind == 3 {
                if id != transaction { continue }          // left over from an interrupted transfer
                if let writeError { throw writeError }
                return first.u16(6)
            }
            guard kind == 2 else { continue }
            let length = Int(first.u32(0)), unknown = length == 0xFFFF_FFFF   // over 4 GB
            var got = first.count, last = first.count
            do { try onData(first.dropFirst(12)) } catch { writeError = error }
            while unknown ? last == buffer.length : got < length {
                let more = try read(timeout: timeout)
                got += more.count; last = more.count
                if last == 0 { break }
                if writeError == nil { do { try onData(more) } catch { writeError = error } }
            }
        }
    }

    private func fetch(_ op: Op, _ params: [UInt32]) throws -> Data {
        var data = Data()
        let code = try command(op, params) { data.append($0) }
        guard code == 0x2001 else { throw Self.refused(code) }
        return data
    }

    // MARK: Listing

    private static let dates: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd'T'HHmmss"
        return f
    }()
    private static func date(_ s: String) -> Date { dates.date(from: String(s.prefix(15))) ?? .distantPast }

    func list() throws -> [CameraFile] {
        let files = try (try? listInBulk()) ?? listOneByOne()
        return files.filter { $0.name.contains(".") }       // the rest are folders
    }

    func listInBulk() throws -> [CameraFile] {
        func property<T>(_ code: UInt32, _ value: (inout Reader) throws -> T) throws -> [UInt32: T] {
            var r = Reader(data: try fetch(.propList, [0xFFFF_FFFF, 0, code, 0, 0])), out: [UInt32: T] = [:]
            for _ in 0..<(try r.u32()) {
                let handle = try r.u32(); _ = try r.u32()   // property code and type
                out[handle] = try value(&r)
            }
            return out
        }
        let names = try property(0xDC07) { try $0.string() }
        let sizes = try property(0xDC04) { r in Int64(try r.u32()) | Int64(try r.u32()) << 32 }
        let dates = try property(0xDC09) { try $0.string() }
        return try names.map { h, name in
            guard let size = sizes[h] else { throw Failure(message: "Incomplete list") }
            return CameraFile(handle: h, name: name, size: size, date: Self.date(dates[h] ?? ""))
        }
    }

    /// For Nikons that can't list in bulk.
    func listOneByOne() throws -> [CameraFile] {
        var r = Reader(data: try fetch(.handles, [0xFFFF_FFFF, 0, 0]))
        return try (0..<(try r.u32())).map { _ in
            let h = try r.u32()
            var info = Reader(data: try fetch(.objectInfo, [h]))
            info.at = 8; let size = Int64(try info.u32())
            info.at = 52; let name = try info.string()
            return CameraFile(handle: h, name: name, size: size, date: Self.date(try info.string()))
        }
    }

    // MARK: Pictures

    func thumbnail(_ f: CameraFile, large: Bool = true) throws -> Data {
        if large, let d = try? fetch(.largeThumb, [f.handle]), !d.isEmpty { return d }
        return try fetch(.thumb, [f.handle])
    }

    func start(of f: CameraFile, bytes: UInt32) throws -> Data { try fetch(.partialObject, [f.handle, 0, bytes]) }

    /// Copies a file to disk in 8 MB steps, stopping between steps if `keepGoing` says no.
    func download(_ f: CameraFile, to url: URL, keepGoing: () -> Bool) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw Failure(message: "Couldn't write to \(url.deletingLastPathComponent().path)") }
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        if f.size >= 0xFFFF_FFFF {       // too big for 32-bit offsets, so take it in one go
            let code = try command(.object, [f.handle]) { try out.write(contentsOf: $0) }
            guard code == 0x2001 else { throw Self.refused(code) }
            return
        }
        var offset: Int64 = 0
        while offset < f.size {
            guard keepGoing() else { throw CancellationError() }
            var got: Int64 = 0
            let code = try command(.partialObject, [f.handle, UInt32(offset), UInt32(min(8 << 20, f.size - offset))]) {
                got += Int64($0.count); try out.write(contentsOf: $0)
            }
            guard code == 0x2001, got > 0 else { throw Self.refused(code) }
            offset += got
        }
    }
}

// MARK: - Little-endian bytes

extension Data {
    mutating func add<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    func u16(_ i: Int) -> UInt16 { UInt16(self[startIndex + i]) | UInt16(self[startIndex + i + 1]) << 8 }
    func u32(_ i: Int) -> UInt32 { UInt32(u16(i)) | UInt32(u16(i + 2)) << 16 }
}

struct Reader {
    let data: Data
    var at = 0
    private mutating func take(_ n: Int) throws -> Int {
        guard at + n <= data.count else { throw Failure(message: "The camera sent a short reply") }
        defer { at += n }
        return at
    }
    mutating func u32() throws -> UInt32 { data.u32(try take(4)) }
    /// A length byte, then that many UTF-16 characters, the last one null.
    mutating func string() throws -> String {
        let n = Int(data[data.startIndex + (try take(1))])
        let from = try take(n * 2)
        return String(decoding: (0..<max(n - 1, 0)).map { data.u16(from + $0 * 2) }, as: UTF16.self)
    }
}
