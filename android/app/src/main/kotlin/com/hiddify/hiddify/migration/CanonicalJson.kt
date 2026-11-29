package com.hiddify.hiddify.migration

/**
 * Каноническая запись JSON: без пробелов, не-ASCII как есть, `"` `\` и управляющие символы экранируются
 * (`\b \f \n \r \t`, остальные < 0x20 — `\u00xx` строчными). Свой писатель, чтобы не зависеть от кодировщиков
 * (Gson по умолчанию экранирует `<>&=` и U+2028 — нам это не нужно). Порядок ключей — как в переданном Map.
 */
object CanonicalJson {
    private const val HEX = "0123456789abcdef"

    fun write(value: Any?): String {
        val sb = StringBuilder()
        write(sb, value)
        return sb.toString()
    }

    private fun write(sb: StringBuilder, v: Any?) {
        when (v) {
            null -> sb.append("null")
            is Boolean -> sb.append(if (v) "true" else "false")
            is Int -> sb.append(v.toString())
            is Long -> sb.append(v.toString())
            is String -> writeString(sb, v)
            is List<*> -> {
                sb.append('[')
                for ((i, e) in v.withIndex()) {
                    if (i > 0) sb.append(',')
                    write(sb, e)
                }
                sb.append(']')
            }
            is Map<*, *> -> {
                sb.append('{')
                var first = true
                for ((k, value) in v) {
                    if (!first) sb.append(',')
                    first = false
                    writeString(sb, k as String)
                    sb.append(':')
                    write(sb, value)
                }
                sb.append('}')
            }
            else -> throw IllegalArgumentException("CanonicalJson: неподдерживаемый тип ${v::class.java.name}")
        }
    }

    private fun writeString(sb: StringBuilder, s: String) {
        sb.append('"')
        for (c in s) {
            when (c) {
                '"' -> sb.append("\\\"")
                '\\' -> sb.append("\\\\")
                '\b' -> sb.append("\\b")
                '\u000C' -> sb.append("\\f")
                '\n' -> sb.append("\\n")
                '\r' -> sb.append("\\r")
                '\t' -> sb.append("\\t")
                else -> {
                    val code = c.code
                    if (code < 0x20) {
                        sb.append("\\u00").append(HEX[code ushr 4]).append(HEX[code and 0x0f])
                    } else {
                        sb.append(c)
                    }
                }
            }
        }
        sb.append('"')
    }
}
