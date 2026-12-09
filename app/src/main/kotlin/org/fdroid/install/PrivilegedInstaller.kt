package org.fdroid.install

import android.content.ComponentName
import android.content.Context
import android.content.Context.BIND_AUTO_CREATE
import android.content.Intent
import android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION
import android.content.ServiceConnection
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.RemoteException
import android.widget.Toast
import androidx.annotation.StringRes
import androidx.core.content.FileProvider
import androidx.core.content.pm.PackageInfoCompat
import dagger.hilt.android.qualifiers.ApplicationContext
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.security.MessageDigest
import javax.inject.Inject
import javax.inject.Singleton
import kotlin.time.Duration.Companion.minutes
import kotlin.time.Duration.Companion.seconds
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import mu.KotlinLogging
import org.fdroid.R
import org.fdroid.fdroid.privileged.IPrivilegedCallback
import org.fdroid.fdroid.privileged.IPrivilegedService

/**
 * Installer that only works if the "F-Droid Privileged Extension" is installed as a privileged app
 * (priv-app), e.g. via a Magisk module. Backported from F-Droid 1.23 (`PrivilegedInstaller.java`)
 * and made more robust:
 * - tells apart *why* the extension can't be used (not installed, disabled, no system rights, or it
 *   rejects this app), instead of one vague error
 * - one connection per install, a slow first start of the extension gets time (and one retry)
 * - notices if the extension process dies in the middle of an install
 * - if the result callback gets lost, but the app was installed, that counts as success
 * - can uninstall silently, and explain itself with [diagnose]
 *
 * The extension checks the package name and signing certificate of the caller against its own
 * whitelist, so this build must be signed with a certificate the installed extension trusts.
 */
