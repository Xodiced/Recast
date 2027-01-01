import Foundation

enum OutputFile {
    /// Has `work` write to a temporary file, then gives it its real name and returns where it went.
    /// Existing files are never replaced, and nothing is left behind if `work` fails or is cancelled.
    static func save(_ input: URL, named newName: String? = nil, as format: OutputFormat, in chosenFolder: URL?,
                     work: (URL) async throws -> Void) async throws -> URL {
        let folder = chosenFolder ?? input.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: folder.path) else {
            throw ConversionError.folderNotWritable(folder.lastPathComponent)
        }
        // Work under a hidden name so a half-finished file is never mistaken for a real one.
        let partial = folder.appendingPathComponent(".recast-\(UUID().uuidString).\(format.fileExtension)")
        defer { try? FileManager.default.removeItem(at: partial) }
        try await work(partial)

        let name = newName ?? input.deletingPathExtension().lastPathComponent
        while true {
            let output = freeURL(in: folder, name: name, ext: format.fileExtension)
            do {
                try FileManager.default.moveItem(at: partial, to: output)
                return output
            } catch where FileManager.default.fileExists(atPath: output.path) {
                continue // Another conversion took the name first.
            }
        }
    }

    private static func freeURL(in folder: URL, name: String, ext: String) -> URL {
        var url = folder.appendingPathComponent("\(name).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) \(n).\(ext)")
            n += 1
        }
        return url
    }

    static func size(of url: URL) throws -> Double {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.doubleValue ?? 0
    }
}
