import Combine
import os
import CoreDomain
import Foundation
private let log = Logger(subsystem: "com.fmz.ioniqtelemetry.data", category: "prefs")


/// UserDefaults-backed implementation of PreferencesRepository.
///
/// The four API keys are the exception: they live in the Keychain (see
/// `KeychainStore`) rather than the plist, and are migrated out of UserDefaults on
/// first load. They remain ordinary fields on `UserPreferences`, so every reader —
/// including the backup export — is unaffected by where they are stored.
public final class PreferencesRepositoryImpl: PreferencesRepository, @unchecked Sendable {

    /// Keychain account names for the credentials held outside the plist. The
    /// strings double as the legacy UserDefaults keys they are migrated from.
    private enum SecretKey {
        static let googleMaps = "googleMapsApiKey"
        static let ors = "orsApiKey"
        static let openChargeMap = "openChargeMapApiKey"
        static let gemini = "geminiApiKey"
        static let deepseek = "deepseekApiKey"

        static let all = [googleMaps, ors, openChargeMap, gemini, deepseek]
    }

    private let defaults = UserDefaults.standard
    private let lock = NSLock()
    private var unreadableSecretKeys: Set<String>
    private let _preferences: CurrentValueSubject<UserPreferences, Never>

    public var preferences: AnyPublisher<UserPreferences, Never> {
        _preferences.eraseToAnyPublisher()
    }

    /// Latest value without subscribing, for callers that need a synchronous read.
    public var currentPreferences: UserPreferences { _preferences.value }

    public init() {
        Self.migrateSecretsToKeychain(from: defaults)
        let (loaded, unreadable) = Self.load(from: defaults)
        unreadableSecretKeys = unreadable
        _preferences = CurrentValueSubject(loaded)
    }

    /// Moves any key still sitting in the plist into the Keychain, once, then
    /// removes the plaintext copy. Safe to run on every launch: after the first
    /// pass there is nothing left in UserDefaults to find.
    private static func migrateSecretsToKeychain(from defaults: UserDefaults) {
        for account in SecretKey.all {
            guard let legacy = defaults.string(forKey: account), !legacy.isEmpty else { continue }
            // Don't clobber a Keychain value that is already there — if both exist,
            // the Keychain one is the newer write. If Keychain is locked or the write
            // fails, keep the legacy UserDefaults copy so migration can retry later.
            switch KeychainStore.readResult(account) {
            case .success(.some):
                defaults.removeObject(forKey: account)
            case .success(.none):
                switch KeychainStore.write(legacy, account: account) {
                case .success:
                    defaults.removeObject(forKey: account)
                case .failure(let error):
                    log.error("[PreferencesRepository] failed to migrate key '\(account)': \(error)")
                }
            case .failure(let error):
                log.error("[PreferencesRepository] Keychain unavailable during migration of '\(account)': \(error)")
            }
        }
    }

    public func update(_ transform: @Sendable (UserPreferences) -> UserPreferences) async {
        lock.withLock {
            let previous = _preferences.value
            let newValue = transform(previous)
            _preferences.value = newValue
            save(newValue, previous: previous, to: defaults)
        }
    }

    // MARK: - Persistence

    private static func readSecret(
        _ account: String,
        unreadable: inout Set<String>
    ) -> String? {
        switch KeychainStore.readResult(account) {
        case .success(let value):
            return value
        case .failure(let error):
            log.error("[PreferencesRepository] failed to read key '\(account)': \(error)")
            unreadable.insert(account)
            return nil
        }
    }

