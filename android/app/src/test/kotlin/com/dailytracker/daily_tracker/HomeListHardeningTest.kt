package com.dailytracker.daily_tracker

import android.appwidget.AppWidgetManager
import android.content.Intent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.LocalDate

class HomeListHardeningTest {

  // ---- Fix 1: HomeListReceiver lock gate ----

  @Test
  fun receiverRefusesOpenBoxWhenLocked() {
    val action = decideReceiverAction(
      intentAction = ACTION_HOME_LIST_ROW_TAP,
      locked = true,
      habit = "journal",
      day = "2026-10-10",
      hasCheckedExtra = false,
      checked = false,
    )
    assertEquals(ReceiverAction.Redraw, action)
  }

  @Test
  fun receiverRefusesTickWhenLocked() {
    val action = decideReceiverAction(
      intentAction = ACTION_HOME_LIST_ROW_TAP,
      locked = true,
      habit = "run",
      day = "2026-10-10",
      hasCheckedExtra = true,
      checked = true,
    )
    assertEquals(ReceiverAction.Redraw, action)
  }

  @Test
  fun receiverOpensBoxAndTicksWhenUnlocked() {
    assertEquals(
      ReceiverAction.OpenBox("journal", "2026-10-10"),
      decideReceiverAction(
        intentAction = ACTION_HOME_LIST_ROW_TAP,
        locked = false,
        habit = "journal",
        day = "2026-10-10",
        hasCheckedExtra = false,
        checked = false,
      ),
    )
    assertEquals(
      ReceiverAction.Tick("run", LocalDate.of(2026, 10, 10), true),
      decideReceiverAction(
        intentAction = ACTION_HOME_LIST_ROW_TAP,
        locked = false,
        habit = "run",
        day = "2026-10-10",
        hasCheckedExtra = true,
        checked = true,
      ),
    )
  }

  @Test
  fun receiverFallsBackToRedrawOnInvalidDate() {
    val action = decideReceiverAction(
      intentAction = ACTION_HOME_LIST_ROW_TAP,
      locked = false,
      habit = "run",
      day = "not-a-date",
      hasCheckedExtra = true,
      checked = true,
    )
    assertEquals(ReceiverAction.Redraw, action)
  }

  @Test
  fun receiverIgnoresNullAndUnexpectedActions() {
    for (badAction in listOf(null, "", "com.example.SPOOFED")) {
      assertEquals(
        ReceiverAction.Ignore,
        decideReceiverAction(
          intentAction = badAction,
          locked = false,
          habit = "journal",
          day = "2026-10-10",
          hasCheckedExtra = false,
          checked = false,
        ),
      )
    }
  }

  @Test
  fun receiverRedrawsOnSystemAndMidnightBroadcastsEvenWithStrayExtras() {
    val redrawActions = listOf(
      AppWidgetManager.ACTION_APPWIDGET_UPDATE,
      Intent.ACTION_TIMEZONE_CHANGED,
      Intent.ACTION_TIME_CHANGED,
      Intent.ACTION_MY_PACKAGE_REPLACED,
      ACTION_HOME_LIST_MIDNIGHT,
    )
    for (broadcast in redrawActions) {
      assertEquals(
        ReceiverAction.Redraw,
        decideReceiverAction(
          intentAction = broadcast,
          locked = false,
          habit = "journal",
          day = "2026-10-10",
          hasCheckedExtra = false,
          checked = false,
        ),
      )
    }
  }

  // ---- Fix 2: goAsync() deferred redraw freeze race ----

  private class FakeClockScheduler {
    data class Entry(val delayMs: Long, val task: () -> Unit, var cancelled: Boolean = false)

    val scheduled = mutableListOf<Entry>()

    fun schedule(delayMs: Long, task: () -> Unit): TickRedrawScheduler.Cancellable {
      val entry = Entry(delayMs, task)
      scheduled += entry
      return TickRedrawScheduler.Cancellable { entry.cancelled = true }
    }

    fun runPending() {
      val toRun = scheduled.filter { !it.cancelled }.toList()
      scheduled.clear()
      for (e in toRun) {
        if (!e.cancelled) e.task()
      }
    }
  }

