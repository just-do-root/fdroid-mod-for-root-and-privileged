package org.fdroid.install

/** Which family of microG builds may receive the install request. */
enum class MicroGFlavor {
  /** microG Companion (package `com.android.vending`). */
  MicroG,
  /**
   * microG RE (Morphe/ReVanced GmsCore fork). Its GmsCore has no installer, the installer is part
   * of the Companion. So this also accepts a Companion of microG RE under another package name, if
   * it is signed with the same key as the installed microG RE.
   */
  MicroGRe,
}

/** What the settings tell the user about the "microG RE" install method. */
enum class MicroGReStatus {
  Ready,
  MicroGReNotInstalled,
  NoInstaller,
}

internal const val MICROG_COMPANION_PACKAGE = "com.android.vending"

/** Package names of the GmsCore of microG RE. They are the trust anchor of the "microG RE" method. */
internal val MICROG_RE_GMS_PACKAGES = listOf("app.revanced.android.gms")

/**
 * Picks the package that gets the install request, or `null` if there is none.
 *
 * @param candidates packages that have microG's installer activity
 * @param companionVersionOk the Companion (package [MICROG_COMPANION_PACKAGE]) is new enough
 * @param signedLikeMicroGRe tells if a package has the same signing key as the installed microG RE
 */
internal fun chooseInstallerPackage(
  flavor: MicroGFlavor,
  candidates: List<String>,
  companionVersionOk: Boolean,
  signedLikeMicroGRe: (String) -> Boolean,
): String? {
  val companion = MICROG_COMPANION_PACKAGE.takeIf { it in candidates && companionVersionOk }
  if (flavor == MicroGFlavor.MicroG) return companion
  return companion
    ?: candidates.firstOrNull { it != MICROG_COMPANION_PACKAGE && signedLikeMicroGRe(it) }
}

internal fun microGReStatus(installerPackage: String?, microGReInstalled: Boolean): MicroGReStatus =
  when {
    installerPackage != null -> MicroGReStatus.Ready
    !microGReInstalled -> MicroGReStatus.MicroGReNotInstalled
    else -> MicroGReStatus.NoInstaller
  }
