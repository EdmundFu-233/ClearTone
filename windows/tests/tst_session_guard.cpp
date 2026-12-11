#include <QtTest>

#include "Core/Models/MusicError.h"
#include "Core/Networking/SessionExpiryGuard.h"
#include "Providers/Netease/NeteaseProvider.h"

using namespace ct;

class SessionExpiryGuardTests : public QObject {
    Q_OBJECT

private slots:
    void testSingleRejectionNeverDeclaresExpiry();
    void testSecondRejectionAsksForProbe();
    void testProbeSucceedingKeepsSessionAlive();
    void testOnlyConfirmedUnauthenticatedDeclaresExpiry();
    void testTransientFailureAllowsAnotherProbe();
    void testProbeResetsSuspicionCount();
    void testResetClearsSuspicionAndProbing();
    void testResetInvalidatesDelayedProbeWithoutTouchingNextSession();
    void testProbeInFlightSuppressesFurtherProbes();
    void testAccountProbeResponseClassification();
    void testAccountProbeErrorClassification();
    void testThresholdIsTwo();
    void testHelperAuthFailureIsDistinctFromSessionExpiry();
    void testRiskRejectionMessageDoesNotTellUserToRelogin();
};

void SessionExpiryGuardTests::testSingleRejectionNeverDeclaresExpiry()
{
    SessionExpiryGuard guard;
    QCOMPARE(guard.noteRejection(), SessionGuardDecision::Ignore);
    QCOMPARE(guard.suspicionCount(), 1);
}

void SessionExpiryGuardTests::testSecondRejectionAsksForProbe()
{
    SessionExpiryGuard guard;
    guard.noteRejection();
    QCOMPARE(guard.noteRejection(), SessionGuardDecision::ProbeSession);
    QVERIFY(guard.isProbing());
    const auto ticket = guard.activeProbeTicket();
    QVERIFY(ticket.has_value());
    QVERIFY(ticket->probeID != 0);
}

void SessionExpiryGuardTests::testProbeSucceedingKeepsSessionAlive()
{
    SessionExpiryGuard guard;
    guard.noteRejection();
    guard.noteRejection();
    QCOMPARE(guard.resolveProbe(*guard.activeProbeTicket(), SessionProbeResult::Alive),
        SessionGuardDecision::SessionAlive);
}

void SessionExpiryGuardTests::testOnlyConfirmedUnauthenticatedDeclaresExpiry()
{
    SessionExpiryGuard guard;
    guard.noteRejection();
    guard.noteRejection();
    QCOMPARE(guard.resolveProbe(*guard.activeProbeTicket(), SessionProbeResult::ConfirmedUnauthenticated),
        SessionGuardDecision::SessionExpired);
}

void SessionExpiryGuardTests::testTransientFailureAllowsAnotherProbe()
{
    SessionExpiryGuard guard;
    guard.noteRejection();
    guard.noteRejection();
    const SessionProbeTicket first = *guard.activeProbeTicket();

    QCOMPARE(guard.resolveProbe(first, SessionProbeResult::Indeterminate),
        SessionGuardDecision::SessionIndeterminate);
    QVERIFY(!guard.isProbing());
    QCOMPARE(guard.suspicionCount(), SessionExpiryGuard::suspicionThreshold);

    QCOMPARE(guard.noteRejection(), SessionGuardDecision::ProbeSession);
    const SessionProbeTicket second = *guard.activeProbeTicket();
    QCOMPARE(second.generation, first.generation);
    QVERIFY(second.probeID != first.probeID);

    QCOMPARE(guard.resolveProbe(first, SessionProbeResult::ConfirmedUnauthenticated),
        SessionGuardDecision::Ignore);
    QVERIFY(guard.isProbing());
    QCOMPARE(guard.resolveProbe(second, SessionProbeResult::Alive),
        SessionGuardDecision::SessionAlive);
}

void SessionExpiryGuardTests::testProbeResetsSuspicionCount()
{
    SessionExpiryGuard guard;
    guard.noteRejection();
    guard.noteRejection();
    guard.resolveProbe(*guard.activeProbeTicket(), SessionProbeResult::Alive);
    QCOMPARE(guard.suspicionCount(), 0);
    QVERIFY(!guard.isProbing());
    QCOMPARE(guard.noteRejection(), SessionGuardDecision::Ignore);
}

void SessionExpiryGuardTests::testResetClearsSuspicionAndProbing()
{
    SessionExpiryGuard guard;
    guard.noteRejection();
    guard.noteRejection();
    QVERIFY(guard.isProbing());
    guard.reset();
    QCOMPARE(guard.suspicionCount(), 0);
    QVERIFY(!guard.isProbing());
    QVERIFY(!guard.activeProbeTicket().has_value());
}

