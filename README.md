# RPG Maker MZ → iOS (`.ipa`)

Chuyển game **RPG Maker MZ** (bản đóng gói NW.js cho Windows) thành app cài trên iPhone,
không cần Mac, không cần tài khoản Developer.

Repo này chứa **2 app** dùng chung một Swift wrapper:

| App | Game | Bundle ID | Target | Workflow | Nhánh shell IPA |
|---|---|---|---|---|---|
| Village of Lewd | `Village of Lewd Customs-game` (1.480 MB) | `com.dazedtl.villageoflewdcustoms` | `VillageOfLewd` | `build-ios` | `build` |
| Mother Alicia | `RJ01355493-The Branded Mother, Alicia` (1.701 MB) | `com.dazedtl.motheralicia` | `MotherAlicia` | `build-ios-alicia` | `build-alicia` |

Cách hoạt động: `WKWebView` + một HTTP server nhỏ bind `127.0.0.1`, phục vụ thư mục `web/`
nằm trong app bundle.

## Vì sao cần HTTP server thay vì `file://`

1. `js/libs/effekseer.min.js` (Emscripten) gọi `WebAssembly.instantiateStreaming()` — hàm này
   **từ chối** response không có `Content-Type: application/wasm`. Hỏng bước này thì
   `main.js` không bao giờ gọi `SceneManager.run()` và game treo ở vòng xoay loading.
2. MZ dùng `fetch()` để đọc JSON và `localforage` (IndexedDB) để lưu game — cả hai cần một
   origin HTTP thật, không có trên `file://`.

`App/LocalFileServer.swift` có bảng MIME tường minh (gồm `application/wasm`), bind loopback
với cổng ngẫu nhiên (fallback 8765–8769). Nếu bind thất bại, code vẫn thử `loadFileURL`
như phương án cuối.

## Cấu trúc

```
VillageOfLewd-ios/
├── project.yml                  # XcodeGen spec — app 1
├── project-alicia.yml           # XcodeGen spec — app 2
├── App/
│   ├── AppDelegate.swift
│   ├── GameViewController.swift # WKWebView, landscape, ẩn status bar
│   ├── LocalFileServer.swift    # HTTP server loopback + MIME table
│   ├── Assets.xcassets/         # icon app 1
│   └── Alicia/Assets.xcassets/  # icon app 2
├── web/                         # asset game đang build (gitignore)
├── tools/
│   ├── prepare-assets.ps1       # copy + patch (game 1)
│   ├── build-ipa.ps1            # nhúng web/ vào shell IPA (game 1)
│   ├── build-all.ps1            # prepare + build một lệnh (game 1)
│   ├── pack-game.py             # ĐÓNG GÓI CHUNG: stream asset, mã hoá _patch, nhúng save
│   ├── preview-game.py          # chạy thử trên PC đúng như app sẽ chạy
│   ├── fetch-shell.ps1          # tải shell IPA từ nhánh build
│   └── stub/index.html          # trang placeholder cho CI
└── .github/workflows/
    ├── build-ios.yml            # app 1
    └── build-ios-alicia.yml     # app 2
```

## Quy trình build

**1. CI build shell IPA** (chỉ code Swift, ~700 KB, không có asset):

GitHub → **Actions** → chọn workflow → **Run workflow**. Chạy ~4 phút trên `macos-15`.
Kết quả được đẩy lên nhánh `build` / `build-alicia` để tải bằng git (không cần token):

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\fetch-shell.ps1 `
    -Branch build-alicia -FileName MotherAlicia-shell.ipa `
    -OutFile C:\Users\thuan\Downloads\MotherAlicia-shell.ipa
```

**2. Nhúng asset + save vào shell** (trên Windows, không cần Mac):

```powershell
python tools\pack-game.py `
    --shell  C:\Users\thuan\Downloads\MotherAlicia-shell.ipa `
    --source "C:\Users\thuan\Downloads\New folder (4)\RJ01355493-The Branded Mother, Alicia" `
    --out    C:\Users\thuan\Downloads\MotherAlicia.ipa `
    --app-name MotherAlicia
