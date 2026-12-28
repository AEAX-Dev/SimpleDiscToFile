//
//  CDReaderBridge.h
//  SimpleDiscToFile
//
//  Copyright (c) 2026 AEAX
//  https://github.com/AEAX-Dev
//

#import <Foundation/Foundation.h>

@interface OpticalDriveInfo : NSObject

@property (nonatomic, assign) uint64_t registryEntryID;
@property (nonatomic, copy) NSString *vendor;  // メーカー名（取得できなければ空文字）
@property (nonatomic, copy) NSString *product; // 製品名（取得できなければ空文字）
@property (nonatomic, copy) NSString *bsdName;

@end

// このブリッジは、ドライブから読み取れた値と失敗の種類だけを返す。画面やログに出す文章は呼び出し側が作る。

// SCSI コマンドが失敗した段階
typedef NS_ENUM(NSInteger, DriveCommandFailureStage) {
    DriveCommandFailureStageNoSession,      // 排他セッションが開始されていない
    DriveCommandFailureStageCreateTask,     // SCSITask を作れない
    DriveCommandFailureStageAllocateBuffer, // 受信バッファを確保できない
    DriveCommandFailureStageSetCommand,     // コマンド (CDB) を設定できない
    DriveCommandFailureStageSetBuffer,      // 受信バッファ (SG エントリ) を設定できない
    DriveCommandFailureStageSetUp,          // 上記以外の送信準備に失敗した
    DriveCommandFailureStageExecute         // コマンドの実行に失敗した
};

// SCSI コマンドの失敗内容
@interface DriveCommandFailure : NSObject

@property (nonatomic, assign) DriveCommandFailureStage stage;
@property (nonatomic, assign) uint32_t resultCode; // IOReturn
@property (nonatomic, assign) uint8_t scsiStatus;
@property (nonatomic, assign) uint8_t senseKey;
@property (nonatomic, assign) uint8_t asc;
@property (nonatomic, assign) uint8_t ascq;
@property (nonatomic, assign) uint64_t transferredBytes; // 読み出しコマンドのみ
@property (nonatomic, assign) uint32_t expectedBytes;    // 読み出しコマンドのみ

@end

// 排他アクセスを取得できなかった理由
typedef NS_ENUM(NSInteger, ExclusiveSessionFailureKind) {
    ExclusiveSessionFailureKindDriveNotFound,            // ドライブが見つからない
    ExclusiveSessionFailureKindPlugInUnavailable,        // MMC プラグインを作れない
    ExclusiveSessionFailureKindMMCInterfaceUnavailable,  // MMCDeviceInterface を取得できない
    ExclusiveSessionFailureKindTaskInterfaceUnavailable, // SCSITaskDeviceInterface を取得できない
    ExclusiveSessionFailureKindMediaMounted,             // ディスクがマウントされたまま (kIOReturnBusy)
    ExclusiveSessionFailureKindInUse,                    // 他のアプリが排他アクセス中 (kIOReturnExclusiveAccess)
    ExclusiveSessionFailureKindNotPermitted,             // 権限がない
    ExclusiveSessionFailureKindAccessFailed              // それ以外の理由で排他アクセスを取得できない
};

@interface ExclusiveSessionFailure : NSObject

@property (nonatomic, assign) ExclusiveSessionFailureKind kind;
@property (nonatomic, assign) uint32_t resultCode; // 失敗した呼び出しの結果コード (IOReturn または HRESULT)
@property (nonatomic, copy) NSArray<NSString *> *parentClassNames;   // たどった親サービスのクラス名（近い順）
@property (nonatomic, copy) NSArray<NSNumber *> *accessResultCodes;  // ObtainExclusiveAccess の各回の結果コード
@property (nonatomic, assign) int maxAccessAttempts;                 // ObtainExclusiveAccess を試す最大回数

@end

// ドライブの詳細情報を取得できなかった理由
typedef NS_ENUM(NSInteger, DriveDetailsFailureKind) {
    DriveDetailsFailureKindNone,
    DriveDetailsFailureKindDriveNotOpen,
    DriveDetailsFailureKindMatchingFailed,
    DriveDetailsFailureKindServiceNotFound,
    DriveDetailsFailureKindPlugInNotFound,
    DriveDetailsFailureKindInterfaceQueryFailed,
    DriveDetailsFailureKindInquiryFailed,
    DriveDetailsFailureKindTaskCreationFailed,
    DriveDetailsFailureKindTaskFailed
};

typedef NS_ENUM(NSInteger, DrivePlugInKind) {
    DrivePlugInKindNone,
    DrivePlugInKindMMC,
    DrivePlugInKindSCSI
};

// 詳細情報の取得でたどった親サービス 1 つ分
@interface DriveServiceNode : NSObject

