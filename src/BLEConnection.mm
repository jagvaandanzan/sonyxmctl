// CoreBluetooth MDRConnection backend.
// Classic RFCOMM via IOBluetooth is broken for third-party processes on macOS 26
// (bluetoothd "handleSetPeerState, invalid peer"), so we speak the same MDR
// protocol over the BLE GATT service instead.
//
// Sony exposes services in the 5B833Exx-6BC7-4802-8E9A-723CECA4BD8F family;
// the exact xx varies by device generation (E20 on XM5/Windows, E26 on WH-1000XM6).
// We match the requested UUID exactly if present, otherwise fall back to any
// 5B833Exx service carrying a write + notify characteristic pair.
#import <CoreBluetooth/CoreBluetooth.h>
#include <mutex>

#include <mdr-c/Connection.h>
#include "BLEConnection.h"

static NSString* const kSonyServicePrefix = @"5B833E";

// Overridable for protocol archaeology: the XM6 exposes several write/notify pairs.
static NSString* PreferredWriteChar() {
    const char* env = getenv("SONYXMCTL_WRITE_CHAR");
    return env ? [NSString stringWithUTF8String:env].uppercaseString : @"5B833C11-6BC7-4802-8E9A-723CECA4BD8F";
}
static NSString* PreferredNotifyChar() {
    const char* env = getenv("SONYXMCTL_NOTIFY_CHAR");
    return env ? [NSString stringWithUTF8String:env].uppercaseString : @"5B833C13-6BC7-4802-8E9A-723CECA4BD8F";
}
static BOOL Debug() { return getenv("SONYXMCTL_DEBUG") != nullptr; }

@interface MDRBLEDelegate : NSObject <CBCentralManagerDelegate, CBPeripheralDelegate>
@property(nonatomic, strong) CBCentralManager* mgr;
@property(nonatomic, strong) CBPeripheral* peripheral;
@property(nonatomic, strong) CBCharacteristic* writeChar;
@property(nonatomic, strong) CBCharacteristic* notifyChar;
@property(nonatomic, strong) NSString* targetName;
@property(nonatomic, strong) NSString* serviceUUID;
@property(nonatomic, strong) NSString* lastError;
@property(nonatomic, assign) BOOL isConnected;
@property(nonatomic, assign) BOOL isConnecting;
@property(nonatomic, assign) int pendingServices;
- (void)appendData:(NSData*)data;
- (NSData*)readData:(NSUInteger)maxLength;
@end

@implementation MDRBLEDelegate {
    NSMutableData* _buffer;
    std::mutex _bufferMutex;
}

- (instancetype)init {
    if ((self = [super init]))
        _buffer = [NSMutableData data];
    return self;
}

- (void)appendData:(NSData*)data {
    std::lock_guard<std::mutex> lock(_bufferMutex);
    [_buffer appendData:data];
}

- (NSData*)readData:(NSUInteger)maxLength {
    std::lock_guard<std::mutex> lock(_bufferMutex);
    if (_buffer.length == 0)
        return nil;
    NSUInteger len = MIN(maxLength, _buffer.length);
    NSData* sub = [_buffer subdataWithRange:NSMakeRange(0, len)];
    [_buffer replaceBytesInRange:NSMakeRange(0, len) withBytes:NULL length:0];
    return sub;
}

- (void)fail:(NSString*)error {
    self.lastError = error;
    self.isConnecting = NO;
    self.isConnected = NO;
}

- (void)centralManagerDidUpdateState:(CBCentralManager*)central {
    if (!self.isConnecting)
        return;
    if (central.state == CBManagerStatePoweredOn)
        [central scanForPeripheralsWithServices:nil options:nil];
    else if (central.state == CBManagerStateUnauthorized || central.state == CBManagerStateUnsupported)
        [self fail:@"Bluetooth unavailable or unauthorized"];
}

- (void)centralManager:(CBCentralManager*)central
    didDiscoverPeripheral:(CBPeripheral*)p
        advertisementData:(NSDictionary*)ad
                     RSSI:(NSNumber*)rssi {
    NSString* name = p.name ?: ad[CBAdvertisementDataLocalNameKey];
    if (self.peripheral || !name || ![name isEqualToString:self.targetName])
        return;
    self.peripheral = p;
    p.delegate = self;
    [central stopScan];
    [central connectPeripheral:p options:nil];
}

- (void)centralManager:(CBCentralManager*)central didConnectPeripheral:(CBPeripheral*)p {
    [p discoverServices:nil];
}

