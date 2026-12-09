/*
 * The microG install request (intent action, package check, helper activity) follows the
 * MicroGInstaller of Aurora Store 4.8.4, Copyright (C) 2021 Rahul Kumar Patel, licensed under the
 * GNU General Public License, version 2 or later.
 */
package org.fdroid.install

import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.ResolveInfo
import android.net.Uri
import androidx.core.content.FileProvider
import androidx.core.content.pm.PackageInfoCompat
import dagger.hilt.android.qualifiers.ApplicationContext
import java.io.File
import javax.inject.Inject
import javax.inject.Singleton
import kotlin.time.Duration.Companion.minutes
import kotlin.time.Duration.Companion.seconds
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import mu.KotlinLogging

/**
 * Installs apps by sending them to the installer of microG Companion (package `com.android.vending`,
 * activity `org.microg.vending.installer.AppInstallActivity`).
 *
 * The same installer is used for "microG RE" ([MicroGFlavor.MicroGRe]): the GmsCore of microG RE
 * (`app.revanced.android.gms`) has no installer of its own, it comes with the Companion.
 *
 * microG does not report back whether the install worked, so we check the package manager.
 */
@Singleton
class MicroGInstaller @Inject constructor(@param:ApplicationContext private val context: Context) {

  private val log = KotlinLogging.logger {}

  companion object {
    const val PACKAGE_NAME_PLAY_STORE = MICROG_COMPANION_PACKAGE
    const val ACTION_INSTALL_PACKAGE = "org.microg.vending.action.INSTALL_PACKAGE"
    private const val VERSION_CODE_MICROG_COMPANION_MIN = 84022620L
    private const val MICROG_INSTALL_ACTIVITY = "org.microg.vending.installer.AppInstallActivity"

    private val START_TIMEOUT = 10.seconds
    private val ACTIVITY_TIMEOUT = 5.minutes
    private val VERIFY_TIMEOUT_AFTER_OK = 3.minutes
    private val VERIFY_TIMEOUT_AFTER_CANCEL = 10.seconds

    /** Completed by [MicroGInstallActivity] when it was started. */
    @Volatile internal var started: CompletableDeferred<Unit>? = null

    /** Completed by [MicroGInstallActivity] with the result code of microG's activity. */
    @Volatile internal var result: CompletableDeferred<Int>? = null

    fun buildMicroGInstallIntent(
      uris: ArrayList<Uri>,
      targetPackage: String = PACKAGE_NAME_PLAY_STORE,
    ): Intent =
      Intent(ACTION_INSTALL_PACKAGE).apply {
        setPackage(targetPackage)
        setType("application/vnd.android.package-archive")
        putExtra(Intent.EXTRA_STREAM, uris)
      }
  }

  /** True if microG Companion with its installer activity is installed. */
  fun isAvailable(): Boolean = findInstaller(MicroGFlavor.MicroG) != null

  /** Tells if the "microG RE" method can be used and, if not, why. */
  fun checkMicroGRe(): MicroGReStatus =
    microGReStatus(findInstaller(MicroGFlavor.MicroGRe), isMicroGReInstalled())

  /** @return the package that gets the install request or `null`, see [chooseInstallerPackage] */
  private fun findInstaller(flavor: MicroGFlavor): String? =
    chooseInstallerPackage(
      flavor = flavor,
      candidates = installerCandidates(),
      companionVersionOk = isCompanionNewEnough(),
      signedLikeMicroGRe = ::isSignedLikeMicroGRe,
    )

  private fun isCompanionNewEnough(): Boolean =
    try {
      val info = context.packageManager.getPackageInfo(MICROG_COMPANION_PACKAGE, 0)
      PackageInfoCompat.getLongVersionCode(info) >= VERSION_CODE_MICROG_COMPANION_MIN
    } catch (_: PackageManager.NameNotFoundException) {
      false
    }

