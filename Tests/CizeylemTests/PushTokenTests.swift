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

/// İlk gönderimi `.retry` ile reddeden, sonrasını kabul eden sahte ağ.
private actor FlakyNet: BatchSending {
    private var calls = 0
    private var bodies: [String] = []
    func send(body: String) async -> (Outcome, retryAfter: Double?) {
        calls += 1
        bodies.append(body)
        return calls == 1 ? (.retry, 0) : (.ok, nil)
    }
    func insertIds(of name: String) -> [String] {
        bodies.flatMap { b -> [String] in
            guard let o = (try? JSONSerialization.jsonObject(with: Data(b.utf8))) as? [String: Any],
                  let l = o["events"] as? [[String: Any]] else { return [] }
            return l.filter { $0["event"] as? String == name }.compactMap { $0["insert_id"] as? String }
        }
    }
}

/// Ana aktöre ya da açma dikişine düşen URL'leri biriktirir.
private actor OpenRecorder {
    private(set) var urls: [URL] = []

    func record(_ url: URL) { urls.append(url) }

    /// İlk URL'i bekler (iş ana aktöre post edildiği için eşzamanlı değildir).
    func waitForFirst(timeout: Double = 2) async -> URL? {
        for _ in 0..<Int(timeout / 0.01) {
            if let first = urls.first { return first }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return urls.first
    }

    /// "Hiçbir şey açılmadı"yı kanıtlamak için: bekleyen işler bitsin diye kısa bir süre tanır.
    func allAfterSettling() async -> [URL] {
        try? await Task.sleep(nanoseconds: 150_000_000)
        return urls
    }
}

/// `Configuration.logger` satırlarını biriktirir.
private actor LogRecorder {
    private(set) var lines: [String] = []

    func record(_ line: String) { lines.append(line) }

    func allAfterSettling() async -> [String] {
        try? await Task.sleep(nanoseconds: 150_000_000)
        return lines
    }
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
        _ net: any BatchSending,
        permission: FakePermission = FakePermission(.authorized),
        environment: PushEnvironment = .production,
        pushOpenHandler: (@MainActor @Sendable (URL) -> Void)? = nil,
        ownSchemes: Set<String> = ["example"],
        opener: OpenRecorder? = nil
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
        d.ownURLSchemes = { ownSchemes }
        if let opener { d.openURL = { url in await opener.record(url) } }
        return Core(
            config: Configuration(
                writeKey: "ck_w_test", flushInterval: 0, legacyAmplitude: false,
                pushOpenHandler: pushOpenHandler),
            deps: d)
    }

    private func started(
        _ net: PushNet,
        permission: FakePermission = FakePermission(.authorized),
        environment: PushEnvironment = .production,
        pushOpenHandler: (@MainActor @Sendable (URL) -> Void)? = nil,
        ownSchemes: Set<String> = ["example"],
        opener: OpenRecorder? = nil
    ) async -> Core {
        let c = core(net, permission: permission, environment: environment,
                     pushOpenHandler: pushOpenHandler, ownSchemes: ownSchemes, opener: opener)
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

    private func open(_ core: Core, _ info: [AnyHashable: Any]) async {
        await core.handlePushOpen(deepLink: PushToken.deepLink(info), runId: PushToken.runId(info))
    }

    private func opened(_ net: PushNet) async -> [(name: String, props: [String: String])] {
        await net.events.filter { $0.name == "$push_opened" }
    }

    func testPushOpened_TamsayiRunId() async {
        let net = PushNet()
        let core = await started(net)
        await open(core, ["aps": ["alert": "x"], "push_run_id": 42, "deep_link": "example://x"])
        await core.flush()
        let e = await opened(net)
        XCTAssertEqual(e.count, 1)
        XCTAssertEqual(e.first?.props, ["run_id": "42"], "props'ta yalnız run_id")
    }

    func testPushOpened_SayisalDizgeKabulEdilir() async {
        let net = PushNet()
        let core = await started(net)
        await open(core, ["push_run_id": "42"])
        await core.flush()
        let e = await opened(net)
        XCTAssertEqual(e.count, 1)
        XCTAssertEqual(e.first?.props["run_id"], "42")
    }

    func testPushOpened_RunIdYokyaDaGecersizseOlayYok() async {
        let net = PushNet()
        let core = await started(net)
        let bad: [[AnyHashable: Any]] = [
            [:], ["aps": ["alert": "x"]], ["push_run_id": "abc"], ["push_run_id": "+5"], ["push_run_id": " 5"], ["push_run_id": "-1"], ["push_run_id": 0],
            ["push_run_id": -1], ["push_run_id": "0"], ["push_run_id": ""], ["push_run_id": 4.5],
            ["push_run_id": true], ["push_run_id": ["a": 1]],
        ]
        for info in bad { await open(core, info) }
        await core.flush()
        let e = await opened(net)
        XCTAssertTrue(e.isEmpty, "geçersiz push_run_id olay üretmez")
    }

    func testPushOpened_DeepLinkOkumasiBozulmadi() async {
        XCTAssertEqual(PushToken.deepLink(["push_run_id": 7, "deep_link": "example://x"]), "example://x")
        XCTAssertNil(PushToken.deepLink(["push_run_id": 7]))
        XCTAssertEqual(PushToken.runId(["push_run_id": 7, "deep_link": "example://x"]), 7)
    }

    func testPushOpened_RizaYoksaOlayYok() async {
        let net = PushNet()
        let c = core(net)
        await c.start()
        await open(c, ["push_run_id": 42])
        await c.flush()
        let e = await opened(net)
        XCTAssertTrue(e.isEmpty)
    }

    func testPushOpened_RunIdJsonSayisiOlarakYazilir() async {
        let net = PushNet()
        let core = await started(net)
        await open(core, ["push_run_id": "42"])
        await core.flush()
        let raw = await net.bodies.joined()
        XCTAssertTrue(raw.contains("\"run_id\":42"), "run_id tırnaksız JSON sayısı olmalı: \(raw)")
        XCTAssertFalse(raw.contains("\"run_id\":\"42\""))
    }

    func testPushOpened_KamuYolundanCommandPipeIleCoreaGider() async {
        let net = PushNet()
        var d = Core.Dependencies()
        d.platform = Platform(
            name: "ios", queueDirectory: queueDir, maxEvents: 1000, maxBytes: 5 * 1024 * 1024, flushAt: 30)
        d.defaultsSuite = suite
        try? Data("{}".utf8).write(to: lifeURL)
        d.lifecycle = LifecycleLocation(url: lifeURL, usesDefaults: false)
        d.amplitudeLibraryDirectory = root.appendingPathComponent("amp")
        d.makeTransport = { _ in net }
        let pipe = CommandPipe()
        pipe.send(.start(Configuration(writeKey: "ck_w_test", flushInterval: 0, legacyAmplitude: false), d))
        pipe.send(.setConsent(Consent(analytics: true)))
        // Cizeylem.handlePushOpen'ın gövdesi: süzgeçler + komut.
        let info: [AnyHashable: Any] = ["push_run_id": 42, "deep_link": "example://x"]
        pipe.send(.pushOpen(PushToken.deepLink(info), PushToken.runId(info)))
        pipe.send(.flush)
        await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
            pipe.send(.query { _ in k.resume() })
        }
        let e = await opened(net)
        XCTAssertEqual(e.count, 1)
        XCTAssertEqual(e.first?.props, ["run_id": "42"])
    }

    func testPushOpened_AgHatasiSonrasiYenidenGonderimdeInsertIdAyni() async {
        let net = FlakyNet()
        let core = core(net)
        await core.start()
        await core.setConsent(Consent(analytics: true))
        await open(core, ["push_run_id": 42])
        await core.flush()   // 1. deneme: .retry
        await core.flush()
        await core.flush()
        let ids = await net.insertIds(of: "$push_opened")
        XCTAssertGreaterThanOrEqual(ids.count, 2, "ilk deneme başarısız, yeniden gönderilmiş olmalı: \(ids)")
        XCTAssertEqual(Set(ids).count, 1, "yeniden gönderimde insert_id değişmez")
    }

    // MARK: - Dokunulan bildirimin linki uygulamaya ulaşır

    func testPushOpen_LinkUygulamaninIsleyicisineGider() async {
        let net = PushNet()
        let box = OpenRecorder()
        let core = await started(net, pushOpenHandler: { url in
            Task { await box.record(url) }
        })
        await open(core, ["deep_link": "example://bolum/42", "push_run_id": 7])
        let first = await box.waitForFirst()
        XCTAssertEqual(first?.absoluteString, "example://bolum/42",
                       "yükteki link uygulamanın yönlendirmesine verilmeli")
    }

    func testPushOpen_IsleyiciYoksaUygulamanınKendiSemasinaDuser() async {
        let net = PushNet()
        let opener = OpenRecorder()
        let core = await started(net, opener: opener)
        await open(core, ["deep_link": "example://bolum/42", "push_run_id": 7])
        let got = await opener.waitForFirst()
        XCTAssertEqual(got?.absoluteString, "example://bolum/42")
    }

    func testPushOpen_YabanciSemaAcilmaz() async {
        // `setPackage` karşılığı: yük, uygulamayı BAŞKA bir hedefe (tarayıcı, başka uygulama)
        // yönlendiremez. Uygulamanın Info.plist'te bildirmediği şema düşürülür.
        let net = PushNet()
        let opener = OpenRecorder()
        let core = await started(net, ownSchemes: ["example"], opener: opener)
        for link in ["yabanci://x", "https://example.com/x"] {
            await open(core, ["deep_link": link, "push_run_id": 7])
        }
        let opened = await opener.allAfterSettling()
        XCTAssertTrue(opened.isEmpty, "yabancı hedef açılmaz")
    }

    func testPushOpen_IsleyiciVarkenSemaSiniriYok() async {
        // Kendi yönlendiricisini veren uygulama hedefi kendi seçer; evrensel bağlantı da gelir.
        let net = PushNet()
        let box = OpenRecorder()
        let core = await started(net, pushOpenHandler: { url in
            Task { await box.record(url) }
        }, ownSchemes: [])
        await open(core, ["deep_link": "https://example.com/bolum/42", "push_run_id": 7])
        let got = await box.waitForFirst()
        XCTAssertEqual(got?.absoluteString, "https://example.com/bolum/42")
    }

    func testPushOpen_TehlikeliSemalarReddedilir() {
        // Link sunucudan gelir. Uygulamanın içini okuyan ya da betik çalıştıran bir şemayı
        // bildirimden açmak, bildirimi yetki yükseltme aracına çevirirdi (Android ile aynı liste).
        for link in ["javascript:alert(1)", "file:///etc/passwd", "data:text/html,x",
                     "about:blank", "jar:x", "content://a/b", "intent://x"] {
            XCTAssertFalse(PushOpen.routable(link), link)
        }
        for link in ["example://x", "https://example.com", "my-app.v2://x"] {
            XCTAssertTrue(PushOpen.routable(link), link)
        }
        for link in ["", "x", ":yol", "example:", "9ab://x"] {
            XCTAssertFalse(PushOpen.routable(link), link)
        }
    }

    func testPushOpen_SessizYoklamaAcilmaz() async {
        // Yoklama kullanıcıya hiçbir şey göstermemeli ve uygulamada hiçbir iş tetiklememeli.
        XCTAssertNil(PushToken.deepLink(["deep_link": "example://x", "silent": "1"]))
        XCTAssertNil(PushToken.deepLink(["deep_link": "example://x", "silent": 1]))
        XCTAssertEqual(PushToken.deepLink(["deep_link": "example://x", "silent": "0"]), "example://x")
        let net = PushNet()
        let opener = OpenRecorder()
        let core = await started(net, opener: opener)
        await open(core, ["deep_link": "example://x", "silent": "1", "push_run_id": 7])
        let openedURLs = await opener.allAfterSettling()
        XCTAssertTrue(openedURLs.isEmpty)
    }

    func testPushOpen_LinkYoksaHicbirSeyAcilmaz() async {
        let net = PushNet()
        let opener = OpenRecorder()
        let core = await started(net, opener: opener)
        await open(core, ["push_run_id": 7])
        let openedURLs = await opener.allAfterSettling()
        XCTAssertTrue(openedURLs.isEmpty)
    }

    func testPushOpen_LinkRunIdOlmadanDaAcilir() async {
        // `$push_opened` olayı run id ister; AÇILIŞ istemez. Eski ya da elle kurulmuş bir
        // bildirimde kullanıcı yine gitmek istediği yere gider.
        let net = PushNet()
        let opener = OpenRecorder()
        let core = await started(net, opener: opener)
        await open(core, ["deep_link": "example://bolum/42"])
        let first = await opener.waitForFirst()
        XCTAssertEqual(first?.absoluteString, "example://bolum/42")
        let events = await opened(net)
        XCTAssertTrue(events.isEmpty, "run id yok → olay yok")
    }

    func testPushOpen_RizaYokkaDaAcilir() async {
        // Açılış ölçüm değil, kullanıcının niyeti: rıza vermemiş kullanıcı da dokunduğu sayfaya
        // gider. Olay yine yazılmaz.
        let net = PushNet()
        let opener = OpenRecorder()
        let core = core(net, opener: opener)
        await core.start()
        await open(core, ["deep_link": "example://bolum/42", "push_run_id": 7])
        let first = await opener.waitForFirst()
        XCTAssertEqual(first?.absoluteString, "example://bolum/42")
        let events = await opened(net)
        XCTAssertTrue(events.isEmpty)
    }

    func testPushOpen_IsleyiciAnaAktordeCagrilir() {
        // Sözleşme: işleyici ana aktörde çağrılır, yani uygulama doğrudan yönlendirme yapabilir.
        // Tip düzeyinde sabitlenir; `@MainActor` olmayan bir imza derlenmez.
        let handler: (@MainActor @Sendable (URL) -> Void)? = { _ in MainActor.assertIsolated() }
        let config = Configuration(writeKey: "ck_w_test", pushOpenHandler: handler)
        XCTAssertNotNil(config.pushOpenHandler)
    }

    func testPushOpen_LinkLogaGirmez() async {
        // Kampanya linki kişisel veri taşıyabilir; uyarı metni linkin KENDİSİNİ yazmaz.
        let lines = LogRecorder()
        var d = Core.Dependencies()
        d.platform = Platform(
            name: "ios", queueDirectory: queueDir, maxEvents: 1000, maxBytes: 5 * 1024 * 1024, flushAt: 30)
        d.defaultsSuite = suite
        try? Data("{}".utf8).write(to: lifeURL)
        d.lifecycle = LifecycleLocation(url: lifeURL, usesDefaults: false)
        d.amplitudeLibraryDirectory = root.appendingPathComponent("amp")
        d.makeTransport = { _ in PushNet() }
        d.ownURLSchemes = { [] }
        let core = Core(
            config: Configuration(
                writeKey: "ck_w_test", flushInterval: 0, legacyAmplitude: false,
                logger: { line in Task { await lines.record(line) } }),
            deps: d)
        await core.start()
        await open(core, ["deep_link": "example://gizli-kullanici-123", "push_run_id": 7])
        let all = await lines.allAfterSettling().joined(separator: "\n")
        XCTAssertFalse(all.contains("gizli-kullanici-123"), "link loga girmemeli: \(all)")
    }

    func testFacadeInitializeOncesiCokmez() {
        Cizeylem.setPushToken(Data([0x01, 0x02]))
        Cizeylem.handlePushOpen(["aps": ["alert": "x"]])
    }

    // MARK: - Başlatma ve rıza öncesi push çağrıları
    //
    // Uygulamalar analitiği çoğu zaman geç başlatır (rıza ekranı, ATT, splash). APNs belirteci ve
    // soğuk açılıştaki dokunma ondan ÖNCE gelir. Eskiden bu çağrılar sessizce düşüyordu: her
    // açılışta aynı yarış olduğu için belirteç HİÇ ulaşmıyordu (gerçek bir TestFlight kurulumunda
    // görüldü). SDK onları başlayana dek tutar; belirteç rıza gelene dek de bellekte bekler.

    private func pipeDeps(_ net: PushNet) -> Core.Dependencies {
        var d = Core.Dependencies()
        d.platform = Platform(
            name: "ios", queueDirectory: queueDir, maxEvents: 1000, maxBytes: 5 * 1024 * 1024, flushAt: 30)
        d.defaultsSuite = suite
        try? Data("{}".utf8).write(to: lifeURL)
        d.lifecycle = LifecycleLocation(url: lifeURL, usesDefaults: false)
        d.amplitudeLibraryDirectory = root.appendingPathComponent("amp")
        d.makeTransport = { _ in net }
        d.pushEnvironment = { .production }
        d.pushPermission = FakePermission(.authorized)
        return d
    }

    private var testConfig: Configuration {
        Configuration(writeKey: "ck_w_test", flushInterval: 0, legacyAmplitude: false)
    }

    /// Hattaki her komut işlenene dek bekler.
    private func drain(_ pipe: CommandPipe) async {
        pipe.send(.flush)
        await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
            pipe.send(.query { _ in k.resume() })
        }
    }

    /// Önceki bir süreçte rıza vermiş kullanıcı: rıza diske yazılır, sonraki başlatma onu okur.
    private func persistConsent() async {
        let c = core(PushNet())
        await c.start()
        await c.setConsent(Consent(analytics: true))
    }

    func testBaslatmaOncesiBelirtec_BaslayipRizaGelinceGider_YalnizSonuncusu() async {
        let net = PushNet()
        let pipe = CommandPipe()
        pipe.send(.pushToken(Data(repeating: 0x0a, count: 32)))
        pipe.send(.pushToken(Data(repeating: 0x0b, count: 32)))
        // Ev sahibinin sırası: initialize, sonra rıza.
        pipe.send(.start(testConfig, pipeDeps(net)))
        pipe.send(.setConsent(Consent(analytics: true)))
        await drain(pipe)
        let events = await net.pushEvents
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.props["token"], String(repeating: "0b", count: 32))
    }

    func testRizaOncesiBelirtec_BellekteBekler_RizaGelinceGider() async {
        let net = PushNet()
        let c = core(net)
        await c.start()
        await c.setPushToken(Data(repeating: 0x0c, count: 32))
        await c.flush()
        let before = await net.pushEvents
        XCTAssertTrue(before.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueDir.appendingPathComponent("push_token").path),
                       "rıza yokken diske iz yok; bekleme yalnız bellekte")
        await c.setConsent(Consent(analytics: true))
        await c.flush()
        let after = await net.pushEvents
        XCTAssertEqual(after.map { $0.props["token"] }, [String(repeating: "0c", count: 32)])
    }

    func testRizaReddi_BekleyenBelirteciAtar() async {
        let net = PushNet()
        let c = core(net)
        await c.start()
        await c.setPushToken(Data(repeating: 0x0d, count: 32))
        await c.setConsent(Consent()) // açık "hayır"
        await c.setConsent(Consent(analytics: true))
        await c.flush()
        let events = await net.pushEvents
        XCTAssertTrue(events.isEmpty, "reddedilmiş rızadan önce gelen belirteç sonradan gönderilmez")
    }

    func testBaslatmaOncesiDokunma_RizasiOlanKullanicidaGider() async {
        await persistConsent()
        let net = PushNet()
        let pipe = CommandPipe()
        // Soğuk açılış: dokunma, uygulama analitiği başlatmadan gelir.
        pipe.send(.pushOpen(nil, 42))
        pipe.send(.start(testConfig, pipeDeps(net)))
        await drain(pipe)
        let e = await opened(net)
        XCTAssertEqual(e.map { $0.props }, [["run_id": "42"]])
    }

    func testBaslatmaOncesiDokunma_RizaYoksaGitmez() async {
        let net = PushNet()
        let pipe = CommandPipe()
        pipe.send(.pushOpen(nil, 42))
        pipe.send(.start(testConfig, pipeDeps(net)))
        pipe.send(.setConsent(Consent(analytics: true)))
        await drain(pipe)
        let e = await opened(net)
        XCTAssertTrue(e.isEmpty, "rıza yokken yapılmış dokunma, rıza sonradan gelse de yazılmaz")
    }

    func testBaslatmaOncesiDokunmalar_SinirliTutulur() async {
        await persistConsent()
        let net = PushNet()
        let pipe = CommandPipe()
        for run in 1...(CommandPipe.pendingPushOpenLimit + 3) {
            pipe.send(.pushOpen(nil, Int64(run)))
        }
        pipe.send(.start(testConfig, pipeDeps(net)))
        await drain(pipe)
        let e = await opened(net)
        XCTAssertEqual(e.compactMap { $0.props["run_id"] },
                       (1...CommandPipe.pendingPushOpenLimit).map(String.init),
                       "ilk dokunmalar sırayla gider, sınırın ötesi düşer")
    }
}