@Singleton
class PrivilegedInstaller
@Inject
constructor(@param:ApplicationContext private val context: Context) {

  private val log = KotlinLogging.logger {}

  /** The extension stores a single callback, so calls must not run in parallel. */
  private val mutex = Mutex()

  private val mainHandler = Handler(Looper.getMainLooper())
  private val warnedAbout = mutableSetOf<String>()

  companion object {
    const val EXTENSION_PACKAGE_NAME = "org.fdroid.fdroid.privileged"
    private const val SERVICE_ACTION = "org.fdroid.fdroid.privileged.IPrivilegedService"
    private const val PERMISSION_INSTALL = "android.permission.INSTALL_PACKAGES"
    private const val PERMISSION_DELETE = "android.permission.DELETE_PACKAGES"

    /** From AOSP: PackageManager.INSTALL_REPLACE_EXISTING */
    private const val INSTALL_REPLACE_EXISTING = 2

    /** Legacy PackageManager codes: INSTALL_SUCCEEDED and DELETE_SUCCEEDED are both 1. */
    private const val SUCCEEDED = 1

    /** Own marker: the extension died and nothing was installed/uninstalled. */
    private const val EXTENSION_DIED = Int.MIN_VALUE

    // The first start of the extension's process after a reboot can take a while.
    private val BIND_TIMEOUT = 30.seconds
    private val INSTALL_TIMEOUT = 5.minutes
    private val DELETE_TIMEOUT = 2.minutes
    private const val POLL_INTERVAL_MS = 500L
    private const val AFTER_DEATH_GRACE_MS = 3000L

    // /system/priv-app, /system_ext/priv-app, /product/priv-app, ...
    private const val PRIV_APP_DIR = "/priv-app/"

    /** First extension version with `installPackageVerified` (hash check inside the extension). */
    private const val MIN_VERIFIED_VERSION_CODE = 2140L

    private const val STAGE_DIR = "priv-stage"

    private val DELETE_RETURN_CODES =
      mapOf(
        1 to "Success",
        -1 to "Internal error of the system.",
        -2 to "A device policy prevents uninstalling this app.",
        -3 to "The user is restricted from uninstalling apps.",
        -4 to "The app is protected from being uninstalled.",
        -5 to "The uninstall was aborted.",
        -6 to "The app is used as a shared library.",
        -7 to "Other apps depend on this app.",
      )

    private val INSTALL_RETURN_CODES =
      mapOf(
        1 to "Success",
        -1 to "Package is already installed.",
        -2 to "The package archive file is invalid.",
        -3 to "The URI passed in is invalid.",
        -4 to "Not enough storage space.",
        -5 to "A package is already installed with the same name.",
        -6 to "The requested shared user does not exist.",
        -7 to "Signature of the installed package differs from the new package.",
        -8 to "The new package requested a shared user with a non-matching signature.",
        -9 to "The new package uses a shared library that is not available.",
        -10 to "Could not delete the package that should be replaced.",
        -11 to "Failed while optimizing and validating dex files.",
        -12 to "The current SDK version is older than required by the package.",
        -13 to "Conflicting content provider authority.",
        -14 to "The current SDK version is newer than allowed by the package.",
        -15 to "The package is test-only.",
        -16 to "No compatible CPU ABI.",
        -17 to "The package uses a feature that is not available.",
        -18 to "A secure container mount point couldn't be accessed.",
        -19 to "Invalid install location.",
        -20 to "Install media not available.",
        -21 to "Verification timed out.",
        -22 to "Verification failed.",
        -23 to "The package changed from what the caller expected.",
        -24 to "The new package is assigned a different UID than before.",
        -25 to "Version downgrade is not allowed.",
        -100 to "The parser was given a path that is not an APK.",
        -101 to "The parser was unable to retrieve AndroidManifest.xml.",
        -102 to "The parser encountered an unexpected exception.",
        -103 to "The parser did not find any certificates in the APK.",
        -104 to "The parser found inconsistent certificates.",
        -105 to "The parser encountered a certificate encoding exception.",
        -106 to "Bad or missing package name in the manifest.",
        -107 to "Bad shared user id in the manifest.",
        -108 to "Structural problem in the manifest.",
        -109 to "No actionable tags in the manifest.",
        -110 to "The system failed to install the package because of system issues.",
        -111 to "The user is restricted from installing apps.",
        -112 to "The package defines a permission that already exists.",
        -113 to "The native code does not match any ABI of this device.",
      )  }

  /** Why the extension can or can't be used. */
  sealed class Status {
    data object Ready : Status()

    data object NotInstalled : Status()

    /** Installed, but turned off in the Android app settings. */
    data object Disabled : Status()

    /**
     * Installed, but without INSTALL_PACKAGES/DELETE_PACKAGES: it is not a system app in a priv-app
     * folder, or the permission allow-list file is missing.
     */
    data object NotPrivileged : Status()

    /** The extension has its rights, but refuses this app (package name or signing certificate). */
    data object NotAllowed : Status()

    /** Could not talk to the extension (binding failed, timeout, ...). */
    data class Error(val msg: String) : Status()
  }

  /** @property report plain text for the diagnostics dialog and for bug reports */
  data class Diagnosis(val status: Status, val report: String)

  /** Thrown when the connection to the extension could not be made, nothing was installed. */
  private class BindFailedException(message: String, cause: Throwable? = null) :
    Exception(message, cause)

  // ------------------------------------------------------------------ checks without binding

  private fun hasPermission(permission: String): Boolean =
    context.packageManager.checkPermission(permission, EXTENSION_PACKAGE_NAME) ==
      PackageManager.PERMISSION_GRANTED

  /**
   * Checks everything the PackageManager can tell without talking to the extension.
   *
   * @return `null` if nothing is wrong so far.
   */
  private fun preCheck(): Status? {
    val appInfo =
      try {
        // needs a <queries> entry in the manifest on Android 11+
        context.packageManager.getApplicationInfo(EXTENSION_PACKAGE_NAME, 0)
      } catch (_: PackageManager.NameNotFoundException) {
        return Status.NotInstalled
      }
    if (!appInfo.enabled) return Status.Disabled
    // A real extension is a system app inside a priv-app folder. Anything else is not trusted
    // with silent installs, even if it somehow holds the permissions.
    val isSystem = appInfo.flags and ApplicationInfo.FLAG_SYSTEM != 0
    if (!isSystem || !(appInfo.sourceDir ?: "").contains(PRIV_APP_DIR)) {
      return Status.NotPrivileged
    }
    if (!hasPermission(PERMISSION_INSTALL) || !hasPermission(PERMISSION_DELETE)) {
      return Status.NotPrivileged
    }
    return null
  }

  // ------------------------------------------------------------------ binding

  private class Connection {
    val service = CompletableDeferred<IPrivilegedService>()

    /** Completed if the connection breaks after it was established (extension process died). */
    val died = CompletableDeferred<Unit>()

    val serviceConnection =
      object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName, binder: IBinder) {
          service.complete(IPrivilegedService.Stub.asInterface(binder))
        }

        override fun onServiceDisconnected(name: ComponentName) = connectionLost("disconnected")

        override fun onBindingDied(name: ComponentName) = connectionLost("binding died")

        override fun onNullBinding(name: ComponentName) {
          service.completeExceptionally(IllegalStateException("Service returned null binding"))
        }

        private fun connectionLost(reason: String) {
          if (service.isCompleted) {
            died.complete(Unit)
          } else {
            service.completeExceptionally(IllegalStateException("Service $reason"))
          }
        }
      }
  }

  /** Binds once and calls [block]. Throws [BindFailedException] if there is no connection. */
  private suspend fun <T> withService(
    block: suspend (service: IPrivilegedService, died: CompletableDeferred<Unit>) -> T
  ): T {
    val connection = Connection()
    val bound =
      try {
        context.applicationContext.bindService(
          Intent(SERVICE_ACTION).setPackage(EXTENSION_PACKAGE_NAME),
          connection.serviceConnection,
          BIND_AUTO_CREATE,
        )
      } catch (e: SecurityException) {
        throw BindFailedException("Not allowed to bind to the privileged extension", e)
      }
    try {
      if (!bound) throw BindFailedException("Android refused to bind to the privileged extension")
      val service =
        try {
          withTimeout(BIND_TIMEOUT) { connection.service.await() }
        } catch (e: TimeoutCancellationException) {
          throw BindFailedException("The extension did not answer within $BIND_TIMEOUT", e)
        } catch (e: CancellationException) {
          throw e
        } catch (e: Exception) {
          throw BindFailedException(e.message ?: e::class.java.simpleName, e)
        }
      return block(service, connection.died)
    } finally {
      try {
        context.applicationContext.unbindService(connection.serviceConnection)
      } catch (_: IllegalArgumentException) {
        // not bound (anymore)
      }
    }
  }

  /** [withService] with one more try, because the first start of the extension can be slow. */
  private suspend fun <T> withServiceRetry(
    block: suspend (service: IPrivilegedService, died: CompletableDeferred<Unit>) -> T
  ): T =
    try {
      withService(block)
    } catch (e: BindFailedException) {
      log.warn { "Binding to the extension failed (${e.message}), trying once more..." }
      delay(1500)
      withService(block)
    }

  // ------------------------------------------------------------------ public API

  /** Checks if the extension is installed, privileged and if it allows this app. */
  suspend fun checkStatus(): Status =
    withContext(Dispatchers.IO) {
      preCheck()?.let {
        return@withContext it
      }
      try {
        withServiceRetry { service, _ ->
          if (service.hasPrivilegedPermissions()) Status.Ready else Status.NotAllowed
        }
      } catch (e: CancellationException) {
        throw e
      } catch (e: Exception) {
        log.error(e) { "Error checking privileged extension: " }
        Status.Error("${e::class.java.simpleName}: ${e.message}")
      }
    }

  /**
   * Installs the given APK via the extension without any user interaction.
   *
   * @return `null` if the extension can't be used (not installed, no rights, rejects this app, no
   *   connection), so the caller can fall back to another installer. Otherwise the final state.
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
      preCheck()?.let {
        unusable(it)
        return@withContext null
      }
      mutex.withLock {
        val verifiedApi = extensionSupportsVerifiedInstall()
        var staged: File? = null
        var granted: Uri? = null
        try {
          // New extension: it hashes exactly what it writes to the session. Old extension: it
          // can't verify, so it only ever gets a private copy that was hashed while copying.
          val source: File
          if (verifiedApi) {
            source = apkFile
          } else {
            val copy = stageVerifiedCopy(apkFile, hash)
            staged = copy
            source = copy
          }
          val size = FileInputStream(source).use { it.channel.size() }
          val uri = uriFor(source)
          // The extension runs in another process and needs read access to the APK.
          context.grantUriPermission(EXTENSION_PACKAGE_NAME, uri, FLAG_GRANT_READ_URI_PERMISSION)
          granted = uri
          withServiceRetry { service, died ->
            if (!service.hasPrivilegedPermissions()) {
              unusable(Status.NotAllowed)
              null
            } else {
              installViaService(service, died, uri, packageName, state, hash, size, verifiedApi)
            }
          }
        } catch (e: CancellationException) {
          throw e
        } catch (e: BindFailedException) {
          log.error(e) { "No connection to the privileged extension: " }
          unusable(Status.Error(e.message ?: "binding failed"))
          null
        } catch (e: SecurityException) {
          log.error(e) { "Integrity check failed: " }
          InstallState.Error("Integrity check failed: ${e.message}. Not installed.", state)
        } catch (e: Exception) {
          log.error(e) { "Error installing via privileged extension: " }
          InstallState.Error("${e::class.java.simpleName} ${e.message}", state)
        } finally {
          granted?.let { context.revokeUriPermission(it, FLAG_GRANT_READ_URI_PERMISSION) }
          staged?.delete()
        }
      }
    }

  private fun uriFor(file: File): Uri =
    FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)

  private fun extensionSupportsVerifiedInstall(): Boolean =
    try {
      PackageInfoCompat.getLongVersionCode(
        context.packageManager.getPackageInfo(EXTENSION_PACKAGE_NAME, 0)
      ) >= MIN_VERIFIED_VERSION_CODE
    } catch (_: PackageManager.NameNotFoundException) {
      false
    }

  /**
   * Copies [apkFile] into an app-private directory (owner-only), checks the SHA-256 of exactly the
   * bytes copied and returns the copy.
   *
   * @throws SecurityException if the hash doesn't match (the copy is deleted).
   */
  private fun stageVerifiedCopy(apkFile: File, expectedSha256: String): File {
    val dir = File(context.cacheDir, STAGE_DIR).apply { mkdirs() }
    dir.restrictToOwner()
    dir.setExecutable(true, true)
    dir.listFiles()?.forEach { it.delete() } // leftovers of earlier runs
    val copy = File.createTempFile("apk", ".tmp", dir)
    copy.restrictToOwner()
    try {
      val actual =
        FileInputStream(apkFile).use { input ->
          FileOutputStream(copy).use { out -> copyAndHash(input, out, input.channel.size()) }
        }
      if (!sameDigest(actual, expectedSha256)) throw SecurityException("hash mismatch")
      return copy
    } catch (e: Exception) {
      copy.delete()
      throw e
    }
  }

  /**
   * Uninstalls the app via the extension without a confirmation dialog.
   *
   * @return true if the app was uninstalled. false means the caller should ask with the system
   *   dialog instead.
   */
  suspend fun uninstall(packageName: String): Boolean =
    withContext(Dispatchers.IO) {
      preCheck()?.let {
        unusable(it)
        return@withContext false
      }
      mutex.withLock {
        try {
          withServiceRetry { service, died ->
            if (!service.hasPrivilegedPermissions()) {
              unusable(Status.NotAllowed)
              false
            } else {
              deleteViaService(service, died, packageName)
            }
          }
        } catch (e: CancellationException) {
          throw e
        } catch (e: Exception) {
          log.error(e) { "Error uninstalling via privileged extension: " }
          false
        }
      }
    }

  // ------------------------------------------------------------------ install / delete

  private suspend fun installViaService(
    service: IPrivilegedService,
    died: CompletableDeferred<Unit>,
    uri: Uri,
    packageName: String,
    state: InstallStateWithInfo,
    sha256: String,
    size: Long,
    verifiedApi: Boolean,
  ): InstallState {
    val result = CompletableDeferred<Int>()
    val callback = resultCallback(result)
    val sinceMs = System.currentTimeMillis()
    try {
      if (verifiedApi) {
        service.installPackageVerified(
          uri,
          INSTALL_REPLACE_EXISTING,
          EXTENSION_PACKAGE_NAME,
          sha256,
          size,
          callback,
        )
      } else {
        service.installPackage(uri, INSTALL_REPLACE_EXISTING, EXTENSION_PACKAGE_NAME, callback)
      }
    } catch (e: RemoteException) {
      return InstallState.Error("Connecting to the privileged extension failed: ${e.message}", state)
    }
    val outcome: Int? =
      withTimeoutOrNull(INSTALL_TIMEOUT) {
        waitForOutcome(result, died) { context.isInstalledSince(packageName, sinceMs) }
      }
    return when (outcome) {
      null -> InstallState.Error("The privileged extension did not answer in time", state)
      EXTENSION_DIED ->
        InstallState.Error(
          "The privileged extension stopped working during the install (the app was not installed)",
          state,
        )
      SUCCEEDED ->
        InstallState.Installed(
          name = state.name,
          versionName = state.versionName,
          currentVersionName = state.currentVersionName,
          lastUpdated = state.lastUpdated,
          iconModel = state.iconModel,
        )
      0 -> InstallState.Error("Privileged extension is not compatible with this Android", state)
      -22 ->
        InstallState.Error("Integrity check failed: the APK does not match the repo hash. Not installed.", state)
      else ->
        InstallState.Error("Error $outcome: ${INSTALL_RETURN_CODES[outcome] ?: "Unknown"}", state)
    }
  }

  private suspend fun deleteViaService(
    service: IPrivilegedService,
    died: CompletableDeferred<Unit>,
    packageName: String,
  ): Boolean {
    val result = CompletableDeferred<Int>()
    val callback = resultCallback(result)
    try {
      service.deletePackage(packageName, 0, callback)
    } catch (e: RemoteException) {
      log.error(e) { "Connecting to the privileged extension failed: " }
      return false
    }
    val outcome: Int? =
      withTimeoutOrNull(DELETE_TIMEOUT) {
        waitForOutcome(result, died) { !isPackageInstalled(packageName) }
      }
    if (outcome != SUCCEEDED) {
      log.warn { "Uninstall of $packageName via extension: ${DELETE_RETURN_CODES[outcome] ?: outcome}" }
    }
    return outcome == SUCCEEDED
  }

  /**
   * Waits for the result of the extension. Ends early with [SUCCEEDED] if [alreadyDone] shows that
   * the work was done even though the callback did not arrive, and with [EXTENSION_DIED] if the
   * extension process stopped without a result.
   */
  private suspend fun waitForOutcome(
    result: CompletableDeferred<Int>,
    died: CompletableDeferred<Unit>,
    alreadyDone: () -> Boolean,
  ): Int {
    while (true) {
      if (result.isCompleted) return result.await()
      if (alreadyDone()) return SUCCEEDED
      if (died.isCompleted) {
        // maybe it finished right before it died
        delay(AFTER_DEATH_GRACE_MS)
        if (result.isCompleted) return result.await()
        return if (alreadyDone()) SUCCEEDED else EXTENSION_DIED
      }
      delay(POLL_INTERVAL_MS)
    }
  }

  private fun resultCallback(result: CompletableDeferred<Int>) =
    object : IPrivilegedCallback.Stub() {
      override fun handleResult(packageName: String?, returnCode: Int) {
        log.info { "Privileged extension result for $packageName: $returnCode" }
        result.complete(returnCode)
      }
    }

  private fun isPackageInstalled(packageName: String): Boolean =
    try {
      context.packageManager.getPackageInfo(packageName, 0)
      true
    } catch (_: PackageManager.NameNotFoundException) {
      false
    }

  // ------------------------------------------------------------------ explaining problems

  private fun unusable(status: Status) {
    log.warn { "Privileged extension not usable ($status), using the standard installer instead" }
    @StringRes
    val message =
      when (status) {
        Status.NotInstalled -> R.string.pref_install_method_privileged_not_installed
        Status.Disabled -> R.string.pref_install_method_privileged_disabled
        Status.NotPrivileged -> R.string.pref_install_method_privileged_not_privileged
        Status.NotAllowed -> R.string.pref_install_method_privileged_rejects_app
        else -> return // errors are only logged
      }
    // tell the user once per reason, otherwise every app in a batch would show it again
    if (!synchronized(warnedAbout) { warnedAbout.add(status.toString()) }) return
    mainHandler.post { Toast.makeText(context, message, Toast.LENGTH_LONG).show() }
  }

  /** SHA-256 over the bytes of all signing certificates, like the extension computes it. */
  private fun ownCertificateSha256(): String? =
    try {
      val pm = context.packageManager
      val signatures: Array<Signature>? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
          pm.getPackageInfo(context.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
            .signingInfo
            ?.apkContentsSigners
        } else {
          @Suppress("DEPRECATION", "PackageManagerGetSignatures")
          pm.getPackageInfo(context.packageName, PackageManager.GET_SIGNATURES).signatures
        }
      val bytes = ByteArrayOutputStream()
      signatures?.forEach { bytes.write(it.toByteArray()) }
      MessageDigest.getInstance("SHA-256").digest(bytes.toByteArray()).joinToString("") {
        "%02x".format(it)
      }
    } catch (e: Exception) {
      log.warn(e) { "Could not read own signing certificate: " }
      null
    }

  private fun yesNo(value: Boolean) = if (value) "yes" else "NO"

  /** Finds out and explains in plain text why the extension works or doesn't. */
  suspend fun diagnose(): Diagnosis =
    withContext(Dispatchers.IO) {
      val pm = context.packageManager
      val report = StringBuilder()
      fun line(text: String) = report.append(text).append('\n')

      val ownInfo = pm.getPackageInfo(context.packageName, 0)
      line(
        "F-Droid: ${context.packageName} ${ownInfo.versionName} " +
          "(${PackageInfoCompat.getLongVersionCode(ownInfo)})"
      )
      line("F-Droid signing certificate SHA-256: ${ownCertificateSha256() ?: "unknown"}")
      line("Android: ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})")
      line("")

      val extInfo =
        try {
          pm.getPackageInfo(EXTENSION_PACKAGE_NAME, 0)
        } catch (_: PackageManager.NameNotFoundException) {
          null
        }
      if (extInfo == null) {
        line("Extension ($EXTENSION_PACKAGE_NAME): NOT INSTALLED")
      } else {
        val sourceDir = extInfo.applicationInfo?.sourceDir ?: "unknown"
        line(
          "Extension: version ${extInfo.versionName} " +
            "(${PackageInfoCompat.getLongVersionCode(extInfo)})"
        )
        line("  enabled: ${yesNo(extInfo.applicationInfo?.enabled == true)}")
        line("  APK location: $sourceDir")
        line("  in a priv-app folder: ${yesNo(sourceDir.contains(PRIV_APP_DIR))}")
        line("  INSTALL_PACKAGES granted: ${yesNo(hasPermission(PERMISSION_INSTALL))}")
        line("  DELETE_PACKAGES granted: ${yesNo(hasPermission(PERMISSION_DELETE))}")
      }

      var status: Status? = preCheck()
      if (status == null) {
        val started = System.currentTimeMillis()
        status =
          try {
            withServiceRetry { service, _ ->
              line("Connection to the extension: ok (${System.currentTimeMillis() - started} ms)")
              val allowed = service.hasPrivilegedPermissions()
              line("Extension accepts F-Droid: ${yesNo(allowed)}")
              if (allowed) Status.Ready else Status.NotAllowed
            }
          } catch (e: CancellationException) {
            throw e
          } catch (e: Exception) {
            line("Connection to the extension: FAILED (${e.message})")
            Status.Error("${e::class.java.simpleName}: ${e.message}")
          }
      }
      line("")
      line("Result: ${status::class.java.simpleName}")
      line(hintFor(status))
      Diagnosis(status, report.toString().trimEnd())
    }

  private fun hintFor(status: Status): String =
    when (status) {
      Status.Ready ->
        "Everything is fine. The extension can install and uninstall apps for F-Droid."
      Status.NotInstalled ->
        "Install the extension, e.g. with the Magisk module built by this project, then reboot."
      Status.Disabled -> "Enable the extension in the Android app settings (App info)."
      Status.NotPrivileged ->
        "The extension has no system rights. It must be a system app in a priv-app folder " +
          "together with its permission file " +
          "(privapp-permissions-org.fdroid.fdroid.privileged.xml). " +
          "Flash the Magisk module of this project and reboot."
      Status.NotAllowed ->
        if (context.packageName != "org.fdroid.fdroid") {
          "The extension only accepts the package org.fdroid.fdroid, but this build is " +
            "${context.packageName}. Use the full release build, not a debug or other variant."
        } else {
          "The extension does not trust the signing certificate of this F-Droid (see SHA-256 " +
            "above). The official extension only trusts the official F-Droid certificate. Flash " +
            "the extension built together with this app (same key), remove other F-Droid " +
            "extension modules, then reboot."
        }
      is Status.Error ->
        "Could not talk to the extension: ${status.msg}. Reboot the phone and try again. " +
          "If it keeps failing, send this report."
    }
}
