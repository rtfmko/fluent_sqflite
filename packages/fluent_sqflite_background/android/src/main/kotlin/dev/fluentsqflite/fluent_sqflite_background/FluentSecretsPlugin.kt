// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

package dev.fluentsqflite.fluent_sqflite_background

import android.content.Context
import android.net.ConnectivityManager
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result
import java.security.KeyStore
import java.security.SecureRandom
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

/**
 * The native side of the fluent_sqflite_background secrets store on Android.
 *
 * The store key is wrapped with an AES-256-GCM key of the Android Keystore that never leaves it ([SecretKeyWrapper]
 * over [AndroidKeySource]). Every new key gets its own alias, never reused: generating a key on an existing alias would
 * replace it silently, and two processes making a key at once would break each other's wraps. Which key wins is decided
 * by the store's database transaction.
 *
 * Errors: `missing` when the key is gone or is another one (the store treats the key as lost); `unavailable` for
 * anything else (a passing failure, tried again). Keystore calls run off the main thread, one at a time per engine (the
 * app and a WorkManager engine run at once: the store's leases keep their changes apart).
 */
class FluentSecretsPlugin : FlutterPlugin, MethodCallHandler {
    private lateinit var channel: MethodChannel
    private lateinit var context: Context
    private var network: MethodChannel? = null
    private var worker: ExecutorService? = null
    private val main = Handler(Looper.getMainLooper())
    private val keys = SecretKeyWrapper(AndroidKeySource())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        worker = Executors.newSingleThreadExecutor()
        channel = MethodChannel(binding.binaryMessenger, "fluent_sqflite_background/secrets")
        channel.setMethodCallHandler(this)
        network = MethodChannel(binding.binaryMessenger, "fluent_sqflite_background/network").also { it.setMethodCallHandler(::onNetworkCall) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        network?.setMethodCallHandler(null)
        network = null
        worker?.shutdown() // every WorkManager engine has its own plugin: no thread is left behind
        worker = null
    }

    /** `unmetered`: whether the active network costs nothing; no network counts as metered. */
    private fun onNetworkCall(call: MethodCall, result: Result) {
        if (call.method != "unmetered") return result.notImplemented()
        try {
            val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            result.success(!manager.isActiveNetworkMetered)
        } catch (e: Exception) {
            result.error("unavailable", e.javaClass.simpleName, null)
        }
    }

    override fun onMethodCall(call: MethodCall, result: Result) {
        try {
            (worker ?: throw java.util.concurrent.RejectedExecutionException()).execute {
                // Every call gets an answer, also when something here throws: a Dart call never waits forever.
                val answer = try {
                    SecretsAnswer.of(call.method, { name -> call.argument<Any>(name) }, { context.noBackupFilesDir.absolutePath }, keys)
                } catch (e: Throwable) {
                    SecretsAnswer.Error("unavailable", e.javaClass.simpleName)
                } finally {
                    if (call.method == "wrap") (call.argument<Any>("key") as? ByteArray)?.fill(0) // the channel's copy of the store key
                }
                main.post {
                    when (answer) {
                        is SecretsAnswer.Value -> {
                            result.success(answer.value) // encoded at once
                            if (call.method == "unwrap") (answer.value as? ByteArray)?.fill(0)
                        }
                        is SecretsAnswer.Error -> result.error(answer.code, answer.message, null)
                        SecretsAnswer.NotImplemented -> result.notImplemented()
                    }
                }
            }
        } catch (e: java.util.concurrent.RejectedExecutionException) {
            result.error("unavailable", "the plugin was detached", null)
        }
    }
}

/** The keys of the Android Keystore (AES-256-GCM, randomized encryption, never exported). */
class AndroidKeySource : KeySource {
    // Loaded once per plugin (one worker thread uses it); a failed load is tried again on the next call.
    private var loaded: KeyStore? = null

    private fun store(): KeyStore = loaded ?: KeyStore.getInstance(STORE).apply { load(null) }.also { loaded = it }

    override fun newKey(): Pair<String, SecretKey> {
        val bytes = ByteArray(12).also { SecureRandom().nextBytes(it) }
        val alias = SecretKeyWrapper.PREFIX + bytes.joinToString("") { "%02x".format(it) }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, STORE)
        generator.init(
            KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .setRandomizedEncryptionRequired(true)
                .build()
        )
        return alias to generator.generateKey()
    }

    override fun key(alias: String): SecretKey? = store().getKey(alias, null) as? SecretKey

    override fun aliases(): List<String> {
        return store().aliases().toList().filter { it.startsWith(SecretKeyWrapper.PREFIX) }
    }

    override fun created(alias: String): Long = store().getCreationDate(alias)?.time ?: 0L

    override fun delete(alias: String) = store().deleteEntry(alias)

    private companion object {
        const val STORE = "AndroidKeyStore"
    }
}
