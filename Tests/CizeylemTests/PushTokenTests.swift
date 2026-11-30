import XCTest
@testable import Cizeylem

// MARK: - Test altyapısı

/// Sahte ağ: gövdeleri biriktirir, hep `ok` döner.
private actor PushNet: BatchSending {
    private(set) var bodies: [String] = []

    func send(body: String) async -> (Outcome, retryAfter: Double?) {
        bodies.append(body)
        return (.ok, nil)
    }

    /// Gönderilen olayların (ad, props) görünümü; actor sınırını `Sendable` değer olarak geçer.
    var events: [(name: String, props: [String: String])] {
        bodies.flatMap { body -> [(String, [String: String])] in
            guard let o = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any],
                  let list = o["events"] as? [[String: Any]] else { return [] }
            return list.map { e in
                let props = (e["props"] as? [String: Any])?.mapValues { "\($0)" } ?? [:]
                return (e["event"] as? String ?? "?", props)
            }
        }
    }

    var pushEvents: [(name: String, props: [String: String])] {
        events.filter { $0.name == "$push_token" }
    }
}

/// Sahte izin okuyucu.
///
/// `requestAuthorization` BİLEREK burada var: SDK onu çağırırsa sayaç artar ve test düşer.
/// iOS'ta izin bir kez sorulur; yanlış anda sorulursa o kullanıcı kalıcı kaybedilir (spec §5.2).
private actor FakePermission: PushPermissionReading {
    private var status: PushPermission
    private(set) var reads = 0
    private(set) var requests = 0

    init(_ status: PushPermission) { self.status = status }

    func set(_ status: PushPermission) { self.status = status }

    func current() async -> PushPermission {
        reads += 1
        return status
    }

    /// SDK'nın ASLA çağırmaması gereken yol.
    func requestAuthorization() { requests += 1 }
}

final class PushTokenTests: XCTestCase {
    private var root: URL!
    private var suite: String!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cz-push-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "co.cizeylem.test.\(UUID().uuidString)"
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private var queueDir: URL { root.appendingPathComponent("q", isDirectory: true) }
    private var lifeURL: URL { root.appendingPathComponent("life") }

    private func core(
        _ net: PushNet,
        permission: FakePermission = FakePermission(.authorized),
        environment: PushEnvironment = .production
    ) -> Core {
        var d = Core.Dependencies()
        d.platform = Platform(
            name: "ios", queueDirectory: queueDir, maxEvents: 1000, maxBytes: 5 * 1024 * 1024, flushAt: 30)
        d.defaultsSuite = suite
        // Tohumlanmış yaşam döngüsü durumu: olay dizisi yalnız testin kendi çağrılarından oluşsun.
        try? Data("{}".utf8).write(to: lifeURL)
        d.lifecycle = LifecycleLocation(url: lifeURL, usesDefaults: false)
        d.amplitudeLibraryDirectory = root.appendingPathComponent("amp")
        d.makeTransport = { _ in net }
        d.pushEnvironment = { environment }
        d.pushPermission = permission
        return Core(config: Configuration(writeKey: "ck_w_test", flushInterval: 0, legacyAmplitude: false), deps: d)
    }

    private func started(
        _ net: PushNet,
        permission: FakePermission = FakePermission(.authorized),
        environment: PushEnvironment = .production
    ) async -> Core {
        let c = core(net, permission: permission, environment: environment)
        await c.start()
        await c.setConsent(Consent(analytics: true))
        return c
    }

    // MARK: - Biçim

