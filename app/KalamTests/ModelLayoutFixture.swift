import Foundation

enum ModelLayoutFixture {
    /// Creates the files FluidAudio checks during setup. These are not loadable Core ML models.
    static func write(_ names: [String], to directory: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in names {
            let entry = directory.appendingPathComponent(name)
            if entry.pathExtension == "mlmodelc" {
                try fileManager.createDirectory(at: entry, withIntermediateDirectories: true)
                try Data().write(to: entry.appendingPathComponent("coremldata.bin"))
                try Data("program {}".utf8).write(to: entry.appendingPathComponent("model.mil"))
            } else {
                try Data("{}".utf8).write(to: entry)
            }
        }
    }
}
