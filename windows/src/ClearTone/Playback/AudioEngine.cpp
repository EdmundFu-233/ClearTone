#include "Playback/AudioEngine.h"

#include "Core/Logging/CTLog.h"
#include "Core/Models/MusicError.h"

#include <QCoreApplication>
#include <QFile>
#include <QThreadPool>
#include <QMetaObject>
#include <QThread>

#include <cmath>
#include <utility>

#if defined(CT_HAVE_LIBVLC)
#include <vlc/vlc.h>

#include <atomic>
#endif

#if defined(CT_HAVE_QT_MULTIMEDIA)
#include <QAudioOutput>
#include <QMediaPlayer>
#include <QMediaFormat>
#include <QMediaMetaData>
#endif

namespace ct {

#if defined(CT_HAVE_LIBVLC)
namespace {

void invokeOnMainThread(std::function<void()> action)
{
    QCoreApplication* app = QCoreApplication::instance();
    if (app) QMetaObject::invokeMethod(app, std::move(action), Qt::QueuedConnection);
}

// VLC 的裸 MPEG 音频 demuxer 可能只提供通用 FourCC。已知是 MPEG 音频时，
// 本地文件可以读取其帧头确定层数；远端保留引擎提供的通用编码名。
QString mpegAudioCodec(const QUrl& url)
{
    if (!url.isLocalFile()) return QStringLiteral("MPEG Audio");
    QFile file(url.toLocalFile());
    if (!file.open(QIODevice::ReadOnly)) return QStringLiteral("MPEG Audio");
    const QByteArray tag = file.peek(10);
    if (tag.size() == 10 && tag.startsWith("ID3")) {
        qint64 size = 0;
        for (int i = 6; i < 10; ++i) size = (size << 7) | (quint8(tag[i]) & 0x7f);
        if (!file.seek(10 + size + ((quint8(tag[5]) & 0x10) ? 10 : 0)))
            return QStringLiteral("MPEG Audio");
    }
    const QByteArray bytes = file.read(4096);
    for (qsizetype i = 0; i + 3 < bytes.size(); ++i) {
        const auto flags = quint8(bytes[i + 1]);
        const auto rate = quint8(bytes[i + 2]);
        const int layer = (flags >> 1) & 3;
        if (quint8(bytes[i]) != 0xff || (flags & 0xe0) != 0xe0 || (flags & 0x18) == 0x08
            || layer == 0 || (rate & 0xf0) == 0xf0 || (rate & 0x0c) == 0x0c) continue;
        return QStringLiteral("MP%1").arg(4 - layer);
    }
    return QStringLiteral("MPEG Audio");
}

} // namespace
#endif

#if defined(CT_HAVE_LIBVLC)

class VlcAudioEngine : public AudioEngine {
public:
    explicit VlcAudioEngine(bool useSystemAudio)
    {
        const char* headlessOptions[] = {"--aout=dummy"};
        m_instance = useSystemAudio ? libvlc_new(0, nullptr) : libvlc_new(1, headlessOptions);
        if (m_instance == nullptr) throw MusicException::unknown(QStringLiteral("无法初始化 libVLC"));
    }

    ~VlcAudioEngine() override
    {
        releasePlayer();
        libvlc_release(m_instance);
    }

    void setMediaSource(const QUrl& url, AudioEngineCallbacks callbacks) override
    {
        releasePlayer();
        m_state = std::make_shared<State>();
        m_state->callbacks = std::move(callbacks);
        m_state->owner = this;
        m_state->url = url;
#if LIBVLC_VERSION_MAJOR >= 4 && !__has_include(<vlc/libvlc_events.h>)
        m_player = libvlc_media_player_new(m_instance, &playerCallbacks(), m_state.get());
#else
        m_player = libvlc_media_player_new(m_instance);
        if (m_player) {
            auto* manager = libvlc_media_player_event_manager(m_player);
            const libvlc_event_type_t events[] = {
                libvlc_MediaPlayerPlaying, libvlc_MediaPlayerPaused, libvlc_MediaPlayerEndReached,
                libvlc_MediaPlayerEncounteredError, libvlc_MediaPlayerTimeChanged,
                libvlc_MediaPlayerLengthChanged, libvlc_MediaPlayerBuffering
            };
            for (const auto type : events)
                libvlc_event_attach(manager, type, &VlcAudioEngine::onRawEvent, m_state.get());
        }
#endif
        if (!m_player) throw MusicException::unknown(QStringLiteral("无法创建 libVLC 播放器"));
        const QByteArray encoded = url.isLocalFile() ? url.toLocalFile().toUtf8() : url.toEncoded();
#if LIBVLC_VERSION_MAJOR >= 4
        m_media = url.isLocalFile() ? libvlc_media_new_path(encoded.constData())
                                    : libvlc_media_new_location(encoded.constData());
#else
        m_media = url.isLocalFile() ? libvlc_media_new_path(m_instance, encoded.constData())
                                    : libvlc_media_new_location(m_instance, encoded.constData());
#endif
        if (m_media == nullptr) throw MusicException::unknown(QStringLiteral("无法创建媒体源"));
        libvlc_media_player_set_media(m_player, m_media);
    }

