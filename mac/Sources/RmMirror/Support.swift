import Foundation

/// Writes a line to stderr, which is where the agent's own log ends up too.
func logLine(_ source: String, _ message: String) {
    FileHandle.standardError.write(Data("[\(source)] \(message)\n".utf8))
}

extension Data {
    /// Reads a little-endian integer, as everything on the wire is. The offset
    /// counts from the start of this slice, whatever index that happens to be.
    func littleEndian<T: FixedWidthInteger>(at offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: type)) }
    }
}
