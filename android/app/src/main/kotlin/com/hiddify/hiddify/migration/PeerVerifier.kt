package com.hiddify.hiddify.migration

/**
 * Что система сообщает о пакетах. В приложении — PackageManagerPeerSource (migration/platform), в тестах — подставной.
 * Это ЕДИНСТВЕННЫЙ источник правды: имя пакета и подпись мы не берём ни из аргументов вызова, ни из пакета передачи.
 */
interface PeerSource {
    /** Пакеты, которым принадлежит UID вызывающего (Binder.getCallingUid()). Пусто — система ничего не показала. */
    fun packagesForUid(uid: Int): List<String>

    /**
     * SHA-256 (hex, строчные) каждого ТЕКУЩЕГО сертификата подписи пакета. null — пакета нет или он не виден
     * (на Android 11+ без `<queries>` чужой пакет не виден — это тоже отказ). История ротации ключа не учитывается.
     */
    fun signerSha256(packageName: String): List<String>?

    /** Какому пакету принадлежит провайдер с этим authority; null — такого провайдера нет. */
    fun providerPackage(authority: String): String?
}

/** Итог проверки вызывающего (сторона моста). Всё, кроме [ALLOWED], — отказ (SecurityException). */
enum class CallerCheck {
    ALLOWED,

    /** Вызов из собственного процесса (в том числе потерянный Binder-поток). */
    OWN_UID,

    /** Система не назвала ни одного пакета для UID. */
    NO_PACKAGES,

    /** Под UID несколько пакетов (sharedUserId) — не разбираем, отказ. */
    SHARED_UID,

    /** Единственный пакет — не тот, что ждём. */
    WRONG_PACKAGE,

    /** Пакет нужный, но система его не показала (нет `<queries>`) или подписей у него нет. */
    PEER_NOT_VISIBLE,

    /** У пакета несколько подписантов. */
    MULTIPLE_SIGNERS,

    /** Подпись не та, что зашита. */
    WRONG_SIGNATURE,
}

/** Итог проверки второго приложения (сторона нового приложения, ДО любого звонка). Строки — для Dart (`PeerStatus`). */
enum class PeerState(val wire: String) {
    TRUSTED("trusted"),
    NOT_INSTALLED("not_installed"),
    NO_PROVIDER("no_provider"),
    UNTRUSTED("untrusted"),
}

/**
 * Сверка с тем, что зашито в сборку: пакет второго приложения (BuildConfig.PEER_APP_ID) и SHA-256 его сертификата
 * (BuildConfig.PEER_CERT_SHA256). Чистая логика: система приходит через [PeerSource].
 */
class PeerVerifier(val expectedPackage: String, expectedCertSha256: String) {
    private val expectedSha256: String = normalizeSha256(expectedCertSha256)

    init {
        require(MigrationRules.isPackageName(expectedPackage)) { "PEER_APP_ID: неверное имя пакета" }
        require(MigrationRules.hwId.matches(expectedSha256)) { "PEER_CERT_SHA256: нужно 64 шестнадцатеричных знака" }
    }

    /**
     * Сторона МОСТА, первая строка `call()` на потоке Binder: кто звонит. [callingUid] — `Binder.getCallingUid()`,
     * [ownUid] — `Process.myUid()`. Данные не отдавать, пока не [CallerCheck.ALLOWED].
     */
    fun checkCaller(callingUid: Int, ownUid: Int, source: PeerSource): CallerCheck {
        if (callingUid == ownUid) return CallerCheck.OWN_UID
        val packages = source.packagesForUid(callingUid)
        if (packages.isEmpty()) return CallerCheck.NO_PACKAGES
        if (packages.size > 1) return CallerCheck.SHARED_UID
        if (packages[0] != expectedPackage) return CallerCheck.WRONG_PACKAGE
        val signers = source.signerSha256(expectedPackage)
        if (signers == null || signers.isEmpty()) return CallerCheck.PEER_NOT_VISIBLE
        if (signers.size > 1) return CallerCheck.MULTIPLE_SIGNERS
        if (normalizeSha256(signers[0]) != expectedSha256) return CallerCheck.WRONG_SIGNATURE
        return CallerCheck.ALLOWED
    }

    /**
     * Сторона НОВОГО приложения: можно ли звонить мосту. Порядок: пакет стоит → подпись совпала → провайдер с нужным authority
     * принадлежит именно этому пакету. Подмена имени authority чужой программой даёт [PeerState.UNTRUSTED].
     */
    fun checkPeer(source: PeerSource): PeerState {
        val signers = source.signerSha256(expectedPackage) ?: return PeerState.NOT_INSTALLED
        if (signers.size != 1 || normalizeSha256(signers[0]) != expectedSha256) return PeerState.UNTRUSTED
        val owner = source.providerPackage(MigrationContract.authorityFor(expectedPackage)) ?: return PeerState.NO_PROVIDER
        if (owner != expectedPackage) return PeerState.UNTRUSTED
        return PeerState.TRUSTED
    }

    companion object {
        /** Убирает `:` и пробелы, строчные. Так `apksigner`/`keytool` (`0E:59:…`) и BuildConfig (`0e59…`) сравниваются одинаково. */
        fun normalizeSha256(s: String): String = s.replace(":", "").replace(" ", "").lowercase()
    }
}
