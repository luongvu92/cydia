import ast
import asyncio
import bz2
import gzip
import hashlib
import html
import os
import plistlib
import posixpath
import shutil
import struct
import subprocess
import threading
import urllib.request
import zlib
import paramiko
from pymobiledevice3.usbmux import list_devices

REPO_DIR = os.path.dirname(os.path.abspath(__file__))
ROOT_DIR = os.path.dirname(REPO_DIR)
SCRATCH = r"C:\Users\Brad\.gemini\antigravity\brain\56c078bc-1c7b-41fd-8621-f314ca368467\scratch"
TC = os.path.join(SCRATCH, "toolchain", "toolchain", "windows", "iphone", "bin")
SDK = os.path.join(SCRATCH, "sdks", "iPhoneOS10.3.sdk")
IPAD_REFS = os.path.join(SCRATCH, "ipad_refs")
SUBSTRATE_FAT = os.path.join(IPAD_REFS, "CydiaSubstrate")

CLANG = os.path.join(TC, "clang.exe")
LIPO = os.path.join(TC, "lipo.exe")

REPO_URL = "https://luongvu92.github.io/cydia"
REPO_NAME = "iPad 4 iOS 10.3.3 Fix Youtube"
MAINTAINER = "luongvu92 <luongvu92@users.noreply.github.com>"

VI_SPEECH = {
    "Speak now": "Đọc tên bài hát...",
    "Speak Again": "Nói lại",
    "Stop": "Tìm ngay",
    "Cancel": "Hủy",
    "Canceled": "Đã hủy",
    "Finished": "Đã xong",
    "Working": "Đang nhận dạng...",
    "Didn't get that.": "Không nghe rõ.",
    "GIP_SPEECH_RECOGNITION_NOT_AVAILABLE_NETWORK": "Không thể nhận dạng giọng nói.\nKiểm tra mạng hoặc thử lại.",
    "Recording error.\nTry again or restart the app.": "Lỗi thu âm.\nVui lòng thử lại.",
    "GIP_SPEECH_RECOGNITION_NOT_AVAILABLE": "Không thể nhận dạng giọng nói.\nVui lòng khởi động lại ứng dụng.",
    "Didn't go through.": "Không thể kết nối nhận dạng giọng nói.",
    "OK": "OK",
    "Microphone not found": "Không tìm thấy micro",
}

TDZ_SAMPLE_PLIST = {
    "Enabled": False,
    "DebugLog": False,
    "ScreenWidth": 768.0,
    "ScreenHeight": 1024.0,
    "Zones": [
        {"x1": 0.0, "y1": 805.0, "x2": 290.0, "y2": 1024.0},
    ],
}

