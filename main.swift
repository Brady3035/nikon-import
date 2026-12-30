import SwiftUI
import IOKit

// Copies photos off a Nikon over USB. The camera side is in ptp.swift.

struct Photo: Identifiable {
    let file: CameraFile
    var imported: Bool
    var id: UInt32 { file.handle }
    var name: String { file.name }
    var ext: String { (name as NSString).pathExtension.uppercased() }
    var kind: Kind {
        if ["NEF", "NRW"].contains(ext) { return .raw }
        return ["MOV", "MP4", "AVI"].contains(ext) ? .video : .jpeg
    }
}

enum Kind: String, CaseIterable { case all = "All", jpeg = "JPEG", raw = "RAW", video = "Video" }

// MARK: - Where files go: <folder>/2026-12-29/DSC_1234.JPG

enum Library {
    static let day: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// Same name and size means already imported. Same name but a different size is
    /// another photo (Nikon numbering wraps at 9999), so it gets a -1, -2… suffix.
    static func target(_ file: CameraFile, in root: URL) -> (url: URL, exists: Bool) {
        let dir = root.appendingPathComponent(file.date == .distantPast ? "Undated" : day.string(from: file.date))
        let base = (file.name as NSString).deletingPathExtension, ext = (file.name as NSString).pathExtension
        var n = 0
        while true {
            let url = dir.appendingPathComponent(n == 0 ? file.name : "\(base)-\(n).\(ext)")
            guard let have = fileSize(url) else { return (url, false) }
            if have == file.size { return (url, true) }
            n += 1
        }
    }

    static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64
    }
}

// MARK: - Camera

/// A yes/no shared between the window and the USB queue.
final class Flag {
    private let lock = NSLock(); private var on = false
    var isSet: Bool { get { lock.withLock { on } } set { lock.withLock { on = newValue } } }
}

@MainActor final class Camera: ObservableObject {
    @Published var name: String?
    @Published var photos: [Photo] = []          // newest first
    @Published var loading = false
    @Published var error: String?
    @Published var importing = false
    @Published var done = 0
    @Published var total = 0
    @Published var current = ""
    @Published var summary: String?
    @Published var folder: URL {
        didSet {
            UserDefaults.standard.set(folder.path, forKey: "folder")
            for i in photos.indices { photos[i].imported = Library.target(photos[i].file, in: folder).exists }
        }
    }

    private let usb = DispatchQueue(label: "camera", qos: .userInitiated)   // one request at a time
    private var ptp: PTP?
    private var connected: UInt64?               // registry ID, so a quick replug is noticed
    private var connectFailed = false
    private let stop = Flag()
    private let thumbs = NSCache<NSNumber, NSImage>()

    init(folder: URL? = nil) {
        let saved = UserDefaults.standard.string(forKey: "folder").map { URL(fileURLWithPath: $0) }
        self.folder = folder ?? saved
            ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("Nikon")
        Task { while true { await check(); try? await Task.sleep(for: .seconds(1)) } }
    }

