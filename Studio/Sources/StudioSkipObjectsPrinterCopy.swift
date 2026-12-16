import Foundation
import PrinterFileTransfer

/// LOCAL (PadSlice): reads the current print's object list from the printer's own
/// copy of the 3MF (printer storage), for prints PadSlice didn't send (Bambu Studio,
/// Bambu Handy, the printer's screen). The plate comes from the file itself: a sliced
/// 3MF carries only the sliced plate's Metadata/plate_N.gcode. The list, plate and
/// plate picture are saved like those of prints PadSlice sends
/// (StudioSkipObjectsSources). Approach as in OpenBu; written independently.
enum StudioSkipObjectsPrinterCopy {
    enum Failure: LocalizedError {
        case noName, notLocal, notOnPrinter(String), plateUnknown, noObjectList
        var errorDescription: String? {
            switch self {
            case .noName: return "The printer hasn't reported which file it's printing."
            case .notLocal: return "Reading the printer's copy needs the printer on this home network."
            case .notOnPrinter(let name): return "\(name) isn't on the printer's storage, so its object list can't be read."
            case .plateUnknown: return "The printer's copy doesn't say which plate is printing."
            case .noObjectList: return "The printer's copy has no object list. Slice with object labels on to skip objects."
            }
        }
    }

    /// The name the file has on printer storage. 3MF prints report gcode_file as the
    /// plate inside ("plate_1.gcode"); the task name is the file name without .gcode.3mf.
    static func storageName(reportedFile: String, taskName: String?) -> String? {
        let base = StudioSkipObjectsSources.fileName(reportedFile)
        if base.lowercased().hasSuffix(".3mf") { return base }
        if let task = taskName?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty { return task + ".gcode.3mf" }
        return nil
    }

    /// Downloads, reads and saves. Returns the plate.
    @MainActor static func fetch(device: StudioDeviceStore, reportedFile: String, taskName: String?,
                                 serialSHA256: String) async throws -> Int {
        guard let name = storageName(reportedFile: reportedFile, taskName: taskName) else { throw Failure.noName }
        guard let access = device.localPrintAccess() else { throw Failure.notLocal }
        StudioDiag.trace("skipObjects.printerCopy", "looking for \(name)")
        let browser = try StudioLiveStorageBrowser(device: device, access: access)
        defer { browser.invalidate() }
        let items = try await browser.list(.root)
        guard let item = items.first(where: { $0.name == name })
                ?? items.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            StudioDiag.trace("skipObjects.printerCopy", "not found: \(name)")
            throw Failure.notOnPrinter(name)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PadSliceSkip-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("print.3mf")
        _ = try await browser.download(item.path, to: file, maximumBytes: StudioStorageCommand.downloadLimit) { _, _ in }
        let zip = try StudioStorageZip(url: file)
        let plates = Set(zip.entries.keys.compactMap(plateNumber))
        guard plates.count == 1, let plate = plates.first else {
            StudioDiag.trace("skipObjects.printerCopy", "plates in file: \(plates.sorted())")
            throw Failure.plateUnknown
        }
        guard let xml = try zip.data("Metadata/slice_info.config", limit: 4 << 20), !xml.isEmpty else { throw Failure.noObjectList }
        let catalog = try StudioSkipObjectsCatalog.read(xml, plate: plate)
        let image = StudioSkipObjectsSources.plateImage(zip, plate: plate)
        StudioSkipObjectsSources.record(sliceInfo: xml, serialSHA256: serialSHA256, printerFileName: reportedFile,
                                        taskName: taskName, plate: plate, image: image)
        StudioDiag.trace("skipObjects.printerCopy", "read \(name): plate \(plate), \(catalog.objects.count) objects, picture=\(image != nil)")
        return plate
    }

    /// "Metadata/plate_6.gcode" → 6.
    static func plateNumber(_ entry: String) -> Int? {
        guard entry.hasPrefix("Metadata/plate_"), entry.hasSuffix(".gcode") else { return nil }
        let digits = entry.dropFirst("Metadata/plate_".count).dropLast(".gcode".count)
        guard (1...2).contains(digits.count), let value = Int(digits), (1...36).contains(value) else { return nil }
        return value
    }
}
