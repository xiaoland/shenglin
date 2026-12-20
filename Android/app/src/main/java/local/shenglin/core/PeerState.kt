package local.shenglin.core

import uniffi.shenglin_core.DemandLedger
import uniffi.shenglin_core.PeerUpdate
import uniffi.shenglin_core.QuietTransition
import uniffi.shenglin_core.RustQuietChange

internal fun RustQuietChange.persistIfChanged(persist: () -> Boolean) =
    transition == QuietTransition.Unchanged || persist()

internal fun DemandLedger.acceptPersisted(
    update: PeerUpdate, source: String, origin: String, key: ByteArray, now: Long, responding: Boolean = true, persist: () -> Boolean,
): RustQuietChange? {
    val before = snapshot()
    val change = accept(update, source, origin, key, now, responding)
    if (change.persistIfChanged(persist)) return change
    loadSnapshot(before)
    return null
}

internal fun DemandLedger.removePeer(source: String, now: Long, persist: () -> Boolean): Boolean {
    val before = snapshot()
    restore(before.copy(records = before.records - source), now)
    if (persist()) return true
    loadSnapshot(before)
    return false
}
