// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

package dev.fluentsqflite.fluent_sqflite_background

import java.nio.ByteBuffer
import java.security.InvalidKeyException
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Where the AES keys that wrap the store key live: the Android Keystore in the app, memory in JVM tests. */
interface KeySource {
    /** Makes a new key under a new, never used alias; returns the alias and the key. */
    fun newKey(): Pair<String, SecretKey>

    /** The key of [alias], or null when it cannot be read. Any exception is a passing failure. */
    fun key(alias: String): SecretKey?

    /** The aliases of this plugin, in any order. */
    fun aliases(): List<String>

    /** When the key of [alias] was made (only compared with each other). */
    fun created(alias: String): Long

    /** Deletes the key of [alias]. */
    fun delete(alias: String)
}

/** The key is gone or is another one: the store treats it as lost (the channel error `missing`). */
class MissingKeyException(message: String) : Exception(message)

/** What a channel call answers (kept apart from the channel so the mapping is tested on the JVM). */
sealed class SecretsAnswer {
    data class Value(val value: Any?) : SecretsAnswer()
    data class Error(val code: String, val message: String?) : SecretsAnswer()
    object NotImplemented : SecretsAnswer()

    companion object {
        /**
         * Runs [method] with [keys]; [arg] reads an argument. [MissingKeyException] is `missing`; anything else, also an
         * [Error], is `unavailable` (passing: nothing is treated as lost by mistake, and the Dart call always ends).
         */
        fun of(method: String, arg: (String) -> Any?, directory: () -> String, keys: SecretKeyWrapper): SecretsAnswer = try {
            when (method) {
                "directory" -> Value(directory())
                "wrap" -> Value(keys.wrap(arg("key") as ByteArray, arg("create") as? Boolean ?: false))
                "unwrap" -> Value(keys.unwrap(arg("wrapped") as ByteArray))
                "forget" -> { keys.forget(); Value(null) }
                "forgetExcept" -> { keys.forgetExcept(arg("wrapped") as ByteArray); Value(null) }
                "hasKeys" -> Value(keys.hasKeys())
                else -> NotImplemented
            }
        } catch (e: MissingKeyException) {
            Error("missing", e.message)
        } catch (e: Throwable) {
            Error("unavailable", "${e.javaClass.simpleName}: ${e.message}")
        }
    }
}

/**
 * Wraps and unwraps the store key with AES-256-GCM keys of a [KeySource] (pure: no Android types, tested on the JVM).
 *
 * A wrapped key is `1 | alias length | alias (UTF-8) | iv (12) | ciphertext + tag (16)`, bound to the AAD
 * `fluent_secrets store key`. Every `create` makes a new alias (never reused). A wrong or changed blob, an alias not
 * of this plugin, a key that is gone or invalidated, and a tag that does not match are [MissingKeyException]; any
 * other error (also an unrecoverable key: Keystore2 throws it for passing errors) is passing (`unavailable`).
 */
class SecretKeyWrapper(private val source: KeySource) {
    fun wrap(key: ByteArray, create: Boolean): ByteArray {
        val (alias, secret) = if (create) source.newKey() else newest().let { it to keyOf(it) }
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, secret)
        cipher.updateAAD(AAD)
        val body = cipher.doFinal(key)
        val name = alias.toByteArray(Charsets.UTF_8)
        require(name.size in 1..255) { "alias too long" }
        val iv = cipher.iv
        require(iv.size == IV_LENGTH) { "unexpected iv length ${iv.size}" }
        return ByteBuffer.allocate(2 + name.size + iv.size + body.size)
            .put(VERSION).put(name.size.toByte()).put(name).put(iv).put(body).array()
    }

    /** The alias [wrapped] was made with; [MissingKeyException] when it is not a blob of this provider. */
    fun aliasOf(wrapped: ByteArray): String {
        if (wrapped.size < 2 + 1 + IV_LENGTH + TAG_LENGTH || wrapped[0] != VERSION) throw MissingKeyException("not a key wrapped by this provider")
        val nameLength = wrapped[1].toInt() and 0xff
        if (nameLength == 0 || wrapped.size < 2 + nameLength + IV_LENGTH + TAG_LENGTH) throw MissingKeyException("not a key wrapped by this provider")
        val alias = String(wrapped, 2, nameLength, Charsets.UTF_8)
        if (!alias.startsWith(PREFIX)) throw MissingKeyException("not a key wrapped by this provider")
        return alias
    }

    fun unwrap(wrapped: ByteArray): ByteArray {
        val alias = aliasOf(wrapped)
        val ivStart = 2 + (wrapped[1].toInt() and 0xff)
        val secret = keyOf(alias)
        try {
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, secret, GCMParameterSpec(TAG_LENGTH * 8, wrapped, ivStart, IV_LENGTH))
            cipher.updateAAD(AAD)
            return cipher.doFinal(wrapped, ivStart + IV_LENGTH, wrapped.size - ivStart - IV_LENGTH)
        } catch (e: AEADBadTagException) {
            throw MissingKeyException("the platform key is another key")
        } catch (e: InvalidKeyException) {
            // KeyPermanentlyInvalidatedException is an InvalidKeyException (the lock screen was removed, ...).
            if (e.javaClass.simpleName == "KeyPermanentlyInvalidatedException") throw MissingKeyException("the platform key was invalidated")
            throw e
        }
    }

    fun forget() {
        for (alias in source.aliases()) source.delete(alias)
    }

    /** Deletes every key but the one [wrapped] was made with (after a rotation, aliases left by failed tries). */
    fun forgetExcept(wrapped: ByteArray) {
        val keep = aliasOf(wrapped)
        for (alias in source.aliases()) if (alias != keep) source.delete(alias)
    }

    fun hasKeys(): Boolean = source.aliases().isNotEmpty()

    private fun newest(): String = source.aliases().maxByOrNull { source.created(it) } ?: throw MissingKeyException("no platform key yet")

    // A key that is really gone has no alias any more. A key that cannot be read while its alias is listed is passing:
    // before Android 12 getKey answers null when a keystore daemon call fails, and Keystore2 throws
    // UnrecoverableKeyException for passing system errors (left to the caller: `unavailable`).
    private fun keyOf(alias: String): SecretKey {
        source.key(alias)?.let { return it }
        if (alias in source.aliases()) throw IllegalStateException("the platform key could not be read")
        throw MissingKeyException("the platform key is gone")
    }

    companion object {
        const val PREFIX = "fluent_secrets_"
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val VERSION: Byte = 1
        const val IV_LENGTH = 12
        const val TAG_LENGTH = 16
        val AAD = "fluent_secrets store key".toByteArray(Charsets.UTF_8)
    }
}
