package com.hiddify.hiddify.bg.policy

import java.io.File

/** Исходники приложения как текст (платформенный Kotlin без Android SDK не собрать — ворота читают его глазами). */
object Src {
    private val kotlinDir = File(System.getProperty("kotlin.dir"))

    fun raw(rel: String): String = File(kotlinDir, rel).readText(Charsets.UTF_8).replace("\r\n", "\n")

    /** Код без строк-комментариев: ворота не должны срабатывать на пояснения. */
    fun code(rel: String): String =
        raw(rel).lines().filterNot { it.trim().startsWith("//") || it.trim().startsWith("*") || it.trim().startsWith("/**") }.joinToString("\n")

    /** Кусок кода от [from] до [to] (оба — подстроки без комментариев). */
    fun between(rel: String, from: String, to: String): String {
        val c = code(rel)
        require(c.contains(from)) { "в $rel нет «$from»" }
        return c.substringAfter(from).substringBefore(to)
    }
}
