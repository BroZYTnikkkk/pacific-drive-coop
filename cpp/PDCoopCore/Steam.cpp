#include "Steam.hpp"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>

#include <atomic>
#include <chrono>
#include <cstring>
#include <deque>
#include <filesystem>
#include <fstream>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <sstream>
#include <thread>

namespace PDCoop::Steam
{
    namespace
    {
        constexpr int CH_UE = 0, CH_CHAN = 1, CH_CTRL = 2;
        constexpr double KEEPALIVE_MS = 1000, PEER_TIMEOUT_MS = 30000, ACCEPT_EVERY_MS = 1000;

        auto now_ms() -> double
        {
            using namespace std::chrono;
            return duration<double, std::milli>(steady_clock::now().time_since_epoch()).count();
        }

        std::mutex g_log_mutex;
        std::deque<std::string> g_log;
        auto log(const std::string& text) -> void
        {
            std::lock_guard lock(g_log_mutex);
            g_log.push_back(text);
            if (g_log.size() > 500) g_log.pop_front();
        }

        struct Msg
        {
            uint64_t from{0};
            std::string data;
        };

        // ------------------------------------------------------------------ the transport under the bridge
        class Link
        {
          public:
            virtual ~Link() = default;
            virtual auto ready() -> bool = 0;  // game thread: the session exists (Steam may come up late)
            virtual auto me() -> uint64_t = 0;
            virtual auto app() -> uint32_t = 0;
            virtual auto name_of(uint64_t id) -> std::string = 0;
            // forwarding thread
            virtual auto send(uint64_t to, int channel, const void* data, uint32_t size, bool reliable) -> bool = 0;
            virtual auto receive(int channel, std::vector<Msg>& out) -> void = 0;
            // any thread
            virtual auto accept(uint64_t peer) -> void = 0;
            // game thread: lobbies and friends
            virtual auto create_lobby() -> void = 0;
            virtual auto lobby_created(uint64_t& lobby) -> bool = 0;  // true when the call finished (0: failed)
            virtual auto join_lobby(uint64_t lobby) -> void = 0;
            virtual auto lobby_joined(bool& ok) -> bool = 0;
            virtual auto leave_lobby(uint64_t lobby) -> void = 0;
            virtual auto lobby_owner(uint64_t lobby) -> uint64_t = 0;
            virtual auto lobby_members(uint64_t lobby) -> std::vector<uint64_t> = 0;
            virtual auto set_presence(uint64_t lobby) -> void = 0;
            virtual auto friends() -> std::vector<uint64_t> = 0;
            virtual auto friend_lobby(uint64_t& lobby, uint64_t& owner) -> bool = 0;  // a friend hosting co-op
            virtual auto invite(uint64_t lobby) -> bool = 0;
            virtual auto invite_friend(uint64_t lobby, uint64_t friend_id) -> bool = 0;
            virtual auto overlay() -> bool = 0;
            // invites accepted by this player since the last call (lobby, from); game thread
            virtual auto take_invites(std::vector<std::pair<uint64_t, uint64_t>>& out) -> void = 0;
        };

        // Steam's callback object (steam_api_common.h CCallbackBase): the game pumps SteamAPI_RunCallbacks, so a
        // registered object of this exact layout (MSVC, same virtual order) gets "invite accepted" (333) and
        // "join game from the friends list" (337) on the game thread.
        class CallbackBase
        {
          public:
            virtual void Run(void* param) = 0;
            virtual void Run(void* param, bool io_failure, uint64_t call) = 0;
            virtual int GetCallbackSizeBytes() = 0;
            uint8_t m_flags{0};
            int m_id{0};
        };
        std::mutex g_invite_mutex;
        std::vector<std::pair<uint64_t, uint64_t>> g_invites;
        class LobbyJoinRequested final : public CallbackBase
        {
          public:
            void Run(void* param) override
            {
                struct P
                {
                    uint64_t lobby;
                    uint64_t from;
                };
                auto* p = static_cast<P*>(param);
                std::lock_guard lock(g_invite_mutex);
                g_invites.emplace_back(p->lobby, p->from);
            }
            void Run(void* param, bool, uint64_t) override { Run(param); }
            int GetCallbackSizeBytes() override { return 16; }
        };
        class PresenceJoinRequested final : public CallbackBase
        {
          public:
            void Run(void* param) override
            {
                struct P
                {
                    uint64_t from;
                    char connect[256];
                };
                auto* p = static_cast<P*>(param);
                std::string c(p->connect, strnlen(p->connect, sizeof(p->connect)));
                auto at = c.find("+connect_lobby ");
                if (at == std::string::npos) return;
                uint64_t lobby = std::strtoull(c.c_str() + at + 15, nullptr, 10);
                std::lock_guard lock(g_invite_mutex);
                g_invites.emplace_back(lobby, p->from);
            }
            void Run(void* param, bool, uint64_t) override { Run(param); }
            int GetCallbackSizeBytes() override { return 8 + 256; }
        };
        LobbyJoinRequested g_cb_lobby_join;
        PresenceJoinRequested g_cb_presence_join;

