#include <QtTest>

#include "Core/Networking/HTTPClient.h"

using namespace ct;

class RedirectPolicyTests : public QObject {
    Q_OBJECT

private slots:
    void credentialHeadersRequireSameOrigin();
    void unauthenticatedRequestsKeepMediaFriendlyPolicy();
    void headerMatchingIsCaseInsensitive();
};

void RedirectPolicyTests::credentialHeadersRequireSameOrigin()
{
    QCOMPARE(redirectPolicyFor({{QStringLiteral("X-CT-Token"), QStringLiteral("token")}}),
        QNetworkRequest::SameOriginRedirectPolicy);
    QCOMPARE(redirectPolicyFor({{QStringLiteral("X-CT-Cookie"), QStringLiteral("MUSIC_U=x")}}),
        QNetworkRequest::SameOriginRedirectPolicy);
}

void RedirectPolicyTests::unauthenticatedRequestsKeepMediaFriendlyPolicy()
{
    QCOMPARE(redirectPolicyFor({}), QNetworkRequest::NoLessSafeRedirectPolicy);
    QCOMPARE(redirectPolicyFor({{QStringLiteral("Accept"), QStringLiteral("image/*")}}),
        QNetworkRequest::NoLessSafeRedirectPolicy);
}

void RedirectPolicyTests::headerMatchingIsCaseInsensitive()
{
    QCOMPARE(redirectPolicyFor({{QStringLiteral("x-ct-token"), QStringLiteral("x")}}),
        QNetworkRequest::SameOriginRedirectPolicy);
    QCOMPARE(redirectPolicyFor({{QStringLiteral("x-ct-cookie"), QStringLiteral("x")}}),
        QNetworkRequest::SameOriginRedirectPolicy);
}

QTEST_MAIN(RedirectPolicyTests)
#include "tst_redirect_policy.moc"
