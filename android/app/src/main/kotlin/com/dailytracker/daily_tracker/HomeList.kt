package com.dailytracker.daily_tracker

import android.app.AlarmManager
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.database.sqlite.SQLiteException
import android.os.Build
import android.os.Bundle
import android.os.Process
import android.os.SystemClock
import android.util.Log
import android.view.View
import android.widget.RemoteViews
import androidx.annotation.RequiresApi
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZonedDateTime
import java.time.format.TextStyle
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Today's habits on the phone's home screen (Android 12 and newer, where a list there can hold real
 * tick boxes: the home screen draws the tick itself, before this app has even started).
 */
@RequiresApi(Build.VERSION_CODES.S)
object HomeList {
  const val EXTRA_HABIT = "habit"
  const val EXTRA_DAY = "day"
  const val ACTION_MIDNIGHT = ACTION_HOME_LIST_MIDNIGHT
  const val ACTION_ROW_TAP = ACTION_HOME_LIST_ROW_TAP

  /** More lines than anyone has; a list too big to send would stop the app. */
  private const val MAX_ROWS = 150

  private const val TEN_MINUTES = 10 * 60 * 1000L

  /** One write touches the database file several times. */
  private const val AFTER_WRITES = 100L

  /** Longer than the time between two taps of someone going down the list. */
  private const val AFTER_TAPS = 2000L
  private const val JUST_STARTED = 1500L

  /** One at a time and in order, so a list drawn later never holds older data. */
  private val worker = Executors.newSingleThreadScheduledExecutor()

  private var shown: HomeDay? = null
  private var afterWrites: ScheduledFuture<*>? = null
  private val redrawScheduler = TickRedrawScheduler(
    scheduleTask = { delayMs, task ->
      val future = worker.schedule(task, delayMs, TimeUnit.MILLISECONDS)
      TickRedrawScheduler.Cancellable { future.cancel(false) }
    },
    delayMs = AFTER_TAPS,
  )

  fun provider(context: Context) = ComponentName(context, HomeListReceiver::class.java)

  fun isPlaced(context: Context) =
    AppWidgetManager.getInstance(context).getAppWidgetIds(provider(context)).isNotEmpty()

  /** One of the names of HomeListState in lib/services/home_list.dart. */
  fun state(context: Context) = when {
    isPlaced(context) -> "placed"
    AppWidgetManager.getInstance(context).isRequestPinAppWidgetSupported -> "absent"
    else -> "unsupported"
  }

  /** The home screen's own question whether to add the list, showing today's as it will look. */
  fun offer(context: Context) {
    val app = context.applicationContext
    worker.execute {
      val preview = Bundle()
      try {
        preview.putParcelable(
          AppWidgetManager.EXTRA_APPWIDGET_PREVIEW,
          // A picture only: a tap on it must not tick anything.
          views(app, HomeDay.read(app, LocalDate.now()), live = false),
        )
      } catch (e: SQLiteException) {
        Log.w("HomeList", "Offered without a picture", e)
      }
      AppWidgetManager.getInstance(app).requestPinAppWidget(provider(app), preview, null)
    }
  }

  /** Draws the list now, then calls [done]. */
  fun drawNow(context: Context, done: () -> Unit) {
    val app = context.applicationContext
    worker.execute {
      val finishOnce = once(done)
      try {
        draw(app)
      } finally {
        redrawScheduler.onDrawn()
        finishOnce()
      }
    }
  }

  /** Something wrote to the database or the settings: draws once it pauses, if the list is different. */
  fun drawSoon(context: Context) {
    val app = context.applicationContext
    worker.execute {
      afterWrites?.cancel(false)
      afterWrites = worker.schedule({ draw(app, ifChanged = true) }, AFTER_WRITES, TimeUnit.MILLISECONDS)
    }
  }

