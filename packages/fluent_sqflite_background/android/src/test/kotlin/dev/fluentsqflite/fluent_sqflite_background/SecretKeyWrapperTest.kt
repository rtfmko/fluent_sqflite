// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

package dev.fluentsqflite.fluent_sqflite_background

import java.security.UnrecoverableKeyException
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** The keys of a test: AES keys of the JVM in place of the Android Keystore; aliases listed in any order like the real source. */
class MemoryKeySource : KeySource {
    val keys = LinkedHashMap<String, SecretKey>()
    val created = HashMap<String, Long>()
    var made = 0
    var lookups = 0
    var unrecoverable = false
    var lookupNull = false
    var failNewKey: Throwable? = null

    override fun newKey(): Pair<String, SecretKey> {
        failNewKey?.let { throw it }
        val alias = SecretKeyWrapper.PREFIX + "k" + made
        created[alias] = made.toLong()
        made++
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        keys[alias] = key
        return alias to key
    }

    override fun key(alias: String): SecretKey? {
        lookups++
        if (unrecoverable) throw UnrecoverableKeyException("keystore daemon busy")
        if (lookupNull) return null
        return keys[alias]
    }

    // Oldest first: the wrapper must not rely on the order.
    override fun aliases(): List<String> = keys.keys.toList()

    override fun created(alias: String): Long = created[alias] ?: 0L

    override fun delete(alias: String) {
        keys.remove(alias)
    }
}

class SecretKeyWrapperTest {
    private val source = MemoryKeySource()
    private val keys = SecretKeyWrapper(source)
    private val storeKey = ByteArray(32) { it.toByte() }

    private fun missing(block: () -> Unit) {
        try {
            block()
            fail("expected MissingKeyException")
        } catch (e: MissingKeyException) {
            // expected
        }
    }

    @Test
    fun wrapThenUnwrapGivesTheKeyBack() {
        val wrapped = keys.wrap(storeKey, create = true)
        assertArrayEquals(storeKey, keys.unwrap(wrapped))
    }

    @Test
    fun theBlobIsVersionAliasIvAndCiphertextWithTag() {
        val wrapped = keys.wrap(storeKey, create = true)
        val alias = "fluent_secrets_k0".toByteArray()
        assertEquals(1, wrapped[0].toInt())
        assertEquals(alias.size, wrapped[1].toInt())
        assertArrayEquals(alias, wrapped.copyOfRange(2, 2 + alias.size))
        assertEquals(2 + alias.size + 12 + 32 + 16, wrapped.size)
    }

    @Test
    fun everyCreateMakesANewAliasAndAWrapWithoutCreateUsesTheNewest() {
        val first = keys.wrap(storeKey, create = true)
        val second = keys.wrap(storeKey, create = true)
        assertNotEquals(keys.aliasOf(first), keys.aliasOf(second))
        assertEquals(2, source.keys.size)
        assertEquals(keys.aliasOf(second), keys.aliasOf(keys.wrap(storeKey, create = false)))
        assertArrayEquals(storeKey, keys.unwrap(first))
        assertArrayEquals(storeKey, keys.unwrap(second))
    }

    @Test
    fun aWrapWithoutCreateAndNoKeyIsMissing() {
        missing { keys.wrap(storeKey, create = false) }
    }

    @Test
    fun aKeyThatIsGoneIsMissing() {
        val wrapped = keys.wrap(storeKey, create = true)
        keys.forget()
        missing { keys.unwrap(wrapped) }
        assertFalse(keys.hasKeys())
    }

    @Test
    fun anotherKeyUnderTheSameAliasIsMissing() {
        val wrapped = keys.wrap(storeKey, create = true)
        source.keys[keys.aliasOf(wrapped)] = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        missing { keys.unwrap(wrapped) }
    }

    @Test
    fun changedBytesAreMissing() {
        val wrapped = keys.wrap(storeKey, create = true)
        for (i in listOf(wrapped.size - 1, wrapped.size - 20, 2 + 17 + 3)) {
            val changed = wrapped.copyOf()
            changed[i] = (changed[i].toInt() xor 1).toByte()
            missing { keys.unwrap(changed) }
        }
    }

    @Test
    fun blobsThatAreNotOursAreMissing() {
        val wrapped = keys.wrap(storeKey, create = true)
        missing { keys.unwrap(wrapped.copyOf(10)) } // truncated
        missing { keys.unwrap(byteArrayOf(2) + wrapped.copyOfRange(1, wrapped.size)) } // another version
        missing { keys.unwrap(byteArrayOf(1, 0) + wrapped.copyOfRange(2, wrapped.size)) } // no alias
        missing { keys.unwrap(byteArrayOf(1, 200.toByte()) + wrapped.copyOfRange(2, wrapped.size)) } // alias past the end
        val foreign = "other_alias_00000".toByteArray()
        source.keys["other_alias_00000"] = source.keys.values.first()
        missing { keys.unwrap(byteArrayOf(1, foreign.size.toByte()) + foreign + wrapped.copyOfRange(2 + 17, wrapped.size)) }
    }