PACKAGES_META = [
    {
        "id": "com.luongvu92.ytvoicefix",
        "name": "YouTube Legacy All-in-One Fix",
        "version": "1.0.13",
        "section": "Tweaks",
        "depends": "mobilesubstrate, firmware (>= 9.0)",
        "short_desc": "Vá tìm kiếm giọng nói, cứu video lỗi, giữ tiếng khi khóa/fullscreen, thêm nút phát inline & Màn hình khóa/Trung tâm thông báo an toàn ngoài vùng liệt.",
        "highlights": [
            "Ẩn mục KÊNH ĐĂNG KÝ trong menu bên trái khi bật cấu hình Karaoke (lọc bỏ kênh đăng ký khỏi danh sách và giữ nguyên mục TÀI KHOẢN), đưa danh mục KARAOKE & NHẠC VIỆT lên ngay dưới TÀI KHOẢN để không bị trôi xuống dưới.",
            "Sửa triệt để Màn hình khóa (bấm Home 1 lần): bỏ thẻ thông báo đè lên trình phát gốc và tự động dời cụm điều khiển + ảnh bìa Màn hình khóa ra hoàn toàn ngoài vùng liệt cảm ứng TouchDeadZone ở mọi hướng xoay; vẫn giữ nguyên thẻ điều khiển nhạc YTSpringBoardMedia (-10s/tua/+10s, Phát-Tạm dừng, Bài trước/Sau, Mở YT, âm lượng) khi vuốt từ Trung tâm thông báo xuống.",
            "Sửa triệt để lỗi văng app & không phát được video khi đăng nhập Google (vá setAuthentication: trên YTStream/MLRemoteStream, tự khởi động TRPOTokenSolver giải mã tham số n/cipher + kèm cookie phiên), đồng thời giữ nguyên giao diện & danh mục Karaoke khi đã đăng nhập.",
            "Thêm bộ nút Bài trước (|<<) / Phát-Tạm dừng / Bài tiếp (>>|) ngay trong trình phát YouTube thường (chưa phóng toàn màn hình) khi mới mở video, tự né vùng liệt cảm ứng.",
            "Sửa mất tiếng khi chuyển Fullscreen rồi tắt màn hình / khóa máy, giữ audio tiếp tục phát liên tục khi kéo thanh tua (scrubber) cả trong app lẫn trên Màn hình khóa, và giữ trạng thái MPNowPlayingInfoCenter chính xác.",
            "Tự động chuyển sang bài tiếp theo khi hết video đơn (Tìm kiếm / Trang chủ / Đề xuất) kể cả khi tắt màn hình/chạy nền hoặc danh sách phát lỗi, giữ nguyên Fullscreen và tự bỏ qua video hỏng.",
            "Sửa tìm kiếm giọng nói Google Speech v2 (khởi động mic tức thì, phát lại tiếng 'tích' speak_now khi bấm micro, không mất âm đầu, cắt cuối câu tự nhiên, hỗ trợ tiếng Việt & ngôn ngữ máy).",
            "Cứu các video báo 'Video đã bị xóa' / 'Không có luồng phát' bằng visitorData động + đa client + bộ ghép AdaptiveHLS cục bộ + hỗ trợ phiên đăng nhập YouTube + hiển thị rõ lý do khi YouTube yêu cầu xác minh không phải robot.",
            "Lọc item lỗi/đã xóa trên bảng tin, giữ nút phân trang, gỡ mục 'Trực tiếp' bị lỗi, vá crash openURL:nil.",
            "Thêm nút điều khiển Fullscreen hiện đại: -10s / Phát-Tạm dừng / +10s, chỉnh tốc độ 0.75x–2x, và nút Khóa màn hình chống chạm nhầm.",
            "Tự động thêm NSMicrophoneUsageDescription vào Info.plist và bộ chuỗi thoại tiếng Việt khi cài đặt.",
        ],
        "compat": "iOS 9.0 – 10.3.x (armv7 & arm64), YouTube v2.0.0 + TubeReplacer.",
    },
    {
        "id": "com.luongvu92.youtubevi",
        "name": "YouTube Legacy Tiếng Việt",
        "version": "1.0.0",
        "section": "Localization",
        "depends": "firmware (>= 8.0)",
        "short_desc": "Việt hóa hơn 420 chuỗi giao diện cho YouTube v2.0.0 và tweak TubeReplacer.",
        "highlights": [
            "Dịch toàn bộ giao diện YouTube v2.0.0 sang tiếng Việt chuẩn (bảng tin, tìm kiếm, phát video, cài đặt, thông báo lỗi).",
            "Cài đặt bộ ngôn ngữ tiếng Việt cho TubeReplacer và giao diện TubeReplacerPrefs trong Cài đặt.",
            "Tự động sao lưu file gốc (.ytvi_bak) và khôi phục sạch sẽ nếu gỡ cài đặt.",
        ],
        "compat": "iOS 8.0 – 10.3.x, YouTube v2.0.0 & TubeReplacer.",
    },
    {
        "id": "com.luongvu92.ytkaraoke",
        "name": "YouTube Karaoke Bolero Preset",
        "version": "1.0.0",
        "section": "Tweaks",
        "depends": "firmware (>= 8.0), dev.preloading.tubereplacer",
        "short_desc": "Cấu hình sẵn các danh mục Karaoke Bolero đa kênh (Song ca, Tone Nữ, Tone Nam, Remix, Guitar, Nhạc Trẻ) cho YouTube Legacy.",
        "highlights": [
            "Thiết lập sẵn 7 playlist Karaoke chất lượng cao làm danh mục chính trong menu YouTube.",
            "Đổi nhãn menu sang 'Karaoke Bolero' & thanh tìm kiếm thành 'Tìm bài hát Karaoke...'.",
            "Tự động sao lưu cấu hình TubeReplacer cũ và khôi phục lại nếu gỡ gói này.",
        ],
        "compat": "iOS 8.0 – 10.3.x, cần cài sẵn YouTube v2.0.0 + TubeReplacer.",
    },
    {
        "id": "com.luongvu92.bottomswipehome",
        "name": "BottomSwipeHome",
        "version": "1.0.8",
        "section": "Tweaks",
        "depends": "mobilesubstrate, firmware (>= 10.0), firmware (<< 11.0)",
        "short_desc": "Chỉ vuốt dọc từ cạnh dưới hướng hiện tại lên để mở khóa màn hình khóa và thoát ứng dụng về Home trên iOS 10.",
        "highlights": [
            "Mở rộng vùng bắt đầu và độ nhạy góc vuốt tự nhiên (kể cả khi vuốt nhanh từ mép dưới hoặc hơi chéo ngón tay cái) để không bị rớt thao tác thoát app, đồng thời vẫn chặn hoàn toàn vuốt từ mép trái/phải/trên hoặc vuốt ngang.",
            "Quy đổi chuẩn xác hệ tọa độ theo hướng màn hình (Portrait / Landscape) và chỉ nhận cử chỉ vuốt dọc hướng lên từ cạnh dưới; giữ nguyên cử chỉ hệ thống khi cần.",
            "Ở Màn hình khóa không đặt mật khẩu: vuốt dọc từ mép dưới lên để mở khóa trực tiếp (hoặc mở bàn phím mật khẩu sau khi nhấc tay nếu có mật khẩu, không gây vô hiệu hóa máy).",
            "Trong ứng dụng / đa nhiệm: vuốt dọc từ mép dưới lên để thoát về Home ngay lập tức, tắt grabber và xử lý mọi ứng dụng kể cả toàn màn hình.",
            "Tắt hoàn toàn cử chỉ mở Trung tâm kiểm soát (Control Center) để tránh xung đột với thao tác vuốt về Home.",
        ],
        "compat": "iOS 10.0 – 10.3.x (armv7 & arm64).",
    },
    {
        "id": "com.luongvu92.touchdeadzone",
        "name": "TouchDeadZone",
        "version": "1.0.0",
        "section": "System",
        "depends": "mobilesubstrate, firmware (>= 8.0)",
        "short_desc": "Chặn cảm ứng ma / liệt tại các vùng vỡ kính ở tầng IOHIDEvent backboardd.",
        "highlights": [
            "Lọc trực tiếp sự kiện IOHIDEvent chạm đa điểm trong backboardd theo các vùng tọa độ trong /var/mobile/Library/Preferences/com.local.touchdeadzone.plist.",
            "Mặc định khi cài mới đặt Enabled = false để an toàn tuyệt đối trên máy bình thường; không ghi đè cấu hình có sẵn khi nâng cấp.",
            "Hỗ trợ file tắt khẩn cấp /var/mobile/touchdeadzone_disable và log kiểm tra tọa độ /tmp/tdz_debug.log.",
        ],
        "compat": "iOS 8.0 – 10.3.x (armv7 & arm64). Sau khi cài/sửa plist cần respring hoặc khởi động lại backboardd.",
    },
]


def write_png(path, width, height, rgba_rows):
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    raw = b"".join(b"\x00" + row for row in rgba_rows)
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)


def make_cydia_icon(path):
    w = h = 120
    rows = []
    for y in range(h):
        row = bytearray()
        for x in range(w):
            # Rounded square gradient (#FF2D55 -> #D91E36) with crisp white play/wrench emblem
            dx = max(0.0, abs(x - 59.5) - 36.0)
            dy = max(0.0, abs(y - 59.5) - 36.0)
            dist = (dx * dx + dy * dy) ** 0.5
            if dist > 23.0:
                row.extend((0, 0, 0, 0))
                continue
            t = (x + y) / (2.0 * 119.0)
            r = int(245 - 35 * t)
            g = int(42 - 12 * t)
            b = int(78 - 22 * t)
            a = 255 if dist <= 21.5 else int(255 * max(0.0, 1.0 - (dist - 21.5) / 1.5))

            # Center white play triangle (pointing right)
            in_tri = (39 <= x <= 84) and abs(y - 60) <= (84 - x) * 0.62
            if in_tri:
                r, g, b = 255, 255, 255
            row.extend((r, g, b, a))
        rows.append(bytes(row))
    write_png(path, w, h, rows)


