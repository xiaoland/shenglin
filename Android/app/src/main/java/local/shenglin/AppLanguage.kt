package local.shenglin

import android.app.Activity
import android.app.LocaleManager
import android.content.Context
import android.content.res.Configuration
import android.os.Build
import android.os.LocaleList
import java.util.Locale

enum class AppLanguage(val tag: String, private val nameInLanguage: String) {
    System("", ""), English("en", "English"), Simplified("zh-Hans", "简体中文"), Traditional("zh-Hant", "繁體中文");

    fun title(context: Context) = if (this == System) context.getString(R.string.follow_system) else nameInLanguage

    fun select(activity: Activity) {
        if (this == current(activity)) return
        if (Build.VERSION.SDK_INT >= 33) {
            activity.getSystemService(LocaleManager::class.java).applicationLocales = LocaleList.forLanguageTags(tag)
        } else {
            activity.getSharedPreferences("preferences", Context.MODE_PRIVATE).edit().putString(KEY, tag).apply()
            activity.recreate()
        }
    }

    companion object {
        const val KEY = "interfaceLanguage"

        @JvmStatic fun current(context: Context): AppLanguage {
            val tag = if (Build.VERSION.SDK_INT >= 33) {
                context.getSystemService(LocaleManager::class.java).applicationLocales.toLanguageTags()
            } else context.getSharedPreferences("preferences", Context.MODE_PRIVATE).getString(KEY, "")
            return entries.firstOrNull { it.tag == tag } ?: System
        }

        // Android 13+ applies the app locale to every component itself.
        fun localized(base: Context): Context {
            if (Build.VERSION.SDK_INT >= 33) return base
            val language = current(base)
            if (language == System) return base
            return base.createConfigurationContext(Configuration().apply { setLocale(Locale.forLanguageTag(language.tag)) })
        }
    }
}
