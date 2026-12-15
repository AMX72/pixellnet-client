package com.hiddify.hiddify.bg

import com.hiddify.hiddify.bg.policy.Src
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNotNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import java.io.File
import javax.imageio.ImageIO

/**
 * Значок плитки быстрых настроек и малый значок уведомления (15.12.2026, просьба владельца): Android рисует оба ТОЛЬКО по
 * прозрачности (маска), поэтому цветной значок приложения показывался белым квадратом. Нужен одноцветный значок с прозрачным
 * фоном `ic_qs_tile` во всех плотностях; плитка и уведомление берут именно его. Платформенный Kotlin без Android SDK не собрать —
 * манифест и исходник читаем как текст, а картинки — настоящим разбором PNG.
 */
class TileIconTest {
    private val res = File(System.getProperty("res.dir"))
    private val manifest = File(System.getProperty("manifest.file")).readText(Charsets.UTF_8).replace("\r\n", "\n")
    private val densities = listOf("mdpi", "hdpi", "xhdpi", "xxhdpi", "xxxhdpi")

    private fun png(density: String) = File(res, "drawable-$density/ic_qs_tile.png")

    @Test
    fun `the tile icon exists in all five densities and is a real PNG`() {
        for (d in densities) {
            val f = png(d)
            assertTrue(f.isFile, "нет ${f.path}: на этой плотности экрана значок не найдётся")
            val head = f.readBytes().take(8).map { it.toInt() and 0xFF }
            assertEquals(listOf(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A), head, "$d: не PNG")
        }
    }

    @Test
    fun `the icon is a mask, not a square - transparent background and an opaque drawing, one colour`() {
        for (d in densities) {
            val img = ImageIO.read(png(d))
            assertNotNull(img, "$d: PNG не читается")
            var transparent = 0
            var opaque = 0
            val colours = HashSet<Int>()
            for (y in 0 until img.height) for (x in 0 until img.width) {
                val argb = img.getRGB(x, y)
                val alpha = argb ushr 24
                if (alpha == 0) transparent++ else if (alpha > 200) {
                    opaque++
                    colours.add(argb and 0xFFFFFF)
                }
            }
            val total = img.width * img.height
            assertTrue(transparent * 100 / total >= 20, "$d: прозрачных точек меньше 20% — система нарисует белый квадрат")
            assertTrue(opaque * 100 / total >= 5, "$d: рисунка почти нет")
            assertEquals(setOf(0xFFFFFF), colours, "$d: значок маски — белый, без цветов (цвет задаёт система)")
        }
    }

    @Test
    fun `the quick settings tile and the status bar notification use this icon, not the coloured launcher icons`() {
        val tile = Regex("""<service\b[^>]*?\.bg\.TileService[^>]*?>""", RegexOption.DOT_MATCHES_ALL).find(manifest)?.value
            ?: error("в манифесте нет службы плитки .bg.TileService")
        assertTrue(tile.contains("""android:icon="@drawable/ic_qs_tile""""), "плитка: $tile")
        assertFalse(tile.contains("ic_launcher"), "плитка: цветной значок приложения даёт белый квадрат")

        val note = Src.code("bg/ServiceNotification.kt")
        assertEquals(1, Regex("""\.setSmallIcon\(""").findAll(note).count(), "малый значок уведомления службы задан в одном месте")
        assertTrue(note.contains(".setSmallIcon(R.drawable.ic_qs_tile)"), "уведомление службы")
    }
}