    void play() override { libvlc_media_player_play(m_player); }

    void pause() override { if (m_player) libvlc_media_player_set_pause(m_player, 1); }

    void resume() override { libvlc_media_player_set_pause(m_player, 0); }

    void stop() override { releasePlayer(); }

    void setPosition(double seconds) override
    {
        const auto ticks = static_cast<libvlc_time_t>(seconds * ticksPerSecond);
#if LIBVLC_VERSION_MAJOR >= 4
        libvlc_media_player_set_time(m_player, ticks, false);
#else
        libvlc_media_player_set_time(m_player, ticks);
#endif
    }

    void setVolume(float volume) override
    {
        if (m_player) libvlc_audio_set_volume(m_player, static_cast<int>(std::lround(volume * 100.0f)));
    }

    void setMuted(bool muted) override { if (m_player) libvlc_audio_set_mute(m_player, muted ? 1 : 0); }

    void setRate(float rate) override { if (m_player) libvlc_media_player_set_rate(m_player, rate); }

    double position() const override
    {
        if (!m_player) return 0;
        const libvlc_time_t milliseconds = libvlc_media_player_get_time(m_player);
        return milliseconds > 0 ? milliseconds / ticksPerSecond : 0.0;
    }

    double duration() const override
    {
        if (!m_player) return 0;
        const libvlc_time_t milliseconds = libvlc_media_player_get_length(m_player);
        return milliseconds > 0 ? milliseconds / ticksPerSecond : 0.0;
    }

private:
#if LIBVLC_VERSION_MAJOR >= 4
    static constexpr double ticksPerSecond = 1'000'000.0;
#else
    static constexpr double ticksPerSecond = 1'000.0;
#endif
    struct State : std::enable_shared_from_this<State> {
        std::atomic<bool> alive{true};
        AudioEngineCallbacks callbacks;
        VlcAudioEngine* owner = nullptr;
        bool formatReported = false;
        QUrl url;
    };

    void releasePlayer()
    {
        auto state = std::exchange(m_state, nullptr);
        if (state) state->alive.store(false);
        auto* player = std::exchange(m_player, nullptr);
        auto* media = std::exchange(m_media, nullptr);
        if (!player) return;
        // 静音旧实例后在后台释放，避免弱网下 libVLC 的同步收尾阻塞界面。
        libvlc_audio_set_mute(player, 1);
        libvlc_media_player_set_pause(player, 1);
        auto* instance = m_instance;
        libvlc_retain(instance);
        QThreadPool::globalInstance()->start([player, media, instance, state = std::move(state)] {
#if LIBVLC_VERSION_MAJOR >= 4
            libvlc_media_player_stop_async(player);
#else
            libvlc_media_player_stop(player);
#endif
            libvlc_media_player_release(player);
            if (media) libvlc_media_release(media);
            libvlc_release(instance);
            // 等待 libVLC 不再访问事件上下文后才释放它。
            Q_UNUSED(state);
        });
    }

    static std::optional<QString> codecName(quint32 codec, const QUrl& url)
    {
        QByteArray tag(4, '\0');
        for (int i = 0; i < 4; ++i) tag[i] = static_cast<char>((codec >> (8 * i)) & 0xff);
        if (tag == "mpga") return mpegAudioCodec(url);
        if (tag == "mp3 ") return QStringLiteral("MP3");
        if (tag == "mp2 ") return QStringLiteral("MP2");
        if (tag == "mp4a" || tag == "aac ") return QStringLiteral("AAC");
        if (tag == "flac") return QStringLiteral("FLAC");
        if (tag == "alac") return QStringLiteral("ALAC");
        if (tag == "Opus" || tag == "opus") return QStringLiteral("OPUS");
        if (tag == "a52 ") return QStringLiteral("AC-3");
        if (tag == "eac3") return QStringLiteral("E-AC-3");
        return std::nullopt;
    }

