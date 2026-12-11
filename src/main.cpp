// sonyxmctl - set Sony headphone listening mode from the command line / a hotkey.
// Usage: sonyxmctl <nc|ambient|off|cycle|cinema|list> [target]
//   target: classic Bluetooth MAC (AA:BB:..) or BLE device name; also $SONYXMCTL_DEVICE.
//
// IMPORTANT: on macOS 26+ this must run as a LaunchServices app to use classic
// Bluetooth: `open -W sonyxmctl.app --args cycle AA:BB:CC:DD:EE:FF`.
// (`list` works fine from a terminal.)
//
// Speed: opening the RFCOMM channel (~2s) plus the full device init (~2.3s) makes
// every one-shot press take ~4-5s. To make presses instant, a long-lived `daemon`
// mode keeps one connection open+initialized and serves nc/ambient/off/cycle over a
// Unix socket; the same binary run as `client` just talks to that socket (no
// Bluetooth, so it needs no .app launch and returns in ~0.1s). See bin/sonyxmctl.
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <optional>
#include <string>
#include <vector>

#include <cerrno>
#include <csignal>
#include <ctime>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#include <sys/stat.h>
#include <algorithm>

#include <mdr-c/Connection.h>
#include <mdr-c/Platform/PlatformMacOS.h>
#include <mdr/Headphones.hpp>

#include "BLEConnection.h"
#include "Client.h"

using Clock = std::chrono::steady_clock;

static Clock::time_point g_t0;
static void tlog(const char* what)
{
    if (!getenv("SONYXMCTL_TIME")) return;
    auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - g_t0).count();
    fprintf(stderr, "[t] %5lldms  %s\n", (long long)ms, what);
}

static int pump(mdr::MDRHeadphones& hp, MDRConnection* conn, int want, int timeoutMs)
{
    auto start = Clock::now();
    while (std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - start).count() < timeoutMs)
    {
        mdrConnectionPoll(conn, 50);
        int ev = hp.PollEvents();
        if (ev == want)
            return 0;
        if (ev == MDR_HEADPHONES_ERROR)
        {
            fprintf(stderr, "error: %s\n", hp.GetLastError());
            return -1;
        }
    }
    fprintf(stderr, "error: timed out waiting for event %d\n", want);
    return -1;
}

// Open the RFCOMM/GATT channel. The first open after the headphones sit idle
// often fails transiently (macOS 26: "Failed to open RFCOMM channel: 0xe00002bc",
// or a connect timeout); an immediate retry succeeds, so retry a few times.
static bool openChannel(MDRConnection* conn, const char* target, const char* serviceUUID, std::string& err,
                        int kTries = 3)
{
    for (int attempt = 1;; ++attempt)
    {
        mdrConnectionDisconnect(conn); // clear any half-open state before (re)trying
        bool ok = true;
        if (int cres = mdrConnectionConnect(conn, target, serviceUUID);
            cres != MDR_RESULT_OK && cres != MDR_RESULT_INPROGRESS)
        {
            err = std::string("connect failed: ") + mdrConnectionGetLastError(conn);
            ok = false;
        }
        else
        {
            tlog("connect issued");
            auto start = Clock::now();
            int res;
            while ((res = mdrConnectionPoll(conn, 100)) != MDR_RESULT_OK)
            {
                if (res != MDR_RESULT_INPROGRESS && res != MDR_RESULT_ERROR_TIMEOUT)
                {
                    err = std::string("connect failed: ") + mdrConnectionGetLastError(conn);
                    ok = false;
                    break;
                }
                if (std::chrono::duration_cast<std::chrono::seconds>(Clock::now() - start).count() > 15)
                {
                    err = "connect timed out";
                    ok = false;
                    break;
                }
            }
        }
        if (ok)
            return true;
        if (attempt >= kTries)
            return false;
        usleep(800 * 1000); // brief pause, then retry the transient failure
    }
}

