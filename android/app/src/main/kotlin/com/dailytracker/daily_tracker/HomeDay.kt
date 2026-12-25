package com.dailytracker.daily_tracker

import android.content.Context
import android.database.Cursor
import android.database.sqlite.SQLiteDatabase
import java.math.RoundingMode
import java.text.DecimalFormat
import java.text.DecimalFormatSymbols
import java.time.Instant
import java.time.LocalDate
import java.time.ZonedDateTime
import java.util.Locale

/** One line of the home-screen list. [logged] is the amount a number habit has so far. */
data class HomeRow(
  val key: Long,
  val id: String,
  val name: String,
  val logType: String,
  val done: Boolean,
  val logged: String?,
  val unit: String?,
)

/**
 * What the home-screen list shows for one day, read from the app's own database.
 *
 * The rules are those of `buildTodayView` and `tickEntry` in Dart, kept here too because starting
 * Flutter for a tap would take over a second. `integration_test/home_list_test.dart` compares both.
 */
data class HomeDay(
  val day: LocalDate,
  val rows: List<HomeRow> = emptyList(),
  /** Habits to stay clear of today, and how many of them slipped. */
  val avoiding: Int = 0,
  val slips: Int = 0,
  val hasHabits: Boolean = false,
  /** App Lock is on: no names may show. */
  val locked: Boolean = false,
  val unreadable: Boolean = false,
) {
  val left get() = rows.count { !it.done }

  companion object {
    const val DATABASE = "habits.db"
    const val SETTINGS = "FlutterSharedPreferences"
    const val LOCK_SETTING = "flutter.lockOn"

    private const val TRACKS_SLIPS = "(kind = 'avoid' AND avoidMode = 'track')"
    private const val ACTIVE = "(createdDay <= ?1 AND (endDay IS NULL OR endDay >= ?1))"

    private val amounts = DecimalFormat("#,##0.##", DecimalFormatSymbols(Locale.ENGLISH)).apply {
      roundingMode = RoundingMode.HALF_UP
    }

    fun isLocked(context: Context) =
      context.getSharedPreferences(SETTINGS, Context.MODE_PRIVATE).all[LOCK_SETTING] == true

    /** Runs [job] on the app's database, or returns null when the app has not made one yet. */
    private fun <T> withDatabase(context: Context, job: (SQLiteDatabase) -> T): T? {
      val file = context.getDatabasePath(DATABASE)
      if (!file.exists()) return null
      // Opened the way the app opens it, so both agree on the journal.
      return SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READWRITE).use {
        it.setForeignKeyConstraintsEnabled(true)
        job(it)
      }
    }

    fun read(context: Context, day: LocalDate): HomeDay {
      val locked = isLocked(context)
      return withDatabase(context) { db -> read(db, day).copy(locked = locked) }
        ?: HomeDay(day, locked = locked)
    }

    private fun read(db: SQLiteDatabase, day: LocalDate): HomeDay {
      val rows = mutableListOf<HomeRow>()
      var avoiding = 0
      var slips = 0
      db.rawQuery(
        """
        SELECT h.rowid AS key, id, name, logType, unit, goal, daysMask, $TRACKS_SLIPS AS tracksSlips, state, value
        FROM habits h LEFT JOIN entries e ON e.habitId = h.id AND e.day = ?1
        WHERE $ACTIVE
        ORDER BY CASE dayPart WHEN 'morning' THEN 0 WHEN 'afternoon' THEN 1 WHEN 'evening' THEN 2 ELSE 3 END,
          sortOrder, name
        """,
        arrayOf(day.toString()),
      ).use { c ->
        while (c.moveToNext()) {
          val state = c.text("state")
          if (state == "skipped") continue
          if (c.getInt(c.getColumnIndexOrThrow("tracksSlips")) == 1) {
            avoiding++
            if (state == "slipped") slips++
            continue
          }
          val logType = c.text("logType")!!
          val value = c.number("value")
          val underway = state == "partial" && logType == "number" && value != null
          val days = c.getInt(c.getColumnIndexOrThrow("daysMask")) and 127
          val planned = days == 0 || (days shr (day.dayOfWeek.value - 1)) and 1 == 1
          if (state != "done" && !planned && !underway) continue
          rows += HomeRow(
            key = c.getLong(0),
            id = c.text("id")!!,
            name = c.text("name")!!,
            logType = logType,
            done = state == "done",
            logged = if (logType == "number") value?.let { amount(it, c.number("goal"), c.text("unit")) } else null,
            unit = c.text("unit"),
          )
        }
      }
      val hasHabits = db.rawQuery(
        "SELECT 1 FROM habits WHERE endDay IS NULL OR $ACTIVE LIMIT 1",
        arrayOf(day.toString()),
      ).use { it.moveToFirst() }
      return HomeDay(day, rows, avoiding, slips, hasHabits)
    }

    /** "71.8 kg", or "3 of 8 glasses" on the way to a goal. */
    private fun amount(value: Double, goal: Double?, unit: String?): String {
      val towards = if (goal != null && goal > 0 && value < goal) " of ${amounts.format(goal)}" else ""
      return amounts.format(value) + towards + if (unit.isNullOrEmpty()) "" else " $unit"
    }

    /**
     * The day a tap in the list counts for: the one it shows, also in the ten minutes after midnight
     * in which it may still have to turn. When the phone held it back longer, that day is over and
     * the tap is about today.
     */
    fun ofTap(shown: LocalDate, now: ZonedDateTime = ZonedDateTime.now()): LocalDate =
      if (shown == now.minusMinutes(15).toLocalDate()) shown else now.toLocalDate()

    /**
     * Ticks a yes/no habit for [day], or takes the tick off again. Taking it off keeps a note, a
     * photo or an amount the day also holds. Either way the day counts as looked at. Returns false,
     * with nothing written, when there is no such tick box any more.
     */
    fun setTick(context: Context, habitId: String, day: LocalDate, done: Boolean): Boolean {
      if (isLocked(context)) return false
      return withDatabase(context) { db ->
        val isTick = db.rawQuery(
          "SELECT 1 FROM habits WHERE id = ?2 AND logType = 'tick' AND NOT $TRACKS_SLIPS AND $ACTIVE",
          arrayOf(day.toString(), habitId),
        ).use { it.moveToFirst() }
        if (!isTick) return@withDatabase false
        val now = Instant.now().toString()
        val entry = arrayOf<Any>(habitId, day.toString(), now)
        db.beginTransaction()
        try {
          db.execSQL("INSERT OR IGNORE INTO seen_days (day) VALUES (?)", arrayOf<Any>(day.toString()))
          if (done) {
            db.execSQL(
              "INSERT INTO entries (habitId, day, state, loggedAt) VALUES (?1, ?2, 'done', ?3) " +
                "ON CONFLICT (habitId, day) DO UPDATE SET state = 'done', loggedAt = ?3 WHERE state <> 'done'",
              entry,
            )
          } else {
            db.execSQL(
              "DELETE FROM entries WHERE habitId = ?1 AND day = ?2 AND state = 'done' " +
                "AND value IS NULL AND note IS NULL AND photoPath IS NULL",
              entry.copyOf(2),
            )
            db.execSQL(
              "UPDATE entries SET state = 'partial', loggedAt = ?3 " +
                "WHERE habitId = ?1 AND day = ?2 AND state = 'done'",
              entry,
            )
          }
          db.setTransactionSuccessful()
        } finally {
          db.endTransaction()
        }
        true
      } ?: false
    }

    private fun Cursor.text(column: String): String? = getString(getColumnIndexOrThrow(column))

    private fun Cursor.number(column: String): Double? =
      getColumnIndexOrThrow(column).let { if (isNull(it)) null else getDouble(it) }
  }
}
