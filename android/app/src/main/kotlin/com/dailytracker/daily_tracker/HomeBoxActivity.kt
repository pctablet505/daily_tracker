package com.dailytracker.daily_tracker

import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterActivityLaunchConfigs.BackgroundMode
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.time.LocalDate

/**
 * A see-through window over the home screen with only the box of one habit in it (`homeBox` in
 * main.dart). It has its own task, so closing it leads back to the home screen, not to the app.
 */
class HomeBoxActivity : FlutterActivity() {
  /** Android stopped the app while this window was open, and now brings the window back. */
  private var again = false

  private val router = HomeBoxRouter()
  private var channel: MethodChannel? = null
  private var lockListener: SharedPreferences.OnSharedPreferenceChangeListener? = null

  override fun onCreate(savedInstanceState: Bundle?) {
    again = savedInstanceState != null
    val locked = HomeDay.isLocked(this)
    syncSecureWindow(locked)
    router.setInitial(targetFrom(intent))
    super.onCreate(savedInstanceState)
    if (locked) {
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) HomeList.drawSoon(applicationContext)
      finish()
      return
    }
    lockListener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
      if (key == HomeDay.LOCK_SETTING && HomeDay.isLocked(this)) {
        runOnUiThread { closeIfLocked() }
      }
    }.also {
      getSharedPreferences(HomeDay.SETTINGS, MODE_PRIVATE)
        .registerOnSharedPreferenceChangeListener(it)
    }
  }

  override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
    super.configureFlutterEngine(flutterEngine)
    channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).apply {
      setMethodCallHandler { call, result ->
        when (call.method) {
          "ready" -> result.success(router.onDartReady()?.toMap())
          "closing" -> {
            router.onDartClosing()
            result.success(null)
          }
          else -> result.notImplemented()
        }
      }
    }
  }

  override fun onStart() {
    syncSecureWindow(HomeDay.isLocked(this))
    super.onStart()
    closeIfLocked()
  }

  override fun onResume() {
    super.onResume()
    closeIfLocked()
  }

  override fun onStop() {
    super.onStop()
    router.left = true
    closeIfLocked()
  }

  override fun onDestroy() {
    lockListener?.let {
      getSharedPreferences(HomeDay.SETTINGS, MODE_PRIVATE)
        .unregisterOnSharedPreferenceChangeListener(it)
    }
    lockListener = null
    channel?.setMethodCallHandler(null)
    channel = null
    super.onDestroy()
  }

  override fun getDartEntrypointFunctionName() = "homeBox"

  override fun getDartEntrypointArgs(): List<String> {
    val habit = intent?.getStringExtra(EXTRA_HABIT)
    val day = intent?.getStringExtra(EXTRA_DAY)?.let {
      try {
        HomeDay.ofTap(LocalDate.parse(it)).toString()
      } catch (_: Exception) {
        null
      }
    }
    return listOfNotNull(
      habit,
      day,
      if (again) "again" else null,
    )
  }

  override fun getBackgroundMode() = BackgroundMode.transparent

  /** A line was tapped while a box was still open: route cleanly without killing the activity. */
  override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    if (closeIfLocked()) return
    val incoming = targetFrom(intent) ?: return
    if (isFinishing || isDestroyed) {
      relaunch(intent)
      return
    }
    when (router.onNewTarget(incoming, locked = HomeDay.isLocked(this))) {
      NewIntentDecision.Ignore -> return
      NewIntentDecision.CloseLocked -> {
        closeIfLocked()
        return
      }
      NewIntentDecision.Relaunch -> {
        relaunch(intent)
        return
      }
      is NewIntentDecision.DeliverNow -> {
        setIntent(intent)
        val ch = channel
        if (ch == null) {
          handleOpenResult(incoming, intent, accepted = false)
          return
        }
        ch.invokeMethod("open", incoming.toMap(), openResultCallback(
          onAccepted = { handleOpenResult(incoming, intent, accepted = true) },
          onRejected = { handleOpenResult(incoming, intent, accepted = false) },
        ))
      }
      is NewIntentDecision.QueueUntilReady -> {
        setIntent(intent)
      }
    }
  }

  private fun relaunch(intent: Intent) {
    if (!isFinishing) finish()
    applicationContext.startActivity(Intent(intent).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
  }

  private fun handleOpenResult(delivered: BoxTarget, intent: Intent, accepted: Boolean) {
    when (
      router.onOpenResult(
        delivered,
        accepted = accepted,
        locked = HomeDay.isLocked(this),
        finishing = isFinishing || isDestroyed,
      )
    ) {
      OpenDeliveryOutcome.Accepted, OpenDeliveryOutcome.Ignore -> return
      OpenDeliveryOutcome.CloseLocked -> closeIfLocked()
      OpenDeliveryOutcome.Relaunch -> relaunch(intent)
    }
  }

  private fun syncSecureWindow(locked: Boolean) {
    if (locked) {
      window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
    } else {
      window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
    }
  }

  private fun closeIfLocked(): Boolean {
    val locked = HomeDay.isLocked(this)
    if (!isDestroyed) syncSecureWindow(locked)
    if (locked && !isFinishing) {
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) HomeList.drawSoon(applicationContext)
      finish()
    }
    return locked
  }

  companion object {
    const val CHANNEL = "daily_tracker/home_box"
    const val EXTRA_HABIT = "habit"
    const val EXTRA_DAY = "day"

    /** In place of a habit: ask which of the habits to stay clear of slipped. */
    const val WHICH_SLIPPED = ""

    fun intent(context: Context, habit: String, day: String): Intent =
      Intent(context, HomeBoxActivity::class.java)
        .putExtra(EXTRA_HABIT, habit)
        .putExtra(EXTRA_DAY, day)
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

    internal fun targetFrom(intent: Intent?): BoxTarget? {
      if (intent == null) return null
      val habit = intent.getStringExtra(EXTRA_HABIT) ?: return null
      val rawDay = intent.getStringExtra(EXTRA_DAY) ?: return null
      val day = try {
        HomeDay.ofTap(LocalDate.parse(rawDay)).toString()
      } catch (_: Exception) {
        return null
      }
      return BoxTarget(intent.action, habit, day)
    }
  }
}

