#import <XCTest/XCTest.h>
#import <objc/runtime.h>
#import <sqlite3.h>
#import "BTPeerManager.h"
#import "BTBloomFilter.h"
#import "BTPeerProvider.h"
#import "BTBlockProvider.h"
#import "BTTxProvider.h"
#import "BTSettings.h"
#import "BTTx.h"
#import "../TestData/BTTxTestData.h"
#import "BTIn.h"
#import "BTTxBuilder.h"
#import "BTOut.h"
#import "BTAddress.h"
#import "BTAddressManager.h"
#import "BTHDAccount.h"
#import "BTHDAccountAddressProvider.h"
#import "NSString+Base58.h"
#import "NSMutableData+Bitcoin.h"
#import "NSData+Bitcoin.h"
#import "NSData+Hash.h"
#import "FMDatabaseAdditions.h"

@interface StalledPeerOutput : NSOutputStream
@property(nonatomic) NSInteger result;
@property(nonatomic) NSUInteger attempts;
@end

@implementation StalledPeerOutput
- (BOOL)hasSpaceAvailable { return self.attempts < 3; }
- (NSError *)streamError { return [NSError errorWithDomain:NSPOSIXErrorDomain code:32 userInfo:nil]; }
- (NSInteger)write:(const uint8_t *)buffer maxLength:(NSUInteger)len {
    self.attempts++;
    return MIN(self.result, (NSInteger)len);
}
@end

@interface BTPeer (MainnetTests)
@property(atomic, strong) NSArray<NSData *> *verifiedHeaders;
@property(atomic, readonly) int64_t feeFilter;
- (NSData *)resumeRecordForBlock:(BTBlock *)block;
+ (NSArray<NSData *> *)restoreHeaders:(NSData *)record provider:(BTBlockProvider *)provider;
- (BTBlock *)localChainTip;
- (void)disconnectWithError:(NSError *)error;
- (void)acceptVersionMessage:(NSData *)message;
- (void)acceptVerAckMessage:(NSData *)message;
- (void)sendPingMessage;
- (void)acceptPongMessage:(NSData *)message;
- (void)acceptFeeFilterMessage:(NSData *)message;
- (void)acceptInvMessage:(NSData *)message;
- (void)acceptGetDataMessage:(NSData *)message;
- (void)acceptNotFoundMessage:(NSData *)message;
- (void)finishHandshake;
- (void)acceptMessage:(NSData *)message type:(NSString *)type;
- (void)processMessage:(NSData *)message type:(NSString *)type;
- (BOOL)appendMainnetHeader:(BTBlock *)header;
- (void)acceptMainnetHeaders:(NSData *)message;
- (void)acceptHistoricalHeaders:(NSData *)message throughHeight:(uint32_t)height hash:(NSData *)hash;
- (void)acceptTxMessage:(NSData *)message;
- (void)sendHeadersRequest:(NSArray *)locators stop:(NSData *)hashStop;
@end

// Long, hash-linked fixtures exercise real difficulty transitions and work
// accumulation. Only the proof-of-work check is replaced for synthetic blocks.
@interface SyntheticSyncHeader : BTBlock
@property(nonatomic) BOOL checked;
@end

@implementation SyntheticSyncHeader
- (BOOL)isValid {
    self.checked = YES;
    return YES;
}
@end

static SyntheticSyncHeader *syncHeader(uint32_t index, NSData *parent, uint32_t nonce) {
    // Make the first-to-last time span of each period exactly TARGET_TIMESPAN.
    uint32_t interval = BLOCK_DIFFICULTY_INTERVAL;
    uint32_t time = 1000000000 + (index / interval) * (TARGET_TIMESPAN + 600)
            + (uint64_t)(index % interval) * TARGET_TIMESPAN / (interval - 1);
    NSMutableData *wire = [NSMutableData data];
    [wire appendUInt32:1];
    [wire appendData:parent ?: [NSMutableData dataWithLength:32]];
    [wire increaseLengthBy:32];
    [wire appendUInt32:time];
    [wire appendUInt32:0x1701f0a3];
    [wire appendUInt32:nonce];
    SyntheticSyncHeader *header = [SyntheticSyncHeader blockWithMessage:wire];
    header.isMain = YES;
    return header;
}

@interface BTPeerManager (MainnetTests)
- (void)verifyRestoredTip:(BTBlock *)tip checkpoint:(BTBlock *)checkpoint
               candidates:(NSEnumerator *)candidates tryDNS:(BOOL)tryDNS
               completion:(void (^)(BOOL))completion;
- (void)announceTransaction:(BTTx *)transaction;
- (void)expireAnnouncement:(NSData *)hash participants:(NSHashTable<BTPeer *> *)participants;
- (void)removeConfirmedTransactionsInBlocks:(NSArray<BTBlock *> *)blocks;
- (void)setBlockHeight:(uint)height forTxHashes:(NSArray *)txHashes;
- (NSArray *)localPeersWithMaxPeerCount:(int)maxPeerCount;
- (void)tryNextFeePeer;
- (NSArray *)feeProbeBatchFrom:(NSArray *)peers;
- (BTPeer *)feeStandby;
- (void)feeSearchActivityChanged:(NSNotification *)notification;
- (void)checkInitialHeightFromPeer:(BTPeer *)peer;
- (void)syncTimeout;
- (void)scheduleSyncTimeoutAfter:(NSTimeInterval)delay;
- (void)syncStopped:(BOOL)notify;
- (BOOL)hasLocalTipForPeer:(BTPeer *)peer;
- (BOOL)prepareLocalChainForPeer:(BTPeer *)peer;
- (BOOL)verifyRelayedBlocks:(NSArray *)blocks fromPeer:(BTPeer *)peer;
@end

@interface BTTxProvider (MainnetTests)
- (NSArray *)getInAddresses:(BTTx *)tx inDatabase:(FMDatabase *)db;
- (BOOL)saveTransaction:(BTTx *)tx inDatabase:(FMDatabase *)db;
@end

@interface BTBlockProvider (MainnetTests)
- (BOOL)saveMainChainBlocks:(NSArray *)blocks addingFromIndex:(NSUInteger)index inDatabase:(FMDatabase *)db;
- (BOOL)rollbackForkFrom:(BTBlock *)tip to:(BTBlock *)ancestor inDatabase:(FMDatabase *)db;
@end

@interface HeaderTestPeer : BTPeer
@property(strong) BTBlockChain *walletChain;
@property(copy) NSArray *locators;
@property NSUInteger requests;
@property NSTimeInterval headerTime;
@property BOOL closed;
@property BOOL requestedMempool;
@property(copy) NSData *announcedHash;
@property(copy) NSArray *requestedTx;
@property(copy) NSArray *requestedBlocks;
- (void)requestRelayTransaction:(NSData *)hash;
@end

@implementation HeaderTestPeer
- (void)requestRelayTransaction:(NSData *)hash {
    [super sendGetDataMessageWithTxHashes:@[hash] andBlockHashes:@[]];
}
- (BTBlock *)localChainTip { return self.walletChain ? self.walletChain.lastBlock : [super localChainTip]; }
- (void)sendHeadersRequest:(NSArray *)locators stop:(NSData *)hashStop {
    self.locators = locators;
    self.requests++;
}
- (void)disconnectPeer {
    [NSObject cancelPreviousPerformRequestsWithTarget:self]; // Match BTPeer's timeout cleanup on the shared test run loop.
    self.closed = YES;
    [self setValue:@(BTPeerStatusDisconnected) forKey:@"status"];
}
- (void)sendGetDataMessageWithTxHashes:(NSArray *)txHashes andBlockHashes:(NSArray *)blockHashes {
    self.requestedTx = txHashes;
    self.requestedBlocks = blockHashes;
}
- (void)connectSucceed {}
- (void)sendInvMessageWithTxHash:(NSData *)hash { self.announcedHash = hash; }
- (void)sendMemPoolMessage { self.requestedMempool = YES; }
@end

@interface FailingDecodePeer : BTPeer
@end

@implementation FailingDecodePeer
- (void)acceptTxMessage:(NSData *)message {
    [NSException raise:NSRangeException format:@"Simulated decoder failure"];
}
@end

@interface PaymentTestPeer : BTPeer
@property(copy) NSString *command;
@property(copy) NSData *payload;
@end

@implementation PaymentTestPeer
- (void)sendMessage:(NSData *)message type:(NSString *)type {
    self.command = type;
    self.payload = message;
}
@end

// Replace only the socket transport. Header parsing, handshake and completion use BTPeer.
@interface RestoreHeaderTestPeer : BTPeer
@property(copy) NSArray *locators;
@property(copy) NSData *stopHash;
@property(strong) NSOutputStream *memoryStream;
@end

@implementation RestoreHeaderTestPeer
- (void)disconnectWithError:(NSError *)error {
    [self setValue:nil forKey:@"runLoop"]; // The borrowed XCTest run loop must keep running.
    [super disconnectWithError:error];
}
- (void)connectPeer {
    if (self.memoryStream) {
        [self.memoryStream open];
        [self setValue:self.memoryStream forKey:@"outputStream"];
        [self setValue:[NSMutableData data] forKey:@"outputBuffer"];
    }
    [self setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [self setValue:@(BTPeerStatusConnecting) forKey:@"status"];
    [self setValue:@YES forKey:@"sentVerAck"];
    [self acceptVerAckMessage:nil];
}
- (void)sendHeadersRequest:(NSArray *)locators stop:(NSData *)hashStop {
    self.locators = locators;
    self.stopHash = hashStop;
    if (self.memoryStream) [super sendHeadersRequest:locators stop:hashStop];
}
@end

@interface HeaderTestChain : NSObject
@property(strong) BTBlock *lastBlock;
@property(strong) BTBlock *ancestor;
@end

@implementation HeaderTestChain
- (BTBlock *)getBlock:(NSData *)hash {
    if ([hash isEqual:self.lastBlock.blockHash]) return self.lastBlock;
    return [hash isEqual:self.ancestor.blockHash] ? self.ancestor : nil;
}
- (BOOL)rollbackForkFrom:(BTBlock *)tip to:(BTBlock *)ancestor {
    if (tip != self.lastBlock || ancestor != self.ancestor) return NO;
    self.lastBlock = ancestor;
    return YES;
}
@end

@interface HeaderTestManager : BTPeerManager
@property BOOL alreadySynced;
@property(strong) NSMutableArray *registered;
@property(strong) BTTx *lastRegisteredTx;
@property(strong) BTBlock *filterTip;
@end

@implementation HeaderTestManager
- (NSData *)peerBloomFilter:(BTPeer *)peer {
    self.filterTip = self.blockChain.lastBlock;
    return [NSData data];
}
- (BOOL)doneSyncFromSPV { return self.alreadySynced; }
- (BOOL)registerTransaction:(BTTx *)tx fromPeer:(BTPeer *)peer confirmed:(BOOL)confirmed {
    self.lastRegisteredTx = tx;
    [self.registered addObject:@[tx.txHash, @(confirmed)]];
    return YES;
}
@end

@interface HeaderBatchChain : BTBlockChain
@property(strong) NSMutableDictionary *stored;
@property(copy) void (^duringSave)(void);
@end

@implementation HeaderBatchChain
- (int)getBlockCount { return (int)self.stored.count; }
- (BTBlock *)getBlock:(NSData *)hash { return self.stored[hash]; }
- (BOOL)rollbackForkFrom:(BTBlock *)tip to:(BTBlock *)ancestor {
    if (tip != self.lastBlock || ![tip.blockPrev isEqual:ancestor.blockHash]) return NO;
    [self.stored removeObjectForKey:tip.blockHash];
    [self setValue:ancestor forKey:@"lastBlock"];
    return YES;
}
- (BOOL)saveMainChainBlocks:(NSArray *)blocks addingFromIndex:(NSUInteger)index {
    if (self.duringSave) self.duringSave();
    for (NSUInteger i = index; i < blocks.count; i++) {
        BTBlock *block = blocks[i];
        self.stored[block.blockHash] = block;
    }
    return YES;
}
@end

@interface ResumeBlockProvider : BTBlockProvider
@property (nonatomic, copy) NSArray *blocks;
@end

@implementation ResumeBlockProvider
- (NSArray *)getBlocksWithLimit:(NSInteger)limit { return self.blocks; }
@end

@interface ResumeTestManager : HeaderTestManager
@end

@implementation ResumeTestManager
- (void)reconnect {}
- (void)peerNetworkError:(BTPeer *)peer {
    [[self valueForKey:@"mutableConnectedPeers"] removeObject:peer];
}
@end

@interface DiscoveryTestManager : HeaderTestManager
@property(copy) NSArray *feeSeeds;
@property(copy) NSArray *ordinarySeeds;
@property NSUInteger ordinaryLookups;
@property NSUInteger bloomLookups;
@property NSUInteger searches;
@property(strong) XCTestExpectation *retry;
@property(strong) NSMutableArray *pendingLimits;
@property(strong) NSMutableArray *pendingDNS;
@property(copy) NSArray *localPeers;
@property int peerLimit;
@property BOOL backgroundDuringLookup;
@end

@implementation DiscoveryTestManager
- (NSArray *)peersFromDNSWithBloom:(BOOL)bloom {
    if (!bloom) {
        self.ordinaryLookups++;
        return self.ordinarySeeds ?: @[];
    }
    self.bloomLookups++;
    if (self.backgroundDuringLookup) {
        [self feeSearchActivityChanged:[NSNotification notificationWithName:UIApplicationDidEnterBackgroundNotification object:nil]];
    }
    return self.feeSeeds ?: @[];
}
- (void)maxPeerCountWithCompletion:(void (^)(int))completion {
    if (self.pendingLimits) [self.pendingLimits addObject:[completion copy]];
    else completion(self.peerLimit ?: 2);
}
- (void)resolvePeersWithBloom:(BOOL)bloom completion:(void (^)(NSArray *))completion {
    if (self.pendingDNS) [self.pendingDNS addObject:[completion copy]];
    else completion([self peersFromDNSWithBloom:bloom]);
}
- (NSArray *)localPeersWithMaxPeerCount:(int)count {
    if (self.localPeers) return self.localPeers;
    if (self.ordinarySeeds) return [super localPeersWithMaxPeerCount:count];
    if (++self.searches == 2) [self.retry fulfill];
    return @[];
}
- (NSData *)peerBloomFilter:(BTPeer *)peer { return @"01".hexToData; }
@end

@interface DiscoveryTestPeer : HeaderTestPeer
@property(strong) NSMutableArray *messages;
@end

@implementation DiscoveryTestPeer
- (void)connectFail {}
- (void)connectError {}
- (void)sendFilterLoadMessage:(NSData *)filter { [self.messages addObject:filter]; }
- (void)sendMemPoolMessage { [self.messages addObject:@"mempool"]; }
@end

@interface FeeTestPeer : DiscoveryTestPeer
@property(copy) NSData *probeFilter;
@property(strong) XCTestExpectation *started;
@end

@implementation FeeTestPeer
- (void)connectPeer {
    [self connectWithVersion:70016 services:NODE_NETWORK | NODE_BLOOM | NODE_WITNESS];
    [self.started fulfill];
}
- (void)connectWithVersion:(uint32_t)protocol services:(uint64_t)services {
    self.messages = [NSMutableArray array];
    [self setValue:@(BTPeerStatusConnecting) forKey:@"status"];
    NSMutableData *version = [NSMutableData data];
    [version appendUInt32:protocol];
    [version appendUInt64:services];
    [version increaseLengthBy:69];
    [version appendUInt32:977762];
    [version appendUInt8:1];
    [self acceptVersionMessage:version];
    if (!self.closed) [self acceptVerAckMessage:nil];
}
- (void)sendMessage:(NSData *)message type:(NSString *)type {
    if ([type isEqual:MSG_FILTERLOAD]) self.probeFilter = message;
}
@end

@interface BTHDAccount (ChangeTests)
- (NSString *)getNewChangeAddressForPathType:(PathType)path;
@end

@interface SegwitTestAccount : BTHDAccount
@end

@implementation SegwitTestAccount
- (BTBIP32Key *)masterKey:(NSString *)password {
    return [[BTBIP32Key alloc] initWithSeed:[NSMutableData dataWithLength:64]];
}
@end

@interface BTMainnetSyncTests : XCTestCase
@property(nonatomic, strong) BTBlock *originalCheckpoint;
@end

@implementation BTMainnetSyncTests

- (void)setUp {
    [super setUp];
    self.originalCheckpoint = BTBlockChain.instance.spvCheckpoint;
    [BTBlockChain.instance setValue:[self blockAtIndex:0] forKey:@"spvCheckpoint"];
}

- (void)tearDown {
    [BTBlockChain.instance setValue:self.originalCheckpoint forKey:@"spvCheckpoint"];
    [super tearDown];
}

- (void)testMempoolAcceptsOutputsAtTheSendMinimum {
    XCTAssertEqual(TX_MIN_OUTPUT_AMOUNT, 546u);
    for (NSString *script in @[@"a914000000000000000000000000000000000000000087",
                                @"76a914000000000000000000000000000000000000000088ac"]) {
        for (NSNumber *amount in @[@0, @545, @546, @547, @5000, @5460]) {
            BTTx *tx = [BTTx new];
            [tx addOutputScript:script.hexToData amount:amount.unsignedLongLongValue];
            XCTAssertEqual(tx.hasDustOut, amount.integerValue < 546);
            [tx addOutputScript:script.hexToData amount:546];
            XCTAssertEqual(tx.hasDustOut, amount.integerValue < 546);
            [tx addOutputScript:script.hexToData amount:545];
            XCTAssertTrue(tx.hasDustOut);
        }
    }
}

- (void)testOutputWaitsForNextEventAndClosesOnWriteError {
    BTPeer *peer = [BTPeer new];
    [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
    StalledPeerOutput *stream = [StalledPeerOutput new];
    NSMutableData *queued = [NSMutableData dataWithLength:12];
    [peer setValue:stream forKey:@"outputStream"];
    [peer setValue:queued forKey:@"outputBuffer"];
    [peer stream:stream handleEvent:NSStreamEventHasSpaceAvailable];
    XCTAssertEqual(stream.attempts, 1u);
    XCTAssertEqual(queued.length, 12u);
    XCTAssertEqual(peer.status, BTPeerStatusConnected);
    stream.result = 12;
    [peer stream:stream handleEvent:NSStreamEventHasSpaceAvailable];
    XCTAssertEqual(queued.length, 0u);
    queued.length = 5;
    stream.result = -1;
    [peer stream:stream handleEvent:NSStreamEventHasSpaceAvailable];
    XCTAssertEqual(peer.status, BTPeerStatusDisconnected);
}

- (void)testSplitPaymentsDistinguishFeeShortfallFromMissingInputs {
    NSString *change = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
    NSArray *to = @[@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"];
    BTTxBuilder *builder = [BTTxBuilder instance];
    BTAddress *address = [BTAddress new];
    [address setValue:change forKey:@"address"];
    address.pubKey = [NSMutableData dataWithLength:33];
    for (NSNumber *amount in @[@0, @546, @100000]) {
        BTTx *prev = [BTTx new];
        if (amount.intValue) [prev addOutputAddress:change amount:amount.unsignedLongLongValue];
        for (BTOut *out in prev.outs) out.txHash = [NSMutableData dataWithLength:32];
        for (NSNumber *hd in @[@YES, @NO]) {
            NSError *error = nil;
            NSArray *txs = hd.boolValue ?
                [builder buildSplitCoinTxsWithOutputs:prev.outs toAddresses:to amounts:@[amount]
                        changeAddress:change andError:&error coin:BCC] :
                [builder buildBccTxsForAddress:address andScriptPubKey:address.scriptPubKey andAmount:@[amount]
                        andAddress:to andChangeAddress:change andUnspentOuts:prev.outs andError:&error];
            if (amount.intValue == 100000) {
                XCTAssertNil(error);
                XCTAssertEqual(txs.count, 1u);
            } else {
                XCTAssertNil(txs);
                XCTAssertEqual(error.code, amount.intValue ? ERR_TX_INSUFFICIENT_FEE_CODE : ERR_TX_CAN_NOT_CALCULATE_CODE);
            }
        }
    }
}

- (void)testSendMinimumAndMinerFeeFloor {
    BTOut *funding = [BTOut new];
    funding.txHash = [NSMutableData dataWithLength:32];
    funding.outValue = 100000;
    funding.outScript = @"76a914000000000000000000000000000000000000000088ac".hexToData;
    NSString *change = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
    for (NSNumber *amount in @[@545, @546, @547, @5000, @5460]) {
        NSError *error = nil;
        BTTx *tx = [[BTTxBuilder instance] buildTxWithOutputs:@[funding] toAddresses:@[@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"]
                         amounts:@[amount] changeAddress:change dynamicFeeBase:1000 isNoPrivKey:NO andError:&error];
        if (amount.integerValue < 546) {
            XCTAssertNil(tx);
            XCTAssertEqual(error.code, ERR_TX_DUST_OUT_CODE);
        } else {
            XCTAssertNil(error);
            XCTAssertEqual(tx.ins.count, 1u);
            XCTAssertEqual(tx.outs.count, 2u);
            XCTAssertTrue([[tx.outs valueForKey:@"outAddress"] containsObject:change]);
            XCTAssertEqual(funding.outValue - [BTTxBuilder getAmount:tx.outs], 546u);
        }
    }
}

- (BTTx *)paymentWithInput:(uint64_t)input feeBase:(uint64_t)feeBase hd:(BOOL)hd {
    return [self paymentWithInputs:@[@(input)] feeBase:feeBase hd:hd];
}

- (BTTx *)paymentWithInputs:(NSArray<NSNumber *> *)inputs feeBase:(uint64_t)feeBase hd:(BOOL)hd {
    return [self paymentWithInputs:inputs feeBase:feeBase hd:hd monitored:!hd];
}

- (BTTx *)paymentWithInputs:(NSArray<NSNumber *> *)inputs feeBase:(uint64_t)feeBase hd:(BOOL)hd monitored:(BOOL)monitored {
    NSString *to = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
    NSString *change = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
    NSMutableArray *txs = [NSMutableArray array];
    NSMutableArray<BTOut *> *outs = [NSMutableArray array];
    for (NSNumber *input in inputs) {
        BTTx *prev = [BTTx new];
        prev.blockNo = 1;
        [prev addOutputAddress:change amount:input.unsignedLongLongValue];
        BTOut *funding = prev.outs.firstObject;
        funding.txHash = [@(txs.count).stringValue dataUsingEncoding:NSUTF8StringEncoding].SHA256_2;
        [txs addObject:prev];
        [outs addObject:funding];
    }
    if (hd) {
        return [[BTTxBuilder instance] buildTxWithOutputs:outs toAddresses:@[to] amounts:@[@10000]
                  changeAddress:change dynamicFeeBase:feeBase isNoPrivKey:monitored andError:NULL];
    }
    BTAddress *address = [BTAddress new];
    address.pubKey = [NSMutableData dataWithLength:33];
    BTTx *tx = [BTTx new];
    [tx addOutputAddress:to amount:10000];
    return [[BTTxBuilderDefault new] buildTxForAddress:address andScriptPubKey:outs.firstObject.outScript
            WithUnspendTxs:txs andTx:tx andChangeAddress:change dynamicFeeBase:feeBase isNoPrivKey:monitored coin:BTC];
}

- (void)testMonitoredNoChangeFeeIsNotAChangeAddress {
    for (NSNumber *hd in @[@NO, @YES]) {
        for (NSArray *inputs in @[@[@15900], @[@15900, @5000]]) {
            BTTx *tx = [self paymentWithInputs:inputs feeBase:25000 hd:hd.boolValue monitored:YES];
            XCTAssertEqual(tx.ins.count, 1u);
            XCTAssertEqualObjects(((BTIn *)tx.ins.firstObject).prevTxHash,
                    [@"0" dataUsingEncoding:NSUTF8StringEncoding].SHA256_2);
            XCTAssertEqual(tx.outs.count, 1u);
            XCTAssertEqual([tx amountSentTo:@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"], 10000u);
            XCTAssertEqual(15900 - [BTTxBuilder getAmount:tx.outs], 5900u);
            XCTAssertEqual(tx.estimationTxSize, 193u);
        }
    }
}

- (void)testChangeMustExceed546AndCannotReduceTheMinerFeeFloor {
    for (NSNumber *hd in @[@YES, @NO]) {
        XCTAssertNil([self paymentWithInput:10545 feeBase:1000 hd:hd.boolValue]);
        BTTx *exact = [self paymentWithInput:10546 feeBase:1000 hd:hd.boolValue];
        XCTAssertEqual(exact.outs.count, 1u);
        XCTAssertEqual([BTTxBuilder getAmount:exact.outs], 10000u);
        for (NSNumber *rate in @[@1000, @10000]) {
            uint64_t fee = rate.intValue == 1000 ? 546 : 2270;
            for (uint64_t change = 545; change <= 547; change++) {
                BTTx *tx = [self paymentWithInput:10000 + fee + change feeBase:rate.intValue hd:hd.boolValue];
                XCTAssertEqual(tx.outs.count, change <= 546 ? 1u : 2u);
                XCTAssertEqual(((BTOut *)tx.outs.firstObject).outValue, 10000u);
                if (change > 546) XCTAssertEqual(((BTOut *)tx.outs.lastObject).outValue, change);
            }
        }
        // 227 vB at 4.2 sat/vB costs 953.4 sat. Rounding to 953 preserves 547 sat of change.
        BTTx *rounded = [self paymentWithInput:11500 feeBase:4200 hd:hd.boolValue];
        XCTAssertEqual([rounded amountSentTo:@"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3"], 547u);
        XCTAssertEqual(11500 - [BTTxBuilder getAmount:rounded.outs], 953u);
        BTTx *repriced = [self paymentWithInput:11092 feeBase:5000 hd:hd.boolValue];
        XCTAssertEqual(repriced.outs.count, 1u);
        XCTAssertEqual([BTTxBuilder getAmount:repriced.outs], 10000u);
    }
}

- (void)testHDWatchOnlyFixedPaymentAdjustsQRFeeBeforeCheckingChange {
    NSString *from = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
    NSString *to = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
    BTTx *(^payment)(uint64_t, NSString *) = ^BTTx *(uint64_t balance, NSString *change) {
        BTTx *prev = [BTTx new];
        [prev addOutputAddress:from amount:balance];
        ((BTOut *)prev.outs.firstObject).txHash = prev.toData.SHA256_2;
        return [[BTTxBuilder instance] buildTxWithOutputs:prev.outs toAddresses:@[to] amounts:@[@10000]
                changeAddress:change dynamicFeeBase:26000 isNoPrivKey:YES andError:NULL];
    };

    // The QR fee advances from 5,902 to 6,152 sat in 10-sat steps.
    BTTx *exact = payment(16698, from);
    XCTAssertEqual(exact.outs.count, 1u);
    XCTAssertEqual([exact amountSentTo:to], 10000u);
    XCTAssertEqual(16698 - [BTTxBuilder getAmount:exact.outs], 6698u);
    XCTAssertEqual([payment(16698, nil) amountSentTo:to], 10000u);

    BTTx *withChange = payment(16699, from);
    XCTAssertEqual([withChange amountSentTo:to], 10000u);
    XCTAssertEqual([withChange amountSentTo:from], 547u);
    XCTAssertNil(payment(16699, nil));
}

- (void)testHDWatchOnlySweepKeepsItsExistingQRFee {
    NSString *from = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
    NSString *to = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
    BTTx *prev = [BTTx new];
    [prev addOutputAddress:from amount:10496];
    [prev addOutputAddress:from amount:546];
    NSData *hash = prev.toData.SHA256_2;
    for (BTOut *out in prev.outs) out.txHash = hash;

    BTTx *sweep = [[BTTxBuilder instance] buildTxWithOutputs:prev.outs toAddresses:@[to] amounts:@[@11042]
            changeAddress:nil dynamicFeeBase:30000 isNoPrivKey:YES andError:NULL];
    XCTAssertEqual(sweep.ins.count, 2u);
    XCTAssertEqual([sweep amountSentTo:to], 546u);
}

- (void)testNoChangeMustCoverTheTargetRate {
    for (NSNumber *hd in @[@YES, @NO]) {
        XCTAssertNil([self paymentWithInput:11929 feeBase:10000 hd:hd.boolValue]);
        XCTAssertNil([self paymentWithInput:11930 feeBase:10001 hd:hd.boolValue]);
        for (NSNumber *input in @[@11930, @12000, @12269, @12270]) {
            BTTx *tx = [self paymentWithInput:input.unsignedLongLongValue feeBase:10000 hd:hd.boolValue];
            XCTAssertEqual(tx.outs.count, 1u);
            XCTAssertEqual([BTTxBuilder getAmount:tx.outs], 10000u);
            XCTAssertEqual(tx.estimationTxSize, 193u);
        }
        BTTx *change = [self paymentWithInput:13000 feeBase:10000 hd:hd.boolValue];
        XCTAssertEqual(change.outs.count, 2u);
        XCTAssertEqual(((BTOut *)change.outs.lastObject).outValue, 730u);
        XCTAssertEqual(change.estimationTxSize, 227u);
    }
}

- (void)testFixedPaymentComparesActualFeesBeforeAddingInputs {
    NSMutableArray *many = [NSMutableArray arrayWithObject:@12000];
    for (NSUInteger i = 0; i < 27; i++) [many addObject:@1500];
    for (NSNumber *hd in @[@YES, @NO]) {
        for (NSArray *inputs in @[@[@12000, @5000], many]) {
            BTTx *tx = [self paymentWithInputs:inputs feeBase:10000 hd:hd.boolValue];
            XCTAssertEqual(tx.ins.count, 1u);
            XCTAssertEqual(tx.outs.count, 1u);
            XCTAssertEqual([BTTxBuilder getAmount:tx.outs], 10000u);
            XCTAssertEqual(tx.estimationTxSize, 193u);
        }
        // Two inputs with change cost 546 sat, less than the 1,092 sat remainder.
        BTTx *cheaper = [self paymentWithInputs:@[@11092, @5000] feeBase:1000 hd:hd.boolValue];
        XCTAssertEqual(cheaper.ins.count, 2u);
        XCTAssertEqual(cheaper.outs.count, 2u);
        XCTAssertEqual(16092 - [BTTxBuilder getAmount:cheaper.outs], 546u);
        XCTAssertEqual(cheaper.estimationTxSize, 376u);
    }
}

- (void)testSizeReflectsTheFinalOutputCountWhenChangeIsDropped {
    for (NSNumber *hd in @[@YES, @NO]) {
        BTTx *tx = [self paymentWithInput:12000 feeBase:7000 hd:hd.boolValue];
        XCTAssertEqual(tx.ins.count, 1u);
        XCTAssertEqual(tx.outs.count, 1u);
        XCTAssertEqual([BTTxBuilder getAmount:tx.outs], 10000u);
        XCTAssertEqual(tx.estimationTxSize, 193u);
    }
}

- (void)testSegwitPaymentComparesNoChangeAndMixedInputs {
    BTTx *prev = [BTTx new];
    NSString *change = @"3JvL6Ymt8MVWiCNHC7oWU6nLeHNJKLZGLN";
    [prev addOutputAddress:change amount:11600];
    [prev addOutputAddress:@"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3" amount:50];
    for (BTOut *out in prev.outs) out.txHash = [NSMutableData dataWithLength:32];
    for (NSArray<NSNumber *> *inputs in @[@[@11000, @50], @[@11600, @50], @[@11600, @5000],
                                           @[@11800, @12000], @[@11000, @5000]]) {
        ((BTOut *)prev.outs.firstObject).outValue = inputs.firstObject.unsignedLongLongValue;
        ((BTOut *)prev.outs.lastObject).outValue = inputs.lastObject.unsignedLongLongValue;
        NSError *error = nil;
        BTTx *tx = [[BTTxBuilder instance] buildTxWithOutputs:prev.outs
                toAddresses:@[@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"] amounts:@[@10000]
                changeAddress:change dynamicFeeBase:10000 isNoPrivKey:YES andError:&error];
        if (inputs.firstObject.integerValue >= 11600) {
            XCTAssertNil(error);
            XCTAssertEqual(tx.ins.count, 1u);
            XCTAssertEqual(((BTIn *)tx.ins.firstObject).prevOutSn, 0u);
            XCTAssertEqual(tx.outs.count, 1u);
            XCTAssertEqual([BTTxBuilder getAmount:tx.outs], 10000u);
            XCTAssertEqual(tx.estimationTxSize, 136u);
        } else if (inputs.lastObject.integerValue == 50) {
            XCTAssertNil(tx);
            XCTAssertEqual(error.code, ERR_TX_INSUFFICIENT_FEE_CODE);
        } else {
            XCTAssertNil(error);
            XCTAssertEqual(tx.ins.count, 2u);
            XCTAssertEqual(tx.outs.count, 2u);
            XCTAssertEqual(tx.estimationTxSize, 319u);
            XCTAssertEqualObjects(((BTOut *)tx.outs.lastObject).outAddress, change);
            XCTAssertEqual(((BTOut *)tx.outs.lastObject).outValue, 2810u);
        }
    }
}

- (void)testHDSizeLimitIgnoresUnusedInputsButStillChecksSweeps {
    NSString *change = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
    NSArray *to = @[@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"];
    BTTx *prev = [BTTx new];
    for (NSUInteger i = 0; i < 671; i++) [prev addOutputAddress:change amount:i == 0 ? 100000 : 1000];
    NSData *hash = prev.toData.SHA256_2;
    for (BTOut *out in prev.outs) out.txHash = hash;
    BTTxBuilder *builder = [BTTxBuilder instance];
    NSError *error = nil;
    BTTx *small = [builder buildTxWithOutputs:prev.outs toAddresses:to amounts:@[@10000]
            changeAddress:change dynamicFeeBase:1000 isNoPrivKey:NO andError:&error];
    XCTAssertNil(error);
    XCTAssertEqual(small.ins.count, 1u);
    XCTAssertEqual(small.estimationTxSize, 227u);
    XCTAssertEqual([small amountSentTo:change], 89454u);
    // Both a large fixed payment and a sweep actually need all 671 inputs.
    uint64_t balance = [BTTxBuilder getAmount:prev.outs];
    for (NSNumber *amount in @[@(balance - 100100), @(balance)]) {
        error = nil;
        XCTAssertNil([builder buildTxWithOutputs:prev.outs toAddresses:to amounts:@[amount]
                changeAddress:change dynamicFeeBase:1000 isNoPrivKey:NO andError:&error]);
        XCTAssertEqual(error.code, ERR_TX_MAX_SIZE_CODE);
    }
}

- (void)testHDSizeLimitUsesSelectedInputsAndFinalOutputs {
    NSString *change = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
    NSArray *to = @[@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"];
    BTTx *prev = [BTTx new];
    for (NSUInteger i = 0; i < 673; i++) {
        [prev addOutputAddress:i < 667 ? change : @"3JvL6Ymt8MVWiCNHC7oWU6nLeHNJKLZGLN"
                        amount:i == 0 ? 11100 : 1000];
    }
    NSData *hash = prev.toData.SHA256_2;
    for (BTOut *out in prev.outs) out.txHash = hash;
    BTTxBuilder *builder = [BTTxBuilder instance];
    NSError *error = nil;
    BTTx *withChange = [builder buildTxWithOutputs:prev.outs toAddresses:to amounts:@[@10000]
            changeAddress:change dynamicFeeBase:1000 isNoPrivKey:NO andError:&error];
    XCTAssertNil(error);
    XCTAssertEqual(withChange.ins.count, 1u);
    XCTAssertEqual(withChange.outs.count, 2u);
    XCTAssertEqual(withChange.estimationTxSize, 227u);
    BTTx *small = [builder buildTxWithOutputs:prev.outs toAddresses:to amounts:@[@10554]
            changeAddress:change dynamicFeeBase:1000 isNoPrivKey:NO andError:&error];
    XCTAssertNil(error);
    XCTAssertEqual(small.ins.count, 1u);
    XCTAssertEqual(small.outs.count, 1u);
    XCTAssertEqual(small.estimationTxSize, 193u);

    // Adding a second input returns change and reduces the fee from 900 to 546 sat.
    BTTx *fits = [builder buildTxWithOutputs:prev.outs toAddresses:to amounts:@[@10200]
            changeAddress:change dynamicFeeBase:1000 isNoPrivKey:NO andError:&error];
    XCTAssertEqual(fits.ins.count, 2u);
    XCTAssertEqual(fits.outs.count, 2u);
    XCTAssertEqual([fits amountSentTo:change], 1354u);
    // At 1 sat/vB, all 673 inputs fit with one output but exceed the limit with change.
    uint64_t total = [BTTxBuilder getAmount:prev.outs];
    BTTx *exact = [builder buildTxWithOutputs:prev.outs toAddresses:to amounts:@[@(total - 99981)]
            changeAddress:change dynamicFeeBase:1000 isNoPrivKey:NO andError:&error];
    XCTAssertNil(error);
    XCTAssertEqual(exact.ins.count, prev.outs.count);
    XCTAssertEqual(exact.outs.count, 1u);
    XCTAssertEqual(exact.estimationTxSize, 99981u);
    NSArray *oversize = @[@(total - 100015 - 547)];
    XCTAssertNil([builder buildTxWithOutputs:prev.outs toAddresses:to amounts:oversize
            changeAddress:change dynamicFeeBase:1000 isNoPrivKey:NO andError:&error]);
    XCTAssertEqual(error.code, ERR_TX_MAX_SIZE_CODE);
    XCTAssertNil([builder buildTxWithOutputs:prev.outs toAddresses:to amounts:oversize
            changeAddress:change dynamicFeeBase:1000 isNoPrivKey:NO andError:NULL]);
}

- (void)testSingleAddressSizeLimitUsesTheBuiltTransaction {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        NSString *from = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
        BTAddress *wallet = [BTAddress new];
        [wallet setValue:from forKey:@"address"];
        wallet.pubKey = [NSMutableData dataWithLength:33];
        [queue inDatabase:^(FMDatabase *db) {
            NSString *hash = [NSString base58WithData:[NSMutableData dataWithLength:32]];
            NSString *script = [NSString base58WithData:wallet.scriptPubKey];
            XCTAssertTrue(([db executeUpdate:@"insert into txs(tx_hash,block_no) values(?,1)", hash]));
            for (NSUInteger i = 0; i < 671; i++) {
                XCTAssertTrue(([db executeUpdate:@"insert into outs(tx_hash,out_sn,out_script,out_value,out_status,out_address) "
                        "values(?,?,?,10000,0,?)", hash, @(i), script, from]));
            }
        }];
        BTTx *(^payment)(uint64_t, NSError **) = ^BTTx *(uint64_t amount, NSError **error) {
            return [[BTTxBuilder instance] buildTxForAddress:wallet andScriptPubKey:wallet.scriptPubKey
                    andAmount:@[@(amount)] andAddress:@[@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"]
                    dynamicFeeBase:1000 isNoPrivKey:NO andError:error];
        };
        // The fee loop tries a 671st input for change, but keeping 670 inputs costs less.
        NSError *error = nil;
        BTTx *tx = payment(670 * 10000 - 99910 - 100, &error);
        XCTAssertNil(error);
        XCTAssertEqual(tx.ins.count, 670u);
        XCTAssertEqual(tx.outs.count, 1u);
        XCTAssertEqual(tx.estimationTxSize, 99876u);
        // The cheaper 671-input change payment would be 100,059 bytes, above the limit.
        BTTx *fits = payment(670 * 10000 - 100096, &error);
        XCTAssertEqual(fits.ins.count, 670u);
        XCTAssertEqual(fits.outs.count, 1u);
        XCTAssertEqual(fits.estimationTxSize, 99876u);
        XCTAssertNil(payment(671 * 10000 - 101000, &error));
        XCTAssertEqual(error.code, ERR_TX_MAX_SIZE_CODE);
    }];
}

- (void)testSweepKeepsTheFeeAndPaymentMinimumsSeparate {
    BTTx *prev = [BTTx new];
    [prev addOutputAddress:@"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3" amount:1092];
    BTOut *funding = prev.outs.firstObject;
    funding.txHash = [NSMutableData dataWithLength:32];
    for (NSNumber *amount in @[@1091, @1092]) {
        funding.outValue = amount.unsignedLongLongValue;
        NSError *error = nil;
        BTTx *tx = [[BTTxBuilder instance] buildTxWithOutputs:prev.outs
                toAddresses:@[@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"] amounts:@[amount]
                changeAddress:nil dynamicFeeBase:1000 isNoPrivKey:YES andError:&error];
        if (amount.intValue == 1091) {
            XCTAssertNil(tx);
            XCTAssertEqual(error.code, ERR_TX_DUST_OUT_CODE);
        } else {
            XCTAssertNil(error);
            XCTAssertEqual(tx.outs.count, 1u);
            XCTAssertEqual(((BTOut *)tx.outs.firstObject).outValue, 546u);
        }
    }
}

- (void)testRoundedChangeRequiresAVerifiedAddress {
    NSString *change = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
    NSString *to = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
    BTTx *funding = [BTTx new];
    [funding addOutputAddress:change amount:20000];
    [funding addOutputAddress:change amount:11591];
    NSData *hash = funding.toData.SHA256_2;
    for (BTOut *out in funding.outs) out.txHash = hash;
    NSArray *small = @[funding.outs.lastObject];
    for (NSNumber *watch in @[@NO, @YES]) {
        BTTx *(^payment)(NSArray *, NSNumber *, NSString *, NSError **) =
                ^BTTx *(NSArray *inputs, NSNumber *amount, NSString *address, NSError **error) {
            return [[BTTxBuilder instance] buildTxWithOutputs:inputs toAddresses:@[to] amounts:@[amount]
                    changeAddress:address dynamicFeeBase:4600 isNoPrivKey:watch.boolValue andError:error];
        };
        // At 4.6 sat/vB, rounding 1044.2 down to 1044 restores 547 sat of change.
        BTTx *rounded = payment(small, @10000, change, NULL);
        XCTAssertEqual([rounded amountSentTo:change], 547u);
        for (NSArray *inputs in @[small, funding.outs]) {
            NSError *error = nil;
            XCTAssertNil(payment(inputs, @10000, nil, &error));
            XCTAssertEqual(error.code, ERR_TX_MISSING_CHANGE_ADDRESS_CODE);
            error = nil;
            XCTAssertNil(payment(inputs, @10000, @"invalid", &error));
            XCTAssertEqual(error.code, ERR_TX_MISSING_CHANGE_ADDRESS_CODE);
        }
        BTTx *noChange = payment(small, @10001, nil, NULL);
        XCTAssertEqual(noChange.outs.count, 1u);
        XCTAssertEqual([noChange amountSentTo:to], 10001u);
    }
}

- (void)testMissingChangeAddressOnlyBlocksTransactionsRequiringChange {
    BTOut *funding = [BTOut new];
    funding.txHash = [NSMutableData dataWithLength:32];
    funding.outValue = 100000;
    funding.outScript = @"76a914000000000000000000000000000000000000000088ac".hexToData;
    NSArray *to = @[@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"];
    NSError *error = nil;
    BTTxBuilder *builder = [BTTxBuilder instance];
    XCTAssertNil([builder buildTxWithOutputs:@[funding] toAddresses:to amounts:@[@5460]
            changeAddress:nil dynamicFeeBase:1000 isNoPrivKey:NO andError:&error]);
    XCTAssertEqual(error.code, ERR_TX_MISSING_CHANGE_ADDRESS_CODE);
    XCTAssertNil([builder buildTxWithOutputs:@[funding] toAddresses:to amounts:@[@5460]
            changeAddress:@"invalid" dynamicFeeBase:1000 isNoPrivKey:YES andError:NULL]);
    XCTAssertNil([builder buildTxWithOutputs:@[funding] toAddresses:to amounts:@[@99999]
            changeAddress:nil dynamicFeeBase:1000 isNoPrivKey:NO andError:&error]);
    XCTAssertEqual(error.code, ERR_TX_INSUFFICIENT_FEE_CODE);
    error = nil;
    BTTx *sweep = [builder buildTxWithOutputs:@[funding] toAddresses:to amounts:@[@(funding.outValue)]
            changeAddress:nil dynamicFeeBase:1000 isNoPrivKey:NO andError:NULL];
    XCTAssertEqual(sweep.outs.count, 1u);
    XCTAssertTrue(((BTOut *)sweep.outs.firstObject).outScript.length > 0);
    XCTAssertEqual([BTTxBuilder getAmount:sweep.outs], funding.outValue - 546);
}

- (void)withTestHDAccount:(void (^)(SegwitTestAccount *, FMDatabaseQueue *))test {
    [self withTestHDAccountOnDisk:NO run:test];
}

- (void)withTestHDAccountOnDisk:(BOOL)onDisk run:(void (^)(SegwitTestAccount *, FMDatabaseQueue *))test {
    BTDatabaseManager *schema = [BTDatabaseManager instance];
    FMDatabaseQueue *txQueue = schema.getTxDbQueue, *addressQueue = schema.getAddressDbQueue;
    NSString *path = onDisk ? [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString] : @":memory:";
    FMDatabaseQueue *queue = [FMDatabaseQueue databaseQueueWithPath:path];
    [queue inDatabase:^(FMDatabase *db) {
        for (NSString *key in @[@"txsSql", @"insSql", @"outsSql", @"addressesTxsSql", @"blocksSql", @"hdAccountSql",
                                 @"hdAccountSegwitPubSql", @"hdAccountAddressSql"]) {
            XCTAssertTrue([db executeUpdate:[schema valueForKey:key]]);
        }
        BTBIP32Key *key = [[BTBIP32Key alloc] initWithSeed:[NSMutableData dataWithLength:64]];
        NSString *external = [NSString base58WithData:[key deriveSoftened:7].getPubKeyExtended];
        NSString *internal = [NSString base58WithData:[key deriveSoftened:8].getPubKeyExtended];
        XCTAssertTrue(([db executeUpdate:@"insert into hd_account(hd_account_id,encrypt_seed,hd_address,external_pub,internal_pub,is_xrandom) "
                "values(1,'x','a',?,?,0)", external, internal]));
    }];
    @try {
        [schema setValue:queue forKey:@"txQueue"];
        [schema setValue:queue forKey:@"addressQueue"];
        SegwitTestAccount *hot = [SegwitTestAccount new];
        [hot setValue:@1 forKey:@"hdAccountId"];
        test(hot, queue);
    } @finally {
        [schema setValue:txQueue forKey:@"txQueue"];
        [schema setValue:addressQueue forKey:@"addressQueue"];
        [queue close];
        if (onDisk) XCTAssertTrue([NSFileManager.defaultManager removeItemAtPath:path error:nil]);
    }
}

- (void)testSingleAddressFixedPaymentsAndSweepsCanUsePendingReceipts {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        NSString *from = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
        NSString *to = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
        BTAddress *wallet = [BTAddress new];
        [wallet setValue:from forKey:@"address"];
        wallet.pubKey = [NSMutableData dataWithLength:33];
        [queue inDatabase:^(FMDatabase *db) {
            NSString *script = [NSString base58WithData:wallet.scriptPubKey];
            for (NSNumber *amount in @[@100000, @546]) {
                NSString *hash = [NSString base58WithData:[amount.stringValue dataUsingEncoding:NSUTF8StringEncoding].SHA256_2];
                id height = amount.intValue == 546 ? NSNull.null : @1;
                XCTAssertTrue(([db executeUpdate:@"insert into txs(tx_hash,block_no,source) values(?,?,0)", hash, height]));
                XCTAssertTrue(([db executeUpdate:@"insert into outs(tx_hash,out_sn,out_script,out_value,out_status,out_address) "
                        "values(?,0,?,?,0,?)", hash, script, amount, from]));
            }
        }];

        for (NSNumber *watchOnly in @[@NO, @YES]) {
            BTTx *(^payment)(uint64_t, NSError **) = ^BTTx *(uint64_t amount, NSError **error) {
                return [wallet txForAmounts:@[@(amount)] andAddress:@[to] andChangeAddress:from
                        dynamicFeeBase:10000 isNoPrivKey:watchOnly.boolValue andError:error];
            };
            NSError *error = nil;
            BTTx *sweep = payment(100546, &error);
            XCTAssertNil(error);
            XCTAssertEqual(sweep.ins.count, 2u);
            XCTAssertEqual(sweep.outs.count, 1u);
            XCTAssertEqual([sweep amountSentTo:to], 97126u);

            error = nil;
            BTTx *fixed = payment(50000, &error);
            XCTAssertNil(error);
            XCTAssertEqual(fixed.ins.count, 1u);
            XCTAssertEqual([fixed amountSentTo:from], 47730u);
            XCTAssertNil(payment(100001, &error));
            XCTAssertEqual(error.code, ERR_TX_INSUFFICIENT_FEE_CODE);
            XCTAssertNil(payment(100000, &error));
            XCTAssertEqual(error.code, ERR_TX_INSUFFICIENT_FEE_CODE);
            XCTAssertNil(payment(100547, &error));
            XCTAssertEqual(error.code, ERR_TX_NOT_ENOUGH_MONEY_CODE);

            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue([db executeUpdate:@"update outs set out_value=5000 where out_value=546"]);
            }];
            error = nil;
            fixed = payment(98000, &error);
            XCTAssertNil(error);
            XCTAssertEqual(fixed.ins.count, 1u);
            XCTAssertEqual(fixed.feeForTransaction, 2000u);
            for (NSNumber *amount in @[@98071, @100001]) {
                error = nil;
                fixed = payment(amount.unsignedLongLongValue, &error);
                XCTAssertNil(error);
                XCTAssertEqual(fixed.ins.count, 2u);
                XCTAssertEqual([fixed amountSentTo:to], amount.unsignedLongLongValue);
                XCTAssertEqual(fixed.feeForTransaction, 3760u);
                XCTAssertEqual([fixed amountSentTo:from], 105000u - amount.unsignedLongLongValue - 3760u);
            }
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue([db executeUpdate:@"update outs set out_value=546 where out_value=5000"]);
            }];
        }
    }];
}

- (void)testHDFixedPaymentsPreferConfirmedReceiptsAndFallbackForFees {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        NSString *from = [account addressForPath:EXTERNAL_BIP49_PATH atIndex:0].address;
        NSString *change = [account addressForPath:INTERNAL_BIP49_PATH atIndex:0].address;
        NSString *to = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
        [queue inDatabase:^(FMDatabase *db) {
            for (NSNumber *amount in @[@100000, @150000]) {
                BTTx *parent = [BTTx new];
                [parent addOutputAddress:from amount:amount.unsignedLongLongValue];
                NSString *hash = [NSString base58WithData:parent.toData.SHA256_2];
                NSString *script = [NSString base58WithData:((BTOut *)parent.outs.firstObject).outScript];
                id height = amount.intValue == 100000 ? @1 : NSNull.null;
                XCTAssertTrue(([db executeUpdate:@"insert into txs(tx_hash,block_no,source) values(?,?,0)", hash, height]));
                XCTAssertTrue(([db executeUpdate:@"insert into outs(tx_hash,out_sn,out_script,out_value,out_status,out_address,hd_account_id) "
                        "values(?,0,?,?,0,?,1)", hash, script, amount, from]));
            }
        }];
        for (NSNumber *hot in @[@NO, @YES]) {
            [account setValue:hot forKey:@"hasSeed"];
            BTTx *(^payment)(uint64_t) = ^BTTx *(uint64_t amount) {
                if (hot.boolValue) return [account newTxToAddress:to withAmount:amount pathType:INTERNAL_BIP49_PATH
                        dynamicFeeBase:10000 password:@"test" andError:NULL];
                return [account newTxToAddress:to withAmount:amount pathType:INTERNAL_BIP49_PATH
                        dynamicFeeBase:10000 andError:NULL];
            };
            BTTx *fixed = payment(50000);
            XCTAssertEqual(fixed.ins.count, 1u);
            XCTAssertEqual([fixed amountSentTo:change], 48300u);
            if (hot.boolValue) XCTAssertTrue(fixed.verifySignatures);
            XCTAssertEqual([payment(99000) amountSentTo:to], 99000u);
            BTTx *both = payment(151000);
            XCTAssertEqual(both.ins.count, 2u);
            XCTAssertEqual([both amountSentTo:to], 151000u);
            if (hot.boolValue) XCTAssertTrue(both.verifySignatures);
            BTTx *sweep = payment(250000);
            XCTAssertEqual(sweep.ins.count, 2u);
            XCTAssertEqual(sweep.outs.count, 1u);
        }
    }];
}

- (void)testHDFilterMatchesExternalBIP49ReceiptsAndSpendsWithoutTrackingOutpoints {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        BTHDAccountAddress *address = [account addressForPath:EXTERNAL_BIP49_PATH atIndex:0];
        NSUInteger count = account.elementCountForBloomFilter;
        BTTx *receipt = [BTTx new];
        receipt.txHash = @"01".hexToData.SHA256_2;
        receipt.blockNo = 100;
        [receipt addOutputAddress:address.address amount:7454];
        [BTHDAccountAddressProvider.instance updateOutHDAccountId:receipt];
        XCTAssertTrue([BTTxProvider.instance saveTransaction:receipt]);
        XCTAssertEqual(account.elementCountForBloomFilter, count);

        BTBloomFilter *filter = [[BTBloomFilter alloc] initWithFalsePositiveRate:0.00001
                forElementCount:count tweak:42 flags:BLOOM_UPDATE_ALL];
        [account addElementsForBloomFilter:filter];
        XCTAssertEqual(filter.elementCount, count);
        BTBloomFilter *wire = [BTBloomFilter filterWithMessage:filter.data];
        NSMutableData *redeemScript = [@"0014".hexToData mutableCopy];
        [redeemScript appendData:address.pub.hash160];
        XCTAssertTrue([wire containsData:address.pub]);
        XCTAssertTrue([wire containsData:address.address.addressToHash160]);
        XCTAssertTrue([wire containsData:redeemScript]);
    }];
}

- (void)testHDConfirmedChildCannotRestoreSpentChangeToPendingBalance {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account supplyEnoughKeys:YES];
        BTTxProvider *provider = BTTxProvider.instance;
        BTHDAccountAddressProvider *hd = BTHDAccountAddressProvider.instance;
        NSString *from = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:0].address;
        NSString *to = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
        BTTx *funding = [BTTx new];
        funding.txHash = @"11".hexToData.SHA256_2;
        funding.blockNo = 100;
        [funding addOutputAddress:from amount:7454];
        [funding addOutputAddress:from amount:5000];
        [funding addOutputAddress:from amount:14864];
        BTTx *parent = [BTTx new];
        parent.txHash = @"12".hexToData.SHA256_2;
        [parent addInputHash:funding.txHash index:0 script:nil];
        [parent addOutputAddress:to amount:546];
        [parent addOutputAddress:[account addressForPath:INTERNAL_ROOT_PATH atIndex:0].address amount:6362];
        BTTx *child = [BTTx new];
        child.txHash = @"13".hexToData.SHA256_2;
        [child addInputHash:parent.txHash index:1 script:nil];
        [child addInputHash:funding.txHash index:1 script:nil];
        [child addOutputAddress:to amount:10000];
        [child addOutputAddress:[account addressForPath:INTERNAL_ROOT_PATH atIndex:1].address amount:816];
        for (BTTx *tx in @[funding, parent, child]) {
            [hd updateOutHDAccountId:tx];
            XCTAssertTrue([provider saveTransaction:tx]);
        }
        void (^checkBalance)(void) = ^{
            [account updateBalance];
            XCTAssertEqual(account.balance, 15680u);
            XCTAssertEqual(account.balance, [BTTxBuilder getAmount:[hd getUnspendOutByHDAccount:1]]);
        };
        checkBalance();
        [provider confirmTx:@[child.txHash] withBlockNo:101];
        XCTAssertEqual([provider getTxDetailByTxHash:parent.txHash].blockNo, TX_UNCONFIRMED);
        XCTAssertEqual([provider getTxDetailByTxHash:child.txHash].blockNo, 101u);
        checkBalance();
        NSError *error = nil;
        BTTx *sweep = [account newTxToAddress:to withAmount:account.balance pathType:INTERNAL_ROOT_PATH
                dynamicFeeBase:1000 andError:&error];
        XCTAssertNil(error);
        XCTAssertEqual(sweep.ins.count, 2u);
        [provider confirmTx:@[parent.txHash] withBlockNo:101];
        checkBalance();
        [provider unConfirmTxByBlockNo:101];
        checkBalance();
    }];
}

- (void)testOrdinarySweepFeeAndDustAtQRAndCompactSizeBoundaries {
    for (NSNumber *watchOnly in @[@YES, @NO]) {
        [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
            NSString *from = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
            NSString *to = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
            BTAddress *wallet = [BTAddress new];
            [wallet setValue:from forKey:@"address"];
            wallet.pubKey = [NSMutableData dataWithLength:33];
            NSString *script = [NSString base58WithData:wallet.scriptPubKey];
            NSInteger count = watchOnly.boolValue ? 2 : 253;
            uint64_t first = watchOnly.boolValue ? 10496 : 13918;
            uint64_t fee = watchOnly.boolValue ? 10500 : 150972;
            [queue inDatabase:^(FMDatabase *db) {
                for (NSInteger k = 0; k < count; k++) {
                    NSString *hash = [NSString base58WithData:[@(k).stringValue dataUsingEncoding:NSUTF8StringEncoding].SHA256_2];
                    id height = k && watchOnly.boolValue ? NSNull.null : @1;
                    XCTAssertTrue(([db executeUpdate:@"insert into txs(tx_hash,block_no,source) values(?,?,0)", hash, height]));
                    XCTAssertTrue(([db executeUpdate:@"insert into outs(tx_hash,out_sn,out_script,out_value,out_status,out_address) "
                            "values(?,0,?,?,0,?)", hash, script, @(k ? 546 : first), from]));
                }
            }];
            BTTx *(^sweep)(uint64_t, NSError **) = ^BTTx *(uint64_t amount, NSError **error) {
                return [wallet txForAmounts:@[@(amount)] andAddress:@[to] andChangeAddress:from
                        dynamicFeeBase:watchOnly.boolValue ? 30000 : 4000 isNoPrivKey:watchOnly.boolValue andError:error];
            };
            NSError *error = nil;
            XCTAssertNil(sweep(first + 546 * (count - 1), &error));
            XCTAssertEqual(error.code, ERR_TX_DUST_OUT_CODE);
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue(([db executeUpdate:@"update outs set out_value=? where out_value=?",
                        @(fee + 546 - 546 * (count - 1)), @(first)]));
            }];
            BTTx *tx = sweep(fee + 546, NULL);
            XCTAssertEqual(tx.ins.count, count);
            XCTAssertEqual([tx amountSentTo:to], 546u);
        }];
    }
}

- (void)testSweepsIncludeCostlyInputsAndFixedPaymentsKeepTheirAmount {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        NSString *to = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
        NSString *from = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
        BTAddress *wallet = [BTAddress new];
        [wallet setValue:from forKey:@"address"];
        wallet.pubKey = [NSMutableData dataWithLength:33];
        [queue inDatabase:^(FMDatabase *db) {
            NSString *script = [NSString base58WithData:wallet.scriptPubKey];
            for (NSNumber *value in @[@100000, @546]) {
                NSString *hash = [NSString base58WithData:[value.stringValue dataUsingEncoding:NSUTF8StringEncoding].SHA256_2];
                XCTAssertTrue(([db executeUpdate:@"insert into txs(tx_hash,block_no) values(?,1)", hash]));
                XCTAssertTrue(([db executeUpdate:@"insert into outs(tx_hash,out_sn,out_script,out_value,out_status,out_address,hd_account_id) "
                        "values(?,0,?,?,0,?,1)", hash, script, value, from]));
            }
        }];
        for (NSNumber *hd in @[@YES, @NO]) {
            BTTx *(^payment)(uint64_t, uint64_t, NSError **) = ^BTTx *(uint64_t amount, uint64_t rate, NSError **error) {
                if (hd.boolValue) return [account newTxToAddress:to withAmount:amount dynamicFeeBase:rate
                        andError:error andChangeAddress:from coin:BTC];
                return [[BTTxBuilder instance] buildTxForAddress:wallet andScriptPubKey:wallet.scriptPubKey
                        andAmount:@[@(amount)] andAddress:@[to] dynamicFeeBase:rate isNoPrivKey:NO andError:error];
            };
            NSError *error = nil;
            BTTx *sweep = payment(100546, 10000, &error);
            XCTAssertNil(error);
            XCTAssertEqual(sweep.ins.count, 2u);
            XCTAssertEqual([sweep amountSentTo:to], 97126u);
            XCTAssertEqual(payment(100546, 1000, NULL).ins.count, 2u);
            BTTx *fixed = payment(50000, 10000, &error);
            XCTAssertNil(error);
            XCTAssertEqual(fixed.ins.count, 1u);
            XCTAssertEqual([fixed amountSentTo:to], 50000u);
            for (NSNumber *amount in @[@99000, @100000, @100200]) {
                error = nil;
                XCTAssertNil(payment(amount.unsignedLongLongValue, 10000, &error));
                XCTAssertEqual(error.code, ERR_TX_INSUFFICIENT_FEE_CODE);
            }
            // A single input could pay this fee, but a sweep must spend both.
            error = nil;
            XCTAssertNil(payment(100546, 400000, &error));
            XCTAssertEqual(error.code, ERR_TX_INSUFFICIENT_FEE_CODE);
            XCTAssertNil(payment(100546, 293000, &error));
            XCTAssertEqual(error.code, ERR_TX_DUST_OUT_CODE);
            XCTAssertNil(payment(100547, 10000, &error));
            XCTAssertEqual(error.code, ERR_TX_NOT_ENOUGH_MONEY_CODE);
        }
    }];
}

- (void)testFixedPaymentsKeepMinimumInputsAtHighFeeRates {
    BTTx *prev = [BTTx new];
    [prev addOutputAddress:@"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3" amount:100000];
    [prev addOutputAddress:@"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3" amount:546];
    [prev addOutputAddress:@"3JvL6Ymt8MVWiCNHC7oWU6nLeHNJKLZGLN" amount:546];
    NSData *hash = prev.toData.SHA256_2;
    for (BTOut *out in prev.outs) out.txHash = hash;
    // Give both 546-sat inputs priority over the larger output.
    BTOut *large = prev.outs.firstObject;
    large.coinDepth = (BTBlockChain.instance.lastBlock.blockNo + 1ULL) * large.outValue;
    NSString *to = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
    for (NSNumber *rate in @[@5000, @6000]) {
        BTTx *tx = [[BTTxBuilder instance] buildTxWithOutputs:prev.outs toAddresses:@[to] amounts:@[@50000]
                changeAddress:large.outAddress dynamicFeeBase:rate.unsignedLongLongValue isNoPrivKey:YES andError:NULL];
        XCTAssertEqual(tx.ins.count, 3u);
        XCTAssertEqual([tx amountSentTo:to], 50000u);
        XCTAssertEqual([tx amountSentTo:large.outAddress], rate.intValue == 5000 ? 48752u : 48284u);
    }
    // The later single input still qualifies when legacy rounding restores its change.
    BTTx *rounded = [[BTTxBuilder instance] buildTxWithOutputs:prev.outs toAddresses:@[to] amounts:@[@98500]
            changeAddress:large.outAddress dynamicFeeBase:4200 isNoPrivKey:YES andError:NULL];
    XCTAssertEqual(rounded.ins.count, 1u);
    XCTAssertEqual([rounded amountSentTo:large.outAddress], 547u);
    XCTAssertEqual(100000 - [BTTxBuilder getAmount:rounded.outs], 953u);
    BTTx *sweep = [[BTTxBuilder instance] buildTxWithOutputs:prev.outs toAddresses:@[to] amounts:@[@101092]
            changeAddress:nil dynamicFeeBase:5000 isNoPrivKey:YES andError:NULL];
    XCTAssertEqual(sweep.ins.count, 3u);
    XCTAssertEqual([sweep amountSentTo:to], 98922u);
}

- (void)testHDPaymentsKeepNonBitcoinLimitsAndTheRequestedRate {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        NSString *to = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
        NSString *change = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
        BTTx *prev = [BTTx new];
        [prev addOutputAddress:change amount:100000];
        NSString *hash = [NSString base58WithData:prev.toData.SHA256_2];
        NSString *script = [NSString base58WithData:((BTOut *)prev.outs.firstObject).outScript];
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"insert into txs(tx_hash,block_no) values(?,1)", hash]));
            XCTAssertTrue(([db executeUpdate:@"insert into outs(tx_hash,out_sn,out_script,out_value,out_status,out_address,hd_account_id) "
                    "values(?,0,?,100000,0,?,1)", hash, script, change]));
        }];
        NSError *error = nil;
        XCTAssertNil([account newTxToAddress:to withAmount:546 dynamicFeeBase:1000 andError:&error andChangeAddress:change coin:BCC]);
        XCTAssertEqual(error.code, ERR_TX_DUST_OUT_CODE);
        BTTx *btc = [account newTxToAddress:to withAmount:546 dynamicFeeBase:1000 andError:NULL andChangeAddress:change coin:BTC];
        XCTAssertEqual(100000 - [BTTxBuilder getAmount:btc.outs], 546u);
        BTTx *bcc = [account newTxToAddress:to withAmount:5460 dynamicFeeBase:1000 andError:NULL andChangeAddress:change coin:BCC];
        XCTAssertEqual(bcc.coin, BCC);
        XCTAssertEqual(100000 - [BTTxBuilder getAmount:bcc.outs], 1000u);
        BTTx *sweep = [account newTxToAddress:to withAmount:100000 dynamicFeeBase:1000 andError:NULL andChangeAddress:nil coin:BCC];
        XCTAssertEqual(sweep.coin, BCC);
        XCTAssertEqual([BTTxBuilder getAmount:sweep.outs], 99000u);
        XCTAssertNil([account newTxToAddress:to withAmount:100001 dynamicFeeBase:1000 andError:NULL andChangeAddress:change coin:BCC]);
    }];
}

- (void)testSegwitActivationRepairsMissingNextChangeWithoutReplacingOtherRows {
    [self withTestHDAccount:^(SegwitTestAccount *hot, FMDatabaseQueue *queue) {
        [queue inDatabase:^(FMDatabase *db) {
            NSString *failure = [NSString stringWithFormat:@"create trigger miss_change before insert on hd_account_addresses "
                    "when new.address_index=0 and new.path_type=%d begin select raise(abort,'test'); end", (int)INTERNAL_BIP49_PATH];
            XCTAssertTrue([db executeUpdate:failure]);
        }];
        __block BOOL ready = YES;
        [hot addSegwitPub:@"test" complete:^(BOOL ok) { ready = ok; }];
        XCTAssertFalse(ready);
        XCTAssertNil([hot addressForPath:INTERNAL_BIP49_PATH atIndex:0]);
        NSString *next = [hot addressForPath:INTERNAL_BIP49_PATH atIndex:1].address;
        XCTAssertTrue([next hasPrefix:@"3"]);
        [queue inDatabase:^(FMDatabase *db) { XCTAssertTrue([db executeUpdate:@"drop trigger miss_change"]); }];
        [hot addSegwitPub:@"test" complete:^(BOOL ok) { ready = ok; }];
        XCTAssertTrue(ready);
        XCTAssertTrue([[hot addressForPath:INTERNAL_BIP49_PATH atIndex:0].address hasPrefix:@"3"]);
        XCTAssertEqualObjects(next, [hot addressForPath:INTERNAL_BIP49_PATH atIndex:1].address);
        [hot updateIssuedIndex:0 pathType:INTERNAL_BIP49_PATH];
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"delete from hd_account_addresses where address=?", next]));
        }];
        ready = NO;
        [hot addSegwitPub:@"test" complete:^(BOOL ok) { ready = ok; }];
        XCTAssertTrue(ready);
        XCTAssertEqual([hot issuedInternalIndexForPathType:INTERNAL_BIP49_PATH], 0);
        XCTAssertEqualObjects(next, [hot addressForPath:INTERNAL_BIP49_PATH atIndex:1].address);
    }];
}

- (void)testSegwitActivationAndTopUpFillHolesBeyondTheNextAddress {
    [self withTestHDAccount:^(SegwitTestAccount *hot, FMDatabaseQueue *queue) {
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue([db executeUpdate:@"create trigger miss_second before insert on hd_account_addresses "
                    "when new.address_index=1 begin select raise(abort,'test'); end"]);
        }];
        [hot addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertFalse(ok); }];
        XCTAssertFalse(hot.hasCompleteSegwitAddresses);
        NSString *first = [hot addressForPath:INTERNAL_BIP49_PATH atIndex:0].address;
        XCTAssertTrue(first.length > 0);
        XCTAssertNil([hot addressForPath:INTERNAL_BIP49_PATH atIndex:1]);
        XCTAssertNotNil([hot addressForPath:INTERNAL_BIP49_PATH atIndex:2]);
        [queue inDatabase:^(FMDatabase *db) { XCTAssertTrue([db executeUpdate:@"drop trigger miss_second"]); }];
        [hot addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        XCTAssertTrue(hot.hasCompleteSegwitAddresses);
        NSString *change = [hot addressForPath:INTERNAL_BIP49_PATH atIndex:1].address;
        NSString *receive = [hot addressForPath:EXTERNAL_BIP49_PATH atIndex:1].address;
        XCTAssertTrue(change.length > 0 && receive.length > 0);
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue([db executeUpdate:@"delete from hd_account_addresses where address_index=1"]);
        }];
        [hot updateIssuedIndex:0 pathType:INTERNAL_BIP49_PATH];
        [hot supplyEnoughKeys:YES];
        XCTAssertTrue(hot.hasCompleteSegwitAddresses);
        XCTAssertEqualObjects(change, [hot getNewChangeAddressForPathType:INTERNAL_BIP49_PATH]);
        XCTAssertEqualObjects(receive, [hot addressForPath:EXTERNAL_BIP49_PATH atIndex:1].address);
        XCTAssertEqualObjects(first, [hot addressForPath:INTERNAL_BIP49_PATH atIndex:0].address);
        XCTAssertTrue([hot addressForPath:INTERNAL_BIP49_PATH atIndex:0].isIssued);
    }];
}

- (void)testSegwitActivationRejectsCorrectAddressWithWrongPublicKey {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account setValue:@YES forKey:@"hasSeed"];
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        for (NSNumber *path in @[@(EXTERNAL_BIP49_PATH), @(INTERNAL_BIP49_PATH)]) {
            NSData *original = [account addressForPath:path.intValue atIndex:0].pub;
            NSData *other = [account addressForPath:path.intValue atIndex:1].pub;
            void (^setKey)(NSData *) = ^(NSData *pub) {
                [queue inDatabase:^(FMDatabase *db) {
                    XCTAssertTrue(([db executeUpdate:@"update hd_account_addresses set pub=? where path_type=? and address_index=0",
                            [NSString base58WithData:pub], path]));
                }];
            };
            setKey(other);
            XCTAssertFalse(account.hasCompleteSegwitAddresses);
            [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertFalse(ok); }];
            if (path.intValue == INTERNAL_BIP49_PATH) XCTAssertNil([account getNewChangeAddressForPathType:INTERNAL_BIP49_PATH]);
            setKey(original);
            XCTAssertTrue(account.hasCompleteSegwitAddresses);
        }
    }];
}

- (void)testOnlyLegacyMonitoredAccountsUseRegularChangeForSegwitPreference {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account supplyEnoughKeys:YES];
        [account updateIssuedIndex:0 pathType:INTERNAL_ROOT_PATH];
        NSString *legacy = [account addressForPath:INTERNAL_ROOT_PATH atIndex:1].address;
        XCTAssertTrue([legacy hasPrefix:@"1"]);
        XCTAssertFalse(account.hasPrivKey);
        XCTAssertTrue(account.isLegacyMonitoredAccount);
        XCTAssertEqualObjects([account getNewChangeAddressForPathType:INTERNAL_BIP49_PATH], legacy);
        [account setValue:@YES forKey:@"hasSeed"];
        XCTAssertFalse(account.isLegacyMonitoredAccount);
        XCTAssertNil([account getNewChangeAddressForPathType:INTERNAL_BIP49_PATH]);
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        [account setValue:@NO forKey:@"hasSeed"];
        NSString *expected = [account getNewChangeAddressForPathType:INTERNAL_BIP49_PATH];
        XCTAssertTrue([expected hasPrefix:@"3"]);
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"delete from hd_account_addresses where path_type=?", @(INTERNAL_BIP49_PATH)]));
        }];
        [account supplyEnoughKeys:YES];
        XCTAssertNil([account getNewChangeAddressForPathType:INTERNAL_BIP49_PATH]);
        XCTAssertFalse(account.hasCompleteSegwitAddresses);
        XCTAssertFalse(account.isLegacyMonitoredAccount);
        [account setValue:@YES forKey:@"hasSeed"];
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        XCTAssertEqualObjects([account getNewChangeAddressForPathType:INTERNAL_BIP49_PATH], expected);
    }];
}

- (void)testKeySupplySkipsAnInvalidStoredBranch {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        NSString *root = [NSString base58WithData:[account getInternalPub:INTERNAL_ROOT_PATH]];
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue([db executeUpdate:@"update hd_account set internal_pub=internal_pub || '0'"]);
        }];
        [account supplyEnoughKeys:YES];
        XCTAssertNil([account addressForPath:INTERNAL_ROOT_PATH atIndex:0]);
        XCTAssertNotNil([account addressForPath:EXTERNAL_ROOT_PATH atIndex:0]);
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"update hd_account set internal_pub=?", root]));
        }];
        [account supplyEnoughKeys:YES];
        XCTAssertNotNil([account getNewChangeAddressForPathType:INTERNAL_ROOT_PATH]);
    }];
}

- (void)testChangeRejectsMalformedStoredBase58KeysOnlyWhenNeeded {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account supplyEnoughKeys:YES];
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        NSString *to = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
        NSString *from = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:0].address;
        BTTx *prev = [BTTx new];
        [prev addOutputAddress:from amount:100000];
        NSString *hash = [NSString base58WithData:prev.toData.SHA256_2];
        NSString *script = [NSString base58WithData:((BTOut *)prev.outs.firstObject).outScript];
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"insert into txs(tx_hash,block_no) values(?,1)", hash]));
            XCTAssertTrue(([db executeUpdate:@"insert into outs(tx_hash,out_sn,out_script,out_value,out_status,out_address,hd_account_id) "
                    "values(?,0,?,100000,0,?,1)", hash, script, from]));
        }];
        for (NSNumber *branch in @[@(INTERNAL_ROOT_PATH), @(INTERNAL_BIP49_PATH)]) {
            PathType path = branch.intValue;
            BTHDAccountAddress *change = [account addressForPath:path atIndex:0];
            NSString *pub = [NSString base58WithData:change.pub];
            NSString *root = [NSString base58WithData:[account getInternalPub:path]];
            NSString *updateRoot = path == INTERNAL_ROOT_PATH ? @"update hd_account set internal_pub=?"
                    : @"update hd_account_segwit_pub set segwit_internal_pub=?";
            BTTx *(^payment)(uint64_t, NSError **) = ^BTTx *(uint64_t amount, NSError **error) {
                return [account newTxToAddress:to withAmount:amount pathType:path dynamicFeeBase:10000 andError:error];
            };
            XCTAssertEqual([payment(50000, NULL) amountSentTo:change.address], 47730u);
            for (NSString *suffix in @[@"0", @" "]) {
                for (NSNumber *damageRoot in @[@NO, @YES]) {
                    [queue inDatabase:^(FMDatabase *db) {
                        XCTAssertTrue(([db executeUpdate:@"update hd_account_addresses set pub=? where address=?",
                                damageRoot.boolValue ? pub : [pub stringByAppendingString:suffix], change.address]));
                        XCTAssertTrue(([db executeUpdate:updateRoot, damageRoot.boolValue ? [root stringByAppendingString:suffix] : root]));
                    }];
                    NSError *error = nil;
                    XCTAssertNil(payment(50000, &error));
                    XCTAssertEqual(error.code, ERR_TX_MISSING_CHANGE_ADDRESS_CODE);
                    XCTAssertEqual([payment(98000, NULL) amountSentTo:to], 98000u);
                    XCTAssertEqual([payment(100000, NULL) amountSentTo:to], 98070u);
                }
            }
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue(([db executeUpdate:@"update hd_account_addresses set pub=? where address=?", pub, change.address]));
                XCTAssertTrue(([db executeUpdate:updateRoot, root]));
            }];
            XCTAssertEqual([payment(50000, NULL) amountSentTo:change.address], 47730u);
        }
    }];
}

- (void)testLegacyChangeRequiresTheDerivedAddressAndNoSegwitHistory {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account supplyEnoughKeys:YES];
        NSString *from = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:0].address;
        NSString *legacy = [account addressForPath:INTERNAL_ROOT_PATH atIndex:0].address;
        NSString *other = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
        NSString *to = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
        BTTx *prev = [BTTx new];
        [prev addOutputAddress:from amount:100000];
        NSString *hash = [NSString base58WithData:prev.toData.SHA256_2];
        NSString *script = [NSString base58WithData:((BTOut *)prev.outs.firstObject).outScript];
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"insert into txs(tx_hash,block_no) values(?,1)", hash]));
            XCTAssertTrue(([db executeUpdate:@"insert into outs(tx_hash,out_sn,out_script,out_value,out_status,out_address,hd_account_id) "
                    "values(?,0,?,100000,0,?,1)", hash, script, from]));
        }];
        BTTx *(^payment)(uint64_t, NSError **) = ^BTTx *(uint64_t amount, NSError **error) {
            return [account newTxToAddress:to withAmount:amount pathType:INTERNAL_BIP49_PATH
                    dynamicFeeBase:10000 andError:error];
        };
        XCTAssertEqual([payment(50000, NULL) amountSentTo:legacy], 47730u);
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"update hd_account_addresses set address=? where address=?", other, legacy]));
        }];
        XCTAssertNil([account getNewChangeAddressForPathType:INTERNAL_ROOT_PATH]);
        XCTAssertNil([account getNewChangeAddressForPathType:INTERNAL_BIP49_PATH]);
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue([db executeUpdate:@"delete from hd_account_segwit_pub"]);
        }];
        XCTAssertNotNil([account addressForPath:INTERNAL_BIP49_PATH atIndex:0]);
        XCTAssertFalse(account.isLegacyMonitoredAccount);
        NSError *error = nil;
        XCTAssertNil(payment(50000, &error));
        XCTAssertEqual(error.code, ERR_TX_MISSING_CHANGE_ADDRESS_CODE);
        XCTAssertEqual([payment(98000, NULL) amountSentTo:to], 98000u);
        XCTAssertEqual([payment(100000, NULL) amountSentTo:to], 98070u);
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"update hd_account_addresses set address=? where address=?", legacy, other]));
        }];
        XCTAssertNil([account getNewChangeAddressForPathType:INTERNAL_BIP49_PATH]);
        XCTAssertEqualObjects([account getNewChangeAddressForPathType:INTERNAL_ROOT_PATH], legacy);
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue([db executeUpdate:@"update hd_account set internal_pub=external_pub"]);
        }];
        XCTAssertNil([account getNewChangeAddressForPathType:INTERNAL_ROOT_PATH]);
    }];
}

- (void)testSegwitReceivingGapRejectsAnotherWalletsKey {
    [self checkReceivingGapWithChangeKey:NO];
}

- (void)testSegwitReceivingGapCannotInsertAnExistingChangeAddress {
    [self checkReceivingGapWithChangeKey:YES];
}

- (void)checkReceivingGapWithChangeKey:(BOOL)useChange {
    for (NSNumber *hot in @[@NO, @YES]) {
        [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
            [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
            [account setValue:hot forKey:@"hasSeed"];
            PathType path = EXTERNAL_BIP49_PATH;
            NSString *expected = [account addressForPath:path atIndex:1].address;
            NSString *next = [account addressForPath:path atIndex:2].address;
            NSString *change = [account addressForPath:INTERNAL_BIP49_PATH atIndex:1].address;
            NSString *correct = [NSString base58WithData:[account getExternalPub:path]];
            BTBIP32Key *other = [[BTBIP32Key alloc] initWithSeed:[NSMutableData dataWithLength:32]];
            NSData *wrong = useChange ? [account getInternalPub:INTERNAL_BIP49_PATH] : other.getPubKeyExtended;
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue(([db executeUpdate:@"delete from hd_account_addresses where address=?", expected]));
                XCTAssertTrue(([db executeUpdate:@"update hd_account_segwit_pub set segwit_external_pub=?",
                        [NSString base58WithData:wrong]]));
            }];
            XCTAssertTrue([account requestNewReceivingAddress:path]);
            XCTAssertEqualObjects([account addressForPath:path], next);
            [account supplyEnoughKeys:NO];
            XCTAssertNil([account addressForPath:path atIndex:1]);
            // A duplicate at index 1 must not cause a partial write at the tail either.
            XCTAssertNil([account addressForPath:path atIndex:100]);
            XCTAssertEqualObjects([account addressForPath:INTERNAL_BIP49_PATH atIndex:1].address, change);
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue(([db executeUpdate:@"update hd_account_segwit_pub set segwit_external_pub=?", correct]));
            }];
            [account supplyEnoughKeys:NO];
            XCTAssertEqualObjects([account addressForPath:path], expected);
            XCTAssertFalse([account addressForPath:path atIndex:1].isSyncedComplete);
            XCTAssertNotNil([account addressForPath:path atIndex:100]);
            XCTAssertEqual([account issuedExternalIndexForPathType:path], 0);
        }];
    }
}

- (void)testSegwitReceivingRepairNeedsAnExistingAddressOrVerifiedSeed {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        PathType path = EXTERNAL_BIP49_PATH;
        NSString *first = [account addressForPath:path atIndex:0].address;
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"delete from hd_account_addresses where address=?", first]));
        }];
        [account supplyEnoughKeys:YES];
        XCTAssertEqualObjects([account addressForPath:path atIndex:0].address, first);
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"delete from hd_account_addresses where path_type=?", @(path)]));
        }];
        [account supplyEnoughKeys:YES];
        XCTAssertNil([account addressForPath:path atIndex:0]);
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        XCTAssertEqualObjects([account addressForPath:path atIndex:0].address, first);
    }];
}

- (void)testMatchingLastIssuedAddressCannotHideConflictingBranches {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        BTBIP32Key *other = [[BTBIP32Key alloc] initWithSeed:[NSMutableData dataWithLength:32]];
        NSArray *paths = @[@(EXTERNAL_BIP49_PATH), @(INTERNAL_BIP49_PATH)];
        for (NSNumber *path in paths) {
            [account updateIssuedIndex:1 pathType:path.intValue];
            BOOL external = path.intValue == EXTERNAL_BIP49_PATH;
            BTBIP32Key *wrong = [other deriveSoftened:external ? 0 : 1];
            BTBIP32Key *last = [wrong deriveSoftened:1];
            [queue inDatabase:^(FMDatabase *db) {
                NSString *sql = external ? @"update hd_account_segwit_pub set segwit_external_pub=?"
                                         : @"update hd_account_segwit_pub set segwit_internal_pub=?";
                XCTAssertTrue(([db executeUpdate:sql, [NSString base58WithData:wrong.getPubKeyExtended]]));
                XCTAssertTrue(([db executeUpdate:@"update hd_account_addresses set address=?,pub=? where path_type=? and address_index=1",
                        last.toSegwitAddress, [NSString base58WithData:last.pubKey], path]));
                XCTAssertTrue(([db executeUpdate:@"delete from hd_account_addresses where path_type=? and address_index=2", path]));
            }];
        }
        for (NSNumber *hot in @[@NO, @YES]) {
            [account setValue:hot forKey:@"hasSeed"];
            [account supplyEnoughKeys:YES];
            for (NSNumber *path in paths) {
                XCTAssertNil([account addressForPath:path.intValue atIndex:2]);
                XCTAssertNil([account addressForPath:path.intValue atIndex:100]);
            }
            XCTAssertNil([account getNewChangeAddressForPathType:INTERNAL_BIP49_PATH]);
        }
    }];
}

- (void)testMisplacedAddressesBlockTheWholeBatchUntilTheIndexIsCorrected {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        NSArray *paths = @[@(EXTERNAL_BIP49_PATH), @(INTERNAL_BIP49_PATH)];
        [account updateIssuedIndex:0 pathType:INTERNAL_BIP49_PATH];
        [queue inDatabase:^(FMDatabase *db) {
            for (NSNumber *path in paths) {
                XCTAssertTrue(([db executeUpdate:@"delete from hd_account_addresses where path_type=? and address_index=1", path]));
                XCTAssertTrue(([db executeUpdate:@"update hd_account_addresses set address_index=101 where path_type=? and address_index=2", path]));
            }
        }];
        XCTAssertTrue([account requestNewReceivingAddress:EXTERNAL_BIP49_PATH]);
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertFalse(ok); }];
        for (NSNumber *path in paths) {
            XCTAssertNil([account addressForPath:path.intValue atIndex:1]);
            XCTAssertNil([account addressForPath:path.intValue atIndex:2]);
            XCTAssertNil([account addressForPath:path.intValue atIndex:100]);
            XCTAssertNotNil([account addressForPath:path.intValue atIndex:101]);
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue(([db executeUpdate:@"update hd_account_addresses set address_index=2 where path_type=? and address_index=101", path]));
            }];
        }
        [account supplyEnoughKeys:NO];
        XCTAssertTrue(account.hasCompleteSegwitAddresses);
        for (NSNumber *path in paths) XCTAssertFalse([account addressForPath:path.intValue atIndex:1].isSyncedComplete);
    }];
}

- (void)testAutomaticSegwitChangeRepairChecksLastIssuedAddress {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        PathType path = INTERNAL_BIP49_PATH;
        [account updateIssuedIndex:1 pathType:path];
        NSString *lastIssued = [account addressForPath:path atIndex:1].address;
        NSString *next = [account addressForPath:path atIndex:2].address;
        NSString *other = @"3JvL6Ymt8MVWiCNHC7oWU6nLeHNJKLZGLN";
        // Index 0 and all later surviving addresses match. Only the last issued one conflicts.
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"update hd_account_addresses set address=? where path_type=? and address_index=1",
                    other, @(path)]));
            XCTAssertTrue(([db executeUpdate:@"delete from hd_account_addresses where path_type=? and address_index in (2,3)",
                    @(path)]));
        }];
        [account supplyEnoughKeys:YES];
        XCTAssertNil([account getNewChangeAddressForPathType:path]);
        XCTAssertNil([account addressForPath:path atIndex:2]);
        XCTAssertNil([account addressForPath:path atIndex:3]);
        XCTAssertEqualObjects([account addressForPath:path atIndex:1].address, other);

        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"update hd_account_addresses set address=? where path_type=? and address_index=1",
                    lastIssued, @(path)]));
        }];
        [account supplyEnoughKeys:YES];
        XCTAssertEqualObjects([account getNewChangeAddressForPathType:path], next);
        XCTAssertNotNil([account addressForPath:path atIndex:3]);
        XCTAssertEqual([account issuedInternalIndexForPathType:path], 1);
    }];
}

- (void)testSegwitChangeRejectsConflictsAndMissingRowsForHotAndWatchOnly {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        NSString *other = @"3JvL6Ymt8MVWiCNHC7oWU6nLeHNJKLZGLN";
        NSString *to = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
        NSString *from = [account addressForPath:EXTERNAL_BIP49_PATH atIndex:0].address;
        BTHDAccountAddress *original = [account addressForPath:INTERNAL_BIP49_PATH atIndex:0];
        NSString *expected = original.address;
        XCTAssertNotEqualObjects(expected, other);
        NSString *internal = [NSString base58WithData:[account getInternalPub:INTERNAL_BIP49_PATH]];
        BTBIP32Key *otherRoot = [[BTBIP32Key alloc] initWithSeed:[NSMutableData dataWithLength:32]];
        NSString *wrong = [NSString base58WithData:otherRoot.getPubKeyExtended];
        XCTAssertNotEqualObjects(internal, wrong);
        BTTx *prev = [BTTx new];
        [prev addOutputAddress:from amount:100000];
        NSString *hash = [NSString base58WithData:prev.toData.SHA256_2];
        NSString *script = [NSString base58WithData:((BTOut *)prev.outs.firstObject).outScript];
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"insert into txs(tx_hash,block_no) values(?,1)", hash]));
            XCTAssertTrue(([db executeUpdate:@"insert into outs(tx_hash,out_sn,out_script,out_value,out_status,out_address,hd_account_id) "
                    "values(?,0,?,100000,0,?,1)", hash, script, from]));
        }];
        for (NSNumber *hot in @[@NO, @YES]) {
            [account setValue:hot forKey:@"hasSeed"];
            BTTx *(^payment)(uint64_t, NSError **) = ^BTTx *(uint64_t amount, NSError **error) {
                if (hot.boolValue) return [account newTxToAddress:to withAmount:amount pathType:INTERNAL_BIP49_PATH
                        dynamicFeeBase:10000 password:@"test" andError:error];
                return [account newTxToAddress:to withAmount:amount pathType:INTERNAL_BIP49_PATH
                        dynamicFeeBase:10000 andError:error];
            };
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue(([db executeUpdate:@"update hd_account_addresses set address=? where path_type=? and address_index=0",
                        other, @(INTERNAL_BIP49_PATH)]));
            }];
            XCTAssertFalse(account.hasCompleteSegwitAddresses);
            NSError *error = nil;
            XCTAssertNil(payment(50000, &error));
            XCTAssertEqual(error.code, ERR_TX_MISSING_CHANGE_ADDRESS_CODE);
            XCTAssertEqualObjects([account addressForPath:INTERNAL_BIP49_PATH atIndex:0].address, other);
            XCTAssertEqual(payment(100000, NULL).outs.count, 1u);
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue(([db executeUpdate:@"delete from hd_account_addresses where path_type=? and address_index=0",
                        @(INTERNAL_BIP49_PATH)]));
            }];
            for (NSString *branch in @[wrong, internal]) {
                [queue inDatabase:^(FMDatabase *db) {
                    XCTAssertTrue(([db executeUpdate:@"update hd_account_segwit_pub set segwit_internal_pub=?", branch]));
                }];
                if ([branch isEqualToString:wrong]) {
                    XCTAssertTrue([account requestNewReceivingAddress:EXTERNAL_BIP49_PATH]);
                    XCTAssertNil([account addressForPath:INTERNAL_BIP49_PATH atIndex:0]);
                    [account supplyEnoughKeys:NO];
                    XCTAssertNil([account addressForPath:INTERNAL_BIP49_PATH atIndex:0]);
                }
                error = nil;
                XCTAssertNil(payment(50000, &error));
                XCTAssertEqual(error.code, ERR_TX_MISSING_CHANGE_ADDRESS_CODE);
                BTTx *exact = payment(98300, NULL);
                XCTAssertEqual(exact.outs.count, 1u);
                XCTAssertEqual([exact amountSentTo:to], 98300u);
                BTTx *sweep = payment(100000, NULL);
                XCTAssertEqual(sweep.outs.count, 1u);
                XCTAssertEqual([sweep amountSentTo:to], 98640u);
                XCTAssertNil([account addressForPath:INTERNAL_BIP49_PATH atIndex:0]);
            }
            [[BTHDAccountAddressProvider instance] addAddress:@[original]];
            error = nil;
            BTTx *tx = payment(50000, &error);
            XCTAssertNil(error);
            if (hot.boolValue) XCTAssertTrue(tx.isSigned);
            XCTAssertEqual([tx amountSentTo:expected], 48300u);
            XCTAssertEqual([tx amountSentTo:other], 0u);
            XCTAssertTrue(account.hasCompleteSegwitAddresses);
        }
    }];
}

- (void)testInvalidSegwitRootCannotSupplyChange {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        [queue inDatabase:^(FMDatabase *db) {
            NSString *invalid = [NSString base58WithData:[NSMutableData dataWithLength:65]];
            XCTAssertTrue(([db executeUpdate:@"update hd_account_segwit_pub set segwit_internal_pub=?", invalid]));
        }];
        XCTAssertFalse(account.hasCompleteSegwitAddresses);
        XCTAssertNil([account getNewChangeAddressForPathType:INTERNAL_BIP49_PATH]);
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"delete from hd_account_addresses where path_type=?", @(INTERNAL_BIP49_PATH)]));
        }];
        XCTAssertNil([account getNewChangeAddressForPathType:INTERNAL_BIP49_PATH]);
        XCTAssertNil([account addressForPath:INTERNAL_BIP49_PATH atIndex:0]);
    }];
}

- (void)testRepairRefreshesTheReceivingFilterButRoutineTopUpsDoNot {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account addSegwitPub:@"test" complete:^(BOOL ok) { XCTAssertTrue(ok); }];
        NSString *missing = [account addressForPath:EXTERNAL_BIP49_PATH atIndex:1].address;
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue(([db executeUpdate:@"delete from hd_account_addresses where address=?", missing]));
        }];
        DiscoveryTestManager *manager = [DiscoveryTestManager new];
        manager.running = YES;
        DiscoveryTestPeer *peer = [[DiscoveryTestPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:0];
        [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
        peer.messages = [NSMutableArray array];
        [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
        Method instance = class_getClassMethod(BTPeerManager.class, @selector(instance));
        IMP stub = imp_implementationWithBlock(^id(id receiver) { return manager; });
        IMP original = method_setImplementation(instance, stub);
        @try {
            XCTAssertTrue([account requestNewReceivingAddress:EXTERNAL_BIP49_PATH]);
            [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
            XCTAssertEqualObjects([account addressForPath:EXTERNAL_BIP49_PATH], missing);
            XCTAssertEqualObjects(peer.messages, (@[@"01".hexToData, @"mempool"]));
            [peer.messages removeAllObjects];
            XCTAssertTrue([account requestNewReceivingAddress:EXTERNAL_BIP49_PATH]);
            [account supplyEnoughKeys:YES];
            [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
            XCTAssertEqual(peer.messages.count, 0u);

            // If one insert fails, the next successfully restored address can still be displayed.
            NSString *next = [account addressForPath:EXTERNAL_BIP49_PATH atIndex:4].address;
            [queue inDatabase:^(FMDatabase *db) {
                XCTAssertTrue(([db executeUpdate:@"delete from hd_account_addresses where path_type=? and address_index in (3,4)",
                        @(EXTERNAL_BIP49_PATH)]));
                XCTAssertTrue([db executeUpdate:@"create trigger miss_third before insert on hd_account_addresses "
                        "when new.address_index=3 begin select raise(abort,'test'); end"]);
            }];
            XCTAssertTrue([account requestNewReceivingAddress:EXTERNAL_BIP49_PATH]);
            [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
            XCTAssertEqualObjects([account addressForPath:EXTERNAL_BIP49_PATH], next);
            XCTAssertEqual(peer.messages.count, 2u);
            [peer.messages removeAllObjects];
            [account supplyEnoughKeys:YES];
            [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
            XCTAssertEqual(peer.messages.count, 0u);
        } @finally {
            method_setImplementation(instance, original);
            imp_removeBlock(stub);
        }
    }];
}

- (void)testNewAddressesRefreshOnlyLivePeersAndResetInventory {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    manager.running = YES;
    DiscoveryTestPeer *live = [[DiscoveryTestPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:0];
    DiscoveryTestPeer *pending = [[DiscoveryTestPeer alloc] initWithAddress:2 port:8333 timestamp:0 services:0];
    [live setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [pending setValue:@(BTPeerStatusConnecting) forKey:@"status"];
    live.messages = [NSMutableArray array];
    pending.messages = [NSMutableArray array];
    NSMutableOrderedSet *known = [NSMutableOrderedSet orderedSetWithObject:@"00".hexToData];
    [live setValue:known forKey:@"knownTxHashes"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObjectsFromArray:@[live, pending]];
    [manager refreshBloomFilterAndMempool];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects(live.messages, (@[@"01".hexToData, @"mempool"]));
    XCTAssertEqual(known.count, 0u);
    XCTAssertEqual(pending.messages.count, 0u);
    manager.running = NO;
    [manager refreshBloomFilterAndMempool];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqual(live.messages.count, 2u);
}

- (void)testEmptyDiscoveryRetriesWithoutClearingPeersAndStops {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    manager.retry = [self expectationWithDescription:@"automatic discovery retry"];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.searches, 1u);
    XCTAssertEqualObjects([manager valueForKey:@"reconnectDelay"], @5);
    [self waitForExpectationsWithTimeout:9 handler:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects([manager valueForKey:@"reconnectDelay"], @10);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertNil([manager valueForKey:@"reconnectRetry"]);
    XCTAssertFalse(manager.running);
}

- (void)testRestartSuppressesOnlyThePreviousDiscoveryFailure {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    XCTestExpectation *done = [self expectationWithDescription:@"queued failures delivered"];
    dispatch_async(dispatch_get_main_queue(), ^{
        __block NSUInteger failures = 0;
        id observer = [NSNotificationCenter.defaultCenter addObserverForName:BTPeerManagerSyncFailedNotification
                object:nil queue:nil usingBlock:^(NSNotification *note) { failures++; }];
        // Keep both failure notifications queued until the second discovery has completed.
        [manager start];
        [queue waitUntilAllOperationsAreFinished];
        XCTAssertNotNil([manager valueForKey:@"reconnectRetry"]);
        [manager stop];
        [manager start];
        [queue waitUntilAllOperationsAreFinished];
        XCTAssertEqual(manager.searches, 2u);
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter removeObserver:observer];
            XCTAssertEqual(failures, 1u);
            [manager stop];
            [queue waitUntilAllOperationsAreFinished];
            [done fulfill];
        });
    });
    [self waitForExpectationsWithTimeout:3 handler:nil];
}

- (void)testForegroundRetryAfterFailureLimitAndLastNonDownloadPeerDisconnect {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    manager.running = YES;
    [manager setValue:@YES forKey:@"connected"];
    DiscoveryTestPeer *peer = [[DiscoveryTestPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:0];
    DiscoveryTestPeer *other = [[DiscoveryTestPeer alloc] initWithAddress:2 port:8333 timestamp:0 services:0];
    [other setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObjectsFromArray:@[peer, other]];
    [manager peer:peer disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertTrue(manager.connected);
    [manager setValue:@(MAX_CONNECT_FAILURE_COUNT - 1) forKey:@"connectFailure"];
    [other disconnectPeer];
    XCTAssertFalse(manager.connected);
    [manager peer:other disconnectedWithError:[NSError errorWithDomain:NSPOSIXErrorDomain code:1 userInfo:nil]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertFalse(manager.connected);
    XCTAssertNil(manager.blocksRemainingForSend);
    XCTAssertNotNil([manager valueForKey:@"reconnectRetry"]);
    NSUInteger searches = manager.searches;
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.searches, searches + 1);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testRepeatedResumeCoalescesAndIgnoresDiscoveryFromStoppedSession {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    manager.pendingLimits = [NSMutableArray array];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    [manager start];
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.pendingLimits.count, 1u);
    [manager stop];
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.pendingLimits.count, 2u);
    void (^stale)(int) = manager.pendingLimits.firstObject;
    void (^fresh)(int) = manager.pendingLimits.lastObject;
    manager.pendingLimits = nil;
    if (stale) stale(2);
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.searches, 0u);
    if (fresh) fresh(2);
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.searches, 1u);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testLateDisconnectDoesNotRemoveReplacementAtSameIP {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    manager.running = YES;
    DiscoveryTestPeer *old = [[DiscoveryTestPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:0];
    DiscoveryTestPeer *live = [[DiscoveryTestPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:0];
    [live setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:live];
    manager.downloadPeer = live;
    [manager setValue:@YES forKey:@"connected"];
    [manager peer:old disconnectedWithError:nil];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.connectedPeers.anyObject, live);
    XCTAssertEqual(manager.downloadPeer, live);
    XCTAssertTrue(manager.connected);
    XCTAssertEqual(manager.searches, 0u);
}

// Consecutive BTC mainnet headers at 977760–977762.
static const uint32_t fixtureHeight = 977760;
- (NSArray<NSData *> *)headers {
    return @[@"0040bf31bfddb3ed4ce890a6cd46f25dfc6c8b324096898e894c01000000000000000000a65c6dc9d964e093e833374e7905849eef42f34000bc039f960f9e2d8c4d5edc6012096ba3f00117c42a2697".hexToData,
             @"00e0612bcc45f3139f1d66c4581387c98d8e7f218b9eb49e1841010000000000000000001e43326b22ada439afa59d595f75c5e76a1043fb4c3a9f581b23e740f4fca35f4a16096ba3f00117dc1d2d22".hexToData,
             @"00e016281f88f4b7d44cda00aee0636d4cc52e5fa40d3bcd90a3000000000000000000001d94b6699456192d35c49b0838b3d37b257f1e13f0ae4b283c5b54396e605c2f3d17096ba3f001172b2c468a".hexToData];
}

- (NSData *)wireHeaders:(NSArray<NSData *> *)headers {
    NSMutableData *wire = [NSMutableData data];
    [wire appendVarInt:headers.count];
    for (NSData *header in headers) {
        [wire appendData:header];
        [wire appendUInt8:0];
    }
    return wire;
}

- (HeaderTestPeer *)startPeerAtHeight:(uint32_t)height {
    HeaderTestPeer *peer = [[HeaderTestPeer alloc] initWithAddress:0x7f000001 port:8333 timestamp:0 services:0];
    [peer setValue:@(BTPeerStatusConnecting) forKey:@"status"];
    NSMutableData *version = [NSMutableData data];
    [version appendUInt32:70016];
    [version appendUInt64:0xc09 | NODE_BLOOM];
    [version increaseLengthBy:69];
    [version appendUInt32:height];
    [version appendUInt8:1];
    [peer acceptVersionMessage:version];
    [peer acceptVerAckMessage:nil];
    XCTAssertTrue(peer.checkingMainnetHeaders);
    XCTAssertEqual(peer.versionLastBlock, 0u);
    return peer;
}

- (BTBlock *)blockAtIndex:(NSUInteger)index {
    BTBlock *block = [BTBlock blockWithMessage:self.headers[index]];
    block.blockNo = fixtureHeight + (uint32_t)index;
    block.isMain = YES;
    return block;
}

- (BTBlock *)alternateTipAfter:(BTBlock *)ancestor {
    // Represents a formerly accepted local block with the same target and different hash.
    return [[BTBlock alloc] initWithBlockNo:ancestor.blockNo + 1 blockHash:[NSMutableData dataWithLength:32]
            blockRoot:nil blockVer:0 blockBits:ancestor.blockBits blockNonce:0 blockTime:ancestor.blockTime + 600
            blockPrev:ancestor.blockHash isMain:YES];
}

- (void)testFeeFilterWireBoundaryAndInvalidMessages {
    XCTAssertGreaterThanOrEqual(PROTOCOL_VERSION, 70013);
    XCTAssertEqual(MIN_PROTO_VERSION, 70001);
    FeeTestPeer *peer = [[FeeTestPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:0];
    NSData *target = @"6400000000000000".hexToData;
    [peer acceptFeeFilterMessage:target];
    XCTAssertEqual(peer.feeFilter, -1);
    XCTAssertFalse(peer.isHighFeeRelay);
    XCTAssertFalse(peer.isLowFeeRelay);
    [peer connectPeer];
    XCTAssertTrue(peer.checkingMainnetHeaders); // normal peers do not wait for a fee message
    [peer setValue:@70012 forKey:@"version"];
    [peer acceptFeeFilterMessage:target];
    XCTAssertEqual(peer.feeFilter, -1);
    [peer setValue:@70013 forKey:@"version"];
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [peer acceptMessage:target type:MSG_FEEFILTER];
    [self drainPeerLoop];
    XCTAssertEqual(peer.feeFilter, 100);
    XCTAssertTrue(peer.isLowFeeRelay);
    XCTAssertEqual(peer.requests, 1u);
    [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
    [peer setValue:[self blockAtIndex:2] forKey:@"currentBlock"];
    for (NSString *hex in @[@"01", @"000000000000000000", @"ffffffffffffffff", @"0140075af0750700"]) {
        [peer acceptMessage:hex.hexToData type:MSG_FEEFILTER];
    }
    [self drainPeerLoop];
    XCTAssertEqual(peer.feeFilter, 100);
    XCTAssertNotNil([peer valueForKey:@"currentBlock"]);
    [peer acceptFeeFilterMessage:@"e703000000000000".hexToData]; // 999 sat/kvB
    XCTAssertTrue(peer.isLowFeeRelay);
    XCTAssertFalse(peer.isHighFeeRelay);
    [peer acceptFeeFilterMessage:@"e803000000000000".hexToData]; // 1000 sat/kvB
    XCTAssertTrue(peer.isHighFeeRelay);
    XCTAssertFalse(peer.isLowFeeRelay);
    [peer acceptFeeFilterMessage:@"0000000000000000".hexToData];
    XCTAssertTrue(peer.isLowFeeRelay);
    XCTAssertFalse(peer.closed);
}

- (void)testBloomSupportIsRequiredForPublicPeersButNotLegacyOrCustomNodes {
    FeeTestPeer *noBloom = [FeeTestPeer new];
    [noBloom connectWithVersion:70011 services:NODE_NETWORK | NODE_WITNESS];
    XCTAssertTrue(noBloom.closed);
    XCTAssertEqual(noBloom.requests, 0u);
    FeeTestPeer *oldProbe = [FeeTestPeer new];
    oldProbe.feeProbe = YES;
    [oldProbe connectWithVersion:70012 services:NODE_BLOOM];
    XCTAssertTrue(oldProbe.closed);
    XCTAssertNil(oldProbe.probeFilter);
    for (NSNumber *custom in @[@YES, @NO]) {
        FeeTestPeer *peer = [FeeTestPeer new];
        peer.customPeer = custom.boolValue;
        [peer connectWithVersion:custom.boolValue ? 70016 : 70010 services:NODE_NETWORK];
        XCTAssertEqual(peer.requests, 1u);
        XCTAssertFalse(peer.closed);
        [peer disconnectPeer];
    }
}

- (void)isolatePeerCache {
    // Never reuse peers from another test or a simulator wallet.
    BTDatabaseManager *schema = BTDatabaseManager.instance;
    FMDatabaseQueue *original = schema.getTxDbQueue;
    FMDatabaseQueue *isolated = [FMDatabaseQueue databaseQueueWithPath:@":memory:"];
    [isolated inDatabase:^(FMDatabase *db) {
        for (NSString *table in @[@"peersSql", @"blocksSql", @"hdAccountAddressSql"]) {
            XCTAssertTrue([db executeUpdate:[schema valueForKey:table]]);
        }
    }];
    [schema setValue:isolated forKey:@"txQueue"];
    [self addTeardownBlock:^{
        [schema setValue:original forKey:@"txQueue"];
        [isolated close];
    }];
}

- (void)testManualReloadRunsAfterQueuedWritesAndStopOutsidePeerQueue {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    manager.running = YES;
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    queue.suspended = YES;
    __block BOOL written = NO;
    [queue addOperationWithBlock:^{ written = YES; }];
    [manager stop];
    XCTAssertFalse(manager.running);
    XCTAssertGreaterThan(manager.waitingTaskCount, 0);
    XCTestExpectation *done = [self expectationWithDescription:@"ready for wallet reload"];
    [manager afterPendingPeerTasks:^{
        XCTAssertTrue(written);
        XCTAssertFalse(manager.running);
        XCTAssertFalse(NSThread.isMainThread);
        XCTAssertNotEqual(NSOperationQueue.currentQueue, queue);
        XCTAssertEqual(manager.waitingTaskCount, 0);
        [done fulfill];
    }];
    queue.suspended = NO;
    [self waitForExpectations:@[done] timeout:3];
}

- (void)testStopPreservesCachedPeersAndReleasesSession {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.running = manager.synchronizing = YES;
    BTPeer *active = [[BTPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:1];
    BTPeer *pending = [[BTPeer alloc] initWithAddress:2 port:8333 timestamp:0 services:1];
    BTPeer *idle = [[BTPeer alloc] initWithAddress:3 port:8333 timestamp:0 services:1];
    [BTPeerProvider.instance addPeers:@[active, pending, idle]];
    [active connectSucceed];
    [active setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [pending setValue:@(BTPeerStatusConnecting) forKey:@"status"];
    active.delegate = pending.delegate = manager;
    [[manager valueForKey:@"mutableConnectedPeers"] addObjectsFromArray:@[active, pending]];
    manager.downloadPeer = active;
    [manager setValue:pending forKey:@"refreshingStandby"];
    NSMutableDictionary *relays = [manager valueForKey:@"txRelays"];
    relays[@"01".hexToData] = [NSMutableSet setWithObject:active];

    [manager stop];
    [manager peer:active disconnectedWithError:nil];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.connectedPeers.count, 0u);
    XCTAssertEqual(active.status, BTPeerStatusDisconnected);
    XCTAssertEqual(pending.status, BTPeerStatusDisconnected);
    XCTAssertNil(manager.downloadPeer);
    XCTAssertNil([manager valueForKey:@"refreshingStandby"]);
    XCTAssertFalse(manager.synchronizing);
    XCTAssertEqual(relays.count, 0u);
    NSArray *cached = [BTPeerProvider.instance getAllPeers];
    XCTAssertEqual(cached.count, 3u);
    for (BTPeer *peer in cached) XCTAssertEqual(peer.peerConnectedCnt, peer.peerAddress == 1 ? 1 : 0);

    [manager clearPeers];
    XCTAssertEqual([BTPeerProvider.instance getAllPeers].count, 0u);
}

- (void)testImmediateRestartIgnoresOldClosesButEvictsFailedReplacement {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.running = YES;
    manager.pendingLimits = [NSMutableArray array]; // Keep discovery offline while we install the replacement.
    BTPeer *old = [[BTPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:1];
    [BTPeerProvider.instance addPeers:@[old]];
    [old connectSucceed];
    old.delegate = manager;
    [old setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:old];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    queue.suspended = YES;
    @try {
        [manager peer:old disconnectedWithError:nil]; // Queued before stop, processed after start.
        [manager stop];
        [manager start];
    } @finally {
        queue.suspended = NO;
        [queue waitUntilAllOperationsAreFinished];
    }
    [manager peer:old disconnectedWithError:nil]; // Socket close before discovery finishes.
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertTrue(manager.running);
    XCTAssertEqual(manager.pendingLimits.count, 1u);
    manager.pendingLimits = nil;
    XCTAssertEqual(manager.connectedPeers.count, 0u);
    XCTAssertEqual([[manager valueForKey:@"abandonPeers"] count], 0u);
    NSArray<BTPeer *> *cached = [BTPeerProvider.instance getAllPeers];
    XCTAssertEqual(cached.count, 1u);
    BTPeer *fresh = cached.firstObject;
    if (!fresh) return;
    XCTAssertEqual(fresh.peerConnectedCnt, 1);
    fresh.delegate = manager;
    [fresh setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:fresh];
    manager.downloadPeer = fresh;
    [manager peer:old disconnectedWithError:[NSError errorWithDomain:NSPOSIXErrorDomain code:1 userInfo:nil]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.connectedPeers.anyObject, fresh);
    XCTAssertEqual(manager.downloadPeer, fresh);
    XCTAssertEqual([BTPeerProvider.instance getAllPeers].count, 1u);

    [fresh disconnectPeer];
    [manager peer:fresh disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual([BTPeerProvider.instance getAllPeers].count, 0u);
    XCTAssertNil(manager.downloadPeer);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testRestartKeepsPrunedLocalCloseButEvictsConfirmedFailure {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.running = YES;
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    BTPeer *old = [[BTPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:1];
    BTPeer *failed = [[BTPeer alloc] initWithAddress:2 port:8333 timestamp:0 services:1];
    [BTPeerProvider.instance addPeers:@[old, failed]];
    for (BTPeer *peer in @[old, failed]) {
        peer.delegate = manager;
        [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
        [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
    }
    [old connectSucceed];
    [old disconnectPeer];
    [failed disconnectForFailure];
    [manager start]; // Discovery prunes the local close before either callback runs.
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects(manager.connectedPeers, [NSSet setWithObject:failed]);

    manager.pendingLimits = [NSMutableArray array]; // Delay selection of a replacement.
    [manager stop];
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    [manager peer:old disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects(BTPeerProvider.instance.getAllPeers, (@[old]));
    manager.pendingLimits = nil;
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testPeerFieldLengthsStayWithinTheMessage {
    NSUInteger length = 0;
    NSData *fields = @"00024142".hexToData;
    XCTAssertEqualObjects([fields dataAtOffset:0 length:&length], NSData.data);
    XCTAssertEqual(length, 1u);
    XCTAssertEqualObjects([fields stringAtOffset:1 length:&length], @"AB");
    XCTAssertEqual(length, 3u);
    XCTAssertNil([fields hashAtOffset:NSUIntegerMax]);
    XCTAssertEqual([fields UInt32AtOffset:NSUIntegerMax], 0u);
    for (NSString *hex in @[@"fd", @"fe0000", @"ff00000000", @"0201", @"ffffffffffffffffff"]) {
        NSData *data = hex.hexToData;
        XCTAssertNil([data dataAtOffset:0 length:&length]);
        XCTAssertEqual(length, data.length);
        XCTAssertNil([data stringAtOffset:0 length:NULL]);
    }
}

- (void)testSerializedHeaderRoundTripsButIsNotAMerkleProof {
    BTBlock *header = [BTBlock blockWithMessage:self.headers.firstObject];
    NSData *serialized = header.toData;
    XCTAssertEqual(serialized.length, 86u);
    BTBlock *restored = [BTBlock blockWithMessage:serialized];
    XCTAssertTrue(restored.valid);
    XCTAssertEqualObjects(restored.blockHash, header.blockHash);
    XCTAssertEqualObjects(restored.toData, serialized);

    BTPeer *peer = [BTPeer new];
    [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [peer processMessage:serialized type:MSG_MERKLEBLOCK];
    XCTAssertTrue(peer.connectionFailed);
    XCTAssertEqual(peer.status, BTPeerStatusDisconnected);

    NSMutableData *incomplete = [serialized mutableCopy];
    incomplete.length--;
    XCTAssertNil([BTBlock blockWithMessage:incomplete]);
    [incomplete appendUInt8:1];
    XCTAssertNil([BTBlock blockWithMessage:incomplete]);
}

- (void)testPeerMerkleBlockPreservesHeadersAndRejectsIncompleteProofs {
    NSMutableData *wire = [self.headers.firstObject mutableCopy];
    BTBlock *header = [BTBlock blockWithMessage:wire];
    XCTAssertTrue(header.valid);
    [wire appendUInt8:0];
    XCTAssertTrue([BTBlock blockWithMessage:wire].valid);
    wire.length = 80;
    [wire appendUInt32:1];
    [wire appendVarInt:1];
    [wire appendData:header.blockRoot];
    [wire appendVarInt:1];
    XCTAssertNil([BTBlock blockWithMessage:wire]);
    [wire appendUInt8:1];
    BTBlock *block = [BTBlock blockWithMessage:wire];
    XCTAssertTrue(block.valid);
    XCTAssertEqualObjects(block.txHashes, @[header.blockRoot]);
    [wire appendUInt8:0];
    XCTAssertEqualObjects([BTBlock blockWithMessage:wire].txHashes, block.txHashes);
    [wire resetBytesInRange:NSMakeRange(80, 4)];
    XCTAssertNil([BTBlock blockWithMessage:wire]);
    wire.length = 80;
    [wire appendUInt32:1];
    [wire appendVarInt:UINT64_MAX];
    XCTAssertNil([BTBlock blockWithMessage:wire]);
}

- (void)testLegacyTransactionsKeepTheirBytesAndHashes {
    for (NSString *hex in [rawTxs componentsSeparatedByString:@"\n"]) {
        NSData *bytes = hex.hexToData;
        BTTx *tx = [[BTTx alloc] initWithMessage:bytes];
        XCTAssertEqualObjects(tx.txHash, bytes.SHA256_2);
        XCTAssertEqualObjects(tx.toData, bytes);
    }
}

- (void)testPeerTransactionRequiresCompleteInputsOutputsAndWitnesses {
    NSMutableData *wire = [NSMutableData data];
    [wire appendUInt32:1];
    [wire appendVarInt:1];
    [wire appendData:self.headers.firstObject.SHA256_2];
    [wire appendUInt32:0];
    [wire appendVarInt:0];
    [wire appendUInt32:UINT32_MAX];
    NSUInteger outputs = wire.length;
    [wire appendVarInt:1];
    [wire appendUInt64:1000];
    [wire appendVarInt:1];
    [wire appendUInt8:0x51];
    [wire appendUInt32:12];
    BTTx *plain = [BTTx transactionWithMessage:wire];
    XCTAssertEqualObjects(plain.txHash, wire.SHA256_2);
    NSMutableData *segwit = [wire mutableCopy];
    [segwit replaceBytesInRange:NSMakeRange(4, 0) withBytes:"\x00\x01" length:2];
    [segwit replaceBytesInRange:NSMakeRange(segwit.length - 4, 0) withBytes:"\x01\x01\x11" length:3];
    BTTx *witness = [BTTx transactionWithMessage:segwit];
    XCTAssertEqualObjects(witness.txHash, plain.txHash);
    XCTAssertEqual(witness.txLockTime, 12u);
    NSMutableData *twoItems = [wire mutableCopy];
    [twoItems replaceBytesInRange:NSMakeRange(4, 0) withBytes:"\x00\x01" length:2];
    twoItems.length -= sizeof(uint32_t);
    [twoItems appendData:@"02011121".hexToData];
    [twoItems increaseLengthBy:33];
    [twoItems appendUInt32:12];
    BTTx *twoItemWitness = [BTTx transactionWithMessage:twoItems];
    XCTAssertEqualObjects(twoItemWitness.txHash, plain.txHash);
    XCTAssertEqual(twoItemWitness.txLockTime, 12u);
    NSMutableData *script = [@"0014".hexToData mutableCopy];
    [script appendData:[NSMutableData dataWithLength:33].hash160];
    XCTAssertEqualObjects(((BTIn *)twoItemWitness.ins.firstObject).inSignature, script);
    for (NSData *tx in @[wire, segwit, twoItems]) {
        for (NSUInteger size = 0; size < tx.length; size++) {
            XCTAssertNil([BTTx transactionWithMessage:[tx subdataWithRange:NSMakeRange(0, size)]]);
        }
        // The legacy importer allowed extra data before the final lock time.
        NSMutableData *extended = [tx mutableCopy];
        [extended replaceBytesInRange:NSMakeRange(tx.length - 4, 0) withBytes:"\x00" length:1];
        XCTAssertEqualObjects([BTTx transactionWithMessage:extended].txHash, plain.txHash);
    }
    wire.length = outputs;
    [wire appendVarInt:UINT64_MAX];
    [wire appendUInt32:0];
    XCTAssertNil([BTTx transactionWithMessage:wire]);
}

- (void)testPeerRejectsIncompleteMessagesWithoutWaitingForAnotherFrame {
    for (NSString *type in @[MSG_TX, MSG_MERKLEBLOCK, MSG_INV, MSG_GETDATA, MSG_NOTFOUND]) {
        BTPeer *peer = [BTPeer new];
        [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
        XCTAssertNoThrow([peer processMessage:@"01".hexToData type:type]);
        XCTAssertTrue(peer.connectionFailed, @"%@", type);
        XCTAssertEqual(peer.status, BTPeerStatusDisconnected, @"%@", type);
    }
    BTPeer *peer = [BTPeer new];
    [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [peer processMessage:@"00".hexToData type:MSG_INV];
    XCTAssertEqual(peer.status, BTPeerStatusConnected);
    // A truncated diagnostic should not evict an otherwise healthy peer.
    XCTAssertNoThrow([peer processMessage:@"01".hexToData type:MSG_REJECT]);
    XCTAssertEqual(peer.status, BTPeerStatusConnected);
    XCTAssertFalse(peer.connectionFailed);
    // A valid header alone is not a complete filtered block.
    [peer processMessage:self.headers.firstObject type:MSG_MERKLEBLOCK];
    XCTAssertTrue(peer.connectionFailed);
    XCTAssertEqual(peer.status, BTPeerStatusDisconnected);
}

- (void)testPeerChecksPayloadSizeBeforeReadingIt {
    for (NSString *type in @[MSG_TX, MSG_MERKLEBLOCK]) {
        for (NSNumber *size in @[@4000001, @(MAX_MSG_LENGTH + 1)]) {
            // Only a header is available, so an accepted peer should wait for more data.
            NSMutableData *header = [NSMutableData data];
            [header appendUInt32:BITCOIN_MAGIC_NUMBER];
            [header appendNullPaddedString:type length:12];
            [header appendUInt32:size.unsignedIntValue];
            [header appendUInt32:0];
            NSInputStream *stream = [NSInputStream inputStreamWithData:header];
            BTPeer *peer = [BTPeer new];
            [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
            [peer setValue:stream forKey:@"inputStream"];
            [peer setValue:[NSMutableData data] forKey:@"msgHeader"];
            [peer setValue:[NSMutableData data] forKey:@"msgPayload"];
            [stream open];
            [peer stream:stream handleEvent:NSStreamEventHasBytesAvailable];
            [stream close];
            BOOL tooLarge = size.unsignedIntValue > MAX_MSG_LENGTH;
            XCTAssertEqual(peer.connectionFailed, tooLarge);
            XCTAssertEqual(peer.status, tooLarge ? BTPeerStatusDisconnected : BTPeerStatusConnected);
        }
    }
}

- (void)testLocalRelevanceExceptionPreservesPeerAndTransactionRelay {
    HeaderTestManager *manager = [HeaderTestManager new];
    manager.running = YES;
    manager.registered = [NSMutableArray array];
    HeaderTestPeer *peer = [HeaderTestPeer new];
    peer.delegate = manager;
    [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [peer setValue:@(MAX_UNRELATED_TX_RELAY_COUNT) forKey:@"unrelatedTxRelayCount"];
    NSData *message = @"010000000101000000000000000000000000000000000000000000000000000000000000000000000000ffffffff011027000000000000015100000000".hexToData;
    [peer requestRelayTransaction:message.SHA256_2];
    XCTAssertFalse(peer.isIdleForReplacement);

    Method check = class_getInstanceMethod(BTAddressManager.class, @selector(isTxRelated:));
    IMP stub = imp_implementationWithBlock(^BOOL(BTAddressManager *wallet, BTTx *tx) {
        ((BTOut *)tx.outs.firstObject).hdAccountId = 42;
        [NSException raise:NSInternalInconsistencyException format:@"Simulated local address lookup failure"];
        return NO;
    });
    IMP original = method_setImplementation(check, stub);
    @try {
        XCTAssertNoThrow([peer processMessage:message type:MSG_TX]);
        BTTx *dust = [BTTx transactionWithMessage:message];
        ((BTOut *)dust.outs.firstObject).outValue = TX_MIN_OUTPUT_AMOUNT - 1;
        XCTAssertNoThrow([peer processMessage:dust.toData type:MSG_TX]);
    } @finally {
        method_setImplementation(check, original);
        imp_removeBlock(stub);
    }
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqual(peer.status, BTPeerStatusConnected);
    XCTAssertFalse(peer.connectionFailed);
    XCTAssertTrue(peer.isIdleForReplacement);
    XCTAssertEqualObjects([peer valueForKey:@"unrelatedTxRelayCount"], @(MAX_UNRELATED_TX_RELAY_COUNT));
    XCTAssertEqualObjects(manager.registered, (@[@[message.SHA256_2, @NO]]));
    XCTAssertEqual(((BTOut *)manager.lastRegisteredTx.outs.firstObject).hdAccountId, 0);
}

- (void)testPeerDecoderFailureOnlyRetiresThatConnection {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.running = YES;
    manager.pendingLimits = [NSMutableArray array];
    BTPeer *bad = [[FailingDecodePeer alloc] initWithAddress:1 port:8333 timestamp:0 services:1];
    BTPeer *good = [[BTPeer alloc] initWithAddress:2 port:8333 timestamp:0 services:1];
    [BTPeerProvider.instance addPeers:@[bad, good]];
    bad.delegate = good.delegate = manager;
    for (BTPeer *peer in @[bad, good]) [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObjectsFromArray:@[bad, good]];
    [bad setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [bad acceptMessage:NSData.data type:MSG_TX];
    [self drainPeerLoop];
    [self drainPeerLoop]; // The disconnect callback is scheduled while processing the message.
    XCTAssertTrue(bad.connectionFailed);
    XCTAssertEqual(bad.status, BTPeerStatusDisconnected);
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects(BTPeerProvider.instance.getAllPeers, (@[good]));
    XCTAssertEqualObjects(manager.connectedPeers, [NSSet setWithObject:good]);
    XCTAssertEqual(good.status, BTPeerStatusConnected);
    manager.pendingLimits = nil;
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testLiveSessionStillEvictsTimeoutsAndProtocolFailures {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.running = YES;
    manager.pendingLimits = [NSMutableArray array];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    BTPeer *timedOut = [[BTPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:1];
    BTPeer *invalid = [[BTPeer alloc] initWithAddress:2 port:8333 timestamp:0 services:1];
    [BTPeerProvider.instance addPeers:@[timedOut, invalid]];
    timedOut.delegate = invalid.delegate = manager;
    // Discovery can prune a disconnected socket before its failure callback runs.
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:invalid];
    [manager peer:timedOut disconnectedWithError:[NSError errorWithDomain:@"bitheri" code:ERR_PEER_TIMEOUT_CODE userInfo:nil]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects([BTPeerProvider.instance getAllPeers], (@[invalid]));
    [manager peer:invalid disconnectedWithError:[NSError errorWithDomain:@"bitheri" code:ERR_PEER_DISCONNECT_CODE userInfo:nil]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.connectedPeers.count, 0u);
    XCTAssertEqual([BTPeerProvider.instance getAllPeers].count, 0u);
    XCTAssertEqualObjects([manager valueForKey:@"connectFailure"], @1);
    manager.pendingLimits = nil;
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testRestartDropsRejectedProofBeforeDiscoveryEvenWhenCloseIsQueued {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.running = YES;
    manager.pendingLimits = [NSMutableArray array];
    HeaderTestPeer *bad = [self startPeerAtHeight:fixtureHeight + 2];
    BTPeer *good = [[BTPeer alloc] initWithAddress:2 port:8333 timestamp:0 services:1];
    [BTPeerProvider.instance addPeers:@[bad, good]];
    [good connectSucceed];
    bad.delegate = good.delegate = manager;
    [good setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObjectsFromArray:@[bad, good]];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    queue.suspended = YES;
    @try {
        NSMutableData *invalid = [self.headers[1] mutableCopy];
        ((uint8_t *)invalid.mutableBytes)[79] ^= 1;
        XCTAssertFalse([BTBlock blockWithMessage:invalid].valid);
        [bad acceptMainnetHeaders:[self wireHeaders:@[self.headers[0], invalid]]];
        XCTAssertTrue(bad.closed);
        XCTAssertNil(bad.verifiedTipHash);
        [manager peer:bad disconnectedWithError:nil];
        [manager stop];
        [manager start];
    } @finally {
        queue.suspended = NO;
        [queue waitUntilAllOperationsAreFinished];
    }
    XCTAssertEqual(manager.pendingLimits.count, 1u);
    manager.pendingLimits = nil;
    NSArray<BTPeer *> *cached = [BTPeerProvider.instance getAllPeers];
    XCTAssertEqualObjects(cached, (@[good]));
    XCTAssertEqual(cached.firstObject.peerConnectedCnt, 1);
    XCTAssertFalse(manager.connected);
    XCTAssertNil(manager.downloadPeer);
    XCTAssertEqual([[manager valueForKey:@"abandonPeers"] count], 0u);

    // A fresh discovery can return the same address. A late close cannot invalidate it again.
    BTPeer *fresh = [[BTPeer alloc] initWithAddress:bad.peerAddress port:bad.peerPort timestamp:0 services:1];
    [BTPeerProvider.instance addPeers:@[fresh]];
    fresh.delegate = manager;
    [fresh setValue:@(BTPeerStatusConnecting) forKey:@"status"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:fresh];
    [manager peer:bad disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.connectedPeers.anyObject, fresh);
    XCTAssertEqual([BTPeerProvider.instance getAllPeers].count, 2u);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testStopDistinguishesFailuresFromLocalClosesBeforeSocketCallbacks {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.running = YES;
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    NSMutableArray<BTPeer *> *peers = [NSMutableArray array];
    for (uint32_t i = 1; i <= 6; i++) {
        BTPeer *peer = [[BTPeer alloc] initWithAddress:i port:8333 timestamp:0 services:1];
        peer.delegate = manager;
        [peer setValue:@(i <= 3 || i == 6 ? BTPeerStatusConnecting : BTPeerStatusConnected) forKey:@"status"];
        [peers addObject:peer];
    }
    [BTPeerProvider.instance addPeers:peers];
    [[manager valueForKey:@"mutableConnectedPeers"] addObjectsFromArray:peers];
    NSError *timeout = [NSError errorWithDomain:@"bitheri" code:ERR_PEER_TIMEOUT_CODE userInfo:nil];
    queue.suspended = YES;
    @try {
        // No socket run loop. All close callbacks are still outstanding at stop.
        [peers[0] disconnectWithError:timeout];
        [peers[1] disconnectWithError:[NSError errorWithDomain:NSPOSIXErrorDomain code:54 userInfo:nil]];
        [peers[2] stream:[NSInputStream inputStreamWithData:[NSData data]] handleEvent:NSStreamEventEndEncountered];
        [peers[3] disconnectPeer]; // Local closure, e.g. a change of download peer.
        [peers[3] disconnectWithError:timeout]; // Late timer on the same closed socket.
        [manager stop];
        [peers[4] disconnectWithError:timeout]; // The session is already stopped.
    } @finally {
        queue.suspended = NO;
        [queue waitUntilAllOperationsAreFinished];
    }
    NSSet *cached = [NSSet setWithArray:[BTPeerProvider.instance getAllPeers]];
    XCTAssertEqualObjects(cached, ([NSSet setWithObjects:peers[3], peers[4], peers[5], nil]));
    XCTAssertEqual(manager.connectedPeers.count, 0u);
    XCTAssertEqual(manager.searches, 0u);
}

- (void)testEstablishedStreamLossPreservesCacheButProtocolFailuresAndTimeoutsDoNot {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.running = YES;
    manager.pendingLimits = [NSMutableArray array];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    NSMutableArray<BTPeer *> *peers = [NSMutableArray array];
    for (uint32_t i = 1; i <= 6; i++) {
        BTPeer *peer = [[BTPeer alloc] initWithAddress:i port:8333 timestamp:0 services:1];
        peer.delegate = manager;
        [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
        [peers addObject:peer];
    }
    [BTPeerProvider.instance addPeers:peers];
    [[manager valueForKey:@"mutableConnectedPeers"] addObjectsFromArray:peers];
    NSError *reset = [NSError errorWithDomain:NSPOSIXErrorDomain code:ECONNRESET userInfo:nil];
    NSInputStream *stream = [NSInputStream inputStreamWithData:[NSData data]];
    // Exercise both a completed callback and a close still pending at stop.
    [peers[0] disconnectWithError:reset];
    [peers[1] stream:stream handleEvent:NSStreamEventEndEncountered];
    [manager peer:peers[0] disconnectedWithError:reset];
    [manager peer:peers[1] disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.connectedPeers.count, 4u);
    [peers[2] disconnectWithError:reset];
    [peers[3] stream:stream handleEvent:NSStreamEventEndEncountered];
    [peers[4] disconnectForFailure];
    [peers[5] disconnectWithError:[NSError errorWithDomain:@"bitheri" code:ERR_PEER_TIMEOUT_CODE userInfo:nil]];
    [manager stop];
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects([NSSet setWithArray:BTPeerProvider.instance.getAllPeers],
                          [NSSet setWithArray:[peers subarrayWithRange:NSMakeRange(0, 4)]]);
    [manager.pendingLimits removeAllObjects];
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testStopDoesNotEvictReplacementOrAnotherPortAtTheSameIP {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.running = YES;
    BTPeer *old = [[BTPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:1];
    BTPeer *live = [[BTPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:1];
    BTPeer *custom = [[BTPeer alloc] initWithAddress:2 port:18444 timestamp:0 services:1];
    BTPeer *cached = [[BTPeer alloc] initWithAddress:2 port:8333 timestamp:0 services:1];
    custom.customPeer = YES;
    [BTPeerProvider.instance addPeers:@[live, cached]];
    for (BTPeer *p in @[old, live, custom]) {
        p.delegate = manager;
        [p setValue:@(BTPeerStatusConnected) forKey:@"status"];
    }
    NSMutableSet *active = [manager valueForKey:@"mutableConnectedPeers"];
    [active addObjectsFromArray:@[old, custom]];
    NSError *timeout = [NSError errorWithDomain:@"bitheri" code:ERR_PEER_TIMEOUT_CODE userInfo:nil];
    [old disconnectWithError:timeout];
    [custom disconnectWithError:timeout];
    [custom connectError]; // A live callback must also leave the public port alone.
    XCTAssertEqual(BTPeerProvider.instance.getAllPeers.count, 2u);
    [active removeObject:old];
    [active addObject:live];
    [manager stop];
    [manager peer:old disconnectedWithError:timeout];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects([NSSet setWithArray:[BTPeerProvider.instance getAllPeers]],
                          ([NSSet setWithObjects:live, cached, nil]));
}

- (void)testStopKeepsPeerWhenLocalCheckpointNeedsRechecking {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.running = YES;
    HeaderTestPeer *peer = [self startPeerAtHeight:fixtureHeight + 2];
    HeaderTestChain *chain = [HeaderTestChain new];
    chain.lastBlock = [self blockAtIndex:0];
    peer.walletChain = (id)chain;
    peer.delegate = manager;
    [BTPeerProvider.instance addPeers:@[peer]];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
    // Replay the checkpoint explicitly, even when another test populated the shared prefix.
    [peer acceptMainnetHeaders:[self wireHeaders:@[self.headers[0]]]];
    [peer acceptMainnetHeaders:[self wireHeaders:@[]]];
    XCTAssertTrue(peer.closed);
    XCTAssertNotNil(peer.suggestedCheckpoint);
    [manager stop];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects([BTPeerProvider.instance getAllPeers], (@[peer]));
}

- (DiscoveryTestManager *)feeManager {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.running = manager.alreadySynced = YES;
    [manager setValue:@YES forKey:@"connected"];
    [manager setValue:@(UIApplicationStateActive) forKey:@"appState"];
    HeaderTestChain *chain = [HeaderTestChain new];
    chain.lastBlock = [self blockAtIndex:2];
    manager.blockChain = (id)chain;
    for (int i = 1; i <= BTSettings.instance.maxPeerConnections; i++) {
        FeeTestPeer *peer = [[FeeTestPeer alloc] initWithAddress:i port:8333 timestamp:0 services:0];
        [peer connectPeer];
        [peer acceptFeeFilterMessage:@"e803000000000000".hexToData];
        [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
        [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
        peer.delegate = manager;
        if (i == 1) manager.downloadPeer = peer;
    }
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
    return manager;
}

- (void)startFeeSearch:(DiscoveryTestManager *)manager candidates:(NSArray<FeeTestPeer *> *)peers {
    manager.feeSeeds = peers;
    peers.firstObject.started = [self expectationWithDescription:@"first fee probe"];
    [manager tryNextFeePeer];
    [self waitForExpectationsWithTimeout:2 handler:nil];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
}

- (void)testFeeProbeKeepsPeerUntilRequestedTransactionsArriveOrExpire {
    DiscoveryTestManager *manager = [self feeManager];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    NSMutableSet *peers = [manager valueForKey:@"mutableConnectedPeers"];
    [peers removeObject:[manager feeStandby]];
    for (BTPeer *other in peers) if (other != manager.downloadPeer) [other setValue:@YES forKey:@"pendingBlockData"];

    // Use the real inv/getdata path without opening a socket.
    BTPeer *peer = [[BTPeer alloc] initWithAddress:98 port:8333 timestamp:0 services:NODE_NETWORK | NODE_WITNESS];
    [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [peer setValue:@1000 forKey:@"feeFilter"];
    [peer setValue:[NSMutableOrderedSet orderedSet] forKey:@"knownTxHashes"];
    [peer setValue:[NSMutableArray array] forKey:@"invBlockHashes"];
    [peer sendFilterLoadMessage:@"01".hexToData];
    [peers addObject:peer];
    XCTAssertEqual([manager feeStandby], peer);
    FeeTestPeer *probe = [[FeeTestPeer alloc] initWithAddress:99 port:8333 timestamp:0 services:0];
    [self startFeeSearch:manager candidates:@[probe]];
    NSData *message = @"010000000101000000000000000000000000000000000000000000000000000000000000000000000000ffffffff011027000000000000015100000000".hexToData;
    NSData *hash = [BTTx transactionWithMessage:message].txHash;
    NSMutableData *inv = [NSMutableData data];
    [inv appendVarInt:1];
    [inv appendUInt32:1];
    [inv appendData:hash];
    [peer acceptInvMessage:inv];
    XCTAssertFalse(peer.isIdleForReplacement);
    [probe acceptFeeFilterMessage:@"6400000000000000".hexToData];
    [probe acceptMainnetHeaders:[self wireHeaders:self.headers]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertTrue(probe.closed);
    XCTAssertTrue([manager.connectedPeers containsObject:peer]);
    XCTAssertEqual(peer.status, BTPeerStatusConnected);

    // Completing a different request must not release this one.
    NSData *other = [self blockAtIndex:1].blockHash;
    [peer sendGetDataMessageWithTxHashes:@[other] andBlockHashes:@[]];
    NSMutableData *missing = [NSMutableData data];
    [missing appendVarInt:1];
    [missing appendUInt32:0x40000001];
    [missing appendData:other];
    [peer acceptNotFoundMessage:missing];
    XCTAssertFalse(peer.isIdleForReplacement);
    [peer setValue:[NSMutableOrderedSet orderedSetWithObject:hash] forKey:@"currentTxHashes"];
    [peer acceptTxMessage:message];
    XCTAssertTrue(peer.isIdleForReplacement);
    [peer sendGetDataMessageWithTxHashes:@[hash] andBlockHashes:@[]];
    [peer acceptNotFoundMessage:inv];
    XCTAssertTrue(peer.isIdleForReplacement);
    [peer sendGetDataMessageWithTxHashes:@[hash] andBlockHashes:@[]];
    XCTAssertFalse(peer.isIdleForReplacement);
    [peer setValue:@0 forKey:@"relayTxDeadline"];
    XCTAssertTrue(peer.isIdleForReplacement);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testFeeSearchResumesAfterTransaction {
    [self checkFeeSearchAfterRelay:MSG_TX];
}

- (void)testFeeSearchResumesAfterNotFound {
    [self checkFeeSearchAfterRelay:MSG_NOTFOUND];
}

- (void)testFeeSearchResumesAfterRelayTimeout {
    [self checkFeeSearchAfterRelay:nil];
}

- (void)checkFeeSearchAfterRelay:(NSString *)response {
    if ([response isEqual:MSG_TX] && !BTAddressManager.instance.isReady) {
        XCTestExpectation *ready = [self expectationWithDescription:@"wallet addresses loaded"];
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [BTAddressManager.instance initAddress];
            [ready fulfill];
        });
        [self waitForExpectationsWithTimeout:5 handler:nil];
    }
    DiscoveryTestManager *manager = [self feeManager];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    manager.registered = [NSMutableArray array];
    FeeTestPeer *first = [[FeeTestPeer alloc] initWithAddress:101 port:8333 timestamp:0 services:0];
    FeeTestPeer *next = [[FeeTestPeer alloc] initWithAddress:102 port:8333 timestamp:0 services:0];
    [self startFeeSearch:manager candidates:@[first, next]];
    NSData *message = @"010000000101000000000000000000000000000000000000000000000000000000000000000000000000ffffffff011027000000000000015100000000".hexToData;
    NSData *hash = [BTTx transactionWithMessage:message].txHash;
    NSMutableSet *standbys = manager.connectedPeers.mutableCopy;
    [standbys removeObject:manager.downloadPeer];
    for (FeeTestPeer *peer in standbys) {
        [peer requestRelayTransaction:hash];
        if (!response) [peer setValue:@(NSDate.timeIntervalSinceReferenceDate + 0.5) forKey:@"relayTxDeadline"];
    }
    next.started = [self expectationWithDescription:@"continue the same candidate list"];
    [first acceptFeeFilterMessage:@"e803000000000000".hexToData];
    [manager peer:first disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertFalse(next.feeProbe);
    if ([response isEqual:MSG_TX]) {
        for (FeeTestPeer *peer in standbys) [peer acceptTxMessage:message];
    } else if ([response isEqual:MSG_NOTFOUND]) {
        NSMutableData *missing = [NSMutableData data];
        [missing appendVarInt:1];
        [missing appendUInt32:1];
        [missing appendData:hash];
        for (FeeTestPeer *peer in standbys) [peer acceptNotFoundMessage:missing];
    }
    [self waitForExpectationsWithTimeout:3 handler:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.registered.count, [response isEqual:MSG_TX] ? standbys.count : 0);
    XCTAssertTrue(next.feeProbe);
    XCTAssertEqual(manager.bloomLookups, 1u);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testInterruptedPeerKeepsItsCacheButYieldsToASpareUntilRestart {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.running = YES;
    manager.pendingLimits = [NSMutableArray array];
    manager.ordinarySeeds = @[];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    BTPeer *peer = [[BTPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:1];
    BTPeer *spare = [[BTPeer alloc] initWithAddress:2 port:8333 timestamp:0 services:1];
    [BTPeerProvider.instance addPeers:@[peer, spare]];
    [peer connectSucceed];
    peer.delegate = manager;
    [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
    [peer stream:[NSInputStream inputStreamWithData:[NSData data]] handleEvent:NSStreamEventEndEncountered];
    [manager peer:peer disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects([manager localPeersWithMaxPeerCount:1], (@[spare]));
    XCTAssertEqualObjects([manager feeProbeBatchFrom:@[peer]], (@[spare]));
    XCTAssertEqual(BTPeerProvider.instance.getAllPeers.count, 2u);
    [manager stop];
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertTrue([[manager localPeersWithMaxPeerCount:2] containsObject:peer]);
    manager.pendingLimits = nil;
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testInterruptedPeerRetriesWhileDNSIsStillPendingWithoutBackoff {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.running = YES;
    manager.localPeers = @[];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    BTPeer *peer = [[BTPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:1];
    [BTPeerProvider.instance addPeers:@[peer]];
    peer.delegate = manager;
    [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
    [peer stream:[NSInputStream inputStreamWithData:[NSData data]] handleEvent:NSStreamEventEndEncountered];
    [manager peer:peer disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertNil([manager valueForKey:@"reconnectRetry"]);
    XCTAssertEqualObjects([manager valueForKey:@"reconnectDelay"], @0);
    manager.pendingDNS = [NSMutableArray array];
    [manager start];
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.pendingDNS.count, 1u);
    FeeTestPeer *retry = [[FeeTestPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:1];
    retry.started = [self expectationWithDescription:@"local retry independent of DNS"];
    manager.localPeers = @[retry];
    [self waitForExpectationsWithTimeout:CONNECT_TIMEOUT + 3 handler:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual([manager.connectedPeers member:peer], retry);
    XCTAssertEqual(manager.pendingDNS.count, 1u);
    XCTAssertEqualObjects(BTPeerProvider.instance.getAllPeers, (@[peer]));
    manager.pendingDNS = nil;
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testNewDiscoveryExcludesRecentFailureAcrossRestartButAllowsAnotherPort {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.running = YES;
    manager.localPeers = @[];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    BTPeer *bad = [[BTPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:1];
    [BTPeerProvider.instance addPeers:@[bad]];
    bad.delegate = manager;
    [bad setValue:@(BTPeerStatusConnecting) forKey:@"status"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:bad];
    FeeTestPeer *duplicate = [[FeeTestPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:1];
    manager.feeSeeds = manager.ordinarySeeds = @[duplicate];
    [bad disconnectForFailure];
    [manager peer:bad disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.connectedPeers.count, 0u);
    XCTAssertEqual(BTPeerProvider.instance.getAllPeers.count, 0u);
    XCTAssertEqual([manager feeProbeBatchFrom:@[duplicate]].count, 0u);
    [manager stop];
    FeeTestPeer *other = [[FeeTestPeer alloc] initWithAddress:1 port:18333 timestamp:0 services:1];
    manager.ordinarySeeds = @[duplicate, other];
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual([manager.connectedPeers member:other], other);
    XCTAssertEqual(duplicate.status, BTPeerStatusDisconnected);
    XCTAssertEqual(BTPeerProvider.instance.getAllPeers.count, 1u);
    XCTAssertEqual([BTPeerProvider.instance.getAllPeers.firstObject peerPort], other.peerPort);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testFailedPeerCannotReturnInEitherPendingDNSReply {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    manager.localPeers = @[];
    manager.pendingDNS = [NSMutableArray array];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    BTPeer *bad = [[BTPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:1];
    bad.delegate = manager;
    [bad setValue:@(BTPeerStatusConnecting) forKey:@"status"];
    [BTPeerProvider.instance addPeers:@[bad]];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:bad];
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.pendingDNS.count, 1u);
    [bad disconnectForFailure];
    [manager peer:bad disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(BTPeerProvider.instance.getAllPeers.count, 0u);
    FeeTestPeer *duplicate = [[FeeTestPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:1];
    FeeTestPeer *first = [[FeeTestPeer alloc] initWithAddress:2 port:8333 timestamp:0 services:1];
    FeeTestPeer *second = [[FeeTestPeer alloc] initWithAddress:3 port:8333 timestamp:0 services:1];
    void (^bloom)(NSArray *) = manager.pendingDNS.firstObject;
    [queue addOperationWithBlock:^{ bloom(@[duplicate, first]); }];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects(BTPeerProvider.instance.getAllPeers, (@[first]));
    XCTAssertEqual(manager.pendingDNS.count, 2u);
    void (^ordinary)(NSArray *) = manager.pendingDNS.lastObject;
    manager.pendingDNS = nil;
    [queue addOperationWithBlock:^{ ordinary(@[duplicate, second]); }];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(duplicate.status, BTPeerStatusDisconnected);
    XCTAssertEqualObjects(manager.connectedPeers, ([NSSet setWithObjects:first, second, nil]));
    XCTAssertEqualObjects([NSSet setWithArray:BTPeerProvider.instance.getAllPeers], manager.connectedPeers);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testNonBloomPeerCannotImmediatelyReenterThroughDNSOrCache {
    DiscoveryTestManager *manager = [self feeManager];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    NSMutableSet *peers = [manager valueForKey:@"mutableConnectedPeers"];
    [peers removeAllObjects];
    manager.downloadPeer = nil;
    FeeTestPeer *rejected = [[FeeTestPeer alloc] initWithAddress:97 port:8333 timestamp:0 services:0];
    [peers addObject:rejected];
    [rejected connectWithVersion:70016 services:NODE_NETWORK | NODE_WITNESS];
    XCTAssertTrue(rejected.closed);
    FeeTestPeer *duplicate = [[FeeTestPeer alloc] initWithAddress:97 port:8333 timestamp:0 services:0];
    [BTPeerProvider.instance addPeers:@[duplicate]];
    manager.feeSeeds = manager.ordinarySeeds = @[duplicate];
    [manager peer:rejected disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.connectedPeers.count, 0u);
    XCTAssertNotNil([manager valueForKey:@"reconnectRetry"]);
    XCTAssertEqual(manager.bloomLookups, 1u);
    XCTAssertEqual(manager.ordinaryLookups, 1u);
    XCTAssertEqual([manager feeProbeBatchFrom:@[duplicate]].count, 0u);
    FeeTestPeer *other = [[FeeTestPeer alloc] initWithAddress:96 port:8333 timestamp:0 services:0];
    manager.ordinarySeeds = @[duplicate, other];
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects(manager.connectedPeers, [NSSet setWithObject:other]);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertNil([manager valueForKey:@"peerCooldown"]);
}

- (void)testBloomCooldownExpiresAndRefillsAlongsideALivePeer {
    DiscoveryTestManager *manager = [self feeManager];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    NSMutableSet *peers = [manager valueForKey:@"mutableConnectedPeers"];
    BTPeer *live = manager.downloadPeer;
    [peers intersectSet:[NSSet setWithObject:live]];
    FeeTestPeer *rejected = [[FeeTestPeer alloc] initWithAddress:97 port:8333 timestamp:0 services:0];
    [peers addObject:rejected];
    [rejected connectWithVersion:70016 services:NODE_NETWORK];
    FeeTestPeer *retry = [[FeeTestPeer alloc] initWithAddress:97 port:8333 timestamp:0 services:0];
    manager.feeSeeds = manager.ordinarySeeds = @[retry];
    retry.started = [self expectationWithDescription:@"retry after Bloom cooldown"];
    [manager peer:rejected disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects(manager.connectedPeers, [NSSet setWithObject:live]);
    XCTAssertNil([manager valueForKey:@"reconnectRetry"]);
    [self waitForExpectationsWithTimeout:CONNECT_TIMEOUT + 3 handler:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual([manager.connectedPeers member:retry], retry);
    XCTAssertEqual([manager.connectedPeers member:live], live);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testForegroundRefillsOnlyVacantSlotsAndKeepsLivePeers {
    DiscoveryTestManager *manager = [self feeManager];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    manager.pendingLimits = [NSMutableArray array];
    [manager feeSearchActivityChanged:[NSNotification notificationWithName:UIApplicationDidEnterBackgroundNotification object:nil]];
    [queue waitUntilAllOperationsAreFinished];
    NSMutableSet *peers = [manager valueForKey:@"mutableConnectedPeers"];
    for (BTPeer *p in manager.connectedPeers) {
        if (peers.count <= BTSettings.instance.maxBackgroundPeerConnections) break;
        if (p != manager.downloadPeer) [peers removeObject:p];
    }
    NSSet *live = manager.connectedPeers;
    NSMutableArray *available = [NSMutableArray array];
    for (uint32_t ip = 101; ip <= 104; ip++) {
        [available addObject:[[FeeTestPeer alloc] initWithAddress:ip port:8333 timestamp:0 services:0]];
    }
    manager.feeSeeds = available;
    manager.ordinarySeeds = @[];
    NSNotification *active = [NSNotification notificationWithName:UIApplicationDidBecomeActiveNotification object:nil];
    [manager feeSearchActivityChanged:active];
    [manager feeSearchActivityChanged:active];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.pendingLimits.count, 1u);
    void (^limit)(int) = manager.pendingLimits.firstObject;
    [manager.pendingLimits removeAllObjects];
    if (limit) limit(BTSettings.instance.maxPeerConnections);
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.connectedPeers.count, BTSettings.instance.maxPeerConnections);
    for (BTPeer *p in live) XCTAssertEqual([manager.connectedPeers member:p], p);
    XCTAssertTrue(manager.connected);
    [manager stop];
    [manager feeSearchActivityChanged:active];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.pendingLimits.count, 0u);
    XCTAssertFalse(manager.running);
}

- (void)testForegroundRefillRespectsBackgroundLimitAfterDNS {
    DiscoveryTestManager *manager = [self feeManager];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    NSSet *live = [NSSet setWithObjects:manager.downloadPeer, [manager feeStandby], nil];
    [[manager valueForKey:@"mutableConnectedPeers"] intersectSet:live];
    XCTAssertEqual(live.count, BTSettings.instance.maxBackgroundPeerConnections);
    FeeTestPeer *candidate = [[FeeTestPeer alloc] initWithAddress:101 port:8333 timestamp:0 services:0];
    manager.peerLimit = BTSettings.instance.maxPeerConnections;
    manager.feeSeeds = @[candidate];
    manager.ordinarySeeds = @[];
    manager.backgroundDuringLookup = YES;
    [manager feeSearchActivityChanged:[NSNotification notificationWithName:UIApplicationDidBecomeActiveNotification object:nil]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.bloomLookups, 1u);
    XCTAssertEqualObjects(manager.connectedPeers, live);
    XCTAssertEqual(candidate.status, BTPeerStatusDisconnected);
    XCTAssertNil([manager valueForKey:@"refillRetry"]);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testForegroundRetriesEmptyDiscoveryWithoutDroppingLivePeers {
    [self checkForegroundRefillWithFirstPeer:nil];
}

- (void)testForegroundContinuesAfterPartialDiscovery {
    [self checkForegroundRefillWithFirstPeer:[[FeeTestPeer alloc] initWithAddress:100 port:8333 timestamp:0 services:0]];
}

- (void)checkForegroundRefillWithFirstPeer:(FeeTestPeer *)first {
    DiscoveryTestManager *manager = [self feeManager];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    manager.peerLimit = BTSettings.instance.maxPeerConnections;
    manager.feeSeeds = first ? @[first] : @[];
    manager.ordinarySeeds = @[];
    if (first) [manager setValue:@20 forKey:@"refillDelay"]; // previous unsuccessful attempts
    NSMutableSet *peers = [manager valueForKey:@"mutableConnectedPeers"];
    NSSet *live = [NSSet setWithObjects:manager.downloadPeer, [manager feeStandby], nil];
    [peers intersectSet:live];
    [manager feeSearchActivityChanged:[NSNotification notificationWithName:UIApplicationDidBecomeActiveNotification object:nil]];
    [queue waitUntilAllOperationsAreFinished];
    if (first) {
        [first acceptFeeFilterMessage:@"e803000000000000".hexToData];
        [first acceptMainnetHeaders:[self wireHeaders:self.headers]];
        [queue waitUntilAllOperationsAreFinished];
        XCTAssertEqual(first.status, BTPeerStatusConnected);
        XCTAssertEqual(manager.connectedPeers.count, live.count + 1);
    }
    XCTAssertTrue(manager.connected);
    XCTAssertEqual(manager.bloomLookups, 1u);
    XCTAssertEqual(manager.ordinaryLookups, 1u);
    for (BTPeer *peer in live) XCTAssertEqual([manager.connectedPeers member:peer], peer);
    if (first) XCTAssertEqual([manager.connectedPeers member:first], first);
    [self checkDelayedRefill:manager];
}

- (void)testFirstHandshakeResumesPartialForegroundDiscovery {
    DiscoveryTestManager *manager = [self feeManager];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
    manager.downloadPeer = nil;
    manager.peerLimit = BTSettings.instance.maxPeerConnections;
    manager.ordinarySeeds = @[];
    NSMutableArray *initial = [NSMutableArray array];
    for (uint32_t ip = 111; ip <= 113; ip++) {
        [initial addObject:[[FeeTestPeer alloc] initWithAddress:ip port:8333 timestamp:0 services:0]];
    }
    manager.feeSeeds = initial;
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertFalse(manager.connected);
    XCTAssertNil([manager valueForKey:@"refillRetry"]);
    for (FeeTestPeer *peer in initial) {
        [peer acceptFeeFilterMessage:@"e803000000000000".hexToData];
        [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
        [queue waitUntilAllOperationsAreFinished];
        XCTAssertNotNil([manager valueForKey:@"refillRetry"]);
    }
    XCTAssertEqual(manager.connectedPeers.count, initial.count);
    [self checkDelayedRefill:manager];
}

- (void)testFailureLimitSchedulesRefillWithLivePeers {
    DiscoveryTestManager *manager = [self feeManager];
    manager.peerLimit = BTSettings.instance.maxPeerConnections;
    manager.ordinarySeeds = @[];
    BTPeer *failed = [manager feeStandby];
    [manager setValue:@(MAX_CONNECT_FAILURE_COUNT - 1) forKey:@"connectFailure"];
    [failed disconnectPeer];
    [manager peer:failed disconnectedWithError:[NSError errorWithDomain:NSPOSIXErrorDomain code:1 userInfo:nil]];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects([manager valueForKey:@"connectFailure"], @(MAX_CONNECT_FAILURE_COUNT));
    XCTAssertEqual(manager.bloomLookups, 0u);
    XCTAssertEqual(manager.connectedPeers.count, manager.peerLimit - 1);
    [self checkDelayedRefill:manager];
}

- (void)checkDelayedRefill:(DiscoveryTestManager *)manager {
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    NSSet *live = manager.connectedPeers;
    NSUInteger lookups = manager.bloomLookups;
    XCTAssertTrue(manager.connected);
    XCTAssertNil([manager valueForKey:@"reconnectRetry"]);
    XCTAssertNotNil([manager valueForKey:@"refillRetry"]);
    XCTAssertEqualObjects([manager valueForKey:@"refillDelay"], @(CONNECT_TIMEOUT));
    NSMutableArray *available = [NSMutableArray array];
    for (uint32_t ip = 101; ip <= 104; ip++) {
        [available addObject:[[FeeTestPeer alloc] initWithAddress:ip port:8333 timestamp:0 services:0]];
    }
    [available.firstObject setStarted:[self expectationWithDescription:@"refill vacant slots"]];
    manager.feeSeeds = available;
    [self waitForExpectationsWithTimeout:CONNECT_TIMEOUT + 3 handler:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.bloomLookups, lookups + 1);
    XCTAssertEqual(manager.connectedPeers.count, manager.peerLimit);
    for (BTPeer *peer in live) XCTAssertEqual([manager.connectedPeers member:peer], peer);
    XCTAssertNil([manager valueForKey:@"refillRetry"]);
    XCTAssertEqualObjects([manager valueForKey:@"refillDelay"], @0);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testForegroundRefillYieldsToBackgroundAndLastPeerDisconnect {
    DiscoveryTestManager *manager = [self feeManager];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    manager.feeSeeds = manager.ordinarySeeds = @[];
    BTPeer *live = manager.downloadPeer;
    [[manager valueForKey:@"mutableConnectedPeers"] intersectSet:[NSSet setWithObject:live]];
    NSNotification *active = [NSNotification notificationWithName:UIApplicationDidBecomeActiveNotification object:nil];
    [manager feeSearchActivityChanged:active];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertNotNil([manager valueForKey:@"refillRetry"]);
    [manager feeSearchActivityChanged:[NSNotification notificationWithName:UIApplicationDidEnterBackgroundNotification object:nil]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertNil([manager valueForKey:@"refillRetry"]);
    [manager feeSearchActivityChanged:active];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertNotNil([manager valueForKey:@"refillRetry"]);
    [live disconnectPeer];
    [manager peer:live disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertNil([manager valueForKey:@"refillRetry"]);
    XCTAssertNotNil([manager valueForKey:@"reconnectRetry"]);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testFeeProbeDoesNotReplaceALivePeerUntilTipAndFeeAreVerified {
    DiscoveryTestManager *manager = [self feeManager];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    NSSet *original = manager.connectedPeers;
    FeeTestPeer *high = [[FeeTestPeer alloc] initWithAddress:101 port:8333 timestamp:0 services:0];
    FeeTestPeer *low = [[FeeTestPeer alloc] initWithAddress:102 port:8333 timestamp:0 services:0];
    FeeTestPeer *next = [[FeeTestPeer alloc] initWithAddress:103 port:8333 timestamp:0 services:0];
    [self startFeeSearch:manager candidates:@[high, low, next]];
    [manager tryNextFeePeer];
    XCTAssertTrue(high.feeProbe);
    XCTAssertFalse(low.feeProbe);
    XCTAssertEqual(high.requests, 0u);
    XCTAssertNotNil(high.probeFilter);
    BTBloomFilter *filter = [BTBloomFilter filterWithMessage:high.probeFilter];
    XCTAssertFalse([filter containsData:[self blockAtIndex:2].blockHash]);
    XCTAssertEqual(filter.flags, BLOOM_UPDATE_NONE);
    [high acceptFeeFilterMessage:@"e803000000000000".hexToData];
    XCTAssertTrue(high.closed);
    XCTAssertEqual(high.messages.count, 0u);
    [manager peer:high disconnectedWithError:[NSError errorWithDomain:@"test" code:1 userInfo:nil]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects([manager valueForKey:@"connectFailure"], @0);
    [low acceptFeeFilterMessage:@"2c01000000000000".hexToData]; // 0.3 sat/vB qualifies
    XCTAssertEqual(low.requests, 1u);
    XCTAssertEqual(low.messages.count, 0u);
    XCTAssertEqualObjects(original, manager.connectedPeers);
    [low acceptMainnetHeaders:[self wireHeaders:self.headers]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertFalse(low.feeProbe);
    XCTAssertEqualObjects(low.messages, (@[@"01".hexToData, @"mempool"]));
    XCTAssertEqual(manager.connectedPeers.count, original.count);
    XCTAssertTrue([manager.connectedPeers containsObject:low]);
    XCTAssertTrue([manager.connectedPeers containsObject:manager.downloadPeer]);
    XCTAssertNil([manager feeStandby]);
    XCTAssertFalse(next.feeProbe);
    [low acceptFeeFilterMessage:@"e803000000000000".hexToData];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertTrue(next.feeProbe);
    XCTAssertEqual(manager.bloomLookups, 1u);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertTrue(next.closed);
    XCTAssertNil([manager valueForKey:@"feeSearch"]);
}

- (void)testFeeProbeRejectsStaleTipAndBusyStandbysWithoutRepeatingTheSearch {
    DiscoveryTestManager *manager = [self feeManager];
    NSSet *original = manager.connectedPeers;
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    FeeTestPeer *stale = [[FeeTestPeer alloc] initWithAddress:103 port:8333 timestamp:0 services:0];
    FeeTestPeer *busy = [[FeeTestPeer alloc] initWithAddress:104 port:8333 timestamp:0 services:0];
    [self startFeeSearch:manager candidates:@[stale, busy]];
    [stale acceptFeeFilterMessage:@"6400000000000000".hexToData];
    [stale setValue:@977761 forKey:@"advertisedHeight"];
    [stale acceptMainnetHeaders:[self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(0, 2)]]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertTrue(stale.closed);
    XCTAssertEqual(stale.messages.count, 0u);
    [manager peer:stale disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertTrue(busy.feeProbe);
    [busy acceptFeeFilterMessage:@"6400000000000000".hexToData];
    for (BTPeer *p in original) [p setValue:@YES forKey:@"pendingBlockData"];
    [busy acceptMainnetHeaders:[self wireHeaders:self.headers]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertTrue(busy.closed);
    XCTAssertEqual(busy.messages.count, 0u);
    XCTAssertEqualObjects(manager.connectedPeers, original);
    for (BTPeer *p in original) [p setValue:@NO forKey:@"pendingBlockData"];
    NSObject *search = [manager valueForKey:@"feeSearch"];
    [manager peer:busy disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    [manager tryNextFeePeer];
    XCTAssertNil([manager valueForKey:@"feeProbe"]);
    XCTAssertEqual([manager valueForKey:@"feeSearch"], search);
    XCTAssertEqual(manager.bloomLookups, 1u);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testDiscoveryPrefersCachedThenBloomThenOrdinarySeedsWithoutClearingPeers {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    BTPeer *cached = [[FeeTestPeer alloc] initWithAddress:31 port:8333 timestamp:0 services:0];
    BTPeer *bloom = [[FeeTestPeer alloc] initWithAddress:32 port:8333 timestamp:0 services:0];
    BTPeer *ordinary = [[FeeTestPeer alloc] initWithAddress:33 port:8333 timestamp:0 services:0];
    [BTPeerProvider.instance addPeers:@[cached]];
    manager.feeSeeds = @[cached, bloom];
    manager.ordinarySeeds = @[ordinary];
    XCTAssertEqualObjects([manager localPeersWithMaxPeerCount:2], (@[cached]));
    manager.localPeers = @[cached]; // Use in-memory sockets for the cached address.
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects(manager.connectedPeers, ([NSSet setWithObjects:cached, bloom, nil]));
    XCTAssertEqual(manager.ordinaryLookups, 0u);
    manager.peerLimit = 3;
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.connectedPeers.count, 3u);
    XCTAssertEqual([manager.connectedPeers member:ordinary], ordinary);
    XCTAssertEqual(manager.ordinaryLookups, 1u);
    manager.feeSeeds = manager.ordinarySeeds = @[];
    manager.peerLimit = 4;
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.connectedPeers.count, 3u);
    XCTAssertEqual([BTPeerProvider.instance getPeersWithLimit:4].count, 3u);
    [manager stop];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
}

- (void)testCachedPeerConnectsBeforeDNSAndLateResultsCannotCrossRestart {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    FeeTestPeer *cached = [[FeeTestPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:0];
    FeeTestPeer *stale = [[FeeTestPeer alloc] initWithAddress:2 port:8333 timestamp:0 services:0];
    FeeTestPeer *fresh = [[FeeTestPeer alloc] initWithAddress:3 port:8333 timestamp:0 services:0];
    manager.localPeers = @[cached];
    manager.pendingDNS = [NSMutableArray array];
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(cached.status, BTPeerStatusConnecting);
    XCTAssertEqual(manager.pendingDNS.count, 1u);
    [manager stop];
    manager.localPeers = @[];
    [manager start];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.pendingDNS.count, 2u);
    void (^oldLookup)(NSArray *) = manager.pendingDNS.firstObject;
    void (^newLookup)(NSArray *) = manager.pendingDNS.lastObject;
    manager.pendingDNS = nil;
    [queue addOperationWithBlock:^{ oldLookup(@[stale]); newLookup(@[fresh]); }];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(stale.status, BTPeerStatusDisconnected);
    XCTAssertEqualObjects(manager.connectedPeers, [NSSet setWithObject:fresh]);
    XCTAssertEqualObjects(BTPeerProvider.instance.getAllPeers, (@[fresh]));
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testFeeProbeBatchSkipsConnectedAbandonedAndDuplicateAddresses {
    DiscoveryTestManager *manager = [self feeManager];
    [[manager valueForKey:@"abandonPeers"] addObject:@200];
    NSMutableArray *choices = [NSMutableArray array];
    for (NSNumber *ip in @[@1, @200, @201, @201, @202, @203, @204, @205, @206, @207]) {
        [choices addObject:[[FeeTestPeer alloc] initWithAddress:ip.unsignedIntValue port:18333 timestamp:0 services:0]];
    }
    XCTAssertEqualObjects([[manager feeProbeBatchFrom:choices] valueForKey:@"peerAddress"],
            (@[@201, @202, @203, @204, @205, @206]));
    [BTPeerProvider.instance addPeers:@[choices[0], choices[2], choices.lastObject]];
    NSArray *fallback = [manager feeProbeBatchFrom:@[choices[4], choices[2]]];
    XCTAssertEqualObjects([fallback valueForKey:@"peerAddress"], (@[@202, @201, @207]));
    [manager stop];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
}

- (void)testFeeProbeRequiresAFullSetOfExplicitlyHighFiltersAndRechecksBeforeSwapping {
    DiscoveryTestManager *manager = [self feeManager];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    BTPeer *peer = manager.downloadPeer;
    NSMutableSet *peers = [manager valueForKey:@"mutableConnectedPeers"];
    [peers removeObject:peer];
    XCTAssertNil([manager feeStandby]);
    [peers addObject:peer];
    [peer setValue:@(BTPeerStatusConnecting) forKey:@"status"];
    XCTAssertNil([manager feeStandby]);
    [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [peer setValue:@(-1) forKey:@"feeFilter"];
    [manager tryNextFeePeer];
    XCTAssertNil([manager valueForKey:@"feeSearch"]);
    [peer acceptFeeFilterMessage:@"e703000000000000".hexToData];
    XCTAssertNil([manager feeStandby]);
    FeeTestPeer *candidate = [[FeeTestPeer alloc] initWithAddress:105 port:8333 timestamp:0 services:0];
    manager.feeSeeds = @[candidate];
    candidate.started = [self expectationWithDescription:@"last filter became high"];
    [peer acceptFeeFilterMessage:@"e803000000000000".hexToData];
    [self waitForExpectationsWithTimeout:2 handler:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertTrue(candidate.feeProbe);
    [peer acceptFeeFilterMessage:@"6400000000000000".hexToData];
    [candidate acceptFeeFilterMessage:@"6400000000000000".hexToData];
    [candidate acceptMainnetHeaders:[self wireHeaders:self.headers]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertTrue(candidate.closed);
    XCTAssertEqual(candidate.messages.count, 0u);
    XCTAssertFalse([manager.connectedPeers containsObject:candidate]);
    [manager stop];
    [manager peer:candidate disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertNil([manager valueForKey:@"feeSearch"]);
    XCTAssertEqualObjects([manager valueForKey:@"connectFailure"], @0);
}

- (void)testFeeProbeDefersToSyncCustomPeersAndBackground {
    DiscoveryTestManager *manager = [self feeManager];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    manager.synchronizing = YES;
    [manager tryNextFeePeer];
    manager.synchronizing = NO;
    manager.customPeerDnsOrIp = @"localhost";
    [manager tryNextFeePeer];
    manager.customPeerDnsOrIp = nil;
    [manager.downloadPeer setValue:@YES forKey:@"checkingMainnetHeaders"];
    [manager tryNextFeePeer];
    [manager.downloadPeer setValue:@NO forKey:@"checkingMainnetHeaders"];
    XCTAssertNil([manager valueForKey:@"feeSearch"]);
    FeeTestPeer *first = [[FeeTestPeer alloc] initWithAddress:106 port:8333 timestamp:0 services:0];
    FeeTestPeer *second = [[FeeTestPeer alloc] initWithAddress:107 port:8333 timestamp:0 services:0];
    [self startFeeSearch:manager candidates:@[first, second]];
    [manager feeSearchActivityChanged:[NSNotification notificationWithName:UIApplicationDidEnterBackgroundNotification object:nil]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertTrue(first.closed);
    [manager peer:first disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertFalse(second.feeProbe);
    [manager feeSearchActivityChanged:[NSNotification notificationWithName:UIApplicationDidBecomeActiveNotification object:nil]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertTrue(second.feeProbe);
    XCTAssertEqual(manager.bloomLookups, 1u);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
    [manager stop];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testPeerCannotStartAProofWithoutAnSPVCheckpoint {
    [BTBlockChain.instance setValue:nil forKey:@"spvCheckpoint"];
    HeaderTestPeer *peer = [self startPeerAtHeight:fixtureHeight + 1];
    XCTAssertTrue(peer.closed);
    XCTAssertEqual(peer.requests, 0u);
    XCTAssertNil(peer.verifiedTipHash);
}

- (void)testStopBeforeManagerStartupPreventsRestoredTipFallback {
    HeaderTestManager *manager = [HeaderTestManager new];
    BTBlock *tip = [self blockAtIndex:1];
    [manager setValue:tip forKey:@"restoringTip"];
    XCTAssertFalse(manager.running);
    [manager stop];
    // A failed peer can still deliver its callback after the wallet has stopped.
    RestoreHeaderTestPeer *fallback = [RestoreHeaderTestPeer new];
    __block NSNumber *result = nil;
    [manager verifyRestoredTip:tip checkpoint:[self blockAtIndex:0]
                    candidates:@[fallback].objectEnumerator tryDNS:NO
                    completion:^(BOOL ok) { result = @(ok); }];
    XCTAssertEqualObjects(result, @NO);
    XCTAssertNil(fallback.locators);
}

- (BTBlock *)tipTwoBlocksBeforeCheckpoint {
    NSData *header = @"006004202977e20194afe0154b3fe0dcacc1a83b384922fde93901000000000000000000792e3f33b3eb2148b0d81dbfe3e0f4470caa9486a383e7392f801976582b30efd410096b7316021739bb7daf".hexToData;
    BTBlock *tip = [BTBlock blockWithMessage:header];
    tip.blockNo = fixtureHeight - 2;
    return tip;
}

- (NSData *)checkpointParentHeader {
    return @"00a0222b68b380b8c9473836856bf560d6d333ef6d6c7246bc4301000000000000000000c6fb5e4d9aa5508e827ec48469e34d6399f9e595cc08656e25613bb3f8f604d72f12096b73160217ef39e48c".hexToData;
}

- (void)testStoppedRestoreCannotSendAnotherHeaderPage {
    for (NSNumber *stop in @[@NO, @YES]) {
        HeaderTestManager *manager = [HeaderTestManager new];
        BTBlock *tip = self.tipTwoBlocksBeforeCheckpoint;
        [manager setValue:tip forKey:@"restoringTip"];
        RestoreHeaderTestPeer *peer = [RestoreHeaderTestPeer new];
        peer.memoryStream = [NSOutputStream outputStreamToMemory];
        __block NSNumber *result = nil;
        [manager verifyRestoredTip:tip checkpoint:[self blockAtIndex:0]
                        candidates:@[peer].objectEnumerator tryDNS:NO
                        completion:^(BOOL ok) { result = @(ok); }];
        [self drainPeerLoop];
        NSUInteger before = [[peer.memoryStream propertyForKey:NSStreamDataWrittenToMemoryStreamKey] length];
        XCTAssertGreaterThan(before, 0u);
        if (stop.boolValue) {
            // This write was enqueued before the stop and has not reached the stream yet.
            [peer sendHeadersRequest:peer.locators stop:peer.stopHash];
            [manager stop];
        }
        [peer acceptMessage:[self wireHeaders:@[self.checkpointParentHeader]] type:MSG_HEADERS];
        [self drainPeerLoop];
        [self drainPeerLoop];
        NSUInteger after = [[peer.memoryStream propertyForKey:NSStreamDataWrittenToMemoryStreamKey] length];
        if (stop.boolValue) {
            XCTAssertEqual(after, before);
            XCTAssertEqualObjects(result, @NO);
        } else {
            XCTAssertGreaterThan(after, before);
            XCTAssertNil(result);
        }
        [peer disconnectPeer];
        [peer.memoryStream close];
    }
}

- (void)testRestoredTipBeforeCheckpointNeedsTheWholeProof {
    BTBlock *tip = self.tipTwoBlocksBeforeCheckpoint;
    NSData *parent = self.checkpointParentHeader;
    for (NSNumber *valid in @[@NO, @YES]) {
        RestoreHeaderTestPeer *peer = [RestoreHeaderTestPeer new];
        __block NSNumber *result = nil;
        [peer verifyRestoredTip:tip completion:^(BOOL ok) { result = @(ok); }];
        XCTAssertEqualObjects(peer.locators, @[tip.blockHash]);
        XCTAssertEqualObjects(peer.stopHash, [self blockAtIndex:0].blockHash);
        [peer acceptMessage:[self wireHeaders:@[parent]] type:MSG_HEADERS];
        [self drainPeerLoop];
        XCTAssertNil(result);
        NSMutableData *end = [self.headers.firstObject mutableCopy];
        if (!valid.boolValue) ((uint8_t *)end.mutableBytes)[79] ^= 1;
        [peer acceptMessage:[self wireHeaders:@[end]] type:MSG_HEADERS];
        [self drainPeerLoop];
        XCTAssertEqualObjects(result, valid);
        XCTAssertEqual(peer.status, BTPeerStatusDisconnected);
    }
}

- (void)testRestoredTipAfterCheckpointRequiresItsExactHeightAndHash {
    for (NSNumber *valid in @[@NO, @YES]) {
        RestoreHeaderTestPeer *peer = [RestoreHeaderTestPeer new];
        BTBlock *tip = [self blockAtIndex:1];
        if (!valid.boolValue) tip.blockNo++;
        __block NSNumber *result = nil;
        [peer verifyRestoredTip:tip completion:^(BOOL ok) { result = @(ok); }];
        XCTAssertNil(result);
        [peer acceptMessage:[self wireHeaders:self.headers] type:MSG_HEADERS];
        [self drainPeerLoop];
        XCTAssertEqualObjects(result, valid);
        XCTAssertEqual(peer.status, BTPeerStatusDisconnected);
    }
}

- (NSArray<HeaderTestPeer *> *)peersVerifyingCount:(uint32_t)count connections:(NSUInteger)connections {
    BTBlock *seed = syncHeader(0, nil, 0);
    seed.blockNo = fixtureHeight - (count / BLOCK_DIFFICULTY_INTERVAL) * BLOCK_DIFFICULTY_INTERVAL;
    [BTBlockChain.instance setValue:seed forKey:@"spvCheckpoint"];
    NSMutableArray<HeaderTestPeer *> *peers = [NSMutableArray array];
    for (NSUInteger i = 0; i < connections; i++) {
        [peers addObject:[self startPeerAtHeight:seed.blockNo + count - 1]];
    }
    dispatch_group_t verification = dispatch_group_create();
    for (NSUInteger p = 0; p < connections; p++) {
        HeaderTestPeer *peer = peers[p];
        dispatch_group_async(verification, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            NSData *parent = nil;
            for (uint32_t i = 0; i < count; i++) @autoreleasepool {
                SyntheticSyncHeader *header = syncHeader(i, parent, 0);
                if (![peer appendMainnetHeader:header] || !header.checked) {
                    XCTFail(@"Peer %lu did not verify header %u", (unsigned long)p, i);
                    return;
                }
                parent = header.blockHash;
            }
        });
    }
    if (dispatch_group_wait(verification, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC))) {
        XCTFail(@"Timed out verifying concurrent headers");
        return @[];
    }
    // Deduplicating only at publication would still leave six copies at peak.
    NSArray<NSData *> *common = [peers.firstObject valueForKeyPath:@"buildingHeaders.complete"];
    XCTAssertEqual(common.count, count / BLOCK_DIFFICULTY_INTERVAL);
    for (HeaderTestPeer *peer in peers) {
        XCTAssertNil(peer.verifiedHeaders);
        NSArray<NSData *> *complete = [peer valueForKeyPath:@"buildingHeaders.complete"];
        XCTAssertEqual(complete.count, common.count);
        for (NSUInteger i = 0; i < common.count; i++) XCTAssertEqual(complete[i], common[i]);
    }
    for (HeaderTestPeer *peer in peers) {
        [peer acceptMainnetHeaders:[self wireHeaders:@[]]];
        XCTAssertEqual(peer.versionLastBlock, seed.blockNo + count - 1);
        XCTAssertFalse(peer.closed);
        XCTAssertNil([peer valueForKey:@"buildingHeaders"]);
    }
    return peers;
}

- (void)testConcurrentProofsShareOnlyCompletePeriodsAndResumeByHeight {
    uint32_t interval = BLOCK_DIFFICULTY_INTERVAL;
    NSArray<HeaderTestPeer *> *peers = [self peersVerifyingCount:2 * interval + 2 connections:6];
    HeaderTestPeer *first = peers.firstObject;
    XCTAssertEqual(first.verifiedHeaders.count, 3u);
    NSHashTable *tails = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    for (HeaderTestPeer *peer in peers) {
        XCTAssertEqual(peer.verifiedHeaders[0], first.verifiedHeaders[0]);
        XCTAssertEqual(peer.verifiedHeaders[1], first.verifiedHeaders[1]);
        XCTAssertEqualObjects(peer.verifiedHeaders.lastObject, first.verifiedHeaders.lastObject);
        [tails addObject:peer.verifiedHeaders.lastObject];
        XCTAssertEqual([peer compareChainWork:first], NSOrderedSame);
        XCTAssertNil([peer verifiedWorkAtHeight:peer.versionLastBlock + 1]);
    }
    XCTAssertEqual(tails.count, peers.count);

    // Rebuild the preceding period and the short tail from the existing 100-byte record.
    NSMutableArray *blocks = [NSMutableArray array];
    BTBlock *tip = nil;
    for (uint32_t i = 0; i < 2 * interval + 2; i++) {
        tip = syncHeader(i, tip.blockHash, 0);
        tip.blockNo = BTBlockChain.instance.spvCheckpoint.blockNo + i;
        if (i >= interval) [blocks addObject:tip];
    }
    ResumeBlockProvider *db = [ResumeBlockProvider new];
    db.blocks = blocks.reverseObjectEnumerator.allObjects;
    NSData *record = [first resumeRecordForBlock:tip];
    XCTAssertEqual(record.length, 100u);
    NSArray *restored = [BTPeer restoreHeaders:record provider:db];
    XCTAssertEqualObjects(restored, [first.verifiedHeaders subarrayWithRange:NSMakeRange(1, 2)]);
    XCTAssertEqual(restored.firstObject, first.verifiedHeaders[1]);
}

- (void)testCachedPeriodBoundaryAndForkReuseOnlyTheCommonPrefix {
    uint32_t boundary = 2 * BLOCK_DIFFICULTY_INTERVAL;
    HeaderTestPeer *original = [self peersVerifyingCount:boundary + 2 connections:1].firstObject;
    uint32_t height = original.versionLastBlock;
    HeaderTestPeer *next = [self startPeerAtHeight:height];
    NSData *parent = next.locators[1]; // End of the second complete period.
    BTBlock *transition = syncHeader(boundary, parent, 0);
    XCTAssertTrue([next appendMainnetHeader:transition]);
    XCTAssertTrue([next appendMainnetHeader:syncHeader(boundary + 1, transition.blockHash, 0)]);
    [next acceptMainnetHeaders:[self wireHeaders:@[]]];
    XCTAssertEqual(next.verifiedHeaders[1], original.verifiedHeaders[1]);
    XCTAssertEqualObjects(next.verifiedTipHash, original.verifiedTipHash);
    XCTAssertEqualObjects([next verifiedWorkAtHeight:height], [original verifiedWorkAtHeight:height]);

    HeaderTestPeer *bad = [self startPeerAtHeight:height];
    BTBlock *invalid = syncHeader(boundary, parent, 0);
    [invalid setValue:@(invalid.blockBits + 1) forKey:@"blockBits"];
    XCTAssertFalse([bad appendMainnetHeader:invalid]);
    XCTAssertTrue(bad.closed);

    __weak NSData *discardedPeriod;
    @autoreleasepool {
        HeaderTestPeer *fork = [self startPeerAtHeight:height];
        // Fork one block before the retarget, inside a previously sealed period.
        NSData *previous = fork.locators[2];
        for (uint32_t i = boundary - 1; i <= boundary + 1; i++) {
            BTBlock *block = syncHeader(i, previous, 1);
            XCTAssertTrue([fork appendMainnetHeader:block]);
            previous = block.blockHash;
        }
        [fork acceptMainnetHeaders:[self wireHeaders:@[]]];
        XCTAssertEqual(fork.verifiedHeaders[0], original.verifiedHeaders[0]);
        XCTAssertNotEqual(fork.verifiedHeaders[1], original.verifiedHeaders[1]);
        XCTAssertTrue([original matchesVerifiedHash:parent atHeight:height - 2]);
        XCTAssertFalse([fork matchesVerifiedHash:parent atHeight:height - 2]);
        XCTAssertEqual([fork compareChainWork:original], NSOrderedSame);
        discardedPeriod = fork.verifiedHeaders[1];
    }
    XCTAssertNil(discardedPeriod);
}

- (void)testProofEndingAtPeriodBoundaryHasNoEmptyTail {
    HeaderTestPeer *first = [self peersVerifyingCount:BLOCK_DIFFICULTY_INTERVAL connections:1].firstObject;
    XCTAssertEqual(first.verifiedHeaders.count, 1u);
    XCTAssertTrue([first matchesVerifiedHash:first.verifiedTipHash atHeight:first.versionLastBlock]);
    HeaderTestPeer *replay = [self startPeerAtHeight:first.versionLastBlock];
    BTBlock *last = syncHeader(BLOCK_DIFFICULTY_INTERVAL - 1, replay.locators.firstObject, 0);
    XCTAssertTrue([replay appendMainnetHeader:last]);
    [replay acceptMainnetHeaders:[self wireHeaders:@[]]];
    XCTAssertEqual(replay.verifiedHeaders.firstObject, first.verifiedHeaders.firstObject);
    XCTAssertEqual([replay compareChainWork:first], NSOrderedSame);
}

- (void)testRestoreAndLiveSyncRejectAWeakerConflictingBranch {
    HeaderTestPeer *best = [self startPeerAtHeight:977762];
    [best acceptMainnetHeaders:[self wireHeaders:self.headers]];
    HeaderTestPeer *shorter = [self startPeerAtHeight:977761];
    [shorter acceptMainnetHeaders:[self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(0, 2)]]];
    XCTAssertEqual([best compareChainWork:shorter], NSOrderedDescending);

    // Only the lagging peer remains connected. Its matching prefix must still be usable.
    HeaderTestChain *chain = [HeaderTestChain new];
    chain.lastBlock = [self blockAtIndex:0];
    HeaderTestManager *manager = [HeaderTestManager new];
    manager.running = YES;
    manager.blockChain = (id)chain;
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:shorter];
    XCTAssertTrue([manager prepareLocalChainForPeer:shorter]);
    XCTAssertTrue([manager verifyRelayedBlocks:@[[self blockAtIndex:1]] fromPeer:shorter]);

    // Model two already verified branches. Only the shorter peer agrees with the restored tip.
    NSMutableData *records = [shorter.verifiedHeaders.firstObject mutableCopy];
    NSRange tip = [records rangeOfData:shorter.verifiedTipHash options:NSDataSearchBackwards range:NSMakeRange(0, records.length)];
    [records resetBytesInRange:tip];
    RestoreHeaderTestPeer *peer = [RestoreHeaderTestPeer new];
    __block NSNumber *result = nil;
    BTBlock *fork = [self alternateTipAfter:chain.lastBlock];
    shorter.verifiedHeaders = @[[records copy]];
    XCTAssertTrue([shorter matchesVerifiedHash:fork.blockHash atHeight:fork.blockNo]);
    XCTAssertFalse([manager prepareLocalChainForPeer:shorter]);
    XCTAssertFalse([manager verifyRelayedBlocks:@[fork] fromPeer:shorter]);
    XCTAssertNil(manager.blocksRemainingForSend);

    [peer verifyRestoredTip:fork completion:^(BOOL ok) { result = @(ok); }];
    peer.verifiedHeaders = @[[records copy]];
    [peer finishHandshake];
    XCTAssertEqualObjects(result, @NO);
}

- (void)testHistoricalForkRequiresCompleteCheckpointProofBeforeReplay {
    [self checkHistoricalReplayWithStaleTip:YES];
}

- (void)testHistoricalExtensionRequiresCompleteCheckpointProofBeforeReplay {
    [self checkHistoricalReplayWithStaleTip:NO];
}

- (NSArray<NSData *> *)historicalHeadersToCheckpoint {
    // Real headers immediately preceding our checkpoint at 977760.
    NSData *first = @"006004202977e20194afe0154b3fe0dcacc1a83b384922fde93901000000000000000000792e3f33b3eb2148b0d81dbfe3e0f4470caa9486a383e7392f801976582b30efd410096b7316021739bb7daf".hexToData;
    NSData *second = @"00a0222b68b380b8c9473836856bf560d6d333ef6d6c7246bc4301000000000000000000c6fb5e4d9aa5508e827ec48469e34d6399f9e595cc08656e25613bb3f8f604d72f12096b73160217ef39e48c".hexToData;
    return @[first, second, self.headers.firstObject];
}

- (BTBlock *)historicalBaseBefore:(BTBlock *)replacement {
    return [[BTBlock alloc] initWithBlockNo:977757 blockHash:replacement.blockPrev blockRoot:nil
            blockVer:0 blockBits:replacement.blockBits blockNonce:0 blockTime:replacement.blockTime - 600
            blockPrev:nil isMain:YES];
}

- (void)checkHistoricalReplayWithStaleTip:(BOOL)onFork {
    NSArray *history = self.historicalHeadersToCheckpoint;
    NSData *first = history[0], *second = history[1];
    BTBlock *replacement = [BTBlock blockWithMessage:first], *successor = [BTBlock blockWithMessage:second];
    BTBlock *base = [self historicalBaseBefore:replacement];
    NSMutableData *wrongEnd = [self.headers.firstObject mutableCopy];
    ((uint8_t *)wrongEnd.mutableBytes)[79] ^= 1;
    for (NSData *end in @[wrongEnd, self.headers.firstObject]) {
        HeaderTestPeer *peer = [self startPeerAtHeight:977762];
        [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
        [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
        HeaderBatchChain *chain = [HeaderBatchChain new];
        BTBlock *tip = onFork ? [self alternateTipAfter:base] : base;
        chain.stored = [@{base.blockHash:base} mutableCopy];
        chain.stored[tip.blockHash] = tip;
        [chain setValue:tip forKey:@"lastBlock"];
        HeaderTestManager *manager = [HeaderTestManager new];
        manager.blockChain = chain;
        manager.downloadPeer = peer;
        [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
        NSArray *batch = @[replacement, successor];
        XCTAssertTrue([manager prepareLocalChainForPeer:peer]);
        XCTAssertFalse([manager verifyRelayedBlocks:batch fromPeer:peer]);
        [self drainPeerLoop];
        XCTAssertEqualObjects(peer.locators, @[base.blockHash]);
        [peer acceptMessage:[self wireHeaders:@[first]] type:MSG_HEADERS];
        [self drainPeerLoop];
        XCTAssertEqualObjects(peer.locators, @[replacement.blockHash]);
        XCTAssertNil([peer historicalHashAtHeight:977758]);
        XCTAssertFalse([manager prepareLocalChainForPeer:peer]);
        [peer acceptMessage:[self wireHeaders:@[second, end]] type:MSG_HEADERS];
        [self drainPeerLoop];
        XCTAssertEqual(chain.lastBlock, tip);
        if (end == wrongEnd) {
            XCTAssertTrue(peer.closed);
            XCTAssertNil([peer historicalHashAtHeight:977758]);
            continue;
        }
        XCTAssertTrue(peer.checkingMainnetHeaders);
        [peer acceptMessage:[self wireHeaders:self.headers] type:MSG_HEADERS];
        [self drainPeerLoop];
        XCTAssertFalse(peer.closed);
        XCTAssertTrue([manager prepareLocalChainForPeer:peer]);
        XCTAssertEqual(chain.lastBlock, base);
        XCTAssertTrue([manager verifyRelayedBlocks:batch fromPeer:peer]);
        XCTAssertEqual([chain relayedBlocks:batch registerMatches:nil], 2);
        XCTAssertEqual(chain.lastBlock, successor);

        // The restored database lacks the start of the difficulty period at 975744.
        NSArray *next = @[[self blockAtIndex:0], [self blockAtIndex:1]];
        XCTAssertTrue([manager verifyRelayedBlocks:next fromPeer:peer]);
        int accepted = onFork ? [chain relayedBlockHeadersForMainChain:next] : [chain relayedBlocks:next registerMatches:nil];
        XCTAssertEqual(accepted, 2);
        XCTAssertEqual(chain.lastBlock.blockNo, 977761u);

        BTBlock *forged = [BTBlock blockWithMessage:wrongEnd];
        forged.blockNo = fixtureHeight;
        [forged setValue:[self blockAtIndex:0].blockHash forKey:@"blockHash"];
        XCTAssertFalse([forged verifyDifficultyFromPreviousBlock:successor andTransitionTime:0]);
        BTBlock *later = [self blockAtIndex:0];
        later.blockNo += BLOCK_DIFFICULTY_INTERVAL;
        successor.blockNo = later.blockNo - 1;
        XCTAssertFalse([later verifyDifficultyFromPreviousBlock:successor andTransitionTime:0]);
    }
}

- (void)testHistoricalReplayContinuesBeyondTheFirstWindow {
    // Use a short hash-linked fixture with a known endpoint. The real pinned endpoint is tested above.
    uint32_t start = fixtureHeight - 4 * BLOCK_DIFFICULTY_INTERVAL;
    uint32_t count = 3 * BLOCK_DIFFICULTY_INTERVAL;
    HeaderTestPeer *peer = [self startPeerAtHeight:977762];
    [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    BTBlock *ancestor = [self blockAtIndex:0];
    ancestor.blockNo = start;
    NSMutableArray *headers = [NSMutableArray array];
    NSData *hash = ancestor.blockHash;
    for (NSUInteger i = 0; i < count; i++) {
        NSMutableData *raw = [NSMutableData dataWithLength:80];
        [raw replaceBytesInRange:NSMakeRange(4, 32) withBytes:hash.bytes];
        [headers addObject:raw];
        hash = raw.SHA256_2;
    }
    [peer refreshMainnetHeadersAfterHeight:start fromHistoricalAncestor:ancestor];
    [self drainPeerLoop];
    for (NSUInteger offset = 0; offset < count; offset += 2000) {
        NSArray *page = [headers subarrayWithRange:NSMakeRange(offset, MIN(2000, count - offset))];
        [peer acceptHistoricalHeaders:[self wireHeaders:page] throughHeight:start + count hash:hash];
    }
    [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
    XCTAssertNil([peer historicalHashAtHeight:start + 2017]);
    NSData *boundary = [headers[4031] SHA256_2];
    XCTAssertEqualObjects([peer historicalHashAtHeight:start + 4032], boundary);

    BTBlock *stored = [BTBlock blockWithMessage:headers[1999]];
    stored.blockNo = start + 2000;
    stored.isMain = YES;
    HeaderBatchChain *chain = [HeaderBatchChain new];
    chain.stored = [@{stored.blockHash:stored} mutableCopy];
    [chain setValue:stored forKey:@"lastBlock"];
    HeaderTestManager *manager = [HeaderTestManager new];
    manager.blockChain = chain;
    manager.downloadPeer = peer;
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
    NSMutableArray *batch = [NSMutableArray array];
    for (NSData *raw in [headers subarrayWithRange:NSMakeRange(2000, 32)]) {
        [batch addObject:[BTBlock blockWithMessage:raw]];
    }
    XCTAssertFalse([manager verifyRelayedBlocks:batch fromPeer:peer]);
    [self drainPeerLoop];
    XCTAssertEqualObjects(peer.locators, @[stored.blockHash]);
    [peer acceptMessage:[self wireHeaders:[headers subarrayWithRange:NSMakeRange(2000, 2000)]] type:MSG_HEADERS];
    [self drainPeerLoop];
    XCTAssertNil([peer historicalHashAtHeight:start + 2017]);
    [peer acceptMessage:[self wireHeaders:[headers subarrayWithRange:NSMakeRange(4000, 32)]] type:MSG_HEADERS];
    [self drainPeerLoop];
    XCTAssertFalse(peer.closed);
    XCTAssertEqualObjects([peer historicalHashAtHeight:start + 2017], [headers[2016] SHA256_2]);
    XCTAssertEqualObjects([peer historicalHashAtHeight:start + count], hash);
    [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
    XCTAssertTrue([manager verifyRelayedBlocks:batch fromPeer:peer]);
}

- (void)testSameHeightRequiresMatchingHashAndGreaterWorkBeforeRollback {
    HeaderTestPeer *peer = [self startPeerAtHeight:977761];
    [peer acceptMainnetHeaders:[self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(0, 2)]]];
    HeaderTestChain *chain = [HeaderTestChain new];
    chain.ancestor = [self blockAtIndex:0];
    BTBlock *alternate = [self alternateTipAfter:chain.ancestor];
    chain.lastBlock = alternate;
    BTPeerManager *manager = [HeaderTestManager new];
    manager.blockChain = (id)chain;
    XCTAssertFalse([manager hasLocalTipForPeer:peer]);
    XCTAssertFalse([manager prepareLocalChainForPeer:peer]);
    XCTAssertFalse([manager verifyRelayedBlocks:@[[self blockAtIndex:1]] fromPeer:peer]);
    XCTAssertEqual(chain.lastBlock, alternate);
    manager.running = YES;
    __block BOOL finished = NO;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    id observer = [center addObserverForName:BTPeerManagerSyncFromSPVFinishedNotification
            object:nil queue:nil usingBlock:^(NSNotification *note) { finished = YES; }];
    [manager peerConnected:peer];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    [center removeObserver:observer];
    XCTAssertFalse(finished);

    HeaderTestPeer *ahead = [self startPeerAtHeight:977762];
    [ahead acceptMainnetHeaders:[self wireHeaders:self.headers]];
    XCTAssertTrue([manager prepareLocalChainForPeer:ahead]);
    XCTAssertEqual(chain.lastBlock, chain.ancestor);
    XCTAssertFalse([manager hasLocalTipForPeer:ahead]);
    chain.lastBlock = [self blockAtIndex:2];
    XCTAssertTrue([manager hasLocalTipForPeer:ahead]);
}

- (void)testLiveMismatchRefreshesSamePeerAndDrainsEarlierHeaderRequest {
    HeaderTestPeer *peer = [self startPeerAtHeight:977761];
    [peer acceptMainnetHeaders:[self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(0, 2)]]];
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    HeaderTestChain *chain = [HeaderTestChain new];
    chain.lastBlock = [self blockAtIndex:0];
    BTPeerManager *manager = [BTPeerManager new];
    manager.blockChain = (id)chain;

    [peer sendGetHeadersMessageWithLocators:@[chain.lastBlock.blockHash] andHashStop:nil];
    [self drainPeerLoop];
    NSUInteger requests = peer.requests;
    XCTAssertFalse([manager verifyRelayedBlocks:@[[self alternateTipAfter:chain.lastBlock]] fromPeer:peer]);
    XCTAssertTrue(peer.checkingMainnetHeaders);
    [self drainPeerLoop];
    XCTAssertEqual(peer.requests, requests);
    [peer acceptMessage:[self wireHeaders:@[]] type:MSG_HEADERS];
    [self drainPeerLoop];
    XCTAssertEqual(peer.requests, requests + 1);
    XCTAssertTrue([peer.locators containsObject:chain.lastBlock.blockHash]);
    [peer acceptMessage:[self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(1, 2)]] type:MSG_HEADERS];
    [self drainPeerLoop];
    XCTAssertFalse(peer.closed);
    XCTAssertEqual(peer.status, BTPeerStatusConnected);
    XCTAssertEqual(peer.versionLastBlock, 977762u);
    XCTAssertFalse(peer.checkingMainnetHeaders);
}

- (void)testEqualWorkPeerDoesNotDisplaceMatchingLocalBranch {
    NSData *headers = [self wireHeaders:self.headers];
    HeaderTestPeer *localPeer = [self startPeerAtHeight:977762], *other = [self startPeerAtHeight:977762];
    [localPeer acceptMainnetHeaders:headers];
    [other acceptMainnetHeaders:headers];
    // Model a competing validated tip with identical cumulative work.
    NSMutableData *records = [other.verifiedHeaders.firstObject mutableCopy];
    NSRange tip = [records rangeOfData:other.verifiedTipHash options:NSDataSearchBackwards range:NSMakeRange(0, records.length)];
    [records resetBytesInRange:tip];
    other.verifiedHeaders = @[[records copy]];
    [other setValue:@2 forKey:@"peerAddress"];
    [other awaitBlockAfterHeight:977762];
    HeaderTestChain *chain = [HeaderTestChain new];
    chain.lastBlock = [self blockAtIndex:2];
    chain.ancestor = [self blockAtIndex:1];
    HeaderTestManager *manager = [HeaderTestManager new];
    manager.running = YES;
    manager.alreadySynced = YES;
    manager.blockChain = (id)chain;
    [[manager valueForKey:@"mutableConnectedPeers"] addObjectsFromArray:@[other, localPeer]];
    manager.downloadPeer = other;
    [manager peerConnected:other];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertTrue(other.requestedMempool);
    XCTAssertEqual(other.displayLastBlock, 977762u);
    XCTAssertEqualObjects(chain.lastBlock.blockHash, localPeer.verifiedTipHash);
}

- (void)drainPeerLoop {
    XCTestExpectation *drained = [self expectationWithDescription:@"peer run loop drained"];
    CFRunLoopPerformBlock(CFRunLoopGetCurrent(), kCFRunLoopCommonModes, ^{ [drained fulfill]; });
    [self waitForExpectationsWithTimeout:2 handler:nil];
}

- (void)testEmptyCachedProbeRetriesOnceBelowPeerTip {
    HeaderTestPeer *best = [self startPeerAtHeight:977762];
    [best acceptMainnetHeaders:[self wireHeaders:self.headers]];
    HeaderTestPeer *peer = [self startPeerAtHeight:977761];
    XCTAssertEqualObjects(peer.locators.firstObject, [self blockAtIndex:1].blockHash);
    [peer acceptMainnetHeaders:[self wireHeaders:@[]]];
    XCTAssertEqual(peer.requests, 2u);
    XCTAssertEqualObjects(peer.locators.firstObject, [self blockAtIndex:0].blockHash);
    XCTAssertTrue(peer.checkingMainnetHeaders);
    XCTAssertEqual(peer.versionLastBlock, 0u);
    [peer acceptMainnetHeaders:[self wireHeaders:@[self.headers[1]]]];
    XCTAssertFalse(peer.closed);
    XCTAssertEqual(peer.versionLastBlock, 977761u);
    XCTAssertEqual([peer compareChainWork:best], NSOrderedAscending);

    HeaderTestPeer *empty = [self startPeerAtHeight:977761];
    [empty acceptMainnetHeaders:[self wireHeaders:@[]]];
    [empty acceptMainnetHeaders:[self wireHeaders:@[]]];
    XCTAssertTrue(empty.closed);
    XCTAssertEqual(empty.requests, 2u);
    XCTAssertEqual(empty.versionLastBlock, 0u);
}

- (void)testReconnectionRequiresFreshEvidenceAndDoesNotPublishClaimedHeight {
    HeaderTestPeer *first = [self startPeerAtHeight:977762];
    [first acceptMainnetHeaders:[self wireHeaders:self.headers]];
    HeaderTestPeer *second = [self startPeerAtHeight:977762];
    XCTAssertEqualObjects(second.locators.firstObject, [self blockAtIndex:1].blockHash);
    [second acceptMainnetHeaders:[self wireHeaders:@[self.headers.lastObject]]];
    XCTAssertEqual([first compareChainWork:second], NSOrderedSame);
    HeaderTestPeer *high = [self startPeerAtHeight:985473];
    [high acceptMainnetHeaders:[self wireHeaders:@[self.headers.lastObject]]];
    [high acceptMainnetHeaders:[self wireHeaders:@[]]];
    XCTAssertTrue(high.closed);
    XCTAssertEqual(high.versionLastBlock, 0u);
}

- (void)testAnnouncementKeepsSendPendingUntilTheBlockIsAccepted {
    HeaderTestPeer *peer = [self startPeerAtHeight:977761];
    [peer acceptMainnetHeaders:[self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(0, 2)]]];
    [peer awaitBlockAfterHeight:977761];
    XCTAssertEqual(peer.displayLastBlock, 977762u);
    [peer awaitBlockAfterHeight:977761];
    [peer recordAcceptedHeight:977761];
    XCTAssertEqual(peer.displayLastBlock, 977762u);
    [peer recordAcceptedHeight:977762];
    XCTAssertEqual(peer.displayLastBlock, 977762u);
    [peer awaitBlockAfterHeight:977762];
    [peer clearPendingAnnouncement];
    XCTAssertEqual(peer.displayLastBlock, 977762u);
}

- (void)testWorkCalculationFailsClosed {
    BTBlock *block = [self blockAtIndex:0];
    XCTAssertEqual([block chainWorkAfter:nil].length, 32u);
    XCTAssertNil([block chainWorkAfter:[NSMutableData dataWithLength:33]]);
    NSMutableData *overflow = [NSMutableData dataWithLength:32];
    memset(overflow.mutableBytes, 0xff, overflow.length);
    XCTAssertNil([block chainWorkAfter:overflow]);
}

- (void)testDuplicateAndOverlappingBatchesKeepTheMainTip {
    HeaderBatchChain *chain = [HeaderBatchChain new];
    BTBlock *base = [self blockAtIndex:0], *first = [self blockAtIndex:1], *tip = [self blockAtIndex:2];
    chain.stored = [@{base.blockHash:base, first.blockHash:first} mutableCopy];
    [chain setValue:first forKey:@"lastBlock"];
    NSMutableArray *accepted = [NSMutableArray array];
    BOOL (^record)(BTBlock *) = ^BOOL(BTBlock *b) { [accepted addObject:@(b.blockNo)]; return YES; };
    NSArray *overlap = @[[self blockAtIndex:1], tip];
    XCTAssertEqual([chain relayedBlocks:overlap registerMatches:record], 2);
    XCTAssertEqualObjects(accepted, (@[@977761, @977762]));
    XCTAssertEqual(chain.lastBlock, tip);
    XCTAssertEqual(chain.stored[first.blockHash], first);
    [accepted removeAllObjects];
    XCTAssertEqual([chain relayedBlocks:@[[self blockAtIndex:1]] registerMatches:record], 1);
    XCTAssertEqualObjects(accepted, @[@977761]);
    XCTAssertEqual([chain relayedBlockHeadersForMainChain:@[first]], 1);
    XCTAssertEqual(chain.lastBlock, tip);
    [chain.stored removeObjectForKey:base.blockHash];
    [chain relayedBlock:[self blockAtIndex:1] withCallback:^(BTBlock *b, BOOL confirmed) {
        XCTAssertTrue(confirmed);
        [accepted addObject:@(b.blockNo)];
    }];
    XCTAssertEqualObjects(accepted, (@[@977761, @977761]));
    [accepted removeAllObjects];
    NSArray *divergent = @[first, [self alternateTipAfter:first]];
    XCTAssertEqual([chain relayedBlocks:divergent registerMatches:record], 0);
    XCTAssertEqual(accepted.count, 0u);
    XCTAssertEqual(chain.lastBlock, tip);
}

- (void)testMatchedTransactionWaitsForAnAcceptedBlock {
    XCTestExpectation *ready = [self expectationWithDescription:@"wallet addresses loaded"];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [[BTAddressManager instance] initAddress];
        [ready fulfill];
    });
    [self waitForExpectationsWithTimeout:5 handler:nil];
    XCTAssertTrue([BTAddressManager instance].isReady);
    if (![BTAddressManager instance].isReady) return;
    NSData *message = @"010000000101000000000000000000000000000000000000000000000000000000000000000000000000ffffffff011027000000000000015100000000".hexToData;
    BTTx *tx = [BTTx transactionWithMessage:message];
    XCTAssertNotNil(tx.txHash);
    HeaderTestPeer *peer = [self startPeerAtHeight:977762];
    [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
    HeaderBatchChain *chain = [HeaderBatchChain new];
    BTBlock *base = [self blockAtIndex:0];
    chain.stored = [@{base.blockHash:base} mutableCopy];
    [chain setValue:base forKey:@"lastBlock"];
    HeaderTestManager *manager = [HeaderTestManager new];
    manager.blockChain = chain;
    manager.registered = [NSMutableArray array];
    manager.running = YES;
    peer.delegate = manager;
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    BTBlock *accepted = [self blockAtIndex:1];
    for (BTBlock *block in @[[self alternateTipAfter:base], accepted]) {
        [block setValue:@1 forKey:@"totalTransactions"];
        [block setValue:@"01".hexToData forKey:@"flags"];
        [block setValue:tx.txHash forKey:@"hashes"];
        block.matchedTransactions = [NSMutableArray array];
        [peer setValue:block forKey:@"currentBlock"];
        [peer setValue:[NSMutableOrderedSet orderedSetWithObject:tx.txHash] forKey:@"currentTxHashes"];
        [peer acceptTxMessage:message];
        [queue waitUntilAllOperationsAreFinished];
        XCTAssertEqual(manager.registered.count, block == accepted ? 1u : 0u);
    }
    XCTAssertEqualObjects(manager.registered, (@[@[tx.txHash, @YES]]));
    // A trailing match from a discarded block must never enter the mempool relay path.
    [peer setValue:[NSMutableOrderedSet orderedSetWithObject:tx.txHash] forKey:@"currentTxHashes"];
    [peer acceptTxMessage:message];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.registered.count, 1u);
    [peer acceptTxMessage:message];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects(manager.registered.lastObject, (@[tx.txHash, @NO]));

    manager.downloadPeer = peer;
    peer.synchronising = YES;
    BTBlock *next = [self blockAtIndex:2];
    next.matchedTransactions = [NSMutableArray array];
    [peer setValue:next forKey:@"currentBlock"];
    [peer setValue:[NSMutableOrderedSet orderedSetWithObject:tx.txHash] forKey:@"currentTxHashes"];
    [[peer valueForKey:@"syncBlockHashes"] addObject:next.blockHash];
    [peer acceptTxMessage:message];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(chain.lastBlock, next);
    XCTAssertEqualObjects(manager.registered.lastObject, (@[tx.txHash, @YES]));
    XCTAssertEqual(manager.registered.count, 3u);
}

- (void)testSendUsesBestWorkAndWaitsForCompatibleAnnouncements {
    HeaderTestPeer *best = [self startPeerAtHeight:977762], *taller = [self startPeerAtHeight:977762];
    [best acceptMainnetHeaders:[self wireHeaders:self.headers]];
    [taller acceptMainnetHeaders:[self wireHeaders:self.headers]];
    [taller setValue:@2 forKey:@"peerAddress"];
    // Give the taller competing tip less cumulative work than the local branch.
    NSMutableData *records = [taller.verifiedHeaders.firstObject mutableCopy];
    [records increaseLengthBy:records.length / self.headers.count]; // Extra record with zero work.
    [taller setValue:@977763 forKey:@"versionLastBlock"];
    taller.verifiedHeaders = @[[records copy]];
    HeaderTestChain *chain = [HeaderTestChain new];
    chain.lastBlock = [self blockAtIndex:2];
    BTPeerManager *manager = [HeaderTestManager new];
    manager.running = YES;
    manager.blockChain = (id)chain;
    NSMutableSet *peers = [manager valueForKey:@"mutableConnectedPeers"];
    XCTAssertNil(manager.blocksRemainingForSend);
    [peers addObjectsFromArray:@[best, taller]];
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
    [taller setValue:@YES forKey:@"checkingMainnetHeaders"];
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
    [best setValue:@YES forKey:@"checkingMainnetHeaders"];
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);
    [best setValue:@NO forKey:@"checkingMainnetHeaders"];
    chain.lastBlock = [self blockAtIndex:1];
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);
    chain.lastBlock = [self alternateTipAfter:chain.lastBlock];
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);
}

- (void)testHeaderBatchCrossesDifficultyBoundaryBeforeItsPredecessorIsStored {
    HeaderBatchChain *chain = [HeaderBatchChain new];
    chain.stored = [NSMutableDictionary dictionary];
    NSMutableArray *batch = [NSMutableArray array];
    BTBlock *previous = nil;
    for (uint32_t i = 0; i <= BLOCK_DIFFICULTY_INTERVAL; i++) {
        NSMutableData *hash = [NSMutableData dataWithLength:32];
        memcpy(hash.mutableBytes, &i, sizeof(i));
        uint32_t timestamp = 1000000000 + (uint64_t)i * TARGET_TIMESPAN / (BLOCK_DIFFICULTY_INTERVAL - 1);
        BTBlock *block = [[BTBlock alloc] initWithBlockNo:i blockHash:hash blockRoot:nil blockVer:1
                blockBits:0x1701f0a3 blockNonce:0 blockTime:timestamp blockPrev:previous.blockHash isMain:YES];
        if (i <= BLOCK_DIFFICULTY_INTERVAL - 2) chain.stored[hash] = block;
        else [batch addObject:block];
        if (i == BLOCK_DIFFICULTY_INTERVAL - 2) [chain setValue:block forKey:@"lastBlock"];
        previous = block;
    }
    XCTAssertEqual([chain relayedBlockHeadersForMainChain:batch], 2);
    XCTAssertEqual(chain.lastBlock, batch.lastObject);
}

- (void)testBulkSyncWaitsForAnnouncedBlockBeyondTheProvedHeight {
    HeaderTestPeer *peer = [self startPeerAtHeight:977761];
    [peer acceptMainnetHeaders:[self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(0, 2)]]];
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [peer setValue:[NSMutableArray array] forKey:@"invBlockHashes"];
    [peer setValue:[NSMutableOrderedSet orderedSet] forKey:@"knownTxHashes"];
    [peer setValue:[NSMutableOrderedSet orderedSet] forKey:@"currentBlockHashes"];
    [peer sendFilterLoadMessage:NSData.data];
    BTBlock *base = [self blockAtIndex:0], *target = [self blockAtIndex:1], *next = [self blockAtIndex:2];
    HeaderBatchChain *chain = [HeaderBatchChain new];
    chain.stored = [@{base.blockHash:base} mutableCopy];
    [chain setValue:base forKey:@"lastBlock"];
    peer.walletChain = chain;
    [peer setSynchronising:YES];
    HeaderTestManager *manager = [HeaderTestManager new];
    manager.running = YES;
    manager.blockChain = chain;
    manager.downloadPeer = peer;
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
    NSMutableData *inv = [NSMutableData data];
    [inv appendVarInt:2];
    for (BTBlock *block in @[target, next]) {
        [inv appendUInt32:2];
        [inv appendData:block.blockHash];
    }
    [peer acceptMessage:inv type:MSG_INV];
    [self drainPeerLoop];
    XCTAssertTrue(peer.hasPendingBulkInventory);
    XCTAssertFalse(peer.checkingMainnetHeaders);
    XCTAssertEqual([chain relayedBlocks:@[target] registerMatches:nil], 1);
    [peer recordAcceptedBlocks:@[target] atHeight:target.blockNo];
    XCTAssertGreaterThan(manager.blocksRemainingForSend.integerValue, 0);
    [self drainPeerLoop];
    [peer acceptMessage:[self wireHeaders:self.headers] type:MSG_HEADERS];
    [self drainPeerLoop];
    XCTAssertFalse(peer.closed);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);
    XCTAssertTrue([manager verifyRelayedBlocks:@[next] fromPeer:peer]);
    XCTAssertEqual([chain relayedBlocks:@[next] registerMatches:nil], 1);
    [peer recordAcceptedBlocks:@[next] atHeight:next.blockNo];
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
}

- (void)testMixedInventoryKeepsTransactionRelayDuringHeaderRefresh {
    HeaderTestPeer *peer = [self startPeerAtHeight:977761];
    NSData *previousTip = [self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(0, 2)]];
    [peer acceptMainnetHeaders:previousTip];
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [peer setValue:[NSMutableArray array] forKey:@"invBlockHashes"];
    [peer setValue:[NSMutableOrderedSet orderedSet] forKey:@"knownTxHashes"];
    [peer sendFilterLoadMessage:[NSData data]];
    NSMutableData *inv = [NSMutableData data];
    NSData *txHash = [NSMutableData dataWithLength:32];
    [inv appendVarInt:2];
    [inv appendUInt32:2];
    [inv appendData:[self blockAtIndex:2].blockHash];
    [inv appendUInt32:1];
    [inv appendData:txHash];
    [peer acceptMessage:inv type:MSG_INV];
    [self drainPeerLoop];
    XCTAssertTrue(peer.checkingMainnetHeaders);
    XCTAssertEqualObjects([peer valueForKey:@"announcedHeight"], @([BTBlockChain instance].lastBlock.blockNo + 1));
    XCTAssertEqualObjects(peer.requestedTx, @[txHash]);
    XCTAssertEqualObjects(peer.requestedBlocks, @[]);
    [self drainPeerLoop];
    NSUInteger requests = peer.requests;
    [peer acceptMessage:previousTip type:MSG_HEADERS];
    [self drainPeerLoop];
    XCTAssertTrue(peer.checkingMainnetHeaders);
    XCTAssertEqual(peer.requests, requests + 1);
    [peer acceptMessage:[self wireHeaders:self.headers] type:MSG_HEADERS];
    [self drainPeerLoop];
    XCTAssertEqual(peer.versionLastBlock, 977762u);
    XCTAssertFalse(peer.checkingMainnetHeaders);
}

- (HeaderTestManager *)managerWithVerifiedLocalTip {
    return [self managerWithVerifiedTipAtIndex:2];
}

- (HeaderTestManager *)managerWithVerifiedTipAtIndex:(uint32_t)index {
    HeaderTestPeer *peer = [self startPeerAtHeight:fixtureHeight + index];
    [peer acceptMainnetHeaders:[self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(0, index + 1)]]];
    HeaderTestChain *chain = [HeaderTestChain new];
    chain.lastBlock = [self blockAtIndex:index];
    HeaderTestManager *manager = [HeaderTestManager new];
    manager.running = YES;
    manager.blockChain = (id)chain;
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
    return manager;
}

- (NSArray<NSData *> *)nextPeriodHeaders {
    // Consecutive BTC headers at 979776 and 979777.
    NSData *first = (@"00e0a628f35c793db65a724843b054e894fe3aca2b233df807b901000000000000000000"
                     @"07c800182295e6278f4f7478317b213d1b542c2dde120eafe214855d495c94add8f41c6b09170217400abc28").hexToData;
    NSData *second = (@"00c018202483cb1791d39852419134a112740c0c798d20ef67c000000000000000000000"
                      @"ff485d02f0ee946ab948aea67e0d1942867f5ee01457c8bd8712b3ac6d92e1c46ff51c6b09170217a8e28a03").hexToData;
    return @[first, second];
}

- (void)testNewSPVBoundaryStartsPeerProofAndResumesInsideFirstPeriod {
    // Bind the previous period first, even if an earlier run cached the next period.
    [[self startPeerAtHeight:fixtureHeight] disconnectPeer];
    NSArray *headers = self.nextPeriodHeaders;
    NSData *first = headers.firstObject, *second = headers.lastObject;
    BTBlock *seed = [BTBlock blockWithMessage:first];
    seed.blockNo = 979776;
    seed.isMain = YES;
    BTBlock *tip = [BTBlock blockWithMessage:second];
    tip.blockNo = seed.blockNo + 1;
    tip.isMain = YES;
    BTBlockChain *chain = BTBlockChain.instance;
    BTBlock *previous = chain.spvCheckpoint;
    [chain setValue:seed forKey:@"spvCheckpoint"];
    @try {
        HeaderTestPeer *wrong = [self startPeerAtHeight:tip.blockNo];
        XCTAssertEqualObjects(wrong.locators, @[seed.blockPrev]);
        [wrong acceptMainnetHeaders:[self wireHeaders:@[second]]];
        XCTAssertTrue(wrong.closed);

        HeaderTestPeer *peer = [self startPeerAtHeight:tip.blockNo];
        [peer acceptMainnetHeaders:[self wireHeaders:@[first, second]]];
        XCTAssertEqual(peer.versionLastBlock, tip.blockNo);
        XCTAssertTrue([peer matchesVerifiedHash:seed.blockHash atHeight:seed.blockNo]);
        XCTAssertTrue([peer matchesVerifiedHash:tip.blockHash atHeight:tip.blockNo]);
        ResumeBlockProvider *db = [ResumeBlockProvider new];
        db.blocks = @[tip, seed];
        NSData *record = [peer resumeRecordForBlock:tip];
        XCTAssertNotNil(record);
        XCTAssertEqualObjects([BTPeer restoreHeaders:record provider:db], peer.verifiedHeaders);

        HeaderTestPeer *next = [self startPeerAtHeight:tip.blockNo];
        XCTAssertEqualObjects(next.locators.firstObject, seed.blockHash);
        [next acceptMainnetHeaders:[self wireHeaders:@[second]]];
        XCTAssertEqual(next.versionLastBlock, tip.blockNo);
        XCTAssertTrue(next.hasBestVerifiedWork);
    } @finally {
        [chain setValue:previous forKey:@"spvCheckpoint"];
    }
}

- (void)testMisplacedSeedRequiresTwoDistinctPeersAndOnlyOneStoredBlock {
    [self checkMisplacedSeedWithHeaders:self.nextPeriodHeaders tipHeight:979777 expectedHeight:979776];
}

- (void)testSeedOffByOneRechecksTheOriginalBoundary {
    [self checkMisplacedSeedWithHeaders:@[self.headers[1], self.headers[2]]
                             tipHeight:fixtureHeight + 2 expectedHeight:fixtureHeight];
}

- (void)checkMisplacedSeedWithHeaders:(NSArray *)headers tipHeight:(uint32_t)tipHeight expectedHeight:(uint32_t)height {
    BTBlock *seed = [BTBlock blockWithMessage:headers.firstObject];
    seed.blockNo = fixtureHeight;
    [BTBlockChain.instance setValue:seed forKey:@"spvCheckpoint"];
    HeaderBatchChain *chain = [HeaderBatchChain new];
    chain.stored = [@{seed.blockHash:seed} mutableCopy];
    [chain setValue:seed forKey:@"lastBlock"];
    [chain setValue:seed forKey:@"spvCheckpoint"];
    HeaderTestManager *manager = [HeaderTestManager new];
    manager.running = YES;
    manager.blockChain = chain;
    for (NSNumber *address in @[@1, @1, @2]) {
        HeaderTestPeer *peer = [self startPeerAtHeight:tipHeight];
        peer.walletChain = chain;
        [peer setValue:address forKey:@"peerAddress"];
        [peer acceptMainnetHeaders:[self wireHeaders:headers]];
        [peer acceptMainnetHeaders:[self wireHeaders:@[]]];
        XCTAssertTrue(peer.closed);
        XCTAssertEqual(peer.suggestedCheckpoint.blockNo, height);
        XCTAssertEqualObjects(peer.suggestedCheckpoint.blockHash, seed.blockHash);
        [manager checkInitialHeightFromPeer:peer];
        XCTAssertEqual(manager.pendingHeightCheck != nil, address.intValue == 2);
    }
    BTBlock *candidate = manager.pendingHeightCheck;
    chain.stored[[self blockAtIndex:2].blockHash] = [self blockAtIndex:2];
    BTBlock *confirmed = height == fixtureHeight ? [self blockAtIndex:0] : candidate;
    [manager confirmInitialBlock:confirmed forHeightCheck:candidate];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqual(chain.lastBlock, seed);
}

- (void)testCompletedSingleBlockWalletCanRecheckOnlyTheSameHeight {
    BTBlock *seed = [self blockAtIndex:0];
    HeaderBatchChain *chain = [HeaderBatchChain new];
    chain.stored = [@{seed.blockHash:seed} mutableCopy];
    [chain setValue:seed forKey:@"lastBlock"];
    [chain setValue:seed forKey:@"spvCheckpoint"];
    HeaderTestManager *manager = [HeaderTestManager new];
    manager.running = YES;
    manager.alreadySynced = YES;
    manager.blockChain = chain;
    [manager setValue:@YES forKey:@"connected"];
    HeaderTestPeer *live = [self startPeerAtHeight:fixtureHeight];
    [live acceptMainnetHeaders:[self wireHeaders:@[self.headers.firstObject]]];
    for (NSNumber *address in @[@1, @2]) {
        HeaderTestPeer *peer = [self startPeerAtHeight:fixtureHeight + 1];
        peer.walletChain = chain;
        [peer setValue:address forKey:@"peerAddress"];
        [peer acceptMainnetHeaders:[self wireHeaders:self.nextPeriodHeaders]];
        XCTAssertTrue(peer.closed);
        peer.suggestedCheckpoint.blockNo += BLOCK_DIFFICULTY_INTERVAL;
        [manager checkInitialHeightFromPeer:peer];
        XCTAssertNil(manager.pendingHeightCheck);
        peer.suggestedCheckpoint.blockNo = fixtureHeight;
        [[manager valueForKey:@"mutableConnectedPeers"] addObject:live];
        [manager checkInitialHeightFromPeer:peer];
        XCTAssertNil(manager.pendingHeightCheck);
        [[manager valueForKey:@"mutableConnectedPeers"] removeObject:live];
        [manager checkInitialHeightFromPeer:peer];
        XCTAssertEqual(manager.pendingHeightCheck != nil, address.intValue == 2);
    }
    XCTAssertEqual(chain.lastBlock, seed);
}

- (void)testLateRestoreCannotOverwriteProofForAnotherCheckpoint {
    NSArray *headers = self.nextPeriodHeaders;
    BTBlock *seed = [BTBlock blockWithMessage:headers.firstObject];
    seed.blockNo = 979776;
    BTBlock *tip = [BTBlock blockWithMessage:headers.lastObject];
    tip.blockNo = 979777;
    [BTBlockChain.instance setValue:nil forKey:@"spvCheckpoint"];
    RestoreHeaderTestPeer *old = [RestoreHeaderTestPeer new], *current = [RestoreHeaderTestPeer new];
    __block NSNumber *result = nil;
    [old verifyRestoredTip:tip checkpoint:[self blockAtIndex:0] completion:^(BOOL ok) { XCTAssertFalse(ok); }];
    [current verifyRestoredTip:tip checkpoint:seed completion:^(BOOL ok) { result = @(ok); }];
    [old acceptMessage:[self wireHeaders:self.headers] type:MSG_HEADERS];
    [self drainPeerLoop];
    [current acceptMessage:[self wireHeaders:headers] type:MSG_HEADERS];
    [self drainPeerLoop];
    XCTAssertEqualObjects(result, @YES);
    XCTAssertTrue(current.hasBestVerifiedWork);
    // Identical headers at different claimed heights must not share locators.
    BTBlock *wrong = [BTBlock blockWithMessage:headers.firstObject];
    wrong.blockNo = fixtureHeight;
    RestoreHeaderTestPeer *other = [RestoreHeaderTestPeer new];
    [other verifyRestoredTip:tip checkpoint:wrong completion:^(BOOL ok) {}];
    XCTAssertEqualObjects(other.locators, @[wrong.blockPrev]);
    [other disconnectPeer];
}

- (void)testPartialBackupRequiresAnAuthenticatedIntermediateBoundary {
    BTBlock *seed = [BTBlock blockWithMessage:self.nextPeriodHeaders.firstObject];
    seed.blockNo = 979776;
    [BTBlockChain.instance setValue:seed forKey:@"spvCheckpoint"];
    HeaderTestPeer *peer = [self startPeerAtHeight:979777];
    [peer acceptMainnetHeaders:[self wireHeaders:self.nextPeriodHeaders]];
    BTBlock *boundary = [self blockAtIndex:0];
    BTBlock *tip = [[BTBlock alloc] initWithBlockNo:fixtureHeight - 1 blockHash:boundary.blockPrev blockRoot:nil
            blockVer:0 blockBits:0 blockNonce:0 blockTime:0 blockPrev:nil isMain:YES];
    HeaderBatchChain *chain = [HeaderBatchChain new];
    chain.stored = [@{tip.blockHash:tip} mutableCopy];
    [chain setValue:tip forKey:@"lastBlock"];
    HeaderTestManager *manager = [HeaderTestManager new];
    manager.blockChain = chain;
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
    XCTAssertEqual([chain relayedBlocks:@[boundary] registerMatches:nil], 0);
    [peer setValue:@{@(fixtureHeight):boundary.blockHash} forKey:@"verifiedHistory"];
    XCTAssertTrue([manager verifyRelayedBlocks:@[boundary] fromPeer:peer]);
    XCTAssertEqual([chain relayedBlocks:@[boundary] registerMatches:nil], 1);
    XCTAssertEqual(chain.lastBlock.blockNo, fixtureHeight);
    XCTAssertFalse([[self blockAtIndex:0] verifyDifficultyFromPreviousBlock:tip andTransitionTime:0]);
}

- (void)testCheckpointLookupDistinguishesMissingRowsFromFailedReads {
    [self isolatePeerCache];
    BTBlockProvider *provider = BTBlockProvider.instance;
    BTBlock *seed = [self blockAtIndex:0];
    BOOL failed = YES;
    XCTAssertNil([provider getSPVBlockForHeight:seed.blockNo readFailed:&failed]);
    XCTAssertFalse(failed);

    [provider addBlock:seed];
    XCTAssertEqualObjects([provider getSPVBlockForHeight:seed.blockNo readFailed:&failed].blockHash, seed.blockHash);
    XCTAssertFalse(failed);
    XCTAssertEqualObjects([provider getSPVBlockForHeight:seed.blockNo].blockHash, seed.blockHash);

    [BTDatabaseManager.instance.getTxDbQueue inDatabase:^(FMDatabase *db) {
        XCTAssertTrue([db executeUpdate:@"alter table blocks rename to unavailable_blocks"]);
    }];
    XCTAssertNil([provider getSPVBlockForHeight:seed.blockNo readFailed:&failed]);
    XCTAssertTrue(failed);
}

- (void)testSingleBoundaryDistinguishesVerifiedRestoreFromFreshSeed {
    [self isolatePeerCache];
    NSString *key = @"bitheri.mainnet.spvCheckpoint.v1";
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    id original = [defaults objectForKey:key];
    [self addTeardownBlock:^{ [defaults setObject:original forKey:key]; }];
    [defaults removeObjectForKey:key];

    BTBlockChain *missingTip = [BTBlockChain new];
    XCTAssertNil(missingTip.lastBlock);
    BTBlock *seed = [self blockAtIndex:0];
    XCTAssertTrue([[BTBlockChain new] addSPVBlock:seed]);
    XCTAssertEqual([defaults dataForKey:key].length, 116u);
    XCTAssertFalse([BTBlockChain new].restoredAtCheckpoint);

    // A backup keeps SQLite but can lose its checkpoint preference.
    [defaults removeObjectForKey:key];
    BTBlockChain *restored = [BTBlockChain new];
    XCTAssertTrue([restored useSPVCheckpoint:seed forVerifiedTip:restored.lastBlock]);
    XCTAssertEqual([defaults dataForKey:key].length, 152u);
    XCTAssertTrue([BTBlockChain new].restoredAtCheckpoint);
    XCTAssertTrue([missingTip restoreMissingTipFromChain:[BTBlockChain new]]);
    XCTAssertEqualObjects(missingTip.lastBlock.blockHash, seed.blockHash);
    XCTAssertEqualObjects(missingTip.spvCheckpoint.blockHash, seed.blockHash);
    XCTAssertTrue(missingTip.restoredAtCheckpoint);
    BTBlock *next = [self blockAtIndex:1];
    [BTBlockProvider.instance addBlock:next];
    BTBlockChain *later = [BTBlockChain new];
    XCTAssertEqualObjects(later.lastBlock.blockHash, next.blockHash);
    XCTAssertFalse([later restoreMissingTipFromChain:restored]);
    XCTAssertEqualObjects(later.lastBlock.blockHash, next.blockHash);
    [BTBlockProvider.instance removeBlock:next.blockHash];
    [BTBlockProvider.instance removeBlock:seed.blockHash];
    XCTAssertFalse([missingTip restoreMissingTipFromChain:[BTBlockChain new]]);
    XCTAssertEqualObjects(missingTip.lastBlock.blockHash, seed.blockHash);
    XCTAssertFalse([BTBlockChain new].restoredAtCheckpoint);
}

static int countRestoreStatements(unsigned mask, void *context, void *statement, void *sql) {
    (*(NSUInteger *)context)++;
    return 0;
}

- (void)testApplyingVerifiedTipDoesNotQuerySQLite {
    [self isolatePeerCache];
    NSString *key = @"bitheri.mainnet.spvCheckpoint.v1";
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    id original = [defaults objectForKey:key];
    [self addTeardownBlock:^{ [defaults setObject:original forKey:key]; }];
    [defaults removeObjectForKey:key];

    BTBlock *seed = [self blockAtIndex:0], *tip = [self blockAtIndex:1];
    [BTBlockProvider.instance addBlock:tip];
    BTBlockChain *chain = [BTBlockChain new];
    FMDatabaseQueue *queue = BTDatabaseManager.instance.getTxDbQueue;
    __block NSUInteger queries = 0;
    [queue inDatabase:^(FMDatabase *db) {
        XCTAssertEqual(sqlite3_trace_v2(db.sqliteHandle, SQLITE_TRACE_STMT, countRestoreStatements, &queries), SQLITE_OK);
    }];
    @try {
        XCTAssertTrue([chain useSPVCheckpoint:seed forVerifiedTip:tip]);
        XCTAssertEqual(queries, 0u);
    } @finally {
        [queue inDatabase:^(FMDatabase *db) { sqlite3_trace_v2(db.sqliteHandle, 0, NULL, NULL); }];
    }
    XCTAssertEqual([defaults dataForKey:key].length, 152u);
    XCTAssertEqualObjects([BTBlockChain new].spvCheckpoint.blockHash, seed.blockHash);
}

- (void)testVerifiedPartialBackupRequiresItsOriginalTipAndContiguousSuccessors {
    [self isolatePeerCache];
    NSString *key = @"bitheri.mainnet.spvCheckpoint.v1";
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    id original = [defaults objectForKey:key];
    [self addTeardownBlock:^{ [defaults setObject:original forKey:key]; }];
    [defaults removeObjectForKey:key];

    BTBlock *seed = [self blockAtIndex:0], *first = [self blockAtIndex:1], *next = [self blockAtIndex:2];
    BTBlockProvider *provider = BTBlockProvider.instance;
    [provider addBlock:first];
    BTBlockChain *chain = [BTBlockChain new];
    XCTAssertTrue([chain useSPVCheckpoint:seed]);
    XCTAssertEqual([defaults dataForKey:key].length, 116u);
    chain = [BTBlockChain new];
    XCTAssertNil(chain.spvCheckpoint); // An old record with no matching local boundary still needs proof.
    XCTAssertFalse([chain useSPVCheckpoint:seed forVerifiedTip:next]);
    XCTAssertTrue([chain useSPVCheckpoint:seed forVerifiedTip:first]);
    XCTAssertEqualObjects([BTBlockChain new].spvCheckpoint.blockHash, seed.blockHash);

    [provider addBlock:next];
    XCTAssertEqualObjects([BTBlockChain new].spvCheckpoint.blockHash, seed.blockHash);
    NSData *record = [defaults dataForKey:key];
    XCTAssertEqual(record.length, 152u);
    // Truncating a restore record to the old length cannot turn it into a valid checkpoint.
    for (NSNumber *size in @[@116, @151]) {
        [defaults setObject:[record subdataWithRange:NSMakeRange(0, size.unsignedIntegerValue)] forKey:key];
        XCTAssertNil([BTBlockChain new].spvCheckpoint);
    }
    NSMutableData *damaged = record.mutableCopy;
    [damaged resetBytesInRange:NSMakeRange(record.length - 32, 32)];
    [defaults setObject:damaged forKey:key];
    XCTAssertNil([BTBlockChain new].spvCheckpoint);
    [defaults setObject:record forKey:key];
    [provider removeBlock:first.blockHash];
    XCTAssertNil([BTBlockChain new].spvCheckpoint);
}

- (void)testPartialBackupPastCheckpointPeriodRequiresMatchingProofForNextRetarget {
    // The new period had fewer than six confirmations when the wallet was restored.
    uint32_t interval = BLOCK_DIFFICULTY_INTERVAL;
    HeaderTestPeer *peer = [self peersVerifyingCount:2 * interval + 1 connections:1].firstObject;
    BTBlock *seed = BTBlockChain.instance.spvCheckpoint;
    HeaderBatchChain *chain = [HeaderBatchChain new];
    [chain setValue:seed forKey:@"spvCheckpoint"];
    chain.stored = [NSMutableDictionary dictionary];
    BTBlock *parent = seed;
    for (uint32_t i = 1; i < 2 * interval; i++) @autoreleasepool {
        parent = syncHeader(i, parent.blockHash, 0);
        parent.blockNo = seed.blockNo + i;
        // The first saved block is one past the missing period start.
        if (i > interval) chain.stored[parent.blockHash] = parent;
    }
    [chain setValue:parent forKey:@"lastBlock"];
    BTBlock *next = syncHeader(2 * interval, parent.blockHash, 0);
    XCTAssertEqualObjects(next.blockHash, peer.verifiedTipHash);
    BTBlock *other = syncHeader(2 * interval, parent.blockHash, 1);
    XCTAssertEqual([chain relayedBlocks:@[other] registerMatches:nil], 0);
    BTBlock *differentSeed = syncHeader(0, nil, 1);
    differentSeed.blockNo = seed.blockNo;
    [chain setValue:differentSeed forKey:@"spvCheckpoint"];
    XCTAssertEqual([chain relayedBlockHeadersForMainChain:@[next]], 0);
    [chain setValue:seed forKey:@"spvCheckpoint"];
    XCTAssertEqual([chain relayedBlocks:@[next] registerMatches:nil], 1);
    [chain.stored removeObjectForKey:next.blockHash];
    [chain setValue:parent forKey:@"lastBlock"];
    XCTAssertEqual([chain relayedBlockHeadersForMainChain:@[next]], 1);
}

- (void)testPartialBackupUsesTheVerifiedCheckpointTimeForTheNextRetarget {
    BTBlock *seed = [self blockAtIndex:0];
    BTBlock *next = [BTBlock blockWithMessage:self.nextPeriodHeaders.firstObject];
    next.blockNo = seed.blockNo + BLOCK_DIFFICULTY_INTERVAL;
    // A single retained parent with a timespan that yields the target of the next real boundary.
    BTBlock *parent = [[BTBlock alloc] initWithBlockNo:next.blockNo - 1 blockHash:next.blockPrev blockRoot:nil
            blockVer:0 blockBits:seed.blockBits blockNonce:0 blockTime:seed.blockTime + 1303123
            blockPrev:seed.blockPrev isMain:YES];
    HeaderBatchChain *chain = [HeaderBatchChain new];
    chain.stored = [@{parent.blockHash:parent} mutableCopy];
    [chain setValue:parent forKey:@"lastBlock"];
    [chain setValue:nil forKey:@"spvCheckpoint"];
    XCTAssertEqual([chain relayedBlockHeadersForMainChain:@[next]], 0);
    [chain setValue:seed forKey:@"spvCheckpoint"];
    XCTAssertEqual([chain relayedBlocks:@[[self alternateTipAfter:parent]] registerMatches:nil], 0);
    XCTAssertEqual([chain relayedBlocks:@[next] registerMatches:nil], 1);
    XCTAssertEqual(chain.lastBlock, next);
}

- (void)testResumeRecordRequiresExactContiguousWalletHeaders {
    HeaderTestPeer *peer = [self startPeerAtHeight:977762];
    [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
    BTBlock *tip = [self blockAtIndex:2];
    NSData *record = [peer resumeRecordForBlock:tip];
    XCTAssertEqual(record.length, 100u);
    ResumeBlockProvider *db = [ResumeBlockProvider new];
    db.blocks = @[tip, [self blockAtIndex:1], [self blockAtIndex:0]];
    XCTAssertEqualObjects([BTPeer restoreHeaders:record provider:db], peer.verifiedHeaders);
    NSMutableData *damaged = record.mutableCopy;
    [damaged resetBytesInRange:NSMakeRange(36, 32)];
    XCTAssertNil([BTPeer restoreHeaders:damaged provider:db]);
    db.blocks = @[tip, [self blockAtIndex:0]];
    XCTAssertNil([BTPeer restoreHeaders:record provider:db]);
    BTBlock *invalid = [self blockAtIndex:1];
    [invalid setValue:@0 forKey:@"blockNonce"];
    db.blocks = @[tip, invalid, [self blockAtIndex:0]];
    XCTAssertNil([BTPeer restoreHeaders:record provider:db]);
    XCTAssertNil([peer resumeRecordForBlock:[self alternateTipAfter:[self blockAtIndex:1]]]);
}

- (void)testKnownBlockAnnouncementSkipsRefreshButStillRequestsTransactions {
    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    peer.walletChain = manager.blockChain;
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [peer setValue:[NSMutableOrderedSet orderedSet] forKey:@"knownTxHashes"];
    [peer setValue:[NSMutableArray array] forKey:@"invBlockHashes"];
    [peer sendFilterLoadMessage:NSData.data];
    NSData *txHash = [NSMutableData dataWithLength:32];
    NSMutableData *inv = [NSMutableData data];
    [inv appendVarInt:1];
    [inv appendUInt32:2];
    [inv appendData:[self blockAtIndex:1].blockHash]; // Already verified, below both tips.
    NSUInteger requests = peer.requests;
    [peer acceptMessage:inv type:MSG_INV];
    [self drainPeerLoop];
    XCTAssertFalse(peer.checkingMainnetHeaders);
    XCTAssertNil(peer.requestedBlocks);
    ((uint8_t *)inv.mutableBytes)[0] = 2;
    [inv appendUInt32:1];
    [inv appendData:txHash];
    [peer acceptMessage:inv type:MSG_INV];
    [self drainPeerLoop];
    XCTAssertFalse(peer.checkingMainnetHeaders);
    XCTAssertEqual(peer.requests, requests);
    XCTAssertEqualObjects(peer.requestedTx, @[txHash]);
    XCTAssertEqualObjects(peer.requestedBlocks, @[]);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
}

- (void)startRelayCheck:(HeaderTestPeer *)peer manager:(BTPeerManager *)manager {
    BTBlock *other = [self alternateTipAfter:manager.blockChain.lastBlock];
    XCTAssertFalse([manager verifyRelayedBlocks:@[other] fromPeer:peer]);
    [self drainPeerLoop];
    XCTAssertTrue(peer.checkingMainnetHeaders);
    XCTAssertGreaterThan(manager.blocksRemainingForSend.integerValue, 0);
}

- (void)preserveHeaderResumeRecord {
    NSString *key = @"bitheri.mainnet.verifiedHeaders.v1";
    NSData *saved = [NSUserDefaults.standardUserDefaults dataForKey:key];
    [self addTeardownBlock:^{ [NSUserDefaults.standardUserDefaults setObject:saved forKey:key]; }];
}

- (void)testTwoUnproductiveRelayChecksYieldToStandbyWithoutEvictingAddress {
    [self preserveHeaderResumeRecord];
    HeaderTestManager *manager = [ResumeTestManager new];
    manager.running = manager.alreadySynced = YES;
    HeaderTestChain *chain = [HeaderTestChain new];
    chain.lastBlock = [self blockAtIndex:1];
    manager.blockChain = (id)chain;
    NSData *proof = [self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(0, 2)]];
    HeaderTestPeer *active = [self startPeerAtHeight:fixtureHeight + 1];
    [active acceptMainnetHeaders:proof];
    HeaderTestPeer *standby = [self startPeerAtHeight:fixtureHeight + 1];
    [standby setValue:@2 forKey:@"peerAddress"];
    [standby acceptMainnetHeaders:proof];
    [[manager valueForKey:@"mutableConnectedPeers"] addObjectsFromArray:@[active, standby]];
    manager.downloadPeer = active;
    [active setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [self startRelayCheck:active manager:manager];
    [active acceptMainnetHeaders:proof];
    XCTAssertFalse(active.closed);
    [self startRelayCheck:active manager:manager];
    [active acceptMainnetHeaders:proof];
    XCTAssertTrue(active.closed);
    XCTAssertTrue(active.connectionInterrupted);
    XCTAssertFalse(active.connectionFailed);
    [manager peer:active disconnectedWithError:nil];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertTrue([[manager valueForKey:@"peerCooldown"] count] > 0);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
    XCTAssertTrue(standby.requestedMempool);
}

- (void)testStandbyChecksDoNotCountAndStrongerProofResetsRelayChecks {
    HeaderTestManager *manager = [self managerWithVerifiedTipAtIndex:1];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    NSData *proof = [self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(0, 2)]];
    [peer refreshMainnetHeadersAfterHeight:fixtureHeight + 1];
    [self drainPeerLoop];
    [peer acceptMainnetHeaders:proof];
    [self startRelayCheck:peer manager:manager];
    [peer acceptMainnetHeaders:proof];
    XCTAssertFalse(peer.closed);
    [self startRelayCheck:peer manager:manager];
    [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
    XCTAssertFalse(peer.closed);
    [self startRelayCheck:peer manager:manager];
    [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
    XCTAssertFalse(peer.closed);
    [self startRelayCheck:peer manager:manager];
    [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
    XCTAssertTrue(peer.closed);
    XCTAssertNil(manager.blocksRemainingForSend);
}

- (void)testReturningToPreviouslyVerifiedTipDoesNotResetRelayChecks {
    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [self startRelayCheck:peer manager:manager];
    [peer acceptMainnetHeaders:[self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(0, 2)]]];
    XCTAssertFalse(peer.closed);
    [self startRelayCheck:peer manager:manager];
    [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
    XCTAssertTrue(peer.closed);
}

- (HeaderTestManager *)managerDownloadingFrom:(BTBlock *)base {
    [self preserveHeaderResumeRecord];
    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    HeaderBatchChain *chain = [HeaderBatchChain new];
    chain.stored = [@{base.blockHash:base} mutableCopy];
    [chain setValue:base forKey:@"lastBlock"];
    manager.blockChain = peer.walletChain = chain;
    manager.downloadPeer = peer;
    manager.synchronizing = peer.synchronising = YES;
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    return manager;
}

- (void)testReplacementBranchBuildsFilterAfterRollingBackSpends {
    if (![self loadAddressesForWalletBatch]) return;
    BTBlock *ancestor = [self blockAtIndex:0];
    HeaderTestManager *manager = [self managerDownloadingFrom:ancestor];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    HeaderBatchChain *chain = (id)manager.blockChain;
    BTBlock *oldTip = [self alternateTipAfter:ancestor];
    chain.stored[oldTip.blockHash] = oldTip;
    [chain setValue:oldTip forKey:@"lastBlock"];
    [manager peerConnected:peer];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqual(chain.lastBlock, ancestor);
    XCTAssertEqual(manager.filterTip, ancestor);
    XCTAssertTrue(peer.synchronising);
    [peer disconnectPeer];
}

- (void)testSameDownloadResumesWithoutResettingProgressOrReplacingTimer {
    HeaderTestManager *manager = [self managerDownloadingFrom:[self blockAtIndex:0]];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    manager.alreadySynced = YES;
    NSNumber *before = @(NSDate.timeIntervalSinceReferenceDate - 10);
    [manager setValue:before forKey:@"lastSyncProgress"];
    [manager scheduleSyncTimeoutAfter:PROTOCOL_TIMEOUT];
    NSNumber *generation = [manager valueForKey:@"syncTimeoutGeneration"];
    [self startRelayCheck:peer manager:manager];
    XCTAssertFalse(peer.synchronising);
    [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
    [manager peerConnected:peer];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    [self drainPeerLoop];
    XCTAssertTrue(peer.synchronising);
    XCTAssertEqualObjects([manager valueForKey:@"lastSyncProgress"], before);
    XCTAssertEqualObjects([manager valueForKey:@"syncTimeoutGeneration"], generation);
    [peer disconnectPeer];
}

- (void)fireDownloadTimeout:(BTPeerManager *)manager {
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    [queue addOperationWithBlock:^{ [manager syncTimeout]; }];
    [queue waitUntilAllOperationsAreFinished];
}

- (void)testHistoricalProofLeavesTimeForTheResumedWalletBatch {
    if (![self loadAddressesForWalletBatch]) return;
    NSArray *history = self.historicalHeadersToCheckpoint;
    BTBlock *next = [BTBlock blockWithMessage:history.firstObject];
    BTBlock *base = [self historicalBaseBefore:next];
    HeaderTestManager *manager = [self managerDownloadingFrom:base];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    peer.delegate = manager;
    [manager setValue:@(NSDate.timeIntervalSinceReferenceDate - PROTOCOL_TIMEOUT - 1) forKey:@"lastSyncProgress"];

    // A restored wallet needs history, even though the live tip stays the same.
    XCTAssertFalse([manager verifyRelayedBlocks:@[next] fromPeer:peer]);
    [self drainPeerLoop];
    peer.headerTime += 18;
    [peer acceptMessage:[self wireHeaders:history] type:MSG_HEADERS];
    [self drainPeerLoop];
    XCTAssertTrue(peer.checkingMainnetHeaders);
    XCTAssertEqual(peer.lastVerifiedAdvance, 0);
    peer.headerTime += 10;
    [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    [self drainPeerLoop];
    XCTAssertTrue(peer.synchronising);
    [self fireDownloadTimeout:manager];
    XCTAssertFalse(peer.closed);
    [peer acceptMessage:[self wireHeaders:@[history.firstObject]] type:MSG_HEADERS];
    [self drainPeerLoop];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects(manager.blockChain.lastBlock.blockHash, next.blockHash);
    peer.delegate = nil;
    [peer disconnectPeer];
}

- (void)testReplayingVerifiedHistoryDoesNotExtendDownloadDeadline {
    NSArray *history = self.historicalHeadersToCheckpoint;
    BTBlock *base = [self historicalBaseBefore:[BTBlock blockWithMessage:history.firstObject]];
    HeaderTestManager *manager = [self managerDownloadingFrom:base];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    NSNumber *expired = @(NSDate.timeIntervalSinceReferenceDate - PROTOCOL_TIMEOUT - 1);
    [manager setValue:expired forKey:@"lastSyncProgress"];
    for (NSUInteger attempt = 0; attempt < 2; attempt++) {
        [peer refreshMainnetHeadersAfterHeight:base.blockNo fromHistoricalAncestor:base];
        [self drainPeerLoop];
        [peer acceptMessage:[self wireHeaders:history] type:MSG_HEADERS];
        [self drainPeerLoop];
        [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
        XCTAssertFalse(peer.closed || peer.checkingMainnetHeaders);
        if (!attempt) [peer setValue:expired forKey:@"lastVerifiedAdvance"];
    }
    [self fireDownloadTimeout:manager];
    XCTAssertTrue(peer.closed);
}

- (void)testStrongerProofExtendsDownloadDeadlineButReplayDoesNot {
    HeaderTestManager *manager = [self managerWithVerifiedTipAtIndex:1];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    manager.downloadPeer = peer;
    manager.synchronizing = YES;
    NSNumber *expired = @(NSDate.timeIntervalSinceReferenceDate - PROTOCOL_TIMEOUT - 1);
    [manager setValue:expired forKey:@"lastSyncProgress"];
    NSData *proof = [self wireHeaders:self.headers];
    [self startRelayCheck:peer manager:manager];
    [peer acceptMainnetHeaders:proof];
    [self fireDownloadTimeout:manager];
    XCTAssertFalse(peer.closed);

    // The wallet still has not saved a batch when the extra interval expires.
    [peer setValue:expired forKey:@"lastVerifiedAdvance"];
    [self startRelayCheck:peer manager:manager];
    [peer acceptMainnetHeaders:proof];
    XCTAssertFalse(peer.closed);
    [self fireDownloadTimeout:manager];
    XCTAssertTrue(peer.closed);
    XCTAssertTrue(peer.connectionFailed);
}

- (BOOL)loadAddressesForWalletBatch {
    XCTestExpectation *ready = [self expectationWithDescription:@"wallet addresses loaded"];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [BTAddressManager.instance initAddress];
        [ready fulfill];
    });
    [self waitForExpectationsWithTimeout:5 handler:nil];
    if (!BTAddressManager.instance.isReady) {
        XCTFail(@"Cannot check wallet progress before addresses are ready");
        return NO;
    }
    return YES;
}

- (void)testSavedWalletBatchResetsRelayChecksWithoutStrongerProof {
    if (![self loadAddressesForWalletBatch]) return;
    HeaderTestManager *manager = [self managerDownloadingFrom:[self blockAtIndex:0]];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    NSData *proof = [self wireHeaders:self.headers];
    [self startRelayCheck:peer manager:manager];
    [peer acceptMainnetHeaders:proof];
    XCTAssertFalse(peer.closed);
    [manager peer:peer relayedHeaders:@[[self blockAtIndex:1]]];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.blockChain.lastBlock.blockNo, fixtureHeight + 1);
    [self startRelayCheck:peer manager:manager];
    [peer acceptMainnetHeaders:proof];
    XCTAssertFalse(peer.closed);
    [self startRelayCheck:peer manager:manager];
    [peer acceptMainnetHeaders:proof];
    XCTAssertTrue(peer.closed);
}

- (void)testHandshakeAllowsSteadyProgressButRejectsLateFinalHeaders {
    for (NSNumber *delay in @[@29, @30]) {
        HeaderTestPeer *peer = [self startPeerAtHeight:fixtureHeight + 2];
        peer.headerTime += 29;
        [peer acceptMainnetHeaders:[self wireHeaders:@[self.headers.firstObject]]];
        peer.headerTime += delay.doubleValue;
        [peer acceptMainnetHeaders:[self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(1, 2)]]];
        XCTAssertEqual(peer.status, delay.intValue == 29 ? BTPeerStatusConnected : BTPeerStatusDisconnected);
        if (delay.intValue == 30) XCTAssertEqual(peer.versionLastBlock, 0u);
    }
}

- (void)testHeaderRetryCannotExtendIdleDeadlineOrAcceptLateSuccess {
    HeaderTestManager *manager = [self managerWithVerifiedTipAtIndex:1];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [self startRelayCheck:peer manager:manager];
    peer.headerTime += 20;
    [peer acceptMainnetHeaders:[self wireHeaders:@[]]];
    XCTAssertTrue(peer.checkingMainnetHeaders);
    peer.headerTime += 10;
    [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
    XCTAssertTrue(peer.closed);
    XCTAssertTrue(peer.connectionInterrupted);
    XCTAssertEqual(peer.versionLastBlock, fixtureHeight + 1);
    XCTAssertNil(manager.blocksRemainingForSend);
}

- (void)testTimeoutWhileCheckingDoesNotCreateDownloadProgress {
    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    manager.downloadPeer = peer;
    manager.synchronizing = YES;
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [self startRelayCheck:peer manager:manager];
    NSNumber *before = @(NSDate.timeIntervalSinceReferenceDate - PROTOCOL_TIMEOUT - 1);
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    [queue addOperationWithBlock:^{
        [manager setValue:before forKey:@"lastSyncProgress"];
        [manager syncTimeout];
    }];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertFalse(peer.closed);
    XCTAssertEqualObjects([manager valueForKey:@"lastSyncProgress"], before);
    [peer disconnectPeer];
}

- (void)testHistoricalProofNeedsSustainedProgressButCanExceedFiveMinutes {
    for (NSNumber *pageSize in @[@1, @200]) {
        HeaderTestPeer *peer = [self startPeerAtHeight:fixtureHeight + 2];
        [peer acceptMainnetHeaders:[self wireHeaders:self.headers]];
        [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
        BTBlock *ancestor = [self blockAtIndex:0];
        ancestor.blockNo -= 3000;
        [peer refreshMainnetHeadersAfterHeight:ancestor.blockNo fromHistoricalAncestor:ancestor];
        [self drainPeerLoop];
        NSData *hash = ancestor.blockHash;
        for (NSUInteger page = 0; page < 11; page++) {
            NSMutableArray *headers = [NSMutableArray array];
            for (NSUInteger i = 0; i < pageSize.unsignedIntegerValue; i++) {
                NSMutableData *raw = [NSMutableData dataWithLength:80];
                [raw replaceBytesInRange:NSMakeRange(4, 32) withBytes:hash.bytes];
                [headers addObject:raw];
                hash = raw.SHA256_2;
            }
            peer.headerTime += 29;
            [peer acceptMessage:[self wireHeaders:headers] type:MSG_HEADERS];
            [self drainPeerLoop];
            XCTAssertEqual(peer.closed, page == 10 && pageSize.intValue == 1);
        }
        [peer disconnectPeer];
    }
}

- (void)testSilentDownloadTimesOutOnPeerQueueDespiteAddressRelay {
    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    manager.downloadPeer = peer;
    manager.synchronizing = YES;
    [self keyValueObservingExpectationForObject:peer keyPath:@"closed" expectedValue:@YES];
    [[manager valueForKey:@"q"] addOperationWithBlock:^{
        [manager setValue:@([NSDate timeIntervalSinceReferenceDate] - PROTOCOL_TIMEOUT - 1) forKey:@"lastSyncProgress"];
        [manager scheduleSyncTimeoutAfter:0.01];
        [manager peer:peer relayedPeers:@[]];
    }];
    [self waitForExpectationsWithTimeout:2 handler:nil];
}

- (void)testOldTimeoutCannotCloseRestartedDownloadOnSamePeer {
    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    manager.downloadPeer = peer;
    manager.synchronizing = YES;
    XCTestExpectation *closed = [self keyValueObservingExpectationForObject:peer keyPath:@"closed" expectedValue:@YES];
    closed.inverted = YES;
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    [queue addOperationWithBlock:^{
        [manager scheduleSyncTimeoutAfter:0.01];
        [manager syncStopped:NO];
        manager.synchronizing = YES;
    }];
    [queue waitUntilAllOperationsAreFinished];
    [self waitForExpectationsWithTimeout:0.25 handler:nil];
}

- (DiscoveryTestManager *)managerForDownloadSwitchDuringSync:(BOOL)syncing {
    DiscoveryTestManager *manager = [DiscoveryTestManager new];
    [self isolatePeerCache];
    [self preserveHeaderResumeRecord];
    manager.pendingLimits = [NSMutableArray array]; // Control when the vacant slot is refilled.
    manager.running = YES;
    manager.alreadySynced = !syncing;
    HeaderBatchChain *chain = [HeaderBatchChain new];
    BTBlock *tip = [self blockAtIndex:0];
    chain.stored = [@{tip.blockHash:tip} mutableCopy];
    [chain setValue:tip forKey:@"lastBlock"];
    uint32_t index = syncing ? 1 : 0;
    HeaderTestPeer *old = [self startPeerAtHeight:fixtureHeight + index];
    [old acceptMainnetHeaders:[self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(0, index + 1)]]];
    manager.blockChain = old.walletChain = chain;
    [old setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    old.delegate = manager;
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:old];
    [BTPeerProvider.instance addPeers:@[old]];
    manager.downloadPeer = old;
    manager.synchronizing = old.synchronising = syncing;
    [self addTeardownBlock:^{
        [manager stop];
        [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
        [manager.pendingLimits removeAllObjects];
    }];
    return manager;
}

- (HeaderTestPeer *)switchToHigherPeer:(DiscoveryTestManager *)manager {
    HeaderTestPeer *next = [self startPeerAtHeight:fixtureHeight + 2];
    [next setValue:@2 forKey:@"peerAddress"];
    [next setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    next.walletChain = manager.blockChain;
    next.delegate = manager;
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:next];
    [next acceptMainnetHeaders:[self wireHeaders:self.headers]];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    [self drainPeerLoop];
    XCTAssertEqual(manager.downloadPeer, next);
    XCTAssertTrue(next.synchronising);
    return next;
}

- (void)testDownloadSwitchClosesIdlePeerAndAllowsFreshConnectionFromCache {
    DiscoveryTestManager *manager = [self managerForDownloadSwitchDuringSync:NO];
    HeaderTestPeer *old = (id)manager.downloadPeer;
    HeaderTestPeer *next = [self switchToHigherPeer:manager];
    XCTAssertTrue(old.closed);
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    [manager peer:old disconnectedWithError:nil];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertFalse([manager.connectedPeers containsObject:old]);
    manager.ordinarySeeds = @[]; // Read the isolated cache without DNS.
    BTPeer *cached = [manager localPeersWithMaxPeerCount:1].firstObject;
    XCTAssertEqualObjects(cached, old);
    if (!cached) return;

    XCTAssertEqual(cached.peerPort, old.peerPort);
    FeeTestPeer *retry = [[FeeTestPeer alloc] initWithAddress:cached.peerAddress port:cached.peerPort
                                                  timestamp:0 services:cached.peerServices];
    manager.localPeers = @[retry];
    void (^limit)(int) = manager.pendingLimits.firstObject;
    XCTAssertNotNil(limit);
    if (!limit) return;
    limit(2);
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(retry.status, BTPeerStatusConnecting);
    [manager peer:old disconnectedWithError:nil]; // A late close belongs to the old socket.
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual([manager.connectedPeers member:old], retry);
    [retry acceptMainnetHeaders:[self wireHeaders:self.headers]];
    [queue waitUntilAllOperationsAreFinished];
    XCTAssertEqual(retry.status, BTPeerStatusConnected);
    XCTAssertEqual(manager.downloadPeer, next);
    XCTAssertTrue(next.synchronising);
}

- (void)testOldAnnouncementsCannotBlockSendAfterDownloadSwitch {
    if (![self loadAddressesForWalletBatch]) return;
    DiscoveryTestManager *manager = [self managerForDownloadSwitchDuringSync:NO];
    HeaderTestPeer *old = (id)manager.downloadPeer;
    NSArray *blocks = @[[self blockAtIndex:1], [self blockAtIndex:2]];
    [old sendFilterLoadMessage:NSData.data];
    NSMutableData *inv = [NSMutableData data];
    [inv appendVarInt:blocks.count];
    for (BTBlock *block in blocks) {
        [inv appendUInt32:2];
        [inv appendData:block.blockHash];
    }
    [old acceptMessage:inv type:MSG_INV];
    [self drainPeerLoop];
    XCTAssertTrue(old.checkingMainnetHeaders);
    HeaderTestPeer *next = [self switchToHigherPeer:manager];
    XCTAssertTrue(old.closed);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @2);
    [manager peer:next relayedBlocks:blocks];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.lastBlockHeight, fixtureHeight + 2);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0); // Even before the close callback.
    [manager peer:old disconnectedWithError:nil];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects(BTPeerProvider.instance.getAllPeers, @[old]);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
}

- (void)testSwitchDuringSyncDiscardsLateBatchWithoutForgettingPreviousPeer {
    DiscoveryTestManager *manager = [self managerForDownloadSwitchDuringSync:YES];
    HeaderTestPeer *old = (id)manager.downloadPeer;
    NSMutableSet *relays = [NSMutableSet setWithObject:old];
    [[manager valueForKey:@"txRelays"] setObject:relays forKey:[NSMutableData dataWithLength:32]];
    HeaderTestPeer *next = [self switchToHigherPeer:manager];
    XCTAssertTrue(old.closed);
    NSNumber *timer = [manager valueForKey:@"syncTimeoutGeneration"];
    [manager peer:old relayedHeaders:@[[self blockAtIndex:1]]];
    [manager peer:old disconnectedWithError:nil];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqual(manager.blockChain.lastBlock.blockNo, fixtureHeight);
    XCTAssertEqual(manager.downloadPeer, next);
    XCTAssertTrue(next.synchronising);
    XCTAssertEqualObjects([manager valueForKey:@"syncTimeoutGeneration"], timer);
    XCTAssertFalse([manager.connectedPeers containsObject:old]);
    XCTAssertEqual(relays.count, 0u);
    XCTAssertEqualObjects(BTPeerProvider.instance.getAllPeers, @[old]);
}

- (void)testDownloadSwitchCannotMaskAProtocolFailureAlreadyInProgress {
    DiscoveryTestManager *manager = [self managerForDownloadSwitchDuringSync:NO];
    HeaderTestPeer *old = (id)manager.downloadPeer;
    // disconnectForFailure records the failure before closing the socket.
    [old setValue:@YES forKey:@"connectionFailed"];
    HeaderTestPeer *next = [self switchToHigherPeer:manager];
    [manager peer:old disconnectedWithError:nil];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqual(BTPeerProvider.instance.getAllPeers.count, 0u);
    XCTAssertEqual(manager.downloadPeer, next);
    XCTAssertFalse(next.closed);
}

- (void)testStandbyRefreshesOnceWhenHigherDownloadPeerLeaves {
    [self checkStandbyRefreshWithFirstFailure:NO];
}

- (void)testRetryNextStandbyWhenFirstRefreshFails {
    [self checkStandbyRefreshWithFirstFailure:YES];
}

- (void)checkStandbyRefreshWithFirstFailure:(BOOL)failFirst {
    HeaderTestPeer *ahead = [self startPeerAtHeight:977762];
    [ahead acceptMainnetHeaders:[self wireHeaders:self.headers]];
    [ahead setValue:@2 forKey:@"peerAddress"];
    HeaderTestPeer *standby = [self startPeerAtHeight:977761];
    [standby acceptMainnetHeaders:[self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(0, 2)]]];
    [standby setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    ResumeTestManager *manager = [ResumeTestManager new];
    HeaderTestChain *chain = [HeaderTestChain new];
    chain.lastBlock = [self blockAtIndex:1];
    manager.blockChain = (id)chain;
    manager.alreadySynced = YES;
    manager.running = YES;
    standby.delegate = manager;
    [[manager valueForKey:@"mutableConnectedPeers"] addObjectsFromArray:@[standby, ahead]];
    HeaderTestPeer *other = nil;
    if (failFirst) {
        other = [self startPeerAtHeight:977761];
        [other acceptMainnetHeaders:[self wireHeaders:[self.headers subarrayWithRange:NSMakeRange(0, 2)]]];
        [other setValue:@3 forKey:@"peerAddress"];
        [other setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
        other.delegate = manager;
        [[manager valueForKey:@"mutableConnectedPeers"] addObject:other];
    }
    [manager setValue:ahead forKey:@"downloadPeer"];
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);
    NSUInteger requests = standby.requests;
    [ahead disconnectPeer];
    [manager peer:ahead disconnectedWithError:nil];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    [self drainPeerLoop];
    if (failFirst) {
        HeaderTestPeer *failed = standby.checkingMainnetHeaders ? standby : other;
        standby = failed == standby ? other : standby;
        XCTAssertTrue(failed.checkingMainnetHeaders);
        XCTAssertFalse(standby.checkingMainnetHeaders);
        requests = standby.requests;
        [failed acceptMainnetHeaders:[self wireHeaders:@[]]];
        XCTAssertFalse(failed.closed);
        [failed acceptMainnetHeaders:[self wireHeaders:@[]]];
        XCTAssertTrue(failed.closed);
        XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);
        [manager peer:failed disconnectedWithError:nil];
        [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
        [self drainPeerLoop];
        [failed setValue:nil forKey:@"runLoop"];
    }
    XCTAssertTrue(standby.checkingMainnetHeaders);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);
    [standby acceptMainnetHeaders:[self wireHeaders:@[self.headers[1]]]];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    [self drainPeerLoop];
    XCTAssertEqual(standby.requests, requests + 1);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
    [standby setValue:nil forKey:@"runLoop"];
}

- (void)testLateDisconnectOnlyClearsRolesHeldByTheOldInstance {
    for (NSString *role in @[@"downloadPeer", @"refreshingStandby"]) {
        HeaderTestManager *manager = [self managerWithVerifiedTipAtIndex:1];
        manager.alreadySynced = YES;
        HeaderTestPeer *live = manager.connectedPeers.anyObject;
        HeaderTestPeer *old = [self startPeerAtHeight:977762];
        [old acceptMainnetHeaders:[self wireHeaders:self.headers]];
        [old disconnectPeer];
        XCTAssertEqualObjects(old, live);
        [manager setValue:old forKey:role];
        manager.synchronizing = manager.downloadPeer == old;
        XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);
        [manager peer:old disconnectedWithError:nil];
        [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
        XCTAssertNil([manager valueForKey:role]);
        XCTAssertFalse(manager.synchronizing);
        XCTAssertEqual(manager.connectedPeers.anyObject, live);
        XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
    }
}

- (void)testDisconnectedPeerWorkDoesNotPermanentlyBlockMatchingTip {
    HeaderTestPeer *ahead = [self startPeerAtHeight:977762];
    [ahead acceptMainnetHeaders:[self wireHeaders:self.headers]];
    [ahead disconnectPeer];
    HeaderTestManager *manager = [self managerWithVerifiedTipAtIndex:1];
    HeaderTestPeer *lagging = manager.connectedPeers.anyObject;
    HeaderTestChain *chain = (id)manager.blockChain;
    chain.lastBlock = [self blockAtIndex:0];
    XCTAssertTrue([manager prepareLocalChainForPeer:lagging]);
    XCTAssertTrue([manager verifyRelayedBlocks:@[[self blockAtIndex:1]] fromPeer:lagging]);
    chain.lastBlock = [self blockAtIndex:1];
    manager.running = YES;
    [manager peerConnected:lagging];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertTrue([manager hasLocalTipForPeer:lagging]);
    XCTAssertFalse(lagging.synchronising);
    XCTAssertFalse(lagging.closed);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
}

- (void)testWalletRequestsNextHeaderBatchOnlyAfterSavingThePreviousOne {
    [self checkWalletHeaderBatchStoppingDuringSave:NO];
}

- (void)testStopDuringHeaderSaveCommitsCurrentBatchWithoutRequestingAnother {
    [self checkWalletHeaderBatchStoppingDuringSave:YES];
}

- (void)checkWalletHeaderBatchStoppingDuringSave:(BOOL)stopDuringSave {
    XCTestExpectation *ready = [self expectationWithDescription:@"wallet addresses loaded"];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [BTAddressManager.instance initAddress];
        [ready fulfill];
    });
    [self waitForExpectationsWithTimeout:5 handler:nil];
    if (!BTAddressManager.instance.isReady) {
        XCTFail(@"Cannot check batch processing before wallet addresses are ready");
        return;
    }

    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    HeaderBatchChain *chain = [HeaderBatchChain new];
    BTBlock *base = [self blockAtIndex:0];
    chain.stored = [@{base.blockHash:base} mutableCopy];
    [chain setValue:base forKey:@"lastBlock"];
    manager.blockChain = chain;
    manager.downloadPeer = peer;
    peer.delegate = manager;
    peer.walletChain = chain;
    peer.synchronising = YES;
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    NSString *key = @"bitheri.mainnet.verifiedHeaders.v1";
    NSData *saved = [NSUserDefaults.standardUserDefaults dataForKey:key];
    queue.suspended = YES;
    @try {
        [peer sendGetHeadersMessageWithLocators:@[base.blockHash] andHashStop:nil];
        [self drainPeerLoop];
        NSUInteger requests = peer.requests;
        NSData *batch = [self wireHeaders:@[self.headers[1]]];
        [peer acceptMessage:batch type:MSG_HEADERS];
        [peer acceptMessage:batch type:MSG_HEADERS]; // unsolicited duplicate
        [self drainPeerLoop];
        XCTAssertEqual(peer.requests, requests);
        XCTAssertEqual(chain.lastBlock, base);
        XCTAssertEqual(queue.operationCount, 1u);
        XCTestExpectation *committed = [self expectationWithDescription:@"first batch saved"];
        // Keep the socket connected until the peer loop has handled any queued sends.
        if (stopDuringSave) chain.duringSave = ^{ [manager stop]; };
        [queue addOperationWithBlock:^{
            if (stopDuringSave) queue.suspended = YES;
            [committed fulfill];
        }];
        queue.suspended = NO;
        [self waitForExpectationsWithTimeout:5 handler:nil];
        [self drainPeerLoop];
        XCTAssertEqual(chain.lastBlock.blockNo, base.blockNo + 1);
        if (stopDuringSave) {
            XCTAssertFalse(manager.running);
            XCTAssertFalse(peer.closed);
            XCTAssertEqual(peer.requests, requests);
        } else {
            XCTAssertEqual(peer.requests, requests + 1);
            XCTAssertEqualObjects(peer.locators.firstObject, chain.lastBlock.blockHash);
        }
    } @finally {
        chain.duringSave = nil;
        queue.suspended = NO;
        [queue waitUntilAllOperationsAreFinished];
        peer.delegate = nil;
        [peer setValue:nil forKey:@"runLoop"];
        [NSUserDefaults.standardUserDefaults setObject:saved forKey:key];
    }
}

- (void)testLateHeadersCannotAdvanceFilteredWalletSync {
    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    HeaderBatchChain *chain = [HeaderBatchChain new];
    BTBlock *base = [self blockAtIndex:0];
    chain.stored = [@{base.blockHash:base} mutableCopy];
    [chain setValue:base forKey:@"lastBlock"];
    manager.blockChain = chain;
    manager.downloadPeer = peer;
    manager.alreadySynced = YES;
    [manager peer:peer relayedHeaders:@[[self blockAtIndex:1], [self blockAtIndex:2]]];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqual(chain.lastBlock, base);
    XCTAssertEqual(chain.stored.count, 1u);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @2);
}

- (void)testSendCheckDuringBlockAcceptance {
    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    BTBlock *tip = manager.blockChain.lastBlock;
    [peer awaitBlockAfterHeight:tip.blockNo - 1];
    XCTestExpectation *accepted = [self expectationWithDescription:@"block accepted"];
    [[manager valueForKey:@"q"] addOperationWithBlock:^{
        [peer recordAcceptedBlocks:@[tip] atHeight:tip.blockNo];
        [accepted fulfill];
    }];
    for (NSUInteger i = 0; i < 16; i++) {
        XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
    }
    [self waitForExpectations:@[accepted] timeout:3];
    XCTAssertEqual(peer.displayLastBlock, tip.blockNo);
}

- (void)testSendCheckDuringHeaderRefresh {
    HeaderTestManager *manager = [self managerWithVerifiedTipAtIndex:1];
    HeaderTestPeer *other = [self managerWithVerifiedTipAtIndex:1].connectedPeers.anyObject;
    [other setValue:@2 forKey:@"peerAddress"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:other];
    [other setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [other refreshMainnetHeadersAfterHeight:fixtureHeight + 1];
    [self drainPeerLoop];
    XCTAssertTrue(other.checkingMainnetHeaders);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);

    // A matching peer is checking an announcement one block beyond the wallet tip.
    NSData *proof = [self wireHeaders:self.headers];
    XCTestExpectation *checked = [self expectationWithDescription:@"send checked during refresh"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (NSUInteger i = 0; i < 16; i++) {
            XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);
        }
        [checked fulfill];
    });
    [other acceptMainnetHeaders:proof];
    [self waitForExpectations:@[checked] timeout:3];
    [other setValue:nil forKey:@"runLoop"];
    XCTAssertEqual(other.versionLastBlock, fixtureHeight + 2);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);
}

- (void)testSendCheckDuringPong {
    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    HeaderTestPeer *other = [self managerWithVerifiedLocalTip].connectedPeers.anyObject;
    [other setValue:@2 forKey:@"peerAddress"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:other];
    XCTAssertEqual(manager.connectedPeers.count, 2u);
    [other sendPingMessage];
    NSMutableData *pong = [NSMutableData data];
    [pong appendUInt64:[[other valueForKey:@"localNonce"] unsignedLongLongValue]];
    XCTestExpectation *updated = [self expectationWithDescription:@"peer latency updated"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [other acceptPongMessage:pong];
        [updated fulfill];
    });
    // Equal work lets the manager use latency to choose between the peers.
    for (NSUInteger i = 0; i < 16; i++) {
        XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
    }
    [self waitForExpectations:@[updated] timeout:3];
    XCTAssertEqual([[other valueForKey:@"startTime"] doubleValue], 0.0);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
}

- (void)testConnectedWhileLastPeerDisconnects {
    BTPeerManager *manager = [BTPeerManager new];
    manager.running = YES;
    [manager setValue:@YES forKey:@"connectionEstablished"];
    BTPeer *peer = [BTPeer new];
    [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
    XCTAssertTrue(manager.connected);

    // Keep the manager running so connected reads the peer while the socket closes.
    XCTestExpectation *closed = [self expectationWithDescription:@"peer disconnected"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [peer disconnectPeer];
        [closed fulfill];
    });
    for (NSUInteger i = 0; i < 32; i++) {
        if (!manager.connected) break;
    }
    [self waitForExpectations:@[closed] timeout:3];
    XCTAssertEqual(peer.status, BTPeerStatusDisconnected);
    XCTAssertFalse(manager.connected);
}

- (void)testConnectedStaysFalseDuringStopCleanup {
    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    [manager setValue:@YES forKey:@"connected"];
    XCTAssertTrue(manager.connected);

    NSOperationQueue *queue = [manager valueForKey:@"q"];
    queue.suspended = YES;
    [manager stop];
    XCTAssertFalse(manager.connected);

    // Read on a separate queue without waiting for the second reset in stop.
    XCTestExpectation *read = [self expectationWithDescription:@"connection check"];
    XCTestExpectation *cleanup = [self expectationWithDescription:@"peer cleanup"];
    [manager afterPendingPeerTasks:^{ [cleanup fulfill]; }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        XCTAssertFalse(manager.connected);
        [read fulfill];
    });
    queue.suspended = NO;
    [self waitForExpectations:@[read, cleanup] timeout:3];
    XCTAssertFalse(manager.connected);
    XCTAssertEqual(manager.connectedPeers.count, 0u);
}

- (void)testStopBlocksSendingBeforeQueuedDisconnect {
    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    queue.suspended = YES;
    @try {
        XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
        [manager stop];
        XCTAssertNil(manager.blocksRemainingForSend);
        manager.running = YES; // Restart requested while the old peer is still connected.
        XCTAssertNil(manager.blocksRemainingForSend);
    } @finally {
        queue.suspended = NO;
        [queue waitUntilAllOperationsAreFinished];
    }
    HeaderTestPeer *fresh = [self managerWithVerifiedLocalTip].connectedPeers.anyObject;
    [[manager valueForKey:@"mutableConnectedPeers"] removeAllObjects];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:fresh];
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
}

- (void)testStopCancelsLateHeaderProofEvenOnImmediateRestart {
    HeaderTestManager *manager = [HeaderTestManager new];
    manager.running = YES;
    HeaderTestPeer *peer = [self startPeerAtHeight:fixtureHeight + 2];
    NSUInteger requests = peer.requests;
    peer.delegate = manager;
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    queue.suspended = YES;
    @try {
        [manager stop];
        manager.running = YES; // Old handshakes still belong to the stopped session.
        [peer acceptMessage:[self wireHeaders:@[self.headers[0], self.headers[1]]] type:MSG_HEADERS];
        [self drainPeerLoop];
        XCTAssertFalse(peer.closed);
        XCTAssertEqual(peer.requests, requests);
    } @finally {
        queue.suspended = NO;
        [queue waitUntilAllOperationsAreFinished];
        peer.delegate = nil;
        [peer setValue:nil forKey:@"runLoop"];
    }
}

- (void)testStopSuppressesQueuedRequestsAndStalledOutput {
    HeaderTestManager *manager = [HeaderTestManager new];
    manager.running = YES;
    BTPeer *peer = [BTPeer new];
    peer.delegate = manager;
    [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
    StalledPeerOutput *stream = [StalledPeerOutput new];
    [peer setValue:stream forKey:@"outputStream"];
    NSMutableData *buffer = [NSMutableData data];
    [peer setValue:buffer forKey:@"outputBuffer"];
    NSOperationQueue *queue = [manager valueForKey:@"q"];
    queue.suspended = YES;
    @try {
        NSArray *hashes = @[[self blockAtIndex:0].blockHash];
        [peer sendGetBlocksMessageWithLocators:hashes andHashStop:nil];
        [self drainPeerLoop];
        XCTAssertEqual(stream.attempts, 1u);
        XCTAssertGreaterThan(buffer.length, 0u);
        [peer sendGetDataMessageWithTxHashes:@[] andBlockHashes:hashes];
        [peer sendGetHeadersMessageWithLocators:hashes andHashStop:nil];
        [manager stop];
        stream.result = 4096;
        [peer stream:stream handleEvent:NSStreamEventHasSpaceAvailable];
        [self drainPeerLoop];
        [self drainPeerLoop];
        XCTAssertEqual(peer.status, BTPeerStatusConnected);
        XCTAssertEqual(stream.attempts, 1u);
        XCTAssertEqual(buffer.length, 0u);
        XCTAssertEqualObjects([peer valueForKey:@"normalHeaderRequests"], @0);
    } @finally {
        [peer setValue:nil forKey:@"runLoop"];
        queue.suspended = NO;
        [queue waitUntilAllOperationsAreFinished];
        peer.delegate = nil;
    }
}

- (void)testPaymentAnnouncementAndWitnessRequestUseTheSameTxid {
    HeaderTestManager *manager = [HeaderTestManager new];
    manager.running = YES;
    PaymentTestPeer *peer = [[PaymentTestPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:8];
    peer.delegate = manager;
    [peer setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
    NSDictionary *timeouts = [manager valueForKey:@"publishTimeouts"];
    for (NSNumber *witness in @[@NO, @YES]) {
        BTTx *payment = [BTTx new];
        [payment addInputHash:[self blockAtIndex:1].blockRoot index:0 script:nil signature:@"51".hexToData sequence:UINT32_MAX];
        [payment addOutputScript:@"51".hexToData amount:10000];
        payment.isSegwitAddress = witness.boolValue;
        if (payment.isSegwitAddress) payment.witnesses = [NSMutableArray arrayWithObject:@"01012a".hexToData];
        payment.txHash = payment.toSegwitTxHashData.SHA256_2;
        [manager valueForKey:@"publishedTx"][payment.txHash] = payment;
        [manager announceTransaction:payment];
        NSMutableData *inv = [NSMutableData data];
        [inv appendVarInt:1];
        [inv appendUInt32:1];
        [inv appendData:payment.txHash];
        XCTAssertEqualObjects(peer.command, MSG_INV);
        XCTAssertEqualObjects(peer.payload, inv);
        XCTAssertNotNil(timeouts[payment.txHash]);
        [peer sendGetDataMessageWithTxHashes:@[payment.txHash] andBlockHashes:@[]];
        XCTAssertEqualObjects(peer.command, MSG_GETDATA);
        NSMutableData *request = [NSMutableData data];
        [request appendVarInt:1];
        [request appendUInt32:0x40000001];
        [request appendData:payment.txHash];
        XCTAssertEqualObjects(peer.payload, request);
        [peer acceptGetDataMessage:witness.boolValue ? request : inv];
        [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
        XCTAssertEqualObjects(peer.command, MSG_TX);
        XCTAssertEqualObjects(peer.payload, payment.toData);
        XCTAssertNil(timeouts[payment.txHash]);
    }
}

- (void)testPublishTimeoutOnlyDisconnectsOriginalLiveSockets {
    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    HeaderTestPeer *old = manager.connectedPeers.anyObject;
    HeaderTestPeer *live = [[HeaderTestPeer alloc] initWithAddress:2 port:8333 timestamp:0 services:0];
    [live setValue:@(BTPeerStatusConnected) forKey:@"status"];
    HeaderTestPeer *joining = [[HeaderTestPeer alloc] initWithAddress:3 port:8333 timestamp:0 services:0];
    [joining setValue:@(BTPeerStatusConnecting) forKey:@"status"];
    NSMutableSet *peers = [manager valueForKey:@"mutableConnectedPeers"];
    [peers addObjectsFromArray:@[live, joining]];
    BTTx *tx = [BTTx new];
    tx.txHash = [self blockAtIndex:1].blockRoot;
    [manager valueForKey:@"publishedTx"][tx.txHash] = tx;
    NSDictionary *timeouts = [manager valueForKey:@"publishTimeouts"];
    [manager announceTransaction:tx];
    NSHashTable *first = timeouts[tx.txHash];
    XCTAssertEqual(first.count, 2u);
    XCTAssertEqualObjects(live.announcedHash, tx.txHash);
    XCTAssertNil(joining.announcedHash);
    [manager announceTransaction:tx];
    [manager expireAnnouncement:tx.txHash participants:first];
    XCTAssertFalse(live.closed);
    HeaderTestPeer *replacement = [self managerWithVerifiedLocalTip].connectedPeers.anyObject;
    XCTAssertEqualObjects(old, replacement);
    [peers removeObject:old];
    [peers addObject:replacement];
    [joining setValue:@(BTPeerStatusConnected) forKey:@"status"];
    [manager expireAnnouncement:tx.txHash participants:timeouts[tx.txHash]];
    XCTAssertTrue(live.closed);
    XCTAssertFalse(old.closed);
    XCTAssertFalse(replacement.closed);
    XCTAssertFalse(joining.closed);
    XCTAssertEqual(timeouts.count, 0u);
    XCTAssertEqual([manager valueForKey:@"publishedTx"][tx.txHash], tx);
}

- (void)testConfirmedTransactionsCancelQueuedTimeoutsForSingleAndBatchedBlocks {
    // Single-block confirmation also updates the wallet's addresses.
    XCTestExpectation *ready = [self expectationWithDescription:@"wallet addresses initialized"];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [[BTAddressManager instance] initAddress];
        [ready fulfill];
    });
    [self waitForExpectationsWithTimeout:5 handler:nil];
    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    NSDictionary *timeouts = [manager valueForKey:@"publishTimeouts"];
    for (NSNumber *batch in @[@NO, @YES]) {
        BTBlock *block = [self blockAtIndex:1];
        [block setValue:@1 forKey:@"totalTransactions"];
        [block setValue:@"01".hexToData forKey:@"flags"];
        [block setValue:block.blockRoot forKey:@"hashes"];
        BTTx *tx = [BTTx new];
        tx.txHash = block.blockRoot;
        [manager valueForKey:@"publishedTx"][tx.txHash] = tx;
        [manager announceTransaction:tx];
        NSHashTable *attempt = timeouts[tx.txHash];
        XCTAssertNotNil(attempt);
        if (batch.boolValue) [manager removeConfirmedTransactionsInBlocks:@[[self blockAtIndex:0], block]];
        else [manager setBlockHeight:block.blockNo forTxHashes:block.txHashes];
        XCTAssertNil(timeouts[tx.txHash]);
        XCTAssertNil([manager valueForKey:@"publishedTx"][tx.txHash]);
        [manager expireAnnouncement:tx.txHash participants:attempt];
        [manager announceTransaction:tx]; // An announcement queued before confirmation.
        XCTAssertFalse(peer.closed);
        XCTAssertEqual(timeouts.count, 0u);
    }
}

- (void)testPendingProofAfterSigningDoesNotBlockPublication {
    HeaderTestManager *manager = [self managerWithVerifiedLocalTip];
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
    BTTx *tx = [BTTx transactionWithMessage:@"01000000015500000000000000000000000000000000000000000000000000000000000000000000000151ffffffff011027000000000000015100000000".hexToData];
    XCTAssertTrue(tx.isSigned);
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [peer refreshMainnetHeadersAfterHeight:manager.lastBlockHeight];
    XCTAssertGreaterThan(manager.blocksRemainingForSend.integerValue, 0);
    XCTestExpectation *published = [self expectationWithDescription:@"signed transaction accepted locally"];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [[BTAddressManager instance] initAddress];
        [manager publishTransaction:tx completion:^(NSError *error) {
            XCTAssertNil(error);
            XCTAssertEqual([manager valueForKey:@"publishedTx"][tx.txHash], tx);
            [published fulfill];
        }];
    });
    [self waitForExpectationsWithTimeout:5 handler:nil];
}

- (void)testRestoredTipWaitsForPeerToProveItsHash {
    HeaderTestManager *manager = [self managerWithVerifiedTipAtIndex:1];
    HeaderTestChain *chain = (id)manager.blockChain;
    HeaderTestPeer *peer = manager.connectedPeers.anyObject;
    chain.ancestor = chain.lastBlock;
    chain.lastBlock = [self alternateTipAfter:chain.ancestor];
    XCTAssertFalse([manager hasLocalTipForPeer:peer]);
    XCTAssertFalse([manager prepareLocalChainForPeer:peer]);
    XCTAssertEqual(chain.lastBlock.blockNo, 977762u);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);

    // Even an announcement of the exact local tip still needs a header proof.
    chain.lastBlock = [self blockAtIndex:2];
    peer.walletChain = manager.blockChain;
    manager.running = YES;
    manager.alreadySynced = YES;
    peer.delegate = manager;
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [peer setValue:[NSMutableOrderedSet orderedSet] forKey:@"knownTxHashes"];
    [peer setValue:[NSMutableArray array] forKey:@"invBlockHashes"];
    [peer sendFilterLoadMessage:NSData.data];
    NSMutableData *inv = [NSMutableData data];
    [inv appendVarInt:1];
    [inv appendUInt32:2];
    [inv appendData:chain.lastBlock.blockHash];
    [peer acceptMessage:inv type:MSG_INV];
    [self drainPeerLoop];
    [self drainPeerLoop];
    XCTAssertTrue(peer.checkingMainnetHeaders);
    [peer acceptMessage:[self wireHeaders:self.headers] type:MSG_HEADERS];
    [self drainPeerLoop];
    [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);
}

- (void)testSignedInputWithoutTransactionHashReportsAnError {
    BTTx *tx = [BTTx new];
    [tx addInputHash:[NSMutableData dataWithLength:32] index:0 script:nil signature:@"51".hexToData sequence:UINT32_MAX];
    XCTAssertTrue(tx.isSigned);
    XCTAssertNil(tx.txHash);
    __block NSError *result = nil;
    BTPeerManager *manager = [BTPeerManager new];
    [manager publishTransaction:tx completion:^(NSError *error) { result = error; }];
    XCTAssertEqualObjects(result.domain, @"bitheri");
    XCTAssertEqual(result.code, 401);
}

- (void)testInputOwnershipLookupDistinguishesMissingOutputsFromReadErrors {
    FMDatabase *db = [FMDatabase databaseWithPath:@":memory:"];
    XCTAssertTrue([db open]);
    BTTx *tx = [BTTx new];
    NSData *prev = [NSMutableData dataWithLength:32];
    [tx addInputHash:prev index:0 script:nil signature:nil sequence:UINT32_MAX];
    BTTxProvider *provider = [BTTxProvider new];
    XCTAssertNil([provider getInAddresses:tx inDatabase:db]);
    XCTAssertTrue([db executeUpdate:@"create table outs(tx_hash text,out_sn integer,out_address text)"]);
    XCTAssertEqualObjects([provider getInAddresses:tx inDatabase:db], @[]);
    XCTAssertTrue(([db executeUpdate:@"insert into outs values(?,0,'owner')", [NSString base58WithData:prev]]));
    XCTAssertEqualObjects([provider getInAddresses:tx inDatabase:db], @[@"owner"]);
    [db close];
}

- (void)testOutgoingWriteFailureStopsPublication {
    BTTx *tx = [BTTx transactionWithMessage:@"01000000010100000000000000000000000000000000000000000000000000000000000000000000000151ffffffff011027000000000000015100000000".hexToData];
    XCTAssertTrue(tx.isSigned);
    ((BTOut *)tx.outs.firstObject).hdAccountId = 1;
    BTPeerManager *manager = [self managerWithVerifiedLocalTip];
    XCTestExpectation *finished = [self expectationWithDescription:@"outgoing transaction rejected"];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [[BTAddressManager instance] initAddress];
        FMDatabaseQueue *dbQueue = [BTDatabaseManager instance].getTxDbQueue;
        NSString *trigger = [NSString stringWithFormat:@"create temp trigger fail_test_send before insert on txs "
                              "when new.tx_hash='%@' begin select raise(abort,'test write failure'); end",
                              [NSString base58WithData:tx.txHash]];
        __block BOOL installed = NO;
        [dbQueue inDatabase:^(FMDatabase *db) { installed = [db executeUpdate:trigger]; }];
        XCTAssertTrue(installed);
        if (installed) {
            @try {
                __block NSError *result = nil;
                [manager publishTransaction:tx completion:^(NSError *error) { result = error; }];
                XCTAssertEqualObjects(result.domain, @"bitheri");
                XCTAssertEqual(result.code, ERR_TX_WRITE_FAILED);
                XCTAssertNil([manager valueForKey:@"publishedTx"][tx.txHash]);
                XCTAssertFalse([[BTTxProvider instance] isExist:tx.txHash]);
            } @finally {
                [dbQueue inDatabase:^(FMDatabase *db) { [db executeUpdate:@"drop trigger fail_test_send"]; }];
            }
        }
        [finished fulfill];
    });
    [self waitForExpectationsWithTimeout:5 handler:nil];
}

- (void)testInventoryCrossingAHeaderReplyKeepsSendPending {
    HeaderTestPeer *peer = [self startPeerAtHeight:977761];
    NSArray *prefix = [self.headers subarrayWithRange:NSMakeRange(0, 2)];
    [peer acceptMainnetHeaders:[self wireHeaders:prefix]];
    [peer setValue:NSRunLoop.currentRunLoop forKey:@"runLoop"];
    [peer setValue:[NSMutableArray array] forKey:@"invBlockHashes"];
    [peer setValue:[NSMutableOrderedSet orderedSet] forKey:@"knownTxHashes"];
    [peer sendFilterLoadMessage:[NSData data]];
    HeaderTestChain *chain = [HeaderTestChain new];
    chain.lastBlock = [self blockAtIndex:1];
    HeaderTestManager *manager = [HeaderTestManager new];
    manager.running = YES;
    manager.blockChain = (id)chain;
    [[manager valueForKey:@"mutableConnectedPeers"] addObject:peer];
    [peer refreshMainnetHeadersAfterHeight:chain.lastBlock.blockNo];
    [self drainPeerLoop];
    NSUInteger requests = peer.requests;
    NSMutableData *inv = [NSMutableData data];
    [inv appendVarInt:1];
    [inv appendUInt32:2];
    [inv appendData:[self blockAtIndex:2].blockHash];
    [peer acceptMessage:inv type:MSG_INV];
    [peer acceptMessage:[self wireHeaders:prefix] type:MSG_HEADERS];
    [self drainPeerLoop];
    XCTAssertTrue(peer.checkingMainnetHeaders);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);
    XCTAssertEqual(peer.requests, requests + 1);
    [peer acceptMessage:inv type:MSG_INV];
    [peer acceptMessage:[self wireHeaders:self.headers] type:MSG_HEADERS];
    [self drainPeerLoop];
    XCTAssertFalse(peer.checkingMainnetHeaders);
    XCTAssertFalse(peer.closed);
    XCTAssertEqual(peer.versionLastBlock, 977762u);
    XCTAssertEqual(peer.requests, requests + 1);
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);
    chain.lastBlock = [self blockAtIndex:2];
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @0);

    // A fresh response that still omits the advertised block cannot release the send gate.
    [peer refreshMainnetHeadersAfterHeight:chain.lastBlock.blockNo];
    [self drainPeerLoop];
    requests = peer.requests;
    [inv replaceBytesInRange:NSMakeRange(inv.length - 32, 32) withBytes:[self alternateTipAfter:chain.lastBlock].blockHash.bytes];
    [peer acceptMessage:inv type:MSG_INV];
    [peer acceptMessage:[self wireHeaders:self.headers] type:MSG_HEADERS];
    [self drainPeerLoop];
    XCTAssertEqualObjects(manager.blocksRemainingForSend, @1);
    [peer acceptMessage:[self wireHeaders:self.headers] type:MSG_HEADERS];
    [self drainPeerLoop];
    XCTAssertTrue(peer.closed);
    XCTAssertEqual(peer.requests, requests + 1);
    XCTAssertNil(manager.blocksRemainingForSend);
}

- (void)testLiveBlockRegistersWalletReceiptsBeforeSavingTip {
    HeaderBatchChain *chain = [HeaderBatchChain new];
    BTBlock *base = [self blockAtIndex:0], *next = [self blockAtIndex:1];
    chain.stored = [@{base.blockHash:base} mutableCopy];
    [chain setValue:base forKey:@"lastBlock"];
    for (NSNumber *canRegister in @[@NO, @YES]) {
        __block BOOL completed = NO;
        [chain relayedBlock:next registerMatches:^BOOL(BTBlock *block) {
            XCTAssertEqual(chain.lastBlock, base);
            XCTAssertNil([chain getBlock:block.blockHash]);
            return canRegister.boolValue;
        } withResult:^(BTBlock *block, NSInteger result) {
            XCTAssertEqual(result, canRegister.boolValue ? 1 : -1);
            XCTAssertEqual(chain.lastBlock, canRegister.boolValue ? next : base);
            completed = YES;
        }];
        XCTAssertTrue(completed);
    }
}

- (void)withMonitoredAccountSynced:(BOOL)synced run:(void (^)(BTAddressManager *, BTHDAccount *, FMDatabaseQueue *))test {
    if (![self loadAddressesForWalletBatch]) return;
    [self withTestHDAccountOnDisk:YES run:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        [account supplyEnoughKeys:synced];
        BTAddressManager *wallet = [BTAddressManager new];
        wallet.hdAccountMonitored = account;
        wallet.isReady = YES;
        test(wallet, account, queue);
    }];
}

- (NSData *)receiptTo:(NSString *)first and:(NSString *)second outputs:(unsigned)count {
    BTTx *tx = [BTTx new];
    [tx addInputHash:@"7a".hexToData.SHA256_2 index:count script:nil signature:@"51".hexToData sequence:UINT32_MAX];
    for (unsigned i = 2; i < count; i++) {
        [tx addOutputAddress:@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa" amount:1000];
    }
    [tx addOutputAddress:first amount:11000];
    [tx addOutputAddress:second amount:3000];
    return tx.toData;
}

- (BTTx *)historyForReceipt:(NSData *)wire spentIndex:(unsigned)index {
    BTTx *tx = [BTTx transactionWithMessage:wire];
    tx.blockNo = 100;
    for (BTOut *out in tx.outs) out.outStatus = reloadUnspent;
    BTOut *spentOut = [tx getOut:index];
    NSDictionary *details = @{@"value": @(spentOut.outValue), @"script_hex": [NSString hexWithData:spentOut.outScript],
                              @"is_spent": @YES};
    BTOut *reported = [[BTOut alloc] initWithTx:tx blockchairJsonObject:details];
    reported.outSn = index;
    tx.outs[index] = reported;
    return tx;
}

- (void)testMonitoredReceiptsKeepOriginalIndexesAndNotifyOnce {
    [self withMonitoredAccountSynced:YES run:^(BTAddressManager *wallet, BTHDAccount *account, FMDatabaseQueue *queue) {
        NSString *first = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:0].address;
        NSString *second = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:1].address;
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        NSMutableArray *deltas = [NSMutableArray array];
        id observer = [center addObserverForName:BitherBalanceChangedNotification object:nil queue:nil
                usingBlock:^(NSNotification *note) {
            NSArray *info = note.object;
            if ([info.firstObject isEqual:kHDAccountMonitoredPlaceHolder]) [deltas addObject:info[1]];
        }];
        @try {
            uint64_t total = 0;
            for (NSNumber *size in @[@5, @6, @100]) {
                unsigned count = size.unsignedIntValue;
                NSData *wire = [self receiptTo:first and:second outputs:count];
                BTTx *receipt = [BTTx transactionWithMessage:wire];
                XCTAssertTrue([wallet registerTx:receipt withTxNotificationType:txReceive confirmed:NO]);
                BTTx *stored = [BTTxProvider.instance getTxDetailByTxHash:receipt.txHash];
                XCTAssertEqual(stored.outs.count, count > COMPRESS_OUT_NUM ? 2u : count);
                XCTAssertEqualObjects([stored getOut:count - 2].outAddress, first);
                XCTAssertEqualObjects([stored getOut:count - 1].outAddress, second);
                total += 14000;
                XCTAssertEqual(account.balance, total);
                XCTAssertTrue([wallet registerTx:[BTTx transactionWithMessage:wire] withTxNotificationType:txReceive confirmed:YES]);
                [BTTxProvider.instance confirmTx:@[receipt.txHash] withBlockNo:100];
                XCTAssertEqual([BTHDAccountAddressProvider.instance getHDAccountConfirmedBalance:1], total);
                XCTAssertEqualObjects(deltas, @[@14000]);
                [deltas removeAllObjects];
            }
        } @finally {
            [center removeObserver:observer];
        }
    }];
}

- (void)testMonitoredReplayCompletesOldHistoryWithoutRestoringSpentOutputs {
    for (NSNumber *sameAccount in @[@NO, @YES]) {
        [self withMonitoredAccountSynced:YES run:^(BTAddressManager *wallet, BTHDAccount *account, FMDatabaseQueue *queue) {
            NSString *first = sameAccount.boolValue ? [account addressForPath:EXTERNAL_ROOT_PATH atIndex:0].address
                                                   : @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
            if (!sameAccount.boolValue) [wallet.addressesSet addObject:first];
            NSString *second = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:1].address;
            NSData *wire = [self receiptTo:first and:second outputs:6];
            BTTx *history = [self historyForReceipt:wire spentIndex:4];
            BTTxProvider *provider = BTTxProvider.instance;
            [provider addTxs:[wallet compressTxsForApi:@[history] andAddress:first]];
            XCTAssertNil([provider getOutByTxHash:history.txHash andOutSn:5]);
            [queue close]; // Reopen a partial history with no spending transaction.
            for (int pass = 0; pass < 2; pass++) {
                XCTAssertTrue([wallet registerTx:[BTTx transactionWithMessage:wire] withTxNotificationType:txReceive confirmed:YES]);
                XCTAssertEqual([provider getOutByTxHash:history.txHash andOutSn:4].outStatus, reloadSpent);
                XCTAssertEqualObjects([provider getOutByTxHash:history.txHash andOutSn:5].outAddress, second);
                XCTAssertEqual([provider getConfirmedBalanceWithAddress:first], 0u);
                XCTAssertEqual(account.balance, 3000u);
            }
        }];
    }
}

- (void)testUncompressedLegacyReceiptDoesNotFreezeAnInferredSpend {
    [self withMonitoredAccountSynced:YES run:^(BTAddressManager *wallet, BTHDAccount *account, FMDatabaseQueue *queue) {
        NSString *mine = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:0].address;
        NSString *other = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
        [wallet.addressesSet addObject:other];
        NSData *wire = [self receiptTo:mine and:other outputs:5];
        BTTx *history = [BTTx transactionWithMessage:wire];
        history.blockNo = 100;
        NSDictionary *details = @{@"value": @11000, @"script_hex": [NSString hexWithData:[history getOut:3].outScript]};
        BTOut *out = [[BTOut alloc] initWithTx:history outDict:details unspentOutAddress:other];
        out.outSn = 3;
        history.outs[3] = out;
        XCTAssertEqual(out.outStatus, reloadSpent);
        // A pre-import address page has no account ID and no explicit spent_by_tx.
        [BTTxProvider.instance addTxs:@[history]];
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue([db executeUpdate:@"update outs set hd_account_id=null"]);
        }];
        [queue close];
        XCTAssertTrue([wallet registerTx:[BTTx transactionWithMessage:wire] withTxNotificationType:txReceive confirmed:YES]);
        XCTAssertEqual([BTTxProvider.instance getOutByTxHash:history.txHash andOutSn:3].outStatus, unspent);
        XCTAssertEqual(account.balance, 11000u);
    }];
}

- (void)testMonitoredHistoryUsesOriginalOutputNumbersAndExplicitSpends {
    [self withMonitoredAccountSynced:YES run:^(BTAddressManager *wallet, BTHDAccount *account, FMDatabaseQueue *queue) {
        NSString *mine = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:0].address;
        NSString *other = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
        NSData *wire = [self receiptTo:mine and:mine outputs:6];
        BTTx *receipt = [BTTx transactionWithMessage:wire];
        XCTAssertTrue([wallet registerTx:receipt withTxNotificationType:txReceive confirmed:YES]);
        [BTTxProvider.instance confirmTx:@[receipt.txHash] withBlockNo:100];
        // Four imported outputs, but only two monitored outputs in the database.
        BTTx *page = [self historyForReceipt:wire spentIndex:3];
        [BTTxProvider.instance addTxs:[wallet compressTxsForApi:@[page] andAddress:other]];
        XCTAssertEqual([BTTxProvider.instance getOutByTxHash:receipt.txHash andOutSn:3].outStatus, reloadSpent);
        XCTAssertEqual(account.balance, 14000u);

        // The same HD address can subsequently be imported as a standalone address.
        [wallet.addressesSet addObject:mine];
        page = [self historyForReceipt:wire spentIndex:4];
        BTAddress *address = [BTAddress new];
        [address setValue:mine forKey:@"address"];
        XCTAssertTrue([address initTxs:[wallet compressTxsForApi:@[page] andAddress:mine]]);
        XCTAssertEqual([BTTxProvider.instance getConfirmedBalanceWithAddress:mine], 3000u);
        XCTAssertEqual(account.balance, 3000u);
    }];
}

- (void)testMonitoredHistoryOutsideRemainingUTXOsDoesNotAdvanceChange {
    [self withMonitoredAccountSynced:YES run:^(BTAddressManager *wallet, BTHDAccount *account, FMDatabaseQueue *queue) {
        NSString *last = [account addressForPath:INTERNAL_ROOT_PATH atIndex:99].address;
        NSString *other = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
        [wallet.addressesSet addObject:other];
        NSData *wire = [self receiptTo:last and:other outputs:6];
        BTTx *page = [self historyForReceipt:wire spentIndex:4];
        BTTxProvider *provider = BTTxProvider.instance;
        [provider addTxs:[wallet compressTxsForApi:@[page] andAddress:other]];
        XCTAssertTrue([wallet registerTx:[BTTx transactionWithMessage:wire] withTxNotificationType:txReceive confirmed:YES]);
        XCTAssertEqual([provider getOutByTxHash:page.txHash andOutSn:4].outStatus, reloadSpent);
        XCTAssertNotNil([account getNewChangeAddressForPathType:INTERNAL_ROOT_PATH]);
        XCTAssertEqual([provider getConfirmedBalanceWithAddress:other], 3000u);
        XCTAssertEqual(account.balance, 0u);
    }];
}

- (void)testStandaloneHistoryRefreshesMonitoredBalanceAfterPartialReplay {
    [self withMonitoredAccountSynced:YES run:^(BTAddressManager *wallet, BTHDAccount *account, FMDatabaseQueue *queue) {
        NSString *first = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:0].address;
        NSString *shared = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:1].address;
        NSData *wire = [self receiptTo:first and:shared outputs:6];
        // The old history page stored only the second receipt. A peer fills the gap after restart.
        BTTx *old = [BTTx transactionWithMessage:wire];
        old.blockNo = 100;
        for (BTOut *out in old.outs) out.outStatus = reloadUnspent;
        XCTAssertTrue([account initTxs:[wallet compressTxsForApi:@[old] andAddress:shared]]);
        XCTAssertEqual(account.balance, 3000u);
        XCTAssertNil([BTTxProvider.instance getOutByTxHash:old.txHash andOutSn:4]);
        [queue close];
        XCTAssertTrue([wallet registerTx:[BTTx transactionWithMessage:wire] withTxNotificationType:txReceive confirmed:YES]);
        XCTAssertEqual(account.balance, 14000u);

        [wallet.addressesSet addObject:shared];
        BTAddress *address = [BTAddress new];
        [address setValue:shared forKey:@"address"];
        BTTx *page = [self historyForReceipt:wire spentIndex:4];
        XCTAssertTrue([address initTxs:[wallet compressTxsForApi:@[page] andAddress:shared]]);
        XCTAssertEqual(address.balance, 3000u);
        XCTAssertEqual([BTHDAccountAddressProvider.instance getHDAccountConfirmedBalance:1], 3000u);
        XCTAssertEqual(account.balance, 3000u);
        XCTAssertTrue([wallet registerTx:[BTTx transactionWithMessage:wire] withTxNotificationType:txReceive confirmed:YES]);
        XCTAssertEqual(account.balance, 3000u);
        XCTAssertEqual([BTTxProvider.instance getOutByTxHash:old.txHash andOutSn:4].outStatus, reloadSpent);
    }];
}

- (void)testSharedAddressSpendOutsideHistoryKeepsChangeAvailable {
    for (NSNumber *hdImport in @[@NO, @YES]) {
        [self withMonitoredAccountSynced:YES run:^(BTAddressManager *wallet, BTHDAccount *account, FMDatabaseQueue *queue) {
            NSString *last = [account addressForPath:INTERNAL_ROOT_PATH atIndex:99].address;
            NSString *shared = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:1].address;
            [wallet.addressesSet addObject:shared];
            BTTx *fund = [BTTx new];
            fund.txHash = @"19".hexToData.SHA256_2;
            fund.blockNo = 80;
            [fund addOutputAddress:[account addressForPath:EXTERNAL_ROOT_PATH atIndex:0].address amount:100000];
            [BTHDAccountAddressProvider.instance updateOutHDAccountId:fund];
            XCTAssertTrue([BTTxProvider.instance saveTransaction:fund]);
            NSString *change = [account getNewChangeAddressForPathType:INTERNAL_ROOT_PATH];
            XCTAssertNotNil(change);

            NSData *wire = [self receiptTo:last and:shared outputs:6];
            BTTx *page = [self historyForReceipt:wire spentIndex:4];
            NSArray *history = [wallet compressTxsForApi:@[page] andAddress:shared];
            if (hdImport.boolValue) {
                XCTAssertTrue([account initTxs:history]);
            } else {
                BTAddress *address = [BTAddress new];
                [address setValue:shared forKey:@"address"];
                XCTAssertTrue([address initTxs:history]);
            }
            [queue close];
            XCTAssertTrue([wallet registerTx:[BTTx transactionWithMessage:wire] withTxNotificationType:txReceive confirmed:YES]);
            XCTAssertEqual([BTHDAccountAddressProvider.instance getHDAccountConfirmedBalance:1], 103000u);
            XCTAssertEqualObjects([account getNewChangeAddressForPathType:INTERNAL_ROOT_PATH], change);
            NSError *error = nil;
            BTTx *payment = [account newTxToAddress:@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa" withAmount:20000
                                           pathType:INTERNAL_ROOT_PATH dynamicFeeBase:1000 andError:&error];
            XCTAssertNotNil(payment, @"HD import %@, error %@", hdImport, error);
        }];
    }
}

- (void)testMonitoredImportOfSharedAddressReportsBalanceDelta {
    [self withMonitoredAccountSynced:NO run:^(BTAddressManager *wallet, BTHDAccount *account, FMDatabaseQueue *queue) {
        NSString *shared = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:0].address;
        [wallet.addressesSet addObject:shared];
        BTTx *page = [self historyForReceipt:[self receiptTo:shared and:shared outputs:6] spentIndex:4];
        NSMutableArray *deltas = [NSMutableArray array];
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        id observer = [center addObserverForName:BitherBalanceChangedNotification object:nil queue:nil
                usingBlock:^(NSNotification *note) {
            NSArray *info = note.object;
            if ([info.firstObject isEqual:kHDAccountMonitoredPlaceHolder] && [info.lastObject isEqual:@(txFromApi)]) {
                [deltas addObject:info[1]];
            }
        }];
        @try {
            XCTAssertEqual(account.balance, 0u);
            XCTAssertTrue([account initTxs:[wallet compressTxsForApi:@[page] andAddressArr:@[shared]]]);
            XCTAssertEqual(account.balance, 3000u);
            XCTAssertEqualObjects(deltas, @[@3000]);
        } @finally {
            [center removeObserver:observer];
        }
    }];
}

- (void)checkReplayFillingStandaloneOutputForPath:(PathType)path {
    [self withMonitoredAccountSynced:YES run:^(BTAddressManager *wallet, BTHDAccount *account, FMDatabaseQueue *queue) {
        PathType otherPath = path == INTERNAL_ROOT_PATH ? EXTERNAL_ROOT_PATH : INTERNAL_ROOT_PATH;
        NSString *last = [account addressForPath:path atIndex:99].address;
        NSString *requested = [account addressForPath:otherPath atIndex:1].address;
        NSString *standalone = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
        NSString *other = @"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa";
        BTTxProvider *provider = BTTxProvider.instance;
        BTTx *fund = [BTTx new];
        fund.txHash = @"19".hexToData.SHA256_2;
        fund.blockNo = 80;
        [fund addOutputAddress:[account addressForPath:otherPath atIndex:0].address amount:100000];
        [BTHDAccountAddressProvider.instance updateOutHDAccountId:fund];
        [provider add:fund];

        BTTx *tx = [BTTx new];
        [tx addInputHash:@"7a".hexToData.SHA256_2 index:6 script:nil signature:@"51".hexToData sequence:UINT32_MAX];
        for (int i = 0; i < 3; ++i) [tx addOutputAddress:other amount:1000 + i];
        [tx addOutputAddress:standalone amount:2000];
        [tx addOutputAddress:last amount:11000];
        [tx addOutputAddress:requested amount:3000];
        NSData *wire = tx.toData;
        BTTx *page = [self historyForReceipt:wire spentIndex:4];
        XCTAssertTrue([account initTxs:[wallet compressTxsForApi:@[page] andAddressArr:@[requested]]]);
        [account supplyEnoughKeys:YES];
        XCTAssertNil([provider getOutByTxHash:page.txHash andOutSn:3]);
        XCTAssertEqual([provider getOutByTxHash:page.txHash andOutSn:4].outStatus, reloadSpent);
        XCTAssertEqual(account.balance, 103000u);
        [queue close];

        // A replay with no missing wallet output must leave both address chains unchanged.
        XCTAssertTrue([wallet registerTx:[BTTx transactionWithMessage:wire] withTxNotificationType:txReceive confirmed:YES]);
        NSString *change = [account getNewChangeAddressForPathType:INTERNAL_ROOT_PATH];
        NSString *receiving = account.address;
        XCTAssertNotNil(change);
        XCTAssertNotNil(receiving);
        NSError *error = nil;
        XCTAssertNotNil([account newTxToAddress:other withAmount:20000 pathType:INTERNAL_ROOT_PATH dynamicFeeBase:1000 andError:&error]);

        // Only the standalone address needs an additional output from this same transaction.
        [wallet.addressesSet addObject:standalone];
        for (int i = 0; i < 2; i++) {
            XCTAssertTrue([wallet registerTx:[BTTx transactionWithMessage:wire] withTxNotificationType:txReceive confirmed:YES]);
            [queue close];
            XCTAssertEqual([provider getConfirmedBalanceWithAddress:standalone], 2000u);
            XCTAssertEqual([provider getOutByTxHash:page.txHash andOutSn:4].outStatus, reloadSpent);
            XCTAssertEqual([BTHDAccountAddressProvider.instance getHDAccountConfirmedBalance:1], 103000u);
            XCTAssertEqualObjects(account.address, receiving);
            XCTAssertEqualObjects([account getNewChangeAddressForPathType:INTERNAL_ROOT_PATH], change);
            error = nil;
            BTTx *payment = [account newTxToAddress:other withAmount:20000 pathType:INTERNAL_ROOT_PATH
                                      dynamicFeeBase:1000 andError:&error];
            XCTAssertNotNil(payment, @"pass %d, code %ld", i, (long)error.code);
        }
    }];
}

- (void)testPeerBackfillForStandaloneAddressKeepsMonitoredChange {
    [self checkReplayFillingStandaloneOutputForPath:INTERNAL_ROOT_PATH];
}

- (void)testPeerBackfillForStandaloneAddressKeepsMonitoredReceivingAddress {
    [self checkReplayFillingStandaloneOutputForPath:EXTERNAL_ROOT_PATH];
}

- (void)testMonitoredReceiptDuringImportKeepsLookAheadPending {
    [self withMonitoredAccountSynced:NO run:^(BTAddressManager *wallet, BTHDAccount *account, FMDatabaseQueue *queue) {
        NSString *first = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:0].address;
        NSString *last = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:99].address;
        NSData *wire = [self receiptTo:first and:last outputs:6];
        BTTx *receipt = [BTTx transactionWithMessage:wire];
        XCTAssertTrue([wallet registerTx:receipt withTxNotificationType:txReceive confirmed:NO]);
        [queue close];
        BTHDAccountAddress *next = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:100];
        XCTAssertNotNil(next);
        XCTAssertFalse(next.isSyncedComplete);

        BTTx *page = [BTTx transactionWithMessage:wire];
        NSMutableDictionary *details = [@{@"value": @11000, @"script_hex": [NSString hexWithData:[page getOut:4].outScript]} mutableCopy];
        // The address mismatch alone is not evidence of a spend.
        for (int pass = 0; pass < 2; pass++) {
            if (pass) details[@"spent_by_tx"] = [NSString hexWithHash:@"39".hexToData.SHA256_2];
            page = [BTTx transactionWithMessage:wire];
            BTOut *out = [[BTOut alloc] initWithTx:page outDict:details unspentOutAddress:last];
            out.outSn = 4;
            page.outs[4] = out;
            XCTAssertTrue([account initTxs:[wallet compressTxsForApi:@[page] andAddressArr:@[last]]]);
            XCTAssertEqual(account.balance, pass ? 3000u : 14000u);
        }
    }];
}

- (void)testConcurrentMonitoredReceiptAndHistoryKeepSpentOutputUnavailable {
    [self withMonitoredAccountSynced:NO run:^(BTAddressManager *wallet, BTHDAccount *account, FMDatabaseQueue *queue) {
        NSString *first = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:0].address;
        NSString *second = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:1].address;
        for (unsigned count = 6; count < 10; count++) {
            NSData *wire = [self receiptTo:first and:second outputs:count];
            BTTx *receipt = [BTTx transactionWithMessage:wire];
            BTTx *history = [self historyForReceipt:wire spentIndex:count - 2];
            dispatch_group_t both = dispatch_group_create();
            dispatch_queue_t workers = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
            dispatch_group_async(both, workers, ^{
                XCTAssertTrue([wallet registerTx:receipt withTxNotificationType:txReceive confirmed:YES]);
            });
            dispatch_group_async(both, workers, ^{
                XCTAssertTrue([account initTxs:[wallet compressTxsForApi:@[history] andAddressArr:@[second]]]);
                [account updateIssuedIndex:0 pathType:EXTERNAL_ROOT_PATH];
                [account supplyEnoughKeys:NO];
            });
            if (dispatch_group_wait(both, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC))) {
                XCTFail(@"Timed out waiting for peer and history writes");
                return;
            }
            [BTTxProvider.instance confirmTx:@[receipt.txHash] withBlockNo:100];
            XCTAssertEqual([BTTxProvider.instance getOutByTxHash:receipt.txHash andOutSn:count - 2].outStatus, reloadSpent);
            XCTAssertEqual(account.balance, (count - 5) * 3000u);
            XCTAssertEqual([BTHDAccountAddressProvider.instance getHDAccountConfirmedBalance:1], account.balance);
        }
    }];
}

- (void)testOnlyCompleteMonitoredReceiptsCanBeRelayedAfterRestart {
    [self withMonitoredAccountSynced:YES run:^(BTAddressManager *wallet, BTHDAccount *account, FMDatabaseQueue *queue) {
        NSString *mine = [account addressForPath:EXTERNAL_ROOT_PATH atIndex:0].address;
        BTTx *complete = [BTTx transactionWithMessage:[self receiptTo:mine and:mine outputs:5]];
        BTTx *partial = [BTTx transactionWithMessage:[self receiptTo:mine and:mine outputs:6]];
        XCTAssertTrue([wallet registerTx:complete withTxNotificationType:txReceive confirmed:NO]);
        XCTAssertTrue([wallet registerTx:partial withTxNotificationType:txReceive confirmed:NO]);
        PaymentTestPeer *peer = [[PaymentTestPeer alloc] initWithAddress:1 port:8333 timestamp:0 services:8];
        for (int pass = 0; pass < 2; pass++) {
            [queue close];
            BTPeerManager *manager = [BTPeerManager new];
            manager.running = YES;
            XCTAssertNotNil([manager valueForKey:@"publishedTx"][partial.txHash]);
            XCTAssertNil([manager peer:peer requestedTransaction:partial.txHash]);
            if (!pass) {
                XCTAssertNotNil([manager peer:peer requestedTransaction:complete.txHash]);
                [[manager valueForKey:@"q"] waitUntilAllOperationsAreFinished];
                [queue inDatabase:^(FMDatabase *db) {
                    XCTAssertTrue([db executeUpdate:@"update ins set in_signature=null"]);
                }];
            }
        }
    }];
}

- (void)testHistoryRefreshKeepsLiveSpendOutOfAddressAndHDInputs {
    [self withTestHDAccount:^(SegwitTestAccount *account, FMDatabaseQueue *queue) {
        BTTxProvider *provider = [BTTxProvider instance];
        BTHDAccountAddressProvider *hd = [BTHDAccountAddressProvider instance];
        NSString *address = @"1BsTwoMaX3aYx9Nc8GdgHZzzAGmG669bC3";
        BTTx *receipt = [BTTx new];
        receipt.txHash = @"01".hexToData.SHA256_2;
        receipt.blockNo = 100;
        [receipt addOutputAddress:address amount:2000];
        [receipt addOutputAddress:address amount:10000];
        for (BTOut *out in receipt.outs) {
            out.hdAccountId = 1;
            out.outStatus = reloadUnspent;
        }
        [provider addTxs:@[receipt]];
        XCTAssertEqual([provider getConfirmedBalanceWithAddress:address], 12000u);

        BTTx *payment = [BTTx new];
        payment.txHash = @"02".hexToData.SHA256_2;
        [payment addInputHash:receipt.txHash index:1 script:nil];
        [payment addOutputAddress:@"1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa" amount:9300];
        XCTAssertTrue([provider saveTransaction:payment]);
        XCTAssertEqual([provider getConfirmedBalanceWithAddress:address], 2000u);

        // A response requested before the live spend can arrive afterwards, even more than once.
        for (NSNumber *status in @[@(reloadUnspent), @(unspent), @(reloadSpent), @(spent)]) {
            [(BTOut *)receipt.outs[1] setOutStatus:status.intValue];
            [provider addTxs:@[receipt]];
            XCTAssertEqual([provider getOutByTxHash:receipt.txHash andOutSn:1].outStatus,
                           status.intValue == reloadSpent ? reloadSpent : spent);
            XCTAssertEqual([provider getOutByTxHash:receipt.txHash andOutSn:0].outStatus, reloadUnspent);
            XCTAssertTrue([provider isExist:payment.txHash]);
            XCTAssertEqual([provider getConfirmedBalanceWithAddress:address], 2000u);
            XCTAssertEqual([provider getUnspendTxWithAddress:address].count, 1u);
            XCTAssertEqual([hd getHDAccountConfirmedBalance:1], 2000u);
            NSArray<BTOut *> *available = [hd getUnspendOutByHDAccount:1];
            XCTAssertEqual(available.count, 1u);
            XCTAssertEqual(available.firstObject.outSn, 0u);
        }
        // If the input lookup is unavailable, a stale response must leave the spent output alone.
        [(BTOut *)receipt.outs[1] setOutStatus:reloadUnspent];
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue([db executeUpdate:@"alter table ins rename to unavailable_ins"]);
        }];
        [provider addTxs:@[receipt]];
        [queue inDatabase:^(FMDatabase *db) {
            XCTAssertTrue([db executeUpdate:@"alter table unavailable_ins rename to ins"]);
        }];
        XCTAssertEqual([provider getOutByTxHash:receipt.txHash andOutSn:1].outStatus, spent);
        [provider remove:payment.txHash];
        [provider addTxs:@[receipt]];
        XCTAssertEqual([provider getConfirmedBalanceWithAddress:address], 12000u);
        XCTAssertEqual([hd getUnspendOutByHDAccount:1].count, 2u);
    }];
}

- (void)testWalletReceiptRollsBackIfOutputWriteFails {
    FMDatabase *db = [FMDatabase databaseWithPath:@":memory:"];
    XCTAssertTrue([db open]);
    BTDatabaseManager *schema = [BTDatabaseManager instance];
    for (NSString *key in @[@"txsSql", @"insSql", @"outsSql", @"addressesTxsSql", @"hdAccountAddressSql"]) {
        XCTAssertTrue([db executeUpdate:[schema valueForKey:key]]);
    }
    BTTx *tx = [BTTx transactionWithMessage:@"010000000101000000000000000000000000000000000000000000000000000000000000000000000000ffffffff011027000000000000015100000000".hexToData];
    XCTAssertTrue([db executeUpdate:@"create trigger fail_output before insert on outs begin select raise(abort,'test receipt'); end"]);
    BTTxProvider *provider = [BTTxProvider new];
    XCTAssertFalse([provider saveTransaction:tx inDatabase:db]);
    XCTAssertEqual([db intForQuery:@"select count(*) from txs"], 0);
    XCTAssertEqual([db intForQuery:@"select count(*) from ins"], 0);
    XCTAssertTrue([db executeUpdate:@"drop trigger fail_output"]);
    XCTAssertTrue([provider saveTransaction:tx inDatabase:db]);
    XCTAssertTrue([provider saveTransaction:tx inDatabase:db]);
    XCTAssertEqual([db intForQuery:@"select count(*) from outs"], 1);
    XCTAssertEqual([db intForQuery:@"select count(*) from txs"], 1);
    [db close];
}

- (void)testBatchWriteRollsBackAndReplaysWalletConfirmations {
    FMDatabase *db = [FMDatabase databaseWithPath:@":memory:"];
    XCTAssertTrue([db open]);
    XCTAssertTrue([db executeUpdate:@"create table blocks(block_no,block_hash primary key,block_root,block_ver,block_bits,block_nonce,block_time,block_prev,is_main)"]);
    XCTAssertTrue([db executeUpdate:@"create table txs(tx_hash text primary key,block_no integer,tx_time integer)"]);
    XCTAssertTrue([db executeUpdate:@"create table ins(tx_hash,prev_tx_hash,prev_out_sn)"]);
    XCTAssertTrue([db executeUpdate:@"create table outs(tx_hash,out_sn,out_status)"]);
    XCTAssertTrue([db executeUpdate:@"create table addresses_txs(tx_hash)"]);
    BTBlock *first = [self blockAtIndex:1], *second = [self blockAtIndex:2];
    NSArray *blocks = @[first, second];
    for (BTBlock *block in blocks) {
        [block setValue:@1 forKey:@"totalTransactions"];
        [block setValue:@"01".hexToData forKey:@"flags"];
        [block setValue:block.blockRoot forKey:@"hashes"];
        XCTAssertTrue(([db executeUpdate:@"insert into txs values(?,null,?)",
                [NSString base58WithData:block.blockRoot], @(block.blockTime + 100)]));
    }
    XCTAssertTrue([db executeUpdate:@"insert into txs values('conflict',null,0),('child',null,0)"]);
    XCTAssertTrue(([db executeUpdate:@"insert into ins values(?,'parent',0),('conflict','parent',0),('child','conflict',0)",
                   [NSString base58WithData:first.blockRoot]]));
    XCTAssertTrue([db executeUpdate:@"create trigger interrupt before update of block_no on txs when new.block_no=977762 begin select raise(abort,'test write failure'); end"]);
    BTBlockProvider *provider = [BTBlockProvider new];
    XCTAssertFalse([provider saveMainChainBlocks:blocks addingFromIndex:0 inDatabase:db]);
    XCTAssertEqual([db intForQuery:@"select count(*) from blocks"], 0);
    XCTAssertEqual([db intForQuery:@"select count(*) from txs where block_no is not null"], 0);
    XCTAssertEqual([db intForQuery:@"select count(*) from txs"], 4);
    XCTAssertTrue([db executeUpdate:@"drop trigger interrupt"]);
    XCTAssertTrue([provider saveMainChainBlocks:blocks addingFromIndex:0 inDatabase:db]);
    XCTAssertTrue([provider saveMainChainBlocks:blocks addingFromIndex:blocks.count inDatabase:db]);
    XCTAssertEqual([db intForQuery:@"select count(*) from blocks"], 2);
    XCTAssertEqual([db intForQuery:@"select count(*) from txs"], 2);
    XCTAssertEqual([db intForQuery:@"select count(*) from txs join blocks using(block_no) where tx_time=block_time"], 2);
    [db close];
}

- (void)testRollbackKeepsBlocksAndConfirmationsAtomic {
    FMDatabase *db = [FMDatabase databaseWithPath:@":memory:"];
    XCTAssertTrue([db open]);
    XCTAssertTrue([db executeUpdate:@"create table blocks(block_no integer,block_hash text,is_main integer)"]);
    XCTAssertTrue([db executeUpdate:@"create table txs(block_no integer)"]);
    BTBlock *tip = [self blockAtIndex:1], *ancestor = [self blockAtIndex:0];
    for (BTBlock *b in @[ancestor, tip]) {
        XCTAssertTrue(([db executeUpdate:@"insert into blocks values(?,?,1)", @(b.blockNo), [NSString base58WithData:b.blockHash]]));
        XCTAssertTrue(([db executeUpdate:@"insert into txs values(?)", @(b.blockNo)]));
    }
    XCTAssertTrue([db executeUpdate:@"create trigger fail_delete before delete on blocks begin select raise(abort,'test rollback'); end"]);
    BTBlockProvider *provider = [BTBlockProvider new];
    XCTAssertFalse([provider rollbackForkFrom:tip to:ancestor inDatabase:db]);
    XCTAssertEqual([db intForQuery:@"select count(*) from txs where block_no is not null"], 2);
    XCTAssertEqual([db intForQuery:@"select count(*) from blocks"], 2);
    XCTAssertTrue([db executeUpdate:@"drop trigger fail_delete"]);
    XCTAssertTrue([provider rollbackForkFrom:tip to:ancestor inDatabase:db]);
    XCTAssertEqual([db intForQuery:@"select count(*) from blocks"], 1);
    XCTAssertEqual([db intForQuery:@"select block_no from txs where block_no is not null"], (int)ancestor.blockNo);
    XCTAssertFalse([provider rollbackForkFrom:tip to:ancestor inDatabase:db]);
    [db close];
}

@end
