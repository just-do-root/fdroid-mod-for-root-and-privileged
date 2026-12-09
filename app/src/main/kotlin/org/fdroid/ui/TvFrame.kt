package org.fdroid.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp

/** Text is read from the sofa, so it is a bit bigger on TV. */
internal const val TV_FONT_SCALE = 1.15f

/**
 * Adaptation for Android TV (only used in the TV build): slightly bigger text and a margin around
 * the content, because TVs can cut off the edges of the picture (overscan).
 */
@Composable
internal fun TvFrame(content: @Composable () -> Unit) {
  val density = LocalDensity.current
  CompositionLocalProvider(
    LocalDensity provides Density(density.density, density.fontScale * TV_FONT_SCALE)
  ) {
    Box(Modifier.fillMaxSize().padding(horizontal = 48.dp, vertical = 27.dp)) { content() }
  }
}
