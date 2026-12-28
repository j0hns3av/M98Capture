import SwiftUI
import UIKit

@MainActor
final class ChatModel: ObservableObject {
    @Published var messages: [ChatMessage] = []
    @Published var input = ""
    @Published var isSending = false
    @Published var isCapturing = false
    @Published var errorText: String?
    @Published var pendingImage: Data?

    func send(config: AssistantConfig) async {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || pendingImage != nil, !isSending, !isCapturing else { return }
        let question = text.isEmpty ? "Что на фото?" : text
        let image = pendingImage
        input = ""
        pendingImage = nil
        await perform(question: question, image: image, config: config)
    }

    /// Снимает новое фото с очков и сразу спрашивает модель, что на нём видно.
    func captureAndAsk(
        glasses: GlassesController,
        config: AssistantConfig,
        question: String = "Что передо мной?"
    ) async {
        guard !isSending, !isCapturing else { return }
        errorText = nil
        guard config.isReady else {
            errorText = "Заполните адрес API, ключ и модель в настройках (шестерёнка справа сверху)."
            return
        }
        isCapturing = true
        let photo = await glasses.captureForQuestion()
        isCapturing = false
        guard let photo else {
            errorText = "Не удалось получить фото: \(glasses.status)"
            return
        }
        guard let jpeg = photo.jpegData(compressionQuality: 0.8) else {
            errorText = "Не удалось подготовить фото к отправке."
            return
        }
        await perform(question: question, image: jpeg, config: config)
    }

    private func perform(question: String, image: Data?, config: AssistantConfig) async {
        messages.append(ChatMessage(role: .user, text: question, imageJPEG: image))
        errorText = nil
        isSending = true
        defer { isSending = false }
        do {
            let reply = try await AssistantClient.send(messages: messages, config: config)
            messages.append(ChatMessage(role: .assistant, text: reply))
        } catch {
            errorText = error.localizedDescription
        }
    }

    func test(config: AssistantConfig) async -> String {
        do {
            let reply = try await AssistantClient.send(
                messages: [ChatMessage(role: .user, text: "Проверка связи. Ответь одним коротким предложением.")],
                config: config
            )
            return "Ответ модели: \(reply)"
        } catch {
            return "Ошибка: \(error.localizedDescription)"
        }
    }

    func clear() {
        messages = []
        errorText = nil
    }
}

struct ChatView: View {
    @EnvironmentObject private var glasses: GlassesController
    @EnvironmentObject private var chat: ChatModel
    @State private var showSettings = false

    @AppStorage("assistant.baseURL") private var baseURL = AssistantConfig.defaultBaseURL
    @AppStorage("assistant.apiKey") private var apiKey = ""
    @AppStorage("assistant.model") private var model = AssistantConfig.defaultModel

