import Foundation
#if canImport(UserNotifications)
import UserNotifications
#endif

// MARK: - Ortam

/// APNs ortamı. Sunucu, gönderimde hangi APNs konağına bağlanacağını BUNA bakarak seçer:
/// yanlışsa Apple `BadDeviceToken` döner ve canlı bir cihaz ölü sanılır (spec §3.2).
enum PushEnvironment: String, Sendable {
    case production
    case sandbox
}

// MARK: - İzin

/// Bildirim izni. Çekirdek değerler sunucunun sözlüğüdür (`push.Token.Permission`):
/// `authorized` | `denied` | `not_determined` | `unknown`.
///
/// iOS'un `provisional` ve `ephemeral` durumları **olduğu gibi** taşınır, `authorized`'a
/// düşürülmez: provisional bildirim sessizce Bildirim Merkezi'ne düşer — kullanıcı banner da
/// ses de görmez. "Bildirimi açık olanlar" kitlesi bu ikisini aynı sayarsa kampanya, aslında
/// hiç fark etmeyecek insanlara gider. Bilgi burada kaybedilirse geri getirilemez; taşımak
/// bedava (sunucu `permission`'ı serbest metin olarak saklıyor).
enum PushPermission: String, Sendable {
    case authorized
    case denied
    case notDetermined = "not_determined"
    /// Sessiz teslimat: bildirim Bildirim Merkezi'ne düşer, kullanıcıyı kesmez.
    case provisional
    /// App Clip'e verilen, uygulama ömrüyle sınırlı izin.
    case ephemeral
    /// Durum okunamadı (platformda `UNUserNotificationCenter` yok ya da sorgu yanıtsız kaldı).
    /// "İzin yok" ile karıştırılmaz: bilmemek, reddedilmiş olmak değildir.
    case unknown
}

/// İzin durumunu **yalnız okuyan** kaynak.
///
/// Neden ayrı bir dikiş: izin SDK'dan **asla** istenmez (spec §5.2). iOS'ta izin bir kez
/// sorulur; yanlış anda sorulursa o kullanıcı kalıcı olarak kaybedilir. Sorma kararı
/// uygulamanın kendi akışına aittir, SDK yalnız sonucu bildirir.
protocol PushPermissionReading: Sendable {
    func current() async -> PushPermission
}

/// Üretim yolu: `UNUserNotificationCenter.getNotificationSettings()`. Yalnız okur.
struct SystemPushPermission: PushPermissionReading {
    func current() async -> PushPermission {
        #if canImport(UserNotifications) && !os(tvOS)
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized: return .authorized
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        case .provisional: return .provisional
        case .ephemeral: return .ephemeral
        @unknown default: return .unknown
        }
        #else
        return .unknown
        #endif
    }
}

// MARK: - Belirteç

/// Cihaz belirtecinin biçimi, ortamı ve bildirim yükünün okunan tek alanı.
enum PushToken {
    /// Küçük harfli onaltılık.
    ///
    /// **Uzunluk varsayımı yoktur.** Apple cihaz belirtecinin boyutunun değişebileceğini
    /// belgeliyor; 32 bayta (64 karaktere) sabitleyen bir SDK, daha uzun belirteç üreten
    /// cihazları sessizce ulaşılamaz bırakır. Biçim denetimi sunucunun işi.
    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// `aps-environment` hakkının değeri → ortam.
    ///
    /// Yalnız `development` sandbox'tır. Hak yoksa — App Store derlemesinde
    /// `embedded.mobileprovision` bulunmaz — ya da değer tanınmıyorsa `production`:
    /// mağazadan inen her kopyanın durumu budur.
    static func environment(apsEnvironment: String?) -> PushEnvironment {
        let value = apsEnvironment?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return value == "development" ? .sandbox : .production
    }

