import Combine
import Foundation

public enum UnitSystem: String, Sendable {
    case metric = "METRIC"
    case imperial = "IMPERIAL"
}

/// Steering wheel / driver side, used to map BCM driver/passenger signals to physical left/right.
public enum DriveSide: String, Sendable, CaseIterable {
    case lhd = "LHD"
    case rhd = "RHD"

    public var isRhd: Bool { self == .rhd }

    private static let rhdRegions: Set<String> = [
        "MY", "SG", "GB", "AU", "NZ", "JP", "TH", "ID", "IN", "HK",
        "ZA", "IE", "BN", "PK", "LK", "BD", "CY", "MT", "KE"
    ]
    private static let rhdTimeZonePrefixes: [String] = [
        "Asia/Kuala_Lumpur", "Asia/Kuching", "Asia/Singapore", "Europe/London",
        "Europe/Dublin", "Australia/", "Pacific/Auckland", "Asia/Tokyo",
        "Asia/Bangkok", "Asia/Jakarta", "Asia/Makassar", "Asia/Jayapura",
        "Asia/Kolkata", "Asia/Calcutta", "Asia/Hong_Kong", "Asia/Brunei",
        "Africa/Johannesburg"
    ]

    public static func defaultForDevice() -> DriveSide {
        if let region = Locale.current.region?.identifier.uppercased(), rhdRegions.contains(region) {
            return .rhd
        }
        let tz = TimeZone.current.identifier
        return rhdTimeZonePrefixes.contains(where: { tz.hasPrefix($0) }) ? .rhd : .lhd
    }
}

/// Light/dark selection. DARK is the default — the phone is mounted in the car and
/// a light theme glares at night (spec §10.1); SYSTEM follows the OS setting.
public enum ThemeMode: String, Sendable {
    case light = "LIGHT"
    case dark = "DARK"
    case system = "SYSTEM"
}

/// Which routing engine plans the base route. Both are bring-your-own-key: the app
/// ships no routing key of its own, so each user's requests land on their own free
/// tier rather than a shared app-wide quota.
///
/// [openRouteService] is the recommended default — signup is an email and a token,
/// no card, and one key also covers geocoding and returns elevation gain.
/// Which AI model provider to use for AI-powered features.
public enum AiProvider: String, Sendable, CaseIterable {
    case gemini = "GEMINI"
    case deepseek = "DEEPSEEK"

    public var label: String {
        switch self {
        case .gemini: return "Gemini"
        case .deepseek: return "DeepSeek"
        }
    }
}

public enum RoutingProvider: String, Sendable {
    /// Built-in MapKit — no key needed. No elevation data.
    case appleMaps = "APPLE_MAPS"
    case openRouteService = "OPEN_ROUTE_SERVICE"
    case googleMaps = "GOOGLE_MAPS"
}

/// Where charger locations are fetched from.
///
/// [openChargeMap] is the default and the only free option — the app ships a key,
/// it covers a bounding box in one request, and it carries price, operator and
/// access data. [googlePlaces] is bring-your-own-key and billed per request, but
/// its coverage is better in regions where OCM is thin. Places has no bounding-box
/// search, so an area is covered by tiled circle queries — the reason it is opt-in.
public enum ChargerSource: String, Sendable {
    case openChargeMap = "OPEN_CHARGE_MAP"
    case appleMaps = "APPLE_MAPS"
    case googlePlaces = "GOOGLE_PLACES"
    case combined = "COMBINED"
}

/// How often the app automatically exports a backup in the background.
public enum AutoBackupFrequency: String, Sendable, CaseIterable {
    case daily = "DAILY"
    case weekly = "WEEKLY"
    case monthly = "MONTHLY"

    public var label: String {
        switch self {
        case .daily: return "Daily"
        case .weekly: return "Weekly"
        case .monthly: return "Monthly"
        }
    }

    /// Earliest begin date offset from now for BGProcessingTask scheduling.
    public var schedulingInterval: TimeInterval {
        switch self {
        case .daily: return 24 * 60 * 60
        case .weekly: return 7 * 24 * 60 * 60
        case .monthly: return 30 * 24 * 60 * 60
        }
    }
}