/** Target opened in [HomeBoxActivity], normalized to the tap's resolved calendar day. */
internal data class BoxTarget(
  val action: String?,
  val habit: String,
  val day: String,
) {
  fun toMap(): Map<String, String> = mapOf("habit" to habit, "day" to day)
}

/** What [HomeBoxRouter.onNewTarget] asks [HomeBoxActivity] to do. */
internal sealed interface NewIntentDecision {
  data object Ignore : NewIntentDecision
  data object CloseLocked : NewIntentDecision
  data object Relaunch : NewIntentDecision
  data class DeliverNow(val target: BoxTarget) : NewIntentDecision
  data class QueueUntilReady(val target: BoxTarget) : NewIntentDecision
}

/** What [HomeBoxRouter.onOpenResult] asks [HomeBoxActivity] to do after `"open"` finishes. */
internal enum class OpenDeliveryOutcome {
  Accepted,
  Relaunch,
  CloseLocked,
  Ignore,
}

/** Translates Dart's MethodChannel response for `"open"` into accepted vs rejected callbacks. */
internal fun openResultCallback(
  onAccepted: () -> Unit = {},
  onRejected: () -> Unit,
): MethodChannel.Result = object : MethodChannel.Result {
  override fun success(result: Any?) {
    if (result == true) onAccepted() else onRejected()
  }

  override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
    onRejected()
  }

  override fun notImplemented() {
    onRejected()
  }
}

/**
 * Coordinates duplicate-tap suppression, lock checks, and MethodChannel delivery/queuing for
 * [HomeBoxActivity.onNewIntent] without tearing down and restarting the activity.
 */
internal class HomeBoxRouter(initial: BoxTarget? = null) {
  var current: BoxTarget? = initial
    private set

  /** It is out of sight, or was: the app may have saved something newer for this habit since. */
  var left: Boolean = false

  var dartReady: Boolean = false
    private set

  var closing: Boolean = false
    private set

  var pending: BoxTarget? = null
    private set

  fun setInitial(target: BoxTarget?) {
    current = target
  }

  /** Called when Dart invokes `"ready"` on the MethodChannel; returns any queued target once. */
  fun onDartReady(): BoxTarget? {
    dartReady = true
    val queued = pending
    pending = null
    return queued
  }

  /** Called when Dart invokes `"closing"` on the MethodChannel and will no longer accept targets. */
  fun onDartClosing() {
    closing = true
    pending = null
  }

  fun onNewTarget(incoming: BoxTarget, locked: Boolean): NewIntentDecision {
    if (locked) return NewIntentDecision.CloseLocked
    if (closing) return NewIntentDecision.Relaunch
    // A quick second tap on the same line, whose box is only just opening or already open.
    if (!left && incoming == current) return NewIntentDecision.Ignore
    current = incoming
    left = false
    return if (dartReady) {
      pending = null
      NewIntentDecision.DeliverNow(incoming)
    } else {
      pending = incoming
      NewIntentDecision.QueueUntilReady(incoming)
    }
  }

  fun onOpenResult(
    delivered: BoxTarget,
    accepted: Boolean,
    locked: Boolean,
    finishing: Boolean = false,
  ): OpenDeliveryOutcome {
    if (locked) return OpenDeliveryOutcome.CloseLocked
    if (delivered != current) return OpenDeliveryOutcome.Ignore
    if (finishing) return OpenDeliveryOutcome.Relaunch
    if (accepted) return OpenDeliveryOutcome.Accepted
    return OpenDeliveryOutcome.Relaunch
  }
}
