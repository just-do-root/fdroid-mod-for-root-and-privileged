package org.fdroid.install

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.security.MessageDigest
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import org.junit.Test

class RootInstallerTest {

  @Test
  fun normalPackageNamesAreSafeForShellCommands() {
    listOf("org.fdroid.fdroid", "io.github.muntashirakon.AppManager", "com.a_b.c1", "single")
      .forEach { assertTrue(isSafePackageName(it), "'$it' should be safe") }
  }

  @Test
  fun anythingThatCouldInjectShellCommandsIsRejected() {
    listOf(
        "",
        "a b",
        "a;rm -rf /",
        "a.b && reboot",
        "a.b\nreboot",
        "a.\$(id)",
        "a.b`id`",
        "a.b'c",
        "a..b",
        ".a",
        "a.",
        "a/b",
      )
      .forEach { assertFalse(isSafePackageName(it), "'$it' must be rejected") }
  }

  private val hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

  @Test
  fun scriptChecksSizeAndHashBeforePmAndUsesOnlyAnOpenDescriptor() {
    val script = RootInstaller.buildInstallScript(1234, hash, 0, "org.fdroid.fdroid", null)
    val lines = script.lines()
    val hashCheck = lines.indexOfFirst { it.contains("FDROID_ERR_HASH_MISMATCH") && it.contains(hash) }
    val sizeCheck = lines.indexOfFirst { it.contains("-eq 1234") }
    val pm = lines.indexOfFirst { it.contains("pm install") }
    assertTrue(sizeCheck in 0 until hashCheck && hashCheck < pm, script)
    assertTrue(lines[pm].startsWith("cat <&3 |"), "pm must read the verified, unlinked file")
    assertTrue(script.contains("id -u"), "the shell must prove that it is root")
    assertTrue(lines.any { it.startsWith("umask 077") })
    assertTrue(lines.any { it.contains("chmod 0400") })
    assertFalse(script.contains("/sdcard"))
  }

  @Test
  fun scriptRefusesAnythingThatCouldBeShellSyntax() {
    listOf("abc", "$hash;id", hash.uppercase() + "0", "").forEach {
      assertFailsWith<IllegalArgumentException> {
        RootInstaller.buildInstallScript(1, it, 0, "org.fdroid.fdroid", null)
      }
    }
    assertFailsWith<IllegalArgumentException> {
      RootInstaller.buildInstallScript(1, hash, 0, "a;reboot", null)
    }
    assertFailsWith<IllegalArgumentException> {
      RootInstaller.buildInstallScript(1, hash, 0, "org.fdroid.fdroid", "a b")
    }
    assertFailsWith<IllegalArgumentException> {
      RootInstaller.buildInstallScript(0, hash, 0, "org.fdroid.fdroid", null)
    }
  }

  @Test
  fun relaunchOnlyWhenUpdatingItself() {
    assertFalse(
      RootInstaller.buildInstallScript(1, hash, 0, "org.fdroid.fdroid", null).contains("monkey")
    )
    assertTrue(
      RootInstaller.buildInstallScript(1, hash, 0, "org.fdroid.fdroid", "org.fdroid.fdroid")
        .contains("monkey -p org.fdroid.fdroid")
    )
  }

  @Test
  fun successNeedsExitCodeZeroAndASuccessLine() {
    assertTrue(RootInstaller.isSuccess(RootInstaller.ShellResult(0, "Success\n")))
    assertFalse(RootInstaller.isSuccess(RootInstaller.ShellResult(1, "Success\n")))
    assertFalse(RootInstaller.isSuccess(RootInstaller.ShellResult(0, "Failure [X] not Success")))
  }

  @Test
  fun sha256IsNormalizedAndValidated() {
    assertEquals(hash, normalizeSha256(hash.uppercase()))
    assertNull(normalizeSha256("../../etc/passwd"))
    assertNull(normalizeSha256(hash.dropLast(1)))
    assertNull(normalizeSha256(null))
  }

  @Test
  fun copyAndHashHashesExactlyWhatItCopies() {
    val data = ByteArray(300_000) { (it * 31).toByte() }
    val file = File.createTempFile("apk", ".tmp").apply { writeBytes(data) }
    try {
      val out = ByteArrayOutputStream()
      val actual = FileInputStream(file).use { copyAndHash(it, out, data.size.toLong()) }
      assertEquals(MessageDigest.getInstance("SHA-256").digest(data).toHex(), actual)
      assertTrue(out.toByteArray().contentEquals(data))
      assertEquals(actual, file.sha256Hex())
      // a file that is shorter than announced must fail instead of hashing less
      assertFailsWith<java.io.IOException> {
        FileInputStream(file).use { copyAndHash(it, ByteArrayOutputStream(), data.size + 1L) }
      }
    } finally {
      file.delete()
    }
  }
}
