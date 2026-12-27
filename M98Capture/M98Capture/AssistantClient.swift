import Foundation

/// Настройки подключения к OpenAI-совместимому API.
/// Для прототипа ключ хранится на телефоне (UserDefaults). В рабочей версии ключ должен жить на сервере.
struct AssistantConfig: Equatable {
    var baseURL: String
    var apiKey: String
    var model: String

    static let defaultBaseURL = "https://api.freebuff.page/v1"
    static let defaultModel = "deepseek/deepseek-v4-flash"

    var chatCompletionsURL: URL? {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasSuffix("/chat/completions") {
            return URL(string: trimmed)
        }
        let base = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        return URL(string: base + "/chat/completions")
    }

    var isReady: Bool {
        chatCompletionsURL != nil
            && !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

struct ChatMessage: Identifiable, Equatable {
    enum Role: String {
        case user
        case assistant
    }

    let id = UUID()
    let role: Role
    let text: String
    let imageJPEG: Data?

    init(role: Role, text: String, imageJPEG: Data? = nil) {
        self.role = role
        self.text = text
        self.imageJPEG = imageJPEG
    }
}

enum AssistantError: LocalizedError {
    case notConfigured
    case badURL
    case http(status: Int, detail: String)
    case emptyReply

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Заполните адрес API, ключ и модель в настройках чата."
        case .badURL:
            return "Адрес API указан неверно. Пример: https://api.freebuff.page/v1"
        case .http(let status, let detail):
            if detail.isEmpty {
                return "Сервер ответил ошибкой \(status)."
            }
            return "Сервер ответил ошибкой \(status): \(detail)"
        case .emptyReply:
            return "Ответ модели пустой или не в формате OpenAI."
        }
    }
}

/// Простой клиент chat completions. Без сервера-прокси: запрос идёт с телефона напрямую.
enum AssistantClient {
    static let systemPrompt = """
    Ты — Buffy, дружелюбный ИИ-ассистент в приложении для умных очков M98. \
    Отвечай кратко и по делу, на языке пользователя. Если прислали фото с очков, опиши, что на нём видно, и ответь на вопрос.
    """

    static func send(messages: [ChatMessage], config: AssistantConfig) async throws -> String {
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !model.isEmpty else { throw AssistantError.notConfigured }
        guard let url = config.chatCompletionsURL else { throw AssistantError.badURL }

        var payloadMessages: [[String: Any]] = [
            ["role": "system", "content": systemPrompt]
        ]
        for message in messages {
            var item: [String: Any] = ["role": message.role.rawValue]
            if let jpeg = message.imageJPEG {
                let dataURL = "data:image/jpeg;base64," + jpeg.base64EncodedString()
                item["content"] = [
                    ["type": "text", "text": message.text],
                    ["type": "image_url", "image_url": ["url": dataURL]]
                ]
            } else {
                item["content"] = message.text
            }
            payloadMessages.append(item)
        }

        let body: [String: Any] = [
            "model": model,
            "messages": payloadMessages,
            "stream": false
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw AssistantError.http(status: 0, detail: error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let raw = String(data: data, encoding: .utf8) ?? ""
            let detail = String(raw.prefix(300))
            throw AssistantError.http(status: http.statusCode, detail: detail)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else {
            throw AssistantError.emptyReply
        }

        if let text = message["content"] as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw AssistantError.emptyReply }
            return trimmed
        }
        if let parts = message["content"] as? [[String: Any]] {
            let text = parts.compactMap { $0["text"] as? String }.joined()
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw AssistantError.emptyReply }
            return trimmed
        }
        throw AssistantError.emptyReply
    }
}
