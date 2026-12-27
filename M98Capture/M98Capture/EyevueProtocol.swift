import CoreBluetooth
import Foundation

struct EyevueFrame: Equatable {
    let command: UInt8
    let payload: [UInt8]
}

struct EyevueDeviceInfo: Equatable {
    let bluetooth: String
    let camera: String?
    let hardwareVersion: Int
    let rawHex: String
}

struct EyevueMediaItem: Identifiable, Equatable {
    let remoteName: String
    let size: Int?
    let timecode: Int64

    var id: String { remoteName }
    var fileName: String { (remoteName as NSString).lastPathComponent }

    var isPhoto: Bool {
        let lower = fileName.lowercased()
        return lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg")
    }
}

struct EyevueManifest: Equatable {
    let items: [EyevueMediaItem]
    let notListedCount: Int

    var newestPhoto: EyevueMediaItem? {
        items.filter(\.isPhoto).max { lhs, rhs in
            if lhs.timecode != rhs.timecode {
                return lhs.timecode < rhs.timecode
            }
            return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
        }
    }
}

enum EyevueManifestError: LocalizedError {
    case empty
    case invalid

    var errorDescription: String? {
        switch self {
        case .empty:
            return "Очки прислали пустой список файлов."
        case .invalid:
            return "Ответ не похож на список файлов EyeVue."
        }
    }
}

/// BLE-протокол семейства EyeVue, перенесённый из CyanBridge.
/// Формат кадра: AB 55 (или AC 55) | длина BE | команда | payload | CRC.
/// Длина = payload.count + 2. CRC = команда + сумма payload по модулю 256.
enum EyevueProtocol {
    static let serviceUUID = CBUUID(string: "0000AA12-0000-1000-8000-00805F9B34FB")
    static let writeUUID = CBUUID(string: "0000AA13-0000-1000-8000-00805F9B34FB")
    static let notifyUUID = CBUUID(string: "0000AA14-0000-1000-8000-00805F9B34FB")
    static let photoNotifyUUID = CBUUID(string: "0000AA15-0000-1000-8000-00805F9B34FB")

    static let getCustomer = datagram(0x64)
    static let getBattery = datagram(0x17, payload: [0x00])
    static let getDeviceInfo = datagram(0x55, payload: [0x00])
    static let getMediaCount = datagram(0x40, payload: [0x00])

    /// Обычный затвор: фото сохраняется в память очков.
    static let takePhoto = datagram(0x22, payload: [0x30])

    /// Включить собственную точку доступа очков и получить её имя в ответе 0x25.
    static let startHotspot = datagram(0x39, payload: [0x30])

    /// Завершить Wi-Fi-режим и оставить файлы в памяти очков.
    static let finishAndKeepFiles = datagram(0x44, payload: [0x30, 0x01])

    static func datagram(_ command: UInt8, payload: [UInt8] = []) -> Data {
        let length = payload.count + 2
        var bytes: [UInt8] = [
            0xAB, 0x55,
            UInt8((length >> 8) & 0xFF),
            UInt8(length & 0xFF),
            command
        ]
        bytes.append(contentsOf: payload)
        var crc = command
        for byte in payload {
            crc = crc &+ byte
        }
        bytes.append(crc)
        return Data(bytes)
    }

    static func parseFrame(_ bytes: [UInt8]) -> EyevueFrame? {
        guard bytes.count >= 6,
              bytes[0] == 0xAB || bytes[0] == 0xAC,
              bytes[1] == 0x55 else {
            return nil
        }
        let declaredLength = Int(bytes[2]) << 8 | Int(bytes[3])
        guard declaredLength >= 2, bytes.count == declaredLength + 4 else {
            return nil
        }
        let command = bytes[4]
        let payload = Array(bytes[5..<(bytes.count - 1)])
        var crc = command
        for byte in payload {
            crc = crc &+ byte
        }
        guard crc == bytes[bytes.count - 1] else {
            return nil
        }
        return EyevueFrame(command: command, payload: payload)
    }

    static func parseDeviceInfo(command: UInt8, payload: [UInt8]) -> EyevueDeviceInfo? {
        guard command == 0x55, payload.count >= 7 else { return nil }
        func version(at offset: Int) -> String? {
            let major = payload[offset]
            let minor = payload[offset + 1]
            let patch = payload[offset + 2]
            if major == 0 && minor == 0 && patch == 0 {
                return nil
            }
            return "\(major).\(minor).\(patch)"
        }
        guard let bluetooth = version(at: 0) else { return nil }
        let rawHex = payload.map { String(format: "%02X", $0) }.joined(separator: " ")
        return EyevueDeviceInfo(
            bluetooth: bluetooth,
            camera: version(at: 3),
            hardwareVersion: Int(payload[6]),
            rawHex: rawHex
        )
    }

    static func parseProject(command: UInt8, payload: [UInt8]) -> String? {
        guard command == 0x64, payload.count >= 4 else { return nil }
        let bytes = payload.prefix(4).filter { $0 != 0 }
        let text = String(bytes: bytes, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty == false) ? text : nil
    }

    static func parseBattery(command: UInt8, payload: [UInt8]) -> (percent: Int, charging: Bool)? {
        if command == 0x17, payload.count >= 2 {
            let percent = Int(payload[0] & 0x0F) * 10 + Int(payload[1] & 0x0F)
            return (min(max(percent, 0), 100), payload.count > 2 && payload[2] == 1)
        }
        if command == 0x53, payload.count >= 2 {
            return (min(Int(payload[1]), 100), payload[0] == 1)
        }
        return nil
    }