// Open the channel and run the full V2 init. On success `hpOut` holds a ready
// MDRHeadphones; on failure `err` describes why.
static bool connectInit(MDRConnection* conn, const char* target, const char* serviceUUID,
                        std::optional<mdr::MDRHeadphones>& hpOut, std::string& err, int tries = 3)
{
    hpOut.reset();
    if (!openChannel(conn, target, serviceUUID, err, tries))
        return false;
    tlog("connected");

    hpOut.emplace(conn);
    // Healthy init completes in ~2.3s; a wedged device never answers. Fail fast
    // so the caller's retry loop moves on to a fresh connect sooner.
    if (hpOut->Invoke(hpOut->RequestInitV2()) != MDR_RESULT_OK ||
        pump(*hpOut, conn, MDR_HEADPHONES_TASK_INIT_OK, 5000))
    {
        err = "init failed";
        hpOut.reset();
        return false;
    }
    tlog("init done");
    return true;
}

// Apply one listening-mode command against a ready MDRHeadphones. On success
// `resp` gets the resulting mode (e.g. "nc" or "already ambient"); on failure it
// gets an "error: ..." string. `cycle` toggles nc <-> ambient using the device's
// current (kept fresh by notifications), never turning the feature off.
static bool applyMode(mdr::MDRHeadphones& hp, MDRConnection* conn, const char* cmd, std::string& resp)
{
    using enum mdr::v2::t1::NcAsmMode;

    // Cinema (spatial upmix) is an independent on/off toggle, orthogonal to the
    // NC/ASM listening mode - `cinema` flips it relative to the device's current.
    if (!strcmp(cmd, "cinema"))
    {
        bool on = !hp.mUpmixCinemaEnabled.current;
        hp.mUpmixCinemaEnabled.desired = on;
        const char* label = on ? "cinema on" : "cinema off";
        if (!hp.IsDirty())
        {
            resp = std::string("already ") + label;
            return true;
        }
        if (hp.Invoke(hp.RequestCommitV2()) != MDR_RESULT_OK ||
            pump(hp, conn, MDR_HEADPHONES_TASK_COMMIT_OK, 2500))
        {
            resp = "error: commit failed";
            return false;
        }
        tlog("commit done");
        resp = label;
        return true;
    }

    bool isNc = !strcmp(cmd, "nc");
    bool isAmb = !strcmp(cmd, "ambient");
    bool isOff = !strcmp(cmd, "off");
    bool isCycle = !strcmp(cmd, "cycle");
    const char* mode = cmd;

    if (isCycle) // nc <-> ambient (off only via the explicit `off` command)
    {
        if (hp.mNcAsmEnabled.current && hp.mNcAsmMode.current == NC)
            isAmb = true;
        else
            isNc = true;
        mode = isNc ? "nc" : "ambient";
    }
    if (isOff)
        hp.mNcAsmEnabled.desired = false;
    else
    {
        hp.mNcAsmEnabled.desired = true;
        hp.mNcAsmMode.desired = isNc ? NC : ASM;
        if (isAmb && hp.mNcAsmAmbientLevel.desired == 0)
            hp.mNcAsmAmbientLevel.desired = 20;
    }

    if (!hp.IsDirty())
    {
        resp = std::string("already ") + mode;
        return true;
    }
    // A healthy link ACKs a commit in ~300ms; a wedged one never will. Fail fast
    // so the caller's reconnect-and-retry loop kicks in quickly.
    if (hp.Invoke(hp.RequestCommitV2()) != MDR_RESULT_OK ||
        pump(hp, conn, MDR_HEADPHONES_TASK_COMMIT_OK, 2500))
    {
        resp = "error: commit failed";
        return false;
    }
    tlog("commit done");
    resp = mode;
    return true;
}

// Push every dirty property to the device. `label` becomes the reply on success.
static bool commitDirty(mdr::MDRHeadphones& hp, MDRConnection* conn, const std::string& label, std::string& resp)
{
    if (!hp.IsDirty())
    {
        resp = "already " + label;
        return true;
    }
    if (hp.Invoke(hp.RequestCommitV2()) != MDR_RESULT_OK ||
        pump(hp, conn, MDR_HEADPHONES_TASK_COMMIT_OK, 2500))
    {
        resp = "error: commit failed";
        return false;
    }
    resp = label;
    return true;
}