        // ------------------------------------------------------------------ real Steam (flat API, polled)
        class SteamLink final : public Link
        {
            using GetU = int32_t(__cdecl*)();
            using GetI = void*(__cdecl*)();
            using IdSet = void(__cdecl*)(void* identity, uint64_t id);
            using IdGet = uint64_t(__cdecl*)(void* identity);
            using MsgRelease = void(__cdecl*)(void* msg);
            using SendToUser = int(__cdecl*)(void* self, const void* identity, const void* data, uint32_t size, int flags, int channel);
            using RecvOnCh = int(__cdecl*)(void* self, int channel, void** out, int max);
            using AcceptUser = bool(__cdecl*)(void* self, const void* identity);
            using GetSteamID = uint64_t(__cdecl*)(void* self);
            using GetAppID = uint32_t(__cdecl*)(void* self);
            using CallDone = bool(__cdecl*)(void* self, uint64_t call, bool* failed);
            using CallResult = bool(__cdecl*)(void* self, uint64_t call, void* out, int size, int expected, bool* failed);
            using CreateLobbyF = uint64_t(__cdecl*)(void* self, int type, int max);
            using JoinLobbyF = uint64_t(__cdecl*)(void* self, uint64_t lobby);
            using LeaveLobbyF = void(__cdecl*)(void* self, uint64_t lobby);
            using SetLobbyDataF = bool(__cdecl*)(void* self, uint64_t lobby, const char* key, const char* value);
            using GetLobbyDataF = const char*(__cdecl*)(void* self, uint64_t lobby, const char* key);
            using LobbyNumF = int(__cdecl*)(void* self, uint64_t lobby);
            using LobbyMemberF = uint64_t(__cdecl*)(void* self, uint64_t lobby, int index);
            using LobbyOwnerF = uint64_t(__cdecl*)(void* self, uint64_t lobby);
            using FriendCountF = int(__cdecl*)(void* self, int flags);
            using FriendByIndexF = uint64_t(__cdecl*)(void* self, int index, int flags);
            using FriendGameF = bool(__cdecl*)(void* self, uint64_t id, void* info);
            using PersonaF = const char*(__cdecl*)(void* self);
            using FriendNameF = const char*(__cdecl*)(void* self, uint64_t id);
            using RichF = bool(__cdecl*)(void* self, const char* key, const char* value);
            using FriendRichF = const char*(__cdecl*)(void* self, uint64_t id, const char* key);
            using InviteF = void(__cdecl*)(void* self, uint64_t lobby);
            using CfgIntF = bool(__cdecl*)(void* self, int key, int32_t value);
            using InviteUserF = bool(__cdecl*)(void* self, uint64_t lobby, uint64_t user);
            using OverlayF = bool(__cdecl*)(void* self);
            using RegisterCbF = void(__cdecl*)(void* callback, int id);

            HMODULE m_dll{nullptr};
            GetU GetHSteamUser{};
            GetI Messages{}, Matchmaking{}, Friends{}, User{}, Utils{}, NetUtils{};
            IdSet id_set{};
            IdGet id_get{};
            MsgRelease release{};
            SendToUser send_to_user{};
            RecvOnCh recv_on_channel{};
            AcceptUser accept_user{};
            GetSteamID get_steam_id{};
            GetAppID get_app_id{};
            CallDone call_done{};
            CallResult call_result{};
            CreateLobbyF create_lobby_f{};
            JoinLobbyF join_lobby_f{};
            LeaveLobbyF leave_lobby_f{};
            SetLobbyDataF set_lobby_data{};
            GetLobbyDataF get_lobby_data{};
            LobbyNumF lobby_num{};
            LobbyMemberF lobby_member{};
            LobbyOwnerF lobby_owner_f{};
            FriendCountF friend_count{};
            FriendByIndexF friend_by_index{};
            FriendGameF friend_game{};
            PersonaF persona{};
            FriendNameF friend_name{};
            RichF rich{};
            FriendRichF friend_rich{};
            using FriendRichAskF = void(__cdecl*)(void* self, uint64_t id);
            using FriendStateF = int(__cdecl*)(void* self, uint64_t id);
            FriendRichAskF friend_rich_request{};
            FriendStateF friend_state{};
            std::set<uint64_t> m_rich_asked;
            std::string m_last_scan{"-"};
            InviteF invite_f{};
            CfgIntF cfg_int{};
            InviteUserF invite_user{};
            OverlayF overlay_enabled{};
            RegisterCbF register_callback{};

            void *m_msgs{}, *m_mm{}, *m_friends{}, *m_user{}, *m_utils{}, *m_netutils{};
            uint64_t m_me{0};
            uint32_t m_app{0};
            uint64_t m_create_call{0}, m_join_call{0};

            template <typename T> auto sym(const char* name, T& out) -> bool
            {
                out = reinterpret_cast<T>(GetProcAddress(m_dll, name));
                if (!out) log(std::string("STEAM missing export ") + name);
                return out != nullptr;
            }
            struct Identity
            {
                alignas(8) unsigned char bytes[160]{};
            };
            auto identity(uint64_t id) -> Identity
            {
                Identity i;
                id_set(i.bytes, id);
                return i;
            }

          public:
            std::string error;

            SteamLink()
            {
                m_dll = GetModuleHandleW(L"steam_api64.dll");
                if (!m_dll) m_dll = LoadLibraryW(L"steam_api64.dll");
                if (!m_dll)
                {
                    error = "steam_api64.dll is not loaded in this game";
                    return;
                }
                bool ok = sym("SteamAPI_GetHSteamUser", GetHSteamUser) &&
                          sym("SteamAPI_SteamNetworkingMessages_SteamAPI_v002", Messages) &&
                          sym("SteamAPI_SteamMatchmaking_v009", Matchmaking) && sym("SteamAPI_SteamFriends_v017", Friends) &&
                          sym("SteamAPI_SteamUser_v022", User) && sym("SteamAPI_SteamUtils_v010", Utils) &&
                          sym("SteamAPI_SteamNetworkingUtils_SteamAPI_v004", NetUtils) &&
                          sym("SteamAPI_SteamNetworkingIdentity_SetSteamID64", id_set) &&
                          sym("SteamAPI_SteamNetworkingIdentity_GetSteamID64", id_get) &&
                          sym("SteamAPI_SteamNetworkingMessage_t_Release", release) &&
                          sym("SteamAPI_ISteamNetworkingMessages_SendMessageToUser", send_to_user) &&
                          sym("SteamAPI_ISteamNetworkingMessages_ReceiveMessagesOnChannel", recv_on_channel) &&
                          sym("SteamAPI_ISteamNetworkingMessages_AcceptSessionWithUser", accept_user) &&
                          sym("SteamAPI_ISteamUser_GetSteamID", get_steam_id) && sym("SteamAPI_ISteamUtils_GetAppID", get_app_id) &&
                          sym("SteamAPI_ISteamUtils_IsAPICallCompleted", call_done) &&
                          sym("SteamAPI_ISteamUtils_GetAPICallResult", call_result) &&
                          sym("SteamAPI_ISteamMatchmaking_CreateLobby", create_lobby_f) &&
                          sym("SteamAPI_ISteamMatchmaking_JoinLobby", join_lobby_f) &&
                          sym("SteamAPI_ISteamMatchmaking_LeaveLobby", leave_lobby_f) &&
                          sym("SteamAPI_ISteamMatchmaking_SetLobbyData", set_lobby_data) &&
                          sym("SteamAPI_ISteamMatchmaking_GetLobbyData", get_lobby_data) &&
                          sym("SteamAPI_ISteamMatchmaking_GetNumLobbyMembers", lobby_num) &&
                          sym("SteamAPI_ISteamMatchmaking_GetLobbyMemberByIndex", lobby_member) &&
                          sym("SteamAPI_ISteamMatchmaking_GetLobbyOwner", lobby_owner_f) &&
                          sym("SteamAPI_ISteamFriends_GetFriendCount", friend_count) &&
                          sym("SteamAPI_ISteamFriends_GetFriendByIndex", friend_by_index) &&
                          sym("SteamAPI_ISteamFriends_GetFriendGamePlayed", friend_game) &&
                          sym("SteamAPI_ISteamFriends_GetPersonaName", persona) &&
                          sym("SteamAPI_ISteamFriends_GetFriendPersonaName", friend_name) &&
                          sym("SteamAPI_ISteamFriends_SetRichPresence", rich) &&
                          sym("SteamAPI_ISteamFriends_ActivateGameOverlayInviteDialog", invite_f) &&
                          sym("SteamAPI_ISteamNetworkingUtils_SetGlobalConfigValueInt32", cfg_int) &&
                          sym("SteamAPI_ISteamMatchmaking_InviteUserToLobby", invite_user) &&
                          sym("SteamAPI_ISteamUtils_IsOverlayEnabled", overlay_enabled) &&
                          sym("SteamAPI_RegisterCallback", register_callback);
                if (!ok) error = "the game's steam_api64.dll lacks a function the bridge needs";
                friend_rich = reinterpret_cast<FriendRichF>(GetProcAddress(m_dll, "SteamAPI_ISteamFriends_GetFriendRichPresence"));
                friend_rich_request =
                    reinterpret_cast<FriendRichAskF>(GetProcAddress(m_dll, "SteamAPI_ISteamFriends_RequestFriendRichPresence"));
                friend_state = reinterpret_cast<FriendStateF>(GetProcAddress(m_dll, "SteamAPI_ISteamFriends_GetFriendPersonaState"));
            }

