package com.ecom.ecom_mobile

import android.app.Activity
import android.graphics.Color
import android.os.Bundle
import android.view.SurfaceView
import android.view.View
import android.widget.FrameLayout

/**
 * External-display preview surface (proof-of-concept).
 *
 * Declared landscape in the manifest, so it fills a 1920x1080 monitor
 * instead of being letterboxed the way the portrait-locked MainActivity
 * is. Currently renders a solid colour plus a SurfaceView; the camera
 * preview target gets attached to that SurfaceView once camera_android is
 * patched to accept a second output surface.
 */
class PreviewActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val root = FrameLayout(this)
        root.setBackgroundColor(Color.parseColor("#667EEA"))
        val surface = SurfaceView(this)
        root.addView(
            surface,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT,
            ),
        )
        root.systemUiVisibility =
            View.SYSTEM_UI_FLAG_FULLSCREEN or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
        setContentView(root)
    }
}
