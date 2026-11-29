package org.fdroid.install

import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.OutputStream
import java.security.MessageDigest

private val SHA256_HEX = Regex("^[0-9a-f]{64}$")

/** Lower-cases and validates a SHA-256 hex string. @return `null` if it isn't exactly 64 hex chars. */
internal fun normalizeSha256(hash: String?): String? =
  hash?.lowercase()?.takeIf { SHA256_HEX.matches(it) }

internal fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }

/** Constant-time comparison of two hex digests. */
internal fun sameDigest(a: String, b: String): Boolean =
  MessageDigest.isEqual(a.toByteArray(Charsets.US_ASCII), b.toByteArray(Charsets.US_ASCII))

/**
 * Copies exactly [size] bytes from [input] to [out] and returns the SHA-256 of those bytes. The
 * bytes that were hashed are the bytes that were written (single read, no second pass).
 *
 * @throws IOException if [input] has fewer than [size] bytes.
 */
internal fun copyAndHash(input: FileInputStream, out: OutputStream, size: Long): String {
  val digest = MessageDigest.getInstance("SHA-256")
  val buf = ByteArray(64 * 1024)
  var remaining = size
  while (remaining > 0) {
    val n = input.read(buf, 0, minOf(buf.size.toLong(), remaining).toInt())
    if (n < 0) throw IOException("File is shorter than expected ($remaining bytes missing)")
    digest.update(buf, 0, n)
    out.write(buf, 0, n)
    remaining -= n
  }
  return digest.digest().toHex()
}

/** SHA-256 of a whole file. */
internal fun File.sha256Hex(): String = FileInputStream(this).use { fis ->
  copyAndHash(fis, DiscardingOutputStream, fis.channel.size())
}

private object DiscardingOutputStream : OutputStream() {
  override fun write(b: Int) {}

  override fun write(b: ByteArray, off: Int, len: Int) {}
}

/** Only the owner (this app) may read/write; nothing is left world-readable in the cache. */
internal fun File.restrictToOwner() {
  setReadable(false, false)
  setWritable(false, false)
  setExecutable(false, false)
  setReadable(true, true)
  setWritable(true, true)
}