  /**
   * Saves a tap on a tick box, which the home screen has already ticked, and calls [done].
   *
   * Drawing the list cancels a tap whose finger is down at that moment. Right after a tap no finger
   * is back yet. But when this tap had to start the app first, the next one may be under way, or
   * waiting behind it: then the list, and with it the count, follows once the taps have stopped.
   *
   * A list that still shows a day long over only turns: its tick boxes say nothing about today.
   */
  fun tick(
    context: Context,
    habit: String,
    day: LocalDate,
    on: Boolean,
    now: ZonedDateTime = ZonedDateTime.now(),
    done: () -> Unit,
  ) {
    val app = context.applicationContext
    worker.execute {
      val finishOnce = once(done)
      var deferred = false
      try {
        val saved = HomeDay.ofTap(day, now) == day && HomeDay.setTick(app, habit, day, on)
        val upToDate = saved && day == LocalDate.now()
        val running = SystemClock.uptimeMillis() - Process.getStartUptimeMillis()
        if (upToDate && running < JUST_STARTED) {
          drawAfterTaps(app, finishOnce)
          deferred = true
        } else {
          draw(app)
        }
      } catch (e: Exception) {
        Log.e("HomeList", "A tap was not saved", e)
        draw(app) // Takes the tick off again.
      } finally {
        if (!deferred) {
          redrawScheduler.onDrawn()
          finishOnce()
        }
      }
    }
  }

  private fun drawAfterTaps(context: Context, done: () -> Unit) {
    shown = HomeDay.read(context, LocalDate.now()) // So that the write just made does not draw it.
    redrawScheduler.defer(draw = { draw(context) }, done = done)
  }

  private fun draw(context: Context, ifChanged: Boolean = false) {
    try {
      if (isPlaced(context)) drawPlaced(context, ifChanged)
    } catch (e: Exception) {
      Log.e("HomeList", "The list could not be drawn", e)
    }
  }

  private fun drawPlaced(context: Context, ifChanged: Boolean) {
    val today = try {
      HomeDay.read(context, LocalDate.now())
    } catch (e: SQLiteException) {
      Log.e("HomeList", "The habits could not be read", e)
      HomeDay(LocalDate.now(), unreadable = true)
    }
    if (ifChanged && today == shown) return
    AppWidgetManager.getInstance(context).updateAppWidget(provider(context), views(context, today))
    shown = today
    drawAgainAtMidnight(context, today.day)
    redrawScheduler.onDrawn()
  }

  /**
   * Android lets an app without the exact-alarm permission ask for a window of ten minutes at the
   * shortest. The phone is not woken: a list nobody sees can wait until the screen is on.
   */
  private fun drawAgainAtMidnight(context: Context, today: LocalDate) {
    val midnight = today.plusDays(1).atStartOfDay(ZoneId.systemDefault()).toInstant().toEpochMilli()
    val intent = Intent(context, HomeListReceiver::class.java).setAction(ACTION_MIDNIGHT)
    context.getSystemService(AlarmManager::class.java).setWindow(
      AlarmManager.RTC,
      midnight,
      TEN_MINUTES,
      PendingIntent.getBroadcast(
        context,
        1,
        intent,
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
      ),
    )
  }

