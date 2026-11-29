package com.hiddify.hiddify.migration

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File
import java.lang.reflect.Modifier

/**
 * T-027, шаг 2: имена, коды и пределы договора в Kotlin и в Dart обязаны совпасть. Тест читает исходник Dart
 * (lib/features/migration/migration_contract.dart) и сверяет каждую константу с Kotlin по отражению: переименовали код
 * с одной стороны — тест падает, а не ломается перенос у людей.
 */
class DartParityTest {
    private val dart = File(System.getProperty("dart.contract")).readText(Charsets.UTF_8)

    /** `abstract final class X { … }` → имя → тело (до следующего класса). */
    private fun dartClasses(): Map<String, String> {
        val re = Regex("""abstract final class (\w+) \{""")
        val ms = re.findAll(dart).toList()
        val out = LinkedHashMap<String, String>()
        for ((i, m) in ms.withIndex()) {
            val end = if (i + 1 < ms.size) ms[i + 1].range.first else dart.length
            out[m.groupValues[1]] = dart.substring(m.range.last, end)
        }
        return out
    }

    private fun camelToUpperSnake(s: String): String = s.replace(Regex("([a-z0-9])([A-Z])"), "$1_$2").uppercase()

    /** Константы Dart класса: `static const String name = 'v';` / `static const int name = 1;` → ВЕРХНИЙ_РЕГИСТР → значение. */
    private fun dartConstants(body: String): Map<String, Any> {
        val out = LinkedHashMap<String, Any>()
        for (m in Regex("""static const (String|int) (\w+) = ([^;]+);""").findAll(body)) {
            val (type, name, raw) = m.destructured
            out[camelToUpperSnake(name)] = if (type == "int") raw.trim().replace("_", "").toInt() else raw.trim().removeSurrounding("'")
        }
        return out
    }

    private fun kotlinConstants(cls: Class<*>): Map<String, Any> {
        val out = LinkedHashMap<String, Any>()
        for (f in cls.declaredFields) {
            if (!Modifier.isStatic(f.modifiers) || !Modifier.isFinal(f.modifiers)) continue
            if (f.type != String::class.java && f.type != Int::class.javaPrimitiveType) continue
            f.isAccessible = true
            out[f.name] = f.get(null)
        }
        return out
    }

    private fun check(name: String, cls: Class<*>) {
        val d = dartConstants(dartClasses().getValue(name))
        val k = kotlinConstants(cls)
        assertTrue(d.size >= 5, "$name: в Dart нашлось слишком мало констант (${d.size}) — разбор исходника сломан?")
        assertEquals(d.toSortedMap(), k.toSortedMap(), "$name: Dart и Kotlin разошлись")
    }

    @Test
    fun `MigrationContract - names and values are the same in Dart and Kotlin`() = check("MigrationContract", MigrationContract::class.java)

    @Test
    fun `MigrationLimits - the same limits`() = check("MigrationLimits", MigrationLimits::class.java)

    @Test
    fun `MigrationErrors - the same codes`() = check("MigrationErrors", MigrationErrors::class.java)

    @Test
    fun `the set of bundle error codes is the same`() {
        val m = Regex("""static const Set<String> bundle = \{([^}]*)\}""").find(dart)!!
        val names = m.groupValues[1].split(',').map { it.trim().removeSuffix("//").trim() }.filter { it.isNotEmpty() }
        val dartCodes = names.map { dartConstants(dartClasses().getValue("MigrationErrors")).getValue(camelToUpperSnake(it)) }.toSet()
        assertEquals(dartCodes, MigrationErrors.BUNDLE)
        assertEquals(13, MigrationErrors.BUNDLE.size)
    }

    @Test
    fun `authority is the bridge package plus migration`() {
        assertEquals("com.pixellnet.vpn.migration", MigrationContract.authorityFor("com.pixellnet.vpn"))
        assertEquals("com.pixellnet.vpn.mig.migration", MigrationContract.authorityFor("com.pixellnet.vpn.mig"))
    }
}
