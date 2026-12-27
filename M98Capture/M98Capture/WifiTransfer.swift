import Foundation
import NetworkExtension

struct EyevueHotspotInfo: Equatable {
    let ssid: String
    let password: String
}

struct EyevueManifestLocation {
    let host: String
    let manifest: EyevueManifest
    let isTSeries: Bool
}

enum TransferError: LocalizedError {
    case hostUnreachable
    case noPhoto
    case downloadFailed(String)
    case notAnImage

    var errorDescription: String? {
        switch self {
        case .hostUnreachable:
            return "Очки не ответили по Wi-Fi за 60 секунд. Проверьте, что телефон подключён к их сети."
        case .noPhoto:
            return "В памяти очков нет JPG-файлов."
        case .downloadFailed(let detail):
            return "Ошибка скачивания (\(detail))."
        case .notAnImage:
            return "Скачанный файл не является JPEG-снимком."
        }
    }
}

/// HTTP-клиент для точки доступа очков: список файлов и сам снимок.
struct GlassesHTTP {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 40
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        session = URLSession(configuration: configuration)
    }

    /// Пароль одинаковый для всех моделей EyeVue.
    static let hotspotPassword = "12345678"

    /// Просит iOS подключиться к точке доступа очков. Если пользователь уже подключён вручную,
    /// iOS может вернуть «alreadyAssociated» — это не ошибка.
    static func joinHotspot(ssid: String, password: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let configuration = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
            configuration.joinOnce = false
            NEHotspotConfigurationManager.shared.apply(configuration) { error in
                guard let error else {
                    continuation.resume()
                    return
                }
                let nsError = error as NSError
                if nsError.domain == NEHotspotConfigurationErrorDomain,
                   nsError.code == NEHotspotConfigurationError.alreadyAssociated.rawValue {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func leaveHotspot(ssid: String) {
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
    }

    /// Ищет очки на известных адресах EyeVue и читает список файлов.
    /// 192.168.1.254 — точка доступа для большинства моделей, 192.168.169.1 — T-серия,
    /// 192.168.49.207 — P2P-адрес из CyanBridge (на iPhone напрямую обычно недоступен, но проверить не вредно).
    func findManifest(timeoutSeconds: TimeInterval = 60) async throws -> EyevueManifestLocation {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        let hosts = ["192.168.1.254", "192.168.169.1", "192.168.49.207"]

        while Date() < deadline {
            for host in hosts {
                if host == "192.168.169.1",
                   let manifest = try? await fetchManifest(host: host, tSeries: true) {
                    return EyevueManifestLocation(host: host, manifest: manifest, isTSeries: true)
                }
                if let manifest = try? await fetchManifest(host: host, tSeries: false) {
                    return EyevueManifestLocation(host: host, manifest: manifest, isTSeries: false)
                }
                if host != "192.168.169.1",
                   let manifest = try? await fetchManifest(host: host, tSeries: true) {
                    return EyevueManifestLocation(host: host, manifest: manifest, isTSeries: true)
                }
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        throw TransferError.hostUnreachable
    }

    func downloadPhoto(host: String, item: EyevueMediaItem) async throws -> Data {
        let paths = photoPaths(for: item)
        var lastError: Error = TransferError.downloadFailed(item.fileName)

        for path in paths {
            guard let url = URL(string: "http://\(host)/\(path)") else { continue }
            do {
                let (data, response) = try await session.data(from: url)
                if let http = response as? HTTPURLResponse,
                   !(200..<300).contains(http.statusCode) {
                    lastError = TransferError.downloadFailed("HTTP \(http.statusCode)")
                    continue
                }
                guard data.count > 1024 else {
                    lastError = TransferError.downloadFailed("файл пустой")
                    continue
                }
                guard data.starts(with: [0xFF, 0xD8] as [UInt8]) else {
                    lastError = TransferError.notAnImage
                    continue
                }
                return data
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func fetchManifest(host: String, tSeries: Bool) async throws -> EyevueManifest {
        let urlString = tSeries
            ? "http://\(host)/app/getfilelist"
            : "http://\(host)/?custom=1&cmd=3015"
        guard let url = URL(string: urlString) else {
            throw TransferError.hostUnreachable
        }
        let body = try await text(from: url)
        return tSeries
            ? try EyevueProtocol.parseManifestJSON(body)
            : try EyevueProtocol.parseManifestXML(body)
    }

    private func text(from url: URL) async throws -> String {
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw TransferError.downloadFailed("HTTP")
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func photoPaths(for item: EyevueMediaItem) -> [String] {
        let remote = item.remoteName
        var paths: [String] = []
        if remote.lowercased().hasPrefix("dcim/") {
            paths.append(remote)
        } else {
            paths.append("DCIM/100HUNTI/\(remote)")
            paths.append(remote)
        }
        return paths.map(encodePath)
    }

    private func encodePath(_ path: String) -> String {
        path.split(separator: "/").map { segment in
            String(segment).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(segment)
        }.joined(separator: "/")
    }
}