            auto ready() -> bool override
            {
                if (m_msgs) return true;
                if (!error.empty() || GetHSteamUser() == 0) return false;
                m_msgs = Messages();
                m_mm = Matchmaking();
                m_friends = Friends();
                m_user = User();
                m_utils = Utils();
                m_netutils = NetUtils();
                if (!m_msgs || !m_mm || !m_friends || !m_user || !m_utils)
                {
                    m_msgs = nullptr;
                    return false;
                }
                m_me = get_steam_id(m_user);
                m_app = get_app_id(m_utils);
                if (m_netutils)
                {
                    // the UE connection bursts when a map arrives (thousands of replicated actors): room and rate
                    cfg_int(m_netutils, 9, 8 * 1024 * 1024);   // SendBufferSize
                    cfg_int(m_netutils, 10, 512 * 1024);       // SendRateMin
                    cfg_int(m_netutils, 11, 8 * 1024 * 1024);  // SendRateMax
                }
                register_callback(&g_cb_lobby_join, 333);
                register_callback(&g_cb_presence_join, 337);
                log("STEAM session: me " + std::to_string(m_me) + " (" + name_of(m_me) + "), app " + std::to_string(m_app) +
                    ", overlay " + (overlay_enabled(m_utils) ? "on" : "off"));
                return true;
            }
            auto me() -> uint64_t override { return m_me; }
            auto app() -> uint32_t override { return m_app; }
            auto name_of(uint64_t id) -> std::string override
            {
                if (!m_friends) return "";
                const char* n = id == m_me ? persona(m_friends) : friend_name(m_friends, id);
                return n ? n : "";
            }
            auto send(uint64_t to, int channel, const void* data, uint32_t size, bool reliable) -> bool override
            {
                auto id = identity(to);
                // Unreliable 0 / Reliable 8, NoNagle 1, AutoRestartBrokenSession 32
                int flags = (reliable ? 8 : 0) | 1 | 32;
                return send_to_user(m_msgs, id.bytes, data, size, flags, channel) == 1;
            }
            auto receive(int channel, std::vector<Msg>& out) -> void override
            {
                void* batch[64];
                for (;;)
                {
                    int n = recv_on_channel(m_msgs, channel, batch, 64);
                    if (n <= 0) return;
                    for (int i = 0; i < n; ++i)
                    {
                        auto* m = static_cast<unsigned char*>(batch[i]);
                        // x64 SteamNetworkingMessage_t: data pointer at 0, size at 8, sender identity at 16
                        void* data = *reinterpret_cast<void**>(m);
                        int size = *reinterpret_cast<int*>(m + 8);
                        uint64_t from = id_get(m + 16);
                        if (from && data && size >= 0) out.push_back({from, std::string(static_cast<char*>(data), size)});
                        release(m);
                    }
                    if (n < 64) return;
                }
            }
            auto accept(uint64_t peer) -> void override
            {
                auto id = identity(peer);
                accept_user(m_msgs, id.bytes);
            }
            auto create_lobby() -> void override { m_create_call = create_lobby_f(m_mm, 1 /* friends only */, 4); }
            auto lobby_created(uint64_t& lobby) -> bool override
            {
                if (!m_create_call) return false;
                bool failed = false;
                if (!call_done(m_utils, m_create_call, &failed)) return false;
                struct
                {
                    int32_t result;
                    uint64_t lobby;
                } r{};
                bool ok = call_result(m_utils, m_create_call, &r, sizeof(r), 513, &failed) && !failed && r.result == 1;
                m_create_call = 0;
                lobby = ok ? r.lobby : 0;
                if (!ok) log("STEAM lobby creation failed (result " + std::to_string(r.result) + ")");
                if (ok) set_lobby_data(m_mm, lobby, "pdcoop", "2");
                return true;
            }
            auto join_lobby(uint64_t lobby) -> void override { m_join_call = join_lobby_f(m_mm, lobby); }
            auto lobby_joined(bool& ok) -> bool override
            {
                if (!m_join_call) return false;
                bool failed = false;
                if (!call_done(m_utils, m_join_call, &failed)) return false;
                struct
                {
                    uint64_t lobby;
                    uint32_t perms;
                    bool locked;
                    uint32_t response;
                } r{};
                ok = call_result(m_utils, m_join_call, &r, sizeof(r), 504, &failed) && !failed && r.response == 1;
                m_join_call = 0;
                if (!ok) log("STEAM joining the lobby failed (response " + std::to_string(r.response) + ")");
                return true;
            }
            auto leave_lobby(uint64_t lobby) -> void override
            {
                if (lobby) leave_lobby_f(m_mm, lobby);
                rich(m_friends, "connect", nullptr);
            }
            auto lobby_owner(uint64_t lobby) -> uint64_t override { return lobby_owner_f(m_mm, lobby); }
            auto lobby_members(uint64_t lobby) -> std::vector<uint64_t> override
            {
                std::vector<uint64_t> out;
                int n = lobby_num(m_mm, lobby);
                for (int i = 0; i < n; ++i) out.push_back(lobby_member(m_mm, lobby, i));
                return out;
            }
            auto set_presence(uint64_t lobby) -> void override
            {
                rich(m_friends, "connect", ("+connect_lobby " + std::to_string(lobby)).c_str());
            }
            auto friends() -> std::vector<uint64_t> override
            {
                std::vector<uint64_t> out;
                int n = friend_count(m_friends, 4 /* immediate */);
                for (int i = 0; i < n; ++i) out.push_back(friend_by_index(m_friends, i, 4));
                return out;
            }
            // A friend in this app: its lobby from the game info, else from its rich presence "connect"; with neither
            // (exp490: Steam gave the laptop no lobby for a friends-only lobby) lobby stays 0 and the caller joins
            // that friend directly by id (the host accepts its friends).
            // exp494: "friends in games: none" for 10 min while the laptop's Steam showed the host "in game" with a
            // Join button, so the scan logs every friend (persona state, whether the game info call answered) and
            // a friend whose rich presence carries our "+connect_lobby" counts even without game info.
            auto friend_lobby(uint64_t& lobby, uint64_t& owner) -> bool override
            {
                auto list = friends();
                std::string scan = " count=" + std::to_string(list.size());
                bool found = false;
                for (uint64_t f : list)
                {
                    struct
                    {
                        uint64_t game;
                        uint32_t ip;
                        uint16_t port, query;
                        uint64_t lobby;
                    } info{};
                    bool playing = friend_game(m_friends, f, &info);
                    if (friend_rich_request && !m_rich_asked.count(f))
                    {
                        m_rich_asked.insert(f);
                        friend_rich_request(m_friends, f);
                    }
                    std::string connect;
                    if (friend_rich)
                        if (const char* c = friend_rich(m_friends, f, "connect")) connect = c;
                    int state = friend_state ? friend_state(m_friends, f) : -1;
                    uint32_t app = playing ? uint32_t(info.game & 0xFFFFFF) : 0;
                    scan += " " + std::to_string(f) + ":state=" + std::to_string(state) + ",playing=" + (playing ? "1" : "0") +
                            ",app=" + std::to_string(app) + ",lobby=" + std::to_string(info.lobby) + ",connect='" + connect + "'";
                    uint64_t l = playing ? info.lobby : 0;
                    auto at = connect.find("+connect_lobby ");
                    if (!l && at != std::string::npos) l = std::strtoull(connect.c_str() + at + 15, nullptr, 10);
                    if (found || !((playing && app == m_app) || l)) continue;
                    lobby = l;
                    owner = f;
                    found = true;
                }
                if (scan != m_last_scan)
                {
                    m_last_scan = scan;
                    log("STEAM friends:" + scan);
                }
                return found;
            }
            auto invite(uint64_t lobby) -> bool override
            {
                if (!lobby) return false;
                invite_f(m_friends, lobby);
                return true;
            }
            auto invite_friend(uint64_t lobby, uint64_t friend_id) -> bool override
            {
                return lobby && invite_user(m_mm, lobby, friend_id);
            }
            auto overlay() -> bool override { return m_utils && overlay_enabled(m_utils); }
            auto take_invites(std::vector<std::pair<uint64_t, uint64_t>>& out) -> void override
            {
                std::lock_guard lock(g_invite_mutex);
                out.insert(out.end(), g_invites.begin(), g_invites.end());
                g_invites.clear();
            }
        };

