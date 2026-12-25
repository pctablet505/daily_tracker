package com.dailytracker.daily_tracker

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
      locked = false,
      habit = "run",
      day = "not-a-date",
      hasCheckedExtra = true,
      checked = true,
    )
    assertEquals(ReceiverAction.Redraw, action)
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
}
