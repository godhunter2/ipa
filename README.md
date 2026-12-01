# Village of Lewd Customs — iOS wrapper

Chuyển game **RPG Maker MZ** (bản đóng gói NW.js) thành app `.ipa` cài trên iPhone.

- Nguồn: `C:\Users\thuan\Downloads\Village of Lewd Customs-game` (1.480 MB)
- Sau khi lọc: `web/` = **1.241 MB** (bỏ `Game.exe`, `nw.dll` 136MB, `*.pak`, `*.dll`, `icudtl.dat`, `swiftshader/`, `locales/` — tất cả đều là runtime Chromium, không phải nội dung game)
- App: `WKWebView` + một HTTP server nhỏ chạy trên `127.0.0.1` để phục vụ thư mục `web/` trong app bundle

## Vì sao cần HTTP server thay vì mở `file://`

`js/libs/effekseer.min.js` (bản Emscripten) gọi `WebAssembly.instantiateStreaming()`. Hàm này **từ chối** nếu response không có `Content-Type: application/wasm` → `main.js` không bao giờ gọi `SceneManager.run()` → game treo ở vòng xoay loading. Ngoài ra MZ còn dùng `fetch()` để đọc JSON và `localforage` (IndexedDB) để lưu game, cả hai đều cần một origin HTTP thật.

`LocalFileServer.swift` bind vào loopback với bảng MIME tường minh (có `application/wasm`), nên hành vi giống hệt bản Chromium trên desktop.

## Cấu trúc

```
VillageOfLewd-ios/
├── project.yml                  # XcodeGen spec (project Xcode được sinh ra, không commit)
├── App/
│   ├── AppDelegate.swift
│   ├── GameViewController.swift # WKWebView, landscape, ẩn status bar
│   ├── LocalFileServer.swift    # HTTP server loopback + MIME table
│   └── Assets.xcassets/         # icon 1024 (phóng từ icon 128 của game)
├── web/                         # asset game (gitignore — 1.2 GB)
├── tools/
│   ├── prepare-assets.ps1       # copy + patch
│   ├── build-ipa.ps1            # nhúng web/ vào shell IPA
│   └── stub/index.html          # trang placeholder cho CI
└── .github/workflows/build-ios.yml
```

## Bước 1 — Chuẩn bị asset (đã chạy xong)

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\prepare-assets.ps1
```

Script copy đúng những gì game cần rồi áp 3 patch:

| Patch | File | Lý do |
|---|---|---|
| `onEffekseerError` → boot tiếp | `js/main.js` | WASM lỗi không còn làm treo game |
| `viewport-fit=cover` | `index.html` | canvas không bị lệch vì tai thỏ |
| layout full-bleed | `index.html` | nền đen, không scroll, không select |

## Bước 2 — Build bằng GitHub Actions (không cần Mac)

Repo local **đã được `git init` + commit sẵn** (14 file, ~40 KB). Chỉ cần tạo repo rỗng trên GitHub (private), rồi:

```powershell
cd C:\Users\thuan\Downloads\VillageOfLewd-ios
powershell -ExecutionPolicy Bypass -File .\tools\push-to-github.ps1 thuan\village-lewd-ios
```

Script tự thêm remote, kiểm tra `web/` không bị track, rồi push. Lần đầu Git Credential Manager sẽ mở trình duyệt để đăng nhập GitHub.

Nếu muốn làm tay:

```powershell
git remote add origin https://github.com/<user>/<repo>.git
git push -u origin main
```

2. Vào tab **Actions** → workflow `build-ios` → **Run workflow** (chạy ~3–5 phút).

3. Tải artifact **`VillageOfLewd-shell-ipa`** (file `VillageOfLewd-shell.ipa`, ~1 MB).

## Bước 3 — Nhúng asset vào IPA

Cách nhanh (một lệnh, tự tìm shell IPA trong `Downloads`):

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\build-all.ps1
```

Hoặc chỉ định rõ file:

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\build-ipa.ps1 `
    -ShellIpa .\VillageOfLewd-shell.ipa
```

Script tự kiểm tra lại cấu trúc IPA sau khi đóng gói (đường dẫn phải là `/`, không phải `\` — dùng `ZipFile.CreateFromDirectory` trên Windows sẽ tạo IPA sai chuẩn và Sideloadly từ chối).

Ra `VillageOfLewd.ipa` (~1.2 GB, vẫn **chưa ký** — đúng như mong đợi).

## Bước 4 — Cài lên iPhone

1. Cài **Sideloadly** trên Windows (+ driver Apple Devices / iTunes nếu chưa có).
2. Cắm iPhone, kéo `VillageOfLewd.ipa` vào Sideloadly, nhập Apple ID, **Start**.
3. Trên iPhone: **Cài đặt → Cài đặt chung → VPN & Quản lý thiết bị → Tin cậy**.
4. Mở app, xoay ngang máy.

Apple ID miễn phí: app hết hạn sau **7 ngày**, phải ký lại. Cài đè giữ nguyên bundle ID nên **save không mất**. Giới hạn 3 app cùng lúc. Nếu máy chạy iOS 14–16.x, **TrollStore** cài vĩnh viễn, không cần ký.

## Nếu có Mac (nhanh hơn, debug được)

```bash
brew install xcodegen
xcodegen generate
open VillageOfLewd.xcodeproj     # chọn Team, cắm máy, Run
```

## Giới hạn đã biết

- **Khung hình 16:9**: game là 1110×624. iPhone 19.5:9 sẽ có viền đen hai bên. Muốn lấp đầy thì phải sửa `data/System.json` (`advanced.screenWidth/Height`) và layout của 61 plugin đi kèm — rủi ro vỡ UI, không khuyến khích.
- **Điều khiển**: MZ tự bật TouchUI khi UA là iPhone (D-pad ảo, 2 ngón = menu). Vài plugin gắn với bàn phím (`MessageSkip`, `ITB_DisableKeyInputs`) có thể không có nút tương ứng.
- **RAM**: 1 GB ảnh. iPhone 12+ ổn; máy 2–3 GB RAM dễ bị iOS kill ở map lớn.
- **Save** nằm trong IndexedDB của app. Xoá app = mất save. Ký đè thì còn.
- Không thể đưa lên App Store (web wrapper + nội dung 18+). Chỉ sideload cá nhân.

## Troubleshooting

| Hiện tượng | Nguyên nhân / cách xử lý |
|---|---|
| Màn hình đen, có vòng xoay mãi | Mở Safari → Develop → iPhone để xem console (app bật `isInspectable`). Thường do asset chưa nhúng — kiểm tra `Payload/*.app/web/data/System.json` có trong IPA. |
| Báo "Thiếu thư mục web/" | Chưa chạy `prepare-assets.ps1` hoặc chưa chạy `build-ipa.ps1` sau khi build shell. |
| Không có tiếng | Chạm vào màn hình title một lần (iOS khoá AudioContext cho tới cú chạm đầu). |
| Cài IPA lỗi "Unable to install" | IPA chưa ký → phải qua Sideloadly, không cài bằng AirDrop/Finder. |
| App hết hạn sau 7 ngày | Bình thường với Apple ID free. Ký lại bằng Sideloadly, save vẫn còn. |
