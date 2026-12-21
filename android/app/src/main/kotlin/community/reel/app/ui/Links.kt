package community.reel.app.ui

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.widget.Toast

/**
 * Opens a web page in whatever app takes it. A device with no browser (most Android TVs) says so
 * instead of closing Reel.
 */
fun openLink(context: Context, url: String) {
    try {
        context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
    } catch (e: ActivityNotFoundException) {
        Toast.makeText(context, "No app on this device can open %s".tr(url), Toast.LENGTH_LONG).show()
    } catch (e: SecurityException) {
        Toast.makeText(context, "No app on this device can open %s".tr(url), Toast.LENGTH_LONG).show()
    }
}