  /** Packages that have microG's installer activity. */
  private fun installerCandidates(): List<String> {
    val pm = context.packageManager
    val direct =
      listOf(MICROG_COMPANION_PACKAGE).filter {
        pm.resolveActivity(Intent().setClassName(it, MICROG_INSTALL_ACTIVITY), 0) != null
      }
    val request = Intent(ACTION_INSTALL_PACKAGE).setType("application/vnd.android.package-archive")
    val resolved: List<ResolveInfo> =
      try {
        @Suppress("DEPRECATION") pm.queryIntentActivities(request, 0)
      } catch (e: Exception) {
        log.warn(e) { "Could not query microG installers: " }
        emptyList()
      }
    val byAction =
      resolved
        .mapNotNull { it.activityInfo }
        .filter { it.name == MICROG_INSTALL_ACTIVITY }
        .map { it.packageName }
    return (direct + byAction).distinct()
  }

  private fun isInstalled(packageName: String): Boolean =
    try {
      context.packageManager.getPackageInfo(packageName, 0)
      true
    } catch (_: PackageManager.NameNotFoundException) {
      false
    }

  private fun isMicroGReInstalled(): Boolean = MICROG_RE_GMS_PACKAGES.any { isInstalled(it) }

  /** Same signing key as an installed microG RE, so the package is as trustworthy as microG RE. */
  private fun isSignedLikeMicroGRe(packageName: String): Boolean =
    MICROG_RE_GMS_PACKAGES.any { gms ->
      isInstalled(gms) &&
        context.packageManager.checkSignatures(gms, packageName) == PackageManager.SIGNATURE_MATCH
    }

  /**
   * @return `null` if microG Companion can't be used, so the caller can fall back to another
   *   installer. Otherwise the final install state.
   */
  suspend fun install(
    apkFile: File,
    packageName: String,
    expectedSha256: String,
    state: InstallStateWithInfo,
    flavor: MicroGFlavor = MicroGFlavor.MicroG,
  ): InstallState? =
    withContext(Dispatchers.IO) {
      val installerPackage = findInstaller(flavor)
      if (installerPackage == null) {
        log.warn { "microG installer ($flavor) not available, falling back to other installer..." }
        return@withContext null
      }
      // The other app reads the file later, so at least check it right before we hand it over.
      val verified =
        try {
          val expected = normalizeSha256(expectedSha256)
          expected != null && sameDigest(apkFile.sha256Hex(), expected)
        } catch (e: Exception) {
          log.error(e) { "Could not verify $apkFile: " }
          false
        }
      if (!verified) {
        return@withContext InstallState.Error(
          "Integrity check failed: the APK does not match the hash from the repo. Not installed.",
          state,
        )
      }
      val uri =
        try {
          FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", apkFile)
        } catch (e: Exception) {
          log.error(e) { "Could not create URI for $apkFile: " }
          return@withContext InstallState.Error("${e::class.java.simpleName} ${e.message}", state)
        }
      context.grantUriPermission(installerPackage, uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)

      val sinceMs = System.currentTimeMillis()
      val startedSignal = CompletableDeferred<Unit>()
      val resultSignal = CompletableDeferred<Int>()
      started = startedSignal
      result = resultSignal
      try {
        MicroGInstallActivity.start(context, arrayListOf(uri), installerPackage)
        if (withTimeoutOrNull(START_TIMEOUT) { startedSignal.await() } == null) {
          return@withContext InstallState.Error(
            "Could not open the microG installer. Starting it from the background may be blocked, " +
              "keep F-Droid open and try again.",
            state,
          )
        }
        val resultCode = withTimeoutOrNull(ACTIVITY_TIMEOUT) { resultSignal.await() }
        log.info { "microG installer activity returned: $resultCode" }
        val verifyTimeout =
          if (resultCode == null || resultCode == android.app.Activity.RESULT_CANCELED) {
            VERIFY_TIMEOUT_AFTER_CANCEL
          } else {
            VERIFY_TIMEOUT_AFTER_OK
          }
        val installed =
          withTimeoutOrNull(verifyTimeout) {
            while (!context.isInstalledSince(packageName, sinceMs)) delay(1000)
            true
          } ?: false
        if (installed) {
          InstallState.Installed(
            name = state.name,
            versionName = state.versionName,
            currentVersionName = state.currentVersionName,
            lastUpdated = state.lastUpdated,
            iconModel = state.iconModel,
          )
        } else {
          InstallState.Error("microG did not install the app (cancelled or failed)", state)
        }
      } catch (e: Exception) {
        log.error(e) { "Error installing via microG: " }
        InstallState.Error("${e::class.java.simpleName} ${e.message}", state)
      } finally {
        started = null
        result = null
        context.revokeUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
      }
    }
}