    std::optional<AudioTrackFormat> currentFormat() const
    {
        AudioTrackFormat format;
        const auto read = [&](const libvlc_media_track_t* audio) {
            format.codec = codecName(audio->i_codec, m_state->url);
            if (!format.codec || *format.codec == QLatin1String("MPEG Audio")) {
                if (const auto original = codecName(audio->i_original_fourcc, m_state->url)) format.codec = original;
            }
            if (audio->audio && audio->audio->i_rate > 0 && audio->audio->i_rate <= 768000)
                format.sampleRate = int(audio->audio->i_rate);
            if (audio->i_bitrate >= 1000) format.bitrateKbps = int(audio->i_bitrate / 1000);
        };
#if LIBVLC_VERSION_MAJOR >= 4
        auto* track = libvlc_media_player_get_selected_track(m_player, libvlc_track_audio);
        if (!track) return std::nullopt;
        read(track);
        libvlc_media_track_release(track);
#else
        libvlc_media_track_t** tracks = nullptr;
        const unsigned count = libvlc_media_tracks_get(m_media, &tracks);
        const int selected = libvlc_audio_get_track(m_player);
        bool found = false;
        for (unsigned i = 0; i < count; ++i) {
            if (tracks[i]->i_type != libvlc_track_audio || tracks[i]->i_id != selected) continue;
            read(tracks[i]);
            found = true;
            break;
        }
        if (tracks) libvlc_media_tracks_release(tracks, count);
        if (!found) return std::nullopt;
#endif
        return format;
    }

    enum class Event { Playing, Paused, Ended, Error, Position, Duration, Buffering, Format };

    static void dispatch(void* userdata, Event event, double value = 0)
    {
        auto state = static_cast<State*>(userdata)->shared_from_this();
        invokeOnMainThread([state, event, value] {
            if (!state->alive.load()) return;
            AudioEngineCallbacks& callbacks = state->callbacks;
            if (event == Event::Format) state->formatReported = false;
            if ((event == Event::Playing || event == Event::Position || event == Event::Format)
                && callbacks.onAudioFormat && !state->formatReported) {
                if (const auto format = state->owner->currentFormat()) {
                    state->formatReported = true;
                    callbacks.onAudioFormat(*format);
                }
                if (!state->alive.load()) return;
            }
            switch (event) {
            case Event::Playing: if (callbacks.onPlaying) callbacks.onPlaying(); break;
            case Event::Paused: if (callbacks.onPaused) callbacks.onPaused(); break;
            case Event::Ended: if (callbacks.onEndReached) callbacks.onEndReached(); break;
            case Event::Error:
                if (callbacks.onError) callbacks.onError(MusicException::unknown(QStringLiteral("播放中断")));
                break;
            case Event::Position: if (callbacks.onTimeChanged) callbacks.onTimeChanged(value); break;
            case Event::Duration: if (callbacks.onDurationChanged) callbacks.onDurationChanged(value); break;
            case Event::Buffering:
                if (callbacks.onBuffering) callbacks.onBuffering(static_cast<float>(value));
                break;
            case Event::Format: break;
            }
        });
    }

#if LIBVLC_VERSION_MAJOR >= 4 && !__has_include(<vlc/libvlc_events.h>)
    static const libvlc_media_player_cbs& playerCallbacks()
    {
        static const libvlc_media_player_cbs callbacks = [] {
            libvlc_media_player_cbs result{};
            result.on_media_stopping = [](void* state, libvlc_media_t*, libvlc_stopping_reason_t reason) {
                if (reason == libvlc_stopping_reason_eos) dispatch(state, Event::Ended);
                else if (reason == libvlc_stopping_reason_error) dispatch(state, Event::Error);
            };
            result.on_state_changed = [](void* state, libvlc_state_t status) {
                if (status == libvlc_Playing) dispatch(state, Event::Playing);
                else if (status == libvlc_Paused) dispatch(state, Event::Paused);
                else if (status == libvlc_Error) dispatch(state, Event::Error);
            };
            result.on_buffering_changed = [](void* state, float progress) {
                dispatch(state, Event::Buffering, progress * 100);
            };
            result.on_position_changed = [](void* state, libvlc_time_t time, double) {
                dispatch(state, Event::Position, time / ticksPerSecond);
            };
            result.on_length_changed = [](void* state, libvlc_time_t length) {
                dispatch(state, Event::Duration, length / ticksPerSecond);
            };
            result.on_track_selection_changed = [](void* state, libvlc_track_type_t type, const char*, const char*) {
                if (type == libvlc_track_audio) dispatch(state, Event::Format);
            };
            return result;
        }();
        return callbacks;
    }
#else
    static void onRawEvent(const libvlc_event_t* event, void* userdata)
    {
        switch (event->type) {
        case libvlc_MediaPlayerPlaying: dispatch(userdata, Event::Playing); break;
        case libvlc_MediaPlayerPaused: dispatch(userdata, Event::Paused); break;
        case libvlc_MediaPlayerEndReached: dispatch(userdata, Event::Ended); break;
        case libvlc_MediaPlayerEncounteredError: dispatch(userdata, Event::Error); break;
        case libvlc_MediaPlayerTimeChanged:
            dispatch(userdata, Event::Position, event->u.media_player_time_changed.new_time / ticksPerSecond);
            break;
        case libvlc_MediaPlayerLengthChanged:
            dispatch(userdata, Event::Duration, event->u.media_player_length_changed.new_length / ticksPerSecond);
            break;
        case libvlc_MediaPlayerBuffering: dispatch(userdata, Event::Buffering, event->u.media_player_buffering.new_cache); break;
        default: break;
        }
    }
#endif

