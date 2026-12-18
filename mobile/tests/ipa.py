import sys, plistlib, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    prefix = "Payload/OpenListDrive.app/"
    assert all(p == "Payload/" or p.startswith(prefix) for p in z.namelist())
    assert not any(x in p for x in ["PlugIns/", "Frameworks/", ".appex", "embedded.mobileprovision", "_CodeSignature"] for p in z.namelist())
    info = plistlib.loads(z.read(prefix + "Info.plist"))
    assert info["UIDeviceFamily"] == [1, 2]
    assert not set(info).intersection(["NSPhotoLibraryUsageDescription","NSPhotoLibraryAddUsageDescription","UIBackgroundModes"])
    assert z.getinfo(prefix + info["CFBundleExecutable"]).external_attr >> 16 & 0o111
    assert z.testzip() is None
print("Single executable IPA, no extensions, embedded profiles, or Photos permissions")