- (void)centralManager:(CBCentralManager*)central
    didFailToConnectPeripheral:(CBPeripheral*)p
                         error:(NSError*)e {
    [self fail:e.localizedDescription ?: @"BLE connect failed"];
}

- (void)centralManager:(CBCentralManager*)central
    didDisconnectPeripheral:(CBPeripheral*)p
                      error:(NSError*)e {
    if (!self.lastError)
        self.lastError = e ? e.localizedDescription : @"Connection closed by remote";
    self.isConnected = NO;
    self.isConnecting = NO;
}

- (void)peripheral:(CBPeripheral*)p didDiscoverServices:(NSError*)e {
    if (e || p.services.count == 0)
        return [self fail:e.localizedDescription ?: @"no GATT services"];
    self.pendingServices = (int)p.services.count;
    for (CBService* s in p.services)
        [p discoverCharacteristics:nil forService:s];
}

// Exact UUID match beats prefix match; within a service prefer the C11/C13 pair.
- (int)scoreService:(CBService*)s write:(CBCharacteristic**)w notify:(CBCharacteristic**)n {
    *w = nil, *n = nil;
    for (CBCharacteristic* c in s.characteristics) {
        if ((c.properties & (CBCharacteristicPropertyWrite | CBCharacteristicPropertyWriteWithoutResponse)) &&
            (!*w || [c.UUID.UUIDString isEqualToString:PreferredWriteChar()]))
            *w = c;
        if ((c.properties & (CBCharacteristicPropertyNotify | CBCharacteristicPropertyIndicate)) &&
            (!*n || [c.UUID.UUIDString isEqualToString:PreferredNotifyChar()]))
            *n = c;
    }
    if (!*w || !*n)
        return 0;
    if ([s.UUID.UUIDString caseInsensitiveCompare:self.serviceUUID] == NSOrderedSame)
        return 2;
    if ([s.UUID.UUIDString hasPrefix:kSonyServicePrefix])
        return 1;
    return 0;
}

- (void)peripheral:(CBPeripheral*)p didDiscoverCharacteristicsForService:(CBService*)s error:(NSError*)e {
    if (--self.pendingServices > 0)
        return;
    int bestScore = 0;
    CBCharacteristic *bestW = nil, *bestN = nil;
    for (CBService* svc in p.services) {
        CBCharacteristic *w, *n;
        int score = [self scoreService:svc write:&w notify:&n];
        if (score > bestScore)
            bestScore = score, bestW = w, bestN = n;
    }
    if (!bestScore)
        return [self fail:@"no Sony MDR GATT service found"];
    self.writeChar = bestW;
    self.notifyChar = bestN;
    if (Debug())
        NSLog(@"[ble] svc=%@ write=%@ notify=%@", bestW.service.UUID, bestW.UUID, bestN.UUID);
    [p setNotifyValue:YES forCharacteristic:bestN];
}

- (void)peripheral:(CBPeripheral*)p
    didWriteValueForCharacteristic:(CBCharacteristic*)c
                             error:(NSError*)e {
    if (e)
        NSLog(@"[ble] WRITE FAILED on %@: %@", c.UUID, e);
    else if (Debug())
        NSLog(@"[ble] write ok on %@", c.UUID);
}

- (void)peripheral:(CBPeripheral*)p
    didUpdateNotificationStateForCharacteristic:(CBCharacteristic*)c
                                          error:(NSError*)e {
    if (e)
        return [self fail:e.localizedDescription];
    self.isConnected = YES;
    self.isConnecting = NO;
}

- (void)peripheral:(CBPeripheral*)p
    didUpdateValueForCharacteristic:(CBCharacteristic*)c
                              error:(NSError*)e {
    if (Debug())
        NSLog(@"[ble] notify %@ %lub err=%@ data=%@", c.UUID, (unsigned long)c.value.length, e, c.value);
    if (!e && c.value)
        [self appendData:c.value];
}
@end

struct MDRConnectionMacOSBLE {
    MDRConnection mdrConn;
    MDRBLEDelegate* delegate;

    MDRConnectionMacOSBLE() {
        delegate = [MDRBLEDelegate new];
        mdrConn = {
            .user = this,
            .connect = Connect,
            .disconnect = Disconnect,
            .recv = Recv,
            .send = Send,
            .poll = Poll,
            .getDevicesList = GetDevicesList,
            .freeDevicesList = FreeDevicesList,
            .getLastError = GetLastError,
        };
    }

    ~MDRConnectionMacOSBLE() {
        Disconnect(this);
        delegate = nil;
    }