    private func onUSB<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in usb.async { c.resume(with: Result { try work() }) } }
    }

    /// Notices the camera being plugged in or unplugged.
    private func check() async {
        guard let found = PTP.find() else {
            if connected != nil { disconnect() }
            if connectFailed { connectFailed = false; error = nil }
            return
        }
        defer { IOObjectRelease(found.service) }
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(found.service, &id)
        if connected == id { return }
        if connected != nil { disconnect() }
        name = found.name; loading = true
        defer { loading = false }
        do {
            let (opened, files) = try await onUSB {
                let p = try PTP(service: found.service)
                do { return (p, try p.list()) } catch { p.close(); throw error }
            }
            ptp = opened; connected = id
            if connectFailed { connectFailed = false; error = nil }
            show(files)
        } catch { self.error = error.localizedDescription; connectFailed = true }     // tried again in a second
    }

    private func show(_ files: [CameraFile]) {
        photos = files.sorted { ($0.date, $0.name) > ($1.date, $1.name) }
            .map { Photo(file: $0, imported: Library.target($0, in: folder).exists) }
    }

    private func disconnect() {
        let old = ptp
        if let old { usb.async { old.close() } }
        ptp = nil; connected = nil; name = nil; photos = []
        thumbs.removeAllObjects()
    }

    /// Reconnects, which also picks up photos taken since.
    func refresh() { if !importing && !loading { error = nil; summary = nil; disconnect() } }

    /// Ends the session when quitting, so the camera is ready for the next one.
    func quit() { stop.isSet = true; let old = ptp; ptp = nil; usb.sync { old?.close() } }

    func thumbnail(_ photo: Photo) async -> NSImage? {
        if let hit = thumbs.object(forKey: photo.id as NSNumber) { return hit }
        guard let ptp else { return nil }
        let gone = Flag()       // scrolled away before its turn
        let image: NSImage? = await withTaskCancellationHandler {
            try? await onUSB {
                if gone.isSet { throw CancellationError() }
                let data = try ptp.thumbnail(photo.file)
                let head = photo.kind == .video ? nil : try? ptp.start(of: photo.file, bytes: 4096)
                return upright(data, orientation: head.flatMap(exifOrientation) ?? 1)
            }
        } onCancel: { gone.isSet = true }
        if let image { thumbs.setObject(image, forKey: photo.id as NSNumber) }
        return image
    }

    // MARK: Importing

    func importPhotos(_ list: [Photo]) async {
        let list = list.filter { !$0.imported }
        guard !importing, !list.isEmpty, let ptp else { return }
        importing = true; stop.isSet = false; error = nil; summary = nil
        done = 0; total = list.count
        // Files land in a hidden folder first, so a half-copied photo never looks finished.
        let root = folder, partial = root.appendingPathComponent(".partial"), stop = stop
        var copied = 0, failures: [String] = []
        for p in list {
            if stop.isSet || self.ptp == nil { break }
            current = p.name
            do {
                try await onUSB {
                    let fm = FileManager.default, target = Library.target(p.file, in: root)
                    if target.exists { return }
                    try fm.createDirectory(at: partial, withIntermediateDirectories: true)
                    let temp = partial.appendingPathComponent(p.name)
                    try ptp.download(p.file, to: temp) { !stop.isSet }
                    guard Library.fileSize(temp) == p.file.size else { throw Failure(message: "The copy was incomplete") }
                    if p.file.date != .distantPast {
                        try? fm.setAttributes([.creationDate: p.file.date, .modificationDate: p.file.date], ofItemAtPath: temp.path)
                    }
                    try fm.createDirectory(at: target.url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: temp, to: target.url)
                }
                copied += 1
                if let i = photos.firstIndex(where: { $0.id == p.id }) { photos[i].imported = true }
            } catch is CancellationError { break
            } catch {
                failures.append("\(p.name): \(error.localizedDescription)")
                if failures.count == 3 { break }       // something's wrong with the connection or disk
            }
            done += 1
        }
        try? FileManager.default.removeItem(at: partial)
        importing = false
        summary = "Imported \(copied) of \(total)"
        if self.ptp == nil { error = "The camera was disconnected. Plug it back in and import again to get the rest." }
        else if let first = failures.first {
            error = failures.count == 1 ? first : "\(failures.count) files failed. First: \(first)"
            disconnect()       // start afresh with a new connection
        }
    }

    func cancel() { stop.isSet = true }
}

// MARK: - Turning portrait shots upright

/// Reads the rotation tag from the first few KB of a JPEG or NEF.
func exifOrientation(_ d: Data) -> Int? {
    let b = [UInt8](d)
    let jpeg = b.starts(with: [0xFF, 0xD8, 0xFF, 0xE1]), t = jpeg ? 12 : 0
    guard b.count > t + 8, b[t] == b[t + 1], b[t] == 0x49 || b[t] == 0x4D else { return nil }
    let little = b[t] == 0x49
    func num(_ at: Int, _ n: Int) -> Int? {
        guard at >= 0, at + n <= b.count else { return nil }
        let s = b[at..<(at + n)]
        return (little ? Array(s.reversed()) : Array(s)).reduce(0) { $0 << 8 | Int($1) }
    }
    guard let ifd = num(t + 4, 4), let count = num(t + ifd, 2) else { return nil }
    for i in 0..<count {
        let entry = t + ifd + 2 + i * 12
        guard let tag = num(entry, 2) else { return nil }
        if tag == 0x0112 { return num(entry + 8, 2) }
    }
    return nil
}