public struct UserPreferences: Sendable {
    public var unitSystem: UnitSystem
    public var connectorTypes: Set<ConnectorType>
    public var reserveSocPercent: Float
    public var targetArrivalSocPercent: Float
    public var payloadMassKg: Float
    /// The driver's fitted consumption calibration (crr/cda/aux scales), fed
    /// into every physics-based estimate and plan. `.unset` until enough trips
    /// have been logged to fit it.
    public var calibration: CalibrationSnapshot
    public var activeProfileId: String
    public var driveSide: DriveSide
    public var customUsableBatteryKwh: Float?
    public var customVehicleName: String?
    public var priceWeight: Float
    public var lastObdDeviceAddress: String?
    public var lastObdDeviceName: String?
    public var lastObdTransportType: String?
    /// Unattended auto-connect: open a session when the saved adapter appears,
    /// without the user opening the app. On by default, because it is the behaviour
    /// the app already had at launch — the switch exists so it can be turned *off*.
    public var autoConnectEnabled: Bool
    /// When the saved adapter was last successfully connected. Shown in Settings so
    /// a stale saved address (adapter replaced, firmware reset) is visible instead of
    /// an auto-connect that mysteriously never fires.
    public var lastObdDeviceSeenAt: Date?
    public var themeMode: ThemeMode
    /// Material You wallpaper-based color (Android 12+); ignored on older devices.
    public var dynamicColor: Bool
    /// Independently measured pack SOH from charge-session energy integration
    /// (coulomb counting), distinct from the BMS-reported SOH. Null until a large
    /// enough charge swing has been observed. [estimatedSohTimestamp] is epoch millis
    /// of that measurement.
    public var estimatedSohPercent: Float?
    public var estimatedSohTimestamp: Int64
    /// BYOK: user-supplied Google Maps API key, used for routing, Places and POI search.
    public var googleMapsApiKey: String?
    /// BYOK: user-supplied OpenRouteService key, used for routing and geocoding.
    public var orsApiKey: String?
    /// BYOK: Open Charge Map key. OCM rejects unauthenticated requests outright
    /// (HTTP 403), so charger lookup does nothing at all without this.
    public var openChargeMapApiKey: String?
    /// Which engine plans the base route. The key for the selected provider must also
    /// be set — [routingKeyFor] resolves both together, and route planning is
    /// unavailable until one pair is complete.
    public var routingProvider: RoutingProvider
    /// Pro/User BYOK feature: while driving or charging, user-supplied Google Gemini API key
    /// for plain-language diagnostics, battery thermal throttling explanations, and energy coaching.
    public var geminiApiKey: String?
    /// Pro/User BYOK: DeepSeek API key for the same AI features when [aiProvider] is [.deepseek].
    public var deepseekApiKey: String?
    /// Which AI provider to use for AI-powered features (Gemini or DeepSeek).
    public var aiProvider: AiProvider
    /// Master toggle for all Gemini-powered features. When off the API key is kept
    /// but no telemetry data is sent to Gemini for any AI feature.
    public var aiFeaturesEnabled: Bool
    public var aiCoachingEnabled: Bool
    /// Pro feature: while driving, alert when every charger with live availability
    /// near the next stop is occupied and it's within ~10 min. Uses the Google
    /// Places API (billed to the user's key), so it is opt-in.
    public var chargerOccupancyAlerts: Bool
    /// Use Google Places API (instead of OpenRouteService geocoding) for POI destination search when key is set.
    public var googlePoiSearch: Bool
    /// Where charger locations come from. See [ChargerSource].
    public var chargerSource: ChargerSource
    /// Automatically export a backup in the background at the chosen frequency.
    public var autoBackupEnabled: Bool
    /// How often to run the automatic backup.
    public var autoBackupFrequency: AutoBackupFrequency
    /// When the last automatic backup was completed (nil = never).
    public var lastAutoBackupDate: Date?
    /// Daily preconditioning reminder at a driver-set departure time.
    public var departureReminderEnabled: Bool
    /// Departure time (24 h) for the preconditioning reminder.
    public var departureReminderHour: Int
    public var departureReminderMinute: Int
    /// Evening nudge when the driver's usual charging hour falls outside the
    /// off-peak window (23:00–06:00).
    public var offPeakReminderEnabled: Bool