def extract_vi_strings():
    src = os.path.join(ROOT_DIR, "tools", "apply_vi_youtube.py")
    text = open(src, encoding="utf-8").read()
    tree = ast.parse(text)
    for node in tree.body:
        if isinstance(node, ast.Assign) and len(node.targets) == 1:
            t = node.targets[0]
            if isinstance(t, ast.Name) and t.id == "VI_STRINGS":
                return ast.literal_eval(node.value)
    raise RuntimeError("Could not extract VI_STRINGS from apply_vi_youtube.py")


def fetch_tubereplacer_locales(ssh, out_dir):
    os.makedirs(out_dir, exist_ok=True)
    base_raw = "https://raw.githubusercontent.com/Preloading/TubeReplacer/main"
    targets = {
        "tr_vn.strings": (base_raw + "/layout/Library/Application%20Support/TubeReplacer/locale/vn.strings", "/Library/Application Support/TubeReplacer/locale/vn.strings"),
        "Root.strings": (base_raw + "/preferences/Resources/vn.lproj/Root.strings", "/Library/PreferenceBundles/TubeReplacerPrefs.bundle/vi.lproj/Root.strings"),
        "QualitySelector.strings": (base_raw + "/preferences/Resources/vn.lproj/QualitySelector.strings", "/Library/PreferenceBundles/TubeReplacerPrefs.bundle/vi.lproj/QualitySelector.strings"),
    }
    sftp = None
    for fname, (url, dev_path) in targets.items():
        dst = os.path.join(out_dir, fname)
        try:
            data = urllib.request.urlopen(url, timeout=10).read()
            if len(data) > 20:
                open(dst, "wb").write(data)
                print("Fetched", fname, "from GitHub", len(data), "bytes")
                continue
        except Exception as e:
            print("GitHub fetch fallback to iPad for", fname, ":", e)
        if sftp is None:
            sftp = ssh.open_sftp()
        with sftp.open(dev_path, "rb") as f:
            data = f.read()
        open(dst, "wb").write(data)
        print("Pulled", fname, "from iPad", len(data), "bytes")
    if sftp:
        sftp.close()


def compile_universal_binary(ssh, name, src_path, frameworks, is_dylib=True):
    objs = {}
    for arch, target in [("armv7", "armv7-apple-ios9.0"), ("arm64", "arm64-apple-ios9.0")]:
        obj = os.path.join(SCRATCH, f"deb_{name}_{arch}.o")
        cmd = [
            CLANG, "-target", target, "-isysroot", SDK, "-arch", arch,
            "-fobjc-arc", "-fno-objc-exceptions", "-fno-exceptions", "-O2", "-Wall", "-Wno-incomplete-implementation",
            "-I", IPAD_REFS, "-c", src_path, "-o", obj,
        ]
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError(f"Compile failed {name} [{arch}]: {r.stderr}")
        if r.stderr.strip():
            print(f"[{name} {arch} warn]\n{r.stderr.strip()}")
        objs[arch] = obj

    sftp = ssh.open_sftp()
    for arch, obj in objs.items():
        sftp.put(obj, f"/var/mobile/ld64_tmp/{name}_{arch}.o")
    sftp.close()

    fw_flags = " ".join(f"-framework {fw}" for fw in frameworks)
    sub_flag = "CydiaSubstrate" if is_dylib else ""
    dy_flags = f"-dylib -install_name /Library/MobileSubstrate/DynamicLibraries/{name}.dylib" if is_dylib else ""

    link_cmds = []
    for arch in ("armv7", "arm64"):
        ext = "dylib" if is_dylib else "bin"
        link_cmds.append(
            f"./ld64_cs {dy_flags} -arch {arch} -iphoneos_version_min 9.0 "
            f"-syslibroot /var/mobile/ld64_tmp/sdk {name}_{arch}.o {sub_flag} {fw_flags} "
            f"-lobjc -lSystem -o {name}_{arch}.{ext} 2>&1 && echo LINK_{arch.upper()}=OK"
        )
    full_cmd = "cd /var/mobile/ld64_tmp && " + " && ".join(link_cmds)
    _, out, err = ssh.exec_command(full_cmd)
    out_txt = out.read().decode(errors="replace")
    if "LINK_ARMV7=OK" not in out_txt or "LINK_ARM64=OK" not in out_txt:
        raise RuntimeError(f"Link failed for {name}:\n{out_txt}\n{err.read().decode(errors='replace')}")

    ext = "dylib" if is_dylib else "bin"
    sftp = ssh.open_sftp()
    local_slices = []
    for arch in ("armv7", "arm64"):
        lp = os.path.join(SCRATCH, f"deb_{name}_{arch}.{ext}")
        sftp.get(f"/var/mobile/ld64_tmp/{name}_{arch}.{ext}", lp)
        local_slices.append(lp)
    sftp.close()

    ssh.exec_command(f"rm -f /var/mobile/ld64_tmp/{name}_*")[1].channel.recv_exit_status()

    fat_local = os.path.join(SCRATCH, f"deb_{name}_fat.{ext}")
    r = subprocess.run([LIPO, "-create"] + local_slices + ["-output", fat_local], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"lipo failed {name}: {r.stderr}")
    info = subprocess.check_output([LIPO, "-info", fat_local], text=True).strip()
    print(f"Built universal {name}: {info} ({os.path.getsize(fat_local)} bytes)")
    return fat_local


def sftp_makedirs(sftp, remote_dir):
    parts = []
    d = remote_dir
    while d not in ("/", ""):
        parts.append(d)
        d = posixpath.dirname(d)
    for p in reversed(parts):
        try:
            sftp.stat(p)
        except IOError:
            sftp.mkdir(p)