func upright(_ jpeg: Data, orientation: Int) -> NSImage? {
    guard let ci = CIImage(data: jpeg) else { return nil }
    let turned = ci.oriented(forExifOrientation: Int32((1...8).contains(orientation) ? orientation : 1))
    guard let cg = imageContext.createCGImage(turned, from: turned.extent) else { return nil }
    return NSImage(cgImage: cg, size: turned.extent.size)
}
let imageContext = CIContext()

// MARK: - Window

struct Cell: View {
    let photo: Photo
    let selected: Bool
    let camera: Camera
    @State private var image: NSImage?

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                if let image { Image(nsImage: image).resizable().scaledToFit() }
                else { Image(systemName: photo.kind == .video ? "film" : "photo").foregroundStyle(.tertiary) }
            }
            .frame(height: 120)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .opacity(photo.imported ? 0.45 : 1)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(selected ? Color.accentColor : .clear, lineWidth: 3))
            .overlay(alignment: .bottomTrailing) {
                if photo.imported {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, .green).padding(5)
                } else if selected {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, Color.accentColor).padding(5)
                }
            }
            Text(photo.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
        .help("\(photo.file.date.formatted()) · \(ByteCountFormatter.string(fromByteCount: photo.file.size, countStyle: .file))")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(photo.name + (photo.imported ? ", imported" : ""))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .task { image = await camera.thumbnail(photo) }
    }
}

struct ContentView: View {
    @ObservedObject var camera: Camera
    @State private var selection = Set<UInt32>()
    @State private var anchor: UInt32?
    @State private var kind = Kind.all

