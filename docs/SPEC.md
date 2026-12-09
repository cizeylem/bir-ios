# bir-ios — SDK sözleşmesi

Swift analitik SDK'sının davranış sözleşmesi: iOS, tvOS, macOS. Sunucu sözleşmesi `cizeylem-1/docs/PROTOCOL.md`.
Android eşi `bir-android/docs/SPEC.md`; **alan adları ikisinde aynıdır.**

## 1. Paketler

| SPM ürünü | İçerik |
|---|---|
| `Cizeylem` | Çekirdek: kuyruk, taşıma, kimlik, oturum, rıza, context, yaşam döngüsü |
| `CizeylemAttribution` | Opt-in: AdServices token, ATT durumu, IDFA, SKAN/AAK yazıcı |

- **Sıfır bağımlılık** (yalnız Apple sistem framework'leri).
- Swift 6, strict concurrency.
- `Package.swift` depo kökünde; tag **öneksiz** (`1.0.0-beta.1`).
- **CocoaPods trunk kullanılmaz**; dağıtım yalnız SPM ve git tag'i.
- Privacy Manifest her hedefte.

## 2. Protokol (PROTOCOL.md v1)

- `POST {endpoint}/v1/batch`, `Authorization: Bearer ck_w_…`, `Content-Encoding: gzip`.
- Varsayılan endpoint `https://in.cizeylem.com`.
- Gövde: `{sent_at, events:[{event, distinct_id, time, insert_id, session_id, props?,
  $set?, $set_once?, $unset?, $add?, context}]}`.
- `insert_id` retry'da **değişmez** (dedup anahtarı).
- Batch sınırı: 500 event / 1 MB sıkıştırılmış.
- Yanıtlar: `200` sil · `400` at, retry etme · `401`/`403` SDK'yı durdur ·
  `413` batch'i böl · `429` `Retry-After` kadar bekle · `5xx` backoff.
- `$identify`: `distinct_id` (eski anonim) + `user_id`; sonrası `distinct_id = user_id`.
- `reset()`: yeni anonim UUID, sunucuya çağrı yok.

## 3. Davranış

| Konu | iOS / macOS | tvOS |
|---|---|---|
| Kurulum | `init("ck_w_…")` tek satır | aynı |
| Kuyruk | Dosya, `.tmp` → atomik rename; Application Support; ≤ 1.000 event / 5 MB | **Caches**; ≤ 100 event / 5 MB |
| Flush | 30 event · 30 sn · arka plana geçiş | **5 event** · 30 sn · arka plana geçiş |
| Retry | 1 / 8 / 32 / 128 / 300 sn, jitter [%50, %100]; 5xx'te asla düşürme; 413 böl; 401 dur; 429 `Retry-After`, yoksa 30 sn | aynı |
| device_id | Rastgele UUID v4; Application Support dosyası + `isExcludedFromBackup` + IDFV yerel özeti | **UserDefaults** (+ aynı IDFV kontrolü) |
| Oturum | `session_id` = oturum başlangıcının epoch ms'i (string); 30 dk hareketsizlik → yeni oturum | aynı |
| Yaşam döngüsü | `cz_app_installed{existing_install}` · `cz_app_updated` · `cz_app_opened` · `cz_app_backgrounded` | aynı |
| Deep link | `handleDeepLink(url)` → `cz_deep_link_opened`; yalnız `utm_*` + `click_id` + Meta `campaign_ids` | aynı |
| Rıza | `setConsent(analytics:attribution:adSharing:)`; **üçü de varsayılan kapalı** | aynı |
| Amplitude devralma | **Salt okuma**; geçersiz değer listesi; `$set_once {migrated_from}` | aynı |
| Gönderilmez | Sistem açılış süresi, disk alanı | aynı |

**Prewarm tuzağı:** veri koruması kapalıyken (cihaz kilidi hiç açılmamış) **yeni kimlik
üretilmez**. Üretilirse her prewarm yeni bir "kullanıcı" yaratır.

**Yedek tespiti:** kimliğin yanında IDFV'nin **yerel** özeti tutulur. Açılışta IDFV farklıysa
kimlik yedekten gelmiştir → yeni id. IDFV **sunucuya gitmez**.
IDFV, cihaz yeniden başladıktan sonra ilk kilit açılana kadar `nil` dönebilir; o açılışta
yedek kontrolü **atlanır**, kimlik üretimi IDFV'yi beklemez.

## 4. Context alanları

Mevcut (PROTOCOL §2): `platform`, `app_version`, `os_name`, `os_version`, `device_model`,
`device_type`, `locale`, `timezone`, `screen_width`, `screen_height`.

Mobil ek alanlar:

| Alan | Değer kümesi |
|---|---|
| `lib` | `bir-ios` |
| `lib_version` | semver |
| `app_build` | `CFBundleVersion` |
| `device_manufacturer` | `Apple` |
| `network_type` | `wifi` · `cellular` · `ethernet` · `offline` · `other` |
| `install_source` | `app_store` · `testflight` · `marketplace` · `dev` · `unknown` |
| `app_state` | `foreground` · `background` |
| `platform` | `ios` · `tvos` · `macos` |
| `device_type` | `mobile` · `tablet` · `tv` · `desktop` |
| `os_name` | `iOS` · `iPadOS` · `tvOS` · `macOS` |
| `att_status` | `authorized` · `denied` · `restricted` · `not_determined` · `unavailable` |
| `consent_scope` | verilen rıza anahtarları |

`screen_width`/`screen_height`: **pt**, doğal yöne normalize.
`device_model`: ham model kodu (`iPhone17,3`); pazarlama adı sunucuda.

## 5. Rıza modeli

`setConsent(analytics:attribution:adSharing:)` — üçü varsayılan `false`, kalıcı, geri alınabilir.

| Durum | SDK davranışı |
|---|---|
| Rıza yok | Kalıcı kimlik **yazmaz**, event **göndermez**. Yalnız: SKAN/AAK değer güncelleme · AdServices token'ı kimliksiz `/v1/attribution/anon`'a |
| `analytics` | Normal analitik |
| `+ attribution` | Token `device_id` ile |
| `+ adSharing` | `att_status` her event'te; IDFA yalnız ATT `authorized` ise okunur |

**ATT sırası:** önce uygulama içi rıza ekranı, sonra ATT — ve yalnız `adSharing`
verildiyse. ATT hukuki rıza **değildir**. SDK ATT izni **istemez**, yalnız durumu okur.

İlke: **parmak izi (IP+UA eşleşmesi) hiçbir yerde yazılmaz.**

## 6. Kimlik ve Amplitude devralma

device_id = rastgele UUID v4. IDFV device_id **olmaz** (vendor genelinde paylaşılır,
`reset()` onu değiştiremez).

Devralma sırası (salt okuma, ilk bulan kazanır):
1. Açık `Configuration(deviceId:)`
2. Kendi depomuz
3. Amplitude-Swift UserDefaults suite'i
   `com.amplitude.storage.amplitude-swift-storage-<apiKey>-<instance>`; `<apiKey>` **Amplitude'un** anahtarı
   (`Configuration.legacyAmplitudeApiKey`, write key değil; `nil` ise bu adım atlanır), varsayılan `<instance>`
   `$default_instance`
4. Eski ObjC SQLite `Library/com.amplitude.database` (adlı örnekte `com.amplitude.database_<instance>`),
   tablo `store`, anahtar `device_id`
5. Yeni UUID

Geçersiz değerler elenir (`AmplitudeTakeover.invalidIds`): boş, Amplitude'un bilinen sahte kimlikleri, sıfır-UUID.
Devralma olduysa `$set_once {migrated_from}` + `cz_app_installed{existing_install: true}`.
Amplitude'un `optOut` değeri (ObjC SQLite `long_store`) korunur. Amplitude kaydı **silinmez/değiştirilmez**.

`setConsent(Consent())` (üçü kapalı) yıkıcıdır: kuyruk, `device_id`, oturum ve `user_id` silinir.

## 7. Privacy Manifest

- `NSPrivacyTracking = false`
- `NSPrivacyTrackingDomains` **boş** — ingest alanı tracking domain değil
- `NSPrivacyAccessedAPITypes`: `NSPrivacyAccessedAPICategoryUserDefaults`, sebep **`CA92.1`**
- Sistem açılış süresi ve disk alanı API'leri **kullanılmaz** (dolayısıyla beyan da yok)
- `CizeylemAttribution`'ın kendi manifest'i `DeviceID` ve `AdvertisingData` toplanan veri türlerini beyan eder
  (`Linked=true`, `Tracking=false`, amaç `Analytics`). Takip kararı uygulamanındır.
- Privacy report yalnız Xcode arayüzünde üretilir (`docs/RELEASE.md`).

## 8. Attribution modülü

| Sinyal | Kural |
|---|---|
| AdServices token | `attributionToken()`, `#if !os(tvOS)`; sunucu çözer (cizeylem-1 `PROTOCOL.md` §9.1). Rıza yoksa kimliksiz uca. Her denemede taze üretilir, diske yazılmaz. Hata yalnız `networkError` / `internalError` (geçici, sonra yeniden) ve `platformNotSupported` (token'sız gider); Apple Ads dışı kurulum da token üretir |
| ATT durumu | **Okunur**, istenmez. `att_status` alanına yazılır |
| IDFA | Yalnız ATT `authorized` **ve** `adSharing` |
| SKAN / AAK yazıcı | İlk açılışta `updateConversionValue`; uzaktan, sürümlü JSON şema; fine/coarse/lockWindow. **Varsayılan KAPALI** (`Attribution.enableConversionWriter`) |

tvOS'ta AdServices / AdAttributionKit / SKAdNetwork **yoktur**.

### 8.1 Uçlar ve adresler (sunucu sözleşmesi: cizeylem-1 `docs/PROTOCOL.md` §9)

| İstek | Gövde | Adres |
|---|---|---|
| `POST /v1/batch` | olaylar (IDFA yok) | `endpoint` (`in.cizeylem.com`) |
| `POST /v1/attribution/anon` | `adservices_token` (kimlik süzülür) | `endpoint` |
| `POST /v1/attribution`, IDFA yok | `device_id`, `adservices_token`, `att_status` | `endpoint` |
| `POST /v1/attribution`, IDFA var | `device_id`, `adservices_token`, `att_status`, `idfa` | `trackingEndpoint` (`attr.cizeylem.com`) |

Kural: adresi rota değil **oluşan gövde** belirler (`AttributionBody.carriesIdfa`). Gövde tek düz JSON
nesnesidir, gzip'lenir, yetki `Authorization: Bearer <write_key>`. Sunucu sinyali `$attribution` olayı
olarak saklar ve token'ı 24 saat içinde Apple'a sorar; sonuç `$attribution_resolved` olayıdır (PROTOCOL §9.1). İzleme adresi ayrıdır çünkü iOS 17+ `NSPrivacyTrackingDomains`'teki host'ları ATT izni
vermemiş kullanıcıda engeller; uygulama listeye yalnız `trackingEndpoint` host'unu yazar (README).

### 8.2 Teslim garantisi

Sinyal kurulum başına bir kez **ve kesin** gitmelidir: token 24 saat yaşar, kaybolan sinyal geri gelmez.

| Kural | Davranış |
|---|---|
| Çağrı | Uygulama `Attribution.start(sink:consent:)`'ı **her açılışta** çağırır; "bir kez" korumasını uygulama yazmaz |
| Kalıcı durum | `pending`, `insert_id`, `first_signal_at_ms`, son gönderilen ATT durumu ve rota, deneme sayısı. iOS/macOS'ta `<queueDirectory>/attribution` (yedekten hariç, atomik), tvOS'ta `UserDefaults` `cz_attribution_state`. **Token ve IDFA yazılmaz.** Yalnız `analytics` rızasıyla yazılır; rıza geri alınınca kuyrukla birlikte silinir. Rızasızken durum süreç belleğindedir; aynı süreçte rıza gelince bellekteki durum diske taşınır (ikinci sinyal açılmaz) |
| Kurulum yaşı | İz bırakmadan okunur: uygulama kabının `Library` dizininin oluşturulma anı (güncellemede değişmez). Bilinmiyorsa "genç" sayılır |
| Rızasız | Durum yazılamadığı için sinyal yalnız kurulumdan sonraki **15 dakika** içinde açılır (geri çekilme basamaklarını kapsar); daha sonraki rızasız açılışlar göndermez |
| Deneme anları | `start`; her `didBecomeActive`; aynı süreçte geçici sonuçtan sonra 5 sn, 30 sn, 2 dk, 10 dk. Sonra bir sonraki ön plana geliş. Aynı anda tek deneme; deneme sürerken gelen çağrı (yeni rıza, ön plan) deneme bitince bir kez daha koşar. Art arda `start` çağrıları çağrı sırasıyla uygulanır |
| Zarf | `insert_id` sinyal başına bir kez üretilir, tekrarlarda **değişmez**; `time` = `first_signal_at_ms`; `sent_at` = isteğin anı (PROTOCOL §9). Sunucu tekrarı ayıklar, olay zamanı kurulum anı kalır |
| 6 gün | Bekleyen sinyal 6 günden eskiyse yeni `insert_id` ve şimdiki zamanla gider (sunucu 7 günden eski olay zamanını düşürür) |
| Sonuç | `2xx` → bitti. `400` → bitti (gövde kalıcı reddedildi). `401/403` ya da SDK kurulmamış → bu süreçte durur, sonraki `start`'ta yeniden. Diğer her şey (ağ, `5xx`, `429`, kimlikli uçta `device_id` yok) → bekliyor |
| Yeni sinyal | Gitmiş sinyalden sonra yalnız: ATT durumu son gidenden farklıysa, durumsuz gitmiş sinyalde durum okunabilir hâle geldiyse (rıza genişledi) ya da kimliksiz gitmiş sinyalde kimlikli yol açıldıysa |
| Kayıt yokken | Kurulum **30 günden** gençse yeni sinyal açılır; daha eskiyse (eski sürümden yükseltme, SDK'yı yeni alan uygulama) sinyal gitmiş sayılır ve o anki ATT durumu kaydedilir. 30 gün Apple'ın tıklama penceresi; bu pencerede ikinci sinyal gitse de sunucu aynı cihazın 30 gün içindeki ikinci token'ını Apple'a sormaz. Kilitli cihazda okunamayan kayıtta deneme atlanır |
| Kalıcı token hatası | Token üretimi 6 denemede geçici hatayla düştüyse sinyal token'sız gider (ATT durumu ve IDFA kaybolmasın) |
| Kendi sink'i | `AttributionSink`'i kendisi uygulayan host'ta kalıcı durum ve tekrar yoktur: süreç başına tek gönderim |
| Deneme yolu | Yalnız `DEBUG` derlemede `Attribution.debugSendFreshToken(sink:consent:)`: durumdan bağımsız, taze token ve yeni `insert_id` (geç token'ın aynı kurulumu çözüp çözmediğini denemek için) |

Bilinen sınırlar: kurulup hiç açılmayan uygulamanın sinyali kaybolabilir (arka plan görevi yok); 6 günden uzun
bekleyen sinyal kurulum anını taşımaz; teslim durumu kaydı olmayan 30 günden eski kurulumun sinyali gitmiş sayılır;
rızasız kullanıcı kurulumdan sonraki ilk 15 dakikada uygulamayı yeniden açarsa ikinci bir kimliksiz sinyal gidebilir
(rızasız iz yazılamaz); attribution isteği sürerken SDK'nın komut sırası bekler.

## 9. Push

- `Cizeylem.setPushToken(_:)`: APNs belirtecini `$push_token` sistem olayıyla yollar; ortam sağlama profilinden,
  bildirim izni `UNUserNotificationCenter`'dan sorulmadan okunur. SDK izin istemez. Olay yalnız yeni bilgi varsa
  gider (ilk kayıt, belirteç ya da izin değişimi, `reset()` sonrası ilk çağrı). `initialize`'dan ve rızadan önce
  çağrılabilir; belirteç bellekte tutulur.
- `Cizeylem.handlePushOpen(_:)`: dokunma başına bir `$push_opened` (`props: { run_id }`, yükteki `push_run_id`).
  Yükteki `deep_link` uygulamaya iletilir. Uygulama işleyici vermemişse link yalnız uygulamanın kendi URL
  şemalarıyla (`CFBundleURLTypes`) açılır; tehlikeli şemalar hiç açılmaz (`Sources/Cizeylem/PushToken.swift`).
