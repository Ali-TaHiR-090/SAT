package app.sat.android

import app.sat.android.protocol.SatException
import app.sat.android.protocol.Status
import app.sat.android.storage.PathSanitizer
import org.junit.Assert.*
import org.junit.Test

class PathSanitizerTest {

    @Test
    fun validPathsNormalizeCleanly() {
        assertEquals(emptyList<String>(), PathSanitizer.clientSegments("/"))
        assertEquals(listOf("DCIM", "Camera", "IMG_0001.jpg"), PathSanitizer.clientSegments("/DCIM/Camera/IMG_0001.jpg"))
        assertEquals("/a/b", PathSanitizer.canonical("/a/b"))
        assertEquals("/parent", PathSanitizer.parentPath("/parent/child.txt"))
        assertEquals("/", PathSanitizer.parentPath("/a.txt"))
        assertEquals("/DCIM/photo.jpg", PathSanitizer.join("/DCIM", "photo.jpg"))
    }

    @Test
    fun rejectsTraversalAndBadCharacters() {
        val bad = listOf(
            "/../etc/passwd",
            "/DCIM/../../x",
            "/./a",
            "//double",
            "/trailing/",
            "relative/no/leading/slash",
            "/bad\u0000name",
            "/line\nbreak",
            "/" + "a".repeat(256)
        )
        for (p in bad) {
            try {
                PathSanitizer.clientSegments(p)
                fail("Expected rejection of path: $p")
            } catch (e: SatException) {
                // expected
            }
        }
    }

    @Test
    fun hidesAndBlocksInternalStagingNames() {
        assertTrue(PathSanitizer.isInternalName(".sat-write-123"))
        assertTrue(PathSanitizer.isInternalName(".sat-xfer-abcd.part"))
        assertTrue(PathSanitizer.isInternalName(".sat-bak-xyz"))
        assertFalse(PathSanitizer.isInternalName(".DS_Store"))
        assertFalse(PathSanitizer.isInternalName("DCIM"))

        try {
            PathSanitizer.clientSegments("/.sat-write-123/file")
            fail("Client must not access staging paths")
        } catch (e: SatException) {
            assertEquals(Status.NOENT, e.code)
        }
    }

    @Test
    fun uniqueNameProducesExpectedSuffixes() {
        val existing = setOf("report.pdf", "report (1).pdf", "noext")
        assertEquals("report (2).pdf", PathSanitizer.uniqueName("report.pdf") { it in existing })
        assertEquals("new.txt", PathSanitizer.uniqueName("new.txt") { it in existing })
        assertEquals("noext (1)", PathSanitizer.uniqueName("noext") { it in existing })
    }
}