    std::shared_ptr<State> m_state;
    libvlc_instance_t* m_instance = nullptr;
    libvlc_media_player_t* m_player = nullptr;
    libvlc_media_t* m_media = nullptr;
};

#endif // CT_HAVE_LIBVLC

#if defined(CT_HAVE_QT_MULTIMEDIA)

class QtMultimediaAudioEngine : public AudioEngine {
public:
    ~QtMultimediaAudioEngine() override { delete m_player; }

    void setMediaSource(const QUrl& url, AudioEngineCallbacks callbacks) override
    {
        delete m_player;
        m_callbacks = std::move(callbacks);
        m_player = new QMediaPlayer();
        m_output = new QAudioOutput(m_player);
        m_player->setAudioOutput(m_output);

        QObject::connect(m_player, &QMediaPlayer::playbackStateChanged, m_player,
            [this, item = m_player](QMediaPlayer::PlaybackState state) {
                if (item != m_player) return;
                if (state == QMediaPlayer::PlayingState) {
                    reportAudioFormat();
                    if (m_callbacks.onPlaying) m_callbacks.onPlaying();
                } else if (state == QMediaPlayer::PausedState) {
                    if (m_callbacks.onPaused) m_callbacks.onPaused();
                }
            }, Qt::QueuedConnection);
        QObject::connect(m_player, &QMediaPlayer::mediaStatusChanged, m_player,
            [this, item = m_player](QMediaPlayer::MediaStatus status) {
                if (item != m_player) return;
                if (status == QMediaPlayer::EndOfMedia && m_callbacks.onEndReached) m_callbacks.onEndReached();
                if (status == QMediaPlayer::LoadedMedia) reportAudioFormat();
                if (status == QMediaPlayer::StalledMedia && m_callbacks.onBuffering) m_callbacks.onBuffering(0);
                if (status == QMediaPlayer::BufferedMedia && m_callbacks.onBuffering) m_callbacks.onBuffering(100);
            }, Qt::QueuedConnection);
        QObject::connect(m_player, &QMediaPlayer::errorOccurred, m_player,
            [this, url, item = m_player](QMediaPlayer::Error code, const QString& detail) {
                if (item != m_player) return;
                if (!m_callbacks.onError) return;
                MusicException error = MusicException::unknown(detail);
                if (code == QMediaPlayer::NetworkError) error = MusicException::networkUnavailable();
                else if (code == QMediaPlayer::AccessDeniedError && !url.isLocalFile())
                    error = MusicException(MusicErrorKind::StreamURLInvalid);
                else if (code == QMediaPlayer::FormatError && url.isLocalFile())
                    error = MusicException(MusicErrorKind::DamagedAudioCache);
                else if (code == QMediaPlayer::ResourceError && !url.isLocalFile())
                    error = MusicException(MusicErrorKind::PlaybackStalled);
                m_callbacks.onError(error);
            }, Qt::QueuedConnection);
        QObject::connect(m_player, &QMediaPlayer::positionChanged, m_player, [this, item = m_player](qint64 milliseconds) {
            if (item != m_player) return;
            if (m_callbacks.onTimeChanged) m_callbacks.onTimeChanged(milliseconds / 1000.0);
        }, Qt::QueuedConnection);
        QObject::connect(m_player, &QMediaPlayer::durationChanged, m_player, [this, item = m_player](qint64 milliseconds) {
            if (item != m_player) return;
            if (m_callbacks.onDurationChanged) m_callbacks.onDurationChanged(milliseconds / 1000.0);
        }, Qt::QueuedConnection);
        QObject::connect(m_player, &QMediaPlayer::bufferProgressChanged, m_player, [this, item = m_player](float progress) {
            if (item != m_player) return;
            if (m_callbacks.onBuffering) m_callbacks.onBuffering(progress * 100.0f);
        }, Qt::QueuedConnection);
        const auto notifyFormat = [this, item = m_player] { if (item == m_player) reportAudioFormat(); };
        QObject::connect(m_player, &QMediaPlayer::tracksChanged, m_player, notifyFormat, Qt::QueuedConnection);
        QObject::connect(m_player, &QMediaPlayer::activeTracksChanged, m_player, notifyFormat, Qt::QueuedConnection);
        QObject::connect(m_player, &QMediaPlayer::metaDataChanged, m_player, notifyFormat, Qt::QueuedConnection);
        m_player->setSource(url);
    }