    @Test
    fun anUnrecoverableKeyIsPassingNotMissing() {
        val wrapped = keys.wrap(storeKey, create = true)
        source.unrecoverable = true
        try {
            keys.unwrap(wrapped)
            fail("expected an error")
        } catch (e: MissingKeyException) {
            fail("an unrecoverable key must not count as lost")
        } catch (e: UnrecoverableKeyException) {
            // passing: the channel answers `unavailable`
        }
        source.unrecoverable = false
        assertArrayEquals(storeKey, keys.unwrap(wrapped))
    }

    @Test
    fun aKeyThatCannotBeReadWhileItsAliasIsListedIsPassingNotMissing() {
        // Android before 12: KeyStore.getKey answers null when the keystore daemon fails a call.
        val wrapped = keys.wrap(storeKey, create = true)
        source.lookupNull = true
        try {
            keys.unwrap(wrapped)
            fail("expected an error")
        } catch (e: MissingKeyException) {
            fail("a key whose alias is still listed must not count as lost")
        } catch (e: IllegalStateException) {
            // passing: the channel answers `unavailable`
        }
        source.lookupNull = false
        assertArrayEquals(storeKey, keys.unwrap(wrapped))
    }

    @Test
    fun aNewKeyIsUsedAsMadeWithoutReadingItBack() {
        source.lookupNull = true
        val wrapped = keys.wrap(storeKey, create = true)
        assertEquals(0, source.lookups)
        source.lookupNull = false
        assertArrayEquals(storeKey, keys.unwrap(wrapped))
    }

    @Test
    fun forgetExceptKeepsOnlyTheKeyOfTheWrap() {
        keys.wrap(storeKey, create = true)
        val kept = keys.wrap(storeKey, create = true)
        keys.wrap(storeKey, create = true)
        keys.forgetExcept(kept)
        assertEquals(listOf(keys.aliasOf(kept)), source.aliases())
        assertArrayEquals(storeKey, keys.unwrap(kept))
        assertTrue(keys.hasKeys())
    }

    @Test
    fun forgetExceptOfABlobNotOursDeletesNothing() {
        keys.wrap(storeKey, create = true)
        missing { keys.forgetExcept(byteArrayOf(9, 9, 9)) }
        assertEquals(1, source.keys.size)
    }
}

class SecretsAnswerTest {
    private val source = MemoryKeySource()
    private val keys = SecretKeyWrapper(source)

    private fun call(method: String, vararg args: Pair<String, Any?>): SecretsAnswer =
        SecretsAnswer.of(method, { name -> args.toMap()[name] }, { "/data/no_backup" }, keys)

    @Test
    fun everyMethodAnswers() {
        assertEquals(SecretsAnswer.Value("/data/no_backup"), call("directory"))
        assertEquals(SecretsAnswer.Value(false), call("hasKeys"))
        val wrapped = (call("wrap", "key" to ByteArray(32), "create" to true) as SecretsAnswer.Value).value as ByteArray
        assertArrayEquals(ByteArray(32), (call("unwrap", "wrapped" to wrapped) as SecretsAnswer.Value).value as ByteArray)
        assertEquals(SecretsAnswer.Value(true), call("hasKeys"))
        assertEquals(SecretsAnswer.Value(null), call("forgetExcept", "wrapped" to wrapped))
        assertEquals(SecretsAnswer.Value(null), call("forget"))
        assertEquals(SecretsAnswer.Value(false), call("hasKeys"))
        assertEquals(SecretsAnswer.NotImplemented, call("readKey"))
    }

    @Test
    fun aGoneKeyIsMissingAndOtherFailuresAreUnavailable() {
        assertEquals("missing", (call("wrap", "key" to ByteArray(32), "create" to false) as SecretsAnswer.Error).code)
        source.failNewKey = IllegalStateException("keystore busy")
        val busy = call("wrap", "key" to ByteArray(32), "create" to true) as SecretsAnswer.Error
        assertEquals("unavailable", busy.code)
        assertTrue(busy.message!!.contains("IllegalStateException"))
        source.failNewKey = OutOfMemoryError("no memory") // an Error too: the Dart call must end
        assertEquals("unavailable", (call("wrap", "key" to ByteArray(32), "create" to true) as SecretsAnswer.Error).code)
        assertEquals("unavailable", (call("unwrap", "wrapped" to "not bytes") as SecretsAnswer.Error).code)
        assertEquals("unavailable", (call("wrap", "key" to "not bytes", "create" to true) as SecretsAnswer.Error).code)
        assertEquals("unavailable", (call("wrap", "create" to true) as SecretsAnswer.Error).code) // no key at all
    }
}
