package local.shenglin

import android.content.Context
import androidx.annotation.StringRes
import uniffi.shenglin_core.CoreException

/** Keep message identity independent of the language and resolve it at the presentation boundary. */
data class UiMessage(@param:StringRes val id: Int, val arguments: List<Any> = emptyList()) {
    fun resolve(context: Context): String =
        if (arguments.isEmpty()) context.getString(id) else context.getString(id, *arguments.toTypedArray())
}

// UniFFI represents these failures as typed exceptions with empty messages.
internal fun Context.errorText(error: Exception, @StringRes fallback: Int = R.string.try_again): String =
    when (error) {
        is CoreException.InvalidMessage -> getString(R.string.invalid_message)
        is CoreException.WrongSession -> getString(R.string.wrong_session)
        is CoreException.WrongCode -> getString(R.string.wrong_code)
        is CoreException.Expired -> getString(R.string.pairing_expired)
        is CoreException.WrongStep -> getString(R.string.wrong_step)
        is CoreException.CryptoFailed -> getString(R.string.crypto_failed)
        else -> error.localizedMessage?.takeIf { it.isNotBlank() } ?: getString(fallback)
    }
