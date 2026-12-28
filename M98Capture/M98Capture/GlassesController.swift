import Combine
import CoreBluetooth
import Photos
import UIKit

struct DiscoveredGlasses: Identifiable {
    let id: UUID
    let name: String
    let rssi: Int
    let peripheral: CBPeripheral
}

@MainActor
final class GlassesController: NSObject, ObservableObject {
    @Published var devices: [DiscoveredGlasses] = []
    @Published var isScanning = false
    @Published var isConnecting = false
    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published var connectedName: String?
    @Published var serviceFound = false
    @Published var deviceInfoText = "—"
    @Published var project = "—"
    @Published var batteryText = "—"
    @Published var mediaCount: Int?
    @Published var protocolSummary = "Подключитесь к очкам, чтобы проверить протокол."
    @Published var status = "Включите Bluetooth. Приложение начнёт поиск очков."
    @Published var isBusy = false
    @Published var hotspot: EyevueHotspotInfo?
    @Published var photo: UIImage?
    @Published private(set) var originalPhoto: UIImage?
    @Published var photoIsEnhanced = false
    @Published var logs: [String] = []

    var isConnected: Bool { connectedName != nil }
    var canScan: Bool { bluetoothState == .poweredOn && !isConnecting && !isScanning }
    var canCapture: Bool { isConnected && serviceFound && !isBusy }

    private var central: CBCentralManager!
    private var foundPeripherals: [UUID: CBPeripheral] = [:]
    private var foundNames: [UUID: String] = [:]
    private var foundRSSI: [UUID: Int] = [:]
    private var activePeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var photoCharacteristic: CBCharacteristic?
    private var decoder = EyevueFrameDecoder()
    private var sessionStarted = false
    private var listedAllServices = false
    private var scanGeneration = 0
    private var connectGeneration = 0
    private var wifiContinuation: CheckedContinuation<String?, Never>?
    private var wifiTimeoutTask: Task<Void, Never>?
    private var wifiFailure: String?
    private var batteryPercent: Int?
    private let http = GlassesHTTP()
    private static let lastDeviceKey = "glasses.lastPeripheralUUID"
    private var reconnectTask: Task<Void, Never>?

