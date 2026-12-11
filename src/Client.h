#pragma once
// Unix-socket client for the sonyxmctl daemon. Shared by the CLI `client` mode
// and the menu bar GUI (which never touches Bluetooth itself).
#include <string>

// Where the daemon listens. $SONYXMCTL_SOCK, else ~/.sonyxmctl.sock.
std::string socketPath();

// Send one command line, read the whole reply into `resp` (trailing newlines
// stripped). Returns 0 = ok, 1 = daemon replied "error: ...",
// 3 = no daemon reachable (or it went away before replying).
int clientRequest(const std::string& cmd, std::string& resp, int timeoutSec = 30);