def write_remote_text(sftp, path, content):
    content = content.replace("\r\n", "\n")
    sftp_makedirs(sftp, posixpath.dirname(path))
    with sftp.open(path, "wb") as f:
        f.write(content.encode("utf-8"))


def write_remote_bytes(sftp, path, data):
    sftp_makedirs(sftp, posixpath.dirname(path))
    with sftp.open(path, "wb") as f:
        f.write(data)


def upload_local_file(sftp, local_path, remote_path):
    sftp_makedirs(sftp, posixpath.dirname(remote_path))
    sftp.put(local_path, remote_path)


def sign_remote_files(ssh, exec_files, plist_files=()):
    cmds = [f"ldid -S '{p}'" for p in exec_files]
    if exec_files:
        cmds.append("chmod 0755 " + " ".join(f"'{p}'" for p in exec_files))
    if plist_files:
        cmds.append("chmod 0644 " + " ".join(f"'{p}'" for p in plist_files))
    full = " && ".join(cmds) + " && echo SIGN_OK=1"
    _, o, e = ssh.exec_command(full)
    out_s = o.read().decode(errors="replace")
    if "SIGN_OK=1" not in out_s:
        raise RuntimeError(f"Signing failed:\n{out_s}\n{e.read().decode(errors='replace')}")


def build_deb_on_ipad(ssh, pkg_id, version, control_fields, payload_setup_fn):
    stage = f"/tmp/cydia_stage/{pkg_id}"
    ssh.exec_command(f"rm -rf '{stage}' && mkdir -p '{stage}/DEBIAN'")[1].channel.recv_exit_status()

    sftp = ssh.open_sftp()
    payload_setup_fn(ssh, sftp, stage)
    sftp.close()

    # Compute exact Installed-Size in KiB (excluding DEBIAN)
    _, out_sz, _ = ssh.exec_command(f"find '{stage}' -path '{stage}/DEBIAN' -prune -o -type f -exec cat {{}} + 2>/dev/null | wc -c | awk '{{print int(($1+1023)/1024)}}'")
    sz_txt = out_sz.read().decode().strip()
    inst_kb = max(4, int(sz_txt)) if sz_txt.isdigit() and int(sz_txt) > 0 else 16

    ctrl_lines = [
        f"Package: {pkg_id}",
        f"Name: {control_fields['Name']}",
        f"Version: {version}",
        f"Architecture: iphoneos-arm",
        f"Section: {control_fields['Section']}",
        f"Priority: optional",
        f"Installed-Size: {inst_kb}",
        f"Maintainer: {MAINTAINER}",
        f"Author: {MAINTAINER}",
        f"Depends: {control_fields['Depends']}",
        f"Homepage: {REPO_URL}/",
        f"Depiction: {REPO_URL}/depictions/{pkg_id}/",
        f"Icon: {REPO_URL}/CydiaIcon.png",
        f"Description: {control_fields['Description']}",
    ]
    sftp = ssh.open_sftp()
    write_remote_text(sftp, f"{stage}/DEBIAN/control", "\n".join(ctrl_lines) + "\n")
    sftp.close()

    out_deb_remote = f"/tmp/cydia_stage/{pkg_id}_{version}_iphoneos-arm.deb"
    cmd = f"""
find '{stage}/DEBIAN' -type f -exec chmod 0755 {{}} \\;
chmod 0644 '{stage}/DEBIAN/control'
/usr/bin/dpkg-deb -Zgzip --root-owner-group -b '{stage}' '{out_deb_remote}' 2>&1
echo "DEB_RC=$?"
/usr/bin/dpkg-deb -I '{out_deb_remote}'
"""
    _, out, err = ssh.exec_command(cmd)
    out_txt = out.read().decode(errors="replace")
    print(f"=== Package {pkg_id} ===\n{out_txt}")
    if "DEB_RC=0" not in out_txt:
        raise RuntimeError(f"dpkg-deb failed for {pkg_id}: {err.read().decode(errors='replace')}")

    debs_dir = os.path.join(REPO_DIR, "debs")
    os.makedirs(debs_dir, exist_ok=True)
    local_deb = os.path.join(debs_dir, f"{pkg_id}_{version}_iphoneos-arm.deb")
    sftp = ssh.open_sftp()
    sftp.get(out_deb_remote, local_deb)
    sftp.close()

    # Keep exact dpkg control stanza for Packages index generation
    _, ctrl_out, _ = ssh.exec_command(f"/usr/bin/dpkg-deb -f '{out_deb_remote}'")
    ctrl_raw = ctrl_out.read().decode("utf-8").strip()
    return local_deb, ctrl_raw


