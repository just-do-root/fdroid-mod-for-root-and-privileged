package org.fdroid.install

import android.content.Context
import android.os.Process
import dagger.hilt.android.qualifiers.ApplicationContext
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.OutputStream
import java.util.concurrent.TimeUnit
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import mu.KotlinLogging

/**
 * Installs apps with root rights (Magisk, KernelSU, ...) via `pm install` in a `su` shell.
 *
 * Integrity model (no TOCTOU window, no path an attacker could write to):
 * 1. The APK is opened once; its size is fixed from that file descriptor and exactly that many
 *    bytes are streamed to the root shell (never a path that someone could swap).
 * 2. The root shell writes them to a fresh `0700` directory owned by root (`mktemp -d`, `umask
 *    077`), makes the file `0400`, checks size and SHA-256 against the value from the repo index,
 *    opens it, unlinks it and feeds `pm install -S` from the open descriptor. After the check
 *    nobody (not even another root process by path) can swap the file.
 * 3. No fallback to unverified methods (`cat path | pm`, `pm install path`) exists.
 * 4. Everything that is put into the shell command is validated (digits, hex, package name).
 */
@Singleton
class RootInstaller
@Inject
constructor(@param:ApplicationContext private val context: Context) {

  private val log = KotlinLogging.logger {}
  private val mutex = Mutex()

  /** Result of running a shell command via su. */
  data class ShellResult(val exitCode: Int, val output: String)

  companion object {
    /** The first su call can show a Magisk prompt, so give the user time to react. */
    private const val ROOT_CHECK_TIMEOUT_SECONDS = 60L
    private const val INSTALL_TIMEOUT_SECONDS = 300L
    private const val MAX_OUTPUT_CHARS = 256 * 1024

    private const val EXIT_NO_STAGING = 70
    private const val EXIT_NOT_ROOT = 77
    private const val EXIT_SIZE = 73
    private const val EXIT_NO_SHA256 = 74
    private const val EXIT_HASH_MISMATCH = 75

    /** Only trusted system directories, never `.`, `/data/local/tmp` or module paths. */
    internal const val SAFE_PATH = "/system/bin:/system/xbin"
    internal const val STAGING_ROOT = "/data/local/tmp"

    /**
     * Builds the script that runs in the root shell. All parameters are validated here, so a
     * script is never built from anything that could contain shell syntax.
     */
    internal fun buildInstallScript(
      size: Long,
      sha256: String,
      user: Int,
      installer: String,
      relaunchPackage: String?,
      stagingRoot: String = STAGING_ROOT,
      path: String = SAFE_PATH,
    ): String {
      require(size > 0) { "Invalid size" }
      require(user >= 0) { "Invalid user" }
      val hash = requireNotNull(normalizeSha256(sha256)) { "Invalid SHA-256" }
      require(isSafePackageName(installer)) { "Unsafe installer name" }
      require(relaunchPackage == null || isSafePackageName(relaunchPackage)) { "Unsafe package" }
      require(Regex("^[A-Za-z0-9_./:-]+$").matches(stagingRoot)) { "Unsafe staging dir" }
      require(Regex("^[A-Za-z0-9_./:-]+$").matches(path)) { "Unsafe PATH" }
      // Updating F-Droid itself makes Android stop this process in the middle of the install, so
      // the root shell starts F-Droid again afterwards.
      val relaunch =
        if (relaunchPackage != null) {
          "monkey -p $relaunchPackage -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1"
        } else {
          ":"
        }
      return listOf(
          "PATH=$path",
          "umask 077",
          "set -f",
          // the shell really must be root, otherwise the protection of the directory is worthless
          "[ \"\$(id -u)\" = 0 ] || { echo FDROID_ERR_NOT_ROOT; exit $EXIT_NOT_ROOT; }",
          "D=\$(mktemp -d $stagingRoot/.fdroid.XXXXXXXXXX) || { echo FDROID_ERR_NO_STAGING; exit $EXIT_NO_STAGING; }",
          "trap 'rm -rf \"\$D\"' EXIT",
          // directory must belong to root and be private (checked if this device has stat -c)
          "case \"\$(stat -c %u:%a \"\$D\" 2>/dev/null)\" in 0:700|\"\") ;; *) echo FDROID_ERR_NO_STAGING; exit $EXIT_NO_STAGING ;; esac",
          "F=\"\$D/base.apk\"",
          "cat > \"\$F\" || { echo FDROID_ERR_WRITE; exit $EXIT_NO_STAGING; }",
          "chmod 0400 \"\$F\" || { echo FDROID_ERR_CHMOD; exit $EXIT_NO_STAGING; }",
          "[ \$(wc -c < \"\$F\") -eq $size ] || { echo FDROID_ERR_SIZE; exit $EXIT_SIZE; }",
          "H=\$(sha256sum \"\$F\") || { echo FDROID_ERR_NO_SHA256; exit $EXIT_NO_SHA256; }",
          "H=\${H%% *}",
          "[ \"\$H\" = \"$hash\" ] || { echo FDROID_ERR_HASH_MISMATCH; exit $EXIT_HASH_MISMATCH; }",
          "exec 3< \"\$F\" || { echo FDROID_ERR_OPEN; exit $EXIT_NO_STAGING; }",
          "rm -f \"\$F\"; rmdir \"\$D\"; trap - EXIT",
          // pm reads from a pipe, like before; the data comes from the verified, unlinked file
          "cat <&3 | pm install -S $size -r --user $user -i $installer",
          "RC=\$?",
          relaunch,
          "exit \$RC",
        )
        .joinToString("\n")
    }

    internal fun isSuccess(result: ShellResult): Boolean =
      result.exitCode == 0 && result.output.lines().any { it.trim() == "Success" }
  }

  /**
   * Runs `su -c id` which triggers the root prompt of Magisk/KernelSU if root wasn't granted yet.
   *
   * @return true if we got a root shell (uid=0).
   */
  suspend fun isRootAvailable(): Boolean =
    withContext(Dispatchers.IO) {
      try {
        val result = runSu("id", null, ROOT_CHECK_TIMEOUT_SECONDS)
        log.info { "su -c id: ${result.exitCode} ${result.output.trim()}" }
        result.exitCode == 0 && Regex("\\buid=0\\b").containsMatchIn(result.output)
      } catch (e: Exception) {
        log.error(e) { "Root check failed: " }
        false
      }
    }

  /**
   * Installs the given APK as root, but only if it has the SHA-256 [expectedSha256] (from the repo
   * index). The check happens inside the root shell right before `pm install`.
   *
   * @return `null` if root isn't available, so the caller can fall back to another installer.
   *   Otherwise the final install state. A failed integrity check is an error, never a fallback.
   */
  suspend fun install(
    apkFile: File,
    packageName: String,
    expectedSha256: String,
    state: InstallStateWithInfo,
  ): InstallState? =
    withContext(Dispatchers.IO) {
      val hash =
        normalizeSha256(expectedSha256)
          ?: return@withContext InstallState.Error("Invalid SHA-256 hash in the repo index", state)
      if (!isSafePackageName(packageName) || !isSafePackageName(context.packageName)) {
        log.error { "Refusing to run a shell command for strange package name '$packageName'" }
        return@withContext InstallState.Error("Unsafe package name", state)
      }
      if (!isRootAvailable()) {
        log.warn { "Root not available, falling back to other installer..." }
        return@withContext null
      }
      mutex.withLock {
        // Install for the user F-Droid runs as (0 on normal devices, other for work profiles)
        val user = Process.myUid() / 100000
        val result =
          try {
            // One open file, one size, one read. Nothing is looked up by path again.
            FileInputStream(apkFile).use { fis ->
              val size = fis.channel.size()
              val script =
                buildInstallScript(
                  size = size,
                  sha256 = hash,
                  user = user,
                  installer = context.packageName,
                  relaunchPackage = packageName.takeIf { it == context.packageName },
                )
              runSu(script, fis, INSTALL_TIMEOUT_SECONDS, size)
            }
          } catch (e: Exception) {
            log.error(e) { "Error installing as root: " }
            return@withLock InstallState.Error("${e::class.java.simpleName} ${e.message}", state)
          }
        log.info { "root install -> exit ${result.exitCode}: ${result.output.trim()}" }
        if (isSuccess(result)) {
          InstallState.Installed(
            name = state.name,
            versionName = state.versionName,
            currentVersionName = state.currentVersionName,
            lastUpdated = state.lastUpdated,
            iconModel = state.iconModel,
          )
        } else {
          InstallState.Error(parseFailure(result), state)
        }
      }
    }

  /**
   * Uninstalls [packageName] with root rights, without any confirmation.
   *
   * @return true if the app was uninstalled. false if root isn't available or `pm` failed, the caller
   *   should then fall back to the normal system dialog.
   */
  suspend fun uninstall(packageName: String): Boolean =
    withContext(Dispatchers.IO) {
      if (!isSafePackageName(packageName)) {
        log.error { "Refusing to run a shell command for strange package name '$packageName'" }
        return@withContext false
      }
      if (!isRootAvailable()) return@withContext false
      mutex.withLock {
        val user = Process.myUid() / 100000
        val cmd = "PATH=$SAFE_PATH pm uninstall --user $user $packageName"
        try {
          val result = runSu(cmd, null, INSTALL_TIMEOUT_SECONDS)
          log.info { "'$cmd' -> exit ${result.exitCode}: ${result.output.trim()}" }
          isSuccess(result)
        } catch (e: Exception) {
          log.error(e) { "Error running '$cmd': " }
          false
        }
      }
    }

  private fun parseFailure(result: ShellResult): String {
    result.output.lines().firstOrNull { it.trim().startsWith("FDROID_ERR_") }?.let {
      return when (it.trim()) {
        "FDROID_ERR_HASH_MISMATCH" ->
          "Integrity check failed: the APK does not match the hash from the repo. Not installed."
        "FDROID_ERR_SIZE" -> "Integrity check failed: unexpected APK size. Not installed."
        "FDROID_ERR_NOT_ROOT" -> "su did not give a real root shell. Nothing was installed."
        "FDROID_ERR_NO_SHA256" ->
          "This device has no sha256sum for root. Cannot verify the APK, so nothing was installed."
        else -> "Could not prepare a protected root directory (${it.trim()}). Not installed."
      }
    }
    val failure =
      result.output.lines().firstOrNull { it.contains("Failure") || it.contains("Exception") }
    return failure?.trim() ?: "pm install failed with exit code ${result.exitCode}"
  }

  /**
   * Runs [command] in a root shell. If [stdin] is given, exactly [stdinSize] bytes of it are
   * written to the stdin of the command.
   */
  private fun runSu(
    command: String,
    stdin: FileInputStream?,
    timeoutSeconds: Long,
    stdinSize: Long = 0,
  ): ShellResult {
    val process = ProcessBuilder("su", "-c", command).redirectErrorStream(true).start()
    val outputBuilder = StringBuilder()
    // Read output on another thread, so a full pipe can't block us (or the process).
    val reader = Thread {
      try {
        process.inputStream.bufferedReader().use { r ->
          val buf = CharArray(4096)
          while (true) {
            val n = r.read(buf)
            if (n < 0) break
            synchronized(outputBuilder) {
              if (outputBuilder.length < MAX_OUTPUT_CHARS) outputBuilder.append(buf, 0, n)
            }
          }
        }
      } catch (_: IOException) {}
    }
    reader.isDaemon = true
    reader.start()
    try {
      // Write in a separate thread: if su stops reading (e.g. a root prompt is still open), a
      // blocking write must not hang us (and the install lock) forever. The timeout below kills
      // the process, which ends the write.
      val writer =
        Thread {
          try {
            if (stdin != null) {
              process.outputStream.use { out: OutputStream -> copyAndHash(stdin, out, stdinSize) }
            } else {
              process.outputStream.close()
            }
          } catch (e: IOException) {
            // the root shell may exit early; the real reason is in its output
            log.warn(e) { "Could not stream the whole file: " }
          }
        }
      writer.isDaemon = true
      writer.start()
      if (!process.waitFor(timeoutSeconds, TimeUnit.SECONDS)) {
        process.destroyForcibly()
        throw IOException("Timeout after $timeoutSeconds seconds")
      }
      writer.join(2000)
      reader.join(2000)
      return ShellResult(process.exitValue(), synchronized(outputBuilder) { outputBuilder.toString() })
    } finally {
      process.destroy()
    }
  }
}

private val SAFE_PACKAGE_NAME = Regex("^[A-Za-z0-9_]+(\\.[A-Za-z0-9_]+)*$")

/** Package names go into a root shell command, so only allow what a package name can contain. */
internal fun isSafePackageName(name: String): Boolean = SAFE_PACKAGE_NAME.matches(name)