void SessionExpiryGuardTests::testResetInvalidatesDelayedProbeWithoutTouchingNextSession()
{
    SessionExpiryGuard guard;
    guard.noteRejection();
    guard.noteRejection();
    const SessionProbeTicket probeA = *guard.activeProbeTicket();

    guard.reset();
    guard.noteRejection();
    guard.noteRejection();
    const SessionProbeTicket probeB = *guard.activeProbeTicket();
    guard.noteRejection();
    QVERIFY(probeB.generation != probeA.generation);

    QCOMPARE(guard.resolveProbe(probeA, SessionProbeResult::Alive), SessionGuardDecision::Ignore);
    QCOMPARE(guard.suspicionCount(), 3);
    QVERIFY(guard.isProbing());
    QCOMPARE(guard.activeProbeTicket()->probeID, probeB.probeID);

    QCOMPARE(guard.resolveProbe(probeA, SessionProbeResult::ConfirmedUnauthenticated),
        SessionGuardDecision::Ignore);
    QCOMPARE(guard.suspicionCount(), 3);
    QVERIFY(guard.isProbing());
    QCOMPARE(guard.activeProbeTicket()->probeID, probeB.probeID);

    QCOMPARE(guard.resolveProbe(probeB, SessionProbeResult::ConfirmedUnauthenticated),
        SessionGuardDecision::SessionExpired);
}

void SessionExpiryGuardTests::testProbeInFlightSuppressesFurtherProbes()
{
    SessionExpiryGuard guard;
    guard.noteRejection();
    guard.noteRejection();
    QVERIFY(guard.isProbing());
    QCOMPARE(guard.noteRejection(), SessionGuardDecision::Ignore);
    QCOMPARE(guard.suspicionCount(), 3);
}

void SessionExpiryGuardTests::testAccountProbeResponseClassification()
{
    QCOMPARE(NeteaseProvider::classifyAccountProbeResponse(
                 QByteArrayLiteral(R"({"code":200,"account":{"id":86080189}})")),
        SessionProbeResult::Alive);
    QCOMPARE(NeteaseProvider::classifyAccountProbeResponse(
                 QByteArrayLiteral(R"({"code":200,"account":{"id":"86080189"}})")),
        SessionProbeResult::Alive);
    QCOMPARE(NeteaseProvider::classifyAccountProbeResponse(
                 QByteArrayLiteral(R"({"code":301,"account":null})")),
        SessionProbeResult::ConfirmedUnauthenticated);
    QCOMPARE(NeteaseProvider::classifyAccountProbeResponse(
                 QByteArrayLiteral(R"({"code":200,"account":null})")),
        SessionProbeResult::ConfirmedUnauthenticated);
    QCOMPARE(NeteaseProvider::classifyAccountProbeResponse(QByteArrayLiteral("not-json")),
        SessionProbeResult::Indeterminate);
    QCOMPARE(NeteaseProvider::classifyAccountProbeResponse(
                 QByteArrayLiteral(R"({"code":200,"profile":null})")),
        SessionProbeResult::Indeterminate);
    QCOMPARE(NeteaseProvider::classifyAccountProbeResponse(
                 QByteArrayLiteral(R"({"code":200,"account":{}})")),
        SessionProbeResult::Indeterminate);
    QCOMPARE(NeteaseProvider::classifyAccountProbeResponse(
                 QByteArrayLiteral(R"({"code":429,"account":null})")),
        SessionProbeResult::Indeterminate);
    QCOMPARE(NeteaseProvider::classifyAccountProbeResponse(
                 QByteArrayLiteral(R"({"code":503,"account":null})")),
        SessionProbeResult::Indeterminate);
}

void SessionExpiryGuardTests::testAccountProbeErrorClassification()
{
    QCOMPARE(NeteaseProvider::classifyAccountProbeError(MusicException::apiError(301, QStringLiteral("未登录"))),
        SessionProbeResult::ConfirmedUnauthenticated);
    QCOMPARE(NeteaseProvider::classifyAccountProbeError(MusicException::sessionExpired()),
        SessionProbeResult::ConfirmedUnauthenticated);

    const QList<MusicException> transientErrors{
        MusicException::networkUnavailable(),
        MusicException::requestTimeout(),
        MusicException::helperProcessTimeout(),
        MusicException::rateLimited(),
        MusicException::apiError(403, QStringLiteral("风控")),
        MusicException::apiError(429, QStringLiteral("限流")),
        MusicException::apiError(500, QStringLiteral("服务器错误")),
        MusicException::apiError(503, QStringLiteral("服务器错误")),
        MusicException::invalidResponse(),
        MusicException::helperAuthFailed(),
        MusicException::unknown(QStringLiteral("临时解析故障")),
    };
    for (const MusicException& error : transientErrors) {
        QCOMPARE(NeteaseProvider::classifyAccountProbeError(error), SessionProbeResult::Indeterminate);
    }
}

void SessionExpiryGuardTests::testThresholdIsTwo()
{
    QCOMPARE(SessionExpiryGuard::suspicionThreshold, 2);
    QVERIFY(SessionExpiryGuard::suspicionThreshold > 1);
}

void SessionExpiryGuardTests::testHelperAuthFailureIsDistinctFromSessionExpiry()
{
    QVERIFY(MusicException::sessionExpired() != MusicException::helperAuthFailed());
    QVERIFY(!MusicException::helperAuthFailed().isRetryable());
}

void SessionExpiryGuardTests::testRiskRejectionMessageDoesNotTellUserToRelogin()
{
    const MusicException error =
        MusicException::apiError(301, QStringLiteral("网易云拒绝了这次请求（可能被风控），稍后重试"));
    QVERIFY(!error.userFacingMessage().contains(QStringLiteral("重新登录")));
    QVERIFY(error.userFacingMessage().contains(QStringLiteral("风控")));
}

QTEST_MAIN(SessionExpiryGuardTests)
#include "tst_session_guard.moc"