    static func parseMediaCount(command: UInt8, payload: [UInt8]) -> Int? {
        guard command == 0x40 || command == 0x42, payload.count >= 2 else { return nil }
        return Int(payload[0]) << 8 | Int(payload[1])
    }

    static func parseWiFiSSID(command: UInt8, payload: [UInt8]) -> String? {
        guard command == 0x25, !payload.isEmpty else { return nil }
        let bytes = payload.filter { $0 != 0 && $0 >= 0x20 }
        let text = String(bytes: bytes, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty == false) ? text : nil
    }

    static func isWiFiRefusal(command: UInt8, payload: [UInt8]) -> Bool {
        command == 0x39 && payload.first == 0
    }

    static func parseManifestXML(_ body: String) throws -> EyevueManifest {
        let ignored = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0\u{FEFF}"))
        let text = body.trimmingCharacters(in: ignored)
        guard !text.isEmpty else { throw EyevueManifestError.empty }
        let lower = text.lowercased()
        guard !lower.contains("<html") else { throw EyevueManifestError.invalid }
        guard lower.contains("<file") || lower.contains("<list") else {
            throw EyevueManifestError.invalid
        }

        let pattern = "<File(?:\\s[^>]*)?>([\\s\\S]*?)</File\\s*>"
        let regex = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))

        var items: [EyevueMediaItem] = []
        var notListed = 0
        for match in matches {
            let fields = ns.substring(with: match.range(at: 1))
            var name = field(fields, tag: "NAME") ?? ""
            if name.isEmpty {
                name = field(fields, tag: "FPATH") ?? ""
            }
            let size = field(fields, tag: "SIZE").flatMap { Int($0) }
            let timecode = field(fields, tag: "TIMECODE").flatMap { Int64($0) } ?? 0
            if let item = makeItem(name: name, size: size, timecode: timecode) {
                items.append(item)
            } else {
                notListed += 1
            }
        }
        return EyevueManifest(items: items, notListedCount: notListed)
    }

    static func parseManifestJSON(_ body: String) throws -> EyevueManifest {
        guard let data = body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              let groups = root["info"] as? [[String: Any]] else {
            throw EyevueManifestError.invalid
        }

        var items: [EyevueMediaItem] = []
        var notListed = 0
        for group in groups {
            let files = group["files"] as? [[String: Any]] ?? []
            for file in files {
                let name = (file["name"] as? String) ?? ""
                let rawSize = file["size"]
                let size = (rawSize as? NSNumber)?.intValue ?? (rawSize as? String).flatMap { Int($0) }
                let rawTime = file["createtimestr"]
                let timeString = (rawTime as? NSNumber)?.stringValue ?? (rawTime as? String) ?? ""
                let timecode = Int64(timeString) ?? 0
                if let item = makeItem(name: name, size: size, timecode: timecode) {
                    items.append(item)
                } else {
                    notListed += 1
                }
            }
        }
        return EyevueManifest(items: items, notListedCount: notListed)
    }

    private static func makeItem(name: String, size: Int?, timecode: Int64) -> EyevueMediaItem? {
        let remote = normalizeRemoteName(name)
        guard !remote.isEmpty else { return nil }
        let lower = remote.lowercased()
        let extensions = [".jpg", ".jpeg", ".mp4", ".opus", ".ogg", ".wav"]
        guard extensions.contains(where: { lower.hasSuffix($0) }) else { return nil }
        return EyevueMediaItem(remoteName: remote, size: size, timecode: timecode)
    }

    private static func field(_ fields: String, tag: String) -> String? {
        let pattern = "<\(tag)>([^<]*)</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = fields as NSString
        guard let match = regex.firstMatch(in: fields, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return decodeEntities(ns.substring(with: match.range(at: 1)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeEntities(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func normalizeRemoteName(_ raw: String) -> String {
        var value = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        if value.count >= 3 {
            let second = value.index(after: value.startIndex)
            if value[second] == ":" {
                value.removeFirst(2)
            }
        }
        while value.hasPrefix("/") {
            value.removeFirst()
        }
        return value
    }
}

/// Собирает кадры из уведомлений AA14, даже если один кадр пришёл несколькими пакетами.
struct EyevueFrameDecoder {
    private var buffer: [UInt8] = []

    mutating func append(_ data: Data) -> [EyevueFrame] {
        buffer.append(contentsOf: data)
        var frames: [EyevueFrame] = []
        var cursor = 0

        while true {
            while cursor + 1 < buffer.count,
                  !((buffer[cursor] == 0xAB || buffer[cursor] == 0xAC) && buffer[cursor + 1] == 0x55) {
                cursor += 1
            }
            if buffer.count - cursor < 4 { break }

            let length = Int(buffer[cursor + 2]) << 8 | Int(buffer[cursor + 3])
            if length < 2 {
                cursor += 1
                continue
            }
            let frameSize = length + 4
            if buffer.count - cursor < frameSize { break }

            let candidate = Array(buffer[cursor..<(cursor + frameSize)])
            if let frame = EyevueProtocol.parseFrame(candidate) {
                frames.append(frame)
            }
            cursor += frameSize
        }

        if cursor > 0 {
            buffer.removeFirst(cursor)
        }
        return frames
    }

    mutating func reset() {
        buffer.removeAll()
    }
}