    private var config: AssistantConfig {
        AssistantConfig(baseURL: baseURL, apiKey: apiKey, model: model)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                messagesArea
                if let errorText = chat.errorText {
                    errorBanner(errorText)
                }
                composer
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("ИИ-ассистент")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if !chat.messages.isEmpty {
                        Button(role: .destructive) {
                            chat.clear()
                        } label: {
                            Image(systemName: "trash")
                        }
                        .accessibilityLabel("Очистить чат")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Настройки ИИ")
                }
            }
            .sheet(isPresented: $showSettings) {
                AssistantSettingsView()
            }
        }
    }

    // MARK: - Сообщения

    private var messagesArea: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if chat.messages.isEmpty {
                        emptyHint
                    }
                    ForEach(chat.messages) { message in
                        messageBubble(message)
                            .id(message.id)
                    }
                    if chat.isSending || chat.isCapturing {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(chat.isCapturing ? "Снимаю фото с очков…" : "Модель думает…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 4)
                        .id("typing")
                    }
                    Color.clear
                        .frame(height: 1)
                        .id("bottom")
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: chat.messages.count) { _ in
                withAnimation {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onChange(of: chat.isSending) { sending in
                if sending {
                    withAnimation {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
            }
            .onChange(of: chat.isCapturing) { capturing in
                if capturing {
                    withAnimation {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
            }
        }
    }

    private var emptyHint: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Чат с ИИ", systemImage: "bubble.left.and.bubble.right")
                .font(.headline)
            Text("Это тестовый режим без сервера: запрос идёт с телефона напрямую в OpenAI-совместимый API. Укажите адрес, ключ и модель в настройках (шестерёнка справа сверху).")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if glasses.photo != nil {
                Text("Кнопка с фото добавит последний снимок с очков к следующему вопросу.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func messageBubble(_ message: ChatMessage) -> some View {
        HStack {
            if message.role == .user {
                Spacer(minLength: 40)
            }
            VStack(alignment: .leading, spacing: 6) {
                if let jpeg = message.imageJPEG, let image = UIImage(data: jpeg) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                if !message.text.isEmpty {
                    Text(message.text)
                        .font(.body)
                        .foregroundStyle(message.role == .user ? Color.white : Color.primary)
                        .textSelection(.enabled)
                }
            }
            .padding(10)
            .background(
                message.role == .user ? Color.accentColor : Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            if message.role == .assistant {
                Spacer(minLength: 40)
            }
        }
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.footnote)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    // MARK: - Ввод

    private var composer: some View {
        VStack(spacing: 8) {
            if let jpeg = chat.pendingImage, let image = UIImage(data: jpeg) {
                HStack(spacing: 10) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Text("Фото с очков будет отправлено с вопросом")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        chat.pendingImage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Убрать фото")
                }
                .padding(.horizontal, 12)
            }

            HStack(alignment: .bottom, spacing: 8) {
                if let photo = glasses.photo, chat.pendingImage == nil, !chat.isSending, !chat.isCapturing {
                    Button {
                        chat.pendingImage = photo.jpegData(compressionQuality: 0.8)
                    } label: {
                        Image(systemName: "photo.on.rectangle")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Прикрепить фото с очков")
                }

                TextField("Спросите что-нибудь…", text: $chat.input, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    .disabled(chat.isSending || chat.isCapturing)

                Button {
                    Task {
                        await chat.send(config: config)
                    }
                } label: {
                    if chat.isSending || chat.isCapturing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title2)
                    }
                }
                .disabled(chat.isSending || chat.isCapturing || (chat.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && chat.pendingImage == nil))
                .accessibilityLabel("Отправить")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }
}

// MARK: - Настройки API

struct AssistantSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var chat = ChatModel()
    @State private var testResult: String?
    @State private var isTesting = false

    @AppStorage("assistant.baseURL") private var baseURL = AssistantConfig.defaultBaseURL
    @AppStorage("assistant.apiKey") private var apiKey = ""
    @AppStorage("assistant.model") private var model = AssistantConfig.defaultModel

    private var config: AssistantConfig {
        AssistantConfig(baseURL: baseURL, apiKey: apiKey, model: model)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Адрес API", text: $baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField("Ключ API", text: $apiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Модель", text: $model)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("OpenAI-совместимый API")
                } footer: {
                    Text("Для Freebuff API: адрес https://api.freebuff.page/v1, ключ fb-free-… со страницы freebuff.com/?settings=api. В прототипе ключ хранится только на этом телефоне.")
                }

                Section {
                    Button {
                        Task {
                            isTesting = true
                            testResult = nil
                            testResult = await chat.test(config: config)
                            isTesting = false
                        }
                    } label: {
                        HStack {
                            Text("Проверить запрос")
                            Spacer()
                            if isTesting {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(isTesting || !config.isReady)

                    if !config.isReady {
                        Text("Заполните все три поля, чтобы отправить тестовый запрос.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    if let testResult {
                        Text(testResult)
                            .font(.footnote)
                            .textSelection(.enabled)
                    }
                } header: {
                    Text("Проверка связи")
                }
            }
            .navigationTitle("Настройки ИИ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") {
                        dismiss()
                    }
                }
            }
        }
    }
}

#Preview {
    ChatView()
        .environmentObject(GlassesController())
        .environmentObject(ChatModel())
}