    private var savedPeripheralID: UUID? {
        get {
            guard let raw = UserDefaults.standard.string(forKey: Self.lastDeviceKey) else { return nil }
            return UUID(uuidString: raw)
        }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.uuidString, forKey: Self.lastDeviceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.lastDeviceKey)
            }
        }
    }

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - Поиск и подключение

    func startScan() {
        guard central.state == .poweredOn else {
            status = "Bluetooth ещё не готов или выключен."
            return
        }
        scanGeneration += 1
        let generation = scanGeneration
        central.stopScan()
        devices = []
        foundPeripherals.removeAll()
        foundNames.removeAll()
        foundRSSI.removeAll()
        isScanning = true
        status = "Ищу BLE-устройства. Выберите M98-0898 в списке."
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, self.scanGeneration == generation, self.isScanning else { return }
            self.scanGeneration += 1
            self.central.stopScan()
            self.isScanning = false
            if self.devices.isEmpty {
                self.status = "BLE-устройства не найдены. Проверьте, что очки включены, и повторите поиск."
            } else if !self.isConnected {
                self.status = "Выберите очки в списке."
            }
        }
    }

    func stopScan() {
        scanGeneration += 1
        if central.state == .poweredOn {
            central.stopScan()
        }
        isScanning = false
    }

    func connect(_ device: DiscoveredGlasses) {
        guard central.state == .poweredOn else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        beginConnect(device.peripheral, name: device.name)
    }

    @discardableResult
    private func beginConnect(_ peripheral: CBPeripheral, name: String) -> Int {
        stopScan()
        if let old = activePeripheral, old !== peripheral {
            old.delegate = nil
            central.cancelPeripheralConnection(old)
        }
        resetConnection()
        hotspot = nil
        photo = nil
        originalPhoto = nil
        photoIsEnhanced = false

        connectGeneration += 1
        let generation = connectGeneration
        activePeripheral = peripheral
        peripheral.delegate = self
        isConnecting = true
        status = "Подключаюсь к \(name)…"
        log("Подключение к \(name)…")
        central.connect(peripheral, options: nil)

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self,
                  self.connectGeneration == generation,
                  self.isConnecting,
                  self.activePeripheral === peripheral else { return }
            self.central.cancelPeripheralConnection(peripheral)
            self.resetConnection()
            self.status = "Не удалось подключиться к \(name) за 12 секунд."
            self.log("Таймаут подключения к \(name)")
        }
        return generation
    }

    /// Ищет очки, с которыми приложение работало в прошлый раз, и подключается к ним автоматически.
    @discardableResult
    private func connectSavedDeviceIfAny() -> Bool {
        guard let identifier = savedPeripheralID,
              let peripheral = central.retrievePeripherals(withIdentifiers: [identifier]).first else {
            return false
        }
        log("Найдены последние очки. Подключаюсь автоматически…")
        let generation = beginConnect(peripheral, name: peripheral.name ?? "M98")
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 13_000_000_000)
            guard let self,
                  self.connectGeneration == generation,
                  !self.isConnected,
                  !self.isConnecting,
                  !self.isScanning else { return }
            self.status = "Очки не ответили. Ищу их заново…"
            self.startScan()
        }
        return true
    }

    /// После неожиданного обрыва пробует переподключиться к тем же очкам несколько раз.
    private func scheduleAutoReconnect(identifier: UUID) {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            let delays: [UInt64] = [2, 4, 6, 10, 15]
            for (index, delay) in delays.enumerated() {
                guard let self, !Task.isCancelled else { return }
                self.status = "Связь с очками потеряна. Переподключаюсь… (попытка \(index + 1) из \(delays.count))"
                self.log("Автопереподключение: попытка \(index + 1) из \(delays.count)")
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                guard !Task.isCancelled else { return }
                guard self.central.state == .poweredOn,
                      !self.isConnected,
                      !self.isConnecting,
                      !self.isBusy,
                      self.activePeripheral == nil else { return }
                guard let peripheral = self.central.retrievePeripherals(withIdentifiers: [identifier]).first else {
                    continue
                }
                let generation = self.beginConnect(peripheral, name: peripheral.name ?? "M98")
                let connected = await self.waitForConnect(generation: generation, timeoutSeconds: 12)
                if connected {
                    self.log("Автопереподключение: связь восстановлена")
                    return
                }
            }
            guard let self, !Task.isCancelled, !self.isConnected else { return }
            self.status = "Не удалось переподключиться к очкам. Нажмите «Сканировать»."
        }
    }

    private func waitForConnect(generation: Int, timeoutSeconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if isConnected { return true }
            if connectGeneration != generation || !isConnecting { return false }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        return isConnected
    }

    func disconnect() {
        guard !isBusy else { return }
        stopScan()
        reconnectTask?.cancel()
        reconnectTask = nil
        savedPeripheralID = nil
        connectGeneration += 1
        let peripheral = activePeripheral
        activePeripheral = nil
        peripheral?.delegate = nil
        if let peripheral {
            central.cancelPeripheralConnection(peripheral)
        }
        resetConnection()
        hotspot = nil
        status = "Отключено. Нажмите «Сканировать»."
        log("Отключено пользователем")
    }

    private func resetConnection() {
        connectGeneration += 1
        finishWifiWait(ssid: nil, failure: "Связь с очками потеряна.")
        activePeripheral?.delegate = nil
        activePeripheral = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        photoCharacteristic = nil
        decoder.reset()
        sessionStarted = false
        listedAllServices = false
        isConnecting = false
        connectedName = nil
        serviceFound = false
        deviceInfoText = "—"
        project = "—"
        batteryText = "—"
        mediaCount = nil
        protocolSummary = "Подключитесь к очкам, чтобы проверить протокол."
        batteryPercent = nil
    }

    private func handleBluetoothUnavailable(_ message: String) {
        scanGeneration += 1
        isScanning = false
        if activePeripheral != nil || connectedName != nil || isConnecting {
            resetConnection()
            hotspot = nil
        }
        status = message
    }

    // MARK: - Команды

    @discardableResult
    private func send(_ data: Data) -> Bool {
        guard let peripheral = activePeripheral,
              peripheral.state == .connected,
              let characteristic = writeCharacteristic else {
            return false
        }
        let type: CBCharacteristicWriteType
        if characteristic.properties.contains(.write) {
            type = .withResponse
        } else if characteristic.properties.contains(.writeWithoutResponse) {
            type = .withoutResponse
        } else {
            return false
        }
        peripheral.writeValue(data, for: characteristic, type: type)
        return true
    }

    private func startSessionIfNeeded() {
        guard !sessionStarted,
              writeCharacteristic != nil,
              activePeripheral?.state == .connected else { return }
        sessionStarted = true

        Task { [weak self] in
            guard let self else { return }
            let startup: [(String, Data)] = [
                ("модель 0x64", EyevueProtocol.getCustomer),
                ("батарея 0x17", EyevueProtocol.getBattery),
                ("версии 0x55", EyevueProtocol.getDeviceInfo),
                ("счётчик файлов 0x40", EyevueProtocol.getMediaCount)
            ]
            for (label, packet) in startup {
                guard self.sessionStarted, self.send(packet) else { return }
                self.log("→ \(label)")
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    private func handle(_ frame: EyevueFrame) {
        let preview = frame.payload.prefix(24).map { String(format: "%02X", $0) }.joined(separator: " ")
        log("← 0x\(String(format: "%02X", frame.command)) [\(frame.payload.count)] \(preview)")

        if let info = EyevueProtocol.parseDeviceInfo(command: frame.command, payload: frame.payload) {
            deviceInfoText = "BT \(info.bluetooth) · ISP \(info.camera ?? "—") · HW \(info.hardwareVersion)"
            let bluetoothMatches = info.bluetooth == "1.0.8"
            let cameraMatches = info.camera == "1.4.4"
            if bluetoothMatches && cameraMatches {
                protocolSummary = "Совпадение с вашим M98: BT 1.0.8, ISP 1.4.4. EyeVue-команды отвечают."
            } else if bluetoothMatches || cameraMatches {
                protocolSummary = "EyeVue-команды отвечают. Одна версия совпала с вашим экраном, вторая отличается."
            } else {
                protocolSummary = "EyeVue-команды отвечают, но версии отличаются от вашего экрана."
            }
            log("Device info, сырые байты: \(info.rawHex)")
        }

        if let text = EyevueProtocol.parseProject(command: frame.command, payload: frame.payload) {
            project = text
            log("Код модели: \(text)")
        }

        if let battery = EyevueProtocol.parseBattery(command: frame.command, payload: frame.payload) {
            batteryPercent = battery.percent
            batteryText = "\(battery.percent)%\(battery.charging ? " · зарядка" : "")"
        }

        if let count = EyevueProtocol.parseMediaCount(command: frame.command, payload: frame.payload) {
            mediaCount = count
        }

        if let ssid = EyevueProtocol.parseWiFiSSID(command: frame.command, payload: frame.payload) {
            finishWifiWait(ssid: ssid, failure: nil)
        }

        if EyevueProtocol.isWiFiRefusal(command: frame.command, payload: frame.payload) {
            let lowBattery = (batteryPercent ?? 100) <= 19
            let message = lowBattery
                ? "Очки отказали: низкий заряд (нужно больше 19%)."
                : "Очки отказали включить Wi‑Fi: идёт запись или Wi‑Fi уже занят."
            finishWifiWait(ssid: nil, failure: message)
        }
    }

    // MARK: - Wi-Fi

    private func finishWifiWait(ssid: String?, failure: String?) {
        wifiTimeoutTask?.cancel()
        wifiTimeoutTask = nil
        if let failure {
            wifiFailure = failure
        }
        guard let continuation = wifiContinuation else { return }
        wifiContinuation = nil
        continuation.resume(returning: ssid)
    }

    private func startHotspotAndWait() async -> (ssid: String?, error: String?) {
        guard isConnected else {
            return (nil, "Очки не подключены по Bluetooth.")
        }
        finishWifiWait(ssid: nil, failure: nil)
        wifiFailure = nil

        let ssid: String? = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            wifiContinuation = continuation
            guard send(EyevueProtocol.startHotspot) else {
                wifiContinuation = nil
                wifiFailure = "Не удалось отправить команду Wi‑Fi: нет связи с очками."
                continuation.resume(returning: nil)
                return
            }
            log("→ Точка доступа Wi‑Fi (0x39 30)")
            wifiTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled, let self else { return }
                self.finishWifiWait(ssid: nil, failure: "Очки не прислали имя Wi‑Fi за 15 секунд.")
            }
        }
        return (ssid, wifiFailure)
    }

    // MARK: - Съёмка и получение снимка

    func captureAndFetch() {
        Task { [weak self] in
            _ = await self?.captureForQuestion()
        }
    }

    /// Снимает фото и забирает его по Wi‑Fi. Возвращает снимок или nil; причина остаётся в status.
    func captureForQuestion() async -> UIImage? {
        guard !isBusy else {
            status = "Идёт другая операция с очками. Подождите."
            return nil
        }
        guard isConnected else {
            status = "Очки не подключены по Bluetooth."
            return nil
        }
        guard serviceFound else {
            status = "Команда недоступна: сервис EyeVue не найден."
            return nil
        }
        isBusy = true
        photo = nil
        originalPhoto = nil
        photoIsEnhanced = false
        hotspot = nil
        status = "Снимаю фото в память очков…"
        await runCaptureFlow()
        isBusy = false
        return photo
    }

    private func runCaptureFlow() async {
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }

        guard send(EyevueProtocol.takePhoto) else {
            status = "Не удалось отправить команду фото: нет связи с очками."
            return
        }
        log("→ Фото в память очков (0x22 30)")
        try? await Task.sleep(nanoseconds: 2_500_000_000)

        guard isConnected else {
            status = "BLE-связь с очками потеряна до включения Wi‑Fi."
            return
        }

        status = "Включаю Wi‑Fi очков…"
        let (ssid, wifiError) = await startHotspotAndWait()
        guard let ssid else {
            status = wifiError ?? "Очки не включили Wi‑Fi."
            log("Wi‑Fi не включён: \(wifiError ?? "нет ответа")")
            return
        }

        let info = EyevueHotspotInfo(ssid: ssid, password: GlassesHTTP.hotspotPassword)
        hotspot = info
        log("Сеть очков: \(ssid)")

        var joined = false
        for attempt in 0..<2 {
            do {
                try await GlassesHTTP.joinHotspot(ssid: ssid, password: info.password)
                joined = true
                log("Телефон подключён к \(ssid)")
                status = "Телефон в сети очков. Ищу список файлов…"
                break
            } catch {
                log("Автоподключение к \(ssid) не удалось (попытка \(attempt + 1)): \(error.localizedDescription)")
                status = "Не удалось подключиться к Wi‑Fi очков. Пробую ещё раз…"
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        if !joined {
            status = "Подключите телефон к Wi‑Fi «\(ssid)» вручную (пароль \(info.password)). Ищу очки…"
        }

        defer {
            _ = send(EyevueProtocol.finishAndKeepFiles)
            log("→ Конец Wi‑Fi-режима, файлы оставлены в памяти (0x44 30 01)")
            GlassesHTTP.leaveHotspot(ssid: info.ssid)
        }

        let manifestResult = await findManifestWithRetry(ssid: ssid, password: info.password, joined: joined)
        guard let found = manifestResult.location else {
            let detail = manifestResult.error ?? "очки не ответили по Wi‑Fi"
            log("Wi‑Fi-передача: \(detail)")
            status = "Не удалось забрать фото: \(detail)"
            return
        }

        do {
            guard let item = found.manifest.newestPhoto else {
                throw TransferError.noPhoto
            }
            log("Список: \(found.manifest.items.count) файлов, IP \(found.host), T-серия: \(found.isTSeries)")
            status = "Скачиваю \(item.fileName)…"

            var data: Data?
            var downloadError: Error?
            for attempt in 0..<2 {
                do {
                    data = try await http.downloadPhoto(host: found.host, item: item)
                    break
                } catch {
                    downloadError = error
                    log("Скачивание не удалось (попытка \(attempt + 1)): \(error.localizedDescription)")
                    if attempt == 0 {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                    }
                }
            }
            guard let data else {
                throw downloadError ?? TransferError.downloadFailed(item.fileName)
            }
            guard let image = UIImage(data: data) else {
                throw TransferError.notAnImage
            }
            let width = Int(image.size.width * image.scale)
            let height = Int(image.size.height * image.scale)
            originalPhoto = image
            photo = image
            photoIsEnhanced = false
            saveToDocuments(data)
            log("← Фото \(item.fileName): \(data.count) байт, \(width)×\(height)")
            status = "Фото получено: \(width)×\(height), \(data.count / 1024) КБ. Можно сохранить в «Фото»."
        } catch {
            log("Wi‑Fi-передача: \(error.localizedDescription)")
            status = "Не удалось забрать фото: \(error.localizedDescription)"
        }
    }

    /// Ищет список файлов. Если очки не ответили, переподключает Wi‑Fi и пробует ещё раз.
    private func findManifestWithRetry(ssid: String, password: String, joined: Bool) async -> (location: EyevueManifestLocation?, error: String?) {
        if joined {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }
        var lastError: String?
        for attempt in 0..<2 {
            do {
                let location = try await http.findManifest(timeoutSeconds: 45)
                return (location, nil)
            } catch {
                lastError = error.localizedDescription
                log("Очки не ответили по Wi‑Fi (попытка \(attempt + 1)): \(lastError ?? "")")
                if attempt == 0 {
                    status = "Очки не ответили. Переподключаю Wi‑Fi очков и пробую снова…"
                    do {
                        try await GlassesHTTP.joinHotspot(ssid: ssid, password: password)
                    } catch {
                        log("Повторное автоподключение к \(ssid) не удалось: \(error.localizedDescription)")
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
        }
        return (nil, lastError)
    }

    private func saveToDocuments(_ data: Data) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "M98-\(formatter.string(from: Date())).jpg"
        guard let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }
        do {
            try data.write(to: folder.appendingPathComponent(name), options: .atomic)
            log("Файл сохранён в «Файлы» → M98Capture → \(name)")
        } catch {
            log("Не удалось сохранить файл: \(error.localizedDescription)")
        }
    }

    // MARK: - Обработка и сохранение снимка

    func togglePhotoEnhancement() {
        guard let original = originalPhoto else { return }
        if photoIsEnhanced {
            photo = original
            photoIsEnhanced = false
            status = "Показан исходный снимок."
            return
        }
        status = "Обрабатываю фото: шум, резкость, контраст…"
        guard let enhanced = PhotoEnhancer.enhance(original) else {
            status = "Обработка не удалась. Исходное фото не изменено."
            return
        }
        photo = enhanced
        photoIsEnhanced = true
        status = "Показана мягкая обработка. Детали, которых нет в исходнике, она не вернёт."
    }

    func savePhotoToLibrary() {
        guard let image = photo else { return }
        status = "Запрашиваю доступ к «Фото»…"

        Task { [weak self] in
            guard let self else { return }
            let authorization: PHAuthorizationStatus = await withCheckedContinuation { continuation in
                PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                    continuation.resume(returning: status)
                }
            }
            guard authorization == .authorized || authorization == .limited else {
                self.status = "Нет доступа к «Фото». Разрешите его в настройках iOS."
                return
            }

            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    PHPhotoLibrary.shared().performChanges({
                        _ = PHAssetChangeRequest.creationRequestForAsset(from: image)
                    }, completionHandler: { success, error in
                        if success {
                            continuation.resume()
                        } else {
                            continuation.resume(
                                throwing: error ?? TransferError.downloadFailed("Не удалось сохранить в «Фото»")
                            )
                        }
                    })
                }
                self.status = self.photoIsEnhanced
                    ? "Обработанное фото сохранено в «Фото»."
                    : "Оригинал сохранён в «Фото»."
            } catch {
                self.status = "Не удалось сохранить в «Фото»: \(error.localizedDescription)"
            }
        }
    }

    private func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        logs.append("\(formatter.string(from: Date())) \(message)")
        if logs.count > 200 {
            logs.removeFirst(logs.count - 200)
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension GlassesController: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        Task { @MainActor [weak self] in
            self?.bluetoothStateDidChange(state)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = peripheral.name ?? advertisedName
        let identifier = peripheral.identifier
        let rssi = RSSI.intValue
        Task { @MainActor [weak self] in
            self?.didDiscover(peripheral, identifier: identifier, name: name, rssi: rssi)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor [weak self] in
            self?.didConnect(peripheral)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        let message = error?.localizedDescription
        Task { @MainActor [weak self] in
            self?.didFailToConnect(peripheral, message: message)
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        let message = error?.localizedDescription
        Task { @MainActor [weak self] in
            self?.didDisconnect(peripheral, message: message)
        }
    }
}

// MARK: - CBPeripheralDelegate

extension GlassesController: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let message = error?.localizedDescription
        Task { @MainActor [weak self] in
            self?.didDiscoverServices(peripheral, message: message)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        let message = error?.localizedDescription
        Task { @MainActor [weak self] in
            self?.didDiscoverCharacteristics(peripheral, message: message)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let message = error?.localizedDescription
        Task { @MainActor [weak self] in
            self?.didUpdateNotificationState(peripheral, characteristic: characteristic, message: message)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let value = characteristic.value
        let uuid = characteristic.uuid
        let message = error?.localizedDescription
        Task { @MainActor [weak self] in
            self?.didUpdateValue(peripheral, uuid: uuid, value: value, message: message)
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let message = error?.localizedDescription
        Task { @MainActor [weak self] in
            guard let self, let message else { return }
            self.log("Ошибка записи в AA13: \(message)")
        }
    }
}

// MARK: - Обработка событий на главном потоке

private extension GlassesController {
    func bluetoothStateDidChange(_ state: CBManagerState) {
        bluetoothState = state
        switch state {
        case .poweredOn:
            if !isConnected && !isConnecting && !isScanning {
                if !connectSavedDeviceIfAny() {
                    startScan()
                }
            }
        case .poweredOff:
            handleBluetoothUnavailable("Bluetooth выключен. Включите его и повторите поиск.")
        case .unauthorized:
            handleBluetoothUnavailable("Приложению не разрешён Bluetooth. Включите доступ в настройках iOS.")
        case .unsupported:
            handleBluetoothUnavailable("Это устройство не поддерживает Bluetooth LE.")
        case .resetting:
            status = "Bluetooth перезапускается…"
        case .unknown:
            status = "Проверяю Bluetooth…"
        @unknown default:
            break
        }
    }

    func didDiscover(_ peripheral: CBPeripheral, identifier: UUID, name: String?, rssi: Int) {
        guard isScanning, !isConnecting else { return }
        foundPeripherals[identifier] = peripheral
        foundNames[identifier] = name ?? foundNames[identifier] ?? "Без имени"
        foundRSSI[identifier] = rssi

        let list = foundPeripherals.keys.compactMap { id -> DiscoveredGlasses? in
            guard let item = foundPeripherals[id] else { return nil }
            return DiscoveredGlasses(
                id: id,
                name: foundNames[id] ?? "Без имени",
                rssi: foundRSSI[id] ?? -127,
                peripheral: item
            )
        }
        let sorted = list.sorted { lhs, rhs in
            let leftIsM98 = lhs.name.hasPrefix("M98")
            let rightIsM98 = rhs.name.hasPrefix("M98")
            if leftIsM98 != rightIsM98 {
                return leftIsM98
            }
            return lhs.rssi > rhs.rssi
        }
        devices = Array(sorted.prefix(30))
    }

    func didConnect(_ peripheral: CBPeripheral) {
        guard activePeripheral === peripheral else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        connectGeneration += 1
        isConnecting = false
        savedPeripheralID = peripheral.identifier
        connectedName = peripheral.name ?? foundNames[peripheral.identifier] ?? "M98"
        status = "Bluetooth подключён. Ищу сервис AA12…"
        log("Подключено: \(connectedName ?? "—"). Ищу сервис AA12")
        peripheral.discoverServices([EyevueProtocol.serviceUUID])
    }

    func didFailToConnect(_ peripheral: CBPeripheral, message: String?) {
        guard activePeripheral === peripheral else { return }
        let name = foundNames[peripheral.identifier] ?? "очкам"
        resetConnection()
        status = "Не удалось подключиться к \(name)."
        log("Ошибка подключения: \(message ?? "без описания")")
    }

    func didDisconnect(_ peripheral: CBPeripheral, message: String?) {
        guard activePeripheral === peripheral else { return }
        let wasBusy = isBusy
        let identifier = peripheral.identifier
        log("BLE-связь потеряна: \(message ?? "без ошибки")")
        resetConnection()
        hotspot = nil
        if wasBusy {
            status = "BLE-связь потеряна. Wi‑Fi-передача может продолжиться."
        } else if identifier == savedPeripheralID, central.state == .poweredOn {
            scheduleAutoReconnect(identifier: identifier)
        } else {
            status = "Связь с очками потеряна. Нажмите «Сканировать»."
        }
    }

    func didDiscoverServices(_ peripheral: CBPeripheral, message: String?) {
        guard activePeripheral === peripheral else { return }
        if let message {
            log("Ошибка поиска сервисов: \(message)")
        }
        let services = peripheral.services ?? []
        if let service = services.first(where: { $0.uuid == EyevueProtocol.serviceUUID }) {
            log("Сервис AA12 найден")
            peripheral.discoverCharacteristics(
                [EyevueProtocol.writeUUID, EyevueProtocol.notifyUUID, EyevueProtocol.photoNotifyUUID],
                for: service
            )
            return
        }

        if !listedAllServices {
            listedAllServices = true
            log("Сервиса AA12 нет в первом списке. Запрашиваю все сервисы…")
            peripheral.discoverServices(nil)
            return
        }

        let list = services.map { $0.uuid.uuidString }.sorted().joined(separator: ", ")
        serviceFound = false
        protocolSummary = "Сервис AA12 не найден. Похоже, это другой BLE-протокол."
        status = "Сервис EyeVue AA12 не найден. Протокол из открытых репозиториев к этим очкам не подходит."
        log("Все сервисы: \(list.isEmpty ? "пусто" : list)")
    }

    func didDiscoverCharacteristics(_ peripheral: CBPeripheral, message: String?) {
        guard activePeripheral === peripheral else { return }
        if let message {
            log("Ошибка поиска характеристик: \(message)")
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == EyevueProtocol.serviceUUID }),
              let characteristics = service.characteristics else {
            return
        }

        for characteristic in characteristics {
            switch characteristic.uuid {
            case EyevueProtocol.writeUUID:
                writeCharacteristic = characteristic
            case EyevueProtocol.notifyUUID:
                notifyCharacteristic = characteristic
            case EyevueProtocol.photoNotifyUUID:
                photoCharacteristic = characteristic
            default:
                break
            }
        }

        log("Характеристики: AA13 \(writeCharacteristic != nil ? "да" : "нет"), AA14 \(notifyCharacteristic != nil ? "да" : "нет"), AA15 \(photoCharacteristic != nil ? "да" : "нет")")

        if let notifyCharacteristic {
            peripheral.setNotifyValue(true, for: notifyCharacteristic)
        }
        if let photoCharacteristic {
            peripheral.setNotifyValue(true, for: photoCharacteristic)
        }

        guard writeCharacteristic != nil, notifyCharacteristic != nil else {
            serviceFound = false
            protocolSummary = "Сервис AA12 есть, но AA13 или AA14 не найдены."
            status = "Не найдены характеристики EyeVue AA13/AA14."
            return
        }
        serviceFound = true
        protocolSummary = "Сервис AA12 найден. Жду ответ на команды 0x55 и 0x64…"
        status = "Сервис EyeVue найден. Проверяю ответ очков…"
    }

    func didUpdateNotificationState(
        _ peripheral: CBPeripheral,
        characteristic: CBCharacteristic,
        message: String?
    ) {
        guard activePeripheral === peripheral else { return }
        if let message {
            log("Ошибка уведомлений \(characteristic.uuid.uuidString): \(message)")
        }
        if characteristic.uuid == EyevueProtocol.notifyUUID {
            if characteristic.isNotifying {
                log("AA14: уведомления включены")
                startSessionIfNeeded()
            } else if let message {
                status = "Не удалось включить уведомления AA14: \(message)"
            }
        } else if characteristic.uuid == EyevueProtocol.photoNotifyUUID {
            log(characteristic.isNotifying ? "AA15: уведомления включены" : "AA15: уведомления не включены")
        }
    }

    func didUpdateValue(
        _ peripheral: CBPeripheral,
        uuid: CBUUID,
        value: Data?,
        message: String?
    ) {
        guard activePeripheral === peripheral else { return }
        if let message {
            log("Ошибка уведомления \(uuid.uuidString): \(message)")
        }
        guard let value else { return }

        if uuid == EyevueProtocol.notifyUUID {
            for frame in decoder.append(value) {
                handle(frame)
            }
        } else if uuid == EyevueProtocol.photoNotifyUUID {
            log("AA15: \(value.count) байт (AI-превью; прототип его не использует)")
        }
    }
}