    private static func load(from defaults: UserDefaults) -> (UserPreferences, Set<String>) {
        var prefs = UserPreferences()
        var unreadable = Set<String>()

        if let raw = defaults.string(forKey: "unitSystem"),
           let val = UnitSystem(rawValue: raw) { prefs.unitSystem = val }

        if let rawTypes = defaults.stringArray(forKey: "connectorTypes") {
            prefs.connectorTypes = Set(rawTypes.compactMap { ConnectorType(rawValue: $0) })
        }

        prefs.reserveSocPercent = defaults.float(forKey: "reserveSocPercent", default: 10)
        prefs.targetArrivalSocPercent = defaults.float(forKey: "targetArrivalSocPercent", default: 20)
        prefs.payloadMassKg = defaults.float(forKey: "payloadMassKg", default: 100)
        prefs.calibration = CalibrationSnapshot(
            crrScale: defaults.float(forKey: "calibrationCrrScale"),
            cdaScale: defaults.float(forKey: "calibrationCdaScale"),
            auxScale: defaults.float(forKey: "calibrationAuxScale"),
            fittedSampleKm: defaults.float(forKey: "calibrationFittedKm")
        )
        prefs.activeProfileId = defaults.string(forKey: "activeProfileId") ?? "ioniq5_2022_77kwh"
        if let raw = defaults.string(forKey: "driveSide"),
           let val = DriveSide(rawValue: raw) {
            prefs.driveSide = val
        } else {
            prefs.driveSide = DriveSide.defaultForDevice()
        }
        prefs.customUsableBatteryKwh = defaults.floatOrNil(forKey: "customUsableBatteryKwh")
        prefs.customVehicleName = defaults.string(forKey: "customVehicleName")
        prefs.priceWeight = defaults.float(forKey: "priceWeight", default: 0)
        prefs.lastObdDeviceAddress = defaults.string(forKey: "lastObdDeviceAddress")
        prefs.lastObdDeviceName = defaults.string(forKey: "lastObdDeviceName")
        prefs.lastObdTransportType = defaults.string(forKey: "lastObdTransportType")
        // Default true: auto-connect at launch is what shipped, so an upgrade must
        // not silently change behaviour for users who never touch Settings.
        prefs.autoConnectEnabled = defaults.bool(forKey: "autoConnectEnabled", default: true)
        if let seen = defaults.object(forKey: "lastObdDeviceSeenAt") as? TimeInterval {
            prefs.lastObdDeviceSeenAt = Date(timeIntervalSince1970: seen)
        }

        if let raw = defaults.string(forKey: "themeMode"),
           let val = ThemeMode(rawValue: raw) { prefs.themeMode = val }

        prefs.dynamicColor = defaults.bool(forKey: "dynamicColor", default: true)
        prefs.estimatedSohPercent = defaults.floatOrNil(forKey: "estimatedSohPercent")
        prefs.estimatedSohTimestamp = Int64(defaults.integer(forKey: "estimatedSohTimestamp"))
        prefs.googleMapsApiKey = readSecret(SecretKey.googleMaps, unreadable: &unreadable)
        prefs.orsApiKey = readSecret(SecretKey.ors, unreadable: &unreadable)
        prefs.openChargeMapApiKey = readSecret(SecretKey.openChargeMap, unreadable: &unreadable)

        if let raw = defaults.string(forKey: "routingProvider"),
           let val = RoutingProvider(rawValue: raw) { prefs.routingProvider = val }

        prefs.geminiApiKey = readSecret(SecretKey.gemini, unreadable: &unreadable)
        prefs.deepseekApiKey = readSecret(SecretKey.deepseek, unreadable: &unreadable)
        if let raw = defaults.string(forKey: "aiProvider"),
           let val = AiProvider(rawValue: raw) { prefs.aiProvider = val }
        prefs.aiFeaturesEnabled = defaults.bool(forKey: "aiFeaturesEnabled", default: true)
        prefs.aiCoachingEnabled = defaults.bool(forKey: "aiCoachingEnabled", default: true)
        prefs.chargerOccupancyAlerts = defaults.bool(forKey: "chargerOccupancyAlerts", default: false)
        prefs.googlePoiSearch = defaults.bool(forKey: "googlePoiSearch", default: false)

        if let raw = defaults.string(forKey: "chargerSource"),
           let val = ChargerSource(rawValue: raw) { prefs.chargerSource = val }

        prefs.autoBackupEnabled = defaults.bool(forKey: "autoBackupEnabled", default: false)
        if let raw = defaults.string(forKey: "autoBackupFrequency"),
           let val = AutoBackupFrequency(rawValue: raw) { prefs.autoBackupFrequency = val }
        if let interval = defaults.object(forKey: "lastAutoBackupDate") as? TimeInterval {
            prefs.lastAutoBackupDate = Date(timeIntervalSince1970: interval)
        }
        prefs.departureReminderEnabled = defaults.bool(forKey: "departureReminderEnabled", default: false)
        prefs.departureReminderHour = defaults.hasValue(forKey: "departureReminderHour")
            ? defaults.integer(forKey: "departureReminderHour")
            : 7
        prefs.departureReminderMinute = defaults.integer(forKey: "departureReminderMinute")
        prefs.offPeakReminderEnabled = defaults.bool(forKey: "offPeakReminderEnabled", default: false)

        return (prefs, unreadable)
    }

