package com.ibetter.clone.ibetter

import android.util.Base64
import org.json.JSONObject
import java.util.zip.GZIPInputStream
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

internal object QingsongRelayCrypto {
    data class Material(val pc2phoneTopic: String, val phone2pcTopic: String, val aesKey: ByteArray)

    fun deriveRelayMaterial(secret: String): Material {
        fun mac(key: ByteArray, bytes: ByteArray) = Mac.getInstance("HmacSHA256").run {
            init(SecretKeySpec(key, "HmacSHA256"))
            doFinal(bytes)
        }
        val prk = mac(
            "qingsong-rili-e2ee-v2-salt".toByteArray(Charsets.UTF_8),
            secret.trim().toByteArray(Charsets.UTF_8),
        )
        fun expand(info: String) = mac(prk, info.toByteArray(Charsets.UTF_8) + byteArrayOf(1))
        fun topic(name: String) = expand("qingsong:topic:$name:v2").take(16)
            .joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }
        return Material(
            "qs2-d-" + topic("pc2phone"),
            "qs2-u-" + topic("phone2pc"),
            expand("qingsong:aes256gcm:v2"),
        )
    }

    fun decryptFrameBlob(blob: String, material: Material, direction: String = "pc2phone"): JSONObject? =
        runCatching {
            val bytes = Base64.decode(blob, Base64.URL_SAFE or Base64.NO_WRAP)
            require(bytes.size > 28)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(
                Cipher.DECRYPT_MODE,
                SecretKeySpec(material.aesKey, "AES"),
                GCMParameterSpec(128, bytes, 0, 12),
            )
            cipher.updateAAD("qs2:$direction".toByteArray(Charsets.UTF_8))
            val compressed = cipher.doFinal(bytes, 12, bytes.size - 12)
            val json = GZIPInputStream(compressed.inputStream()).bufferedReader(Charsets.UTF_8).use {
                it.readText()
            }
            JSONObject(json).takeIf { it.optInt("v") == 2 }
        }.getOrNull()

    class ChunkAssembler {
        private data class Batch(val start: Long, val parts: Array<String?>)
        private val pending = linkedMapOf<String, Batch>()
        private val pattern = Regex("""qs2\.([a-f0-9]{12})\.([1-9]\d?)\.([1-9]\d?)\.([A-Za-z0-9_-]{1,2400}={0,2})""")

        val hasPending: Boolean
            get() = pending.isNotEmpty()

        fun add(frame: String): String? {
            val (id, part, total, data) = pattern.matchEntire(frame.trim())?.destructured ?: return null
            val count = total.toInt()
            val index = part.toInt() - 1
            if (count > 32 || index >= count) return null
            val now = System.nanoTime()
            pending.entries.removeAll { now - it.value.start >= 300_000_000_000L }
            if (pending.size >= 64 && id !in pending) pending.remove(pending.keys.first())
            val parts = pending.getOrPut(id) { Batch(now, arrayOfNulls(count)) }.parts
            if (parts.size != count) return null
            parts[index] = data
            if (parts.any { it == null }) return null
            pending.remove(id)
            return parts.joinToString("")
        }
    }
}
