package com.github.veneraworks.veneraplus

internal enum class VolumeKey { UP, DOWN }

/** Physical press state, independent of Android timing and key-repeat delivery. */
internal class VolumeKeyHandler(
    private val longPressTimeoutMillis: Long,
    private val scheduleLongPress: (Long, () -> Unit) -> Unit,
    private val cancelLongPress: () -> Unit,
    private val emit: (Int) -> Unit,
) {
    companion object {
        const val EVENT_UP = 1
        const val EVENT_DOWN = 2
        const val EVENT_BACK = 3
    }

    private var enabled = false
    private var longPressUpBack = false
    private val pressed = mutableSetOf<VolumeKey>()
    private var pendingUp = false
    private var upDownTimeMillis = 0L
    private var upGeneration = 0L

    fun configure(enabled: Boolean, longPressUpBack: Boolean = false) {
        if (!enabled || this.longPressUpBack != longPressUpBack) cancelPendingUp()
        this.enabled = enabled
        this.longPressUpBack = longPressUpBack
        // Keep consuming held keys through cancel/relisten until their release.
    }

    fun onKeyDown(key: VolumeKey, repeatCount: Int, eventTimeMillis: Long): Boolean {
        if (key in pressed) return true
        if (!enabled) return false
        pressed.add(key)
        if (repeatCount != 0) return true
        if (key == VolumeKey.DOWN) {
            emit(EVENT_DOWN)
        } else if (!longPressUpBack) {
            emit(EVENT_UP)
        } else {
            pendingUp = true
            upDownTimeMillis = eventTimeMillis
            val generation = ++upGeneration
            scheduleLongPress(longPressTimeoutMillis) {
                if (enabled && longPressUpBack && pendingUp && key in pressed &&
                    generation == upGeneration) {
                    pendingUp = false
                    emit(EVENT_BACK)
                }
            }
        }
        return true
    }

    fun onKeyUp(key: VolumeKey, eventTimeMillis: Long, canceled: Boolean): Boolean {
        if (!pressed.remove(key)) return false
        if (key == VolumeKey.UP) {
            val shouldEmit = enabled && longPressUpBack && pendingUp && !canceled
            val long = eventTimeMillis - upDownTimeMillis >= longPressTimeoutMillis
            cancelPendingUp()
            // A delayed main-thread timer must not turn a long hold into a short scroll.
            if (shouldEmit) emit(if (long) EVENT_BACK else EVENT_UP)
        }
        return true
    }

    fun cancelPresses() {
        cancelPendingUp()
        pressed.clear()
    }

    private fun cancelPendingUp() {
        pendingUp = false
        upGeneration++
        cancelLongPress()
    }
}
