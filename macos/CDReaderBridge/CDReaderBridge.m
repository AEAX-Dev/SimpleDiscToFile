//
//  CDReaderBridge.m
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

#import "CDReaderBridge.h"
#import <IOKit/IOKitLib.h>
#import <IOKit/IOCFPlugIn.h>
#import <IOKit/scsi/SCSITaskLib.h>
#import <IOKit/storage/IOCDMediaBSDClient.h>
#import <sys/ioctl.h>
#import <sys/disk.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>
#import <stdatomic.h>

@implementation OpticalDriveInfo
@end

@implementation PregapScanResult
@end

@implementation DriveCommandFailure

// 開発用コンソール (NSLog) にだけ出す
- (NSString *)description {
    return [NSString stringWithFormat:@"stage=%ld, kr=0x%08x, status=0x%02x, sense=%02x/%02x/%02x, transferred=%llu/%u",
            (long)self.stage, self.resultCode, self.scsiStatus, self.senseKey, self.asc, self.ascq, self.transferredBytes, self.expectedBytes];
}

@end

@implementation ExclusiveSessionFailure
@end

@implementation DriveServiceNode
@end

@implementation DriveDetails
@end

@implementation TOCFormatEvidence
@end

@implementation QFormatEvidence
@end

@implementation QSubchannelSample
@end

@implementation QReadFailure
@end

static DriveCommandFailure *makeCommandFailure(DriveCommandFailureStage stage, kern_return_t kr) {
    DriveCommandFailure *failure = [[DriveCommandFailure alloc] init];
    failure.stage = stage;
    failure.resultCode = (uint32_t)kr;
    return failure;
}

static DriveCommandFailure *makeExecuteFailure(kern_return_t kr, SCSITaskStatus status, const SCSI_Sense_Data *sense) {
    DriveCommandFailure *failure = makeCommandFailure(DriveCommandFailureStageExecute, kr);
    failure.scsiStatus = (uint8_t)status;
    failure.senseKey = sense->SENSE_KEY & 0x0F;
    failure.asc = sense->ADDITIONAL_SENSE_CODE;
    failure.ascq = sense->ADDITIONAL_SENSE_CODE_QUALIFIER;
    return failure;
}

static QSubchannelSample *makeQSample(uint32_t lba, NSData *data) {
    QSubchannelSample *sample = [[QSubchannelSample alloc] init];
    sample.lba = lba;
    sample.data = data;
    return sample;
}

@implementation CDReaderBridge {
    int _fd;
    QScanMode _activeScanMode;
    QScanMode _firstTrackScanMode;    // トラック1付近で実際に読めた方式
    QScanMode _newlySelectedScanMode; // 前回のギャップ解析より後に選んだ方式
    BOOL _isQFormatNewlyDetermined;        // 前回のギャップ解析より後に値の形式が決まったか
    NSMutableArray<QReadFailure *> *_qReadFailures;
    NSData *_lastQData;
    uint8_t _currentScanningTrack;
    NSString *_bsdName;
    BOOL _qFormatDetermined;
    BOOL _qIsBCD;
    
    // 排他セッション用
    NSRecursiveLock *_exclusiveLock;
    IOCFPlugInInterface **_plugInInterface;
    SCSITaskDeviceInterface **_taskDeviceInterface;
    MMCDeviceInterface **_mmcInterface;
    _Atomic(BOOL) _isInExclusiveSession;
    
    // メディア挿抜・ドライブ接続監視用
    IONotificationPortRef _notifyPort;
    io_iterator_t _mediaAddedIter;
    io_iterator_t _mediaRemovedIter;
    io_iterator_t _driveAddedIters[3];
    io_iterator_t _driveRemovedIters[3];
    void (^_onMediaInserted)(void);
    void (^_onMediaEjected)(void);
    void (^_onDriveChanged)(void);
}

static void cdMediaAddedCallback(void *refcon, io_iterator_t iterator) {
    BOOL hadItem = NO;
    io_object_t service;
    while ((service = IOIteratorNext(iterator))) {
        hadItem = YES;
        IOObjectRelease(service);
    }
    if (!hadItem) return;
    CDReaderBridge *bridge = (__bridge CDReaderBridge *)refcon;
    if (bridge && bridge->_onMediaInserted) {
        bridge->_onMediaInserted();
    }
}

static void cdMediaRemovedCallback(void *refcon, io_iterator_t iterator) {
    BOOL hadItem = NO;
    io_object_t service;
    while ((service = IOIteratorNext(iterator))) {
        hadItem = YES;
        IOObjectRelease(service);
    }
    if (!hadItem) return;
    CDReaderBridge *bridge = (__bridge CDReaderBridge *)refcon;
    if (bridge && bridge->_onMediaEjected) {
        bridge->_onMediaEjected();
    }
}

static void cdDriveChangedCallback(void *refcon, io_iterator_t iterator) {
    BOOL hadItem = NO;
    io_object_t service;
    while ((service = IOIteratorNext(iterator))) {
        hadItem = YES;
        IOObjectRelease(service);
    }
    if (!hadItem) return;
    CDReaderBridge *bridge = (__bridge CDReaderBridge *)refcon;
    if (bridge && bridge->_onDriveChanged) {
        bridge->_onDriveChanged();
    }
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _fd = -1;
        _exclusiveLock = [[NSRecursiveLock alloc] init];
        _plugInInterface = NULL;
        _taskDeviceInterface = NULL;
        _mmcInterface = NULL;
        atomic_store(&_isInExclusiveSession, NO);
        _notifyPort = NULL;
        _mediaAddedIter = IO_OBJECT_NULL;
        _mediaRemovedIter = IO_OBJECT_NULL;
        for (int i = 0; i < 3; i++) {
            _driveAddedIters[i] = IO_OBJECT_NULL;
            _driveRemovedIters[i] = IO_OBJECT_NULL;
        }
    }
    return self;
}

- (void)dealloc {
    [self stopMediaMonitoring];
    [self endExclusiveSession];
    [self closeDrive];
}

+ (NSArray<NSString *> *)findCDDrives {
    NSMutableArray *drives = [NSMutableArray array];
    
    CFDictionaryRef matchingDict = IOServiceMatching("IOCDMedia");
    if (!matchingDict) return drives;
    
    io_iterator_t iter;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, matchingDict, &iter);
    if (kr != KERN_SUCCESS) return drives;
    
    io_object_t service;
    while ((service = IOIteratorNext(iter))) {
        CFTypeRef bsdNameRef = IORegistryEntryCreateCFProperty(service, CFSTR(kIOBSDNameKey), kCFAllocatorDefault, 0);
        if (bsdNameRef) {
            [drives addObject:(__bridge NSString *)bsdNameRef];
            CFRelease(bsdNameRef);
        }
        IOObjectRelease(service);
    }
    IOObjectRelease(iter);
    
    return drives;
}

