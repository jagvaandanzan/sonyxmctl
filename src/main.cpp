// sonyxmctl - set Sony headphone listening mode from the command line / a hotkey.
// Usage: sonyxmctl <nc|ambient|off|cycle|list> [target]
//   target: classic Bluetooth MAC (AA:BB:..) or BLE device name; also $SONYXMCTL_DEVICE.
//
// IMPORTANT: on macOS 26+ this must run as a LaunchServices app to use classic
// Bluetooth: `open -W sonyxmctl.app --args cycle AA:BB:CC:DD:EE:FF`.
// (`list` works fine from a terminal.)
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#include <mdr-c/Connection.h>
#include <mdr-c/Platform/PlatformMacOS.h>
#include <mdr/Headphones.hpp>

#include "BLEConnection.h"

using Clock = std::chrono::steady_clock;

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

int main(int argc, char** argv)
{
    const char* mode = argc > 1 ? argv[1] : "";
    bool isList = !strcmp(mode, "list");
    bool isNc = !strcmp(mode, "nc");
    bool isAmb = !strcmp(mode, "ambient");
    bool isOff = !strcmp(mode, "off");
    bool isCycle = !strcmp(mode, "cycle");
    if (!isList && !isNc && !isAmb && !isOff && !isCycle)
    {
        fprintf(stderr,
                "usage: sonyxmctl <nc|ambient|off|cycle|list> [target]\n"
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
    const char* serviceUUID = classic ? MDR_SERVICE_UUID_XM5 : MDR_BLE_SERVICE_UUID_TANDEM_OVER_BLE_HPC;
    if (const char* env = getenv("SONYXMCTL_SERVICE"))
        serviceUUID = env;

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

    if (int res = mdrConnectionConnect(conn, target, serviceUUID);
        res != MDR_RESULT_OK && res != MDR_RESULT_INPROGRESS)
    {
        fprintf(stderr, "error: connect failed: %s\n", mdrConnectionGetLastError(conn));
        return 1;
    }
    {
        auto start = Clock::now();
        int res;
        while ((res = mdrConnectionPoll(conn, 100)) != MDR_RESULT_OK)
        {
            if (res != MDR_RESULT_INPROGRESS && res != MDR_RESULT_ERROR_TIMEOUT)
            {
                fprintf(stderr, "error: connect failed: %s\n", mdrConnectionGetLastError(conn));
                return 1;
            }
            if (std::chrono::duration_cast<std::chrono::seconds>(Clock::now() - start).count() > 15)
            {
                fprintf(stderr, "error: connect timed out\n");
                return 1;
            }
        }
    }

    mdr::MDRHeadphones hp(conn);
    if (hp.Invoke(hp.RequestInitV2()) != MDR_RESULT_OK || pump(hp, conn, MDR_HEADPHONES_TASK_INIT_OK, 10000))
        return 1;

    using enum mdr::v2::t1::NcAsmMode;
    if (isCycle) // nc -> ambient -> off -> nc, like the headphone's own button
    {
        if (!hp.mNcAsmEnabled.current)
            isNc = true;
        else if (hp.mNcAsmMode.current == NC)
            isAmb = true;
        else
            isOff = true;
        mode = isNc ? "nc" : isAmb ? "ambient" : "off";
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
        printf("already %s\n", mode);
        mdrConnectionDisconnect(conn);
        return 0;
    }
    if (hp.Invoke(hp.RequestCommitV2()) != MDR_RESULT_OK || pump(hp, conn, MDR_HEADPHONES_TASK_COMMIT_OK, 10000))
        return 1;

    printf("%s\n", mode);
    mdrConnectionDisconnect(conn);
    return 0;
}