        // ------------------------------------------------------------------ mock: copies on one PC
        class MockLink final : public Link
        {
            SOCKET m_sock{INVALID_SOCKET};
            uint64_t m_me{0};
            sockaddr_in m_host{};
            bool m_has_host{false};
            std::filesystem::path m_dir;
            std::mutex m_mutex;
            std::map<uint64_t, sockaddr_in> m_addr;      // where each peer was heard from
            std::set<uint64_t> m_accepted, m_sent_to;
            std::map<int, std::deque<Msg>> m_queue;      // received, by channel
            std::map<uint64_t, std::vector<std::pair<int, std::string>>> m_held;  // strangers, until accepted
            uint64_t m_lobby_pending{0}, m_join_pending{0};

            auto pump() -> void
            {
                char buf[65536];
                for (;;)
                {
                    sockaddr_in from{};
                    int len = sizeof(from);
                    int n = recvfrom(m_sock, buf, sizeof(buf), 0, reinterpret_cast<sockaddr*>(&from), &len);
                    if (n < 9) return;
                    uint64_t sender = 0;
                    std::memcpy(&sender, buf, 8);
                    int channel = static_cast<unsigned char>(buf[8]);
                    std::lock_guard lock(m_mutex);
                    m_addr[sender] = from;
                    std::string data(buf + 9, n - 9);
                    if (m_accepted.count(sender) || m_sent_to.count(sender)) m_queue[channel].push_back({sender, std::move(data)});
                    else
                    {
                        auto& held = m_held[sender];
                        if (held.size() < 4096) held.emplace_back(channel, std::move(data));
                    }
                }
            }
            auto lobby_file(uint64_t lobby) -> std::filesystem::path { return m_dir / ("lobby_" + std::to_string(lobby) + ".txt"); }

          public:
            std::string error;

