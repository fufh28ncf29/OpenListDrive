package io.openlistdrive.mobile

import org.junit.Assert.*
import org.junit.Test

class BrowserTest {
    @Test fun albumTicksPreserveLargeSnapshotsUntilEnoughPagesChange() {
        assertTrue(shouldRefreshTimeline(0, 1, 35))
        assertFalse(shouldRefreshTimeline(10, 34, 50000))
        assertTrue(shouldRefreshTimeline(10, 135, 50000))
        assertTrue(shouldRefreshTimeline(101, 1, 50000))
    }

    @Test fun sharedThumbnailBudgetCountsReplacementsAndEvictsOldest() {
        val dir = java.nio.file.Files.createTempDirectory("thumb-test").toFile()
        try {
            val a = dir.resolve("a")
            val b = dir.resolve("b")
            ThumbnailBudget.write(a, 100) { it.write(ByteArray(60)) }
            ThumbnailBudget.write(a, 100) { it.write(ByteArray(40)) }
            a.setLastModified(1000)
            ThumbnailBudget.write(b, 100) { it.write(ByteArray(60)) }
            assertTrue(a.exists() && b.exists())
            ThumbnailBudget.write(b, 100) { it.write(ByteArray(70)) }
            assertFalse(a.exists())
            assertEquals(70L, b.length())
            ThumbnailBudget.clear(dir)
            assertEquals(0, dir.listFiles()!!.size)
        } finally { dir.deleteRecursively() }
    }

    @Test fun mixedOrientationKeepsAspectAndFillsRow() {
        val ratios = listOf(.5f, 1f, 2f)
        val h = photoRowHeight(354f, 3, ratios)
        assertEquals(100f, h, .01f)
        assertEquals(354f, ratios.sum()*h + 4f, .01f)
        assertTrue(photoRowHeight(354f, 3, listOf(.5f)) < 160f)
    }
    @Test fun dnsFailureIsTransientButNotAnAuthFailure() {
        assertTrue(isNameResolutionFailure("dial tcp: lookup api.cloud.189.cn: no such host"))
        assertTrue(isNameResolutionFailure("Unable to resolve host"))
        assertFalse(isNameResolutionFailure("token expired"))
    }

    private fun entry(name: String) = Entry(name, false, 1, "", "", "")
    private val first = Folder(Batch(listOf(entry("a")), 2, 2), 1, 1000)
    @Test fun returnToParentRestoresPagesAndPositions() {
        val h = FolderHistory()
        val merged = first.append(Batch(listOf(entry("a"), entry("b")), 0, 2))
        h.put("/", merged)
        h.position("/", 4 to 7, 5 to 9)
        h.put("/child", first)
        val parent = h["/"]!!
        assertEquals(listOf("a", "b"), parent.batch.entries.map { it.path })
        assertEquals(2, parent.pages)
        assertEquals(0, parent.batch.next)
        assertEquals(4 to 7, parent.grid)
        assertEquals(5 to 9, parent.list)
        assertTrue(parent.fresh(120999))
        assertFalse(parent.fresh(121000))
        assertFalse(parent.fresh(999))
    }
    @Test fun emptyDirectoryIsAHitAndLruIsBounded() {
        val h = FolderHistory()
        repeat(24) { h.put("$it", first) }
        assertNotNull(h["0"])
        h.put("empty", Folder(Batch(emptyList(), 0, 0), 1))
        assertNull(h["1"])
        assertNotNull(h["0"])
        assertNotNull(h["empty"])
        h.clear()
        assertNull(h["empty"])
    }
    @Test fun limitsTotalItems() {
        val h = FolderHistory()
        h.put("large", Folder(Batch(List(4000) { entry("$it") }, 0, 4000), 40))
        h.put("small", first)
        assertNull(h["large"])
        assertNotNull(h["small"])
    }
    @Test fun unknownAndLongMediaTimes() {
        assertEquals("--:--", videoTime(-1))
        assertEquals("01:02", videoTime(62001))
        assertEquals("1:02:03", videoTime(3723000))
    }
    @Test fun encryptedRestartAndInvalidation() {
        val root = java.nio.file.Files.createTempDirectory("drive-cache").toFile()
        try {
            val key = javax.crypto.KeyGenerator.getInstance("AES").generateKey()
            fun cache(site: String) = DirectoryCache(root, site) { key }
            val firstDrive = cache("site")
            val epoch = firstDrive.generation
            val batch = Folder(Batch(listOf(entry("/private-name.jpg").copy(sign = "private-signature")), 0, 1), 1)
            firstDrive.save("/", batch, epoch)
            val file = root.walkTopDown().single { it.isFile }
            assertFalse(file.readBytes().decodeToString().contains("private-"))
            kotlinx.coroutines.runBlocking {
                assertEquals(batch, cache("site").read("/"))
                assertNull(cache("site").read("/other"))
                assertNull(cache("other").read("/"))
                file.writeBytes(file.readBytes().dropLast(1).toByteArray())
                assertNull(cache("site").read("/"))
                firstDrive.invalidate()
                assertFalse(firstDrive.rememberFolder("/", batch, epoch))
                firstDrive.save("/", batch, epoch)
                assertNull(cache("site").read("/"))
                firstDrive.save("/", batch.copy(time = 1L), firstDrive.generation)
                assertNull(cache("site").read("/"))
            }
        } finally {
            root.deleteRecursively()
        }
    }
}