    /// Çalışan kopyanın ortamı. `Bundle.main`'in sağlama profilinden okunur.
    static func current(bundle: Bundle = .main) -> PushEnvironment {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return .production }
        return environment(apsEnvironment: apsEnvironment(profile: data))
    }

    /// `embedded.mobileprovision` içindeki `Entitlements.aps-environment`.
    ///
    /// Dosya CMS imzalı bir kapsayıcıdır: plist, ikili çöpün ARASINDA durur. Bu yüzden
    /// ayrıştırma `<?xml` ile `</plist>` arasını kesip plist olarak çözer. Çözülemeyen
    /// dosya "hak yok" sayılır (ve `environment` onu production'a düşürür): tahmin etmek,
    /// sandbox belirtecini production konağına yollamaktan daha iyi değil.
    static func apsEnvironment(profile: Data) -> String? {
        guard let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), options: .backwards) else { return nil }
        guard start.lowerBound < end.upperBound else { return nil }
        let xml = profile[start.lowerBound..<end.upperBound]
        guard let plist = try? PropertyListSerialization.propertyList(from: xml, format: nil),
              let root = plist as? [String: Any],
              let entitlements = root["Entitlements"] as? [String: Any] else { return nil }
        // macOS'ta hakkın adı önekli; iOS'ta çıplak.
        for key in ["aps-environment", "com.apple.developer.aps-environment"] {
            if let value = entitlements[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    /// Bildirim yükünün SDK sözleşmesine giren alanları: `deep_link` ve `push_run_id`.
    ///
    /// APNs'te `aps` dışındaki üst düzey alan, FCM'de `data` anahtarı; iki sağlayıcıda da aynı
    /// ad. Sessiz yoklamanın `silent` anahtarı dâhil başka hiçbir anahtar okunmaz: yoklama
    /// kullanıcıya hiçbir şey göstermemeli ve uygulamada hiçbir iş tetiklememeli (spec §5.2).
    static func deepLink(_ userInfo: [AnyHashable: Any]) -> String? {
        guard let value = userInfo["deep_link"] as? String, !value.isEmpty else { return nil }
        return value
    }

    /// Sunucunun koyduğu `push_run_id`. APNs'te üst düzey JSON tamsayısı; sağlamlık için
    /// sayısal dizge de kabul edilir. Boolean, kesirli sayı, sayısal olmayan dizge ve < 1 değer
    /// `nil` döner (olay gitmez).
    static func runId(_ userInfo: [AnyHashable: Any]) -> Int64? {
        let id: Int64?
        switch userInfo["push_run_id"] {
        case let n as NSNumber:
            // JSON'daki true/false da NSNumber olarak gelir; tamsayı değildir.
            guard CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue == n.doubleValue.rounded(),
                  abs(n.doubleValue) < 9.0e18 else { return nil }
            id = n.int64Value
        case let s as String:
            // Yalnız 0-9: "+5", " 5", "-1" reddedilir (Android ile aynı).
            id = (!s.isEmpty && s.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }) ? Int64(s) : nil
        default:
            id = nil
        }
        guard let id, id >= 1 else { return nil }
        return id
    }
}

// MARK: - Kalıcı durum

/// Sunucuya en son bildirilen (belirteç, ortam, izin) üçlüsü.
///
/// Olay **yalnız bu üçlü değiştiğinde** gidilir; `reset()` sonrası ise aynı belirteç bilerek
/// yeniden gönderilir (sahiplik değişti). Ortam da imzanın parçası: aynı cihazda derleme
/// development'tan production'a geçerse sunucudaki satır yanlış konağa yazılı kalırdı.
struct PushSignature: Sendable, Equatable {
    let token: String
    let environment: String
    let permission: String
}

/// İmzanın kalıcı deposu (`IdentityStore` ile aynı kalıp: iOS/macOS dosya, tvOS `UserDefaults`).
///
/// Kalıcı olmak **zorunda**: süreç belleğinde tutulsaydı olay her açılışta bir kez giderdi —
/// spec'in açıkça dışladığı "oturumda bir kez" davranışı (§7.3).
struct PushTokenStore: Sendable {
    let platform: Platform
    let defaultsSuite: String?

    static let defaultsKey = "cz_push_token"

    private var usesDefaults: Bool { platform.name == "tvos" }
    private var file: URL { platform.queueDirectory.appendingPathComponent("push_token") }
    private var defaults: UserDefaults { defaultsSuite.flatMap { UserDefaults(suiteName: $0) } ?? .standard }

    /// Salt okuma: dizin ya da dosya yaratmaz.
    func read() -> PushSignature? {
        let raw: String?
        if usesDefaults {
            raw = defaults.string(forKey: Self.defaultsKey)
        } else {
            raw = (try? Data(contentsOf: file)).map { String(decoding: $0, as: UTF8.self) }
        }
        guard let raw else { return nil }
        let parts = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, !parts[0].isEmpty else { return nil }
        return PushSignature(token: parts[0], environment: parts[1], permission: parts[2])
    }

    @discardableResult
    func write(_ signature: PushSignature) -> Bool {
        // Belirteç onaltılık, ortam ve izin sabit sözlükten: hiçbiri satır sonu taşıyamaz.
        let raw = [signature.token, signature.environment, signature.permission].joined(separator: "\n")
        if usesDefaults {
            defaults.set(raw, forKey: Self.defaultsKey)
            return true
        }
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(raw.utf8).write(to: file, options: .atomic)
            var url = file
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
            return true
        } catch {
            return false
        }
    }

    func clear() {
        if usesDefaults {
            defaults.removeObject(forKey: Self.defaultsKey)
            return
        }
        try? FileManager.default.removeItem(at: file)
    }
}