    // "macAddress" carries the BLE local name here (CoreBluetooth hides MACs).
    static int Connect(void* user, const char* macAddress, const char* serviceUUID) {
        auto* self = static_cast<MDRConnectionMacOSBLE*>(user);
        @autoreleasepool {
            auto* d = self->delegate;
            d.targetName = [NSString stringWithUTF8String:macAddress];
            d.serviceUUID = [NSString stringWithUTF8String:serviceUUID];
            d.isConnecting = YES;
            d.lastError = nil;
            if (!d.mgr)
                d.mgr = [[CBCentralManager alloc] initWithDelegate:d queue:nil];
            else if (d.mgr.state == CBManagerStatePoweredOn)
                [d.mgr scanForPeripheralsWithServices:nil options:nil];
            return MDR_RESULT_INPROGRESS;
        }
    }

    static void Disconnect(void* user) {
        auto* self = static_cast<MDRConnectionMacOSBLE*>(user);
        @autoreleasepool {
            auto* d = self->delegate;
            [d.mgr stopScan];
            if (d.peripheral)
                [d.mgr cancelPeripheralConnection:d.peripheral];
            d.peripheral = nil;
            d.isConnected = NO;
            d.isConnecting = NO;
        }
    }

    static int Recv(void* user, char* dst, int size, int* pReceived) {
        auto* self = static_cast<MDRConnectionMacOSBLE*>(user);
        @autoreleasepool {
            if (!self->delegate.isConnected)
                return MDR_RESULT_ERROR_NO_CONNECTION;
            NSData* data = [self->delegate readData:size];
            if (data && data.length > 0) {
                memcpy(dst, data.bytes, data.length);
                *pReceived = (int)data.length;
                return MDR_RESULT_OK;
            }
            return MDR_RESULT_INPROGRESS;
        }
    }

    static int Send(void* user, const char* src, int size, int* pSent) {
        auto* self = static_cast<MDRConnectionMacOSBLE*>(user);
        @autoreleasepool {
            auto* d = self->delegate;
            if (!d.isConnected)
                return MDR_RESULT_ERROR_NO_CONNECTION;
            BOOL noResp = (d.writeChar.properties & CBCharacteristicPropertyWriteWithoutResponse) != 0;
            CBCharacteristicWriteType type =
                noResp ? CBCharacteristicWriteWithoutResponse : CBCharacteristicWriteWithResponse;
            NSUInteger mtu = [d.peripheral maximumWriteValueLengthForType:type];
            for (int off = 0; off < size; off += (int)mtu) {
                NSUInteger len = MIN((NSUInteger)(size - off), mtu);
                [d.peripheral writeValue:[NSData dataWithBytes:src + off length:len]
                       forCharacteristic:d.writeChar
                                    type:type];
            }
            *pSent = size;
            return MDR_RESULT_OK;
        }
    }

    static int Poll(void* user, int timeout) {
        auto* self = static_cast<MDRConnectionMacOSBLE*>(user);
        @autoreleasepool {
            if (timeout < 0)
                timeout = 1000;
            double seconds = timeout / 1000.0;
            if (seconds <= 0)
                seconds = 0.0001;
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
            auto* d = self->delegate;
            if (d.lastError && !d.isConnected && !d.isConnecting)
                return MDR_RESULT_ERROR_NET;
            if (d.isConnected)
                return MDR_RESULT_OK;
            if (d.isConnecting)
                return MDR_RESULT_INPROGRESS;
            return MDR_RESULT_ERROR_NET;
        }
    }

    // ponytail: BLE list would need a timed scan; mdrctl only lists classic devices.
    static int GetDevicesList(void* user, MDRDeviceInfo** ppList, int* pCount) {
        *ppList = nullptr;
        *pCount = 0;
        return MDR_RESULT_OK;
    }

    static int FreeDevicesList(void* user, MDRDeviceInfo** ppList) {
        return MDR_RESULT_OK;
    }

    static const char* GetLastError(void* user) {
        auto* self = static_cast<MDRConnectionMacOSBLE*>(user);
        return self->delegate.lastError ? self->delegate.lastError.UTF8String : "";
    }
};

extern "C" {
MDRConnectionMacOSBLE* mdrConnectionMacOSBLECreate() {
    return new MDRConnectionMacOSBLE();
}
MDRConnection* mdrConnectionMacOSBLEGet(MDRConnectionMacOSBLE* conn) {
    return &conn->mdrConn;
}
void mdrConnectionMacOSBLEDestroy(MDRConnectionMacOSBLE* conn) {
    delete conn;
}
}
