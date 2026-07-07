#pragma once
#include <mdr-c/Connection.h>

typedef struct MDRConnectionMacOSBLE MDRConnectionMacOSBLE;

#ifdef __cplusplus
extern "C" {
#endif
MDRConnectionMacOSBLE* mdrConnectionMacOSBLECreate();
MDRConnection* mdrConnectionMacOSBLEGet(MDRConnectionMacOSBLE*);
void mdrConnectionMacOSBLEDestroy(MDRConnectionMacOSBLE*);
#ifdef __cplusplus
}
#endif