+ (NSArray<OpticalDriveInfo *> *)findOpticalDrives {
    NSMutableArray<OpticalDriveInfo *> *drives = [NSMutableArray array];
    NSMutableSet<NSNumber *> *seenEntryIDs = [NSMutableSet set];
    
    const char *serviceClasses[] = { "IOCompactDiscServices", "IODVDServices", "IOBDServices" };
    for (size_t i = 0; i < sizeof(serviceClasses) / sizeof(serviceClasses[0]); i++) {
        CFDictionaryRef matchingDict = IOServiceMatching(serviceClasses[i]);
        if (!matchingDict) continue;
        
        io_iterator_t iter = IO_OBJECT_NULL;
        kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, matchingDict, &iter);
        if (kr != KERN_SUCCESS) continue;
        
        io_object_t service;
        while ((service = IOIteratorNext(iter))) {
            uint64_t entryID = 0;
            if (IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS) {
                if ([seenEntryIDs containsObject:@(entryID)]) {
                    IOObjectRelease(service);
                    continue;
                }
                [seenEntryIDs addObject:@(entryID)];
            }
            
            NSString *vendor = nil;
            NSString *product = nil;
            
            CFTypeRef vendorRef = IORegistryEntrySearchCFProperty(service, kIOServicePlane, CFSTR("Vendor Identification"), kCFAllocatorDefault, kIORegistryIterateRecursively | kIORegistryIterateParents);
            if (vendorRef) {
                if (CFGetTypeID(vendorRef) == CFStringGetTypeID()) {
                    vendor = [(__bridge NSString *)vendorRef stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                }
                CFRelease(vendorRef);
            }
            
            CFTypeRef productRef = IORegistryEntrySearchCFProperty(service, kIOServicePlane, CFSTR("Product Identification"), kCFAllocatorDefault, kIORegistryIterateRecursively | kIORegistryIterateParents);
            if (productRef) {
                if (CFGetTypeID(productRef) == CFStringGetTypeID()) {
                    product = [(__bridge NSString *)productRef stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                }
                CFRelease(productRef);
            }
            
            if (vendor.length == 0 && product.length == 0) {
                CFTypeRef devCharsRef = IORegistryEntrySearchCFProperty(service, kIOServicePlane, CFSTR("Device Characteristics"), kCFAllocatorDefault, kIORegistryIterateRecursively | kIORegistryIterateParents);
                if (devCharsRef) {
                    if (CFGetTypeID(devCharsRef) == CFDictionaryGetTypeID()) {
                        NSDictionary *dict = (__bridge NSDictionary *)devCharsRef;
                        id v = dict[@"Vendor Name"];
                        id p = dict[@"Product Name"];
                        if ([v isKindOfClass:[NSString class]]) {
                            vendor = [(NSString *)v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                        }
                        if ([p isKindOfClass:[NSString class]]) {
                            product = [(NSString *)p stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                        }
                    }
                    CFRelease(devCharsRef);
                }
            }
            
            // 配下に挿入中の IOCDMedia があるか探索して BSD 名を取得する
            NSString *bsdName = nil;
            io_iterator_t childIter = IO_OBJECT_NULL;
            if (IORegistryEntryCreateIterator(service, kIOServicePlane, kIORegistryIterateRecursively, &childIter) == KERN_SUCCESS) {
                io_object_t child;
                while ((child = IOIteratorNext(childIter))) {
                    if (IOObjectConformsTo(child, "IOCDMedia")) {
                        CFTypeRef bsdNameRef = IORegistryEntryCreateCFProperty(child, CFSTR(kIOBSDNameKey), kCFAllocatorDefault, 0);
                        if (bsdNameRef) {
                            if (CFGetTypeID(bsdNameRef) == CFStringGetTypeID()) {
                                bsdName = [(__bridge NSString *)bsdNameRef copy];
                            }
                            CFRelease(bsdNameRef);
                        }
                        IOObjectRelease(child);
                        if (bsdName.length > 0) {
                            break;
                        }
                    } else {
                        IOObjectRelease(child);
                    }
                }
                IOObjectRelease(childIter);
            }
            
            OpticalDriveInfo *info = [[OpticalDriveInfo alloc] init];
            info.registryEntryID = entryID;
            info.vendor = vendor ?: @"";
            info.product = product ?: @"";
            info.bsdName = bsdName;
            [drives addObject:info];
            
            IOObjectRelease(service);
        }
        IOObjectRelease(iter);
    }
    
    [drives sortUsingComparator:^NSComparisonResult(OpticalDriveInfo *a, OpticalDriveInfo *b) {
        if (a.registryEntryID < b.registryEntryID) return NSOrderedAscending;
        if (a.registryEntryID > b.registryEntryID) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    
    return drives;
}

- (void)startMediaMonitoringWithInsertHandler:(void (^)(void))onInsert
                                 ejectHandler:(void (^)(void))onEject
                           driveChangeHandler:(void (^)(void))onDriveChange {
    [self stopMediaMonitoring];
    
    _onMediaInserted = [onInsert copy];
    _onMediaEjected = [onEject copy];
    _onDriveChanged = [onDriveChange copy];
    
    _notifyPort = IONotificationPortCreate(kIOMainPortDefault);
    if (!_notifyPort) {
        NSLog(@"[CDReaderBridge] Failed to create IONotificationPort");
        return;
    }
    IONotificationPortSetDispatchQueue(_notifyPort, dispatch_get_main_queue());
    
    // 1. IOCDMedia 挿入監視
    CFMutableDictionaryRef mediaAddMatch = IOServiceMatching("IOCDMedia");
    if (mediaAddMatch) {
        kern_return_t kr = IOServiceAddMatchingNotification(_notifyPort,
                                                            kIOFirstMatchNotification,
                                                            mediaAddMatch,
                                                            cdMediaAddedCallback,
                                                            (__bridge void *)self,
                                                            &_mediaAddedIter);
        if (kr == KERN_SUCCESS) {
            io_object_t service;
            while ((service = IOIteratorNext(_mediaAddedIter))) {
                IOObjectRelease(service);
            }
        }
    }
    
    // 2. IOCDMedia 取り出し監視
    CFMutableDictionaryRef mediaRemoveMatch = IOServiceMatching("IOCDMedia");
    if (mediaRemoveMatch) {
        kern_return_t kr = IOServiceAddMatchingNotification(_notifyPort,
                                                            kIOTerminatedNotification,
                                                            mediaRemoveMatch,
                                                            cdMediaRemovedCallback,
                                                            (__bridge void *)self,
                                                            &_mediaRemovedIter);
        if (kr == KERN_SUCCESS) {
            io_object_t service;
            while ((service = IOIteratorNext(_mediaRemovedIter))) {
                IOObjectRelease(service);
            }
        }
    }
    
    // 3. 光学ドライブ接続/切断監視 (CD / DVD / BD すべて対象)
    const char *driveClasses[3] = { "IOCompactDiscServices", "IODVDServices", "IOBDServices" };
    for (int i = 0; i < 3; i++) {
        CFMutableDictionaryRef driveAddMatch = IOServiceMatching(driveClasses[i]);
        if (driveAddMatch) {
            kern_return_t kr = IOServiceAddMatchingNotification(_notifyPort,
                                                                kIOFirstMatchNotification,
                                                                driveAddMatch,
                                                                cdDriveChangedCallback,
                                                                (__bridge void *)self,
                                                                &_driveAddedIters[i]);
            if (kr == KERN_SUCCESS) {
                io_object_t service;
                while ((service = IOIteratorNext(_driveAddedIters[i]))) {
                    IOObjectRelease(service);
                }
            }
        }
        
        CFMutableDictionaryRef driveRemoveMatch = IOServiceMatching(driveClasses[i]);
        if (driveRemoveMatch) {
            kern_return_t kr = IOServiceAddMatchingNotification(_notifyPort,
                                                                kIOTerminatedNotification,
                                                                driveRemoveMatch,
                                                                cdDriveChangedCallback,
                                                                (__bridge void *)self,
                                                                &_driveRemovedIters[i]);
            if (kr == KERN_SUCCESS) {
                io_object_t service;
                while ((service = IOIteratorNext(_driveRemovedIters[i]))) {
                    IOObjectRelease(service);
                }
            }
        }
    }
}

- (void)stopMediaMonitoring {
    _onMediaInserted = nil;
    _onMediaEjected = nil;
    _onDriveChanged = nil;
    
    if (_mediaAddedIter != IO_OBJECT_NULL) {
        IOObjectRelease(_mediaAddedIter);
        _mediaAddedIter = IO_OBJECT_NULL;
    }
    if (_mediaRemovedIter != IO_OBJECT_NULL) {
        IOObjectRelease(_mediaRemovedIter);
        _mediaRemovedIter = IO_OBJECT_NULL;
    }
    for (int i = 0; i < 3; i++) {
        if (_driveAddedIters[i] != IO_OBJECT_NULL) {
            IOObjectRelease(_driveAddedIters[i]);
            _driveAddedIters[i] = IO_OBJECT_NULL;
        }
        if (_driveRemovedIters[i] != IO_OBJECT_NULL) {
            IOObjectRelease(_driveRemovedIters[i]);
            _driveRemovedIters[i] = IO_OBJECT_NULL;
        }
    }
    if (_notifyPort != NULL) {
        IONotificationPortSetDispatchQueue(_notifyPort, NULL);
        IONotificationPortDestroy(_notifyPort);
        _notifyPort = NULL;
    }
}

- (void)cleanupExclusiveInterfacesLockedWithReleaseAccess:(BOOL)shouldReleaseAccess {
    if (_taskDeviceInterface) {
        if (shouldReleaseAccess) {
            (*_taskDeviceInterface)->ReleaseExclusiveAccess(_taskDeviceInterface);
        }
        (*_taskDeviceInterface)->Release(_taskDeviceInterface);
        _taskDeviceInterface = NULL;
    }
    
    if (_mmcInterface) {
        (*_mmcInterface)->Release(_mmcInterface);
        _mmcInterface = NULL;
    }
    
    if (_plugInInterface) {
        IODestroyPlugInInterface(_plugInInterface);
        _plugInInterface = NULL;
    }
    
    atomic_store(&_isInExclusiveSession, NO);
}

- (ExclusiveSessionFailure *)startExclusiveSession:(NSString *)bsdName {
    [_exclusiveLock lock];
    @try {
        if (atomic_load(&_isInExclusiveSession)) {
            NSLog(@"[CDReaderBridge] startExclusiveSession: Already in exclusive session");
            return nil;
        }
        
        // 通常のファイル記述子は閉じる
        [self closeDrive];
        
        _bsdName = [bsdName copy];
        NSMutableArray<NSString *> *parentClassNames = [NSMutableArray array];
        ExclusiveSessionFailure *(^makeFailure)(ExclusiveSessionFailureKind, uint32_t) = ^(ExclusiveSessionFailureKind kind, uint32_t code) {
            ExclusiveSessionFailure *failure = [[ExclusiveSessionFailure alloc] init];
            failure.kind = kind;
            failure.resultCode = code;
            failure.parentClassNames = parentClassNames;
            NSLog(@"[CDReaderBridge] startExclusiveSession failed: kind=%ld, code=0x%08x", (long)kind, code);
            return failure;
        };
        
        // IOKit からサービスを探索
        io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, [bsdName UTF8String]));
        if (!service) {
            return makeFailure(ExclusiveSessionFailureKindDriveNotFound, 0);
        }
        
        // 親サービスを辿って IOCompactDiscServices (MMC対応) を探す
        io_name_t className;
        io_registry_entry_t parent = 0;
        kern_return_t kr = IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent);
        IOObjectRelease(service);
        
        IOCFPlugInInterface **plugInInterface = NULL;
        SInt32 score = 0;
        CFUUIDRef mmcClientUUID = CFUUIDGetConstantUUIDWithBytes(NULL, 0x97, 0xAB, 0xCF, 0x2C, 0x23, 0xCC, 0x11, 0xD5, 0xA0, 0xE8, 0x00, 0x30, 0x65, 0x70, 0x48, 0x66);
        
        BOOL found = NO;
        while (kr == kIOReturnSuccess && parent != 0) {
            if (IOObjectGetClass(parent, className) == KERN_SUCCESS) {
                [parentClassNames addObject:@(className)];
            }
            
            if (strcmp(className, "IOCompactDiscServices") == 0 || strcmp(className, "IODVDServices") == 0 || strcmp(className, "IOBDServices") == 0) {
                kr = IOCreatePlugInInterfaceForService(parent, mmcClientUUID, kIOCFPlugInInterfaceID, &plugInInterface, &score);
                if (kr == kIOReturnSuccess && plugInInterface != NULL) {
                    found = YES;
                    IOObjectRelease(parent);
                    break;
                }
            }
            
            io_registry_entry_t nextParent = 0;
            kr = IORegistryEntryGetParentEntry(parent, kIOServicePlane, &nextParent);
            IOObjectRelease(parent);
            parent = nextParent;
        }
        
        if (parent && !found) IOObjectRelease(parent);
        
        if (!found || !plugInInterface) {
            return makeFailure(ExclusiveSessionFailureKindPlugInUnavailable, kr);
        }
        
        _plugInInterface = plugInInterface;
        
        // MMCDeviceInterfaceの取得
        CFUUIDRef mmcInterfaceUUID = CFUUIDGetConstantUUIDWithBytes(NULL, 0x1F, 0x65, 0x11, 0x06, 0x23, 0xCC, 0x11, 0xD5, 0xBB, 0xDB, 0x00, 0x30, 0x65, 0x70, 0x48, 0x66);
        HRESULT res = (*_plugInInterface)->QueryInterface(_plugInInterface, CFUUIDGetUUIDBytes(mmcInterfaceUUID), (LPVOID *)&_mmcInterface);
        if (res != S_OK || !_mmcInterface) {
            [self cleanupExclusiveInterfacesLockedWithReleaseAccess:NO];
            return makeFailure(ExclusiveSessionFailureKindMMCInterfaceUnavailable, (uint32_t)res);
        }
        
        // MMCDeviceInterfaceからSCSITaskDeviceInterfaceの取得
        _taskDeviceInterface = (*_mmcInterface)->GetSCSITaskDeviceInterface(_mmcInterface);
        if (!_taskDeviceInterface) {
            [self cleanupExclusiveInterfacesLockedWithReleaseAccess:NO];
            return makeFailure(ExclusiveSessionFailureKindTaskInterfaceUnavailable, 0);
        }
        
        // ObtainExclusiveAccess を取得 (リトライつき)
        int retry = 0;
        const int maxRetries = 20;
        NSMutableArray<NSNumber *> *accessResultCodes = [NSMutableArray array];
        kr = kIOReturnError;
        while (retry < maxRetries) {
            kr = (*_taskDeviceInterface)->ObtainExclusiveAccess(_taskDeviceInterface);
            [accessResultCodes addObject:@((uint32_t)kr)];
            if (kr == kIOReturnSuccess) {
                break;
            }
            usleep(100000); // 100ms
            retry++;
        }
        
        if (kr != kIOReturnSuccess) {
            [self cleanupExclusiveInterfacesLockedWithReleaseAccess:NO];
            ExclusiveSessionFailureKind kind = ExclusiveSessionFailureKindAccessFailed;
            if (kr == kIOReturnBusy) {
                kind = ExclusiveSessionFailureKindMediaMounted;
            } else if (kr == kIOReturnExclusiveAccess) {
                kind = ExclusiveSessionFailureKindInUse;
            } else if (kr == kIOReturnNotPermitted || kr == kIOReturnNotPrivileged) {
                kind = ExclusiveSessionFailureKindNotPermitted;
            }
            ExclusiveSessionFailure *failure = makeFailure(kind, kr);
            failure.accessResultCodes = accessResultCodes;
            failure.maxAccessAttempts = maxRetries;
            return failure;
        }
        
        atomic_store(&_isInExclusiveSession, YES);
        NSLog(@"[CDReaderBridge] startExclusiveSession: Successfully entered exclusive session.");
        return nil;
    } @finally {
        [_exclusiveLock unlock];
    }
}

- (void)endExclusiveSession {
    [_exclusiveLock lock];
    @try {
        if (!atomic_load(&_isInExclusiveSession) && !_taskDeviceInterface && !_mmcInterface && !_plugInInterface) {
            return;
        }
        
        NSLog(@"[CDReaderBridge] endExclusiveSession: Releasing exclusive access...");
        BOOL wasExclusive = atomic_load(&_isInExclusiveSession);
        if (wasExclusive && _taskDeviceInterface) {
            // 排他セッション終了前にメディア取り出しロックを必ず解除する (PREVENT ALLOW MEDIUM REMOVAL: Allow)
            [self setMediumRemovalPrevented:NO failure:NULL];
        }
        [self cleanupExclusiveInterfacesLockedWithReleaseAccess:wasExclusive];
        NSLog(@"[CDReaderBridge] endExclusiveSession: Exclusive session ended.");
    } @finally {
        [_exclusiveLock unlock];
    }
}

- (BOOL)isInExclusiveSession {
    return atomic_load(&_isInExclusiveSession);
}

- (BOOL)isExclusiveSessionUsable {
    [_exclusiveLock lock];
    @try {
        if (!atomic_load(&_isInExclusiveSession) || !_taskDeviceInterface) return NO;
        SCSITaskInterface **task = (*_taskDeviceInterface)->CreateSCSITask(_taskDeviceInterface);
        if (!task) return NO;
        (*task)->Release(task);
        return YES;
    } @finally {
        [_exclusiveLock unlock];
    }
}

- (BOOL)setMotorRunning:(BOOL)running failure:(DriveCommandFailure **)outFailure {
    [_exclusiveLock lock];
    @try {
        if (!atomic_load(&_isInExclusiveSession) || !_taskDeviceInterface) {
            if (outFailure) {
                *outFailure = makeCommandFailure(DriveCommandFailureStageNoSession, 0);
            }
            return NO;
        }
        
        SCSITaskInterface **task = (*_taskDeviceInterface)->CreateSCSITask(_taskDeviceInterface);
        if (!task) {
            if (outFailure) {
                *outFailure = makeCommandFailure(DriveCommandFailureStageCreateTask, 0);
            }
            return NO;
        }
        
        SCSICommandDescriptorBlock cdb;
        memset(&cdb, 0, sizeof(cdb));
        cdb[0] = 0x1B;                   // START STOP UNIT
        cdb[1] = 0x00;                   // IMMED = 0 (完了まで待機)
        cdb[4] = running ? 0x01 : 0x00;  // LoEj = 0, Start = 1 (起動) / 0 (停止)
        
        kern_return_t kr = (*task)->SetCommandDescriptorBlock(task, cdb, 6);
        if (kr == kIOReturnSuccess) {
            kr = (*task)->SetScatterGatherEntries(task, NULL, 0, 0, kSCSIDataTransfer_NoDataTransfer);
        }
        if (kr == kIOReturnSuccess) {
            kr = (*task)->SetTimeoutDuration(task, 15000); // 15s timeout
        }
        
        SCSITaskStatus scsiStatus = 0;
        UInt64 transferred = 0;
        SCSI_Sense_Data senseData;
        memset(&senseData, 0, sizeof(senseData));
        
        BOOL succeeded = NO;
        if (kr == kIOReturnSuccess) {
            kr = (*task)->ExecuteTaskSync(task, &senseData, &scsiStatus, &transferred);
            if (kr == kIOReturnSuccess && scsiStatus == 0x00) {
                succeeded = YES;
                NSLog(@"[CDReaderBridge] setMotorRunning:%@ succeeded.", running ? @"YES" : @"NO");
            } else {
                DriveCommandFailure *failure = makeExecuteFailure(kr, scsiStatus, &senseData);
                NSLog(@"[CDReaderBridge] START STOP UNIT failed: %@", failure);
                if (outFailure) *outFailure = failure;
            }
        } else {
            DriveCommandFailure *failure = makeCommandFailure(DriveCommandFailureStageSetUp, kr);
            NSLog(@"[CDReaderBridge] START STOP UNIT failed: %@", failure);
            if (outFailure) *outFailure = failure;
        }
        
        (*task)->Release(task);
        return succeeded;
    } @finally {
        [_exclusiveLock unlock];
    }
}

- (BOOL)setReadSpeedExclusive:(uint16_t)multiplier failure:(DriveCommandFailure **)outFailure {
    [_exclusiveLock lock];
    @try {
        if (!atomic_load(&_isInExclusiveSession) || !_taskDeviceInterface) {
            if (outFailure) {
                *outFailure = makeCommandFailure(DriveCommandFailureStageNoSession, 0);
            }
            return NO;
        }
        
        SCSITaskInterface **task = (*_taskDeviceInterface)->CreateSCSITask(_taskDeviceInterface);
        if (!task) {
            if (outFailure) {
                *outFailure = makeCommandFailure(DriveCommandFailureStageCreateTask, 0);
            }
            return NO;
        }
        
        uint16_t readSpeedKBps = 0xFFFF;
        if (multiplier > 0 && multiplier != 0xFFFF) {
            uint32_t calc = (uint32_t)multiplier * 176;
            readSpeedKBps = (calc > 0xFFFF) ? 0xFFFF : (uint16_t)calc;
        }
        
        SCSICommandDescriptorBlock cdb;
        memset(&cdb, 0, sizeof(cdb));
        cdb[0] = 0xBB; // SET CD SPEED
        cdb[1] = 0x00; // Rotational Control = CLV / default
        cdb[2] = (readSpeedKBps >> 8) & 0xFF;
        cdb[3] = readSpeedKBps & 0xFF;
        cdb[4] = 0xFF; // Write speed: max / unchanged
        cdb[5] = 0xFF;
        
        kern_return_t kr = (*task)->SetCommandDescriptorBlock(task, cdb, 12);
        if (kr == kIOReturnSuccess) {
            kr = (*task)->SetScatterGatherEntries(task, NULL, 0, 0, kSCSIDataTransfer_NoDataTransfer);
        }
        if (kr == kIOReturnSuccess) {
            kr = (*task)->SetTimeoutDuration(task, 5000);
        }
        
        SCSITaskStatus scsiStatus = 0;
        UInt64 transferred = 0;
        SCSI_Sense_Data senseData;
        memset(&senseData, 0, sizeof(senseData));
        
        BOOL succeeded = NO;
        if (kr == kIOReturnSuccess) {
            kr = (*task)->ExecuteTaskSync(task, &senseData, &scsiStatus, &transferred);
            if (kr == kIOReturnSuccess && scsiStatus == 0x00) {
                succeeded = YES;
                NSLog(@"[CDReaderBridge] setReadSpeedExclusive:%u (%u KB/s) succeeded.", multiplier, readSpeedKBps);
            } else {
                DriveCommandFailure *failure = makeExecuteFailure(kr, scsiStatus, &senseData);
                NSLog(@"[CDReaderBridge] SET CD SPEED failed: %@", failure);
                if (outFailure) *outFailure = failure;
            }
        } else {
            DriveCommandFailure *failure = makeCommandFailure(DriveCommandFailureStageSetUp, kr);
            NSLog(@"[CDReaderBridge] SET CD SPEED failed: %@", failure);
            if (outFailure) *outFailure = failure;
        }
        
        (*task)->Release(task);
        return succeeded;
    } @finally {
        [_exclusiveLock unlock];
    }
}

- (BOOL)setMediumRemovalPrevented:(BOOL)prevented failure:(DriveCommandFailure **)outFailure {
    [_exclusiveLock lock];
    @try {
        if (!atomic_load(&_isInExclusiveSession) || !_taskDeviceInterface) {
            if (outFailure) {
                *outFailure = makeCommandFailure(DriveCommandFailureStageNoSession, 0);
            }
            return NO;
        }
        
        SCSITaskInterface **task = (*_taskDeviceInterface)->CreateSCSITask(_taskDeviceInterface);
        if (!task) {
            if (outFailure) {
                *outFailure = makeCommandFailure(DriveCommandFailureStageCreateTask, 0);
            }
            return NO;
        }
        
        SCSICommandDescriptorBlock cdb;
        memset(&cdb, 0, sizeof(cdb));
        cdb[0] = 0x1E;                   // PREVENT ALLOW MEDIUM REMOVAL
        cdb[4] = prevented ? 0x01 : 0x00; // Prevent = 1 (ロック) / 0 (解除)
        
        kern_return_t kr = (*task)->SetCommandDescriptorBlock(task, cdb, 6);
        if (kr == kIOReturnSuccess) {
            kr = (*task)->SetScatterGatherEntries(task, NULL, 0, 0, kSCSIDataTransfer_NoDataTransfer);
        }
        if (kr == kIOReturnSuccess) {
            kr = (*task)->SetTimeoutDuration(task, 5000);
        }
        
        SCSITaskStatus scsiStatus = 0;
        UInt64 transferred = 0;
        SCSI_Sense_Data senseData;
        memset(&senseData, 0, sizeof(senseData));
        
        BOOL succeeded = NO;
        if (kr == kIOReturnSuccess) {
            kr = (*task)->ExecuteTaskSync(task, &senseData, &scsiStatus, &transferred);
            if (kr == kIOReturnSuccess && scsiStatus == 0x00) {
                succeeded = YES;
                NSLog(@"[CDReaderBridge] setMediumRemovalPrevented:%@ succeeded.", prevented ? @"YES" : @"NO");
            } else {
                DriveCommandFailure *failure = makeExecuteFailure(kr, scsiStatus, &senseData);
                NSLog(@"[CDReaderBridge] PREVENT ALLOW MEDIUM REMOVAL failed: %@", failure);
                if (outFailure) *outFailure = failure;
            }
        } else {
            DriveCommandFailure *failure = makeCommandFailure(DriveCommandFailureStageSetUp, kr);
            NSLog(@"[CDReaderBridge] PREVENT ALLOW MEDIUM REMOVAL failed: %@", failure);
            if (outFailure) *outFailure = failure;
        }
        
        (*task)->Release(task);
        return succeeded;
    } @finally {
        [_exclusiveLock unlock];
    }
}

- (int)pollExclusiveMediaStatus {
    [_exclusiveLock lock];
    @try {
        if (!atomic_load(&_isInExclusiveSession) || !_taskDeviceInterface) {
            return -1;
        }
        
        SCSITaskInterface **task = (*_taskDeviceInterface)->CreateSCSITask(_taskDeviceInterface);
        if (!task) {
            return -1;
        }
        
        unsigned char buf[8];
        memset(buf, 0, sizeof(buf));
        
        SCSICommandDescriptorBlock cdb;
        memset(&cdb, 0, sizeof(cdb));
        cdb[0] = 0x4A; // GET EVENT STATUS NOTIFICATION
        cdb[1] = 0x01; // Polled = 1
        cdb[4] = 0x10; // Notification Class Request: bit 4 = Media
        cdb[7] = 0x00;
        cdb[8] = sizeof(buf);
        
        SCSITaskSGElement sg;
        sg.address = (mach_vm_address_t)buf;
        sg.length = sizeof(buf);
        
        kern_return_t kr = (*task)->SetCommandDescriptorBlock(task, cdb, 10);
        if (kr == kIOReturnSuccess) {
            kr = (*task)->SetScatterGatherEntries(task, &sg, 1, sizeof(buf), kSCSIDataTransfer_FromTargetToInitiator);
        }
        if (kr == kIOReturnSuccess) {
            kr = (*task)->SetTimeoutDuration(task, 3000);
        }
        
        SCSITaskStatus scsiStatus = 0;
        UInt64 transferred = 0;
        SCSI_Sense_Data senseData;
        memset(&senseData, 0, sizeof(senseData));
        
        int result = -1;
        if (kr == kIOReturnSuccess) {
            kr = (*task)->ExecuteTaskSync(task, &senseData, &scsiStatus, &transferred);
            if (kr == kIOReturnNoDevice || kr == kIOReturnNotAttached) {
                result = 1;
            } else if (kr == kIOReturnSuccess && scsiStatus == 0x00 && transferred >= 4) {
                BOOL nea = (buf[2] & 0x80) != 0;
                uint8_t notifClass = buf[2] & 0x07;
                if (!nea && notifClass == 0x04 && transferred >= 8) {
                    uint8_t eventCode = buf[4] & 0x0F;
                    uint8_t mediaStatus = buf[5];
                    BOOL doorOpen = (mediaStatus & 0x01) != 0;
                    BOOL mediaPresent = (mediaStatus & 0x02) != 0;
                    if (doorOpen || !mediaPresent || eventCode == 0x03) {
                        result = 1; // 取り出し / トレイオープン
                    } else if (eventCode == 0x01) {
                        result = 2; // 物理イジェクトボタン押下要求 (Eject Request)
                    } else {
                        result = 0; // メディアあり
                    }
                } else {
                    result = 0;
                }
            }
        }
        
        (*task)->Release(task);
        return result;
    } @finally {
        [_exclusiveLock unlock];
    }
}

- (BOOL)ejectDriveExclusive:(DriveCommandFailure **)outFailure {
    [_exclusiveLock lock];
    @try {
        if (!atomic_load(&_isInExclusiveSession) || !_taskDeviceInterface) {
            if (outFailure) {
                *outFailure = makeCommandFailure(DriveCommandFailureStageNoSession, 0);
            }
            return NO;
        }
        
        // 念のためメディアロックを解除 (PREVENT ALLOW MEDIUM REMOVAL: 0x1E, Prevent=0)
        [self setMediumRemovalPrevented:NO failure:NULL];
        
        // START STOP UNIT (0x1B): LoEj = 1, Start = 0 (トレイオープン・イジェクト)
        SCSITaskInterface **task = (*_taskDeviceInterface)->CreateSCSITask(_taskDeviceInterface);
        if (!task) {
            if (outFailure) {
                *outFailure = makeCommandFailure(DriveCommandFailureStageCreateTask, 0);
            }
            return NO;
        }
        
        SCSICommandDescriptorBlock cdb;
        memset(&cdb, 0, sizeof(cdb));
        cdb[0] = 0x1B; // START STOP UNIT
        cdb[1] = 0x00; // IMMED = 0
        cdb[4] = 0x02; // LoEj = 1, Start = 0
        
        kern_return_t kr = (*task)->SetCommandDescriptorBlock(task, cdb, 6);
        if (kr == kIOReturnSuccess) {
            kr = (*task)->SetScatterGatherEntries(task, NULL, 0, 0, kSCSIDataTransfer_NoDataTransfer);
        }
        if (kr == kIOReturnSuccess) {
            kr = (*task)->SetTimeoutDuration(task, 15000);
        }
        
        SCSITaskStatus scsiStatus = 0;
        UInt64 transferred = 0;
        SCSI_Sense_Data senseData;
        memset(&senseData, 0, sizeof(senseData));
        
        BOOL succeeded = NO;
        if (kr == kIOReturnSuccess) {
            kr = (*task)->ExecuteTaskSync(task, &senseData, &scsiStatus, &transferred);
            if (kr == kIOReturnSuccess && scsiStatus == 0x00) {
                succeeded = YES;
                NSLog(@"[CDReaderBridge] ejectDriveExclusive succeeded.");
            } else {
                DriveCommandFailure *failure = makeExecuteFailure(kr, scsiStatus, &senseData);
                NSLog(@"[CDReaderBridge] START STOP UNIT failed: %@", failure);
                if (outFailure) *outFailure = failure;
            }
        } else {
            DriveCommandFailure *failure = makeCommandFailure(DriveCommandFailureStageSetUp, kr);
            NSLog(@"[CDReaderBridge] START STOP UNIT failed: %@", failure);
            if (outFailure) *outFailure = failure;
        }
        
        (*task)->Release(task);
        return succeeded;
    } @finally {
        [_exclusiveLock unlock];
    }
}

- (BOOL)checkC2Support {
    [_exclusiveLock lock];
    @try {
        if (!atomic_load(&_isInExclusiveSession) || !_taskDeviceInterface) {
            NSLog(@"[CDReaderBridge] checkC2Support: Device interface not valid");
            return NO;
        }
        
        unsigned char modeBuffer[64];
        memset(modeBuffer, 0, sizeof(modeBuffer));
        
        SCSITaskInterface **senseTask = (*_taskDeviceInterface)->CreateSCSITask(_taskDeviceInterface);
        if (!senseTask) {
            NSLog(@"[CDReaderBridge] checkC2Support: Failed to create SCSITask");
            return NO;
        }
        
        SCSICommandDescriptorBlock senseCdb;
        memset(&senseCdb, 0, sizeof(senseCdb));
        senseCdb[0] = 0x5A; // MODE SENSE 10
        senseCdb[1] = 0x08; // DBD = 1 (Disable Block Descriptors)
        senseCdb[2] = 0x2A; // Page Code: 0x2A (Capabilities and Mechanical Status Page)
        senseCdb[7] = 0;
        senseCdb[8] = sizeof(modeBuffer); // 64 bytes
        
        SCSITaskSGElement senseSg;
        senseSg.address = (mach_vm_address_t)modeBuffer;
        senseSg.length = sizeof(modeBuffer);
        
        kern_return_t kr = (*senseTask)->SetCommandDescriptorBlock(senseTask, senseCdb, 10);
        if (kr == kIOReturnSuccess) {
            kr = (*senseTask)->SetScatterGatherEntries(senseTask, &senseSg, 1, sizeof(modeBuffer), kSCSIDataTransfer_FromTargetToInitiator);
        }
        if (kr == kIOReturnSuccess) {
            kr = (*senseTask)->SetTimeoutDuration(senseTask, 5000); // 5s timeout
        }
        
        SCSITaskStatus scsiStatus = 0;
        UInt64 transferred = 0;
        SCSI_Sense_Data senseData;
        memset(&senseData, 0, sizeof(senseData));
        
        BOOL c2Supported = NO;
        if (kr == kIOReturnSuccess) {
            kr = (*senseTask)->ExecuteTaskSync(senseTask, &senseData, &scsiStatus, &transferred);
            if (kr == kIOReturnSuccess && scsiStatus == 0x00 && transferred >= 8) {
                uint16_t bdl = ((uint16_t)modeBuffer[6] << 8) | modeBuffer[7];
                uint32_t pageOffset = 8 + bdl;
                
                if (pageOffset + 6 <= transferred) {
                    uint8_t pageCode = modeBuffer[pageOffset] & 0x3F;
                    if (pageCode == 0x2A) {
                        uint8_t cddaCap = modeBuffer[pageOffset + 5];
                        c2Supported = (cddaCap & 0x10) != 0;
                        NSLog(@"[CDReaderBridge] checkC2Support: Capabilities page 2Ah read successfully. Byte5(CD-DA Cap): 0x%02x. C2 Supported: %@", cddaCap, c2Supported ? @"YES" : @"NO");
                    } else {
                        NSLog(@"[CDReaderBridge] checkC2Support: Returned page code was 0x%02x (expected 0x2A)", pageCode);
                    }
                } else {
                    NSLog(@"[CDReaderBridge] checkC2Support: Insufficient transferred bytes for parsing page: %lld (required offset: %u)", transferred, pageOffset + 6);
                }
            } else {
                NSLog(@"[CDReaderBridge] checkC2Support: MODE SENSE 10 command failed. kr: 0x%08x, SCSI Status: 0x%02x, transferred: %lld", kr, scsiStatus, transferred);
            }
        }
        
        (*senseTask)->Release(senseTask);
        return c2Supported;
    } @finally {
        [_exclusiveLock unlock];
    }
}

- (void)resetQSubchannelScanState {
    _activeScanMode = QScanModeUndetermined;
    _firstTrackScanMode = QScanModeUndetermined;
    _qFormatDetermined = NO;
    _qIsBCD = YES;
    self.qFormatEvidence = nil;
    _newlySelectedScanMode = QScanModeUndetermined;
    _isQFormatNewlyDetermined = NO;
}

- (BOOL)openDrive:(NSString *)bsdName {
    [self closeDrive];
    
    [self resetQSubchannelScanState];
    _bsdName = [bsdName copy];
    
    NSString *devicePath = [NSString stringWithFormat:@"/dev/r%@", bsdName];
    NSLog(@"[CDReaderBridge] Attempting to open device file: %@", devicePath);
    
    // ディスクが見えた直後は、macOS がデバイスファイルを使用中 (EBUSY) だったり、
    // まだ読み取りを許可する前 (EACCES) だったりするので、少し待って開き直す
    const int maxRetries = 15;
    int openErrno = 0;
    for (int retryCount = 0; retryCount < maxRetries; retryCount++) {
        _fd = [self openDeviceFile:devicePath];
        if (_fd >= 0) break;
        
        openErrno = errno;
        if (openErrno != EBUSY && openErrno != EACCES) break;
        NSLog(@"[CDReaderBridge] open() failed with errno: %d (%s). Retrying in 100ms... (%d/%d)", openErrno, strerror(openErrno), retryCount + 1, maxRetries);
        usleep(100000); // 100ms
    }
    
    if (_fd < 0) {
        NSLog(@"[CDReaderBridge] open() failed with errno: %d (%s)", openErrno, strerror(openErrno));
        _bsdName = nil;
        return NO;
    }
    
    NSLog(@"[CDReaderBridge] Device file opened successfully (fd: %d)", _fd);
    return YES;
}

// デバイスファイルを 1 回だけ開く。失敗したら -1 を返し、理由は errno に入る（テストで置き換える）
- (int)openDeviceFile:(NSString *)path {
    return open([path UTF8String], O_RDONLY);
}

- (void)closeDrive {
    if (_fd >= 0) {
        NSLog(@"[CDReaderBridge] Closing device file (fd: %d)", _fd);
        close(_fd);
        _fd = -1;
    }
    _bsdName = nil;
}

- (BOOL)isDriveOpen {
    return _fd >= 0;
}

// BCD 妥当性チェック (上下4ビットがそれぞれ 0〜9 であること)
static BOOL isValidBCD(uint8_t val) {
    return ((val >> 4) <= 9) && ((val & 0x0F) <= 9);
}

// BCD -> 10進数 変換ヘルパー
static uint8_t bcdToDec(uint8_t bcd) {
    return ((bcd >> 4) * 10) + (bcd & 0x0F);
}

// フラグに応じて BCD または Binary としてデコード
static uint8_t decodeField(uint8_t val, BOOL isBCD) {
    return isBCD ? bcdToDec(val) : val;
}

// MSF -> LBA 変換ヘルパー (CDオフセット150セクタを考慮)
static uint32_t msfToLBA(uint8_t min, uint8_t sec, uint8_t frame) {
    uint32_t m = min;
    uint32_t s = sec;
    uint32_t f = frame;
    uint32_t absoluteSectors = (m * 60 + s) * 75 + f;
    
    // CDの開始位置(00:02:00)がLBA 0となるため、150セクタ（2秒）を引く
    return (absoluteSectors >= 150) ? (absoluteSectors - 150) : 0;
}

- (NSArray<NSNumber *> *)readTOC {
    self.tocFormatEvidence = nil;
    self.lastTOCTrackPreEmphasisFlags = nil;
    if (_fd < 0) {
        NSLog(@"[CDReaderBridge] readTOC failed: Drive not open");
        return nil;
    }
    
    dk_cd_read_toc_t toc;
    unsigned char buf[1024];
    memset(buf, 0, sizeof(buf));
    memset(&toc, 0, sizeof(toc));
    
    toc.buffer = buf;
    toc.bufferLength = sizeof(buf);
    toc.format = kCDTOCFormatTOC;
    
    int result = ioctl(_fd, DKIOCCDREADTOC, &toc);
    if (result < 0) {
        NSLog(@"[CDReaderBridge] DKIOCCDREADTOC ioctl failed with errno: %d (%s)", errno, strerror(errno));
        return nil;
    }
    
    // データ長の取得 (buf[0], buf[1])
    uint32_t dataLength = ((uint32_t)buf[0] << 8) | buf[1];
    if (dataLength < 4) {
        NSLog(@"[CDReaderBridge] Invalid data length: %d", dataLength);
        return nil;
    }
    
    // エントリ数の計算 (ヘッダが2バイト、各エントリが11バイト)
    int entriesCount = (dataLength - 2) / 11;
    NSLog(@"[CDReaderBridge] Parsing TOC: length=%d, entries=%d", dataLength, entriesCount);
    
    // 1. 生エントリを収集し、BCD か Binary かを自動判定する
    typedef struct {
        uint8_t control;
        uint8_t point;
        uint8_t pMin;
        uint8_t pSec;
        uint8_t pFrame;
    } RawTOCEntry;
    
    RawTOCEntry rawEntries[128];
    int rawCount = 0;
    int trackEntryCount = 0;
    uint8_t rawFirstTrack = 1;
    uint8_t rawLastTrack = 1;
    BOOL hasLastTrackEntry = NO;
    
    for (int i = 0; i < entriesCount && rawCount < 128; ++i) {
        int offset = 4 + i * 11; // ヘッダ4バイトの後に11バイトエントリが並ぶ
        if (offset + 11 > sizeof(buf)) break;
        
        uint8_t adr = (buf[offset + 1] >> 4) & 0x0F;
        uint8_t control = buf[offset + 1] & 0x0F;
        if (adr != 1) continue; // ADR=1 (通常のトラック/リードアウト情報) のみを対象とする
        
        uint8_t pointRaw = buf[offset + 3];
        uint8_t pMin = buf[offset + 8];
        uint8_t pSec = buf[offset + 9];
        uint8_t pFrame = buf[offset + 10];
        
        rawEntries[rawCount].control = control;
        rawEntries[rawCount].point = pointRaw;
        rawEntries[rawCount].pMin = pMin;
        rawEntries[rawCount].pSec = pSec;
        rawEntries[rawCount].pFrame = pFrame;
        rawCount++;
        
        if (pointRaw == 0xA0) {
            rawFirstTrack = pMin;
        } else if (pointRaw == 0xA1) {
            rawLastTrack = pMin;
            hasLastTrackEntry = YES;
        } else if (pointRaw >= 1 && pointRaw <= 0x99) {
            trackEntryCount++;
        }
    }
    
    // BCD / Binary 判定
    BOOL tocIsBCD = NO;
    BOOL determined = NO;
    TOCFormatEvidence *evidence = [[TOCFormatEvidence alloc] init];
    
    // チェックA: 非BCDバイト (下位/上位ニブルに A〜F) が1つでもあれば Binary 確定
    for (int i = 0; i < rawCount && !determined; ++i) {
        RawTOCEntry e = rawEntries[i];
        if (e.point == 0xA0 || e.point == 0xA1) {
            if (!isValidBCD(e.pMin)) {
                tocIsBCD = NO;
                determined = YES;
                evidence.kind = TOCFormatEvidenceKindNonBCDTrackCount;
                evidence.point = e.point;
                evidence.minute = e.pMin;
            }
        } else if (e.point == 0xA2) {
            if (!isValidBCD(e.pMin) || !isValidBCD(e.pSec) || !isValidBCD(e.pFrame)) {
                tocIsBCD = NO;
                determined = YES;
                evidence.kind = TOCFormatEvidenceKindNonBCDLeadOut;
                evidence.point = e.point;
                evidence.minute = e.pMin;
                evidence.second = e.pSec;
                evidence.frame = e.pFrame;
            }
        } else if (e.point >= 1 && e.point <= 0x99) {
            if (!isValidBCD(e.point)) {
                tocIsBCD = NO;
                determined = YES;
                evidence.kind = TOCFormatEvidenceKindNonBCDTrackNumber;
                evidence.point = e.point;
            } else if (!isValidBCD(e.pMin) || !isValidBCD(e.pSec) || !isValidBCD(e.pFrame)) {
                tocIsBCD = NO;
                determined = YES;
                evidence.kind = TOCFormatEvidenceKindNonBCDTrackTime;
                evidence.point = e.point;
                evidence.minute = e.pMin;
                evidence.second = e.pSec;
                evidence.frame = e.pFrame;
            }
        }
    }
    
    // チェックB: Binary として範囲外の秒(>=60)/フレーム(>=75)、または最終トラック番号と実エントリ数の不一致があれば BCD 確定
    if (!determined) {
        if (hasLastTrackEntry && isValidBCD(rawLastTrack) && trackEntryCount > 0 &&
            rawLastTrack != trackEntryCount && bcdToDec(rawLastTrack) == trackEntryCount) {
            tocIsBCD = YES;
            determined = YES;
            evidence.kind = TOCFormatEvidenceKindTrackCountMatchesBCD;
            evidence.point = 0xA1;
            evidence.minute = rawLastTrack;
            evidence.trackCount = trackEntryCount;
        }
    }
    if (!determined) {
        for (int i = 0; i < rawCount && !determined; ++i) {
            RawTOCEntry e = rawEntries[i];
            if (e.point == 0xA2 || (e.point >= 1 && e.point <= 0x99)) {
                if (e.pSec >= 60) {
                    tocIsBCD = YES;
                    determined = YES;
                    evidence.kind = TOCFormatEvidenceKindSecondOutOfRange;
                    evidence.point = e.point;
                    evidence.minute = e.pMin;
                    evidence.second = e.pSec;
                    evidence.frame = e.pFrame;
                } else if (e.pFrame >= 75) {
                    tocIsBCD = YES;
                    determined = YES;
                    evidence.kind = TOCFormatEvidenceKindFrameOutOfRange;
                    evidence.point = e.point;
                    evidence.minute = e.pMin;
                    evidence.second = e.pSec;
                    evidence.frame = e.pFrame;
                }
            }
        }
    }
    
    // チェックC: すべて曖昧な値(0x00〜0x39等)のみで確定しない場合、Track 2 の候補LBAを実測Qコードと照合する
    if (!determined) {
        BOOL hasDifference = NO;
        uint32_t binT2LBA = 0;
        uint32_t bcdT2LBA = 0;
        for (int i = 0; i < rawCount; ++i) {
            RawTOCEntry e = rawEntries[i];
            if (e.point == 2) {
                binT2LBA = msfToLBA(e.pMin, e.pSec, e.pFrame);
                bcdT2LBA = msfToLBA(bcdToDec(e.pMin), bcdToDec(e.pSec), bcdToDec(e.pFrame));
                if (binT2LBA != bcdT2LBA) {
                    hasDifference = YES;
                }
                break;
            }
        }
        if (!hasDifference) {
            tocIsBCD = NO;
            determined = YES;
            evidence.kind = TOCFormatEvidenceKindNoDifference;
        } else {
            NSData *qBcd = [self tryReadQSubchannelUserQ_CDDA:bcdT2LBA];
            NSData *qBin = [self tryReadQSubchannelUserQ_CDDA:binT2LBA];
            BOOL bcdMatch = (qBcd && qBcd.length >= 12 &&
                             (((const uint8_t *)qBcd.bytes)[0] & 0x0F) == 1 &&
                             ((const uint8_t *)qBcd.bytes)[1] == 2 &&
                             ((const uint8_t *)qBcd.bytes)[2] == 1 &&
                             ((const uint8_t *)qBcd.bytes)[3] == 0 &&
                             ((const uint8_t *)qBcd.bytes)[4] == 0 &&
                             ((const uint8_t *)qBcd.bytes)[5] == 0);
            BOOL binMatch = (qBin && qBin.length >= 12 &&
                             (((const uint8_t *)qBin.bytes)[0] & 0x0F) == 1 &&
                             ((const uint8_t *)qBin.bytes)[1] == 2 &&
                             ((const uint8_t *)qBin.bytes)[2] == 1 &&
                             ((const uint8_t *)qBin.bytes)[3] == 0 &&
                             ((const uint8_t *)qBin.bytes)[4] == 0 &&
                             ((const uint8_t *)qBin.bytes)[5] == 0);
            if (bcdMatch && !binMatch) {
                tocIsBCD = YES;
                evidence.kind = TOCFormatEvidenceKindTrack2MatchesBCD;
                evidence.lba = bcdT2LBA;
            } else {
                tocIsBCD = NO;
                evidence.kind = TOCFormatEvidenceKindTrack2AssumedBinary;
                evidence.lba = binT2LBA;
            }
            determined = YES;
        }
    }
    
    evidence.isBCD = tocIsBCD;
    self.tocFormatEvidence = evidence;
    NSLog(@"[CDReaderBridge] TOC format: isBCD=%d, evidence=%ld", tocIsBCD, (long)evidence.kind);
    
    // 2. 判定した形式 (tocIsBCD) に従って全エントリをデコード
    uint8_t firstTrack = decodeField(rawFirstTrack, tocIsBCD);
    uint8_t lastTrack = decodeField(rawLastTrack, tocIsBCD);
    uint32_t leadOutLBA = 0;
    
    // トラックごとの開始LBAおよびCONTROLを一時保存する辞書
    NSMutableDictionary<NSNumber *, NSNumber *> *trackLBADict = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSNumber *> *trackControlDict = [NSMutableDictionary dictionary];
    
    for (int i = 0; i < rawCount; ++i) {
        RawTOCEntry e = rawEntries[i];
        if (e.point == 0xA0) {
            firstTrack = decodeField(e.pMin, tocIsBCD);
        } else if (e.point == 0xA1) {
            lastTrack = decodeField(e.pMin, tocIsBCD);
        } else if (e.point == 0xA2) {
            leadOutLBA = msfToLBA(decodeField(e.pMin, tocIsBCD),
                                  decodeField(e.pSec, tocIsBCD),
                                  decodeField(e.pFrame, tocIsBCD));
        } else if (e.point >= 1 && e.point <= 0x99) {
            uint8_t point = decodeField(e.point, tocIsBCD);
            if (point >= 1 && point <= 99) {
                uint32_t lba = msfToLBA(decodeField(e.pMin, tocIsBCD),
                                        decodeField(e.pSec, tocIsBCD),
                                        decodeField(e.pFrame, tocIsBCD));
                trackLBADict[@(point)] = @(lba);
                trackControlDict[@(point)] = @(e.control);
            }
        }
    }
    
    NSLog(@"[CDReaderBridge] TOC parse complete (isBCD=%@): First=%d, Last=%d, LeadOutLBA=%u",
          tocIsBCD ? @"YES" : @"NO", firstTrack, lastTrack, leadOutLBA);
    
    NSMutableArray *lbaArray = [NSMutableArray array];
    NSMutableArray<NSNumber *> *preEmphasisFlags = [NSMutableArray array];
    // トラック1から最終トラックまでのLBAおよびPre-emphasisフラグを順番に格納
    for (int t = firstTrack; t <= lastTrack; ++t) {
        NSNumber *lbaVal = trackLBADict[@(t)];
        if (lbaVal) {
            [lbaArray addObject:lbaVal];
        } else {
            [lbaArray addObject:@(0)];
        }
        NSNumber *ctrlVal = trackControlDict[@(t)];
        if (ctrlVal) {
            uint8_t ctrl = (uint8_t)[ctrlVal unsignedCharValue];
            // オーディオトラック (bit 2 == 0) かつ Pre-emphasis ビット (bit 0 == 1)
            BOOL hasPreEmphasis = ((ctrl & 0x04) == 0) && ((ctrl & 0x01) != 0);
            [preEmphasisFlags addObject:@(hasPreEmphasis)];
        } else {
            [preEmphasisFlags addObject:@(NO)];
        }
    }
    self.lastTOCTrackPreEmphasisFlags = preEmphasisFlags;
    
    // 最後にリードアウトLBAを追加
    [lbaArray addObject:@(leadOutLBA)];
    
    return lbaArray;
}

- (BOOL)ejectDisk {
    if (_fd < 0) {
        NSLog(@"[CDReaderBridge] ejectDisk failed: Drive not open");
        return NO;
    }
    
    NSLog(@"[CDReaderBridge] Sending DKIOCEJECT ioctl...");
    int result = ioctl(_fd, DKIOCEJECT);
    if (result < 0) {
        NSLog(@"[CDReaderBridge] DKIOCEJECT ioctl failed with errno: %d (%s)", errno, strerror(errno));
        return NO;
    }
    
    NSLog(@"[CDReaderBridge] Disk ejected successfully!");
    [self closeDrive];
    return YES;
}

- (NSData *)executeReadCDWithLBA:(uint32_t)startLBA
                     sectorCount:(uint32_t)sectorCount
                    expectedArea:(uint8_t)expectedArea
                      subChanSel:(uint8_t)subChanSel
                    transferSize:(uint32_t)transferSize
                         failure:(DriveCommandFailure **)outFailure {
    [_exclusiveLock lock];
    @try {
        if (!atomic_load(&_isInExclusiveSession) || !_taskDeviceInterface) {
            if (outFailure) *outFailure = makeCommandFailure(DriveCommandFailureStageNoSession, 0);
            return nil;
        }
        
        SCSITaskInterface **task = (*_taskDeviceInterface)->CreateSCSITask(_taskDeviceInterface);
        if (!task) {
            if (outFailure) *outFailure = makeCommandFailure(DriveCommandFailureStageCreateTask, 0);
            return nil;
        }
        
        unsigned char *buffer = malloc(transferSize);
        if (!buffer) {
            (*task)->Release(task);
            if (outFailure) *outFailure = makeCommandFailure(DriveCommandFailureStageAllocateBuffer, 0);
            return nil;
        }
        memset(buffer, 0, transferSize);
        
        SCSICommandDescriptorBlock cdb;
        memset(&cdb, 0, sizeof(cdb));
        cdb[0] = 0xBE; // READ CD
        cdb[1] = 0x00; // Expected Sector Type (CD-DA = 0x00)
        cdb[2] = (startLBA >> 24) & 0xFF;
        cdb[3] = (startLBA >> 16) & 0xFF;
        cdb[4] = (startLBA >> 8) & 0xFF;
        cdb[5] = startLBA & 0xFF;
        cdb[6] = (sectorCount >> 16) & 0xFF;
        cdb[7] = (sectorCount >> 8) & 0xFF;
        cdb[8] = sectorCount & 0xFF;
        cdb[9] = expectedArea;
        cdb[10] = subChanSel;
        
        SCSITaskSGElement sg;
        sg.address = (mach_vm_address_t)buffer;
        sg.length = transferSize;
        
        kern_return_t kr = (*task)->SetCommandDescriptorBlock(task, cdb, 12); // READ CD は12バイトコマンド
        if (kr != kIOReturnSuccess) {
            free(buffer);
            (*task)->Release(task);
            if (outFailure) *outFailure = makeCommandFailure(DriveCommandFailureStageSetCommand, kr);
            return nil;
        }
        
        kr = (*task)->SetScatterGatherEntries(task, &sg, 1, transferSize, kSCSIDataTransfer_FromTargetToInitiator);
        if (kr != kIOReturnSuccess) {
            free(buffer);
            (*task)->Release(task);
            if (outFailure) *outFailure = makeCommandFailure(DriveCommandFailureStageSetBuffer, kr);
            return nil;
        }
        
        kr = (*task)->SetTimeoutDuration(task, 10000); // 10秒
        
        SCSITaskStatus scsiStatus = 0;
        UInt64 transferred = 0;
        SCSI_Sense_Data senseData;
        NSData *resultData = nil;
        
        const int maxAttempts = 4;
        for (int attempt = 0; attempt < maxAttempts; attempt++) {
            memset(buffer, 0, transferSize);
            memset(&senseData, 0, sizeof(senseData));
            scsiStatus = 0;
            transferred = 0;
            
            kr = (*task)->ExecuteTaskSync(task, &senseData, &scsiStatus, &transferred);
            if (kr == kIOReturnSuccess && scsiStatus == 0x00) {
                resultData = [NSData dataWithBytes:buffer length:transferred];
                break;
            }
            
            uint8_t senseKey = senseData.SENSE_KEY & 0x0F;
            uint8_t asc = senseData.ADDITIONAL_SENSE_CODE;
            BOOL isTransientReadyState = (kr == kIOReturnSuccess && scsiStatus == 0x02) &&
                                         (senseKey == 0x06 || (senseKey == 0x02 && asc == 0x04));
            if (isTransientReadyState && attempt + 1 < maxAttempts) {
                usleep(250000); // 250ms: スピンアップ直後の UNIT ATTENTION / Becoming Ready を待機
                continue;
            }
            break;
        }
        
        if (!resultData) {
            DriveCommandFailure *failure = makeExecuteFailure(kr, scsiStatus, &senseData);
            failure.transferredBytes = transferred;
            failure.expectedBytes = transferSize;
            if (outFailure) *outFailure = failure;
        }
        
        free(buffer);
        (*task)->Release(task);
        return resultData;
    } @finally {
        [_exclusiveLock unlock];
    }
}

- (NSData *)executeReadCDWithC2AndLBA:(uint32_t)startLBA
                          sectorCount:(uint32_t)sectorCount
                         expectedArea:(uint8_t)expectedArea
                           subChanSel:(uint8_t)subChanSel
                    requestC2Checking:(BOOL)requestC2Checking
                     outC2ErrorsFound:(int *)outC2ErrorsFound
                              failure:(DriveCommandFailure **)outFailure {
    [_exclusiveLock lock];
    @try {
        if (!atomic_load(&_isInExclusiveSession) || !_taskDeviceInterface) {
            if (outFailure) *outFailure = makeCommandFailure(DriveCommandFailureStageNoSession, 0);
            return nil;
        }
        
        SCSITaskInterface **task = (*_taskDeviceInterface)->CreateSCSITask(_taskDeviceInterface);
        if (!task) {
            if (outFailure) *outFailure = makeCommandFailure(DriveCommandFailureStageCreateTask, 0);
            return nil;
        }
        
        // 1セクタあたりの転送サイズ算出
        uint32_t singleSectorSize = 2352;
        if (requestC2Checking) {
            singleSectorSize += 294; // C2 Error Flags (294バイト)
        }
        if (subChanSel == 0x01) {
            singleSectorSize += 96;  // RAW PW Sub-channel
        } else if (subChanSel == 0x02) {
            singleSectorSize += 12;  // Q Sub-channel
        }
        
        uint32_t transferSize = singleSectorSize * sectorCount;
        
        unsigned char *buffer = malloc(transferSize);
        if (!buffer) {
            (*task)->Release(task);
            if (outFailure) *outFailure = makeCommandFailure(DriveCommandFailureStageAllocateBuffer, 0);
            return nil;
        }
        memset(buffer, 0, transferSize);
        
        SCSICommandDescriptorBlock cdb;
        memset(&cdb, 0, sizeof(cdb));
        cdb[0] = 0xBE; // READ CD
        cdb[1] = 0x00; // Expected Sector Type (CD-DA = 0x00)
        cdb[2] = (startLBA >> 24) & 0xFF;
        cdb[3] = (startLBA >> 16) & 0xFF;
        cdb[4] = (startLBA >> 8) & 0xFF;
        cdb[5] = startLBA & 0xFF;
        cdb[6] = (sectorCount >> 16) & 0xFF;
        cdb[7] = (sectorCount >> 8) & 0xFF;
        cdb[8] = sectorCount & 0xFF;
        cdb[9] = expectedArea | (requestC2Checking ? 0x02 : 0x00); // bit 2-1 = 01b (0x02): C2 Error Block Data (294 bytes)
        cdb[10] = subChanSel; // Sub-channel Selection bits
        
        SCSITaskSGElement sg;
        sg.address = (mach_vm_address_t)buffer;
        sg.length = transferSize;
        
        kern_return_t kr = (*task)->SetCommandDescriptorBlock(task, cdb, 12); // READ CD は12バイトコマンド
        if (kr != kIOReturnSuccess) {
            free(buffer);
            (*task)->Release(task);
            if (outFailure) *outFailure = makeCommandFailure(DriveCommandFailureStageSetCommand, kr);
            return nil;
        }
        
        kr = (*task)->SetScatterGatherEntries(task, &sg, 1, transferSize, kSCSIDataTransfer_FromTargetToInitiator);
        if (kr != kIOReturnSuccess) {
            free(buffer);
            (*task)->Release(task);
            if (outFailure) *outFailure = makeCommandFailure(DriveCommandFailureStageSetBuffer, kr);
            return nil;
        }
        
        kr = (*task)->SetTimeoutDuration(task, 10000); // 10秒
        
        SCSITaskStatus scsiStatus = 0;
        UInt64 transferred = 0;
        SCSI_Sense_Data senseData;
        memset(&senseData, 0, sizeof(senseData));
        
        kr = (*task)->ExecuteTaskSync(task, &senseData, &scsiStatus, &transferred);
        
        NSData *resultData = nil;
        self.lastC2ErrorSectorOffsets = @[];
        if (kr == kIOReturnSuccess && scsiStatus == 0x00) {
            uint32_t expectedTransferSize = singleSectorSize * sectorCount;
            
            if (requestC2Checking && transferred >= expectedTransferSize) {
                // C2エラーチェック (期待通りのサイズが転送された場合のみ走査)
                int c2Errors = 0;
                NSMutableArray<NSNumber *> *c2ErrorOffsets = [NSMutableArray array];
                for (uint32_t s = 0; s < sectorCount; ++s) {
                    uint32_t c2Offset = s * singleSectorSize + 2352;
                    BOOL hasC2 = NO;
                    for (uint32_t idx = 0; idx < 294; ++idx) {
                        if (buffer[c2Offset + idx] != 0) {
                            hasC2 = YES;
                            break;
                        }
                    }
                    if (hasC2) {
                        c2Errors++;
                        [c2ErrorOffsets addObject:@(s)];
                    }
                }
                self.lastC2ErrorSectorOffsets = c2ErrorOffsets;
                if (outC2ErrorsFound) {
                    *outC2ErrorsFound = c2Errors;
                }
                
                // 純粋な 2352バイトの User Data のみを抽出して返す
                if (subChanSel == 0x00) {
                    unsigned char *cleanBuffer = malloc(2352 * sectorCount);
                    if (cleanBuffer) {
                        for (uint32_t s = 0; s < sectorCount; ++s) {
                            memcpy(cleanBuffer + (s * 2352), buffer + (s * singleSectorSize), 2352);
                        }
                        resultData = [NSData dataWithBytes:cleanBuffer length:2352 * sectorCount];
                        free(cleanBuffer);
                    }
                } else {
                    resultData = [NSData dataWithBytes:buffer length:transferred];
                }
            } else if (requestC2Checking) {
                // ドライブが C2情報の転送を拒否した、または転送が不十分だった場合
                NSLog(@"[CDReaderBridge] READ CD returned no C2 data (transferred: %llu, expected: %u)", transferred, expectedTransferSize);
                if (outC2ErrorsFound) {
                    *outC2ErrorsFound = CDReaderC2Unavailable;
                }
                uint32_t rawAudioSize = 2352 * sectorCount;
                if (subChanSel == 0x00 && transferred == rawAudioSize) {
                    // 純粋なオーディオデータのみ返された場合のみ安全に採用
                    resultData = [NSData dataWithBytes:buffer length:rawAudioSize];
                } else {
                    // サイズ不正（データ破損防止のため失敗扱い）
                    if (outFailure) {
                        *outFailure = makeExecuteFailure(kr, scsiStatus, &senseData);
                        (*outFailure).transferredBytes = transferred;
                        (*outFailure).expectedBytes = expectedTransferSize;
                    }
                    resultData = nil;
                }
            } else {
                // C2チェックなし通常読み込み
                if (outC2ErrorsFound) {
                    *outC2ErrorsFound = 0;
                }
                if (transferred >= expectedTransferSize) {
                    resultData = [NSData dataWithBytes:buffer length:expectedTransferSize];
                } else {
                    if (outFailure) {
                        *outFailure = makeExecuteFailure(kr, scsiStatus, &senseData);
                        (*outFailure).transferredBytes = transferred;
                        (*outFailure).expectedBytes = expectedTransferSize;
                    }
                    resultData = nil;
                }
            }
        } else {
            DriveCommandFailure *failure = makeExecuteFailure(kr, scsiStatus, &senseData);
            failure.transferredBytes = transferred;
            failure.expectedBytes = transferSize;
            if (outFailure) *outFailure = failure;
        }
        
        free(buffer);
        (*task)->Release(task);
        return resultData;
    } @finally {
        [_exclusiveLock unlock];
    }
}

- (NSData *)readSectors:(uint32_t)startLBA 
            sectorCount:(uint32_t)sectorCount 
      requestC2Checking:(BOOL)requestC2Checking
       outC2ErrorsFound:(int *)outC2ErrorsFound {
             
    if (atomic_load(&_isInExclusiveSession)) {
        DriveCommandFailure *failure = nil;
        NSData *sectorsData = [self executeReadCDWithC2AndLBA:startLBA 
                                                 sectorCount:sectorCount 
                                                expectedArea:0x10       // User Data Only
                                                  subChanSel:0x00       // No sub-channel
                                           requestC2Checking:requestC2Checking
                                            outC2ErrorsFound:outC2ErrorsFound
                                                     failure:&failure];
        if (!sectorsData) {
            NSLog(@"[CDReaderBridge] readSectors(Exclusive) failed: %@", failure);
        }
        return sectorsData;
    }
             
    if (_fd < 0) {
        NSLog(@"[CDReaderBridge] readSectors failed: Drive not open");
        return nil;
    }
    
    // CD-DAの1セクタは2352バイト
    uint32_t bufferSize = 2352 * sectorCount;
    unsigned char *buffer = malloc(bufferSize);
    if (!buffer) {
        NSLog(@"[CDReaderBridge] malloc failed for buffer of size: %u", bufferSize);
        return nil;
    }
    
    // バイトオフセットの算出
    off_t offset = (off_t)startLBA * 2352;
    if (lseek(_fd, offset, SEEK_SET) == -1) {
        NSLog(@"[CDReaderBridge] lseek to offset %lld failed. errno: %d (%s)", offset, errno, strerror(errno));
        free(buffer);
        return nil;
    }
    
    // データの読み込み
    ssize_t bytesRead = read(_fd, buffer, bufferSize);
    if (bytesRead < 0) {
        NSLog(@"[CDReaderBridge] read() failed with errno: %d (%s)", errno, strerror(errno));
        free(buffer);
        return nil;
    }
    
    // NSDataにバッファを渡し、自動解放に設定 (freeWhenDone: YES)
    NSData *data = [NSData dataWithBytesNoCopy:buffer length:bytesRead freeWhenDone:YES];
    
    if (outC2ErrorsFound) {
        *outC2ErrorsFound = requestC2Checking ? CDReaderC2Unavailable : 0; // 非排他セッション時はC2検出をサポートしない
    }
    
    return data;
}

static void deinterleaveSubchannel(const uint8_t *input96, uint8_t *output12, int channelIndex) {
    memset(output12, 0, 12);
    int bitShift = 7 - channelIndex; // Q channel is at bit position 6 (channelIndex = 1)
    
    for (int byteIdx = 0; byteIdx < 12; byteIdx++) {
        uint8_t outByte = 0;
        for (int bitIdx = 0; bitIdx < 8; bitIdx++) {
            int inputByteIdx = byteIdx * 8 + bitIdx;
            uint8_t bit = (input96[inputByteIdx] >> bitShift) & 0x01;
            outByte |= (bit << (7 - bitIdx));
        }
        output12[byteIdx] = outByte;
    }
}

// 読めなかった記録は、診断ログに出す分（先頭の一部）だけ残す
static const NSUInteger maxRecordedQReadFailures = 30;

- (void)recordQReadFailureWithMode:(QScanMode)mode lba:(uint32_t)lba commandFailure:(DriveCommandFailure *)commandFailure {
    if (_qReadFailures.count >= maxRecordedQReadFailures) return;
    QReadFailure *failure = [[QReadFailure alloc] init];
    failure.mode = mode;
    failure.lba = lba;
    failure.usedExclusiveSession = YES;
    failure.commandFailure = commandFailure;
    [_qReadFailures addObject:failure];
}

- (void)recordQReadFailureWithMode:(QScanMode)mode lba:(uint32_t)lba ioctlResult:(int)result errorNumber:(int)errorNumber {
    if (_qReadFailures.count >= maxRecordedQReadFailures) return;
    QReadFailure *failure = [[QReadFailure alloc] init];
    failure.mode = mode;
    failure.lba = lba;
    failure.ioctlResult = result;
    failure.ioctlErrno = errorNumber;
    [_qReadFailures addObject:failure];
}

- (NSData *)tryReadQSubchannelUserQ_CDDA:(uint32_t)lba {
    if (atomic_load(&_isInExclusiveSession)) {
        DriveCommandFailure *failure = nil;
        NSData *sectorsData = [self executeReadCDWithLBA:lba 
                                             sectorCount:1 
                                            expectedArea:0x10       // User Data Only (0x10) + Sub-channel (0x02) = 2368 bytes
                                              subChanSel:0x02       // Q Sub-channel selection (12 bytes)
                                            transferSize:2368 
                                                 failure:&failure];
        if (sectorsData && sectorsData.length >= 2364) {
            return [NSData dataWithBytes:(const uint8_t *)sectorsData.bytes + 2352 length:12];
        } else {
            [self recordQReadFailureWithMode:QScanModeUserQCDDA lba:lba commandFailure:failure];
            return nil;
        }
    }

    void *alignedBuf = NULL;
    if (posix_memalign(&alignedBuf, 4096, 4096) != 0) {
        return nil;
    }
    
    memset(alignedBuf, 0, 4096);
    dk_cd_read_t r;
    memset(&r, 0, sizeof(r));
    r.offset = lba * 2368; // バイトオフセット指定！
    r.sectorArea = kCDSectorAreaUser | kCDSectorAreaSubChannelQ; // 0x14
    r.sectorType = kCDSectorTypeCDDA;
    r.buffer = alignedBuf;
    r.bufferLength = 2368;
    
    int ret = ioctl(_fd, DKIOCCDREAD, &r);
    int err = errno;
    NSData *result = nil;
    if (ret >= 0) {
        result = [NSData dataWithBytes:(const uint8_t *)alignedBuf + 2352 length:12];
    } else {
        [self recordQReadFailureWithMode:QScanModeUserQCDDA lba:lba ioctlResult:ret errorNumber:err];
    }
    
    free(alignedBuf);
    return result;
}

- (NSData *)tryReadQSubchannelQ_CDDA:(uint32_t)lba {
    if (atomic_load(&_isInExclusiveSession)) {
        DriveCommandFailure *failure = nil;
        NSData *sectorsData = [self executeReadCDWithLBA:lba 
                                             sectorCount:1 
                                            expectedArea:0x00       // Sub-channel selection only
                                              subChanSel:0x02       // Formatted Q Sub-channel (16 bytes)
                                            transferSize:16 
                                                 failure:&failure];
        if (sectorsData && sectorsData.length >= 12) {
            return [NSData dataWithBytes:sectorsData.bytes length:12];
        } else {
            [self recordQReadFailureWithMode:QScanModeQCDDA lba:lba commandFailure:failure];
            return nil;
        }
    }

    void *alignedBuf = NULL;
    if (posix_memalign(&alignedBuf, 4096, 4096) != 0) {
        return nil;
    }
    
    memset(alignedBuf, 0, 4096);
    dk_cd_read_t r;
    memset(&r, 0, sizeof(r));
    r.offset = lba * 16;
    r.sectorArea = kCDSectorAreaSubChannelQ; // 0x04
    r.sectorType = kCDSectorTypeCDDA;
    r.buffer = alignedBuf;
    r.bufferLength = 16;
    
    int ret = ioctl(_fd, DKIOCCDREAD, &r);
    int err = errno;
    NSData *result = nil;
    if (ret >= 0) {
        result = [NSData dataWithBytes:alignedBuf length:12];
    } else {
        [self recordQReadFailureWithMode:QScanModeQCDDA lba:lba ioctlResult:ret errorNumber:err];
    }
    
    free(alignedBuf);
    return result;
}

- (NSData *)tryReadQSubchannelQ_Unknown:(uint32_t)lba {
    if (atomic_load(&_isInExclusiveSession)) {
        DriveCommandFailure *failure = nil;
        NSData *sectorsData = [self executeReadCDWithLBA:lba 
                                             sectorCount:1 
                                            expectedArea:0x00 
                                              subChanSel:0x02 
                                            transferSize:16 
                                                 failure:&failure];
        if (sectorsData && sectorsData.length >= 12) {
            return [NSData dataWithBytes:sectorsData.bytes length:12];
        } else {
            [self recordQReadFailureWithMode:QScanModeQUnknown lba:lba commandFailure:failure];
            return nil;
        }
    }

    void *alignedBuf = NULL;
    if (posix_memalign(&alignedBuf, 4096, 4096) != 0) {
        return nil;
    }
    
    memset(alignedBuf, 0, 4096);
    dk_cd_read_t r;
    memset(&r, 0, sizeof(r));
    r.offset = lba * 16;
    r.sectorArea = kCDSectorAreaSubChannelQ; // 0x04
    r.sectorType = kCDSectorTypeUnknown;
    r.buffer = alignedBuf;
    r.bufferLength = 16;
    
    int ret = ioctl(_fd, DKIOCCDREAD, &r);
    int err = errno;
    NSData *result = nil;
    if (ret >= 0) {
        result = [NSData dataWithBytes:alignedBuf length:12];
    } else {
        [self recordQReadFailureWithMode:QScanModeQUnknown lba:lba ioctlResult:ret errorNumber:err];
    }
    
    free(alignedBuf);
    return result;
}

- (NSData *)tryReadQSubchannelPack_CDDA:(uint32_t)lba {
    if (atomic_load(&_isInExclusiveSession)) {
        DriveCommandFailure *failure = nil;
        NSData *sectorsData = [self executeReadCDWithLBA:lba 
                                             sectorCount:1 
                                            expectedArea:0x00       // Sub-channel selection only
                                              subChanSel:0x01       // RAW PW sub-channel (96 bytes)
                                            transferSize:96 
                                                 failure:&failure];
        if (sectorsData && sectorsData.length >= 96) {
            uint8_t rawQ[12];
            deinterleaveSubchannel(sectorsData.bytes, rawQ, 1);
            return [NSData dataWithBytes:rawQ length:12];
        } else {
            [self recordQReadFailureWithMode:QScanModePackCDDA lba:lba commandFailure:failure];
            return nil;
        }
    }

    void *alignedBuf = NULL;
    if (posix_memalign(&alignedBuf, 4096, 4096) != 0) {
        return nil;
    }
    
    memset(alignedBuf, 0, 4096);
    dk_cd_read_t r;
    memset(&r, 0, sizeof(r));
    r.offset = lba * 96;
    r.sectorArea = kCDSectorAreaSubChannel; // 0x01
    r.sectorType = kCDSectorTypeCDDA;
    r.buffer = alignedBuf;
    r.bufferLength = 96;
    
    int ret = ioctl(_fd, DKIOCCDREAD, &r);
    int err = errno;
    NSData *result = nil;
    if (ret >= 0) {
        uint8_t rawQ[12];
        deinterleaveSubchannel(alignedBuf, rawQ, 1);
        result = [NSData dataWithBytes:rawQ length:12];
    } else {
        [self recordQReadFailureWithMode:QScanModePackCDDA lba:lba ioctlResult:ret errorNumber:err];
    }
    
    free(alignedBuf);
    return result;
}

- (NSData *)tryReadQSubchannelAll_CDDA:(uint32_t)lba {
    if (atomic_load(&_isInExclusiveSession)) {
        DriveCommandFailure *failure = nil;
        NSData *sectorsData = [self executeReadCDWithLBA:lba 
                                             sectorCount:1 
                                            expectedArea:0x10       // User Data (0x10) + Sub-channel (0x01) = 2448 bytes
                                              subChanSel:0x01       // RAW PW sub-channel (96 bytes)
                                            transferSize:2448 
                                                 failure:&failure];
        if (sectorsData && sectorsData.length >= 2448) {
            uint8_t rawQ[12];
            deinterleaveSubchannel((const uint8_t *)sectorsData.bytes + 2352, rawQ, 1);
            return [NSData dataWithBytes:rawQ length:12];
        } else {
            [self recordQReadFailureWithMode:QScanModeAllCDDA lba:lba commandFailure:failure];
            return nil;
        }
    }

    void *alignedBuf = NULL;
    if (posix_memalign(&alignedBuf, 4096, 4096) != 0) {
        return nil;
    }
    
    memset(alignedBuf, 0, 4096);
    dk_cd_read_t r;
    memset(&r, 0, sizeof(r));
    r.offset = lba * 2448; // バイトオフセット指定！
    r.sectorArea = kCDSectorAreaUser | kCDSectorAreaSubChannel; // 0x11
    r.sectorType = kCDSectorTypeCDDA;
    r.buffer = alignedBuf;
    r.bufferLength = 2448;
    
    int ret = ioctl(_fd, DKIOCCDREAD, &r);
    int err = errno;
    NSData *result = nil;
    if (ret >= 0) {
        uint8_t rawQ[12];
        deinterleaveSubchannel((const uint8_t *)alignedBuf + 2352, rawQ, 1);
        result = [NSData dataWithBytes:rawQ length:12];
    } else {
        [self recordQReadFailureWithMode:QScanModeAllCDDA lba:lba ioctlResult:ret errorNumber:err];
    }
    
    free(alignedBuf);
    return result;
}

static BOOL isValidQSubchannelPosition(NSData *data) {
    if (!data || data.length < 12) return NO;
    const uint8_t *bytes = data.bytes;
    uint8_t ctrl_adr = bytes[0]; // Control/ADR
    uint8_t tno = bytes[1];      // TNO
    uint8_t idx = bytes[2];      // IDX
    
    uint8_t adr = ctrl_adr & 0x0F;
    
    // ADR=1 (Position/Q): TNOは通常 1〜99 (BCD表記の場合は 0x01〜0x99)、またはリードアウトの 0xAA。
    // IDXは通常 0〜99 (BCD表記の場合は 0x00〜0x99)。
    if (adr == 1) {
        if (((tno >= 1 && tno <= 0x99) || tno == 0xAA) && idx <= 0x99) {
            return YES;
        }
    }
    return NO;
}

static BOOL isValidQSubchannelNonPosition(NSData *data) {
    if (!data || data.length < 12) return NO;
    const uint8_t *bytes = data.bytes;
    uint8_t ctrl_adr = bytes[0];
    uint8_t adr = ctrl_adr & 0x0F;
    if (adr != 2 && adr != 3) return NO;
    if (ctrl_adr == 0xFF) return NO;
    // 全バイト0（空データ）ではないことを確認
    for (int i = 1; i < 12; i++) {
        if (bytes[i] != 0x00) return YES;
    }
    return NO;
}

- (NSData *)readQSubchannelWithMode:(QScanMode)mode atLBA:(uint32_t)lba {
    switch (mode) {
        case QScanModeUserQCDDA: return [self tryReadQSubchannelUserQ_CDDA:lba];
        case QScanModeQCDDA:      return [self tryReadQSubchannelQ_CDDA:lba];
        case QScanModeQUnknown:   return [self tryReadQSubchannelQ_Unknown:lba];
        case QScanModePackCDDA:   return [self tryReadQSubchannelPack_CDDA:lba];
        case QScanModeAllCDDA:    return [self tryReadQSubchannelAll_CDDA:lba];
        default:                    return nil;
    }
}

- (NSData *)readQSubchannelAtLBA:(uint32_t)lba {
    if (![self isDriveOpen] && ![self isInExclusiveSession]) {
        return nil;
    }
    
    // 読み始めの位置で方式を決められなかったトラックは、トラック1付近で読めた方式で残りを読む
    if (_activeScanMode == QScanModeNotFound) {
        return [self readQSubchannelWithMode:_firstTrackScanMode atLBA:lba];
    }
    
    static const QScanMode candidateModes[] = {
        QScanModeUserQCDDA,
        QScanModeQCDDA,
        QScanModeQUnknown,
        QScanModePackCDDA,
        QScanModeAllCDDA
    };
    static const int candidateCount = (int)(sizeof(candidateModes) / sizeof(candidateModes[0]));
    
    NSData *data = nil;
    
    // A. トラック1 (LBA 0付近) の場合は、モード固定をせずに一時的スキャンを試すだけにする
    if (_currentScanningTrack == 1) {
        NSData *fallbackNonPos = nil;
        for (int m = 0; m < candidateCount; m++) {
            NSData *candidate = [self readQSubchannelWithMode:candidateModes[m] atLBA:lba];
            if (!candidate) continue;
            if (isValidQSubchannelPosition(candidate)) {
                _firstTrackScanMode = candidateModes[m];
                return candidate;
            }
            if (!fallbackNonPos && isValidQSubchannelNonPosition(candidate)) {
                fallbackNonPos = candidate;
            }
        }
        return fallbackNonPos;
    }
    
    // B. トラック2以降の場合：決定済みの場合は高速リターン
    if (_activeScanMode != QScanModeUndetermined) {
        data = [self readQSubchannelWithMode:_activeScanMode atLBA:lba];
    } else {
        // C. トラック2以降で未決定の場合、動作するモードの判定・決定を行う
        // MCN/ISRC (ADR=2/3) や単発欠損・トラック境界で誤って「読めない」と判定されないよう、
        // 最大 10 セクタの範囲から ADR=1 (位置情報) セクタを 2 つ見つけて TNO の整合性を確認する
        for (int m = 0; m < candidateCount; m++) {
            QScanMode mode = candidateModes[m];
            int validPosCount = 0;
            uint8_t firstTno = 0;
            BOOL matched = NO;
            
            for (uint32_t offset = 0; offset < 10; offset++) {
                NSData *probe = [self readQSubchannelWithMode:mode atLBA:lba + offset];
                if (!probe) {
                    if (offset == 0 && validPosCount == 0) {
                        // 1セクタ目でコマンド自体が失敗した場合、念のため次セクタも試して両方失敗ならこのモードを打ち切る
                        NSData *probeNext = [self readQSubchannelWithMode:mode atLBA:lba + 1];
                        if (!probeNext) {
                            break;
                        }
                        probe = probeNext;
                        offset = 1;
                    } else {
                        continue;
                    }
                }
                
                if (isValidQSubchannelPosition(probe)) {
                    uint8_t tno = ((const uint8_t *)probe.bytes)[1];
                    if (validPosCount == 0) {
                        firstTno = tno;
                        validPosCount = 1;
                    } else {
                        BOOL consistentTno = (tno == firstTno) ||
                                             (tno == firstTno + 1) ||
                                             (tno == 0xAA) ||
                                             (isValidBCD(firstTno) && isValidBCD(tno) && bcdToDec(tno) == bcdToDec(firstTno) + 1);
                        if (consistentTno) {
                            matched = YES;
                            break;
                        }
                    }
                }
            }
            
            if (matched) {
                _activeScanMode = mode;
                _newlySelectedScanMode = mode;
                data = [self readQSubchannelWithMode:mode atLBA:lba];
                break;
            }
        }
        
        // すべて却下された場合
        if (_activeScanMode == QScanModeUndetermined) {
            _activeScanMode = QScanModeNotFound;
            _newlySelectedScanMode = _activeScanMode;
            return nil;
        }
    }
    
    if (data.length >= 12) {
        _lastQData = data;
    }
    
    return data;
}

- (QScanMode)qScanMode {
    return _activeScanMode;
}

- (void)probeQSubchannelCapabilities {
    if (_fd < 0 && !atomic_load(&_isInExclusiveSession)) return;
    [self detectQSubchannelFormatIfNeeded];
}

- (void)setQFormatWithKind:(QFormatEvidenceKind)kind isBCD:(BOOL)isBCD lba:(uint32_t)lba frame:(uint8_t)frame {
    _qIsBCD = isBCD;
    _qFormatDetermined = YES;
    QFormatEvidence *evidence = [[QFormatEvidence alloc] init];
    evidence.kind = kind;
    evidence.isBCD = isBCD;
    evidence.lba = lba;
    evidence.frame = frame;
    self.qFormatEvidence = evidence;
    _isQFormatNewlyDetermined = YES;
}

- (void)detectQSubchannelFormatIfNeeded {
    if (_qFormatDetermined) return;
    
    // RAW P-W デインターリーブ経由は常にディスク生データ (BCD)
    if (_activeScanMode == QScanModePackCDDA || _activeScanMode == QScanModeAllCDDA) {
        [self setQFormatWithKind:QFormatEvidenceKindRawPW isBCD:YES lba:0 frame:0];
        return;
    }
    
    // 既知の LBA (10〜15: 期待絶対時間 00:02:10 〜 00:02:15) を読み、実測フレーム値で一発判定する
    for (uint32_t probeLBA = 10; probeLBA <= 15; probeLBA++) {
        NSData *qData = [self readQSubchannelAtLBA:probeLBA];
        if (!qData || qData.length < 12) continue;
        
        const uint8_t *b = qData.bytes;
        uint8_t adr = b[0] & 0x0F;
        if (adr != 1) continue;
        
        uint8_t expectedFrame = (uint8_t)((probeLBA + 150) % 75); // 10〜15
        uint8_t actualFrame = b[9];
        
        if (actualFrame == expectedFrame) {
            [self setQFormatWithKind:QFormatEvidenceKindMatchedBinary isBCD:NO lba:probeLBA frame:actualFrame];
            return;
        } else if (isValidBCD(actualFrame) && bcdToDec(actualFrame) == expectedFrame) {
            [self setQFormatWithKind:QFormatEvidenceKindMatchedBCD isBCD:YES lba:probeLBA frame:actualFrame];
            return;
        }
    }
    
    [self setQFormatWithKind:QFormatEvidenceKindUndetermined isBCD:YES lba:0 frame:0];
}

- (PregapScanResult *)detectPregapForTrack:(uint8_t)trackNumber startLBA:(uint32_t)startLBA {
    _currentScanningTrack = trackNumber;
    _qReadFailures = [NSMutableArray array];
    _lastQData = nil;
    
    // 前のトラックの読み始めが読めなかっただけなら、このトラックで改めて方式を判定する
    if (_activeScanMode == QScanModeNotFound) {
        _activeScanMode = QScanModeUndetermined;
    }
    
    if (![self isDriveOpen] && ![self isInExclusiveSession]) {
        NSLog(@"[CDReaderBridge] detectPregapForTrack failed: Drive not open");
        return nil;
    }
    
    // 初回に Q サブチャネルの BCD / Binary 形式を確定する
    [self detectQSubchannelFormatIfNeeded];
    BOOL qIsBCD = _qIsBCD;
    
    uint32_t scanStartLBA = 0;
    BOOL hasPreEmphasis = NO;
    NSNumber *firstSectorPreEmphasis = nil;
    
    if (trackNumber == 1) {
        // トラック1は必ず LBA 0（絶対時間 00:00:00）からスキャンを開始する
        scanStartLBA = 0;
    } else {
        // トラック2以降は開始位置の8秒（600セクタ）手前から順方向にスキャンを開始する
        uint32_t beginOffset = 600;
        if (startLBA <= beginOffset) {
            beginOffset = (startLBA > 0) ? (startLBA - 1) : 0;
        }
        scanStartLBA = startLBA - beginOffset;
    }
    
    uint32_t currentLBA = scanStartLBA;
    uint32_t pregapLength = 0;
    int state = 0;
    int nonGapStreak = 0;
    int targetIdx01Streak = 0;
    uint32_t ignoredGlitchCount = 0;
    BOOL reachedTargetIndex01 = NO;
    
    BOOL successRead = NO;

    // 診断用カウンタ・遷移ログ
    uint32_t readOkCount = 0;
    uint32_t readFailCount = 0;
    uint32_t unreadGapSectorCount = 0; // 前の曲だと確認できた最後のセクタより後ろで、読めなかったセクタ数
    uint32_t nonAdr1Count = 0;
    uint32_t index00Count = 0;
    BOOL hasPrevAdr1 = NO;
    uint8_t prevTno = 0;
    uint8_t prevIdx = 0;
    uint32_t prevAdr1LBA = 0;
    NSData *prevAdr1Data = nil;
    NSMutableArray<QSubchannelSample *> *transitionSamples = [NSMutableArray array];

    // INDEX 01 検出時のQコードと位置を記録するための変数
    BOOL foundIndex01 = NO;
    uint32_t index01LBA = 0;
    NSData *index01Q = nil;
    
    // スキャン開始位置のセクタがすでに INDEX 01 であれば即時検出とする
    NSData *startQ = [self readQSubchannelAtLBA:scanStartLBA];
    if (startQ && startQ.length >= 12) {
        successRead = YES;
        const uint8_t *bytes = startQ.bytes;
        uint8_t ctrl_adr = bytes[0];
        uint8_t tnoDec = decodeField(bytes[1], qIsBCD);
        uint8_t index = decodeField(bytes[2], qIsBCD);
        uint8_t adr = ctrl_adr & 0x0F;
        
        // Pre-emphasis のチェック (対象トラックのセクタのみ)
        uint8_t control = (ctrl_adr >> 4) & 0x0F;
        if (adr == 1 && tnoDec == trackNumber && (control & 0x04) == 0 && (control & 0x01) != 0) {
            hasPreEmphasis = YES;
        }
        
        if (adr == 1 && tnoDec == trackNumber && index == 0x01) {
            foundIndex01 = YES;
            index01LBA = scanStartLBA;
            index01Q = startQ;
        }
    }
    
    // B. 順方向スキャンループ
    while (currentLBA < startLBA) {
        NSData *qData = [self readQSubchannelAtLBA:currentLBA];
        if (qData && qData.length >= 12) {
            successRead = YES;
            readOkCount++;
            const uint8_t *qBytes = qData.bytes;
            uint8_t ctrl_adr = qBytes[0];
            uint8_t tno = qBytes[1];
            uint8_t index = qBytes[2];
            uint8_t tnoDec = decodeField(tno, qIsBCD);
            uint8_t idxDec = decodeField(index, qIsBCD);
            
            uint8_t adr = ctrl_adr & 0x0F;
            if (adr == 1) {
                // Pre-emphasis のチェック (対象トラックのセクタのみ)
                uint8_t control = (ctrl_adr >> 4) & 0x0F;
                if (tnoDec == trackNumber && (control & 0x04) == 0 && (control & 0x01) != 0) {
                    hasPreEmphasis = YES;
                }
                
                if (tnoDec == trackNumber && idxDec == 0x00) {
                    index00Count++;
                }
                
                // TNO または INDEX の変化点を記録（最大10件）
                if (hasPrevAdr1 && (tno != prevTno || index != prevIdx) && transitionSamples.count < 10) {
                    [transitionSamples addObject:makeQSample(prevAdr1LBA, prevAdr1Data)];
                    [transitionSamples addObject:makeQSample(currentLBA, qData)];
                }
                hasPrevAdr1 = YES;
                prevTno = tno;
                prevIdx = index;
                prevAdr1LBA = currentLBA;
                prevAdr1Data = qData;
                
                // 対象トラックの INDEX 01 を初めて検出した瞬間の記録
                if (tnoDec == trackNumber && idxDec == 0x01 && !foundIndex01) {
                    foundIndex01 = YES;
                    index01LBA = currentLBA;
                    index01Q = qData;
                }
                
                if (!reachedTargetIndex01) {
                    if (tnoDec == trackNumber && idxDec == 0x00) {
                        if (state == 2 && nonGapStreak > 0) {
                            ignoredGlitchCount += nonGapStreak;
                        }
                        nonGapStreak = 0;
                        targetIdx01Streak = 0;
                        if (state == 0) {
                            state = 1;
                        } else if (state == 1) {
                            state = 2;
                        }
                    } else if (tnoDec == trackNumber && idxDec == 0x01) {
                        if (state == 2) {
                            targetIdx01Streak++;
                            nonGapStreak++;
                            if (targetIdx01Streak >= 2) {
                                // 2セクタ連続で対象トラックの INDEX 01 に到達 -> 確定停止
                                reachedTargetIndex01 = YES;
                                // 1セクタ目の INDEX 01 で加算した分を戻す
                                if (pregapLength > 0) {
                                    pregapLength--;
                                }
                            }
                        } else {
                            state = 0;
                            nonGapStreak = 0;
                            targetIdx01Streak = 0;
                        }
                    } else {
                        // 別トラックや単発ビット化け
                        targetIdx01Streak = 0;
                        if (state == 2) {
                            nonGapStreak++;
                            if (nonGapStreak >= 2) {
                                // 2セクタ連続でギャップ外 -> リセット
                                state = 0;
                                nonGapStreak = 0;
                                pregapLength = 0;
                            }
                        } else {
                            state = 0;
                            nonGapStreak = 0;
                        }
                        // ここまでは前の曲だと確認できたので、これより手前で読めなかったセクタはギャップに関係しない
                        if (state == 0 && tnoDec != trackNumber) {
                            unreadGapSectorCount = 0;
                        }
                    }
                }
            } else {
                nonAdr1Count++;
            }
        } else {
            readFailCount++;
            if (!foundIndex01) {
                unreadGapSectorCount++;
            }
        }
        
        if (!reachedTargetIndex01) {
            if (state > 0) {
                pregapLength++;
            } else {
                pregapLength = 0;
            }
        }
        
        currentLBA++;
    }
    
    // ループ終端でちょうど最後の1セクタだけ対象トラックの INDEX 01 だった場合はその1セクタを除外
    if (state == 2 && !reachedTargetIndex01 && targetIdx01Streak == 1 && pregapLength > 0) {
        pregapLength--;
    }
    
    // TOC開始位置(startLBA)前後のQサブチャネルを読む
    NSMutableArray<QSubchannelSample *> *boundarySamples = [NSMutableArray array];
    uint32_t probeStart = (startLBA >= 2) ? (startLBA - 2) : 0;
    uint32_t probeEnd = startLBA + 1;
    NSData *firstSectorQ = nil;
    for (uint32_t pLba = probeStart; pLba <= probeEnd; pLba++) {
        NSData *pQ = [self readQSubchannelAtLBA:pLba];
        if (pLba == startLBA) {
            firstSectorQ = pQ;
        }
        [boundarySamples addObject:makeQSample(pLba, pQ)];
    }
    
    // 先頭セクタ (startLBA) の Q サブチャネルから Pre-emphasis フラグを判定
    if (firstSectorQ && firstSectorQ.length >= 12) {
        const uint8_t *fb = firstSectorQ.bytes;
        uint8_t firstControl = (fb[0] >> 4) & 0x0F;
        BOOL firstPE = ((firstControl & 0x04) == 0) && ((firstControl & 0x01) != 0);
        firstSectorPreEmphasis = @(firstPE);
    }
    
    // もしループ中に INDEX 01 が見つからなかったが、本編開始LBAの位置で INDEX 01 が読み出せるかチェック
    if (!foundIndex01) {
        uint32_t checkLBA = startLBA;
        NSData *targetQ = firstSectorQ ?: [self readQSubchannelAtLBA:checkLBA];
        if (targetQ && targetQ.length >= 12) {
            const uint8_t *bytes = targetQ.bytes;
            uint8_t ctrl_adr = bytes[0];
            uint8_t tnoDec = decodeField(bytes[1], qIsBCD);
            uint8_t idxDec = decodeField(bytes[2], qIsBCD);
            
            // Pre-emphasis のチェック
            uint8_t control = (ctrl_adr >> 4) & 0x0F;
            if ((ctrl_adr & 0x0F) == 1 && tnoDec == trackNumber && (control & 0x04) == 0 && (control & 0x01) != 0) {
                hasPreEmphasis = YES;
            }
            
            if ((ctrl_adr & 0x0F) == 1 && idxDec == 0x01) {
                foundIndex01 = YES;
                index01LBA = checkLBA;
                index01Q = targetQ;
                successRead = YES;
            }
        }
    }
    
    // C. トラック1に限り、検出された INDEX 01 開始点の絶対時間を、そのままプレギャップ長とする
    if (trackNumber == 1 && foundIndex01 && index01Q) {
        const uint8_t *bytes = index01Q.bytes;
        uint32_t absMin = decodeField(bytes[7], qIsBCD);
        uint32_t absSec = decodeField(bytes[8], qIsBCD);
        uint32_t absFrame = decodeField(bytes[9], qIsBCD);
        pregapLength = (absMin * 60 + absSec) * 75 + absFrame;
    }
    
    NSLog(@"[CDReaderBridge] Track %d pregap scan completed. sectors: %u, index01Found: %d, unread: %u", trackNumber, pregapLength, foundIndex01, unreadGapSectorCount);
    PregapScanResult *result = [[PregapScanResult alloc] init];
    result.sectorCount = pregapLength;
    result.index01Found = foundIndex01;
    result.unreadSectorCount = unreadGapSectorCount;
    result.firstSectorPreEmphasis = firstSectorPreEmphasis;
    result.trackNumber = trackNumber;
    result.startLBA = startLBA;
    result.scanStartLBA = scanStartLBA;
    result.selectedScanMode = _newlySelectedScanMode;
    result.formatEvidence = self.qFormatEvidence;
    result.isFormatNewlyDetermined = _isQFormatNewlyDetermined;
    _newlySelectedScanMode = QScanModeUndetermined;
    _isQFormatNewlyDetermined = NO;
    result.startSample = makeQSample(scanStartLBA, startQ);
    result.readOKCount = readOkCount;
    result.readFailureCount = readFailCount;
    result.nonPositionCount = nonAdr1Count;
    result.index00Count = index00Count;
    result.ignoredGlitchCount = ignoredGlitchCount;
    result.finalState = state;
    result.transitionSamples = transitionSamples;
    result.boundarySamples = boundarySamples;
    result.index01Sample = foundIndex01 ? makeQSample(index01LBA, index01Q) : nil;
    result.hasPreEmphasis = hasPreEmphasis;
    result.anySectorRead = successRead;
    result.readFailures = _qReadFailures;
    result.lastQData = _lastQData;
    return result;
}

- (int)getReadSpeed {
    if (_fd < 0) {
        NSLog(@"[CDReaderBridge] getReadSpeed failed: Drive not open");
        return 0;
    }
    
    uint16_t speedKBps = 0;
    int result = ioctl(_fd, DKIOCCDGETSPEED, &speedKBps);
    if (result < 0) {
        NSLog(@"[CDReaderBridge] DKIOCCDGETSPEED failed with errno: %d (%s)", errno, strerror(errno));
        return 0;
    }
    
    int multiplier = (int)round((double)speedKBps / 176.4);
    NSLog(@"[CDReaderBridge] Current read speed: %u KB/s (approx %d x)", speedKBps, multiplier);
    return multiplier;
}

- (DriveDetails *)getDriveDetails {
    DriveDetails *details = [[DriveDetails alloc] init];
    NSMutableArray<DriveServiceNode *> *parentNodes = [NSMutableArray array];
    DriveDetails *(^fail)(DriveDetailsFailureKind, uint32_t) = ^(DriveDetailsFailureKind kind, uint32_t code) {
        details.failureKind = kind;
        details.failureCode = code;
        details.parentNodes = parentNodes;
        NSLog(@"[CDReaderBridge] getDriveDetails failed: kind=%ld, code=0x%08x", (long)kind, code);
        return details;
    };
    
    if (!_bsdName) return fail(DriveDetailsFailureKindDriveNotOpen, 0);
    
    // bsdName から IOKit サービスを探索
    CFMutableDictionaryRef matchingDict = IOBSDNameMatching(kIOMainPortDefault, 0, [_bsdName UTF8String]);
    if (!matchingDict) return fail(DriveDetailsFailureKindMatchingFailed, 0);
    
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, matchingDict);
    if (!service) return fail(DriveDetailsFailureKindServiceNotFound, 0);
    
    // 最初のサービスオブジェクトのクラス名を取得
    io_name_t className;
    if (IOObjectGetClass(service, className) == KERN_SUCCESS) {
        details.serviceClassName = @(className);
    }
    
    // IOMedia の親サービスを順に上へと辿る
    io_registry_entry_t parent = 0;
    kern_return_t kr = IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent);
    IOObjectRelease(service);
    
    IOCFPlugInInterface **plugInInterface = NULL;
    int32_t score = 0;
    
    // 1. MMC (Multimedia MMC-CD/DVD) デバイス用の UUID
    CFUUIDRef mmcClientUUID = CFUUIDGetConstantUUIDWithBytes(NULL, 0x97, 0xAB, 0xCF, 0x2C, 0x23, 0xCC, 0x11, 0xD5, 0xA0, 0xE8, 0x00, 0x30, 0x65, 0x70, 0x48, 0x66);
    // 2. 通常の SCSI デバイス用の UUID
    CFUUIDRef scsiClientUUID = CFUUIDGetConstantUUIDWithBytes(NULL, 0x7D, 0x66, 0x67, 0x8E, 0x08, 0xA2, 0x11, 0xD5, 0xA1, 0xB8, 0x00, 0x30, 0x65, 0x7D, 0x05, 0x2A);
    
    BOOL found = NO;
    BOOL isMMC = NO;
    while (kr == kIOReturnSuccess && parent != 0) {
        DriveServiceNode *node = [[DriveServiceNode alloc] init];
        if (IOObjectGetClass(parent, className) == KERN_SUCCESS) {
            node.className = @(className);
        }
        [parentNodes addObject:node];
        
        // まず MMCデバイスとして試みる
        kr = IOCreatePlugInInterfaceForService(parent,
                                               mmcClientUUID,
                                               kIOCFPlugInInterfaceID,
                                               &plugInInterface,
                                               &score);
        if (kr == kIOReturnSuccess && plugInInterface != NULL) {
            node.plugInKind = DrivePlugInKindMMC;
            found = YES;
            isMMC = YES;
            break;
        }
        
        // 失敗した場合、通常の SCSIデバイスとして試みる
        kr = IOCreatePlugInInterfaceForService(parent,
                                               scsiClientUUID,
                                               kIOCFPlugInInterfaceID,
                                               &plugInInterface,
                                               &score);
        if (kr == kIOReturnSuccess && plugInInterface != NULL) {
            node.plugInKind = DrivePlugInKindSCSI;
            found = YES;
            isMMC = NO;
            break;
        }
        
        node.plugInResultCode = (uint32_t)kr;
        
        // 失敗した場合は、さらに上の親を辿る
        io_registry_entry_t nextParent = 0;
        kr = IORegistryEntryGetParentEntry(parent, kIOServicePlane, &nextParent);
        IOObjectRelease(parent);
        parent = nextParent;
    }
    
    if (!found || !parent) {
        if (parent) IOObjectRelease(parent);
        return fail(DriveDetailsFailureKindPlugInNotFound, 0);
    }
    
    // プラグイン生成が成功した親オブジェクトの参照を解放
    IOObjectRelease(parent);
    
    SCSITaskDeviceInterface **taskDeviceInterface = NULL;
    
    // クエリ用UUID (MMC または SCSI)
    CFUUIDRef interfaceUUID;
    if (isMMC) {
        // kIOMMCDeviceInterfaceID
        interfaceUUID = CFUUIDGetConstantUUIDWithBytes(NULL, 0x1F, 0x65, 0x11, 0x06, 0x23, 0xCC, 0x11, 0xD5, 0xBB, 0xDB, 0x00, 0x30, 0x65, 0x70, 0x48, 0x66);
    } else {
        // kIOSCSITaskDeviceInterfaceID
        interfaceUUID = CFUUIDGetConstantUUIDWithBytes(NULL, 0x1B, 0xBC, 0x41, 0x32, 0x08, 0xA5, 0x11, 0xD5, 0x90, 0xED, 0x00, 0x30, 0x65, 0x7D, 0x05, 0x2A);
    }
    
    HRESULT res = (*plugInInterface)->QueryInterface(plugInInterface,
                                                     CFUUIDGetUUIDBytes(interfaceUUID),
                                                     (LPVOID *)&taskDeviceInterface);
    (*plugInInterface)->Release(plugInInterface);
    
    if (res != S_OK || !taskDeviceInterface) {
        return fail(DriveDetailsFailureKindInterfaceQueryFailed, (uint32_t)res);
    }
    
    // 最大96バイトの応答バッファを用意
    unsigned char buffer[96];
    memset(buffer, 0, sizeof(buffer));
    
    if (isMMC) {
        // 1. MMCデバイスの場合は、排他的アクセス（ObtainExclusiveAccess）を要求せずに、
        // 直接 `Inquiry` メソッドを呼び出して結果を安全に取得する。
        MMCDeviceInterface **mmcInterface = (MMCDeviceInterface **)taskDeviceInterface;
        SCSITaskStatus status = 0;
        SCSI_Sense_Data sense;
        memset(&sense, 0, sizeof(sense));
        
        kr = (*mmcInterface)->Inquiry(mmcInterface, (SCSICmd_INQUIRY_StandardData *)buffer, 96, &status, &sense);
        
        if (kr != kIOReturnSuccess) {
            return fail(DriveDetailsFailureKindInquiryFailed, kr);
        }
    } else {
        // 2. 通常の SCSI デバイスの場合（排他的アクセスが必要）
        SCSITaskInterface **task = (*taskDeviceInterface)->CreateSCSITask(taskDeviceInterface);
        if (!task) {
            (*taskDeviceInterface)->Release(taskDeviceInterface);
            return fail(DriveDetailsFailureKindTaskCreationFailed, 0);
        }
        
        SCSICommandDescriptorBlock cdb;
        memset(&cdb, 0, sizeof(cdb));
        cdb[0] = 0x12; // INQUIRY
        cdb[4] = 96;   // 転送長 (96バイト)
        
        SCSITaskSGElement sg;
        sg.address = (mach_vm_address_t)buffer;
        sg.length = 96;
        
        kr = (*task)->SetCommandDescriptorBlock(task, cdb, 6);
        if (kr == kIOReturnSuccess) {
            kr = (*task)->SetScatterGatherEntries(task, &sg, 1, 96, kSCSIDataTransfer_FromTargetToInitiator);
        }
        if (kr == kIOReturnSuccess) {
            kr = (*task)->SetTimeoutDuration(task, 5000);
        }
        
        if (kr == kIOReturnSuccess) {
            SCSITaskStatus status = 0;
            UInt64 transferred = 0;
            kr = (*task)->ExecuteTaskSync(task, NULL, &status, &transferred);
        }
        
        (*task)->Release(task);
        (*taskDeviceInterface)->Release(taskDeviceInterface);
        
        if (kr != kIOReturnSuccess) {
            return fail(DriveDetailsFailureKindTaskFailed, kr);
        }
    }
    
    // 1. 製造元、製品型番、リビジョンの抽出 (Byte 8-15, 16-31, 32-35)
    char vendor[9];
    char product[17];
    char revision[5];
    
    memcpy(vendor, &buffer[8], 8);
    vendor[8] = '\0';
    
    memcpy(product, &buffer[16], 16);
    product[16] = '\0';
    
    memcpy(revision, &buffer[32], 4);
    revision[4] = '\0';
    
    // 余計な空白をトリム
    NSString *vendorStr = [[NSString stringWithUTF8String:vendor] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSString *productStr = [[NSString stringWithUTF8String:product] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSString *revisionStr = [[NSString stringWithUTF8String:revision] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    
    details.parentNodes = parentNodes;
    details.vendor = vendorStr;
    details.product = productStr;
    details.revision = revisionStr;
    
    // 2. 転送方式 (Byte 7) と準拠規格 (Version Descriptors, Byte 58-73)
    details.inquiryFlags = buffer[7];
    NSMutableArray<NSNumber *> *versionDescriptors = [NSMutableArray array];
    for (int idx = 58; idx <= 72; idx += 2) {
        uint16_t descriptor = ((uint16_t)buffer[idx] << 8) | buffer[idx+1];
        if (descriptor != 0x0000) {
            [versionDescriptors addObject:@(descriptor)];
        }
    }
    details.versionDescriptors = versionDescriptors;
    
    if (isMMC && taskDeviceInterface) {
        MMCDeviceInterface **mmcInterface = (MMCDeviceInterface **)taskDeviceInterface;
        
        // 3. Mode Page 0x2A (CD/DVD Capabilities and Mechanical Status) の取得
        {
            unsigned char capBuf[64];
            memset(capBuf, 0, sizeof(capBuf));
            SCSITaskStatus msStatus = 0;
            SCSI_Sense_Data msSense;
            memset(&msSense, 0, sizeof(msSense));
            
            kern_return_t msKr = (*mmcInterface)->ModeSense10(mmcInterface, 0, 1, 0, 0x2A, capBuf, sizeof(capBuf), &msStatus, &msSense);
            if (msKr == kIOReturnSuccess && msStatus == 0x00) {
                uint16_t bdl = ((uint16_t)capBuf[6] << 8) | capBuf[7];
                uint32_t pageOffset = 8 + bdl;
                if (pageOffset + 5 < sizeof(capBuf) && (capBuf[pageOffset] & 0x3F) == 0x2A) {
                    uint8_t cddaCap = capBuf[pageOffset + 5];
                    details.isAccurateStreamSupported = (cddaCap & 0x02) != 0;
                    details.isC2Supported = (cddaCap & 0x10) != 0;
                    details.capabilityPageState = DriveCapabilityPageStateRead;
                    details.capabilityPageValue = cddaCap;
                } else {
                    details.capabilityPageState = DriveCapabilityPageStateUnexpectedPage;
                    details.capabilityPageValue = (pageOffset < sizeof(capBuf)) ? (capBuf[pageOffset] & 0x3F) : 0xFF;
                }
            } else {
                details.capabilityPageState = DriveCapabilityPageStateCommandFailed;
                details.capabilityPageValue = (uint8_t)msStatus;
            }
        }
        
        (*mmcInterface)->Release(mmcInterface);
    }
    
    return details;
}

@end
