package org.fdroid.install

import kotlin.test.assertEquals
import kotlin.test.assertNull
import org.junit.Test

class MicroGReTest {

  private val companion = "com.android.vending"
  private val renamed = "org.example.microg.companion"
  private val evil = "org.evil.fake.installer"

  @Test
  fun microGFlavorOnlyUsesTheCompanionThatIsNewEnough() {
    val trustAll: (String) -> Boolean = { true }
    assertEquals(
      companion,
      chooseInstallerPackage(MicroGFlavor.MicroG, listOf(companion), true, trustAll),
    )
    assertNull(chooseInstallerPackage(MicroGFlavor.MicroG, listOf(companion), false, trustAll))
    assertNull(chooseInstallerPackage(MicroGFlavor.MicroG, emptyList(), true, trustAll))
    // the old behaviour stays: other packages never get the request with the plain microG method
    assertNull(chooseInstallerPackage(MicroGFlavor.MicroG, listOf(renamed), true, trustAll))
  }

  @Test
  fun microGReFlavorPrefersTheCompanion() {
    assertEquals(
      companion,
      chooseInstallerPackage(MicroGFlavor.MicroGRe, listOf(renamed, companion), true) { true },
    )
  }

  @Test
  fun microGReFlavorAcceptsAnotherPackageOnlyIfSignedLikeMicroGRe() {
    val trusted: (String) -> Boolean = { it == renamed }
    assertEquals(
      renamed,
      chooseInstallerPackage(MicroGFlavor.MicroGRe, listOf(evil, renamed), false, trusted),
    )
    assertNull(chooseInstallerPackage(MicroGFlavor.MicroGRe, listOf(evil), false, trusted))
    // an old Companion does not count, and a stranger with the same action is never trusted
    assertNull(chooseInstallerPackage(MicroGFlavor.MicroGRe, listOf(companion, evil), false, trusted))
  }

  @Test
  fun microGReFlavorDoesNotAskForTrustOfTheCompanion() {
    val asked = mutableListOf<String>()
    chooseInstallerPackage(MicroGFlavor.MicroGRe, listOf(companion), true) {
      asked += it
      false
    }
    assertEquals(emptyList(), asked)
  }

  @Test
  fun statusSaysWhatIsMissing() {
    assertEquals(MicroGReStatus.Ready, microGReStatus(companion, microGReInstalled = false))
    assertEquals(MicroGReStatus.Ready, microGReStatus(renamed, microGReInstalled = true))
    assertEquals(MicroGReStatus.MicroGReNotInstalled, microGReStatus(null, microGReInstalled = false))
    assertEquals(MicroGReStatus.NoInstaller, microGReStatus(null, microGReInstalled = true))
  }
}