def generate_html_and_repo_files(stanzas):
    # Clean old debs not in stanzas? We rebuilt clean in place.
    icon_path = os.path.join(REPO_DIR, "CydiaIcon.png")
    make_cydia_icon(icon_path)

    pkg_entries = []
    for meta, deb_path, ctrl_raw in stanzas:
        data = open(deb_path, "rb").read()
        rel_fn = "debs/" + os.path.basename(deb_path)
        extra = "\n".join([
            f"Filename: {rel_fn}",
            f"Size: {len(data)}",
            f"MD5sum: {hashlib.md5(data).hexdigest()}",
            f"SHA1: {hashlib.sha1(data).hexdigest()}",
            f"SHA256: {hashlib.sha256(data).hexdigest()}",
        ])
        pkg_entries.append(ctrl_raw + "\n" + extra)

    packages_text = ("\n\n".join(pkg_entries) + "\n").encode("utf-8")
    open(os.path.join(REPO_DIR, "Packages"), "wb").write(packages_text)
    with gzip.open(os.path.join(REPO_DIR, "Packages.gz"), "wb") as f:
        f.write(packages_text)
    open(os.path.join(REPO_DIR, "Packages.bz2"), "wb").write(bz2.compress(packages_text))

    release_txt = "\n".join([
        f"Origin: {REPO_NAME}",
        f"Label: {REPO_NAME}",
        "Suite: stable",
        "Version: 1.0",
        "Codename: ios",
        "Architectures: iphoneos-arm",
        "Components: main",
        "Description: Tweaks & YouTube Legacy fixes for iOS 9/10 (armv7 & arm64)",
        "Icon: file://CydiaIcon.png",
        "",
    ])
    open(os.path.join(REPO_DIR, "Release"), "wb").write(release_txt.encode("utf-8"))

    # Depictions
    for meta in PACKAGES_META:
        dep_dir = os.path.join(REPO_DIR, "depictions", meta["id"])
        os.makedirs(dep_dir, exist_ok=True)
        items_html = "".join(f"<li>{html.escape(x)}</li>" for x in meta["highlights"])
        deb_fn = f"{meta['id']}_{meta['version']}_iphoneos-arm.deb"
        dep_html = f"""<!DOCTYPE html>
<html lang="vi">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
<title>{html.escape(meta['name'])}</title>
<style>
  body{{font-family:-apple-system,BlinkMacSystemFont,"Helvetica Neue",sans-serif;background:#f2f2f7;color:#1c1c1e;margin:0;padding:14px;line-height:1.45;}}
  .card{{background:#fff;border-radius:12px;padding:14px 16px;margin-bottom:12px;box-shadow:0 1px 3px rgba(0,0,0,.06);}}
  h1{{font-size:20px;margin:0 0 4px;}}
  .meta{{font-size:13px;color:#6e6e73;}}
  h2{{font-size:14px;text-transform:uppercase;color:#6e6e73;margin:0 0 8px;}}
  ul{{margin:0;padding-left:18px;font-size:14px;}}
  li{{margin-bottom:6px;}}
  .btn{{display:inline-block;background:#ff2d55;color:#fff;text-decoration:none;font-weight:600;padding:9px 14px;border-radius:9px;font-size:14px;margin-top:6px;}}
</style>
</head>
<body>
  <div class="card">
    <h1>{html.escape(meta['name'])}</h1>
    <div class="meta">Phiên bản {html.escape(meta['version'])} • {html.escape(meta['id'])}</div>
    <p style="margin:10px 0 0;font-size:14px;">{html.escape(meta['short_desc'])}</p>
  </div>
  <div class="card">
    <h2>Tính năng nổi bật</h2>
    <ul>{items_html}</ul>
  </div>
  <div class="card">
    <h2>Tương thích &amp; Tải trực tiếp</h2>
    <p style="margin:0 0 8px;font-size:14px;">{html.escape(meta['compat'])}</p>
    <a class="btn" href="../../debs/{html.escape(deb_fn)}">Tải file .deb ({html.escape(deb_fn)})</a>
  </div>
</body>
</html>
"""
        open(os.path.join(dep_dir, "index.html"), "w", encoding="utf-8").write(dep_html)

    # Repo Home index.html
    cards_html = []
    for meta in PACKAGES_META:
        deb_fn = f"{meta['id']}_{meta['version']}_iphoneos-arm.deb"
        items_html = "".join(f"<li>{html.escape(x)}</li>" for x in meta["highlights"])
        cards_html.append(f"""
        <div class="pkg">
          <div class="pkg-head">
            <div>
              <h3>{html.escape(meta['name'])}</h3>
              <div class="pkg-id">{html.escape(meta['id'])} • v{html.escape(meta['version'])}</div>
            </div>
            <a class="deb-link" href="debs/{html.escape(deb_fn)}">.deb</a>
          </div>
          <p class="pkg-desc">{html.escape(meta['short_desc'])}</p>
          <ul>{items_html}</ul>
          <div class="compat">Tương thích: {html.escape(meta['compat'])}</div>
        </div>""")

    cydia_share = f"cydia://url/https://cydia.saurik.com/api/share#?source={REPO_URL}/"
    zebra_share = f"zbra://sources/add/{REPO_URL}/"
    sileo_share = f"sileo://source/{REPO_URL}/"
    idx_html = f"""<!DOCTYPE html>
<html lang="vi">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{html.escape(REPO_NAME)}</title>
<style>
  :root{{color-scheme:light dark;}}
  body{{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif;background:#f4f5f7;color:#111;margin:0;padding:24px 16px;}}
  .wrap{{max-width:780px;margin:0 auto;}}
  .hero{{background:#fff;border-radius:16px;padding:24px;box-shadow:0 4px 18px rgba(0,0,0,.06);margin-bottom:20px;text-align:center;}}
  .hero img{{width:64px;height:64px;border-radius:14px;}}
  h1{{margin:10px 0 6px;font-size:24px;}}
  .url{{display:inline-block;background:#eef0f4;padding:6px 12px;border-radius:8px;font-family:monospace;font-size:14px;margin:8px 0 14px;word-break:break-all;}}
  .btns{{display:flex;flex-wrap:wrap;justify-content:center;gap:10px;margin-top:8px;}}
  .btn{{text-decoration:none;color:#fff;font-weight:600;padding:10px 16px;border-radius:10px;font-size:14px;}}
  .btn-cydia{{background:#9b5b33;}}
  .btn-zebra{{background:#2f3136;}}
  .btn-sileo{{background:#2bb3b1;}}
  .pkg{{background:#fff;border-radius:14px;padding:18px 20px;margin-bottom:14px;box-shadow:0 2px 10px rgba(0,0,0,.05);}}
  .pkg-head{{display:flex;justify-content:space-between;align-items:flex-start;gap:12px;}}
  .pkg h3{{margin:0;font-size:18px;}}
  .pkg-id{{font-size:12px;color:#666;font-family:monospace;margin-top:2px;}}
  .deb-link{{background:#ff2d55;color:#fff;text-decoration:none;padding:5px 12px;border-radius:8px;font-size:13px;font-weight:600;white-space:nowrap;}}
  .pkg-desc{{margin:10px 0 8px;font-weight:500;}}
  .pkg ul{{margin:0 0 10px;padding-left:20px;font-size:14px;color:#333;}}
  .pkg li{{margin-bottom:4px;}}
  .compat{{font-size:12px;color:#666;border-top:1px solid #eee;padding-top:8px;}}
  @media (prefers-color-scheme: dark){{
    body{{background:#121316;color:#f2f2f7;}}
    .hero,.pkg{{background:#1c1d22;}}
    .url{{background:#2c2d35;color:#e5e5ea;}}
    .pkg ul{{color:#d1d1d6;}}
    .pkg-id,.compat{{color:#98989f;border-color:#2c2d35;}}
  }}
</style>
</head>
<body>
<div class="wrap">
  <div class="hero">
    <img src="CydiaIcon.png" alt="Icon">
    <h1>{html.escape(REPO_NAME)}</h1>
    <p style="margin:4px 0;">Kho tweak mã nguồn mở &amp; bản vá YouTube Legacy cho iOS 9–10 (armv7 &amp; arm64)</p>
    <div class="url">{html.escape(REPO_URL)}/</div>
    <div class="btns">
      <a class="btn btn-cydia" href="{html.escape(cydia_share)}">Thêm vào Cydia</a>
      <a class="btn btn-zebra" href="{html.escape(zebra_share)}">Thêm vào Zebra</a>
      <a class="btn btn-sileo" href="{html.escape(sileo_share)}">Thêm vào Sileo</a>
    </div>
  </div>
  {''.join(cards_html)}
</div>
</body>
</html>
"""
    open(os.path.join(REPO_DIR, "index.html"), "w", encoding="utf-8").write(idx_html)

    readme = f"""# {REPO_NAME}

Kho lưu trữ Cydia/APT mã nguồn mở dành cho các thiết bị jailbreak iOS 9–10 (`armv7` 32-bit & `arm64` 64-bit).

- **URL thêm vào Cydia / Zebra:** `{REPO_URL}/`
- **Trang web repo:** {REPO_URL}/

## Danh sách tweak & bản vá

"""
    for meta in PACKAGES_META:
        readme += f"### {meta['name']} (`{meta['id']}` v{meta['version']})\n"
        readme += f"{meta['short_desc']}\n\n"
        for h in meta["highlights"]:
            readme += f"- {h}\n"
        readme += f"\n- **Tương thích:** {meta['compat']}\n\n"

    open(os.path.join(REPO_DIR, "README.md"), "w", encoding="utf-8").write(readme)


