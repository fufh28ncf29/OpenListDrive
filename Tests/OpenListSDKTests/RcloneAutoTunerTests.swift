import Testing
@testable import OpenListCore
@testable import OpenListService

@Suite("Rclone Auto-Tuner & WebDAV Policy Detection")
struct RcloneAutoTunerTests {
    @Test("Auto-tuner adapts cache, read-ahead, and streams to RAM and free disk")
    func computePlanAdaptsToRamAndFreeDisk() {
        let lowHW = RcloneHardwareProfile(
            totalRAMBytes: 8 * 1024 * 1024 * 1024,
            cacheDriveFreeBytes: 20 * 1024 * 1024 * 1024,
            cpuCount: 4
        )
        let highHW = RcloneHardwareProfile(
            totalRAMBytes: 32 * 1024 * 1024 * 1024,
            cacheDriveFreeBytes: 500 * 1024 * 1024 * 1024,
            cpuCount: 12
        )

        let lowStream = RcloneAutoTuner.computePlan(preset: .streaming, engine: .nfsmount, hw: lowHW)
        let highStream = RcloneAutoTuner.computePlan(preset: .streaming, engine: .nfsmount, hw: highHW)
        let light = RcloneAutoTuner.computePlan(preset: .lightCache, engine: .nfsmount, hw: highHW)
        let high = RcloneAutoTuner.computePlan(preset: .highThroughput, engine: .fuseT, hw: highHW)

        #expect(lowStream.vfsCacheMode == "full")
        #expect(lowStream.vfsReadAheadMB == 64)
        #expect(lowStream.vfsCacheMaxSizeMB == 4096)

        #expect(highStream.vfsReadAheadMB == 256)
        #expect(highStream.bufferSizeMB == 64)
        #expect(highStream.vfsCacheMaxSizeMB == 20480)

        #expect(light.vfsCacheMode == "writes")
        #expect(light.vfsCacheMaxSizeMB == 5120)

        #expect(high.vfsReadAheadMB == 512)
        #expect(high.multiThreadStreams == 6)
        #expect(high.vfsCacheMaxSizeMB == 51200)
    }

    @Test("Builds valid macOS nfsmount and FUSE-T argument vectors with zero secrets in argv")
    func buildMacMountArgumentsForNfsAndFuseT() {
        let hw = RcloneHardwareProfile(
            totalRAMBytes: 16 * 1024 * 1024 * 1024,
            cacheDriveFreeBytes: 200 * 1024 * 1024 * 1024,
            cpuCount: 8
        )
        let nfsPlan = RcloneAutoTuner.computePlan(preset: .streaming, engine: .nfsmount, hw: hw)
        let nfsArgs = RcloneAutoTuner.buildMacMountArguments(
            remoteRootPath: "/Quark/Media",
            mountPoint: "/Users/test/OpenListDrive-Mounts/Quark",
            volumeName: "Quark",
            readOnly: true,
            plan: nfsPlan,
            cacheDir: "/tmp/cache",
            logFilePath: "/tmp/mount.log",
            rcPort: 55722
        )
        #expect(nfsArgs.first == "nfsmount")
        #expect(nfsArgs[1] == "openlist:Quark/Media")
        #expect(nfsArgs.contains("--read-only"))
        #expect(nfsArgs.contains("--rc"))
        #expect(nfsArgs.contains("127.0.0.1:55722"))
        #expect(!nfsArgs.contains("--volname"))
        #expect(!nfsArgs.contains("--rc-pass"))

        let fusePlan = RcloneAutoTuner.computePlan(preset: .streaming, engine: .fuseT, hw: hw)
        let fuseArgs = RcloneAutoTuner.buildMacMountArguments(
            remoteRootPath: "/",
            mountPoint: "/Users/test/OpenListDrive-Mounts/All",
            volumeName: "OpenList",
            readOnly: false,
            plan: fusePlan,
            cacheDir: "/tmp/cache",
            logFilePath: "/tmp/mount.log",
            rcPort: 55723
        )
        #expect(fuseArgs.first == "mount")
        #expect(fuseArgs[1] == "openlist:")
        #expect(fuseArgs.contains("--volname"))
        #expect(!fuseArgs.contains("--read-only"))
    }

    @Test("Flags enabled Quark/UC/Baidu/115 storages when webdav_policy is not native_proxy")
    func storageRequiresWebDAVNativeProxy() {
        let quark302 = StorageMountInfo(id: 1, mountPath: "/Quark", driver: "Quark", status: "work", webdavPolicy: "302_redirect")
        let quarkProxy = StorageMountInfo(id: 2, mountPath: "/Quark2", driver: "Quark", status: "work", webdavPolicy: "native_proxy")
        let quarkDisabled = StorageMountInfo(id: 3, mountPath: "/QuarkOff", driver: "Quark", status: "disabled", disabled: true, webdavPolicy: "302_redirect")
        let local302 = StorageMountInfo(id: 4, mountPath: "/Local", driver: "Local", status: "work", webdavPolicy: "302_redirect")

        #expect(quark302.requiresWebDAVNativeProxy)
        #expect(!quarkProxy.requiresWebDAVNativeProxy)
        #expect(!quarkDisabled.requiresWebDAVNativeProxy)
        #expect(!local302.requiresWebDAVNativeProxy)
    }
}
