import sys, plistlib, zipfile
lc = "--lc" in sys.argv
with zipfile.ZipFile(sys.argv[1]) as z:
    prefix = "Payload/OpenListDrive.app/"
    assert all(p == "Payload/" or p.startswith(prefix) for p in z.namelist())
    assert not any(x in p for x in ["PlugIns/", ".appex", "embedded.mobileprovision", "_CodeSignature"] for p in z.namelist())
    frameworks = {n[len(prefix):] for n in z.namelist() if "Frameworks/" in n and not n.endswith("/")}
    engine = "Frameworks/DriveEngine.framework/"
    assert frameworks == ({engine+"DriveEngine", engine+"Info.plist"} if lc else set())
    if lc:
        assert plistlib.loads(z.read(prefix + engine+"Info.plist"))["CFBundlePackageType"] == "FMWK"
        assert z.getinfo(prefix + engine+"DriveEngine").external_attr >> 16 & 0o111
    info = plistlib.loads(z.read(prefix + "Info.plist"))
    assert info["UIDeviceFamily"] == [1, 2]
    assert not set(info).intersection(["NSPhotoLibraryUsageDescription","NSPhotoLibraryAddUsageDescription","UIBackgroundModes"])
    assert z.getinfo(prefix + info["CFBundleExecutable"]).external_attr >> 16 & 0o111
    assert z.testzip() is None
print("IPA verified:", "deferred DriveEngine" if lc else "static OpenList")