    private var visible: [Photo] { kind == .all ? camera.photos : camera.photos.filter { $0.kind == kind } }
    private var days: [(day: Date, photos: [Photo])] {
        Dictionary(grouping: visible) { Calendar.current.startOfDay(for: $0.file.date) }
            .sorted { $0.key > $1.key }.map { ($0.key, $0.value) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if camera.photos.isEmpty { empty } else { grid }
            Divider()
            footer
        }
        .frame(minWidth: 720, minHeight: 480)
        .navigationTitle("Nikon Import")
        .navigationSubtitle(subtitle)
        .toolbar {
            Button { camera.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .keyboardShortcut("r").disabled(camera.importing || camera.loading)
                .help("Look for new photos")
            Picker("Show", selection: $kind) { ForEach(Kind.allCases, id: \.self) { Text($0.rawValue) } }
                .pickerStyle(.segmented)
        }
        .onChange(of: camera.name) { selection = []; anchor = nil }
        .onChange(of: kind) { selection = []; anchor = nil }
    }

    private var subtitle: String {
        guard let name = camera.name else { return "No camera" }
        return camera.loading ? "\(name) · reading card" : "\(name) · \(camera.photos.count) items"
    }

    private var empty: some View {
        VStack(spacing: 10) {
            if camera.loading { ProgressView(); Text("Reading the card…") }
            else if camera.name != nil && camera.error == nil { Text("No photos on the card").font(.title3) }
            else {
                Image(systemName: "camera").font(.system(size: 40)).foregroundStyle(.secondary)
                Text("Plug in your Nikon and turn it on").font(.title3)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12, pinnedViews: .sectionHeaders) {
                ForEach(days, id: \.day) { group in
                    Section {
                        ForEach(group.photos) { p in
                            Cell(photo: p, selected: selection.contains(p.id), camera: camera).onTapGesture { click(p) }
                        }
                    } header: {
                        HStack {
                            Text(group.day.formatted(date: .complete, time: .omitted)).font(.headline)
                            Spacer()
                            Button("Select day") { selection.formUnion(group.photos.filter { !$0.imported }.map(\.id)) }
                                .buttonStyle(.link)
                        }.padding(.vertical, 6).background(.background)
                    }
                }
            }.padding(.horizontal, 16).padding(.bottom, 16)
        }
    }

    // Click toggles a photo; shift-click selects the range from the last one clicked.
    private func click(_ p: Photo) {
        if NSEvent.modifierFlags.contains(.shift), let a = visible.firstIndex(where: { $0.id == anchor }),
           let b = visible.firstIndex(where: { $0.id == p.id }) {
            selection.formUnion(visible[min(a, b)...max(a, b)].filter { !$0.imported }.map(\.id))
        } else if selection.contains(p.id) { selection.remove(p.id) }
        else if !p.imported { selection.insert(p.id) }
        anchor = p.id
    }

    private var footer: some View {
        let chosen = camera.photos.filter { selection.contains($0.id) && !$0.imported }
        let new = visible.filter { !$0.imported }
        return VStack(alignment: .leading, spacing: 8) {
            if let e = camera.error { Label(e, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if camera.importing {
                    ProgressView(value: Double(camera.done), total: Double(max(camera.total, 1))).frame(width: 200)
                    Text("\(camera.done) of \(camera.total) · \(camera.current)").monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop") { camera.cancel() }
                } else {
                    Label("Import to \((camera.folder.path as NSString).abbreviatingWithTildeInPath)", systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle).help(camera.folder.path)
                    Button("Change…") { chooseFolder() }.help("Choose where imported photos go")
                    if let s = camera.summary {
                        Text(s).foregroundStyle(.secondary).fixedSize()
                        Button("Show in Finder") { NSWorkspace.shared.open(camera.folder) }.buttonStyle(.link)
                    }
                    Spacer()
                    if !selection.isEmpty { Button("Clear") { selection = [] } }
                    Button("Import All New (\(new.count))") { start(new) }
                        .disabled(new.isEmpty || camera.loading)
                    Button("Import Selected (\(chosen.count))") { start(chosen) }
                        .buttonStyle(.borderedProminent).disabled(chosen.isEmpty)
                }
            }
        }.padding(12)
    }

    private func start(_ list: [Photo]) {
        Task { await camera.importPhotos(list); selection = [] }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        panel.prompt = "Import Here"
        panel.message = "Choose where to put imported photos. Each day gets its own folder inside."
        panel.directoryURL = camera.folder
        if panel.runModal() == .OK, let url = panel.url { camera.folder = url }
    }
}

struct NikonImportApp: App {
    @StateObject private var camera = Camera()
    var body: some Scene { Window("Nikon Import", id: "main") {
        ContentView(camera: camera)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in camera.quit() }
    } }
}

// MARK: - Start. `NikonImport --test <folder>` copies the newest JPEG and RAW without a window.

@main enum Main {
    static func main() {
        let args = CommandLine.arguments
        guard args.count == 3, args[1] == "--test" else { return NikonImportApp.main() }
        Task { @MainActor in
            let camera = Camera(folder: URL(fileURLWithPath: args[2]))
            let start = Date()
            while camera.loading || camera.photos.isEmpty {
                if Date().timeIntervalSince(start) > 240 { print("timed out: \(camera.error ?? "no camera")"); exit(1) }
                try? await Task.sleep(for: .seconds(0.1))
            }
            print("\(camera.photos.count) files in \(Int(Date().timeIntervalSince(start)))s;",
                  Dictionary(grouping: camera.photos, by: \.ext).mapValues(\.count),
                  "undated:", camera.photos.filter { $0.file.date == .distantPast }.count)
            let picks = [Kind.jpeg, .raw].compactMap { k in camera.photos.first { $0.kind == k } }
            for p in picks { print(p.name, p.file.size, p.file.date, "thumbnail:", await camera.thumbnail(p)?.size ?? "none") }
            await camera.importPhotos(picks)
            print(camera.summary ?? "", camera.error ?? "no errors")
            print("skipped on second run:", camera.photos.filter(\.imported).count == picks.count)
            camera.quit()
            exit(camera.error == nil ? 0 : 1)
        }
        RunLoop.main.run()
    }
}