@property (nonatomic, copy) NSString *className;
@property (nonatomic, assign) DrivePlugInKind plugInKind;
@property (nonatomic, assign) uint32_t plugInResultCode; // プラグインを作れなかったときの結果コード

@end

// Mode Page 0x2A (CD/DVD Capabilities) を読めたか
typedef NS_ENUM(NSInteger, DriveCapabilityPageState) {
    DriveCapabilityPageStateNotRead,
    DriveCapabilityPageStateRead,
    DriveCapabilityPageStateUnexpectedPage,
    DriveCapabilityPageStateCommandFailed
};

@interface DriveDetails : NSObject

@property (nonatomic, assign) DriveDetailsFailureKind failureKind;
@property (nonatomic, assign) uint32_t failureCode;
@property (nonatomic, copy) NSString *serviceClassName;
@property (nonatomic, copy) NSArray<DriveServiceNode *> *parentNodes;
@property (nonatomic, copy) NSString *vendor;   // 取得できなければ nil
@property (nonatomic, copy) NSString *product;  // 取得できなければ nil
@property (nonatomic, copy) NSString *revision; // 取得できなければ nil
@property (nonatomic, assign) uint8_t inquiryFlags;                   // INQUIRY の Byte 7（転送方式）
@property (nonatomic, copy) NSArray<NSNumber *> *versionDescriptors;  // INQUIRY の Byte 58-73（準拠規格、0 を除く）
@property (nonatomic, assign) DriveCapabilityPageState capabilityPageState;
@property (nonatomic, assign) uint8_t capabilityPageValue; // Read: Byte 5、UnexpectedPage: 返されたページコード、CommandFailed: SCSI Status
@property (nonatomic, assign) BOOL isC2Supported;
@property (nonatomic, assign) BOOL isAccurateStreamSupported;

@end

// TOC の値が BCD か Binary かを決めた根拠
typedef NS_ENUM(NSInteger, TOCFormatEvidenceKind) {
    TOCFormatEvidenceKindNonBCDTrackCount,     // A0/A1 のトラック番号が BCD にない値
    TOCFormatEvidenceKindNonBCDLeadOut,        // Lead-Out の時間が BCD にない値
    TOCFormatEvidenceKindNonBCDTrackNumber,    // トラック番号が BCD にない値
    TOCFormatEvidenceKindNonBCDTrackTime,      // トラックの開始時間が BCD にない値
    TOCFormatEvidenceKindTrackCountMatchesBCD, // 最終トラック番号が BCD なら実トラック数と一致する
    TOCFormatEvidenceKindSecondOutOfRange,     // Binary なら秒が 60 以上
    TOCFormatEvidenceKindFrameOutOfRange,      // Binary ならフレームが 75 以上
    TOCFormatEvidenceKindNoDifference,         // どちらで読んでも同じ値
    TOCFormatEvidenceKindTrack2MatchesBCD,     // トラック 2 の位置を実際に読むと BCD で一致した
    TOCFormatEvidenceKindTrack2AssumedBinary   // トラック 2 の位置を実際に読んでも BCD と言えなかった
};

@interface TOCFormatEvidence : NSObject

@property (nonatomic, assign) BOOL isBCD;
@property (nonatomic, assign) TOCFormatEvidenceKind kind;
@property (nonatomic, assign) uint8_t point;  // 根拠になったエントリの番号
@property (nonatomic, assign) uint8_t minute; // 根拠になったエントリの生の値（トラック番号が根拠ならその値）
@property (nonatomic, assign) uint8_t second;
@property (nonatomic, assign) uint8_t frame;
@property (nonatomic, assign) int trackCount; // 実トラック数
@property (nonatomic, assign) uint32_t lba;   // 照合したトラック 2 の候補 LBA

@end

// Q サブチャネルの読み出し方式
typedef NS_ENUM(NSInteger, QScanMode) {
    QScanModeUndetermined = 0,
    QScanModeQCDDA,     // SubChannelQ + CDDA
    QScanModeQUnknown,  // SubChannelQ + Unknown
    QScanModePackCDDA,  // SubChannelPack + CDDA
    QScanModeAllCDDA,   // SectorAreaAll + CDDA
    QScanModeUserQCDDA, // User + SubChannelQ (2368 bytes) 一括要求
    QScanModeNotFound   // 解析中のトラックの読み始めでは、どの方式でも読めなかった（次のトラックで改めて判定する）
};

// Q サブチャネルの値が BCD か Binary かを決めた根拠
typedef NS_ENUM(NSInteger, QFormatEvidenceKind) {
    QFormatEvidenceKindRawPW,         // RAW P-W から取り出した値なので必ず BCD
    QFormatEvidenceKindMatchedBinary, // 位置のわかっているセクタのフレーム値が Binary で一致した
    QFormatEvidenceKindMatchedBCD,    // 位置のわかっているセクタのフレーム値が BCD で一致した
    QFormatEvidenceKindUndetermined   // 照合できなかった（BCD とみなす）
};