```

Game 1 dùng `tools\build-all.ps1` (đường cũ, đã test), hoặc cùng lệnh trên với `--shell`/`--source` tương ứng.

`pack-game.py` **stream** file thẳng từ thư mục game vào ZIP (không copy 1.5 GB ra đĩa tạm),
rồi tự kiểm tra: không có entry trùng, không có `\`, có đủ `Info.plist` + binary + `web/`,
ảnh `_patch` giải mã ngược đúng bytes gốc, save giải nén được.

**3. Cài lên iPhone** — xem mục dưới.

## Save của bản PC

Đây là chỗ dễ mất dữ liệu nhất, vì **hai nền tảng lưu ở hai nơi khác nhau**:

| | Bản PC (NW.js) | Bản iOS (browser engine) |
|---|---|---|
| Nơi lưu | file `save/*.rmmzsave` | IndexedDB (`localforage`) |
| Hàm | `saveToLocalFile` / `loadFromLocalFile` | `saveToForage` / `loadFromForage` |

Nếu chỉ copy thư mục `save/` vào IPA thì **game sẽ không thấy gì**, vì engine đang chạy ở
chế độ browser và chỉ đọc IndexedDB.

`pack-game.py` xử lý như sau:

1. Copy `save/*.rmmzsave` vào `web/save/`.
2. Phá `StorageManager` trong `js/rmmz_managers.js` (3 hàm: `loadFromForage`, `forageExists`,
   `removeForage`) để có thêm fallback đọc từ bundle.
3. Nhúng luôn nội dung save (base64) vào `index.html` — nhờ vậy save có mặt **trước frame đầu
   tiên**, màn hình title hiện `Continue` ngay lần chạy đầu, không có race với `fetch`.

Hành vi sau khi cài:

- Save trong bundle được đọc như save bình thường; load/save tiếp tục đúng chỗ.
- Khi bạn **ghi đè** một slot trong game, slot đó chuyển sang IndexedDB và từ đó IndexedDB
  là bản chính.
- Khi bạn **xoá** một slot trong game, một "bia" (`ios.deletedSaves` trong `localStorage`)
  được ghi lại để slot đó không hiện lại sau khi khởi động.
- `config.rmmzsave` (âm lượng, alwaysDash…) cũng được mang theo.
- Ký lại app (7 ngày/lần) **không mất save** — container giữ nguyên. Xoá app thì mất.

Một lưu ý về định dạng: MZ trên desktop ghi `pako.deflate(json, {to:"string"})` qua
`fs.writeFileSync(path, string)`, nên file trên đĩa là **UTF-8 của một binary string**, không
phải zlib thô. `pack-game.py` chuẩn hoá lại thành zlib thật trước khi nhúng — đây chính là lỗi
khiến bản build đầu tiên báo `invalid distance too far back` khi load save.

**Port cố định là điều kiện để save không mất.** WebKit chia IndexedDB / localStorage theo
origin `scheme://host:port`, mà `localforage` ghi save vào đúng origin đó. Nếu server bind port
ngẫu nhiên thì mỗi lần mở app là một origin mới → save tạo trong game "biến mất" sau khi thoát.
Vì vậy `App/LocalFileServer.swift` bind **port cố định khai báo trong Info.plist**
(`GameServerPort`: 18765 cho game 1, 18766 cho game 2), chỉ fallback port khác khi port đó bận.

Muốn build lại kèm save mới: chép file save mới vào `save/` của thư mục game rồi chạy lại
`pack-game.py`. Có thể tắt bằng `--no-saves`.

## Âm thanh: vì sao phải chuyển Ogg → AAC

Game chỉ có **1144 file `.ogg_`** (708 MB) và `AudioManager.audioFileExt` bị tác giả hard-code
thành `".ogg"`. iOS **không giải mã được Ogg Vorbis** cho tới Safari 18.4, mà app khai báo
iOS 15.0 → trên máy iOS 15–18.3 sẽ không có tiếng.

Nghiêm trọng hơn: `SceneManager` gọi `AudioManager.checkErrors()` **mỗi frame**, và hàm đó
`throw ["LoadError", ...]` khi một buffer lỗi. Nghĩa là **một file nhạc không decode được sẽ
làm hỏng cả game**, không chỉ mất tiếng.

`pack-game.py` xử lý:

1. Giải mã `.ogg_` → Ogg thật (header `RPGMV` + XOR 16 byte đầu).
2. `ffmpeg` chuyển sang **AAC trong MP4 (`.m4a`)**, mặc định 128 kbps.
3. Mã hoá lại thành `.m4a_` (đúng định dạng engine chờ).
4. Vá `AudioManager.audioFileExt` → `".m4a"` (đúng như bản MZ chuẩn chạy trên iOS).
5. Vá `AudioManager.throwLoadError` để lỗi audio chỉ `console.warn` và bỏ qua, không giết game.

Kết quả: 708 MB Ogg → ~467 MB AAC, **nhỏ hơn bản gốc** mà máy iOS nào cũng phát được. Bản
chuyển đổi được cache ở `%TEMP%\rpgmz-ios-audio\<tên game>-<hash>\128k\` nên lần đóng gói sau
gần như tức thì (xoá thư mục này nếu muốn chuyển lại từ đầu). Cần `ffmpeg` trong PATH
(`winget install Gyan.FFmpeg`); `--keep-ogg` để giữ nguyên Ogg, `--audio-bitrate 96k` nếu muốn
nhẹ hơn.

## Asset mã hoá và thư mục `_patch`

Game Mother Alicia bật `hasEncryptedImages` / `hasEncryptedAudio`: ảnh tồn tại dưới dạng
`img/**/Foo.png_`, engine tải bằng XHR rồi giải mã bằng `Utils.decryptArrayBuffer` với key
trong `data/System.json`. **Không cần làm gì** — copy nguyên bytes, engine tự giải mã trong
WebView.

Thư mục `_patch/` (770 ảnh PNG **không** mã hoá) là patch art của tác giả, được plugin
`PatchSwitchAdvanced.js` áp dụng lúc chạy bằng Node `fs`. Trên iOS không có `fs` nên plugin
tự tắt. `pack-game.py` thay thế nó: mã hoá từng ảnh trong `_patch/img/pictures/Foo.png` rồi
ghi thành `img/pictures/Foo.png_` (header `RPGMV` + XOR 16 byte đầu với key). Kết quả giống
hệt bản PC, 770/770 ảnh đã được kiểm chứng giải mã ngược.

## Chạy thử trên PC trước khi cài

```powershell
python tools\preview-game.py --source "C:\...\RJ01355493-The Branded Mother, Alicia" --port 8126
```

Server áp dụng **đúng** các patch như bản IPA (viewport, effekseer fallback, mã hoá `_patch`,
save đã chuẩn hoá, Ogg → AAC + `audioFileExt=".m4a"`). Mở `http://127.0.0.1:8126/` bằng
Chrome/Edge. Đây là cách nhanh nhất để kiểm tra một thay đổi trước khi build lại 1.5 GB.

