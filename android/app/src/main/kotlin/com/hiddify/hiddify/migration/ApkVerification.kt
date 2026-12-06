package com.hiddify.hiddify.migration

// T-027, шаг 3 (А2.7) — проверка СКАЧАННОГО файла до установки (проект переезда, 3.3 п. 3; риск Р-11).
// Сам вызов `PackageManager.getPackageArchiveInfo(путь, GET_SIGNING_CERTIFICATES)` — в migration/platform/ApkInspector;
// здесь только решение «годится или нет» по тому, что вернула система. Чистый Kotlin: тесты без Android SDK.
//
// Ждём две вещи, обе зашиты в сборку, а не взяты из файла или из `latest.json`:
//  - имя пакета (мост проверяет `com.pxllnet.app`, обычный обновлятор — свой пакет);
//  - ровно один подписант и его SHA-256 (мост — отпечаток v3, обновлятор — отпечаток собственной подписи).
// Не прошло — файл удаляется (это делает вызывающий; здесь только вердикт).

/** Что система рассказала про файл. Любое поле может быть null: система не смогла разобрать. */
data class ApkFacts(
    val packageName: String?,
    /** SHA-256 (hex) каждого ТЕКУЩЕГО сертификата подписи файла. null — подписей система не показала. */
    val signerSha256: List<String>?,
    val versionName: String? = null,
    /**
     * SHA-256 (hex) сертификатов ИСТОРИИ подписи файла (`signingCertificateHistory`, API 28+): прежние ключи цепочки смены
     * ключа и текущий. null — истории нет. Нужна только обновлению самого себя (Р-7): мост историю не принимает.
     */
    val signerHistorySha256: List<String>? = null,
) {
    /** Без отпечатков: в журнал и в ответ идут только вердикт и версия. */
    override fun toString(): String = "ApkFacts(package=$packageName, signers=${signerSha256?.size}, version=$versionName)"
}

enum class ApkVerdict(val wire: String) {
    OK("ok"),

    /** Система не смогла разобрать файл (битый, обрезанный, не APK). */
    NOT_AN_APK("not_an_apk"),

    /** Пакет не тот. */
    WRONG_PACKAGE("wrong_package"),

    /** У файла нет подписи. */
    NO_SIGNATURE("no_signature"),

    /** Больше одного подписанта. */
    MULTIPLE_SIGNERS("multiple_signers"),

    /** Подпись не та. */
    WRONG_SIGNATURE("wrong_signature"),
}

object ApkVerification {
    /**
     * @param facts ответ системы про файл (null — система вернула «ничего»)
     * @param expectedPackage ожидаемое имя пакета
     * @param expectedCertSha256 ожидаемый отпечаток: 64 hex, допускаются двоеточия и любой регистр
     * @throws IllegalArgumentException ожидания испорчены (ошибка сборки, а не файла) — «закрыто»: файл не принимается
     */
    fun check(facts: ApkFacts?, expectedPackage: String, expectedCertSha256: String, acceptHistory: Boolean = false): ApkVerdict {
        require(MigrationRules.isPackageName(expectedPackage)) { "ожидаемый пакет: неверное имя" }
        val expected = PeerVerifier.normalizeSha256(expectedCertSha256)
        require(MigrationRules.isHwId(expected)) { "ожидаемый отпечаток: нужно 64 шестнадцатеричных знака" }

        val pkg = facts?.packageName
        if (facts == null || pkg == null || pkg.isEmpty()) return ApkVerdict.NOT_AN_APK
        if (pkg != expectedPackage) return ApkVerdict.WRONG_PACKAGE
        val signers = facts.signerSha256
        if (signers == null || signers.isEmpty()) return ApkVerdict.NO_SIGNATURE
        if (signers.size > 1) return ApkVerdict.MULTIPLE_SIGNERS
        if (PeerVerifier.normalizeSha256(signers[0]) == expected) return ApkVerdict.OK
        // Р-7: ключ приложения сменили (v3 → v4). Файл подписан новым ключом, а установленный сертификат есть в истории
        // файла — принимаем; доказательство смены Android проверит сам при установке. Только для обновления самого себя.
        if (acceptHistory && facts.signerHistorySha256?.any { PeerVerifier.normalizeSha256(it) == expected } == true) {
            return ApkVerdict.OK
        }
        return ApkVerdict.WRONG_SIGNATURE
    }
}