    private func save(_ prefs: UserPreferences, previous: UserPreferences, to defaults: UserDefaults) {
        defaults.set(prefs.unitSystem.rawValue, forKey: "unitSystem")
        defaults.set(prefs.connectorTypes.map(\.rawValue), forKey: "connectorTypes")
        defaults.set(prefs.reserveSocPercent, forKey: "reserveSocPercent")
        defaults.set(prefs.targetArrivalSocPercent, forKey: "targetArrivalSocPercent")
        defaults.set(prefs.payloadMassKg, forKey: "payloadMassKg")
        defaults.set(prefs.calibration.crrScale, forKey: "calibrationCrrScale")
        defaults.set(prefs.calibration.cdaScale, forKey: "calibrationCdaScale")
        defaults.set(prefs.calibration.auxScale, forKey: "calibrationAuxScale")
        defaults.set(prefs.calibration.fittedSampleKm, forKey: "calibrationFittedKm")
        defaults.set(prefs.activeProfileId, forKey: "activeProfileId")
        defaults.set(prefs.driveSide.rawValue, forKey: "driveSide")
        Self.setFloatOrNil(prefs.customUsableBatteryKwh, forKey: "customUsableBatteryKwh", in: defaults)
        defaults.set(prefs.customVehicleName, forKey: "customVehicleName")
        defaults.set(prefs.priceWeight, forKey: "priceWeight")
        defaults.set(prefs.lastObdDeviceAddress, forKey: "lastObdDeviceAddress")
        defaults.set(prefs.lastObdDeviceName, forKey: "lastObdDeviceName")
        defaults.set(prefs.lastObdTransportType, forKey: "lastObdTransportType")
        defaults.set(prefs.autoConnectEnabled, forKey: "autoConnectEnabled")
        if let seen = prefs.lastObdDeviceSeenAt {
            defaults.set(seen.timeIntervalSince1970, forKey: "lastObdDeviceSeenAt")
        } else {
            defaults.removeObject(forKey: "lastObdDeviceSeenAt")
        }
        defaults.set(prefs.themeMode.rawValue, forKey: "themeMode")
        defaults.set(prefs.dynamicColor, forKey: "dynamicColor")
        Self.setFloatOrNil(prefs.estimatedSohPercent, forKey: "estimatedSohPercent", in: defaults)
        defaults.set(Int(prefs.estimatedSohTimestamp), forKey: "estimatedSohTimestamp")
        defaults.set(prefs.routingProvider.rawValue, forKey: "routingProvider")
        defaults.set(prefs.aiProvider.rawValue, forKey: "aiProvider")

        // Only persist Keychain entries whose value actually changed, and never
        // delete an entry whose initial read failed due to a locked Keychain.
        let secretChanges: [(String, String?, String?)] = [
            (SecretKey.googleMaps, previous.googleMapsApiKey, prefs.googleMapsApiKey),
            (SecretKey.ors, previous.orsApiKey, prefs.orsApiKey),
            (SecretKey.openChargeMap, previous.openChargeMapApiKey, prefs.openChargeMapApiKey),
            (SecretKey.gemini, previous.geminiApiKey, prefs.geminiApiKey),
            (SecretKey.deepseek, previous.deepseekApiKey, prefs.deepseekApiKey),
        ]
        for (account, oldValue, newValue) in secretChanges {
            guard oldValue != newValue else { continue }
            if unreadableSecretKeys.contains(account), (newValue ?? "").isEmpty {
                continue
            }
            switch KeychainStore.write(newValue, account: account) {
            case .success:
                unreadableSecretKeys.remove(account)
            case .failure(let error):
                log.error("[PreferencesRepository] failed to persist key '\(account)': \(error)")
            }
        }
        defaults.set(prefs.aiFeaturesEnabled, forKey: "aiFeaturesEnabled")
        defaults.set(prefs.aiCoachingEnabled, forKey: "aiCoachingEnabled")
        defaults.set(prefs.chargerOccupancyAlerts, forKey: "chargerOccupancyAlerts")
        defaults.set(prefs.googlePoiSearch, forKey: "googlePoiSearch")
        defaults.set(prefs.chargerSource.rawValue, forKey: "chargerSource")
        defaults.set(prefs.autoBackupEnabled, forKey: "autoBackupEnabled")
        defaults.set(prefs.autoBackupFrequency.rawValue, forKey: "autoBackupFrequency")
        if let date = prefs.lastAutoBackupDate {
            defaults.set(date.timeIntervalSince1970, forKey: "lastAutoBackupDate")
        } else {
            defaults.removeObject(forKey: "lastAutoBackupDate")
        }
        defaults.set(prefs.departureReminderEnabled, forKey: "departureReminderEnabled")
        defaults.set(prefs.departureReminderHour, forKey: "departureReminderHour")
        defaults.set(prefs.departureReminderMinute, forKey: "departureReminderMinute")
        defaults.set(prefs.offPeakReminderEnabled, forKey: "offPeakReminderEnabled")
    }

    private static func setFloatOrNil(_ value: Float?, forKey key: String, in defaults: UserDefaults) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}

private extension UserDefaults {
    /// `object(forKey:)` rather than `dictionaryRepresentation()[key]`: the latter
    /// materialises every default in every domain — including the global ones — on
    /// each call, and these helpers are called once per preference.
    func hasValue(forKey key: String) -> Bool { object(forKey: key) != nil }

    func float(forKey key: String, default defaultValue: Float) -> Float {
        // UserDefaults returns 0 for unset float keys, so presence has to be checked.
        hasValue(forKey: key) ? float(forKey: key) : defaultValue
    }

    func bool(forKey key: String, default defaultValue: Bool) -> Bool {
        hasValue(forKey: key) ? bool(forKey: key) : defaultValue
    }

    func floatOrNil(forKey key: String) -> Float? {
        hasValue(forKey: key) ? float(forKey: key) : nil
    }
}