## Cài lên iPhone

1. Cài **Sideloadly** (sideloadly.io) + iTunes / Apple Devices driver trên Windows.
2. Cắm iPhone, kéo file `.ipa` vào Sideloadly, nhập Apple ID, **Start**.
3. Trên iPhone: **Cài đặt → Cài đặt chung → VPN & Quản lý thiết bị → Tin cậy**.
4. Mở app, **xoay ngang máy**, chạm màn hình một lần cho AudioContext mở khoá.

Apple ID miễn phí: app hết hạn sau **7 ngày** (ký lại, save còn), tối đa 3 app cùng lúc.
iOS 14–16.x có thể dùng **TrollStore** để cài vĩnh viễn.

## Giới hạn đã biết

- **Khung hình**: game 1 là 1110×624 (16:9), game 2 là 1152×768 (3:2). iPhone 19.5:9 sẽ có
  viền đen. Muốn lấp đầy phải sửa `System.json` + layout plugin — rủi ro vỡ UI.
- **Điều khiển**: MZ không có D-pad ảo. Trên iPhone, **chạm vào bản đồ để nhân vật tự đi**
  tới điểm đó (tap-to-move), chạm để nói chuyện / chọn menu, và có **nút menu trên màn hình**
  (bật khi `ConfigManager.touchUI`, mặc định bật). Chạm 2 ngón = huỷ/thoát. Vài plugin gắn với
  phím tắt bàn phím sẽ không có nút tương ứng.
- **RAM**: game 2 có 753 MB ảnh + 708 MB audio. iPhone 12+ ổn; máy 2–3 GB RAM dễ bị iOS kill
  ở map lớn.
- **Lần chạy đầu** chậm hơn (đọc asset từ bundle).
- Không thể đưa lên App Store (web wrapper + nội dung 18+). Chỉ sideload cá nhân.

## Troubleshooting

| Hiện tượng | Nguyên nhân / cách xử lý |
|---|---|
| Màn hình đen, vòng xoay mãi | Xem console bằng Safari → Develop → iPhone (app bật `isInspectable`). Thường do thiếu asset — kiểm tra `Payload/*.app/web/data/System.json`. |
| Không có tiếng, log `LoadError` | Bản build chưa chuyển Ogg → AAC. Chạy lại `pack-game.py` (cần `ffmpeg`) và cài lại IPA. |
| Báo "Thiếu thư mục web/" | Chưa nhúng asset vào shell IPA. |
| Save PC không hiện | Phải build lại bằng `pack-game.py` (không chỉ copy `save/`), và không dùng `--no-saves`. |
| Load save báo lỗi giải nén | File save chưa được chuẩn hoá — build lại bằng `pack-game.py` bản mới. |
| Không có tiếng | Chạm màn hình title một lần (iOS khoá AudioContext). |
| Cài IPA lỗi "Unable to install" | IPA chưa ký → phải qua Sideloadly, không AirDrop/Finder. |
| App hết hạn sau 7 ngày | Bình thường với Apple ID free. Ký lại, save vẫn còn. |
