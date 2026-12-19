package io.openlistdrive.mobile

import org.junit.Assert.*
import org.junit.Test

class BrowserTest {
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
}