  @Test
  fun deferredTickDoesNotFinishBeforeDrawExecutes() {
    val clock = FakeClockScheduler()
    val scheduler = TickRedrawScheduler(clock::schedule, delayMs = 2000L)
    val events = mutableListOf<String>()

    scheduler.defer(
      draw = { events += "draw" },
      done = { events += "done" },
    )

    // Before the deferred redraw fires, PendingResult.finish() MUST NOT have run.
    assertTrue("done must not run before draw: $events", events.isEmpty())
    assertEquals(1, clock.scheduled.size)
    assertEquals(2000L, clock.scheduled.single().delayMs)

    clock.runPending()
    assertEquals(listOf("draw", "done"), events)
  }

  @Test
  fun rapidColdStartTapsHandOffPendingResultAndCoalesceDraw() {
    val clock = FakeClockScheduler()
    val scheduler = TickRedrawScheduler(clock::schedule, delayMs = 2000L)
    val events = mutableListOf<String>()

    scheduler.defer(
      draw = { events += "draw1" },
      done = { events += "done1" },
    )
    assertTrue(events.isEmpty())

    // Second cold-start tap arrives before the 2s timer fires: tap 1's broadcast finishes
    // immediately so its 10s budget is released, while tap 2 keeps the process alive for draw2.
    scheduler.defer(
      draw = { events += "draw2" },
      done = { events += "done2" },
    )
    assertEquals(listOf("done1"), events)
    assertTrue("first scheduled task must be cancelled", clock.scheduled[0].cancelled)
    assertFalse("second scheduled task must stay active", clock.scheduled[1].cancelled)

    clock.runPending()
    assertEquals(listOf("done1", "draw2", "done2"), events)
  }

  @Test
  fun immediateDrawCancelsDeferredTimerAndFinishesHeldDoneOnce() {
    val clock = FakeClockScheduler()
    val scheduler = TickRedrawScheduler(clock::schedule, delayMs = 2000L)
    var draws = 0
    var doneCalls = 0

    scheduler.defer(
      draw = { draws++ },
      done = { doneCalls++ },
    )
    assertEquals(0, doneCalls)

    scheduler.onDrawn()
    assertEquals(1, doneCalls)
    assertTrue(clock.scheduled.single().cancelled)

    // Subsequent onDrawn / finishPending / expired timer must not double-finish.
    scheduler.onDrawn()
    clock.runPending()
    assertEquals(0, draws)
    assertEquals(1, doneCalls)
  }

  @Test
  fun deferredDrawThrowingStillFinishesPendingResult() {
    val clock = FakeClockScheduler()
    val scheduler = TickRedrawScheduler(clock::schedule, delayMs = 2000L)
    var doneCalls = 0

    scheduler.defer(
      draw = { throw IllegalStateException("boom") },
      done = { doneCalls++ },
    )
    assertEquals(0, doneCalls)

    try {
      clock.runPending()
    } catch (_: IllegalStateException) {
      // Expected
    }
    assertEquals(1, doneCalls)
  }

  // ---- Fix 5: HomeBoxActivity onNewIntent routing without activity teardown ----

  @Test
  fun duplicateTapWhileOpeningOrOpenIsIgnored() {
    val first = BoxTarget(action = null, habit = "journal", day = "2026-10-10")
    val router = HomeBoxRouter(first)

    assertEquals(
      NewIntentDecision.Ignore,
      router.onNewTarget(first.copy(), locked = false),
    )
    assertNull(router.onDartReady())
    assertEquals(
      NewIntentDecision.Ignore,
      router.onNewTarget(first.copy(), locked = false),
    )
  }

  @Test
  fun differentTapBeforeDartReadyIsQueuedAndDeliveredOnReady() {
    val first = BoxTarget(action = null, habit = "weigh", day = "2026-10-10")
    val second = BoxTarget(action = null, habit = "journal", day = "2026-10-10")
    val router = HomeBoxRouter(first)

    assertEquals(
      NewIntentDecision.QueueUntilReady(second),
      router.onNewTarget(second, locked = false),
    )
    assertEquals(second, router.current)
    assertEquals(second, router.onDartReady())
    // Second ready call must not replay an already-consumed target.
    assertNull(router.onDartReady())
  }

  @Test
  fun differentTapAfterDartReadyDeliversImmediately() {
    val first = BoxTarget(action = null, habit = "weigh", day = "2026-10-10")
    val second = BoxTarget(action = null, habit = "journal", day = "2026-10-10")
    val router = HomeBoxRouter(first)
    router.onDartReady()

    assertEquals(
      NewIntentDecision.DeliverNow(second),
      router.onNewTarget(second, locked = false),
    )
    assertEquals(second, router.current)
  }

