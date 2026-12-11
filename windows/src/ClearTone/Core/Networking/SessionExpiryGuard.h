#pragma once

#include <cstdint>
#include <optional>

namespace ct {

enum class SessionProbeResult {
    Alive,
    ConfirmedUnauthenticated,
    Indeterminate,
};

struct SessionProbeTicket {
    std::uint64_t generation = 0;
    std::uint64_t probeID = 0;
};

enum class SessionGuardDecision {
    Ignore,
    ProbeSession,
    SessionAlive,
    SessionIndeterminate,
    SessionExpired,
};

class SessionExpiryGuard {
public:
    static constexpr int suspicionThreshold = 2;

    int suspicionCount() const { return m_suspicionCount; }
    bool isProbing() const { return m_activeProbe.has_value(); }
    std::uint64_t generation() const { return m_generation; }
    std::optional<SessionProbeTicket> activeProbeTicket() const { return m_activeProbe; }

    SessionGuardDecision noteRejection()
    {
        m_suspicionCount++;
        if (m_suspicionCount < suspicionThreshold || m_activeProbe) return SessionGuardDecision::Ignore;
        m_activeProbe = SessionProbeTicket{m_generation, ++m_nextProbeID};
        return SessionGuardDecision::ProbeSession;
    }

    SessionGuardDecision resolveProbe(const SessionProbeTicket& ticket, SessionProbeResult result)
    {
        if (!m_activeProbe || ticket.generation != m_generation
            || ticket.probeID != m_activeProbe->probeID) {
            return SessionGuardDecision::Ignore;
        }

        m_activeProbe.reset();
        if (result == SessionProbeResult::Indeterminate) {
            // 网络、限流和解析故障既不能证明登录态有效，也不能证明其失效。
            // 保留已经积累的疑点，下一次拒绝可以立即发起一张新票据的探针。
            return SessionGuardDecision::SessionIndeterminate;
        }

        m_suspicionCount = 0;
        return result == SessionProbeResult::Alive ? SessionGuardDecision::SessionAlive
                                                   : SessionGuardDecision::SessionExpired;
    }

    void reset()
    {
        ++m_generation;
        m_suspicionCount = 0;
        m_activeProbe.reset();
    }

private:
    std::uint64_t m_generation = 1;
    std::uint64_t m_nextProbeID = 0;
    int m_suspicionCount = 0;
    std::optional<SessionProbeTicket> m_activeProbe;
};

} // namespace ct