            MockLink(int slot, uint16_t port, const std::string& host, const std::string& dir)
            {
                m_me = 900000000ull + static_cast<uint64_t>(slot);
                m_dir = dir.empty() ? std::filesystem::temp_directory_path() / "pdcoop-mocksteam" : std::filesystem::path(dir);
                std::error_code ec;
                std::filesystem::create_directories(m_dir, ec);
                m_sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
                sockaddr_in a{};
                a.sin_family = AF_INET;
                a.sin_port = htons(port);
                inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
                if (m_sock == INVALID_SOCKET || bind(m_sock, reinterpret_cast<sockaddr*>(&a), sizeof(a)) != 0)
                {
                    error = "mock: cannot bind 127.0.0.1:" + std::to_string(port);
                    return;
                }
                u_long nb = 1;
                ioctlsocket(m_sock, FIONBIO, &nb);
                int big = 8 * 1024 * 1024;
                setsockopt(m_sock, SOL_SOCKET, SO_RCVBUF, reinterpret_cast<char*>(&big), sizeof(big));
                setsockopt(m_sock, SOL_SOCKET, SO_SNDBUF, reinterpret_cast<char*>(&big), sizeof(big));
                auto colon = host.rfind(':');
                if (colon != std::string::npos)
                {
                    m_host.sin_family = AF_INET;
                    m_host.sin_port = htons(static_cast<uint16_t>(std::stoi(host.substr(colon + 1))));
                    inet_pton(AF_INET, host.substr(0, colon).c_str(), &m_host.sin_addr);
                    m_has_host = true;
                }
                log("STEAM mock: me " + std::to_string(m_me) + " on 127.0.0.1:" + std::to_string(port) +
                    (m_has_host ? ", host at " + host : "") + ", lobbies in " + m_dir.string());
            }
            ~MockLink() override
            {
                if (m_sock != INVALID_SOCKET) closesocket(m_sock);
            }
            auto ready() -> bool override { return error.empty(); }
            auto me() -> uint64_t override { return m_me; }
            auto app() -> uint32_t override { return 480; }
            auto name_of(uint64_t id) -> std::string override { return "mock" + std::to_string(id - 900000000ull); }
            auto send(uint64_t to, int channel, const void* data, uint32_t size, bool) -> bool override
            {
                sockaddr_in addr{};
                {
                    std::lock_guard lock(m_mutex);
                    auto it = m_addr.find(to);
                    if (it != m_addr.end()) addr = it->second;
                    else if (m_has_host) addr = m_host;  // the host's mock address (a chaos relay in tests)
                    else return false;
                    m_sent_to.insert(to);
                    // sending to a peer accepts its session (as on Steam)
                    auto held = m_held.find(to);
                    if (held != m_held.end())
                    {
                        for (auto& [ch, d] : held->second) m_queue[ch].push_back({to, std::move(d)});
                        m_held.erase(held);
                    }
                }
                std::string packet(9 + size, '\0');
                std::memcpy(packet.data(), &m_me, 8);
                packet[8] = static_cast<char>(channel);
                std::memcpy(packet.data() + 9, data, size);
                return sendto(m_sock, packet.data(), static_cast<int>(packet.size()), 0, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) > 0;
            }
            auto receive(int channel, std::vector<Msg>& out) -> void override
            {
                pump();
                std::lock_guard lock(m_mutex);
                auto& q = m_queue[channel];
                while (!q.empty())
                {
                    out.push_back(std::move(q.front()));
                    q.pop_front();
                }
            }
            auto accept(uint64_t peer) -> void override
            {
                std::lock_guard lock(m_mutex);
                m_accepted.insert(peer);
                auto held = m_held.find(peer);
                if (held != m_held.end())
                {
                    for (auto& [ch, d] : held->second) m_queue[ch].push_back({peer, std::move(d)});
                    m_held.erase(held);
                }
            }
            auto create_lobby() -> void override
            {
                uint64_t lobby = 0x0186000000000000ull | m_me;  // universe 1, type chat (8), lobby flag (like Steam's)
                std::error_code ec;
                for (auto& f : std::filesystem::directory_iterator(m_dir, ec))
                    if (f.path().filename().string().find(std::to_string(lobby)) != std::string::npos) std::filesystem::remove(f.path(), ec);
                std::ofstream(lobby_file(lobby)) << m_me << "\n";
                m_lobby_pending = lobby;
            }
            auto lobby_created(uint64_t& lobby) -> bool override
            {
                if (!m_lobby_pending) return false;
                lobby = m_lobby_pending;
                m_lobby_pending = 0;
                return true;
            }
            auto join_lobby(uint64_t lobby) -> void override
            {
                std::ofstream(m_dir / ("member_" + std::to_string(lobby) + "_" + std::to_string(m_me) + ".txt")) << m_me << "\n";
                m_join_pending = lobby;
            }
            auto lobby_joined(bool& ok) -> bool override
            {
                if (!m_join_pending) return false;
                ok = std::filesystem::exists(lobby_file(m_join_pending));
                m_join_pending = 0;
                return true;
            }
            auto leave_lobby(uint64_t lobby) -> void override
            {
                std::error_code ec;
                if (lobby_owner(lobby) == m_me) std::filesystem::remove(lobby_file(lobby), ec);
                std::filesystem::remove(m_dir / ("member_" + std::to_string(lobby) + "_" + std::to_string(m_me) + ".txt"), ec);
            }
            auto lobby_owner(uint64_t lobby) -> uint64_t override
            {
                uint64_t owner = 0;
                std::ifstream(lobby_file(lobby)) >> owner;
                return owner;
            }
            auto lobby_members(uint64_t lobby) -> std::vector<uint64_t> override
            {
                std::vector<uint64_t> out;
                if (uint64_t o = lobby_owner(lobby)) out.push_back(o);
                std::string prefix = "member_" + std::to_string(lobby) + "_";
                std::error_code ec;
                for (auto& f : std::filesystem::directory_iterator(m_dir, ec))
                {
                    auto name = f.path().filename().string();
                    if (name.rfind(prefix, 0) == 0) out.push_back(std::stoull(name.substr(prefix.size())));
                }
                return out;
            }
            auto set_presence(uint64_t) -> void override {}
            auto friends() -> std::vector<uint64_t> override { return {}; }
            auto friend_lobby(uint64_t& lobby, uint64_t& owner) -> bool override
            {
                std::error_code ec;
                std::filesystem::file_time_type newest{};
                bool found = false;
                for (auto& f : std::filesystem::directory_iterator(m_dir, ec))
                {
                    auto name = f.path().filename().string();
                    if (name.rfind("lobby_", 0) != 0) continue;
                    uint64_t l = std::stoull(name.substr(6));
                    uint64_t o = lobby_owner(l);
                    if (!o || o == m_me) continue;
                    auto t = std::filesystem::last_write_time(f.path(), ec);
                    if (!found || t > newest) lobby = l, owner = o, newest = t, found = true;
                }
                return found;
            }
            auto invite(uint64_t) -> bool override { return false; }
            // an invite is a file the friend's copy picks up: invite_<to>_<lobby>_<from>.txt
            auto invite_friend(uint64_t lobby, uint64_t friend_id) -> bool override
            {
                std::ofstream(m_dir / ("invite_" + std::to_string(friend_id) + "_" + std::to_string(lobby) + "_" + std::to_string(m_me) + ".txt")) << "invite\n";
                return true;
            }
            auto overlay() -> bool override { return false; }
            auto take_invites(std::vector<std::pair<uint64_t, uint64_t>>& out) -> void override
            {
                std::string prefix = "invite_" + std::to_string(m_me) + "_";
                std::error_code ec;
                std::vector<std::filesystem::path> done;
                for (auto& f : std::filesystem::directory_iterator(m_dir, ec))
                {
                    auto name = f.path().filename().string();
                    if (name.rfind(prefix, 0) != 0) continue;
                    std::istringstream in(name.substr(prefix.size()));
                    uint64_t lobby = 0, from = 0;
                    char sep = 0;
                    in >> lobby >> sep >> from;
                    if (lobby) out.emplace_back(lobby, from);
                    done.push_back(f.path());
                }
                for (auto& p : done) std::filesystem::remove(p, ec);
            }
        };