// `set <key> <value>`: adjust one setting. Returns false with resp "error: ..."
// for bad input too - the caller tells those apart from link failures via
// `badInput` (no point reconnecting over a typo).
static bool applySet(mdr::MDRHeadphones& hp, MDRConnection* conn, const std::string& args, std::string& resp,
                     bool& badInput)
{
    badInput = false;
    auto sp = args.find(' ');
    std::string key = args.substr(0, sp);
    std::string val = sp == std::string::npos ? "" : args.substr(sp + 1);
    auto bad = [&](const char* why) {
        badInput = true;
        resp = std::string("error: ") + why;
        return false;
    };
    auto toInt = [](const std::string& s, int& out) {
        char* end = nullptr;
        long v = strtol(s.c_str(), &end, 10);
        if (s.empty() || *end)
            return false;
        out = static_cast<int>(v);
        return true;
    };
    int n = 0;

    if (key == "ambient") // ambient sound level, 1..20
    {
        if (!toInt(val, n) || n < 1 || n > 20)
            return bad("ambient level must be 1..20");
        hp.mNcAsmAmbientLevel.desired = n;
    }
    else if (key == "voice") // focus on voice (ambient mode)
    {
        if (val != "0" && val != "1")
            return bad("voice must be 0 or 1");
        hp.mNcAsmFocusOnVoice.desired = val == "1";
    }
    else if (key == "cinema")
    {
        if (val != "0" && val != "1")
            return bad("cinema must be 0 or 1");
        hp.mUpmixCinemaEnabled.desired = val == "1";
    }
    else if (key == "eq") // preset id (decimal), see EqPresetId
    {
        if (!toInt(val, n) || n < 0 || n > 0xFF)
            return bad("eq preset must be 0..255");
        hp.mEqPresetId.desired = static_cast<mdr::v2::t1::EqPresetId>(n);
    }
    else if (key == "eqbands") // comma-separated band gains
    {
        std::vector<int> bands;
        size_t pos = 0;
        while (pos <= val.size())
        {
            auto comma = val.find(',', pos);
            std::string tok = val.substr(pos, comma == std::string::npos ? std::string::npos : comma - pos);
            if (!toInt(tok, n))
                return bad("eqbands must be comma-separated integers");
            bands.push_back(n);
            if (comma == std::string::npos)
                break;
            pos = comma + 1;
        }
        size_t want = hp.mEqConfig.current.size();
        if (want != 5 && want != 10)
            return bad("equalizer not available on this device");
        if (bands.size() != want)
            return bad(want == 5 ? "eqbands needs 5 values" : "eqbands needs 10 values");
        int lim = want == 5 ? 10 : 6;
        for (int b : bands)
            if (b < -lim || b > lim)
                return bad(want == 5 ? "eq band gain must be -10..10" : "eq band gain must be -6..6");
        hp.mEqConfig.desired.assign(bands.begin(), bands.end());
    }
    else if (key == "clearbass")
    {
        if (!toInt(val, n) || n < -10 || n > 10)
            return bad("clearbass must be -10..10");
        hp.mEqClearBass.desired = n;
    }
    else
        return bad("unknown setting (ambient|voice|cinema|eq|eqbands|clearbass)");

    return commitDirty(hp, conn, key + " " + val, resp);
}