  private fun views(
    context: Context,
    d: HomeDay,
    live: Boolean = true,
  ) = RemoteViews(context.packageName, R.layout.home_list).apply {
    setTextViewText(R.id.title, d.day.dayOfWeek.getDisplayName(TextStyle.FULL, Locale.ENGLISH))
    setTextViewText(R.id.left, left(d))

    val message = when {
      d.locked -> "App Lock is on, so the names stay hidden here. Tap to open."
      d.unreadable -> "Your habits could not be loaded. Tap to open the app."
      !d.hasHabits -> "No habits yet. Tap to add some."
      d.rows.isEmpty() -> "Nothing planned today."
      else -> null
    }
    setViewVisibility(R.id.rows, if (message == null) View.VISIBLE else View.GONE)
    setViewVisibility(R.id.message, if (message == null) View.GONE else View.VISIBLE)
    setTextViewText(R.id.message, message)

    val rows = RemoteViews.RemoteCollectionItems.Builder().setHasStableIds(true).setViewTypeCount(2)
    if (!d.locked) for (r in d.rows.take(MAX_ROWS)) rows.addItem(r.key, row(context, r, d.day))
    setRemoteAdapter(R.id.rows, rows.build())

    // Says how many habits to avoid and how many slipped, never which; hidden while App Lock is on.
    val avoidText = avoidRowText(d)
    setViewVisibility(R.id.avoid, if (avoidText == null) View.GONE else View.VISIBLE)
    if (avoidText != null) {
      setTextViewText(R.id.avoid_what, avoidText.first)
      setTextViewText(R.id.avoid_so_far, avoidText.second)
    }

    if (!live) return@apply
    setOnClickPendingIntent(R.id.header, openApp(context))
    setOnClickPendingIntent(R.id.message, openApp(context))
    setPendingIntentTemplate(
      R.id.rows,
      PendingIntent.getBroadcast(
        context,
        0,
        // Each line adds which habit it is, and the tick box whether it is now ticked.
        Intent(context, HomeListReceiver::class.java)
          .setAction(ACTION_ROW_TAP)
          .addFlags(Intent.FLAG_RECEIVER_FOREGROUND),
        PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
      ),
    )
    setOnClickPendingIntent(
      R.id.slipped,
      if (d.locked) {
        openApp(context)
      } else {
        PendingIntent.getActivity(
          context,
          1,
          HomeBoxActivity.intent(context, HomeBoxActivity.WHICH_SLIPPED, d.day.toString()),
          PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
      },
    )
  }

  private fun left(d: HomeDay) = if (d.rows.isEmpty()) "" else if (d.left == 0) "All done" else "${d.left} left"

  private fun row(context: Context, r: HomeRow, day: LocalDate): RemoteViews {
    val which = Intent().putExtra(EXTRA_HABIT, r.id).putExtra(EXTRA_DAY, day.toString())
    if (r.logType == "tick") {
      return RemoteViews(context.packageName, R.layout.home_list_tick).apply {
        setTextViewText(R.id.row, r.name)
        setCompoundButtonChecked(R.id.row, r.done)
        setOnCheckedChangeResponse(R.id.row, RemoteViews.RemoteResponse.fromFillInIntent(which))
      }
    }
    return RemoteViews(context.packageName, R.layout.home_list_box).apply {
      setOnClickFillInIntent(R.id.row, which)
      setImageViewResource(R.id.mark, if (r.done) R.drawable.home_done else R.drawable.home_open)
      setTextViewText(R.id.name, r.name)
      setColorStateList(R.id.name, "setTextColor", if (r.done) R.color.home_muted else R.color.home_ink)
      val hint = if (r.logType == "number") r.logged ?: "Log ${r.unit.orEmpty().ifEmpty { "amount" }}" else null
      val opens = hint ?: if (r.logType == "photo") "Take photo" else "Add note"
      setContentDescription(R.id.row, "${r.name}, $opens, ${if (r.done) "done" else "not done"}")
      setTextViewText(R.id.hint, hint)
      setViewVisibility(R.id.hint, if (hint == null) View.GONE else View.VISIBLE)
      setViewVisibility(R.id.icon, if (hint == null) View.VISIBLE else View.GONE)
      setImageViewResource(R.id.icon, if (r.logType == "photo") R.drawable.home_camera else R.drawable.home_pencil)
    }
  }

  private fun openApp(context: Context): PendingIntent = PendingIntent.getActivity(
    context,
    0,
    context.packageManager.getLaunchIntentForPackage(context.packageName)!!,
    PendingIntent.FLAG_IMMUTABLE,
  )
}

/** Wraps a callback (such as `BroadcastReceiver.PendingResult::finish`) so it runs at most once. */
internal fun once(action: () -> Unit): () -> Unit {
  val finished = AtomicBoolean(false)
  return {
    if (finished.compareAndSet(false, true)) action()
  }
}

/** Text for the stay-clear summary row, or null when locked or when there is nothing to avoid. */
internal fun avoidRowText(d: HomeDay): Pair<String, String>? {
  if (d.locked || d.avoiding == 0) return null
  val what = if (d.avoiding == 1) "1 thing to avoid" else "${d.avoiding} things to avoid"
  val soFar = when (d.slips) {
    0 -> "None so far"
    1 -> "1 slip so far"
    else -> "${d.slips} slips so far"
  }
  return what to soFar
}

/**
 * Keeps a broadcast's `goAsync()` [PendingResult] open until the deferred widget redraw actually
 * runs, so Android's cached-app freezer cannot freeze the process before the header count updates.
 *
 * When a second cold-start tap arrives while a redraw is waiting, the older tap's [done] finishes
 * immediately (releasing its 10s broadcast budget) and the newer tap keeps the process alive until
 * the coalesced redraw finishes. All calls run on the single-threaded [HomeList] worker.
 */
internal class TickRedrawScheduler(
  private val scheduleTask: (delayMs: Long, task: () -> Unit) -> Cancellable,
  private val delayMs: Long = 2000L,
) {
  fun interface Cancellable {
    fun cancel()
  }

  private var pendingTask: Cancellable? = null
  private var pendingDone: (() -> Unit)? = null
  private var pendingToken: Any? = null

  fun defer(draw: () -> Unit, done: () -> Unit) {
    pendingTask?.cancel()
    pendingTask = null
    pendingToken = null
    val previous = pendingDone
    pendingDone = null
    previous?.invoke()

    val token = Any()
    pendingToken = token
    pendingDone = done
    var ran = false
    var scheduled: Cancellable? = null
    try {
      scheduled = scheduleTask(delayMs) {
        if (pendingToken !== token) return@scheduleTask
        ran = true
        if (pendingTask === scheduled) pendingTask = null
        pendingToken = null
        try {
          draw()
        } finally {
          finishPending()
        }
      }
      if (!ran && pendingToken === token) pendingTask = scheduled
    } catch (e: Throwable) {
      if (pendingToken === token) {
        pendingTask = null
        pendingToken = null
        pendingDone = null
      }
      throw e
    }
  }

  fun onDrawn() {
    pendingTask?.cancel()
    pendingTask = null
    pendingToken = null
    finishPending()
  }

  fun finishPending() {
    val callback = pendingDone ?: return
    pendingDone = null
    callback()
  }
}

/** What a tap or system broadcast to [HomeListReceiver] should do. */
internal sealed interface ReceiverAction {
  data object Ignore : ReceiverAction
  data class OpenBox(val habit: String, val day: String) : ReceiverAction
  data class Tick(val habit: String, val day: LocalDate, val on: Boolean) : ReceiverAction
  data object Redraw : ReceiverAction
}

internal const val ACTION_HOME_LIST_MIDNIGHT = "com.dailytracker.daily_tracker.action.HOME_LIST_MIDNIGHT"
internal const val ACTION_HOME_LIST_ROW_TAP = "com.dailytracker.daily_tracker.action.HOME_LIST_ROW_TAP"

internal val HOME_LIST_REDRAW_ACTIONS = setOf(
  AppWidgetManager.ACTION_APPWIDGET_UPDATE,
  Intent.ACTION_TIMEZONE_CHANGED,
  Intent.ACTION_TIME_CHANGED,
  Intent.ACTION_MY_PACKAGE_REPLACED,
  ACTION_HOME_LIST_MIDNIGHT,
)

internal fun decideReceiverAction(
  intentAction: String?,
  locked: Boolean,
  habit: String?,
  day: String?,
  hasCheckedExtra: Boolean,
  checked: Boolean,
): ReceiverAction {
  return when (intentAction) {
    ACTION_HOME_LIST_ROW_TAP -> {
      if (locked) return ReceiverAction.Redraw
      if (habit != null && day != null && !hasCheckedExtra) {
        return ReceiverAction.OpenBox(habit, day)
      }
      if (habit != null && day != null) {
        val parsed = try {
          LocalDate.parse(day)
        } catch (_: Exception) {
          return ReceiverAction.Redraw
        }
        return ReceiverAction.Tick(habit, parsed, checked)
      }
      ReceiverAction.Redraw
    }
    in HOME_LIST_REDRAW_ACTIONS -> ReceiverAction.Redraw
    else -> ReceiverAction.Ignore
  }
}

/** The system (placed, resized, phone restarted, app updated, clock or time zone changed), midnight, and taps. */
@RequiresApi(Build.VERSION_CODES.S)
class HomeListReceiver : BroadcastReceiver() {
  override fun onReceive(context: Context, intent: Intent) {
    val intentAction = intent.action
    if (intentAction != HomeList.ACTION_ROW_TAP && intentAction !in HOME_LIST_REDRAW_ACTIONS) {
      return
    }
    val app = context.applicationContext
    val action = decideReceiverAction(
      intentAction = intentAction,
      locked = HomeDay.isLocked(app),
      habit = intent.getStringExtra(HomeList.EXTRA_HABIT),
      day = intent.getStringExtra(HomeList.EXTRA_DAY),
      hasCheckedExtra = intent.hasExtra(RemoteViews.EXTRA_CHECKED),
      checked = intent.getBooleanExtra(RemoteViews.EXTRA_CHECKED, false),
    )
    when (action) {
      ReceiverAction.Ignore -> return
      is ReceiverAction.OpenBox -> {
        // Android allows this for a tap on the home screen. The lines of a list share one kind of
        // tap, and the tick boxes need theirs to arrive here.
        app.startActivity(HomeBoxActivity.intent(app, action.habit, action.day))
      }
      is ReceiverAction.Tick -> {
        val done = goAsync()
        HomeList.tick(app, action.habit, action.day, action.on, done = once(done::finish))
      }
      ReceiverAction.Redraw -> {
        val done = goAsync()
        HomeList.drawNow(app, once(done::finish))
      }
    }
  }
}