        // ------------------------------------------------------------------ the bridge
        struct LocalPair
        {
            SOCKET ue{INVALID_SOCKET}, chan{INVALID_SOCKET};
        };
        struct Remote
        {
            uint64_t id{0};
            LocalPair socks;          // host: sockets toward the host's own game ports
            double heard{0}, keepalive{0};
            uint64_t sent{0}, received{0};
        };

        struct Bridge
        {
            std::unique_ptr<Link> link;
            std::string transport{"off"};
            std::string state{"off"};
            std::string error;
            bool is_host{false};
            uint16_t ue_port{0}, chan_port{0};    // host: the game's own ports
            uint64_t lobby{0}, host_id{0};
            std::string join_target;
            double next_accept{0}, next_find{0}, join_started{0};
            bool create_sent{false}, join_sent{false};

            // client: local sockets the game talks to, and where the game's sockets are
            LocalPair local;
            uint16_t local_ue{0}, local_chan{0};
            sockaddr_in game_ue{}, game_chan{};
            bool has_game_ue{false}, has_game_chan{false};

            std::mutex mutex;  // remotes, counters
            std::map<uint64_t, Remote> remotes;
            std::set<uint64_t> allowed;  // host: lobby members and friends (whom we accept)
            uint64_t sent{0}, received{0}, sent_bytes{0}, received_bytes{0}, dropped{0};

            std::atomic<bool> running{false};
            std::thread thread;
            std::vector<std::pair<uint64_t, uint64_t>> invites;  // accepted, for Lua
            double next_invite_check{0};
        };
        Bridge g;

        auto udp_socket(uint16_t bind_port, uint16_t& bound) -> SOCKET
        {
            SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
            if (s == INVALID_SOCKET) return s;
            sockaddr_in a{};
            a.sin_family = AF_INET;
            a.sin_port = htons(bind_port);
            inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
            if (bind(s, reinterpret_cast<sockaddr*>(&a), sizeof(a)) != 0)
            {
                closesocket(s);
                return INVALID_SOCKET;
            }
            int len = sizeof(a);
            getsockname(s, reinterpret_cast<sockaddr*>(&a), &len);
            bound = ntohs(a.sin_port);
            u_long nb = 1;
            ioctlsocket(s, FIONBIO, &nb);
            int big = 4 * 1024 * 1024;
            setsockopt(s, SOL_SOCKET, SO_RCVBUF, reinterpret_cast<char*>(&big), sizeof(big));
            // a UDP "port unreachable" must not turn into errors on the next recv (WSAECONNRESET)
            BOOL off = FALSE;
            DWORD ret = 0;
            WSAIoctl(s, _WSAIOW(IOC_VENDOR, 12) /* SIO_UDP_CONNRESET */, &off, sizeof(off), nullptr, 0, &ret, nullptr, nullptr);
            return s;
        }
        auto connect_local(SOCKET s, uint16_t port) -> void
        {
            sockaddr_in a{};
            a.sin_family = AF_INET;
            a.sin_port = htons(port);
            inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
            connect(s, reinterpret_cast<sockaddr*>(&a), sizeof(a));
        }
        auto close_pair(LocalPair& p) -> void
        {
            if (p.ue != INVALID_SOCKET) closesocket(p.ue);
            if (p.chan != INVALID_SOCKET) closesocket(p.chan);
            p = {};
        }

        auto forward_to_steam(uint64_t to, int channel, const char* data, int size) -> void
        {
            bool ok = g.link->send(to, channel, data, static_cast<uint32_t>(size), false);
            std::lock_guard lock(g.mutex);
            if (ok)
            {
                ++g.sent;
                g.sent_bytes += size;
                auto it = g.remotes.find(to);
                if (it != g.remotes.end()) ++it->second.sent;
            }
            else ++g.dropped;
        }

        // host: the remote player's local sockets toward the game (made on its first message)
        auto host_remote(uint64_t id) -> Remote*
        {
            auto it = g.remotes.find(id);
            if (it != g.remotes.end()) return &it->second;
            if (!g.allowed.count(id)) return nullptr;
            Remote r;
            r.id = id;
            uint16_t bound = 0;
            r.socks.ue = udp_socket(0, bound);
            r.socks.chan = udp_socket(0, bound);
            if (r.socks.ue == INVALID_SOCKET || r.socks.chan == INVALID_SOCKET)
            {
                close_pair(r.socks);
                return nullptr;
            }
            connect_local(r.socks.ue, g.ue_port);
            connect_local(r.socks.chan, g.chan_port);
            r.heard = now_ms();
            log("STEAM player " + std::to_string(id) + " (" + g.link->name_of(id) + ") connected through Steam");
            return &g.remotes.emplace(id, r).first->second;
        }