// One `key=value` per line - consumed by the GUI and `sonyxmctl status`.
static std::string statusReport(const std::optional<mdr::MDRHeadphones>& hp, bool connected, const char* target)
{
    using enum mdr::v2::t1::NcAsmMode;
    std::string s = std::string("target=") + target + "\nconnected=" + (connected && hp ? "1" : "0");
    if (!connected || !hp)
        return s;
    const auto& h = *hp;
    auto kv = [&](const char* k, const std::string& v) { s += std::string("\n") + k + "=" + v; };
    kv("model", h.mModelName);
    kv("battery", std::to_string(h.mBatteryL.level));
    kv("charging", h.mBatteryL.charging == mdr::v2::t1::BatteryChargingStatus::CHARGING ? "1" : "0");
    kv("mode", !h.mNcAsmEnabled.current ? "off" : h.mNcAsmMode.current == NC ? "nc" : "ambient");
    kv("ambient", std::to_string(h.mNcAsmAmbientLevel.current));
    kv("voice", h.mNcAsmFocusOnVoice.current ? "1" : "0");
    kv("cinema", h.mUpmixCinemaEnabled.current ? "1" : "0");
    kv("eqavail", h.mEqAvailable.current ? "1" : "0");
    kv("eq", std::to_string(static_cast<int>(h.mEqPresetId.current)));
    std::string bands;
    for (size_t i = 0; i < h.mEqConfig.current.size(); ++i)
        bands += (i ? "," : "") + std::to_string(h.mEqConfig.current[i]);
    kv("eqbands", bands);
    kv("clearbass", std::to_string(h.mEqClearBass.current));
    return s;
}

static bool fillSockAddr(sockaddr_un& addr, const std::string& path)
{
    if (path.size() >= sizeof(addr.sun_path))
    {
        fprintf(stderr, "error: socket path too long: %s\n", path.c_str());
        return false;
    }
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, path.c_str(), sizeof(addr.sun_path) - 1);
    return true;
}

// ---- client: talk to a running daemon ----------------------------------------
// Exit codes: 0 = ok (reply printed), 1 = daemon returned an error,
//             3 = no daemon reachable (caller should start one).
static int runClient(const std::string& cmd)
{
    std::string resp;
    int rc = clientRequest(cmd, resp);
    if (rc == 3)
        return 3;
    fprintf(rc == 0 ? stdout : stderr, "%s\n", resp.c_str());
    return rc;
}

// ---- daemon: hold one connection open and serve commands ---------------------
static volatile sig_atomic_t g_stop = 0;
static void onSignal(int) { g_stop = 1; }

// The daemon log (~/.sonyxmctl.log, or $SONYXMCTL_LOG). Bounded: it rotates
// to <log>.old past kLogMax, and a message repeated back-to-back (e.g. the
// same connect failure while the headphones are off) is written once, then
// summarized with a count.
static std::string g_logPath;
constexpr off_t kLogMax = 1 << 20; // 1 MiB (plus at most one .old of the same)

static void openLog()
{
    if (isatty(STDERR_FILENO))
        return; // run by hand in a terminal: keep stderr there
    if (const char* l = getenv("SONYXMCTL_LOG"); l && *l)
        g_logPath = l;
    else if (const char* home = getenv("HOME"); home && *home)
        g_logPath = std::string(home) + "/.sonyxmctl.log";
    else
        return;
    freopen(g_logPath.c_str(), "a", stderr);
    setvbuf(stderr, nullptr, _IOLBF, 0);
}

static void rotateLogIfBig()
{
    struct stat st{};
    if (g_logPath.empty() || fstat(STDERR_FILENO, &st) != 0 || st.st_size < kLogMax)
        return;
    rename(g_logPath.c_str(), (g_logPath + ".old").c_str());
    freopen(g_logPath.c_str(), "a", stderr);
    setvbuf(stderr, nullptr, _IOLBF, 0);
}

static void dlog(const std::string& msg)
{
    static std::string last;
    static long repeats = 0;
    if (msg == last)
    {
        ++repeats;
        return;
    }
    rotateLogIfBig();
    time_t t = time(nullptr);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", localtime(&t));
    if (repeats > 0)
        fprintf(stderr, "[%s] (previous message repeated %ld more times)\n", ts, repeats);
    fprintf(stderr, "[%s] %s\n", ts, msg.c_str());
    last = msg;
    repeats = 0;
}