  @Test
  fun sameLineAfterLeavingReloadsInsteadOfIgnoring() {
    val first = BoxTarget(action = null, habit = "journal", day = "2026-10-10")
    val router = HomeBoxRouter(first)
    router.onDartReady()
    router.left = true

    assertEquals(
      NewIntentDecision.DeliverNow(first),
      router.onNewTarget(first.copy(), locked = false),
    )
    assertFalse("left flag must reset after routing new target", router.left)
    assertEquals(
      NewIntentDecision.Ignore,
      router.onNewTarget(first.copy(), locked = false),
    )
  }

  @Test
  fun newIntentWhileLockedRequestsClose() {
    val first = BoxTarget(action = null, habit = "journal", day = "2026-10-10")
    val router = HomeBoxRouter(first)
    router.onDartReady()

    assertEquals(
      NewIntentDecision.CloseLocked,
      router.onNewTarget(first, locked = true),
    )
  }

  // ---- Follow-up review hardening regressions (Majors 2-3, Minor 5) ----

  @Test
  fun openResultRelaunchesWhenDartRejectsAndUnlocked() {
    val first = BoxTarget(action = null, habit = "weigh", day = "2026-10-10")
    val second = BoxTarget(action = null, habit = "journal", day = "2026-10-10")
    val router = HomeBoxRouter(first)
    router.onDartReady()
    assertEquals(NewIntentDecision.DeliverNow(second), router.onNewTarget(second, locked = false))

    assertEquals(
      OpenDeliveryOutcome.Relaunch,
      router.onOpenResult(second, accepted = false, locked = false),
    )
    assertEquals(
      OpenDeliveryOutcome.Accepted,
      router.onOpenResult(second, accepted = true, locked = false),
    )
    assertEquals(
      OpenDeliveryOutcome.CloseLocked,
      router.onOpenResult(second, accepted = false, locked = true),
    )
  }

  @Test
  fun openResultIgnoresStaleRejectionSupersededByNewerTarget() {
    val first = BoxTarget(action = null, habit = "weigh", day = "2026-10-10")
    val second = BoxTarget(action = null, habit = "journal", day = "2026-10-10")
    val third = BoxTarget(action = null, habit = "meal", day = "2026-10-10")
    val router = HomeBoxRouter(first)
    router.onDartReady()
    router.onNewTarget(second, locked = false)
    router.onNewTarget(third, locked = false)

    assertEquals(
      OpenDeliveryOutcome.Ignore,
      router.onOpenResult(second, accepted = false, locked = false),
    )
    assertEquals(
      OpenDeliveryOutcome.Relaunch,
      router.onOpenResult(third, accepted = false, locked = false),
    )
  }

  @Test
  fun openResultCallbackDistinguishesTrueFromFalseNullErrorAndNotImplemented() {
    var accepted = 0
    var rejected = 0
    val cb = openResultCallback(
      onAccepted = { accepted++ },
      onRejected = { rejected++ },
    )

    cb.success(true)
    assertEquals(1, accepted)
    assertEquals(0, rejected)

    cb.success(false)
    cb.success(null)
    cb.error("E", "tearing down", null)
    cb.notImplemented()
    assertEquals(1, accepted)
    assertEquals(4, rejected)
  }

  @Test
  fun deferThrowDoesNotDoubleFinishPendingResult() {
    val scheduler = TickRedrawScheduler(
      scheduleTask = { _, _ -> throw IllegalStateException("executor rejected") },
      delayMs = 2000L,
    )
    var doneCalls = 0
    val done: () -> Unit = { doneCalls++ }

    // Mirrors HomeList.tick(): if defer() throws before deferred = true, finally calls done().
    var deferred = false
    try {
      scheduler.defer(draw = {}, done = done)
      deferred = true
    } catch (_: IllegalStateException) {
      // Expected
    } finally {
      if (!deferred) {
        scheduler.onDrawn()
        done()
      }
    }
    assertEquals(1, doneCalls)
  }