        auto thread_main() -> void
        {
            std::vector<Msg> in;
            char buf[65536];
            double next_keepalive = 0;
            while (g.running.load())
            {
                // Steam -> local game
                for (int ch : {CH_UE, CH_CHAN, CH_CTRL})
                {
                    in.clear();
                    g.link->receive(ch, in);
                    for (auto& m : in)
                    {
                        std::lock_guard lock(g.mutex);
                        ++g.received;
                        g.received_bytes += m.data.size();
                        Remote* r = nullptr;
                        if (g.is_host) r = host_remote(m.from);
                        else if (m.from == g.host_id)
                        {
                            auto it = g.remotes.find(m.from);
                            if (it == g.remotes.end()) it = g.remotes.emplace(m.from, Remote{m.from}).first;
                            r = &it->second;
                        }
                        if (!r)
                        {
                            ++g.dropped;
                            continue;
                        }
                        r->heard = now_ms();
                        ++r->received;
                        if (ch == CH_CTRL) continue;
                        if (g.is_host)
                            send(ch == CH_UE ? r->socks.ue : r->socks.chan, m.data.data(), static_cast<int>(m.data.size()), 0);
                        else
                        {
                            SOCKET s = ch == CH_UE ? g.local.ue : g.local.chan;
                            sockaddr_in& to = ch == CH_UE ? g.game_ue : g.game_chan;
                            bool has = ch == CH_UE ? g.has_game_ue : g.has_game_chan;
                            if (has) sendto(s, m.data.data(), static_cast<int>(m.data.size()), 0, reinterpret_cast<sockaddr*>(&to), sizeof(to));
                            else ++g.dropped;
                        }
                    }
                }

                // local game -> Steam
                fd_set fds;
                FD_ZERO(&fds);
                std::vector<std::tuple<SOCKET, uint64_t, int>> watch;
                {
                    std::lock_guard lock(g.mutex);
                    if (g.is_host)
                        for (auto& [id, r] : g.remotes)
                        {
                            watch.emplace_back(r.socks.ue, id, CH_UE);
                            watch.emplace_back(r.socks.chan, id, CH_CHAN);
                        }
                    else if (g.host_id)
                    {
                        watch.emplace_back(g.local.ue, g.host_id, CH_UE);
                        watch.emplace_back(g.local.chan, g.host_id, CH_CHAN);
                    }
                }
                for (auto& [s, id, ch] : watch)
                    if (s != INVALID_SOCKET) FD_SET(s, &fds);
                timeval tv{0, 2000};
                if (watch.empty()) Sleep(2);
                else if (select(0, &fds, nullptr, nullptr, &tv) > 0)
                {
                    for (auto& [s, id, ch] : watch)
                    {
                        if (s == INVALID_SOCKET || !FD_ISSET(s, &fds)) continue;
                        for (int k = 0; k < 256; ++k)
                        {
                            sockaddr_in from{};
                            int len = sizeof(from);
                            int n = recvfrom(s, buf, sizeof(buf), 0, reinterpret_cast<sockaddr*>(&from), &len);
                            if (n <= 0) break;
                            if (!g.is_host)
                            {
                                std::lock_guard lock(g.mutex);
                                if (ch == CH_UE) g.game_ue = from, g.has_game_ue = true;
                                else g.game_chan = from, g.has_game_chan = true;
                            }
                            forward_to_steam(id, ch, buf, n);
                        }
                    }
                }

                // keep-alive, timeouts
                double now = now_ms();
                if (now >= next_keepalive)
                {
                    next_keepalive = now + KEEPALIVE_MS;
                    std::vector<uint64_t> to;
                    {
                        std::lock_guard lock(g.mutex);
                        if (!g.is_host && g.host_id) to.push_back(g.host_id);
                        for (auto it = g.remotes.begin(); it != g.remotes.end();)
                        {
                            if (now - it->second.heard > PEER_TIMEOUT_MS)
                            {
                                log("STEAM player " + std::to_string(it->first) + " silent for 30 s: dropped");
                                close_pair(it->second.socks);
                                it = g.remotes.erase(it);
                                continue;
                            }
                            if (g.is_host) to.push_back(it->first);
                            ++it;
                        }
                    }
                    for (uint64_t id : to) g.link->send(id, CH_CTRL, "ka", 2, true);
                }
            }
        }

        auto start_thread() -> void
        {
            if (g.running.load()) return;
            g.running = true;
            g.thread = std::thread(thread_main);
        }

        auto parse_options(const std::string& text) -> std::map<std::string, std::string>
        {
            std::map<std::string, std::string> out;
            std::istringstream in(text);
            std::string word;
            while (in >> word)
            {
                auto eq = word.find('=');
                if (eq != std::string::npos) out[word.substr(0, eq)] = word.substr(eq + 1);
            }
            return out;
        }
    } // namespace

    auto start(const std::string& transport, const std::string& options) -> std::string
    {
        if (g.link) return "";
        static bool wsa = [] {
            WSADATA d;
            return WSAStartup(MAKEWORD(2, 2), &d) == 0;
        }();
        if (!wsa) return "WSAStartup failed";
        if (transport == "steam")
        {
            auto l = std::make_unique<SteamLink>();
            if (!l->error.empty()) return g.error = l->error;
            g.link = std::move(l);
        }
        else if (transport == "mock")
        {
            auto o = parse_options(options);
            int slot = o.count("slot") ? std::stoi(o["slot"]) : 1;
            uint16_t port = static_cast<uint16_t>(o.count("port") ? std::stoi(o["port"]) : 47000 + slot);
            auto l = std::make_unique<MockLink>(slot, port, o["host"], o["dir"]);
            if (!l->error.empty()) return g.error = l->error;
            g.link = std::move(l);
        }
        else return "unknown transport " + transport;
        g.transport = transport;
        g.state = "waiting";
        return "";
    }

    auto host(uint16_t ue_port, uint16_t chan_port) -> std::string
    {
        if (!g.link) return "the bridge is not started";
        g.is_host = true;
        g.ue_port = ue_port;
        g.chan_port = chan_port;
        return "";
    }

    auto join(const std::string& target) -> std::string
    {
        if (!g.link) return "the bridge is not started";
        if (g.local.ue == INVALID_SOCKET)
        {
            g.local.ue = udp_socket(0, g.local_ue);
            g.local.chan = udp_socket(0, g.local_chan);
            if (g.local.ue == INVALID_SOCKET || g.local.chan == INVALID_SOCKET) return "cannot open local UDP sockets";
        }
        if (g.lobby && (g.join_sent || g.host_id) && g.link->ready()) g.link->leave_lobby(g.lobby);
        g.is_host = false;
        g.join_target = target.empty() ? "auto" : target;
        g.join_started = now_ms();
        {
            std::lock_guard lock(g.mutex);
            g.host_id = 0;
        }
        g.lobby = 0;
        g.join_sent = false;
        if (g.state == "joined" || g.state == "joining") g.state = "ready";
        return "";
    }