@interface QFormatEvidence : NSObject

@property (nonatomic, assign) BOOL isBCD;
@property (nonatomic, assign) QFormatEvidenceKind kind;
@property (nonatomic, assign) uint32_t lba;  // 照合したセクタ
@property (nonatomic, assign) uint8_t frame; // 照合したセクタの生のフレーム値

@end

// 1 セクタ分の Q サブチャネル（読めなければ data は nil）
@interface QSubchannelSample : NSObject

@property (nonatomic, assign) uint32_t lba;
@property (nonatomic, copy) NSData *data;

@end

// Q サブチャネルを読めなかった 1 回分の記録
@interface QReadFailure : NSObject

@property (nonatomic, assign) QScanMode mode;
@property (nonatomic, assign) uint32_t lba;
@property (nonatomic, assign) BOOL usedExclusiveSession;
@property (nonatomic, strong) DriveCommandFailure *commandFailure; // 排他セッション中の失敗（コマンドは成功したがデータが足りなければ nil）
@property (nonatomic, assign) int ioctlResult;                     // 排他セッション外の失敗
@property (nonatomic, assign) int ioctlErrno;

@end

// 1トラック分のギャップ解析で読み取れた事実。代わりの長さや表示をどうするかは呼び出し側が決める
@interface PregapScanResult : NSObject

@property (nonatomic, assign) uint32_t sectorCount;       // 測れた INDEX 00 の長さ（見つからなければ 0）
@property (nonatomic, assign) BOOL index01Found;          // INDEX 01（曲の開始点）を読み取れたか
@property (nonatomic, assign) uint32_t unreadSectorCount; // ギャップの可能性がある範囲（前の曲だと確認できた最後のセクタより後ろ）で読めなかったセクタ数
@property (nonatomic, strong) NSNumber *firstSectorPreEmphasis; // 先頭セクタのプリエンファシス（読めなければ nil）

// 以下は診断ログ用
@property (nonatomic, assign) uint8_t trackNumber;
@property (nonatomic, assign) uint32_t startLBA;
@property (nonatomic, assign) uint32_t scanStartLBA;
@property (nonatomic, assign) QScanMode selectedScanMode; // 前回の解析より後に読み出し方式を選んだときだけ、その方式
@property (nonatomic, strong) QFormatEvidence *formatEvidence;
@property (nonatomic, assign) BOOL isFormatNewlyDetermined; // 前回の解析より後に formatEvidence が決まったか
@property (nonatomic, strong) QSubchannelSample *startSample;
@property (nonatomic, assign) uint32_t readOKCount;
@property (nonatomic, assign) uint32_t readFailureCount;
@property (nonatomic, assign) uint32_t nonPositionCount; // 位置情報 (ADR=1) ではなかったセクタ数
@property (nonatomic, assign) uint32_t index00Count;
@property (nonatomic, assign) uint32_t ignoredGlitchCount;
@property (nonatomic, assign) int finalState;
@property (nonatomic, copy) NSArray<QSubchannelSample *> *transitionSamples; // トラック番号か INDEX が変わった所の、直前と直後の組
@property (nonatomic, copy) NSArray<QSubchannelSample *> *boundarySamples;   // 開始位置の前後
@property (nonatomic, strong) QSubchannelSample *index01Sample;
@property (nonatomic, assign) BOOL hasPreEmphasis;
@property (nonatomic, assign) BOOL anySectorRead;
@property (nonatomic, copy) NSArray<QReadFailure *> *readFailures; // 先頭の一部だけ
@property (nonatomic, copy) NSData *lastQData;

@end

// readSectors の outC2ErrorsFound に入る値: C2 を要求したが、ドライブから C2 情報を取得できなかった（エラー 0 件とは区別する）
static const int CDReaderC2Unavailable = -1;

@interface CDReaderBridge : NSObject

@property (nonatomic, strong) NSArray<NSNumber *> *lastTOCTrackPreEmphasisFlags;
@property (nonatomic, strong) NSArray<NSNumber *> *lastC2ErrorSectorOffsets;
@property (nonatomic, strong) TOCFormatEvidence *tocFormatEvidence; // 直前の readTOC で値の形式を決めた根拠
@property (nonatomic, strong) QFormatEvidence *qFormatEvidence;     // Q サブチャネルの値の形式を決めた根拠（未判定なら nil）
@property (nonatomic, readonly) QScanMode qScanMode;                // 今選ばれている Q サブチャネルの読み出し方式

