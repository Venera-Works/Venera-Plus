package com.github.veneraworks.veneraplus

import org.junit.Assert.*
import org.junit.Test

class VolumeKeyHandlerTest {
    private class Fixture {
        val events = mutableListOf<Int>()
        var scheduled: (() -> Unit)? = null
        val handler = VolumeKeyHandler(
            longPressTimeoutMillis = 500,
            scheduleLongPress = { delay, callback ->
                assertEquals(500L, delay)
                scheduled = callback
            },
            cancelLongPress = { scheduled = null },
            emit = { events.add(it) },
        )
    }

    @Test
    fun shortUpIsDeferredUntilReleaseWhenBackIsEnabled() {
        val f = Fixture()
        f.handler.configure(true, true)
        assertTrue(f.handler.onKeyDown(VolumeKey.UP, 0, 1000))
        val callback = f.scheduled!!
        assertTrue(f.events.isEmpty())
        assertTrue(f.handler.onKeyUp(VolumeKey.UP, 1100, false))
        callback()
        assertEquals(listOf(1), f.events)
        assertNull(f.scheduled)
    }

    @Test
    fun longUpReturnsOnceAcrossRepeatsAndDoesNotScrollOnRelease() {
        val f = Fixture()
        f.handler.configure(true, true)
        f.handler.onKeyDown(VolumeKey.UP, 0, 1000)
        val callback = f.scheduled!!
        callback()
        repeat(20) { assertTrue(f.handler.onKeyDown(VolumeKey.UP, it + 1, 1600L + it)) }
        callback()
        assertTrue(f.handler.onKeyUp(VolumeKey.UP, 2400, false))
        assertEquals(listOf(3), f.events)
        f.handler.onKeyDown(VolumeKey.UP, 0, 3000)
        f.handler.onKeyUp(VolumeKey.UP, 3100, false)
        assertEquals(listOf(3, 1), f.events)
    }

    @Test
    fun aDelayedTimerStillTreatsLateReleaseAsLongPress() {
        val f = Fixture()
        f.handler.configure(true, true)
        f.handler.onKeyDown(VolumeKey.UP, 0, 1000)
        val callback = f.scheduled!!
        f.handler.onKeyUp(VolumeKey.UP, 1600, false)
        callback()
        assertEquals(listOf(3), f.events)
    }

    @Test
    fun normalModeRetainsImmediateAndRepeatedUpAndDownPaging() {
        val f = Fixture()
        f.handler.configure(true)
        f.handler.onKeyDown(VolumeKey.UP, 0, 1000)
        f.handler.onKeyDown(VolumeKey.UP, 10, 1800)
        f.handler.onKeyUp(VolumeKey.UP, 2000, false)
        f.handler.onKeyDown(VolumeKey.DOWN, 0, 2100)
        f.handler.onKeyDown(VolumeKey.DOWN, 5, 2900)
        f.handler.onKeyUp(VolumeKey.DOWN, 3100, false)
        assertEquals(listOf(1, 1, 2, 2), f.events)
        assertNull(f.scheduled)
    }

    @Test
    fun backEnabledDownStillPagesImmediatelyAndRepeats() {
        val f = Fixture()
        f.handler.configure(true, true)
        f.handler.onKeyDown(VolumeKey.DOWN, 0, 1000)
        f.handler.onKeyDown(VolumeKey.DOWN, 2, 1800)
        f.handler.onKeyUp(VolumeKey.DOWN, 2000, false)
        assertEquals(listOf(2, 2), f.events)
        assertNull(f.scheduled)
    }

    @Test
    fun cancelAndRelistenDoNotInventAnActionForAHeldKey() {
        val f = Fixture()
        f.handler.configure(true, true)
        f.handler.onKeyDown(VolumeKey.UP, 0, 1000)
        val callback = f.scheduled!!
        f.handler.configure(false)
        f.handler.configure(true, true)
        assertTrue(f.handler.onKeyDown(VolumeKey.UP, 5, 1800))
        assertTrue(f.handler.onKeyUp(VolumeKey.UP, 1900, false))
        callback()
        assertTrue(f.events.isEmpty())
    }

    @Test
    fun lostFocusOrBackgroundCancelsPendingAndRejectsStaleTimers() {
        val f = Fixture()
        f.handler.configure(true, true)
        f.handler.onKeyDown(VolumeKey.UP, 0, 1000)
        val previous = f.scheduled!!
        f.handler.cancelPresses()
        assertFalse(f.handler.onKeyUp(VolumeKey.UP, 1700, false))
        f.handler.onKeyDown(VolumeKey.UP, 0, 2000)
        previous()
        assertTrue(f.events.isEmpty())
        f.handler.onKeyUp(VolumeKey.UP, 2100, false)
        assertEquals(listOf(1), f.events)
    }

    @Test
    fun disabledAndMidHoldActivationLeaveNoSyntheticGesture() {
        val f = Fixture()
        assertFalse(f.handler.onKeyDown(VolumeKey.UP, 0, 1000))
        assertFalse(f.handler.onKeyUp(VolumeKey.UP, 1100, false))
        f.handler.configure(true, true)
        assertTrue(f.handler.onKeyDown(VolumeKey.UP, 4, 2000))
        f.handler.onKeyUp(VolumeKey.UP, 2100, false)
        assertTrue(f.events.isEmpty())
        assertNull(f.scheduled)
    }

    @Test
    fun lostFocusBlocksAllOrphanRepeatsUntilANewPress() {
        val f = Fixture()
        f.handler.configure(true)
        f.handler.onKeyDown(VolumeKey.DOWN, 0, 1000)
        f.handler.cancelPresses()
        f.handler.onKeyDown(VolumeKey.DOWN, 3, 1800)
        f.handler.onKeyDown(VolumeKey.DOWN, 4, 1900)
        f.handler.onKeyUp(VolumeKey.DOWN, 2000, false)
        assertEquals(listOf(2), f.events)
        f.handler.onKeyDown(VolumeKey.DOWN, 0, 2100)
        f.handler.onKeyDown(VolumeKey.DOWN, 1, 2600)
        assertEquals(listOf(2, 2, 2), f.events)
    }

    @Test
    fun relisteningDoesNotResumeRepeatsFromTheOldListener() {
        val f = Fixture()
        f.handler.configure(true)
        f.handler.onKeyDown(VolumeKey.UP, 0, 1000)
        f.handler.configure(false)
        f.handler.configure(true)
        f.handler.onKeyDown(VolumeKey.UP, 1, 1600)
        f.handler.onKeyUp(VolumeKey.UP, 1800, false)
        assertEquals(listOf(1), f.events)
    }

    @Test
    fun canceledReleaseDoesNotEmitEitherAction() {
        val f = Fixture()
        f.handler.configure(true, true)
        f.handler.onKeyDown(VolumeKey.UP, 0, 1000)
        f.handler.onKeyUp(VolumeKey.UP, 1800, true)
        assertTrue(f.events.isEmpty())
        assertNull(f.scheduled)
    }
}