    auto tick() -> void
    {
        if (!g.link || g.state == "error") return;
        double now = now_ms();
        if (g.state == "waiting")
        {
            if (!g.link->ready()) return;
            g.state = "ready";
            start_thread();
        }
        if (g.is_host && g.ue_port)
        {
            if (!g.create_sent)
            {
                g.create_sent = true;
                g.link->create_lobby();
                g.state = "hosting";
            }
            uint64_t lobby = 0;
            if (g.link->lobby_created(lobby))
            {
                if (lobby)
                {
                    g.lobby = lobby;
                    g.link->set_presence(lobby);
                    log("STEAM lobby " + std::to_string(lobby) + " open: friends can join");
                }
                else g.create_sent = false;  // try again
            }
            if (now >= g.next_accept)
            {
                // session requests are not seen as callbacks: accept lobby members and friends every second
                g.next_accept = now + ACCEPT_EVERY_MS;
                std::set<uint64_t> allow;
                if (g.lobby)
                    for (uint64_t m : g.link->lobby_members(g.lobby)) allow.insert(m);
                for (uint64_t f : g.link->friends()) allow.insert(f);
                allow.erase(g.link->me());
                {
                    std::lock_guard lock(g.mutex);
                    g.allowed = allow;
                }
                for (uint64_t id : allow) g.link->accept(id);
            }
        }
        if (now >= g.next_invite_check)
        {
            g.next_invite_check = now + 500;
            std::vector<std::pair<uint64_t, uint64_t>> got;
            g.link->take_invites(got);
            for (auto& [lobby, from] : got)
            {
                log("STEAM invite accepted: lobby " + std::to_string(lobby) + " of " + std::to_string(from) + " (" + g.link->name_of(from) + ")");
                g.invites.emplace_back(lobby, from);
            }
        }
        if (!g.is_host && !g.join_target.empty() && !g.host_id)
        {
            const auto& t = g.join_target;
            if (t == "invite") {}  // waits for an invite (Lua calls join with its lobby)
            else if (t != "auto" && !g.join_sent)
            {
                uint64_t id = std::stoull(t);
                if (((id >> 52) & 0xF) == 8)  // a lobby id (account type chat); else the host's own id
                {
                    g.link->join_lobby(id);
                    g.lobby = id;
                    g.join_sent = true;
                    g.state = "joining";
                }
                else
                {
                    g.host_id = id;
                    g.link->accept(id);
                    g.state = "joined";
                    log("STEAM joining " + std::to_string(id) + " (" + g.link->name_of(id) + ") directly");
                }
            }
            else if (t == "auto" && !g.join_sent && now >= g.next_find)
            {
                g.next_find = now + 2000;
                uint64_t lobby = 0, owner = 0;
                if (g.link->friend_lobby(lobby, owner) && lobby)
                {
                    log("STEAM friend " + std::to_string(owner) + " (" + g.link->name_of(owner) + ") hosts lobby " +
                        std::to_string(lobby) + ": joining");
                    g.link->join_lobby(lobby);
                    g.lobby = lobby;
                    g.join_sent = true;
                    g.state = "joining";
                }
                else if (owner)
                {
                    g.host_id = owner;
                    g.link->accept(owner);
                    g.state = "joined";
                    log("STEAM friend " + std::to_string(owner) + " (" + g.link->name_of(owner) +
                        ") plays this game but shows no lobby: joining it directly");
                }
            }
            bool ok = false;
            if (g.join_sent && g.link->lobby_joined(ok))
            {
                uint64_t owner = ok ? g.link->lobby_owner(g.lobby) : 0;
                if (owner)
                {
                    g.host_id = owner;
                    g.link->accept(owner);
                    g.state = "joined";
                    log("STEAM in lobby " + std::to_string(g.lobby) + " of " + std::to_string(owner) + " (" + g.link->name_of(owner) + ")");
                }
                else
                {
                    g.join_sent = false;
                    g.lobby = 0;
                    g.state = "ready";
                }
            }
        }
    }

    auto stop() -> void
    {
        if (g.running.load())
        {
            g.running = false;
            if (g.thread.joinable()) g.thread.join();
        }
        if (g.link && g.lobby) g.link->leave_lobby(g.lobby);
        std::lock_guard lock(g.mutex);
        for (auto& [id, r] : g.remotes) close_pair(r.socks);
        g.remotes.clear();
        close_pair(g.local);
        g.state = g.link ? "ready" : "off";
        g.lobby = g.host_id = 0;
        g.create_sent = g.join_sent = false;
        g.join_target.clear();
        g.ue_port = 0;
    }

    auto status() -> Status
    {
        Status s;
        s.transport = g.transport;
        s.state = g.state;
        s.error = g.error;
        s.lobby = g.lobby;
        s.host = g.host_id;
        s.local_ue = g.local_ue;
        s.local_chan = g.local_chan;
        if (g.link && g.state != "waiting")
        {
            s.me = g.link->me();
            s.app = g.link->app();
            s.name = g.link->name_of(s.me);
        }
        std::lock_guard lock(g.mutex);
        s.sent = g.sent;
        s.received = g.received;
        s.sent_bytes = g.sent_bytes;
        s.received_bytes = g.received_bytes;
        s.dropped = g.dropped;
        double now = now_ms();
        for (auto& [id, r] : g.remotes) s.peers.push_back({id, g.link ? g.link->name_of(id) : "", r.sent, r.received, now - r.heard});
        return s;
    }

    auto invite() -> bool { return g.link && g.link->invite(g.lobby); }
    auto invite_friend(uint64_t friend_id) -> bool { return g.link && g.lobby && g.link->invite_friend(g.lobby, friend_id); }
    auto overlay() -> bool { return g.link && g.state != "waiting" && g.link->overlay(); }
    auto take_invites() -> std::vector<std::pair<uint64_t, uint64_t>>
    {
        auto out = std::move(g.invites);
        g.invites.clear();
        return out;
    }
    auto name_of(uint64_t id) -> std::string { return g.link && g.state != "waiting" ? g.link->name_of(id) : ""; }
    auto launch_lobby() -> uint64_t
    {
        // Steam starts the game for an accepted invite with "+connect_lobby <id>" on the command line
        std::wstring cmd = GetCommandLineW();
        for (const wchar_t* key : {L"+connect_lobby ", L"-steamjoin "})
        {
            auto at = cmd.find(key);
            if (at != std::wstring::npos) return std::wcstoull(cmd.c_str() + at + wcslen(key), nullptr, 10);
        }
        return 0;
    }

    auto take_log() -> std::vector<std::string>
    {
        std::lock_guard lock(g_log_mutex);
        std::vector<std::string> out(g_log.begin(), g_log.end());
        g_log.clear();
        return out;
    }
} // namespace PDCoop::Steam
