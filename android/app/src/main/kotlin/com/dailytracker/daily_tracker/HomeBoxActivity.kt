package com.dailytracker.daily_tracker

import android.content.Context
import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterActivityLaunchConfigs.BackgroundMode
import java.time.LocalDate

/**
 * A see-through window over the home screen with only the box of one habit in it (`homeBox` in
 * main.dart). It has its own task, so closing it leads back to the home screen, not to the app.
 */
class HomeBoxActivity : FlutterActivity() {
  /** Android stopped the app while this window was open, and now brings the window back. */
  private var again = false

  /** It is out of sight, or was: the app may have saved something newer for this habit since. */
  private var left = false

  override fun onCreate(savedInstanceState: Bundle?) {
    again = savedInstanceState != null
    super.onCreate(savedInstanceState)
  }

  override fun onStop() {
    super.onStop()
    left = true
  }

  override fun getDartEntrypointFunctionName() = "homeBox"

  override fun getDartEntrypointArgs() = listOfNotNull(
    intent.getStringExtra(EXTRA_HABIT),
    intent.getStringExtra(EXTRA_DAY)?.let { HomeDay.ofTap(LocalDate.parse(it)).toString() },
    if (again) "again" else null,
  )

  override fun getBackgroundMode() = BackgroundMode.transparent

  /** A line was tapped while a box was still open behind the home screen: a new one takes its place. */
  override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    // A quick second tap on the same line, whose box is only just opening.
    if (!left &&
      intent.getStringExtra(EXTRA_HABIT) == this.intent.getStringExtra(EXTRA_HABIT) &&
      intent.getStringExtra(EXTRA_DAY) == this.intent.getStringExtra(EXTRA_DAY)
    ) return
    finish()
    startActivity(intent)
  }

  companion object {
    const val EXTRA_HABIT = "habit"
    const val EXTRA_DAY = "day"

    /** In place of a habit: ask which of the habits to stay clear of slipped. */
    const val WHICH_SLIPPED = ""

    fun intent(context: Context, habit: String, day: String): Intent =
      Intent(context, HomeBoxActivity::class.java)
        .putExtra(EXTRA_HABIT, habit)
        .putExtra(EXTRA_DAY, day)
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
  }
}
