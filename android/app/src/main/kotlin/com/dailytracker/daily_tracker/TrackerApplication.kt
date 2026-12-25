package com.dailytracker.daily_tracker

import android.app.Application
import android.content.SharedPreferences
import android.os.Build
import android.os.FileObserver
import androidx.annotation.RequiresApi
import io.flutter.embedding.android.FlutterFragmentActivity

class TrackerApplication : Application() {
  /**
   * The number Flutter gives the app's page, taken here so that it is always the first one. When Android has closed the
   * app in the background, it brings the page back by this number. Drawing the home-screen list takes numbers too: when
   * that came first, the page got another one and stayed blank.
   */
  @Suppress("unused")
  private val pageNumber = FlutterFragmentActivity.FRAGMENT_CONTAINER_ID

  // Both are only held weakly by Android, so they are kept here.
  private var data: FileObserver? = null
  private var settings: SharedPreferences.OnSharedPreferenceChangeListener? = null

  override fun onCreate() {
    super.onCreate()
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) keepHomeListRight()
  }

  /**
   * Draws the home-screen list again after anything in this app writes a habit or a day: a screen,
   * a box opened from the list, a restore, a reminder's Done button. Those run in different Flutter
   * engines; the database file is the one place they all go through.
   */
  @RequiresApi(Build.VERSION_CODES.S)
  private fun keepHomeListRight() {
    val folder = getDatabasePath(HomeDay.DATABASE).parentFile!!.apply { mkdirs() }
    data = object : FileObserver(folder, MODIFY) {
      override fun onEvent(event: Int, path: String?) {
        // Also the journal beside it, which is where a write ends.
        if (path?.startsWith(HomeDay.DATABASE) == true) HomeList.drawSoon(this@TrackerApplication)
      }
    }.also { it.startWatching() }

    settings = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
      if (key == HomeDay.LOCK_SETTING) HomeList.drawSoon(this)
    }.also { getSharedPreferences(HomeDay.SETTINGS, MODE_PRIVATE).registerOnSharedPreferenceChangeListener(it) }
  }
}