// 利用可能なCD-ROM/光学ドライブのBSD名（例: @["disk4"]）のリストを取得する（ディスク挿入中のみ）
+ (NSArray<NSString *> *)findCDDrives;

// 接続されている光学ドライブ（ディスク未挿入も含む）の詳細情報リストを取得する
+ (NSArray<OpticalDriveInfo *> *)findOpticalDrives;

// メディア（IOCDMedia）の挿入・取り出しおよび光学ドライブの接続変化を監視する
- (void)startMediaMonitoringWithInsertHandler:(void (^)(void))onInsert
                                 ejectHandler:(void (^)(void))onEject
                           driveChangeHandler:(void (^)(void))onDriveChange;
- (void)stopMediaMonitoring;

// 指定したデバイス（例: "disk4"）を開く
- (BOOL)openDrive:(NSString *)bsdName;
- (void)closeDrive;
- (BOOL)isDriveOpen; // _fd >= 0 かどうかを返す

// 現在挿入されているCDのTOC（目次）情報をLBA（Logical Block Address）で取得する
// 返り値は各トラックの開始LBAの配列。最後の要素はリードアウト（終了位置）LBA。
// 失敗した場合は nil を返す
- (NSArray<NSNumber *> *)readTOC;

// ディスクをイジェクト（トレイオープン）する
- (BOOL)ejectDisk;

// 指定したLBAからセクタ数分RAWデータを読み出す。C2エラーチェック対応版。
- (NSData *)readSectors:(uint32_t)startLBA 
            sectorCount:(uint32_t)sectorCount 
      requestC2Checking:(BOOL)requestC2Checking
       outC2ErrorsFound:(int *)outC2ErrorsFound;

// 指定したLBAのQサブチャネルデータ（16バイト）を読み出す
- (NSData *)readQSubchannelAtLBA:(uint32_t)lba;

// 指定したトラックのプレギャップ（INDEX 00）をスキャンし、読み取れた結果を返す。ドライブが開かれていなければ nil を返す
- (PregapScanResult *)detectPregapForTrack:(uint8_t)trackNumber startLBA:(uint32_t)startLBA;

// ドライブの現在の読み込み速度（倍速値、例: 24）を取得する。失敗時や取得不可時は 0 を返す。
- (int)getReadSpeed;

// ドライブの物理詳細情報を取得する (IDENTIFY / INQUIRY)
- (DriveDetails *)getDriveDetails;

// 排他アクセスセッションの管理（SCSITask経由での直接コマンド発行用）
// 取得できなければ理由を返す。成功したら nil を返す
- (ExclusiveSessionFailure *)startExclusiveSession:(NSString *)bsdName;
- (void)endExclusiveSession;
- (BOOL)isInExclusiveSession;

// 保持中の排他アクセスセッションで、今もドライブに命令を出せるか（ドライブは動かさない）。
// Mac のスリープなどでドライブが接続し直されると、セッションを保持したままでも NO になる
- (BOOL)isExclusiveSessionUsable;

// 排他アクセスセッション中に SCSI START STOP UNIT (0x1B) でモーターを起動(YES)/停止(NO)する
- (BOOL)setMotorRunning:(BOOL)running failure:(DriveCommandFailure **)outFailure;

// 排他アクセスセッション中に SCSI SET CD SPEED (0xBB) で読み込み速度を設定する
- (BOOL)setReadSpeedExclusive:(uint16_t)multiplier failure:(DriveCommandFailure **)outFailure;

// 排他アクセスセッション中に SCSI START STOP UNIT (0x1B, LoEj=1) でディスクをイジェクトする
- (BOOL)ejectDriveExclusive:(DriveCommandFailure **)outFailure;

// 排他アクセスセッション中に SCSI PREVENT ALLOW MEDIUM REMOVAL (0x1E) でメディア取り出しロックを設定(YES)/解除(NO)する
- (BOOL)setMediumRemovalPrevented:(BOOL)prevented failure:(DriveCommandFailure **)outFailure;

// 排他アクセスセッション中にメディアの状態を確認する（GET EVENT STATUS NOTIFICATION 0x4A）
// 戻り値: 0 = メディアあり, 1 = メディア取り出し/トレイオープン, 2 = 物理イジェクトボタン押下要求, -1 = 取得不可
- (int)pollExclusiveMediaStatus;

// ドライブが C2 エラーポインタの取得をサポートしているか MODE SENSE で問い合わせる
- (BOOL)checkC2Support;

// 現在のオープン中ドライブで Q サブチャネルの読み出し方式と BCD/Binary 形式を事前判定する
- (void)probeQSubchannelCapabilities;

// Q サブチャネルの読み出し方式と BCD/Binary 判定状態をリセットする（排他セッションでの再解析用）
- (void)resetQSubchannelScanState;

@end
