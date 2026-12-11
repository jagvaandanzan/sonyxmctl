#include "Client.h"

#include <cstdlib>
#include <cstring>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

std::string socketPath()
{
    if (const char* s = getenv("SONYXMCTL_SOCK"); s && *s)
        return s;
    if (const char* home = getenv("HOME"); home && *home)
        return std::string(home) + "/.sonyxmctl.sock";
    return "/tmp/sonyxmctl.sock";
}

int clientRequest(const std::string& cmd, std::string& resp, int timeoutSec)
{
    resp.clear();
    std::string path = socketPath();
    sockaddr_un addr{};
    if (path.size() >= sizeof(addr.sun_path))
        return 3;
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, path.c_str(), sizeof(addr.sun_path) - 1);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0)
        return 3;
    // A command may trigger a fresh Bluetooth connect+init in the daemon.
    timeval tv{timeoutSec, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    if (connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0)
    {
        close(fd);
        return 3;
    }

    std::string line = cmd + "\n";
    if (write(fd, line.data(), line.size()) < 0)
    {
        close(fd);
        return 3;
    }

    char buf[512];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0)
        resp.append(buf, static_cast<size_t>(n));
    close(fd);

    while (!resp.empty() && (resp.back() == '\n' || resp.back() == '\r'))
        resp.pop_back();
    if (resp.empty())
    {
        resp = "error: no response from daemon";
        return 1;
    }
    return resp.rfind("error:", 0) == 0 ? 1 : 0;
}
