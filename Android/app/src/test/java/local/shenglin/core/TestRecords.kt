@file:JvmName("TestRecords")
package local.shenglin.core

import uniffi.shenglin_core.*

// Java host fixtures cannot directly call Kotlin functions with unsigned parameters.
fun update(origin: String, revision: Long, quiet: Boolean, known: Boolean, until: Long, target: Int?, key: ByteArray) =
    signUpdate(origin, revision.toULong(), quiet, known, until, target?.toLong(), key)
fun ack(origin: String, revision: Long, quiet: Boolean, result: String, target: Int?, key: ByteArray) =
    signAck(origin, revision.toULong(), quiet, result, target?.toLong(), key)
fun count(ledger: DemandLedger, now: Long) = ledger.activeCount(now).toInt()