    func testSetPushToken_EncodesAsLowercaseHex() async {
        let net = PushNet()
        let core = await started(net)
        await core.setPushToken(Data([0xAB, 0x01]))
        await core.flush()
        let events = await net.pushEvents
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.props["token"], "ab01", "token küçük harfli onaltılık")
    }

    func testHexUzunlukVarsayimiYok() {
        // Apple belirteç boyutunun DEĞİŞEBİLECEĞİNİ belgeliyor. SDK uzunluğa karışmaz:
        // 32 baytlık klasik belirteç de, daha uzunu da aynı yoldan geçer.
        XCTAssertEqual(PushToken.hex(Data([0x00, 0x0f, 0xff])), "000fff")
        XCTAssertEqual(PushToken.hex(Data(repeating: 0xBE, count: 32)).count, 64)
        XCTAssertEqual(PushToken.hex(Data(repeating: 0x01, count: 50)).count, 100)
    }

    func testBosBelirtecGonderilmez() async {
        let net = PushNet()
        let core = await started(net)
        await core.setPushToken(Data())
        await core.flush()
        let events = await net.pushEvents
        XCTAssertTrue(events.isEmpty, "boş belirteç sunucuda her gönderimde hata üretirdi")
    }

    // MARK: - Yalnız değişince

    func testSetPushToken_EmitsOnlyOnChange() async {
        let net = PushNet()
        let core = await started(net)
        let token = Data(repeating: 0x0a, count: 32)
        await core.setPushToken(token)
        await core.setPushToken(token)
        await core.flush()
        var events = await net.pushEvents
        XCTAssertEqual(events.count, 1, "aynı belirteç ikinci kez olay üretmez (spec §7.3)")

        await core.setPushToken(Data(repeating: 0x0b, count: 32))
        await core.flush()
        events = await net.pushEvents
        XCTAssertEqual(events.count, 2, "belirteç değişti → ikinci olay")
    }

    func testIzinDegisiminiBildirir() async {
        let net = PushNet()
        let permission = FakePermission(.notDetermined)
        let core = await started(net, permission: permission)
        let token = Data(repeating: 0x0a, count: 32)
        await core.setPushToken(token)
        await permission.set(.authorized)
        await core.setPushToken(token)
        await core.flush()
        let events = await net.pushEvents
        XCTAssertEqual(events.count, 2, "izin durumu değişti → ikinci olay")
        XCTAssertEqual(events.first?.props["permission"], "not_determined")
        XCTAssertEqual(events.last?.props["permission"], "authorized")
    }

    func testYenidenAcilistaTekrarGonderilmez() async {
        // "Oturumda bir kez" DEĞİL: durum kalıcıdır, ikinci süreç aynı belirteci yeniden yollamaz.
        let net = PushNet()
        let token = Data(repeating: 0x0a, count: 32)
        let first = await started(net)
        await first.setPushToken(token)
        await first.flush()

        let second = await started(net)
        await second.setPushToken(token)
        await second.flush()
        let events = await net.pushEvents
        XCTAssertEqual(events.count, 1, "yeni süreç, aynı belirteç → yeni olay yok")
    }

    // MARK: - Ortam

    func testSetPushToken_ReportsEnvironmentFromEntitlement() {
        XCTAssertEqual(PushToken.environment(apsEnvironment: "development"), .sandbox)
        XCTAssertEqual(PushToken.environment(apsEnvironment: "production"), .production)
        // Hak yoksa (App Store derlemesinde `embedded.mobileprovision` yoktur) production.
        XCTAssertEqual(PushToken.environment(apsEnvironment: nil), .production)
        XCTAssertEqual(PushToken.environment(apsEnvironment: ""), .production)
        XCTAssertEqual(PushToken.environment(apsEnvironment: "DEVELOPMENT"), .sandbox, "büyük/küçük harf")
    }

    func testProvisioningProfilindenHakOkunur() {
        func profile(_ value: String?, key: String = "aps-environment") -> Data {
            let entitlements = value.map { "<key>\(key)</key><string>\($0)</string>" } ?? ""
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict><key>Name</key><string>test</string>
            <key>Entitlements</key><dict>\(entitlements)</dict></dict></plist>
            """
            // Gerçek dosya CMS imzası içinde taşır: plist'in önünde ve ardında ikili çöp vardır.
            var data = Data([0x30, 0x82, 0x00, 0x01, 0xff])
            data.append(Data(xml.utf8))
            data.append(Data([0x00, 0xde, 0xad, 0xbe, 0xef]))
            return data
        }
        XCTAssertEqual(PushToken.apsEnvironment(profile: profile("development")), "development")
        XCTAssertEqual(PushToken.apsEnvironment(profile: profile("production")), "production")
        XCTAssertNil(PushToken.apsEnvironment(profile: profile(nil)), "hak yok")
        XCTAssertEqual(
            PushToken.apsEnvironment(profile: profile("development", key: "com.apple.developer.aps-environment")),
            "development", "macOS anahtarı")
        XCTAssertNil(PushToken.apsEnvironment(profile: Data([0x01, 0x02, 0x03])), "plist yok → hak yok")
        XCTAssertNil(PushToken.apsEnvironment(profile: Data()))
    }

    func testOrtamOlayaGirer() async {
        let net = PushNet()
        let core = await started(net, environment: .sandbox)
        await core.setPushToken(Data(repeating: 0x0a, count: 32))
        await core.flush()
        let events = await net.pushEvents
        XCTAssertEqual(events.first?.props["environment"], "sandbox",
                       "yanlış ortam APNs'te BadDeviceToken üretir, cihaz ölü sanılır")
    }

    // MARK: - İzin: sorulmaz, okunur

    func testPermissionIsReadWithoutPrompting() async throws {
        let net = PushNet()
        let permission = FakePermission(.denied)
        let core = await started(net, permission: permission)
        await core.setPushToken(Data(repeating: 0x0a, count: 32))
        await core.flush()
        let requests = await permission.requests
        let reads = await permission.reads
        XCTAssertEqual(requests, 0, "SDK izin İSTEMEZ: iOS'ta izin bir kez sorulur")
        XCTAssertGreaterThan(reads, 0, "izin yalnız OKUNUR")
        let events = await net.pushEvents
        XCTAssertEqual(events.first?.props["permission"], "denied")
    }

    /// Kaynak taraması: `requestAuthorization` SDK kaynağında hiç geçmemeli. Dikiş yalnız
    /// enjeksiyondan ibaret olsaydı, üretim yolu testten bağımsız bozulabilirdi.
    func testKaynaktaRequestAuthorizationGecmez() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        guard let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil) else {
            throw XCTSkip("kaynak dizini okunamadı: \(sources.path)")
        }
        var scanned = 0
        for case let url as URL in files where url.pathExtension == "swift" {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            scanned += 1
            XCTAssertFalse(text.contains("requestAuthorization"),
                           "\(url.lastPathComponent): SDK izin istemez")
        }
        guard scanned > 0 else { throw XCTSkip("kaynak dosyası okunamadı (sandbox?)") }
    }

    func testIzinSozlugu() {
        XCTAssertEqual(PushPermission.authorized.rawValue, "authorized")
        XCTAssertEqual(PushPermission.denied.rawValue, "denied")
        XCTAssertEqual(PushPermission.notDetermined.rawValue, "not_determined")
        XCTAssertEqual(PushPermission.unknown.rawValue, "unknown")
        // `provisional` ve `ephemeral` `authorized`'a DÜŞÜRÜLMEZ: provisional bildirim sessizce
        // Bildirim Merkezi'ne düşer, kullanıcı banner da ses de görmez. İkisini aynı saymak,
        // "bildirimi açık olanlar" kitlesine aslında hiç fark etmeyecek insanları katardı.
        XCTAssertEqual(PushPermission.provisional.rawValue, "provisional")
        XCTAssertEqual(PushPermission.ephemeral.rawValue, "ephemeral")
    }

    func testSessizIzinOlaydaAyriGorunur() async {
        let net = PushNet()
        let permission = FakePermission(.provisional)
        let core = await started(net, permission: permission)
        let token = Data(repeating: 0x0a, count: 32)
        await core.setPushToken(token)
        await permission.set(.authorized)
        await core.setPushToken(token)
        await core.flush()
        let events = await net.pushEvents
        XCTAssertEqual(events.count, 2, "provisional → authorized bir izin DEĞİŞİMİdir")
        XCTAssertEqual(events.first?.props["permission"], "provisional")
        XCTAssertEqual(events.last?.props["permission"], "authorized")
    }

    // MARK: - reset()

    func testSetPushToken_ReEmitsAfterReset() async {
        // `reset()` yeni bir `distinct_id` üretir (PROTOCOL §3). "Yalnız değişince gönder"
        // kuralı buna körse cihaz yeni kişiye hiç bağlanmaz ve hedeflenemez hale gelir
        // (spec §5.1 kural 3: reset belirteci düşürmez, SAHİPLİĞİNİ düşürür).
        let net = PushNet()
        let core = await started(net)
        let token = Data(repeating: 0x0a, count: 32)
        await core.setPushToken(token)
        await core.flush()
        let before = await core.distinctId()

        await core.reset()
        await core.setPushToken(token)
        await core.flush()
        let after = await core.distinctId()

        let events = await net.pushEvents
        XCTAssertEqual(events.count, 2, "reset sonrası AYNI belirteç yeniden gönderilir")
        XCTAssertNotEqual(before, after, "reset yeni distinct_id üretmeli")
    }

    // MARK: - Rıza

    func testRizaYokkaGonderilmez() async {
        let net = PushNet()
        let core = core(net)
        await core.start()
        await core.setPushToken(Data(repeating: 0x0a, count: 32))
        await core.flush()
        let events = await net.pushEvents
        XCTAssertTrue(events.isEmpty, "rıza yoksa kalıcı iz de olay da yok")
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueDir.appendingPathComponent("push_token").path))
    }

    // MARK: - Bildirime dokunma

    func testHandlePushOpen_DeepLinkOkunur() {
        XCTAssertEqual(
            PushToken.deepLink(["aps": ["alert": "merhaba"], "deep_link": "example://bolum/42"]),
            "example://bolum/42")
        XCTAssertNil(PushToken.deepLink(["aps": ["alert": "merhaba"]]))
        XCTAssertNil(PushToken.deepLink(["deep_link": ""]), "boş değer bağlantı değildir")
        XCTAssertNil(PushToken.deepLink(["deep_link": 42]), "metin olmayan değer okunmaz")
        XCTAssertNil(PushToken.deepLink(["silent": "1"]),
                     "`deep_link` dışındaki anahtarlar sözleşmenin parçası değildir")
        XCTAssertNil(PushToken.deepLink([:]))
    }

    func testHandlePushOpen_OlayUretmez() async {
        // Faz A yalnız sözleşmeyi sabitler; `$push_opened` olayını faz C yazar.
        let net = PushNet()
        let core = await started(net)
        await core.handlePushOpen(PushToken.deepLink(["aps": ["alert": "merhaba"], "deep_link": "example://x"]))
        await core.flush()
        let events = await net.events
        XCTAssertTrue(events.isEmpty, "bu fazda bildirim açılışı olay üretmez")
    }

    func testFacadeInitializeOncesiCokmez() {
        Cizeylem.setPushToken(Data([0x01, 0x02]))
        Cizeylem.handlePushOpen(["aps": ["alert": "x"]])
    }
}
