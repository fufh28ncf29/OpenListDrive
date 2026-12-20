package io.openlistdrive.mobile

import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import javax.crypto.KeyGenerator

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], manifest = Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class IndexTest {
    private val key = KeyGenerator.getInstance("AES").generateKey()
    private fun open() = LocalIndex.open(RuntimeEnvironment.getApplication(), "test") { key }
    private fun file(path: String, dir: Boolean = false) =
        Entry(path, dir, 120, "signed", "2026-12-15T10:11:12Z", "")

    @Test fun fiftyThousandItemsResumeAndFilter() {
        var db = open()
        db.begin("/album", false, false)
        val root = db.next()!!
        db.accept(root, Batch(listOf(file("/album/2026", true), file("/album/@eaDir", true)), 0, 2))
        for (page in 1..500) {
            if (page == 31) {
                db.close()
                db = open()
                db.begin("/album", false, false)
            }
            val job = db.next()!!
            assertEquals("/album/2026", job.path)
            assertEquals(page, job.page)
            val entries = List(100) { i ->
                file("/album/2026/IMG_20261218_"+page+"_"+i+(if (i == 0) ".mov" else ".jpg"))
            }
            db.accept(job, Batch(entries, if (page < 500) page + 1 else 0, 50000))
        }
        assertNull(db.next())
        db.finish()
        db.close()
        db = open()
        db.begin("/album", false, false)
        assertNull(db.next())
        val all = db.timeline(0)
        assertEquals(50000, all.slots.size)
        assertEquals(501, all.pages)
        assertEquals(50000, all.days.single().count)
        assertEquals(49500, db.timeline(1).slots.size)
        assertEquals(500, db.timeline(2).slots.size)
        runBlocking {
            assertEquals("/album/2026/IMG_20261218_500_99.jpg", db.media(all.slots.last())?.path)
            assertEquals(100, db.cached("/album/2026", 35)?.batch?.entries?.size)
        }
        db.begin("/album", true, false)
        db.accept(db.next()!!, null)
        db.finish()
        assertEquals(1, db.timeline(0).failed)
        assertEquals(50000, db.timeline(0).slots.size)
        db.begin("/album", false, true)
        db.accept(db.next()!!, Batch(listOf(file("/album/only.jpg")), 0, 1))
        db.finish()
        assertEquals(1, db.timeline(0).slots.size)
        db.clear()
        assertEquals(0, db.timeline(0).slots.size)
        db.close()
    }
}