static int runDaemon(const char* target, const char* serviceUUID)
{
    std::string path = socketPath();

    // Singleton: if another daemon already answers, we're done.
    {
        int probe = socket(AF_UNIX, SOCK_STREAM, 0);
        sockaddr_un a{};
        if (probe >= 0 && fillSockAddr(a, path) &&
            connect(probe, reinterpret_cast<sockaddr*>(&a), sizeof(a)) == 0)
        {
            close(probe);
            return 0;
        }
        if (probe >= 0)
            close(probe);
        unlink(path.c_str()); // clear a stale socket from a crashed daemon
    }

    int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (lfd < 0)
    {
        fprintf(stderr, "error: socket: %s\n", strerror(errno));
        return 1;
    }
    sockaddr_un addr{};
    if (!fillSockAddr(addr, path))
        return 1;
    if (bind(lfd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0)
    {
        fprintf(stderr, "error: bind %s: %s\n", path.c_str(), strerror(errno));
        return 1;
    }
    if (listen(lfd, 8) != 0)
    {
        fprintf(stderr, "error: listen: %s\n", strerror(errno));
        unlink(path.c_str());
        return 1;
    }

    signal(SIGINT, onSignal);
    signal(SIGTERM, onSignal);
    signal(SIGPIPE, SIG_IGN);

    MDRConnection* conn = mdrConnectionMacOSGet(mdrConnectionMacOSCreate());
    std::optional<mdr::MDRHeadphones> hp;
    bool connected = false;
    // The device wedges a held link after ~0.5-2 min of idle (stops ACKing) no
    // matter what we send, and a wedged link looks identical to a quiet healthy
    // one. Probe it with a sync every few seconds purely as a wedge DETECTOR: on
    // failure we reconnect in the background, so a press usually finds a link
    // that was proven alive moments ago. (700ms sync spam made wedging worse;
    // 10s is gentle enough.)
    constexpr auto kProbe = std::chrono::seconds(10);
    auto lastProbe = Clock::now();
    // Connect eagerly at startup and re-connect in the background whenever the
    // link drops, so a press always finds a warm connection. On failure, back
    // off so a powered-off headset doesn't turn the daemon into a busy-loop.
    auto nextReconnect = Clock::now();
    int failStreak = 0; // consecutive background connect failures

    dlog(std::string("daemon up: ") + path + " serving " + target);

    while (!g_stop)
    {
        // While a connection is held open we must keep servicing the IOBluetooth
        // run loop - otherwise macOS/the device tears the idle RFCOMM channel
        // down within seconds. Spend most of each iteration spinning the run loop
        // (which also delivers the device's own notifications, keeping `current`
        // fresh), then poll the listen socket with an instant check. When there's
        // no connection to babysit, just wait on the socket efficiently.
        if (connected)
        {
            const char* deadWhy = nullptr;
            int r = mdrConnectionPoll(conn, 150);
            if (r != MDR_RESULT_OK && r != MDR_RESULT_ERROR_TIMEOUT && r != MDR_RESULT_INPROGRESS)
                deadWhy = "link poll error";
            if (!deadWhy && hp)
            {
                for (int guard = 0; guard < 32; ++guard)
                {
                    int e = hp->PollEvents();
                    if (e == MDR_HEADPHONES_ERROR)
                    {
                        deadWhy = "event poll error";
                        break;
                    }
                    if (e <= 0) // IDLE or INPROGRESS: nothing more pending
                        break;
                }
            }
            // Wedge detector: prove the link alive every kProbe, reconnect if not.
            if (!deadWhy && hp && hp->IsReady() && Clock::now() - lastProbe >= kProbe)
            {
                if (hp->Invoke(hp->RequestSyncV2()) == MDR_RESULT_OK &&
                    pump(*hp, conn, MDR_HEADPHONES_TASK_SYNC_OK, 3000) == 0)
                    lastProbe = Clock::now();
                else
                    deadWhy = "probe sync failed";
            }
            if (deadWhy)
            {
                dlog(std::string("connection lost: ") + deadWhy);
                connected = false;
                mdrConnectionDisconnect(conn);
                hp.reset();
                nextReconnect = Clock::now(); // reconnect right away, then back off
            }
        }
        else if (Clock::now() >= nextReconnect)
        {
            // ponytail: reconnect blocks the socket for the attempt's duration
            // (~2s when the headset answers, up to ~15s when it's off); move to a
            // thread if that ever bites.
            std::string err;
            connected = connectInit(conn, target, serviceUUID, hp, err, 1);
            if (connected)
            {
                dlog("connected");
                failStreak = 0;
                lastProbe = Clock::now() - kProbe; // sync now: init doesn't fetch battery
            }
            else
            {
                // Back off while the headphones are off or away: 5s, 10s, 20s,
                // 40s, then every 60s. A key press still connects immediately.
                dlog("connect failed: " + err);
                int delay = std::min(60, 5 << std::min(failStreak, 4));
                ++failStreak;
                nextReconnect = Clock::now() + std::chrono::seconds(delay);
            }
        }

        fd_set rfds;
        FD_ZERO(&rfds);
        FD_SET(lfd, &rfds);
        timeval tv = connected ? timeval{0, 0} : timeval{0, 500 * 1000};
        int sel = select(lfd + 1, &rfds, nullptr, nullptr, &tv);
        if (sel < 0)
        {
            if (errno == EINTR)
                continue;
            break;
        }
        if (sel == 0)
            continue;

        int cfd = accept(lfd, nullptr, nullptr);
        if (cfd < 0)
            continue;

        std::string line;
        char buf[128];
        ssize_t n;
        while ((n = read(cfd, buf, sizeof(buf))) > 0)
        {
            line.append(buf, static_cast<size_t>(n));
            if (line.find('\n') != std::string::npos)
                break;
        }
        if (auto nl = line.find('\n'); nl != std::string::npos)
            line.resize(nl);
        while (!line.empty() && (line.back() == '\r' || line.back() == ' '))
            line.pop_back();

        std::string resp;
        if (line == "stop" || line == "quit")
        {
            (void)!write(cfd, "ok\n", 3);
            close(cfd);
            g_stop = 1;
            break;
        }
        else if (line == "ping")
        {
            resp = connected ? "ready" : "idle";
        }
        else if (line == "status")
        {
            resp = statusReport(hp, connected, target);
        }
        else if (line == "nc" || line == "ambient" || line == "off" || line == "cycle" || line == "cinema" ||
                 line.rfind("set ", 0) == 0)
        {
            bool isSet = line.rfind("set ", 0) == 0;
            // The device wedges a held link every minute or two (stops ACKing) and
            // takes a few seconds to accept a fresh connect afterwards. A press
            // must absorb all of that: keep reconnect+apply cycling until the
            // deadline so transient wedges never reach the user.
            resp.clear();
            auto deadline = Clock::now() + std::chrono::seconds(12);
            for (;;)
            {
                std::string err;
                if (!connected)
                    connected = connectInit(conn, target, serviceUUID, hp, err, 1);
                bool badInput = false;
                if (connected && (isSet ? applySet(*hp, conn, line.substr(4), resp, badInput)
                                        : applyMode(*hp, conn, line.c_str(), resp)))
                    break; // success (resp holds the mode or "already ...")
                if (badInput)
                    break; // the request itself is wrong; the link is fine
                if (connected)
                {
                    // Apply failed - the link wedged mid-command. Reconnect fresh.
                    dlog("press: commit failed, reconnecting");
                    connected = false;
                    mdrConnectionDisconnect(conn);
                    hp.reset();
                    resp = "error: commit failed";
                }
                else
                {
                    dlog("press: connect failed: " + err);
                    resp = "error: " + (err.empty() ? std::string("not connected") : err);
                }
                if (Clock::now() >= deadline)
                    break;
                usleep(500 * 1000); // let the device settle before the next try
            }
            nextReconnect = Clock::now(); // failed press: bg reconnect resumes immediately
            failStreak = 0;
            lastProbe = Clock::now();     // a served press just proved (or refreshed) the link
        }
        else
        {
            resp = "error: unknown command";
        }

        resp += "\n";
        (void)!write(cfd, resp.data(), resp.size());
        close(cfd);
    }

    close(lfd);
    unlink(path.c_str());
    if (connected)
        mdrConnectionDisconnect(conn);
    return 0;
}

static const char* classicServiceUUID()
{
    if (const char* env = getenv("SONYXMCTL_SERVICE"))
        return env;
    return MDR_SERVICE_UUID_XM5;
}

int main(int argc, char** argv)
{
    g_t0 = Clock::now();
    const char* mode = argc > 1 ? argv[1] : "";

    // Persistent helper: connect once, then serve commands over a Unix socket.
    if (!strcmp(mode, "daemon"))
    {
        const char* target = argc > 2 ? argv[2] : getenv("SONYXMCTL_DEVICE");
        if (!target)
        {
            fprintf(stderr, "error: daemon needs a target MAC (arg or $SONYXMCTL_DEVICE)\n");
            return 2;
        }
        openLog();
        return runDaemon(target, classicServiceUUID());
    }

    // Fast path: forward a command to a running daemon (no Bluetooth here).
    if (!strcmp(mode, "client"))
    {
        std::string cmd;
        for (int i = 2; i < argc; ++i)
            cmd += (i > 2 ? " " : "") + std::string(argv[i]);
        static const char* kCmds[] = {"nc", "ambient", "off", "cycle", "cinema", "ping", "status", "stop", "quit"};
        bool ok = cmd.rfind("set ", 0) == 0;
        for (const char* c : kCmds)
            ok |= cmd == c;
        if (!ok)
        {
            fprintf(stderr, "usage: sonyxmctl client <nc|ambient|off|cycle|cinema|ping|status|stop|set KEY VALUE>\n");
            return 2;
        }
        return runClient(cmd);
    }

    // One-shot path (connect, apply, disconnect) - still used for `list` and for
    // direct `open -W sonyxmctl.app --args ...` invocations.
    bool isList = !strcmp(mode, "list");
    bool isNc = !strcmp(mode, "nc");
    bool isAmb = !strcmp(mode, "ambient");
    bool isOff = !strcmp(mode, "off");
    bool isCycle = !strcmp(mode, "cycle");
    bool isCinema = !strcmp(mode, "cinema");
    if (!isList && !isNc && !isAmb && !isOff && !isCycle && !isCinema)
    {
        fprintf(stderr,
                "usage: sonyxmctl <nc|ambient|off|cycle|cinema|list> [target]\n"
                "  target: classic MAC (AA:BB:..) or BLE name; also $SONYXMCTL_DEVICE.\n"
                "  Run `sonyxmctl list` to find your headphones' MAC.\n");
        return 2;
    }

    // Classic RFCOMM is the reliable transport. The BLE (GATT) backend is
    // experimental: most Sony devices only expose the Tandem control service
    // over BLE when LE Audio mode is active.
    const char* target = argc > 2 ? argv[2] : getenv("SONYXMCTL_DEVICE");
    bool classic = target && strchr(target, ':') != nullptr;

    MDRConnection* conn = (classic || isList)
        ? mdrConnectionMacOSGet(mdrConnectionMacOSCreate())
        : mdrConnectionMacOSBLEGet(mdrConnectionMacOSBLECreate());
    const char* serviceUUID = classic ? classicServiceUUID() : MDR_BLE_SERVICE_UUID_TANDEM_OVER_BLE_HPC;

    if (isList)
    {
        MDRDeviceInfo* devices = nullptr;
        int count = 0;
        mdrConnectionGetDevicesList(conn, &devices, &count);
        for (int i = 0; i < count; ++i)
            printf("%s\t%s\n", devices[i].szDeviceMacAddress, devices[i].szDeviceName);
        mdrConnectionFreeDevicesList(conn, &devices);
        return 0;
    }

    if (!target)
    {
        fprintf(stderr, "error: no target given (arg or $SONYXMCTL_DEVICE). Try `sonyxmctl list`.\n");
        return 2;
    }

    std::optional<mdr::MDRHeadphones> hp;
    std::string err;
    if (!connectInit(conn, target, serviceUUID, hp, err))
    {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }

    std::string resp;
    bool ok = applyMode(*hp, conn, mode, resp);
    mdrConnectionDisconnect(conn);
    if (!ok)
    {
        fprintf(stderr, "%s\n", resp.c_str());
        return 1;
    }
    printf("%s\n", resp.c_str());
    return 0;
}
