#include "Core/Lyrics/LyricsSession.h"

#include <utility>

namespace ct {

namespace {

QString unknownUserMessage(const std::exception& error)
{
    return MusicException::unknown(QString::fromUtf8(error.what())).userFacingMessage();
}

} // namespace

LyricsSession::LyricsSession(LyricsProviderResolver resolve) : m_resolve(std::move(resolve)) {}

LyricsSession::~LyricsSession()
{
    *m_alive = false;
    if (m_cts) m_cts->cancel();
}

void LyricsSession::reset()
{
    m_token++;
    if (m_cts) m_cts->cancel();
    m_cts = nullptr;
    m_lines.clear();
    m_isLoading = false;
    m_errorMessage.reset();
    m_isPureMusic = false;
    m_hasWordTiming = false;
    notifyChanged();
}

Task<void> LyricsSession::loadAsync(const Song* song, CancellationToken ct)
{
    const auto alive = m_alive;
    if (ct.isCancellationRequested()) co_return;
    reset();

    IMusicProvider* provider = song == nullptr ? nullptr : m_resolve(*song);
    if (song == nullptr || provider == nullptr) co_return;

    // 调用方传的是指针，切歌时原对象会被改写；请求期间要用自己的一份
    const QString songID = song->id;
    const int token = m_token;
    m_cts = std::make_shared<LinkedCancellation>(ct, CancellationToken::none());
    const CancellationToken pageToken = m_cts->token();
    m_isLoading = true;
    notifyChanged();

    try {
        LyricResult result = co_await provider->fetchLyrics(songID, pageToken);
        if (!*alive) co_return;
        if (token == m_token && !pageToken.isCancellationRequested()) {
            m_lines = std::move(result.lines);
            m_isPureMusic = result.isPureMusic;
            m_hasWordTiming = result.hasWordTiming;
            notifyChanged();
        }
    } catch (const MusicException& error) {
        if (!*alive) co_return;
        if (!error.isCancelled() && token == m_token && !pageToken.isCancellationRequested()) {
            m_errorMessage = error.userFacingMessage();
            notifyChanged();
        }
    } catch (const std::exception& error) {
        if (!*alive) co_return;
        if (token == m_token && !pageToken.isCancellationRequested()) {
            m_errorMessage = unknownUserMessage(error);
            notifyChanged();
        }
    }
    if (token == m_token) {
        m_isLoading = false;
        notifyChanged();
    }
}

void LyricsSession::notifyChanged()
{
    if (onChanged) onChanged();
}

} // namespace ct