  @Test
  fun staleScheduledTaskAfterOnDrawnOrRescheduleIsIgnored() {
    val tasks = mutableListOf<() -> Unit>()
    val scheduler = TickRedrawScheduler(
      scheduleTask = { _, task ->
        tasks += task
        TickRedrawScheduler.Cancellable {}
      },
      delayMs = 2000L,
    )
    val events = mutableListOf<String>()

    // Case 1: onDrawn() runs before an already-dequeued task fires.
    scheduler.defer(draw = { events += "draw1" }, done = { events += "done1" })
    scheduler.onDrawn()
    assertEquals(listOf("done1"), events)
    tasks[0].invoke() // Stale task runs even though cancelled.
    assertEquals(listOf("done1"), events)

    // Case 2: a second defer() supersedes task 2; stale task 2 must not draw or finish done3.
    events.clear()
    scheduler.defer(draw = { events += "draw2" }, done = { events += "done2" })
    scheduler.defer(draw = { events += "draw3" }, done = { events += "done3" })
    assertEquals(listOf("done2"), events)

    tasks[1].invoke() // Stale task 2 runs late.
    assertEquals(listOf("done2"), events)

    tasks[2].invoke() // Active task 3 runs normally.
    assertEquals(listOf("done2", "draw3", "done3"), events)
  }

  @Test
  fun onceGuardExecutesWrappedCallbackAtMostOnce() {
    var count = 0
    val guarded = once { count++ }
    guarded()
    guarded()
    guarded()
    assertEquals(1, count)
  }

  @Test
  fun avoidRowTextIsExcludedWhenLocked() {
    val day = LocalDate.of(2026, 10, 10)
    assertNull(avoidRowText(HomeDay(day, avoiding = 2, slips = 1, locked = true)))
    assertNull(avoidRowText(HomeDay(day, avoiding = 0, slips = 0, locked = false)))
    assertEquals(
      "1 thing to avoid" to "None so far",
      avoidRowText(HomeDay(day, avoiding = 1, slips = 0, locked = false)),
    )
    assertEquals(
      "2 things to avoid" to "1 slip so far",
      avoidRowText(HomeDay(day, avoiding = 2, slips = 1, locked = false)),
    )
    assertEquals(
      "3 things to avoid" to "2 slips so far",
      avoidRowText(HomeDay(day, avoiding = 3, slips = 2, locked = false)),
    )
  }

  // ---- Rework regressions (M1 same-habit re-tap during closing & finishing fallback) ----

  @Test
  fun sameHabitRetapAfterDartClosingTriggersRelaunch() {
    val first = BoxTarget(action = null, habit = "journal", day = "2026-10-10")
    val second = BoxTarget(action = null, habit = "weigh", day = "2026-10-10")
    val router = HomeBoxRouter(first)
    router.onDartReady()

    // While open, a duplicate tap on the same line is ignored.
    assertEquals(
      NewIntentDecision.Ignore,
      router.onNewTarget(first.copy(), locked = false),
    )

    // Once Dart announces "closing", even a re-tap on the SAME habit must relaunch.
    router.onDartClosing()
    assertTrue(router.closing)
    assertEquals(
      NewIntentDecision.Relaunch,
      router.onNewTarget(first.copy(), locked = false),
    )
    assertEquals(
      NewIntentDecision.Relaunch,
      router.onNewTarget(second, locked = false),
    )
    assertEquals(
      NewIntentDecision.CloseLocked,
      router.onNewTarget(first.copy(), locked = true),
    )
  }

  @Test
  fun openResultRelaunchesWhenActivityFinishingOrDestroyed() {
    val first = BoxTarget(action = null, habit = "weigh", day = "2026-10-10")
    val second = BoxTarget(action = null, habit = "journal", day = "2026-10-10")
    val third = BoxTarget(action = null, habit = "meal", day = "2026-10-10")
    val router = HomeBoxRouter(first)
    router.onDartReady()
    router.onNewTarget(second, locked = false)

    // Even if Dart returned true, a finishing/destroyed activity must relaunch.
    assertEquals(
      OpenDeliveryOutcome.Relaunch,
      router.onOpenResult(second, accepted = true, locked = false, finishing = true),
    )
    assertEquals(
      OpenDeliveryOutcome.Relaunch,
      router.onOpenResult(second, accepted = false, locked = false, finishing = true),
    )
    // App Lock still wins over relaunch.
    assertEquals(
      OpenDeliveryOutcome.CloseLocked,
      router.onOpenResult(second, accepted = true, locked = true, finishing = true),
    )
    // Stale target superseded by a newer tap stays ignored.
    router.onNewTarget(third, locked = false)
    assertEquals(
      OpenDeliveryOutcome.Ignore,
      router.onOpenResult(second, accepted = false, locked = false, finishing = true),
    )
  }
}