    public init(
        unitSystem: UnitSystem = .metric,
        connectorTypes: Set<ConnectorType> = [.ccs2],
        reserveSocPercent: Float = 10,
        targetArrivalSocPercent: Float = 20,
        payloadMassKg: Float = 100,
        calibration: CalibrationSnapshot = .unset,
        activeProfileId: String = "ioniq5_2022_77kwh",
        driveSide: DriveSide = DriveSide.defaultForDevice(),
        customUsableBatteryKwh: Float? = nil,
        customVehicleName: String? = nil,
        priceWeight: Float = 0,
        lastObdDeviceAddress: String? = nil,
        lastObdDeviceName: String? = nil,
        lastObdTransportType: String? = nil,
        autoConnectEnabled: Bool = true,
        lastObdDeviceSeenAt: Date? = nil,
        themeMode: ThemeMode = .dark,
        dynamicColor: Bool = true,
        estimatedSohPercent: Float? = nil,
        estimatedSohTimestamp: Int64 = 0,
        googleMapsApiKey: String? = nil,
        orsApiKey: String? = nil,
        openChargeMapApiKey: String? = nil,
        routingProvider: RoutingProvider = .appleMaps,
        geminiApiKey: String? = nil,
        deepseekApiKey: String? = nil,
        aiProvider: AiProvider = .gemini,
        aiFeaturesEnabled: Bool = true,
        aiCoachingEnabled: Bool = true,
        chargerOccupancyAlerts: Bool = false,
        googlePoiSearch: Bool = false,
        chargerSource: ChargerSource = .openChargeMap,
        autoBackupEnabled: Bool = false,
        autoBackupFrequency: AutoBackupFrequency = .weekly,
        lastAutoBackupDate: Date? = nil,
        departureReminderEnabled: Bool = false,
        departureReminderHour: Int = 7,
        departureReminderMinute: Int = 0,
        offPeakReminderEnabled: Bool = false
    ) {
        self.unitSystem = unitSystem
        self.connectorTypes = connectorTypes
        self.reserveSocPercent = reserveSocPercent
        self.targetArrivalSocPercent = targetArrivalSocPercent
        self.payloadMassKg = payloadMassKg
        self.calibration = calibration
        self.activeProfileId = activeProfileId
        self.driveSide = driveSide
        self.customUsableBatteryKwh = customUsableBatteryKwh
        self.customVehicleName = customVehicleName
        self.priceWeight = priceWeight
        self.lastObdDeviceAddress = lastObdDeviceAddress
        self.lastObdDeviceName = lastObdDeviceName
        self.lastObdTransportType = lastObdTransportType
        self.autoConnectEnabled = autoConnectEnabled
        self.lastObdDeviceSeenAt = lastObdDeviceSeenAt
        self.themeMode = themeMode
        self.dynamicColor = dynamicColor
        self.estimatedSohPercent = estimatedSohPercent
        self.estimatedSohTimestamp = estimatedSohTimestamp
        self.googleMapsApiKey = googleMapsApiKey
        self.orsApiKey = orsApiKey
        self.openChargeMapApiKey = openChargeMapApiKey
        self.routingProvider = routingProvider
        self.geminiApiKey = geminiApiKey
        self.deepseekApiKey = deepseekApiKey
        self.aiProvider = aiProvider
        self.aiFeaturesEnabled = aiFeaturesEnabled
        self.aiCoachingEnabled = aiCoachingEnabled
        self.chargerOccupancyAlerts = chargerOccupancyAlerts
        self.googlePoiSearch = googlePoiSearch
        self.chargerSource = chargerSource
        self.autoBackupEnabled = autoBackupEnabled
        self.autoBackupFrequency = autoBackupFrequency
        self.lastAutoBackupDate = lastAutoBackupDate
        self.departureReminderEnabled = departureReminderEnabled
        self.departureReminderHour = departureReminderHour
        self.departureReminderMinute = departureReminderMinute
        self.offPeakReminderEnabled = offPeakReminderEnabled
    }

    /// The API key for [provider], or null when the user hasn't supplied one yet.
    public func routingKeyFor(provider: RoutingProvider? = nil) -> String? {
        let target = provider ?? routingProvider
        switch target {
        case .appleMaps: return nil
        case .openRouteService:
            guard let key = orsApiKey, !key.isEmpty else { return nil }
            return key
        case .googleMaps:
            guard let key = googleMapsApiKey, !key.isEmpty else { return nil }
            return key
        }
    }

    /// The API key for the selected AI provider, or nil when not set.
    public var aiKey: String? {
        switch aiProvider {
        case .gemini: return geminiApiKey
        case .deepseek: return deepseekApiKey
        }
    }

    /// The source the charger repository can actually use with the configured credentials.
    /// This mirrors Android: selecting Google Places without a Maps key falls back to OCM.
    public var chargerSourceOrDefault: ChargerSource {
        guard chargerSource == .googlePlaces else { return chargerSource }
        let key = googleMapsApiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        return key?.isEmpty == false ? .googlePlaces : .openChargeMap
    }

    /// True when the selected AI provider has a usable key.
    public var canPlanRoutes: Bool {
        if routingProvider == .appleMaps { return true }
        return routingKeyFor() != nil
    }

    /// True when a free-text place search can reach *some* geocoder.
    ///
    /// Mirrors the provider choice in GeocodingRepository: Places only when the user
    /// opted into it and has a Maps key — enabling it is a spend decision, so a Maps
    /// key alone must not authorise it — otherwise OpenRouteService. Neither means a
    /// search can only ever come back empty, which the UI must explain rather than
    /// present as "no matches".
    public var canSearchPlaces: Bool {
        (googlePoiSearch && !(googleMapsApiKey?.isEmpty ?? true)) ||
        !(orsApiKey?.isEmpty ?? true)
    }
}

public protocol PreferencesRepository: Sendable {
    /// Publisher emitting the current user preferences.
    var preferences: AnyPublisher<UserPreferences, Never> { get }

    /// Update preferences via a transform closure.
    func update(_ transform: @Sendable (UserPreferences) -> UserPreferences) async
}
