# bir-ios

Çizeylem **bir**'in Swift SDK'sı: iOS, tvOS ve macOS uygulamalarından event toplayıp bir'in ingest ucuna
(`POST {endpoint}/v1/batch`, varsayılan `https://in.cizeylem.com`) gönderir. Opt-in attribution modülü AdServices
token'ı, ATT durumunu ve IDFA'yı ayrı uca yollar. Sunucu `cizeylem-1`; web/RN eşi `bir-js`, Android eşi `bir-android`.
Dağıtım: Swift Package Manager, `https://github.com/cizeylem/bir-ios`, öneksiz git tag'i.

## Yığın

- Swift 6, `swift-tools-version: 6.0`, strict concurrency. Sıfır dış bağımlılık (yalnız Apple framework'leri).
- Platform tabanı iOS 15, tvOS 15, macOS 12 (`Package.swift`).
- Ürünler: `Cizeylem` (çekirdek), `CizeylemAttribution` (attribution, çekirdeğe bağlı). Her hedefte Privacy Manifest.
- Test: XCTest; macOS'ta `swift test`, iOS ve tvOS simülatöründe `xcodebuild` (betikle).

## Komutlar

Burada koşulmadı; CI'ın (`.github/workflows/ci.yml`) koştuğu komutlar:

```sh
swift build --build-tests -Xswiftc -strict-concurrency=complete
swift test -Xswiftc -strict-concurrency=complete
./scripts/check-test-count.sh MACOS <test-günlüğü>   # alt sınır scripts/test-floor.env
./scripts/prepare-simulator.sh iOS && ./scripts/prepare-simulator.sh tvOS
./scripts/test-simulators.sh                          # iOS ve tvOS; tvOS atlanırsa çıkış 1
```

CI ayrıca derleme günlüğünde derleyici uyarısını reddeder ve `VERSION` == `Cizeylem.version` (tag'de tag ==
`VERSION`) denetler. Örnek uygulamalar `Samples/` (XcodeGen `project.yml`, üretilmiş `.xcodeproj` depoda).

## Klasör haritası

| Yol | Ne |
|---|---|
| `Sources/Cizeylem/Cizeylem.swift` | kamuya açık yüzey: `initialize`, `track`, `identify`, kullanıcı özellikleri, `handleDeepLink`, `setPushToken`, `handlePushOpen`, `setConsent`, `setOptOut`, `flush`, `reset`, `stats`; `version` |
| `Sources/Cizeylem/Configuration.swift` | ayarlar; `defaultEndpoint`, `defaultTrackingEndpoint` |
| `Sources/Cizeylem/Consent.swift` | rıza modeli (`analytics`, `attribution`, `adSharing`) |
| `Sources/Cizeylem/PushToken.swift` | push belirteci ve bildirimden deep link iletimi |
| `Sources/Cizeylem/Internal/Core.swift` | komut sırası, olay üretimi, attribution köprüsü |
| `Sources/Cizeylem/Internal/EventQueue.swift`, `Dispatcher.swift`, `Transport.swift` | dosya kuyruğu, batch ve geri çekilme, gzip HTTP |
| `Sources/Cizeylem/Internal/Platform.swift` | platforma göre kuyruk dizini, sınırlar, `flushAt` |
| `Sources/Cizeylem/Internal/AmplitudeTakeover.swift`, `DeviceIdStore.swift` | Amplitude `device_id` devralma, kimlik deposu |
| `Sources/Cizeylem/Internal/LifecycleObserver.swift`, `ContextProvider.swift` | yaşam döngüsü olayları, context alanları |
| `Sources/CizeylemAttribution/` | `Attribution` (teslim garantili gönderim), AdServices token, ATT, SKAN/AAK yazıcı |
| `Tests/CizeylemTests`, `Tests/CizeylemAttributionTests` | testler |
| `scripts/` | simülatör hazırlığı ve koşusu, test sayısı kapısı |
| `Samples/` | iOS ve tvOS örnek uygulamaları |

## Değişmezler

- **Sözleşme sunucuda:** `cizeylem-1/docs/PROTOCOL.md`. Alan adları `bir-android` ile aynı (`docs/SPEC.md`).
- **Rıza yoksa iz yok:** üç rıza da varsayılan kapalı; rızasız kalıcı kimlik yazılmaz, event gönderilmez.
- **IDFA yalnız `adSharing` + ATT `authorized`** ile okunur ve yalnız `trackingEndpoint`'e
  (`https://attr.cizeylem.com`) gider; adresi oluşan gövde belirler (`AttributionBody.carriesIdfa`). Kimliksiz uca
  giden gövdeden kimlik anahtarları süzülür. SDK ATT izni istemez.
- `insert_id` tekrarda değişmez. Host adları yalnız `Configuration.swift`'te geçer.
- Sır repoda yok; CI sır kullanmaz, action'lar tam commit SHA'sına sabitli.

## Kurallar

- **Belge yalnız bugünü anlatır.** Plan, başlatma, devir, prompt, rapor, araştırma, as-built, sohbet notu ve durum notu
  repoya md olarak yazılmaz; plan oturumda kalır. `docs/` yalnız kodla eşleşen sözleşme, mimari ve işletim
  başvurusudur. İş bitince değişen olgu bu dosyaya ya da ilgili `docs/` belgesine işlenir; kişi adı, tarih, karar
  kodu ve gelecek cümlesi yazılmaz. `.github/belge-denetimi.sh` bu türden adları reddeder (CI: `belge-denetimi.yml`).
- Yorum ve belge Türkçe; kamuya açık API adları İngilizce.
- Test sınanan birimin test hedefine yazılır (`Tests/CizeylemTests/<Birim>Tests.swift`). Test eklenince
  `scripts/test-floor.env` alt sınırı yükseltilir; CI sayı düşerse ya da test atlanırsa kırmızı.
- Sürüm iki yerde: `VERSION` ve `Sources/Cizeylem/Cizeylem.swift` `version`; birlikte değişir.
- Yeni action tam commit SHA'sına sabitlenir.

## Dal ve push

- Çalışma `main`'de, `origin` = `cizeylem/bir-ios` (public). `dev` remote'u (`cizeylem/bir-ios-dev`) ayrı tarihçe
  taşır; `main` ona göre değil `origin/main`'e göre ilerler.
- Commit ve push yalnız kullanıcı isteyince.
- `main`'e push ve PR → `ci.yml`. Öneksiz semver tag push'u (`0.4.0`, `1.0.0-beta.1`) → CI; yeşil biterse
  `release.yml` GitHub Release'i açar. Tag elle atılır: `docs/RELEASE.md`.

## Tuzaklar

- `Sources/Cizeylem/Cizeylem.swift` `UIApplication.shared` kullanır: `Cizeylem` app extension hedefinde derlenmez.
- `setConsent(Consent())` (üçü kapalı) yıkıcıdır: kuyruk, `device_id`, oturum, `user_id` silinir.
- Amplitude-Swift devralması `Configuration.legacyAmplitudeApiKey` ister (Amplitude'un anahtarı, write key değil).
- tvOS'ta kuyruk Caches'te, en çok 100 event, `flushAt` 5; AdServices, SKAN, AAK yok.
- Örnek uygulamaların varsayılan ucu `http://127.0.0.1:9`; gerçek gönderim için `CIZEYLEM_ENDPOINT` ve
  `CIZEYLEM_WRITE_KEY` ortam değişkenleri.
- Hatalı tag yeniden kullanılmaz (SwiftPM önbellekler); düzeltme yeni sürümdür.
- `macOS`'ta UIKit dalları derlenmez; onları yalnız simülatör işi sınar.

## Daha fazlası

- `docs/SPEC.md`: SDK sözleşmesi (protokol, davranış, context, rıza, kimlik, attribution, push).
- `docs/RELEASE.md`: sürüm, tag, CI adımları, GitHub Release, Privacy report.
- `README.md`: kullanıcıya kurulum ve kullanım.