async def _usb_connect():
    devs = [d for d in await list_devices() if d.connection_type == "USB"]
    if not devs:
        return None
    sock = await devs[0].connect(22)
    if hasattr(sock, "setblocking"):
        sock.setblocking(True)
    return sock


def sync_sources_from_tools():
    pairs = [
        ("ytvoicefix", os.path.join(ROOT_DIR, "tools", "yt_voice_fix", "YTVoiceFix.m"), os.path.join(ROOT_DIR, "tools", "yt_voice_fix", "YTVoiceFix.plist")),
        ("ytvoicefix", os.path.join(ROOT_DIR, "tools", "yt_voice_fix", "YTSpringBoardMedia.m"), os.path.join(ROOT_DIR, "tools", "yt_voice_fix", "YTSpringBoardMedia.plist")),
        ("bottomswipehome", os.path.join(ROOT_DIR, "tools", "bottom_swipe_home", "BottomSwipeHome.m"), os.path.join(ROOT_DIR, "tools", "bottom_swipe_home", "BottomSwipeHome.plist")),
        ("touchdeadzone", os.path.join(ROOT_DIR, "tools", "touch_dead_zone", "TouchDeadZone.m"), os.path.join(ROOT_DIR, "tools", "touch_dead_zone", "TouchDeadZone.plist")),
    ]
    for sub, m_src, p_src in pairs:
        dst_dir = os.path.join(REPO_DIR, "src", sub)
        os.makedirs(dst_dir, exist_ok=True)
        shutil.copy2(m_src, os.path.join(dst_dir, os.path.basename(m_src)))
        shutil.copy2(p_src, os.path.join(dst_dir, os.path.basename(p_src)))


