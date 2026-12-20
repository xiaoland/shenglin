package local.shenglin.core

import uniffi.shenglin_core.*

/** Sessions release the Rust PAKE state on cancellation, completion and timeout. */
object Pairing {
    @JvmStatic fun generateCode() = pairingCode()
    class Initiator @JvmOverloads constructor(code: String, name: String, nowSeconds: Long, version: Int = 4) : AutoCloseable {
        private val core = RustPairingInitiator(code, name, if (version == 4) "android" else null, nowSeconds.toDouble())
        val peerName get() = core.peerName()
        val peerPlatform get() = core.peerPlatform()
        fun startFrame() = core.startFrame()
        fun receiveOffer(frame: RustPairingFrame, nowSeconds: Long) = core.receiveOffer(frame, nowSeconds.toDouble())
        fun receiveFinish(frame: RustPairingFrame, nowSeconds: Long) = core.receiveFinish(frame, nowSeconds.toDouble())
        override fun close() = core.close()
    }
    class Responder @JvmOverloads constructor(start: RustPairingFrame, code: String, name: String, nowSeconds: Long, version: Int = 4) : AutoCloseable {
        private val core = RustPairingResponder(start, code, name, "Android", if (version == 4) "android" else null, nowSeconds.toDouble())
        @JvmField val peerName = start.name
        val peerPlatform = core.peerPlatform()
        fun offerFrame() = core.offerFrame()
        fun receiveConfirm(frame: RustPairingFrame, nowSeconds: Long) = core.receiveConfirm(frame, nowSeconds.toDouble())
        fun confirmedKey() = core.confirmedKey()
        override fun close() = core.close()
    }
}
