package com.luchorcompartidos.diskcompare

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL

// Archivo copiado por tool/patch_platforms.py. Actualizar la app desde la propia app (ESTANDAR-VERSIONES.md del repo home):
// baja el .apk de la Release, lo verifica (mismo paquete y versión) y abre el instalador de Android (siempre pide confirmar).
// Sin dependencias nuevas; anda desde Android 5 (ver APK-DISPOSITIVOS-VIEJOS.md, sección 8, «Actualizar el APK desde la propia app»).
class Updater(private val act: Activity, private val channel: MethodChannel) {
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var busy = false
    /** APK bajado que espera el permiso «Instalar apps desconocidas» (Android 8+). */
    private var pending: File? = null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "install" -> download(call.argument<String>("url") ?: "", call.argument<String>("version") ?: "", result)
            // Al volver a la app: si quedó un APK esperando el permiso y ya se dio, abre el instalador.
            "resume" -> {
                val f = pending
                if (f == null || !f.exists() || !canInstall()) result.success(null) else result.success(openInstaller(f))
            }
            else -> result.notImplemented()
        }
    }

    private fun download(url: String, version: String, result: MethodChannel.Result) {
        if (busy) { result.error("ocupado", "Ya se está descargando", null); return }
        busy = true
        Thread {
            try {
                val f = fetch(url, version)
                main.post { result.success(openInstaller(f)) }
            } catch (e: Exception) {
                main.post { result.error("descarga", e.message ?: e.toString(), null) }
            } finally {
                busy = false
            }
        }.start()
    }

    /** Carpeta del APK: el instalador de Android 5/6 no acepta content://, así que ahí va en la caché externa con file://. */
    private fun dir(): File {
        val base = if (Build.VERSION.SDK_INT >= 24) act.cacheDir else (act.externalCacheDir ?: act.cacheDir)
        return File(base, "update").apply { mkdirs() }
    }

    private fun fetch(url: String, version: String): File {
        val d = dir()
        d.listFiles()?.forEach { it.delete() }
        val f = File(d, "diskcompare-$version.apk")
        var u = URL(url)
        var c: HttpURLConnection
        var hops = 0
        while (true) {
            c = u.openConnection() as HttpURLConnection
            c.instanceFollowRedirects = false // GitHub redirige a otro servidor: se sigue a mano
            c.connectTimeout = 15000
            c.readTimeout = 30000
            c.setRequestProperty("User-Agent", "DiskCompare")
            val code = c.responseCode
            if (code in 300..399) {
                val loc = c.getHeaderField("Location") ?: throw IOException("Redirección sin destino")
                c.disconnect()
                u = URL(u, loc)
                if (++hops > 6) throw IOException("Demasiadas redirecciones")
                continue
            }
            if (code != 200) { c.disconnect(); throw IOException("GitHub respondió $code") }
            break
        }
        val total = c.getHeaderField("Content-Length")?.toLongOrNull() ?: -1L
        try {
            c.inputStream.use { inp ->
                f.outputStream().use { out ->
                    val buf = ByteArray(64 * 1024)
                    var done = 0L
                    var last = 0L
                    while (true) {
                        val n = inp.read(buf)
                        if (n < 0) break
                        out.write(buf, 0, n)
                        done += n
                        val now = System.currentTimeMillis()
                        if (now - last > 250) {
                            last = now
                            val dn = done
                            main.post { channel.invokeMethod("progress", mapOf("done" to dn, "total" to total)) }
                        }
                    }
                }
            }
        } finally {
            c.disconnect()
        }
        if (total > 0 && f.length() != total) throw IOException("La descarga quedó incompleta")
        @Suppress("DEPRECATION")
        val info = act.packageManager.getPackageArchiveInfo(f.path, 0) ?: throw IOException("El archivo bajado no es un APK válido")
        if (info.packageName != act.packageName) throw IOException("El APK es de otra app (${info.packageName})")
        if (version.isNotEmpty() && info.versionName != version) throw IOException("El APK es la versión ${info.versionName}, no la $version")
        if (Build.VERSION.SDK_INT < 24) {
            // Android 5/6: el instalador (otro proceso) tiene que poder leer el archivo y la carpeta
            f.setReadable(true, false)
            f.parentFile?.setReadable(true, false)
            f.parentFile?.setExecutable(true, false)
        }
        return f
    }

    private fun canInstall(): Boolean =
        Build.VERSION.SDK_INT < 26 || act.packageManager.canRequestPackageInstalls()

    /** "instalador" si abrió el instalador; "permiso" si antes hay que permitir «Instalar apps desconocidas». */
    private fun openInstaller(f: File): String {
        if (!canInstall()) {
            pending = f
            act.startActivity(Intent("android.settings.MANAGE_UNKNOWN_APP_SOURCES", Uri.parse("package:${act.packageName}"))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            return "permiso"
        }
        pending = null
        val uri = if (Build.VERSION.SDK_INT >= 24) FileProvider.getUriForFile(act, "${act.packageName}.files", f) else Uri.fromFile(f)
        val i = Intent(Intent.ACTION_VIEW)
            .setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
        act.startActivity(i)
        return "instalador"
    }
}
