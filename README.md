# iPad 4 iOS 10.3.3 Fix Youtube

Kho lưu trữ Cydia/APT mã nguồn mở dành cho các thiết bị jailbreak iOS 9–10 (`armv7` 32-bit & `arm64` 64-bit).

- **URL thêm vào Cydia / Zebra:** `https://luongvu92.github.io/cydia/`
- **Trang web repo:** https://luongvu92.github.io/cydia/

## Danh sách tweak & bản vá

### YouTube Legacy All-in-One Fix (`com.luongvu92.ytvoicefix` v1.0.9)
Vá tìm kiếm giọng nói, cứu video lỗi, tự chuyển bài khi hết/tắt màn, thêm nút nhạc Màn hình khóa & vuốt từ trên xuống cho YouTube v2.0.0.

- Hỗ trợ đầy đủ khung điều khiển nhạc trên Màn hình khóa (tắt màn bấm Home 1 lần) & tai nghe: hiển thị tên bài/kênh/ảnh thu nhỏ/tiến độ qua MPNowPlayingInfoCenter và bấm chuyển bài (>>), lùi bài (<< theo lịch sử nghe), Phát/Tạm dừng, Tua qua MPRemoteCommandCenter.
- Thêm thẻ điều khiển nhạc YouTube ngay khi vuốt từ trên xuống (Trung tâm thông báo) qua YTSpringBoardMedia, tự né vùng liệt cảm ứng TouchDeadZone ở mọi hướng xoay và bấm mở nhanh YouTube.
- Tự động chuyển sang bài tiếp theo khi hết video đơn (Tìm kiếm / Trang chủ / Đề xuất) kể cả khi tắt màn hình/chạy nền hoặc danh sách phát lỗi, giữ nguyên Fullscreen và tự bỏ qua video hỏng.
- Sửa tìm kiếm giọng nói Google Speech v2 (khởi động mic tức thì, phát lại tiếng 'tích' speak_now khi bấm micro, không mất âm đầu, cắt cuối câu tự nhiên, hỗ trợ tiếng Việt & ngôn ngữ máy).
- Cứu các video báo 'Video đã bị xóa' / 'Không có luồng phát' bằng visitorData động + đa client (ANDROID/ANDROID_VR/IOS) + bộ ghép AdaptiveHLS cục bộ + hỗ trợ phiên đăng nhập YouTube + giảm spam rate-limit và hiển thị đúng lý do khi YouTube yêu cầu xác minh robot.
- Lọc item lỗi/đã xóa trên bảng tin, giữ nút phân trang, gỡ mục 'Trực tiếp' bị lỗi, vá crash openURL:nil.
- Thêm nút điều khiển Fullscreen hiện đại: -10s / Phát-Tạm dừng / +10s, chỉnh tốc độ 0.75x–2x, và nút Khóa màn hình chống chạm nhầm.
- Tự động thêm NSMicrophoneUsageDescription vào Info.plist và bộ chuỗi thoại tiếng Việt khi cài đặt.

- **Tương thích:** iOS 9.0 – 10.3.x (armv7 & arm64), YouTube v2.0.0 + TubeReplacer.

### YouTube Legacy Tiếng Việt (`com.luongvu92.youtubevi` v1.0.0)
Việt hóa hơn 420 chuỗi giao diện cho YouTube v2.0.0 và tweak TubeReplacer.

- Dịch toàn bộ giao diện YouTube v2.0.0 sang tiếng Việt chuẩn (bảng tin, tìm kiếm, phát video, cài đặt, thông báo lỗi).
- Cài đặt bộ ngôn ngữ tiếng Việt cho TubeReplacer và giao diện TubeReplacerPrefs trong Cài đặt.
- Tự động sao lưu file gốc (.ytvi_bak) và khôi phục sạch sẽ nếu gỡ cài đặt.

- **Tương thích:** iOS 8.0 – 10.3.x, YouTube v2.0.0 & TubeReplacer.

### YouTube Karaoke Bolero Preset (`com.luongvu92.ytkaraoke` v1.0.0)
Cấu hình sẵn các danh mục Karaoke Bolero đa kênh (Song ca, Tone Nữ, Tone Nam, Remix, Guitar, Nhạc Trẻ) cho YouTube Legacy.

- Thiết lập sẵn 7 playlist Karaoke chất lượng cao làm danh mục chính trong menu YouTube.
- Đổi nhãn menu sang 'Karaoke Bolero' & thanh tìm kiếm thành 'Tìm bài hát Karaoke...'.
- Tự động sao lưu cấu hình TubeReplacer cũ và khôi phục lại nếu gỡ gói này.

- **Tương thích:** iOS 8.0 – 10.3.x, cần cài sẵn YouTube v2.0.0 + TubeReplacer.

### BottomSwipeHome (`com.luongvu92.bottomswipehome` v1.0.5)
Vuốt từ cạnh dưới lên để mở khóa màn hình khóa và thoát ứng dụng về Home trên iOS 10.

- Vuốt từ mép dưới lên (toàn bộ 100% cạnh dưới) ở Màn hình khóa để mở khóa trực tiếp khi máy không đặt mật khẩu (hoặc mở bàn phím mật khẩu sau khi nhấc tay nếu có đặt mật khẩu, không gây vô hiệu hóa máy).
- Sửa lỗi iOS 10.3.3 trên máy không mật khẩu khiến unlockWithRequest kẹt ở Màn hình khóa bằng cách gọi trực tiếp unlockUIFromSource với SBUIUnlockOptionsTurnOnScreenFirstKey=@NO khi màn hình đang bật.
- Giữ cử chỉ cạnh dưới luôn hoạt động trên Màn hình khóa qua SBSystemGestureManager & SBDashBoardViewController và cách ly chạm (cancelsTouchesInView).
- Trong ứng dụng / đa nhiệm: vuốt từ mép dưới lên để thoát về Home ngay lập tức, tắt grabber và xử lý mọi ứng dụng kể cả toàn màn hình.
- Tắt hoàn toàn cử chỉ mở Trung tâm kiểm soát (Control Center) để tránh xung đột với thao tác vuốt về Home.

- **Tương thích:** iOS 10.0 – 10.3.x (armv7 & arm64).

### TouchDeadZone (`com.luongvu92.touchdeadzone` v1.0.0)
Chặn cảm ứng ma / liệt tại các vùng vỡ kính ở tầng IOHIDEvent backboardd.

- Lọc trực tiếp sự kiện IOHIDEvent chạm đa điểm trong backboardd theo các vùng tọa độ trong /var/mobile/Library/Preferences/com.local.touchdeadzone.plist.
- Mặc định khi cài mới đặt Enabled = false để an toàn tuyệt đối trên máy bình thường; không ghi đè cấu hình có sẵn khi nâng cấp.
- Hỗ trợ file tắt khẩn cấp /var/mobile/touchdeadzone_disable và log kiểm tra tọa độ /tmp/tdz_debug.log.

- **Tương thích:** iOS 8.0 – 10.3.x (armv7 & arm64). Sau khi cài/sửa plist cần respring hoặc khởi động lại backboardd.

