import SwiftUI
import UIKit

struct ContentView: View {
    var onOpenChat: () -> Void = {}

    @EnvironmentObject private var glasses: GlassesController
    @EnvironmentObject private var chat: ChatModel
    @State private var showLog = false

    @AppStorage("assistant.baseURL") private var baseURL = AssistantConfig.defaultBaseURL
    @AppStorage("assistant.apiKey") private var apiKey = ""
    @AppStorage("assistant.model") private var model = AssistantConfig.defaultModel

    private var config: AssistantConfig {
        AssistantConfig(baseURL: baseURL, apiKey: apiKey, model: model)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(.systemGroupedBackground).ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        header
                        if glasses.isConnected {
                            connectedSection
                        } else {
                            scannerSection
                        }
                        statusCard
                        if let hotspot = glasses.hotspot {
                            hotspotCard(hotspot)
                        }
                        if let photo = glasses.photo {
                            photoCard(photo)
                        }
                        logCard
                    }
                    .padding(16)
                }
            }
            .navigationTitle("M98 Capture")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    // MARK: - Заголовок

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "eyeglasses")
                    .font(.title2)
                    .foregroundStyle(.blue)
                Text("M98 · проверка EyeVue")
                    .font(.title3.bold())
            }
            Text(connectionLabel)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var connectionLabel: String {
        if glasses.isConnected {
            return "Подключено: \(glasses.connectedName ?? "—")"
        }
        if glasses.isConnecting {
            return "Подключение…"
        }
        return "Очки не подключены"
    }

    // MARK: - Поиск и подключение

    private var scannerSection: some View {
        card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("1. Подключение по Bluetooth")
                        .font(.headline)
                    Spacer()
                    if glasses.isScanning {
                        ProgressView()
                    }
                }
                Text("Включите очки. В списке выберите M98-0898. Если имя другое, смотрите на самый сильный сигнал рядом с вами.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button {
                    glasses.startScan()
                } label: {
                    Label(glasses.isScanning ? "Идёт поиск…" : "Сканировать", systemImage: "antenna.radiowaves.left.and.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!glasses.canScan)

                if glasses.isConnecting {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Подключаюсь к очкам…")
                            .font(.subheadline)
                    }
                }

                ForEach(glasses.devices) { device in
                    Button {
                        glasses.connect(device)
                    } label: {
                        HStack {
                            Text(device.name)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                            Text("\(device.rssi) dBm")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(10)
                        .background(
                            Color(.tertiarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(glasses.isConnecting)
                }
            }
        }
    }

    // MARK: - Проверка протокола и съёмка

    private var connectedSection: some View {
        card {
            VStack(alignment: .leading, spacing: 12) {
                Text("2. Проверка протокола")
                    .font(.headline)

                infoRow("Сервис AA12", glasses.serviceFound ? "найден" : "не найден")
                infoRow("Версии (0x55)", glasses.deviceInfoText)
                infoRow("Код модели (0x64)", glasses.project)
                infoRow("Батарея", glasses.batteryText)
                infoRow("Файлов в памяти", glasses.mediaCount.map { String($0) } ?? "—")

                Text(glasses.protocolSummary)
                    .font(.footnote)
                    .foregroundStyle(glasses.serviceFound ? Color.secondary : Color.red)

                Divider()

                Button {
                    glasses.captureAndFetch()
                } label: {
                    HStack(spacing: 8) {
                        if glasses.isBusy {
                            ProgressView()
                                .tint(.white)
                        }
                        Text(glasses.isBusy ? "Идёт съёмка и передача…" : "Снять фото и забрать по Wi‑Fi")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!glasses.canCapture)

                Button {
                    onOpenChat()
                    Task {
                        await chat.captureAndAsk(glasses: glasses, config: config)
                    }
                } label: {
                    Label("Спросить ИИ: что передо мной?", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!glasses.canCapture || chat.isSending || chat.isCapturing)

                if !config.isReady {
                    Text("Чтобы спросить ИИ по фото, укажите адрес API, ключ и модель: вкладка «Чат» → шестерёнка.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Text("Приложение снимет обычный снимок в память очков, включит их Wi‑Fi, скачает самый свежий JPG и сохранит копию в «Файлы» → M98Capture.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button(role: .destructive) {
                    glasses.disconnect()
                } label: {
                    Text("Отключиться")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(glasses.isBusy)
            }
        }
    }

    // MARK: - Статус

    private var statusCard: some View {
        card {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    if glasses.isBusy || glasses.isConnecting || glasses.isScanning {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text("Что происходит")
                        .font(.headline)
                }
                Text(glasses.status)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Wi-Fi очков

    private func hotspotCard(_ info: EyevueHotspotInfo) -> some View {
        card {
            VStack(alignment: .leading, spacing: 8) {
                Label("Wi‑Fi очков", systemImage: "wifi")
                    .font(.headline)
                infoRow("Сеть", info.ssid)
                infoRow("Пароль", info.password)
                Text("Если iOS не подключился сам, откройте «Настройки» → «Wi‑Fi», выберите эту сеть и введите пароль. Держите приложение открытым.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
    }

    // MARK: - Снимок

    private func photoCard(_ photo: UIImage) -> some View {
        card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Снимок с очков")
                        .font(.headline)
                    Spacer()
                    Text(glasses.photoIsEnhanced ? "обработано" : "оригинал")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.blue.opacity(0.12), in: Capsule())
                        .foregroundStyle(.blue)
                }

                Image(uiImage: photo)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                HStack(spacing: 10) {
                    Button {
                        glasses.togglePhotoEnhancement()
                    } label: {
                        Text(glasses.photoIsEnhanced ? "Показать оригинал" : "Улучшить фото")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        glasses.savePhotoToLibrary()
                    } label: {
                        Label("В «Фото»", systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }

                Text("«Улучшить» включает мягкое шумоподавление, резкость и контраст. Это не создаёт новых деталей. Оригинал всегда остаётся в «Файлы» → M98Capture.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Журнал

    private var logCard: some View {
        card {
            DisclosureGroup(isExpanded: $showLog) {
                ScrollView {
                    Text(glasses.logs.isEmpty ? "Пока пусто." : glasses.logs.joined(separator: "\n"))
                        .font(.caption2.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 260)
            } label: {
                HStack {
                    Label("Журнал протокола", systemImage: "doc.text.magnifyingglass")
                    Spacer()
                    Text("\(glasses.logs.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Общие элементы

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.trailing)
        }
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
    }
}

#Preview {
    ContentView()
        .environmentObject(GlassesController())
        .environmentObject(ChatModel())
}