def main():
    sync_sources_from_tools()
    ssh = paramiko.SSHClient()
    ssh.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    sock = asyncio.run(_usb_connect())
    if sock is not None:
        print("Connected SSH over USB usbmux")
        t = paramiko.Transport(sock)
        t.connect(username="root", password="alpine")
        ssh._transport = t
    else:
        wifi_host = os.environ.get("YTV_SSH_HOST", "").strip()
        if not wifi_host:
            raise RuntimeError("No USB iPad connected and YTV_SSH_HOST is not set!")
        print(f"Connected SSH over Wi-Fi {wifi_host}", flush=True)
        ssh.connect(wifi_host, port=22, username="root", password="alpine", timeout=15)
        ssh.get_transport().set_keepalive(1)

    stop_ka = threading.Event()
    def _ka_loop():
        while not stop_ka.is_set():
            try:
                t = ssh.get_transport()
                if t and t.is_active():
                    t.send_ignore()
                    _, ko, _ = ssh.exec_command("true", timeout=4)
                    ko.channel.recv_exit_status()
            except Exception:
                pass
            stop_ka.wait(0.7)
    ka_thread = threading.Thread(target=_ka_loop, daemon=True)
    ka_thread.start()

    ssh.exec_command("rm -rf /tmp/cydia_stage")[1].channel.recv_exit_status()

    vi_dict = extract_vi_strings()
    tr_locale_dir = os.path.join(SCRATCH, "tr_locale_cache")
    fetch_tubereplacer_locales(ssh, tr_locale_dir)

    # 1. Build universal binaries (fat armv7 + arm64)
    ytv_dylib = compile_universal_binary(
        ssh, "YTVoiceFix",
        os.path.join(REPO_DIR, "src", "ytvoicefix", "YTVoiceFix.m"),
        ["Foundation", "UIKit", "CoreGraphics", "AVFoundation", "CoreMedia", "MediaPlayer", "AudioToolbox", "CFNetwork"],
        is_dylib=True,
    )
    ytsb_dylib = compile_universal_binary(
        ssh, "YTSpringBoardMedia",
        os.path.join(REPO_DIR, "src", "ytvoicefix", "YTSpringBoardMedia.m"),
        ["Foundation", "UIKit", "CoreGraphics", "QuartzCore"],
        is_dylib=True,
    )
    bsh_dylib = compile_universal_binary(
        ssh, "BottomSwipeHome",
        os.path.join(REPO_DIR, "src", "bottomswipehome", "BottomSwipeHome.m"),
        ["Foundation", "UIKit", "CoreGraphics"],
        is_dylib=True,
    )
    tdz_dylib = compile_universal_binary(
        ssh, "TouchDeadZone",
        os.path.join(REPO_DIR, "src", "touchdeadzone", "TouchDeadZone.m"),
        ["Foundation", "CoreFoundation"],
        is_dylib=True,
    )
    ytvf_setup = compile_universal_binary(
        ssh, "ytvoicefix_setup",
        os.path.join(REPO_DIR, "src", "helpers", "ytvoicefix_setup.m"),
        ["Foundation"],
        is_dylib=False,
    )
    ytvi_setup = compile_universal_binary(
        ssh, "youtubevi_setup",
        os.path.join(REPO_DIR, "src", "helpers", "youtubevi_setup.m"),
        ["Foundation"],
        is_dylib=False,
    )
    ytk_setup = compile_universal_binary(
        ssh, "ytkaraoke_setup",
        os.path.join(REPO_DIR, "src", "helpers", "ytkaraoke_setup.m"),
        ["Foundation"],
        is_dylib=False,
    )

    stanzas = []

    # Package 1: com.luongvu92.ytvoicefix
    def setup_ytvf(s_ssh, sftp, st):
        upload_local_file(sftp, ytv_dylib, f"{st}/Library/MobileSubstrate/DynamicLibraries/YTVoiceFix.dylib")
        upload_local_file(sftp, os.path.join(REPO_DIR, "src", "ytvoicefix", "YTVoiceFix.plist"), f"{st}/Library/MobileSubstrate/DynamicLibraries/YTVoiceFix.plist")
        upload_local_file(sftp, ytsb_dylib, f"{st}/Library/MobileSubstrate/DynamicLibraries/YTSpringBoardMedia.dylib")
        upload_local_file(sftp, os.path.join(REPO_DIR, "src", "ytvoicefix", "YTSpringBoardMedia.plist"), f"{st}/Library/MobileSubstrate/DynamicLibraries/YTSpringBoardMedia.plist")
        upload_local_file(sftp, ytvf_setup, f"{st}/usr/libexec/ytvoicefix-setup")
        write_remote_bytes(sftp, f"{st}/Library/Application Support/YTVoiceFix/vi.lproj/GIPSpeech.strings", plistlib.dumps(VI_SPEECH, fmt=plistlib.FMT_BINARY))
        postinst = """#!/bin/bash
/usr/libexec/ytvoicefix-setup install || true
killall -9 YouTube 2>/dev/null || true
declare -a cydia
cydia=($CYDIA)
if [[ ${CYDIA+@} ]]; then
    eval "echo 'finish:restart' >&${cydia[0]}"
fi
exit 0
"""
        prerm = """#!/bin/bash
if [ "$1" = "remove" ] || [ "$1" = "purge" ]; then
    /usr/libexec/ytvoicefix-setup remove || true
    killall -9 YouTube 2>/dev/null || true
fi
exit 0
"""
        postrm = """#!/bin/bash
if [[ $1 == "remove" || $1 == "purge" ]]; then
    declare -a cydia
    cydia=($CYDIA)
    if [[ ${CYDIA+@} ]]; then
        eval "echo 'finish:restart' >&${cydia[0]}"
    fi
fi
exit 0
"""
        write_remote_text(sftp, f"{st}/DEBIAN/postinst", postinst)
        write_remote_text(sftp, f"{st}/DEBIAN/prerm", prerm)
        write_remote_text(sftp, f"{st}/DEBIAN/postrm", postrm)
        sign_remote_files(s_ssh, [
            f"{st}/Library/MobileSubstrate/DynamicLibraries/YTVoiceFix.dylib",
            f"{st}/Library/MobileSubstrate/DynamicLibraries/YTSpringBoardMedia.dylib",
            f"{st}/usr/libexec/ytvoicefix-setup",
        ], [
            f"{st}/Library/MobileSubstrate/DynamicLibraries/YTVoiceFix.plist",
            f"{st}/Library/MobileSubstrate/DynamicLibraries/YTSpringBoardMedia.plist",
        ])

    m1 = PACKAGES_META[0]
    deb1, c1 = build_deb_on_ipad(ssh, m1["id"], m1["version"], {
        "Name": m1["name"], "Section": m1["section"], "Depends": m1["depends"],
        "Description": m1["short_desc"] + "\n " + "\n ".join("- " + h for h in m1["highlights"]),
    }, setup_ytvf)
    stanzas.append((m1, deb1, c1))

    # Package 2: com.luongvu92.youtubevi
    def setup_ytvi(s_ssh, sftp, st):
        upload_local_file(sftp, ytvi_setup, f"{st}/usr/libexec/youtubevi-setup")
        base_sup = f"{st}/Library/Application Support/YouTubeVI"
        for fname, d in vi_dict.items():
            write_remote_bytes(sftp, f"{base_sup}/vi.lproj/{fname}", plistlib.dumps(d, fmt=plistlib.FMT_BINARY))
        for fn in ("tr_vn.strings", "Root.strings", "QualitySelector.strings"):
            upload_local_file(sftp, os.path.join(tr_locale_dir, fn), f"{base_sup}/{fn}")
        postinst = """#!/bin/sh
/usr/libexec/youtubevi-setup install || true
killall -9 YouTube cfprefsd 2>/dev/null || true
exit 0
"""
        prerm = """#!/bin/sh
if [ "$1" = "remove" ] || [ "$1" = "purge" ]; then
    /usr/libexec/youtubevi-setup remove || true
    killall -9 YouTube cfprefsd 2>/dev/null || true
fi
exit 0
"""
        write_remote_text(sftp, f"{st}/DEBIAN/postinst", postinst)
        write_remote_text(sftp, f"{st}/DEBIAN/prerm", prerm)
        sign_remote_files(s_ssh, [f"{st}/usr/libexec/youtubevi-setup"])

    m2 = PACKAGES_META[1]
    deb2, c2 = build_deb_on_ipad(ssh, m2["id"], m2["version"], {
        "Name": m2["name"], "Section": m2["section"], "Depends": m2["depends"],
        "Description": m2["short_desc"] + "\n " + "\n ".join("- " + h for h in m2["highlights"]),
    }, setup_ytvi)
    stanzas.append((m2, deb2, c2))

    # Package 3: com.luongvu92.ytkaraoke
    def setup_ytk(s_ssh, sftp, st):
        upload_local_file(sftp, ytk_setup, f"{st}/usr/libexec/ytkaraoke-setup")
        postinst = """#!/bin/sh
/usr/libexec/ytkaraoke-setup install || true
killall -9 YouTube cfprefsd 2>/dev/null || true
exit 0
"""
        prerm = """#!/bin/sh
if [ "$1" = "remove" ] || [ "$1" = "purge" ]; then
    /usr/libexec/ytkaraoke-setup remove || true
    killall -9 YouTube cfprefsd 2>/dev/null || true
fi
exit 0
"""
        write_remote_text(sftp, f"{st}/DEBIAN/postinst", postinst)
        write_remote_text(sftp, f"{st}/DEBIAN/prerm", prerm)
        sign_remote_files(s_ssh, [f"{st}/usr/libexec/ytkaraoke-setup"])

    m3 = PACKAGES_META[2]
    deb3, c3 = build_deb_on_ipad(ssh, m3["id"], m3["version"], {
        "Name": m3["name"], "Section": m3["section"], "Depends": m3["depends"],
        "Description": m3["short_desc"] + "\n " + "\n ".join("- " + h for h in m3["highlights"]),
    }, setup_ytk)
    stanzas.append((m3, deb3, c3))

    # Package 4: com.luongvu92.bottomswipehome
    def setup_bsh(s_ssh, sftp, st):
        upload_local_file(sftp, bsh_dylib, f"{st}/Library/MobileSubstrate/DynamicLibraries/BottomSwipeHome.dylib")
        upload_local_file(sftp, os.path.join(REPO_DIR, "src", "bottomswipehome", "BottomSwipeHome.plist"), f"{st}/Library/MobileSubstrate/DynamicLibraries/BottomSwipeHome.plist")
        extrainst = """#!/bin/bash
if [[ $1 == "install" || $1 == "upgrade" ]]; then
    declare -a cydia
    cydia=($CYDIA)
    if [[ ${CYDIA+@} ]]; then
        eval "echo 'finish:restart' >&${cydia[0]}"
    fi
fi
exit 0
"""
        postrm = """#!/bin/bash
if [[ $1 == "remove" || $1 == "purge" ]]; then
    declare -a cydia
    cydia=($CYDIA)
    if [[ ${CYDIA+@} ]]; then
        eval "echo 'finish:restart' >&${cydia[0]}"
    fi
fi
exit 0
"""
        write_remote_text(sftp, f"{st}/DEBIAN/extrainst_", extrainst)
        write_remote_text(sftp, f"{st}/DEBIAN/postrm", postrm)
        sign_remote_files(s_ssh, [f"{st}/Library/MobileSubstrate/DynamicLibraries/BottomSwipeHome.dylib"], [f"{st}/Library/MobileSubstrate/DynamicLibraries/BottomSwipeHome.plist"])

    m4 = PACKAGES_META[3]
    deb4, c4 = build_deb_on_ipad(ssh, m4["id"], m4["version"], {
        "Name": m4["name"], "Section": m4["section"], "Depends": m4["depends"],
        "Description": m4["short_desc"] + "\n " + "\n ".join("- " + h for h in m4["highlights"]),
    }, setup_bsh)
    stanzas.append((m4, deb4, c4))

    # Package 5: com.luongvu92.touchdeadzone
    def setup_tdz(s_ssh, sftp, st):
        upload_local_file(sftp, tdz_dylib, f"{st}/Library/MobileSubstrate/DynamicLibraries/TouchDeadZone.dylib")
        upload_local_file(sftp, os.path.join(REPO_DIR, "src", "touchdeadzone", "TouchDeadZone.plist"), f"{st}/Library/MobileSubstrate/DynamicLibraries/TouchDeadZone.plist")
        write_remote_bytes(sftp, f"{st}/Library/Application Support/TouchDeadZone/sample.plist", plistlib.dumps(TDZ_SAMPLE_PLIST, fmt=plistlib.FMT_XML))
        postinst = """#!/bin/bash
PREF="/var/mobile/Library/Preferences/com.local.touchdeadzone.plist"
if [ ! -f "$PREF" ]; then
    cp "/Library/Application Support/TouchDeadZone/sample.plist" "$PREF"
    chown mobile:mobile "$PREF"
    chmod 0644 "$PREF"
fi
declare -a cydia
cydia=($CYDIA)
if [[ ${CYDIA+@} ]]; then
    eval "echo 'finish:restart' >&${cydia[0]}"
fi
exit 0
"""
        postrm = """#!/bin/bash
if [[ $1 == "remove" || $1 == "purge" ]]; then
    declare -a cydia
    cydia=($CYDIA)
    if [[ ${CYDIA+@} ]]; then
        eval "echo 'finish:restart' >&${cydia[0]}"
    fi
fi
exit 0
"""
        write_remote_text(sftp, f"{st}/DEBIAN/postinst", postinst)
        write_remote_text(sftp, f"{st}/DEBIAN/postrm", postrm)
        sign_remote_files(s_ssh, [f"{st}/Library/MobileSubstrate/DynamicLibraries/TouchDeadZone.dylib"], [f"{st}/Library/MobileSubstrate/DynamicLibraries/TouchDeadZone.plist"])

    m5 = PACKAGES_META[4]
    deb5, c5 = build_deb_on_ipad(ssh, m5["id"], m5["version"], {
        "Name": m5["name"], "Section": m5["section"], "Depends": m5["depends"],
        "Description": m5["short_desc"] + "\n " + "\n ".join("- " + h for h in m5["highlights"]),
    }, setup_tdz)
    stanzas.append((m5, deb5, c5))

    stop_ka.set()
    ka_thread.join(timeout=2)
    ssh.exec_command("rm -rf /tmp/cydia_stage")[1].channel.recv_exit_status()
    ssh.close()

    generate_html_and_repo_files(stanzas)
    print("Generated full Cydia repo at:", REPO_DIR)


if __name__ == "__main__":
    main()