    void play() override { if (m_player) m_player->play(); }

    void pause() override { if (m_player) m_player->pause(); }

    void resume() override { play(); }

    void stop() override
    {
        if (!m_player) return;
        auto* old = std::exchange(m_player, nullptr);
        m_output = nullptr;
        QObject::disconnect(old, nullptr, old, nullptr);
        old->stop();
        old->setSource({});
        old->deleteLater();
        old->setParent(&m_lifetime);
    }

    void setPosition(double seconds) override
    {
        if (m_player) m_player->setPosition(static_cast<qint64>(seconds * 1000.0));
    }

    void setVolume(float volume) override { if (m_output) m_output->setVolume(volume); }

    void setMuted(bool muted) override { if (m_output) m_output->setMuted(muted); }

    void setRate(float rate) override { if (m_player) m_player->setPlaybackRate(rate); }

    double position() const override { return m_player ? m_player->position() / 1000.0 : 0; }

    double duration() const override { return m_player ? m_player->duration() / 1000.0 : 0; }

private:
    QObject m_lifetime;

    void reportAudioFormat()
    {
        if (!m_callbacks.onAudioFormat) return;
        const auto tracks = m_player->audioTracks();
        const int active = m_player->activeAudioTrack();
        QMediaMetaData track;
        if (active >= 0 && active < tracks.size()) track = tracks.at(active);
        else if (tracks.size() == 1) track = tracks.first();
        else if (!tracks.isEmpty() || !m_player->hasAudio()) return;
        auto value = track.value(QMediaMetaData::AudioCodec);
        if (!value.isValid() && tracks.size() <= 1) {
            track = m_player->metaData();
            value = track.value(QMediaMetaData::AudioCodec);
        }
        if (!value.isValid() && !track.value(QMediaMetaData::AudioBitRate).isValid()) return;
        AudioTrackFormat format;
        if (value.isValid()) {
            switch (value.value<QMediaFormat::AudioCodec>()) {
            case QMediaFormat::AudioCodec::MP3: format.codec = QStringLiteral("MP3"); break;
            case QMediaFormat::AudioCodec::FLAC: format.codec = QStringLiteral("FLAC"); break;
            case QMediaFormat::AudioCodec::AAC: format.codec = QStringLiteral("AAC"); break;
#if QT_VERSION >= QT_VERSION_CHECK(6, 12, 0)
            case QMediaFormat::AudioCodec::ALAC: format.codec = QStringLiteral("ALAC"); break;
#endif
            case QMediaFormat::AudioCodec::Opus: format.codec = QStringLiteral("OPUS"); break;
            case QMediaFormat::AudioCodec::Wave: format.codec = QStringLiteral("PCM"); break;
            default: break;
            }
        }
        const int bitrate = track.value(QMediaMetaData::AudioBitRate).toInt();
        if (bitrate >= 1000) format.bitrateKbps = bitrate / 1000;
        m_callbacks.onAudioFormat(format);
    }

    QMediaPlayer* m_player = nullptr;
    QAudioOutput* m_output = nullptr;
    AudioEngineCallbacks m_callbacks;
};

#endif // CT_HAVE_QT_MULTIMEDIA

std::unique_ptr<AudioEngine> createDefaultAudioEngine(bool useSystemAudio)
{
#if defined(CT_HAVE_LIBVLC)
    try {
        return std::make_unique<VlcAudioEngine>(useSystemAudio);
    } catch (const MusicException& error) {
        CTLog::playback().warn(QStringLiteral("libVLC 初始化失败，改用 Qt Multimedia: %1").arg(error.message()));
    }
#endif
#if defined(CT_HAVE_QT_MULTIMEDIA)
    return std::make_unique<QtMultimediaAudioEngine>();
#else
    return nullptr;
#endif
}

} // namespace ct
