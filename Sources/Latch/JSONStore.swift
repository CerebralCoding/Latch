import Foundation

enum JSONStore {
    static func sortedEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func decode<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    static func writeAtomic<T: Encodable>(_ value: T, to url: URL, sorted: Bool = false) throws {
        let encoder = sorted ? sortedEncoder() : JSONEncoder()
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}
