import os
from pathlib import Path
from PIL import Image, ImageDraw
import plistlib
import struct
import zipfile

ROOT = Path(__file__).resolve().parent.parent
EXE_PATH = Path(os.environ.get("PSP_EXE", str(ROOT / "builds" / "ios-arm64" / "NFSMostWanted510")))
EBOOT_PATH = Path(os.environ.get("PSP_EBOOT", str(ROOT / "ULUS10036_EBOOT.BIN")))
ISO_PATH = Path(os.environ.get("PSP_ISO", str(ROOT / "Need for Speed - Most Wanted - 5-1-0 (USA).iso")))
ICON_BASE_PATH = ROOT / "ios" / "Resources" / "AppIconBase.png"
ICON0_PATH = ROOT / "games" / "nfsmw510" / "disc" / "PSP_GAME" / "ICON0.PNG"
OUT_IPA = Path(os.environ.get("PSP_OUT_IPA", str(ROOT / "builds" / "NFSMostWanted510-iOS-v1.0-Metal.ipa")))


def verify_macho_arm64(path: Path) -> None:
    data = path.read_bytes()[:16]
    magic, cpu, subtype, filetype = struct.unpack("<IIII", data)
    if magic != 0xFEEDFACF or cpu != 0x0100000C or filetype != 2:
        raise SystemExit(
            f"Invalid ARM64 Mach-O executable {path}: "
            f"magic=0x{magic:X} cpu=0x{cpu:X} type={filetype}"
        )


def make_square_icon(size: int) -> bytes:
    if ICON_BASE_PATH.is_file():
        out = Image.open(ICON_BASE_PATH).convert("RGB").resize((size, size), Image.Resampling.LANCZOS)
    elif ICON0_PATH.is_file():
        src = Image.open(ICON0_PATH).convert("RGBA")
        # PSP ICON0 is 144x80: center-crop or letterbox cleanly onto a deep charcoal canvas.
        canvas = Image.new("RGBA", (size, size), (14, 16, 22, 255))
        scale = min(size / src.width, size / src.height)
        nw, nh = max(1, int(src.width * scale)), max(1, int(src.height * scale))
        resized = src.resize((nw, nh), Image.Resampling.LANCZOS)
        canvas.paste(resized, ((size - nw) // 2, (size - nh) // 2), resized)
        out = canvas.convert("RGB")
    else:
        out = Image.new("RGB", (size, size), (18, 22, 30))
        draw = ImageDraw.Draw(out)
        draw.rectangle([size // 8, size // 8, size * 7 // 8, size * 7 // 8], outline=(240, 180, 40), width=max(2, size // 24))
    import io
    buf = io.BytesIO()
    out.save(buf, format="PNG")
    return buf.getvalue()


def build_info_plist() -> bytes:
    info = {
        "CFBundleDisplayName": "NFS MW 5-1-0",
        "CFBundleExecutable": "NFSMostWanted510",
        "CFBundleIdentifier": "com.pspracingnative.nfsmw510",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "NFSMostWanted510",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.2",
        "CFBundleVersion": "3",
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
        "LSRequiresIPhoneOS": True,
        "MinimumOSVersion": "17.0",
        "UIDeviceFamily": [1, 2],
        "UIRequiredDeviceCapabilities": ["arm64", "metal"],
        "UIRequiresFullScreen": True,
        "UIStatusBarHidden": True,
        "UIViewControllerBasedStatusBarAppearance": True,
        "UILaunchScreen": {},
        "UIApplicationSceneManifest": {
            "UIApplicationSupportsMultipleScenes": False,
            "UISceneConfigurations": {
                "UIWindowSceneSessionRoleApplication": [
                    {
                        "UIClassName": "UIWindowScene",
                        "UISceneConfigurationName": "Game Scene",
                        "UISceneDelegateClassName": "SceneDelegate",
                    }
                ]
            },
        },
        "UISupportedInterfaceOrientations": [
            "UIInterfaceOrientationLandscapeLeft",
            "UIInterfaceOrientationLandscapeRight",
        ],
        "UISupportedInterfaceOrientations~ipad": [
            "UIInterfaceOrientationLandscapeLeft",
            "UIInterfaceOrientationLandscapeRight",
        ],
        "GCSupportedGameControllers": [{"ProfileName": "ExtendedGamepad"}],
        "CFBundleIcons": {
            "CFBundlePrimaryIcon": {
                "CFBundleIconFiles": ["AppIcon60x60"],
                "UIPrerenderedIcon": True,
            }
        },
        "CFBundleIcons~ipad": {
            "CFBundlePrimaryIcon": {
                "CFBundleIconFiles": ["AppIcon76x76", "AppIcon83.5x83.5"],
                "UIPrerenderedIcon": True,
            }
        },
    }
    return plistlib.dumps(info, fmt=plistlib.FMT_BINARY)


def write_exec(zf: zipfile.ZipFile, arcname: str, data: bytes) -> None:
    zi = zipfile.ZipInfo(arcname)
    zi.external_attr = 0o100755 << 16
    zf.writestr(zi, data)


def main() -> None:
    assert EXE_PATH.is_file(), f"Missing executable: {EXE_PATH}"
    assert EBOOT_PATH.is_file(), f"Missing EBOOT: {EBOOT_PATH}"
    assert ISO_PATH.is_file(), f"Missing ISO: {ISO_PATH}"
    verify_macho_arm64(EXE_PATH)

    app_prefix = "Payload/NFSMostWanted510.app"
    tmp_ipa = OUT_IPA.with_suffix(".ipa.tmp")
    if tmp_ipa.exists():
        tmp_ipa.unlink()

    print(f"Packaging {OUT_IPA} ...")
    with zipfile.ZipFile(tmp_ipa, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=1, allowZip64=True) as zf:
        write_exec(zf, f"{app_prefix}/NFSMostWanted510", EXE_PATH.read_bytes())
        zf.writestr(f"{app_prefix}/Info.plist", build_info_plist())
        zf.writestr(f"{app_prefix}/AppIcon60x60@2x.png", make_square_icon(120))
        zf.writestr(f"{app_prefix}/AppIcon60x60@3x.png", make_square_icon(180))
        zf.writestr(f"{app_prefix}/AppIcon76x76@2x~ipad.png", make_square_icon(152))
        zf.writestr(f"{app_prefix}/AppIcon83.5x83.5@2x~ipad.png", make_square_icon(167))
        zf.write(EBOOT_PATH, f"{app_prefix}/game/EBOOT.BIN")
        zf.write(ISO_PATH, f"{app_prefix}/game/nfsmw510.iso")

    if OUT_IPA.exists():
        OUT_IPA.unlink()
    tmp_ipa.rename(OUT_IPA)

    with zipfile.ZipFile(OUT_IPA, "r") as zf:
        bad = zf.testzip()
        if bad is not None:
            raise SystemExit(f"ZIP integrity failed on {bad}")
        names = zf.namelist()
    print(f"SUCCESS: {OUT_IPA} ({OUT_IPA.stat().st_size / (1024 ** 2):.1f} MiB), entries={len(names)}")
    for n in names:
        print(" -", n)


if __name__ == "__main__":
    main()
